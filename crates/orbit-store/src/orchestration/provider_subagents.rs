//! Provider-native subagent descriptors and launch reconciliation.

mod events;

#[cfg(test)]
mod tests;

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{
    ProviderSubagentDescriptor, ProviderSubagentStatus, TimelinePayload, ToolCallDetail,
    ToolCallStatus,
};
use rusqlite::params;

use crate::{OrbitStore, StoreError, parse_ts};

impl OrbitStore {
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
        let mut conn = self.write_conn()?;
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
        Self::load_provider_subagents(&conn, parent_agent_id)
    }

    fn load_provider_subagents(
        conn: &rusqlite::Connection,
        parent_agent_id: &str,
    ) -> Result<Vec<ProviderSubagentDescriptor>, StoreError> {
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
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut running_rows = Self::load_provider_subagents(&tx, parent_agent_id)?;
        running_rows.retain(|desc| desc.status == ProviderSubagentStatus::Running);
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
        let mut conn = self.write_conn()?;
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
}
