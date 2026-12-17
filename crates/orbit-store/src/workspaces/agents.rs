//! Persistent agent records, list filters, lifecycle and session handoff.

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use orbit_protocol::{AgentStatus, AgentSummary, AttentionState};
use rusqlite::{OptionalExtension, TransactionBehavior, params};

use super::{
    AGENT_SELECT_COLS, advance_agent_human_prompt_at_conn, load_foreground_started_at_ms_conn,
    map_agent_row, sync_turn_lifecycle_for_status_in_tx,
};
use crate::{
    OrbitStore, StoreError, load_queued_prompts_for_agent, max_opt_utc, parse_ts_opt,
    permission_rules, search,
};

impl OrbitStore {
    pub fn upsert_agent(
        &self,
        agent: &AgentSummary,
        persistence_ref: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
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
        let mut conn = self.write_conn()?;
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
        let conn = self.write_conn()?;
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

    pub fn list_agents(&self, workspace_id: Option<&str>) -> Result<Vec<AgentSummary>, StoreError> {
        self.list_agents_filtered(workspace_id, false, false, None)
    }

    pub fn list_agents_filtered(
        &self,
        workspace_id: Option<&str>,
        include_archived: bool,
        include_background: bool,
        parent_agent_id: Option<&str>,
    ) -> Result<Vec<AgentSummary>, StoreError> {
        let conn = self.read_conn()?;
        let mut clauses = Vec::new();
        let mut bound = Vec::new();
        if let Some(ws) = workspace_id {
            bound.push(ws);
            clauses.push("workspace_id = ?");
        }
        if let Some(parent) = parent_agent_id {
            bound.push(parent);
            clauses.push("parent_agent_id = ?");
        }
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
            "SELECT {} FROM agents {where_sql} ORDER BY updated_at DESC",
            AGENT_SELECT_COLS
        );
        let mut stmt = conn.prepare(&sql)?;
        let mut rows = stmt
            .query_map(rusqlite::params_from_iter(bound), map_agent_row)?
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

    pub fn set_agent_extra_dirs(
        &self,
        agent_id: &str,
        extra_dirs: &[String],
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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

    pub fn archive_agent_soft(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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
        // A retry may still need to close the runtime, but must keep the original attention.
        conn.execute(
            "UPDATE agents
             SET archived_at = ?1, status_json = ?2, attention_state = 'none',
                 labels_json = CASE WHEN archived_at IS NULL THEN ?3 ELSE labels_json END,
                 updated_at = ?1
             WHERE agent_id = ?4",
            params![now, normalized_status, next_labels_json, agent_id],
        )?;
        let _ = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        );
        let _ = sync_turn_lifecycle_for_status_in_tx(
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
        let conn = self.write_conn()?;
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
            "UPDATE agents SET archived_at = NULL, attention_state = ?1, labels_json = ?2, updated_at = ?3
             WHERE agent_id = ?4 AND archived_at IS NOT NULL",
            params![restored_attention, next_labels_json, Utc::now().to_rfc3339(), agent_id],
        )?;
        Ok(())
    }

    pub fn detach_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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

    pub fn set_agent_attention(
        &self,
        agent_id: &str,
        attention: AttentionState,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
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
        let conn = self.write_conn()?;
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
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let now = Utc::now();
        let status_json = serde_json::to_string(status)?;
        tx.execute(
            "UPDATE agents SET status_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![status_json, now.to_rfc3339(), agent_id],
        )?;
        sync_turn_lifecycle_for_status_in_tx(&tx, agent_id, status, now.timestamp_millis(), 0, "")?;
        tx.commit()?;
        Ok(())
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
        self.update_agent_status(agent_id, status)?;
        self.get_agent(agent_id)
    }

    pub fn clear_context_for_handoff(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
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
        let conn = self.write_conn()?;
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
        self.update_agent_account_slot_with_options(
            agent_id,
            slot_id,
            generation,
            clear_persistence_ref,
            false,
            false,
        )
    }

    /// Update an existing agent's active account slot and monotonic generation in `labels_json`
    /// with optional `updated_at` preservation (for silent cold-thread host switches) and
    /// stale `AgentStatus::Error` recovery (resetting to `Idle` once credentials are replaced).
    pub fn update_agent_account_slot_with_options(
        &self,
        agent_id: &str,
        slot_id: &str,
        generation: u64,
        clear_persistence_ref: bool,
        preserve_updated_at: bool,
        clear_error_status: bool,
    ) -> Result<Option<AgentSummary>, StoreError> {
        {
            let mut conn = self.write_conn()?;
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let existing: Option<(String, String, String)> = tx
                .query_row(
                    "SELECT labels_json, status_json, attention_state FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            let Some((raw_labels, raw_status, raw_attention)) = existing else {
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
            let should_clear_error = clear_error_status
                && serde_json::from_str::<AgentStatus>(&raw_status)
                    .is_ok_and(|st| matches!(st, AgentStatus::Error { .. }));
            let next_status_json = if should_clear_error {
                serde_json::to_string(&AgentStatus::Idle)?
            } else {
                raw_status
            };
            let next_attention = if should_clear_error && raw_attention == "error" {
                "none".to_string()
            } else {
                raw_attention
            };
            let now = Utc::now().to_rfc3339();
            match (clear_persistence_ref, preserve_updated_at) {
                (true, true) => {
                    tx.execute(
                        "UPDATE agents
                         SET labels_json = ?1, persistence_ref = NULL, status_json = ?2, attention_state = ?3
                         WHERE agent_id = ?4",
                        params![next_labels_json, next_status_json, next_attention, agent_id],
                    )?;
                }
                (true, false) => {
                    tx.execute(
                        "UPDATE agents
                         SET labels_json = ?1, persistence_ref = NULL, status_json = ?2, attention_state = ?3, updated_at = ?4
                         WHERE agent_id = ?5",
                        params![next_labels_json, next_status_json, next_attention, now, agent_id],
                    )?;
                }
                (false, true) => {
                    tx.execute(
                        "UPDATE agents
                         SET labels_json = ?1, status_json = ?2, attention_state = ?3
                         WHERE agent_id = ?4",
                        params![next_labels_json, next_status_json, next_attention, agent_id],
                    )?;
                }
                (false, false) => {
                    tx.execute(
                        "UPDATE agents
                         SET labels_json = ?1, status_json = ?2, attention_state = ?3, updated_at = ?4
                         WHERE agent_id = ?5",
                        params![next_labels_json, next_status_json, next_attention, now, agent_id],
                    )?;
                }
            }
            tx.commit()?;
        }
        self.get_agent(agent_id)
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

    pub fn delete_agent(&self, agent_id: &str) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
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
            "DELETE FROM agent_field_versions WHERE agent_id = ?1",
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
        // Provider timelines can precede their descriptor and have no cascading foreign key.
        tx.execute(
            "DELETE FROM provider_subagent_events WHERE parent_agent_id = ?1",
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
}
