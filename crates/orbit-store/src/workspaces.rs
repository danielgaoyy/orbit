//! Workspaces, daemon agents, terminals, and monotonic `agent_field_versions` persistence.

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentStatus, AgentSummary, ProviderKind, ReasoningEffort, SessionMode, TerminalSummary,
    TimelinePayload, ToolCallStatus, WorkspaceClusterSuggestion, WorkspaceSetupStatus,
    WorkspaceSummary,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

use crate::{
    OrbitStore, StoreError, load_queued_prompts_for_agent, max_opt_utc, parse_ts, parse_ts_opt,
    permission_rules, search,
};

pub(crate) const WORKSPACE_SELECT_COLS: &str =
    "workspace_id, title, cwd, git_branch, is_worktree, updated_at,
    source_cwd, base_ref, parent_workspace_id, archived_at, background, setup_status,
    mission_goal, project_root, board_revision, title_locked, auto_clustered, is_curated";

pub(crate) const AGENT_SELECT_COLS: &str =
    "agent_id, workspace_id, cwd, title, provider_json, model, mode_json,
    status_json, parent_agent_id, latest_seq, created_at, updated_at, effort_json,
    parent_host_id, archived_at, background, auto_archive, profile_id, labels_json,
    attention_state, last_activity_at, timeline_epoch, read_seq, is_pinned, pinned_order,
    handle, cluster_suggestion_json, task_summary, forked_from_agent_id, forked_at_seq, fast_mode, acp_agent_id, last_human_prompt_at";

impl OrbitStore {
    pub fn upsert_workspace(&self, ws: &WorkspaceSummary) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let setup_status_str = serde_json::to_string(&ws.setup_status)?
            .trim_matches('"')
            .to_string();
        conn.execute(
            "
            INSERT INTO workspaces (
                workspace_id, title, cwd, git_branch, is_worktree, updated_at,
                source_cwd, base_ref, parent_workspace_id, archived_at, background, setup_status,
                mission_goal, project_root, board_revision, title_locked, auto_clustered, is_curated
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
            ON CONFLICT(workspace_id) DO UPDATE SET
                title = excluded.title,
                cwd = excluded.cwd,
                git_branch = excluded.git_branch,
                is_worktree = excluded.is_worktree,
                updated_at = excluded.updated_at,
                source_cwd = COALESCE(excluded.source_cwd, workspaces.source_cwd),
                base_ref = COALESCE(excluded.base_ref, workspaces.base_ref),
                parent_workspace_id = COALESCE(excluded.parent_workspace_id, workspaces.parent_workspace_id),
                archived_at = excluded.archived_at,
                background = excluded.background,
                setup_status = excluded.setup_status,
                mission_goal = COALESCE(excluded.mission_goal, workspaces.mission_goal),
                project_root = COALESCE(excluded.project_root, workspaces.project_root),
                board_revision = MAX(workspaces.board_revision, excluded.board_revision),
                title_locked = excluded.title_locked,
                auto_clustered = excluded.auto_clustered,
                is_curated = excluded.is_curated
            ",
            params![
                ws.workspace_id,
                ws.title,
                ws.cwd,
                ws.git_branch,
                i32::from(ws.is_worktree),
                ws.updated_at.to_rfc3339(),
                ws.source_cwd,
                ws.base_ref,
                ws.parent_workspace_id,
                ws.archived_at.map(|t| t.to_rfc3339()),
                i32::from(ws.background),
                setup_status_str,
                ws.mission_goal,
                ws.project_root,
                ws.board_revision as i64,
                i32::from(ws.title_locked),
                i32::from(ws.auto_clustered),
                i32::from(ws.is_curated),
            ],
        )?;
        Ok(())
    }
    pub fn find_workspace_by_cwd(&self, cwd: &str) -> Result<Option<WorkspaceSummary>, StoreError> {
        let conn = self.read_conn()?;
        let sql = format!(
            "SELECT {WORKSPACE_SELECT_COLS} FROM workspaces WHERE cwd = ?1 AND archived_at IS NULL LIMIT 1"
        );
        conn.query_row(&sql, params![cwd], map_workspace_row)
            .optional()
            .map_err(Into::into)
    }
    pub fn list_workspaces(&self) -> Result<Vec<WorkspaceSummary>, StoreError> {
        self.list_workspaces_filtered(false, false)
    }
    pub fn upsert_agent(
        &self,
        agent: &AgentSummary,
        persistence_ref: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let provider_json = serde_json::to_string(&agent.provider)?;
        let effort_json = agent
            .effort
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let mode_json = serde_json::to_string(&agent.mode)?;
        let status_json = serde_json::to_string(&agent.status)?;
        let labels_json = serde_json::to_string(&agent.labels)?;
        let attention_str = serde_json::to_string(&agent.attention)?
            .trim_matches('"')
            .to_string();
        let cluster_suggestion_json = agent
            .cluster_suggestion
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;

        let forked_at_seq_i64 = agent
            .forked_at_seq
            .map(i64::try_from)
            .transpose()
            .map_err(|_| StoreError::InvalidArgument("forked_at_seq exceeds i64".into()))?;

        let existing_human_prompt_at: Option<DateTime<Utc>> = tx
            .query_row(
                "SELECT last_human_prompt_at FROM agents WHERE agent_id = ?1",
                params![agent.agent_id],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten()
            .as_deref()
            .and_then(parse_ts_opt);
        let merged_human_prompt_at =
            max_opt_utc(existing_human_prompt_at, agent.last_human_prompt_at);

        tx.execute(
            "
            INSERT INTO agents (
                agent_id, workspace_id, cwd, title, provider_json, model, effort_json,
                mode_json, status_json, parent_agent_id, parent_host_id, persistence_ref,
                latest_seq, timeline_epoch, created_at, updated_at, archived_at, background, auto_archive,
                profile_id, labels_json, attention_state, last_activity_at,
                read_seq, is_pinned, pinned_order, handle, cluster_suggestion_json, task_summary,
                forked_from_agent_id, forked_at_seq, fast_mode, acp_agent_id, last_human_prompt_at
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, ?33, ?34)
            ON CONFLICT(agent_id) DO UPDATE SET
                workspace_id = excluded.workspace_id,
                title = excluded.title,
                model = excluded.model,
                effort_json = excluded.effort_json,
                mode_json = excluded.mode_json,
                status_json = excluded.status_json,
                parent_agent_id = excluded.parent_agent_id,
                parent_host_id = excluded.parent_host_id,
                persistence_ref = COALESCE(excluded.persistence_ref, agents.persistence_ref),
                latest_seq = MAX(agents.latest_seq, excluded.latest_seq),
                timeline_epoch = MAX(agents.timeline_epoch, excluded.timeline_epoch),
                updated_at = excluded.updated_at,
                archived_at = excluded.archived_at,
                background = excluded.background,
                auto_archive = excluded.auto_archive,
                profile_id = COALESCE(excluded.profile_id, agents.profile_id),
                labels_json = excluded.labels_json,
                attention_state = excluded.attention_state,
                last_activity_at = COALESCE(excluded.last_activity_at, agents.last_activity_at),
                read_seq = MAX(agents.read_seq, excluded.read_seq),
                is_pinned = excluded.is_pinned,
                pinned_order = excluded.pinned_order,
                handle = COALESCE(excluded.handle, agents.handle),
                cluster_suggestion_json = excluded.cluster_suggestion_json,
                task_summary = COALESCE(excluded.task_summary, agents.task_summary),
                forked_from_agent_id = COALESCE(excluded.forked_from_agent_id, agents.forked_from_agent_id),
                forked_at_seq = COALESCE(excluded.forked_at_seq, agents.forked_at_seq),
                fast_mode = excluded.fast_mode,
                acp_agent_id = COALESCE(excluded.acp_agent_id, agents.acp_agent_id),
                last_human_prompt_at = excluded.last_human_prompt_at
            ",
            params![
                agent.agent_id,
                agent.workspace_id,
                agent.cwd,
                agent.title,
                provider_json,
                agent.model,
                effort_json,
                mode_json,
                status_json,
                agent.parent_agent_id,
                agent.parent_host_id,
                persistence_ref,
                agent.latest_seq as i64,
                agent.timeline_epoch as i64,
                agent.created_at.to_rfc3339(),
                agent.updated_at.to_rfc3339(),
                agent.archived_at.map(|t| t.to_rfc3339()),
                i32::from(agent.background),
                i32::from(agent.auto_archive),
                agent.profile_id,
                labels_json,
                attention_str,
                agent.last_activity_at.map(|t| t.to_rfc3339()),
                agent.read_seq as i64,
                i32::from(agent.is_pinned),
                agent.pinned_order,
                agent.handle,
                cluster_suggestion_json,
                agent.task_summary,
                agent.forked_from_agent_id,
                forked_at_seq_i64,
                i32::from(agent.fast_mode),
                agent.acp_agent_id,
                merged_human_prompt_at.map(|t| t.to_rfc3339()),
            ],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Monotonically advance `agents.last_human_prompt_at` without touching `updated_at` or `last_activity_at`.
    pub fn touch_agent_human_prompt_at(
        &self,
        agent_id: &str,
        at: DateTime<Utc>,
    ) -> Result<DateTime<Utc>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let effective = advance_agent_human_prompt_at_conn(&tx, agent_id, at)?;
        tx.commit()?;
        Ok(effective)
    }
    pub fn get_agent(&self, agent_id: &str) -> Result<Option<AgentSummary>, StoreError> {
        let conn = self.read_conn()?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut agent = conn
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = agent {
            ag.queued_prompts = load_queued_prompts_for_agent(&conn, &ag.agent_id)?;
            ag.foreground_started_at_ms =
                load_foreground_started_at_ms_conn(&conn, &ag.agent_id, &ag.status);
        }
        Ok(agent)
    }
    /// Atomically inspect an agent's authoritative persisted summary and all applicable
    /// permission rules for its working directory while running `f` under the store's `conn`
    /// serialization mutex — the exact lock held by EVERY mode commit (including provider
    /// control-op settlement) and EVERY permission-rule mutation.
    pub fn with_agent_and_permission_rules_locked<T, E, F>(
        &self,
        agent_id: &str,
        f: F,
    ) -> Result<Result<T, E>, StoreError>
    where
        F: FnOnce(Option<AgentSummary>, Vec<orbit_protocol::PermissionRuleRecord>) -> Result<T, E>,
    {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let agent = conn
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        let rules = if let Some(ref ag) = agent {
            permission_rules::list_permission_rules_on_conn(&conn, Some(&ag.cwd))?
        } else {
            Vec::new()
        };
        Ok(f(agent, rules))
    }
    /// Allocates a strictly globally monotonic cross-instance field write version inside an active
    /// SQLite transaction without changing `PRAGMA user_version` (`R40-04`).
    pub(crate) fn allocate_next_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
    ) -> Result<i64, StoreError> {
        let cur: i64 = tx
            .query_row(
                "SELECT COALESCE(CAST(value_json AS INTEGER), 0)
                 FROM host_kv
                 WHERE key = 'agent_field_version_seq'",
                [],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let max_ops: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(op_seq), 0) FROM shim_control_operations",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let max_vers: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(version), 0) FROM agent_field_versions",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let next = cur.max(max_ops).max(max_vers).saturating_add(1);
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES ('agent_field_version_seq', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![next.to_string(), now_ms],
        )?;
        Ok(next)
    }
    pub(crate) fn rfc3339_exact_eq(candidate: &str, baseline: &str) -> bool {
        let c = candidate.trim();
        let b = baseline.trim();
        if c.is_empty() || b.is_empty() {
            return false;
        }
        if c == b {
            return true;
        }
        match (
            chrono::DateTime::parse_from_rfc3339(c),
            chrono::DateTime::parse_from_rfc3339(b),
        ) {
            (Ok(ct), Ok(bt)) => ct == bt,
            _ => false,
        }
    }
    /// Allocates a strictly monotonic RFC3339 transaction timestamp for `(agent_id, fields)`
    /// (`R44-01`): guarantees every distinct SQLite write transaction touching any field in
    /// `fields` receives a timestamp strictly greater (`>= +1ns`) than any prior
    /// `agent_field_versions.updated_at` or applied `shim_control_operations.updated_at` for those
    /// fields, while a single control settlement transaction writes the exact same timestamp into
    /// both `shim_control_operations.updated_at` and `agent_field_versions.updated_at`.
    pub(crate) fn next_monotonic_field_timestamp_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        fields: &[&str],
    ) -> Result<String, StoreError> {
        let mut candidate = Utc::now();
        for &field in fields {
            if field.is_empty() {
                continue;
            }
            let prev_ver_ts: Option<String> = tx
                .query_row(
                    "SELECT updated_at FROM agent_field_versions
                     WHERE agent_id = ?1 AND field = ?2",
                    params![agent_id, field],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(ref ts) = prev_ver_ts
                && let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim())
            {
                let prev_utc = parsed.with_timezone(&Utc);
                if candidate <= prev_utc {
                    candidate = prev_utc + chrono::Duration::nanoseconds(1);
                }
            }
            let mut stmt = tx.prepare(
                "SELECT updated_at FROM shim_control_operations
                 WHERE agent_id = ?1 AND target_field = ?2 AND status = 'applied'",
            )?;
            let mut rows = stmt.query(params![agent_id, field])?;
            while let Some(row) = rows.next()? {
                let ts: String = row.get(0)?;
                if let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim()) {
                    let prev_utc = parsed.with_timezone(&Utc);
                    if candidate <= prev_utc {
                        candidate = prev_utc + chrono::Duration::nanoseconds(1);
                    }
                }
            }
        }
        Ok(candidate.to_rfc3339())
    }
    pub(crate) fn agent_current_field_matches_target_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        target_value: &str,
    ) -> Result<bool, StoreError> {
        let row: Option<(String, Option<String>, Option<String>, i64)> = tx
            .query_row(
                "SELECT mode_json, model, effort_json, fast_mode FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((mode_json, model, effort_json, fast_mode)) = row else {
            return Ok(false);
        };
        let matches = match field {
            "mode" => mode_json == target_value,
            "model" => model.as_deref().unwrap_or("") == target_value,
            "effort" => effort_json.as_deref().unwrap_or("") == target_value,
            "fast_mode" => {
                let expected = target_value == "true" || target_value == "1";
                (fast_mode != 0) == expected
            }
            _ => false,
        };
        Ok(matches)
    }
    /// Monotonically advances the current projected write version for `(agent_id, field)` so an
    /// older physical shim instance's delayed confirmation can NEVER regress a newer instance's
    /// adopted setting (`R40-04` / `R42-02`). Records `source_op_id` (`""` for local writes).
    pub(crate) fn advance_agent_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        version: i64,
        now_str: &str,
        source_op_id: &str,
    ) -> Result<(), StoreError> {
        if field.is_empty() || version <= 0 {
            return Ok(());
        }
        tx.execute(
            "INSERT INTO agent_field_versions (agent_id, field, version, updated_at, source_op_id)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, field) DO UPDATE SET
                version = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.version
                    ELSE agent_field_versions.version
                END,
                updated_at = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.updated_at
                    ELSE agent_field_versions.updated_at
                END,
                source_op_id = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.source_op_id
                    ELSE agent_field_versions.source_op_id
                END",
            params![agent_id, field, version, now_str, source_op_id],
        )?;
        Ok(())
    }
    pub fn update_agent_mode(&self, agent_id: &str, mode: &SessionMode) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mode_json = serde_json::to_string(mode)?;
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &["mode"])?;
        tx.execute(
            "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![mode_json, now, agent_id],
        )?;
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "mode", ver, &now, "")?;
        tx.commit()?;
        Ok(())
    }
    pub fn update_agent_config(
        &self,
        agent_id: &str,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "effort", "fast_mode"]
        } else {
            &["model", "effort"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, fast_mode = ?3, updated_at = ?4 WHERE agent_id = ?5",
                params![model, effort_json, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, effort_json, now, agent_id],
            )?;
        }
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "effort", ver, &now, "")?;
        if fast_mode.is_some() {
            Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        }
        tx.commit()?;
        Ok(())
    }
    pub fn update_agent_model(
        &self,
        agent_id: &str,
        model: Option<&str>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "fast_mode"]
        } else {
            &["model"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, fast_mode = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![model, now, agent_id],
            )?;
        }
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        if fast_mode.is_some() {
            Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        }
        tx.commit()?;
        Ok(())
    }
    pub fn switch_agent_provider(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: bool,
        acp_agent_id: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let provider_json = serde_json::to_string(&provider)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let status_json = serde_json::to_string(&AgentStatus::Idle)?;
        let now = Self::next_monotonic_field_timestamp_tx(
            &tx,
            agent_id,
            &["model", "effort", "fast_mode"],
        )?;
        let clean_acp_id = if provider == ProviderKind::Acp {
            acp_agent_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        } else {
            None
        };
        tx.execute(
            "UPDATE agents
             SET provider_json = ?1, model = ?2, effort_json = ?3, fast_mode = ?4,
                 persistence_ref = NULL, status_json = ?5, updated_at = ?6, acp_agent_id = ?7
             WHERE agent_id = ?8",
            params![
                provider_json,
                model,
                effort_json,
                i64::from(fast_mode),
                status_json,
                now,
                clean_acp_id,
                agent_id
            ],
        )?;
        let ver = Self::allocate_next_field_version_tx(&tx)?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "model", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "effort", ver, &now, "")?;
        Self::advance_agent_field_version_tx(&tx, agent_id, "fast_mode", ver, &now, "")?;
        tx.commit()?;
        Ok(())
    }
    pub fn clear_context_for_handoff(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE agents SET persistence_ref=NULL WHERE agent_id=?",
            [agent_id],
        )?;
        tx.execute(
            "DELETE FROM agent_context_telemetry WHERE agent_id=?",
            [agent_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn set_persistence_ref(&self, agent_id: &str, pref: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE agents SET persistence_ref = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![pref, Utc::now().to_rfc3339(), agent_id],
        )?;
        Ok(())
    }
    /// Update an existing agent's active account slot and monotonic generation in `labels_json`,
    /// optionally clearing `persistence_ref` when switching falls back to Tier-2 structured handoff.
    pub fn update_agent_account_slot(
        &self,
        agent_id: &str,
        slot_id: &str,
        generation: u64,
        clear_persistence_ref: bool,
    ) -> Result<Option<AgentSummary>, StoreError> {
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let existing_labels: Option<String> = tx
                .query_row(
                    "SELECT labels_json FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| r.get(0),
                )
                .optional()?;
            let Some(raw_labels) = existing_labels else {
                return Ok(None);
            };
            let mut labels: HashMap<String, String> =
                serde_json::from_str(&raw_labels).unwrap_or_default();
            labels.insert(
                orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                slot_id.to_string(),
            );
            labels.insert(
                orbit_protocol::LABEL_ACCOUNT_GENERATION.to_string(),
                generation.to_string(),
            );
            let next_labels_json = serde_json::to_string(&labels)?;
            let now = Utc::now().to_rfc3339();
            if clear_persistence_ref {
                tx.execute(
                    "UPDATE agents
                     SET labels_json = ?1, persistence_ref = NULL, updated_at = ?2
                     WHERE agent_id = ?3",
                    params![next_labels_json, now, agent_id],
                )?;
            } else {
                tx.execute(
                    "UPDATE agents
                     SET labels_json = ?1, updated_at = ?2
                     WHERE agent_id = ?3",
                    params![next_labels_json, now, agent_id],
                )?;
            }
            tx.commit()?;
        }
        self.get_agent(agent_id)
    }
    /// Updates `agents.status_json` and `updated_at` WITHOUT inserting a `timeline_events` row
    /// (`R30-03`), allowing a conflict-fenced turn to settle the live agent back to `Idle` so
    /// unrelated subsequent turns can run normally while keeping zero post-conflict rows in
    /// `timeline_events`.
    pub fn update_agent_status_without_timeline(
        &self,
        agent_id: &str,
        status: &AgentStatus,
    ) -> Result<Option<AgentSummary>, StoreError> {
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let now_ms = now.timestamp_millis();
        let status_json = serde_json::to_string(status)?;
        {
            let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            tx.execute(
                "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![status_json, now_str, agent_id],
            )?;
            sync_turn_lifecycle_for_status_in_tx(&tx, agent_id, status, now_ms, 0, "")?;
            tx.commit()?;
        }
        self.get_agent(agent_id)
    }
    pub fn delete_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        search::delete_daemon_fts_for_agent(&tx, agent_id)?;
        tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_checkpoints WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_tail WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_rpc_bindings WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_rpc_id_watermarks WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM shim_control_operations WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM side_question_threads WHERE parent_agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM turn_lifecycle WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute(
            "DELETE FROM provider_bg_tasks WHERE agent_id = ?1",
            params![agent_id],
        )?;
        tx.execute("DELETE FROM agents WHERE agent_id = ?1", params![agent_id])?;
        tx.commit()?;
        Ok(())
    }
    pub fn list_agents(&self, workspace_id: Option<&str>) -> Result<Vec<AgentSummary>, StoreError> {
        self.list_agents_filtered(workspace_id, false, false, None)
    }
    pub fn get_persistence_ref(&self, agent_id: &str) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let res: Option<Option<String>> = conn
            .query_row(
                "SELECT persistence_ref FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.flatten())
    }
    pub fn upsert_terminal(&self, term: &TerminalSummary) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO terminals (terminal_id, cwd, title, cols, rows, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(terminal_id) DO UPDATE SET
                cols = excluded.cols,
                rows = excluded.rows,
                title = excluded.title",
            params![
                term.terminal_id,
                term.cwd,
                term.title,
                i32::from(term.cols),
                i32::from(term.rows),
                term.created_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }
    pub fn list_terminals(&self) -> Result<Vec<TerminalSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT terminal_id, cwd, title, cols, rows, created_at
             FROM terminals ORDER BY created_at DESC",
        )?;
        let rows = stmt.query_map([], |row| {
            let ts: String = row.get(5)?;
            Ok(TerminalSummary {
                terminal_id: row.get(0)?,
                cwd: row.get(1)?,
                title: row.get(2)?,
                cols: row.get::<_, u16>(3)?,
                rows: row.get::<_, u16>(4)?,
                created_at: parse_ts(&ts),
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }
    pub fn delete_terminal(&self, terminal_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM terminals WHERE terminal_id = ?1",
            params![terminal_id],
        )?;
        Ok(())
    }
}

pub(crate) fn map_workspace_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<WorkspaceSummary> {
    let ts: String = row.get(5)?;
    let archived_opt: Option<String> = row.get(9)?;
    let setup_s: String = row.get(11)?;
    let setup_status = match setup_s.as_str() {
        "running" => WorkspaceSetupStatus::Running,
        "succeeded" => WorkspaceSetupStatus::Succeeded,
        "failed" => WorkspaceSetupStatus::Failed,
        _ => WorkspaceSetupStatus::Idle,
    };
    Ok(WorkspaceSummary {
        workspace_id: row.get(0)?,
        title: row.get(1)?,
        cwd: row.get(2)?,
        git_branch: row.get(3)?,
        is_worktree: row.get::<_, i32>(4)? != 0,
        updated_at: parse_ts(&ts),
        source_cwd: row.get(6)?,
        base_ref: row.get(7)?,
        parent_workspace_id: row.get(8)?,
        archived_at: archived_opt.as_deref().map(parse_ts),
        background: row.get::<_, i32>(10)? != 0,
        setup_status,
        mission_goal: row.get(12).unwrap_or(None),
        project_root: row.get(13).unwrap_or(None),
        board_revision: row.get::<_, i64>(14).unwrap_or(0).max(0) as u64,
        title_locked: row.get::<_, i32>(15).unwrap_or(0) != 0,
        auto_clustered: row.get::<_, i32>(16).unwrap_or(0) != 0,
        is_curated: row.get::<_, i32>(17).unwrap_or(0) != 0,
    })
}

pub(crate) fn map_agent_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentSummary> {
    let provider_str: String = row.get(4)?;
    let mode_str: String = row.get(6)?;
    let status_str: String = row.get(7)?;
    let created_str: String = row.get(10)?;
    let updated_str: String = row.get(11)?;
    let effort_opt_str: Option<String> = row.get(12)?;
    let parent_host_id: Option<String> = row.get(13)?;
    let archived_opt: Option<String> = row.get(14)?;
    let background: bool = row.get::<_, i32>(15)? != 0;
    let auto_archive: bool = row.get::<_, i32>(16)? != 0;
    let profile_id: Option<String> = row.get(17)?;
    let labels_str: String = row.get(18)?;
    let attention_str: String = row.get(19)?;
    let last_activity_opt: Option<String> = row.get(20)?;
    let timeline_epoch: u64 = row.get::<_, i64>(21).unwrap_or(0).max(0) as u64;
    let read_seq: u64 = row.get::<_, i64>(22).unwrap_or(0).max(0) as u64;
    let is_pinned: bool = row.get::<_, i32>(23).unwrap_or(0) != 0;
    let pinned_order: i64 = row.get::<_, i64>(24).unwrap_or(0);
    let handle: Option<String> = row.get(25).unwrap_or(None);
    let cluster_suggestion_opt: Option<String> = row.get(26).unwrap_or(None);
    let task_summary: Option<String> = row.get(27).unwrap_or(None);
    let forked_from_agent_id: Option<String> = row.get(28).unwrap_or(None);
    let forked_at_seq: Option<u64> = row
        .get::<_, Option<i64>>(29)
        .unwrap_or(None)
        .filter(|&v| v >= 0)
        .map(|v| v as u64);
    let fast_mode: bool = row.get::<_, i32>(30).unwrap_or(0) != 0;
    let acp_agent_id: Option<String> = row.get(31).unwrap_or(None);
    let last_human_prompt_opt: Option<String> = row.get(32).unwrap_or(None);

    let provider: ProviderKind =
        serde_json::from_str(&provider_str).unwrap_or(ProviderKind::Antigravity);
    let effort: Option<ReasoningEffort> = effort_opt_str
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());
    let mode: SessionMode = serde_json::from_str(&mode_str).unwrap_or(SessionMode::Default);
    let status: AgentStatus = serde_json::from_str(&status_str).unwrap_or(AgentStatus::Closed);
    let labels: HashMap<String, String> = serde_json::from_str(&labels_str).unwrap_or_default();
    let attention = crate::workspace_sync::attention_state_from_str(&attention_str);
    let cluster_suggestion: Option<WorkspaceClusterSuggestion> = cluster_suggestion_opt
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());

    Ok(AgentSummary {
        agent_id: row.get(0)?,
        workspace_id: row.get(1)?,
        cwd: row.get(2)?,
        title: row.get(3)?,
        provider,
        model: row.get(5)?,
        effort,
        fast_mode,
        mode,
        status,
        parent_agent_id: row.get(8)?,
        parent_host_id,
        latest_seq: row.get::<_, i64>(9)? as u64,
        timeline_epoch,
        created_at: parse_ts(&created_str),
        updated_at: parse_ts(&updated_str),
        archived_at: archived_opt.as_deref().map(parse_ts),
        background,
        auto_archive,
        profile_id,
        labels,
        attention,
        last_activity_at: last_activity_opt.as_deref().map(parse_ts),
        last_human_prompt_at: last_human_prompt_opt.as_deref().and_then(parse_ts_opt),
        queued_prompts: Vec::new(),
        read_seq,
        is_pinned,
        pinned_order,
        handle,
        cluster_suggestion,
        task_summary,
        forked_from_agent_id,
        forked_at_seq,
        acp_agent_id,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
    })
}

pub(crate) fn sync_turn_lifecycle_for_status_in_tx(
    tx: &rusqlite::Connection,
    agent_id: &str,
    status: &AgentStatus,
    now_ms: i64,
    effective_shim_seq: u64,
    effective_shim_gen: &str,
) -> Result<(), StoreError> {
    let sgen = effective_shim_gen.trim();
    match status {
        AgentStatus::Running { turn_id } => {
            let tid = turn_id.trim();
            if !tid.is_empty() {
                tx.execute(
                    "UPDATE turn_lifecycle
                     SET state = 'ended',
                         ended_at_ms = ?1,
                         ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                         end_reason = 'superseded'
                     WHERE agent_id = ?3 AND turn_id != ?4 AND state != 'ended'",
                    params![now_ms, effective_shim_seq as i64, agent_id, tid],
                )?;
                tx.execute(
                    "INSERT INTO turn_lifecycle (
                         agent_id, turn_id, shim_generation_id, state,
                         started_at_ms, started_shim_seq, foreground_since_ms,
                         ended_at_ms, ended_shim_seq, end_reason
                     )
                     VALUES (?1, ?2, ?3, 'running', ?4, ?5, ?4, NULL, NULL, NULL)
                     ON CONFLICT(agent_id, turn_id) DO UPDATE SET
                         shim_generation_id = CASE WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id ELSE turn_lifecycle.shim_generation_id END,
                         foreground_since_ms = CASE WHEN turn_lifecycle.state = 'running' THEN turn_lifecycle.foreground_since_ms ELSE excluded.foreground_since_ms END,
                         state = 'running',
                         ended_at_ms = NULL,
                         ended_shim_seq = NULL,
                         end_reason = NULL",
                    params![agent_id, tid, sgen, now_ms, effective_shim_seq as i64],
                )?;
            }
        }
        AgentStatus::AutonomousWakeup { turn_id, .. } if status.is_foreground_busy() => {
            let tid = turn_id.trim();
            if !tid.is_empty() {
                tx.execute(
                    "UPDATE turn_lifecycle
                     SET state = 'ended',
                         ended_at_ms = ?1,
                         ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                         end_reason = 'superseded'
                     WHERE agent_id = ?3 AND turn_id != ?4 AND state != 'ended'",
                    params![now_ms, effective_shim_seq as i64, agent_id, tid],
                )?;
                tx.execute(
                    "INSERT INTO turn_lifecycle (
                         agent_id, turn_id, shim_generation_id, state,
                         started_at_ms, started_shim_seq, foreground_since_ms,
                         ended_at_ms, ended_shim_seq, end_reason
                     )
                     VALUES (?1, ?2, ?3, 'running', ?4, ?5, ?4, NULL, NULL, NULL)
                     ON CONFLICT(agent_id, turn_id) DO UPDATE SET
                         shim_generation_id = CASE WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id ELSE turn_lifecycle.shim_generation_id END,
                         foreground_since_ms = CASE WHEN turn_lifecycle.state = 'running' THEN turn_lifecycle.foreground_since_ms ELSE excluded.foreground_since_ms END,
                         state = 'running',
                         ended_at_ms = NULL,
                         ended_shim_seq = NULL,
                         end_reason = NULL",
                    params![agent_id, tid, sgen, now_ms, effective_shim_seq as i64],
                )?;
            }
        }
        AgentStatus::AwaitingPermission { turn_id, .. } => {
            let tid = turn_id.trim();
            if !tid.is_empty() {
                tx.execute(
                    "INSERT INTO turn_lifecycle (
                         agent_id, turn_id, shim_generation_id, state,
                         started_at_ms, started_shim_seq, foreground_since_ms,
                         ended_at_ms, ended_shim_seq, end_reason
                     )
                     VALUES (?1, ?2, ?3, 'awaiting_permission', ?4, ?5, ?4, NULL, NULL, NULL)
                     ON CONFLICT(agent_id, turn_id) DO UPDATE SET
                         shim_generation_id = CASE WHEN excluded.shim_generation_id != '' THEN excluded.shim_generation_id ELSE turn_lifecycle.shim_generation_id END,
                         state = 'awaiting_permission',
                         ended_at_ms = NULL,
                         ended_shim_seq = NULL,
                         end_reason = NULL",
                    params![agent_id, tid, sgen, now_ms, effective_shim_seq as i64],
                )?;
            }
        }
        AgentStatus::Idle
        | AgentStatus::Closed
        | AgentStatus::Error { .. }
        | AgentStatus::AutonomousWakeup { .. } => {
            let reason = match status {
                AgentStatus::Idle => "idle",
                AgentStatus::Closed => "closed",
                AgentStatus::Error { .. } => "error",
                AgentStatus::AutonomousWakeup { .. } => "background_waiting",
                _ => "idle",
            };
            tx.execute(
                "UPDATE turn_lifecycle
                 SET state = 'ended',
                     ended_at_ms = ?1,
                     ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                     end_reason = ?3,
                     shim_generation_id = CASE WHEN ?4 != '' THEN ?4 ELSE shim_generation_id END
                 WHERE agent_id = ?5 AND state != 'ended'",
                params![now_ms, effective_shim_seq as i64, reason, sgen, agent_id],
            )?;
            if matches!(
                status,
                AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
            ) {
                tx.execute(
                    "UPDATE provider_bg_tasks
                     SET ended_at_ms = ?1
                     WHERE agent_id = ?2 AND ended_at_ms IS NULL",
                    params![now_ms, agent_id],
                )?;
            }
        }
        AgentStatus::Initializing => {}
    }
    Ok(())
}

fn classify_provider_bg_task_kind(
    detail: &orbit_protocol::ToolCallDetail,
    bg: &orbit_protocol::BackgroundTaskInfo,
) -> &'static str {
    let label_lc = bg.label.as_deref().unwrap_or("").to_ascii_lowercase();
    if label_lc.starts_with("timer:") || label_lc.starts_with("cron:") || label_lc.contains("timer")
    {
        return "timer";
    }
    if let orbit_protocol::ToolCallDetail::Generic { tool_name, .. } = detail {
        let name_lc = tool_name.to_ascii_lowercase();
        if name_lc.contains("schedule") || name_lc.contains("timer") {
            return "timer";
        }
    }
    "background_task"
}

pub(crate) fn sync_provider_bg_task_for_tool_call_in_tx(
    tx: &rusqlite::Connection,
    agent_id: &str,
    turn_id: Option<&str>,
    payload: &TimelinePayload,
    now_ms: i64,
) -> Result<(), StoreError> {
    let TimelinePayload::ToolCall {
        call_id,
        status,
        detail,
        background_task,
    } = payload
    else {
        return Ok(());
    };
    let cid = call_id.trim();
    if cid.is_empty() {
        return Ok(());
    }
    let task_id = background_task
        .as_ref()
        .and_then(|bg| bg.task_id.as_deref())
        .map(str::trim)
        .unwrap_or("");
    if *status == ToolCallStatus::Running {
        if let Some(bg) = background_task {
            let kind = classify_provider_bg_task_kind(detail, bg);
            let owner_tid = turn_id.unwrap_or("").trim();
            tx.execute(
                "INSERT INTO provider_bg_tasks (
                     agent_id, call_id, task_id, owner_turn_id, kind, label, started_at_ms, ended_at_ms
                 )
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL)
                 ON CONFLICT(agent_id, call_id) DO UPDATE SET
                     task_id = CASE WHEN excluded.task_id != '' THEN excluded.task_id ELSE provider_bg_tasks.task_id END,
                     kind = excluded.kind,
                     label = CASE WHEN excluded.label != '' THEN excluded.label ELSE provider_bg_tasks.label END,
                     ended_at_ms = NULL",
                params![
                    agent_id,
                    cid,
                    task_id,
                    owner_tid,
                    kind,
                    bg.label.as_deref().unwrap_or(""),
                    now_ms
                ],
            )?;
        }
    } else {
        // Settle by `(agent_id, call_id)` OR matching provider `task_id` regardless of which turn
        // or synthetic call_id emitted completion.
        tx.execute(
            "UPDATE provider_bg_tasks
             SET ended_at_ms = ?1
             WHERE agent_id = ?2
               AND ended_at_ms IS NULL
               AND (call_id = ?3 OR (?4 != '' AND task_id = ?4))",
            params![now_ms, agent_id, cid, task_id],
        )?;
    }
    Ok(())
}

pub(crate) fn load_foreground_started_at_ms_conn(
    conn: &rusqlite::Connection,
    agent_id: &str,
    status: &AgentStatus,
) -> Option<i64> {
    if !status.is_foreground_busy() {
        return None;
    }
    let active_tid = match status {
        AgentStatus::Running { turn_id } | AgentStatus::AutonomousWakeup { turn_id, .. } => {
            let t = turn_id.trim();
            (!t.is_empty()).then_some(t)
        }
        _ => None,
    };
    if let Some(tid) = active_tid
        && let Ok(Some(since_ms)) = conn
            .query_row(
                "SELECT foreground_since_ms
                 FROM turn_lifecycle
                 WHERE agent_id = ?1 AND turn_id = ?2 AND state = 'running'",
                params![agent_id, tid],
                |r| r.get::<_, i64>(0),
            )
            .optional()
        && since_ms > 0
    {
        return Some(since_ms);
    }
    if let Ok(Some(since_ms)) = conn
        .query_row(
            "SELECT foreground_since_ms
             FROM turn_lifecycle
             WHERE agent_id = ?1 AND state = 'running'
             ORDER BY foreground_since_ms DESC
             LIMIT 1",
            params![agent_id],
            |r| r.get::<_, i64>(0),
        )
        .optional()
        && since_ms > 0
    {
        return Some(since_ms);
    }
    // Pre-migration legacy fallback: read the timestamp of the latest running `status_changed` row.
    if let Ok(Some((ts_str, payload_json))) = conn
        .query_row(
            "SELECT timestamp, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'status_changed'
             ORDER BY seq DESC
             LIMIT 1",
            params![agent_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )
        .optional()
        && let Ok(TimelinePayload::StatusChanged { status: latest_st }) =
            serde_json::from_str::<TimelinePayload>(&payload_json)
        && latest_st.is_foreground_busy()
    {
        return parse_ts_opt(&ts_str).map(|dt| dt.timestamp_millis());
    }
    None
}

pub(crate) fn load_all_foreground_started_at_ms_grouped(
    conn: &rusqlite::Connection,
) -> Result<HashMap<String, i64>, StoreError> {
    let mut out: HashMap<String, i64> = HashMap::new();
    let mut stmt = conn.prepare(
        "SELECT agent_id, MAX(foreground_since_ms)
         FROM turn_lifecycle
         WHERE state = 'running' AND foreground_since_ms > 0
         GROUP BY agent_id",
    )?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
    for row in rows {
        let (aid, since_ms) = row?;
        out.insert(aid, since_ms);
    }
    Ok(out)
}

pub(crate) fn advance_agent_human_prompt_at_conn(
    conn: &Connection,
    agent_id: &str,
    at: DateTime<Utc>,
) -> Result<DateTime<Utc>, StoreError> {
    let existing: Option<DateTime<Utc>> = conn
        .query_row(
            "SELECT last_human_prompt_at FROM agents WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get::<_, Option<String>>(0),
        )
        .optional()?
        .flatten()
        .as_deref()
        .and_then(parse_ts_opt);
    let effective = match existing {
        Some(prev) => prev.max(at),
        None => at,
    };
    conn.execute(
        "UPDATE agents SET last_human_prompt_at = ?1 WHERE agent_id = ?2",
        params![effective.to_rfc3339(), agent_id],
    )?;
    Ok(effective)
}
