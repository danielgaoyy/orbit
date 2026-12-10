//! Queued follow-up prompts, two-phase pending prompt dispatches, and driver deferred prompts.

use chrono::{DateTime, Utc};
use orbit_protocol::{PromptBadge, QueuedPromptView, TimelineEvent, TimelinePayload};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::collections::HashMap;

use crate::{
    OrbitStore, REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP, StoreError,
    advance_agent_human_prompt_at_conn, find_user_prompt_by_message_id_conn, parse_ts, search,
};

/// Full daemon-persisted queued follow-up prompt (including full wire prompt for offline drain).
#[derive(Debug, Clone)]
pub struct StoredQueuedPrompt {
    pub queue_id: String,
    pub agent_id: String,
    pub sort_order: i64,
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<PromptBadge>,
    pub created_at: DateTime<Utc>,
}

/// Result of an atomic protective queued-prompt commit (`commit_protective_queued_prompt_atomic`).
#[derive(Debug, Clone)]
pub enum ProtectiveQueueCommitOutcome {
    QueueItemMissing,
    DuplicatePrompt,
    Committed(Box<TimelineEvent>),
}

/// Parameters for `OrbitStore::commit_protective_queued_prompt_atomic`.
#[derive(Debug, Clone)]
pub struct ProtectiveQueueCommitRequest<'a> {
    pub agent_id: &'a str,
    pub queue_id: &'a str,
    pub turn_id: &'a str,
    pub message_id: &'a str,
    pub visible_text: &'a str,
    pub badges: Vec<PromptBadge>,
    pub tree_oid: Option<&'a str>,
}

/// Persisted two-phase prompt dispatch record in `pending_prompt_dispatches` (R6-01 / R6-02 / R8-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredPendingPromptDispatch {
    pub agent_id: String,
    pub message_id: String,
    pub queue_id: Option<String>,
    pub turn_id: String,
    pub visible_text: String,
    pub badges: Vec<PromptBadge>,
    pub tree_oid: Option<String>,
    pub state: String,
    /// Surviving shim generation token active when Phase A prepared this intent, so live retry
    /// reconciliation (`R17-03`) only probes the exact same shim generation.
    pub shim_generation_id: String,
    /// Physical `shim_instance_id` of the surviving shim process active when Phase A prepared this
    /// intent, so a freshly spawned shim process can NEVER use its empty ledger to cancel this row
    /// (`R27-03`).
    pub shim_instance_id: String,
    /// Consumer-confirmed shim cursor sequence at the moment Phase A prepared this intent, used
    /// with `AttachAck.evicted_through_seq` to distinguish provably unsent vs truncated (R17-02).
    pub prepared_at_shim_seq: u64,
    /// `true` when this row already existed prior to the current Phase A claim; `false` when
    /// freshly inserted by the current call (R7-03 / R8-01).
    pub already_existed: bool,
}

impl StoredPendingPromptDispatch {
    /// Returns true ONLY when durable post-send delivery evidence (`'delivered'` or legacy
    /// post-send `'sent'`) was persisted after Phase B receiver acknowledgment succeeded. Pre-send
    /// states (`'prepared'` and legacy dev-build `'pending'` / `'dispatched'`) return `false` so
    /// recovery NEVER commits a visible `UserPrompt` without delivery proof (R8-01 / N8-01 / R10-01).
    pub fn is_delivered(&self) -> bool {
        matches!(self.state.as_str(), "delivered" | "sent")
    }
}

/// Durable provider-deferred prompt persisted in `driver_deferred_prompts` when a driver accepts
/// a busy `Steer`/`Queue`/`Interrupt` prompt into its internal in-memory queue (`pending_human_steers`,
/// `pending_prompts`, or `pending_interrupt_replacement`) before the upstream peer has received it.
/// Cleared strictly when `DriverEvent::TurnActivated` confirms actual peer delivery (R15-01).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredDriverDeferredPrompt {
    pub agent_id: String,
    pub message_id: String,
    pub turn_id: String,
    /// `"interrupt_replacement"` | `"human_steer"` | `"queue"`
    pub priority_kind: String,
    pub prompt_text: String,
    pub origin_json: String,
    pub behavior_json: String,
    pub message_ids: Vec<String>,
    pub seq_order: i64,
    pub created_at: String,
}

impl OrbitStore {
    pub fn enqueue_agent_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
        wire_prompt: &str,
        display_prompt: &str,
        badges: &[PromptBadge],
    ) -> Result<QueuedPromptView, StoreError> {
        self.enqueue_agent_prompt_with_human_flag(
            agent_id,
            queue_id,
            wire_prompt,
            display_prompt,
            badges,
            true,
        )
    }
    pub fn enqueue_agent_prompt_with_human_flag(
        &self,
        agent_id: &str,
        queue_id: &str,
        wire_prompt: &str,
        display_prompt: &str,
        badges: &[PromptBadge],
        record_human_prompt: bool,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Never let a client-supplied `queue_id` collide with and overwrite another agent's row,
        // and treat retrying the same `(agent_id, queue_id)` as idempotent without re-advancing
        // `last_human_prompt_at`.
        let existing_row: Option<(String, String, String, String)> = tx
            .query_row(
                "SELECT agent_id, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE queue_id = ?1",
                params![queue_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        if let Some((owner, existing_display, existing_badges_json, existing_created_at)) =
            &existing_row
            && owner == agent_id
        {
            let existing_badges: Vec<PromptBadge> =
                serde_json::from_str(existing_badges_json).unwrap_or_default();
            tx.commit()?;
            return Ok(QueuedPromptView {
                queue_id: queue_id.to_string(),
                display_text: existing_display.clone(),
                badges: existing_badges,
                created_at: parse_ts(existing_created_at),
            });
        }
        // If this `queue_id` was already drained/dispatched and persisted as a `UserPrompt`
        // (with `message_id == queue_id` or PR-3's `u_q_<queue_id>`), treat late client retries
        // as an idempotent no-op so we neither re-enqueue a duplicate turn nor re-advance
        // `last_human_prompt_at`.
        let existing_dispatched =
            match find_user_prompt_by_message_id_conn(&tx, agent_id, queue_id)? {
                Some(found) => Some(found),
                None if !queue_id.starts_with("u_q_") => {
                    find_user_prompt_by_message_id_conn(&tx, agent_id, &format!("u_q_{queue_id}"))?
                }
                None => None,
            };
        if let Some((_turn_id, existing_text, existing_badges, existing_ts)) = existing_dispatched {
            tx.commit()?;
            return Ok(QueuedPromptView {
                queue_id: queue_id.to_string(),
                display_text: existing_text,
                badges: existing_badges,
                created_at: existing_ts,
            });
        }
        let next_order: i64 = tx.query_row(
            "SELECT COALESCE(MAX(sort_order), 0) + 1 FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let now = Utc::now();
        let effective_qid = match existing_row {
            Some((owner, _, _, _)) if owner != agent_id => {
                format!(
                    "{agent_id}_{queue_id}_{}",
                    now.timestamp_nanos_opt().unwrap_or(0)
                )
            }
            _ => queue_id.to_string(),
        };
        let badges_json = serde_json::to_string(badges)?;
        tx.execute(
            "INSERT INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                effective_qid,
                agent_id,
                next_order,
                wire_prompt,
                display_prompt,
                badges_json,
                now.to_rfc3339(),
            ],
        )?;
        if record_human_prompt {
            advance_agent_human_prompt_at_conn(&tx, agent_id, now)?;
        }
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: effective_qid,
            display_text: display_prompt.to_string(),
            badges: badges.to_vec(),
            created_at: now,
        })
    }
    /// Re-insert a previously taken queued prompt at the front of `agent_id`'s FIFO queue
    /// (preserving its `queue_id`, `created_at`, and ordering ahead of later queued items).
    pub fn requeue_agent_prompt_front(
        &self,
        agent_id: &str,
        item: &StoredQueuedPrompt,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let min_order: Option<i64> = tx.query_row(
            "SELECT MIN(sort_order) FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
            |r| r.get(0),
        )?;
        let front_order = min_order.map_or(1, |m| m.saturating_sub(1));
        let badges_json = serde_json::to_string(&item.badges)?;
        tx.execute(
            "INSERT OR REPLACE INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                item.queue_id,
                agent_id,
                front_order,
                item.wire_prompt,
                item.display_prompt,
                badges_json,
                item.created_at.to_rfc3339(),
            ],
        )?;
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: item.queue_id.clone(),
            display_text: item.display_prompt.clone(),
            badges: item.badges.clone(),
            created_at: item.created_at,
        })
    }
    /// Restore a previously taken queued prompt at its exact original `sort_order` and
    /// `created_at`, preserving both FIFO position and idempotent `queue_id`.
    pub fn restore_queued_prompt(
        &self,
        agent_id: &str,
        item: &StoredQueuedPrompt,
    ) -> Result<QueuedPromptView, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing_owner: Option<String> = tx
            .query_row(
                "SELECT agent_id FROM agent_queued_prompts WHERE queue_id = ?1",
                params![item.queue_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(owner) = existing_owner
            && owner != agent_id
        {
            return Err(StoreError::InvalidArgument(format!(
                "queue_id `{}` belongs to another agent",
                item.queue_id
            )));
        }
        // If a concurrent reorder already reassigned another item onto `item.sort_order`,
        // shift existing items at or after `item.sort_order` up by 1 so `sort_order` values
        // remain strictly unique and `item` restores cleanly at its original slot without
        // colliding or drifting to the tail (R3-04).
        let collision: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM agent_queued_prompts
                WHERE agent_id = ?1 AND sort_order = ?2 AND queue_id != ?3
            )",
            params![agent_id, item.sort_order, item.queue_id],
            |r| r.get::<_, i64>(0),
        )? != 0;
        if collision {
            tx.execute(
                "UPDATE agent_queued_prompts
                 SET sort_order = sort_order + 1
                 WHERE agent_id = ?1 AND sort_order >= ?2 AND queue_id != ?3",
                params![agent_id, item.sort_order, item.queue_id],
            )?;
        }
        let badges_json = serde_json::to_string(&item.badges)?;
        tx.execute(
            "INSERT OR REPLACE INTO agent_queued_prompts
             (queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                item.queue_id,
                agent_id,
                item.sort_order,
                item.wire_prompt,
                item.display_prompt,
                badges_json,
                item.created_at.to_rfc3339(),
            ],
        )?;
        tx.commit()?;
        Ok(QueuedPromptView {
            queue_id: item.queue_id.clone(),
            display_text: item.display_prompt.clone(),
            badges: item.badges.clone(),
            created_at: item.created_at,
        })
    }
    pub fn remove_queued_prompt(&self, agent_id: &str, queue_id: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )?;
        Ok(affected > 0)
    }
    pub fn peek_queued_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let conn = self.read_conn()?;
        let item = conn
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        Ok(item)
    }
    pub fn take_queued_prompt(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let item = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        if item.is_some() {
            tx.execute(
                "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
            )?;
        }
        tx.commit()?;
        Ok(item)
    }
    /// Read-only peek of the next FIFO queued prompt for `agent_id` without deleting it.
    /// Used by cancellable async ingestion paths so aborting mid-await never loses a queued prompt.
    pub fn peek_next_queued_prompt(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
             FROM agent_queued_prompts
             WHERE agent_id = ?1
             ORDER BY sort_order ASC, rowid ASC
             LIMIT 1",
            params![agent_id],
            map_stored_queued_prompt_row,
        )
        .optional()
        .map_err(Into::into)
    }
    pub fn pop_next_queued_prompt(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredQueuedPrompt>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let item = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1
                 ORDER BY sort_order ASC, rowid ASC
                 LIMIT 1",
                params![agent_id],
                map_stored_queued_prompt_row,
            )
            .optional()?;
        if let Some(ref found) = item {
            tx.execute(
                "DELETE FROM agent_queued_prompts WHERE queue_id = ?1",
                params![found.queue_id],
            )?;
        }
        tx.commit()?;
        Ok(item)
    }
    pub fn clear_queued_prompts(&self, agent_id: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        Ok(affected)
    }
    pub fn reorder_queued_prompts(
        &self,
        agent_id: &str,
        queue_ids: &[String],
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let current_ids: Vec<String> = {
            let mut stmt = tx.prepare(
                "SELECT queue_id FROM agent_queued_prompts
                 WHERE agent_id = ?1
                 ORDER BY sort_order ASC, rowid ASC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        if current_ids.len() < 2 {
            return Ok(false);
        }

        let current_set: std::collections::HashSet<&str> =
            current_ids.iter().map(String::as_str).collect();
        let mut next_order: Vec<String> = Vec::with_capacity(current_ids.len());
        let mut seen: std::collections::HashSet<&str> =
            std::collections::HashSet::with_capacity(current_ids.len());
        for qid in queue_ids {
            if current_set.contains(qid.as_str()) && seen.insert(qid.as_str()) {
                next_order.push(qid.clone());
            }
        }
        // Preserve any concurrently enqueued items not yet known to the caller at the tail.
        for qid in &current_ids {
            if seen.insert(qid.as_str()) {
                next_order.push(qid.clone());
            }
        }

        if next_order == current_ids {
            return Ok(false);
        }

        for (idx, qid) in next_order.iter().enumerate() {
            tx.execute(
                "UPDATE agent_queued_prompts SET sort_order = ?1 WHERE agent_id = ?2 AND queue_id = ?3",
                params![(idx as i64) + 1, agent_id, qid],
            )?;
        }
        tx.commit()?;
        Ok(true)
    }
    /// Returns `true` if `agent_id` still has any unverified (`state NOT IN ('delivered', 'sent')`)
    /// row in `pending_prompt_dispatches` (R15-03).
    pub fn has_unverified_pending_prompt_dispatch(
        &self,
        agent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let exists: bool = conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM pending_prompt_dispatches
                WHERE agent_id = ?1 AND state NOT IN ('delivered', 'sent')
             )",
            params![agent_id],
            |r| r.get(0),
        )?;
        Ok(exists)
    }
    /// Returns ALL delivered-but-unfinalized prompt dispatch rows for `agent_id`
    /// (`state IN ('delivered', 'sent')`) ordered oldest-first so cold shim reattach can
    /// rehydrate EVERY pending spill buffer without overwriting a newer live turn (R15-03).
    pub fn list_delivered_pending_prompt_dispatches(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                    shim_generation_id, shim_instance_id, prepared_at_shim_seq
             FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND state IN ('delivered', 'sent')
             ORDER BY created_at ASC, rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let badges_json: String = r.get(4)?;
            let badges: Vec<PromptBadge> = serde_json::from_str(&badges_json).unwrap_or_default();
            Ok(StoredPendingPromptDispatch {
                agent_id: agent_id.to_string(),
                message_id: r.get(0)?,
                queue_id: r.get(1)?,
                turn_id: r.get(2)?,
                visible_text: r.get(3)?,
                badges,
                tree_oid: r.get(5)?,
                state: r.get(6)?,
                shim_generation_id: r.get(7)?,
                shim_instance_id: r.get(8)?,
                prepared_at_shim_seq: r.get::<_, i64>(9)?.max(0) as u64,
                already_existed: true,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Returns the newest delivered-but-unfinalized prompt dispatch row for `agent_id`
    /// (`state IN ('delivered', 'sent')`), used to rehydrate active-turn routing & spill buffers
    /// on cold shim reattach before replayed frames are ingested (R14-02).
    pub fn get_latest_delivered_pending_prompt_dispatch(
        &self,
        agent_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.read_conn()?;
        let row = conn
            .query_row(
                "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND state IN ('delivered', 'sent')
                 ORDER BY created_at DESC, rowid DESC
                 LIMIT 1",
                params![agent_id],
                |r| {
                    let badges_json: String = r.get(4)?;
                    let badges: Vec<PromptBadge> =
                        serde_json::from_str(&badges_json).unwrap_or_default();
                    Ok(StoredPendingPromptDispatch {
                        agent_id: agent_id.to_string(),
                        message_id: r.get(0)?,
                        queue_id: r.get(1)?,
                        turn_id: r.get(2)?,
                        visible_text: r.get(3)?,
                        badges,
                        tree_oid: r.get(5)?,
                        state: r.get(6)?,
                        shim_generation_id: r.get(7)?,
                        shim_instance_id: r.get(8)?,
                        prepared_at_shim_seq: r.get::<_, i64>(9)?.max(0) as u64,
                        already_existed: true,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }
    /// Persisted two-phase prompt dispatch intent stored in `pending_prompt_dispatches`
    /// (`state` = `'dispatched'` written ahead of Phase B `permit.send` and committed before
    /// sending, so post-send SQLite write failures + orchestrator restart never re-send)
    /// (R6-01 / R6-02 / R7-03).
    pub fn get_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.read_conn()?;
        let row = conn
            .query_row(
                "SELECT queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, i64>(8)?,
                    ))
                },
            )
            .optional()?;
        Ok(row.map(
            |(
                queue_id,
                turn_id,
                visible_text,
                badges_json,
                tree_oid,
                state,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq,
            )| {
                let badges: Vec<PromptBadge> =
                    serde_json::from_str(&badges_json).unwrap_or_default();
                StoredPendingPromptDispatch {
                    agent_id: agent_id.to_string(),
                    message_id: message_id.to_string(),
                    queue_id,
                    turn_id,
                    visible_text,
                    badges,
                    tree_oid,
                    state,
                    shim_generation_id,
                    shim_instance_id,
                    prepared_at_shim_seq: prepared_at_shim_seq.max(0) as u64,
                    already_existed: true,
                }
            },
        ))
    }
    /// Looks up any unfinalized `pending_prompt_dispatches` row associated with `(agent_id, queue_id)`
    /// (matching either the explicit `queue_id` column or the canonical `u_q_<queue_id>` message ID)
    /// so `remove_queued_user_prompt` never orphans an already-dispatched intent (R7-02).
    pub fn get_pending_prompt_dispatch_by_queue_id(
        &self,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<Option<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.read_conn()?;
        let stable_msg_id = format!("u_q_{queue_id}");
        let row = conn
            .query_row(
                "SELECT message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND (queue_id = ?2 OR message_id = ?3)
                 LIMIT 1",
                params![agent_id, queue_id, stable_msg_id],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, Option<String>>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, String>(8)?,
                        r.get::<_, i64>(9)?,
                    ))
                },
            )
            .optional()?;
        Ok(row.map(
            |(
                message_id,
                qid,
                turn_id,
                visible_text,
                badges_json,
                tree_oid,
                state,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq,
            )| {
                let badges: Vec<PromptBadge> =
                    serde_json::from_str(&badges_json).unwrap_or_default();
                StoredPendingPromptDispatch {
                    agent_id: agent_id.to_string(),
                    message_id,
                    queue_id: qid,
                    turn_id,
                    visible_text,
                    badges,
                    tree_oid,
                    state,
                    shim_generation_id,
                    shim_instance_id,
                    prepared_at_shim_seq: prepared_at_shim_seq.max(0) as u64,
                    already_existed: true,
                }
            },
        ))
    }
    /// Phase A of two-phase recoverable prompt dispatch (R5-03 / R5-07 / R6-01 / R6-02 / R8-01 / N8-01):
    /// atomically persists a pre-send `'prepared'` intent in `pending_prompt_dispatches`
    /// BEFORE Phase B `permit.send` without touching visible `timeline_events` or FTS5.
    ///
    /// - Fresh insert commits `state = 'prepared'` and returns `already_existed = false`.
    /// - After Phase B `permit.send` succeeds, the caller promotes the row to `'delivered'` via
    ///   `mark_pending_prompt_dispatch_delivered` so post-restart recovery has explicit receipt
    ///   evidence.
    /// - If `(agent_id, message_id)` ALREADY exists, returns the ORIGINAL `(turn_id, payload, state)`
    ///   with `already_existed = true` untouched so recovery can distinguish verified `'delivered'`
    ///   (finalize Phase C without re-sending), in-process `failed_before_send` (retry send once),
    ///   and uncertain post-restart `'prepared'` / legacy `'pending'` / `'dispatched'` (preserve
    ///   queue item and return a recoverable error without fabricating `UserPrompt`).
    pub fn record_pending_prompt_dispatch(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        self.record_pending_prompt_dispatch_with_shim_context(req, queue_id, "", 0)
    }
    /// Variant of [`Self::record_pending_prompt_dispatch`] that also persists the active shim
    /// generation token and current shim cursor sequence for safe live-shim retry reconciliation
    /// (R17-02 / R17-03).
    pub fn record_pending_prompt_dispatch_with_shim_context(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
        shim_generation_id: &str,
        prepared_at_shim_seq: u64,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        self.record_pending_prompt_dispatch_with_shim_identity(
            req,
            queue_id,
            shim_generation_id,
            "",
            prepared_at_shim_seq,
        )
    }
    /// Variant of [`Self::record_pending_prompt_dispatch_with_shim_context`] that also persists the
    /// physical `shim_instance_id` of the active shim process so a newly spawned shim process can
    /// NEVER use its empty ledger to cancel this intent (R27-03).
    pub fn record_pending_prompt_dispatch_with_shim_identity(
        &self,
        req: &ProtectiveQueueCommitRequest<'_>,
        queue_id: Option<&str>,
        shim_generation_id: &str,
        shim_instance_id: &str,
        prepared_at_shim_seq: u64,
    ) -> Result<StoredPendingPromptDispatch, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let existing = tx
            .query_row(
                "SELECT queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                        shim_generation_id, shim_instance_id, prepared_at_shim_seq
                 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![req.agent_id, req.message_id],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Option<String>>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                        r.get::<_, i64>(8)?,
                    ))
                },
            )
            .optional()?;
        if let Some((
            ex_qid,
            ex_tid,
            ex_text,
            ex_badges_json,
            ex_tree,
            ex_state,
            ex_sgen,
            ex_sinst,
            ex_pseq,
        )) = existing
        {
            tx.commit()?;
            let badges: Vec<PromptBadge> =
                serde_json::from_str(&ex_badges_json).unwrap_or_default();
            return Ok(StoredPendingPromptDispatch {
                agent_id: req.agent_id.to_string(),
                message_id: req.message_id.to_string(),
                queue_id: ex_qid,
                turn_id: ex_tid,
                visible_text: ex_text,
                badges,
                tree_oid: ex_tree,
                state: ex_state,
                shim_generation_id: ex_sgen,
                shim_instance_id: ex_sinst,
                prepared_at_shim_seq: ex_pseq.max(0) as u64,
                already_existed: true,
            });
        }
        let badges_json = serde_json::to_string(&req.badges)?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO pending_prompt_dispatches
             (agent_id, message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state, created_at, shim_generation_id, shim_instance_id, prepared_at_shim_seq)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'prepared', ?8, ?9, ?10, ?11)",
            params![
                req.agent_id,
                req.message_id,
                queue_id,
                req.turn_id,
                req.visible_text,
                badges_json,
                req.tree_oid,
                now_str,
                shim_generation_id,
                shim_instance_id,
                prepared_at_shim_seq as i64,
            ],
        )?;
        tx.commit()?;
        Ok(StoredPendingPromptDispatch {
            agent_id: req.agent_id.to_string(),
            message_id: req.message_id.to_string(),
            queue_id: queue_id.map(ToOwned::to_owned),
            turn_id: req.turn_id.to_string(),
            visible_text: req.visible_text.to_string(),
            badges: req.badges.clone(),
            tree_oid: req.tree_oid.map(ToOwned::to_owned),
            state: "prepared".to_string(),
            shim_generation_id: shim_generation_id.to_string(),
            shim_instance_id: shim_instance_id.to_string(),
            prepared_at_shim_seq,
            already_existed: false,
        })
    }
    /// Atomically promotes `pending_prompt_dispatches.state` to `'delivered'` AND persists any
    /// driver-deferred prompt (`driver_deferred_prompts`, preserving any `'activated'` tombstone)
    /// inside ONE SQLite transaction (R16-03). If either statement fails, the ENTIRE transaction
    /// rolls back so `pending_prompt_dispatches` NEVER advances to `'delivered'` without the
    /// matching `driver_deferred_prompts` row.
    pub fn mark_pending_prompt_dispatch_delivered_atomic(
        &self,
        agent_id: &str,
        message_id: &str,
        deferred_driver_prompt: Option<&StoredDriverDeferredPrompt>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        if let Some(deferred) = deferred_driver_prompt {
            Self::upsert_driver_deferred_prompt_in_tx(&tx, deferred)?;
        }
        tx.commit()?;
        Ok(())
    }
    /// Lists all unverified (`state NOT IN ('delivered', 'sent')`) `pending_prompt_dispatches`
    /// rows for `agent_id` in oldest-first order for authoritative surviving-shim reconciliation
    /// on cold reattach (R16-01 / R16-03).
    pub fn list_unverified_pending_prompt_dispatches(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredPendingPromptDispatch>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, message_id, queue_id, turn_id, visible_text, badges_json, tree_oid, state,
                    shim_generation_id, shim_instance_id, prepared_at_shim_seq
             FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND state NOT IN ('delivered', 'sent')
             ORDER BY rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let badges_json: String = r.get(5)?;
            let badges: Vec<PromptBadge> = serde_json::from_str(&badges_json).unwrap_or_default();
            Ok(StoredPendingPromptDispatch {
                agent_id: r.get(0)?,
                message_id: r.get(1)?,
                queue_id: r.get(2)?,
                turn_id: r.get(3)?,
                visible_text: r.get(4)?,
                badges,
                tree_oid: r.get(6)?,
                state: r.get(7)?,
                shim_generation_id: r.get(8)?,
                shim_instance_id: r.get(9)?,
                prepared_at_shim_seq: r.get::<_, i64>(10)?.max(0) as u64,
                already_existed: true,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Durably promotes a `'prepared'` `pending_prompt_dispatches` row to `'delivered'` right
    /// after Phase B `permit.send` succeeds, providing explicit receipt evidence for post-restart
    /// recovery (R6-02 / R8-01).
    pub fn mark_pending_prompt_dispatch_delivered(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        Ok(())
    }
    /// Legacy alias preserved for callers/tests expecting `mark_pending_prompt_dispatch_sent`.
    pub fn mark_pending_prompt_dispatch_sent(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        self.mark_pending_prompt_dispatch_delivered(agent_id, message_id)
    }
    /// Promotes any unverified `pending_prompt_dispatches` row matching `(agent_id, turn_id)` to
    /// `'delivered'` once the live driver emits an event referencing `turn_id` (receiver-side
    /// receipt promotion, R8-01).
    pub fn mark_pending_prompt_dispatch_delivered_by_turn(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        if turn_id.trim().is_empty() {
            return Ok(false);
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let rows = conn.execute(
            "UPDATE pending_prompt_dispatches
             SET state = 'delivered'
             WHERE agent_id = ?1 AND turn_id = ?2 AND state NOT IN ('delivered', 'sent')",
            params![agent_id, turn_id],
        )?;
        Ok(rows > 0)
    }
    /// Atomically removes a queued prompt AND cancels any unverified (`state NOT IN ('delivered',
    /// 'sent')`) `pending_prompt_dispatches` row for `(agent_id, queue_id, message_id)` in one
    /// SQLite transaction. Refuses deletion if a confirmed `'delivered'` / `'sent'` row exists so
    /// a delivered turn can never be orphaned without finalizing `UserPrompt` (R7-02 / R8-01).
    pub fn remove_queued_prompt_and_cancel_unverified_dispatch(
        &self,
        agent_id: &str,
        queue_id: &str,
        message_id: &str,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let confirmed: Option<i64> = tx
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1
                   AND (queue_id = ?2 OR message_id = ?3)
                   AND state IN ('delivered', 'sent')
                 LIMIT 1",
                params![agent_id, queue_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        if confirmed.is_some() {
            tx.commit()?;
            return Ok(false);
        }
        tx.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1
               AND (queue_id = ?2 OR message_id = ?3)
               AND state NOT IN ('delivered', 'sent')",
            params![agent_id, queue_id, message_id],
        )?;
        let removed_rows = tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )?;
        tx.commit()?;
        Ok(removed_rows > 0)
    }
    /// Cancels a pre-send `'prepared'` intent created by the current call when Phase B
    /// deterministically aborted BEFORE sending `DriverCommand::SendPrompt` (e.g. closed driver
    /// channel or swapped driver generation), matched strictly by `(agent_id, message_id, turn_id)`
    /// and refusing to delete any confirmed `'delivered'` / `'sent'` row (R5-07 / R8-01).
    pub fn cancel_unsent_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let rows = conn.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND message_id = ?2 AND turn_id = ?3
               AND state NOT IN ('delivered', 'sent')",
            params![agent_id, message_id, turn_id],
        )?;
        Ok(rows > 0)
    }
    /// Removes an unsent `'prepared'` / legacy `'pending'` prompt dispatch intent when delivery
    /// was aborted BEFORE sending to the driver. Never deletes a `'delivered'` / `'sent'` row.
    pub fn delete_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "DELETE FROM pending_prompt_dispatches
             WHERE agent_id = ?1 AND message_id = ?2 AND state IN ('prepared', 'pending')",
            params![agent_id, message_id],
        )?;
        Ok(())
    }
    /// Returns true if an unfinalized `'pending'` dispatch intent exists for `(agent_id, message_id)`.
    pub fn has_pending_prompt_dispatch(
        &self,
        agent_id: &str,
        message_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }
    /// Returns true if any unfinalized prompt dispatch intent exists for `agent_id`.
    pub fn has_any_pending_prompt_dispatch(&self, agent_id: &str) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches WHERE agent_id = ?1 LIMIT 1",
                params![agent_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }
    /// Phase C of two-phase recoverable prompt dispatch (R5-03 / R5-07): atomically deletes the
    /// queued prompt (when `delete_queue_item` is true), inserts `UserPrompt` + FTS5 + turn
    /// checkpoint + `agents` cursor updates, and clears `pending_prompt_dispatches` in ONE SQLite
    /// transaction. If `tx.commit()` fails, SQLite rolls back completely with 0 visible timeline
    /// or FTS5 mutations while preserving `pending_prompt_dispatches` for idempotent recovery.
    pub fn finalize_prompt_dispatch_atomic(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
        delete_queue_item: bool,
    ) -> Result<ProtectiveQueueCommitOutcome, StoreError> {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx.prepare(
                "SELECT payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'user_prompt'",
            )?;
            let mut rows = dup_stmt.query(params![agent_id])?;
            while let Some(row) = rows.next()? {
                let payload_str: String = row.get(0)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }

        if delete_queue_item && !queue_id.trim().is_empty() {
            let item_exists: Option<String> = tx
                .query_row(
                    "SELECT queue_id FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                    params![agent_id, queue_id],
                    |r| r.get(0),
                )
                .optional()?;
            if item_exists.is_none() && !duplicate_prompt {
                tx.execute(
                    "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                    params![agent_id, message_id],
                )?;
                tx.commit()?;
                return Ok(ProtectiveQueueCommitOutcome::QueueItemMissing);
            }
            if item_exists.is_some() {
                tx.execute(
                    "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                    params![agent_id, queue_id],
                )?;
            }
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)?
            .trim_matches('"')
            .to_string();

        if duplicate_prompt {
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )?;
            tx.execute(
                "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
                params![agent_id, message_id],
            )?;
            tx.commit()?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload)?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            ins_stmt.execute(params![
                1u32,
                agent_id,
                Some(turn_id),
                now_str,
                payload_json,
                "user_prompt",
                None::<&str>
            ])?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )?;
        }

        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )?;

        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };
        tx.commit()?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
    }
    /// Phase C1 (R10-03 / R10-04): idempotently commits `UserPrompt` (with exact `turn_id`) +
    /// FTS5 + turn checkpoint + `agents` cursor updates WITHOUT deleting `agent_queued_prompts`,
    /// `pending_prompt_dispatches`, or `pending_turn_replay_checkpoints`. Those rows are cleared
    /// ONLY in Phase C3 (`finalize_prompt_cleanup_atomic`) after strict buffered/spill replay
    /// completes cleanly and exits buffering under `unfinalized_prompts.write()`.
    pub fn finalize_prompt_dispatch_step_c1(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
    ) -> Result<ProtectiveQueueCommitOutcome, StoreError> {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id: _,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx.prepare(
                "SELECT payload_json
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'user_prompt'",
            )?;
            let mut rows = dup_stmt.query(params![agent_id])?;
            while let Some(row) = rows.next()? {
                let payload_str: String = row.get(0)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)?
            .trim_matches('"')
            .to_string();

        if duplicate_prompt {
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )?;
            tx.commit()?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload)?;
        {
            let mut ins_stmt = tx.prepare_cached(
                "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            ins_stmt.execute(params![
                1u32,
                agent_id,
                Some(turn_id),
                now_str,
                payload_json,
                "user_prompt",
                None::<&str>
            ])?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )?;
        }

        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };
        tx.commit()?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
    }
    fn upsert_driver_deferred_prompt_in_tx(
        tx: &rusqlite::Transaction<'_>,
        item: &StoredDriverDeferredPrompt,
    ) -> Result<(), StoreError> {
        let already_activated: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM driver_deferred_prompts
                WHERE agent_id = ?1 AND state = 'activated'
                  AND (message_id = ?2 OR turn_id = ?3)
             )",
            params![item.agent_id, item.message_id, item.turn_id],
            |r| r.get(0),
        )?;
        if already_activated {
            return Ok(());
        }
        if item.priority_kind == "interrupt_replacement" {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND state = 'queued' AND priority_kind = 'interrupt_replacement'
                   AND message_id != ?2",
                params![item.agent_id, item.message_id],
            )?;
        }
        let existing_seq: Option<i64> = tx
            .query_row(
                "SELECT seq_order FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND message_id = ?2",
                params![item.agent_id, item.message_id],
                |r| r.get(0),
            )
            .optional()?;
        let seq_order = match existing_seq {
            Some(seq) => seq,
            None => tx.query_row(
                "SELECT COALESCE(MAX(seq_order), 0) + 1 FROM driver_deferred_prompts WHERE agent_id = ?1",
                params![item.agent_id],
                |r| r.get(0),
            )?,
        };
        let msg_ids_json = serde_json::to_string(&item.message_ids)?;
        let created_at = if item.created_at.trim().is_empty() {
            Utc::now().to_rfc3339()
        } else {
            item.created_at.clone()
        };
        tx.execute(
            "INSERT INTO driver_deferred_prompts
                (agent_id, message_id, turn_id, priority_kind, prompt_text, origin_json,
                 behavior_json, message_ids_json, state, seq_order, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'queued', ?9, ?10)
             ON CONFLICT(agent_id, message_id) DO UPDATE SET
                turn_id = excluded.turn_id,
                priority_kind = excluded.priority_kind,
                prompt_text = excluded.prompt_text,
                origin_json = excluded.origin_json,
                behavior_json = excluded.behavior_json,
                message_ids_json = excluded.message_ids_json,
                state = 'queued'",
            params![
                item.agent_id,
                item.message_id,
                item.turn_id,
                item.priority_kind,
                item.prompt_text,
                item.origin_json,
                item.behavior_json,
                msg_ids_json,
                seq_order,
                created_at,
            ],
        )?;
        Ok(())
    }
    /// Persists a driver-deferred prompt (`state = 'queued'`) if `TurnActivated` has not already
    /// marked it `'activated'` (R15-01).
    pub fn upsert_driver_deferred_prompt_if_not_activated(
        &self,
        item: &StoredDriverDeferredPrompt,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        Self::upsert_driver_deferred_prompt_in_tx(&tx, item)?;
        tx.commit()?;
        Ok(())
    }
    /// Lists all still-queued driver-deferred prompts (`state = 'queued'`) for `agent_id` in exact
    /// priority + FIFO order (`interrupt_replacement` -> `human_steer` -> `queue`, then
    /// `seq_order ASC, rowid ASC`) for cold-reattach hydration across all 6 providers (R15-01).
    pub fn list_driver_deferred_prompts(
        &self,
        agent_id: &str,
    ) -> Result<Vec<StoredDriverDeferredPrompt>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT agent_id, message_id, turn_id, priority_kind, prompt_text,
                    origin_json, behavior_json, message_ids_json, seq_order, created_at
             FROM driver_deferred_prompts
             WHERE agent_id = ?1 AND state = 'queued'
             ORDER BY
               CASE priority_kind
                 WHEN 'interrupt_replacement' THEN 0
                 WHEN 'human_steer' THEN 1
                 ELSE 2
               END ASC,
               seq_order ASC,
               rowid ASC",
        )?;
        let rows = stmt.query_map(params![agent_id], |r| {
            let msg_ids_json: String = r.get(7)?;
            let message_ids: Vec<String> = serde_json::from_str(&msg_ids_json).unwrap_or_default();
            Ok(StoredDriverDeferredPrompt {
                agent_id: r.get(0)?,
                message_id: r.get(1)?,
                turn_id: r.get(2)?,
                priority_kind: r.get(3)?,
                prompt_text: r.get(4)?,
                origin_json: r.get(5)?,
                behavior_json: r.get(6)?,
                message_ids,
                seq_order: r.get(8)?,
                created_at: r.get(9)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
    /// Records that `DriverEvent::TurnActivated` (or surviving-shim reconciliation) confirmed
    /// actual peer receipt for `(agent_id, message_id / turn_id)` inside ONE atomic SQLite tx
    /// (R15-01 / R16-02):
    /// - FIRST checks whether `pending_prompt_dispatches` still holds an unfinalized dispatch
    ///   intent for this message/turn (meaning Phase C3a has not run yet):
    ///   - If YES: atomically marks `(agent_id, matched_mid)` in `driver_deferred_prompts` as
    ///     `state = 'activated'` (transitioning any existing `'queued'` row in place rather than
    ///     deleting it!) so Phase C3a sees and consumes the tombstone instead of re-inserting
    ///     `'queued'`;
    ///   - If NO (Phase C3a already finalized): deletes matching rows from `driver_deferred_prompts`.
    pub fn mark_driver_deferred_prompt_activated(
        &self,
        agent_id: &str,
        message_id: Option<&str>,
        turn_id: &str,
    ) -> Result<bool, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let norm_mid = message_id.map(str::trim).filter(|m| !m.is_empty());
        let pending_mid: Option<String> = if let Some(mid) = norm_mid {
            tx.query_row(
                "SELECT message_id FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND (message_id = ?2 OR turn_id = ?3)
                 LIMIT 1",
                params![agent_id, mid, turn_id],
                |r| r.get(0),
            )
            .optional()?
        } else {
            tx.query_row(
                "SELECT message_id FROM pending_prompt_dispatches
                 WHERE agent_id = ?1 AND turn_id = ?2
                 LIMIT 1",
                params![agent_id, turn_id],
                |r| r.get(0),
            )
            .optional()?
        };
        if let Some(matched_mid) = pending_mid {
            // Remove any duplicate row for the same turn under a different message_id so ZERO
            // `'queued'` rows remain visible to `list_driver_deferred_prompts`, then upsert the
            // canonical `'activated'` tombstone for `(agent_id, matched_mid)` to be consumed by C3a.
            if let Some(mid) = norm_mid
                && mid != matched_mid
            {
                tx.execute(
                    "DELETE FROM driver_deferred_prompts
                     WHERE agent_id = ?1 AND message_id = ?2",
                    params![agent_id, mid],
                )?;
            }
            if !turn_id.is_empty() {
                tx.execute(
                    "DELETE FROM driver_deferred_prompts
                     WHERE agent_id = ?1 AND turn_id = ?2 AND message_id != ?3",
                    params![agent_id, turn_id, matched_mid],
                )?;
            }
            tx.execute(
                "INSERT INTO driver_deferred_prompts
                    (agent_id, message_id, turn_id, priority_kind, prompt_text, origin_json,
                     behavior_json, message_ids_json, state, seq_order, created_at)
                 VALUES (?1, ?2, ?3, 'queue', '', '\"human\"', '\"steer\"', '[]', 'activated', 0, ?4)
                 ON CONFLICT(agent_id, message_id) DO UPDATE SET
                    turn_id = CASE WHEN excluded.turn_id != '' THEN excluded.turn_id ELSE driver_deferred_prompts.turn_id END,
                    state = 'activated'",
                params![agent_id, matched_mid, turn_id, Utc::now().to_rfc3339()],
            )?;
            tx.commit()?;
            return Ok(true);
        }
        let deleted = if let Some(mid) = norm_mid {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND (message_id = ?2 OR (turn_id != '' AND turn_id = ?3))",
                params![agent_id, mid, turn_id],
            )?
        } else if !turn_id.is_empty() {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND turn_id = ?2",
                params![agent_id, turn_id],
            )?
        } else {
            0
        };
        tx.commit()?;
        Ok(deleted > 0)
    }
    /// Clears all persisted `driver_deferred_prompts` for `agent_id` (used on explicit hard
    /// `Interrupt` with `preserve_queue == false` that discards driver-internal queues) (R15-01).
    pub fn clear_driver_deferred_prompts(&self, agent_id: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let n = conn.execute(
            "DELETE FROM driver_deferred_prompts WHERE agent_id = ?1",
            params![agent_id],
        )?;
        Ok(n)
    }
    /// Phase C3a (R10-03 / R10-04 / R11-03 / R15-01 / R15-05): atomically removes the queued
    /// prompt row (when `queue_id` is provided) and `pending_prompt_dispatches` in ONE SQLite
    /// transaction strictly AFTER Phase C1 (`UserPrompt`) and Phase C2 (strict full replay + exit
    /// buffering) complete.
    ///
    /// In the SAME transaction:
    /// - Reconciles `driver_deferred_prompts` (deleting any `'activated'` tombstone or durably
    ///   inserting `deferred_driver_prompt` as `'queued'` when not yet activated) (R15-01);
    /// - When `retain_cleanup_tombstone` is `true` OR a checkpoint row already exists in
    ///   `pending_turn_replay_checkpoints`, transitions that row to
    ///   `state = 'completed_pending_cleanup'`;
    /// - When `deferred_shim_cursor` is `Some((expected_gen_id, target_seq))` AND zero remaining
    ///   `pending_prompt_dispatches` exist for `agent_id`, commits the generation-conditional
    ///   forward-only shim cursor advancement inside the SAME transaction so any cursor write
    ///   failure rolls back C3a cleanly and any post-C3a crash already has the advanced cursor
    ///   persisted (R15-05).
    ///
    /// Returns `(removed_queue, has_tombstone, cursor_advanced)`.
    #[allow(clippy::too_many_arguments)]
    pub fn finalize_prompt_cleanup_atomic(
        &self,
        agent_id: &str,
        queue_id: Option<&str>,
        message_id: &str,
        turn_id: &str,
        retain_cleanup_tombstone: bool,
        deferred_driver_prompt: Option<&StoredDriverDeferredPrompt>,
        deferred_shim_cursor: Option<(&str, u64)>,
    ) -> Result<(bool, bool, bool), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut removed_queue = false;
        if let Some(qid) = queue_id.map(str::trim).filter(|q| !q.is_empty()) {
            let deleted = tx.execute(
                "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, qid],
            )?;
            removed_queue = deleted > 0;
        }
        tx.execute(
            "DELETE FROM pending_prompt_dispatches WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        tx.execute(
            "DELETE FROM pending_turn_replay_tail WHERE agent_id = ?1 AND message_id = ?2",
            params![agent_id, message_id],
        )?;
        let already_activated: bool = tx.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM driver_deferred_prompts
                WHERE agent_id = ?1 AND state = 'activated'
                  AND (message_id = ?2 OR turn_id = ?3)
             )",
            params![agent_id, message_id, turn_id],
            |r| r.get(0),
        )?;
        if already_activated {
            tx.execute(
                "DELETE FROM driver_deferred_prompts
                 WHERE agent_id = ?1 AND (message_id = ?2 OR (turn_id != '' AND turn_id = ?3))",
                params![agent_id, message_id, turn_id],
            )?;
        } else if let Some(deferred) = deferred_driver_prompt {
            Self::upsert_driver_deferred_prompt_in_tx(&tx, deferred)?;
        }
        let updated_existing = tx.execute(
            "UPDATE pending_turn_replay_checkpoints
             SET state = ?1
             WHERE agent_id = ?2 AND message_id = ?3",
            params![
                REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP,
                agent_id,
                message_id
            ],
        )?;
        let mut has_tombstone = updated_existing > 0;
        if retain_cleanup_tombstone && !has_tombstone {
            tx.execute(
                "INSERT INTO pending_turn_replay_checkpoints
                    (agent_id, message_id, turn_id, committed_spill_count, committed_byte_offset, state)
                 VALUES (?1, ?2, ?3, 0, 0, ?4)
                 ON CONFLICT(agent_id, message_id) DO UPDATE SET state = excluded.state",
                params![
                    agent_id,
                    message_id,
                    turn_id,
                    REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP
                ],
            )?;
            has_tombstone = true;
        }
        let mut cursor_advanced = false;
        if let Some((expected_gen_id, target_seq)) = deferred_shim_cursor
            && target_seq > 0
        {
            let remaining_pending: i64 = tx.query_row(
                "SELECT COUNT(*) FROM pending_prompt_dispatches WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get(0),
            )?;
            if remaining_pending == 0 {
                cursor_advanced = Self::set_agent_shim_cursor_for_generation_in_tx(
                    &tx,
                    agent_id,
                    expected_gen_id,
                    target_seq,
                )?;
            }
        }
        tx.commit()?;
        Ok((removed_queue, has_tombstone, cursor_advanced))
    }
    /// Outcome of an atomic protective queued-prompt commit (`commit_protective_queued_prompt_atomic`).
    /// Note that `on_before_commit` runs BEFORE `tx.commit()`, so if delivery cannot be guaranteed
    /// (closed channel, retired/swapped driver generation), the entire SQLite transaction rolls back
    /// with ZERO visibility to concurrent `SubscribeTimeline` / `fetch_timeline_since` / FTS5 readers.
    pub fn commit_protective_queued_prompt_atomic<E, F>(
        &self,
        req: ProtectiveQueueCommitRequest<'_>,
        on_before_commit: F,
    ) -> Result<ProtectiveQueueCommitOutcome, E>
    where
        E: From<StoreError>,
        F: FnOnce(&TimelineEvent) -> Result<(), E>,
    {
        let ProtectiveQueueCommitRequest {
            agent_id,
            queue_id,
            turn_id,
            message_id,
            visible_text,
            badges,
            tree_oid,
        } = req;
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(StoreError::from)?;

        let item_opt = tx
            .query_row(
                "SELECT queue_id, agent_id, sort_order, wire_prompt, display_prompt, badges_json, created_at
                 FROM agent_queued_prompts
                 WHERE agent_id = ?1 AND queue_id = ?2",
                params![agent_id, queue_id],
                map_stored_queued_prompt_row,
            )
            .optional()
            .map_err(StoreError::from)?;
        if item_opt.is_none() {
            return Ok(ProtectiveQueueCommitOutcome::QueueItemMissing);
        }

        tx.execute(
            "DELETE FROM agent_queued_prompts WHERE agent_id = ?1 AND queue_id = ?2",
            params![agent_id, queue_id],
        )
        .map_err(StoreError::from)?;

        let mut duplicate_prompt = false;
        if !message_id.trim().is_empty() {
            let mut dup_stmt = tx
                .prepare(
                    "SELECT payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'user_prompt'",
                )
                .map_err(StoreError::from)?;
            let mut rows = dup_stmt
                .query(params![agent_id])
                .map_err(StoreError::from)?;
            while let Some(row) = rows.next().map_err(StoreError::from)? {
                let payload_str: String = row.get(0).map_err(StoreError::from)?;
                if let Ok(TimelinePayload::UserPrompt {
                    message_id: existing_id,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_str)
                    && existing_id == message_id
                {
                    duplicate_prompt = true;
                    break;
                }
            }
        }
        if duplicate_prompt {
            let now_str = Utc::now().to_rfc3339();
            let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)
                .map_err(StoreError::from)?
                .trim_matches('"')
                .to_string();
            tx.execute(
                "UPDATE agents
                 SET attention_state = ?1, last_activity_at = ?2, updated_at = ?2
                 WHERE agent_id = ?3",
                params![none_attention, now_str, agent_id],
            )
            .map_err(StoreError::from)?;
            tx.commit().map_err(StoreError::from)?;
            return Ok(ProtectiveQueueCommitOutcome::DuplicatePrompt);
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let payload = TimelinePayload::UserPrompt {
            message_id: message_id.to_string(),
            text: visible_text.to_string(),
            badges,
        };
        let payload_json = serde_json::to_string(&payload).map_err(StoreError::from)?;
        {
            let mut ins_stmt = tx
                .prepare_cached(
                    "INSERT INTO timeline_events (epoch, agent_id, turn_id, timestamp, payload_json, event_type, coalesce_key)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                )
                .map_err(StoreError::from)?;
            ins_stmt
                .execute(params![
                    1u32,
                    agent_id,
                    Some(turn_id),
                    now_str,
                    payload_json,
                    "user_prompt",
                    None::<&str>
                ])
                .map_err(StoreError::from)?;
        }
        let seq = tx.last_insert_rowid() as u64;
        search::sync_daemon_fts_upsert(&tx, seq as i64, agent_id, &payload)?;

        if let Some(oid) = tree_oid {
            let prompt_seq_i64 = i64::try_from(seq)
                .map_err(|_| StoreError::InvalidArgument("prompt_seq exceeds i64".into()))?;
            tx.execute(
                "INSERT INTO turn_checkpoints (agent_id, prompt_seq, turn_id, tree_oid, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(agent_id, prompt_seq) DO UPDATE SET
                    turn_id = excluded.turn_id,
                    tree_oid = excluded.tree_oid,
                    created_at = excluded.created_at",
                params![agent_id, prompt_seq_i64, Some(turn_id), oid, now_str],
            )
            .map_err(StoreError::from)?;
        }

        let none_attention = serde_json::to_string(&orbit_protocol::AttentionState::None)
            .map_err(StoreError::from)?
            .trim_matches('"')
            .to_string();
        tx.execute(
            "UPDATE agents
             SET latest_seq = ?1,
                 read_seq = CASE WHEN read_seq < ?1 THEN ?1 ELSE read_seq END,
                 attention_state = ?2,
                 last_activity_at = ?3,
                 updated_at = ?3
             WHERE agent_id = ?4",
            params![seq as i64, none_attention, now_str, agent_id],
        )
        .map_err(StoreError::from)?;

        let ev = TimelineEvent {
            seq,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: Some(turn_id.to_string()),
            timestamp: now,
            payload,
        };

        // Execute delivery confirmation hook BEFORE committing SQLite so an aborted delivery
        // (closed channel / retired driver) drops `tx` and rolls back with ZERO timeline or FTS5
        // visibility to concurrent subscribers or search queries (R4-03 / R4-04).
        on_before_commit(&ev)?;

        tx.commit().map_err(StoreError::from)?;
        Ok(ProtectiveQueueCommitOutcome::Committed(Box::new(ev)))
    }
}

fn map_stored_queued_prompt_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<StoredQueuedPrompt> {
    let badges_str: String = row.get(5)?;
    let created_str: String = row.get(6)?;
    let badges: Vec<PromptBadge> = serde_json::from_str(&badges_str).unwrap_or_default();
    Ok(StoredQueuedPrompt {
        queue_id: row.get(0)?,
        agent_id: row.get(1)?,
        sort_order: row.get(2)?,
        wire_prompt: row.get(3)?,
        display_prompt: row.get(4)?,
        badges,
        created_at: parse_ts(&created_str),
    })
}

pub(crate) fn load_queued_prompts_for_agent(
    conn: &Connection,
    agent_id: &str,
) -> Result<Vec<QueuedPromptView>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT queue_id, display_prompt, badges_json, created_at
         FROM agent_queued_prompts
         WHERE agent_id = ?1
         ORDER BY sort_order ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map(params![agent_id], |row| {
            let badges_str: String = row.get(2)?;
            let created_str: String = row.get(3)?;
            Ok(QueuedPromptView {
                queue_id: row.get(0)?,
                display_text: row.get(1)?,
                badges: serde_json::from_str(&badges_str).unwrap_or_default(),
                created_at: parse_ts(&created_str),
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub(crate) fn load_all_queued_prompts_grouped(
    conn: &Connection,
) -> Result<HashMap<String, Vec<QueuedPromptView>>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT agent_id, queue_id, display_prompt, badges_json, created_at
         FROM agent_queued_prompts
         ORDER BY sort_order ASC, rowid ASC",
    )?;
    let mut grouped: HashMap<String, Vec<QueuedPromptView>> = HashMap::new();
    let rows = stmt.query_map([], |row| {
        let agent_id: String = row.get(0)?;
        let badges_str: String = row.get(3)?;
        let created_str: String = row.get(4)?;
        Ok((
            agent_id,
            QueuedPromptView {
                queue_id: row.get(1)?,
                display_text: row.get(2)?,
                badges: serde_json::from_str(&badges_str).unwrap_or_default(),
                created_at: parse_ts(&created_str),
            },
        ))
    })?;
    for entry in rows {
        let (agent_id, item) = entry?;
        grouped.entry(agent_id).or_default().push(item);
    }
    Ok(grouped)
}
