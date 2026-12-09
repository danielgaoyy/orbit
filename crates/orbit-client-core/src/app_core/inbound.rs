//! Authoritative inbound wire & binary terminal frame processing.

use super::*;

pub(super) fn enqueue_client_preview_tunnel_data(
    active_tunnels: &mut HashMap<Uuid, PreviewTunnelSink>,
    tunnel_id: Uuid,
    payload_b64: &str,
) -> Result<(), &'static str> {
    use base64::Engine as _;

    if !active_tunnels.contains_key(&tunnel_id) {
        return Ok(());
    }
    let fail = |tunnels: &mut HashMap<Uuid, PreviewTunnelSink>, reason: &'static str| {
        if let Some(removed) = tunnels.remove(&tunnel_id) {
            let _ = removed.cancel_tx.send(true);
        }
        Err(reason)
    };

    if payload_b64.is_empty() {
        return fail(active_tunnels, "empty preview tunnel frame");
    }
    if payload_b64.len() > (MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES / 3 + 2) * 4 {
        return fail(active_tunnels, "preview tunnel frame exceeds size limit");
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(payload_b64) else {
        return fail(active_tunnels, "invalid preview tunnel base64 payload");
    };
    let len = bytes.len();
    if len == 0 {
        return fail(active_tunnels, "empty preview tunnel frame");
    }
    if len > MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES {
        return fail(active_tunnels, "preview tunnel frame exceeds size limit");
    }

    let send_err = {
        let Some(sink) = active_tunnels.get(&tunnel_id) else {
            return Ok(());
        };
        let reserved = {
            let mut cur = sink.queued_bytes.load(std::sync::atomic::Ordering::Acquire);
            loop {
                let Some(next) = cur
                    .checked_add(len)
                    .filter(|n| *n <= MAX_PREVIEW_TUNNEL_QUEUED_BYTES)
                else {
                    break false;
                };
                match sink.queued_bytes.compare_exchange_weak(
                    cur,
                    next,
                    std::sync::atomic::Ordering::AcqRel,
                    std::sync::atomic::Ordering::Acquire,
                ) {
                    Ok(_) => break true,
                    Err(actual) => cur = actual,
                }
            }
        };
        if !reserved {
            Some("preview tunnel byte buffer overflow")
        } else {
            let chunk = ClientQueuedPreviewBytes {
                data: bytes,
                len,
                queued_bytes: Arc::clone(&sink.queued_bytes),
            };
            match sink.tx.try_send(chunk) {
                Ok(()) => None,
                Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                    Some("preview tunnel frame queue overflow")
                }
                Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                    Some("preview tunnel closed")
                }
            }
        }
    };

    if let Some(reason) = send_err {
        return fail(active_tunnels, reason);
    }
    Ok(())
}

pub(super) fn cleanup_failed_preview_tunnel_open(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    request_id: Uuid,
    tunnel_id: Uuid,
) {
    if let Ok(mut guard) = core.hosts.write()
        && let Some(h) = guard.get_mut(host_id)
    {
        h.pending_rpcs.remove(&request_id);
        h.active_preview_tunnels.remove(&tunnel_id);
    }
}

pub(super) async fn await_preview_tunnel_open_ack(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    session: &HostSessionHandle,
    request_id: Uuid,
    tunnel_id: Uuid,
    ack_rx: tokio::sync::oneshot::Receiver<Result<u16, String>>,
    timeout: Duration,
) -> Result<u16, String> {
    match tokio::time::timeout(timeout, ack_rx).await {
        Ok(Ok(Ok(port))) => Ok(port),
        Ok(Ok(Err(err))) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            Err(err)
        }
        Ok(Err(_)) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            let _ = session
                .send_wire(WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some("open_abandoned".to_string()),
                })
                .await;
            Err("Host disconnected while opening remote preview service tunnel".to_string())
        }
        Err(_) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            let _ = session
                .send_wire(WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some("open_timeout".to_string()),
                })
                .await;
            Err("Timed out verifying remote preview service tunnel".to_string())
        }
    }
}

pub(super) async fn wait_client_tunnel_cancelled(
    cancel_rx: &mut tokio::sync::watch::Receiver<bool>,
) {
    if *cancel_rx.borrow() {
        return;
    }
    while cancel_rx.changed().await.is_ok() {
        if *cancel_rx.borrow() {
            return;
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn pump_remote_preview_connection(
    core: Arc<OrbitAppCore>,
    host_id: String,
    session_gen: u64,
    session: HostSessionHandle,
    request_id: Uuid,
    tunnel_id: Uuid,
    target_port: u16,
    proxy_host: Option<String>,
    connections: Arc<std::sync::Mutex<PreviewListenerConnections>>,
    stream: tokio::net::TcpStream,
) {
    use base64::Engine as _;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
    let (down_tx, mut down_rx) =
        tokio::sync::mpsc::channel::<ClientQueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_QUEUED_FRAMES);
    let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (cancel_tx, mut cancel_rx) = tokio::sync::watch::channel(false);

    let registered = match core.hosts.write() {
        Ok(mut guard) => match guard.get_mut(&host_id) {
            Some(h) if h.session.is_some() && h.session_gen == session_gen => {
                h.pending_rpcs.insert_typed(request_id, ack_tx);
                h.active_preview_tunnels.insert(
                    tunnel_id,
                    PreviewTunnelSink {
                        tx: down_tx,
                        queued_bytes: Arc::clone(&queued_bytes),
                        cancel_tx,
                    },
                );
                true
            }
            _ => false,
        },
        Err(_) => false,
    };
    if !registered {
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    if session
        .send_wire(WireMessage::PreviewTunnelOpen {
            request_id,
            tunnel_id,
            target_port,
            proxy_host,
        })
        .await
        .is_err()
    {
        cleanup_failed_preview_tunnel_open(&core, &host_id, request_id, tunnel_id);
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    if await_preview_tunnel_open_ack(
        &core,
        &host_id,
        &session,
        request_id,
        tunnel_id,
        ack_rx,
        PREVIEW_TUNNEL_OPEN_TIMEOUT,
    )
    .await
    .is_err()
    {
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    let (mut tcp_reader, mut tcp_writer) = stream.into_split();

    let mut write_task = tokio::spawn(async move {
        while let Some(chunk) = down_rx.recv().await {
            if tcp_writer.write_all(&chunk.data).await.is_err() {
                return Err(());
            }
            drop(chunk);
        }
        let _ = tcp_writer.shutdown().await;
        Ok::<(), ()>(())
    });
    let _write_guard = AbortPreviewTaskOnDrop(write_task.abort_handle());

    let read_session = session.clone();
    let mut read_task = tokio::spawn(async move {
        let mut read_buf = vec![0u8; 32 * 1024];
        loop {
            match tcp_reader.read(&mut read_buf).await {
                Ok(0) => return Ok::<(), ()>(()),
                Ok(n) => {
                    let payload_b64 =
                        base64::engine::general_purpose::STANDARD.encode(&read_buf[..n]);
                    if read_session
                        .send_wire(WireMessage::PreviewTunnelData {
                            tunnel_id,
                            payload_b64,
                        })
                        .await
                        .is_err()
                    {
                        return Err(());
                    }
                }
                Err(_) => return Err(()),
            }
        }
    });
    let _read_guard = AbortPreviewTaskOnDrop(read_task.abort_handle());

    let mut read_done = false;
    let cancelled_by_overflow = loop {
        tokio::select! {
            write_res = &mut write_task => {
                let _ = write_res;
                break false;
            }
            read_res = &mut read_task, if !read_done => {
                read_done = true;
                if !matches!(read_res, Ok(Ok(()))) {
                    break false;
                }
            }
            _ = wait_client_tunnel_cancelled(&mut cancel_rx) => {
                break true;
            }
        }
    };

    drop(_write_guard);
    drop(_read_guard);

    if let Ok(mut guard) = core.hosts.write()
        && let Some(h) = guard.get_mut(&host_id)
    {
        h.active_preview_tunnels.remove(&tunnel_id);
    }
    if let Ok(mut guard) = connections.lock() {
        guard.conns.remove(&tunnel_id);
    }
    if !cancelled_by_overflow {
        let _ = session
            .send_wire(WireMessage::PreviewTunnelClose {
                tunnel_id,
                reason: None,
            })
            .await;
    }
}

pub(super) fn upsert_conditional_timer_record(
    timers: &mut Vec<ConditionalTimerRecord>,
    timer: ConditionalTimerRecord,
) {
    if let Some(slot) = timers.iter_mut().find(|t| t.timer_id == timer.timer_id) {
        *slot = timer;
    } else {
        timers.push(timer);
    }
    timers.sort_by(|a, b| match (a.state.is_armed(), b.state.is_armed()) {
        (true, false) => std::cmp::Ordering::Less,
        (false, true) => std::cmp::Ordering::Greater,
        (true, true) => a
            .fire_at_ms
            .cmp(&b.fire_at_ms)
            .then_with(|| a.created_at_ms.cmp(&b.created_at_ms)),
        (false, false) => b
            .resolved_at_ms
            .unwrap_or(b.created_at_ms)
            .cmp(&a.resolved_at_ms.unwrap_or(a.created_at_ms)),
    });
    // Keep all armed timers plus at most 100 recent resolved timers in memory.
    let mut resolved_seen = 0usize;
    timers.retain(|t| {
        if t.state == ConditionalTimerState::Armed {
            true
        } else {
            resolved_seen += 1;
            resolved_seen <= 100
        }
    });
}

impl OrbitAppCore {
    #[cfg(test)]
    pub(super) fn handle_inbound_wire(self: &Arc<Self>, host_id: &str, msg: WireMessage) {
        self.handle_inbound_wire_for_gen(host_id, None, msg);
        self.replica_writer.flush_sync();
    }

    pub(super) fn handle_inbound_wire_for_gen(
        self: &Arc<Self>,
        host_id: &str,
        expected_gen: Option<u64>,
        msg: WireMessage,
    ) {
        let mut notify_fleet = false;
        let mut notify_host = false;
        let mut notify_timeline_agents: Vec<String> = Vec::new();
        let mut push_notify_timeline = |ag_id: String| {
            if !notify_timeline_agents
                .iter()
                .any(|existing| existing == &ag_id)
            {
                notify_timeline_agents.push(ag_id);
            }
        };
        let mut notify_git_cwds: Vec<String> = Vec::new();
        let mut push_notify_git_cwd = |git_cwd: String| {
            if !git_cwd.is_empty() && !notify_git_cwds.iter().any(|existing| existing == &git_cwd) {
                notify_git_cwds.push(git_cwd);
            }
        };
        let mut notify_composer_draft_scopes: Vec<String> = Vec::new();
        let mut push_notify_composer_draft = |scope: String| {
            if !scope.is_empty()
                && !notify_composer_draft_scopes
                    .iter()
                    .any(|existing| existing == &scope)
            {
                notify_composer_draft_scopes.push(scope);
            }
        };
        let mut git_diffs_to_redispatch: Vec<(String, Option<String>, bool)> = Vec::new();
        let mut git_statuses_to_redispatch: Vec<String> = Vec::new();
        let mut auto_subscribe_agent: Option<String> = None;
        let mut continue_catchup: Option<(String, u64)> = None;
        let mut gap_watchdog_agents: Vec<String> = Vec::new();
        let mut continue_subagent_catchup: Option<(String, String, u64)> = None;
        let mut host_to_persist: Option<StoredHostProfile> = None;
        let mut rewound_files_restored_cwd: Option<String> = None;
        let mut stale_replica_agents: Vec<(String, bool)> = Vec::new();
        let mut initial_seen_seeds: Vec<(String, u64)> = Vec::new();
        type ServerPrefSync = (String, u64, Option<(bool, i64)>);
        let mut server_pref_syncs: Vec<ServerPrefSync> = Vec::new();
        let mut host_sync_to_apply: Option<(HostSyncState, bool)> = None;
        let mut flush_terminal_frames: Option<(HostSessionHandle, VecDeque<TerminalBinaryFrame>)> =
            None;
        let mut rebind_terminal_attach: Option<(Uuid, String, u8)> = None;
        let mut preview_tunnels_to_close: Vec<(HostSessionHandle, Uuid, &'static str)> = Vec::new();
        let mut migrated_opt_pref: Option<(String, String)> = None;
        let mut cancel_created_agent: Option<String> = None;
        let mut rewound_seen_reset: Option<(String, u64)> = None;
        let mut adopted_daemon_relay = false;
        let mut adopted_modern_relay: Option<String> = None;
        let mut refresh_mesh_labels = false;
        let mut schedule_vault_refresh = false;
        let mut replica_ops: Vec<ReplicaWriteOp> = Vec::new();
        let mut ancestor_seeds_to_dirty: Vec<(String, String)> = Vec::new();
        let mut push_ancestor_seed = |parent_host: Option<&str>, parent_id: &str| {
            let pid = parent_id.trim();
            if pid.is_empty() {
                return;
            }
            let ph = parent_host
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(host_id);
            if !ancestor_seeds_to_dirty
                .iter()
                .any(|(eh, ep)| eh == ph && ep == pid)
            {
                ancestor_seeds_to_dirty.push((ph.to_string(), pid.to_string()));
            }
        };

        if let Ok(mut guard) = self.hosts.write()
            && let Some(state) = guard.get_mut(host_id)
        {
            if let Some(gen_id) = expected_gen
                && state.session_gen != gen_id
            {
                return;
            }
            match msg {
                WireMessage::Welcome { host } => {
                    if state.profile.hostname != host.hostname {
                        refresh_mesh_labels = true;
                    }
                    state.profile.hostname = host.hostname;
                    state.daemon_version = Some(host.daemon_version);
                    state.daemon_protocol_version = Some(host.protocol_version);
                    state.supports_safe_queue_flush = host.supports_safe_queue_flush;
                    state.board_cas_supported = host.board_cas_supported;
                    state.composer_draft_sync_supported = host.composer_draft_sync_supported;
                    state.supports_rich_side_sessions = host.supports_rich_side_sessions;
                    state.os_arch = Some(format!("{} / {}", host.os, host.arch));
                    if !host.available_providers.is_empty() {
                        state.available_providers = host.available_providers;
                    }
                    let has_pending_relay_override = state.pending_relay_override
                        || state
                            .transient_requests
                            .iter()
                            .any(|m| matches!(m, WireMessage::ConfigureHostRelay { .. }));
                    if let Some(daemon_relay) = normalize_relay_input(host.relay_url.as_deref()) {
                        if should_adopt_daemon_relay(
                            state.profile.relay_url.as_deref(),
                            &daemon_relay,
                            state.is_local,
                            has_pending_relay_override,
                        ) {
                            state.profile.relay_url = Some(daemon_relay.clone());
                            adopted_daemon_relay = true;
                        }
                        if !is_legacy_ssh_relay_without_ft(&daemon_relay)
                            && (state.profile.relay_url.as_deref() == Some(daemon_relay.as_str())
                                || !has_pending_relay_override)
                        {
                            adopted_modern_relay = Some(daemon_relay);
                        }
                    }
                    let reconciled_endpoints = reconcile_welcome_direct_endpoints(
                        &state.profile.direct_endpoints,
                        &host.direct_endpoints,
                        state.is_local,
                        state.profile.state == HostConnectionState::OnlineDirect
                            || state.via_ssh_tunnel,
                    );
                    if reconciled_endpoints != state.profile.direct_endpoints {
                        state.profile.direct_endpoints = reconciled_endpoints;
                        adopted_daemon_relay = true;
                    }
                    host_to_persist = Some(state.to_stored_host());
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::Pong { ts_ms } => {
                    let now = unix_ms_now();
                    if now >= ts_ms && (now - ts_ms) < 60_000 {
                        let ping_ms = (now - ts_ms) as u32;
                        let should_notify = state
                            .last_ping_ms
                            .is_none_or(|prev| prev.abs_diff(ping_ms) >= 15);
                        state.last_ping_ms = Some(ping_ms);
                        if should_notify {
                            notify_fleet = true;
                        }
                    }
                }
                WireMessage::DiscoveredProjectsSnapshot { projects, .. } => {
                    state.discovered_projects = projects;
                    notify_host = true;
                }
                WireMessage::DirectoryEntriesResponse {
                    current_path,
                    parent_path,
                    entries,
                    ..
                } => {
                    state.directory_listing = Some(DirectoryListingView {
                        current_path,
                        parent_path,
                        entries,
                    });
                    notify_host = true;
                }
                WireMessage::ModelsSnapshot { models, .. } => {
                    for (prov, list) in models {
                        if !list.is_empty() {
                            state.models_by_provider.insert(prov, list);
                        }
                    }
                    notify_host = true;
                }
                WireMessage::WorkspacesSnapshot { workspaces, .. } => {
                    replica_ops.push(ReplicaWriteOp::UpsertWorkspaces {
                        host_id: host_id.to_string(),
                        workspaces: workspaces.clone(),
                    });
                    state.workspaces = workspaces;
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceCreated { workspace, .. }
                | WireMessage::WorkspaceUpdated { workspace } => {
                    replica_ops.push(ReplicaWriteOp::UpsertSingleWorkspace {
                        host_id: host_id.to_string(),
                        workspace: *workspace.clone(),
                    });
                    state
                        .workspaces
                        .retain(|w| w.workspace_id != workspace.workspace_id);
                    state.workspaces.insert(0, *workspace);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceFilesChanged {
                    cwd,
                    skills_or_rules_changed,
                    ..
                } => {
                    push_notify_git_cwd(cwd);
                    if skills_or_rules_changed {
                        notify_host = true;
                    }
                }
                WireMessage::WorkspaceSetupProgress { .. } => {
                    notify_host = true;
                }
                WireMessage::WorkspaceScriptsSnapshot {
                    request_id,
                    workspace_id,
                    scripts,
                } => {
                    let (did_mutate, _) = state.commit_workspace_scripts_reply(
                        Some(request_id),
                        workspace_id,
                        scripts,
                        true,
                    );
                    notify_host |= did_mutate;
                }
                WireMessage::WorkspaceScriptUpdated { script } => {
                    state.next_workspace_scripts_ver =
                        state.next_workspace_scripts_ver.saturating_add(1);
                    state.workspace_script_live_versions.insert(
                        (script.workspace_id.clone(), script.name.clone()),
                        state.next_workspace_scripts_ver,
                    );
                    let list = state
                        .workspace_scripts
                        .entry(script.workspace_id.clone())
                        .or_default();
                    if let Some(slot) = list.iter_mut().find(|s| s.name == script.name) {
                        *slot = script;
                    } else {
                        list.push(script);
                    }
                    notify_host = true;
                }
                WireMessage::AgentsSnapshot { agents, .. } => {
                    // Keep any 0ms optimistic `opt_*` sessions while refreshing server-confirmed ones
                    let prev_agents: HashMap<
                        String,
                        (u64, u64, Option<chrono::DateTime<chrono::Utc>>),
                    > = state
                        .agents
                        .iter()
                        .map(|(k, v)| {
                            (
                                k.clone(),
                                (v.timeline_epoch, v.latest_seq, v.last_human_prompt_at),
                            )
                        })
                        .collect();
                    let is_initial_hydration = !state.initial_agents_hydrated;
                    let sync_pin_authoritative = state.host_sync_supported;
                    state.initial_agents_hydrated = true;
                    state.agents.retain(|k, _| k.starts_with("opt_"));
                    let mut persisted_agents: Vec<AgentSummary> = Vec::with_capacity(agents.len());
                    for mut a in agents {
                        reconcile_pending_queue_ops(state, &mut a);
                        let ag_id = a.agent_id.clone();
                        if let Some(guard) = state.pending_config_guards.get(&ag_id) {
                            if guard.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL
                                || guard.matches_agent(&a)
                            {
                                state.pending_config_guards.remove(&ag_id);
                            } else {
                                guard.apply_overlay(&mut a);
                            }
                        }
                        let prev = prev_agents.get(&ag_id).copied();
                        if let Some((_, _, prev_human_ts)) = prev {
                            a.last_human_prompt_at =
                                merge_monotonic_opt_utc(prev_human_ts, a.last_human_prompt_at);
                        }
                        let local_max_seq = state
                            .timelines
                            .get(&ag_id)
                            .and_then(|evs| evs.iter().map(|e| e.seq).max())
                            .unwrap_or(0);
                        let epoch_advanced = prev.is_some_and(|(ep, _, _)| a.timeline_epoch > ep);
                        let seq_regressed = (is_initial_hydration || prev.is_none())
                            && local_max_seq > 0
                            && a.latest_seq < local_max_seq;
                        if epoch_advanced || seq_regressed {
                            state.stash_epoch_outline_fallback(&ag_id, a.latest_seq);
                            let had_mem = state.timelines.remove(&ag_id).is_some();
                            state.caught_up_agents.remove(&ag_id);
                            state.timeline_has_older.remove(&ag_id);
                            state.timeline_loading_older.remove(&ag_id);
                            state.pending_tail_catchups.remove(&ag_id);
                            state.mark_stage_dirty(&ag_id, 0, true);
                            state.rewound_agents.insert(ag_id.clone());
                            stale_replica_agents.push((ag_id.clone(), had_mem));
                            push_notify_timeline(ag_id.clone());
                        } else {
                            if let Some((prev_ep, _, _)) = prev
                                && a.timeline_epoch < prev_ep
                            {
                                a.timeline_epoch = prev_ep;
                            }
                            if local_max_seq > a.latest_seq {
                                a.latest_seq = local_max_seq;
                            } else if a.latest_seq > local_max_seq
                                && state.session.is_some()
                                && state.is_timeline_subscribed(&ag_id)
                                && !state.pending_tail_catchups.contains(&ag_id)
                                && state.pending_gap_resubscribe.insert(ag_id.clone())
                            {
                                gap_watchdog_agents.push(ag_id.clone());
                            }
                            if state.stage_cache.contains_key(&ag_id) {
                                state.mark_stage_meta_dirty(&ag_id);
                                push_notify_timeline(ag_id.clone());
                            }
                        }
                        if is_initial_hydration && a.latest_seq > 0 {
                            let seed_seq = if a.read_seq == 0 && a.attention == AttentionState::None
                            {
                                a.latest_seq
                            } else {
                                a.read_seq
                            };
                            initial_seen_seeds.push((ag_id.clone(), seed_seq));
                        }
                        let pin_sync = if sync_pin_authoritative || a.is_pinned {
                            Some((a.is_pinned, a.pinned_order))
                        } else {
                            None
                        };
                        if a.read_seq > 0 || pin_sync.is_some() {
                            server_pref_syncs.push((ag_id.clone(), a.read_seq, pin_sync));
                        }
                        persisted_agents.push(a.clone());
                        state.agents.insert(ag_id, a);
                    }
                    replica_ops.push(ReplicaWriteOp::UpsertAgents {
                        host_id: host_id.to_string(),
                        agents: persisted_agents,
                    });
                    let before_ps = state.provider_subagents.len();
                    state.provider_subagents.retain(|parent_id, _| {
                        state.agents.get(parent_id).is_some_and(|ag| {
                            ag.archived_at.is_none() && !matches!(ag.status, AgentStatus::Closed)
                        })
                    });
                    if state.provider_subagents.len() != before_ps {
                        state
                            .subscribed_provider_subagents
                            .retain(|(pid, _)| state.provider_subagents.contains_key(pid));
                        state.enforce_provider_subagent_timeline_bounds(None);
                    }
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::AgentCreated {
                    request_id,
                    mut agent,
                } => {
                    let ag_id = agent.agent_id.clone();
                    let was_cancelled_opt = state.cancelled_optimistic_req_ids.remove(&request_id);
                    if was_cancelled_opt {
                        agent.status = AgentStatus::Idle;
                        state.cancelled_optimistic_agents.insert(ag_id.clone());
                        cancel_created_agent = Some(ag_id.clone());
                    }
                    if let Some(opt_id) = state.optimistic_by_req_id.remove(&request_id) {
                        state.agents.remove(&opt_id);
                        state.full_outline_prompts.remove(&opt_id);
                        state.pending_epoch_outline_fallback.remove(&opt_id);
                        if let Some(opt_tl) = state.timelines.remove(&opt_id)
                            && !state.timelines.contains_key(&ag_id)
                        {
                            state.timelines.insert(ag_id.clone(), opt_tl);
                        }
                        if let Some(opt_cache) = state.stage_cache.remove(&opt_id)
                            && !state.stage_cache.contains_key(&ag_id)
                        {
                            state.stage_cache.insert(ag_id.clone(), opt_cache);
                        }
                        if let Some(opt_dirty) = state.stage_dirty.remove(&opt_id) {
                            state.stage_dirty.entry(ag_id.clone()).or_insert(opt_dirty);
                        }
                        state.mark_stage_meta_dirty(&ag_id);
                        state
                            .replaced_optimistic_agents
                            .insert(opt_id.clone(), ag_id.clone());
                        migrated_opt_pref = Some((opt_id, ag_id.clone()));
                    } else {
                        state.mark_stage_dirty(&ag_id, 0, true);
                    }
                    if let Some(ref parent_id) = agent.parent_agent_id {
                        push_ancestor_seed(agent.parent_host_id.as_deref(), parent_id);
                    }
                    if agent.read_seq > 0 || agent.is_pinned {
                        server_pref_syncs.push((
                            ag_id.clone(),
                            agent.read_seq,
                            agent.is_pinned.then_some((true, agent.pinned_order)),
                        ));
                    }
                    state.last_created_agent_id = Some(ag_id.clone());
                    if !matches!(agent.status, AgentStatus::AwaitingPermission { .. }) {
                        state.pending_permissions.retain(|p| p.agent_id != ag_id);
                    }
                    replica_ops.push(ReplicaWriteOp::UpsertSingleAgent {
                        host_id: host_id.to_string(),
                        agent: *agent.clone(),
                    });
                    state.agents.insert(ag_id.clone(), *agent);
                    auto_subscribe_agent = Some(ag_id.clone());
                    notify_fleet = true;
                    notify_host = true;
                    push_notify_timeline(ag_id);
                }
                WireMessage::AgentForked {
                    request_id,
                    agent,
                    workspace,
                } => {
                    let ag_id = agent.agent_id.clone();
                    if let Some(ref ws) = workspace {
                        state
                            .workspaces
                            .retain(|w| w.workspace_id != ws.workspace_id);
                        state.workspaces.insert(0, *ws.clone());
                    }
                    let agent_card = {
                        let prefs_guard = self.thread_prefs.read().ok();
                        let existing_pref = prefs_guard
                            .as_ref()
                            .and_then(|p| p.get(&(host_id.to_string(), ag_id.clone())));
                        let has_armed_cond =
                            collect_agents_with_armed_timers(state).contains(&ag_id);
                        let has_active_goal =
                            collect_agents_with_active_goals(state).contains(&ag_id);
                        agent_to_card_view_with_async_state(
                            &agent,
                            existing_pref,
                            false,
                            has_armed_cond,
                            has_active_goal,
                        )
                    };
                    if agent.read_seq > 0 || agent.is_pinned {
                        server_pref_syncs.push((
                            ag_id.clone(),
                            agent.read_seq,
                            agent.is_pinned.then_some((true, agent.pinned_order)),
                        ));
                    }
                    state.mark_stage_dirty(&ag_id, 0, true);
                    state.last_created_agent_id = Some(ag_id.clone());
                    let mut agent = agent;
                    if let Some(prev_human_ts) = state
                        .agents
                        .get(&ag_id)
                        .and_then(|a| a.last_human_prompt_at)
                    {
                        agent.last_human_prompt_at = merge_monotonic_opt_utc(
                            Some(prev_human_ts),
                            agent.last_human_prompt_at,
                        );
                    }
                    state.agents.insert(ag_id.clone(), *agent.clone());
                    if let Some(ref ws) = workspace {
                        replica_ops.push(ReplicaWriteOp::UpsertSingleWorkspace {
                            host_id: host_id.to_string(),
                            workspace: *ws.clone(),
                        });
                    }
                    replica_ops.push(ReplicaWriteOp::UpsertSingleAgent {
                        host_id: host_id.to_string(),
                        agent: *agent,
                    });
                    auto_subscribe_agent = Some(ag_id.clone());
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || ForkAgentResultView {
                            agent: agent_card,
                            workspace: workspace.map(|w| *w),
                        });
                    notify_fleet = true;
                    notify_host = true;
                    push_notify_timeline(ag_id);
                }
                WireMessage::WorktreeHandoffPreviewResult {
                    request_id,
                    preview,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || preview);
                }
                WireMessage::WorktreeHandoffExecuted {
                    request_id,
                    outcome,
                } => {
                    if let Some(ref ws) = outcome.target_workspace {
                        replica_ops.push(ReplicaWriteOp::UpsertSingleWorkspace {
                            host_id: host_id.to_string(),
                            workspace: ws.clone(),
                        });
                        if let Some(slot) = state
                            .workspaces
                            .iter_mut()
                            .find(|w| w.workspace_id == ws.workspace_id)
                        {
                            *slot = ws.clone();
                        } else {
                            state.workspaces.push(ws.clone());
                        }
                        notify_host = true;
                        notify_fleet = true;
                    }
                    state.pending_rpcs.resolve_with(request_id, || outcome);
                }
                WireMessage::AgentUpdated { mut agent } => {
                    reconcile_pending_queue_ops(state, &mut agent);
                    let ag_id = agent.agent_id.clone();
                    if let Some(guard) = state.pending_config_guards.get(&ag_id) {
                        if guard.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL
                            || guard.matches_agent(&agent)
                        {
                            state.pending_config_guards.remove(&ag_id);
                        } else {
                            guard.apply_overlay(&mut agent);
                        }
                    }
                    if state.cancelled_optimistic_agents.contains(&ag_id) {
                        if !agent.status.is_foreground_busy() {
                            state.cancelled_optimistic_agents.remove(&ag_id);
                        } else {
                            agent.status = AgentStatus::Idle;
                        }
                    }
                    let prev_summary = state.agents.get(&ag_id);
                    let prev_epoch = prev_summary.map(|a| a.timeline_epoch);
                    let prev_pinned = prev_summary.map(|a| a.is_pinned);
                    let prev_parent_id = prev_summary.and_then(|a| a.parent_agent_id.clone());
                    let prev_parent_host_id = prev_summary.and_then(|a| a.parent_host_id.clone());
                    let prev_human_prompt_at = prev_summary.and_then(|a| a.last_human_prompt_at);
                    agent.last_human_prompt_at =
                        merge_monotonic_opt_utc(prev_human_prompt_at, agent.last_human_prompt_at);
                    let human_prompt_ts_changed = prev_summary
                        .is_none_or(|prev| prev.last_human_prompt_at != agent.last_human_prompt_at);
                    let stage_fields_unchanged =
                        prev_summary.is_some_and(|prev| agent_stage_meta_unchanged(prev, &agent));
                    let unread_badge_changed = prev_summary.is_none_or(|prev| {
                        let prev_running = agent_status_is_foreground_running(&prev.status);
                        let next_running = agent_status_is_foreground_running(&agent.status);
                        let prev_pending =
                            prev.has_pending_async_work || prev.status.is_background_waiting();
                        let next_pending =
                            agent.has_pending_async_work || agent.status.is_background_waiting();
                        let prev_preserve = matches!(
                            prev.attention,
                            AttentionState::ManualUnread
                                | AttentionState::Error
                                | AttentionState::Permission
                        );
                        let next_preserve = matches!(
                            agent.attention,
                            AttentionState::ManualUnread
                                | AttentionState::Error
                                | AttentionState::Permission
                        );
                        let prev_unread = !prev_running
                            && (prev_preserve
                                || (!prev_pending
                                    && (prev.attention != AttentionState::None
                                        || (prev.latest_seq > 0
                                            && prev.latest_seq > prev.read_seq))));
                        let next_unread = !next_running
                            && (next_preserve
                                || (!next_pending
                                    && (agent.attention != AttentionState::None
                                        || (agent.latest_seq > 0
                                            && agent.latest_seq > agent.read_seq))));
                        prev_unread != next_unread
                            || prev.attention != agent.attention
                            || prev_pending != next_pending
                    });
                    let local_max_seq = state
                        .timelines
                        .get(&ag_id)
                        .and_then(|evs| evs.iter().map(|e| e.seq).max())
                        .unwrap_or(0);
                    let epoch_advanced = prev_epoch.is_some_and(|ep| agent.timeline_epoch > ep);
                    let seq_regressed = prev_epoch.is_none()
                        && local_max_seq > 0
                        && agent.latest_seq < local_max_seq;
                    if epoch_advanced || seq_regressed {
                        state.stash_epoch_outline_fallback(&ag_id, agent.latest_seq);
                        let had_mem = state.timelines.remove(&ag_id).is_some();
                        state.caught_up_agents.remove(&ag_id);
                        state.timeline_has_older.remove(&ag_id);
                        state.timeline_loading_older.remove(&ag_id);
                        state.pending_tail_catchups.remove(&ag_id);
                        state.mark_stage_dirty(&ag_id, 0, true);
                        state.rewound_agents.insert(ag_id.clone());
                        stale_replica_agents.push((ag_id.clone(), had_mem));
                    } else {
                        if let Some(prev_ep) = prev_epoch
                            && agent.timeline_epoch < prev_ep
                        {
                            agent.timeline_epoch = prev_ep;
                        }
                        if local_max_seq > agent.latest_seq {
                            agent.latest_seq = local_max_seq;
                        } else if agent.latest_seq > local_max_seq
                            && state.session.is_some()
                            && state.is_timeline_subscribed(&ag_id)
                            && !state.pending_tail_catchups.contains(&ag_id)
                            && state.pending_gap_resubscribe.insert(ag_id.clone())
                        {
                            gap_watchdog_agents.push(ag_id.clone());
                        }
                        let router_role_changed = prev_summary
                            .map_or(agent.is_personal_router(), |prev| {
                                prev.is_personal_router() != agent.is_personal_router()
                            });
                        if router_role_changed {
                            state.mark_stage_dirty(&ag_id, 0, true);
                        } else if !stage_fields_unchanged {
                            state.mark_stage_meta_dirty(&ag_id);
                        }
                    }
                    if !stage_fields_unchanged {
                        if let Some(ref parent_id) = agent.parent_agent_id {
                            push_ancestor_seed(agent.parent_host_id.as_deref(), parent_id);
                        }
                        if let Some(prev_pid) = prev_parent_id
                            && (agent.parent_agent_id.as_deref() != Some(prev_pid.as_str())
                                || agent.parent_host_id != prev_parent_host_id)
                        {
                            push_ancestor_seed(prev_parent_host_id.as_deref(), &prev_pid);
                        }
                    }
                    let pin_sync = if state.host_sync_supported
                        || agent.is_pinned
                        || prev_pinned.is_some_and(|p| p != agent.is_pinned)
                    {
                        Some((agent.is_pinned, agent.pinned_order))
                    } else {
                        None
                    };
                    if agent.read_seq > 0 || pin_sync.is_some() {
                        server_pref_syncs.push((ag_id.clone(), agent.read_seq, pin_sync));
                    }
                    let perms_pruned =
                        if !matches!(agent.status, AgentStatus::AwaitingPermission { .. }) {
                            let before = state.pending_permissions.len();
                            state.pending_permissions.retain(|p| p.agent_id != ag_id);
                            state.pending_permissions.len() != before
                        } else {
                            false
                        };
                    replica_ops.push(ReplicaWriteOp::UpsertSingleAgent {
                        host_id: host_id.to_string(),
                        agent: *agent.clone(),
                    });
                    state.agents.insert(ag_id.clone(), *agent);
                    if !stage_fields_unchanged
                        || unread_badge_changed
                        || perms_pruned
                        || human_prompt_ts_changed
                    {
                        notify_fleet = true;
                        notify_host = true;
                    }
                    if epoch_advanced || seq_regressed || !stage_fields_unchanged {
                        push_notify_timeline(ag_id);
                    }
                }
                WireMessage::AgentDeleted { agent_id } => {
                    replica_ops.push(ReplicaWriteOp::DeleteAgent {
                        host_id: host_id.to_string(),
                        agent_id: agent_id.clone(),
                    });
                    let parent_ref = state.agents.get(&agent_id).and_then(|a| {
                        a.parent_agent_id
                            .clone()
                            .map(|pid| (a.parent_host_id.clone(), pid))
                    });
                    state.agents.remove(&agent_id);
                    state.pending_permissions.retain(|p| p.agent_id != agent_id);
                    state.cancelled_optimistic_agents.remove(&agent_id);
                    state.timelines.remove(&agent_id);
                    state.full_outline_prompts.remove(&agent_id);
                    state.pending_epoch_outline_fallback.remove(&agent_id);
                    state.timeline_has_older.remove(&agent_id);
                    state.timeline_loading_older.remove(&agent_id);
                    state.pending_tail_catchups.remove(&agent_id);
                    state.subscribed_timelines.remove(&agent_id);
                    if state.active_timeline_agent_id.as_deref() == Some(agent_id.as_str()) {
                        state.active_timeline_agent_id = None;
                    }
                    state.pending_gap_resubscribe.remove(&agent_id);
                    state.conditional_timers.retain(|t| t.agent_id != agent_id);
                    state.pending_permissions.retain(|p| p.agent_id != agent_id);
                    state.provider_subagents.remove(&agent_id);
                    state
                        .provider_subagent_timelines
                        .retain(|(pid, _), _| pid != &agent_id);
                    state
                        .provider_subagent_access_order
                        .retain(|(pid, _)| pid != &agent_id);
                    if state
                        .active_provider_subagent
                        .as_ref()
                        .is_some_and(|(pid, _)| pid == &agent_id)
                    {
                        state.active_provider_subagent = None;
                    }
                    state
                        .subscribed_provider_subagents
                        .retain(|(pid, _)| pid != &agent_id);
                    state.stage_cache.remove(&agent_id);
                    state.stage_access_order.retain(|id| id != &agent_id);
                    state.stage_dirty.remove(&agent_id);
                    state.caught_up_agents.remove(&agent_id);
                    state.rewound_agents.remove(&agent_id);
                    if let Some((parent_host, pid)) = parent_ref {
                        push_ancestor_seed(parent_host.as_deref(), &pid);
                    }
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::PendingPermissionsSnapshot { permissions, .. } => {
                    state.pending_permissions = permissions;
                    notify_host = true;
                }
                WireMessage::ProfilesSnapshot { profiles, .. } => {
                    state.profiles = profiles;
                    notify_host = true;
                }
                WireMessage::ProfileUpserted { profile, .. } => {
                    if let Some(slot) = state
                        .profiles
                        .iter_mut()
                        .find(|p| p.profile_id == profile.profile_id)
                    {
                        *slot = *profile;
                    } else {
                        state.profiles.push(*profile);
                    }
                    notify_host = true;
                }
                WireMessage::AcpAgentsSnapshot {
                    request_id,
                    agents,
                    warning,
                } => {
                    let has_installed = agents.iter().any(|a| a.installed && a.spec.enabled);
                    if has_installed && !state.available_providers.contains(&ProviderKind::Acp) {
                        state.available_providers.push(ProviderKind::Acp);
                        notify_fleet = true;
                    } else if !has_installed
                        && state.available_providers.contains(&ProviderKind::Acp)
                    {
                        state
                            .available_providers
                            .retain(|p| *p != ProviderKind::Acp);
                        notify_fleet = true;
                    }
                    state.acp_agents = agents.clone();
                    state.pending_rpcs.resolve_with(request_id, || {
                        crate::contract::AcpRegistryRefreshView { agents, warning }
                    });
                    notify_host = true;
                }
                WireMessage::AcpAgentProbeResult { request_id, result } => {
                    state.pending_rpcs.resolve_with(request_id, || result);
                }
                WireMessage::ExternalMcpServersSnapshot {
                    request_id,
                    servers,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || servers);
                }
                WireMessage::ExternalMcpProbeResponse {
                    request_id,
                    server_id: _,
                    result,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || result);
                }
                WireMessage::ArtifactsSnapshot {
                    request_id,
                    artifacts,
                } => {
                    let pending = state.pending_artifact_lists.remove(&request_id);
                    let was_unsolicited_unfiltered = state
                        .unsolicited_unfiltered_artifact_reqs
                        .remove(&request_id);
                    let is_unfiltered = pending.as_ref().is_some_and(|(unfiltered, _)| *unfiltered)
                        || was_unsolicited_unfiltered;
                    if is_unfiltered {
                        state.artifacts = artifacts.clone();
                    } else {
                        for item in &artifacts {
                            upsert_cached_artifact(&mut state.artifacts, item.clone());
                        }
                    }
                    state.artifacts.sort_by(|a, b| {
                        b.updated_at
                            .cmp(&a.updated_at)
                            .then_with(|| a.artifact_id.cmp(&b.artifact_id))
                    });
                    if let Some((_, tx)) = pending {
                        let _ = tx.send(Ok(artifacts));
                    }
                    notify_host = true;
                }
                WireMessage::ArtifactContent {
                    request_id,
                    artifact,
                } => {
                    let latest_rev = artifact
                        .revisions
                        .first()
                        .map(|r| r.version)
                        .unwrap_or(artifact.summary.version);
                    let cached_ver = state
                        .artifacts
                        .iter()
                        .find(|a| a.artifact_id == artifact.summary.artifact_id)
                        .map(|a| a.version)
                        .unwrap_or(0);
                    if artifact.summary.version >= latest_rev
                        && artifact.summary.version >= cached_ver
                    {
                        upsert_cached_artifact(&mut state.artifacts, artifact.summary.clone());
                    }
                    state.pending_rpcs.resolve_with(request_id, || artifact);
                    notify_host = true;
                }
                WireMessage::ArtifactUpdated {
                    request_id,
                    artifact,
                } => {
                    upsert_cached_artifact(&mut state.artifacts, *artifact.clone());
                    if let Some(rid) = request_id {
                        state.pending_rpcs.resolve_with(rid, || artifact);
                    }
                    notify_host = true;
                }
                WireMessage::ArtifactDeleted {
                    request_id,
                    artifact_id,
                } => {
                    state.artifacts.retain(|a| a.artifact_id != artifact_id);
                    if let Some(rid) = request_id {
                        state.pending_rpcs.resolve_with(rid, || artifact_id);
                    }
                    notify_host = true;
                }
                WireMessage::McpResourceResponse {
                    request_id,
                    content,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || content);
                }
                WireMessage::ArtifactMcpToolResponse {
                    request_id,
                    outcome,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || outcome);
                }
                WireMessage::SchedulesSnapshot { schedules, .. } => {
                    state.schedules = schedules;
                    notify_host = true;
                }
                WireMessage::ScheduleCreated { schedule, .. }
                | WireMessage::ScheduleUpdated { schedule } => {
                    if let Some(slot) = state
                        .schedules
                        .iter_mut()
                        .find(|s| s.schedule_id == schedule.schedule_id)
                    {
                        *slot = *schedule;
                    } else {
                        state.schedules.insert(0, *schedule);
                    }
                    notify_host = true;
                }
                WireMessage::ScheduleDeleted { schedule_id } => {
                    state.schedules.retain(|s| s.schedule_id != schedule_id);
                    state.schedule_runs.remove(&schedule_id);
                    notify_host = true;
                }
                WireMessage::ScheduleRunsSnapshot {
                    schedule_id, runs, ..
                } => {
                    state.schedule_runs.insert(schedule_id, runs);
                    notify_host = true;
                }
                WireMessage::ConnectedHostsSnapshot { hosts, .. } => {
                    state.connected_hosts = hosts;
                    refresh_mesh_labels = true;
                    notify_host = true;
                }
                WireMessage::ConnectedHostAdded { host, .. }
                | WireMessage::ConnectedHostUpdated { host } => {
                    if let Some(slot) = state
                        .connected_hosts
                        .iter_mut()
                        .find(|h| h.registration_id == host.registration_id)
                    {
                        *slot = *host;
                    } else {
                        state.connected_hosts.push(*host);
                    }
                    refresh_mesh_labels = true;
                    notify_host = true;
                }
                WireMessage::ConnectedHostRemoved { registration_id } => {
                    state
                        .connected_hosts
                        .retain(|h| h.registration_id != registration_id);
                    refresh_mesh_labels = true;
                    notify_host = true;
                }
                WireMessage::OrchestrationConfigSnapshot { config, .. } => {
                    state.orchestration_config = config;
                    notify_host = true;
                }
                WireMessage::KeepAwakeStatusSnapshot { status, .. }
                | WireMessage::KeepAwakeStatusUpdated { status } => {
                    state.orchestration_config.keep_awake_while_running = status.enabled;
                    state.keep_awake_status = Some(status);
                    notify_host = true;
                }
                WireMessage::OrchestrationSkillsSnapshot { skills, .. } => {
                    state.orchestration_skills = skills;
                    notify_host = true;
                }
                WireMessage::ManagedSkillsSnapshot { request_id, skills } => {
                    if let Some((req_cwd, tx)) =
                        state.pending_managed_skills_lists.remove(&request_id)
                    {
                        if req_cwd == state.active_managed_skills_cwd {
                            state.managed_skills = skills.clone();
                            notify_host = true;
                        }
                        let _ = tx.send(Ok(skills));
                    } else if state.background_managed_skills_reqs.remove(&request_id) {
                        // Never let an unsolicited `cwd: None` boot/refresh snapshot clobber an active project-scoped skills list.
                        if state.active_managed_skills_cwd.is_none() {
                            state.managed_skills = skills;
                            notify_host = true;
                        }
                    } else if state.active_managed_skills_cwd.is_none() {
                        state.managed_skills = skills;
                        notify_host = true;
                    }
                }
                WireMessage::ManagedSkillContentResponse {
                    request_id,
                    skill_id,
                    content,
                    etag,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || ManagedSkillContentView {
                            skill_id,
                            content,
                            etag,
                        });
                }
                WireMessage::ProviderSubagentsSnapshot {
                    parent_agent_id,
                    subagents,
                    ..
                } => {
                    let prev_had_running = state
                        .provider_subagents
                        .get(&parent_agent_id)
                        .is_some_and(|subs| {
                            subs.iter().any(|s| {
                                s.status == orbit_protocol::ProviderSubagentStatus::Running
                            })
                        });
                    let next_had_running = subagents
                        .iter()
                        .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running);
                    push_ancestor_seed(Some(host_id), &parent_agent_id);
                    state.provider_subagents.insert(parent_agent_id, subagents);
                    state.enforce_provider_subagent_timeline_bounds(None);
                    if prev_had_running != next_had_running {
                        notify_fleet = true;
                    }
                    notify_host = true;
                }
                WireMessage::ProviderSubagentUpdated { subagent } => {
                    let parent_id = subagent.parent_agent_id.clone();
                    let finished =
                        subagent.status != orbit_protocol::ProviderSubagentStatus::Running;
                    let prev_had_running =
                        state
                            .provider_subagents
                            .get(&parent_id)
                            .is_some_and(|subs| {
                                subs.iter().any(|s| {
                                    s.status == orbit_protocol::ProviderSubagentStatus::Running
                                })
                            });
                    let list = state
                        .provider_subagents
                        .entry(parent_id.clone())
                        .or_default();
                    if let Some(slot) = list
                        .iter_mut()
                        .find(|s| s.subagent_id == subagent.subagent_id)
                    {
                        *slot = *subagent;
                    } else {
                        list.push(*subagent);
                    }
                    let next_had_running = list
                        .iter()
                        .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running);
                    if finished {
                        state.enforce_provider_subagent_timeline_bounds(None);
                    }
                    push_ancestor_seed(Some(host_id), &parent_id);
                    if prev_had_running != next_had_running {
                        notify_fleet = true;
                    }
                    notify_host = true;
                }
                WireMessage::ProviderSubagentTimelineCatchup {
                    parent_agent_id,
                    subagent_id,
                    events,
                    has_more,
                    ..
                } => {
                    let key = (parent_agent_id, subagent_id);
                    let list = state
                        .provider_subagent_timelines
                        .entry(key.clone())
                        .or_default();
                    let prev_max_seq = list.iter().map(|e| e.seq).max().unwrap_or(0);
                    let batch_max_seq = events.iter().map(|e| e.seq).max();
                    let mut seq_to_idx: HashMap<u64, usize> = list
                        .iter()
                        .enumerate()
                        .map(|(idx, e)| (e.seq, idx))
                        .collect();
                    let mut logical_to_idx: HashMap<(&'static str, String), usize> = list
                        .iter()
                        .enumerate()
                        .filter_map(|(idx, e)| {
                            provider_subagent_logical_key(&e.payload).map(|k| (k, idx))
                        })
                        .collect();
                    let mut advanced = false;
                    let mut inserted_any = false;
                    for ev in events {
                        if ev.seq > prev_max_seq {
                            advanced = true;
                        }
                        let lkey = provider_subagent_logical_key(&ev.payload);
                        if let Some(&idx) = seq_to_idx.get(&ev.seq) {
                            list[idx] = ev;
                            if let Some(k) = lkey {
                                logical_to_idx.insert(k, idx);
                            }
                        } else if let Some(ref k) = lkey
                            && let Some(&idx) = logical_to_idx.get(k)
                        {
                            if ev.seq >= list[idx].seq {
                                seq_to_idx.remove(&list[idx].seq);
                                seq_to_idx.insert(ev.seq, idx);
                                if ev.seq > list[idx].seq {
                                    inserted_any = true;
                                }
                                list[idx] = ev;
                            }
                        } else {
                            let idx = list.len();
                            seq_to_idx.insert(ev.seq, idx);
                            if let Some(k) = lkey {
                                logical_to_idx.insert(k, idx);
                            }
                            list.push(ev);
                            inserted_any = true;
                        }
                    }
                    list.sort_by_key(|e| e.seq);
                    if has_more
                        && let Some(next_since) = batch_max_seq
                        && next_since > 0
                        && (advanced || inserted_any)
                    {
                        continue_subagent_catchup =
                            Some((key.0.clone(), key.1.clone(), next_since));
                    }
                    state.touch_provider_subagent_lru(&key);
                    state.enforce_provider_subagent_timeline_bounds(Some(&key));
                    if state.active_provider_subagent.as_ref() == Some(&key)
                        || state.subscribed_provider_subagents.contains(&key)
                    {
                        notify_host = true;
                    }
                }
                WireMessage::ProviderSubagentTimelineLive { event } => {
                    let key = (event.parent_agent_id.clone(), event.subagent_id.clone());
                    let list = state
                        .provider_subagent_timelines
                        .entry(key.clone())
                        .or_default();
                    let lkey = provider_subagent_logical_key(&event.payload);
                    if let Some(slot) = list.iter_mut().find(|e| e.seq == event.seq) {
                        *slot = *event;
                    } else if let Some(ref k) = lkey
                        && let Some(slot) = list
                            .iter_mut()
                            .find(|e| provider_subagent_logical_key(&e.payload).as_ref() == Some(k))
                    {
                        if event.seq >= slot.seq {
                            *slot = *event;
                            list.sort_by_key(|e| e.seq);
                        }
                    } else {
                        list.push(*event);
                    }
                    state.touch_provider_subagent_lru(&key);
                    state.enforce_provider_subagent_timeline_bounds(Some(&key));
                    if state.active_provider_subagent.as_ref() == Some(&key)
                        || state.subscribed_provider_subagents.contains(&key)
                    {
                        notify_host = true;
                    }
                }
                WireMessage::RewindPreviewResult {
                    request_id,
                    agent_id,
                    to_seq,
                    checkpoint_kind,
                    files,
                    external_conflicts,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || {
                        let mapped_files: Vec<crate::contract::RewindPreviewFileView> = files
                            .into_iter()
                            .map(|f| {
                                let diff_file = if f.reverse_unified_diff.trim().is_empty() {
                                    None
                                } else {
                                    parse_unified_diff(&f.reverse_unified_diff)
                                        .into_iter()
                                        .next()
                                };
                                crate::contract::RewindPreviewFileView {
                                    path: f.path,
                                    action: f.action,
                                    additions: f.additions,
                                    deletions: f.deletions,
                                    reverse_unified_diff: f.reverse_unified_diff,
                                    has_external_conflict: f.has_external_conflict,
                                    diff_file,
                                }
                            })
                            .collect();
                        crate::contract::RewindPreviewView {
                            agent_id,
                            to_seq,
                            checkpoint_kind,
                            files: mapped_files,
                            external_conflicts,
                        }
                    });
                }
                WireMessage::AgentRewound {
                    request_id,
                    agent,
                    events,
                    restored_files,
                    restored_prompt,
                    notice,
                    to_before_seq,
                } => {
                    let ag_id = agent.agent_id.clone();
                    rewound_seen_reset = Some((ag_id.clone(), agent.latest_seq));
                    let agent_card = {
                        let prefs_guard = self.thread_prefs.read().ok();
                        let existing_pref = prefs_guard
                            .as_ref()
                            .and_then(|p| p.get(&(host_id.to_string(), ag_id.clone())));
                        let reset_pref = ClientThreadPref {
                            host_id: host_id.to_string(),
                            agent_id: ag_id.clone(),
                            seen_seq: agent.latest_seq,
                            is_pinned: existing_pref.is_some_and(|p| p.is_pinned),
                            pinned_order: existing_pref.map(|p| p.pinned_order).unwrap_or(0),
                            updated_at_ms: existing_pref.map(|p| p.updated_at_ms).unwrap_or(0),
                        };
                        let has_running_subagents = host_agent_has_running_subagents(state, &ag_id);
                        let has_armed_cond =
                            collect_agents_with_armed_timers(state).contains(&ag_id);
                        let has_active_goal =
                            collect_agents_with_active_goals(state).contains(&ag_id);
                        agent_to_card_view_with_async_state(
                            &agent,
                            Some(&reset_pref),
                            has_running_subagents,
                            has_armed_cond,
                            has_active_goal,
                        )
                    };
                    let mut ordered = events;
                    ordered.sort_by_key(|e| e.seq);
                    let last_seq = ordered.last().map(|e| e.seq).unwrap_or(0);
                    let is_complete = last_seq >= agent.latest_seq;
                    state.pending_epoch_outline_fallback.remove(&ag_id);
                    if let Some(prompts) = state.full_outline_prompts.get_mut(&ag_id) {
                        prompts.truncate(prompts.partition_point(|prompt| {
                            prompt.seq < to_before_seq && prompt.seq <= agent.latest_seq
                        }));
                    }
                    for event in &ordered {
                        state.observe_outline_prompt(event);
                    }
                    state
                        .timelines
                        .insert(ag_id.clone(), ordered.clone().into());
                    if is_complete {
                        state.caught_up_agents.insert(ag_id.clone());
                    } else {
                        state.caught_up_agents.remove(&ag_id);
                    }
                    state.timeline_has_older.remove(&ag_id);
                    state.timeline_loading_older.remove(&ag_id);
                    state.pending_tail_catchups.remove(&ag_id);
                    state.mark_stage_dirty(&ag_id, 0, true);
                    state.rewound_agents.insert(ag_id.clone());
                    let mut agent = agent;
                    if let Some(prev_human_ts) = state
                        .agents
                        .get(&ag_id)
                        .and_then(|a| a.last_human_prompt_at)
                    {
                        agent.last_human_prompt_at = merge_monotonic_opt_utc(
                            Some(prev_human_ts),
                            agent.last_human_prompt_at,
                        );
                    }
                    if restored_files > 0 {
                        rewound_files_restored_cwd = Some(agent.cwd.clone());
                    }
                    state.agents.insert(ag_id.clone(), *agent.clone());
                    replica_ops.push(ReplicaWriteOp::ReplaceTimeline {
                        host_id: host_id.to_string(),
                        agent_id: ag_id.clone(),
                        events: ordered,
                        has_older: Some(false),
                        set_contiguous_seq: is_complete.then_some(agent.latest_seq),
                    });
                    replica_ops.push(ReplicaWriteOp::UpsertSingleAgent {
                        host_id: host_id.to_string(),
                        agent: *agent,
                    });
                    if !is_complete {
                        continue_catchup = Some((ag_id.clone(), last_seq));
                    }
                    if let Some(req_id) = request_id {
                        state
                            .pending_rpcs
                            .resolve_with(req_id, || RewindAgentResultView {
                                agent: agent_card,
                                restored_files,
                                restored_prompt,
                                notice,
                            });
                    }
                    notify_fleet = true;
                    notify_host = true;
                    push_notify_timeline(ag_id);
                }
                WireMessage::TimelineCatchup {
                    agent_id,
                    events,
                    has_more,
                    has_older_history,
                    mut outline_prompts,
                    ..
                } => {
                    let epoch_fallback = state.pending_epoch_outline_fallback.remove(&agent_id);
                    let min_incoming_pos_seq =
                        events.iter().filter(|e| e.seq > 0).map(|e| e.seq).min();
                    let max_incoming_seq = events.iter().map(|e| e.seq).max().unwrap_or(0);
                    if !outline_prompts.is_empty() {
                        outline_prompts.sort_by_key(|prompt| prompt.seq);
                        outline_prompts.dedup_by_key(|prompt| prompt.seq);
                        if epoch_fallback.is_none()
                            && !state.rewound_agents.contains(&agent_id)
                            && let Some(existing) = state.full_outline_prompts.get(&agent_id)
                        {
                            let catchup_horizon = outline_prompts
                                .last()
                                .map(|prompt| prompt.seq)
                                .unwrap_or(0)
                                .max(max_incoming_seq);
                            for live_prompt in existing {
                                if live_prompt.seq > catchup_horizon {
                                    outline_prompts.push(live_prompt.clone());
                                }
                            }
                            outline_prompts.sort_by_key(|prompt| prompt.seq);
                            outline_prompts.dedup_by_key(|prompt| prompt.seq);
                        }
                        if state.full_outline_prompts.get(&agent_id) != Some(&outline_prompts) {
                            state
                                .full_outline_prompts
                                .insert(agent_id.clone(), outline_prompts);
                            state.mark_stage_meta_dirty(&agent_id);
                        }
                    } else {
                        let mut outline_changed = false;
                        for event in &events {
                            outline_changed |= state.observe_outline_prompt(event);
                        }
                        if has_older_history && let Some(fallback) = epoch_fallback {
                            let pre_tail: Vec<TimelineOutlinePrompt> = fallback
                                .into_iter()
                                .filter(|prompt| {
                                    min_incoming_pos_seq.is_none_or(|min_s| prompt.seq < min_s)
                                })
                                .collect();
                            outline_changed |= state.merge_outline_prompts(&agent_id, &pre_tail);
                        }
                        if outline_changed {
                            state.mark_stage_meta_dirty(&agent_id);
                        }
                    }
                    let was_tail = state.pending_tail_catchups.remove(&agent_id);
                    if !agent_id.starts_with("opt_") {
                        state.subscribed_timelines.insert(agent_id.clone());
                    }
                    let mut catchup_has_older_persist: Option<bool> = None;
                    if was_tail || has_older_history {
                        state
                            .timeline_has_older
                            .insert(agent_id.clone(), has_older_history);
                        if has_older_history {
                            state.timeline_reached_origin.remove(&agent_id);
                        } else if was_tail {
                            state.timeline_reached_origin.insert(agent_id.clone());
                        }
                        catchup_has_older_persist = Some(has_older_history);
                    }

                    let mut ordered = events;
                    ordered.sort_by_key(|e| e.seq);
                    let min_incoming_seq = ordered.first().map(|e| e.seq);
                    let max_seq = ordered.last().map(|e| e.seq);

                    let (is_backfill, min_dirty, min_aux_dirty, persist_tail_jump, persist_events) = {
                        let list = state.timelines.entry(agent_id.clone()).or_default();
                        let existing_max_seq = list.max_seq;
                        let is_tail_jump = has_older_history
                            && existing_max_seq > 0
                            && min_incoming_pos_seq.is_some_and(|min_s| min_s > existing_max_seq);

                        if is_tail_jump {
                            let mut rebuilt = Vec::with_capacity(ordered.len());
                            for ev in ordered {
                                coalesce_or_push_timeline(&mut rebuilt, ev);
                            }
                            let persist_evs: Vec<TimelineEvent> =
                                rebuilt.iter().filter(|e| e.seq > 0).cloned().collect();
                            *list = rebuilt.into();
                            state.timeline_has_older.insert(agent_id.clone(), true);
                            catchup_has_older_persist = Some(true);
                            (true, None, true, true, persist_evs)
                        } else {
                            let persist_evs: Vec<TimelineEvent> =
                                ordered.iter().filter(|e| e.seq > 0).cloned().collect();
                            let is_backfill = min_incoming_seq.is_some_and(|min_s| {
                                existing_max_seq > 0 && min_s <= existing_max_seq
                            });

                            let (min_dirty, min_aux_dirty) = if is_backfill {
                                let mut combined = std::mem::take(list).into_owned_events();
                                combined.extend(ordered);
                                combined.sort_by_key(|e| (e.seq == 0, e.seq));
                                let mut rebuilt = Vec::with_capacity(combined.len());
                                for ev in combined {
                                    coalesce_or_push_timeline(&mut rebuilt, ev);
                                }
                                *list = rebuilt.into();
                                (None, true)
                            } else {
                                let mut min_d: Option<usize> = None;
                                let mut any_aux = false;
                                for ev in ordered {
                                    let idx = list.coalesce(ev);
                                    any_aux |= payload_affects_auxiliary_state(&list[idx].payload);
                                    let d = dirty_index_for_event(list, idx, &list[idx].payload);
                                    min_d = Some(min_d.map_or(d, |prev| prev.min(d)));
                                }
                                (min_d, any_aux)
                            };
                            (is_backfill, min_dirty, min_aux_dirty, false, persist_evs)
                        }
                    };

                    if is_backfill {
                        state.rewound_agents.insert(agent_id.clone());
                        state.mark_stage_dirty(&agent_id, 0, true);
                    } else if let Some(d) = min_dirty {
                        state.mark_stage_dirty_with_aux(&agent_id, d, false, min_aux_dirty);
                    }

                    let advance_contiguous_to = if has_more && let Some(next_since) = max_seq {
                        state.caught_up_agents.remove(&agent_id);
                        continue_catchup = Some((agent_id.clone(), next_since));
                        None
                    } else {
                        state.caught_up_agents.insert(agent_id.clone());
                        max_seq.filter(|&s| s > 0)
                    };
                    if persist_tail_jump
                        || !persist_events.is_empty()
                        || catchup_has_older_persist.is_some()
                        || advance_contiguous_to.is_some()
                    {
                        replica_ops.push(ReplicaWriteOp::UpsertTimelineCatchup {
                            host_id: host_id.to_string(),
                            agent_id: agent_id.clone(),
                            events: persist_events,
                            is_tail_jump: persist_tail_jump,
                            has_older_history: catchup_has_older_persist,
                            advance_contiguous_to,
                            hosts: Arc::clone(&self.hosts),
                        });
                    }
                    push_notify_timeline(agent_id);
                }
                WireMessage::TimelineHistoryPage {
                    agent_id,
                    events,
                    has_more_older,
                    ..
                } => {
                    state.timeline_loading_older.remove(&agent_id);
                    state
                        .pending_timeline_before_requests
                        .retain(|_, pending_agent| pending_agent != &agent_id);
                    state
                        .timeline_has_older
                        .insert(agent_id.clone(), has_more_older);
                    if has_more_older {
                        state.timeline_reached_origin.remove(&agent_id);
                    } else {
                        state.timeline_reached_origin.insert(agent_id.clone());
                    }
                    let history_persist_events: Vec<TimelineEvent> =
                        events.iter().filter(|e| e.seq > 0).cloned().collect();
                    replica_ops.push(ReplicaWriteOp::UpsertTimelineHistoryPage {
                        host_id: host_id.to_string(),
                        agent_id: agent_id.clone(),
                        events: history_persist_events,
                        has_more_older,
                    });
                    if !events.is_empty() {
                        for event in &events {
                            state.observe_outline_prompt(event);
                        }
                        let list = state.timelines.entry(agent_id.clone()).or_default();
                        let mut combined = std::mem::take(list).into_owned_events();
                        combined.extend(events);
                        combined.sort_by_key(|e| (e.seq == 0, e.seq));
                        let mut rebuilt = Vec::with_capacity(combined.len());
                        for ev in combined {
                            coalesce_or_push_timeline(&mut rebuilt, ev);
                        }
                        *list = rebuilt.into();
                        state.mark_stage_dirty(&agent_id, 0, true);
                    }
                    push_notify_timeline(agent_id);
                }
                WireMessage::HostRelayConfigured { .. } => {
                    state.pending_relay_override = false;
                }
                WireMessage::TimelineLive { event } => {
                    let agent_id = event.agent_id.clone();
                    state.observe_outline_prompt(&event);
                    let live_seq = event.seq;
                    let is_status_changed =
                        matches!(event.payload, TimelinePayload::StatusChanged { .. });
                    if let TimelinePayload::StatusChanged { ref status } = event.payload
                        && let Some(ag) = state.agents.get_mut(&agent_id)
                    {
                        ag.status = status.clone();
                        if let Some(ref pid) = ag.parent_agent_id {
                            push_ancestor_seed(ag.parent_host_id.as_deref(), pid);
                        }
                        notify_fleet = true;
                        notify_host = true;
                    }
                    if live_seq > 0
                        && let Some(ag) = state.agents.get_mut(&agent_id)
                        && live_seq > ag.latest_seq
                    {
                        ag.latest_seq = live_seq;
                    }
                    let committed_prompt_mid = if live_seq > 0 {
                        match &event.payload {
                            TimelinePayload::UserPrompt { message_id, .. } => {
                                Some(message_id.clone())
                            }
                            _ => None,
                        }
                    } else {
                        None
                    };
                    let list = state.timelines.entry(agent_id.clone()).or_default();
                    // If a previously timed-out prompt later commits cleanly (seq > 0), prune
                    // the stale client-local `seq == 0` `[send_prompt_failed]` error notice so
                    // the stage never displays a phantom red error above a healthy running turn.
                    let mut pruned_error_idx: Option<usize> = None;
                    if let Some(ref mid) = committed_prompt_mid
                        && !mid.is_empty()
                    {
                        let mut i = 0usize;
                        while i < list.len() {
                            let is_stale_send_err = list[i].seq == 0
                                && matches!(
                                    &list[i].payload,
                                    TimelinePayload::Notice { level, message }
                                        if level == "error"
                                            && message.starts_with("[send_prompt_failed]")
                                            && message.contains(mid.as_str())
                                );
                            if is_stale_send_err {
                                list.remove(i);
                                pruned_error_idx =
                                    Some(pruned_error_idx.map_or(i, |prev| prev.min(i)));
                            } else {
                                i += 1;
                            }
                        }
                    }
                    let live_event_to_persist = (live_seq > 0).then(|| event.clone());
                    let idx = list.coalesce(*event);
                    let mut dirty_idx = dirty_index_for_event(list, idx, &list[idx].payload);
                    if let Some(p_idx) = pruned_error_idx {
                        dirty_idx = dirty_idx.min(p_idx);
                    }
                    let aux_dirty = payload_affects_auxiliary_state(&list[idx].payload);
                    state.mark_stage_dirty_with_aux(&agent_id, dirty_idx, false, aux_dirty);
                    if is_status_changed {
                        state.mark_stage_meta_dirty(&agent_id);
                    }
                    // Persist post-`session_gen`-validated live event via batched `ReplicaWriter`;
                    // only advance the persistent contiguous cursor once this connection has
                    // completed `TimelineCatchup` for `agent_id` so we never jump over a gap.
                    if let Some(ev_persist) = live_event_to_persist {
                        let advance_contiguous = state.caught_up_agents.contains(&agent_id);
                        replica_ops.push(ReplicaWriteOp::UpsertTimelineLive {
                            host_id: host_id.to_string(),
                            event: *ev_persist,
                            advance_contiguous,
                            hosts: Arc::clone(&self.hosts),
                        });
                    }
                    push_notify_timeline(agent_id);
                }
                WireMessage::GitStatusResponse { request_id, status } => {
                    let cwd = status.cwd.clone();
                    let norm_cwd = crate::sidebar::normalize_project_path(&cwd);
                    let git_cwd_key = state.canonical_git_cwd(&cwd);
                    // R20-P1-3 / R22-P1-1: Validate dispatch sequence against the highest
                    // already-accepted status/mutation sequence AND directory identity watermark
                    // for `git_cwd_key` BEFORE mutating any state, root, prefix, or notification.
                    // Untracked responses allocate a fresh higher sequence.
                    let (effective_status_seq, req_origin_identity_epoch) =
                        if let Some((_req_cwd, _raw_cwd, dispatch_seq, origin_epoch)) =
                            state.pending_git_status_requests.remove(&request_id)
                        {
                            (dispatch_seq, Some(origin_epoch))
                        } else {
                            state.next_git_status_req_seq =
                                state.next_git_status_req_seq.saturating_add(1);
                            (state.next_git_status_req_seq, None)
                        };
                    let prev_accepted_seq = state
                        .git_status_seq_by_cwd
                        .get(&git_cwd_key)
                        .copied()
                        .unwrap_or(0);
                    if effective_status_seq < prev_accepted_seq {
                        // Out-of-order stale `GitStatusResponse` dispatched before an already
                        // accepted status or mutation snapshot: drop with ZERO side effects.
                    } else {
                        let prev_root = state.git_repo_root_by_cwd.get(&git_cwd_key).cloned();
                        let prev_prefix = state.git_repo_prefix_by_cwd.get(&git_cwd_key).cloned();
                        let prev_was_non_git = state
                            .git_statuses
                            .get(&git_cwd_key)
                            .is_some_and(|s| !s.is_git_repo);
                        let new_root = if status.is_git_repo {
                            status.repo_root.clone().or_else(|| {
                                derive_git_repo_root(&git_cwd_key, status.repo_prefix.as_deref())
                            })
                        } else {
                            None
                        };
                        let new_prefix = if status.is_git_repo {
                            status.repo_prefix.as_deref().map(normalize_git_rel_path)
                        } else {
                            None
                        };
                        // R19-P1-1 / R20-P1-1 / R20-P1-2: Full physical directory identity is
                        // `(repo_root, repo_prefix)`. Any change in worktree root, within-worktree
                        // subdir prefix (`one` -> `two`), or non-git -> git transition bumps
                        // `cwd_identity_epoch` and invalidates old diffs & in-flight UUIDs.
                        let root_changed = match (&prev_root, &new_root) {
                            (Some(old), Some(new)) => old != new,
                            (Some(_), None) => true,
                            _ => false,
                        };
                        let prefix_changed = match (&prev_prefix, &new_prefix) {
                            (Some(old), Some(new)) => old != new,
                            (Some(_), None) if !status.is_git_repo => true,
                            _ => false,
                        };
                        let became_git_repo = prev_was_non_git && status.is_git_repo;
                        let identity_changed = root_changed || prefix_changed || became_git_repo;

                        let current_identity_epoch = state
                            .git_cwd_identity_epoch
                            .get(&git_cwd_key)
                            .copied()
                            .unwrap_or(0);
                        let identity_status_wm = state
                            .git_cwd_identity_status_watermark
                            .get(&git_cwd_key)
                            .copied()
                            .unwrap_or(0);
                        let dispatched_before_current_identity = effective_status_seq
                            <= identity_status_wm
                            || req_origin_identity_epoch
                                .is_some_and(|orig_epoch| orig_epoch < current_identity_epoch);

                        if identity_changed && dispatched_before_current_identity {
                            // R22-P1-1: Status query dispatched BEFORE the current directory
                            // identity was established returned a conflicting `(repo_root,
                            // repo_prefix)` (e.g. sampled A before symlink switched A -> B,
                            // arriving after B's diff already established B). NEVER rebind back
                            // to A or evict B's confirmed diffs; ensure ONE fresh verification
                            // `GetGitStatus` (`dispatch_seq > identity_status_wm`) is in flight
                            // to verify the directory's current target.
                            let has_verification_in_flight = state
                                .pending_git_status_requests
                                .values()
                                .any(|(req_norm_cwd, _, req_seq, orig_epoch)| {
                                    req_norm_cwd == &git_cwd_key
                                        && *req_seq > identity_status_wm
                                        && *orig_epoch >= current_identity_epoch
                                });
                            if !has_verification_in_flight {
                                git_statuses_to_redispatch.push(cwd);
                            }
                        } else {
                            let completed_mutation_reverify = state
                                .git_pending_mutation_reverify_by_cwd
                                .get(&git_cwd_key)
                                .is_some_and(|&reverify_wm| effective_status_seq > reverify_wm);
                            if completed_mutation_reverify {
                                state
                                    .git_pending_mutation_reverify_by_cwd
                                    .remove(&git_cwd_key);
                            }

                            if identity_changed {
                                state
                                    .git_pending_mutation_reverify_by_cwd
                                    .remove(&git_cwd_key);
                                state.bump_git_cwd_identity_epoch(&git_cwd_key);
                                state
                                    .git_cwd_identity_status_watermark
                                    .insert(git_cwd_key.clone(), effective_status_seq);
                                state
                                    .git_cwd_identity_established_status_seq
                                    .insert(git_cwd_key.clone(), effective_status_seq);
                                state.next_git_diff_req_seq =
                                    state.next_git_diff_req_seq.saturating_add(1);
                                let root_change_watermark = state.next_git_diff_req_seq;
                                state
                                    .git_cwd_identity_watermark
                                    .insert(git_cwd_key.clone(), root_change_watermark);
                                state
                                    .git_cwd_root_set_seq
                                    .insert(git_cwd_key.clone(), root_change_watermark);
                                for ((stored_cwd, _, _), latest_seq) in
                                    state.latest_dispatched_git_diff_req_seq.iter_mut()
                                {
                                    if stored_cwd == &git_cwd_key
                                        && *latest_seq < root_change_watermark
                                    {
                                        *latest_seq = root_change_watermark;
                                    }
                                }
                                state
                                    .git_diffs
                                    .retain(|(stored_cwd, _, _), _| stored_cwd != &git_cwd_key);
                                let mut drained_reqs: Vec<PendingGitDiffRequest> = Vec::new();
                                state.pending_git_diff_requests.retain(|_, req| {
                                    if req.norm_cwd == git_cwd_key {
                                        drained_reqs.push(req.clone());
                                        false
                                    } else {
                                        true
                                    }
                                });
                                if status.is_git_repo && !status.files.is_empty() {
                                    let remaining: Vec<RemainingGitStatusPath> = status
                                        .files
                                        .iter()
                                        .map(|f| RemainingGitStatusPath {
                                            norm_path: normalize_git_rel_path(&f.path),
                                            staged: f.staged,
                                            is_dir_summary: f.path.ends_with('/'),
                                        })
                                        .collect();
                                    let new_prefix_ref = status.repo_prefix.as_deref();
                                    let mut seen_rebind: HashSet<(Option<String>, bool)> =
                                        HashSet::new();
                                    for req in drained_reqs {
                                        let still_present = match req.path.as_deref() {
                                            None => {
                                                remaining.iter().any(|e| e.staged == req.staged)
                                            }
                                            Some(req_path) => {
                                                if new_prefix_ref.is_some() {
                                                    git_status_paths_match_request(
                                                        req_path,
                                                        new_prefix_ref,
                                                        req.staged,
                                                        &remaining,
                                                    )
                                                } else {
                                                    remaining.iter().any(|e| e.staged == req.staged)
                                                }
                                            }
                                        };
                                        if still_present
                                            && seen_rebind.insert((req.path.clone(), req.staged))
                                        {
                                            git_diffs_to_redispatch.push((
                                                req.raw_cwd,
                                                req.path,
                                                req.staged,
                                            ));
                                        }
                                    }
                                }
                            } else if completed_mutation_reverify {
                                // R22-P1-2: Post-mutation re-verification completed! Now that we
                                // hold the authoritative post-completion snapshot, advance diff
                                // watermarks, evict pre-reverify cached diffs for `git_cwd_key`,
                                // and re-dispatch any invalidated in-flight diff requests still
                                // matching the authoritative status.
                                state.next_git_diff_req_seq =
                                    state.next_git_diff_req_seq.saturating_add(1);
                                let reverify_diff_wm = state.next_git_diff_req_seq;
                                if let Some(ref root) = new_root {
                                    state
                                        .latest_mutation_watermark_by_repo_root
                                        .entry(root.clone())
                                        .and_modify(|wm| {
                                            if *wm < reverify_diff_wm {
                                                *wm = reverify_diff_wm;
                                            }
                                        })
                                        .or_insert(reverify_diff_wm);
                                }
                                for ((stored_cwd, _, _), latest_seq) in
                                    state.latest_dispatched_git_diff_req_seq.iter_mut()
                                {
                                    if stored_cwd == &git_cwd_key && *latest_seq < reverify_diff_wm
                                    {
                                        *latest_seq = reverify_diff_wm;
                                    }
                                }
                                state
                                    .git_diffs
                                    .retain(|(stored_cwd, _, _), _| stored_cwd != &git_cwd_key);
                                let mut drained_reqs: Vec<PendingGitDiffRequest> = Vec::new();
                                state.pending_git_diff_requests.retain(|_, req| {
                                    if req.norm_cwd == git_cwd_key && req.req_seq < reverify_diff_wm
                                    {
                                        drained_reqs.push(req.clone());
                                        false
                                    } else {
                                        true
                                    }
                                });
                                if status.is_git_repo && !status.files.is_empty() {
                                    let remaining: Vec<RemainingGitStatusPath> = status
                                        .files
                                        .iter()
                                        .map(|f| RemainingGitStatusPath {
                                            norm_path: normalize_git_rel_path(&f.path),
                                            staged: f.staged,
                                            is_dir_summary: f.path.ends_with('/'),
                                        })
                                        .collect();
                                    let new_prefix_ref = status.repo_prefix.as_deref();
                                    let mut seen_reverify: HashSet<(Option<String>, bool)> =
                                        HashSet::new();
                                    for req in drained_reqs {
                                        let still_present = match req.path.as_deref() {
                                            None => {
                                                remaining.iter().any(|e| e.staged == req.staged)
                                            }
                                            Some(req_path) => {
                                                if new_prefix_ref.is_some() {
                                                    git_status_paths_match_request(
                                                        req_path,
                                                        new_prefix_ref,
                                                        req.staged,
                                                        &remaining,
                                                    )
                                                } else {
                                                    remaining.iter().any(|e| e.staged == req.staged)
                                                }
                                            }
                                        };
                                        if still_present
                                            && seen_reverify.insert((req.path.clone(), req.staged))
                                        {
                                            git_diffs_to_redispatch.push((
                                                req.raw_cwd,
                                                req.path,
                                                req.staged,
                                            ));
                                        }
                                    }
                                }
                            }

                            if status.is_git_repo {
                                if let Some(ref repo_root) = new_root {
                                    state
                                        .git_repo_root_by_cwd
                                        .insert(git_cwd_key.clone(), repo_root.clone());
                                    if prev_root.is_none() {
                                        state.git_cwd_root_set_seq.insert(
                                            git_cwd_key.clone(),
                                            state.next_git_diff_req_seq,
                                        );
                                        state
                                            .git_cwd_identity_established_status_seq
                                            .insert(git_cwd_key.clone(), effective_status_seq);
                                    }
                                } else {
                                    state.git_repo_root_by_cwd.remove(&git_cwd_key);
                                }
                                if let Some(ref prefix) = new_prefix {
                                    state
                                        .git_repo_prefix_by_cwd
                                        .insert(git_cwd_key.clone(), prefix.clone());
                                } else {
                                    state.git_repo_prefix_by_cwd.remove(&git_cwd_key);
                                }
                            } else {
                                state.git_repo_root_by_cwd.remove(&git_cwd_key);
                                state.git_repo_prefix_by_cwd.remove(&git_cwd_key);
                            }

                            // R22-P1-2: Record that a valid status snapshot was accepted while
                            // a potentially overlapping mutation on the same worktree was in
                            // flight, so a delayed mutation ack can coalesce ONE post-completion
                            // verification `GetGitStatus` even after this read has finished.
                            for pending_mut in state.pending_git_mutations.values_mut() {
                                let may_overlap_worktree = git_cwd_key
                                    == pending_mut.origin_norm_cwd
                                    || pending_mut
                                        .origin_repo_root
                                        .as_deref()
                                        .is_some_and(|mr| new_root.as_deref() == Some(mr))
                                    || pending_mut.origin_repo_root.is_none();
                                if may_overlap_worktree {
                                    pending_mut
                                        .accepted_overlapping_status_cwds
                                        .entry(git_cwd_key.clone())
                                        .or_insert_with(|| cwd.clone());
                                }
                            }

                            state
                                .git_status_seq_by_cwd
                                .insert(git_cwd_key.clone(), effective_status_seq);
                            state.bump_git_status_revision(&git_cwd_key);
                            if status.is_git_repo
                                && let Some(ref repo_root) = new_root
                            {
                                let should_update_wt = state
                                    .latest_git_status_by_repo_root
                                    .get(repo_root)
                                    .is_none_or(|(prev_seq, _)| effective_status_seq >= *prev_seq);
                                if should_update_wt {
                                    state.latest_git_status_by_repo_root.insert(
                                        repo_root.clone(),
                                        (effective_status_seq, *status.clone()),
                                    );
                                }
                            }

                            state.git_repos_by_cwd.insert(
                                norm_cwd.clone(),
                                GitReposInspectionView {
                                    path: norm_cwd,
                                    is_git_repo: status.is_git_repo,
                                    git_branch: status.branch.clone(),
                                    nested_git_repos: status.nested_git_repos.clone(),
                                },
                            );
                            state.git_statuses.insert(git_cwd_key, *status);
                            push_notify_git_cwd(cwd);
                        }
                    }
                }
                WireMessage::GitReposResponse {
                    request_id,
                    cwd,
                    is_git_repo,
                    git_branch,
                    repos,
                } => {
                    let norm_path = crate::sidebar::normalize_project_path(&cwd);
                    let view = GitReposInspectionView {
                        path: norm_path.clone(),
                        is_git_repo,
                        git_branch,
                        nested_git_repos: repos,
                    };
                    state.git_repos_by_cwd.insert(norm_path, view.clone());
                    state.pending_rpcs.resolve_with(request_id, || view);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::HostSyncStateSnapshot {
                    state: sync_state, ..
                } => {
                    let is_initial = !state.host_sync_supported;
                    state.host_sync_supported = true;
                    state.host_sync_state = *sync_state.clone();
                    host_sync_to_apply = Some((*sync_state, !is_initial));
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::HostSyncStateUpdated { state: sync_state } => {
                    state.host_sync_supported = true;
                    state.host_sync_state = *sync_state.clone();
                    host_sync_to_apply = Some((*sync_state, true));
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceBoardSnapshot { board, .. }
                | WireMessage::WorkspaceBoardUpdated { board } => {
                    let ws_id = board.workspace_id.clone();
                    let rev = board.revision;
                    if let Some(ws) = state
                        .workspaces
                        .iter_mut()
                        .find(|w| w.workspace_id == ws_id)
                    {
                        ws.board_revision = rev;
                    }
                    state.workspace_boards.insert(ws_id, board);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::ConversationHarvested {
                    agent_id, summary, ..
                } => {
                    state.pending_permissions.retain(|p| p.agent_id != agent_id);
                    if let Some(ag) = state.agents.get_mut(&agent_id) {
                        if ag.archived_at.is_none() {
                            ag.archived_at = Some(chrono::Utc::now());
                        }
                        if !summary.trim().is_empty() {
                            ag.task_summary = Some(summary);
                        }
                    }
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceEventsSnapshot {
                    workspace_id,
                    events,
                    ..
                } => {
                    state.workspace_events.insert(workspace_id, events);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceEventRecorded { event } => {
                    let ws_id = event.workspace_id.clone();
                    let is_board_reset = event.kind == WorkspaceEventKind::BoardUpdated
                        && event.summary.starts_with("Reset Shared Board");
                    let list = state.workspace_events.entry(ws_id).or_default();
                    if is_board_reset {
                        list.retain(|existing| existing.seq >= event.seq);
                    }
                    if !list.iter().any(|existing| existing.seq == event.seq) {
                        list.insert(0, event);
                        if list.len() > 200 {
                            list.truncate(200);
                        }
                    }
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::WorkspaceOrganizeProgress { event } => {
                    let norm_root = crate::sidebar::normalize_project_path(&event.project_root);
                    state
                        .workspace_organize_status
                        .insert(norm_root, event.clone());
                    state
                        .workspace_organize_status
                        .insert(event.project_root.clone(), event);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::GitDiffResponse {
                    request_id,
                    unified_diff,
                    repo_root,
                    repo_prefix,
                    ..
                } => {
                    if let Some(req) = state.pending_git_diff_requests.remove(&request_id) {
                        // R19-P1-2: Keep response `repo_root` / `repo_prefix` strictly local until
                        // ALL validity checks (identity watermark, slot sequence watermark, and
                        // pre-switch guard) pass! Expired or superseded replies MUST NEVER
                        // overwrite `git_repo_root_by_cwd` or `git_repo_prefix_by_cwd`.
                        let resp_root_local = repo_root.clone().or_else(|| {
                            derive_git_repo_root(&req.norm_cwd, repo_prefix.as_deref())
                        });
                        let resp_prefix_local = repo_prefix.as_deref().map(normalize_git_rel_path);

                        let slot_key = (req.norm_cwd.clone(), req.path.clone(), req.staged);
                        let latest_dispatched = state
                            .latest_dispatched_git_diff_req_seq
                            .get(&slot_key)
                            .copied()
                            .unwrap_or(0);
                        let cwd_identity_wm = state
                            .git_cwd_identity_watermark
                            .get(&req.norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let cwd_root_set_seq = state
                            .git_cwd_root_set_seq
                            .get(&req.norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let existing_cwd_root =
                            state.git_repo_root_by_cwd.get(&req.norm_cwd).cloned();
                        let existing_cwd_prefix =
                            state.git_repo_prefix_by_cwd.get(&req.norm_cwd).cloned();

                        let identity_mismatch =
                            existing_cwd_root.as_deref().is_some_and(|cur| {
                                resp_root_local.as_deref().is_some_and(|resp| resp != cur)
                            }) || existing_cwd_prefix.as_deref().is_some_and(|cur_p| {
                                resp_prefix_local
                                    .as_deref()
                                    .is_some_and(|resp_p| resp_p != cur_p)
                            });
                        let cwd_established_status_seq = state
                            .git_cwd_identity_established_status_seq
                            .get(&req.norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let stale_pre_switch_reply = identity_mismatch
                            && req.req_seq <= cwd_root_set_seq
                            && (cwd_established_status_seq == 0
                                || req.status_seq_at_dispatch < cwd_established_status_seq);
                        if req.req_seq < cwd_identity_wm
                            || req.req_seq < latest_dispatched
                            || stale_pre_switch_reply
                        {
                            // Stale/superseded/pre-switch reply: drop with ZERO map/status/cache
                            // mutations. If a pre-switch reply was the last in-flight request for
                            // this slot, notify `cwd` so visible UI observes `diff_in_flight=false`.
                            if stale_pre_switch_reply
                                && !state.has_live_git_diff_in_flight(&slot_key)
                            {
                                push_notify_git_cwd(req.raw_cwd);
                            }
                        } else {
                            let resolved_root = resp_root_local
                                .clone()
                                .or_else(|| existing_cwd_root.clone());
                            let worktree_watermark = resolved_root
                                .as_deref()
                                .and_then(|root| {
                                    state
                                        .latest_mutation_watermark_by_repo_root
                                        .get(root)
                                        .copied()
                                })
                                .unwrap_or(0);

                            if req.req_seq < worktree_watermark {
                                // Cold-start subdir/symlink received a pre-mutation reply for a
                                // physical worktree that already mutated!
                                // 1. Record identity ONLY if this cwd had no known identity yet
                                //    (R19-P1-2 / R20-P1-2: never overwrite a newer root/prefix).
                                if existing_cwd_root.is_none() && existing_cwd_prefix.is_none() {
                                    if let Some(ref root) = resolved_root {
                                        state
                                            .git_repo_root_by_cwd
                                            .insert(req.norm_cwd.clone(), root.clone());
                                    }
                                    if let Some(ref p) = resp_prefix_local {
                                        state
                                            .git_repo_prefix_by_cwd
                                            .insert(req.norm_cwd.clone(), p.clone());
                                    }
                                }
                                let slot_wm = state
                                    .latest_dispatched_git_diff_req_seq
                                    .entry(slot_key.clone())
                                    .or_insert(0);
                                if *slot_wm < worktree_watermark {
                                    *slot_wm = worktree_watermark;
                                }

                                // 2. R19-P1-3 / R20-P1-3: Compare unified monotonic `status_seq` so
                                //    a cold stale reply NEVER rolls back a newer status snapshot!
                                let cwd_status_seq = state
                                    .git_status_seq_by_cwd
                                    .get(&req.norm_cwd)
                                    .copied()
                                    .unwrap_or(0);
                                let wt_status_opt = resolved_root.as_deref().and_then(|r| {
                                    state.latest_git_status_by_repo_root.get(r).cloned()
                                });
                                let resolved_prefix = resp_prefix_local
                                    .or_else(|| {
                                        state.git_repo_prefix_by_cwd.get(&req.norm_cwd).cloned()
                                    })
                                    .or_else(|| {
                                        resolved_root.as_deref().and_then(|r| {
                                            derive_repo_prefix_from_root(&req.norm_cwd, r)
                                        })
                                    });
                                let authoritative_status: Option<GitStatusSnapshot> =
                                    match wt_status_opt {
                                        Some((wt_seq, mut wt_status))
                                            if wt_seq > cwd_status_seq =>
                                        {
                                            wt_status.cwd = req.raw_cwd.clone();
                                            wt_status.repo_prefix = resolved_prefix.clone();
                                            wt_status.repo_root = resolved_root.clone();
                                            state
                                                .git_status_seq_by_cwd
                                                .insert(req.norm_cwd.clone(), wt_seq);
                                            state.bump_git_status_revision(&req.norm_cwd);
                                            state
                                                .git_statuses
                                                .insert(req.norm_cwd.clone(), wt_status.clone());
                                            Some(wt_status)
                                        }
                                        _ => state.git_statuses.get(&req.norm_cwd).cloned(),
                                    };

                                let mut should_redispatch = true;
                                if let Some(ref eff_status) = authoritative_status {
                                    let remaining: Vec<RemainingGitStatusPath> = eff_status
                                        .files
                                        .iter()
                                        .map(|f| RemainingGitStatusPath {
                                            norm_path: normalize_git_rel_path(&f.path),
                                            staged: f.staged,
                                            is_dir_summary: f.path.ends_with('/'),
                                        })
                                        .collect();
                                    let eff_prefix = eff_status
                                        .repo_prefix
                                        .as_deref()
                                        .or(resolved_prefix.as_deref());
                                    should_redispatch = match req.path.as_deref() {
                                        None => remaining.iter().any(|e| e.staged == req.staged),
                                        Some(req_path) => {
                                            if remaining.is_empty() {
                                                false
                                            } else if eff_prefix.is_some() {
                                                git_status_paths_match_request(
                                                    req_path, eff_prefix, req.staged, &remaining,
                                                )
                                            } else {
                                                remaining.iter().any(|e| e.staged == req.staged)
                                            }
                                        }
                                    };
                                }

                                // 3. R19-N1: Skip recovery re-dispatch if this slot ALREADY has
                                //    a live in-flight request OR already confirmed a recovery
                                //    diff with `source_req_seq >= worktree_watermark`!
                                let already_recovered =
                                    state.has_live_git_diff_in_flight(&slot_key)
                                        || state.git_diffs.get(&slot_key).is_some_and(|d| {
                                            d.source_req_seq >= worktree_watermark
                                        });
                                if should_redispatch && !already_recovered {
                                    git_diffs_to_redispatch.push((
                                        req.raw_cwd.clone(),
                                        req.path.clone(),
                                        req.staged,
                                    ));
                                }
                                push_notify_git_cwd(req.raw_cwd);
                            } else {
                                // Valid, authoritative post-watermark reply!
                                let first_diff_identity = !identity_mismatch
                                    && existing_cwd_root.is_none()
                                    && existing_cwd_prefix.is_none()
                                    && (resp_root_local.is_some() || resp_prefix_local.is_some());
                                if identity_mismatch {
                                    state.bump_git_cwd_identity_epoch(&req.norm_cwd);
                                    state.git_diffs.retain(|(stored_cwd, _, _), _| {
                                        stored_cwd != &req.norm_cwd
                                    });
                                    // R21-P1-1 / R22-P1-1: Immediately evict the old identity's
                                    // cached status when a diff reply reveals a directory/repo
                                    // switch before the new identity's `GitStatusResponse` arrives,
                                    // anchor the status identity watermark at
                                    // `next_git_status_req_seq`, and automatically dispatch ONE
                                    // verification `GetGitStatus` for `raw_cwd` so visible Review
                                    // tabs converge without waiting for a manual refresh!
                                    state.git_statuses.remove(&req.norm_cwd);
                                    state.git_status_identity_epoch_by_cwd.remove(&req.norm_cwd);
                                    state
                                        .git_pending_mutation_reverify_by_cwd
                                        .remove(&req.norm_cwd);
                                    let identity_status_wm = state.next_git_status_req_seq;
                                    state
                                        .git_cwd_identity_status_watermark
                                        .insert(req.norm_cwd.clone(), identity_status_wm);
                                    state
                                        .git_cwd_identity_established_status_seq
                                        .insert(req.norm_cwd.clone(), 0);
                                    let current_identity_epoch = state
                                        .git_cwd_identity_epoch
                                        .get(&req.norm_cwd)
                                        .copied()
                                        .unwrap_or(0);
                                    let has_verification_in_flight = state
                                        .pending_git_status_requests
                                        .values()
                                        .any(|(req_norm_cwd, _, req_seq, orig_epoch)| {
                                            req_norm_cwd == &req.norm_cwd
                                                && *req_seq > identity_status_wm
                                                && *orig_epoch >= current_identity_epoch
                                        });
                                    if !has_verification_in_flight {
                                        git_statuses_to_redispatch.push(req.raw_cwd.clone());
                                    }
                                    state
                                        .git_cwd_identity_watermark
                                        .entry(req.norm_cwd.clone())
                                        .and_modify(|wm| {
                                            if *wm < req.req_seq {
                                                *wm = req.req_seq;
                                            }
                                        })
                                        .or_insert(req.req_seq);
                                    state
                                        .git_cwd_root_set_seq
                                        .entry(req.norm_cwd.clone())
                                        .and_modify(|seq| {
                                            if *seq < state.next_git_diff_req_seq {
                                                *seq = state.next_git_diff_req_seq;
                                            }
                                        })
                                        .or_insert(state.next_git_diff_req_seq);
                                } else if first_diff_identity {
                                    // R22-P1-1 (cold start): First valid diff establishes physical
                                    // identity `(repo_root, repo_prefix)` for a previously cold cwd.
                                    // Advance `cwd_identity_epoch` and anchor the status identity
                                    // watermark at `next_git_status_req_seq` so any earlier in-flight
                                    // `GetGitStatus` that sampled a conflicting repo (e.g. A before
                                    // symlink flip A -> B) is caught by the conflict guard instead of
                                    // reverting B back to A (while a matching cold status for B is
                                    // still adopted smoothly with 0 extra queries!). If no status
                                    // query is in flight yet and `git_statuses` is empty, dispatch
                                    // ONE verification `GetGitStatus` automatically.
                                    state.bump_git_cwd_identity_epoch(&req.norm_cwd);
                                    let identity_status_wm = state.next_git_status_req_seq;
                                    state
                                        .git_cwd_identity_status_watermark
                                        .insert(req.norm_cwd.clone(), identity_status_wm);
                                    state
                                        .git_cwd_identity_established_status_seq
                                        .insert(req.norm_cwd.clone(), 0);
                                    state
                                        .git_cwd_root_set_seq
                                        .entry(req.norm_cwd.clone())
                                        .and_modify(|seq| {
                                            if *seq < state.next_git_diff_req_seq {
                                                *seq = state.next_git_diff_req_seq;
                                            }
                                        })
                                        .or_insert(state.next_git_diff_req_seq);
                                    let has_any_status_in_flight =
                                        state.pending_git_status_requests.values().any(
                                            |(req_norm_cwd, _, _, _)| req_norm_cwd == &req.norm_cwd,
                                        );
                                    if !has_any_status_in_flight
                                        && !state.git_statuses.contains_key(&req.norm_cwd)
                                    {
                                        git_statuses_to_redispatch.push(req.raw_cwd.clone());
                                    }
                                }
                                if let Some(ref root) = resp_root_local {
                                    state
                                        .git_repo_root_by_cwd
                                        .insert(req.norm_cwd.clone(), root.clone());
                                    state
                                        .git_cwd_root_set_seq
                                        .entry(req.norm_cwd.clone())
                                        .and_modify(|seq| {
                                            if *seq < req.req_seq {
                                                *seq = req.req_seq;
                                            }
                                        })
                                        .or_insert(req.req_seq);
                                }
                                if let Some(ref p) = resp_prefix_local {
                                    state
                                        .git_repo_prefix_by_cwd
                                        .insert(req.norm_cwd.clone(), p.clone());
                                    state
                                        .git_cwd_root_set_seq
                                        .entry(req.norm_cwd.clone())
                                        .and_modify(|seq| {
                                            if *seq < req.req_seq {
                                                *seq = req.req_seq;
                                            }
                                        })
                                        .or_insert(req.req_seq);
                                }
                                state.git_diff_revision_counter =
                                    state.git_diff_revision_counter.saturating_add(1);
                                let diff_revision = state.git_diff_revision_counter;
                                state.git_diffs.insert(
                                    slot_key,
                                    StoredGitDiff {
                                        raw_cwd: req.raw_cwd.clone(),
                                        unified_diff,
                                        diff_revision,
                                        source_req_seq: req.req_seq,
                                    },
                                );
                                push_notify_git_cwd(req.raw_cwd);
                            }
                        }
                    }
                }
                WireMessage::GitMutationResult {
                    request_id,
                    cwd,
                    result,
                    status,
                } => {
                    let git_cwd_key = state.canonical_git_cwd(&cwd);
                    let mut pending_mut = state.pending_git_mutations.remove(&request_id);
                    let origin_repo_root = pending_mut
                        .as_ref()
                        .and_then(|m| m.origin_repo_root.clone());
                    let origin_identity_epoch =
                        pending_mut.as_ref().map(|m| m.origin_identity_epoch);
                    let mutation_dispatch_seq = pending_mut.as_ref().map(|m| m.dispatch_seq);
                    let accepted_during_flight_cwds: HashMap<String, String> = pending_mut
                        .as_mut()
                        .map(|m| std::mem::take(&mut m.accepted_overlapping_status_cwds))
                        .unwrap_or_default();
                    // R21-P1-2: Allocate a fresh completion sequence strictly GREATER than every
                    // previously dispatched `GetGitStatus` `dispatch_seq` so the post-write
                    // snapshot supersedes any overlapping read that may have sampled pre-write
                    // state (whether that read arrives before OR after this mutation result!).
                    state.next_git_status_req_seq = state.next_git_status_req_seq.saturating_add(1);
                    let mutation_status_seq = state.next_git_status_req_seq;

                    let repo_prefix: Option<String> = status
                        .as_ref()
                        .and_then(|snap| snap.repo_prefix.as_deref().map(normalize_git_rel_path));
                    let current_cwd_root = state.git_repo_root_by_cwd.get(&git_cwd_key).cloned();
                    let current_cwd_prefix =
                        state.git_repo_prefix_by_cwd.get(&git_cwd_key).cloned();
                    let current_cwd_epoch = state
                        .git_cwd_identity_epoch
                        .get(&git_cwd_key)
                        .copied()
                        .unwrap_or(0);

                    // R20-P1-4: Identify the mutation's ACTUAL physical worktree root (from the
                    // mutation's own `status.repo_root`, falling back to `origin_repo_root`, then
                    // legacy `derive_git_repo_root` only if untracked). Check whether `git_cwd_key`
                    // has since been rebound to a DIFFERENT physical worktree (e.g. symlink A -> B).
                    let status_reported_root = status.as_ref().and_then(|snap| {
                        if snap.is_git_repo {
                            snap.repo_root.clone()
                        } else {
                            None
                        }
                    });
                    let mutation_repo_root: Option<String> = status_reported_root
                        .or_else(|| origin_repo_root.clone())
                        .or_else(|| {
                            status.as_ref().and_then(|snap| {
                                if snap.is_git_repo {
                                    derive_git_repo_root(&git_cwd_key, snap.repo_prefix.as_deref())
                                } else {
                                    None
                                }
                            })
                        })
                        .or_else(|| current_cwd_root.clone());

                    let root_diverged = match (&current_cwd_root, &mutation_repo_root) {
                        (Some(cur), Some(mut_root)) => cur != mut_root,
                        (None, Some(_)) => {
                            origin_identity_epoch.is_some_and(|orig| current_cwd_epoch != orig)
                        }
                        _ => false,
                    };
                    let origin_root_diverged = match (&current_cwd_root, &origin_repo_root) {
                        (Some(cur), Some(orig)) => cur != orig,
                        _ => false,
                    };
                    let rebound_to_other_worktree = root_diverged || origin_root_diverged;

                    // Same-worktree subdir rebind (e.g. `one/` -> `two/` inside same `repo_root`):
                    // do NOT overwrite `git_repo_prefix_by_cwd[git_cwd_key]` back to `one/`.
                    let same_worktree_prefix_rebound = !rebound_to_other_worktree
                        && origin_identity_epoch.is_some_and(|orig| current_cwd_epoch != orig)
                        && current_cwd_prefix.is_some()
                        && repo_prefix.is_some()
                        && current_cwd_prefix != repo_prefix;

                    if !rebound_to_other_worktree {
                        if let Some(ref root) = mutation_repo_root {
                            state
                                .git_repo_root_by_cwd
                                .insert(git_cwd_key.clone(), root.clone());
                        }
                        if !same_worktree_prefix_rebound && let Some(ref p) = repo_prefix {
                            state
                                .git_repo_prefix_by_cwd
                                .insert(git_cwd_key.clone(), p.clone());
                        }
                    }

                    // Helper matching ONLY cwds that belong to the mutation's physical worktree.
                    // When `rebound_to_other_worktree` is true, `git_cwd_key` (now pointing to B)
                    // is strictly EXCLUDED; only remaining cwds mapped to A are invalidated!
                    let cwd_in_mutated_worktree = |candidate_cwd: &str,
                                                   repo_root_map: &HashMap<String, String>|
                     -> bool {
                        if rebound_to_other_worktree {
                            candidate_cwd != git_cwd_key
                                && mutation_repo_root.as_deref().is_some_and(|mr| {
                                    repo_root_map.get(candidate_cwd).map(String::as_str) == Some(mr)
                                })
                        } else {
                            cwds_share_git_worktree(
                                &git_cwd_key,
                                candidate_cwd,
                                repo_root_map,
                                mutation_repo_root.as_deref(),
                            )
                        }
                    };

                    // Detect overlapping status reads BEFORE mutating `git_diffs`, `git_statuses`,
                    // or `latest_git_status_by_repo_root` (R21-P1-2 / R22-P1-2):
                    //   (a) in-flight `pending_git_status_requests` (`req_seq < mutation_status_seq`),
                    //       kept intact so late pre-write replies are rejected on arrival;
                    //   (b) already-returned reads accepted while this mutation was in flight OR
                    //       with accepted seq `> mutation_dispatch_seq`.
                    // Whenever an overlapping read has ALREADY been accepted (`has_accepted_overlapping_read`),
                    // we CANNOT prove whether `mutation.status` or the already-accepted snapshot
                    // sampled later on the daemon—so settle the write as "re-verification pending",
                    // PRESERVE last-confirmed `git_statuses`, `git_diffs`, and `diff_revision`
                    // continuously across the re-verify wait window, raise `git_status_seq_by_cwd`
                    // to `mutation_status_seq` (rejecting any late pre-write in-flight reads), and
                    // coalesce strictly ONE post-completion `GetGitStatus` per affected cwd!
                    let prev_worktree_accepted_status_seq = mutation_repo_root
                        .as_deref()
                        .and_then(|root| {
                            state
                                .latest_git_status_by_repo_root
                                .get(root)
                                .map(|(seq, _)| *seq)
                        })
                        .unwrap_or(0);
                    let mut overlapping_status_cwds: HashMap<String, String> = HashMap::new();
                    for (req_norm_cwd, req_raw_cwd, req_seq, _) in
                        state.pending_git_status_requests.values()
                    {
                        if *req_seq < mutation_status_seq
                            && cwd_in_mutated_worktree(req_norm_cwd, &state.git_repo_root_by_cwd)
                        {
                            overlapping_status_cwds
                                .entry(req_norm_cwd.clone())
                                .or_insert_with(|| req_raw_cwd.clone());
                        }
                    }
                    let mut has_accepted_overlapping_read = mutation_dispatch_seq
                        .is_some_and(|disp_seq| prev_worktree_accepted_status_seq > disp_seq);
                    for (acc_norm_cwd, acc_raw_cwd) in accepted_during_flight_cwds {
                        if cwd_in_mutated_worktree(&acc_norm_cwd, &state.git_repo_root_by_cwd) {
                            has_accepted_overlapping_read = true;
                            overlapping_status_cwds
                                .entry(acc_norm_cwd)
                                .or_insert(acc_raw_cwd);
                        }
                    }
                    if let Some(disp_seq) = mutation_dispatch_seq {
                        if !rebound_to_other_worktree
                            && state
                                .git_status_seq_by_cwd
                                .get(&git_cwd_key)
                                .copied()
                                .unwrap_or(0)
                                > disp_seq
                        {
                            has_accepted_overlapping_read = true;
                            overlapping_status_cwds
                                .entry(git_cwd_key.clone())
                                .or_insert_with(|| cwd.clone());
                        }
                        for (cand_norm_cwd, cand_seq) in &state.git_status_seq_by_cwd {
                            if *cand_seq > disp_seq
                                && cwd_in_mutated_worktree(
                                    cand_norm_cwd,
                                    &state.git_repo_root_by_cwd,
                                )
                            {
                                has_accepted_overlapping_read = true;
                                if cand_norm_cwd == &git_cwd_key {
                                    if !rebound_to_other_worktree {
                                        overlapping_status_cwds
                                            .entry(git_cwd_key.clone())
                                            .or_insert_with(|| cwd.clone());
                                    }
                                } else if let Some(raw) = state
                                    .git_statuses
                                    .get(cand_norm_cwd)
                                    .map(|s| s.cwd.clone())
                                    .or_else(|| {
                                        state.git_diffs.iter().find_map(|((c, _, _), d)| {
                                            (c == cand_norm_cwd).then(|| d.raw_cwd.clone())
                                        })
                                    })
                                {
                                    overlapping_status_cwds
                                        .entry(cand_norm_cwd.clone())
                                        .or_insert(raw);
                                }
                            }
                        }
                    }
                    if (!overlapping_status_cwds.is_empty() || has_accepted_overlapping_read)
                        && !rebound_to_other_worktree
                    {
                        overlapping_status_cwds
                            .entry(git_cwd_key.clone())
                            .or_insert_with(|| cwd.clone());
                    }

                    if has_accepted_overlapping_read {
                        // Collect all cwds in the mutated worktree that hold cached state so every
                        // affected view enters re-verification together without losing its last
                        // confirmed status, diff body, or `diff_revision`.
                        for (existing_norm_cwd, existing_snap) in &state.git_statuses {
                            if existing_norm_cwd != &git_cwd_key
                                && cwd_in_mutated_worktree(
                                    existing_norm_cwd,
                                    &state.git_repo_root_by_cwd,
                                )
                            {
                                overlapping_status_cwds
                                    .entry(existing_norm_cwd.clone())
                                    .or_insert_with(|| existing_snap.cwd.clone());
                            }
                        }
                        for ((stored_cwd, _, _), stored_diff) in &state.git_diffs {
                            if stored_cwd != &git_cwd_key
                                && cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd)
                            {
                                overlapping_status_cwds
                                    .entry(stored_cwd.clone())
                                    .or_insert_with(|| stored_diff.raw_cwd.clone());
                            }
                        }
                        for req in state.pending_git_diff_requests.values() {
                            if req.norm_cwd != git_cwd_key
                                && cwd_in_mutated_worktree(
                                    &req.norm_cwd,
                                    &state.git_repo_root_by_cwd,
                                )
                            {
                                overlapping_status_cwds
                                    .entry(req.norm_cwd.clone())
                                    .or_insert_with(|| req.raw_cwd.clone());
                            }
                        }
                        if let Some(ref root) = mutation_repo_root
                            && let Some((prev_seq, _)) =
                                state.latest_git_status_by_repo_root.get_mut(root)
                            && *prev_seq < mutation_status_seq
                        {
                            *prev_seq = mutation_status_seq;
                        }
                        let mut reverify_sorted: Vec<(String, String)> =
                            overlapping_status_cwds.into_iter().collect();
                        reverify_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                        for (rev_norm_cwd, rev_raw_cwd) in reverify_sorted {
                            state
                                .git_status_seq_by_cwd
                                .entry(rev_norm_cwd.clone())
                                .and_modify(|s| {
                                    if *s < mutation_status_seq {
                                        *s = mutation_status_seq;
                                    }
                                })
                                .or_insert(mutation_status_seq);
                            state
                                .git_pending_mutation_reverify_by_cwd
                                .insert(rev_norm_cwd, mutation_status_seq);
                            git_statuses_to_redispatch.push(rev_raw_cwd.clone());
                            push_notify_git_cwd(rev_raw_cwd);
                        }
                        if let Some(pending) = pending_mut {
                            let _ = pending.tx.send(Ok(GitMutationAck {
                                outcome: *result,
                                status_refreshed: true,
                                origin_cwd_rebound: rebound_to_other_worktree,
                                reverify_pending: true,
                            }));
                        }
                    } else {
                        let mut affected_sibling_raw_cwds: HashMap<String, String> = HashMap::new();

                        // 1. Synchronously invalidate ALL pre-mutation in-flight diff requests across
                        //    the mutation's physical Git worktree and raise watermarks.
                        let mut invalidated_reqs: Vec<PendingGitDiffRequest> = Vec::new();
                        state.pending_git_diff_requests.retain(|_, req| {
                            if cwd_in_mutated_worktree(&req.norm_cwd, &state.git_repo_root_by_cwd) {
                                if req.norm_cwd != git_cwd_key {
                                    affected_sibling_raw_cwds
                                        .entry(req.norm_cwd.clone())
                                        .or_insert_with(|| req.raw_cwd.clone());
                                }
                                invalidated_reqs.push(req.clone());
                                false
                            } else {
                                true
                            }
                        });
                        state.next_git_diff_req_seq = state.next_git_diff_req_seq.saturating_add(1);
                        let mutation_watermark = state.next_git_diff_req_seq;
                        if !rebound_to_other_worktree {
                            if current_cwd_root.as_deref().is_some_and(|old| {
                                mutation_repo_root.as_deref().is_some_and(|new| old != new)
                            }) {
                                state
                                    .git_cwd_identity_watermark
                                    .insert(git_cwd_key.clone(), mutation_watermark);
                            }
                            if mutation_repo_root.is_some() {
                                state
                                    .git_cwd_root_set_seq
                                    .insert(git_cwd_key.clone(), mutation_watermark);
                            }
                        }
                        if let Some(ref root) = mutation_repo_root {
                            state
                                .latest_mutation_watermark_by_repo_root
                                .entry(root.clone())
                                .and_modify(|wm| {
                                    if *wm < mutation_watermark {
                                        *wm = mutation_watermark;
                                    }
                                })
                                .or_insert(mutation_watermark);
                            if let Some(status_snap) = status.as_ref() {
                                let should_update_wt = state
                                    .latest_git_status_by_repo_root
                                    .get(root)
                                    .is_none_or(|(prev_seq, _)| mutation_status_seq >= *prev_seq);
                                if should_update_wt {
                                    state.latest_git_status_by_repo_root.insert(
                                        root.clone(),
                                        (mutation_status_seq, *status_snap.clone()),
                                    );
                                }
                            }
                        }
                        for ((stored_cwd, _, _), latest_seq) in
                            state.latest_dispatched_git_diff_req_seq.iter_mut()
                        {
                            if cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd)
                                && *latest_seq < mutation_watermark
                            {
                                *latest_seq = mutation_watermark;
                            }
                        }

                        // 2. Unconditionally evict ALL cached `git_diffs` belonging to the mutation's
                        //    physical Git worktree (never touching a rebound `git_cwd_key` pointing to B).
                        let mut any_diff_evicted = false;
                        state.git_diffs.retain(|(stored_cwd, _, _), stored_diff| {
                            if cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd) {
                                any_diff_evicted = true;
                                if stored_cwd != &git_cwd_key {
                                    affected_sibling_raw_cwds
                                        .entry(stored_cwd.clone())
                                        .or_insert_with(|| stored_diff.raw_cwd.clone());
                                }
                                false
                            } else {
                                true
                            }
                        });

                        // 3. Re-dispatch invalidated in-flight requests across BOTH `Some(path)` AND
                        //    `None` (whole-repo) scopes using each cwd's latest effective status.
                        let remaining_paths_opt: Option<Vec<RemainingGitStatusPath>> =
                            status.as_ref().map(|snap| {
                                snap.files
                                    .iter()
                                    .map(|f| RemainingGitStatusPath {
                                        norm_path: normalize_git_rel_path(&f.path),
                                        staged: f.staged,
                                        is_dir_summary: f.path.ends_with('/'),
                                    })
                                    .collect()
                            });

                        let mut seen_redispatch: HashSet<(String, Option<String>, bool)> =
                            HashSet::new();
                        for req in invalidated_reqs {
                            let req_cwd_has_newer_status = state
                                .git_status_seq_by_cwd
                                .get(&req.norm_cwd)
                                .copied()
                                .unwrap_or(0)
                                > mutation_status_seq;
                            let req_entries_owned: Option<Vec<RemainingGitStatusPath>> =
                                if req_cwd_has_newer_status {
                                    state.git_statuses.get(&req.norm_cwd).map(|snap| {
                                        snap.files
                                            .iter()
                                            .map(|f| RemainingGitStatusPath {
                                                norm_path: normalize_git_rel_path(&f.path),
                                                staged: f.staged,
                                                is_dir_summary: f.path.ends_with('/'),
                                            })
                                            .collect()
                                    })
                                } else {
                                    None
                                };
                            let effective_entries =
                                req_entries_owned.as_ref().or(remaining_paths_opt.as_ref());

                            let still_present = match effective_entries {
                                Some(entries) => {
                                    if entries.is_empty() {
                                        false
                                    } else {
                                        match req.path.as_deref() {
                                            None => entries.iter().any(|e| e.staged == req.staged),
                                            Some(req_path) => {
                                                let req_prefix_opt: Option<String> = if req.norm_cwd
                                                    == git_cwd_key
                                                    && !same_worktree_prefix_rebound
                                                {
                                                    repo_prefix.clone().or_else(|| {
                                                        state
                                                            .git_repo_prefix_by_cwd
                                                            .get(&req.norm_cwd)
                                                            .cloned()
                                                    })
                                                } else {
                                                    state
                                                        .git_repo_prefix_by_cwd
                                                        .get(&req.norm_cwd)
                                                        .cloned()
                                                        .or_else(|| {
                                                            mutation_repo_root.as_deref().and_then(
                                                                |root| {
                                                                    derive_repo_prefix_from_root(
                                                                        &req.norm_cwd,
                                                                        root,
                                                                    )
                                                                },
                                                            )
                                                        })
                                                };
                                                match req_prefix_opt {
                                                    Some(ref p) => git_status_paths_match_request(
                                                        req_path,
                                                        Some(p.as_str()),
                                                        req.staged,
                                                        entries,
                                                    ),
                                                    None => entries
                                                        .iter()
                                                        .any(|e| e.staged == req.staged),
                                                }
                                            }
                                        }
                                    }
                                }
                                None => true,
                            };
                            if still_present
                                && seen_redispatch.insert((
                                    req.norm_cwd.clone(),
                                    req.path.clone(),
                                    req.staged,
                                ))
                            {
                                git_diffs_to_redispatch.push((req.raw_cwd, req.path, req.staged));
                            }
                        }

                        // 4. Refresh `git_statuses` for `git_cwd_key` (ONLY if NOT rebound away!)
                        //    AND every sibling `cwd` still in the mutation's physical worktree,
                        //    honoring completion sequence `mutation_status_seq` and coalescing ONE
                        //    fresh post-completion `GetGitStatus` for any still-in-flight
                        //    overlapping reads (keeping old UUIDs intact so late pre-write replies
                        //    are rejected on arrival).
                        let status_refreshed = if let Some(mut status_snap) = status {
                            for (existing_norm_cwd, existing_snap) in &state.git_statuses {
                                if existing_norm_cwd != &git_cwd_key
                                    && cwd_in_mutated_worktree(
                                        existing_norm_cwd,
                                        &state.git_repo_root_by_cwd,
                                    )
                                {
                                    affected_sibling_raw_cwds
                                        .entry(existing_norm_cwd.clone())
                                        .or_insert_with(|| existing_snap.cwd.clone());
                                }
                            }
                            let mut siblings_sorted: Vec<(String, String)> =
                                affected_sibling_raw_cwds.into_iter().collect();
                            siblings_sorted.sort_by(|a, b| a.0.cmp(&b.0));

                            for (sib_norm_cwd, sib_raw_cwd) in siblings_sorted {
                                let prev_sib_seq = state
                                    .git_status_seq_by_cwd
                                    .get(&sib_norm_cwd)
                                    .copied()
                                    .unwrap_or(0);
                                if mutation_status_seq >= prev_sib_seq {
                                    state
                                        .git_pending_mutation_reverify_by_cwd
                                        .remove(&sib_norm_cwd);
                                    let mut sib_snap = status_snap.clone();
                                    sib_snap.cwd = sib_raw_cwd.clone();
                                    sib_snap.repo_prefix = state
                                        .git_repo_prefix_by_cwd
                                        .get(&sib_norm_cwd)
                                        .cloned()
                                        .or_else(|| {
                                            mutation_repo_root.as_deref().and_then(|root| {
                                                derive_repo_prefix_from_root(&sib_norm_cwd, root)
                                            })
                                        });
                                    sib_snap.repo_root = mutation_repo_root.clone();
                                    if let Some(ref root) = mutation_repo_root {
                                        state
                                            .git_repo_root_by_cwd
                                            .entry(sib_norm_cwd.clone())
                                            .or_insert_with(|| root.clone());
                                    }
                                    state
                                        .git_status_seq_by_cwd
                                        .insert(sib_norm_cwd.clone(), mutation_status_seq);
                                    state.bump_git_status_revision(&sib_norm_cwd);
                                    state.git_statuses.insert(sib_norm_cwd, *sib_snap);
                                }
                                push_notify_git_cwd(sib_raw_cwd);
                            }

                            let mut cwd_status_adopted = false;
                            if !rebound_to_other_worktree {
                                let prev_cwd_seq = state
                                    .git_status_seq_by_cwd
                                    .get(&git_cwd_key)
                                    .copied()
                                    .unwrap_or(0);
                                if mutation_status_seq >= prev_cwd_seq {
                                    state
                                        .git_pending_mutation_reverify_by_cwd
                                        .remove(&git_cwd_key);
                                    if same_worktree_prefix_rebound {
                                        status_snap.repo_prefix = current_cwd_prefix.clone();
                                    }
                                    let norm_cwd = crate::sidebar::normalize_project_path(&cwd);
                                    state.git_repos_by_cwd.insert(
                                        norm_cwd.clone(),
                                        GitReposInspectionView {
                                            path: norm_cwd,
                                            is_git_repo: status_snap.is_git_repo,
                                            git_branch: status_snap.branch.clone(),
                                            nested_git_repos: status_snap.nested_git_repos.clone(),
                                        },
                                    );
                                    state
                                        .git_status_seq_by_cwd
                                        .insert(git_cwd_key.clone(), mutation_status_seq);
                                    state.bump_git_status_revision(&git_cwd_key);
                                    state.git_statuses.insert(git_cwd_key.clone(), *status_snap);
                                    cwd_status_adopted = true;
                                }
                                push_notify_git_cwd(cwd);
                            }
                            let mut overlap_sorted: Vec<(String, String)> =
                                overlapping_status_cwds.into_iter().collect();
                            overlap_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                            for (_, overlap_raw_cwd) in overlap_sorted {
                                git_statuses_to_redispatch.push(overlap_raw_cwd);
                            }
                            if rebound_to_other_worktree {
                                true
                            } else {
                                cwd_status_adopted
                            }
                        } else {
                            // Even when a legacy mutation returns `status: None`, advance status seq
                            // watermark so pre-write overlapping `GetGitStatus` replies are rejected.
                            if !rebound_to_other_worktree {
                                state
                                    .git_status_seq_by_cwd
                                    .entry(git_cwd_key.clone())
                                    .and_modify(|s| {
                                        if *s < mutation_status_seq {
                                            *s = mutation_status_seq;
                                        }
                                    })
                                    .or_insert(mutation_status_seq);
                                if any_diff_evicted {
                                    push_notify_git_cwd(cwd);
                                }
                            }
                            let mut siblings_sorted: Vec<(String, String)> =
                                affected_sibling_raw_cwds.into_iter().collect();
                            siblings_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                            for (sib_norm_cwd, sib_raw_cwd) in siblings_sorted {
                                state
                                    .git_status_seq_by_cwd
                                    .entry(sib_norm_cwd)
                                    .and_modify(|s| {
                                        if *s < mutation_status_seq {
                                            *s = mutation_status_seq;
                                        }
                                    })
                                    .or_insert(mutation_status_seq);
                                push_notify_git_cwd(sib_raw_cwd);
                            }
                            let mut overlap_sorted: Vec<(String, String)> =
                                overlapping_status_cwds.into_iter().collect();
                            overlap_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                            for (overlap_norm_cwd, overlap_raw_cwd) in overlap_sorted {
                                if overlap_norm_cwd != git_cwd_key {
                                    git_statuses_to_redispatch.push(overlap_raw_cwd);
                                }
                            }
                            false
                        };
                        if let Some(pending) = pending_mut {
                            let _ = pending.tx.send(Ok(GitMutationAck {
                                outcome: *result,
                                status_refreshed,
                                origin_cwd_rebound: rebound_to_other_worktree,
                                reverify_pending: false,
                            }));
                        }
                    }
                }
                WireMessage::GitCollabResponse {
                    request_id,
                    payload,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || payload);
                }
                WireMessage::WorkspaceFilesResponse { cwd, files, .. } => {
                    state.workspace_files.insert(cwd.clone(), files);
                    push_notify_git_cwd(cwd);
                }
                WireMessage::WorkspaceSymbolsResponse {
                    request_id,
                    symbols,
                    truncated,
                    ..
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || (symbols, truncated));
                }
                WireMessage::SearchMessagesResult { request_id, hits } => {
                    state.pending_rpcs.resolve_with(request_id, || hits);
                }
                WireMessage::WorkspaceFileContentResponse(resp) => {
                    let orbit_protocol::WorkspaceFileContentResponsePayload {
                        request_id,
                        resolved_path,
                        content_kind,
                        mime_type,
                        content,
                        size_bytes,
                        truncated,
                        etag,
                        mtime_unix_ms,
                        writable,
                        line_ending,
                        offset_bytes,
                        next_offset_bytes,
                        etag_mismatch,
                        ..
                    } = *resp;
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || RawFileReadResponse {
                            resolved_path,
                            content_kind,
                            mime_type,
                            content,
                            size_bytes,
                            truncated,
                            etag,
                            mtime_unix_ms,
                            writable,
                            line_ending,
                            offset_bytes,
                            next_offset_bytes,
                            etag_mismatch,
                        });
                }
                WireMessage::WorkspaceFileWritten {
                    request_id,
                    cwd,
                    path,
                    etag,
                    size_bytes,
                    mtime_unix_ms,
                    conflict,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || WorkspaceFileWriteResultView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            path,
                            etag,
                            size_bytes,
                            mtime_unix_ms,
                            conflict: conflict.map(|c| *c),
                        });
                }
                WireMessage::WorkspaceEntryMutated {
                    request_id,
                    cwd,
                    path,
                    new_path,
                    action,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || {
                        WorkspaceEntryMutationResultView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            path,
                            new_path,
                            action,
                        }
                    });
                }
                WireMessage::InstructionFilesSnapshot {
                    request_id,
                    cwd,
                    files,
                    total_tokens,
                    merged_preview,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || InstructionFilesSnapshotView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            files,
                            total_tokens,
                            merged_preview,
                        });
                }
                WireMessage::InstructionFileContentResponse {
                    request_id,
                    cwd,
                    path,
                    content,
                    etag,
                    exists,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || InstructionFileContentView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            path,
                            content,
                            etag,
                            exists,
                        });
                }
                WireMessage::InstructionFileSavedResponse {
                    request_id,
                    cwd,
                    path,
                    etag,
                    size_bytes,
                    approx_tokens,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || InstructionFileSavedView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            path,
                            etag,
                            size_bytes,
                            approx_tokens,
                        });
                }
                WireMessage::PathRulesSnapshot {
                    request_id,
                    cwd,
                    rules,
                    total_always_tokens,
                    token_budget_warning,
                } => {
                    if !state.path_rules_by_cwd.contains_key(&cwd)
                        && state.path_rules_by_cwd.len() >= 24
                        && let Some(evict_key) = state.path_rules_by_cwd.keys().next().cloned()
                    {
                        state.path_rules_by_cwd.remove(&evict_key);
                    }
                    state.path_rules_by_cwd.insert(cwd.clone(), rules.clone());
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || PathRulesSnapshotView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            rules,
                            total_always_tokens,
                            token_budget_warning,
                        });
                }
                WireMessage::MatchedPathRulesResponse {
                    request_id,
                    cwd,
                    matched,
                    injected_markdown,
                    total_tokens,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || MatchedPathRulesView {
                            host_id: state.profile.host_id.clone(),
                            cwd,
                            matched,
                            injected_markdown,
                            total_tokens,
                        });
                }
                WireMessage::LspServersSnapshot {
                    request_id,
                    servers,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || servers);
                }
                WireMessage::LspSymbolsResponse {
                    request_id,
                    symbols,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || symbols);
                }
                WireMessage::LspDiagnosticsResponse {
                    request_id,
                    diagnostics,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || diagnostics);
                }
                WireMessage::LspLocationsResponse {
                    request_id,
                    locations,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || locations);
                }
                WireMessage::LspHoverResponse {
                    request_id, hover, ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || hover);
                }
                WireMessage::LspReferencesResponse {
                    request_id,
                    references,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || references);
                }
                WireMessage::LspCompletionResponse {
                    request_id, items, ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || items);
                }
                WireMessage::LspCodeActionResponse {
                    request_id,
                    actions,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || actions);
                }
                WireMessage::LspWorkspaceEditResponse {
                    request_id, result, ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || result);
                }
                WireMessage::UsageInsightsResponse {
                    request_id,
                    snapshot,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || snapshot);
                }
                WireMessage::TaskRoutingPolicySnapshot {
                    request_id,
                    policy,
                    effective_routes,
                    ready_provider_count,
                    distinct_family_count,
                } => {
                    state.background_routing_account_reqs.remove(&request_id);
                    let snap = TaskRoutingPolicySnapshotView {
                        policy: policy.clone(),
                        effective_routes: effective_routes.clone(),
                        ready_provider_count,
                        distinct_family_count,
                    };
                    state.task_routing_policy = Some(policy);
                    state.effective_task_routes = effective_routes;
                    state.routing_ready_provider_count = ready_provider_count;
                    state.routing_distinct_family_count = distinct_family_count;
                    notify_host = true;
                    state.pending_rpcs.resolve_with(request_id, || snap);
                }
                WireMessage::TaskRouteResolved {
                    request_id,
                    decision,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || decision);
                }
                WireMessage::QaVerificationSnapshot {
                    request_id,
                    agent_id,
                    verdict,
                } => {
                    if let Some(ref v) = verdict {
                        state.qa_verdicts_by_agent.insert(agent_id, *v.clone());
                    } else {
                        state.qa_verdicts_by_agent.remove(&agent_id);
                    }
                    notify_host = true;
                    if let Some(req_id) = request_id {
                        state.pending_rpcs.resolve_with(req_id, || verdict);
                    }
                }
                WireMessage::AccountSlotsSnapshot {
                    request_id,
                    slots,
                    capabilities,
                    policy,
                    active_failovers,
                } => {
                    if let Some(req_id) = request_id {
                        state.background_routing_account_reqs.remove(&req_id);
                    }
                    let snap = AccountSlotsSnapshotView {
                        slots: slots.clone(),
                        capabilities: capabilities.clone(),
                        policy: policy.clone(),
                        active_failovers: active_failovers.clone(),
                    };
                    state.account_slots = slots;
                    state.account_capabilities = capabilities;
                    state.account_failover_policy = policy;
                    state.active_failovers = active_failovers;
                    notify_host = true;
                    if let Some(req_id) = request_id {
                        state.pending_rpcs.resolve_with(req_id, || snap);
                    }
                }
                WireMessage::AccountSlotCreated {
                    request_id,
                    slot,
                    login_command,
                    login_hint,
                } => {
                    state
                        .account_slots
                        .retain(|s| !(s.provider == slot.provider && s.slot_id == slot.slot_id));
                    state.account_slots.push(*slot.clone());
                    notify_host = true;
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || AccountSlotCreatedView {
                            slot: *slot,
                            login_command,
                            login_hint,
                        });
                }
                WireMessage::ConversationAccountSwitched {
                    request_id,
                    agent_id,
                    from_slot_id,
                    to_slot_id,
                    generation,
                    transfer_tier,
                    state: fstate,
                } => {
                    state
                        .active_failovers
                        .retain(|f| f.agent_id != fstate.agent_id);
                    if fstate.status != ConversationFailoverStatus::Idle {
                        state.active_failovers.push(*fstate.clone());
                    }
                    notify_host = true;
                    state.pending_rpcs.resolve_with(request_id, || {
                        ConversationAccountSwitchedView {
                            agent_id,
                            from_slot_id,
                            to_slot_id,
                            generation,
                            transfer_tier,
                            state: *fstate,
                        }
                    });
                }
                WireMessage::ConversationFailoverUpdated {
                    request_id,
                    state: fstate,
                } => {
                    state
                        .active_failovers
                        .retain(|f| f.agent_id != fstate.agent_id);
                    if fstate.status != ConversationFailoverStatus::Idle {
                        state.active_failovers.push(*fstate.clone());
                    }
                    notify_host = true;
                    if let Some(req_id) = request_id {
                        state.pending_rpcs.resolve_with(req_id, || fstate);
                    }
                }
                WireMessage::ContextOccupancyResponse {
                    request_id,
                    breakdown,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || breakdown);
                }
                WireMessage::ControlOperationStatus { request_id, status } => {
                    state.pending_rpcs.resolve_with(request_id, || status);
                }
                WireMessage::LifecycleHooksSnapshot {
                    request_id,
                    hooks,
                    recent_executions,
                    project_hooks_trusted,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || LifecycleHooksSnapshotView {
                            hooks,
                            recent_executions,
                            project_hooks_trusted,
                        });
                }
                WireMessage::HookTestResultResponse { request_id, record } => {
                    state.pending_rpcs.resolve_with(request_id, || record);
                }
                WireMessage::EventTriggersSnapshot {
                    request_id,
                    triggers,
                    recent_deliveries,
                    base_webhook_url,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || EventTriggersSnapshotView {
                            triggers,
                            recent_deliveries,
                            base_webhook_url,
                        });
                }
                WireMessage::EventTriggerTestResponse {
                    request_id,
                    delivery,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || delivery);
                }
                WireMessage::ConditionalTimerCreated { request_id, timer } => {
                    upsert_conditional_timer_record(&mut state.conditional_timers, *timer.clone());
                    state.pending_rpcs.resolve_with(request_id, || timer);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::ConditionalTimersSnapshot { request_id, timers } => {
                    if state.background_timer_list_reqs.remove(&request_id) {
                        state.conditional_timers = timers.clone();
                        notify_fleet = true;
                        notify_host = true;
                    }
                    state.pending_rpcs.resolve_with(request_id, || timers);
                }
                WireMessage::ConditionalTimerUpdated { request_id, timer } => {
                    upsert_conditional_timer_record(&mut state.conditional_timers, *timer.clone());
                    state.pending_rpcs.resolve_with(request_id, || timer);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::ConditionalTimerEvent { timer } => {
                    upsert_conditional_timer_record(&mut state.conditional_timers, *timer);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::FimConfigState { request_id, config } => {
                    state.pending_rpcs.resolve_with(request_id, || config);
                }
                WireMessage::InlineEditPrediction {
                    request_id,
                    completion,
                    latency_ms,
                    source,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || InlineEditResult {
                            request_id,
                            completion,
                            latency_ms,
                            source,
                        });
                }
                WireMessage::PrPatrolCompleted { request_id, report } => {
                    state.pending_rpcs.resolve_with(request_id, || report);
                }
                WireMessage::GuardianConfigSnapshot {
                    request_id,
                    config,
                    recent_audits,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || GuardianConfigSnapshotView {
                            config,
                            recent_audits,
                        });
                }
                WireMessage::PermissionRulesSnapshot { request_id, rules } => {
                    state.pending_rpcs.resolve_with(request_id, || rules);
                }
                WireMessage::PermissionRuleUpdated { request_id, rule } => {
                    state.pending_rpcs.resolve_with(request_id, || rule);
                }
                WireMessage::PermissionRuleDeleted {
                    request_id,
                    deleted,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || deleted);
                }
                WireMessage::PermissionsBatchResolved {
                    request_id,
                    resolved_count,
                    skipped_count,
                    skipped_reasons,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || ResolvePermissionsBatchResult {
                            resolved_count,
                            skipped_count,
                            skipped_reasons,
                        });
                }
                WireMessage::ImChannelsSnapshot {
                    request_id,
                    channels,
                    bindings,
                    base_webhook_url,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || ImChannelsSnapshotView {
                            channels,
                            bindings,
                            base_webhook_url,
                        });
                }
                WireMessage::ImChannelTestResponse {
                    request_id,
                    ok,
                    detail,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || ImChannelTestResultView { ok, detail });
                }
                WireMessage::PersonalRouterStatusSnapshot { request_id, status } => {
                    state.pending_rpcs.resolve_with(request_id, || status);
                }
                WireMessage::RouterCapabilitiesResponse {
                    request_id,
                    capabilities,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || capabilities);
                }
                WireMessage::FleetRouterHostsSnapshot { request_id, hosts } => {
                    state.pending_rpcs.resolve_with(request_id, || hosts);
                }
                WireMessage::HermesBridgeConfigResponse { request_id, bundle } => {
                    state.pending_rpcs.resolve_with(request_id, || bundle);
                }
                WireMessage::PushDevicesSnapshot {
                    request_id,
                    devices,
                    preferences,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || PushDevicesSnapshotView {
                            devices,
                            preferences,
                        });
                }
                WireMessage::PushTestResponse {
                    request_id,
                    attempted,
                    delivered,
                    detail,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || PushTestResultView {
                            attempted,
                            delivered,
                            detail,
                        });
                }
                WireMessage::GoalRunsSnapshot { request_id, goals } => {
                    if !state
                        .pending_rpcs
                        .resolve_with(request_id, || goals.clone())
                    {
                        state.goal_runs = goals;
                        notify_fleet = true;
                        notify_host = true;
                    }
                }
                WireMessage::GoalRunUpdated { request_id, goal } => {
                    upsert_cached_goal(&mut state.goal_runs, *goal.clone());
                    state.pending_rpcs.resolve_with(request_id, || goal);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::GoalRunEvent { goal } => {
                    upsert_cached_goal(&mut state.goal_runs, *goal);
                    notify_fleet = true;
                    notify_host = true;
                }
                WireMessage::MonitorWatchesSnapshot {
                    request_id,
                    monitors,
                } => {
                    if !state
                        .pending_rpcs
                        .resolve_with(request_id, || monitors.clone())
                    {
                        state.monitor_watches = monitors;
                        notify_host = true;
                    }
                }
                WireMessage::MonitorWatchUpdated {
                    request_id,
                    monitor,
                } => {
                    upsert_cached_monitor(&mut state.monitor_watches, *monitor.clone());
                    state.pending_rpcs.resolve_with(request_id, || monitor);
                    notify_host = true;
                }
                WireMessage::MonitorWatchEvent { monitor } => {
                    upsert_cached_monitor(&mut state.monitor_watches, *monitor);
                    notify_host = true;
                }
                WireMessage::BrowserSessionsSnapshot {
                    request_id,
                    sessions,
                    policy,
                    chrome_binary,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || BrowserSessionsSnapshotView {
                            host_id: host_id.to_string(),
                            sessions,
                            policy,
                            chrome_binary,
                        });
                }
                WireMessage::BrowserSessionUpdated {
                    request_id,
                    session,
                } => {
                    state.pending_rpcs.resolve_with(request_id, || session);
                }
                WireMessage::BrowserActionResponse {
                    request_id,
                    session,
                    elements,
                    screenshot_base64,
                    text_excerpt,
                    captcha_detected,
                    picked_element,
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || BrowserActionResponseView {
                            host_id: host_id.to_string(),
                            session: *session,
                            elements,
                            screenshot_base64,
                            text_excerpt,
                            captcha_detected,
                            picked_element: picked_element.map(|p| *p),
                        });
                }
                WireMessage::PreviewTunnelOpened {
                    request_id,
                    target_port,
                    ..
                } => {
                    state.pending_rpcs.resolve_with(request_id, || target_port);
                }
                WireMessage::PreviewTunnelData {
                    tunnel_id,
                    payload_b64,
                } => {
                    if let Err(reason) = enqueue_client_preview_tunnel_data(
                        &mut state.active_preview_tunnels,
                        tunnel_id,
                        &payload_b64,
                    ) && let Some(handle) = state.session.clone()
                    {
                        preview_tunnels_to_close.push((handle, tunnel_id, reason));
                    }
                }
                WireMessage::PreviewTunnelClose { tunnel_id, .. } => {
                    state.active_preview_tunnels.remove(&tunnel_id);
                }
                WireMessage::WorkflowRunsSnapshot { request_id, runs } => {
                    if !state.pending_rpcs.resolve_with(request_id, || runs.clone()) {
                        state.workflow_runs = runs;
                        notify_host = true;
                    }
                }
                WireMessage::WorkflowRunUpdated { request_id, run } => {
                    upsert_cached_workflow_run(&mut state.workflow_runs, *run.clone());
                    state.pending_rpcs.resolve_with(request_id, || run);
                    notify_host = true;
                }
                WireMessage::WorkflowRunEvent { run } => {
                    upsert_cached_workflow_run(&mut state.workflow_runs, *run);
                    notify_host = true;
                }
                WireMessage::SideQuestionEvent {
                    request_id,
                    scope_key,
                    side_thread_id,
                    entry_id,
                    event,
                } => {
                    let req_id_str = request_id.to_string();
                    match *event {
                        orbit_protocol::SideQuestionEventPayload::SessionMeta {
                            strategy,
                            synced_parent_seq,
                            parent_latest_seq,
                            cache_eligible,
                            effective_provider,
                            effective_acp_agent_id,
                            effective_model,
                            warm_reused,
                        } => {
                            if let Some(st) = state.pending_side_questions.get(&request_id) {
                                let _ = st.tx.send(SideQuestionStreamEvent::SessionMeta {
                                    request_id: req_id_str,
                                    scope_key,
                                    side_thread_id,
                                    entry_id,
                                    strategy,
                                    synced_parent_seq,
                                    parent_latest_seq,
                                    cache_eligible,
                                    effective_provider,
                                    effective_acp_agent_id,
                                    effective_model,
                                    warm_reused,
                                });
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::ThinkingDelta { text_delta } => {
                            if let Some(st) = state.pending_side_questions.get(&request_id) {
                                let _ = st.tx.send(SideQuestionStreamEvent::ThinkingDelta {
                                    request_id: req_id_str,
                                    text_delta,
                                });
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::StepStarted { step } => {
                            if let Some(st) = state.pending_side_questions.get(&request_id) {
                                let _ = st.tx.send(SideQuestionStreamEvent::StepStarted {
                                    request_id: req_id_str,
                                    step,
                                });
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::StepUpdated { step } => {
                            if let Some(st) = state.pending_side_questions.get(&request_id) {
                                let _ = st.tx.send(SideQuestionStreamEvent::StepUpdated {
                                    request_id: req_id_str,
                                    step,
                                });
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::WriteBlocked { notice } => {
                            if let Some(st) = state.pending_side_questions.get(&request_id) {
                                let _ = st.tx.send(SideQuestionStreamEvent::WriteBlocked {
                                    request_id: req_id_str,
                                    notice,
                                });
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::TextDelta { text_delta } => {
                            if let Some(st) = state.pending_side_questions.get_mut(&request_id) {
                                st.push_text_delta(&req_id_str, text_delta);
                            }
                        }
                        orbit_protocol::SideQuestionEventPayload::Done {
                            full_text,
                            error,
                            cancelled,
                            usage,
                        } => {
                            if let Some(st) = state.pending_side_questions.remove(&request_id) {
                                st.finish(&req_id_str, full_text, error, cancelled, usage);
                            }
                        }
                    }
                }
                WireMessage::SideQuestionDelta {
                    request_id,
                    text_delta,
                } => {
                    if let Some(st) = state.pending_side_questions.get_mut(&request_id) {
                        st.push_text_delta(&request_id.to_string(), text_delta);
                    }
                }
                WireMessage::SideQuestionDone {
                    request_id,
                    full_text,
                    error,
                } => {
                    if let Some(st) = state.pending_side_questions.remove(&request_id) {
                        st.finish(&request_id.to_string(), full_text, error, false, None);
                    }
                }
                WireMessage::TerminalsSnapshot { terminals, .. } => {
                    state.terminals = terminals;
                    notify_host = true;
                }
                WireMessage::TerminalAttached {
                    request_id,
                    terminal,
                    slot,
                } => {
                    if !state
                        .pending_rpcs
                        .resolve_with(request_id, || terminal.terminal_id.clone())
                    {
                        let slot = slot.max(1);
                        let tid = terminal.terminal_id.clone();
                        let (should_bind_slot, matched_create_slot, was_silent) = if let Some((
                            expected_slot,
                            bind_gen,
                        )) =
                            state.pending_slot_create_by_req.remove(&request_id)
                        {
                            let active_matches = state
                                .pending_slot_create_by_slot
                                .get(&expected_slot)
                                .is_some_and(|e| {
                                    e.request_id == request_id && e.bind_gen == bind_gen
                                });
                            if !active_matches {
                                // Superseded by a newer `CreateTerminal` on this slot: never
                                // bind or flush the newer generation's buffered frames.
                                (false, None, false)
                            } else {
                                let entry = state
                                    .pending_slot_create_by_slot
                                    .get(&expected_slot)
                                    .cloned();
                                if let Some(mut entry) = entry {
                                    let id_matches = entry
                                        .expected_terminal_id
                                        .as_deref()
                                        .is_none_or(|exp_tid| exp_tid == tid.as_str());
                                    if entry.explicit_slot && slot != expected_slot {
                                        // R3-P0 & R4-P0: Legacy daemon ignored requested_slot and
                                        // auto-picked a temporary slot (`slot != expected_slot`).
                                        // 1) Immediately suppress and clear that unclaimed temp slot
                                        //    so it can NEVER view or write to `tid`'s shell.
                                        state
                                            .suppressed_legacy_temp_slots
                                            .insert(slot, tid.clone());
                                        state.slot_terminal_ids.remove(&slot);
                                        state.rebinding_drop_slots.remove(&slot);
                                        state.slot_attach_dispatched_gen.remove(&slot);
                                        state.slot_confirmed_gen.remove(&slot);
                                        state.pending_slot_frames.remove(&slot);
                                        state.pending_slot_raw_history.remove(&slot);
                                        state.emulator_slot_mut(slot).clear();

                                        // 2) Keep the barrier on `expected_slot` active and rebind
                                        //    `tid` onto `expected_slot` via explicit `AttachTerminal`.
                                        if entry.rebind_attempts == 0 && id_matches {
                                            let rebind_req_id = Uuid::new_v4();
                                            entry.request_id = rebind_req_id;
                                            entry.expected_terminal_id = Some(tid.clone());
                                            entry.rebind_attempts = 1;
                                            state
                                                .pending_slot_create_by_slot
                                                .insert(expected_slot, entry);
                                            state
                                                .pending_slot_create_by_req
                                                .insert(rebind_req_id, (expected_slot, bind_gen));
                                            state.emulator_slot_mut(expected_slot).clear();
                                            rebind_terminal_attach =
                                                Some((rebind_req_id, tid.clone(), expected_slot));
                                        } else {
                                            // Rebind failed to land on requested_slot: abort
                                            // cleanly, drop buffered input, and block slot so
                                            // nothing ever leaks into the old shell.
                                            state
                                                .pending_slot_create_by_slot
                                                .remove(&expected_slot);
                                            state.pending_slot_frames.remove(&expected_slot);
                                            state.blocked_terminal_slots.insert(expected_slot);
                                            state.last_error = Some(format!(
                                                "terminal slot rebind mismatch: requested slot {expected_slot}, daemon attached slot {slot}"
                                            ));
                                        }
                                        (false, None, false)
                                    } else if !id_matches {
                                        state.pending_slot_create_by_slot.remove(&expected_slot);
                                        state.pending_slot_frames.remove(&expected_slot);
                                        state.blocked_terminal_slots.insert(expected_slot);
                                        state.last_error = Some(
                                            "terminal slot rebind returned unexpected terminal_id"
                                                .to_string(),
                                        );
                                        (false, None, false)
                                    } else {
                                        state.pending_slot_create_by_slot.remove(&expected_slot);
                                        (true, Some(expected_slot), false)
                                    }
                                } else {
                                    (false, None, false)
                                }
                            }
                        } else if let Some((expected_slot, attach_gen)) =
                            state.pending_slot_attach_by_req.remove(&request_id)
                        {
                            // R4-P1-1: Positive in-flight correlation for explicit/reconnect
                            // `AttachTerminal` requests.
                            let active_entry = state
                                .pending_slot_attach_by_slot
                                .get(&expected_slot)
                                .cloned();
                            if let Some(entry) = active_entry
                                && entry.request_id == request_id
                                && entry.attach_gen == attach_gen
                            {
                                state.pending_slot_attach_by_slot.remove(&expected_slot);
                                if state.rebinding_drop_slots.get(&expected_slot)
                                    == Some(&request_id)
                                {
                                    state.rebinding_drop_slots.remove(&expected_slot);
                                }
                                if slot == expected_slot && entry.terminal_id == tid {
                                    (true, None, entry.silent)
                                } else {
                                    state.slot_terminal_ids.remove(&expected_slot);
                                    state.pending_slot_frames.remove(&expected_slot);
                                    state.blocked_terminal_slots.insert(expected_slot);
                                    state.last_error = Some(format!(
                                        "terminal slot attach mismatch: requested slot {expected_slot} ({}), daemon attached slot {slot} ({tid})",
                                        entry.terminal_id
                                    ));
                                    (false, None, false)
                                }
                            } else {
                                (false, None, false)
                            }
                        } else if request_id.is_nil() {
                            // Unsolicited server attach broadcast (no request_id): allow only
                            // when the target slot has no active barrier, block, or temp-slot
                            // suppression.
                            let allowed = !state.pending_slot_create_by_slot.contains_key(&slot)
                                && !state.pending_slot_attach_by_slot.contains_key(&slot)
                                && !state.blocked_terminal_slots.contains(&slot)
                                && !state.suppressed_legacy_temp_slots.contains_key(&slot);
                            (allowed, None, false)
                        } else {
                            // R4-P1-1: Non-nil `request_id` did NOT match any active in-flight
                            // create/rebind/attach/upgrade request. Treat as stale/superseded
                            // in O(1) without any bounded lossy blacklist!
                            (false, None, false)
                        };

                        if should_bind_slot {
                            state.suppressed_legacy_temp_slots.remove(&slot);
                            state.blocked_terminal_slots.remove(&slot);
                            if let Some(expected_slot) = matched_create_slot {
                                state.suppressed_legacy_temp_slots.remove(&expected_slot);
                                state.blocked_terminal_slots.remove(&expected_slot);
                            }
                            state.slot_terminal_ids.insert(slot, tid.clone());
                            state
                                .slot_attach_dispatched_gen
                                .insert(slot, state.session_gen);
                            state.slot_confirmed_gen.insert(slot, state.session_gen);
                            let _ = state.emulator_slot_mut(slot);
                            if let Some(pending_raw) = state.pending_slot_raw_history.remove(&slot)
                            {
                                let resync_bytes = state
                                    .terminal_emulators
                                    .get(&slot)
                                    .map(TerminalGridEmulator::render_resync_bytes)
                                    .unwrap_or_else(|| TERMINAL_RESYNC_RESET_SEQ.to_vec());
                                let hist =
                                    state.terminal_raw_history.entry(tid.clone()).or_default();
                                append_terminal_history_or_resync(
                                    hist,
                                    &pending_raw,
                                    MAX_TERMINAL_RAW_HISTORY_BYTES,
                                    || resync_bytes.clone(),
                                );
                                self.dispatch_terminal_binary_bytes(
                                    host_id,
                                    slot,
                                    Some(tid.as_str()),
                                    &pending_raw,
                                    || resync_bytes.clone(),
                                );
                            }
                            let drain_slot = matched_create_slot.unwrap_or(slot);
                            if let Some(mut pending_frames) =
                                state.pending_slot_frames.remove(&drain_slot)
                                && !pending_frames.is_empty()
                                && let Some(handle) = state.session.clone()
                            {
                                if drain_slot != slot {
                                    for frame in &mut pending_frames {
                                        match frame {
                                            TerminalBinaryFrame::Input { slot: s, .. }
                                            | TerminalBinaryFrame::Resize { slot: s, .. }
                                            | TerminalBinaryFrame::Output { slot: s, .. }
                                            | TerminalBinaryFrame::Snapshot { slot: s, .. } => {
                                                *s = slot;
                                            }
                                        }
                                    }
                                }
                                flush_terminal_frames = Some((handle, pending_frames));
                            }
                            if !was_silent || state.active_terminal_id.is_none() {
                                state.active_terminal_id = Some(tid);
                                state.active_terminal_slot = slot;
                            }
                        }
                        state
                            .terminals
                            .retain(|t| t.terminal_id != terminal.terminal_id);
                        state.terminals.insert(0, terminal);
                        notify_host = true;
                    }
                }
                WireMessage::QuotaReport { snapshots, .. } => {
                    state.quotas = snapshots;
                    notify_host = true;
                }
                WireMessage::ProviderModelsSnapshot { catalogs, .. } => {
                    state.provider_catalogs = catalogs;
                    notify_host = true;
                }
                WireMessage::Ack { request_id } => {
                    state.agent_req_by_req_id.remove(&request_id);
                    state
                        .pending_config_guards
                        .retain(|_, g| g.req_id != request_id);
                    clear_pending_queue_op_by_req(state, request_id, false);
                    state.pending_rpcs.resolve::<()>(request_id, ());
                }
                WireMessage::AttachmentStaged {
                    request_id,
                    completed,
                    path,
                    filename,
                    size_bytes,
                    ..
                } => {
                    state
                        .pending_rpcs
                        .resolve_with(request_id, || AttachmentStageAck {
                            completed,
                            path,
                            filename,
                            size_bytes,
                        });
                }
                WireMessage::RpcError {
                    request_id,
                    code,
                    message,
                } => {
                    if let Some(req_id) = request_id
                        && let Some(failed_agent_id) =
                            state.pending_timeline_before_requests.remove(&req_id)
                    {
                        state.timeline_loading_older.remove(&failed_agent_id);
                        push_notify_timeline(failed_agent_id);
                    }
                    if let Some(req_id) = request_id
                        && let Some((
                            failed_norm_cwd,
                            failed_raw_cwd,
                            failed_seq,
                            failed_orig_epoch,
                        )) = state.pending_git_status_requests.remove(&req_id)
                    {
                        // R22-P1-1: If a pre-identity `GetGitStatus` failed with `RpcError` after
                        // a diff reply already established `(repo_root, repo_prefix)` (so
                        // `git_statuses[cwd]` is still `None`), dispatch ONE post-identity
                        // verification `GetGitStatus` (`seq > wm`, `orig_epoch == cur_epoch`) so
                        // cold/hot links converge without stranding (bounded: if that post-identity
                        // query also errors, `was_pre_identity_query` is false -> 0 retry loop).
                        let cur_epoch = state
                            .git_cwd_identity_epoch
                            .get(&failed_norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let id_status_wm = state
                            .git_cwd_identity_status_watermark
                            .get(&failed_norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let was_pre_identity_query =
                            failed_seq <= id_status_wm || failed_orig_epoch < cur_epoch;
                        if was_pre_identity_query
                            && !state.git_statuses.contains_key(&failed_norm_cwd)
                            && (state.git_repo_root_by_cwd.contains_key(&failed_norm_cwd)
                                || state.git_repo_prefix_by_cwd.contains_key(&failed_norm_cwd))
                        {
                            let has_verification_in_flight = state
                                .pending_git_status_requests
                                .values()
                                .any(|(req_norm_cwd, _, req_seq, orig_epoch)| {
                                    req_norm_cwd == &failed_norm_cwd
                                        && *req_seq > id_status_wm
                                        && *orig_epoch >= cur_epoch
                                });
                            if !has_verification_in_flight {
                                git_statuses_to_redispatch.push(failed_raw_cwd.clone());
                            }
                        }
                        // R22-P1-2: If a post-mutation re-verification `GetGitStatus` failed and
                        // no other post-reverify status is in flight, clear the pending reverify
                        // marker so `status_reverify_pending` does not stay stuck `true`.
                        if let Some(&reverify_wm) = state
                            .git_pending_mutation_reverify_by_cwd
                            .get(&failed_norm_cwd)
                            && failed_seq > reverify_wm
                        {
                            let has_other_reverify_in_flight = state
                                .pending_git_status_requests
                                .values()
                                .any(|(req_norm_cwd, _, req_seq, _)| {
                                    req_norm_cwd == &failed_norm_cwd && *req_seq > reverify_wm
                                });
                            if !has_other_reverify_in_flight {
                                state
                                    .git_pending_mutation_reverify_by_cwd
                                    .remove(&failed_norm_cwd);
                                push_notify_git_cwd(failed_raw_cwd);
                            }
                        }
                    }
                    if let Some(req_id) = request_id
                        && let Some(failed_diff_req) =
                            state.pending_git_diff_requests.remove(&req_id)
                    {
                        // R19-P1-4 / R20-P1-5: Settle failed `GetGitDiff` requests by UUID so
                        // `diff_in_flight` clears cleanly (while preserving any newer UUID on the
                        // same slot). Advance `last_git_diff_error_revision` for non-superseded
                        // requests so visible Review tabs can register recovery decoupled from
                        // UI timers and prior non-zero `diff_revision`.
                        let slot_key = (
                            failed_diff_req.norm_cwd.clone(),
                            failed_diff_req.path.clone(),
                            failed_diff_req.staged,
                        );
                        let latest_dispatched = state
                            .latest_dispatched_git_diff_req_seq
                            .get(&slot_key)
                            .copied()
                            .unwrap_or(0);
                        let cwd_identity_wm = state
                            .git_cwd_identity_watermark
                            .get(&failed_diff_req.norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        if failed_diff_req.req_seq >= latest_dispatched
                            && failed_diff_req.req_seq >= cwd_identity_wm
                        {
                            state.git_diff_error_revision_counter =
                                state.git_diff_error_revision_counter.saturating_add(1);
                            let err_rev = state.git_diff_error_revision_counter;
                            let error_status_rev = state
                                .git_status_revision_by_cwd
                                .get(&failed_diff_req.norm_cwd)
                                .copied()
                                .unwrap_or(0);
                            state
                                .last_git_diff_error_revision
                                .insert(slot_key, (err_rev, error_status_rev));
                        }
                        push_notify_git_cwd(failed_diff_req.raw_cwd);
                    }
                    if let Some(req_id) = request_id
                        && let Some((failed_slot, failed_gen)) =
                            state.pending_slot_create_by_req.remove(&req_id)
                        && state
                            .pending_slot_create_by_slot
                            .get(&failed_slot)
                            .is_some_and(|e| e.request_id == req_id && e.bind_gen == failed_gen)
                    {
                        state.pending_slot_create_by_slot.remove(&failed_slot);
                        state.pending_slot_frames.remove(&failed_slot);
                        state.blocked_terminal_slots.insert(failed_slot);
                        state.last_error = Some(format!("[{code}] {message}"));
                        notify_host = true;
                    }
                    if let Some(req_id) = request_id
                        && let Some((failed_slot, failed_gen)) =
                            state.pending_slot_attach_by_req.remove(&req_id)
                        && state
                            .pending_slot_attach_by_slot
                            .get(&failed_slot)
                            .is_some_and(|e| e.request_id == req_id && e.attach_gen == failed_gen)
                    {
                        state.pending_slot_attach_by_slot.remove(&failed_slot);
                        if state.rebinding_drop_slots.get(&failed_slot) == Some(&req_id) {
                            state.rebinding_drop_slots.remove(&failed_slot);
                        }
                        state.slot_terminal_ids.remove(&failed_slot);
                        state.pending_slot_frames.remove(&failed_slot);
                        state.blocked_terminal_slots.insert(failed_slot);
                        state.last_error = Some(format!("[{code}] {message}"));
                        notify_host = true;
                    }
                    if let Some(req_id) = request_id
                        && clear_pending_queue_op_by_req(state, req_id, true)
                    {
                        notify_host = true;
                    }
                    let formatted_err = format!("[{code}] {message}");
                    if let Some(req_id) = request_id
                        && state.pending_rpcs.fail_rpc(req_id, formatted_err.clone())
                    {
                        state.background_timer_list_reqs.remove(&req_id);
                    } else if let Some(req_id) = request_id
                        && let Some(pending) = state.pending_git_mutations.remove(&req_id)
                    {
                        let _ = pending.tx.send(Err(formatted_err));
                    } else if let Some(req_id) = request_id
                        && let Some((_, tx)) = state.pending_artifact_lists.remove(&req_id)
                    {
                        let _ = tx.send(Err(formatted_err));
                    } else if let Some(req_id) = request_id
                        && let Some((_, tx)) = state.pending_managed_skills_lists.remove(&req_id)
                    {
                        let _ = tx.send(Err(formatted_err));
                    } else if let Some(req_id) = request_id
                        && state.background_routing_account_reqs.remove(&req_id)
                    {
                        // Ignore unsupported bootstrap routing/account RPCs on older daemons.
                    } else if let Some(req_id) = request_id
                        && state.background_timer_list_reqs.remove(&req_id)
                    {
                        // Ignore unsupported/transient background timer list errors on older daemons.
                    } else if let Some(req_id) = request_id
                        && let Some(st) = state.pending_side_questions.remove(&req_id)
                    {
                        st.finish(
                            &req_id.to_string(),
                            String::new(),
                            Some(formatted_err),
                            false,
                            None,
                        );
                    } else if code.starts_with("voice_") {
                        // Voice RPC fallback/control errors are correlated directly by request_id;
                        // do not overwrite host-level `last_error`.
                    } else {
                        state.last_error = Some(formatted_err.clone());
                        if let Some(req_id) = request_id {
                            state.cancelled_optimistic_req_ids.remove(&req_id);
                            if let Some(opt_id) = state.optimistic_by_req_id.remove(&req_id) {
                                record_agent_rpc_error(
                                    state,
                                    &opt_id,
                                    &message,
                                    message.clone(),
                                    true,
                                );
                                notify_fleet = true;
                                push_notify_timeline(opt_id);
                            } else if let Some(agent_id) = state.agent_req_by_req_id.remove(&req_id)
                            {
                                if let Some(guard) = state.pending_config_guards.get(&agent_id)
                                    && guard.req_id == req_id
                                    && let Some(removed) =
                                        state.pending_config_guards.remove(&agent_id)
                                    && let Some(ag) = state.agents.get_mut(&agent_id)
                                {
                                    removed.restore_prev(ag);
                                    state.mark_stage_meta_dirty(&agent_id);
                                    notify_fleet = true;
                                }
                                let (is_pending_turn, is_running_real_turn) = state
                                    .agents
                                    .get(&agent_id)
                                    .map(|ag| match &ag.status {
                                        AgentStatus::Running { turn_id } => {
                                            (turn_id == "pending", turn_id != "pending")
                                        }
                                        _ => (false, false),
                                    })
                                    .unwrap_or((false, false));
                                let reset_status = is_pending_turn
                                    || (code == "send_prompt_failed" && !is_running_real_turn);
                                record_agent_rpc_error(
                                    state,
                                    &agent_id,
                                    &message,
                                    formatted_err,
                                    reset_status,
                                );
                                if reset_status {
                                    notify_fleet = true;
                                }
                                push_notify_timeline(agent_id);
                            }
                        }
                        notify_host = true;
                    }
                }
                WireMessage::FleetVaultChanged {
                    vault_fingerprint, ..
                } => {
                    let known = self
                        .last_vault_fingerprint
                        .read()
                        .ok()
                        .and_then(|g| g.clone());
                    if known.as_deref() != Some(vault_fingerprint.as_str()) {
                        schedule_vault_refresh = true;
                    }
                }
                WireMessage::ComposerDraftUpdated { draft } => {
                    if draft.origin_client_id.as_deref() != Some(self.client_instance_id.as_str()) {
                        let scope = draft.scope_key.clone();
                        let stale = state
                            .synced_composer_drafts
                            .get(&scope)
                            .is_some_and(|prev| {
                                draft.revision > 0 && draft.revision <= prev.revision
                            });
                        if !stale {
                            if draft.text.is_empty() && draft.config.is_none() {
                                state.synced_composer_drafts.remove(&scope);
                            } else {
                                state.synced_composer_drafts.insert(scope.clone(), *draft);
                            }
                            state.last_sent_composer_draft.remove(&scope);
                            if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
                                pending.remove(&(host_id.to_string(), scope.clone()));
                            }
                            push_notify_composer_draft(scope);
                        }
                    }
                }
                WireMessage::ComposerDraftsSnapshot { drafts } => {
                    let mut changed_scopes: Vec<String> = Vec::new();
                    let mut next_map: HashMap<String, orbit_protocol::ComposerDraftState> =
                        HashMap::with_capacity(drafts.len());
                    for draft in drafts {
                        if draft.origin_client_id.as_deref()
                            == Some(self.client_instance_id.as_str())
                        {
                            next_map.insert(draft.scope_key.clone(), draft);
                            continue;
                        }
                        let unchanged = state
                            .synced_composer_drafts
                            .get(&draft.scope_key)
                            .is_some_and(|prev| {
                                prev.text == draft.text && prev.config == draft.config
                            });
                        if !unchanged {
                            changed_scopes.push(draft.scope_key.clone());
                            state.last_sent_composer_draft.remove(&draft.scope_key);
                        }
                        next_map.insert(draft.scope_key.clone(), draft);
                    }
                    // Also notify every scope that existed prior to reconnect/snapshot and has
                    // since been cleared or submitted on another device.
                    for prev_scope in state.synced_composer_drafts.keys() {
                        if !next_map.contains_key(prev_scope) {
                            changed_scopes.push(prev_scope.clone());
                            state.last_sent_composer_draft.remove(prev_scope);
                        }
                    }
                    state.synced_composer_drafts = next_map;
                    if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
                        for scope in &changed_scopes {
                            pending.remove(&(host_id.to_string(), scope.clone()));
                        }
                    }
                    for scope in changed_scopes {
                        push_notify_composer_draft(scope);
                    }
                }
                _ => {}
            }
        }

        if schedule_vault_refresh {
            self.schedule_cloud_auto_sync(true);
        }

        let mut promoted_fleet_relay: Option<String> = None;
        if let Some(modern) = adopted_modern_relay {
            let mut net = load_fleet_network_from_store(&self.store).unwrap_or_default();
            if net
                .primary_relay_url
                .as_deref()
                .is_none_or(is_legacy_ssh_relay_without_ft)
            {
                let now_ms = now_unix_ms();
                net.primary_relay_url = Some(modern.clone());
                net.primary_relay_host_id = Some(host_id.to_string());
                net.relay_urls.retain(|u| u != &modern);
                net.relay_urls.insert(0, modern.clone());
                net.relay_urls.truncate(8);
                net.updated_at_ms = now_ms.max(net.updated_at_ms.saturating_add(1));
                let _ = save_fleet_network_to_store(&self.store, &net);
                promoted_fleet_relay = Some(modern);
            }
        }

        if let Some(stored) = host_to_persist {
            replica_ops.push(ReplicaWriteOp::UpsertClientHost { profile: stored });
            if adopted_daemon_relay || promoted_fleet_relay.is_some() {
                let now_ms = now_unix_ms();
                self.record_cloud_meta_mutation(|meta| meta.record_host_mutated(host_id, now_ms));
                self.schedule_cloud_auto_sync(false);
            }
            if let Ok(guard) = self.account_default_mode.read()
                && let Some((mode, updated_at_ms)) = guard.clone()
                && !matches!(mode, SessionMode::Plan)
            {
                self.dispatch_wire_queued(
                    host_id,
                    WireMessage::SetAccountDefaultMode {
                        request_id: Uuid::new_v4(),
                        mode,
                        updated_at_ms,
                    },
                );
            }
        }
        if let Some(ref relay) = promoted_fleet_relay {
            self.propagate_fleet_relay_to_online_hosts(relay);
        }
        if !initial_seen_seeds.is_empty() {
            let mut seen_batch: Vec<(String, String, u64, bool, i64)> = Vec::new();
            if let Ok(mut prefs) = self.thread_prefs.write() {
                let now_ms = unix_ms_now() as i64;
                for (ag_id, seed_seq) in initial_seen_seeds {
                    let key = (host_id.to_string(), ag_id.clone());
                    prefs.entry(key).or_insert_with(|| {
                        seen_batch.push((
                            host_id.to_string(),
                            ag_id.clone(),
                            seed_seq,
                            false,
                            now_ms,
                        ));
                        ClientThreadPref {
                            host_id: host_id.to_string(),
                            agent_id: ag_id,
                            seen_seq: seed_seq,
                            is_pinned: false,
                            pinned_order: 0,
                            updated_at_ms: now_ms,
                        }
                    });
                }
            }
            if !seen_batch.is_empty() {
                replica_ops.push(ReplicaWriteOp::SetThreadSeenSeqBatch {
                    entries: seen_batch,
                });
            }
        }
        if !server_pref_syncs.is_empty() {
            let mut dirty_prefs: Vec<ClientThreadPref> = Vec::new();
            if let Ok(mut prefs) = self.thread_prefs.write() {
                let now_ms = unix_ms_now() as i64;
                for (ag_id, server_read_seq, pin_sync) in server_pref_syncs {
                    let key = (host_id.to_string(), ag_id.clone());
                    let entry = prefs.entry(key).or_insert_with(|| ClientThreadPref {
                        host_id: host_id.to_string(),
                        agent_id: ag_id.clone(),
                        seen_seq: server_read_seq,
                        is_pinned: pin_sync.map(|(p, _)| p).unwrap_or(false),
                        pinned_order: pin_sync.map(|(_, o)| o).unwrap_or(0),
                        updated_at_ms: now_ms,
                    });
                    let mut dirty = false;
                    if server_read_seq > entry.seen_seq {
                        entry.seen_seq = server_read_seq;
                        dirty = true;
                    }
                    if let Some((srv_pinned, srv_order)) = pin_sync
                        && (entry.is_pinned != srv_pinned
                            || (srv_pinned && srv_order > 0 && entry.pinned_order != srv_order))
                    {
                        entry.is_pinned = srv_pinned;
                        entry.pinned_order = if srv_pinned {
                            if srv_order > 0 {
                                srv_order
                            } else {
                                self.pin_order_seq.fetch_add(1, Ordering::SeqCst) as i64
                            }
                        } else {
                            0
                        };
                        dirty = true;
                    }
                    if dirty {
                        entry.updated_at_ms = entry.updated_at_ms.max(now_ms);
                        dirty_prefs.push(entry.clone());
                    }
                }
            }
            if !dirty_prefs.is_empty() {
                replica_ops.push(ReplicaWriteOp::UpsertThreadPrefsBatch { prefs: dirty_prefs });
            }
        }
        if let Some((sync_state, is_live_update)) = host_sync_to_apply {
            self.reconcile_host_sync_state(host_id, sync_state, is_live_update);
        }
        if let Some(cancel_ag_id) = cancel_created_agent {
            self.dispatch_wire_or_queue(
                host_id,
                WireMessage::InterruptTurn {
                    request_id: Uuid::new_v4(),
                    agent_id: cancel_ag_id,
                    preserve_queue: false,
                },
            );
        }
        if let Some((opt_id, real_id)) = migrated_opt_pref {
            replica_ops.push(ReplicaWriteOp::MigrateThreadPref {
                host_id: host_id.to_string(),
                old_agent_id: opt_id.clone(),
                new_agent_id: real_id.clone(),
            });
            let mut migrated_pinned = false;
            if let Ok(mut prefs) = self.thread_prefs.write()
                && let Some(mut old_pref) = prefs.remove(&(host_id.to_string(), opt_id))
            {
                migrated_pinned = old_pref.is_pinned;
                let real_key = (host_id.to_string(), real_id.clone());
                if let std::collections::hash_map::Entry::Vacant(e) = prefs.entry(real_key) {
                    old_pref.agent_id = real_id.clone();
                    e.insert(old_pref);
                }
            }
            if migrated_pinned {
                self.dispatch_wire_or_queue(
                    host_id,
                    WireMessage::SetAgentPinned {
                        request_id: Uuid::new_v4(),
                        agent_id: real_id,
                        pinned: true,
                        pinned_order: None,
                    },
                );
            }
        }
        if let Some((rewound_ag_id, rewound_latest_seq)) = rewound_seen_reset {
            let now_ms = unix_ms_now() as i64;
            replica_ops.push(ReplicaWriteOp::SetThreadSeenSeqBatch {
                entries: vec![(
                    host_id.to_string(),
                    rewound_ag_id.clone(),
                    rewound_latest_seq,
                    true,
                    now_ms,
                )],
            });
            if let Ok(mut prefs) = self.thread_prefs.write() {
                let key = (host_id.to_string(), rewound_ag_id.clone());
                let entry = prefs.entry(key).or_insert_with(|| ClientThreadPref {
                    host_id: host_id.to_string(),
                    agent_id: rewound_ag_id,
                    seen_seq: rewound_latest_seq,
                    is_pinned: false,
                    pinned_order: 0,
                    updated_at_ms: now_ms,
                });
                entry.seen_seq = rewound_latest_seq;
                entry.updated_at_ms = now_ms;
            }
        }
        if let Some(rewound_cwd) = rewound_files_restored_cwd {
            self.fetch_git_status(host_id, &rewound_cwd);
            self.fetch_git_diff(host_id, &rewound_cwd, None, false);
        }
        for (stale_ag_id, should_resubscribe) in stale_replica_agents {
            replica_ops.push(ReplicaWriteOp::ReplaceTimeline {
                host_id: host_id.to_string(),
                agent_id: stale_ag_id.clone(),
                events: Vec::new(),
                has_older: Some(false),
                set_contiguous_seq: None,
            });
            if should_resubscribe {
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                {
                    h.pending_tail_catchups.insert(stale_ag_id.clone());
                }
                self.dispatch_wire(
                    host_id,
                    WireMessage::SubscribeTimeline {
                        request_id: Uuid::new_v4(),
                        agent_id: stale_ag_id,
                        since_seq: 0,
                        tail_limit: Some(300),
                    },
                );
            }
        }
        for op in replica_ops {
            self.replica_writer.enqueue(op);
        }
        if let Some(new_agent_id) = auto_subscribe_agent {
            self.open_agent_timeline(host_id, &new_agent_id);
        }
        if let Some((catchup_agent_id, since_seq)) = continue_catchup {
            self.dispatch_wire(
                host_id,
                WireMessage::SubscribeTimeline {
                    request_id: Uuid::new_v4(),
                    agent_id: catchup_agent_id,
                    since_seq,
                    tail_limit: None,
                },
            );
        }
        for gap_agent_id in gap_watchdog_agents {
            self.schedule_timeline_gap_watchdog(host_id.to_string(), gap_agent_id);
        }
        if let Some((parent_agent_id, subagent_id, since_seq)) = continue_subagent_catchup {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SubscribeProviderSubagent {
                    request_id: Uuid::new_v4(),
                    parent_agent_id,
                    subagent_id,
                    since_seq,
                },
            );
        }

        if let Some((rebind_req_id, terminal_id, target_slot)) = rebind_terminal_attach {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::AttachTerminal {
                    request_id: rebind_req_id,
                    terminal_id,
                    slot: target_slot,
                },
            );
        }
        if let Some((handle, pending_frames)) = flush_terminal_frames {
            self.runtime.spawn(async move {
                for frame in pending_frames {
                    let _ = handle.send_terminal(frame).await;
                }
            });
        }
        if !preview_tunnels_to_close.is_empty() {
            self.runtime.spawn(async move {
                for (handle, tunnel_id, reason) in preview_tunnels_to_close {
                    let _ = handle
                        .send_wire(WireMessage::PreviewTunnelClose {
                            tunnel_id,
                            reason: Some(reason.to_string()),
                        })
                        .await;
                }
            });
        }
        let mut mesh_label_changed_hosts: Vec<String> = Vec::new();
        if refresh_mesh_labels && let Ok(mut guard) = self.hosts.write() {
            mesh_label_changed_hosts = recompute_mesh_labels(&mut guard);
            if !mesh_label_changed_hosts.is_empty() {
                notify_fleet = true;
            }
        }
        let mut cross_host_ancestors_to_notify: Vec<(String, String)> = Vec::new();
        if !ancestor_seeds_to_dirty.is_empty()
            && let Ok(mut guard) = self.hosts.write()
        {
            let expanded = mark_and_collect_ancestor_chain(&mut guard, ancestor_seeds_to_dirty);
            for (anc_host, anc_agent) in expanded {
                if anc_host == host_id {
                    notify_host = true;
                    push_notify_timeline(anc_agent);
                } else {
                    notify_fleet = true;
                    cross_host_ancestors_to_notify.push((anc_host, anc_agent));
                }
            }
        }
        if notify_fleet {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
        }
        if notify_host {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
        }
        let mut notified_cross_hosts: Vec<String> = Vec::new();
        for changed_hid in mesh_label_changed_hosts {
            if (notify_host && changed_hid == host_id)
                || notified_cross_hosts.iter().any(|h| h == &changed_hid)
            {
                continue;
            }
            notified_cross_hosts.push(changed_hid.clone());
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: changed_hid,
            });
        }
        for (ph, pid) in cross_host_ancestors_to_notify {
            if !notified_cross_hosts.iter().any(|h| h == &ph) {
                notified_cross_hosts.push(ph.clone());
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: ph.clone(),
                });
            }
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: ph,
                agent_id: pid,
            });
        }
        for agent_id in notify_timeline_agents {
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: host_id.to_string(),
                agent_id,
            });
        }
        for (req_cwd, req_path, req_staged) in git_diffs_to_redispatch {
            self.fetch_git_diff(host_id, &req_cwd, req_path.as_deref(), req_staged);
        }
        for req_cwd in git_statuses_to_redispatch {
            self.fetch_git_status(host_id, &req_cwd);
        }
        for cwd in notify_git_cwds {
            self.emit(|revision| CoreNotification::GitChanged {
                revision,
                host_id: host_id.to_string(),
                cwd,
            });
        }
        for scope_key in notify_composer_draft_scopes {
            self.emit(|revision| CoreNotification::ComposerDraftChanged {
                revision,
                host_id: host_id.to_string(),
                scope_key,
            });
        }
    }

    pub(super) fn dispatch_terminal_binary_bytes(
        &self,
        host_id: &str,
        slot: u8,
        resolved_terminal_id: Option<&str>,
        data: &[u8],
        make_resync: impl Fn() -> Vec<u8>,
    ) {
        if data.is_empty() {
            return;
        }
        if let Ok(mut subs) = self.terminal_binary_subscribers.lock() {
            subs.retain(|sub| {
                if sub.queue.is_closed() {
                    return false;
                }
                if matches_terminal_binary_subscriber(sub, host_id, slot, resolved_terminal_id) {
                    sub.queue.push_with_resync(data, &make_resync)
                } else {
                    true
                }
            });
        }
    }

    pub(super) fn handle_inbound_terminal(&self, host_id: &str, frame: TerminalBinaryFrame) {
        let mut raw_out: Option<(u8, Vec<u8>)> = None;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(state) = guard.get_mut(host_id)
        {
            match frame {
                TerminalBinaryFrame::Output { slot, data } => {
                    let slot = slot.max(1);
                    if state.suppressed_legacy_temp_slots.contains_key(&slot) {
                        // R4-P0: Legacy daemon continues streaming on its auto-allocated
                        // temporary slot after we rebound the PTY to `requested_slot`.
                        // Drop all inbound frames so the unclaimed slot stays completely blank.
                        return;
                    }
                    if state.rebinding_drop_slots.contains_key(&slot) {
                        return;
                    }
                    state.emulator_slot_mut(slot).process(&data);
                    let resync_fn = || {
                        state
                            .terminal_emulators
                            .get(&slot)
                            .map(TerminalGridEmulator::render_resync_bytes)
                            .unwrap_or_else(|| TERMINAL_RESYNC_RESET_SEQ.to_vec())
                    };
                    let resolved_tid = state.slot_terminal_ids.get(&slot).cloned();
                    if let Some(ref tid) = resolved_tid {
                        let hist = state.terminal_raw_history.entry(tid.clone()).or_default();
                        append_terminal_history_or_resync(
                            hist,
                            &data,
                            MAX_TERMINAL_RAW_HISTORY_BYTES,
                            resync_fn,
                        );
                    } else {
                        let hist = state.pending_slot_raw_history.entry(slot).or_default();
                        append_terminal_history_or_resync(
                            hist,
                            &data,
                            MAX_TERMINAL_RAW_HISTORY_BYTES,
                            resync_fn,
                        );
                    }
                    self.dispatch_terminal_binary_bytes(
                        host_id,
                        slot,
                        resolved_tid.as_deref(),
                        &data,
                        resync_fn,
                    );
                    raw_out = Some((slot, data));
                }
                TerminalBinaryFrame::Snapshot { slot, data } => {
                    let slot = slot.max(1);
                    if state.suppressed_legacy_temp_slots.contains_key(&slot) {
                        // R4-P0: Ignore snapshots targeting a suppressed legacy temporary slot.
                        return;
                    }
                    let emu = state.emulator_slot_mut(slot);
                    emu.clear();
                    emu.process(&data);
                    let resync_fn = || {
                        state
                            .terminal_emulators
                            .get(&slot)
                            .map(TerminalGridEmulator::render_resync_bytes)
                            .unwrap_or_else(|| TERMINAL_RESYNC_RESET_SEQ.to_vec())
                    };
                    let resolved_tid = state.slot_terminal_ids.get(&slot).cloned();
                    if let Some(ref tid) = resolved_tid {
                        let hist = state.terminal_raw_history.entry(tid.clone()).or_default();
                        hist.clear();
                        append_terminal_history_or_resync(
                            hist,
                            &data,
                            MAX_TERMINAL_RAW_HISTORY_BYTES,
                            resync_fn,
                        );
                    } else {
                        let hist = state.pending_slot_raw_history.entry(slot).or_default();
                        hist.clear();
                        append_terminal_history_or_resync(
                            hist,
                            &data,
                            MAX_TERMINAL_RAW_HISTORY_BYTES,
                            resync_fn,
                        );
                    }
                    self.dispatch_terminal_binary_bytes(
                        host_id,
                        slot,
                        resolved_tid.as_deref(),
                        &data,
                        resync_fn,
                    );
                    raw_out = Some((slot, data));
                }
                TerminalBinaryFrame::Resize { slot, cols, rows } => {
                    let slot = slot.max(1);
                    if state.suppressed_legacy_temp_slots.contains_key(&slot) {
                        return;
                    }
                    state.emulator_slot_mut(slot).resize(cols, rows);
                }
                TerminalBinaryFrame::Input { .. } => {}
            }
        }

        if let Some((slot, raw_bytes)) = raw_out {
            self.emit(|revision| CoreNotification::TerminalChanged {
                revision,
                host_id: host_id.to_string(),
                slot,
                raw_bytes,
            });
        }
    }
}
