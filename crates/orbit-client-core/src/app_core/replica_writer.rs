//! Asynchronous batched SQLite replica writer (strictly post-`session_gen` validation).
//!
//! All replica persistence flows through this single ordered blocking worker offloaded off
//! Tokio async worker threads. Consecutive `UpsertTimelineLive` operations for the same host
//! are coalesced into a single `upsert_replica_timeline_events_batch_for_host` transaction,
//! and every timeline/cursor write uses Wave 2's host-scoped `*_for_host` APIs so colliding
//! `agent_id`s across hosts remain strictly isolated.

use std::collections::HashMap;
use std::sync::{Arc, RwLock};
use std::time::Duration;

use orbit_protocol::{AgentSummary, TimelineEvent, TimelinePayload, WorkspaceSummary};
use orbit_store::{ClientThreadPref, OrbitStore, StoreError, StoredHostProfile};

use super::state::HostMemoryState;

pub(super) enum ReplicaWriteOp {
    UpsertClientHost {
        profile: StoredHostProfile,
    },
    UpsertWorkspaces {
        host_id: String,
        workspaces: Vec<WorkspaceSummary>,
    },
    UpsertSingleWorkspace {
        host_id: String,
        workspace: WorkspaceSummary,
    },
    UpsertAgents {
        host_id: String,
        agents: Vec<AgentSummary>,
    },
    UpsertSingleAgent {
        host_id: String,
        agent: AgentSummary,
    },
    DeleteAgent {
        host_id: String,
        agent_id: String,
    },
    UpsertTimelineCatchup {
        host_id: String,
        agent_id: String,
        events: Vec<TimelineEvent>,
        is_tail_jump: bool,
        has_older_history: Option<bool>,
        advance_contiguous_to: Option<u64>,
        hosts: Arc<RwLock<HashMap<String, HostMemoryState>>>,
    },
    UpsertTimelineHistoryPage {
        host_id: String,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_more_older: bool,
    },
    UpsertTimelineLive {
        host_id: String,
        event: TimelineEvent,
        advance_contiguous: bool,
        hosts: Arc<RwLock<HashMap<String, HostMemoryState>>>,
    },
    ReplaceTimeline {
        host_id: String,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_older: Option<bool>,
        set_contiguous_seq: Option<u64>,
    },
    UpsertThreadPrefsBatch {
        prefs: Vec<ClientThreadPref>,
    },
    SetThreadSeenSeqBatch {
        entries: Vec<(String, String, u64, bool, i64)>,
    },
    MigrateThreadPref {
        host_id: String,
        old_agent_id: String,
        new_agent_id: String,
    },
    ClearHostReplica {
        host_id: String,
    },
    ClearHostTimelineReplica {
        host_id: String,
    },
    Flush(std::sync::mpsc::SyncSender<()>),
}

pub(super) struct ReplicaWriter {
    tx: Option<std::sync::mpsc::Sender<ReplicaWriteOp>>,
    join_handle: Option<std::thread::JoinHandle<()>>,
}

fn run_replica_writer_loop(store: Arc<OrbitStore>, rx: std::sync::mpsc::Receiver<ReplicaWriteOp>) {
    let mut batch: Vec<ReplicaWriteOp> = Vec::with_capacity(64);
    while let Ok(first) = rx.recv() {
        let mut should_coalesce_live = matches!(first, ReplicaWriteOp::UpsertTimelineLive { .. });
        batch.push(first);
        while batch.len() < 128 {
            match rx.try_recv() {
                Ok(op) => {
                    if matches!(op, ReplicaWriteOp::Flush(_)) {
                        should_coalesce_live = false;
                    }
                    batch.push(op);
                }
                Err(_) => break,
            }
        }
        // Micro-batch streaming live timeline chunks for 60ms via event-driven `recv_timeout`
        // (zero 15ms polling wakeups; wakes in 0µs on `Flush` or batch full).
        if should_coalesce_live && batch.len() < 128 {
            let deadline = std::time::Instant::now() + Duration::from_millis(60);
            while batch.len() < 128 {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                if remaining.is_zero() {
                    break;
                }
                match rx.recv_timeout(remaining) {
                    Ok(op) => {
                        let mut saw_flush = matches!(op, ReplicaWriteOp::Flush(_));
                        batch.push(op);
                        while batch.len() < 128 {
                            match rx.try_recv() {
                                Ok(next_op) => {
                                    if matches!(next_op, ReplicaWriteOp::Flush(_)) {
                                        saw_flush = true;
                                    }
                                    batch.push(next_op);
                                }
                                Err(_) => break,
                            }
                        }
                        if saw_flush {
                            break;
                        }
                    }
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => break,
                    Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        }
        execute_replica_batch(&store, &mut batch);
    }
}

impl ReplicaWriter {
    pub(super) fn new(store: Arc<OrbitStore>, runtime: &tokio::runtime::Runtime) -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<ReplicaWriteOp>();
        let rx_slot = Arc::new(std::sync::Mutex::new(Some(rx)));
        let rx_for_thread = Arc::clone(&rx_slot);
        let store_for_thread = Arc::clone(&store);
        let join_handle = match std::thread::Builder::new()
            .name("orbit-replica".into())
            .spawn(move || {
                if let Some(rx) = rx_for_thread.lock().ok().and_then(|mut g| g.take()) {
                    run_replica_writer_loop(store_for_thread, rx);
                }
            }) {
            Ok(handle) => Some(handle),
            Err(_) => {
                runtime.spawn_blocking(move || {
                    if let Some(rx) = rx_slot.lock().ok().and_then(|mut g| g.take()) {
                        run_replica_writer_loop(store, rx);
                    }
                });
                None
            }
        };
        Self {
            tx: Some(tx),
            join_handle,
        }
    }

    pub(super) fn enqueue(&self, op: ReplicaWriteOp) {
        if let Some(ref tx) = self.tx {
            let _ = tx.send(op);
        }
    }

    /// Block until all previously enqueued replica writes have committed to SQLite.
    /// Used by synchronous test helpers (`handle_inbound_wire`) and shutdown paths — never
    /// call from an async Tokio worker thread.
    pub(super) fn flush_sync(&self) {
        let Some(ref sender) = self.tx else {
            return;
        };
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        if sender.send(ReplicaWriteOp::Flush(tx)).is_ok() {
            let _ = rx.recv_timeout(Duration::from_secs(10));
        }
    }

    /// Close the writer channel (draining any remaining queued operations immediately) and join
    /// the dedicated `"orbit-replica"` thread when outside an async Tokio worker so its captured
    /// `Arc<OrbitStore>` and exclusive advisory lock release deterministically before `Drop` returns.
    pub(super) fn shutdown_and_join(&mut self) {
        drop(self.tx.take());
        if let Some(handle) = self.join_handle.take()
            && handle.thread().id() != std::thread::current().id()
        {
            if tokio::runtime::Handle::try_current().is_err() {
                let _ = handle.join();
            } else {
                let _ = std::thread::Builder::new()
                    .name("orbit-replica-join".into())
                    .spawn(move || {
                        let _ = handle.join();
                    });
            }
        }
    }
}

impl Drop for ReplicaWriter {
    fn drop(&mut self) {
        self.shutdown_and_join();
    }
}

fn retry_sqlite_busy<F>(mut op: F) -> Result<(), StoreError>
where
    F: FnMut() -> Result<(), StoreError>,
{
    const BACKOFF_MS: [u64; 2] = [25, 75];
    let mut attempt = 0usize;
    loop {
        match op() {
            Ok(()) => return Ok(()),
            Err(err) if err.is_busy() && attempt < BACKOFF_MS.len() => {
                std::thread::sleep(Duration::from_millis(BACKOFF_MS[attempt]));
                attempt += 1;
            }
            Err(err) => return Err(err),
        }
    }
}

fn clear_caught_up_on_persist_error(
    hosts: &Arc<RwLock<HashMap<String, HostMemoryState>>>,
    host_id: &str,
    agent_id: &str,
) {
    if let Ok(mut guard) = hosts.write()
        && let Some(h) = guard.get_mut(host_id)
    {
        h.caught_up_agents.remove(agent_id);
    }
}

/// Coalesces uninterrupted per-agent streaming `AssistantMessage` (`streaming: true -> true|false`)
/// and `AssistantThinking` chunks inside a micro-batch before touching SQLite, eliminating `O(B)`
/// redundant `DELETE + FTS + INSERT` thrashing for the same `item_id` within a 60ms batch.
pub(super) fn coalesce_live_replica_events(events: Vec<TimelineEvent>) -> Vec<TimelineEvent> {
    if events.len() <= 1 {
        return events;
    }
    let mut out: Vec<TimelineEvent> = Vec::with_capacity(events.len());
    let mut last_uninterrupted_by_agent: HashMap<String, usize> = HashMap::new();
    for ev in events {
        let mut replaced = false;
        if let Some(&prev_idx) = last_uninterrupted_by_agent.get(&ev.agent_id) {
            let prev = &out[prev_idx];
            if ev.seq >= prev.seq && ev.epoch == prev.epoch && ev.turn_id == prev.turn_id {
                replaced = match (&prev.payload, &ev.payload) {
                    (
                        TimelinePayload::AssistantMessage {
                            item_id: prev_id,
                            text: prev_text,
                            streaming: true,
                        },
                        TimelinePayload::AssistantMessage {
                            item_id: next_id,
                            text: next_text,
                            streaming: next_streaming,
                        },
                    ) => {
                        !prev_id.is_empty()
                            && prev_id == next_id
                            && (!*next_streaming || next_text.len() >= prev_text.len())
                    }
                    (
                        TimelinePayload::AssistantThinking {
                            item_id: prev_id,
                            text: prev_text,
                        },
                        TimelinePayload::AssistantThinking {
                            item_id: next_id,
                            text: next_text,
                        },
                    ) => {
                        !prev_id.is_empty()
                            && prev_id == next_id
                            && next_text.len() >= prev_text.len()
                    }
                    _ => false,
                };
            }
            if replaced {
                out[prev_idx] = ev;
                continue;
            }
        }
        let is_coalescable_head = matches!(
            &ev.payload,
            TimelinePayload::AssistantMessage {
                item_id,
                streaming: true,
                ..
            }
            | TimelinePayload::AssistantThinking { item_id, .. }
                if !item_id.is_empty()
        );
        let aid = ev.agent_id.clone();
        let idx = out.len();
        out.push(ev);
        if is_coalescable_head {
            last_uninterrupted_by_agent.insert(aid, idx);
        } else {
            // Any intervening event (`ToolCall`, `StatusChanged`, `UserPrompt`, finalized
            // message, or empty `item_id`) acts as a strict boundary for that `agent_id`.
            last_uninterrupted_by_agent.remove(&aid);
        }
    }
    out
}

fn execute_replica_batch(store: &OrbitStore, ops: &mut Vec<ReplicaWriteOp>) {
    let mut iter = ops.drain(..).peekable();

    while let Some(op) = iter.next() {
        match op {
            ReplicaWriteOp::UpsertTimelineLive {
                host_id,
                event,
                advance_contiguous,
                hosts,
            } => {
                let mut events = vec![event];
                let mut advance_targets: HashMap<String, u64> = HashMap::new();
                if advance_contiguous && events[0].seq > 0 {
                    advance_targets.insert(events[0].agent_id.clone(), events[0].seq);
                }

                while let Some(ReplicaWriteOp::UpsertTimelineLive {
                    host_id: next_host, ..
                }) = iter.peek()
                {
                    if next_host != &host_id {
                        break;
                    }
                    if let Some(ReplicaWriteOp::UpsertTimelineLive {
                        event: next_ev,
                        advance_contiguous: next_adv,
                        ..
                    }) = iter.next()
                    {
                        if next_adv && next_ev.seq > 0 {
                            let entry =
                                advance_targets.entry(next_ev.agent_id.clone()).or_insert(0);
                            *entry = (*entry).max(next_ev.seq);
                        }
                        events.push(next_ev);
                    }
                }
                let events = coalesce_live_replica_events(events);

                let res = retry_sqlite_busy(|| {
                    store.upsert_replica_timeline_events_batch_for_host(&host_id, &events)
                });
                match res {
                    Ok(()) => {
                        for (ag_id, max_seq) in advance_targets {
                            let advanced = store
                                .advance_replica_contiguous_seq_for_host(
                                    &host_id, &ag_id, max_seq, true,
                                )
                                .unwrap_or(false);
                            if !advanced {
                                clear_caught_up_on_persist_error(&hosts, &host_id, &ag_id);
                            }
                        }
                    }
                    Err(err) => {
                        tracing::warn!(
                            host_id = %host_id,
                            count = events.len(),
                            error = %err,
                            "failed to persist batched TimelineLive events to replica; resetting cursors"
                        );
                        let mut seen = std::collections::HashSet::new();
                        for ev in &events {
                            if seen.insert(ev.agent_id.clone()) {
                                let _ = store
                                    .clear_replica_contiguous_seq_for_host(&host_id, &ev.agent_id);
                                clear_caught_up_on_persist_error(&hosts, &host_id, &ev.agent_id);
                            }
                        }
                    }
                }
            }
            ReplicaWriteOp::UpsertClientHost { profile } => {
                let _ = retry_sqlite_busy(|| store.upsert_client_host(&profile));
            }
            ReplicaWriteOp::UpsertWorkspaces {
                host_id,
                workspaces,
            } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| {
                        store.upsert_replica_workspaces(&host_id, &workspaces)
                    });
                }
            }
            ReplicaWriteOp::UpsertSingleWorkspace { host_id, workspace } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| {
                        store.upsert_single_replica_workspace(&host_id, &workspace)
                    });
                }
            }
            ReplicaWriteOp::UpsertAgents { host_id, agents } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| store.upsert_replica_agents(&host_id, &agents));
                }
            }
            ReplicaWriteOp::UpsertSingleAgent { host_id, agent } => {
                if !host_id.is_empty() {
                    let _ =
                        retry_sqlite_busy(|| store.upsert_single_replica_agent(&host_id, &agent));
                }
            }
            ReplicaWriteOp::DeleteAgent { host_id, agent_id } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| store.delete_replica_agent(&host_id, &agent_id));
                }
            }
            ReplicaWriteOp::UpsertTimelineCatchup {
                host_id,
                agent_id,
                events,
                is_tail_jump,
                has_older_history,
                advance_contiguous_to,
                hosts,
            } => {
                let persist_res = if is_tail_jump {
                    retry_sqlite_busy(|| {
                        store.replace_replica_timeline_for_host(&host_id, &agent_id, &events)
                    })
                } else {
                    retry_sqlite_busy(|| {
                        store.upsert_replica_timeline_events_batch_for_host(&host_id, &events)
                    })
                };
                match persist_res {
                    Ok(()) => {
                        if let Some(ho) = has_older_history {
                            let _ = store.set_replica_has_older_for_host(&host_id, &agent_id, ho);
                        }
                        if let Some(max_seq) = advance_contiguous_to
                            && max_seq > 0
                        {
                            let advanced = store
                                .advance_replica_contiguous_seq_for_host(
                                    &host_id, &agent_id, max_seq, true,
                                )
                                .unwrap_or(false);
                            if !advanced {
                                clear_caught_up_on_persist_error(&hosts, &host_id, &agent_id);
                            }
                        }
                    }
                    Err(err) => {
                        tracing::warn!(
                            host_id = %host_id,
                            agent_id = %agent_id,
                            error = %err,
                            "failed to persist TimelineCatchup batch to replica; resetting contiguous cursor"
                        );
                        let _ = store.clear_replica_contiguous_seq_for_host(&host_id, &agent_id);
                        clear_caught_up_on_persist_error(&hosts, &host_id, &agent_id);
                    }
                }
            }
            ReplicaWriteOp::UpsertTimelineHistoryPage {
                host_id,
                agent_id,
                events,
                has_more_older,
            } => {
                if !events.is_empty() {
                    if let Err(err) = retry_sqlite_busy(|| {
                        store.upsert_replica_timeline_events_batch_for_host(&host_id, &events)
                    }) {
                        tracing::warn!(
                            host_id = %host_id,
                            agent_id = %agent_id,
                            error = %err,
                            "failed to persist TimelineHistoryPage batch to replica"
                        );
                    } else {
                        let _ = store.set_replica_has_older_for_host(
                            &host_id,
                            &agent_id,
                            has_more_older,
                        );
                    }
                } else {
                    let _ =
                        store.set_replica_has_older_for_host(&host_id, &agent_id, has_more_older);
                }
            }
            ReplicaWriteOp::ReplaceTimeline {
                host_id,
                agent_id,
                events,
                has_older,
                set_contiguous_seq,
            } => {
                if let Err(err) = retry_sqlite_busy(|| {
                    store.replace_replica_timeline_with_cursor_for_host(
                        &host_id,
                        &agent_id,
                        &events,
                        set_contiguous_seq,
                        has_older,
                    )
                }) {
                    tracing::warn!(
                        host_id = %host_id,
                        agent_id = %agent_id,
                        error = %err,
                        "failed to replace replica timeline"
                    );
                }
            }
            ReplicaWriteOp::UpsertThreadPrefsBatch { prefs } => {
                for pref in &prefs {
                    let _ = retry_sqlite_busy(|| store.upsert_client_thread_pref(pref));
                }
            }
            ReplicaWriteOp::SetThreadSeenSeqBatch { entries } => {
                for (host_id, agent_id, seen_seq, force_reset, now_ms) in &entries {
                    let _ = retry_sqlite_busy(|| {
                        store.set_client_thread_seen_seq(
                            host_id,
                            agent_id,
                            *seen_seq,
                            *force_reset,
                            *now_ms,
                        )
                    });
                }
            }
            ReplicaWriteOp::MigrateThreadPref {
                host_id,
                old_agent_id,
                new_agent_id,
            } => {
                let _ = retry_sqlite_busy(|| {
                    store.migrate_client_thread_pref(&host_id, &old_agent_id, &new_agent_id)
                });
            }
            ReplicaWriteOp::ClearHostReplica { host_id } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| store.clear_host_replica(&host_id));
                }
            }
            ReplicaWriteOp::ClearHostTimelineReplica { host_id } => {
                if !host_id.is_empty() {
                    let _ = retry_sqlite_busy(|| store.clear_host_timeline_replica(&host_id));
                }
            }
            ReplicaWriteOp::Flush(done_tx) => {
                let _ = done_tx.send(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::TimelinePayload;

    #[test]
    fn failed_timeline_replacement_preserves_events_and_cursor() {
        let store = OrbitStore::open_in_memory().expect("replica store");
        let (host, agent) = ("host_a", "ag_a");
        let event = TimelineEvent {
            seq: 4,
            epoch: 0,
            agent_id: agent.to_string(),
            turn_id: None,
            timestamp: chrono::Utc::now(),
            payload: TimelinePayload::UserPrompt {
                message_id: "msg_a".to_string(),
                text: "original prompt".to_string(),
                badges: Vec::new(),
            },
        };
        store
            .replace_replica_timeline_for_host(host, agent, std::slice::from_ref(&event))
            .expect("original timeline");
        store
            .set_replica_has_older_for_host(host, agent, true)
            .expect("original history flag");

        let invalid = TimelineEvent {
            seq: u64::MAX,
            ..event
        };
        execute_replica_batch(
            &store,
            &mut vec![ReplicaWriteOp::ReplaceTimeline {
                host_id: host.to_string(),
                agent_id: agent.to_string(),
                events: vec![invalid],
                has_older: Some(false),
                set_contiguous_seq: Some(1),
            }],
        );

        let events = store
            .fetch_replica_timeline_for_host(host, agent, 10)
            .expect("persisted timeline");
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].seq, 4);
        assert_eq!(
            store
                .get_replica_contiguous_seq_for_host(host, agent)
                .expect("cursor"),
            4
        );
        assert!(
            store
                .get_replica_has_older_for_host(host, agent)
                .expect("history flag")
        );
    }
}
