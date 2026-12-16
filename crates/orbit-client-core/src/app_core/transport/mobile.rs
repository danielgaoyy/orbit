//! App visibility and network transitions for mobile clients.

use super::*;

struct ConnectedRefresh {
    host_id: String,
    handle: HostSessionHandle,
    conn_gen: u64,
    is_local: bool,
    timelines: Vec<(String, u64)>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RefreshReason {
    Foreground,
    NetworkChange,
}

impl OrbitAppCore {
    fn prepare_mobile_refresh(
        &self,
        host_id: &str,
        h: &mut HostMemoryState,
    ) -> Option<ConnectedRefresh> {
        if h.profile.state == HostConnectionState::Disconnected {
            return None;
        }
        Some(ConnectedRefresh {
            host_id: host_id.to_owned(),
            handle: h.session.clone()?,
            conn_gen: h.session_gen,
            is_local: h.is_local,
            timelines: self.prepare_timeline_catchups(h),
        })
    }

    fn refresh_connected_host(self: &Arc<Self>, refresh: ConnectedRefresh, reason: RefreshReason) {
        let ConnectedRefresh {
            host_id,
            handle,
            conn_gen,
            is_local,
            timelines,
        } = refresh;
        if reason == RefreshReason::Foreground {
            self.flush_host_outbox(&host_id);
        }
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            let mut rx = handle.subscribe_wire();
            if handle
                .send_wire(WireMessage::Ping {
                    ts_ms: unix_ms_now(),
                })
                .await
                .is_err()
            {
                core.handle_unexpected_disconnect(&host_id, Some(conn_gen));
                return;
            }
            match reason {
                RefreshReason::NetworkChange => refresh_agents(&handle).await,
                RefreshReason::Foreground => {
                    refresh_host_overview(&handle).await;
                    let draft_sync_ok = core
                        .hosts
                        .read()
                        .ok()
                        .and_then(|g| g.get(&host_id).map(|h| h.composer_draft_sync_supported))
                        .unwrap_or(false);
                    if draft_sync_ok {
                        let _ = handle.send_wire(WireMessage::ListComposerDrafts).await;
                    }
                }
            }
            send_timeline_subscriptions(&handle, timelines).await;
            if !is_local && !Self::wait_inbound_liveness(&mut rx, Duration::from_secs(4)).await {
                core.handle_unexpected_disconnect(&host_id, Some(conn_gen));
            }
        });
    }

    async fn wait_inbound_liveness(
        rx: &mut tokio::sync::broadcast::Receiver<ClientInboundEvent>,
        timeout: Duration,
    ) -> bool {
        matches!(
            tokio::time::timeout(timeout, rx.recv()).await,
            Ok(
                Ok(ClientInboundEvent::Wire(_) | ClientInboundEvent::Terminal(_))
                    | Err(tokio::sync::broadcast::error::RecvError::Lagged(_))
            )
        )
    }

    /// Invoked when a mobile client returns to foreground:
    /// - Resets `reconnect_attempt = 0` and immediately reconnects disconnected hosts (preempting stalled dials).
    /// - Sends a fresh `Ping` + `ListWorkspaces` + `ListAgents` (plus active timeline catch-ups)
    ///   on connected hosts and verifies remote inbound liveness within 4s so suspended mobile
    ///   sockets immediately detect staleness or catch up.
    pub fn on_app_foreground(self: &Arc<Self>) {
        self.notifications
            .app_in_background
            .store(false, Ordering::Release);
        let had_bg_changes = self
            .notifications
            .pending_bg_resync
            .swap(false, Ordering::AcqRel);
        let is_online = self.network_online.load(Ordering::Relaxed);

        let mut reconnect_ids: Vec<(String, bool)> = Vec::new();
        let mut connected = Vec::new();
        let mut resync_hosts: Vec<(String, Option<String>)> = Vec::new();

        if let Ok(mut guard) = self.hosts.write() {
            for (host_id, h) in guard.iter_mut() {
                if had_bg_changes {
                    resync_hosts.push((host_id.clone(), h.active_timeline_agent_id.clone()));
                }
                if let Some(refresh) = self.prepare_mobile_refresh(host_id, h) {
                    connected.push(refresh);
                } else if is_online {
                    h.reconnect_attempt = 0;
                    h.ssh_heal_attempted = false;
                    if !h.connecting_in_flight {
                        reconnect_ids.push((host_id.clone(), false));
                    } else if h
                        .connect_started_at
                        .is_some_and(|t| t.elapsed() >= Duration::from_secs(5))
                    {
                        reconnect_ids.push((host_id.clone(), true));
                    }
                }
            }
        }

        if had_bg_changes {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            for (hid, active_agent) in resync_hosts {
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: hid.clone(),
                });
                if let Some(agent_id) = active_agent {
                    self.emit(|revision| CoreNotification::TimelineChanged {
                        revision,
                        host_id: hid,
                        agent_id,
                    });
                }
            }
        }

        for (host_id, force_preempt) in reconnect_ids {
            self.connect_host_async_with_options(host_id, force_preempt);
        }

        for refresh in connected {
            self.refresh_connected_host(refresh, RefreshReason::Foreground);
        }
        if is_online {
            self.schedule_cloud_auto_sync(true);
        }
    }

    /// Invoked when a mobile client enters background: pauses UI emissions, background pollers,
    /// reconnect timers, and idle keepalive pings, then flushes queued replica writes and runs a
    /// passive SQLite WAL checkpoint without dropping active Noise E2EE sessions.
    pub fn on_app_background(&self) {
        self.mark_app_background();
        self.flush_mobile_replica();
    }

    pub fn mark_app_background(&self) {
        self.notifications
            .app_in_background
            .store(true, Ordering::Release);
    }

    pub fn flush_mobile_replica(&self) {
        self.replica_writer.flush_sync();
        let _ = self.store.checkpoint_passive();
    }

    /// Invoked when mobile network reachability changes (e.g. Wi-Fi <-> Cellular).
    pub fn on_network_changed(self: &Arc<Self>) {
        self.on_network_state_changed_inner(true, false, true);
    }

    /// Reachability- and bearer-aware mobile network transition handler:
    /// - When offline (`is_online == false`), suppresses reconnect dials to save battery.
    /// - Preserves cold-start handshakes younger than `1.5s` when bearer did not change.
    /// - Passes `is_cellular` into Happy Eyeballs routing so cellular connects race Relay at `0ms`.
    pub fn on_network_state_changed(self: &Arc<Self>, is_online: bool, is_cellular: bool) {
        self.on_network_state_changed_inner(is_online, is_cellular, false);
    }

    fn on_network_state_changed_inner(
        self: &Arc<Self>,
        is_online: bool,
        is_cellular: bool,
        force_preempt_young: bool,
    ) {
        let prev_cellular = self
            .network_is_cellular
            .swap(is_cellular, Ordering::Relaxed);
        self.network_online.store(is_online, Ordering::Release);
        if !is_online || self.notifications.app_in_background.load(Ordering::Relaxed) {
            return;
        }
        let bearer_changed = prev_cellular != is_cellular;

        let mut reconnect_ids: Vec<(String, bool)> = Vec::new();
        let mut connected = Vec::new();

        if let Ok(mut guard) = self.hosts.write() {
            for (host_id, h) in guard.iter_mut() {
                h.reconnect_attempt = 0;
                h.ssh_heal_attempted = false;
                if let Some(refresh) = self.prepare_mobile_refresh(host_id, h) {
                    connected.push(refresh);
                } else if !h.connecting_in_flight {
                    reconnect_ids.push((host_id.clone(), false));
                } else if force_preempt_young
                    || bearer_changed
                    || h.connect_started_at
                        .is_some_and(|t| t.elapsed() >= Duration::from_millis(1500))
                {
                    reconnect_ids.push((host_id.clone(), true));
                }
            }
        }

        for (host_id, force_preempt) in reconnect_ids {
            self.connect_host_async_with_options(host_id, force_preempt);
        }

        for refresh in connected {
            self.refresh_connected_host(refresh, RefreshReason::NetworkChange);
        }
    }
}
