//! Scheduled tasks, per-agent heartbeats and the history of individual runs.

use std::collections::HashSet;

use chrono::Utc;
use orbit_protocol::{
    MeshScope, ScheduleKind, ScheduleRunRecord, ScheduleRunStatus, ScheduleSpec, ScheduleStatus,
    ScheduleTarget,
};
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError, parse_ts};

/// Maximum completed/terminal (`status != 'running'`) run history rows retained per schedule.
/// In-flight `running` rows are never pruned so long-running jobs with many busy-skips always
/// retain their row for [`OrbitStore::finish_schedule_run`].
pub const MAX_TERMINAL_RUNS_PER_SCHEDULE: usize = 200;

#[cfg(test)]
mod tests;

const SELECT_SCHEDULE: &str =
    "SELECT schedule_id, kind, name, cron_expr, timezone, prompt, status, target_json,
            max_runs, run_count, expires_at, last_run_at, next_run_at,
            created_by_agent, created_at, updated_at, mesh_scope_json
     FROM schedules";

fn parse_schedule_target(json: &str) -> ScheduleTarget {
    serde_json::from_str(json).unwrap_or_else(|_| ScheduleTarget::ExistingAgent {
        agent_id: String::new(),
    })
}

fn targets_agent(json: &str, agent_id: &str) -> bool {
    matches!(parse_schedule_target(json), ScheduleTarget::ExistingAgent { agent_id: id } if id == agent_id)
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
    let target = parse_schedule_target(&target_s);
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

fn prune_excess_terminal_schedule_runs(
    tx: &rusqlite::Transaction<'_>,
    schedule_id: &str,
) -> Result<(), StoreError> {
    // Enforce per-schedule terminal history retention atomically inside the caller's transaction:
    // - Always preserve all in-flight `running` rows.
    // - Retain the most recently completed terminal runs (`finished_at`, falling back to
    //   `started_at`) so a long-running job that just finished is never immediately evicted by
    //   busy-skips recorded while it was running; break equal-timestamp ties stably by `rowid`.
    tx.execute(
        "DELETE FROM schedule_runs
         WHERE schedule_id = ?1
           AND status != 'running'
           AND rowid NOT IN (
               SELECT rowid FROM schedule_runs
               WHERE schedule_id = ?1
                 AND status != 'running'
               ORDER BY COALESCE(julianday(COALESCE(finished_at, started_at)), 0.0) DESC,
                        COALESCE(finished_at, started_at) DESC,
                        rowid DESC
               LIMIT ?2
           )",
        params![schedule_id, MAX_TERMINAL_RUNS_PER_SCHEDULE as i64],
    )?;
    Ok(())
}

impl OrbitStore {
    pub fn upsert_schedule(&self, sched: &ScheduleSpec) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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
            &format!("{SELECT_SCHEDULE} WHERE schedule_id = ?1"),
            params![schedule_id],
            map_schedule_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_schedules(&self, include_completed: bool) -> Result<Vec<ScheduleSpec>, StoreError> {
        let conn = self.read_conn()?;
        let sql = if include_completed {
            format!("{SELECT_SCHEDULE} ORDER BY created_at DESC")
        } else {
            format!("{SELECT_SCHEDULE} WHERE status != 'completed' ORDER BY created_at DESC")
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map([], map_schedule_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn delete_schedule(&self, schedule_id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM schedules WHERE schedule_id = ?1",
            params![schedule_id],
        )?;
        Ok(())
    }

    pub fn delete_heartbeats_for_agent(&self, agent_id: &str) -> Result<Vec<String>, StoreError> {
        let mut conn = self.write_conn()?;
        // Keep the target check and removal together. Callers broadcast only the returned IDs.
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut removed = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT schedule_id, target_json FROM schedules
                 WHERE kind = 'heartbeat' ORDER BY created_at DESC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                if targets_agent(&row.get::<_, String>(1)?, agent_id) {
                    removed.push(row.get::<_, String>(0)?);
                }
            }
        }
        if !removed.is_empty() {
            let mut delete = tx.prepare("DELETE FROM schedules WHERE schedule_id = ?1")?;
            for id in &removed {
                delete.execute([id])?;
            }
        }
        tx.commit()?;
        Ok(removed)
    }

    pub fn has_active_heartbeats_for_agent(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        // Match map_schedule_row's fallback for unknown status values in older databases.
        let mut stmt = conn.prepare(
            "SELECT target_json FROM schedules
             WHERE kind = 'heartbeat' AND status NOT IN ('paused', 'completed')",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            if targets_agent(&row.get::<_, String>(0)?, agent_id) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Return the set of all `agent_id`s currently targeted by active heartbeats in a single query.
    /// Preserves the legacy status predicate (`status NOT IN ('paused', 'completed')`).
    pub fn list_active_heartbeat_agent_ids(&self) -> Result<HashSet<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT target_json FROM schedules
             WHERE kind = 'heartbeat' AND status NOT IN ('paused', 'completed')",
        )?;
        let mut rows = stmt.query([])?;
        let mut ids = HashSet::new();
        while let Some(row) = rows.next()? {
            if let ScheduleTarget::ExistingAgent { agent_id } =
                parse_schedule_target(&row.get::<_, String>(0)?)
                && !agent_id.is_empty()
            {
                ids.insert(agent_id);
            }
        }
        Ok(ids)
    }

    pub fn insert_schedule_run(&self, run: &ScheduleRunRecord) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let status_str = schedule_run_status_str(run.status);
        tx.execute(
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
        prune_excess_terminal_schedule_runs(&tx, &run.schedule_id)?;
        tx.commit()?;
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
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let status_str = schedule_run_status_str(status);
        let schedule_id: Option<String> = tx
            .query_row(
                "SELECT schedule_id FROM schedule_runs WHERE run_id = ?1",
                params![run_id],
                |r| r.get(0),
            )
            .optional()?;
        tx.execute(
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
        if status != ScheduleRunStatus::Running
            && let Some(ref sid) = schedule_id
        {
            prune_excess_terminal_schedule_runs(&tx, sid)?;
        }
        tx.commit()?;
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
}
