//! Store operations for shim reattachment and turn recovery.

mod cursor;
mod frame_gaps;
mod replay;

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{AgentStatus, AgentSummary, TimelineEvent, TimelinePayload, ToolCallStatus};
use rusqlite::{OptionalExtension, TransactionBehavior, params};

use crate::{
    AGENT_SELECT_COLS, OrbitStore, StoreError, load_foreground_started_at_ms_conn,
    load_queued_prompts_for_agent, map_agent_row, parse_ts,
};

pub use frame_gaps::{
    ConfirmedOpenSegmentSnapshot, GAP_OPEN_SEGMENT_NONE_SENTINEL, GapOpenSegmentSnapshotState,
    StoredTurnFrameGap, VerifiedGapDigest,
};
pub use replay::{
    REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP, StoredTurnReplayCheckpoint,
    StoredTurnReplayTailRecord,
};

/// Open (`streaming == true`) assistant message segment recovered from main `timeline_events`
/// along with its persisted shim frame provenance `(source_shim_seq, source_shim_gen)` (R18-04).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredOpenStreamingSegment {
    pub timeline_seq: u64,
    pub item_id: String,
    pub text: String,
    pub source_shim_seq: u64,
    pub source_shim_gen: String,
    pub first_source_shim_seq: u64,
    /// `true` iff SQLite stored an explicit positive `first_source_shim_seq` (as opposed to `NULL`
    /// or `0` falling back to `source_shim_seq`), needed by `R32-01` to detect unsequenced legacy
    /// open rows fail-closed.
    pub has_explicit_first_source_shim_seq: bool,
}

impl OrbitStore {
    /// Infers the active `turn_id` to rehydrate when cold-reattaching a surviving shim (R14-02):
    /// 1. Explicit foreground active status (`Running` / `AwaitingPermission` / active `AutonomousWakeup`);
    /// 2. Delivered-but-unfinalized `pending_prompt_dispatches` row (e.g. Phase C1 failed before restart);
    /// 3. Latest `UserPrompt` (or open `streaming=true` `AssistantMessage`) with no subsequent settled
    ///    `StatusChanged(Idle | Closed | Error)` event.
    pub fn infer_reattach_active_turn_id(
        &self,
        agent_id: &str,
        status: &AgentStatus,
    ) -> Option<String> {
        self.infer_reattach_active_turn_id_excluding(
            agent_id,
            status,
            &std::collections::HashSet::new(),
        )
    }
    /// Variant of [`Self::infer_reattach_active_turn_id`] that additionally skips unstarted turns
    /// (`pending_prompt_dispatches` or `UserPrompt` with no `Running` status / streaming output
    /// yet) whose shim `dispatched_after_seq > confirmed_shim_cursor` (R25-02), preventing cold
    /// reattach after an early retry from prematurely binding unread pre-D frames to turn D while
    /// preserving already-live running turns (e.g. R20-04 live turn B during historical A replay).
    pub fn infer_reattach_active_turn_id_excluding(
        &self,
        agent_id: &str,
        status: &AgentStatus,
        excluded_turn_ids: &std::collections::HashSet<String>,
    ) -> Option<String> {
        match status {
            AgentStatus::Running { turn_id } | AgentStatus::AwaitingPermission { turn_id, .. }
                if !turn_id.is_empty() =>
            {
                return Some(turn_id.clone());
            }
            AgentStatus::AutonomousWakeup { turn_id, .. } if !turn_id.is_empty() => {
                return Some(turn_id.clone());
            }
            _ => {}
        }
        if let Ok(Some(disp)) = self.get_latest_delivered_pending_prompt_dispatch(agent_id)
            && !disp.turn_id.is_empty()
            && !excluded_turn_ids.contains(&disp.turn_id)
        {
            return Some(disp.turn_id);
        }
        let deferred_turn_ids: std::collections::HashSet<String> = self
            .list_driver_deferred_prompts(agent_id)
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.turn_id)
            .collect();
        let ended_lifecycle_turns: std::collections::HashSet<String> = self
            .read_conn()
            .ok()
            .and_then(|conn| {
                let mut stmt = conn
                    .prepare(
                        "SELECT turn_id FROM turn_lifecycle
                         WHERE agent_id = ?1 AND state = 'ended'",
                    )
                    .ok()?;
                let rows = stmt
                    .query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()?;
                Some(
                    rows.flatten()
                        .filter(|t| !t.trim().is_empty())
                        .collect::<std::collections::HashSet<String>>(),
                )
            })
            .unwrap_or_default();
        let recent = self.fetch_recent_timeline(agent_id, 40).ok()?;
        // Track turns that already observed a settled status in `recent` (e.g., an unsolicited
        // background ACP `agent_message_chunk` arriving minutes after `StatusChanged(Idle)`
        // carrying the already-ended turn's ID MUST NOT resurrect that turn on cold reattach!).
        let mut settled_turns_in_recent: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        {
            let mut last_seen_tid: Option<String> = None;
            for ev in &recent {
                if let Some(ref tid) = ev.turn_id
                    && !tid.is_empty()
                {
                    last_seen_tid = Some(tid.clone());
                }
                if matches!(
                    ev.payload,
                    TimelinePayload::StatusChanged {
                        status: AgentStatus::Idle
                            | AgentStatus::Closed
                            | AgentStatus::Error { .. }
                            | AgentStatus::Waiting { .. }
                    }
                ) {
                    if let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
                    {
                        settled_turns_in_recent.insert(tid.clone());
                    } else if let Some(ref tid) = last_seen_tid {
                        settled_turns_in_recent.insert(tid.clone());
                    }
                }
            }
        }
        let mut saw_settled_status = false;
        for ev in recent.iter().rev() {
            match &ev.payload {
                TimelinePayload::StatusChanged {
                    status:
                        AgentStatus::Idle
                        | AgentStatus::Closed
                        | AgentStatus::Error { .. }
                        | AgentStatus::Waiting { .. },
                } => {
                    saw_settled_status = true;
                }
                TimelinePayload::AssistantMessage {
                    streaming: true, ..
                } => {
                    if !saw_settled_status
                        && let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
                        && !deferred_turn_ids.contains(tid)
                        && !excluded_turn_ids.contains(tid)
                        && !ended_lifecycle_turns.contains(tid)
                        && !settled_turns_in_recent.contains(tid)
                    {
                        return Some(tid.clone());
                    }
                }
                TimelinePayload::UserPrompt { .. } => {
                    if !saw_settled_status
                        && let Some(ref tid) = ev.turn_id
                        && !tid.is_empty()
                    {
                        // R24-01 / R25-02: Skip prompts still in `driver_deferred_prompts` OR
                        // dispatched strictly after `confirmed_shim_cursor` (`excluded_turn_ids`).
                        if deferred_turn_ids.contains(tid) || excluded_turn_ids.contains(tid) {
                            continue;
                        }
                        if ended_lifecycle_turns.contains(tid)
                            || settled_turns_in_recent.contains(tid)
                        {
                            break;
                        }
                        return Some(tid.clone());
                    }
                    break;
                }
                _ => {}
            }
        }
        None
    }
    /// Returns the most recently committed `UserPrompt` `turn_id` for `agent_id` whose `turn_id`
    /// is NOT in `excluded_turn_ids` (e.g. future-dispatched turns with
    /// `dispatched_after_seq > confirmed_shim_cursor`) and NOT in `driver_deferred_prompts`
    /// (R26-02). Used on `Idle` cold reattach to seed `current_live_turn_by_agent` with the prior
    /// settled turn A (matching live non-restarted daemons) so late pre-D frames replayed before
    /// D's `dispatched_after_seq` inherit `turn_id = Some(A)` instead of `None`.
    pub fn latest_committed_turn_id_excluding(
        &self,
        agent_id: &str,
        excluded_turn_ids: &std::collections::HashSet<String>,
    ) -> Option<String> {
        let deferred_turn_ids: std::collections::HashSet<String> = self
            .list_driver_deferred_prompts(agent_id)
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.turn_id)
            .collect();
        let recent = self.fetch_recent_timeline(agent_id, 60).ok()?;
        for ev in recent.iter().rev() {
            if matches!(ev.payload, TimelinePayload::UserPrompt { .. })
                && let Some(ref tid) = ev.turn_id
                && !tid.is_empty()
                && !excluded_turn_ids.contains(tid)
                && !deferred_turn_ids.contains(tid)
            {
                return Some(tid.clone());
            }
        }
        None
    }
    /// Lists every `turn_id` for `agent_id` that is provably finalized in SQLite (excluding the
    /// currently live/busy turn in `agents.status_json`, any unfinalized `pending_prompt_dispatches`
    /// turn, and any turn with an open streaming segment or open running tool call), failing closed
    /// on SQLite lock/query errors so cold-reattach never treats an empty set as "every historical
    /// turn is unsettled".
    ///
    /// Tracks tool calls globally by `call_id` (so background tools such as `Run schedule` that
    /// open in `turn_A` and complete later in `bgwait_*` or `turn_B` cleanly clear `turn_A`),
    /// consults the authoritative `turn_lifecycle` table, and honors explicit foreground ending
    /// statuses (`ended_by_status`) over stale orphaned background tool records while still
    /// preserving in-flight multi-segment turns, unfinalized `pending_prompt_dispatches`, and
    /// `unrecovered_turn_frame_gaps`.
    pub fn try_list_settled_turn_ids(
        &self,
        agent_id: &str,
    ) -> Result<std::collections::HashSet<String>, StoreError> {
        let mut out = std::collections::HashSet::new();
        let conn = self.read_conn()?;
        let live_busy_turn_id: Option<String> = conn
            .query_row(
                "SELECT status_json FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .and_then(|s| serde_json::from_str::<AgentStatus>(&s).ok())
            .and_then(|st| match st {
                AgentStatus::Running { turn_id }
                | AgentStatus::AwaitingPermission { turn_id, .. }
                    if !turn_id.trim().is_empty() =>
                {
                    Some(turn_id)
                }
                AgentStatus::AutonomousWakeup { ref turn_id, .. } if !turn_id.trim().is_empty() => {
                    Some(turn_id.clone())
                }
                _ => None,
            });
        let mut unfinalized_turns: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        {
            let mut stmt =
                conn.prepare("SELECT turn_id FROM pending_prompt_dispatches WHERE agent_id = ?1")?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    unfinalized_turns.insert(tid);
                }
            }
        }
        let mut gap_turns: std::collections::HashSet<String> = std::collections::HashSet::new();
        {
            let mut stmt = conn.prepare(
                "SELECT DISTINCT turn_id FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    gap_turns.insert(tid);
                }
            }
        }
        let mut ended_lifecycle_turns: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        {
            let mut stmt = conn.prepare(
                "SELECT turn_id FROM turn_lifecycle
                 WHERE agent_id = ?1 AND state = 'ended'",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))?;
            for tid in rows {
                let tid = tid?;
                if !tid.trim().is_empty() {
                    ended_lifecycle_turns.insert(tid);
                }
            }
        }
        let mut stmt = conn.prepare(
            "SELECT turn_id, event_type, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('assistant_message', 'status_changed', 'tool_call')
             ORDER BY seq ASC",
        )?;
        let mut has_finalized_assistant: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        let mut ended_by_status: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        let mut seen_turns: Vec<String> = Vec::new();
        let mut seen_turn_set: std::collections::HashSet<String> = std::collections::HashSet::new();
        let mut open_streaming_by_turn: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut open_tools_by_turn: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        // Global `call_id -> opening turns` and `task_id -> call_ids` indexes so cross-turn AND
        // cross-`call_id` completions (e.g. a `Run schedule` opened as `(call_id=A, task_id=T)` in
        // `turn_A` and completed later as `(call_id=B, task_id=T)` in `bgwait_*`) cleanly clear `turn_A`.
        let mut open_tools_by_call_id: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut open_call_ids_by_task_id: HashMap<String, std::collections::HashSet<String>> =
            HashMap::new();
        let mut current_turn: Option<String> = None;

        {
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            for row in rows {
                let (turn_id_opt, event_type_opt, payload_json) = row?;
                let tid = turn_id_opt
                    .as_deref()
                    .map(str::trim)
                    .filter(|t| !t.is_empty())
                    .map(ToOwned::to_owned);
                match event_type_opt.as_deref() {
                    Some("assistant_message") => {
                        if let Some(tid) = tid
                            && let Ok(TimelinePayload::AssistantMessage {
                                item_id, streaming, ..
                            }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            if seen_turn_set.insert(tid.clone()) {
                                seen_turns.push(tid.clone());
                            }
                            current_turn = Some(tid.clone());
                            if streaming {
                                if !item_id.is_empty() {
                                    open_streaming_by_turn
                                        .entry(tid)
                                        .or_default()
                                        .insert(item_id);
                                }
                            } else {
                                if !item_id.is_empty()
                                    && let Some(set) = open_streaming_by_turn.get_mut(&tid)
                                {
                                    set.remove(&item_id);
                                }
                                has_finalized_assistant.insert(tid);
                            }
                        }
                    }
                    Some("tool_call") => {
                        if let Ok(TimelinePayload::ToolCall {
                            call_id,
                            status,
                            background_task,
                            ..
                        }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            let bg_task_id = background_task
                                .as_ref()
                                .and_then(|b| b.task_id.as_deref())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned);
                            if status == ToolCallStatus::Running {
                                if let Some(tid) = tid {
                                    if seen_turn_set.insert(tid.clone()) {
                                        seen_turns.push(tid.clone());
                                    }
                                    current_turn = Some(tid.clone());
                                    if !call_id.is_empty() {
                                        open_tools_by_turn
                                            .entry(tid.clone())
                                            .or_default()
                                            .insert(call_id.clone());
                                        open_tools_by_call_id
                                            .entry(call_id.clone())
                                            .or_default()
                                            .insert(tid);
                                        if let Some(ref task_id) = bg_task_id {
                                            open_call_ids_by_task_id
                                                .entry(task_id.clone())
                                                .or_default()
                                                .insert(call_id);
                                        }
                                    }
                                }
                            } else {
                                if let Some(ref tid) = tid {
                                    if seen_turn_set.insert(tid.clone()) {
                                        seen_turns.push(tid.clone());
                                    }
                                    current_turn = Some(tid.clone());
                                    if let Some(set) = open_tools_by_turn.get_mut(tid) {
                                        set.remove(&call_id);
                                    }
                                }
                                let mut cids_to_clear = vec![call_id.clone()];
                                if let Some(ref task_id) = bg_task_id
                                    && let Some(linked) = open_call_ids_by_task_id.remove(task_id)
                                {
                                    cids_to_clear.extend(linked);
                                }
                                for cid in cids_to_clear {
                                    if let Some(owners) = open_tools_by_call_id.remove(&cid) {
                                        for owner_tid in owners {
                                            if let Some(set) =
                                                open_tools_by_turn.get_mut(&owner_tid)
                                            {
                                                set.remove(&cid);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Some("status_changed") => {
                        if let Ok(TimelinePayload::StatusChanged { status }) =
                            serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            match status {
                                AgentStatus::Idle
                                | AgentStatus::Closed
                                | AgentStatus::Error { .. } => {
                                    if let Some(prev) = current_turn.take() {
                                        ended_by_status.insert(prev);
                                    }
                                    for t in &seen_turns {
                                        ended_by_status.insert(t.clone());
                                    }
                                }
                                AgentStatus::Running { turn_id: next_tid }
                                | AgentStatus::AwaitingPermission {
                                    turn_id: next_tid, ..
                                } if !next_tid.trim().is_empty() => {
                                    if let Some(prev) = current_turn.as_ref()
                                        && prev != &next_tid
                                    {
                                        ended_by_status.insert(prev.clone());
                                    }
                                    ended_by_status.remove(&next_tid);
                                    if seen_turn_set.insert(next_tid.clone()) {
                                        seen_turns.push(next_tid.clone());
                                    }
                                    current_turn = Some(next_tid);
                                }
                                AgentStatus::AutonomousWakeup { ref turn_id, .. }
                                    if !turn_id.trim().is_empty() =>
                                {
                                    if let Some(prev) = current_turn.as_ref()
                                        && prev != turn_id
                                    {
                                        ended_by_status.insert(prev.clone());
                                    }
                                    ended_by_status.remove(turn_id);
                                    if seen_turn_set.insert(turn_id.clone()) {
                                        seen_turns.push(turn_id.clone());
                                    }
                                    current_turn = Some(turn_id.clone());
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        for tid in &ended_lifecycle_turns {
            if seen_turn_set.insert(tid.clone()) {
                seen_turns.push(tid.clone());
            }
        }
        for tid in seen_turns {
            if live_busy_turn_id.as_deref() == Some(tid.as_str()) {
                continue;
            }
            if unfinalized_turns.contains(&tid) {
                continue;
            }
            if gap_turns.contains(&tid) {
                continue;
            }
            let explicitly_ended =
                ended_by_status.contains(&tid) || ended_lifecycle_turns.contains(&tid);
            if explicitly_ended {
                out.insert(tid);
                continue;
            }
            if open_streaming_by_turn
                .get(&tid)
                .is_some_and(|s| !s.is_empty())
            {
                continue;
            }
            if open_tools_by_turn.get(&tid).is_some_and(|s| !s.is_empty()) {
                continue;
            }
            if has_finalized_assistant.contains(&tid) && live_busy_turn_id.is_none() {
                out.insert(tid);
            }
        }
        Ok(out)
    }
    /// Returns the highest `source_shim_seq` at which an authoritative foreground-settling status
    /// (`Idle`, `Closed`, or `Error`) was persisted for `(agent_id, shim_generation_id)`.
    /// Any shim-only historical `DispatchedPromptRecord` with `dispatched_after_seq < max_settled`
    /// is causally proven to predate that settlement and must never be resurrected as live
    /// `Running` during cold reattach.
    pub fn max_settled_status_shim_seq(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<u64, StoreError> {
        let sgen = shim_generation_id.trim();
        if sgen.is_empty() {
            return Ok(0);
        }
        let conn = self.read_conn()?;
        let mut max_seq: u64 = conn
            .query_row(
                "SELECT COALESCE(MAX(ended_shim_seq), 0)
                 FROM turn_lifecycle
                 WHERE agent_id = ?1
                   AND shim_generation_id = ?2
                   AND state = 'ended'
                   AND end_reason IN ('idle', 'closed', 'error', 'background_waiting')
                   AND ended_shim_seq > 0",
                params![agent_id, sgen],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0)
            .max(0) as u64;
        let mut stmt = conn.prepare(
            "SELECT source_shim_seq, payload_json
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'status_changed'
               AND source_shim_gen = ?2
               AND source_shim_seq > ?3
             ORDER BY source_shim_seq DESC",
        )?;
        let rows = stmt.query_map(params![agent_id, sgen, max_seq as i64], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (raw_seq, payload_json) = row?;
            let seq = raw_seq.max(0) as u64;
            if seq <= max_seq {
                break;
            }
            if let Ok(TimelinePayload::StatusChanged { status }) =
                serde_json::from_str::<TimelinePayload>(&payload_json)
                && matches!(
                    status,
                    AgentStatus::Idle
                        | AgentStatus::Closed
                        | AgentStatus::Error { .. }
                        | AgentStatus::Waiting { .. }
                )
            {
                max_seq = seq;
                break;
            }
        }
        Ok(max_seq)
    }
    /// Detects a previously-contaminated phantom `Running { turn_id }` state left behind by an
    /// older daemon bug where cold reattach synthesized `StatusChanged(Running { old_turn })` on
    /// top of `StatusChanged(Idle)` at the exact same `(source_shim_gen, source_shim_seq)` with
    /// zero new prompt/message/tool activity.
    ///
    /// Returns `Ok(Some((turn_id, shim_seq)))` ONLY when ALL five mathematical proof conditions
    /// hold, ensuring genuine silent long-thinking turns are NEVER misclassified as phantom.
    fn detect_phantom_resurrected_running_turn_conn(
        conn: &rusqlite::Connection,
        agent_id: &str,
        status: &AgentStatus,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64)>, StoreError> {
        let AgentStatus::Running { turn_id } = status else {
            return Ok(None);
        };
        let tid = turn_id.trim();
        let sgen = shim_generation_id.trim();
        if tid.is_empty() || sgen.is_empty() {
            return Ok(None);
        }
        // Condition 5: Must have no pending prompt dispatch for this agent/turn.
        let has_pending_dispatch: bool = conn
            .query_row(
                "SELECT 1 FROM pending_prompt_dispatches
                 WHERE agent_id = ?1
                 LIMIT 1",
                params![agent_id],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if has_pending_dispatch {
            return Ok(None);
        }
        // Condition 1 & 2: Inspect the last two `status_changed` rows.
        let mut stmt = conn.prepare(
            "SELECT seq, source_shim_seq, source_shim_gen, payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'status_changed'
             ORDER BY seq DESC
             LIMIT 2",
        )?;
        let status_rows: Vec<(i64, i64, String, String)> = stmt
            .query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        if status_rows.len() < 2 {
            return Ok(None);
        }
        let (run_seq, run_sseq, ref run_sgen, ref run_json) = status_rows[0];
        let (prev_seq, prev_sseq, ref prev_sgen, ref prev_json) = status_rows[1];
        if run_sseq <= 0
            || run_sseq != prev_sseq
            || run_sgen.trim() != sgen
            || prev_sgen.trim() != sgen
        {
            return Ok(None);
        }
        let latest_matches = matches!(
            serde_json::from_str::<TimelinePayload>(run_json),
            Ok(TimelinePayload::StatusChanged {
                status: AgentStatus::Running { turn_id: ref rt }
            }) if rt == tid
        );
        let prev_was_settled = matches!(
            serde_json::from_str::<TimelinePayload>(prev_json),
            Ok(TimelinePayload::StatusChanged {
                status: AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. }
            })
        );
        if !latest_matches || !prev_was_settled {
            return Ok(None);
        }
        // Condition 3: `turn_id` MUST already have existed BEFORE `prev_seq` (proving it was an
        // old historical turn that had already settled by `prev_seq`, not a brand-new turn).
        let existed_before_idle: bool = conn
            .query_row(
                "SELECT 1 FROM timeline_events
                 WHERE agent_id = ?1 AND turn_id = ?2 AND seq < ?3
                 LIMIT 1",
                params![agent_id, tid, prev_seq],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if !existed_before_idle {
            return Ok(None);
        }
        // Condition 4: No real prompt, assistant output, thinking, or tool call occurred after `prev_seq`.
        let has_real_activity_after_idle: bool = conn
            .query_row(
                "SELECT 1 FROM timeline_events
                 WHERE agent_id = ?1
                   AND seq > ?2
                   AND seq != ?3
                   AND event_type IN (
                       'user_prompt', 'agent_message', 'assistant_message',
                       'assistant_thinking', 'tool_call', 'permission_request', 'question_request'
                   )
                 LIMIT 1",
                params![agent_id, prev_seq, run_seq],
                |_| Ok(true),
            )
            .optional()?
            .unwrap_or(false);
        if has_real_activity_after_idle {
            return Ok(None);
        }
        Ok(Some((tid.to_string(), run_sseq as u64)))
    }
    pub fn detect_phantom_resurrected_running_turn(
        &self,
        agent_id: &str,
        status: &AgentStatus,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64)>, StoreError> {
        let conn = self.read_conn()?;
        Self::detect_phantom_resurrected_running_turn_conn(
            &conn,
            agent_id,
            status,
            shim_generation_id,
        )
    }
    /// Atomically verifies ALL 5 phantom-resurrection proof conditions against live SQLite state
    /// and heals the session back to `Idle` inside ONE `IMMEDIATE` transaction, eliminating any
    /// TOCTOU race with concurrent genuine prompt dispatches or status transitions.
    pub fn detect_and_heal_phantom_resurrected_running_turn(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> Result<Option<(String, u64, TimelineEvent, AgentSummary)>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let live_row: Option<(String, u32)> = tx
            .query_row(
                "SELECT status_json, timeline_epoch FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1).unwrap_or(1))),
            )
            .optional()?;
        let Some((raw_status, epoch)) = live_row else {
            return Ok(None);
        };
        let Ok(live_status) = serde_json::from_str::<AgentStatus>(&raw_status) else {
            return Ok(None);
        };
        let Some((phantom_tid, phantom_sseq)) = Self::detect_phantom_resurrected_running_turn_conn(
            &tx,
            agent_id,
            &live_status,
            shim_generation_id,
        )?
        else {
            return Ok(None);
        };
        let (ev, _) = self.append_timeline_event_in_tx_with_shim_source(
            &tx,
            agent_id,
            epoch.max(1),
            Some(&phantom_tid),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            (phantom_sseq > 0).then_some((phantom_sseq, shim_generation_id)),
        )?;
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "UPDATE turn_lifecycle
             SET state = 'ended',
                 ended_at_ms = COALESCE(ended_at_ms, ?1),
                 ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                 end_reason = 'reconciled'
             WHERE agent_id = ?3 AND turn_id = ?4",
            params![now_ms, phantom_sseq as i64, agent_id, phantom_tid],
        )?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut ag_opt = tx
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = ag_opt {
            ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
            ag.foreground_started_at_ms =
                load_foreground_started_at_ms_conn(&tx, &ag.agent_id, &ag.status);
        }
        tx.commit()?;
        Ok(ag_opt.map(|ag| (phantom_tid, phantom_sseq, ev, ag)))
    }
    /// Atomically heals a proven phantom-resurrected `Running { turn_id }` session back to `Idle`,
    /// recording the transition in `timeline_events` and `turn_lifecycle` so clients converge
    /// cleanly without touching genuine in-flight turns.
    pub fn heal_phantom_running_turn_to_idle(
        &self,
        agent_id: &str,
        phantom_turn_id: &str,
        shim_generation_id: &str,
        shim_seq: u64,
    ) -> Result<Option<(TimelineEvent, AgentSummary)>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let epoch: u32 = tx
            .query_row(
                "SELECT timeline_epoch FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| r.get::<_, u32>(0),
            )
            .optional()?
            .unwrap_or(1)
            .max(1);
        let (ev, _) = self.append_timeline_event_in_tx_with_shim_source(
            &tx,
            agent_id,
            epoch,
            Some(phantom_turn_id),
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
            (shim_seq > 0).then_some((shim_seq, shim_generation_id)),
        )?;
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "UPDATE turn_lifecycle
             SET state = 'ended',
                 ended_at_ms = COALESCE(ended_at_ms, ?1),
                 ended_shim_seq = CASE WHEN ?2 > 0 THEN ?2 ELSE COALESCE(ended_shim_seq, 0) END,
                 end_reason = 'reconciled'
             WHERE agent_id = ?3 AND turn_id = ?4",
            params![now_ms, shim_seq as i64, agent_id, phantom_turn_id],
        )?;
        let sql = format!("SELECT {AGENT_SELECT_COLS} FROM agents WHERE agent_id = ?1");
        let mut ag_opt = tx
            .query_row(&sql, params![agent_id], map_agent_row)
            .optional()?;
        if let Some(ref mut ag) = ag_opt {
            ag.queued_prompts = load_queued_prompts_for_agent(&tx, &ag.agent_id)?;
            ag.foreground_started_at_ms =
                load_foreground_started_at_ms_conn(&tx, &ag.agent_id, &ag.status);
        }
        tx.commit()?;
        Ok(ag_opt.map(|ag| (ev, ag)))
    }
    /// Lists open (`ended_at_ms IS NULL`) provider-internal background tasks recorded in
    /// `provider_bg_tasks`, keyed globally by `call_id` (turn-independent).
    pub fn list_open_provider_bg_tasks(
        &self,
        agent_id: &str,
    ) -> Result<Vec<(String, String)>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT call_id, kind
             FROM provider_bg_tasks
             WHERE agent_id = ?1 AND ended_at_ms IS NULL
             ORDER BY started_at_ms ASC",
        )?;
        let rows = stmt
            .query_map(params![agent_id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }
    /// Lists already-finalized (`streaming == false`) assistant message `item_id`s for
    /// `(agent_id, turn_id)` in main `timeline_events`, so three-source reattach merging never
    /// reopens a finalized segment from an older spill snapshot (R17-04).
    pub fn list_finalized_assistant_item_ids(
        &self,
        agent_id: &str,
        turn_id: &str,
    ) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        if turn_id.trim().is_empty() {
            return out;
        }
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE agent_id = ?1 AND turn_id = ?2 AND event_type = 'assistant_message'",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![agent_id, turn_id], |r| r.get::<_, String>(0)) {
            for payload_json in rows.flatten() {
                if let Ok(TimelinePayload::AssistantMessage {
                    item_id,
                    streaming: false,
                    ..
                }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    && !item_id.is_empty()
                {
                    out.insert(item_id);
                }
            }
        }
        out
    }
    /// Returns the subset of `settled_turn_ids` whose terminal status (`Idle`/`Closed`/`Error`) or
    /// superseding turn start was durably persisted with `source_shim_seq <= confirmed_cursor` on
    /// the same `shim_generation_id` (R19-01).
    ///
    /// Unlike `MAX(source_shim_seq)`, this NEVER assumes earlier unconfirmed frames succeeded when
    /// `confirmed_cursor` stayed behind due to a transient write failure: any settled turn that
    /// ended strictly AFTER `confirmed_cursor` (or whose completion frame predates cursor tracking)
    /// is excluded so cold reattach replays its frames `> confirmed_cursor` idempotently and
    /// recovers any missing replies or tool calls still in the shim ring buffer.
    pub fn list_turns_settled_within_confirmed_cursor(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
        settled_turn_ids: &std::collections::HashSet<String>,
    ) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        let sgen = shim_generation_id.trim();
        if sgen.is_empty() || confirmed_cursor == 0 || settled_turn_ids.is_empty() {
            return out;
        }
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT turn_id, event_type, payload_json, source_shim_seq, source_shim_gen
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type IN ('assistant_message', 'status_changed', 'tool_call')
             ORDER BY seq ASC",
        ) else {
            return out;
        };
        let mut seen_turns: Vec<String> = Vec::new();
        let mut seen_turn_set: std::collections::HashSet<String> = std::collections::HashSet::new();
        let mut current_turn: Option<String> = None;

        if let Ok(rows) = stmt.query_map(params![agent_id], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
            ))
        }) {
            for (tid_opt, ev_type_opt, payload_json, raw_sseq, row_sgen) in rows.flatten() {
                let within_confirmed = raw_sseq > 0
                    && (raw_sseq as u64) <= confirmed_cursor
                    && row_sgen.trim() == sgen;
                let tid = tid_opt
                    .as_deref()
                    .map(str::trim)
                    .filter(|t| !t.is_empty())
                    .map(ToOwned::to_owned);
                match ev_type_opt.as_deref() {
                    Some("assistant_message") | Some("tool_call") => {
                        if let Some(tid) = tid {
                            if seen_turn_set.insert(tid.clone()) {
                                seen_turns.push(tid.clone());
                            }
                            current_turn = Some(tid);
                        }
                    }
                    Some("status_changed") => {
                        if let Ok(TimelinePayload::StatusChanged { status }) =
                            serde_json::from_str::<TimelinePayload>(&payload_json)
                        {
                            match status {
                                AgentStatus::Idle
                                | AgentStatus::Closed
                                | AgentStatus::Error { .. } => {
                                    if within_confirmed {
                                        if let Some(prev) = current_turn.take()
                                            && settled_turn_ids.contains(&prev)
                                        {
                                            out.insert(prev);
                                        }
                                        for t in &seen_turns {
                                            if settled_turn_ids.contains(t) {
                                                out.insert(t.clone());
                                            }
                                        }
                                    } else {
                                        current_turn = None;
                                    }
                                }
                                AgentStatus::Running { turn_id: next_tid }
                                | AgentStatus::AwaitingPermission {
                                    turn_id: next_tid, ..
                                } if !next_tid.trim().is_empty() => {
                                    if within_confirmed
                                        && let Some(prev) = current_turn.as_ref()
                                        && prev != &next_tid
                                        && settled_turn_ids.contains(prev)
                                    {
                                        out.insert(prev.clone());
                                    }
                                    if seen_turn_set.insert(next_tid.clone()) {
                                        seen_turns.push(next_tid.clone());
                                    }
                                    current_turn = Some(next_tid);
                                }
                                AgentStatus::AutonomousWakeup { ref turn_id, .. }
                                    if !turn_id.trim().is_empty() =>
                                {
                                    if within_confirmed
                                        && let Some(prev) = current_turn.as_ref()
                                        && prev != turn_id
                                        && settled_turn_ids.contains(prev)
                                    {
                                        out.insert(prev.clone());
                                    }
                                    if seen_turn_set.insert(turn_id.clone()) {
                                        seen_turns.push(turn_id.clone());
                                    }
                                    current_turn = Some(turn_id.clone());
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        out
    }
    /// Lists open (`streaming == true`) assistant message segments along with their persisted shim
    /// frame provenance `(source_shim_seq, source_shim_gen)` in chronological `seq ASC` order for
    /// `agent_id` (scoped directly to `turn_id` when known — NEVER clamped by a newer queued/steered
    /// `UserPrompt`'s `seq` — or falling back to `seq > latest_prompt_seq` when `turn_id` is `None`)
    /// so cold-reattached providers can rehydrate open segments WITHOUT double-concatenating frames
    /// that the surviving shim will replay (R14-02 / R15-02 / R18-04).
    pub fn list_open_streaming_assistant_segments_with_source(
        &self,
        agent_id: &str,
        turn_id: Option<&str>,
    ) -> Vec<StoredOpenStreamingSegment> {
        let Ok(conn) = self.read_conn() else {
            return Vec::new();
        };
        let target_tid = turn_id.map(str::trim).filter(|t| !t.is_empty());
        let latest_prompt_seq: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'",
                params![agent_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let mut out = Vec::new();
        if let Some(tid) = target_tid {
            let Ok(mut stmt) = conn.prepare(
                "SELECT seq, payload_json, source_shim_seq, source_shim_gen,
                        COALESCE(first_source_shim_seq, 0)
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'assistant_message'
                   AND (turn_id = ?2 OR (turn_id IS NULL AND seq > ?3))
                 ORDER BY seq ASC",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![agent_id, tid, latest_prompt_seq], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            }) {
                for (tl_seq, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        && !item_id.is_empty()
                    {
                        let sseq_u = sseq.max(0) as u64;
                        let fseq_u = if raw_fseq > 0 {
                            raw_fseq as u64
                        } else {
                            sseq_u
                        };
                        out.push(StoredOpenStreamingSegment {
                            timeline_seq: tl_seq.max(0) as u64,
                            item_id,
                            text,
                            source_shim_seq: sseq_u,
                            source_shim_gen: sgen,
                            first_source_shim_seq: fseq_u,
                            has_explicit_first_source_shim_seq: raw_fseq > 0,
                        });
                    }
                }
            }
        } else {
            let Ok(mut stmt) = conn.prepare(
                "SELECT seq, payload_json, source_shim_seq, source_shim_gen,
                        COALESCE(first_source_shim_seq, 0)
                 FROM timeline_events
                 WHERE agent_id = ?1
                   AND event_type = 'assistant_message'
                   AND seq > ?2
                 ORDER BY seq ASC",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![agent_id, latest_prompt_seq], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            }) {
                for (tl_seq, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                        && !item_id.is_empty()
                    {
                        let sseq_u = sseq.max(0) as u64;
                        let fseq_u = if raw_fseq > 0 {
                            raw_fseq as u64
                        } else {
                            sseq_u
                        };
                        out.push(StoredOpenStreamingSegment {
                            timeline_seq: tl_seq.max(0) as u64,
                            item_id,
                            text,
                            source_shim_seq: sseq_u,
                            source_shim_gen: sgen,
                            first_source_shim_seq: fseq_u,
                            has_explicit_first_source_shim_seq: raw_fseq > 0,
                        });
                    }
                }
            }
        }
        out
    }
    /// Lists open (`streaming == true`) assistant message `(item_id, text)` pairs in chronological
    /// `seq ASC` order for `agent_id` (R14-02 / R15-02).
    pub fn list_open_streaming_assistant_segments(
        &self,
        agent_id: &str,
        turn_id: Option<&str>,
    ) -> Vec<(String, String)> {
        self.list_open_streaming_assistant_segments_with_source(agent_id, turn_id)
            .into_iter()
            .map(|seg| (seg.item_id, seg.text))
            .collect()
    }
    /// Lists all still-open (`streaming == true`) assistant message segments grouped by `turn_id`
    /// (excluding ambiguous legacy reconciliation items) in chronological `seq ASC` order so cold
    /// reattach recovers the exact open-segment accumulator and `item_id` for BOTH the active turn
    /// AND historical recovery turns interrupted mid-message (R21-01).
    pub fn list_open_streaming_assistant_segments_by_turn(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
    ) -> HashMap<String, Vec<StoredOpenStreamingSegment>> {
        let mut out: HashMap<String, Vec<StoredOpenStreamingSegment>> = HashMap::new();
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let ambig_ids: std::collections::HashSet<String> = conn
            .prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();
        let Ok(mut stmt) = conn.prepare(
            "SELECT seq, turn_id, payload_json, source_shim_seq, source_shim_gen,
                    COALESCE(first_source_shim_seq, 0)
             FROM timeline_events
             WHERE agent_id = ?1
               AND event_type = 'assistant_message'
               AND turn_id IS NOT NULL
               AND (source_shim_gen = ?2 OR source_shim_gen = '' OR ?2 = '')
             ORDER BY seq ASC",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(params![agent_id, shim_generation_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, i64>(5)?,
            ))
        }) {
            for (tl_seq, tid, payload_json, sseq, sgen, raw_fseq) in rows.flatten() {
                if tid.is_empty() {
                    continue;
                }
                if let Ok(TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: true,
                }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    && !item_id.is_empty()
                    && !item_id.ends_with("__reconcile_replay")
                    && !ambig_ids.contains(&item_id)
                {
                    let sseq_u = sseq.max(0) as u64;
                    let fseq_u = if raw_fseq > 0 {
                        raw_fseq as u64
                    } else {
                        sseq_u
                    };
                    let seg = StoredOpenStreamingSegment {
                        timeline_seq: tl_seq.max(0) as u64,
                        item_id: item_id.clone(),
                        text,
                        source_shim_seq: sseq_u,
                        source_shim_gen: sgen,
                        first_source_shim_seq: fseq_u,
                        has_explicit_first_source_shim_seq: raw_fseq > 0,
                    };
                    let list = out.entry(tid).or_default();
                    if let Some(existing) = list.iter_mut().find(|s| s.item_id == item_id) {
                        *existing = seg;
                    } else {
                        list.push(seg);
                    }
                }
            }
        }
        out
    }
    /// Atomically finalizes any lingering `streaming == true` assistant message rows for
    /// `agent_id` into `streaming == false` (scoped directly to `active_turn_id` when `Some` so a
    /// subsequent busy `UserPrompt` NEVER masks an active turn's open streaming row, or falling
    /// back to `seq > latest_prompt_seq` when `active_turn_id` is `None`), also backfilling
    /// missing `turn_id` when `NULL` (R14-02 / R15-02).
    pub fn finalize_open_streaming_assistant_messages(
        &self,
        agent_id: &str,
        active_turn_id: Option<&str>,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        self.finalize_open_streaming_assistant_messages_inner(agent_id, active_turn_id, false)
    }

    /// Atomically finalizes EVERY lingering `streaming == true` assistant message row for
    /// `agent_id` across all turns (including unsolicited post-settlement updates predating a
    /// subsequent `UserPrompt`), while still preserving ambiguous legacy segments and unrecovered
    /// frame-gap turns.
    pub fn finalize_all_open_streaming_assistant_messages(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        self.finalize_open_streaming_assistant_messages_inner(agent_id, None, true)
    }

    fn finalize_open_streaming_assistant_messages_inner(
        &self,
        agent_id: &str,
        active_turn_id: Option<&str>,
        include_all_turns: bool,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let latest_prompt: Option<(i64, Option<String>)> = tx
            .query_row(
                "SELECT seq, turn_id FROM timeline_events
                 WHERE agent_id = ?1 AND event_type = 'user_prompt'
                 ORDER BY seq DESC
                 LIMIT 1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let (latest_prompt_seq, latest_prompt_tid) = latest_prompt.unwrap_or((0, None));
        let target_tid = active_turn_id.map(str::trim).filter(|s| !s.is_empty());
        let fallback_tid = target_tid
            .map(ToOwned::to_owned)
            .or_else(|| latest_prompt_tid.filter(|s| !s.is_empty()));

        let open_rows: Vec<(i64, u32, Option<String>, String, String, String)> = {
            let mut rows_out = Vec::new();
            if include_all_turns {
                let mut stmt = tx.prepare(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                     ORDER BY seq ASC",
                )?;
                let mapped = stmt.query_map(params![agent_id], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in mapped {
                    let (seq, epoch, row_tid, ts_str, payload_json) = row?;
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    {
                        rows_out.push((seq, epoch, row_tid, ts_str, item_id, text));
                    }
                }
            } else if let Some(tid) = target_tid {
                let mut stmt = tx.prepare(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND (turn_id = ?2 OR (turn_id IS NULL AND seq > ?3))
                     ORDER BY seq ASC",
                )?;
                let mapped = stmt.query_map(params![agent_id, tid, latest_prompt_seq], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in mapped {
                    let (seq, epoch, row_tid, ts_str, payload_json) = row?;
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    {
                        rows_out.push((seq, epoch, row_tid, ts_str, item_id, text));
                    }
                }
            } else {
                let mut stmt = tx.prepare(
                    "SELECT seq, epoch, turn_id, timestamp, payload_json
                     FROM timeline_events
                     WHERE agent_id = ?1
                       AND event_type = 'assistant_message'
                       AND seq > ?2
                     ORDER BY seq ASC",
                )?;
                let mapped = stmt.query_map(params![agent_id, latest_prompt_seq], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)? as u32,
                        r.get::<_, Option<String>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?;
                for row in mapped {
                    let (seq, epoch, row_tid, ts_str, payload_json) = row?;
                    if let Ok(TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    }) = serde_json::from_str::<TimelinePayload>(&payload_json)
                    {
                        rows_out.push((seq, epoch, row_tid, ts_str, item_id, text));
                    }
                }
            }
            rows_out
        };

        if open_rows.is_empty() {
            return Ok(Vec::new());
        }
        let ambig_ids: std::collections::HashSet<String> = tx
            .prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();
        let gap_turn_ids: std::collections::HashSet<String> = tx
            .prepare("SELECT DISTINCT turn_id FROM unrecovered_turn_frame_gaps WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default();

        let mut finalized = Vec::with_capacity(open_rows.len());
        for (seq, epoch, row_tid, ts_str, item_id, text) in open_rows {
            // R21-05: Never silently finalize a preserved ring-evicted ambiguous legacy segment or
            // its isolated post-cursor reconciliation replay into a false single final answer.
            if !item_id.is_empty()
                && (ambig_ids.contains(&item_id) || item_id.ends_with("__reconcile_replay"))
            {
                continue;
            }
            let eff_tid = row_tid
                .filter(|s| !s.is_empty())
                .or_else(|| fallback_tid.clone());
            // R28-02: Never finalize an assistant message whose turn has a persisted unrecovered
            // frame gap in `unrecovered_turn_frame_gaps` — survives unlimited restarts & new turns!
            if eff_tid
                .as_deref()
                .is_some_and(|tid| gap_turn_ids.contains(tid))
            {
                continue;
            }
            let final_payload = TimelinePayload::AssistantMessage {
                item_id: item_id.clone(),
                text,
                streaming: false,
            };
            if item_id.is_empty() {
                let payload_json = serde_json::to_string(&final_payload)?;
                tx.execute(
                    "UPDATE timeline_events
                     SET payload_json = ?1, turn_id = COALESCE(turn_id, ?2)
                     WHERE seq = ?3",
                    params![payload_json, eff_tid.as_deref(), seq],
                )?;
                crate::search::sync_daemon_fts_insert(&tx, seq, agent_id, &final_payload)?;
                finalized.push(TimelineEvent {
                    seq: seq as u64,
                    epoch,
                    agent_id: agent_id.to_string(),
                    turn_id: eff_tid,
                    timestamp: parse_ts(&ts_str),
                    payload: final_payload,
                });
            } else {
                let (saved_ev, mutated) = self.append_timeline_event_in_tx(
                    &tx,
                    agent_id,
                    epoch,
                    eff_tid.as_deref(),
                    final_payload,
                )?;
                if mutated {
                    finalized.push(saved_ev);
                }
            }
        }
        tx.commit()?;
        Ok(finalized)
    }
    /// Find the highest numeric segment suffix (`_N`) already persisted for an active turn across
    /// all shim-backed providers (`agy_msg_`, `pi_msg_`, `acp_msg_`, `{slug}_msg_`, and `_th_`) so a
    /// reattached driver continues segment numbering cleanly without ID collisions.
    pub fn max_turn_segment_step(&self, agent_id: &str, turn_id: &str) -> u64 {
        let Ok(conn) = self.read_conn() else {
            return 0;
        };
        let pattern_msg = format!("item_id:%_msg_{turn_id}_%");
        let pattern_th = format!("item_id:%_th_{turn_id}_%");
        let msg_marker = format!("_msg_{turn_id}_");
        let th_marker = format!("_th_{turn_id}_");
        let Ok(mut stmt) = conn.prepare(
            "SELECT coalesce_key FROM timeline_events
             WHERE agent_id = ?1 AND (coalesce_key LIKE ?2 OR coalesce_key LIKE ?3)",
        ) else {
            return 0;
        };
        let mut max_step = 0u64;
        if let Ok(rows) = stmt.query_map(params![agent_id, pattern_msg, pattern_th], |r| {
            r.get::<_, String>(0)
        }) {
            for key in rows.flatten() {
                let Some(rest) = key.strip_prefix("item_id:") else {
                    continue;
                };
                let suffix = rest
                    .find(&msg_marker)
                    .filter(|&i| i > 0)
                    .map(|i| &rest[i + msg_marker.len()..])
                    .or_else(|| {
                        rest.find(&th_marker)
                            .filter(|&i| i > 0)
                            .map(|i| &rest[i + th_marker.len()..])
                    });
                if let Some(s) = suffix
                    && let Ok(n) = s.parse::<u64>()
                {
                    max_step = max_step.max(n);
                }
            }
        }
        max_step
    }
    /// Returns the highest persisted stream segment suffix (`_N`) per `turn_id` whose events are
    /// ALREADY confirmed at or before `confirmed_cursor` in `shim_generation_id` (R20-02).
    ///
    /// Strictly excludes unconfirmed same-generation rows with `source_shim_seq > confirmed_cursor`
    /// (so replaying an unconfirmed segment under `R19-01b` still allocates its original `_N` and
    /// deduplicates in place), while preserving confirmed pre-tool segments (`<= confirmed_cursor`,
    /// e.g. `R20-02` `_1` before tool call -> post-tool frame allocates `_2`).
    pub fn list_max_turn_segment_steps_through_cursor(
        &self,
        agent_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
    ) -> HashMap<String, u64> {
        let mut out: HashMap<String, u64> = HashMap::new();
        let Ok(conn) = self.read_conn() else {
            return out;
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT turn_id, coalesce_key
             FROM timeline_events
             WHERE agent_id = ?1
               AND turn_id IS NOT NULL
               AND (coalesce_key LIKE 'item_id:%_msg_%' OR coalesce_key LIKE 'item_id:%_th_%')
               AND (
                    (
                        (CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END) > 0
                        AND (CASE WHEN first_source_shim_seq > 0 THEN first_source_shim_seq ELSE source_shim_seq END) <= ?2
                        AND (source_shim_gen = ?3 OR source_shim_gen = '' OR ?3 = '')
                    )
                    OR (source_shim_seq = 0 AND ?2 > 0)
               )",
        ) else {
            return out;
        };
        if let Ok(rows) = stmt.query_map(
            params![agent_id, confirmed_cursor as i64, shim_generation_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        ) {
            for (tid, key) in rows.flatten() {
                if tid.is_empty() {
                    continue;
                }
                let Some(rest) = key.strip_prefix("item_id:") else {
                    continue;
                };
                let msg_marker = format!("_msg_{tid}_");
                let th_marker = format!("_th_{tid}_");
                let suffix = rest
                    .find(&msg_marker)
                    .filter(|&i| i > 0)
                    .map(|i| &rest[i + msg_marker.len()..])
                    .or_else(|| {
                        rest.find(&th_marker)
                            .filter(|&i| i > 0)
                            .map(|i| &rest[i + th_marker.len()..])
                    });
                if let Some(s) = suffix
                    && let Ok(n) = s.parse::<u64>()
                {
                    let entry = out.entry(tid).or_insert(0);
                    *entry = (*entry).max(n);
                }
            }
        }
        out
    }
    /// Returns `true` when `timeline_events` already contains a confirmed same-generation event
    /// (`0 < source_shim_seq <= confirmed_cursor`) strictly AFTER the latest open streaming row
    /// for `item_id` (R20-05). Proves a legacy unsequenced open segment predates `confirmed_cursor`
    /// even when its originating shim frame was evicted from the ring buffer.
    pub fn has_confirmed_event_after_open_segment(
        &self,
        agent_id: &str,
        item_id: &str,
        shim_generation_id: &str,
        confirmed_cursor: u64,
    ) -> bool {
        if confirmed_cursor == 0 || item_id.is_empty() {
            return false;
        }
        let Ok(conn) = self.read_conn() else {
            return false;
        };
        let ckey = format!("item_id:{item_id}");
        let seg_seq: Option<i64> = conn
            .query_row(
                "SELECT seq FROM timeline_events
                 WHERE agent_id = ?1 AND coalesce_key = ?2
                 ORDER BY seq DESC LIMIT 1",
                params![agent_id, ckey],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        let Some(seg_seq) = seg_seq else {
            return false;
        };
        conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM timeline_events
                WHERE agent_id = ?1
                  AND seq > ?2
                  AND source_shim_seq > 0
                  AND source_shim_seq <= ?3
                  AND (source_shim_gen = ?4 OR source_shim_gen = '' OR ?4 = '')
             )",
            params![
                agent_id,
                seg_seq,
                confirmed_cursor as i64,
                shim_generation_id
            ],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
            != 0
    }
    /// Durably flags an unsequenced legacy open segment whose ring-evicted history cannot be
    /// proven confirmed vs. unconfirmed so reconciliation stays explicit across restarts (R21-05).
    pub fn record_ambiguous_legacy_segment(
        &self,
        agent_id: &str,
        item_id: &str,
        turn_id: Option<&str>,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let now_str = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT INTO ambiguous_legacy_segments
                (agent_id, item_id, turn_id, confirmed_cursor, earliest_buffered_seq, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(agent_id, item_id) DO UPDATE SET
                turn_id = COALESCE(excluded.turn_id, ambiguous_legacy_segments.turn_id),
                confirmed_cursor = excluded.confirmed_cursor,
                earliest_buffered_seq = excluded.earliest_buffered_seq",
            params![
                agent_id,
                item_id,
                turn_id,
                confirmed_cursor as i64,
                earliest_buffered_seq as i64,
                now_str,
            ],
        )?;
        Ok(())
    }
    /// Lists all `item_id`s currently flagged for explicit ring-evicted legacy reconciliation
    /// for `agent_id` (R21-05).
    pub fn list_ambiguous_legacy_segments(
        &self,
        agent_id: &str,
    ) -> std::collections::HashSet<String> {
        let Ok(conn) = self.read_conn() else {
            return std::collections::HashSet::new();
        };
        conn.prepare("SELECT item_id FROM ambiguous_legacy_segments WHERE agent_id = ?1")
            .ok()
            .and_then(|mut s| {
                s.query_map(params![agent_id], |r| r.get::<_, String>(0))
                    .ok()
                    .map(|rows| rows.flatten().collect())
            })
            .unwrap_or_default()
    }
    /// Returns `true` when `timeline_events` already carries a reconciliation warning notice for
    /// `item_id` on `agent_id` so repeated cold restarts never duplicate notices (R21-05).
    pub fn has_legacy_reconcile_notice(&self, agent_id: &str, item_id: &str) -> bool {
        let Ok(conn) = self.read_conn() else {
            return false;
        };
        Self::has_legacy_reconcile_notice_in_conn(&conn, agent_id, item_id)
    }
    fn has_legacy_reconcile_notice_in_conn(
        conn: &rusqlite::Connection,
        agent_id: &str,
        item_id: &str,
    ) -> bool {
        let marker = "[reattach_legacy_reconcile_required]";
        let needle = format!("`{item_id}`");
        let Ok(mut stmt) = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'notice'",
        ) else {
            return false;
        };
        stmt.query_map(params![agent_id], |r| r.get::<_, String>(0))
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .any(|raw| raw.contains(marker) && raw.contains(&needle))
    }
    fn legacy_reconcile_notice_message(
        item_id: &str,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> String {
        format!(
            "[reattach_legacy_reconcile_required] Unsequenced legacy open segment `{item_id}` cannot be deterministically reconciled against ring-evicted history (confirmed_cursor={confirmed_cursor}, earliest_buffered_seq={earliest_buffered_seq}); preserving legacy prefix and isolating post-cursor replay `{item_id}__reconcile_replay` for explicit reconciliation."
        )
    }
    /// Atomically commits all three persistence steps for an unverifiable ring-evicted legacy
    /// open segment inside ONE SQLite transaction (R21-05 / R22-06):
    /// 1. Upserts `ambiguous_legacy_segments`;
    /// 2. Preserves the original open legacy `AssistantMessage { streaming: true }` row;
    /// 3. Inserts the `[reattach_legacy_reconcile_required]` warning `Notice` if absent.
    ///
    /// Any failure (including a failed Notice INSERT) rolls back the entire transaction cleanly
    /// so no half-committed ambiguity flag can ever suppress future Notice emission.
    pub fn commit_ambiguous_legacy_segment_atomic(
        &self,
        agent_id: &str,
        item_id: &str,
        turn_id: Option<&str>,
        legacy_text: &str,
        confirmed_cursor: u64,
        earliest_buffered_seq: u64,
    ) -> Result<(Option<TimelineEvent>, Option<TimelineEvent>), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let now_str = Utc::now().to_rfc3339();
        tx.execute(
            "INSERT INTO ambiguous_legacy_segments
                (agent_id, item_id, turn_id, confirmed_cursor, earliest_buffered_seq, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(agent_id, item_id) DO UPDATE SET
                turn_id = COALESCE(excluded.turn_id, ambiguous_legacy_segments.turn_id),
                confirmed_cursor = excluded.confirmed_cursor,
                earliest_buffered_seq = excluded.earliest_buffered_seq",
            params![
                agent_id,
                item_id,
                turn_id,
                confirmed_cursor as i64,
                earliest_buffered_seq as i64,
                now_str,
            ],
        )?;
        let preserved_ev = if !legacy_text.is_empty() {
            let (ev, mutated) = self.append_timeline_event_in_tx_with_shim_source(
                &tx,
                agent_id,
                1,
                turn_id,
                TimelinePayload::AssistantMessage {
                    item_id: item_id.to_string(),
                    text: legacy_text.to_string(),
                    streaming: true,
                },
                None,
            )?;
            mutated.then_some(ev)
        } else {
            None
        };
        let notice_ev = if !Self::has_legacy_reconcile_notice_in_conn(&tx, agent_id, item_id) {
            let (ev, mutated) = self.append_timeline_event_in_tx(
                &tx,
                agent_id,
                1,
                turn_id,
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: Self::legacy_reconcile_notice_message(
                        item_id,
                        confirmed_cursor,
                        earliest_buffered_seq,
                    ),
                },
            )?;
            mutated.then_some(ev)
        } else {
            None
        };
        tx.commit()?;
        Ok((preserved_ev, notice_ev))
    }
    /// Idempotent self-healing check for pre-existing `ambiguous_legacy_segments` rows on
    /// `agent_id` (R22-06): atomically backfills any missing `[reattach_legacy_reconcile_required]`
    /// warning `Notice` (at most 1 per flagged `item_id`) and strictly propagates SQLite errors.
    pub fn ensure_ambiguous_legacy_reconcile_notices(
        &self,
        agent_id: &str,
    ) -> Result<Vec<TimelineEvent>, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let flagged: Vec<(String, Option<String>, u64, u64)> = {
            let mut stmt = tx.prepare(
                "SELECT item_id, turn_id, confirmed_cursor, earliest_buffered_seq
                 FROM ambiguous_legacy_segments
                 WHERE agent_id = ?1
                 ORDER BY created_at ASC, item_id ASC",
            )?;
            let rows = stmt.query_map(params![agent_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, i64>(2)?.max(0) as u64,
                    r.get::<_, i64>(3)?.max(0) as u64,
                ))
            })?;
            let mut out = Vec::new();
            for row in rows {
                out.push(row?);
            }
            out
        };
        let mut emitted = Vec::new();
        for (item_id, turn_id, confirmed_cursor, earliest_buffered_seq) in flagged {
            if !Self::has_legacy_reconcile_notice_in_conn(&tx, agent_id, &item_id) {
                let (ev, mutated) = self.append_timeline_event_in_tx(
                    &tx,
                    agent_id,
                    1,
                    turn_id.as_deref(),
                    TimelinePayload::Notice {
                        level: "warning".into(),
                        message: Self::legacy_reconcile_notice_message(
                            &item_id,
                            confirmed_cursor,
                            earliest_buffered_seq,
                        ),
                    },
                )?;
                if mutated {
                    emitted.push(ev);
                }
            }
        }
        tx.commit()?;
        Ok(emitted)
    }
}
