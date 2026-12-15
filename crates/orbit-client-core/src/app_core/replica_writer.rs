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

use orbit_protocol::{AgentSummary, TimelineEvent, WorkspaceSummary};
use orbit_store::{ClientThreadPref, OrbitStore, StoreError, StoredHostProfile};
use tokio::sync::mpsc;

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
    Flush(std::sync::mpsc::SyncSender<()>),
}

pub(super) struct ReplicaWriter {
    tx: mpsc::UnboundedSender<ReplicaWriteOp>,
}

impl ReplicaWriter {
    pub(super) fn new(store: Arc<OrbitStore>, runtime: &tokio::runtime::Runtime) -> Self {
        let (tx, mut rx) = mpsc::unbounded_channel::<ReplicaWriteOp>();
        runtime.spawn_blocking(move || {
            let mut batch: Vec<ReplicaWriteOp> = Vec::with_capacity(64);
            while let Some(first) = rx.blocking_recv() {
                let mut should_coalesce_live =
                    matches!(first, ReplicaWriteOp::UpsertTimelineLive { .. });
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
                // Micro-batch streaming live timeline chunks for 60ms on mobile to cut SQLite fsyncs
                // by ~5-10x during token streaming, while bypassing immediately on Flush.
                if should_coalesce_live && batch.len() < 128 {
                    let deadline = std::time::Instant::now() + Duration::from_millis(60);
                    while batch.len() < 128 {
                        let remaining =
                            deadline.saturating_duration_since(std::time::Instant::now());
                        if remaining.is_zero() {
                            break;
                        }
                        std::thread::sleep(remaining.min(Duration::from_millis(15)));
                        let mut saw_flush = false;
                        while batch.len() < 128 {
                            match rx.try_recv() {
                                Ok(op) => {
                                    if matches!(op, ReplicaWriteOp::Flush(_)) {
                                        saw_flush = true;
                                    }
                                    batch.push(op);
                                }
                                Err(_) => break,
                            }
                        }
                        if saw_flush {
                            break;
                        }
                    }
                }
                execute_replica_batch(&store, &mut batch);
            }
        });
        Self { tx }
    }

    pub(super) fn enqueue(&self, op: ReplicaWriteOp) {
        let _ = self.tx.send(op);
    }

    /// Block until all previously enqueued replica writes have committed to SQLite.
    /// Used by synchronous test helpers (`handle_inbound_wire`) and shutdown paths — never
    /// call from an async Tokio worker thread.
    pub(super) fn flush_sync(&self) {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        if self.tx.send(ReplicaWriteOp::Flush(tx)).is_ok() {
            let _ = rx.recv_timeout(Duration::from_secs(10));
        }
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
