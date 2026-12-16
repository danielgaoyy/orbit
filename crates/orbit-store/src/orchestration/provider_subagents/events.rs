//! Provider timeline writes, replay checkpoints and incremental catchup.

use chrono::Utc;
use orbit_protocol::{ProviderSubagentEvent, ProviderSubagentPageCursor, TimelinePayload};
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError, parse_ts};

impl OrbitStore {
    pub fn has_provider_subagent_events(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM provider_subagent_events
                           WHERE parent_agent_id = ?1 AND subagent_id = ?2)",
            params![parent_agent_id, subagent_id],
            |row| row.get(0),
        )?)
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
        self.append_provider_subagent_event_upsert_inner(
            parent_agent_id,
            subagent_id,
            payload,
            dedupe_key_override,
            None,
        )?
        .ok_or_else(|| {
            StoreError::InvalidArgument(
                "uncheckpointed provider subagent timeline append returned None".into(),
            )
        })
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
        self.append_provider_subagent_event_upsert_inner(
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
        )
    }

    fn append_provider_subagent_event_upsert_inner(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        dedupe_key_override: Option<&str>,
        replay_cp: Option<(&str, &str, u64, u64)>,
    ) -> Result<Option<(ProviderSubagentEvent, bool)>, StoreError> {
        let mut conn = self.write_conn()?;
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
            return Ok(None);
        }

        // Replays can advance the checkpoint even when they leave the event unchanged.
        let result = Self::write_provider_subagent_event_in_tx(
            &tx,
            parent_agent_id,
            subagent_id,
            payload,
            dedupe_key_override,
        )?;
        Self::upsert_replay_checkpoint_in_tx(&tx, parent_agent_id, replay_cp)?;
        tx.commit()?;
        Ok(Some(result))
    }

    fn write_provider_subagent_event_in_tx(
        tx: &rusqlite::Transaction<'_>,
        parent_agent_id: &str,
        subagent_id: &str,
        payload: TimelinePayload,
        dedupe_key_override: Option<&str>,
    ) -> Result<(ProviderSubagentEvent, bool), StoreError> {
        let event = |seq: i64, timestamp, payload| ProviderSubagentEvent {
            seq: seq as u64,
            parent_agent_id: parent_agent_id.to_string(),
            subagent_id: subagent_id.to_string(),
            timestamp,
            payload,
        };
        let payload_json = serde_json::to_string(&payload)?;
        let dedupe_key = dedupe_key_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| provider_subagent_dedupe_key(&payload));

        let existing: Option<(i64, String, String)> = if let Some(ref dkey) = dedupe_key {
            tx.query_row(
                "SELECT seq, payload_json, timestamp
                     FROM provider_subagent_events
                     WHERE parent_agent_id = ?1 AND subagent_id = ?2 AND dedupe_key = ?3
                     LIMIT 1",
                params![parent_agent_id, subagent_id, dkey],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
        } else if matches!(payload, TimelinePayload::Notice { .. }) {
            // Only adjacent unkeyed notices may belong to the same retry burst.
            tx.query_row(
                "SELECT seq, payload_json, timestamp
                     FROM provider_subagent_events
                     WHERE parent_agent_id = ?1 AND subagent_id = ?2
                     ORDER BY seq DESC
                     LIMIT 1",
                params![parent_agent_id, subagent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
        } else {
            None
        };

        if let Some((seq, json, timestamp)) = existing {
            let timestamp = parse_ts(&timestamp);
            if json == payload_json {
                return Ok((event(seq, timestamp, payload), false));
            }
            let previous = serde_json::from_str::<TimelinePayload>(&json).ok();
            if dedupe_key.is_some()
                || previous
                    .as_ref()
                    .is_some_and(|old| is_retry_notice_pair(old, &payload))
            {
                if let Some(old) = previous
                    && should_ignore_provider_subagent_downgrade(&old, &payload)
                {
                    return Ok((event(seq, timestamp, old), false));
                }
                tx.execute(
                    "UPDATE provider_subagent_events SET payload_json = ?1, updated_seq = ?2 WHERE seq = ?3",
                    params![payload_json, next_updated_seq(tx)?, seq],
                )?;
                return Ok((event(seq, timestamp, payload), true));
            }
        } else if let Some(ref dkey) = dedupe_key {
            // Pre-upgrade replay guard: if an upgraded daemon replays an earlier transcript step
            // (`notice:error_burst:<N>` / `notice:compaction:<N>` / `notice:step:<N>`) against a
            // pre-existing subagent that already persisted legacy `notice:{level}:{message}` rows
            // AND already advanced past step `N`, do not append out-of-order rows at the tail.
            if let Some(notice_step) = extract_scoped_notice_step(dkey)
                && let Some((legacy_seq, legacy_ts)) = find_pre_upgrade_replayed_notice_in_tx(
                    tx,
                    parent_agent_id,
                    subagent_id,
                    notice_step,
                )?
            {
                return Ok((event(legacy_seq, parse_ts(&legacy_ts), payload), false));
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
                    return Ok((event(legacy_seq, parse_ts(&legacy_ts), payload), false));
                }
            }
        }
        let next_updated_seq = next_updated_seq(tx)?;
        let now = Utc::now();
        tx.execute(
            "INSERT INTO provider_subagent_events
                (parent_agent_id, subagent_id, timestamp, payload_json, dedupe_key, updated_seq)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                parent_agent_id,
                subagent_id,
                now.to_rfc3339(),
                payload_json,
                dedupe_key.as_deref(),
                next_updated_seq
            ],
        )?;
        let seq = tx.last_insert_rowid();
        if seq > next_updated_seq {
            tx.execute(
                "UPDATE provider_subagent_events SET updated_seq = ?1 WHERE seq = ?2",
                params![seq, seq],
            )?;
        }
        Ok((event(seq, now, payload), true))
    }

    pub fn fetch_provider_subagent_events_since(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        since_seq: u64,
        limit: usize,
    ) -> Result<(Vec<ProviderSubagentEvent>, bool), StoreError> {
        self.fetch_provider_subagent_page(
            parent_agent_id,
            subagent_id,
            ProviderSubagentPageCursor {
                since_seq,
                after_seq: 0,
            },
            limit,
        )
    }

    pub fn fetch_provider_subagent_page(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
        page: ProviderSubagentPageCursor,
        limit: usize,
    ) -> Result<(Vec<ProviderSubagentEvent>, bool), StoreError> {
        let conn = self.read_conn()?;
        // Read in index order until we have one *decodable* event beyond the page.
        // Older binaries can encounter payload variants written by a newer daemon.
        let mut stmt = conn.prepare(
            "SELECT seq, timestamp, payload_json
             FROM provider_subagent_events
             WHERE parent_agent_id = ?1
               AND subagent_id = ?2
               AND COALESCE(updated_seq, seq) > ?3
               AND seq > ?4
             ORDER BY seq ASC",
        )?;
        let mut rows = stmt.query(params![
            parent_agent_id,
            subagent_id,
            page.since_seq,
            page.after_seq
        ])?;
        let mut events = Vec::new();
        while let Some(row) = rows.next()? {
            let raw: String = row.get(2)?;
            let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw) else {
                continue;
            };
            if events.len() == limit {
                return Ok((events, true));
            }
            events.push(ProviderSubagentEvent {
                seq: row.get::<_, i64>(0)? as u64,
                parent_agent_id: parent_agent_id.to_owned(),
                subagent_id: subagent_id.to_owned(),
                timestamp: parse_ts(&row.get::<_, String>(1)?),
                payload,
            });
        }
        Ok((events, false))
    }
}

fn next_updated_seq(tx: &rusqlite::Transaction<'_>) -> Result<i64, StoreError> {
    let (max_seq, max_upd): (i64, i64) = tx.query_row(
        "SELECT
             COALESCE((SELECT MAX(seq) FROM provider_subagent_events), 0),
             COALESCE((SELECT MAX(updated_seq) FROM provider_subagent_events), 0)",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(max_seq.max(max_upd).saturating_add(1))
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
