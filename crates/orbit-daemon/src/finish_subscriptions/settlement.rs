//! Timeline evidence shared by finish subscriptions and the synchronous wait barrier.

use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, AgentSummary, TimelineEvent, TimelinePayload,
};

// Called only for eligible snapshots. Archives override the reported lifecycle state.
pub(super) fn remote_finish_reason(
    child: &AgentSummary,
    baseline: Option<u64>,
    saw_running: bool,
    events: &[TimelineEvent],
) -> Option<&'static str> {
    if child.archived_at.is_some() {
        return (saw_running
            || baseline.is_none_or(|base| timeline_has_prompt_after(events, base)))
        .then_some("was closed");
    }
    match child.status {
        AgentStatus::Idle => {
            let ready = if baseline.is_some() {
                timeline_ready_for_idle_settlement(
                    events,
                    baseline,
                    saw_running,
                    false,
                    child.latest_seq,
                )
            } else {
                !idle_snapshot_superseded(events, child.latest_seq)
                    && (saw_running
                        || has_final_reply_after(events, latest_prompt(events).map(|(seq, _)| seq)))
            };
            ready.then_some("finished")
        }
        AgentStatus::Error { .. } | AgentStatus::Closed => {
            let closed = matches!(child.status, AgentStatus::Closed);
            timeline_ready_for_terminal_settlement(
                events,
                baseline,
                saw_running,
                child.latest_seq,
                closed,
            )
            .then_some(if closed { "was closed" } else { "errored" })
        }
        _ => None,
    }
}

fn latest_status(events: &[TimelineEvent]) -> Option<(u64, &AgentStatus)> {
    events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::StatusChanged { status } => Some((e.seq, status)),
        _ => None,
    })
}

// The summary and the timeline are separate reads. A final assistant message may
// belong to a turn that started and failed after we observed startup Idle.
fn idle_snapshot_superseded(events: &[TimelineEvent], snapshot_latest_seq: u64) -> bool {
    latest_status(events).is_some_and(|(seq, status)| {
        seq > snapshot_latest_seq && !matches!(status, AgentStatus::Idle)
    })
}

/// Sequence of the last user or agent prompt and whether it is still queued.
fn latest_prompt(events: &[TimelineEvent]) -> Option<(u64, bool)> {
    events.iter().rev().find_map(|e| match &e.payload {
        TimelinePayload::UserPrompt { .. } => Some((e.seq, false)),
        TimelinePayload::AgentMessage {
            delivery_status, ..
        } => Some((
            e.seq,
            matches!(delivery_status, Some(AgentMessageDeliveryStatus::Queued)),
        )),
        _ => None,
    })
}

fn has_final_reply_after(events: &[TimelineEvent], after: Option<u64>) -> bool {
    events
        .iter()
        .rev()
        .find_map(|e| match &e.payload {
            TimelinePayload::AssistantMessage {
                streaming: false, ..
            } => Some(e.seq),
            _ => None,
        })
        .is_some_and(|seq| after.is_none_or(|floor| seq > floor))
}

pub(crate) fn timeline_has_prompt_after(events: &[TimelineEvent], base: u64) -> bool {
    events.iter().rev().any(|e| {
        e.seq > base
            && matches!(
                e.payload,
                TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. }
            )
    })
}

/// Shared settlement predicate for `AgentStatus::Idle` across `FinishSubscriptionManager` and
/// `wait_barrier`. When `min_settled_seq` is `Some(base)` (follow-up prompt on an existing agent),
/// returns `true` only once the new prompt (`seq > base`) is no longer `Queued` and either has a
/// completed reply (`last_reply_seq > base && > last_prompt_seq`) or was observed actively running.
pub(crate) fn timeline_ready_for_idle_settlement(
    events: &[TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
    allow_unbaselined_completed: bool,
    snapshot_latest_seq: u64,
) -> bool {
    if idle_snapshot_superseded(events, snapshot_latest_seq) {
        return false;
    }
    let prompt = latest_prompt(events);
    if matches!(prompt, Some((_, true))) {
        return false;
    }
    let last_prompt_seq = prompt.map(|(s, _)| s);
    if let Some(base) = min_settled_seq {
        (saw_active && last_prompt_seq.is_some_and(|seq| seq > base))
            || has_final_reply_after(events, min_settled_seq.max(last_prompt_seq))
    } else {
        saw_active
            || (allow_unbaselined_completed && has_final_reply_after(events, last_prompt_seq))
    }
}

/// Shared settlement predicate for `AgentStatus::Error` and `AgentStatus::Closed` across
/// `FinishSubscriptionManager` and `wait_barrier`.
///
/// When `min_settled_seq` is `Some(base)`, stale pre-existing `Error` / `Closed` statuses at
/// `<= base` from the previous turn (and torn two-RPC snapshots where `events` already progressed
/// to a non-terminal `StatusChanged` past `snapshot_latest_seq`) are ignored until either:
/// - the latest `StatusChanged` is a brand-new `Error | Closed` at `seq > base` (and `> last_prompt_seq`), or
/// - `status_is_closed` (supporting status-only `kill_agent` closures) after the follow-up prompt
///   (`last_prompt_seq > base`) actually entered active execution.
pub(crate) fn timeline_ready_for_terminal_settlement(
    events: &[TimelineEvent],
    min_settled_seq: Option<u64>,
    saw_active: bool,
    snapshot_latest_seq: u64,
    status_is_closed: bool,
) -> bool {
    let Some(base) = min_settled_seq else {
        return true;
    };
    let prompt = latest_prompt(events);
    let last_prompt_seq = prompt.map(|(s, _)| s);
    let latest_prompt_queued = matches!(prompt, Some((_, true)));
    let last_status_event = latest_status(events);
    // Torn-read guard: if the timeline already contains a newer non-terminal `StatusChanged`
    // beyond `snapshot_latest_seq`, the `Error`/`Closed` snapshot was already superseded.
    if let Some((status_seq, status)) = last_status_event
        && !matches!(status, AgentStatus::Error { .. } | AgentStatus::Closed)
        && status_seq > snapshot_latest_seq
    {
        return false;
    }
    if let Some((status_seq, status)) = last_status_event
        && matches!(status, AgentStatus::Error { .. } | AgentStatus::Closed)
        && status_seq > base
        && last_prompt_seq.is_none_or(|p| status_seq > p)
    {
        return true;
    }
    if status_is_closed
        && let Some(prompt_seq) = last_prompt_seq
        && prompt_seq > base
    {
        let last_active_status_seq = events.iter().rev().find_map(|e| match &e.payload {
            TimelinePayload::StatusChanged {
                status:
                    AgentStatus::Running { .. }
                    | AgentStatus::AutonomousWakeup { .. }
                    | AgentStatus::Waiting { .. }
                    | AgentStatus::AwaitingPermission { .. },
            } => Some(e.seq),
            _ => None,
        });
        let active_after_prompt = last_active_status_seq.is_some_and(|a| a > prompt_seq);
        if (saw_active && !latest_prompt_queued) || active_after_prompt {
            return true;
        }
    }
    false
}
