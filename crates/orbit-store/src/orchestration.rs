//! Orchestration persistence layer inside `OrbitStore` (SQLite WAL):
//! - Durable finish subscriptions (cross-restart & cross-host)
//! - Host-scoped Agent Profiles
//! - Unified Cron Schedules & Heartbeats + Run Logs
//! - Daemon-to-Daemon Connected Hosts registry
//! - Idempotency request receipts
//! - Provider-native subagent descriptors & read-only timelines

mod finish_subscriptions;
mod mesh;
mod profiles;
mod receipts;
mod schedules;
mod schema;

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{
    ProviderSubagentDescriptor, ProviderSubagentEvent, ProviderSubagentStatus, TimelinePayload,
    ToolCallDetail, ToolCallStatus,
};
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError, parse_ts};

pub use finish_subscriptions::StoredFinishSubscription;
pub use mesh::{DEFAULT_MESH_ID, StoredConnectedHost, StoredMeshToken};
pub use receipts::ReceiptOutcome;
pub(crate) use schema::migrate_orchestration_schema;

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

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::{
        AgentStatus, AgentSummary, AttentionState, ProviderKind, SessionMode, WorkspaceSetupStatus,
        WorkspaceSummary,
    };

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
}
