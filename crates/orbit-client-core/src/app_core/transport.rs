//! Multi-host connection lifecycle, reconnect backoff, wire outbox, and sync state.

use super::*;

pub(super) fn take_reconnect_requests(host: &mut HostMemoryState) -> Vec<WireMessage> {
    let mut requests = std::mem::take(&mut host.transient_requests);
    // Subscriptions are rebuilt from the host's current cursor and cache state.
    requests.retain(|request| !matches!(request, WireMessage::SubscribeProviderSubagent { .. }));
    requests
}

pub(super) fn has_usable_direct_endpoints(profile: &SavedHostProfile) -> bool {
    profile
        .custom_direct_endpoint
        .as_deref()
        .is_some_and(|ep| !ep.trim().is_empty())
        || profile
            .direct_endpoints
            .iter()
            .any(|ep| !ep.trim().is_empty() && !orbit_crypto::is_tun_benchmark_endpoint(ep))
}

pub(super) fn initial_connecting_state(profile: &SavedHostProfile) -> HostConnectionState {
    if matches!(profile.route_mode, HostRouteMode::RelayOnly)
        || (!has_usable_direct_endpoints(profile)
            && profile
                .ssh_alias
                .as_deref()
                .is_none_or(|s| s.trim().is_empty()))
    {
        HostConnectionState::ConnectingRelay
    } else {
        HostConnectionState::ConnectingDirect
    }
}

pub(super) fn reconcile_welcome_direct_endpoints(
    current: &[String],
    welcome_endpoints: &[String],
    is_local: bool,
    connected_direct: bool,
) -> Vec<String> {
    let normalized_welcome: Vec<String> = welcome_endpoints
        .iter()
        .map(|ep| orbit_crypto::normalize_ws_endpoint(ep))
        .filter(|ep| !ep.is_empty() && !orbit_crypto::is_tun_benchmark_endpoint(ep))
        .collect();
    let fresh_shareable = filter_shareable_endpoints(&normalized_welcome);

    let keep_loopback = is_local || connected_direct;
    let mut updated = Vec::new();
    if !fresh_shareable.is_empty() {
        if keep_loopback {
            for ep in current {
                if is_loopback_endpoint(ep) && !updated.contains(ep) {
                    updated.push(ep.clone());
                }
            }
        }
        for ep in fresh_shareable {
            if !updated.contains(&ep) {
                updated.push(ep);
            }
        }
        for ep in filter_shareable_endpoints(current) {
            if !updated.contains(&ep) {
                updated.push(ep);
            }
        }
    } else if !normalized_welcome.is_empty()
        && normalized_welcome.iter().all(|ep| is_loopback_endpoint(ep))
    {
        if is_local {
            for ep in normalized_welcome {
                if !updated.contains(&ep) {
                    updated.push(ep);
                }
            }
        } else if connected_direct {
            for ep in current {
                if is_loopback_endpoint(ep) && !updated.contains(ep) {
                    updated.push(ep.clone());
                }
            }
        }
    } else {
        for ep in current {
            if !orbit_crypto::is_tun_benchmark_endpoint(ep) && !updated.contains(ep) {
                updated.push(ep.clone());
            }
        }
    }
    updated
}

pub(super) struct ConnectAttemptGuard {
    pub(super) core: Arc<OrbitAppCore>,
    pub(super) host_id: String,
    pub(super) attempt_gen: u64,
    pub(super) dial_gen: u64,
    pub(super) active: bool,
}

impl ConnectAttemptGuard {
    pub(super) fn defuse(&mut self) {
        self.active = false;
    }
}

impl Drop for ConnectAttemptGuard {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        if let Ok(mut guard) = self.core.hosts.write()
            && let Some(h) = guard.get_mut(&self.host_id)
            && h.connect_attempt_gen == self.attempt_gen
            && h.session_gen == self.dial_gen
        {
            h.connecting_in_flight = false;
            h.connect_started_at = None;
            h.connect_abort = None;
            if h.session.is_none() {
                h.profile.state = HostConnectionState::Disconnected;
            }
        }
    }
}

pub(super) fn should_strip_remote_loopback(
    is_local: bool,
    ssh_alias: Option<&str>,
    route_mode: HostRouteMode,
    relay_url: Option<&str>,
    direct_endpoints: &[String],
) -> bool {
    !is_local
        && (ssh_alias.is_some_and(|s| !s.trim().is_empty())
            || matches!(
                route_mode,
                HostRouteMode::SshTunnel | HostRouteMode::RelayOnly
            )
            || relay_url.is_some_and(|r| !r.trim().is_empty())
            || direct_endpoints.iter().any(|ep| {
                !is_loopback_endpoint(ep) && !crate::cloud_sync::is_tun_benchmark_endpoint(ep)
            }))
}

pub(super) fn read_local_host_identity_pair_in(orbit_dir: &Path) -> Option<(String, String)> {
    let raw = std::fs::read_to_string(orbit_dir.join("host-keypair.json")).ok()?;
    let kp: orbit_crypto::HostIdentityKeypair = serde_json::from_str(&raw).ok()?;
    let host_id = kp.host_id().ok()?;
    Some((host_id, kp.public_key_b64))
}

pub(super) fn read_local_host_identity_and_secret() -> (Option<(String, String)>, Option<String>) {
    let Some(orbit_dir) = crate::desktop_ops::resolve_orbit_home_dir() else {
        return (None, None);
    };
    let identity = read_local_host_identity_pair_in(&orbit_dir);
    let secret = crate::desktop_ops::read_local_daemon_pairing_secret_in(&orbit_dir);
    (identity, secret)
}

pub(super) fn should_adopt_daemon_relay(
    current: Option<&str>,
    daemon_relay: &str,
    is_local: bool,
    has_pending_override: bool,
) -> bool {
    let daemon_trimmed = daemon_relay.trim();
    if daemon_trimmed.is_empty() || has_pending_override {
        return false;
    }
    let Some(cur) = current.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    if cur == daemon_trimmed {
        return false;
    }
    if is_legacy_ssh_relay_without_ft(cur) && !is_legacy_ssh_relay_without_ft(daemon_trimmed) {
        return true;
    }
    is_local && !is_legacy_ssh_relay_without_ft(daemon_trimmed)
}

struct TimelineSubscriptions {
    timelines: Vec<(String, u64)>,
    parents: Vec<String>,
    subagents: Vec<(String, String, u64)>,
}

impl TimelineSubscriptions {
    async fn send(self, handle: &HostSessionHandle) {
        for (agent_id, since_seq) in self.timelines {
            let _ = handle
                .send_wire(WireMessage::SubscribeTimeline {
                    request_id: Uuid::new_v4(),
                    agent_id,
                    since_seq,
                    tail_limit: Some(300),
                })
                .await;
        }
        for parent_agent_id in self.parents {
            let _ = handle
                .send_wire(WireMessage::ListProviderSubagents {
                    request_id: Uuid::new_v4(),
                    parent_agent_id,
                })
                .await;
        }
        for (parent_agent_id, subagent_id, since_seq) in self.subagents {
            let _ = handle
                .send_wire(WireMessage::SubscribeProviderSubagent {
                    request_id: Uuid::new_v4(),
                    parent_agent_id,
                    subagent_id,
                    since_seq,
                    after_seq: None,
                })
                .await;
        }
    }
}

async fn refresh_host_state(handle: &HostSessionHandle) {
    let _ = handle
        .send_wire(WireMessage::GetHostSyncState {
            request_id: Uuid::new_v4(),
        })
        .await;
    let _ = handle
        .send_wire(WireMessage::ListWorkspaces {
            request_id: Uuid::new_v4(),
            include_archived: true,
            include_background: false,
        })
        .await;
    let _ = handle
        .send_wire(WireMessage::ListAgents {
            request_id: Uuid::new_v4(),
            workspace_id: None,
            include_archived: true,
            include_background: false,
            parent_agent_id: None,
        })
        .await;
    let _ = handle
        .send_wire(WireMessage::ListPendingPermissions {
            request_id: Uuid::new_v4(),
            agent_id: None,
        })
        .await;
}

impl OrbitAppCore {
    // Update catchup state while the host generation is locked. Send only after unlocking.
    fn prepare_timeline_subscriptions(&self, host: &mut HostMemoryState) -> TimelineSubscriptions {
        let timelines = self.collect_timeline_resubscriptions(host);
        for (aid, since_seq) in &timelines {
            host.caught_up_agents.remove(aid);
            if *since_seq == 0 {
                host.pending_tail_catchups.insert(aid.clone());
            }
        }
        TimelineSubscriptions {
            timelines,
            parents: collect_running_provider_subagent_parents(host),
            subagents: collect_provider_subagent_resubscriptions(host),
        }
    }

    pub(super) async fn resync_after_lag(
        &self,
        host_id: &str,
        conn_gen: u64,
        handle: &HostSessionHandle,
    ) {
        let (draft_sync_ok, subscriptions) = {
            let Ok(mut hosts) = self.hosts.write() else {
                return;
            };
            let Some(h) = hosts.get_mut(host_id).filter(|h| h.session_gen == conn_gen) else {
                return;
            };
            (
                h.composer_draft_sync_supported,
                self.prepare_timeline_subscriptions(h),
            )
        };
        refresh_host_state(handle).await;
        subscriptions.send(handle).await;
        if draft_sync_ok {
            let _ = handle.send_wire(WireMessage::ListComposerDrafts).await;
        }
    }

    pub fn connect_all_hosts(self: &Arc<Self>) {
        let ids: Vec<String> = self
            .hosts
            .read()
            .map(|g| {
                g.iter()
                    .filter(|(_, h)| {
                        !(h.session.is_some()
                            && h.profile.state != HostConnectionState::Disconnected)
                            && !h.connecting_in_flight
                    })
                    .map(|(id, _)| id.clone())
                    .collect()
            })
            .unwrap_or_default();
        for id in ids {
            self.connect_host_async(id);
        }
        self.schedule_cloud_auto_sync(true);
    }

    pub fn connect_host_async(self: &Arc<Self>, host_id: String) {
        self.connect_host_async_with_options(host_id, false);
    }

    pub fn reconnect_host_async(self: &Arc<Self>, host_id: String) {
        let is_local = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(&host_id).map(|h| h.is_local))
            .unwrap_or(false);
        if is_local && !self.is_ephemeral_memory {
            let core = Arc::clone(self);
            let hid = host_id.clone();
            self.runtime.spawn(async move {
                // Refresh port/secret from `$ORBIT_HOME` and ensure the local daemon is running
                // before preemptively reconnecting.
                let _ = crate::local_daemon::ensure_local_daemon_running(|_| {}).await;
                if let Some(orbit_dir) = crate::desktop_ops::resolve_orbit_home_dir() {
                    let fresh_port = read_local_daemon_port(&orbit_dir);
                    let fresh_secret = read_local_daemon_pairing_secret_in(&orbit_dir);
                    let mut maybe_stored = None;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&hid)
                    {
                        let mut changed = false;
                        if h.profile.remote_daemon_port != fresh_port {
                            h.profile.remote_daemon_port = fresh_port;
                            let loopback = format!("ws://127.0.0.1:{fresh_port}/ws");
                            h.profile
                                .direct_endpoints
                                .retain(|ep| !is_loopback_endpoint(ep));
                            h.profile.direct_endpoints.insert(0, loopback);
                            changed = true;
                        }
                        if let Some(sec) = fresh_secret
                            && !sec.is_empty()
                            && h.profile.pairing_secret != sec
                        {
                            h.profile.pairing_secret = sec;
                            h.profile.pairing_secret_updated_at_ms = now_unix_ms();
                            changed = true;
                        }
                        if changed {
                            maybe_stored = Some(h.to_stored_host());
                        }
                    }
                    if let Some(stored) = maybe_stored {
                        let _ = core.store.upsert_client_host(&stored);
                    }
                }
                core.connect_host_async_with_options(hid, true);
            });
            return;
        }
        self.connect_host_async_with_options(host_id, true);
    }

    pub(super) fn connect_host_async_with_options(
        self: &Arc<Self>,
        host_id: String,
        force_preempt: bool,
    ) {
        let started = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let Some(h) = guard.get_mut(&host_id) else {
                return;
            };
            if h.connecting_in_flight {
                let stale = h
                    .connect_started_at
                    .is_some_and(|t| t.elapsed() >= Duration::from_secs(35));
                if !force_preempt && !stale {
                    return;
                }
                if let Some(abort) = h.connect_abort.take() {
                    abort.abort();
                }
                h.connecting_in_flight = false;
                h.connect_started_at = None;
            }
            h.connect_attempt_gen = h.connect_attempt_gen.wrapping_add(1);
            let attempt_gen = h.connect_attempt_gen;
            h.connecting_in_flight = true;
            h.connect_started_at = Some(std::time::Instant::now());
            h.reconnect_scheduled = false;
            h.profile.state = initial_connecting_state(&h.profile);
            h.daemon_version = None;
            h.last_error = None;
            h.replace_session(None);
            h.supports_safe_queue_flush = false;
            h.board_cas_supported = false;
            h.supports_media_preview = false;
            self.media_server.invalidate_host_media_lanes(&host_id);
            reset_host_composer_draft_session_state(h);
            h.session_gen = h.session_gen.wrapping_add(1);
            let dial_gen = h.session_gen;
            let _ = h.session_gen_tx.send(dial_gen);
            let core = Arc::clone(self);
            let owned_id = host_id.clone();
            let join = self.runtime.spawn(async move {
                core.connect_host_task(&owned_id, attempt_gen, dial_gen)
                    .await;
            });
            h.connect_abort = Some(join.abort_handle());
            true
        };
        if started {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.clone(),
            });
        }
    }

    pub(super) async fn connect_host_task(
        self: &Arc<Self>,
        host_id: &str,
        attempt_gen: u64,
        dial_gen: u64,
    ) {
        let mut attempt_guard = ConnectAttemptGuard {
            core: Arc::clone(self),
            host_id: host_id.to_string(),
            attempt_gen,
            dial_gen,
            active: true,
        };
        let (profile, is_local_host, has_online_bridge, has_direct_bridge) = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let mut online_bridge = false;
            let mut direct_bridge = false;
            for (hid, other) in guard.iter() {
                if hid.as_str() != host_id && other.session.is_some() {
                    online_bridge = true;
                    if other.profile.state == HostConnectionState::OnlineDirect {
                        direct_bridge = true;
                        break;
                    }
                }
            }
            let Some(h) = guard.get_mut(host_id) else {
                attempt_guard.defuse();
                return;
            };
            if h.connect_attempt_gen != attempt_gen || h.session_gen != dial_gen {
                attempt_guard.defuse();
                return;
            }
            h.supports_safe_queue_flush = false;
            h.board_cas_supported = false;
            h.supports_media_preview = false;
            reset_host_composer_draft_session_state(h);
            h.caught_up_agents.clear();
            h.timeline_loading_older.clear();
            h.pending_timeline_before_requests.clear();
            h.pending_tail_catchups.clear();
            h.slot_attach_dispatched_gen.clear();
            h.slot_confirmed_gen.clear();
            h.pending_slot_frames.clear();
            h.pending_slot_create_by_slot.clear();
            h.pending_slot_create_by_req.clear();
            h.pending_slot_attach_by_slot.clear();
            h.pending_slot_attach_by_req.clear();
            h.rebinding_drop_slots.clear();
            h.pending_workspace_scripts_requests.clear();
            h.applied_workspace_scripts_request_ids.clear();
            h.suppressed_legacy_temp_slots.clear();
            h.blocked_terminal_slots.clear();
            h.pending_project_upserts.clear();
            h.pending_project_deletes.clear();
            h.pending_project_order = None;
            let has_outbox = self
                .store
                .has_pending_outbox(host_id)
                .is_ok_and(|pending| pending)
                || h.in_flight_outbox_enqueues > 0;
            if !has_outbox {
                h.pending_delete_guards.clear();
                h.pending_archive_guards.clear();
                h.pending_workspace_archive_guards.clear();
            }
            if h.transient_requests.is_empty() && !has_outbox {
                h.agent_req_by_req_id.clear();
                h.promote_pending_optimistic_prompts_to_catchup_check();
            }
            fail_pending_host_requests(h, "Host reconnecting before request completed");
            (h.profile.clone(), h.is_local, online_bridge, direct_bridge)
        };

        let fallback_relays: Vec<String> =
            if !is_local_host && profile.route_mode != HostRouteMode::DirectOnly {
                load_fleet_network_from_store(&self.store)
                    .map(|net| {
                        let mut list = Vec::new();
                        if let Some(primary) = net.primary_relay_url
                            && !is_legacy_ssh_relay_without_ft(&primary)
                        {
                            list.push(primary);
                        }
                        for u in net.relay_urls {
                            if !is_legacy_ssh_relay_without_ft(&u) && !list.contains(&u) {
                                list.push(u);
                            }
                        }
                        list
                    })
                    .unwrap_or_default()
            } else {
                Vec::new()
            };

        let phase_core = Arc::clone(self);
        let phase_host_id = host_id.to_string();
        let on_phase = move |next_state: HostConnectionState| {
            let changed = if let Ok(mut guard) = phase_core.hosts.write()
                && let Some(h) = guard.get_mut(&phase_host_id)
                && h.connect_attempt_gen == attempt_gen
                && h.session_gen == dial_gen
                && h.connecting_in_flight
                && !matches!(
                    next_state,
                    HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
                )
                && h.profile.state != next_state
            {
                h.profile.state = next_state;
                true
            } else {
                false
            };
            if changed {
                phase_core.emit(|revision| CoreNotification::FleetChanged { revision });
                phase_core.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: phase_host_id.clone(),
                });
            }
        };

        let active_mesh = self.active_mesh_id();
        let prefer_relay_immediately = self.network_is_cellular.load(Ordering::Relaxed)
            || self
                .last_route_was_relay
                .read()
                .ok()
                .and_then(|m| m.get(host_id).copied())
                .unwrap_or(false);
        let smart_options = crate::native::ConnectSmartOptions {
            prefer_relay_immediately,
            app_in_background: Some(Arc::clone(&self.app_in_background)),
        };

        let target_has_relay = profile
            .relay_url
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
            || !fallback_relays.is_empty();
        // Only race Peer-Bridge in parallel after 600ms when a direct LAN bridge is available OR
        // the target has no direct Relay configured (genuinely LAN-isolated host). When the only
        // online bridges are themselves over Relay and the target already has a Relay, never race
        // a double-Relay Base64 hop in parallel — only fall back to it if direct+relay fails.
        let race_peer_bridge = has_direct_bridge || !target_has_relay;

        let connect_fut = async {
            // Localhost binary IPC fast-path (RFC §3.1): prefer 1-RTT `pairing_secret` HMAC
            // authenticated Unix Domain Socket with zero Zstd and zero JSON timeline streaming,
            // falling back cleanly to loopback WS only if the local daemon predates v3 IPC.
            if is_local_host
                && !matches!(
                    profile.route_mode,
                    HostRouteMode::SshTunnel | HostRouteMode::RelayOnly
                )
                && let Some(orbit_dir) = self.effective_local_orbit_home()
                && orbit_os_ipc::local_ipc_endpoint_candidate_exists(&orbit_dir)
            {
                on_phase(HostConnectionState::ConnectingDirect);
                match crate::native::connect_local_ipc_verified(
                    host_id,
                    &orbit_dir,
                    &profile.pairing_secret,
                    Some(&active_mesh),
                    Some(Arc::clone(&self.app_in_background)),
                )
                .await
                {
                    Ok(handle) => return Ok(handle),
                    Err(err) if err.is_auth_error() => return Err(err),
                    Err(err) => {
                        tracing::debug!(
                            host_id = %host_id,
                            error = %err,
                            "local OS IPC dial unavailable; falling back to loopback WebSocket"
                        );
                    }
                }
            }
            if !is_local_host
                && profile.route_mode != HostRouteMode::DirectOnly
                && has_online_bridge
                && race_peer_bridge
            {
                let smart_fut = crate::native::connect_smart_with_options(
                    &profile,
                    &fallback_relays,
                    None,
                    Some(&active_mesh),
                    smart_options.clone(),
                    &on_phase,
                );
                tokio::pin!(smart_fut);
                let mut smart_err_early = None;
                let race_winner = tokio::select! {
                    res = &mut smart_fut => match res {
                        Ok(handle) => Some(Ok(handle)),
                        Err(err) => {
                            smart_err_early = Some(err);
                            None
                        }
                    },
                    _ = tokio::time::sleep(Duration::from_millis(600)) => None,
                };
                if let Some(winner) = race_winner {
                    winner
                } else if let Some(early_err) = smart_err_early {
                    if early_err.is_auth_error() {
                        Err(early_err)
                    } else if let Some(bridged) = self
                        .try_connect_host_via_peer_bridges(host_id, &profile)
                        .await
                    {
                        Ok(bridged)
                    } else {
                        Err(early_err)
                    }
                } else {
                    let bridge_fut = self.try_connect_host_via_peer_bridges(host_id, &profile);
                    tokio::pin!(bridge_fut);
                    tokio::select! {
                        res = &mut smart_fut => match res {
                            Ok(handle) => Ok(handle),
                            Err(err) if !err.is_auth_error() => {
                                if let Some(bridged) = bridge_fut.await {
                                    Ok(bridged)
                                } else {
                                    Err(err)
                                }
                            }
                            Err(err) => Err(err),
                        },
                        maybe_bridged = &mut bridge_fut => {
                            if let Some(bridged) = maybe_bridged {
                                Ok(bridged)
                            } else {
                                smart_fut.await
                            }
                        }
                    }
                }
            } else {
                match crate::native::connect_smart_with_options(
                    &profile,
                    &fallback_relays,
                    None,
                    Some(&active_mesh),
                    smart_options,
                    &on_phase,
                )
                .await
                {
                    Ok(handle) => Ok(handle),
                    Err(smart_err)
                        if !smart_err.is_auth_error()
                            && profile.route_mode != HostRouteMode::DirectOnly =>
                    {
                        if let Some(bridged) = self
                            .try_connect_host_via_peer_bridges(host_id, &profile)
                            .await
                        {
                            Ok(bridged)
                        } else {
                            Err(smart_err)
                        }
                    }
                    Err(smart_err) => Err(smart_err),
                }
            }
        };

        let connect_res = tokio::time::timeout(Duration::from_secs(30), connect_fut)
            .await
            .unwrap_or_else(|_| {
                Err(ClientCoreError::Handshake(
                    "host connection attempt timed out".into(),
                ))
            });

        match connect_res {
            Ok(handle) => {
                let mut wire_rx = handle.subscribe_wire();
                let mut term_rx = handle.subscribe_terminal();
                let welcome_host = handle.welcome_host.clone();
                let (queued_outbox, subscriptions, resub_terminals, conn_gen) = {
                    let Ok(mut guard) = self.hosts.write() else {
                        handle.close_gracefully();
                        return;
                    };
                    let Some(h) = guard.get_mut(host_id) else {
                        attempt_guard.defuse();
                        handle.close_gracefully();
                        return;
                    };
                    if h.session_gen != dial_gen || h.connect_attempt_gen != attempt_gen {
                        attempt_guard.defuse();
                        handle.close_gracefully();
                        return;
                    }
                    attempt_guard.defuse();
                    h.connecting_in_flight = false;
                    h.connect_started_at = None;
                    h.connect_abort = None;
                    h.reconnect_scheduled = false;
                    h.reconnect_attempt = 0;
                    h.ssh_heal_attempted = false;
                    // Publish this generation's version under the same lock as online state.
                    h.daemon_version = welcome_host
                        .as_ref()
                        .map(|host| host.daemon_version.clone());
                    // Welcome persists this generation's authenticated profile.
                    // Preserve edits and explicit relay overrides made during the dial.
                    if let Some(next) = &handle.recovered_relay
                        && !h.is_local
                        && !h.pending_relay_override
                        && !h
                            .transient_requests
                            .iter()
                            .any(|m| matches!(m, WireMessage::ConfigureHostRelay { .. }))
                        && h.profile.route_mode == profile.route_mode
                        && h.profile.relay_url == profile.relay_url
                        && h.profile.daemon_pubkey_b64 == profile.daemon_pubkey_b64
                        && h.profile.pairing_secret == profile.pairing_secret
                    {
                        h.profile.relay_url = Some(next.clone());
                    }
                    h.profile.state = handle.mode;
                    if let Ok(mut routes) = self.last_route_was_relay.write() {
                        routes.insert(
                            host_id.to_string(),
                            handle.mode == HostConnectionState::OnlineRelay,
                        );
                    }
                    h.via_ssh_tunnel = handle.via_ssh_tunnel;
                    h.last_error = None;
                    h.session_gen = h.session_gen.wrapping_add(1);
                    let conn_gen = h.session_gen;
                    let _ = h.session_gen_tx.send(conn_gen);
                    // Bind `supports_safe_queue_flush` strictly to this new connection generation:
                    // reset to `false` until this generation's `Welcome` explicitly advertises it
                    // (or adopt it atomically under the same lock when already bundled with handle).
                    h.supports_safe_queue_flush = welcome_host
                        .as_ref()
                        .is_some_and(|host_info| host_info.supports_safe_queue_flush);
                    h.composer_draft_sync_supported = welcome_host
                        .as_ref()
                        .is_some_and(|host_info| host_info.composer_draft_sync_supported);
                    h.composer_drafts_requested_for_gen = false;
                    h.supports_rich_side_sessions = welcome_host
                        .as_ref()
                        .is_some_and(|host_info| host_info.supports_rich_side_sessions);
                    h.supports_media_preview = welcome_host
                        .as_ref()
                        .is_some_and(|host_info| host_info.supports_media_preview);
                    h.last_sent_composer_draft.clear();
                    for draft in h.synced_composer_drafts.values_mut() {
                        draft.revision = 0;
                    }
                    fail_pending_host_requests(h, "Host session replaced before request completed");
                    h.replace_session(Some(handle.clone()));
                    self.media_server.clear_host_legacy_fallback(host_id);
                    self.media_server.invalidate_host_media_lanes(host_id);
                    h.board_cas_supported = false;
                    h.caught_up_agents.clear();
                    h.slot_attach_dispatched_gen.clear();
                    h.slot_confirmed_gen.clear();
                    h.suppressed_legacy_temp_slots.clear();
                    h.blocked_terminal_slots.clear();
                    prune_pending_git_diff_requests_not_queued(h);

                    let outbox = take_reconnect_requests(h);
                    let queued_create_ids: HashSet<Uuid> = outbox
                        .iter()
                        .filter_map(|m| match m {
                            WireMessage::CreateTerminal { request_id, .. }
                            | WireMessage::AttachTerminal { request_id, .. } => Some(*request_id),
                            _ => None,
                        })
                        .collect();
                    h.pending_slot_create_by_slot.retain(|slot, entry| {
                        let keep = queued_create_ids.contains(&entry.request_id);
                        if !keep {
                            h.pending_slot_frames.remove(slot);
                        }
                        keep
                    });
                    h.pending_slot_create_by_req
                        .retain(|req_id, _| queued_create_ids.contains(req_id));
                    h.pending_slot_attach_by_slot.retain(|slot, entry| {
                        let keep = queued_create_ids.contains(&entry.request_id);
                        if !keep {
                            h.pending_slot_frames.remove(slot);
                        }
                        keep
                    });
                    h.pending_slot_attach_by_req
                        .retain(|req_id, _| queued_create_ids.contains(req_id));
                    h.rebinding_drop_slots
                        .retain(|_, req_id| queued_create_ids.contains(req_id));
                    let subscriptions = self.prepare_timeline_subscriptions(h);
                    let resub_terms =
                        self.collect_reconnect_terminal_attaches(host_id, h, conn_gen, &outbox);
                    (outbox, subscriptions, resub_terms, conn_gen)
                };
                if let Some(host_info) = welcome_host {
                    self.handle_inbound_wire_for_gen(
                        host_id,
                        Some(conn_gen),
                        WireMessage::Welcome {
                            host: Box::new(host_info),
                        },
                    );
                } else {
                    self.emit(|revision| CoreNotification::FleetChanged { revision });
                    self.emit(|revision| CoreNotification::HostChanged {
                        revision,
                        host_id: host_id.to_string(),
                    });
                }

                // Spawn isolated binary PTY terminal listener so PTY bursts never contend with
                // or lag the control `WireMessage` stream.
                let term_core = Arc::clone(self);
                let term_host_id = host_id.to_string();
                self.runtime.spawn(async move {
                    loop {
                        match term_rx.recv().await {
                            Ok(frame) => {
                                let is_current_gen = term_core
                                    .hosts
                                    .read()
                                    .ok()
                                    .and_then(|g| {
                                        g.get(&term_host_id).map(|h| h.session_gen == conn_gen)
                                    })
                                    .unwrap_or(false);
                                if !is_current_gen {
                                    break;
                                }
                                term_core.handle_inbound_terminal(&term_host_id, frame);
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                                tracing::warn!(
                                    host_id = %term_host_id,
                                    conn_gen,
                                    skipped,
                                    "Host inbound PTY channel lagged; continuing without disrupting control stream"
                                );
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                                break;
                            }
                        }
                    }
                });

                // Spawn control wire listener BEFORE sending initial bootstrap RPCs so replies drain immediately.
                let loop_core = Arc::clone(self);
                let loop_handle = handle.clone();
                let owned_host_id = host_id.to_string();
                self.runtime.spawn(async move {
                    loop {
                        match wire_rx.recv().await {
                            Ok(ev) => {
                                let is_current_gen = loop_core
                                    .hosts
                                    .read()
                                    .ok()
                                    .and_then(|g| {
                                        g.get(&owned_host_id).map(|h| h.session_gen == conn_gen)
                                    })
                                    .unwrap_or(false);
                                if !is_current_gen {
                                    break;
                                }
                                match ev {
                                    ClientInboundEvent::Wire(wire) => {
                                        loop_core.handle_inbound_wire_for_gen(
                                            &owned_host_id,
                                            Some(conn_gen),
                                            wire,
                                        );
                                    }
                                    ClientInboundEvent::Terminal(term) => {
                                        loop_core.handle_inbound_terminal(&owned_host_id, term);
                                    }
                                    ClientInboundEvent::Disconnected => {
                                        loop_core.handle_unexpected_disconnect(
                                            &owned_host_id,
                                            Some(conn_gen),
                                        );
                                        break;
                                    }
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                                tracing::warn!(
                                    host_id = %owned_host_id,
                                    conn_gen,
                                    skipped,
                                    "Host inbound event channel lagged; requesting in-place authoritative resync without dropping connection"
                                );
                                loop_core
                                    .resync_after_lag(&owned_host_id, conn_gen, &loop_handle)
                                    .await;
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                                loop_core
                                    .handle_unexpected_disconnect(&owned_host_id, Some(conn_gen));
                                break;
                            }
                        }
                    }
                });

                // Tier 1 (Immediate): fast SQLite state, active sessions, timelines & pending permissions
                // so the sidebar and active conversation hydrate in the very first RTT!
                refresh_host_state(&handle).await;
                let _ = handle
                    .send_wire(WireMessage::ListGoalRuns {
                        request_id: Uuid::new_v4(),
                        agent_id: None,
                    })
                    .await;
                let _ = handle
                    .send_wire(WireMessage::ListModels {
                        request_id: Uuid::new_v4(),
                    })
                    .await;
                let draft_sync_ok = self
                    .hosts
                    .write()
                    .ok()
                    .and_then(|mut g| {
                        let h = g.get_mut(host_id)?;
                        if h.composer_draft_sync_supported && !h.composer_drafts_requested_for_gen {
                            h.composer_drafts_requested_for_gen = true;
                            Some(true)
                        } else {
                            Some(false)
                        }
                    })
                    .unwrap_or(false);
                if draft_sync_ok {
                    let _ = handle.send_wire(WireMessage::ListComposerDrafts).await;
                }

                subscriptions.send(&handle).await;

                for (request_id, slot, terminal_id) in resub_terminals {
                    let _ = handle
                        .send_wire(WireMessage::AttachTerminal {
                            request_id,
                            terminal_id,
                            slot,
                        })
                        .await;
                }

                // Flush any prompts / agent launches queued while reconnecting!
                for queued_msg in queued_outbox {
                    let _ = handle.send_wire(queued_msg).await;
                }

                self.flush_host_outbox(host_id);
                self.schedule_cloud_auto_sync(true);

                // Tier 2 (Secondary metadata, automations, filesystem discovery & quota probes):
                // Deferred slightly on mobile so Tier-1 chat & sidebar frames never queue behind
                // 16 secondary RPCs over high-RTT E2EE relays.
                let tier2_core = Arc::clone(self);
                let tier2_handle = handle.clone();
                let tier2_host_id = host_id.to_string();
                let active_mesh_id = Some(self.active_mesh_id());
                let send_tier2 = async move {
                    if cfg!(any(
                        target_os = "ios",
                        target_os = "android",
                        target_env = "ohos"
                    )) {
                        tokio::time::sleep(Duration::from_millis(320)).await;
                        if tier2_core.app_in_background.load(Ordering::Relaxed) {
                            return;
                        }
                        let still_same_gen = tier2_core
                            .hosts
                            .read()
                            .ok()
                            .and_then(|g| {
                                g.get(&tier2_host_id)
                                    .map(|h| h.session_gen == conn_gen && h.session.is_some())
                            })
                            .unwrap_or(false);
                        if !still_same_gen {
                            return;
                        }
                    }
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListTerminals {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListProfiles {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListAcpAgents {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let slots_req = Uuid::new_v4();
                    let routing_req = Uuid::new_v4();
                    let list_artifacts_req_id = Uuid::new_v4();
                    let list_timers_req_id = Uuid::new_v4();
                    let bg_skills_req_id = Uuid::new_v4();
                    let mut send_quota_refresh = false;
                    let quota_cooldown = if cfg!(any(
                        target_os = "ios",
                        target_os = "android",
                        target_env = "ohos"
                    )) {
                        MOBILE_CONNECT_QUOTA_REFRESH_COOLDOWN
                    } else {
                        CONNECT_QUOTA_REFRESH_COOLDOWN
                    };
                    if let Ok(mut hosts) = tier2_core.hosts.write()
                        && let Some(h) = hosts.get_mut(&tier2_host_id)
                    {
                        if h.session_gen != conn_gen {
                            return;
                        }
                        if h.background_routing_account_reqs.len() >= 64 {
                            h.background_routing_account_reqs.clear();
                        }
                        h.background_routing_account_reqs.insert(slots_req);
                        h.background_routing_account_reqs.insert(routing_req);
                        if h.unsolicited_unfiltered_artifact_reqs.len() >= 64 {
                            h.unsolicited_unfiltered_artifact_reqs.clear();
                        }
                        h.unsolicited_unfiltered_artifact_reqs
                            .insert(list_artifacts_req_id);
                        if h.background_timer_list_reqs.len() >= 64 {
                            h.background_timer_list_reqs.clear();
                        }
                        h.background_timer_list_reqs.insert(list_timers_req_id);
                        if h.background_managed_skills_reqs.len() >= 64 {
                            h.background_managed_skills_reqs.clear();
                        }
                        h.background_managed_skills_reqs.insert(bg_skills_req_id);
                        send_quota_refresh = should_send_quota_refresh(
                            &mut h.last_quota_refresh_sent_at,
                            std::time::Instant::now(),
                            quota_cooldown,
                        );
                    }
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListAccountSlots {
                            request_id: slots_req,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::GetTaskRoutingPolicy {
                            request_id: routing_req,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListArtifacts {
                            request_id: list_artifacts_req_id,
                            workspace_id: None,
                            agent_id: None,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListSchedules {
                            request_id: Uuid::new_v4(),
                            include_completed: true,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListConditionalTimers {
                            request_id: list_timers_req_id,
                            agent_id: None,
                            include_resolved: true,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListMonitorWatches {
                            request_id: Uuid::new_v4(),
                            agent_id: None,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListWorkflowRuns {
                            request_id: Uuid::new_v4(),
                            include_completed: true,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListConnectedHosts {
                            request_id: Uuid::new_v4(),
                            mesh_id: active_mesh_id,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::GetOrchestrationConfig {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::GetKeepAwakeStatus {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListOrchestrationSkills {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListManagedSkills {
                            request_id: bg_skills_req_id,
                            cwd: None,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::RefreshHostCapabilities {
                            request_id: Uuid::new_v4(),
                            force: false,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::ListProviderModels {
                            request_id: Uuid::new_v4(),
                            force_refresh: false,
                        })
                        .await;
                    let _ = tier2_handle
                        .send_wire(WireMessage::DiscoverProjects {
                            request_id: Uuid::new_v4(),
                        })
                        .await;
                    if send_quota_refresh {
                        let _ = tier2_handle
                            .send_wire(WireMessage::RefreshQuotas {
                                request_id: Uuid::new_v4(),
                            })
                            .await;
                    }
                };
                if cfg!(any(
                    target_os = "ios",
                    target_os = "android",
                    target_env = "ohos"
                )) {
                    self.runtime.spawn(send_tier2);
                } else {
                    send_tier2.await;
                }

                // Wake any disconnected/LAN-isolated peers that can now bridge through this host,
                // and ensure the account-wide zero-config fleet relay/mesh fabric is converging.
                self.kick_pending_host_reconnects_excluding(host_id);
                if !self.is_ephemeral_memory {
                    self.spawn_on_host_connected_fabric(host_id.to_string());
                }
            }
            Err(err) => {
                attempt_guard.defuse();
                self.handle_connect_host_error_with_attempt(
                    host_id,
                    dial_gen,
                    Some(attempt_gen),
                    err,
                );
            }
        }
    }

    /// Handles a failed host connection dial for `dial_gen`. Verifies under `self.hosts.write()`
    /// that `dial_gen == h.session_gen && h.session.is_none()` BEFORE clearing any SQLite replica
    /// or in-memory caches so a stale failed dial (including `HostIdentityMismatch`) can NEVER
    /// wipe a newer active connection's local replica (R4-01).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(super) fn handle_connect_host_error(
        self: &Arc<Self>,
        host_id: &str,
        dial_gen: u64,
        err: ClientCoreError,
    ) {
        self.handle_connect_host_error_with_attempt(host_id, dial_gen, None, err);
    }

    pub(super) fn handle_connect_host_error_with_attempt(
        self: &Arc<Self>,
        host_id: &str,
        dial_gen: u64,
        expected_attempt_gen: Option<u64>,
        err: ClientCoreError,
    ) {
        tracing::warn!(host_id = %host_id, error = %err, "Host connection attempt failed");
        let is_identity_mismatch = matches!(err, ClientCoreError::HostIdentityMismatch { .. });
        let is_auth_err = err.is_auth_error();
        let mut ssh_self_heal_alias: Option<String> = None;
        let mut local_self_heal_needed = false;
        let mut local_self_heal_auth_only = false;
        let mut backoff_ms = None;
        let mut refresh_tunnel = false;
        let mut stale_dial = false;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.session_gen != dial_gen
                || h.session.is_some()
                || expected_attempt_gen.is_some_and(|ag| h.connect_attempt_gen != ag)
            {
                stale_dial = true;
            } else {
                h.connecting_in_flight = false;
                h.connect_started_at = None;
                h.connect_abort = None;
                h.profile.state = HostConnectionState::Disconnected;
                h.via_ssh_tunnel = false;
                h.supports_safe_queue_flush = false;
                h.board_cas_supported = false;
                h.supports_media_preview = false;
                self.media_server.invalidate_host_media_lanes(host_id);
                reset_host_composer_draft_session_state(h);
                h.last_error = Some(err.to_string());
                h.reconnect_attempt = h.reconnect_attempt.saturating_add(1);

                // Elapsed retry intervals grow on mobile. Coalesce across
                // hosts using the existing signed-in auto-sync scheduler.
                refresh_tunnel = !is_identity_mismatch
                    && matches!(h.reconnect_attempt, 2 | 5 | 10)
                    && matches!(
                        h.profile.route_mode,
                        crate::viewmodel::HostRouteMode::Auto
                            | crate::viewmodel::HostRouteMode::RelayOnly
                    )
                    && h.profile
                        .relay_url
                        .as_deref()
                        .and_then(orbit_relay_transport::quick_tunnel_parts)
                        .is_some();

                if is_identity_mismatch {
                    h.workspaces.clear();
                    h.agents.clear();
                    h.discovered_projects.clear();
                    h.timelines.clear();
                    h.pending_optimistic_prompt_by_req_id.clear();
                    h.unacked_optimistic_prompts_awaiting_catchup.clear();
                    h.full_outline_prompts.clear();
                    h.pending_epoch_outline_fallback.clear();
                    h.timeline_has_older.clear();
                    h.timeline_loading_older.clear();
                    h.pending_timeline_before_requests.clear();
                    h.pending_tail_catchups.clear();
                    h.subscribed_timelines.clear();
                    h.active_timeline_agent_id = None;
                    h.pending_gap_resubscribe.clear();
                    h.stage_cache.clear();
                    h.stage_dirty.clear();
                    h.pending_git_diff_requests.clear();
                    h.pending_git_status_requests.clear();
                    h.latest_dispatched_git_diff_req_seq.clear();
                    h.git_diffs.clear();
                    h.git_status_seq_by_cwd.clear();
                    h.git_status_revision_by_cwd.clear();
                    h.git_status_identity_epoch_by_cwd.clear();
                    h.git_cwd_identity_epoch.clear();
                    h.git_cwd_identity_status_watermark.clear();
                    h.git_cwd_identity_established_status_seq.clear();
                    h.git_pending_mutation_reverify_by_cwd.clear();
                    h.last_git_diff_error_revision.clear();
                    h.git_repo_root_by_cwd.clear();
                    h.git_repo_prefix_by_cwd.clear();
                    h.git_cwd_identity_watermark.clear();
                    h.git_cwd_root_set_seq.clear();
                    h.latest_mutation_watermark_by_repo_root.clear();
                    h.latest_git_status_by_repo_root.clear();
                }

                if h.is_local
                    && !self.is_ephemeral_memory
                    && !self.is_local_host_opted_out()
                    && h.local_heal_last_attempt
                        .is_none_or(|t| t.elapsed() >= Duration::from_secs(15))
                {
                    h.local_heal_last_attempt = Some(std::time::Instant::now());
                    local_self_heal_needed = true;
                    local_self_heal_auth_only = is_auth_err;
                } else if cfg!(all(
                    any(target_os = "macos", target_os = "linux"),
                    not(target_env = "ohos")
                )) && !h.ssh_heal_attempted
                    && let Some(ref alias) = h.profile.ssh_alias
                    && !alias.trim().is_empty()
                    && (is_identity_mismatch || h.reconnect_attempt == 1)
                {
                    h.ssh_heal_attempted = true;
                    ssh_self_heal_alias = Some(alias.trim().to_string());
                } else {
                    let base_ms: u64 = if cfg!(any(
                        target_os = "ios",
                        target_os = "android",
                        target_env = "ohos"
                    )) {
                        match h.reconnect_attempt {
                            1 => 2_000,
                            2 => 4_000,
                            3 => 8_000,
                            4 => 16_000,
                            5 => 32_000,
                            _ => 60_000,
                        }
                    } else {
                        match h.reconnect_attempt {
                            1 => 2_000,
                            2 => 4_000,
                            3 => 7_000,
                            _ => 12_000,
                        }
                    };
                    let jitter_ms =
                        (unix_ms_now() % 750) + (u64::from(h.reconnect_attempt) * 37 % 250);
                    backoff_ms = Some(base_ms.saturating_add(jitter_ms));
                }
            }
        } else {
            return;
        }
        if stale_dial {
            return;
        }
        if refresh_tunnel {
            self.schedule_cloud_auto_sync(true);
        }
        if is_identity_mismatch {
            self.replica_writer
                .enqueue(ReplicaWriteOp::ClearHostReplica {
                    host_id: host_id.to_string(),
                });
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        // Local Daemon Self-Healing:
        // Re-read `$ORBIT_HOME/{pairing-secret,daemon.addr}` on 401 or port shift (6868 -> 6869),
        // and revive a stopped/crashed local daemon automatically without manual intervention.
        if local_self_heal_needed {
            let heal_core = Arc::clone(self);
            let owned_id = host_id.to_string();
            self.runtime.spawn(async move {
                let mut refreshed_disk = false;
                if let Some(orbit_dir) = heal_core.effective_local_orbit_home() {
                    let fresh_port = read_local_daemon_port(&orbit_dir);
                    let fresh_secret = read_local_daemon_pairing_secret_in(&orbit_dir);
                    let mut maybe_stored = None;
                    if let Ok(mut guard) = heal_core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_id)
                    {
                        if h.profile.remote_daemon_port != fresh_port {
                            h.profile.remote_daemon_port = fresh_port;
                            let loopback = format!("ws://127.0.0.1:{fresh_port}/ws");
                            h.profile
                                .direct_endpoints
                                .retain(|ep| !is_loopback_endpoint(ep));
                            h.profile.direct_endpoints.insert(0, loopback);
                            refreshed_disk = true;
                        }
                        if let Some(sec) = fresh_secret
                            && !sec.is_empty()
                            && h.profile.pairing_secret != sec
                        {
                            h.profile.pairing_secret = sec;
                            h.profile.pairing_secret_updated_at_ms = now_unix_ms();
                            refreshed_disk = true;
                        }
                        if refreshed_disk {
                            maybe_stored = Some(h.to_stored_host());
                        }
                    }
                    if let Some(stored) = maybe_stored {
                        let _ = heal_core.store.upsert_client_host(&stored);
                        heal_core.emit(|revision| CoreNotification::FleetChanged { revision });
                        heal_core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_id.clone(),
                        });
                    }
                }
                if refreshed_disk {
                    heal_core.connect_host_async(owned_id);
                    return;
                }
                if !local_self_heal_auth_only
                    && crate::local_daemon::ensure_local_daemon_running(|_| {})
                        .await
                        .is_ok()
                {
                    if let Some(orbit_dir) = heal_core.effective_local_orbit_home() {
                        let fresh_port = read_local_daemon_port(&orbit_dir);
                        let fresh_secret = read_local_daemon_pairing_secret_in(&orbit_dir);
                        let mut maybe_stored = None;
                        if let Ok(mut guard) = heal_core.hosts.write()
                            && let Some(h) = guard.get_mut(&owned_id)
                        {
                            let mut changed = false;
                            if h.profile.remote_daemon_port != fresh_port {
                                h.profile.remote_daemon_port = fresh_port;
                                let loopback = format!("ws://127.0.0.1:{fresh_port}/ws");
                                h.profile
                                    .direct_endpoints
                                    .retain(|ep| !is_loopback_endpoint(ep));
                                h.profile.direct_endpoints.insert(0, loopback);
                                changed = true;
                            }
                            if let Some(sec) = fresh_secret
                                && !sec.is_empty()
                                && h.profile.pairing_secret != sec
                            {
                                h.profile.pairing_secret = sec;
                                h.profile.pairing_secret_updated_at_ms = now_unix_ms();
                                changed = true;
                            }
                            if changed {
                                maybe_stored = Some(h.to_stored_host());
                            }
                        }
                        if let Some(stored) = maybe_stored {
                            let _ = heal_core.store.upsert_client_host(&stored);
                        }
                    }
                    heal_core.connect_host_async(owned_id);
                    return;
                }
                heal_core.schedule_reconnect(owned_id, 3000);
            });
        } else if let Some(alias) = ssh_self_heal_alias {
            let heal_core = Arc::clone(self);
            let owned_id = host_id.to_string();
            self.runtime.spawn(async move {
                let healed =
                    tokio::task::spawn_blocking(move || bootstrap_ssh_host_and_pair(&alias, None))
                        .await
                        .ok()
                        .and_then(Result::ok);

                if let Some(uri) = healed
                    && let Ok(offer) = PairingOffer::from_qr_uri(&uri)
                    && offer.host_id == owned_id
                {
                    let new_port = extract_ws_port(&offer.direct_endpoints).unwrap_or(6868);
                    let mut maybe_stored = None;
                    if let Ok(mut guard) = heal_core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_id)
                    {
                        h.profile.remote_daemon_port = new_port;
                        h.profile.direct_endpoints = offer
                            .direct_endpoints
                            .into_iter()
                            .filter(|ep| !orbit_crypto::is_tun_benchmark_endpoint(ep))
                            .collect();
                        h.profile.daemon_pubkey_b64 = offer.daemon_pubkey_b64;
                        if !offer.pairing_secret.trim().is_empty()
                            && h.profile.pairing_secret != offer.pairing_secret
                        {
                            h.profile.pairing_secret = offer.pairing_secret;
                            h.profile.pairing_secret_updated_at_ms = now_unix_ms();
                        }
                        maybe_stored = Some(h.to_stored_host());
                    }
                    if let Some(stored) = maybe_stored {
                        let _ = heal_core.store.upsert_client_host(&stored);
                        heal_core.emit(|revision| CoreNotification::FleetChanged { revision });
                        heal_core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_id.clone(),
                        });
                    }
                    heal_core.connect_host_async(owned_id);
                } else {
                    heal_core.schedule_reconnect(owned_id, 3000);
                }
            });
        } else if let Some(delay) = backoff_ms {
            self.schedule_reconnect(host_id.to_string(), delay);
        }
    }

    pub(super) fn handle_unexpected_disconnect(
        self: &Arc<Self>,
        host_id: &str,
        expected_gen: Option<u64>,
    ) {
        let mut should_reconnect = false;
        let mut did_disconnect = false;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.session.is_none() {
                return;
            }
            if let Some(gen_id) = expected_gen
                && h.session_gen != gen_id
            {
                return;
            }
            did_disconnect = true;
            // Non-destructive disconnect: keep ALL workspaces, agents & timelines intact!
            h.profile.state = HostConnectionState::Disconnected;
            h.via_ssh_tunnel = false;
            h.supports_safe_queue_flush = false;
            h.board_cas_supported = false;
            h.supports_media_preview = false;
            self.media_server.invalidate_host_media_lanes(host_id);
            reset_host_composer_draft_session_state(h);
            h.replace_session(None);
            let _ = h.session_gen_tx.send(h.session_gen);
            h.caught_up_agents.clear();
            h.timeline_loading_older.clear();
            h.pending_timeline_before_requests.clear();
            h.pending_tail_catchups.clear();
            h.slot_attach_dispatched_gen.clear();
            h.slot_confirmed_gen.clear();
            h.pending_slot_frames.clear();
            h.pending_slot_create_by_slot.clear();
            h.pending_slot_create_by_req.clear();
            h.pending_slot_attach_by_slot.clear();
            h.pending_slot_attach_by_req.clear();
            h.rebinding_drop_slots.clear();
            h.pending_workspace_scripts_requests.clear();
            h.applied_workspace_scripts_request_ids.clear();
            h.suppressed_legacy_temp_slots.clear();
            h.blocked_terminal_slots.clear();
            h.pending_project_upserts.clear();
            h.pending_project_deletes.clear();
            h.pending_project_order = None;
            let has_outbox = self
                .store
                .has_pending_outbox(host_id)
                .is_ok_and(|pending| pending)
                || h.in_flight_outbox_enqueues > 0;
            if !has_outbox {
                h.pending_delete_guards.clear();
                h.pending_archive_guards.clear();
                h.pending_workspace_archive_guards.clear();
            }
            if h.transient_requests.is_empty() && !has_outbox {
                h.agent_req_by_req_id.clear();
                h.promote_pending_optimistic_prompts_to_catchup_check();
                h.pending_queue_adds.clear();
                h.rejected_queue_add_ids.clear();
                h.pending_queue_removals.clear();
                h.pending_queue_reorders.clear();
            }
            fail_pending_host_requests(h, "Host disconnected before request completed");
            should_reconnect = true;
        }
        if !did_disconnect {
            return;
        }
        self.cancel_pending_composer_drafts_for_host(host_id);
        tracing::warn!(host_id = %host_id, "Host session disconnected unexpectedly; scheduling reconnect");
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        if should_reconnect {
            self.schedule_reconnect(host_id.to_string(), 1500);
        }
    }

    pub(super) fn schedule_reconnect(self: &Arc<Self>, host_id: String, delay_ms: u64) {
        if self.app_in_background.load(Ordering::Relaxed)
            || !self.network_online.load(Ordering::Relaxed)
        {
            return;
        }
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(&host_id)
        {
            if h.reconnect_scheduled || h.connecting_in_flight {
                return;
            }
            h.reconnect_scheduled = true;
        }
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            tokio::time::sleep(Duration::from_millis(delay_ms)).await;
            let paused = core.app_in_background.load(Ordering::Relaxed)
                || !core.network_online.load(Ordering::Relaxed);
            let still_disconnected = core
                .hosts
                .write()
                .ok()
                .and_then(|mut g| {
                    let h = g.get_mut(&host_id)?;
                    h.reconnect_scheduled = false;
                    Some(
                        !paused
                            && h.profile.state == HostConnectionState::Disconnected
                            && h.session.is_none()
                            && !h.connecting_in_flight,
                    )
                })
                .unwrap_or(false);
            if still_disconnected {
                core.connect_host_async_with_options(host_id, false);
            }
        });
    }

    pub(super) fn reconcile_host_sync_state(
        self: &Arc<Self>,
        host_id: &str,
        sync_state: HostSyncState,
        is_live_update: bool,
    ) {
        let now_ms = unix_ms_now() as i64;
        // Combine active in-flight wire project guards (already flushed from `client_pending_outbox`
        // onto the socket while awaiting `HostSyncStateSnapshot`) with queued outbox commands so
        // intermediate or pre-outbox `HostSyncStateSnapshot` frames never resurrect a deleted project
        // or transiently evict/self-tombstone a newer back-to-back `UpsertHostProject`.
        let mut pending_deletes: HashMap<String, i64> = HashMap::new();
        let mut pending_upserts: HashMap<String, HostProjectEntry> = HashMap::new();
        let mut has_pending_order = false;
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(h) = hosts.get_mut(host_id)
        {
            h.pending_project_upserts.retain(|pid, g| {
                if g.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL {
                    return false;
                }
                let caught_up = sync_state
                    .projects
                    .iter()
                    .any(|p| p.project_id == *pid && p.updated_at_ms >= g.project.updated_at_ms);
                let deleted_newer = sync_state
                    .deleted_projects
                    .get(pid)
                    .is_some_and(|&del_ts| del_ts > g.project.updated_at_ms);
                !caught_up && !deleted_newer
            });
            h.pending_project_deletes.retain(|pid, g| {
                if g.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL {
                    return false;
                }
                let present_entry = sync_state.projects.iter().find(|p| p.project_id == *pid);
                if present_entry.is_some_and(|p| p.updated_at_ms > g.deleted_at_ms) {
                    return false;
                }
                let confirmed_deleted = present_entry.is_none()
                    && (sync_state
                        .deleted_projects
                        .get(pid)
                        .is_some_and(|&del_ts| del_ts >= g.deleted_at_ms)
                        || sync_state.updated_at_ms >= g.deleted_at_ms);
                !confirmed_deleted
            });
            if let Some(ref ord_g) = h.pending_project_order
                && (ord_g.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL
                    || sync_state.project_order == ord_g.project_order)
            {
                h.pending_project_order = None;
            }
            for (pid, g) in &h.pending_project_upserts {
                pending_upserts.insert(pid.clone(), g.project.clone());
            }
            for (pid, g) in &h.pending_project_deletes {
                pending_upserts.remove(pid);
                pending_deletes.insert(pid.clone(), g.deleted_at_ms);
            }
            if h.pending_project_order.is_some() {
                has_pending_order = true;
            }
        }
        if let Ok(rows) = self.store.list_pending_outbox(host_id) {
            for row in rows {
                if let Ok(msg) = WireMessage::from_json_str(&row.payload_json) {
                    match msg {
                        WireMessage::DeleteHostProject { project_id, .. } => {
                            pending_upserts.remove(&project_id);
                            pending_deletes.insert(project_id, row.created_at_ms.max(now_ms));
                        }
                        WireMessage::UpsertHostProject { project, .. } => {
                            pending_deletes.remove(&project.project_id);
                            pending_upserts.insert(project.project_id.clone(), project);
                        }
                        WireMessage::SetHostProjectOrder { .. } => {
                            has_pending_order = true;
                        }
                        _ => {}
                    }
                }
            }
        }

        let mut local_meta = load_sync_meta_from_store(&self.store);
        let mut meta_mutated = false;

        // 1. Reconcile saved projects & deletion tombstones for this host.
        let mut to_seed_to_daemon: Vec<HostProjectEntry> = Vec::new();
        let mut to_delete_on_daemon: Vec<String> = Vec::new();
        if let Ok(mut projs) = self.projects.write() {
            for (del_pid, &daemon_del_ts) in &sync_state.deleted_projects {
                if pending_upserts
                    .get(del_pid)
                    .is_some_and(|queued| queued.updated_at_ms > daemon_del_ts)
                {
                    continue;
                }
                let local_newer = projs
                    .get(del_pid)
                    .is_some_and(|p| p.host_id == host_id && p.updated_at_ms > daemon_del_ts);
                if !local_newer {
                    let prev_meta_del = local_meta
                        .project_deleted_at_ms
                        .get(del_pid)
                        .copied()
                        .unwrap_or(0);
                    if daemon_del_ts > prev_meta_del {
                        local_meta.record_project_deleted(del_pid, daemon_del_ts);
                        meta_mutated = true;
                    }
                }
            }

            if !is_live_update
                && sync_state.projects.is_empty()
                && sync_state.deleted_projects.is_empty()
                && sync_state.updated_at_ms == 0
            {
                // First connect to a freshly upgraded daemon with zero project history: seed
                // existing non-tombstoned client-local projects upward so upgrading users never lose them.
                let mut stale_ids: Vec<(String, i64)> = Vec::new();
                for (id, p) in projs.iter().filter(|(_, p)| p.host_id == host_id) {
                    if let Some(&del_ts) = pending_deletes.get(&p.project_id) {
                        stale_ids.push((id.clone(), del_ts.max(p.updated_at_ms)));
                        continue;
                    }
                    if let Some(&del_ts) = local_meta.project_deleted_at_ms.get(&p.project_id)
                        && del_ts >= p.updated_at_ms
                    {
                        stale_ids.push((id.clone(), del_ts));
                        continue;
                    }
                    if pending_upserts.contains_key(&p.project_id) {
                        continue;
                    }
                    to_seed_to_daemon.push(HostProjectEntry {
                        project_id: p.project_id.clone(),
                        name: p.name.clone(),
                        directories: p.directories.clone(),
                        sort_order: 0,
                        hidden: false,
                        updated_at_ms: p.updated_at_ms,
                    });
                }
                for (stale_id, del_ts) in stale_ids {
                    projs.remove(&stale_id);
                    let _ = self.store.delete_client_project(&stale_id);
                    local_meta.record_project_deleted(&stale_id, del_ts.max(now_ms));
                    meta_mutated = true;
                }
            } else {
                let incoming_ids: HashSet<&str> = sync_state
                    .projects
                    .iter()
                    .map(|p| p.project_id.as_str())
                    .collect();
                let mut stale_ids: Vec<(String, Option<i64>)> = Vec::new();
                for (id, p) in projs.iter() {
                    if p.host_id == host_id && !incoming_ids.contains(p.project_id.as_str()) {
                        if pending_upserts.contains_key(&p.project_id) {
                            continue;
                        }
                        let daemon_tombstone_ts =
                            sync_state.deleted_projects.get(&p.project_id).copied();
                        let local_tombstone_ts =
                            local_meta.project_deleted_at_ms.get(&p.project_id).copied();
                        let pending_del_ts = pending_deletes.get(&p.project_id).copied();
                        let authoritative_del_ts =
                            [daemon_tombstone_ts, local_tombstone_ts, pending_del_ts]
                                .into_iter()
                                .flatten()
                                .max();
                        let tombstoned = daemon_tombstone_ts
                            .is_some_and(|del_ts| del_ts >= p.updated_at_ms)
                            || local_tombstone_ts.is_some_and(|del_ts| del_ts >= p.updated_at_ms)
                            || pending_del_ts.is_some();
                        // On initial connect, protect genuinely newer non-tombstoned local projects
                        // from being wiped by a stale daemon snapshot; seed them upward instead.
                        if !tombstoned
                            && !is_live_update
                            && p.updated_at_ms > sync_state.updated_at_ms
                        {
                            to_seed_to_daemon.push(HostProjectEntry {
                                project_id: p.project_id.clone(),
                                name: p.name.clone(),
                                directories: p.directories.clone(),
                                sort_order: 0,
                                hidden: false,
                                updated_at_ms: p.updated_at_ms,
                            });
                        } else {
                            // Never fabricate a synthetic deletion tombstone when neither the daemon
                            // nor local deletion metadata tombstoned `p` — otherwise an intermediate
                            // snapshot lacking a newer project would poison `local_meta` and emit a
                            // bogus `DeleteHostProject` when the real create snapshot arrives next.
                            stale_ids.push((
                                id.clone(),
                                authoritative_del_ts.filter(|&del_ts| del_ts >= p.updated_at_ms),
                            ));
                        }
                    }
                }
                for (stale_id, maybe_del_ts) in stale_ids {
                    projs.remove(&stale_id);
                    let _ = self.store.delete_client_project(&stale_id);
                    if let Some(del_ts) = maybe_del_ts {
                        local_meta.record_project_deleted(&stale_id, del_ts);
                        meta_mutated = true;
                    }
                }
                for entry in &sync_state.projects {
                    if pending_deletes.contains_key(&entry.project_id) {
                        continue;
                    }
                    let daemon_del_ts = sync_state
                        .deleted_projects
                        .get(&entry.project_id)
                        .copied()
                        .unwrap_or(0);
                    let local_del_ts = local_meta
                        .project_deleted_at_ms
                        .get(&entry.project_id)
                        .copied()
                        .unwrap_or(0);
                    let max_del_ts = daemon_del_ts.max(local_del_ts);
                    if max_del_ts > 0
                        && entry.updated_at_ms > 0
                        && max_del_ts >= entry.updated_at_ms
                    {
                        if projs.remove(&entry.project_id).is_some() {
                            let _ = self.store.delete_client_project(&entry.project_id);
                        }
                        if local_del_ts >= entry.updated_at_ms && daemon_del_ts < local_del_ts {
                            to_delete_on_daemon.push(entry.project_id.clone());
                        }
                        continue;
                    }
                    if let Some(queued) = pending_upserts.get(&entry.project_id)
                        && queued.updated_at_ms > entry.updated_at_ms
                    {
                        continue;
                    }
                    let stored = StoredClientProject {
                        project_id: entry.project_id.clone(),
                        host_id: host_id.to_string(),
                        name: entry.name.clone(),
                        directories: entry.directories.clone(),
                        updated_at_ms: entry.updated_at_ms.max(now_ms.min(1)),
                    };
                    let _ = self.store.upsert_client_project(&stored);
                    if local_meta
                        .project_deleted_at_ms
                        .remove(&entry.project_id)
                        .is_some()
                    {
                        meta_mutated = true;
                    }
                    projs.insert(
                        entry.project_id.clone(),
                        ClientProjectView {
                            project_id: stored.project_id,
                            host_id: stored.host_id,
                            name: stored.name,
                            directories: stored.directories,
                            updated_at_ms: stored.updated_at_ms,
                        },
                    );
                }
            }
        }
        if meta_mutated {
            let _ = save_sync_meta_to_store(&self.store, &local_meta);
        }
        for del_pid in to_delete_on_daemon {
            self.dispatch_wire_or_queue(
                host_id,
                WireMessage::DeleteHostProject {
                    request_id: Uuid::new_v4(),
                    project_id: del_pid,
                },
            );
        }
        for seed in to_seed_to_daemon {
            self.dispatch_wire_or_queue(
                host_id,
                WireMessage::UpsertHostProject {
                    request_id: Uuid::new_v4(),
                    project: seed,
                },
            );
        }

        // 2. Reconcile manual project order for this host.
        if !has_pending_order && (is_live_update || !sync_state.project_order.is_empty()) {
            let host_project_ids: HashSet<String> = self
                .projects
                .read()
                .ok()
                .map(|g| {
                    g.values()
                        .filter(|p| p.host_id == host_id)
                        .map(|p| p.project_id.clone())
                        .collect()
                })
                .unwrap_or_default();
            let host_prefix = format!("{host_id}::");
            let belongs_to_host = |key: &str| -> bool {
                host_project_ids.contains(key) || key.starts_with(&host_prefix)
            };
            if let Ok(mut order) = self.project_order.write() {
                let first_pos = order.iter().position(|k| belongs_to_host(k));
                let mut others: Vec<String> = order
                    .iter()
                    .filter(|k| !belongs_to_host(k))
                    .cloned()
                    .collect();
                let insert_at = first_pos.unwrap_or(others.len()).min(others.len());
                let mut merged = Vec::with_capacity(others.len() + sync_state.project_order.len());
                merged.extend(others.drain(..insert_at));
                for k in sync_state.project_order {
                    if !merged.contains(&k) {
                        merged.push(k);
                    }
                }
                for k in others {
                    if !merged.contains(&k) {
                        merged.push(k);
                    }
                }
                if *order != merged {
                    *order = merged;
                    if let Ok(json) = serde_json::to_string(&*order) {
                        let _ = self.store.set_client_kv("project_order", &json, now_ms);
                    }
                }
            }
        }

        // 3. Reconcile strongly-typed cross-device UI preferences (Channel 1: Daemon Realtime Sync).
        let daemon_prefs = sync_state.client_ui_prefs.unwrap_or_default();
        let (ui_mask, merged_snapshot, needs_daemon_catchup, default_mode_sync) = {
            if let Ok(mut guard) = self.ui_prefs.write() {
                let mask = if daemon_prefs.is_empty() {
                    orbit_protocol::UiPrefsChangeMask::default()
                } else {
                    guard.merge_from(&daemon_prefs)
                };
                if mask.any_changed
                    && let Ok(raw) = serde_json::to_string(&*guard)
                {
                    let ts = guard.max_updated_at_ms().max(now_ms);
                    let _ =
                        self.store
                            .set_client_kv(orbit_protocol::KV_CLIENT_UI_PREFS_V2, &raw, ts);
                }
                let catchup =
                    !is_live_update && !guard.is_empty() && guard.has_newer_than(&daemon_prefs);
                let mode_sync = if mask.default_mode_changed {
                    guard.default_session_mode.as_ref().and_then(|v| {
                        parse_session_mode_str(&v.value).map(|m| (m, v.updated_at_ms))
                    })
                } else {
                    None
                };
                (mask, guard.clone(), catchup, mode_sync)
            } else {
                (
                    orbit_protocol::UiPrefsChangeMask::default(),
                    orbit_protocol::ClientUiPrefsState::default(),
                    false,
                    None,
                )
            }
        };

        if let Some((mode, ts)) = default_mode_sync {
            self.set_account_default_mode(mode, ts);
        }
        if needs_daemon_catchup {
            self.dispatch_wire(
                host_id,
                WireMessage::MergeHostClientUiPrefs {
                    request_id: Uuid::new_v4(),
                    prefs: Box::new(merged_snapshot.clone()),
                },
            );
        }
        if ui_mask.any_changed {
            // Relay merged preferences to any other online fleet hosts so multi-host setups converge.
            self.broadcast_ui_prefs_to_online_hosts(&merged_snapshot, Some(host_id));
            self.schedule_cloud_auto_sync(false);
            self.emit(|revision| CoreNotification::UiPreferencesChanged { revision });
            if ui_mask.sidebar_changed {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }
    }

    fn enqueue_handle_wire(&self, handle: HostSessionHandle, msg: WireMessage) {
        if let Some(msg) = handle.try_send_wire_or_return_if_full(msg) {
            self.runtime.spawn(async move {
                let _ = handle.send_wire(msg).await;
            });
        }
    }

    pub(super) fn dispatch_wire(&self, host_id: &str, msg: WireMessage) {
        let session = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).and_then(|h| h.session.clone()));
        if let Some(handle) = session {
            self.enqueue_handle_wire(handle, msg);
        }
    }

    pub(super) fn flush_host_outbox(&self, host_id: &str) {
        const OUTBOX_MAX_AGE_MS: i64 = 7 * 24 * 60 * 60 * 1000;
        const MAX_OUTBOX_ATTEMPTS: u32 = 8;
        let Some(writer) = self.hosts.read().ok().and_then(|hosts| {
            let h = hosts.get(host_id)?;
            h.session.as_ref()?;
            Some(h.outbox_writer.clone())
        }) else {
            return;
        };
        let hosts = Arc::clone(&self.hosts);
        let store = Arc::clone(&self.store);
        let subscribers = Arc::clone(&self.subscribers);
        let revision = Arc::clone(&self.revision);
        let sidebar_data_revision = Arc::clone(&self.sidebar_data_revision);
        let app_in_background = Arc::clone(&self.app_in_background);
        let pending_bg_resync = Arc::clone(&self.pending_bg_resync);
        let host_id = host_id.to_owned();
        self.runtime.spawn(async move {
            let emit_ev = |make_event: Box<dyn FnOnce(u64) -> CoreNotification + Send>| {
                let mut ev = make_event(0);
                if ev.affects_sidebar() {
                    sidebar_data_revision.fetch_add(1, Ordering::SeqCst);
                }
                let rev = revision.fetch_add(1, Ordering::SeqCst) + 1;
                ev.set_revision(rev);
                if app_in_background.load(Ordering::Relaxed) {
                    pending_bg_resync.store(true, Ordering::Relaxed);
                    return;
                }
                let subs = subscribers
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                for s in subs {
                    s.on_notification(ev.clone());
                }
            };
            let rollback_evicted_send_prompt =
                |hosts: &Arc<RwLock<HashMap<String, HostMemoryState>>>,
                 host_id: &str,
                 msg: &WireMessage,
                 reason: &str| {
                    if let WireMessage::SendPrompt(req) = msg {
                        let mut mutated_timeline = false;
                        let mut mutated_host = false;
                        if let Ok(mut guard) = hosts.write()
                            && let Some(h) = guard.get_mut(host_id)
                        {
                            h.agent_req_by_req_id.remove(&req.request_id);
                            h.pending_optimistic_prompt_by_req_id.remove(&req.request_id);
                            if let Some(ref mid) = req.message_id {
                                let (mt, mh) =
                                    h.rollback_optimistic_prompt_by_message_id(&req.agent_id, mid);
                                mutated_timeline = mt;
                                mutated_host = mh;
                            }
                            if mutated_timeline {
                                record_agent_rpc_error(
                                    h,
                                    &req.agent_id,
                                    reason,
                                    format!("[send_prompt_failed] {reason}"),
                                    false,
                                );
                            }
                        }
                        if mutated_host {
                            let hid = host_id.to_string();
                            emit_ev(Box::new(move |rev| CoreNotification::HostChanged {
                                revision: rev,
                                host_id: hid,
                            }));
                        }
                        if mutated_timeline {
                            let hid = host_id.to_string();
                            let aid = req.agent_id.clone();
                            emit_ev(Box::new(move |rev| CoreNotification::TimelineChanged {
                                revision: rev,
                                host_id: hid,
                                agent_id: aid,
                            }));
                        }
                    }
                };
            let _guard = writer.lock().await;
            let Some(handle) = hosts.read().ok().and_then(|hosts| {
                let h = hosts.get(&host_id)?;
                if Arc::ptr_eq(&writer, &h.outbox_writer) {
                    h.session.clone()
                } else {
                    None
                }
            }) else {
                return;
            };
            let list_store = Arc::clone(&store);
            let list_host = host_id.clone();
            let rows = match tokio::task::spawn_blocking(move || {
                let _ = list_store.prune_stale_outbox(OUTBOX_MAX_AGE_MS);
                list_store.list_pending_outbox(&list_host)
            })
            .await
            {
                Ok(Ok(rows)) => rows,
                Ok(Err(error)) => {
                    tracing::warn!(%host_id, %error, "outbox load deferred");
                    return;
                }
                Err(error) => {
                    tracing::warn!(%host_id, %error, "outbox load worker failed");
                    return;
                }
            };
            for row in rows {
                if row.attempts >= MAX_OUTBOX_ATTEMPTS {
                    tracing::warn!(
                        %host_id,
                        outbox_id = row.id,
                        attempts = row.attempts,
                        "evicting poison-pill outbox entry after max retries"
                    );
                    if let Ok(evicted_msg) = WireMessage::from_json_str(&row.payload_json) {
                        rollback_evicted_send_prompt(
                            &hosts,
                            &host_id,
                            &evicted_msg,
                            "Prompt could not be delivered after repeated retries",
                        );
                    }
                    let rm_store = Arc::clone(&store);
                    let row_id = row.id;
                    let _ = tokio::task::spawn_blocking(move || {
                        rm_store.remove_pending_outbox(row_id)
                    })
                    .await;
                    continue;
                }
                let msg: WireMessage = match WireMessage::from_json_str(&row.payload_json) {
                    Ok(msg) => msg,
                    Err(error) => {
                        tracing::warn!(
                            %host_id,
                            outbox_id = row.id,
                            %error,
                            "evicting unparseable stored outbox frame"
                        );
                        let rm_store = Arc::clone(&store);
                        let row_id = row.id;
                        let _ = tokio::task::spawn_blocking(move || {
                            rm_store.remove_pending_outbox(row_id)
                        })
                        .await;
                        continue;
                    }
                };
                let evicted_prompt_info = match &msg {
                    WireMessage::SendPrompt(req) => Some((
                        req.request_id,
                        req.agent_id.clone(),
                        req.message_id.clone(),
                    )),
                    _ => None,
                };
                match handle.send_wire_confirmed(msg).await {
                    Ok(()) => {
                        let rm_store = Arc::clone(&store);
                        let row_id = row.id;
                        if let Ok(Err(error)) = tokio::task::spawn_blocking(move || {
                            rm_store.remove_pending_outbox(row_id)
                        })
                        .await
                        {
                            tracing::warn!(%host_id, outbox_id = row_id, %error, "outbox remove failed");
                        }
                    }
                    Err(crate::OutboxSendError::EncodeFailed) => {
                        tracing::warn!(
                            %host_id,
                            outbox_id = row.id,
                            "evicting non-encodable outbox frame"
                        );
                        if let Some((req_id, aid, mid)) = evicted_prompt_info {
                            let synth = WireMessage::SendPrompt(Box::new(
                                orbit_protocol::SendPromptRequest {
                                    request_id: req_id,
                                    agent_id: aid,
                                    prompt: String::new(),
                                    display_prompt: None,
                                    badges: Vec::new(),
                                    active_turn_behavior: orbit_protocol::ActiveTurnBehavior::default(),
                                    message_id: mid,
                                    caller_agent_id: None,
                                    caller_host_id: None,
                                    caller_title: None,
                                    notify_on_finish: None,
                                    command_invocation: None,
                                },
                            ));
                            rollback_evicted_send_prompt(
                                &hosts,
                                &host_id,
                                &synth,
                                "Prompt could not be encoded for transport",
                            );
                        }
                        let rm_store = Arc::clone(&store);
                        let row_id = row.id;
                        let _ = tokio::task::spawn_blocking(move || {
                            rm_store.remove_pending_outbox(row_id)
                        })
                        .await;
                    }
                    Err(crate::OutboxSendError::TransportFailed) => {
                        let mark_store = Arc::clone(&store);
                        let row_id = row.id;
                        let _ = tokio::task::spawn_blocking(move || {
                            mark_store.mark_outbox_attempt(row_id, "transport write failed")
                        })
                        .await;
                        tracing::warn!(%host_id, outbox_id = row_id, "outbox delivery deferred");
                        break;
                    }
                }
            }
        });
    }

    pub(super) fn dispatch_wire_or_queue(&self, host_id: &str, msg: WireMessage) {
        if matches!(msg, WireMessage::Ping { .. } | WireMessage::Pong { .. }) {
            self.dispatch_wire(host_id, msg);
            return;
        }
        let is_transient = matches!(
            msg,
            WireMessage::AttachTerminal { .. }
                | WireMessage::SubscribeTimeline { .. }
                | WireMessage::SubscribeProviderSubagent { .. }
                | WireMessage::GetGitDiff { .. }
                | WireMessage::GetGitStatus { .. }
                | WireMessage::GetWorkspaceBoard { .. }
                | WireMessage::InspectGitRepos { .. }
                | WireMessage::ListAcpAgents { .. }
                | WireMessage::ListDirectory { .. }
                | WireMessage::ListPendingPermissions { .. }
                | WireMessage::ListProviderModels { .. }
                | WireMessage::ListProviderSubagents { .. }
                | WireMessage::ListScheduleRuns { .. }
                | WireMessage::ListWorkspaceEvents { .. }
                | WireMessage::ListWorkspaceFiles { .. }
                | WireMessage::ListWorkspaceScripts { .. }
                | WireMessage::RefreshQuotas { .. }
                | WireMessage::GetTaskRoutingPolicy { .. }
                | WireMessage::ListCliHarnesses { .. }
                | WireMessage::ResolveTaskRoute { .. }
                | WireMessage::ListAccountSlots { .. }
        );
        if is_transient {
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(host_id)
            {
                if let Some(handle) = h.session.clone() {
                    drop(hosts);
                    self.enqueue_handle_wire(handle, msg);
                } else {
                    h.transient_requests.push(msg);
                }
            }
            return;
        }
        let host_exists = self
            .hosts
            .read()
            .ok()
            .is_some_and(|hosts| hosts.contains_key(host_id));
        if !host_exists {
            return;
        }
        // Perform JSON serialization and SQLite outbox persistence OUTSIDE `self.hosts.write()`
        // so disk I/O never stalls UI readers or incoming wire handlers.
        let result = msg
            .to_json_string()
            .map_err(orbit_store::StoreError::from)
            .and_then(|json| self.store.enqueue_pending_outbox(host_id, &json));
        if let Err(error) = result {
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(host_id)
            {
                h.last_error = Some(error.to_string());
            }
            tracing::warn!(%host_id, %error, "could not queue host request");
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_owned(),
            });
            return;
        }
        self.flush_host_outbox(host_id);
    }

    pub(super) fn dispatch_wire_queued(self: &Arc<Self>, host_id: &str, msg: WireMessage) {
        self.dispatch_wire_or_queue(host_id, msg);
        if self.hosts.read().ok().and_then(|hosts| {
            hosts
                .get(host_id)
                .map(|h| h.session.is_none() && !h.connecting_in_flight)
        }) == Some(true)
        {
            self.connect_host_async(host_id.to_owned());
        }
    }

    pub fn refresh_host(&self, host_id: &str) {
        self.dispatch_wire(
            host_id,
            WireMessage::GetHostSyncState {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::DiscoverProjects {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListModels {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListWorkspaces {
                request_id: Uuid::new_v4(),
                include_archived: true,
                include_background: false,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListAgents {
                request_id: Uuid::new_v4(),
                workspace_id: None,
                include_archived: true,
                include_background: false,
                parent_agent_id: None,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListTerminals {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListProfiles {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListAcpAgents {
                request_id: Uuid::new_v4(),
            },
        );
        let list_artifacts_req_id = Uuid::new_v4();
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(h) = hosts.get_mut(host_id)
        {
            if h.unsolicited_unfiltered_artifact_reqs.len() >= 64 {
                h.unsolicited_unfiltered_artifact_reqs.clear();
            }
            h.unsolicited_unfiltered_artifact_reqs
                .insert(list_artifacts_req_id);
        }
        self.dispatch_wire(
            host_id,
            WireMessage::ListArtifacts {
                request_id: list_artifacts_req_id,
                workspace_id: None,
                agent_id: None,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListSchedules {
                request_id: Uuid::new_v4(),
                include_completed: true,
            },
        );
        let active_mesh_id = Some(self.active_mesh_id());
        self.dispatch_wire(
            host_id,
            WireMessage::ListConnectedHosts {
                request_id: Uuid::new_v4(),
                mesh_id: active_mesh_id,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::GetOrchestrationConfig {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::GetKeepAwakeStatus {
                request_id: Uuid::new_v4(),
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListOrchestrationSkills {
                request_id: Uuid::new_v4(),
            },
        );
        let bg_skills_req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.background_managed_skills_reqs.len() >= 64 {
                h.background_managed_skills_reqs.clear();
            }
            h.background_managed_skills_reqs.insert(bg_skills_req_id);
        }
        self.dispatch_wire(
            host_id,
            WireMessage::ListManagedSkills {
                request_id: bg_skills_req_id,
                cwd: None,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListPendingPermissions {
                request_id: Uuid::new_v4(),
                agent_id: None,
            },
        );
        self.dispatch_wire(
            host_id,
            WireMessage::ListProviderModels {
                request_id: Uuid::new_v4(),
                force_refresh: false,
            },
        );
    }

    pub fn refresh_provider_models(self: &Arc<Self>, host_id: &str, force_refresh: bool) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListProviderModels {
                request_id: Uuid::new_v4(),
                force_refresh,
            },
        );
    }

    pub fn refresh_quotas(self: &Arc<Self>, host_id: &str) {
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(h) = hosts.get_mut(host_id)
            && !should_send_quota_refresh(
                &mut h.last_quota_refresh_sent_at,
                std::time::Instant::now(),
                EXPLICIT_QUOTA_REFRESH_DEBOUNCE,
            )
        {
            return;
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::RefreshQuotas {
                request_id: Uuid::new_v4(),
            },
        );
    }

    pub(super) async fn try_connect_host_via_peer_bridges(
        self: &Arc<Self>,
        target_host_id: &str,
        target_profile: &SavedHostProfile,
    ) -> Option<HostSessionHandle> {
        let active_mesh = self.active_mesh_id();
        let mut direct_candidates: Vec<(String, HostSessionHandle)> = Vec::new();
        let mut relay_candidates: Vec<(String, HostSessionHandle)> = Vec::new();
        {
            let Ok(guard) = self.hosts.read() else {
                return None;
            };
            let preferred_ids = guard
                .get(target_host_id)
                .map(|h| h.bridge_host_ids.clone())
                .unwrap_or_default();
            let mut seen = HashSet::new();
            let mut push_bridge = |bridge_id: String, bridge: &HostMemoryState| {
                if bridge_id != target_host_id
                    && seen.insert(bridge_id.clone())
                    && let Some(ref session) = bridge.session
                {
                    if bridge.profile.state == HostConnectionState::OnlineDirect {
                        direct_candidates.push((bridge_id, session.clone()));
                    } else {
                        relay_candidates.push((bridge_id, session.clone()));
                    }
                }
            };
            for bridge_id in preferred_ids {
                if let Some(bridge) = guard.get(&bridge_id) {
                    push_bridge(bridge_id, bridge);
                }
            }
            for (hid, h) in guard.iter() {
                push_bridge(hid.clone(), h);
            }
        }
        let mut candidates = direct_candidates;
        candidates.extend(relay_candidates);

        for (bridge_host_id, bridge_session) in candidates {
            match connect_via_peer_bridge_with_mesh(
                &bridge_session,
                target_host_id,
                &target_profile.daemon_pubkey_b64,
                &target_profile.pairing_secret,
                None,
                Some(&active_mesh),
            )
            .await
            {
                Ok(handle) => {
                    let stored_to_persist = if let Ok(mut guard) = self.hosts.write()
                        && let Some(h) = guard.get_mut(target_host_id)
                    {
                        if !h.bridge_host_ids.iter().any(|id| id == &bridge_host_id) {
                            h.bridge_host_ids.insert(0, bridge_host_id);
                            h.bridge_host_ids.truncate(16);
                            Some(h.to_stored_host())
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    if let Some(stored) = stored_to_persist {
                        let _ = self.store.upsert_client_host(&stored);
                        let now_ms = now_unix_ms();
                        self.record_cloud_meta_mutation(|meta| {
                            meta.record_host_mutated(target_host_id, now_ms);
                        });
                    }
                    return Some(handle);
                }
                Err(err) if err.is_auth_error() => return None,
                Err(_) => continue,
            }
        }
        None
    }

    // --- Mobile App & Network Lifecycle Hooks (iOS / Android / HarmonyOS) ---

    pub(super) async fn wait_inbound_liveness(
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
        type ConnectedRefresh = (String, HostSessionHandle, u64, bool, Vec<(String, u64)>);

        self.app_in_background.store(false, Ordering::Release);
        let had_bg_changes = self.pending_bg_resync.swap(false, Ordering::AcqRel);
        let is_online = self.network_online.load(Ordering::Relaxed);

        let mut reconnect_ids: Vec<(String, bool)> = Vec::new();
        let mut connected: Vec<ConnectedRefresh> = Vec::new();
        let mut resync_hosts: Vec<(String, Option<String>)> = Vec::new();

        if let Ok(mut guard) = self.hosts.write() {
            for (host_id, h) in guard.iter_mut() {
                if had_bg_changes {
                    resync_hosts.push((host_id.clone(), h.active_timeline_agent_id.clone()));
                }
                if let Some(ref handle) = h.session
                    && h.profile.state != HostConnectionState::Disconnected
                {
                    let resubs = self.collect_timeline_resubscriptions(h);
                    for (aid, since_seq) in &resubs {
                        h.caught_up_agents.remove(aid);
                        if *since_seq == 0 {
                            h.pending_tail_catchups.insert(aid.clone());
                        }
                    }
                    connected.push((
                        host_id.clone(),
                        handle.clone(),
                        h.session_gen,
                        h.is_local,
                        resubs,
                    ));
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

        for (host_id, handle, conn_gen, is_local, resubs) in connected {
            self.flush_host_outbox(&host_id);
            let core = Arc::clone(self);
            self.runtime.spawn(async move {
                let mut rx = handle.subscribe_wire();
                let ping_res = handle
                    .send_wire(WireMessage::Ping {
                        ts_ms: unix_ms_now(),
                    })
                    .await;
                if ping_res.is_err() {
                    core.handle_unexpected_disconnect(&host_id, Some(conn_gen));
                    return;
                }
                let _ = handle
                    .send_wire(WireMessage::GetHostSyncState {
                        request_id: Uuid::new_v4(),
                    })
                    .await;
                let _ = handle
                    .send_wire(WireMessage::ListWorkspaces {
                        request_id: Uuid::new_v4(),
                        include_archived: true,
                        include_background: false,
                    })
                    .await;
                let _ = handle
                    .send_wire(WireMessage::ListAgents {
                        request_id: Uuid::new_v4(),
                        workspace_id: None,
                        include_archived: true,
                        include_background: false,
                        parent_agent_id: None,
                    })
                    .await;
                let draft_sync_ok = core
                    .hosts
                    .read()
                    .ok()
                    .and_then(|g| g.get(&host_id).map(|h| h.composer_draft_sync_supported))
                    .unwrap_or(false);
                if draft_sync_ok {
                    let _ = handle.send_wire(WireMessage::ListComposerDrafts).await;
                }
                for (agent_id, since_seq) in resubs {
                    let _ = handle
                        .send_wire(WireMessage::SubscribeTimeline {
                            request_id: Uuid::new_v4(),
                            agent_id,
                            since_seq,
                            tail_limit: Some(300),
                        })
                        .await;
                }
                if !is_local && !Self::wait_inbound_liveness(&mut rx, Duration::from_secs(4)).await
                {
                    core.handle_unexpected_disconnect(&host_id, Some(conn_gen));
                }
            });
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
        self.media_server.trim_for_memory_pressure(0);
        self.flush_mobile_replica();
    }

    pub fn mark_app_background(&self) {
        self.app_in_background.store(true, Ordering::Release);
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
        type ConnectedNetRefresh = (String, HostSessionHandle, u64, bool, Vec<(String, u64)>);

        let prev_cellular = self
            .network_is_cellular
            .swap(is_cellular, Ordering::Relaxed);
        self.network_online.store(is_online, Ordering::Release);
        if !is_online || self.app_in_background.load(Ordering::Relaxed) {
            return;
        }
        let bearer_changed = prev_cellular != is_cellular;
        if (!is_cellular || bearer_changed)
            && let Ok(mut routes) = self.last_route_was_relay.write()
        {
            routes.clear();
        }

        let mut reconnect_ids: Vec<(String, bool)> = Vec::new();
        let mut connected: Vec<ConnectedNetRefresh> = Vec::new();

        if let Ok(mut guard) = self.hosts.write() {
            for (host_id, h) in guard.iter_mut() {
                h.reconnect_attempt = 0;
                h.ssh_heal_attempted = false;
                if let Some(ref handle) = h.session
                    && h.profile.state != HostConnectionState::Disconnected
                {
                    let resubs = self.collect_timeline_resubscriptions(h);
                    for (aid, since_seq) in &resubs {
                        h.caught_up_agents.remove(aid);
                        if *since_seq == 0 {
                            h.pending_tail_catchups.insert(aid.clone());
                        }
                    }
                    connected.push((
                        host_id.clone(),
                        handle.clone(),
                        h.session_gen,
                        h.is_local,
                        resubs,
                    ));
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

        for (host_id, handle, conn_gen, is_local, resubs) in connected {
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
                let _ = handle
                    .send_wire(WireMessage::ListAgents {
                        request_id: Uuid::new_v4(),
                        workspace_id: None,
                        include_archived: true,
                        include_background: false,
                        parent_agent_id: None,
                    })
                    .await;
                for (agent_id, since_seq) in resubs {
                    let _ = handle
                        .send_wire(WireMessage::SubscribeTimeline {
                            request_id: Uuid::new_v4(),
                            agent_id,
                            since_seq,
                            tail_limit: Some(300),
                        })
                        .await;
                }
                if is_local {
                    return;
                }
                if !Self::wait_inbound_liveness(&mut rx, Duration::from_secs(4)).await {
                    core.handle_unexpected_disconnect(&host_id, Some(conn_gen));
                }
            });
        }
    }

    pub(super) fn require_online_session(
        &self,
        host_id: &str,
    ) -> Result<HostSessionHandle, String> {
        let guard = self
            .hosts
            .read()
            .map_err(|_| "host state lock poisoned".to_string())?;
        let h = guard
            .get(host_id)
            .ok_or_else(|| format!("host `{host_id}` not found"))?;
        h.session
            .clone()
            .ok_or_else(|| format!("host `{host_id}` is currently offline"))
    }
}
