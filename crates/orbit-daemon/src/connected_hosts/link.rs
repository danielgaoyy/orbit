//! Persistent peer connections, status updates and inbound events.

use std::sync::{Arc, Weak};
use std::time::Duration;

use chrono::Utc;
use orbit_protocol::{ConnectedHostStatus, HostInfo, WireMessage};
use orbit_store::StoredConnectedHost;
use tokio::sync::{broadcast, mpsc};
use tracing::{info, warn};

use super::{
    ConnectedHostsManager, LiveHostLink, PendingRpcs, RemoteHostEvent, build_summary,
    connect_to_peer_daemon, extract_response_request_id, is_peer_auth_rejection,
};

impl ConnectedHostsManager {
    pub(super) async fn restart_link_task(self: &Arc<Self>, row: StoredConnectedHost) {
        let mut links = self.links.write().await;
        let pending_rpcs = Arc::new(PendingRpcs::default());
        let registration_id = row.registration_id.clone();
        let mut link = LiveHostLink {
            mesh_id: row.mesh_id.clone(),
            host_id: row.host_id.clone(),
            status: ConnectedHostStatus::Disabled,
            last_error: None,
            remote_info: None,
            tx: None,
            pending_rpcs: Arc::clone(&pending_rpcs),
            abort_handle: None,
        };
        if row.enabled {
            let connection = LinkTask::new(self, pending_rpcs);
            let task = tokio::spawn(connection.run(row));
            link.status = ConnectedHostStatus::Connecting;
            link.abort_handle = Some(task.abort_handle());
        }
        // Publish the replacement before the new task can report a state change.
        links.insert(registration_id, link);
    }
}

// The manager owns the task's abort handle. Do not retain it while dialing,
// waiting for traffic or backing off between attempts.
struct LinkTask {
    manager: Weak<ConnectedHostsManager>,
    self_host_id: String,
    remote_events_tx: broadcast::Sender<RemoteHostEvent>,
    pending_rpcs: Arc<PendingRpcs>,
}

impl LinkTask {
    fn new(manager: &Arc<ConnectedHostsManager>, pending_rpcs: Arc<PendingRpcs>) -> Self {
        Self {
            manager: Arc::downgrade(manager),
            self_host_id: manager.self_host_id.clone(),
            remote_events_tx: manager.remote_events_tx.clone(),
            pending_rpcs,
        }
    }

    fn owns(&self, link: &LiveHostLink) -> bool {
        // The registration ID survives restart, but its waiter table does not.
        Arc::ptr_eq(&self.pending_rpcs, &link.pending_rpcs)
    }

    async fn run(self, mut row: StoredConnectedHost) {
        let mut backoff_secs = 1u64;
        loop {
            self.set_link_state(
                &row.registration_id,
                ConnectedHostStatus::Connecting,
                None,
                None,
                None,
            )
            .await;

            let mut auth_rejected = false;
            match connect_to_peer_daemon(&row, &self.self_host_id).await {
                Ok((host_info, tx, rx)) => {
                    // Verify pinned host_id identity to prevent silent MITM / identity swap
                    if let Some(ref pinned) = row.host_id
                        && pinned != &host_info.host_id
                    {
                        let msg = format!(
                            "pinned host identity mismatch: expected `{pinned}`, got `{}`",
                            host_info.host_id
                        );
                        warn!(reg_id = %row.registration_id, "{msg}");
                        self.set_link_state(
                            &row.registration_id,
                            ConnectedHostStatus::Error,
                            Some(msg),
                            None,
                            None,
                        )
                        .await;
                        return;
                    }
                    if row.host_id.is_none() {
                        row.host_id = Some(host_info.host_id.clone());
                    }

                    let remote_host_id = host_info.host_id.clone();
                    info!(
                        reg_id = %row.registration_id,
                        remote_host = %remote_host_id,
                        label = %row.label,
                        "Daemon-to-Daemon fleet mesh link ONLINE"
                    );
                    backoff_secs = 1;
                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Online,
                        None,
                        Some(host_info),
                        Some(tx.clone()),
                    )
                    .await;

                    run_online_link(
                        &self.manager,
                        &row.registration_id,
                        &row.mesh_id,
                        &remote_host_id,
                        &tx,
                        rx,
                        &self.pending_rpcs,
                        &self.remote_events_tx,
                    )
                    .await;

                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Connecting,
                        Some("connection lost; reconnecting".into()),
                        None,
                        None,
                    )
                    .await;
                }
                Err(e) => {
                    auth_rejected = is_peer_auth_rejection(&e);
                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Error,
                        Some(e.to_string()),
                        None,
                        None,
                    )
                    .await;
                }
            }

            if auth_rejected {
                // Auth rejections (revoked/expired scoped mesh token) will not self-heal until a
                // client issues a fresh token via `SyncMeshMembers` (which immediately replaces
                // this task). Back off aggressively (15s -> 60s -> 240s -> 900s) so stale links
                // never burn Relay / VPN bandwidth in a tight retry loop.
                backoff_secs = if backoff_secs < 15 {
                    15
                } else {
                    backoff_secs.saturating_mul(4).min(900)
                };
            }
            tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
            if !auth_rejected {
                backoff_secs = backoff_secs.saturating_mul(2).min(60);
            }
        }
    }

    async fn set_link_state(
        &self,
        registration_id: &str,
        status: ConnectedHostStatus,
        last_error: Option<String>,
        remote_info: Option<HostInfo>,
        tx: Option<mpsc::Sender<WireMessage>>,
    ) {
        let Some(manager) = self.manager.upgrade() else {
            return;
        };
        let (pin, disconnected) = {
            let mut links = manager.links.write().await;
            let Some(link) = links
                .get_mut(registration_id)
                .filter(|link| self.owns(link))
            else {
                return;
            };
            let pin = link.host_id.is_none();
            link.status = status;
            link.last_error = last_error;
            if let Some(ref info) = remote_info {
                link.host_id = Some(info.host_id.clone());
            }
            link.remote_info = remote_info.clone();
            // Detach the writer and drain registrations under the same lock used
            // to admit RPCs. No request can slip into the old connection afterward.
            let disconnected = if link.tx.is_some() && tx.is_none() {
                self.pending_rpcs.clear();
                link.host_id
                    .as_ref()
                    .map(|host_id| RemoteHostEvent::HostDisconnected {
                        mesh_id: link.mesh_id.clone(),
                        host_id: host_id.clone(),
                        reason: "connection dropped".into(),
                    })
            } else {
                None
            };
            link.tx = tx;
            (pin, disconnected)
        };
        if let Some(event) = disconnected {
            let _ = self.remote_events_tx.send(event);
        }
        if pin && let Some(info) = &remote_info {
            let _ = manager
                .store
                .pin_connected_host_id(registration_id, &info.host_id);
        }
        if let Ok(Some(row)) = manager.store.get_connected_host(registration_id) {
            if let Some(info) = &remote_info
                && ((!info.hostname.is_empty()
                    && row.cached_hostname.as_deref() != Some(info.hostname.as_str()))
                    || (!info.available_providers.is_empty()
                        && row.cached_providers != info.available_providers))
            {
                let _ = manager.store.update_connected_host_cache(
                    registration_id,
                    &info.host_id,
                    &info.hostname,
                    &info.available_providers,
                );
            }
            let links = manager.links.read().await;
            let Some(link) = links.get(registration_id).filter(|link| self.owns(link)) else {
                return;
            };
            let summary = build_summary(&row, Some(link));
            let _ = manager
                .status_updates_tx
                .send((row.mesh_id.clone(), summary));
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_online_link(
    manager_weak: &Weak<ConnectedHostsManager>,
    registration_id: &str,
    mesh_id: &str,
    remote_host_id: &str,
    tx: &mpsc::Sender<WireMessage>,
    mut rx: mpsc::Receiver<WireMessage>,
    pending_rpcs: &PendingRpcs,
    remote_events_tx: &broadcast::Sender<RemoteHostEvent>,
) {
    // Keepalive ping loop + inbound frame demuxer + liveness watchdog
    const MESH_INBOUND_LIVENESS_TIMEOUT: Duration = Duration::from_secs(50);
    let mut ping_interval = tokio::time::interval(Duration::from_secs(15));
    let mut last_inbound = tokio::time::Instant::now();
    loop {
        tokio::select! {
            maybe_msg = rx.recv() => {
                let Some(msg) = maybe_msg else { break; };
                last_inbound = tokio::time::Instant::now();
                if let Some(req_id) = extract_response_request_id(&msg)
                    && let Some(waiter) = pending_rpcs.take(req_id)
                {
                    let _ = waiter.send(msg);
                    continue;
                }
                match msg {
                    WireMessage::AgentUpdated { agent } => {
                        let _ = remote_events_tx.send(RemoteHostEvent::AgentUpdated {
                            mesh_id: mesh_id.to_owned(),
                            host_id: remote_host_id.to_owned(),
                            agent,
                        });
                    }
                    WireMessage::TimelineLive { event } => {
                        let _ = remote_events_tx.send(RemoteHostEvent::TimelineLive {
                            mesh_id: mesh_id.to_owned(),
                            host_id: remote_host_id.to_owned(),
                            event,
                        });
                    }
                    WireMessage::HostCapabilitiesUpdated {
                        available_providers,
                        ..
                    } => {
                        if let Some(manager) = manager_weak.upgrade() {
                            let hostname = {
                                let mut links = manager.links.write().await;
                                if let Some(link) = links.get_mut(registration_id) {
                                    if let Some(ref mut info) = link.remote_info {
                                        info.available_providers = available_providers.clone();
                                        Some(info.hostname.clone())
                                    } else {
                                        None
                                    }
                                } else {
                                    None
                                }
                            };
                            if let Ok(Some(row)) = manager.store.get_connected_host(registration_id)
                            {
                                let hname = hostname
                                    .or(row.cached_hostname.clone())
                                    .unwrap_or_default();
                                let _ = manager.store.update_connected_host_cache(
                                    registration_id,
                                    remote_host_id,
                                    &hname,
                                    &available_providers,
                                );
                                if let Ok(Some(updated_row)) =
                                    manager.store.get_connected_host(registration_id)
                                {
                                    let links = manager.links.read().await;
                                    if let Some(link) = links.get(registration_id) {
                                        let summary = build_summary(&updated_row, Some(link));
                                        let _ = manager
                                            .status_updates_tx
                                            .send((updated_row.mesh_id.clone(), summary));
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ = ping_interval.tick() => {
                let ts_ms = Utc::now().timestamp_millis().max(0) as u64;
                // A full queue already has outbound traffic. Keep draining replies
                // and polling the inbound deadline until the next keepalive tick.
                if let Err(mpsc::error::TrySendError::Closed(_)) = tx.try_send(WireMessage::Ping { ts_ms }) {
                    break;
                }
            }
            _ = tokio::time::sleep_until(last_inbound + MESH_INBOUND_LIVENESS_TIMEOUT) => {
                warn!(
                    reg_id = %registration_id,
                    remote_host = %remote_host_id,
                    "Daemon-to-Daemon fleet mesh link timed out without inbound traffic; reconnecting"
                );
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    use super::super::rpc_tests::{online_peer, saved_peer};

    async fn current_task(manager: &Arc<ConnectedHostsManager>) -> LinkTask {
        let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
        LinkTask::new(manager, pending)
    }

    #[tokio::test]
    async fn stale_task_cannot_publish_a_state_after_the_peer_was_disabled() {
        let (_dir, manager, _rx) = online_peer().await;
        let old = current_task(&manager).await;
        let mut row = saved_peer();
        row.enabled = false;
        manager
            .store
            .upsert_connected_host(&row)
            .expect("save disabled peer");
        manager.restart_link_task(row).await;
        let mut notifications = manager.status_updates_tx.subscribe();
        old.set_link_state(
            "registration",
            ConnectedHostStatus::Error,
            Some("late".into()),
            None,
            None,
        )
        .await;
        let links = manager.links.read().await;
        assert_eq!(links["registration"].status, ConnectedHostStatus::Disabled);
        assert!(notifications.try_recv().is_err());
    }

    #[tokio::test]
    async fn disconnect_includes_registrations_until_the_writer_is_detached() {
        let (_dir, manager, _rx) = online_peer().await;
        let task = current_task(&manager).await;
        let mut events = manager.remote_events_tx.subscribe();
        // Simulate the last registration accepted before the disconnect takes the lock.
        let mut rpc = task
            .pending_rpcs
            .register(Uuid::new_v4())
            .expect("late caller");
        task.set_link_state(
            "registration",
            ConnectedHostStatus::Connecting,
            Some("lost".into()),
            None,
            None,
        )
        .await;
        assert!(matches!(
            rpc.reply.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Closed)
        ));
        assert!(
            matches!(events.try_recv(), Ok(RemoteHostEvent::HostDisconnected {mesh_id, host_id, ..}) if mesh_id=="mesh" && host_id=="peer")
        );
        assert!(manager.links.read().await["registration"].tx.is_none());
        task.set_link_state(
            "registration",
            ConnectedHostStatus::Connecting,
            None,
            None,
            None,
        )
        .await;
        assert!(events.try_recv().is_err(), "only one disconnect per link");
    }

    #[tokio::test]
    async fn a_full_queue_during_keepalive_does_not_block_replies_or_eof() {
        let pending = Arc::new(PendingRpcs::default());
        let request_id = Uuid::new_v4();
        let mut rpc = pending.register(request_id).expect("register");
        let (tx, mut out) = mpsc::channel(1);
        tx.try_send(WireMessage::ListModels { request_id })
            .expect("fill queue");
        let (incoming, rx) = mpsc::channel(1);
        let (events, _) = broadcast::channel(1);
        let manager_weak = Weak::new();
        let online = run_online_link(
            &manager_weak,
            "reg",
            "mesh",
            "peer",
            &tx,
            rx,
            &pending,
            &events,
        );
        tokio::pin!(online);
        // Keep the queue full through the interval's immediate first tick.
        tokio::select! {
            biased;
            _ = &mut online => panic!("a busy writer must not disconnect the peer"),
            _ = tokio::time::sleep(Duration::from_millis(20)) => {}
        }
        incoming
            .try_send(WireMessage::Ack { request_id })
            .expect("enqueue reply");
        drop(incoming);
        tokio::time::timeout(Duration::from_secs(1), online)
            .await
            .expect("reader must still process replies and EOF");
        assert!(
            matches!(rpc.reply.try_recv(), Ok(WireMessage::Ack {request_id: id}) if id == request_id)
        );
        assert!(
            matches!(out.try_recv(), Ok(WireMessage::ListModels {request_id: id}) if id == request_id)
        );
        assert!(out.try_recv().is_err());
    }

    #[tokio::test]
    async fn keepalive_sends_a_ping_and_exits_if_the_writer_is_gone() {
        let pending = PendingRpcs::default();
        let (events, _) = broadcast::channel(1);
        let (tx, mut out) = mpsc::channel(1);
        let (_incoming, rx) = mpsc::channel(1);
        let manager_weak = Weak::new();
        let online = run_online_link(
            &manager_weak,
            "reg",
            "mesh",
            "peer",
            &tx,
            rx,
            &pending,
            &events,
        );
        tokio::select! {
            _ = online => panic!("healthy peer closed"),
            msg = out.recv() => assert!(matches!(msg, Some(WireMessage::Ping { .. }))),
            _ = tokio::time::sleep(Duration::from_secs(1)) => panic!("no initial ping"),
        }
        drop(out);
        let (_incoming, rx) = mpsc::channel(1);
        let manager_weak = Weak::new();
        let online = run_online_link(
            &manager_weak,
            "reg",
            "mesh",
            "peer",
            &tx,
            rx,
            &pending,
            &events,
        );
        tokio::time::timeout(Duration::from_secs(1), online)
            .await
            .expect("closed writer");
    }
}
