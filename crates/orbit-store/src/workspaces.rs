//! Workspaces, daemon agents, terminals, and monotonic `agent_field_versions` persistence.

mod agents;
mod config;

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AgentStatus, AgentSummary, ProviderKind, ReasoningEffort, SessionMode, TerminalSummary,
    TimelinePayload, ToolCallStatus, WorkspaceClusterSuggestion, WorkspaceSetupStatus,
    WorkspaceSummary,
};
use rusqlite::{Connection, OptionalExtension, params};

use crate::{OrbitStore, StoreError, parse_ts, parse_ts_opt};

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
    pub fn set_turn_provider_turn_id(
        &self,
        agent_id: &str,
        turn_id: &str,
        provider_turn_id: &str,
    ) -> Result<bool, StoreError> {
        let tid = turn_id.trim();
        let pid = provider_turn_id.trim();
        if tid.is_empty() || pid.is_empty() {
            return Ok(false);
        }
        let conn = self.write_conn()?;
        let updated = conn.execute(
            "UPDATE turn_lifecycle
             SET provider_turn_id = ?1
             WHERE agent_id = ?2 AND turn_id = ?3 AND state != 'ended'",
            params![pid, agent_id, tid],
        )?;
        if updated > 0 {
            return Ok(true);
        }
        let existing_state: Option<String> = conn
            .query_row(
                "SELECT state FROM turn_lifecycle WHERE agent_id = ?1 AND turn_id = ?2 LIMIT 1",
                params![agent_id, tid],
                |r| r.get(0),
            )
            .optional()?;
        if existing_state.is_some() {
            return Ok(false);
        }
        let status_json: Option<String> = conn
            .query_row(
                "SELECT status_json FROM agents WHERE agent_id = ?1 LIMIT 1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        let active_state = status_json
            .and_then(|raw| serde_json::from_str::<AgentStatus>(&raw).ok())
            .and_then(|status| match status {
                AgentStatus::Running { turn_id }
                | AgentStatus::AutonomousWakeup { turn_id, .. }
                    if turn_id.trim() == tid =>
                {
                    Some("running")
                }
                AgentStatus::AwaitingPermission { turn_id, .. } if turn_id.trim() == tid => {
                    Some("awaiting_permission")
                }
                _ => None,
            });
        let Some(state) = active_state else {
            return Ok(false);
        };
        let now_ms = Utc::now().timestamp_millis();
        let inserted = conn.execute(
            "INSERT INTO turn_lifecycle (
                 agent_id, turn_id, shim_generation_id, provider_turn_id, state,
                 started_at_ms, started_shim_seq, foreground_since_ms,
                 ended_at_ms, ended_shim_seq, end_reason
             )
             VALUES (?1, ?2, '', ?3, ?4, ?5, 0, ?5, NULL, NULL, NULL)
             ON CONFLICT(agent_id, turn_id) DO UPDATE SET
                 provider_turn_id = excluded.provider_turn_id
             WHERE turn_lifecycle.state != 'ended'",
            params![agent_id, tid, pid, state, now_ms],
        )?;
        Ok(inserted > 0)
    }

    pub fn get_turn_provider_turn_id(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let tid = turn_id.trim();
        if tid.is_empty() {
            return Ok(None);
        }
        let conn = self.read_conn()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT provider_turn_id
                 FROM turn_lifecycle
                 WHERE agent_id = ?1 AND turn_id = ?2 AND state != 'ended' AND provider_turn_id != ''
                 LIMIT 1",
                params![agent_id, tid],
                |r| r.get(0),
            )
            .optional()?;
        Ok(raw.filter(|s| !s.trim().is_empty()))
    }

    pub fn clear_turn_provider_turn_id(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        let tid = turn_id.trim();
        if tid.is_empty() {
            return Ok(false);
        }
        let conn = self.write_conn()?;
        let updated = conn.execute(
            "UPDATE turn_lifecycle
             SET provider_turn_id = ''
             WHERE agent_id = ?1 AND turn_id = ?2",
            params![agent_id, tid],
        )?;
        Ok(updated > 0)
    }

    pub fn upsert_workspace(&self, ws: &WorkspaceSummary) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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

    pub fn get_workspace(
        &self,
        workspace_id: &str,
    ) -> Result<Option<WorkspaceSummary>, StoreError> {
        let conn = self.read_conn()?;
        let sql = format!(
            "SELECT {} FROM workspaces WHERE workspace_id = ?1",
            WORKSPACE_SELECT_COLS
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
            WORKSPACE_SELECT_COLS
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map([], map_workspace_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn rename_workspace(&self, workspace_id: &str, title: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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
        let conn = self.write_conn()?;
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
        let conn = self.write_conn()?;
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE workspaces SET archived_at = ?1, updated_at = ?1 WHERE workspace_id = ?2",
            params![now, workspace_id],
        )?;
        Ok(())
    }

    pub fn unarchive_workspace(&self, workspace_id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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

    pub fn upsert_terminal(&self, term: &TerminalSummary) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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
        let conn = self.write_conn()?;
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
        foreground_phase: None,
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
        AgentStatus::Running { turn_id } | AgentStatus::AutonomousWakeup { turn_id, .. } => {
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
        | AgentStatus::Waiting { .. } => {
            let reason = match status {
                AgentStatus::Idle => "idle",
                AgentStatus::Closed => "closed",
                AgentStatus::Error { .. } => "error",
                AgentStatus::Waiting { .. } => "background_waiting",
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
