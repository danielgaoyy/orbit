//! Zero-Allocation Binary `Turn` & `StepGroup` Structural Index (`#![forbid(unsafe_code)]`).
//!
//! Enforces 100% cross-platform behavioral parity across macOS, Windows, iOS, Android, and
//! HarmonyOS for:
//! 1. **Mid-Turn Human Steering (`Dispatched` / `Settled`)**: Binds human steers into the active
//!    `delivery_turn_id` while keeping every prompt's outline anchor distinct, and keeping earlier
//!    turn items positioned before the steer and subsequent items positioned under the steer.
//! 2. **Foldable `StepGroup` Runs**: Groups consecutive `ToolCall` / `Notice` / `AssistantThinking`
//!    execution steps within a turn segment into compact integer index spans with precomputed
//!    `tool_count`, `failed_count`, and `running_count` — **0 string clones, 0 AST**.

use std::collections::HashMap;

use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentMessageSessionKind, TimelineEvent, TimelineOutlinePrompt,
    TimelinePayload, ToolCallStatus, is_compaction_command,
};
use serde::{Deserialize, Serialize};

/// 24-byte `#[repr(C)]` structural turn boundary (`sizeof == 24`, `align == 8`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[repr(C)]
pub struct OrbitTurnBoundaryC {
    pub first_seq: u64,
    pub last_seq: u64,
    pub start_event_idx: u32,
    pub event_count: u16,
    pub flags: u16,
}

const _: () = assert!(std::mem::size_of::<OrbitTurnBoundaryC>() == 24);
const _: () = assert!(std::mem::align_of::<OrbitTurnBoundaryC>() == 8);

/// Bitmask flags on [`OrbitTurnBoundaryC::flags`].
pub const TURN_FLAG_HAS_MID_TURN_STEER: u16 = 1 << 0;
pub const TURN_FLAG_IS_STREAMING: u16 = 1 << 1;
pub const TURN_FLAG_AWAITING_INPUT: u16 = 1 << 2;
pub const TURN_FLAG_IS_COMPACTION: u16 = 1 << 3;

/// 32-byte `#[repr(C)]` foldable execution step-group span (`sizeof == 32`, `align == 8`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[repr(C)]
pub struct OrbitStepGroupBoundaryC {
    pub first_seq: u64,
    pub last_seq: u64,
    pub turn_index: u16,
    pub start_offset_in_turn: u16,
    pub event_count: u16,
    pub tool_count: u16,
    pub failed_count: u8,
    pub running_count: u8,
    pub reserved: [u8; 6],
}

const _: () = assert!(std::mem::size_of::<OrbitStepGroupBoundaryC>() == 32);
const _: () = assert!(std::mem::align_of::<OrbitStepGroupBoundaryC>() == 8);

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct TurnStepIndex {
    /// Logical display order indices into the source `events` slice (accounts for mid-turn steers
    /// without mutating or cloning `TimelineEvent`s).
    pub ordered_event_indices: Vec<u32>,
    pub turns: Vec<OrbitTurnBoundaryC>,
    pub step_groups: Vec<OrbitStepGroupBoundaryC>,
    pub outline_prompts: Vec<TimelineOutlinePrompt>,
}

struct TurnBucket<'a> {
    turn_id: Option<&'a str>,
    event_indices: Vec<u32>,
    first_seq: u64,
    last_seq: u64,
    flags: u16,
}

fn append_to_matching_or_tail_bucket<'a>(
    buckets: &mut Vec<TurnBucket<'a>>,
    active_turn_by_id: &mut HashMap<&'a str, usize>,
    ev_idx: u32,
    ev: &'a TimelineEvent,
) {
    let incoming_tid = ev.turn_id.as_deref().filter(|s| !s.is_empty());
    let matched = incoming_tid.and_then(|t| active_turn_by_id.get(t).copied());
    if let Some(b_idx) = matched {
        let b = &mut buckets[b_idx];
        b.event_indices.push(ev_idx);
        if ev.seq > 0 {
            b.last_seq = b.last_seq.max(ev.seq);
        }
    } else if let Some(last_idx) = buckets.len().checked_sub(1)
        && (incoming_tid.is_none() || buckets[last_idx].turn_id.is_none())
    {
        if buckets[last_idx].turn_id.is_none()
            && let Some(t) = incoming_tid
        {
            buckets[last_idx].turn_id = Some(t);
            active_turn_by_id.insert(t, last_idx);
        }
        let b = &mut buckets[last_idx];
        b.event_indices.push(ev_idx);
        if ev.seq > 0 {
            b.last_seq = b.last_seq.max(ev.seq);
        }
    } else {
        let new_idx = buckets.len();
        if let Some(t) = incoming_tid {
            active_turn_by_id.insert(t, new_idx);
        }
        buckets.push(TurnBucket {
            turn_id: incoming_tid,
            event_indices: vec![ev_idx],
            first_seq: ev.seq,
            last_seq: ev.seq,
            flags: 0,
        });
    }
}

/// Build the compact [`TurnStepIndex`] over `events` in $O(N)$ time with zero payload text clones.
pub fn build_turn_step_index(
    events: &[TimelineEvent],
    session_kind: AgentMessageSessionKind,
) -> TurnStepIndex {
    if events.is_empty() {
        return TurnStepIndex::default();
    }

    // 1. Collect confirmed mid-turn steer bindings (`Dispatched` / `Settled` -> `delivery_turn_id`)
    let mut steer_target_turn: HashMap<&str, &str> = HashMap::new();
    for ev in events {
        if let TimelinePayload::AgentMessageDeliveryUpdated {
            message_id,
            status: AgentMessageDeliveryStatus::Dispatched | AgentMessageDeliveryStatus::Settled,
            delivery_turn_id: Some(target_tid),
            ..
        } = &ev.payload
            && !message_id.is_empty()
            && !target_tid.is_empty()
        {
            steer_target_turn.insert(message_id.as_str(), target_tid.as_str());
        }
    }

    // 2. Partition visible events into logical turns (preserving arrival chronology so items
    //    emitted before a mid-turn steer stay above the steer, while items emitted after stay below).
    let mut buckets: Vec<TurnBucket<'_>> = Vec::with_capacity((events.len() / 4).max(1));
    let mut active_turn_by_id: HashMap<&str, usize> = HashMap::new();
    let mut outline_prompts = Vec::new();

    for (idx, ev) in events.iter().enumerate() {
        if matches!(
            ev.payload,
            TimelinePayload::AgentMessageDeliveryUpdated { .. }
                | TimelinePayload::StatusChanged { .. }
        ) {
            continue;
        }

        match &ev.payload {
            TimelinePayload::UserPrompt {
                message_id,
                text,
                badges,
            } => {
                if let Some(anchor) = TimelineOutlinePrompt::from_user_prompt(ev.seq, text, badges)
                {
                    outline_prompts.push(anchor);
                }
                let is_compact = is_compaction_command(text, badges);
                if let Some(&steered_tid) = steer_target_turn.get(message_id.as_str())
                    && let Some(&b_idx) = active_turn_by_id.get(steered_tid)
                {
                    let b = &mut buckets[b_idx];
                    if b.turn_id != ev.turn_id.as_deref() || !b.event_indices.is_empty() {
                        b.flags |= TURN_FLAG_HAS_MID_TURN_STEER;
                        b.event_indices.push(idx as u32);
                        if ev.seq > 0 {
                            b.last_seq = b.last_seq.max(ev.seq);
                        }
                        continue;
                    }
                }

                let mut flags = 0u16;
                if is_compact {
                    flags |= TURN_FLAG_IS_COMPACTION;
                }
                let b_idx = buckets.len();
                let tid = steer_target_turn
                    .get(message_id.as_str())
                    .copied()
                    .or(ev.turn_id.as_deref());
                if let Some(t) = tid.filter(|s| !s.is_empty()) {
                    active_turn_by_id.insert(t, b_idx);
                }
                buckets.push(TurnBucket {
                    turn_id: tid,
                    event_indices: vec![idx as u32],
                    first_seq: ev.seq,
                    last_seq: ev.seq,
                    flags,
                });
            }
            TimelinePayload::AgentMessage {
                kind,
                source_agent_id,
                source_title,
                event,
                text,
                permission_context,
                ..
            } => {
                if let Some(anchor) = TimelineOutlinePrompt::from_agent_message_in_session(
                    ev.seq,
                    *kind,
                    text,
                    event.as_deref(),
                    source_agent_id.as_deref(),
                    source_title.as_deref(),
                    permission_context.is_some(),
                    session_kind,
                    false,
                ) {
                    outline_prompts.push(anchor);
                    let target_bucket = ev
                        .turn_id
                        .as_deref()
                        .filter(|s| !s.is_empty())
                        .and_then(|t| active_turn_by_id.get(t).copied());
                    if let Some(b_idx) = target_bucket {
                        let b = &mut buckets[b_idx];
                        b.event_indices.push(idx as u32);
                        b.last_seq = b.last_seq.max(ev.seq);
                    } else {
                        let b_idx = buckets.len();
                        if let Some(t) = ev.turn_id.as_deref().filter(|s| !s.is_empty()) {
                            active_turn_by_id.insert(t, b_idx);
                        }
                        buckets.push(TurnBucket {
                            turn_id: ev.turn_id.as_deref(),
                            event_indices: vec![idx as u32],
                            first_seq: ev.seq,
                            last_seq: ev.seq,
                            flags: 0,
                        });
                    }
                    continue;
                }
                append_to_matching_or_tail_bucket(
                    &mut buckets,
                    &mut active_turn_by_id,
                    idx as u32,
                    ev,
                );
            }
            _ => {
                append_to_matching_or_tail_bucket(
                    &mut buckets,
                    &mut active_turn_by_id,
                    idx as u32,
                    ev,
                );
            }
        }
    }

    // 3. Flatten ordered event indices, finalize turn flags, and compute foldable `StepGroup` spans
    let mut ordered_event_indices = Vec::with_capacity(events.len());
    let mut turns = Vec::with_capacity(buckets.len());
    let mut step_groups = Vec::new();

    for (turn_idx, mut b) in buckets.into_iter().enumerate() {
        let start_event_idx = ordered_event_indices.len() as u32;
        let count = b.event_indices.len();

        let mut run_start: Option<usize> = None;
        let mut run_first_seq = 0u64;
        let mut run_last_seq = 0u64;
        let mut run_tools = 0u16;
        let mut run_failed = 0u8;
        let mut run_running = 0u8;

        let flush_step_run = |step_groups: &mut Vec<OrbitStepGroupBoundaryC>,
                              r_start: Option<usize>,
                              r_end: usize,
                              f_seq: u64,
                              l_seq: u64,
                              tools: u16,
                              failed: u8,
                              running: u8| {
            if let Some(s) = r_start {
                let len = r_end.saturating_sub(s);
                if tools >= 1 && len >= 1 {
                    step_groups.push(OrbitStepGroupBoundaryC {
                        first_seq: f_seq,
                        last_seq: l_seq,
                        turn_index: turn_idx.min(u16::MAX as usize) as u16,
                        start_offset_in_turn: s.min(u16::MAX as usize) as u16,
                        event_count: len.min(u16::MAX as usize) as u16,
                        tool_count: tools,
                        failed_count: failed,
                        running_count: running,
                        reserved: [0; 6],
                    });
                }
            }
        };

        let mut pending_input_ids: std::collections::HashSet<&str> =
            std::collections::HashSet::new();
        for (offset_in_turn, &ev_idx) in b.event_indices.iter().enumerate() {
            let ev = &events[ev_idx as usize];
            match &ev.payload {
                TimelinePayload::AssistantMessage {
                    streaming: true, ..
                } => {
                    b.flags |= TURN_FLAG_IS_STREAMING;
                }
                TimelinePayload::PermissionRequest { request_id, .. }
                | TimelinePayload::QuestionRequest { request_id, .. } => {
                    pending_input_ids.insert(request_id.as_str());
                }
                TimelinePayload::PermissionResolved { request_id, .. }
                | TimelinePayload::QuestionResolved { request_id, .. } => {
                    pending_input_ids.remove(request_id.as_str());
                }
                _ => {}
            }

            let is_foldable_step = match &ev.payload {
                TimelinePayload::ToolCall { status, .. } => {
                    if run_start.is_none() {
                        run_start = Some(offset_in_turn);
                        run_first_seq = ev.seq;
                    }
                    run_last_seq = run_last_seq.max(ev.seq);
                    run_tools = run_tools.saturating_add(1);
                    match status {
                        ToolCallStatus::Running => run_running = run_running.saturating_add(1),
                        ToolCallStatus::Failed | ToolCallStatus::Denied => {
                            run_failed = run_failed.saturating_add(1)
                        }
                        ToolCallStatus::Completed => {}
                    }
                    true
                }
                TimelinePayload::AssistantThinking { .. } | TimelinePayload::Notice { .. } => {
                    if run_start.is_none() {
                        run_start = Some(offset_in_turn);
                        run_first_seq = ev.seq;
                    }
                    run_last_seq = run_last_seq.max(ev.seq);
                    true
                }
                _ => false,
            };

            if !is_foldable_step {
                flush_step_run(
                    &mut step_groups,
                    run_start.take(),
                    offset_in_turn,
                    run_first_seq,
                    run_last_seq,
                    run_tools,
                    run_failed,
                    run_running,
                );
                run_tools = 0;
                run_failed = 0;
                run_running = 0;
                run_first_seq = 0;
                run_last_seq = 0;
            }
        }
        if !pending_input_ids.is_empty() {
            b.flags |= TURN_FLAG_AWAITING_INPUT;
        }
        flush_step_run(
            &mut step_groups,
            run_start.take(),
            count,
            run_first_seq,
            run_last_seq,
            run_tools,
            run_failed,
            run_running,
        );

        ordered_event_indices.extend(b.event_indices);
        let _ = b.turn_id;
        turns.push(OrbitTurnBoundaryC {
            first_seq: b.first_seq,
            last_seq: b.last_seq,
            start_event_idx,
            event_count: count.min(u16::MAX as usize) as u16,
            flags: b.flags,
        });
    }

    TurnStepIndex {
        ordered_event_indices,
        turns,
        step_groups,
        outline_prompts,
    }
}
