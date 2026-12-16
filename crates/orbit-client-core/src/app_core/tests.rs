use orbit_protocol::RemoteMessageSearchHit;

use super::composer_ops::version_supports_remote_attachments;
use super::message_search::{CandidateSearchHit, merge_and_rank_search_candidates};
use super::preview_tunnel::{await_preview_tunnel_open_ack, enqueue_client_preview_tunnel_data};
use super::workspace_ops::build_workspace_file_view;
use super::*;

mod stage_views;

#[test]
fn cached_timeline_max_matches_full_scan_after_coalescing_and_local_prompts() {
    let prompt = |seq, message_id: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "agent".into(),
        turn_id: None,
        timestamp: Utc::now(),
        payload: TimelinePayload::UserPrompt {
            message_id: message_id.into(),
            text: message_id.into(),
            badges: vec![],
        },
    };
    let assert_max = |timeline: &CachedTimeline, expected| {
        assert_eq!(timeline.max_seq, expected);
        assert_eq!(
            timeline.max_seq,
            timeline.iter().map(|event| event.seq).max().unwrap_or(0)
        );
    };
    let mut timeline = CachedTimeline::default();
    assert_max(&timeline, 0);
    timeline.push(prompt(0, "local-a"));
    timeline.push(prompt(0, "local-b"));
    timeline.push(prompt(0, "local-c"));
    assert_max(&timeline, 0);
    timeline.coalesce(prompt(12, "local-a"));
    timeline.coalesce(prompt(8, "local-b"));
    assert_eq!(
        timeline.iter().map(|event| event.seq).collect::<Vec<_>>(),
        [12, 8, 0]
    );
    assert_max(&timeline, 12);
    timeline.coalesce(prompt(6, "local-a"));
    assert_max(&timeline, 8);
    timeline.retain_local(|_| false);
    assert_max(&timeline, 8);
    timeline = vec![prompt(1, "rewound"), prompt(0, "local")].into();
    assert_max(&timeline, 1);
}

#[test]
fn confirmed_mobile_rpcs_correlate_errors_and_replies_and_update_host_state() {
    use crate::OutboundPayload;
    use orbit_protocol::{
        ConnectedHostStatus, DirectoryEntry, ScheduleRunStatus, WorkspaceScriptKind,
        WorkspaceScriptStatus,
    };

    struct Notifications(Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for Notifications {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("notifications").push(event);
        }
    }

    const HOST: &str = "confirmed-rpc-host";
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    state.connected_hosts.push(ConnectedHostSummary {
        registration_id: "peer".into(),
        host_id: None,
        label: "Previous".into(),
        daemon_pubkey_b64: "peer-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        enabled: true,
        status: ConnectedHostStatus::Online,
        last_error: None,
        available_providers: vec![],
        hostname: None,
        daemon_version: None,
        updated_at: Utc::now(),
    });
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);
    let notifications = Arc::new(Notifications(Mutex::new(Vec::new())));
    core.subscribe(notifications.clone());

    async fn check_rpc<T: std::fmt::Debug, F: std::future::Future<Output = Result<T, String>>>(
        core: &OrbitAppCore,
        notifications: &Notifications,
        rpc: impl Fn() -> F,
        request_id: impl Fn(WireMessage) -> Uuid,
        reply: impl Fn(Uuid) -> WireMessage,
        fleet_changed: bool,
    ) -> T {
        let set_session = |session| {
            core.hosts
                .write()
                .expect("hosts")
                .get_mut(HOST)
                .expect("host")
                .session = session;
        };
        set_session(None);
        assert!(
            rpc()
                .await
                .expect_err("offline")
                .contains("currently offline")
        );
        let (session, mut out) = HostSessionHandle::new_test_channel();
        set_session(Some(session.clone()));
        for success in [false, true] {
            let daemon = async {
                let OutboundPayload::Wire(request) = out.recv().await.expect("request") else {
                    panic!("expected a wire request");
                };
                let rid = request_id(request);
                session.inject_test_wire(reply(Uuid::new_v4()));
                session.inject_test_wire(WireMessage::RpcError {
                    request_id: Some(Uuid::new_v4()),
                    code: "unrelated".into(),
                    message: "another request".into(),
                });
                session.inject_test_wire(WireMessage::RpcError {
                    request_id: None,
                    code: "unscoped".into(),
                    message: "no request ID".into(),
                });
                session.inject_test_wire(if success {
                    reply(rid)
                } else {
                    WireMessage::RpcError {
                        request_id: Some(rid),
                        code: "denied".into(),
                        message: "daemon rejected request".into(),
                    }
                });
            };
            let (result, ()) = tokio::time::timeout(Duration::from_secs(3), async {
                tokio::join!(rpc(), daemon)
            })
            .await
            .expect("correlated exchange");
            let events = std::mem::take(&mut *notifications.0.lock().expect("notifications"));
            if success {
                assert!(
                    matches!(events.first(), Some(CoreNotification::HostChanged { host_id, .. }) if host_id == HOST)
                );
                if fleet_changed {
                    assert!(matches!(
                        events.as_slice(),
                        [_, CoreNotification::FleetChanged { .. }]
                    ));
                } else {
                    assert_eq!(events.len(), 1);
                }
                return result.expect("confirmed result");
            }
            assert!(
                result
                    .expect_err("daemon error")
                    .contains("[denied] daemon rejected request")
            );
            assert!(events.is_empty());
        }
        unreachable!("the second reply confirms the request");
    }

    let script = WorkspaceScriptInfo {
        workspace_id: "workspace".into(),
        name: "serve".into(),
        command: "serve".into(),
        kind: WorkspaceScriptKind::Service,
        status: WorkspaceScriptStatus::Stopped,
        terminal_id: None,
        port: None,
        proxy_url: None,
        last_error: None,
    };
    let run = ScheduleRunRecord {
        run_id: "run".into(),
        schedule_id: "schedule".into(),
        agent_id: None,
        workspace_id: None,
        status: ScheduleRunStatus::Succeeded,
        summary: None,
        error: None,
        started_at: Utc::now(),
        finished_at: None,
    };
    let entry = DirectoryEntry {
        name: "repo".into(),
        path: "/projects /repo".into(),
        is_git_repo: true,
    };
    let ack = |request_id| WireMessage::Ack { request_id };
    core.runtime.block_on(async {
        let scripts = check_rpc(
            &core,
            &notifications,
            || core.list_workspace_scripts_confirmed(HOST, "workspace"),
            |request| match request {
                WireMessage::ListWorkspaceScripts {
                    request_id,
                    workspace_id,
                } if workspace_id == "workspace" => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            |request_id| WireMessage::WorkspaceScriptsSnapshot {
                request_id,
                workspace_id: "workspace".into(),
                scripts: vec![script.clone()],
            },
            false,
        )
        .await;
        assert_eq!(scripts.as_slice(), std::slice::from_ref(&script));
        check_rpc(
            &core,
            &notifications,
            || core.start_workspace_script_confirmed(HOST, "workspace", "serve"),
            |request| match request {
                WireMessage::StartWorkspaceScript {
                    request_id,
                    workspace_id,
                    script_name,
                } if workspace_id == "workspace" && script_name == "serve" => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            ack,
            false,
        )
        .await;
        check_rpc(
            &core,
            &notifications,
            || core.stop_workspace_script_confirmed(HOST, "workspace", "serve"),
            |request| match request {
                WireMessage::StopWorkspaceScript {
                    request_id,
                    workspace_id,
                    script_name,
                } if workspace_id == "workspace" && script_name == "serve" => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            ack,
            false,
        )
        .await;
        let runs = check_rpc(
            &core,
            &notifications,
            || core.fetch_schedule_runs_confirmed(HOST, "schedule", Some(7)),
            |request| match request {
                WireMessage::ListScheduleRuns {
                    request_id,
                    schedule_id,
                    limit: Some(7),
                } if schedule_id == "schedule" => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            |request_id| WireMessage::ScheduleRunsSnapshot {
                request_id,
                schedule_id: "schedule".into(),
                runs: vec![run.clone()],
            },
            false,
        )
        .await;
        assert_eq!(runs.as_slice(), std::slice::from_ref(&run));
        let picker = DirectoryListingView {
            current_path: "/picker".into(),
            parent_path: Some("/".into()),
            entries: vec![entry.clone()],
        };
        let (session, mut out) = HostSessionHandle::new_test_channel();
        {
            let mut hosts = core.hosts.write().expect("hosts");
            let h = hosts.get_mut(HOST).expect("host");
            h.directory_listing = Some(picker.clone());
            h.session = None;
        }
        assert_eq!(
            core.resolve_host_home_dir(HOST).await,
            Err("host home unavailable".into())
        );
        core.hosts
            .write()
            .expect("hosts")
            .get_mut(HOST)
            .expect("host")
            .session = Some(session.clone());
        for path in [None, Some("/"), Some(" "), Some(r"C:\Users\Alice")] {
            let daemon = async {
                let OutboundPayload::Wire(WireMessage::ListDirectory {
                    request_id,
                    path: requested,
                }) = out.recv().await.expect("request")
                else {
                    panic!("expected home probe")
                };
                assert_eq!(requested.as_deref(), Some("~"));
                let reply = match path {
                    Some(p) => WireMessage::DirectoryEntriesResponse {
                        request_id,
                        current_path: p.into(),
                        parent_path: None,
                        entries: vec![],
                    },
                    None => WireMessage::RpcError {
                        request_id: Some(request_id),
                        code: "denied".into(),
                        message: "daemon rejected request".into(),
                    },
                };
                session.inject_test_wire(reply.clone());
                core.handle_inbound_wire(HOST, reply);
            };
            let (result, ()) = tokio::time::timeout(Duration::from_secs(3), async {
                tokio::join!(core.resolve_host_home_dir(HOST), daemon)
            })
            .await
            .expect("home probe");
            let expected = path.filter(|p| p.starts_with("C:"));
            assert_eq!(
                result,
                expected
                    .map(String::from)
                    .ok_or_else(|| "host home unavailable".into())
            );
            let hosts = core.hosts.read().expect("hosts");
            let h = hosts.get(HOST).expect("host");
            assert_eq!(h.authoritative_home_dir.as_deref(), expected);
            assert_eq!(
                serde_json::to_value(&h.directory_listing).expect("listing"),
                serde_json::to_value(&picker).expect("picker")
            );
            assert!(notifications.0.lock().expect("notifications").is_empty());
        }
        assert_eq!(
            core.resolve_host_home_dir(HOST).await,
            Ok(r"C:\Users\Alice".into())
        );
        let listing = check_rpc(
            &core,
            &notifications,
            || core.list_directory_confirmed(HOST, Some("/projects ".into())),
            |request| match request {
                WireMessage::ListDirectory {
                    request_id,
                    path: Some(path),
                } if path == "/projects " => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            |request_id| WireMessage::DirectoryEntriesResponse {
                request_id,
                current_path: "/projects ".into(),
                parent_path: Some("/".into()),
                entries: vec![entry.clone()],
            },
            false,
        )
        .await;
        assert_eq!(listing.current_path, "/projects ");
        assert_eq!(listing.parent_path.as_deref(), Some("/"));
        assert_eq!(listing.entries[0].path, entry.path);
        check_rpc(
            &core,
            &notifications,
            || {
                core.update_connected_host_confirmed(
                    HOST,
                    "peer",
                    Some("Updated".into()),
                    Some(false),
                )
            },
            |request| match request {
                WireMessage::UpdateConnectedHost {
                    request_id,
                    registration_id,
                    label: Some(label),
                    enabled: Some(false),
                } if registration_id == "peer" && label == "Updated" => request_id,
                other => panic!("unexpected request: {other:?}"),
            },
            ack,
            true,
        )
        .await;
    });
    let hosts = core.hosts.read().expect("hosts");
    let state = hosts.get(HOST).expect("host");
    assert_eq!(state.workspace_scripts["workspace"], [script]);
    assert_eq!(state.schedule_runs["schedule"], [run]);
    let listing = state.directory_listing.as_ref().expect("cached listing");
    assert_eq!(listing.current_path, "/projects ");
    assert_eq!(listing.entries[0].path, entry.path);
    assert_eq!(state.connected_hosts[0].label, "Updated");
    assert!(!state.connected_hosts[0].enabled);
}

#[test]
fn confirmed_script_snapshot_preserves_newer_live_status_when_rpc_is_first() {
    assert_confirmed_script_snapshot_preserves_newer_live_status(false);
}

#[test]
fn confirmed_script_snapshot_preserves_newer_live_status_when_inbound_is_first() {
    assert_confirmed_script_snapshot_preserves_newer_live_status(true);
}

fn assert_confirmed_script_snapshot_preserves_newer_live_status(inbound_first: bool) {
    use orbit_protocol::{WorkspaceScriptKind, WorkspaceScriptStatus};

    const HOST: &str = "script-test-host";
    const WORKSPACE: &str = "workspace";
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (session, mut out) = HostSessionHandle::new_test_channel();
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    state.session = Some(session.clone());
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);

    let stopped = WorkspaceScriptInfo {
        workspace_id: WORKSPACE.into(),
        name: "serve".into(),
        command: "serve".into(),
        kind: WorkspaceScriptKind::Service,
        status: WorkspaceScriptStatus::Stopped,
        terminal_id: None,
        port: None,
        proxy_url: None,
        last_error: None,
    };
    let running = WorkspaceScriptInfo {
        status: WorkspaceScriptStatus::Running,
        ..stopped.clone()
    };

    let other = WorkspaceScriptInfo {
        name: "worker".into(),
        ..stopped.clone()
    };
    let reply = vec![stopped, other.clone()];
    let expected = vec![running.clone(), other];
    // Exchange 1 overlays a live WorkspaceScriptUpdated while the RPC is in flight.
    // Exchange 2 keeps a newer complete WorkspaceScriptsSnapshot ahead of the stale RPC reply.
    for (inbound, snapshot_version) in [
        (WireMessage::WorkspaceScriptUpdated { script: running }, 2),
        (
            WireMessage::WorkspaceScriptsSnapshot {
                request_id: Uuid::new_v4(),
                workspace_id: WORKSPACE.into(),
                scripts: expected.clone(),
            },
            3,
        ),
    ] {
        let (scripts, raw_reply) = core.runtime.block_on(async {
            let daemon = async {
                let Some(crate::OutboundPayload::Wire(WireMessage::ListWorkspaceScripts {
                    request_id,
                    workspace_id,
                })) = out.recv().await
                else {
                    panic!("expected list workspace scripts request");
                };
                assert_eq!(workspace_id, WORKSPACE);
                core.handle_inbound_wire(HOST, inbound);
                if snapshot_version == 2 {
                    let hosts = core.hosts.read().expect("hosts");
                    assert_eq!(hosts[HOST].workspace_scripts[WORKSPACE], expected[..1]);
                }
                let raw_reply = WireMessage::WorkspaceScriptsSnapshot {
                    request_id,
                    workspace_id,
                    scripts: reply.clone(),
                };
                if inbound_first {
                    core.handle_inbound_wire(HOST, raw_reply.clone());
                    let hosts = core.hosts.read().expect("hosts");
                    assert_eq!(hosts[HOST].workspace_scripts[WORKSPACE], expected);
                    assert_eq!(
                        hosts[HOST].workspace_scripts_snapshot_versions[WORKSPACE],
                        snapshot_version
                    );
                }
                session.inject_test_wire(raw_reply.clone());
                raw_reply
            };
            let (result, raw_reply) = tokio::time::timeout(Duration::from_secs(3), async {
                tokio::join!(
                    core.list_workspace_scripts_confirmed(HOST, WORKSPACE),
                    daemon
                )
            })
            .await
            .expect("correlated exchange");
            (result.expect("confirmed scripts"), raw_reply)
        });
        assert_eq!(scripts, expected);
        if !inbound_first {
            core.handle_inbound_wire(HOST, raw_reply);
        }
        let hosts = core.hosts.read().expect("hosts");
        let state = &hosts[HOST];
        assert_eq!(state.workspace_scripts[WORKSPACE], expected);
        assert_eq!(
            state.workspace_scripts_snapshot_versions[WORKSPACE],
            snapshot_version
        );
        assert!(state.pending_workspace_scripts_requests.is_empty());
        assert!(state.applied_workspace_scripts_request_ids.is_empty());
    }
}

#[test]
fn confirmed_script_snapshot_dedup_survives_more_than_64_outstanding_requests() {
    use orbit_protocol::{WorkspaceScriptKind, WorkspaceScriptStatus};

    const HOST: &str = "script-dedup-host";
    const WORKSPACE: &str = "workspace";
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (session, mut out) = HostSessionHandle::new_test_channel();
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    state.session = Some(session);
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);

    let stale_script = WorkspaceScriptInfo {
        workspace_id: WORKSPACE.into(),
        name: "serve".into(),
        command: "serve".into(),
        kind: WorkspaceScriptKind::Service,
        status: WorkspaceScriptStatus::Stopped,
        terminal_id: None,
        port: None,
        proxy_url: None,
        last_error: None,
    };
    let fresh_script = WorkspaceScriptInfo {
        status: WorkspaceScriptStatus::Running,
        ..stale_script.clone()
    };

    // 1. Register 70 in-flight requests and deliver every first reply while newer state lands.
    let mut request_ids = Vec::with_capacity(70);
    for _ in 0..70 {
        core.list_workspace_scripts(HOST, WORKSPACE);
        let req_id = core.runtime.block_on(async {
            let Some(crate::OutboundPayload::Wire(WireMessage::ListWorkspaceScripts {
                request_id,
                ..
            })) = out.recv().await
            else {
                panic!("expected list workspace scripts request");
            };
            request_id
        });
        if let Ok(mut hosts) = core.hosts.write()
            && let Some(h) = hosts.get_mut(HOST)
        {
            h.pending_workspace_scripts_requests
                .insert(req_id, h.next_workspace_scripts_ver);
        }
        request_ids.push(req_id);
    }

    // First deliveries for all 70 requests (oldest first).
    for req_id in &request_ids {
        core.handle_inbound_wire(
            HOST,
            WireMessage::WorkspaceScriptsSnapshot {
                request_id: *req_id,
                workspace_id: WORKSPACE.into(),
                scripts: vec![stale_script.clone()],
            },
        );
    }

    // A live update advances script status to Running before the 1st request's second delivery arrives.
    core.handle_inbound_wire(
        HOST,
        WireMessage::WorkspaceScriptUpdated {
            script: fresh_script.clone(),
        },
    );

    // Second deliveries arrive for all 70 requests, starting with the very oldest (#0).
    for req_id in &request_ids {
        let (did_mutate, scripts) = core
            .hosts
            .write()
            .expect("hosts")
            .get_mut(HOST)
            .expect("host")
            .commit_workspace_scripts_reply(
                Some(*req_id),
                WORKSPACE.into(),
                vec![stale_script.clone()],
                false,
            );
        assert!(!did_mutate, "duplicate delivery must be deduplicated");
        assert_eq!(scripts, vec![fresh_script.clone()]);
    }

    let hosts = core.hosts.read().expect("hosts");
    let h = &hosts[HOST];
    assert_eq!(h.workspace_scripts[WORKSPACE], vec![fresh_script]);
    assert!(h.pending_workspace_scripts_requests.is_empty());
    assert!(h.applied_workspace_scripts_request_ids.is_empty());
}

#[test]
fn confirmed_script_snapshot_disconnect_prevents_stale_waiter_overwrite() {
    use orbit_protocol::{WorkspaceScriptKind, WorkspaceScriptStatus};

    const HOST: &str = "script-disconnect-host";
    const WORKSPACE: &str = "workspace";
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);

    let stopped = WorkspaceScriptInfo {
        workspace_id: WORKSPACE.into(),
        name: "serve".into(),
        command: "serve".into(),
        kind: WorkspaceScriptKind::Service,
        status: WorkspaceScriptStatus::Stopped,
        terminal_id: None,
        port: None,
        proxy_url: None,
        last_error: None,
    };
    let running = WorkspaceScriptInfo {
        status: WorkspaceScriptStatus::Running,
        ..stopped.clone()
    };

    let req_id = Uuid::new_v4();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(HOST).expect("host");
        h.pending_workspace_scripts_requests
            .insert(req_id, h.next_workspace_scripts_ver);
    }

    // Inbound listener processes first reply (`Stopped`) then a newer live update (`Running`).
    core.handle_inbound_wire(
        HOST,
        WireMessage::WorkspaceScriptsSnapshot {
            request_id: req_id,
            workspace_id: WORKSPACE.into(),
            scripts: vec![stopped.clone()],
        },
    );
    core.handle_inbound_wire(
        HOST,
        WireMessage::WorkspaceScriptUpdated {
            script: running.clone(),
        },
    );

    // Disconnect clears pending and applied markers before the RPC waiter commits.
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(HOST).expect("host");
        h.pending_workspace_scripts_requests.clear();
        h.applied_workspace_scripts_request_ids.clear();
    }

    // Confirmed RPC waiter commits with `allow_untracked = false` and must not overwrite `Running`.
    let (did_mutate, scripts) = core
        .hosts
        .write()
        .expect("hosts")
        .get_mut(HOST)
        .expect("host")
        .commit_workspace_scripts_reply(Some(req_id), WORKSPACE.into(), vec![stopped], false);
    assert!(!did_mutate);
    assert_eq!(scripts, vec![running.clone()]);
    let hosts = core.hosts.read().expect("hosts");
    assert_eq!(hosts[HOST].workspace_scripts[WORKSPACE], vec![running]);
}

#[test]
fn mobile_outbox_reopens_and_waits_for_the_transport_receipt() {
    let path = std::env::temp_dir().join(format!("orbit-mobile-replay-{}.db", Uuid::new_v4()));
    {
        let store = OrbitStore::open(&path).expect("store");
        store
            .upsert_client_host(&StoredHostProfile {
                host_id: "mobile-host".into(),
                display_name: "Mobile".into(),
                daemon_pubkey_b64: "test-key".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: "paired".into(),
                mesh_participate: true,
                meta: Default::default(),
            })
            .expect("host");
    }
    let id = Uuid::new_v4();
    {
        let core = OrbitAppCore::open_with_master_key(&path, Some([4; 32])).expect("core");
        core.dispatch_wire_or_queue(
            "mobile-host",
            WireMessage::MarkAgentUnread {
                request_id: id,
                agent_id: "a".into(),
            },
        );
        core.dispatch_wire_or_queue("mobile-host", WireMessage::Ping { ts_ms: 10 });
        core.resize_terminal("mobile-host", 80, 24);
    }
    let core = OrbitAppCore::open_with_master_key(&path, Some([4; 32])).expect("reopen");
    let rows = core.store.list_pending_outbox("mobile-host").expect("read");
    assert_eq!(rows.len(), 1);
    let attach = |handle| {
        core.hosts
            .write()
            .expect("hosts")
            .get_mut("mobile-host")
            .expect("host")
            .session = Some(handle);
    };
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    attach(handle);
    core.flush_host_outbox("mobile-host");
    let frame = core.runtime.block_on(rx.recv()).expect("wire");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread { request_id, .. },
        receipt,
    ) = frame
    else {
        panic!("expected durable unread command")
    };
    assert_eq!(request_id, id);
    assert!(
        core.store
            .has_pending_outbox("mobile-host")
            .expect("pending")
    );
    drop(receipt);
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            while core.store.list_pending_outbox("mobile-host").expect("rows")[0].attempts == 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("failed attempt recorded");
    });
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    attach(handle);
    core.flush_host_outbox("mobile-host");
    let frame = core.runtime.block_on(rx.recv()).expect("retry");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread { request_id, .. },
        receipt,
    ) = frame
    else {
        panic!("expected retry")
    };
    assert_eq!(request_id, id);
    receipt.send(Ok(())).expect("acknowledge write");
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            while core
                .store
                .has_pending_outbox("mobile-host")
                .expect("pending")
            {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("row retired");
    });

    // P0-1: Corrupt head-of-line outbox row is evicted rather than blocking subsequent frames.
    core.store
        .enqueue_pending_outbox("mobile-host", "{not-valid-json")
        .expect("enqueue corrupt");
    let valid_id = Uuid::new_v4();
    core.store
        .enqueue_pending_outbox(
            "mobile-host",
            &serde_json::to_string(&WireMessage::MarkAgentUnread {
                request_id: valid_id,
                agent_id: "a1".into(),
            })
            .expect("json"),
        )
        .expect("enqueue valid");
    core.flush_host_outbox("mobile-host");
    let next = core.runtime.block_on(rx.recv()).expect("valid delivered");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread {
            request_id: got_id, ..
        },
        receipt2,
    ) = next
    else {
        panic!("expected valid frame after corrupt row eviction");
    };
    assert_eq!(got_id, valid_id);
    receipt2.send(Ok(())).expect("ack valid");

    // P0-2: run_mobile_rpc safely runs even when invoked re-entrantly inside a Tokio worker.
    let val = core
        .runtime
        .block_on(async { core.run_mobile_rpc(async { 42u32 }) });
    assert_eq!(val, 42);
    drop(core);
    let _ = std::fs::remove_file(&path);
}
#[test]
fn app_core_persists_paired_host_projects_rename_and_optimistic_outbox() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_devbox".into(),
        hostname: "ip-172-31-33-74.ap-southeast-1.compute.internal".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "test_secret".into(),
    };
    let uri = offer.to_qr_uri().expect("qr uri");
    let card = core.pair_host(&uri).expect("pair");
    assert_eq!(card.host_id, "host_devbox");

    // Configure SSH alias + rename -> overrides ugly EC2 hostname
    let updated = core
        .update_host_config(
            "host_devbox",
            Some("新加坡 DevBox".into()),
            Some(HostRouteMode::SshTunnel),
            Some("devbox".into()),
            Some(6868),
            None,
            None,
            false,
        )
        .expect("update config");
    assert_eq!(updated.display_name, "新加坡 DevBox");
    assert_eq!(updated.route_mode, HostRouteMode::SshTunnel);

    // Multi-directory Project creation
    let proj = core
        .upsert_project(
            None,
            "host_devbox",
            "mono_repo",
            vec![
                "/home/ec2-user/go/src/mono_repo".into(),
                "/home/ec2-user/go/src/shared_proto".into(),
            ],
        )
        .expect("upsert project");
    assert_eq!(proj.directories.len(), 2);

    // Optimistic 0ms create_agent while offline -> creates `opt_*` agent + queues in outbox!
    let opt_id = core.create_agent_ext(
        "host_devbox",
        "/home/ec2-user/go/src/mono_repo",
        vec!["/home/ec2-user/go/src/shared_proto".into()],
        ProviderKind::Antigravity,
        Some("claude-opus-5-5-high".into()),
        SessionMode::AcceptEdits,
        "帮我检查 mono_repo 编译状态",
        None,
    );
    assert!(opt_id.starts_with("opt_"));

    let tl = core.agent_timeline("host_devbox", &opt_id);
    assert_eq!(tl.items.len(), 1);
    assert!(tl.agent.expect("opt agent").is_running);

    let overview = core.fleet_overview();
    assert_eq!(overview.hosts.len(), 1);
    assert_eq!(overview.projects.len(), 1);
}

#[test]
fn timeline_delta_and_coalescing_work_incrementally() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_1".into(),
        hostname: "workstation".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    let uri = offer.to_qr_uri().expect("uri");
    core.pair_host(&uri).expect("pair");

    let now = chrono::Utc::now();
    core.handle_inbound_wire(
        "host_1",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "m1".into(),
                    text: "Optimize desktop UI".into(),
                    badges: Vec::new(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        "host_1",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "tc_1".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::FileRead {
                        path: "src/App.tsx".into(),
                        start_line: Some(1),
                        end_line: Some(80),
                    },
                    background_task: None,
                },
            }),
        },
    );

    let full = core.agent_timeline_delta("host_1", "ag_1", 0);
    assert_eq!(full.latest_seq, 2);
    assert_eq!(full.upserted_items.len(), 2);

    // Emit completed status for the SAME `tc_1` call_id at seq 3: should coalesce in place and return 1 delta item!
    core.handle_inbound_wire(
        "host_1",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "tc_1".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: "src/App.tsx".into(),
                        start_line: Some(1),
                        end_line: Some(80),
                    },
                    background_task: None,
                },
            }),
        },
    );

    let delta = core.agent_timeline_delta("host_1", "ag_1", 2);
    assert_eq!(delta.latest_seq, 3);
    assert_eq!(delta.upserted_items.len(), 1);
    assert_eq!(core.agent_timeline("host_1", "ag_1").items.len(), 2);
}

#[test]
fn coalesce_timeline_isolates_shared_item_ids_across_turns_and_tools() {
    let now = chrono::Utc::now();
    let mut list = Vec::new();

    // Turn 1: "你好" -> Assistant reply with shared legacy `agy_msg_default`
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "你好".into(),
                badges: Vec::new(),
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 2,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "agy_msg_default".into(),
                text: "你好！".into(),
                streaming: true,
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 3,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "agy_msg_default".into(),
                text: "你好！请问有什么可以帮你的？".into(),
                streaming: false,
            },
        },
    );

    // Turn 2: "看看技术栈" -> ToolCall -> Assistant reply with the SAME `agy_msg_default`
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 4,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "看看技术栈".into(),
                badges: Vec::new(),
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 5,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::ToolCall {
                call_id: "tc_read".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: "Cargo.toml".into(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 6,
            epoch: 1,
            agent_id: "ag_1".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "agy_msg_default".into(),
                text: "Orbit 采用纯 Rust 核心。".into(),
                streaming: false,
            },
        },
    );

    assert_eq!(list.len(), 5);
    match (&list[1].payload, &list[4].payload) {
        (
            TimelinePayload::AssistantMessage {
                item_id: id1,
                text: t1,
                ..
            },
            TimelinePayload::AssistantMessage {
                item_id: id2,
                text: t2,
                ..
            },
        ) => {
            assert_eq!(t1, "你好！请问有什么可以帮你的？");
            assert_eq!(t2, "Orbit 采用纯 Rust 核心。");
            assert_ne!(id1, id2);
        }
        _ => panic!("unexpected timeline order: {list:?}"),
    }
}

#[test]
fn host_detail_effective_catalogs_agent_stage_and_lifecycle_hooks() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_mobile".into(),
        hostname: "mac-studio".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    let uri = offer.to_qr_uri().expect("uri");
    core.pair_host(&uri).expect("pair");

    let detail = core.host_detail("host_mobile").expect("detail");
    assert_eq!(detail.provider_catalogs.len(), ProviderKind::all().len());

    let opt_id = core.create_agent_with_config(CreateAgentRequest {
        host_id: "host_mobile",
        cwd: "/Users/jess/Code/orbit",
        extra_dirs: Vec::new(),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: Some("claude-opus-5-5".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: None,
        mode: SessionMode::AcceptEdits,
        initial_prompt: "Run clippy",
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
    });

    let stage = core.agent_stage("host_mobile", &opt_id);
    assert_eq!(stage.turns.len(), 1);
    assert!(stage.turns[0].user_prompt.is_some());

    core.on_app_background();
    core.on_app_foreground();
    core.on_network_changed();
}

#[test]
fn subscribe_coalesced_throttles_timeline_and_fleet_bursts_with_leading_edge() {
    struct CountSub {
        fleet_count: AtomicU64,
        timeline_count: AtomicU64,
    }
    impl CoreEventSubscriber for CountSub {
        fn on_notification(&self, event: CoreNotification) {
            match event {
                CoreNotification::FleetChanged { .. } => {
                    self.fleet_count.fetch_add(1, Ordering::SeqCst);
                }
                CoreNotification::TimelineChanged { .. } => {
                    self.timeline_count.fetch_add(1, Ordering::SeqCst);
                }
                _ => {}
            }
        }
    }

    let core = OrbitAppCore::open_in_memory().expect("open core");
    let counter = Arc::new(CountSub {
        fleet_count: AtomicU64::new(0),
        timeline_count: AtomicU64::new(0),
    });
    core.subscribe_coalesced(30, counter.clone());

    // FleetChanged emits leading-edge immediately and coalesces rapid bursts into a trailing flush
    core.emit(|revision| CoreNotification::FleetChanged { revision });
    core.emit(|revision| CoreNotification::FleetChanged { revision });
    assert_eq!(counter.fleet_count.load(Ordering::SeqCst), 1);

    // Emit 10 rapid TimelineChanged events for the same agent -> 1 immediate + 1 trailing flush
    for _ in 0..10 {
        core.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: "h1".into(),
            agent_id: "a1".into(),
        });
    }
    assert_eq!(counter.timeline_count.load(Ordering::SeqCst), 1);
    std::thread::sleep(Duration::from_millis(85));
    assert_eq!(counter.fleet_count.load(Ordering::SeqCst), 2);
    assert_eq!(counter.timeline_count.load(Ordering::SeqCst), 2);
}

#[test]
fn markdown_cache_keys_isolate_different_agents_on_same_host() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_cache".into(),
        hostname: "cache-box".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    // Same seq=1, same length (11 bytes), streaming=false, different markdown blocks!
    core.handle_inbound_wire(
        "host_cache",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_one".into(),
                turn_id: None,
                timestamp: Utc::now(),
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "# Heading 1".into(),
                    streaming: false,
                },
            }),
        },
    );
    core.handle_inbound_wire(
        "host_cache",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_two".into(),
                turn_id: None,
                timestamp: Utc::now(),
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m2".into(),
                    text: "`codeblock`".into(),
                    streaming: false,
                },
            }),
        },
    );

    let tl1 = core.agent_timeline("host_cache", "ag_one");
    let tl2 = core.agent_timeline("host_cache", "ag_two");
    match (&tl1.items[0], &tl2.items[0]) {
        (
            TimelineItemView::AssistantMessage { blocks: b1, .. },
            TimelineItemView::AssistantMessage { blocks: b2, .. },
        ) => {
            assert!(matches!(b1[0], RichBlockView::Heading { .. }));
            assert!(matches!(b2[0], RichBlockView::Paragraph { .. }));
        }
        other => panic!("unexpected timeline items: {other:?}"),
    }
}

#[test]
fn remote_host_attachment_upload_rejects_disconnected_and_legacy_daemon() {
    assert!(!version_supports_remote_attachments("0.3.2"));
    assert!(version_supports_remote_attachments("0.3.3"));
    assert!(version_supports_remote_attachments("v0.3.3-rc1"));
    assert!(version_supports_remote_attachments("0.4.0"));

    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_remote_att".into(),
        hostname: "devbox".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: Some("ws://127.0.0.1:7878".into()),
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let err = core
        .runtime
        .block_on(core.stage_attachment_on_host(
            "host_remote_att",
            "shot.png",
            b"png-bytes".to_vec(),
        ))
        .expect_err("disconnected remote host must not fall back to local disk");
    assert!(err.contains("disconnected"));
}

#[test]
fn status_changed_error_projects_to_error_notice_in_timeline_and_delta() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_err_vis".into(),
        hostname: "mac-studio".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    let uri = offer.to_qr_uri().expect("uri");
    core.pair_host(&uri).expect("pair");

    let now = chrono::Utc::now();
    core.handle_inbound_wire(
        "host_err_vis",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_1".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "hello".into(),
                    badges: Vec::new(),
                },
            }],
        },
    );

    core.handle_inbound_wire(
        "host_err_vis",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::StatusChanged {
                    status: AgentStatus::Error {
                        message: "Prompt rejected while awaiting question answer".into(),
                        recoverable: true,
                    },
                },
            }),
        },
    );

    let full = core.agent_timeline("host_err_vis", "ag_1");
    assert!(full.items.iter().any(|it| matches!(
        it,
        TimelineItemView::Notice {
            seq: 2,
            level,
            message,
            ..
        } if level == "error" && message == "Prompt rejected while awaiting question answer"
    )));

    let delta = core.agent_timeline_delta("host_err_vis", "ag_1", 1);
    assert_eq!(delta.latest_seq, 2);
    assert_eq!(delta.upserted_items.len(), 1);
    assert!(matches!(
        &delta.upserted_items[0],
        TimelineItemView::Notice {
            seq: 2,
            level,
            message,
            ..
        } if level == "error" && message == "Prompt rejected while awaiting question answer"
    ));
}

#[test]
fn rpc_error_for_existing_agent_resets_pending_status_and_surfaces_in_delta() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = PairingOffer {
        host_id: "host_rpc_err".into(),
        hostname: "mac-studio".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    let uri = offer.to_qr_uri().expect("uri");
    core.pair_host(&uri).expect("pair");

    let now = chrono::Utc::now();
    core.handle_inbound_wire(
        "host_rpc_err",
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![AgentSummary {
                agent_id: "ag_existing".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/proj".into(),
                title: "Existing".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 5,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }],
        },
    );
    core.handle_inbound_wire(
        "host_rpc_err",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_existing".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_existing".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m5".into(),
                    text: "ready".into(),
                    streaming: false,
                },
            }],
        },
    );

    core.send_prompt("host_rpc_err", "ag_existing", "follow up");
    let req_id = {
        let pending = core
            .store
            .list_pending_outbox("host_rpc_err")
            .expect("list");
        assert_eq!(pending.len(), 1);
        match &serde_json::from_str::<WireMessage>(&pending[0].payload_json).expect("wire") {
            WireMessage::SendPrompt(req) => req.request_id,
            other => panic!("unexpected outbox msg: {other:?}"),
        }
    };

    core.handle_inbound_wire(
        "host_rpc_err",
        WireMessage::RpcError {
            request_id: Some(req_id),
            code: "send_prompt_failed".into(),
            message: "agent session not active".into(),
        },
    );

    let delta = core.agent_timeline_delta("host_rpc_err", "ag_existing", 5);
    assert_eq!(
        delta.latest_seq, 5,
        "synthetic seq=0 notice must not advance daemon latest_seq"
    );
    let agent_card = delta.agent.expect("agent card");
    assert!(!agent_card.is_running);
    assert_eq!(agent_card.status_label, "Error");
    assert!(delta.upserted_items.iter().any(|it| matches!(
        it,
        TimelineItemView::Notice {
            seq: 0,
            level,
            message,
            ..
        } if level == "error" && message.contains("agent session not active")
    )));
}

#[test]
fn projects_autonomous_wakeup_and_legacy_provider_warnings_as_notices() {
    let core = OrbitAppCore::open_in_memory().expect("in-memory core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("write");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "host_warn".into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_w".into(),
            AgentSummary {
                agent_id: "ag_w".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp".into(),
                title: "Test".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 3,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
        guard.insert("host_warn".into(), mem);
    }

    core.handle_inbound_wire(
        "host_warn",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_w".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_w".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m1".into(),
                        text: "\n⚠ API error (attempt 1): dial tcp i/o timeout\n".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag_w".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::StatusChanged {
                        status: AgentStatus::AutonomousWakeup {
                            turn_id: "wk1".into(),
                            source: "background_task".into(),
                        },
                    },
                },
                TimelineEvent {
                    seq: 3,
                    epoch: 1,
                    agent_id: "ag_w".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m2".into(),
                        text: "Normal assistant reply with ⚠ symbol inline.".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 4,
                    epoch: 1,
                    agent_id: "ag_w".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::StatusChanged {
                        status: AgentStatus::Waiting {
                            turn_id: Some("bgwait_1".into()),
                            waiting_on: orbit_protocol::AgentWaitingSummary {
                                background_tasks: 3,
                                ..Default::default()
                            },
                        },
                    },
                },
            ],
        },
    );

    let full = core.agent_timeline("host_warn", "ag_w");
    assert!(full.items.iter().any(|it| matches!(
        it,
        TimelineItemView::Notice { seq: 1, level, message, .. }
            if level == "warning" && message.contains("i/o timeout")
    )));
    assert!(full.items.iter().any(|it| matches!(
        it,
        TimelineItemView::Notice { seq: 2, level, message, .. }
            if level == "wakeup" && message.contains("background task")
    )));
    assert!(full.items.iter().any(|it| matches!(
        it,
        TimelineItemView::AssistantMessage { seq: 3, text, .. }
            if text.contains("Normal assistant reply")
    )));
    // Passive `waiting:*` transitions must NOT emit a duplicate `WakeupDivider` notice row!
    assert!(
        !full
            .items
            .iter()
            .any(|it| matches!(it, TimelineItemView::Notice { seq: 4, .. }))
    );
}

#[test]
fn outline_survives_tail_paging_and_tracks_live_edits_without_streaming_resends() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let host = "outline_host";
    let agent = "outline_agent";
    let offer = PairingOffer {
        host_id: host.into(),
        hostname: host.into(),
        label: None,
        daemon_pubkey_b64: orbit_crypto::HostIdentityKeypair::generate()
            .expect("keypair")
            .public_key_b64,
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "test".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");
    let prompt = |seq, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: agent.into(),
        turn_id: None,
        timestamp: Utc::now(),
        payload: TimelinePayload::UserPrompt {
            message_id: format!("u{seq}"),
            text: text.into(),
            badges: vec![],
        },
    };
    let anchor = |seq, text: &str| TimelineOutlinePrompt {
        seq,
        preview: text.into(),
    };
    let catchup = |events, outline_prompts| WireMessage::TimelineCatchup {
        request_id: Uuid::new_v4(),
        agent_id: agent.into(),
        has_more: false,
        has_older_history: true,
        events,
        outline_prompts,
    };
    let previews = |view: &SessionInsightsView| {
        view.outline_prompts
            .iter()
            .map(|p| (p.seq, p.preview.clone()))
            .collect::<Vec<_>>()
    };

    // A cached page or old daemon still yields useful anchors.
    core.handle_inbound_wire(host, catchup(vec![prompt(10, "tail")], vec![]));
    let tail = core.agent_stage_delta(host, agent, 0);
    assert_eq!(previews(&tail.insights), [(10, "tail".into())]);

    core.handle_inbound_wire(
        host,
        catchup(
            vec![],
            vec![anchor(5, "middle"), anchor(1, "first"), anchor(5, "middle")],
        ),
    );
    let full = core.agent_stage_delta_windowed(
        host,
        agent,
        tail.revision,
        Some(tail.aux_revision),
        None,
        None,
    );
    assert!(full.aux_revision > tail.aux_revision);
    assert_eq!(full.total_turn_count, 1);
    assert_eq!(
        previews(&full.insights),
        [
            (1, "first".into()),
            (5, "middle".into()),
            (10, "tail".into())
        ]
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![prompt(5, "middle")],
            has_more_older: true,
        },
    );
    for (seq, text) in [
        (20, "later"),
        (15, "new"),
        (20, "updated"),
        (25, "/compact"),
    ] {
        core.handle_inbound_wire(
            host,
            WireMessage::TimelineLive {
                event: Box::new(prompt(seq, text)),
            },
        );
    }
    let live = core.agent_stage_delta(host, agent, full.revision);
    assert_eq!(
        previews(&live.insights),
        [
            (1, "first".into()),
            (5, "middle".into()),
            (10, "tail".into()),
            (15, "new".into()),
            (20, "updated".into())
        ]
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                payload: TimelinePayload::AssistantMessage {
                    item_id: "reply".into(),
                    text: "stream".into(),
                    streaming: true,
                },
                ..prompt(26, "")
            }),
        },
    );
    let stream = core.agent_stage_delta_windowed(
        host,
        agent,
        live.revision,
        Some(live.aux_revision),
        None,
        None,
    );
    assert!(stream.aux_unchanged);
    assert_eq!(stream.aux_revision, live.aux_revision);
    assert!(stream.insights.outline_prompts.is_empty());

    // The only event on a budget-limited tail page may be the streaming reply itself.
    let stream_only = "assistant_only_tail";
    let reply = |text: &str| TimelineEvent {
        agent_id: stream_only.into(),
        payload: TimelinePayload::AssistantMessage {
            item_id: "reply".into(),
            text: text.into(),
            streaming: true,
        },
        ..prompt(40, "")
    };
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: stream_only.into(),
            has_more: false,
            has_older_history: true,
            events: vec![reply("start")],
            outline_prompts: vec![anchor(1, "off-page")],
        },
    );
    let initial = core.agent_stage_delta(host, stream_only, 0);
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(reply("start more")),
        },
    );
    let delta = core.agent_stage_delta_with_aux(
        host,
        stream_only,
        initial.revision,
        Some(initial.aux_revision),
    );
    assert!(delta.aux_unchanged);
    assert!(delta.insights.outline_prompts.is_empty());
}

#[test]
fn outline_anchors_never_decrease_as_content_grows_across_epoch_races_and_replica_hydration() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host = "h_outline_mono";
    let agent = "ag_outline_mono";
    let now = Utc::now();
    let make_agent = |latest_seq: u64, timeline_epoch: u64| AgentSummary {
        agent_id: agent.into(),
        workspace_id: "ws1".into(),
        cwd: "/repo".into(),
        title: "Outline Monotonic".into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "t1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        timeline_epoch,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
    };
    let offer = PairingOffer {
        host_id: host.into(),
        hostname: host.into(),
        label: None,
        daemon_pubkey_b64: orbit_crypto::HostIdentityKeypair::generate()
            .expect("keypair")
            .public_key_b64,
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "test".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");
    {
        let mut guard = core.hosts.write().expect("lock");
        guard
            .get_mut(host)
            .expect("paired host")
            .agents
            .insert(agent.into(), make_agent(40, 0));
    }

    let prompt = |seq: u64, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: agent.into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: format!("u{seq}"),
            text: text.into(),
            badges: vec![],
        },
    };
    let reply = |seq: u64, id: &str, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: agent.into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: id.into(),
            text: text.into(),
            streaming: false,
        },
    };
    let seqs_of = |view: &SessionInsightsView| -> Vec<u64> {
        view.outline_prompts.iter().map(|p| p.seq).collect()
    };

    // 1. Legacy daemon starts with 4 prompts fitting inside the tail page.
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![
                prompt(10, "p1"),
                prompt(20, "p2"),
                prompt(30, "p3"),
                prompt(40, "p4"),
            ],
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
        },
    );
    let d0 = core.agent_stage_delta(host, agent, 0);
    assert_eq!(seqs_of(&d0.insights), vec![10, 20, 30, 40]);

    // 2. Live prompt #5 streams in, then an out-of-order AgentUpdated arrives with stale
    //    latest_seq (40 < 50) while timeline_epoch is unchanged: must NOT wipe or shrink anchors!
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(prompt(50, "p5")),
        },
    );
    core.handle_inbound_wire(
        host,
        WireMessage::AgentUpdated {
            agent: Box::new(make_agent(40, 0)),
        },
    );
    let d_race = core.agent_stage_delta(host, agent, 0);
    assert_eq!(seqs_of(&d_race.insights), vec![10, 20, 30, 40, 50]);

    // 3. Content grows further (late finalization bumps timeline_epoch 0 -> 1); legacy daemon
    //    returns a smaller tail window (only prompts 40, 50, 60) with `outline_prompts: []`
    //    and `has_older_history: true`: anchor count MUST NOT decrease (stays 6: 10..60)!
    core.handle_inbound_wire(
        host,
        WireMessage::AgentUpdated {
            agent: Box::new(make_agent(65, 1)),
        },
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![
                prompt(40, "p4"),
                prompt(50, "p5"),
                prompt(60, "p6"),
                reply(65, "r6", "done"),
            ],
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
        },
    );
    let d_epoch1 = core.agent_stage_delta(host, agent, 0);
    assert_eq!(seqs_of(&d_epoch1.insights), vec![10, 20, 30, 40, 50, 60]);

    // 4. Even heavier turn bumps timeline_epoch 1 -> 2; tail page now covers ONLY prompt 70!
    //    Anchor count STILL never decreases (all 7: 10..70 preserved)!
    core.handle_inbound_wire(
        host,
        WireMessage::AgentUpdated {
            agent: Box::new(make_agent(400, 2)),
        },
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![prompt(70, "p7"), reply(400, "r7", "heavy")],
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
        },
    );
    let d_epoch2 = core.agent_stage_delta(host, agent, 0);
    assert_eq!(
        seqs_of(&d_epoch2.insights),
        vec![10, 20, 30, 40, 50, 60, 70]
    );

    // 5. Delayed modern catchup arriving AFTER a newer live prompt (seq 80) must preserve seq 80.
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(prompt(80, "p8")),
        },
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![],
            has_more: false,
            has_older_history: true,
            outline_prompts: vec![
                TimelineOutlinePrompt {
                    seq: 10,
                    preview: "p1".into(),
                },
                TimelineOutlinePrompt {
                    seq: 20,
                    preview: "p2".into(),
                },
                TimelineOutlinePrompt {
                    seq: 30,
                    preview: "p3".into(),
                },
                TimelineOutlinePrompt {
                    seq: 40,
                    preview: "p4".into(),
                },
                TimelineOutlinePrompt {
                    seq: 50,
                    preview: "p5".into(),
                },
                TimelineOutlinePrompt {
                    seq: 60,
                    preview: "p6".into(),
                },
                TimelineOutlinePrompt {
                    seq: 70,
                    preview: "p7".into(),
                },
            ],
        },
    );
    let d_delayed = core.agent_stage_delta(host, agent, 0);
    assert_eq!(
        seqs_of(&d_delayed.insights),
        vec![10, 20, 30, 40, 50, 60, 70, 80]
    );

    // 6. Modern daemon remote rewind via epoch bump replaces fallback with authoritative outline.
    core.handle_inbound_wire(
        host,
        WireMessage::AgentUpdated {
            agent: Box::new(make_agent(25, 3)),
        },
    );
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent.into(),
            events: vec![prompt(10, "p1"), prompt(20, "p2")],
            has_more: false,
            has_older_history: false,
            outline_prompts: vec![
                TimelineOutlinePrompt {
                    seq: 10,
                    preview: "p1".into(),
                },
                TimelineOutlinePrompt {
                    seq: 20,
                    preview: "p2".into(),
                },
            ],
        },
    );
    let d_modern_rewind = core.agent_stage_delta(host, agent, 0);
    assert_eq!(seqs_of(&d_modern_rewind.insights), vec![10, 20]);

    // 7. Cold replica hydration on a >300-event session must immediately hydrate pre-tail
    //    outline prompts from `client_replica_events` even though memory only loads 300 events.
    let rep_agent = "ag_replica_350";
    let mut replica_events = Vec::new();
    replica_events.push(TimelineEvent {
        seq: 1,
        epoch: 1,
        agent_id: rep_agent.into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "rep_u1".into(),
            text: "pre-tail first".into(),
            badges: vec![],
        },
    });
    replica_events.push(TimelineEvent {
        seq: 2,
        epoch: 1,
        agent_id: rep_agent.into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "rep_u2".into(),
            text: "pre-tail second".into(),
            badges: vec![],
        },
    });
    for seq in 3..=349u64 {
        replica_events.push(TimelineEvent {
            seq,
            epoch: 1,
            agent_id: rep_agent.into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::Notice {
                level: "info".into(),
                message: format!("event {seq}"),
            },
        });
    }
    replica_events.push(TimelineEvent {
        seq: 350,
        epoch: 1,
        agent_id: rep_agent.into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "rep_u3".into(),
            text: "tail third".into(),
            badges: vec![],
        },
    });
    core.store
        .upsert_replica_timeline_events_batch_for_host(host, &replica_events)
        .expect("seed replica");
    let rep_stage = core.agent_stage_delta(host, rep_agent, 0);
    assert_eq!(seqs_of(&rep_stage.insights), vec![1, 2, 350]);
}

#[test]
fn agent_updated_closed_and_deleted_prune_stale_pending_permissions() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h1".into(),
            hostname: "dev".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_child".into(),
            AgentSummary {
                agent_id: "ag_child".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Child".into(),
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::AwaitingPermission {
                    turn_id: "t1".into(),
                    request_id: "perm_stale".into(),
                },
                parent_agent_id: Some("ag_parent".into()),
                parent_host_id: None,
                latest_seq: 10,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::Permission,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                task_summary: None,
                cluster_suggestion: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: Vec::new(),
            },
        );
        mem.pending_permissions.push(PendingPermissionSummary {
            agent_id: "ag_child".into(),
            agent_title: "Child".into(),
            workspace_id: "ws1".into(),
            request_id: "perm_stale".into(),
            title: "AskUserQuestion".into(),
            detail: ToolCallDetail::Shell {
                command: "echo hi".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            created_at: now,
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
        });
        mem.pending_permissions.push(PendingPermissionSummary {
            agent_id: "ag_other".into(),
            agent_title: "Other".into(),
            workspace_id: "ws1".into(),
            request_id: "perm_other".into(),
            title: "Shell".into(),
            detail: ToolCallDetail::Shell {
                command: "ls".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into()],
            created_at: now,
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
        });
        guard.insert("h1".into(), mem);
    }

    let mut closed = core.hosts.read().expect("lock")["h1"].agents["ag_child"].clone();
    closed.status = AgentStatus::Closed;
    closed.attention = AttentionState::None;
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentUpdated {
            agent: Box::new(closed),
        },
    );

    let detail = core.host_detail("h1").expect("detail");
    assert_eq!(detail.pending_permissions.len(), 1);
    assert_eq!(detail.pending_permissions[0].agent_id, "ag_other");

    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentDeleted {
            agent_id: "ag_other".into(),
        },
    );
    let detail_after_del = core.host_detail("h1").expect("detail");
    assert!(detail_after_del.pending_permissions.is_empty());
}

#[test]
fn fleet_sidebar_thread_prefs_opt_migration_and_multislot_terminal() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h1".into(),
            hostname: "dev".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.workspaces.push(WorkspaceSummary {
            workspace_id: "ws1".into(),
            cwd: "/work/orbit".into(),
            project_root: None,
            title: "orbit".into(),
            mission_goal: None,
            is_worktree: false,
            git_branch: Some("main".into()),
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        });
        guard.insert("h1".into(), mem);
    }

    // First AgentsSnapshot hydrates existing agent without unread badge
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![AgentSummary {
                agent_id: "ag_old".into(),
                workspace_id: "ws1".into(),
                cwd: "/work/orbit".into(),
                title: "Existing".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 10,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }],
        },
    );
    let detail = core.host_detail("h1").expect("detail");
    assert!(!detail.agents[0].is_unread);

    // Pin optimistic session and verify migration on AgentCreated
    let req_id = Uuid::new_v4();
    let opt_id = format!("opt_{req_id}");
    {
        let mut guard = core.hosts.write().expect("lock");
        let h = guard.get_mut("h1").expect("h1");
        h.optimistic_by_req_id.insert(req_id, opt_id.clone());
        h.agents.insert(
            opt_id.clone(),
            AgentSummary {
                agent_id: opt_id.clone(),
                workspace_id: "ws1".into(),
                cwd: "/work/orbit".into(),
                title: "Draft".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Initializing,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
    }
    assert!(core.toggle_pin_agent("h1", &opt_id));
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentCreated {
            request_id: req_id,
            agent: Box::new(AgentSummary {
                agent_id: "ag_real".into(),
                workspace_id: "ws1".into(),
                cwd: "/work/orbit".into(),
                title: "Draft".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 3,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }),
        },
    );

    let sidebar = core.fleet_sidebar(
        crate::sidebar::SidebarProjectSort::Recent,
        crate::sidebar::SidebarThreadFilter::All,
        "",
        Some("h1"),
        Some("ag_old"),
        Some("/work/orbit"),
    );
    assert_eq!(sidebar.pinned_conversations.len(), 1);
    assert_eq!(sidebar.pinned_conversations[0].agent.agent_id, "ag_real");
    assert!(sidebar.pinned_conversations[0].is_unread);
    core.mark_agent_seen("h1", "ag_real", 3);
    let sidebar_after_seen = core.fleet_sidebar(
        crate::sidebar::SidebarProjectSort::Recent,
        crate::sidebar::SidebarThreadFilter::All,
        "",
        Some("h1"),
        Some("ag_old"),
        Some("/work/orbit"),
    );
    assert!(!sidebar_after_seen.pinned_conversations[0].is_unread);

    // Multi-slot terminal isolation & StripTerminalBytesSubscriber
    let received = Arc::new(Mutex::new(Vec::new()));
    struct CapturingSub(Arc<Mutex<Vec<CoreNotification>>>);
    impl CoreEventSubscriber for CapturingSub {
        fn on_notification(&self, event: CoreNotification) {
            if let Ok(mut g) = self.0.lock() {
                g.push(event);
            }
        }
    }
    core.subscribe_with_options(
        SubscribeOptions {
            min_interval_ms: 0,
            include_terminal_raw_bytes: false,
        },
        Arc::new(CapturingSub(Arc::clone(&received))),
    );

    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 1,
            data: b"slot-one".to_vec(),
        },
    );
    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"slot-two".to_vec(),
        },
    );
    let s1 = core.terminal_screen_slot("h1", 1).expect("slot 1");
    let s2 = core.terminal_screen_slot("h1", 2).expect("slot 2");
    let row_contains = |screen: &TerminalScreenView, needle: &str| {
        screen.rows_data.iter().any(|r| {
            r.spans
                .iter()
                .map(|sp| sp.text.as_str())
                .collect::<String>()
                .contains(needle)
        })
    };
    assert!(row_contains(&s1, "slot-one"));
    assert!(!row_contains(&s1, "slot-two"));
    assert!(row_contains(&s2, "slot-two"));

    let notes = received.lock().expect("notes");
    assert!(notes.iter().any(|n| matches!(
        n,
        CoreNotification::TerminalChanged { slot: 2, raw_bytes, .. } if raw_bytes.is_empty()
    )));
}

#[test]
fn terminal_binary_subscriber_delivers_exact_raw_bytes_filters_and_cleans_up() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let make_host = |id: &str| {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: id.into(),
            hostname: format!("{id}-host"),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.slot_terminal_ids.insert(1, "term-a".into());
        mem.slot_terminal_ids.insert(2, "term-b".into());
        mem
    };

    {
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts.insert("h1".into(), make_host("h1"));
        hosts.insert("h2".into(), make_host("h2"));
    }

    // Seed history before subscribing so replay ordering is also verified
    let snapshot_bytes = b"\x1b[32mprompt$\x1b[0m ".to_vec();
    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Snapshot {
            slot: 1,
            data: snapshot_bytes.clone(),
        },
    );

    let rx_h1_a = core.subscribe_terminal_binary("h1", "term-a");
    let rx_h1_b = core.subscribe_terminal_binary("h1", "term-b");
    let rx_h2_a = core.subscribe_terminal_binary("h2", "term-a");
    assert_eq!(core.active_terminal_binary_subscriber_count(), 3);

    // Late subscriber for h1/term-a receives exact replay bytes first
    assert_eq!(rx_h1_a.try_recv(), Some(snapshot_bytes));
    assert_eq!(rx_h1_b.try_recv(), None);
    assert_eq!(rx_h2_a.try_recv(), None);

    // Non-UTF-8 + ANSI raw binary chunks must pass through byte-for-byte untouched
    let raw_chunk_a = vec![0x1b, b'[', b'1', b'm', 0x00, 0xff, 0xfe, b'A', b'\r', b'\n'];
    let raw_chunk_b = b"terminal-b-only".to_vec();
    let raw_chunk_h2 = b"host-two-only".to_vec();

    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 1,
            data: raw_chunk_a.clone(),
        },
    );
    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: raw_chunk_b.clone(),
        },
    );
    core.handle_inbound_terminal(
        "h2",
        TerminalBinaryFrame::Output {
            slot: 1,
            data: raw_chunk_h2.clone(),
        },
    );

    assert_eq!(rx_h1_a.try_recv(), Some(raw_chunk_a));
    assert_eq!(rx_h1_b.try_recv(), Some(raw_chunk_b));
    assert_eq!(rx_h2_a.try_recv(), Some(raw_chunk_h2));

    // Explicit unsubscribe immediately cleans up and stops delivery
    let sub_id_a = rx_h1_a.subscription_id().to_string();
    assert!(core.unsubscribe_terminal_binary(&sub_id_a));
    assert!(!core.unsubscribe_terminal_binary(&sub_id_a));
    assert_eq!(core.active_terminal_binary_subscriber_count(), 2);

    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 1,
            data: b"after-unsub".to_vec(),
        },
    );
    assert_eq!(rx_h1_a.try_recv(), None);

    // kill_terminal cleans up matching subscribers while preserving other hosts/terminals
    core.kill_terminal("h1", "term-b");
    assert_eq!(core.active_terminal_binary_subscriber_count(), 1);
    core.handle_inbound_terminal(
        "h1",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"after-kill".to_vec(),
        },
    );
    assert_eq!(rx_h1_b.try_recv(), None);

    // Dropping receiver marks closed and cleans up automatically
    drop(rx_h2_a);
    assert_eq!(core.active_terminal_binary_subscriber_count(), 0);
}

#[test]
fn terminal_binary_receiver_async_recv_wakes_and_exits_on_unsubscribe() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_async".into(),
            hostname: "async-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.slot_terminal_ids.insert(1, "term-async".into());
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_async".into(), mem);
    }

    let mut rx = core.subscribe_terminal_binary("h_async", "term-async");
    let sub_id = rx.subscription_id().to_string();
    let core_clone = Arc::clone(&core);

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .expect("test runtime");

    rt.block_on(async move {
        let producer = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(15)).await;
            core_clone.handle_inbound_terminal(
                "h_async",
                TerminalBinaryFrame::Output {
                    slot: 1,
                    data: b"hello-binary".to_vec(),
                },
            );
            tokio::time::sleep(Duration::from_millis(15)).await;
            core_clone.unsubscribe_terminal_binary(&sub_id);
        });

        let first = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("first chunk timeout");
        assert_eq!(first, Some(b"hello-binary".to_vec()));

        let closed = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("close wakeup timeout");
        assert_eq!(closed, None);

        producer.await.expect("producer join");
    });

    assert_eq!(core.active_terminal_binary_subscriber_count(), 0);
}

#[test]
fn terminal_reconnect_reattaches_active_slots_and_invalidates_stale_session_gen() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_reconn".into(),
            hostname: "reconn-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session_gen = 1;
        mem.connecting_in_flight = true;
        mem.slot_terminal_ids.insert(1, "term-detached-a".into());
        mem.slot_attach_dispatched_gen.insert(1, 1);
        mem.slot_confirmed_gen.insert(1, 1);
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_reconn".into(), mem);
    }

    // Subscribe to both an already-slotted detached terminal AND an unslotted active terminal
    let _rx_a = core.subscribe_terminal_binary("h_reconn", "term-detached-a");
    let _rx_b = core.subscribe_terminal_binary("h_reconn", "term-detached-b");

    // Simulate disconnect & reconnect advancing session_gen from 1 -> 2
    let attaches = {
        let mut hosts = core.hosts.write().expect("hosts write");
        let h = hosts.get_mut("h_reconn").expect("host");
        h.session_gen = 2;
        h.slot_attach_dispatched_gen.clear();
        h.slot_confirmed_gen.clear();
        core.collect_reconnect_terminal_attaches("h_reconn", h, 2, &[])
    };

    assert_eq!(attaches.len(), 2);
    assert!(
        attaches
            .iter()
            .any(|(_, slot, tid)| *slot == 1 && tid == "term-detached-a"),
        "existing slot 1 must be preserved and reattached on reconnect"
    );
    assert!(
        attaches
            .iter()
            .any(|(_, slot, tid)| *slot == 2 && tid == "term-detached-b"),
        "active binary subscriber without a slot must receive slot 2 without colliding with slot 1"
    );

    // Now verify ensure_terminal_attached re-dispatches when binding is from stale session_gen
    {
        let mut hosts = core.hosts.write().expect("hosts write");
        let h = hosts.get_mut("h_reconn").expect("host");
        h.session_gen = 3;
        h.transient_requests.clear();
    }
    let reused_slot = core
        .ensure_terminal_attached("h_reconn", "term-detached-a")
        .expect("slot");
    assert_eq!(reused_slot, 1);
    let hosts = core.hosts.read().expect("hosts read");
    let h = hosts.get("h_reconn").expect("host");
    assert!(
            h.transient_requests.iter().any(|m| matches!(
                m,
                WireMessage::AttachTerminal { terminal_id, slot: 1, .. } if terminal_id == "term-detached-a"
            )),
            "stale pre-reconnect binding must queue fresh AttachTerminal for new session_gen"
        );
}

#[test]
fn terminal_input_and_resize_queue_until_attach_confirmed_and_preserve_other_slots() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_order".into(),
            hostname: "order-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session_gen = 4;
        mem.connecting_in_flight = true;
        // Detached floating terminal A already owns slot 1
        mem.slot_terminal_ids.insert(1, "term-a".into());
        mem.slot_attach_dispatched_gen.insert(1, 4);
        mem.slot_confirmed_gen.insert(1, 4);
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_order".into(), mem);
    }

    // Newly attaching terminal B allocates slot 2 (never colliding with floating slot 1)
    let slot_b = core
        .ensure_terminal_attached("h_order", "term-b")
        .expect("slot b");
    assert_eq!(slot_b, 2);

    // Input and multiple resizes before TerminalAttached confirmation must queue on slot 2
    core.resize_terminal_by_id("h_order", "term-b", 80, 24);
    core.send_terminal_input_by_id("h_order", "term-b", b"ls\n".to_vec());
    core.resize_terminal_by_id("h_order", "term-b", 120, 40);

    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_order").expect("host");
        let q = h
            .pending_slot_frames
            .get(&2)
            .expect("pending slot 2 frames");
        // Two resizes coalesce into latest (120x40), keeping input ordered cleanly
        assert_eq!(q.len(), 2);
        assert!(matches!(
            q.front(),
            Some(TerminalBinaryFrame::Input { slot: 2, data }) if data == b"ls\n"
        ));
        assert!(matches!(
            q.back(),
            Some(TerminalBinaryFrame::Resize {
                slot: 2,
                cols: 120,
                rows: 40
            })
        ));
    }

    // Daemon confirms TerminalAttached for slot 2 (echoing the queued AttachTerminal request_id)
    // -> marks slot_confirmed_gen and drains pending frames.
    let attach_req_id = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_order").expect("host");
        h.transient_requests
            .iter()
            .rev()
            .find_map(|m| match m {
                WireMessage::AttachTerminal {
                    request_id,
                    terminal_id,
                    slot: 2,
                } if terminal_id == "term-b" => Some(*request_id),
                _ => None,
            })
            .expect("queued AttachTerminal request_id for term-b")
    };
    core.handle_inbound_wire(
        "h_order",
        WireMessage::TerminalAttached {
            request_id: attach_req_id,
            terminal: TerminalSummary {
                terminal_id: "term-b".into(),
                title: "shell-b".into(),
                cwd: "/tmp".into(),
                cols: 120,
                rows: 40,
                created_at: Utc::now(),
            },
            slot: 2,
        },
    );

    let hosts = core.hosts.read().expect("hosts read");
    let h = hosts.get("h_order").expect("host");
    assert_eq!(h.slot_confirmed_gen.get(&2), Some(&4));
    assert!(!h.pending_slot_frames.contains_key(&2));
    // Slot 1 (floating terminal A) remained completely untouched
    assert_eq!(
        h.slot_terminal_ids.get(&1).map(String::as_str),
        Some("term-a")
    );
}

#[test]
fn terminal_slot_rebind_drops_output_until_matching_attach() {
    const HOST: &str = "terminal-rebind";
    const SLOT: u8 = 2;
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    let (session, _out) = HostSessionHandle::new_test_channel();
    state.session = Some(session);
    state.slot_terminal_ids.insert(SLOT, "term_a".into());
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);

    let output = |data: &[u8]| {
        core.handle_inbound_terminal(
            HOST,
            TerminalBinaryFrame::Output {
                slot: SLOT,
                data: data.to_vec(),
            },
        );
    };
    let confirm = |request_id| {
        core.handle_inbound_wire(
            HOST,
            WireMessage::TerminalAttached {
                request_id,
                terminal: TerminalSummary {
                    terminal_id: "term_b".into(),
                    title: "repo B".into(),
                    cwd: "/tmp/repo_b".into(),
                    cols: 80,
                    rows: 24,
                    created_at: Utc::now(),
                },
                slot: SLOT,
            },
        );
    };
    let pending_request =
        || core.hosts.read().expect("hosts")[HOST].pending_slot_attach_by_slot[&SLOT].request_id;
    let screen_text = || {
        core.terminal_screen_delta_slot(HOST, SLOT, 0)
            .expect("slot 2 screen")
            .changed_rows
            .iter()
            .flat_map(|row| row.spans.iter().map(|span| span.text.as_str()))
            .collect::<String>()
    };

    core.attach_terminal(HOST, "term_b", SLOT);
    let superseded = pending_request();
    core.attach_terminal(HOST, "term_b", SLOT);
    let request_id = pending_request();
    confirm(superseded);
    output(b"REPO_A_LEAK");
    assert!(!screen_text().contains("REPO_A_LEAK"));
    assert!(
        !core.hosts.read().expect("hosts")[HOST]
            .terminal_raw_history
            .contains_key("term_b")
    );

    confirm(request_id);
    output(b"REPO_B_OUTPUT");
    assert!(screen_text().contains("REPO_B_OUTPUT"));
    assert_eq!(
        core.hosts.read().expect("hosts")[HOST].terminal_raw_history["term_b"],
        b"REPO_B_OUTPUT"
    );

    // Mismatched active TerminalAttached clears pending attach, drop gate, and binding, and blocks slot.
    core.attach_terminal(HOST, "term_c", SLOT);
    let mismatch_req = pending_request();
    core.handle_inbound_wire(
        HOST,
        WireMessage::TerminalAttached {
            request_id: mismatch_req,
            terminal: TerminalSummary {
                terminal_id: "term_wrong".into(),
                title: "wrong".into(),
                cwd: "/tmp/wrong".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: SLOT,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = &hosts[HOST];
        assert!(!h.pending_slot_attach_by_slot.contains_key(&SLOT));
        assert!(!h.rebinding_drop_slots.contains_key(&SLOT));
        assert!(!h.slot_terminal_ids.contains_key(&SLOT));
        assert!(h.blocked_terminal_slots.contains(&SLOT));
    }

    // Active RpcError clears pending attach, drop gate, and binding, and blocks slot.
    core.hosts
        .write()
        .expect("hosts")
        .get_mut(HOST)
        .expect("host")
        .slot_terminal_ids
        .insert(SLOT, "term_a".into());
    core.attach_terminal(HOST, "term_d", SLOT);
    let err_req = pending_request();
    core.handle_inbound_wire(
        HOST,
        WireMessage::RpcError {
            request_id: Some(err_req),
            code: "terminal_not_found".into(),
            message: "terminal does not exist".into(),
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = &hosts[HOST];
        assert!(!h.pending_slot_attach_by_slot.contains_key(&SLOT));
        assert!(!h.rebinding_drop_slots.contains_key(&SLOT));
        assert!(!h.slot_terminal_ids.contains_key(&SLOT));
        assert!(h.blocked_terminal_slots.contains(&SLOT));
    }
}

#[test]
fn terminal_slot_replace_buffers_until_matching_attach_and_handles_supersede_and_failure() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_replace".into(),
            hostname: "replace-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session_gen = 7;
        mem.connecting_in_flight = true;
        // Slot 3 already confirmed attached to old PTY
        mem.slot_terminal_ids.insert(3, "term-old".into());
        mem.slot_attach_dispatched_gen.insert(3, 7);
        mem.slot_confirmed_gen.insert(3, 7);
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_replace".into(), mem);
    }

    // 1. Replace slot 3 with create #1: immediately clears confirmed state and buffers batch-1 input.
    core.start_terminal_slot("h_replace", "/tmp/dir_b", 80, 24, 3);
    let req1 = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(
            !h.slot_confirmed_gen.contains_key(&3),
            "start_terminal_slot must sever old PTY confirmed passthrough immediately"
        );
        h.pending_slot_create_by_slot
            .get(&3)
            .map(|e| e.request_id)
            .expect("req1 tracked")
    };
    core.send_terminal_input_slot("h_replace", 3, b"BATCH1\n".to_vec());
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        let q = h.pending_slot_frames.get(&3).expect("batch1 buffered");
        assert_eq!(q.len(), 1);
    }

    // 2. Rapid second start_terminal_slot on slot 3 supersedes req1 and discards batch-1 input.
    core.start_terminal_slot("h_replace", "/tmp/dir_c", 90, 30, 3);
    let req2 = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(
            !h.pending_slot_frames.contains_key(&3),
            "second create must discard stale batch-1 buffered frames"
        );
        assert!(
            !h.pending_slot_create_by_req.contains_key(&req1),
            "superseded req1 must be removed from active in-flight create table"
        );
        let rid = h
            .pending_slot_create_by_slot
            .get(&3)
            .map(|e| e.request_id)
            .expect("req2 tracked");
        assert_ne!(rid, req1);
        rid
    };
    core.send_terminal_input_slot("h_replace", 3, b"BATCH2\n".to_vec());

    // 3a. R3-P1-1 Case 1: Stale TerminalAttached(req1) arrives BEFORE req2 -> ignored, BATCH2 stays queued!
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: req1,
            terminal: TerminalSummary {
                terminal_id: "term-stale-1".into(),
                title: "stale".into(),
                cwd: "/tmp/dir_b".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(!h.slot_confirmed_gen.contains_key(&3));
        assert_eq!(
            h.pending_slot_frames.get(&3).map(VecDeque::len),
            Some(1),
            "stale req1 attach must keep BATCH2 queued for req2"
        );
    }

    // 4. Matching TerminalAttached(req2) binds slot 3 and clears pending create.
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: req2,
            terminal: TerminalSummary {
                terminal_id: "term-new-2".into(),
                title: "new".into(),
                cwd: "/tmp/dir_c".into(),
                cols: 90,
                rows: 30,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert_eq!(h.slot_confirmed_gen.get(&3), Some(&7));
        assert_eq!(
            h.slot_terminal_ids.get(&3).map(String::as_str),
            Some("term-new-2")
        );
        assert_eq!(h.active_terminal_id.as_deref(), Some("term-new-2"));
        assert!(!h.pending_slot_create_by_slot.contains_key(&3));
    }

    // 3b. R3-P1-1 Case 2: Superseded TerminalAttached(req1) arrives AFTER req2 already settled ->
    //     MUST be rejected before generic bind path so slot 3 and active_terminal_id stay term-new-2!
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: req1,
            terminal: TerminalSummary {
                terminal_id: "term-stale-1".into(),
                title: "stale-late".into(),
                cwd: "/tmp/dir_b".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert_eq!(
            h.slot_terminal_ids.get(&3).map(String::as_str),
            Some("term-new-2"),
            "late superseded req1 MUST NOT overwrite settled slot 3"
        );
        assert_eq!(
            h.active_terminal_id.as_deref(),
            Some("term-new-2"),
            "late superseded req1 MUST NOT overwrite active_terminal_id"
        );
    }

    // 5. R3-P1-1 Case 3: Create #3 superseded by Create #4 which fails with RpcError, then stale
    //    TerminalAttached(req3) arrives -> MUST NOT bind term-stale-3 or unblock slot 3!
    core.start_terminal_slot("h_replace", "/tmp/dir_d", 80, 24, 3);
    let req3 = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_replace")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("req3 tracked")
    };
    core.start_terminal_slot("h_replace", "/nonexistent", 80, 24, 3);
    let req4 = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_replace")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("req4 tracked")
    };
    core.send_terminal_input_slot("h_replace", 3, b"NEVER_DELIVER\n".to_vec());
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::RpcError {
            request_id: Some(req4),
            code: "create_terminal_failed".into(),
            message: "cwd not found".into(),
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(!h.pending_slot_create_by_slot.contains_key(&3));
        assert!(!h.pending_slot_frames.contains_key(&3));
        assert!(h.blocked_terminal_slots.contains(&3));
    }
    // Now stale req3 arrives after req4 failed -> slot 3 MUST stay blocked and unbound!
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: req3,
            terminal: TerminalSummary {
                terminal_id: "term-stale-3".into(),
                title: "stale-after-fail".into(),
                cwd: "/tmp/dir_d".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(
            h.blocked_terminal_slots.contains(&3),
            "stale req3 after failed req4 must keep slot 3 blocked"
        );
        assert!(
            !h.slot_terminal_ids.contains_key(&3),
            "stale req3 after failed req4 must never bind term-stale-3"
        );
    }

    // 6. R4-P1-1: 300 consecutive supersedes (> old 256 cap!) — earliest ACK arriving AFTER
    //    latest success MUST NEVER overwrite `slot 3` or `active_terminal_id` (O(1) memory)!
    core.start_terminal_slot("h_replace", "/tmp/dir_0", 80, 24, 3);
    let first_expired_req = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_replace")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("first_expired_req")
    };
    let mut req_257 = first_expired_req;
    for i in 1..=300usize {
        core.start_terminal_slot("h_replace", &format!("/tmp/dir_{i}"), 80, 24, 3);
        if i == 257 {
            let hosts = core.hosts.read().expect("hosts read");
            req_257 = hosts
                .get("h_replace")
                .and_then(|h| h.pending_slot_create_by_slot.get(&3))
                .map(|e| e.request_id)
                .expect("req_257");
        }
    }
    let latest_ok_req = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert_eq!(h.pending_slot_create_by_req.len(), 1);
        h.pending_slot_create_by_slot
            .get(&3)
            .map(|e| e.request_id)
            .expect("latest_ok_req")
    };
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: latest_ok_req,
            terminal: TerminalSummary {
                terminal_id: "term-current".into(),
                title: "current".into(),
                cwd: "/tmp/dir_300".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    // Deliver earliest ACK (300 supersedes ago) and 257th ACK -> both rejected cleanly!
    for (stale_rid, stale_tid) in [
        (first_expired_req, "term-expired"),
        (req_257, "term-expired-257"),
    ] {
        core.handle_inbound_wire(
            "h_replace",
            WireMessage::TerminalAttached {
                request_id: stale_rid,
                terminal: TerminalSummary {
                    terminal_id: stale_tid.into(),
                    title: stale_tid.into(),
                    cwd: "/tmp/dir_0".into(),
                    cols: 80,
                    rows: 24,
                    created_at: Utc::now(),
                },
                slot: 3,
            },
        );
    }
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert_eq!(
            h.slot_terminal_ids.get(&3).map(String::as_str),
            Some("term-current"),
            "stale ACK past 256/257/300 supersedes MUST NOT overwrite settled slot 3"
        );
        assert_eq!(
            h.active_terminal_id.as_deref(),
            Some("term-current"),
            "stale ACK past 256/257/300 supersedes MUST NOT overwrite active_terminal_id"
        );
    }

    // 7. R4-P1-1: 300 consecutive supersedes ending in RpcError -> earliest ACK arriving
    //    after failure MUST NOT unblock or bind slot 3!
    core.start_terminal_slot("h_replace", "/tmp/fail_0", 80, 24, 3);
    let first_fail_expired_req = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_replace")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("first_fail_expired_req")
    };
    for i in 1..=300usize {
        core.start_terminal_slot("h_replace", &format!("/tmp/fail_{i}"), 80, 24, 3);
    }
    let latest_fail_req = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_replace")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("latest_fail_req")
    };
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::RpcError {
            request_id: Some(latest_fail_req),
            code: "create_terminal_failed".into(),
            message: "boom".into(),
        },
    );
    core.handle_inbound_wire(
        "h_replace",
        WireMessage::TerminalAttached {
            request_id: first_fail_expired_req,
            terminal: TerminalSummary {
                terminal_id: "term-expired-after-fail".into(),
                title: "expired-fail".into(),
                cwd: "/tmp/fail_0".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_replace").expect("host");
        assert!(h.blocked_terminal_slots.contains(&3));
        assert!(!h.slot_terminal_ids.contains_key(&3));
        assert_eq!(h.pending_slot_create_by_req.len(), 0);
    }
}

#[test]
fn terminal_slot_replace_on_legacy_daemon_rebinds_mismatched_slot_for_both_pre_and_post_input() {
    // R3-P0: Simulate baseline daemon (`0baeebd0`) that ignores `slot: Some(3)` in
    // `CreateTerminal` and replies with `attached_slot = 2`. Core MUST keep the barrier on
    // slot 3, dispatch an explicit `AttachTerminal { terminal_id: new_term, slot: 3 }`, and
    // only release pre-attach + post-attach input onto slot 3 once `slot == 3` is confirmed!
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_legacy_slot".into(),
            hostname: "legacy-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session_gen = 9;
        mem.connecting_in_flight = true;
        // Old PTY A is currently bound to slot 3 on the legacy daemon
        mem.slot_terminal_ids.insert(3, "term-old-dir-a".into());
        mem.slot_attach_dispatched_gen.insert(3, 9);
        mem.slot_confirmed_gen.insert(3, 9);
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_legacy_slot".into(), mem);
    }

    // 1. Request replacement on slot 3 in dir_b; immediately send pre-attach command.
    core.start_terminal_slot("h_legacy_slot", "/tmp/dir_b", 96, 28, 3);
    let create_req_id = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert!(!h.slot_confirmed_gen.contains_key(&3));
        h.pending_slot_create_by_slot
            .get(&3)
            .map(|e| e.request_id)
            .expect("create_req_id")
    };
    core.send_terminal_input_slot("h_legacy_slot", 3, b"PRE_ATTACH_CMD\n".to_vec());

    // 2. Legacy daemon auto-picks slot 2 instead of slot 3!
    core.handle_inbound_wire(
        "h_legacy_slot",
        WireMessage::TerminalAttached {
            request_id: create_req_id,
            terminal: TerminalSummary {
                terminal_id: "term-new-dir-b".into(),
                title: "new-b".into(),
                cwd: "/tmp/dir_b".into(),
                cols: 96,
                rows: 28,
                created_at: Utc::now(),
            },
            slot: 2,
        },
    );

    // Barrier MUST still be held on slot 3, pre-attach command MUST remain queued on slot 3,
    // and Core MUST have dispatched `AttachTerminal { terminal_id: "term-new-dir-b", slot: 3 }`!
    let rebind_req_id = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert!(
            !h.slot_confirmed_gen.contains_key(&3),
            "slot 3 barrier MUST stay active while legacy rebind AttachTerminal is in flight"
        );
        assert!(
            !h.slot_terminal_ids.contains_key(&2),
            "mismatched slot 2 must not be falsely adopted as slot 3's binding"
        );
        assert_eq!(
            h.pending_slot_frames.get(&3).map(VecDeque::len),
            Some(1),
            "pre-attach input must remain buffered on slot 3 until rebind confirms"
        );
        let pending = h
            .pending_slot_create_by_slot
            .get(&3)
            .expect("pending rebind on slot 3");
        assert_eq!(pending.rebind_attempts, 1);
        assert_eq!(
            pending.expected_terminal_id.as_deref(),
            Some("term-new-dir-b")
        );
        let dispatched_attach = h.transient_requests.iter().rev().find_map(|m| match m {
            WireMessage::AttachTerminal {
                request_id,
                terminal_id,
                slot,
            } if *request_id == pending.request_id => Some((terminal_id.clone(), *slot)),
            _ => None,
        });
        assert_eq!(
            dispatched_attach,
            Some(("term-new-dir-b".to_string(), 3)),
            "Core must dispatch AttachTerminal(term-new-dir-b, slot=3) to rebind legacy daemon"
        );
        pending.request_id
    };

    // 3. Input sent while rebind is in flight ALSO buffers on slot 3 (never leaks to old shell!).
    core.send_terminal_input_slot("h_legacy_slot", 3, b"MID_REBIND_CMD\n".to_vec());
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert_eq!(h.pending_slot_frames.get(&3).map(VecDeque::len), Some(2));
    }

    // 4. Legacy daemon confirms AttachTerminal on slot 3 -> barrier lifts & slot 3 binds term-new-dir-b!
    core.handle_inbound_wire(
        "h_legacy_slot",
        WireMessage::TerminalAttached {
            request_id: rebind_req_id,
            terminal: TerminalSummary {
                terminal_id: "term-new-dir-b".into(),
                title: "new-b".into(),
                cwd: "/tmp/dir_b".into(),
                cols: 96,
                rows: 28,
                created_at: Utc::now(),
            },
            slot: 3,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert_eq!(h.slot_confirmed_gen.get(&3), Some(&9));
        assert_eq!(
            h.slot_terminal_ids.get(&3).map(String::as_str),
            Some("term-new-dir-b")
        );
        assert!(!h.pending_slot_create_by_slot.contains_key(&3));
        assert!(!h.blocked_terminal_slots.contains(&3));
        assert_eq!(
            h.suppressed_legacy_temp_slots.get(&2).map(String::as_str),
            Some("term-new-dir-b"),
            "R4-P0: legacy daemon's auto-allocated temporary slot 2 must remain suppressed"
        );
    }

    // 4b. R4-P0: Mount a live mock session channel to verify that:
    //     (a) Inbound output/snapshot on suppressed temp slot 2 is dropped and NEVER leaks into slot 2's screen;
    //     (b) Outbound input on suppressed temp slot 2 (both `send_terminal_input_slot(2)` and
    //         slot-only `send_terminal_input` with active_terminal_slot=2) sends ZERO frames on the wire;
    //     (c) Outbound input on confirmed slot 3 transmits cleanly;
    //     (d) Explicitly binding slot 2 via `attach_terminal` lifts suppression and restores normal I/O.
    let (mock_session, mut out_rx) = HostSessionHandle::new_test_channel();
    {
        let mut hosts = core.hosts.write().expect("hosts write");
        let h = hosts.get_mut("h_legacy_slot").expect("host");
        h.session = Some(mock_session);
    }
    // Legacy daemon keeps streaming slot 3's shell output on temp slot 2 as well as slot 3:
    core.handle_inbound_terminal(
        "h_legacy_slot",
        TerminalBinaryFrame::Snapshot {
            slot: 2,
            data: b"SLOT3_SECRET_SNAP\r\n".to_vec(),
        },
    );
    core.handle_inbound_terminal(
        "h_legacy_slot",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"SLOT3_SECRET_OUTPUT\r\n".to_vec(),
        },
    );
    core.handle_inbound_terminal(
        "h_legacy_slot",
        TerminalBinaryFrame::Output {
            slot: 3,
            data: b"SLOT3_EXPECTED_OUTPUT\r\n".to_vec(),
        },
    );
    let slot2_delta = core
        .terminal_screen_delta_slot("h_legacy_slot", 2, 0)
        .expect("slot 2 delta");
    let slot2_text: String = slot2_delta
        .changed_rows
        .iter()
        .flat_map(|r| r.spans.iter().map(|span| span.text.as_str()))
        .collect();
    assert!(
        !slot2_text.contains("SLOT3_SECRET"),
        "R4-P0: suppressed temp slot 2 must NOT display any output from slot 3, got: {slot2_text:?}"
    );
    let slot3_delta = core
        .terminal_screen_delta_slot("h_legacy_slot", 3, 0)
        .expect("slot 3 delta");
    let slot3_text: String = slot3_delta
        .changed_rows
        .iter()
        .flat_map(|r| r.spans.iter().map(|span| span.text.as_str()))
        .collect();
    assert!(
        slot3_text.contains("SLOT3_EXPECTED_OUTPUT"),
        "slot 3 must receive live output normally"
    );

    // Attempt 3 writes via slot 2 (slot-targeted + slot-only active slot): MUST transmit 0 frames!
    core.send_terminal_input_slot("h_legacy_slot", 2, b"INTRUSION_1\n".to_vec());
    core.send_terminal_input_slot("h_legacy_slot", 2, b"INTRUSION_2\n".to_vec());
    {
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts
            .get_mut("h_legacy_slot")
            .expect("host")
            .active_terminal_slot = 2;
    }
    core.send_terminal_input("h_legacy_slot", b"INTRUSION_3\n".to_vec());
    // Follow with a legitimate post-attach command on slot 3:
    core.send_terminal_input_slot("h_legacy_slot", 3, b"POST_ATTACH_SLOT3\n".to_vec());

    let sent_after_rebind = core.runtime.block_on(async {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        let mut frames = Vec::new();
        while let Ok(payload) = out_rx.try_recv() {
            if let crate::OutboundPayload::Terminal(f) = payload {
                frames.push(f);
            }
        }
        frames
    });
    assert_eq!(
        sent_after_rebind.len(),
        1,
        "only slot 3 command may be transmitted; all 3 suppressed slot 2 inputs must be dropped, got: {sent_after_rebind:?}"
    );
    assert!(matches!(
        &sent_after_rebind[0],
        TerminalBinaryFrame::Input { slot: 3, data } if data == b"POST_ATTACH_SLOT3\n"
    ));

    // Explicit user attach on slot 2 lifts suppression and restores normal I/O on slot 2!
    core.attach_terminal("h_legacy_slot", "term-slot2-own", 2);
    let slot2_attach_req = {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert!(!h.suppressed_legacy_temp_slots.contains_key(&2));
        h.pending_slot_attach_by_slot
            .get(&2)
            .map(|e| e.request_id)
            .expect("slot 2 pending attach")
    };
    core.handle_inbound_wire(
        "h_legacy_slot",
        WireMessage::TerminalAttached {
            request_id: slot2_attach_req,
            terminal: TerminalSummary {
                terminal_id: "term-slot2-own".into(),
                title: "slot2-own".into(),
                cwd: "/tmp/dir_slot2".into(),
                cols: 80,
                rows: 24,
                created_at: Utc::now(),
            },
            slot: 2,
        },
    );
    core.handle_inbound_terminal(
        "h_legacy_slot",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"SLOT2_RECOVERED\r\n".to_vec(),
        },
    );
    let slot2_recovered_delta = core
        .terminal_screen_delta_slot("h_legacy_slot", 2, 0)
        .expect("slot 2 recovered delta");
    let slot2_recovered_text: String = slot2_recovered_delta
        .changed_rows
        .iter()
        .flat_map(|r| r.spans.iter().map(|span| span.text.as_str()))
        .collect();
    assert!(
        slot2_recovered_text.contains("SLOT2_RECOVERED"),
        "explicit attach on slot 2 must restore inbound output"
    );
    core.send_terminal_input_slot("h_legacy_slot", 2, b"SLOT2_OWN_CMD\n".to_vec());
    let sent_slot2_recovered = core.runtime.block_on(async {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        let mut frames = Vec::new();
        while let Ok(payload) = out_rx.try_recv() {
            if let crate::OutboundPayload::Terminal(f) = payload {
                frames.push(f);
            }
        }
        frames
    });
    assert!(
        sent_slot2_recovered.iter().any(|f| matches!(
            f,
            TerminalBinaryFrame::Input { slot: 2, data } if data == b"SLOT2_OWN_CMD\n"
        )),
        "explicit attach on slot 2 must restore outbound input"
    );
    // Clear mock session before step 5 (offline queued rebind failure check)
    {
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts.get_mut("h_legacy_slot").expect("host").session = None;
    }

    // 5. Rebind failure path: if a legacy rebind fails with RpcError, buffered input is dropped
    //    and slot 3 is blocked so post-failure input NEVER leaks to an old shell.
    core.start_terminal_slot("h_legacy_slot", "/tmp/dir_c", 96, 28, 3);
    let create_req_2 = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_legacy_slot")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("create_req_2")
    };
    core.send_terminal_input_slot("h_legacy_slot", 3, b"SHOULD_DROP\n".to_vec());
    core.handle_inbound_wire(
        "h_legacy_slot",
        WireMessage::TerminalAttached {
            request_id: create_req_2,
            terminal: TerminalSummary {
                terminal_id: "term-dir-c".into(),
                title: "c".into(),
                cwd: "/tmp/dir_c".into(),
                cols: 96,
                rows: 28,
                created_at: Utc::now(),
            },
            slot: 4,
        },
    );
    let rebind_req_2 = {
        let hosts = core.hosts.read().expect("hosts read");
        hosts
            .get("h_legacy_slot")
            .and_then(|h| h.pending_slot_create_by_slot.get(&3))
            .map(|e| e.request_id)
            .expect("rebind_req_2")
    };
    core.handle_inbound_wire(
        "h_legacy_slot",
        WireMessage::RpcError {
            request_id: Some(rebind_req_2),
            code: "attach_terminal_failed".into(),
            message: "terminal gone".into(),
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts read");
        let h = hosts.get("h_legacy_slot").expect("host");
        assert!(!h.pending_slot_create_by_slot.contains_key(&3));
        assert!(!h.pending_slot_frames.contains_key(&3));
        assert!(h.blocked_terminal_slots.contains(&3));
    }
}

#[test]
fn build_workspace_file_view_prefix_highlight_bounds_minified_js_and_sets_truncated_flag() {
    let minified = "const a=1,b=2;function run(x){return a+b+x;}".repeat(2_200);
    assert!(minified.len() > 88_000);
    let view = build_workspace_file_view(
        "h1",
        "/repo",
        "bundle.min.js",
        RawFileReadResponse {
            resolved_path: "/repo/bundle.min.js".into(),
            content_kind: "text".into(),
            mime_type: Some("text/javascript".into()),
            content: minified,
            size_bytes: 96_800,
            truncated: false,
            etag: Some("etag-1".into()),
            mtime_unix_ms: Some(1_700_000_000_000),
            writable: true,
            line_ending: Some("lf".into()),
            offset_bytes: 0,
            next_offset_bytes: 96_800,
            etag_mismatch: false,
        },
        true,
    );
    assert!(
        view.highlight_truncated,
        "oversized single-line JS must set highlight_truncated=true"
    );
    assert_eq!(view.highlighted_lines.len(), 1);
    let span_bytes: usize = view.highlighted_lines[0]
        .tokens
        .iter()
        .map(|t| t.text.len())
        .sum();
    assert!(
        span_bytes <= crate::render::MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES,
        "single-line pre-highlight must stay within 4 KiB budget, got {span_bytes}"
    );
}

#[test]
fn board_cas_capability_blocks_guarded_writes_on_legacy_daemon_welcome_and_allows_on_new() {
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_cas_cap".into(),
            hostname: "legacy-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        core.hosts
            .write()
            .expect("hosts write")
            .insert("h_cas_cap".into(), mem);
    }

    // Legacy daemon Welcome (protocol_version = 4, board_cas_supported omitted -> false)
    let legacy_welcome_json = serde_json::json!({
        "op": "welcome",
        "host": {
            "host_id": "h_cas_cap",
            "hostname": "legacy-box",
            "os": "macos",
            "arch": "aarch64",
            "public_key_b64": "pk",
            "protocol_version": orbit_protocol::PROTOCOL_VERSION,
            "daemon_version": "0.11.0-baseline",
            "available_providers": []
        }
    });
    let legacy_msg: WireMessage =
        serde_json::from_value(legacy_welcome_json).expect("parse legacy welcome");
    core.handle_inbound_wire("h_cas_cap", legacy_msg);
    assert!(
        !core
            .host_detail("h_cas_cap")
            .expect("detail")
            .host
            .board_cas_supported
    );

    // Both rev 0 and non-zero rev guarded writes are rejected locally WITHOUT queueing any wire write.
    for rev in [0u64, 5u64] {
        let err = rt
            .block_on(core.update_workspace_board_cas_on_host(
                "h_cas_cap",
                "ws-1",
                "draft".into(),
                None,
                Some(rev),
                Some("user".into()),
            ))
            .expect_err("legacy daemon must reject guarded CAS write");
        assert!(err.contains("board_cas_unsupported"), "got: {err}");
    }
    assert!(
        core.hosts
            .read()
            .expect("hosts read")
            .get("h_cas_cap")
            .expect("host")
            .transient_requests
            .is_empty(),
        "rejected guarded CAS write must NEVER enqueue WireMessage::UpdateWorkspaceBoard"
    );

    // Upgraded daemon Welcome sets `board_cas_supported = true` on HostCardView.
    core.handle_inbound_wire(
        "h_cas_cap",
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: "h_cas_cap".into(),
                hostname: "upgraded-box".into(),
                os: "macos".into(),
                arch: "aarch64".into(),
                public_key_b64: "pk".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.12.0".into(),
                available_providers: vec![],
                relay_url: None,
                direct_endpoints: vec![],
                board_cas_supported: true,
                supports_safe_queue_flush: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    assert!(
        core.host_detail("h_cas_cap")
            .expect("detail")
            .host
            .board_cas_supported
    );
}

#[test]
fn terminal_binary_queue_overflow_emits_clean_ansi_resync_without_mid_utf8_splice() {
    let mut emu = TerminalGridEmulator::new(80, 24);
    let queue = TerminalBinaryQueue::new_with_cap(Vec::new(), 512);

    // Fill queue with colored multi-byte UTF-8 lines past the 512-byte cap
    for i in 0..25 {
        let line = format!("\x1b[38;2;120;200;255m第{i}行 🚀 orbit-build-ok\x1b[0m\r\n");
        emu.process(line.as_bytes());
        assert!(queue.push_with_resync(line.as_bytes(), || emu.render_resync_bytes()));
    }

    let drained = queue.take_pending().expect("resync bytes");
    assert!(
        drained.starts_with(TERMINAL_RESYNC_RESET_SEQ),
        "overflow recovery must start with clean ANSI reset + clear + home sequence"
    );
    let decoded = String::from_utf8(drained)
        .expect("overflow resync payload must be 100% valid UTF-8 with zero mid-char splice");
    assert!(
        decoded.contains("orbit-build-ok") || decoded.len() == TERMINAL_RESYNC_RESET_SEQ.len(),
        "overflow payload must be either full clean screen resync or pure reset"
    );

    // After draining overflow resync, normal incremental delivery resumes cleanly
    assert!(queue.push_with_resync(b"next-chunk", || emu.render_resync_bytes()));
    assert_eq!(queue.take_pending(), Some(b"next-chunk".to_vec()));
}

#[test]
fn terminal_screen_delta_slot_isolates_slots_one_to_three() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts.insert(
            "h_slots".into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: "h_slots".into(),
                hostname: "slots-box".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 7474,
                custom_direct_endpoint: None,
                direct_endpoints: vec![],
                relay_url: None,
                daemon_pubkey_b64: String::new(),
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            }),
        );
    }

    core.handle_inbound_terminal(
        "h_slots",
        TerminalBinaryFrame::Output {
            slot: 1,
            data: b"slot-one-line\r\n".to_vec(),
        },
    );
    core.handle_inbound_terminal(
        "h_slots",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"slot-two-line\r\n".to_vec(),
        },
    );
    core.handle_inbound_terminal(
        "h_slots",
        TerminalBinaryFrame::Output {
            slot: 3,
            data: b"slot-three-line\r\n".to_vec(),
        },
    );

    let d1 = core
        .terminal_screen_delta_slot("h_slots", 1, 0)
        .expect("slot 1 delta");
    let d2 = core
        .terminal_screen_delta_slot("h_slots", 2, 0)
        .expect("slot 2 delta");
    let d3 = core
        .terminal_screen_delta_slot("h_slots", 3, 0)
        .expect("slot 3 delta");
    assert!(d1.reset && d2.reset && d3.reset);
    assert_eq!(d1.slot, 1);
    assert_eq!(d2.slot, 2);
    assert_eq!(d3.slot, 3);

    // Slot 0 normalizes to slot 1
    let d0 = core
        .terminal_screen_delta_slot("h_slots", 0, d1.revision)
        .expect("slot 0 normalized");
    assert_eq!(d0.slot, 1);
    assert!(!d0.reset);
    assert!(d0.changed_rows.is_empty());

    // Mutate ONLY slot 2 and verify slots 1 & 3 are completely unaffected
    core.handle_inbound_terminal(
        "h_slots",
        TerminalBinaryFrame::Output {
            slot: 2,
            data: b"slot-two-second\r\n".to_vec(),
        },
    );
    let d1_after = core
        .terminal_screen_delta_slot("h_slots", 1, d1.revision)
        .expect("slot 1 after");
    let d2_after = core
        .terminal_screen_delta_slot("h_slots", 2, d2.revision)
        .expect("slot 2 after");
    let d3_after = core
        .terminal_screen_delta_slot("h_slots", 3, d3.revision)
        .expect("slot 3 after");
    assert!(d1_after.changed_rows.is_empty());
    assert!(d3_after.changed_rows.is_empty());
    assert!(!d2_after.reset);
    assert_eq!(d2_after.changed_rows.len(), 1);
    let s2_text: String = d2_after.changed_rows[0]
        .spans
        .iter()
        .map(|s| s.text.as_str())
        .collect();
    assert!(s2_text.contains("slot-two-second"));

    assert!(
        core.terminal_screen_delta_slot("missing_host", 1, 0)
            .is_none()
    );
}

#[test]
fn streaming_markdown_updates_do_not_evict_settled_cache_and_preserve_aux_revision() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    let mut mem = HostMemoryState::new(SavedHostProfile {
        host_id: "h_stream".into(),
        hostname: "stream-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 7474,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });

    let settled_ev = TimelineEvent {
        seq: 1,
        epoch: 1,
        agent_id: "ag_s".into(),
        turn_id: None,
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "settled_1".into(),
            text: "Settled paragraph".into(),
            streaming: false,
        },
    };
    {
        let mut caches = mem
            .markdown_caches
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        let StageMarkdownCaches { settled, streaming } = &mut *caches;
        let _ = render_timeline_event_view(
            "ag_s",
            None,
            &settled_ev,
            &HashMap::new(),
            &HashMap::new(),
            &HashMap::new(),
            true,
            settled,
            streaming,
        );
        assert_eq!(settled.len(), 1);
    }

    // Simulate 2500 streaming increments on one item: settled markdown_cache stays untouched.
    for step in 1..=2500usize {
        let stream_ev = TimelineEvent {
            seq: 10 + step as u64,
            epoch: 1,
            agent_id: "ag_s".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "live_1".into(),
                text: "a".repeat(step),
                streaming: true,
            },
        };
        let mut caches = mem
            .markdown_caches
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        let StageMarkdownCaches { settled, streaming } = &mut *caches;
        let _ = render_timeline_event_view(
            "ag_s",
            None,
            &stream_ev,
            &HashMap::new(),
            &HashMap::new(),
            &HashMap::new(),
            true,
            settled,
            streaming,
        );
    }
    {
        let caches = mem
            .markdown_caches
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        assert_eq!(caches.settled.len(), 1);
        assert_eq!(caches.streaming.len(), 1);
    }

    // Verify agent_stage_delta_with_aux skips unchanged aux state on pure text streaming
    mem.agents.insert(
        "ag_s".into(),
        AgentSummary {
            agent_id: "ag_s".into(),
            workspace_id: "ws1".into(),
            cwd: "/repo".into(),
            title: "Stream".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Running {
                turn_id: "t1".into(),
            },
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 2,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: None,
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
        },
    );
    core.hosts
        .write()
        .expect("lock")
        .insert("h_stream".into(), mem);

    core.handle_inbound_wire(
        "h_stream",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_s".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_s".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "tc_edit".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileEdit {
                            path: "/repo/a.rs".into(),
                            unified_diff: Some(
                                "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-a\n+b".into(),
                            ),
                        },
                        background_task: None,
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag_s".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_live".into(),
                        text: "| col1 | col2 |\n| --- | --- |\n| a | b |".into(),
                        streaming: true,
                    },
                },
            ],
        },
    );

    let d0 = core.agent_stage_delta_with_aux("h_stream", "ag_s", 0, None);
    assert!(!d0.aux_unchanged);
    assert_eq!(d0.session_turn_diffs.len(), 1);
    let aux_rev = d0.aux_revision;

    // Streaming chunk without URLs or tool changes keeps aux_revision unchanged
    core.handle_inbound_wire(
        "h_stream",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: "ag_s".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_live".into(),
                    text: "| col1 | col2 |\n| --- | --- |\n| a | b |\n\nTrailing prose".into(),
                    streaming: true,
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta_with_aux("h_stream", "ag_s", d0.revision, Some(aux_rev));
    assert!(d1.aux_unchanged);
    assert_eq!(d1.aux_revision, aux_rev);
    assert!(d1.session_turn_diffs.is_empty());

    // Emitting a localhost URL bumps aux_revision and ships insights again
    core.handle_inbound_wire(
        "h_stream",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 4,
                epoch: 1,
                agent_id: "ag_s".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_live".into(),
                    text:
                        "| col1 | col2 |\n| --- | --- |\n| a | b |\n\nPreview http://localhost:5173"
                            .into(),
                    streaming: false,
                },
            }),
        },
    );
    let d2 = core.agent_stage_delta_with_aux("h_stream", "ag_s", d1.revision, Some(aux_rev));
    assert!(!d2.aux_unchanged);
    assert!(d2.aux_revision > aux_rev);
    assert_eq!(d2.session_turn_diffs.len(), 1);
    assert_eq!(
        d2.insights.detected_local_urls,
        vec!["http://localhost:5173".to_string()]
    );
}

#[test]
fn subagent_and_provider_subagent_updates_emit_parent_timeline_changed() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    let received = Arc::new(Mutex::new(Vec::new()));
    struct CapturingSub(Arc<Mutex<Vec<CoreNotification>>>);
    impl CoreEventSubscriber for CapturingSub {
        fn on_notification(&self, event: CoreNotification) {
            if let Ok(mut g) = self.0.lock() {
                g.push(event);
            }
        }
    }
    core.subscribe_with_options(
        SubscribeOptions {
            min_interval_ms: 0,
            include_terminal_raw_bytes: false,
        },
        Arc::new(CapturingSub(Arc::clone(&received))),
    );

    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub".into(),
            hostname: "sub-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_parent".into(),
            AgentSummary {
                agent_id: "ag_parent".into(),
                workspace_id: "ws1".into(),
                title: "Parent".into(),
                cwd: "/repo".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                created_at: now,
                updated_at: now,
                latest_seq: 1,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                archived_at: None,
                parent_agent_id: None,
                parent_host_id: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub".into(), mem);
    }

    // Prime stage cache for parent
    let initial = core.agent_stage_delta_with_aux("h_sub", "ag_parent", 0, None);
    assert!(initial.insights.subagents.is_empty());

    // Clear any initial notifications
    received.lock().expect("lock").clear();

    // 1. Child Orbit agent update must notify parent's timeline_changed
    core.handle_inbound_wire(
        "h_sub",
        WireMessage::AgentUpdated {
            agent: Box::new(AgentSummary {
                agent_id: "ag_child".into(),
                workspace_id: "ws1".into(),
                title: "Child Worker".into(),
                cwd: "/repo".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                created_at: now,
                updated_at: now,
                latest_seq: 1,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                archived_at: None,
                parent_agent_id: Some("ag_parent".into()),
                parent_host_id: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }),
        },
    );
    {
        let mut notes = received.lock().expect("lock");
        assert!(notes.iter().any(|ev| matches!(
            ev,
            CoreNotification::TimelineChanged { agent_id, .. } if agent_id == "ag_parent"
        )));
        assert!(notes.iter().any(|ev| matches!(
            ev,
            CoreNotification::TimelineChanged { agent_id, .. } if agent_id == "ag_child"
        )));
        notes.clear();
    }

    // 2. ProviderSubagentUpdated must also notify parent's timeline_changed & update insights
    core.handle_inbound_wire(
        "h_sub",
        WireMessage::ProviderSubagentUpdated {
            subagent: Box::new(orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "conv_sub_1".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Researcher".into(),
                subtitle: Some("Investigating".into()),
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            }),
        },
    );
    {
        let notes = received.lock().expect("lock");
        assert!(notes.iter().any(|ev| matches!(
            ev,
            CoreNotification::TimelineChanged { agent_id, .. } if agent_id == "ag_parent"
        )));
    }

    let delta = core.agent_stage_delta_with_aux(
        "h_sub",
        "ag_parent",
        initial.revision,
        Some(initial.aux_revision),
    );
    assert!(!delta.aux_unchanged);
    assert_eq!(delta.insights.subagents.len(), 2);
}

#[test]
fn agent_to_card_view_splits_foreground_running_from_background_waiting() {
    let now = Utc::now();
    let make_summary = |status: AgentStatus| AgentSummary {
        agent_id: "ag_bg_split".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Preview".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 10,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::Finished,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    let pref = ClientThreadPref {
        host_id: "h1".into(),
        agent_id: "ag_bg_split".into(),
        seen_seq: 5,
        is_pinned: false,
        pinned_order: 0,
        updated_at_ms: 0,
    };

    // 1. Waiting on background task: foreground is NOT busy, background flag IS true,
    //    pending async work suppresses premature blue-dot unread (while ManualUnread is preserved).
    let waiting = agent_to_card_view(
        &make_summary(AgentStatus::Waiting {
            turn_id: Some("bgwait_1".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                background_tasks: 1,
                ..Default::default()
            },
        }),
        Some(&pref),
    );
    assert!(!waiting.is_running);
    assert!(waiting.has_background_tasks);
    assert!(!waiting.has_armed_timers);
    assert!(waiting.has_pending_async_work);
    assert!(!waiting.is_awaiting_permission);
    assert_eq!(waiting.status_label, "Waiting for 1 background task");
    assert!(!waiting.is_unread);

    let mut manual_unread_waiting = make_summary(AgentStatus::Waiting {
        turn_id: Some("bgwait_1".into()),
        waiting_on: orbit_protocol::AgentWaitingSummary {
            timers: 1,
            ..Default::default()
        },
    });
    manual_unread_waiting.attention = AttentionState::ManualUnread;
    let manual_card = agent_to_card_view(&manual_unread_waiting, Some(&pref));
    assert!(!manual_card.has_background_tasks);
    assert!(manual_card.has_armed_timers);
    assert!(manual_card.has_pending_async_work);
    assert!(manual_card.is_unread);

    // 2. Active post-turn wakeup: foreground IS busy
    let waking = agent_to_card_view(
        &make_summary(AgentStatus::AutonomousWakeup {
            turn_id: "wakeup_1".into(),
            source: "background_task".into(),
        }),
        Some(&pref),
    );
    assert!(waking.is_running);
    assert!(!waking.has_background_tasks);
    assert!(!waking.is_unread);
}

#[test]
fn provider_subagent_turns_projects_native_events_into_stage_turns() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub_turns".into(),
            hostname: "sub-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_reviewer".into()),
            vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantThinking {
                        item_id: "th_1".into(),
                        text: "Checking diff for privacy issues.".into(),
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "tc_1".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileRead {
                            path: "/repo/src/main.rs".into(),
                            start_line: Some(1),
                            end_line: Some(40),
                        },
                        background_task: None,
                    },
                },
                ProviderSubagentEvent {
                    seq: 3,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_1".into(),
                        text: "## Review Summary\n\nNo privacy leaks found.".into(),
                        streaming: false,
                    },
                },
            ],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_turns".into(), mem);
    }

    let turns = core.provider_subagent_turns(
        "h_sub_turns",
        "ag_parent",
        "ps_reviewer",
        Some("Audit the recent diff for privacy issues."),
    );
    assert_eq!(turns.len(), 1);
    assert!(turns[0].user_prompt.is_some());
    assert_eq!(turns[0].work_counts.thought_count, 1);
    assert_eq!(turns[0].work_counts.read_file_count, 1);
    assert!(turns[0].terminal_reply.is_some());
    assert!(!turns[0].live_segments.is_empty());
}

#[test]
fn provider_subagent_turns_settles_active_items_when_subagent_completed() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub_settled".into(),
            hostname: "sub-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_done".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Finished Worker".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_done".into()),
            vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_done".into(),
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "tc_open".into(),
                        status: ToolCallStatus::Running,
                        detail: ToolCallDetail::FileRead {
                            path: "/repo/src/lib.rs".into(),
                            start_line: None,
                            end_line: None,
                        },
                        background_task: None,
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_done".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_streaming".into(),
                        text: "Final summary text.".into(),
                        streaming: true,
                    },
                },
            ],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_settled".into(), mem);
    }

    let turns = core.provider_subagent_turns(
        "h_sub_settled",
        "ag_parent",
        "ps_done",
        Some("Check lib.rs"),
    );
    assert_eq!(turns.len(), 1);
    assert!(
        !turns[0].has_active_item,
        "completed provider subagent must settle leftover active items"
    );
    assert!(turns[0].terminal_reply.is_some());
    for seg in &turns[0].live_segments {
        if let stage::TurnLiveSegmentView::StepGroup {
            has_running_step, ..
        } = seg
        {
            assert!(!has_running_step);
        }
    }
}

#[test]
fn provider_subagent_timelines_evicts_oldest_finished_while_pinning_running() {
    let now = Utc::now();
    let mut mem = HostMemoryState::new(SavedHostProfile {
        host_id: "h_sub_lru".into(),
        hostname: "lru-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 7474,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });

    let mut descriptors = Vec::new();
    for idx in 0..12 {
        let sub_id = format!("ps_{idx}");
        let status = if idx == 0 || idx == 1 {
            orbit_protocol::ProviderSubagentStatus::Running
        } else {
            orbit_protocol::ProviderSubagentStatus::Completed
        };
        descriptors.push(orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: sub_id.clone(),
            parent_agent_id: "ag_parent".into(),
            parent_subagent_id: None,
            title: format!("Worker {idx}"),
            subtitle: None,
            model: None,
            status,
            created_at: now,
            updated_at: now,
        });
        let key = ("ag_parent".to_string(), sub_id.clone());
        mem.provider_subagent_timelines.insert(
            key.clone(),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: sub_id,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: format!("msg_{idx}"),
                    text: format!("Output {idx}"),
                    streaming: false,
                },
            }],
        );
        mem.touch_provider_subagent_lru(&key);
    }
    mem.provider_subagents
        .insert("ag_parent".into(), descriptors);

    // Touch finished `ps_2` so it becomes most recently accessed and must survive eviction.
    let touched = ("ag_parent".to_string(), "ps_2".to_string());
    mem.touch_provider_subagent_lru(&touched);
    mem.enforce_provider_subagent_timeline_bounds(Some(&touched));

    assert_eq!(mem.provider_subagent_timelines.len(), 8);
    // Running subagents `ps_0` and `ps_1` stay pinned despite being oldest.
    assert!(
        mem.provider_subagent_timelines
            .contains_key(&("ag_parent".into(), "ps_0".into()))
    );
    assert!(
        mem.provider_subagent_timelines
            .contains_key(&("ag_parent".into(), "ps_1".into()))
    );
    // Recently touched finished `ps_2` stays cached.
    assert!(mem.provider_subagent_timelines.contains_key(&touched));
    // Oldest untouched finished entries (`ps_3`..=`ps_6`) were evicted.
    for evicted_idx in 3..=6 {
        assert!(
            !mem.provider_subagent_timelines
                .contains_key(&("ag_parent".into(), format!("ps_{evicted_idx}"))),
            "expected ps_{evicted_idx} to be evicted"
        );
    }
}

#[test]
fn provider_subagent_active_open_tab_is_pinned_against_lru_eviction() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let open_key = ("ag_parent".to_string(), "ps_open".to_string());
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub_pin".into(),
            hostname: "pin-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_open".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Inspected Finished Subagent".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            open_key.clone(),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: "ps_open".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_open".into(),
                    text: "Pinned transcript".into(),
                    streaming: false,
                },
            }],
        );
        mem.touch_provider_subagent_lru(&open_key);
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_pin".into(), mem);
    }

    // Mark `ps_open` as the actively open subagent tab via `open_provider_subagent_timeline`.
    core.open_provider_subagent_timeline("h_sub_pin", "ag_parent", "ps_open");

    // Stream 10 other finished subagents while `ps_open` stays open in the side panel.
    {
        let mut hosts = core.hosts.write().expect("hosts write lock");
        let mem = hosts.get_mut("h_sub_pin").expect("host exists");
        for idx in 0..10 {
            let sub_id = format!("ps_other_{idx}");
            mem.provider_subagents
                .entry("ag_parent".into())
                .or_default()
                .push(orbit_protocol::ProviderSubagentDescriptor {
                    subagent_id: sub_id.clone(),
                    parent_agent_id: "ag_parent".into(),
                    parent_subagent_id: None,
                    title: format!("Other {idx}"),
                    subtitle: None,
                    model: None,
                    status: orbit_protocol::ProviderSubagentStatus::Completed,
                    created_at: now,
                    updated_at: now,
                });
            let key = ("ag_parent".to_string(), sub_id.clone());
            mem.provider_subagent_timelines.insert(
                key.clone(),
                vec![ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: sub_id,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: format!("msg_other_{idx}"),
                        text: format!("Other output {idx}"),
                        streaming: false,
                    },
                }],
            );
            mem.touch_provider_subagent_lru(&key);
            mem.enforce_provider_subagent_timeline_bounds(Some(&key));
        }

        assert_eq!(mem.provider_subagent_timelines.len(), 8);
        assert!(
            mem.provider_subagent_timelines.contains_key(&open_key),
            "actively open finished subagent must remain pinned against LRU eviction"
        );
    }
}

#[test]
fn provider_subagent_turns_settles_failed_subagent_running_tool_as_failed() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub_failed".into(),
            hostname: "fail-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_fail".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Failing Worker".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Failed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_fail".into()),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: "ps_fail".into(),
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "tc_stuck".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Shell {
                        command: "cargo test".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    background_task: None,
                },
            }],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_failed".into(), mem);
    }

    let turns =
        core.provider_subagent_turns("h_sub_failed", "ag_parent", "ps_fail", Some("Run tests"));
    assert_eq!(turns.len(), 1);
    assert!(!turns[0].has_active_item);
    assert!(turns[0].has_error);
    assert_eq!(turns[0].work_counts.failed_count, 1);
}

#[test]
fn coalescing_subscriber_collapses_fleet_and_host_bursts() {
    let core = OrbitAppCore::open_in_memory().expect("open");
    let received: Arc<Mutex<Vec<CoreNotification>>> = Arc::new(Mutex::new(Vec::new()));
    struct VecSub(Arc<Mutex<Vec<CoreNotification>>>);
    impl CoreEventSubscriber for VecSub {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }
    let sub = CoalescingSubscriber::new(
        Arc::new(VecSub(Arc::clone(&received))),
        core.runtime.clone(),
        Duration::from_millis(20),
        false,
    );

    for rev in 1..=20 {
        sub.on_notification(CoreNotification::FleetChanged { revision: rev });
        sub.on_notification(CoreNotification::HostChanged {
            revision: rev,
            host_id: "h1".into(),
        });
    }

    // Leading edge fires immediately once per channel
    {
        let got = received.lock().expect("lock");
        assert_eq!(got.len(), 2);
    }

    // Wait for trailing flush (2 * 20ms = 40ms); poll up to 1s to tolerate Windows 15.6ms timer jitter.
    let deadline = std::time::Instant::now() + Duration::from_secs(1);
    loop {
        let ready = {
            let got = received.lock().expect("lock");
            let fleet_count = got
                .iter()
                .filter(|e| matches!(e, CoreNotification::FleetChanged { .. }))
                .count();
            let host_count = got
                .iter()
                .filter(
                    |e| matches!(e, CoreNotification::HostChanged { host_id, .. } if host_id == "h1"),
                )
                .count();
            fleet_count >= 2 && host_count >= 2
        };
        if ready || std::time::Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(60));
    let got = received.lock().expect("lock");
    let fleet_revs: Vec<u64> = got
        .iter()
        .filter_map(|e| match e {
            CoreNotification::FleetChanged { revision } => Some(*revision),
            _ => None,
        })
        .collect();
    let host_revs: Vec<u64> = got
        .iter()
        .filter_map(|e| match e {
            CoreNotification::HostChanged { revision, host_id } if host_id == "h1" => {
                Some(*revision)
            }
            _ => None,
        })
        .collect();
    assert_eq!(fleet_revs, vec![1, 20]);
    assert_eq!(host_revs, vec![1, 20]);
    drop(got);

    sub.on_notification(CoreNotification::HostChanged {
        revision: 1,
        host_id: "leading_only".into(),
    });
    // After one meta-interval without activity, bounded lazy pruning evicts both the
    // trailing-flush slot and the leading-only slot (zero per-event idle-eviction tasks).
    std::thread::sleep(sub.meta_interval() + Duration::from_millis(20));
    {
        let mut coalescer = sub.coalescer.lock().expect("coalescing lock");
        coalescer.prune_idle(tokio::time::Instant::now(), sub.meta_interval());
        assert_eq!(
            coalescer.len(),
            0,
            "idle coalescing keys must be evicted once retention elapses"
        );
    }
}

#[test]
fn mark_agent_seen_quiet_cursor_advance_does_not_spam_fleet_events() {
    let core = OrbitAppCore::open_in_memory().expect("open");
    let now = Utc::now();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_seen".into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_run".into(),
            AgentSummary {
                agent_id: "ag_run".into(),
                workspace_id: "ws_1".into(),
                cwd: "/repo".into(),
                title: "Streaming".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 10,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 9,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
        );
        hosts.insert("h_seen".into(), mem);
    }

    let received: Arc<Mutex<Vec<CoreNotification>>> = Arc::new(Mutex::new(Vec::new()));
    struct VecSub(Arc<Mutex<Vec<CoreNotification>>>);
    impl CoreEventSubscriber for VecSub {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }
    core.subscribe(Arc::new(VecSub(Arc::clone(&received))));

    // Advancing seen cursor while actively running and AttentionState::None must NOT emit FleetChanged/HostChanged
    core.mark_agent_seen("h_seen", "ag_run", 10);
    assert!(received.lock().expect("lock").is_empty());

    // Transition to Finished (unread badge) and mark seen -> MUST emit FleetChanged + HostChanged
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let ag = hosts
            .get_mut("h_seen")
            .expect("h")
            .agents
            .get_mut("ag_run")
            .expect("ag");
        ag.status = AgentStatus::Idle;
        ag.attention = AttentionState::Finished;
        ag.latest_seq = 11;
    }
    core.mark_agent_seen("h_seen", "ag_run", 11);
    let notes = received.lock().expect("lock");
    assert!(
        notes
            .iter()
            .any(|n| matches!(n, CoreNotification::FleetChanged { .. }))
    );
    assert!(
        notes
            .iter()
            .any(|n| matches!(n, CoreNotification::HostChanged { .. }))
    );
}

#[test]
fn agent_updated_read_seq_echo_does_not_bump_stage_aux_revision() {
    let core = OrbitAppCore::open_in_memory().expect("open");
    let now = Utc::now();
    let make_ag = |read_seq: u64| AgentSummary {
        agent_id: "ag_echo".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Echo".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Running {
            turn_id: "t1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 10,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_echo".into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert("ag_echo".into(), make_ag(5));
        hosts.insert("h_echo".into(), mem);
    }

    let initial = core.agent_stage_delta_with_aux("h_echo", "ag_echo", 0, None);
    let received: Arc<Mutex<Vec<CoreNotification>>> = Arc::new(Mutex::new(Vec::new()));
    struct VecSub(Arc<Mutex<Vec<CoreNotification>>>);
    impl CoreEventSubscriber for VecSub {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }
    core.subscribe(Arc::new(VecSub(Arc::clone(&received))));

    // Echoed AgentUpdated where only read_seq advanced during active streaming
    core.handle_inbound_wire(
        "h_echo",
        WireMessage::AgentUpdated {
            agent: Box::new(make_ag(10)),
        },
    );
    assert!(
        received.lock().expect("lock").is_empty(),
        "read_seq-only echo during active running must not spam notifications"
    );
    let after = core.agent_stage_delta_with_aux(
        "h_echo",
        "ag_echo",
        initial.revision,
        Some(initial.aux_revision),
    );
    assert_eq!(after.revision, initial.revision);
    assert_eq!(after.aux_revision, initial.aux_revision);
    assert!(after.aux_unchanged);
}

#[test]
fn stage_cache_lru_evicts_idle_agents_beyond_cap_while_keeping_running() {
    let core = OrbitAppCore::open_in_memory().expect("open");
    let now = Utc::now();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_lru".into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        for idx in 0..16 {
            let id = format!("ag_{idx}");
            mem.agents.insert(
                id.clone(),
                AgentSummary {
                    agent_id: id,
                    workspace_id: "ws_1".into(),
                    cwd: "/repo".into(),
                    title: format!("Agent {idx}"),
                    provider: ProviderKind::Antigravity,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: if idx == 0 {
                        AgentStatus::Running {
                            turn_id: "t0".into(),
                        }
                    } else {
                        AgentStatus::Idle
                    },
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 1,
                    timeline_epoch: 1,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 1,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
            );
        }
        hosts.insert("h_lru".into(), mem);
    }

    for idx in 0..16 {
        let _ = core.agent_stage("h_lru", &format!("ag_{idx}"));
    }

    let hosts = core.hosts.read().expect("hosts");
    let mem = hosts.get("h_lru").expect("h_lru");
    assert!(
        mem.stage_cache.len() <= 12,
        "stage cache should stay bounded (got {})",
        mem.stage_cache.len()
    );
    assert!(
        mem.stage_cache.contains_key("ag_0"),
        "active running agent must never be evicted"
    );
    assert!(
        mem.stage_cache.contains_key("ag_15"),
        "most recently accessed agent must remain cached"
    );
}

#[test]
fn e2e_github_device_flow_and_multi_device_encrypted_sync() {
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockGitHubState {
        poll_count: AtomicUsize,
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
    }

    let state = Arc::new(MockGitHubState::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("POST", "/login/device/code") => (
                                    "200 OK",
                                    "",
                                    serde_json::json!({
                                        "device_code": "dev_code_123",
                                        "user_code": "ORBT-9942",
                                        "verification_uri": "https://github.com/login/device",
                                        "expires_in": 900,
                                        "interval": 5
                                    })
                                    .to_string(),
                                ),
                                ("POST", "/login/oauth/access_token") => {
                                    let count = st.poll_count.fetch_add(1, Ordering::SeqCst);
                                    if count == 0 {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({"error": "authorization_pending"})
                                                .to_string(),
                                        )
                                    } else {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "access_token": "gho_test_token_xyz",
                                                "token_type": "bearer",
                                                "scope": "gist"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": "https://avatars.githubusercontent.com/u/583231"
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_orbit_001",
                                            "html_url": "https://gist.github.com/octocat/gist_orbit_001",
                                            "files": {
                                                crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {}
                                            }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_001",
                                            "html_url": "https://gist.github.com/octocat/gist_key_001",
                                            "files": {
                                                crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {}
                                            }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_orbit_001") => {
                                    let existing = st.vault_content.lock().expect("lock").clone();
                                    if let Some(content) = existing {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_orbit_001",
                                                "html_url": "https://gist.github.com/octocat/gist_orbit_001",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": content,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        (
                                            "404 Not Found",
                                            "",
                                            serde_json::json!({"message": "Not Found"}).to_string(),
                                        )
                                    }
                                }
                                ("GET", "/gists/gist_key_001") => {
                                    let existing = st.key_content.lock().expect("lock").clone();
                                    if let Some(content) = existing {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_001",
                                                "html_url": "https://gist.github.com/octocat/gist_key_001",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": content,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        (
                                            "404 Not Found",
                                            "",
                                            serde_json::json!({"message": "Not Found"}).to_string(),
                                        )
                                    }
                                }
                                ("POST", "/gists") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(content) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") =
                                            Some(content.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_001",
                                                "html_url": "https://gist.github.com/octocat/gist_key_001"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let content = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(content);
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_orbit_001",
                                                "html_url": "https://gist.github.com/octocat/gist_orbit_001"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("PATCH", "/gists/gist_orbit_001") => {
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        let parsed: serde_json::Value =
                                            serde_json::from_str(body_str).unwrap_or_default();
                                        let content = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(content);
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_orbit_001",
                                                "html_url": "https://gist.github.com/octocat/gist_orbit_001"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        (
                                            "404 Not Found",
                                            "",
                                            serde_json::json!({"message": "Not Found"}).to_string(),
                                        )
                                    }
                                }
                                ("PATCH", "/gists/gist_key_001") => {
                                    if st.key_content.lock().expect("lock").is_some() {
                                        let parsed: serde_json::Value =
                                            serde_json::from_str(body_str).unwrap_or_default();
                                        let content = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.key_content.lock().expect("lock") = Some(content);
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_001",
                                                "html_url": "https://gist.github.com/octocat/gist_key_001"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        (
                                            "404 Not Found",
                                            "",
                                            serde_json::json!({"message": "Not Found"}).to_string(),
                                        )
                                    }
                                }
                                ("DELETE", "/gists/gist_key_001") => {
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                ("DELETE", "/gists/gist_orbit_001") => {
                                    *st.vault_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => (
                                    "404 Not Found",
                                    "",
                                    serde_json::json!({"message": "unhandled"}).to_string(),
                                ),
                            };

                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    // --- Device A: Pre-configure manual passphrase mode before Device Flow sign-in, pair 2 hosts, pin project, sync ---
    let device_a = OrbitAppCore::open_in_memory().expect("device a");
    device_a.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    {
        let mut cfg = load_sync_config_from_store(&device_a.store);
        cfg.require_manual_passphrase = true;
        cfg.require_manual_passphrase_updated_at_ms = now_unix_ms();
        save_sync_config_to_store(&device_a.store, &cfg).expect("seed manual mode");
    }
    let manual_st = device_a.cloud_sync_status();
    assert!(!manual_st.instant_unlock_enabled);

    let started = device_a
        .cloud_sync_start_github_device_flow(Some("Ov23liTestClient".into()))
        .expect("start device flow");
    assert_eq!(started.user_code, "ORBT-9942");

    let poll1 = device_a
        .cloud_sync_poll_github_device_flow(&started.device_code, None)
        .expect("poll 1");
    assert_eq!(poll1.status, CloudSyncDevicePollStatus::Pending);

    let poll2 = device_a
        .cloud_sync_poll_github_device_flow(&started.device_code, None)
        .expect("poll 2");
    assert_eq!(poll2.status, CloudSyncDevicePollStatus::Authorized);
    let st_a = poll2.sync_status.expect("sync status");
    assert_eq!(st_a.account_login.as_deref(), Some("octocat"));
    assert_eq!(st_a.state, crate::cloud_sync::CloudSyncState::Locked);
    assert!(!st_a.remote_vault_exists);
    assert!(state.key_content.lock().expect("lock").is_none());

    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h1_id = kp1.host_id().expect("h1");
    let h2_id = kp2.host_id().expect("h2");
    let offer1 = PairingOffer {
        host_id: h1_id.clone(),
        hostname: "secret-studio-mac".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64,
        direct_endpoints: vec![
            "ws://127.0.0.1:6868/ws".into(),
            "ws://192.168.1.88:6868/ws".into(),
        ],
        relay_url: Some("wss://relay.private.local:7878".into()),
        pairing_secret: "sec1".into(),
    };
    let offer2 = PairingOffer {
        host_id: h2_id.clone(),
        hostname: "gpu-cluster-box".into(),
        label: None,
        daemon_pubkey_b64: kp2.public_key_b64,
        direct_endpoints: vec!["ws://10.0.0.5:6868/ws".into()],
        relay_url: None,
        pairing_secret: "sec2".into(),
    };
    device_a
        .pair_host(&offer1.to_qr_uri().expect("uri1"))
        .expect("pair h1");
    device_a
        .pair_host(&offer2.to_qr_uri().expect("uri2"))
        .expect("pair h2");
    let proj = device_a
        .upsert_project(None, &h1_id, "UltraSecretApp", vec!["/code/app".into()])
        .expect("proj");
    device_a
        .reorder_projects(vec![proj.project_id.clone()])
        .expect("order");
    device_a
        .cloud_sync_update_preferences(HashMap::from([
            ("theme".to_string(), serde_json::json!("dark")),
            ("enterToSend".to_string(), serde_json::json!(false)),
        ]))
        .expect("prefs");

    let unlock_a = device_a
        .cloud_sync_unlock_with_passphrase("super-strong-sync-passphrase")
        .expect("unlock a");
    assert!(unlock_a.pushed_remote);
    assert_eq!(unlock_a.vault_revision, 1);

    // Verify zero-knowledge property: raw Gist on GitHub must NOT contain plaintext hostnames/projects!
    let raw_gist = state
        .vault_content
        .lock()
        .expect("lock")
        .clone()
        .expect("gist written");
    assert!(raw_gist.contains("orbit-cloud-vault/v1"));
    assert!(!raw_gist.contains("secret-studio-mac"));
    assert!(!raw_gist.contains("UltraSecretApp"));
    assert!(!raw_gist.contains("relay.private.local"));

    // --- Device B: Brand-new empty device signs in, fails wrong passphrase, unlocks with right one ---
    let device_b = OrbitAppCore::open_in_memory().expect("device b");
    device_b.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    let st_b = device_b
        .cloud_sync_login_with_token("gho_test_token_xyz")
        .expect("token login");
    assert_eq!(st_b.state, crate::cloud_sync::CloudSyncState::Locked);
    assert!(st_b.remote_vault_exists);

    // Wrong passphrase must be rejected cleanly
    assert!(
        device_b
            .cloud_sync_unlock_with_passphrase("wrong-passphrase")
            .is_err()
    );

    // Correct passphrase unlocks and syncs everything immediately
    let unlock_b = device_b
        .cloud_sync_unlock_with_passphrase("super-strong-sync-passphrase")
        .expect("unlock b");
    assert_eq!(unlock_b.hosts_added, 2);
    assert_eq!(unlock_b.projects_added, 1);
    assert_eq!(unlock_b.preferences_updated, 2);

    let fleet_b = device_b.fleet_overview();
    assert_eq!(fleet_b.hosts.len(), 2);
    let synced_h1 = fleet_b
        .hosts
        .iter()
        .find(|h| h.host_id == h1_id)
        .expect("h1 on b");
    // Loopback 127.0.0.1 must have been stripped before cloud upload!
    assert_eq!(
        synced_h1.direct_endpoints,
        vec!["ws://192.168.1.88:6868/ws".to_string()]
    );
    assert_eq!(
        synced_h1.relay_url.as_deref(),
        Some("wss://relay.private.local:7878")
    );
    assert_eq!(fleet_b.projects.len(), 1);
    assert_eq!(fleet_b.projects[0].name, "UltraSecretApp");
    assert_eq!(fleet_b.project_order, vec![proj.project_id]);
    let prefs_b = device_b.cloud_sync_get_preferences();
    assert_eq!(prefs_b.get("theme"), Some(&serde_json::json!("dark")));
    assert_eq!(prefs_b.get("enterToSend"), Some(&serde_json::json!(false)));

    // --- Device B deletes h2, syncs -> Device A pulls and removes h2 via tombstone ---
    std::thread::sleep(Duration::from_millis(5));
    device_b.remove_host(&h2_id).expect("remove h2 on b");
    let sync_b = device_b.cloud_sync_now().expect("sync b push delete");
    assert!(sync_b.pushed_remote);

    let sync_a = device_a.cloud_sync_now().expect("sync a pull delete");
    assert_eq!(sync_a.hosts_removed, 1);
    assert_eq!(device_a.fleet_overview().hosts.len(), 1);
    assert_eq!(device_a.fleet_overview().hosts[0].host_id, h1_id);
}

#[test]
fn cloud_sync_zero_passphrase_auto_unlock_and_device_link_qr_flow() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockGitHubDualGist {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
    }

    let state = Arc::new(MockGitHubDualGist::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_1",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_1",
                                            "html_url": "https://gist.github.com/octocat/gist_key_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_1") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_1") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_1") | ("PATCH", "/gists/gist_vault_1") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("DELETE", "/gists/gist_key_1") => {
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };

                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    // (a) Device A signs in -> Ready immediately with zero passphrase
    let device_a = OrbitAppCore::open_in_memory().expect("device a");
    device_a.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let h1_id = kp1.host_id().expect("h1");
    let offer1 = PairingOffer {
        host_id: h1_id.clone(),
        hostname: "zero-friction-box".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64,
        direct_endpoints: vec!["ws://100.102.1.5:6868/ws".into()],
        relay_url: Some("wss://cf-tunnel.trycloudflare.com?ft=fleet_secret".into()),
        pairing_secret: "pair_sec_1".into(),
    };
    device_a
        .pair_host(&offer1.to_qr_uri().expect("pair uri"))
        .expect("pair h1");

    let st_a = device_a
        .cloud_sync_login_with_token("gho_zero_passphrase_tok")
        .expect("login a");
    assert_eq!(st_a.state, crate::cloud_sync::CloudSyncState::Ready);
    assert!(st_a.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_some());
    let raw_vault = state
        .vault_content
        .lock()
        .expect("lock")
        .clone()
        .expect("vault written");
    assert!(raw_vault.contains("orbit-cloud-vault/v1"));
    assert!(!raw_vault.contains("zero-friction-box"));

    // (b) Device B signs in with just GitHub -> immediately Ready + all hosts synced with zero passphrase!
    let device_b = OrbitAppCore::open_in_memory().expect("device b");
    device_b.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let st_b = device_b
        .cloud_sync_login_with_token("gho_zero_passphrase_tok")
        .expect("login b");
    assert_eq!(st_b.state, crate::cloud_sync::CloudSyncState::Ready);
    assert!(st_b.instant_unlock_enabled);
    let fleet_b = device_b.fleet_overview();
    assert_eq!(fleet_b.hosts.len(), 1);
    assert_eq!(fleet_b.hosts[0].host_id, h1_id);
    assert_eq!(
        fleet_b.hosts[0].relay_url.as_deref(),
        Some("wss://cf-tunnel.trycloudflare.com?ft=fleet_secret")
    );

    // (c) Device A exports 1-Scan Device Link URI -> Device C imports -> Ready with reused token + hosts!
    let link_uri = device_a
        .cloud_sync_export_device_link_uri()
        .expect("export device link");
    let device_c = OrbitAppCore::open_in_memory().expect("device c");
    device_c.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let res_c = device_c
        .cloud_sync_import_device_link_uri(&link_uri)
        .expect("import device link");
    assert_eq!(res_c.hosts_added, 1);
    assert_eq!(
        device_c.cloud_sync_status().state,
        crate::cloud_sync::CloudSyncState::Ready
    );
    assert_eq!(device_c.fleet_overview().hosts[0].host_id, h1_id);

    // (d) Enabling manual passphrase mode verifies & re-encrypts vault, deletes remote key gist -> Device D lands in Locked and can unlock with the new passphrase
    let manual_a = device_a
        .cloud_sync_enable_manual_passphrase("manual-device-d-passphrase")
        .expect("enable manual");
    assert!(!manual_a.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_none());

    let device_d = OrbitAppCore::open_in_memory().expect("device d");
    device_d.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let st_d = device_d
        .cloud_sync_login_with_token("gho_zero_passphrase_tok")
        .expect("login d");
    assert_eq!(st_d.state, crate::cloud_sync::CloudSyncState::Locked);
    assert!(st_d.remote_vault_exists);
    let unlock_d = device_d
        .cloud_sync_unlock_with_passphrase("manual-device-d-passphrase")
        .expect("unlock d with new passphrase");
    assert_eq!(unlock_d.hosts_added, 1);
    assert_eq!(device_d.fleet_overview().hosts[0].host_id, h1_id);
}

#[test]
fn live_event_before_catchup_never_jumps_contiguous_cursor_over_missing_user_prompt() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    let mut mem = HostMemoryState::new(SavedHostProfile {
        host_id: "h_gap".into(),
        hostname: "gap-host".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    mem.agents.insert(
        "ag_gap".into(),
        AgentSummary {
            agent_id: "ag_gap".into(),
            workspace_id: "ws_1".into(),
            cwd: "/repo".into(),
            title: "Gap Test".into(),
            provider: ProviderKind::Antigravity,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Running {
                turn_id: "t2".into(),
            },
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 12,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 10,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
            queued_prompts: Vec::new(),
        },
    );
    core.hosts
        .write()
        .expect("lock")
        .insert("h_gap".into(), mem);

    // Prior turn already persisted up to seq 10 before client restart
    let prev_reply = TimelineEvent {
        seq: 10,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "msg_prev".into(),
            text: "Choose option A or B?".into(),
            streaming: false,
        },
    };
    core.store
        .upsert_replica_timeline_event_for_host("h_gap", &prev_reply)
        .expect("persist prev");
    core.store
        .set_replica_contiguous_seq_for_host("h_gap", "ag_gap", 10)
        .expect("set cursor 10");

    // After restart (ag_gap NOT in caught_up_agents), TimelineLive seq 12 arrives before catchup
    let live_tool = TimelineEvent {
        seq: 12,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t2".into()),
        timestamp: now,
        payload: TimelinePayload::ToolCall {
            call_id: "tc_1".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::FileRead {
                path: "/repo/a.rs".into(),
                start_line: None,
                end_line: None,
            },
            background_task: None,
        },
    };
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineLive {
            event: Box::new(live_tool.clone()),
        },
    );

    // Contiguous cursor MUST remain at 10 (not jump to 12) so seq 11 UserPrompt is not skipped
    assert_eq!(
        core.store
            .get_replica_contiguous_seq_for_host("h_gap", "ag_gap")
            .expect("cursor"),
        10
    );
    assert_eq!(
        core.safe_catchup_since_seq_for_host("h_gap", "ag_gap", 12),
        10
    );

    // Now TimelineCatchup arrives with the missing UserPrompt (seq 11) + ToolCall (seq 12)
    let missing_prompt = TimelineEvent {
        seq: 11,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t2".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "u_opt_a".into(),
            text: "方案A".into(),
            badges: Vec::new(),
        },
    };
    let catchup_batch = vec![missing_prompt, live_tool];
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_gap".into(),
            events: catchup_batch,
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
        },
    );

    assert_eq!(
        core.store
            .get_replica_contiguous_seq_for_host("h_gap", "ag_gap")
            .expect("cursor 12"),
        12
    );
    let stage = core.agent_stage("h_gap", "ag_gap");
    assert!(stage.turns.iter().any(|t| matches!(
        &t.user_prompt,
        Some(TimelineItemView::UserPrompt { text, .. }) if text == "方案A"
    )));

    // Once caught up, a live event (seq 13) persisted by ReplicaWriter advances contiguous_seq
    let live_reply = TimelineEvent {
        seq: 13,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t2".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "msg_reply".into(),
            text: "Done!".into(),
            streaming: false,
        },
    };
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineLive {
            event: Box::new(live_reply),
        },
    );
    assert_eq!(
        core.store
            .get_replica_contiguous_seq_for_host("h_gap", "ag_gap")
            .expect("cursor 13"),
        13
    );

    // If an event was NOT persisted to SQLite (e.g., transient SQLite write error on seq 15),
    // advancing contiguous_seq with `require_event_present = true` resets cursor to 0 instead
    // of silently sealing a gap.
    let advanced = core
        .store
        .advance_replica_contiguous_seq_for_host("h_gap", "ag_gap", 15, true)
        .expect("advance check");
    assert!(!advanced);
    assert_eq!(
        core.store
            .get_replica_contiguous_seq_for_host("h_gap", "ag_gap")
            .expect("cursor reset"),
        0
    );
}

#[test]
fn search_messages_cross_host_enrichment_cjk_punctuation_and_cleanup() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    // Set up two hosts across a multi-host fleet
    let mut mem_a = HostMemoryState::new(SavedHostProfile {
        host_id: "host_devbox".into(),
        hostname: "devbox.internal".into(),
        custom_name: Some("Devbox".into()),
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk_a".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    mem_a.initial_agents_hydrated = true;
    mem_a.agents.insert(
        "ag_db".into(),
        AgentSummary {
            agent_id: "ag_db".into(),
            workspace_id: "ws_orbit".into(),
            cwd: "/Users/dev/code/orbit".into(),
            title: "SQLite FTS5 Search".into(),
            provider: ProviderKind::Antigravity,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 2,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 2,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
            queued_prompts: Vec::new(),
        },
    );
    let mut mem_b = HostMemoryState::new(SavedHostProfile {
        host_id: "host_mac".into(),
        hostname: "mac-mini".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk_b".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    mem_b.initial_agents_hydrated = true;
    mem_b.agents.insert(
        "ag_web".into(),
        AgentSummary {
            agent_id: "ag_web".into(),
            workspace_id: "ws_web".into(),
            cwd: "/srv/projects/orbit-web".into(),
            title: "Cmd+K UI".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 1,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 1,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
            queued_prompts: Vec::new(),
        },
    );

    {
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts.insert("host_devbox".into(), mem_a);
        hosts.insert("host_mac".into(), mem_b);
    }
    core.upsert_project(
        Some("proj_orbit"),
        "host_devbox",
        "Orbit Core",
        vec!["/Users/dev/code/orbit".into()],
    )
    .expect("upsert project");

    // Index replica messages across both hosts
    core.store
        .upsert_replica_timeline_events_batch_for_host(
            "host_devbox",
            &[
                TimelineEvent {
                    seq: 1,
                    epoch: 0,
                    agent_id: "ag_db".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "m1".into(),
                        text: "请实现全文检索以及 foo-bar 路由解析与 a/b 测试".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 0,
                    agent_id: "ag_db".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a1".into(),
                        text:
                            "Added nebula_fts_engine with BM25 scoring and \"unclosed quote safety."
                                .into(),
                        streaming: false,
                    },
                },
            ],
        )
        .expect("seed host_devbox");

    core.store
        .upsert_replica_timeline_event_for_host(
            "host_mac",
            &TimelineEvent {
                seq: 1,
                epoch: 0,
                agent_id: "ag_web".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a2".into(),
                    text: "Wired nebula_fts_engine into CommandPalette with 80ms debounce.".into(),
                    streaming: false,
                },
            },
        )
        .expect("seed host_mac");

    // Cross-host query returns enriched hits from both hosts
    let hits = core.search_messages("nebula_fts_engine", 10);
    assert_eq!(hits.len(), 2);
    let devbox_hit = hits
        .iter()
        .find(|h| h.host_id == "host_devbox")
        .expect("devbox hit");
    assert_eq!(devbox_hit.host_name, "Devbox");
    assert_eq!(devbox_hit.agent_id, "ag_db");
    assert_eq!(devbox_hit.title, "SQLite FTS5 Search");
    assert_eq!(devbox_hit.project_name, "Orbit Core");
    assert_eq!(devbox_hit.role, "assistant");
    assert!(
        devbox_hit
            .snippet
            .contains("<mark>nebula_fts_engine</mark>")
    );
    assert!(!devbox_hit.updated_at_rfc3339.is_empty());

    let mac_hit = hits
        .iter()
        .find(|h| h.host_id == "host_mac")
        .expect("mac hit");
    assert_eq!(mac_hit.host_name, "mac-mini");
    assert_eq!(mac_hit.project_name, "orbit-web");

    // CJK + punctuation queries through OrbitAppCore
    let cjk_hits = core.search_messages("全文检索", 10);
    assert_eq!(cjk_hits.len(), 1);
    assert_eq!(cjk_hits[0].agent_id, "ag_db");
    assert!(cjk_hits[0].snippet.contains("<mark>全文检索</mark>"));

    assert_eq!(core.search_messages("foo-bar", 10).len(), 1);
    assert_eq!(core.search_messages("a/b", 10).len(), 1);
    assert_eq!(core.search_messages("\"unclosed", 10).len(), 1);
    assert!(core.search_messages("   ", 10).is_empty());

    // Rewinding replica timeline removes rewound events from search results
    core.store
        .replace_replica_timeline_for_host("host_devbox", "ag_db", &[])
        .expect("rewind empty");
    assert!(core.search_messages("全文检索", 10).is_empty());
    assert_eq!(core.search_messages("nebula_fts_engine", 10).len(), 1);

    // Deleting agent removes remaining hit
    core.delete_agent("host_mac", "ag_web");
    assert!(core.search_messages("nebula_fts_engine", 10).is_empty());

    // Orphaned / unknown-host FTS entries never resurface with empty host_id or placeholder title
    core.store
        .upsert_replica_timeline_event_for_host(
            "host_removed",
            &TimelineEvent {
                seq: 1,
                epoch: 0,
                agent_id: "ag_ghost".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "g1".into(),
                    text: "ghost_orphan_sentinel_token".into(),
                    badges: Vec::new(),
                },
            },
        )
        .expect("seed ghost host");
    core.store
        .upsert_replica_timeline_event_for_host(
            "host_devbox",
            &TimelineEvent {
                seq: 1,
                epoch: 0,
                agent_id: "ag_missing_from_mem".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "g2".into(),
                    text: "ghost_orphan_sentinel_token".into(),
                    badges: Vec::new(),
                },
            },
        )
        .expect("seed missing agent");
    assert!(
        core.search_messages("ghost_orphan_sentinel_token", 10)
            .is_empty(),
        "orphaned host/agent FTS rows must never surface in search_messages"
    );
}

#[test]
fn merge_and_rank_search_candidates_dedupes_and_ranks_by_bm25_and_recency() {
    let now = Utc::now();
    let old_ts = (now - chrono::Duration::days(60)).to_rfc3339();
    let fresh_ts = (now - chrono::Duration::minutes(5)).to_rfc3339();

    let local = vec![
        CandidateSearchHit {
            host_id: "host_a".into(),
            agent_id: "ag_1".into(),
            seq: 50,
            turn_id: None,
            role: "assistant".into(),
            snippet: "local snippet".into(),
            timestamp_rfc3339: Some(fresh_ts.clone()),
            bm25_score: -2.0,
            agent_title: None,
            cwd: None,
            from_local: true,
            from_remote: false,
        },
        CandidateSearchHit {
            host_id: "host_a".into(),
            agent_id: "ag_2".into(),
            seq: 10,
            turn_id: Some("t_old".into()),
            role: "user".into(),
            snippet: "older tie".into(),
            timestamp_rfc3339: Some(old_ts.clone()),
            bm25_score: -2.0,
            agent_title: None,
            cwd: None,
            from_local: true,
            from_remote: false,
        },
    ];

    let remote = vec![
        // Duplicate of (host_a, ag_1, 50) carrying richer turn_id & better BM25
        CandidateSearchHit {
            host_id: "host_a".into(),
            agent_id: "ag_1".into(),
            seq: 50,
            turn_id: Some("turn_50".into()),
            role: "assistant".into(),
            snippet: "remote snippet".into(),
            timestamp_rfc3339: Some(fresh_ts),
            bm25_score: -2.5,
            agent_title: Some("Alpha Thread".into()),
            cwd: Some("/repo/alpha".into()),
            from_local: false,
            from_remote: true,
        },
        // Unloaded deep historical remote hit with strongest BM25
        CandidateSearchHit {
            host_id: "host_a".into(),
            agent_id: "ag_1".into(),
            seq: 3,
            turn_id: Some("turn_1".into()),
            role: "user".into(),
            snippet: "historical <mark>match</mark>".into(),
            timestamp_rfc3339: Some(old_ts),
            bm25_score: -6.5,
            agent_title: Some("Alpha Thread".into()),
            cwd: Some("/repo/alpha".into()),
            from_local: false,
            from_remote: true,
        },
    ];

    let merged = merge_and_rank_search_candidates(local, remote, now);
    assert_eq!(
        merged.len(),
        3,
        "duplicate (host_a, ag_1, 50) must collapse"
    );

    // Strongest BM25 (-6.5) ranks first even though older
    assert_eq!(merged[0].seq, 3);
    assert!(!merged[0].from_local && merged[0].from_remote);

    // Deduped hit (seq 50) merges remote turn_id & improved score (-2.5) and ranks second
    assert_eq!(merged[1].seq, 50);
    assert!(merged[1].from_local && merged[1].from_remote);
    assert_eq!(merged[1].turn_id.as_deref(), Some("turn_50"));

    // Older weaker hit ranks third
    assert_eq!(merged[2].agent_id, "ag_2");
    assert_eq!(merged[2].seq, 10);
}

#[test]
fn search_messages_remote_merges_unloaded_remote_hits_and_handles_offline_hosts() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    let make_host = |id: &str, name: &str, state: HostConnectionState| SavedHostProfile {
        host_id: id.into(),
        hostname: format!("{id}.internal"),
        custom_name: Some(name.into()),
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: format!("pk_{id}"),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state,
    };

    let make_agent = |id: &str, title: &str, cwd: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_1".into(),
        cwd: cwd.into(),
        title: title.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 120,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    // 1. Register an offline host (session: None) with a locally replicated tail event at seq 20
    //    and an online host wired to a synthetic outbound wire receiver.
    let (online_session, mut wire_rx) = crate::HostSessionHandle::new_test_channel();
    let ag_online = make_agent("ag_big", "Large Paginated Thread", "/workspace/orbit");
    let ag_offline = make_agent("ag_off", "Offline Mac", "/workspace/offline");

    let tail_ev_online = TimelineEvent {
        seq: 110,
        epoch: 1,
        agent_id: "ag_big".into(),
        turn_id: Some("turn_110".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "tail_110".into(),
            text: "Tail replica mentions orbit_deep_token once".into(),
            streaming: false,
        },
    };
    let tail_ev_offline = TimelineEvent {
        seq: 20,
        epoch: 1,
        agent_id: "ag_off".into(),
        turn_id: Some("turn_20".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "off_20".into(),
            text: "Offline host still finds orbit_deep_token locally".into(),
            badges: Vec::new(),
        },
    };

    core.store
        .upsert_replica_agents("host_online", std::slice::from_ref(&ag_online))
        .expect("rep online");
    core.store
        .upsert_replica_agents("host_offline", std::slice::from_ref(&ag_offline))
        .expect("rep offline");
    core.store
        .upsert_replica_timeline_event_for_host("host_online", &tail_ev_online)
        .expect("rep ev online");
    core.store
        .upsert_replica_timeline_event_for_host("host_offline", &tail_ev_offline)
        .expect("rep ev offline");

    {
        let mut guard = core.hosts.write().expect("hosts write");
        let mut online_state = HostMemoryState::new(make_host(
            "host_online",
            "Devbox",
            HostConnectionState::OnlineDirect,
        ));
        online_state.session = Some(online_session);
        online_state
            .agents
            .insert("ag_big".into(), ag_online.clone());
        // Loaded timeline window starts at seq 110 -> seq 5 is unloaded!
        online_state
            .timelines
            .insert("ag_big".into(), vec![tail_ev_online.clone()].into());
        online_state
            .timeline_has_older
            .insert("ag_big".into(), true);
        guard.insert("host_online".into(), online_state);

        let mut offline_state = HostMemoryState::new(make_host(
            "host_offline",
            "Laptop",
            HostConnectionState::Disconnected,
        ));
        offline_state
            .agents
            .insert("ag_off".into(), ag_offline.clone());
        offline_state
            .timelines
            .insert("ag_off".into(), vec![tail_ev_offline.clone()].into());
        guard.insert("host_offline".into(), offline_state);
    }

    // Spawn simulated daemon responder for `host_online`
    let core_responder = Arc::clone(&core);
    let responder_ts = now.to_rfc3339();
    core.runtime.spawn(async move {
        if let Some(crate::OutboundPayload::Wire(WireMessage::SearchMessages {
            request_id,
            query,
            agent_id,
            ..
        })) = wire_rx.recv().await
        {
            assert_eq!(query, "orbit_deep_token");
            assert_eq!(agent_id, None);
            core_responder.handle_inbound_wire(
                "host_online",
                WireMessage::SearchMessagesResult {
                    request_id,
                    hits: vec![
                        // Duplicate of tail seq 110
                        RemoteMessageSearchHit {
                            agent_id: "ag_big".into(),
                            seq: 110,
                            turn_id: Some("turn_110".into()),
                            role: "assistant".into(),
                            snippet: "Tail replica mentions <mark>orbit_deep_token</mark> once"
                                .into(),
                            timestamp: Some(responder_ts.clone()),
                            bm25_score: -1.5,
                            agent_title: "Large Paginated Thread".into(),
                            cwd: "/workspace/orbit".into(),
                        },
                        // Unloaded historical seq 5 not present in client replica!
                        RemoteMessageSearchHit {
                            agent_id: "ag_big".into(),
                            seq: 5,
                            turn_id: Some("turn_1".into()),
                            role: "user".into(),
                            snippet: "Early turn <mark>orbit_deep_token</mark> origin".into(),
                            timestamp: Some(responder_ts),
                            bm25_score: -5.2,
                            agent_title: "Large Paginated Thread".into(),
                            cwd: "/workspace/orbit".into(),
                        },
                    ],
                },
            );
        }
    });

    let resp = core.search_messages_remote_blocking(SearchMessagesRequest {
        query: "orbit_deep_token".into(),
        host_id: None,
        agent_id: None,
        limit: Some(20),
    });
    assert_eq!(resp.remote_hosts_queried, 1);
    assert_eq!(resp.remote_hosts_failed, 0);
    assert_eq!(
        resp.hits.len(),
        3,
        "unloaded seq 5 + deduped seq 110 + offline seq 20"
    );

    let unloaded_hit = resp
        .hits
        .iter()
        .find(|h| h.host_id == "host_online" && h.agent_id == "ag_big" && h.seq == 5)
        .expect("unloaded remote hit");
    assert!(unloaded_hit.is_remote);
    assert!(unloaded_hit.is_unloaded);
    assert_eq!(unloaded_hit.turn_id.as_deref(), Some("turn_1"));
    assert_eq!(unloaded_hit.host_name, "Devbox");
    assert_eq!(unloaded_hit.project_name, "orbit");

    let loaded_hit = resp
        .hits
        .iter()
        .find(|h| h.host_id == "host_online" && h.agent_id == "ag_big" && h.seq == 110)
        .expect("deduped tail hit");
    assert!(!loaded_hit.is_remote);
    assert!(!loaded_hit.is_unloaded);

    let offline_hit = resp
        .hits
        .iter()
        .find(|h| h.host_id == "host_offline" && h.agent_id == "ag_off" && h.seq == 20)
        .expect("offline local hit preserved");
    assert!(!offline_hit.is_remote);
    assert!(!offline_hit.is_unloaded);
}

#[test]
fn agent_forked_updates_host_state_and_projects_provenance_card() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    let host_id = "host_fork";
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts.insert(
            host_id.into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: host_id.into(),
                hostname: "devbox".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 7474,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: String::new(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            }),
        );
    }

    let req_id = Uuid::new_v4();
    let (tx, rx) = tokio::sync::oneshot::channel();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts
            .get_mut(host_id)
            .expect("host")
            .pending_rpcs
            .insert_typed::<ForkAgentResultView>(req_id, tx);
    }

    let forked_ws = WorkspaceSummary {
        workspace_id: "ws_wt_fork".into(),
        title: "Auth (fork)".into(),
        cwd: "/tmp/wt/auth-fork".into(),
        git_branch: Some("orbit/fork-auth".into()),
        is_worktree: true,
        updated_at: now,
        source_cwd: Some("/repo/auth".into()),
        base_ref: Some("main".into()),
        parent_workspace_id: Some("ws_main".into()),
        archived_at: None,
        background: false,
        setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
        mission_goal: None,
        project_root: Some("/repo/auth".into()),
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let forked_agent = AgentSummary {
        agent_id: "ag_fork_child".into(),
        workspace_id: "ws_wt_fork".into(),
        cwd: "/tmp/wt/auth-fork".into(),
        title: "Auth (fork)".into(),
        provider: ProviderKind::ClaudeCode,
        model: Some("sonnet".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 12,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::from([("orbit.worktree_branch".into(), "orbit/fork-auth".into())]),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 12,
        is_pinned: false,
        pinned_order: 0,
        handle: Some("fork".into()),
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: Some("ag_parent_origin".into()),
        forked_at_seq: Some(8),
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentForked {
            request_id: req_id,
            agent: Box::new(forked_agent),
            workspace: Some(Box::new(forked_ws)),
        },
    );

    let res = rx
        .blocking_recv()
        .expect("oneshot")
        .expect("fork succeeded");
    assert_eq!(res.agent.agent_id, "ag_fork_child");
    assert_eq!(
        res.agent.forked_from_agent_id.as_deref(),
        Some("ag_parent_origin")
    );
    assert_eq!(res.agent.forked_at_seq, Some(8));
    assert_eq!(
        res.workspace.as_ref().map(|w| w.workspace_id.as_str()),
        Some("ws_wt_fork")
    );

    let detail = core.host_detail(host_id).expect("detail");
    assert_eq!(
        detail.last_created_agent_id.as_deref(),
        Some("ag_fork_child")
    );
    let card = detail
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_fork_child")
        .expect("projected card");
    assert_eq!(
        card.forked_from_agent_id.as_deref(),
        Some("ag_parent_origin")
    );
    assert_eq!(card.forked_at_seq, Some(8));
    assert!(
        detail
            .workspaces
            .iter()
            .any(|w| w.workspace_id == "ws_wt_fork")
    );
}

#[test]
fn update_agent_full_guards_optimistic_id_and_uses_narrow_invalidation() {
    use std::sync::atomic::AtomicU64;

    struct EventCounter {
        fleet: AtomicU64,
        host: AtomicU64,
        timeline: AtomicU64,
    }
    impl CoreEventSubscriber for EventCounter {
        fn on_notification(&self, notification: CoreNotification) {
            match notification {
                CoreNotification::FleetChanged { .. } => {
                    self.fleet.fetch_add(1, Ordering::Relaxed);
                }
                CoreNotification::HostChanged { .. } => {
                    self.host.fetch_add(1, Ordering::Relaxed);
                }
                CoreNotification::TimelineChanged { .. } => {
                    self.timeline.fetch_add(1, Ordering::Relaxed);
                }
                _ => {}
            }
        }
    }

    let core = OrbitAppCore::open_in_memory().expect("core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let offer = PairingOffer {
        host_id: "host_opt".into(),
        hostname: "devbox".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let opt_id = core.create_agent_with_config(CreateAgentRequest {
        host_id: "host_opt",
        cwd: "/repo",
        extra_dirs: Vec::new(),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: Some("claude-opus-4-6".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: Some(false),
        mode: SessionMode::AcceptEdits,
        initial_prompt: "hello",
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
    });
    assert!(opt_id.starts_with("opt_"));

    // Clear the durable CreateAgent before checking for spurious UpdateAgent writes.
    for row in core.store.list_pending_outbox("host_opt").expect("outbox") {
        core.store.remove_pending_outbox(row.id).expect("remove");
    }

    let counter = Arc::new(EventCounter {
        fleet: AtomicU64::new(0),
        host: AtomicU64::new(0),
        timeline: AtomicU64::new(0),
    });
    core.subscribe(counter.clone());

    // Toggle fast mode on an optimistic `opt_*` agent:
    // 1. Updates local optimistic agent state
    // 2. Does NOT dispatch a wire UpdateAgent for `opt_*`
    // 3. Emits FleetChanged + HostChanged WITHOUT forcing TimelineChanged
    core.set_agent_fast_mode("host_opt", &opt_id, true);

    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get("host_opt").expect("host");
        assert!(h.agents.get(&opt_id).expect("opt agent").fast_mode);
        assert!(
            core.store
                .list_pending_outbox("host_opt")
                .expect("list")
                .is_empty(),
            "update_agent_full must not dispatch wire messages for opt_* agents"
        );
    }
    assert!(counter.fleet.load(Ordering::Relaxed) >= 1);
    assert!(counter.host.load(Ordering::Relaxed) >= 1);
    assert_eq!(
        counter.timeline.load(Ordering::Relaxed),
        0,
        "metadata-only update_agent_full must not force TimelineChanged"
    );
}

#[test]
fn historical_artifact_read_never_downgrades_cache_and_unknown_snapshot_merges() {
    use orbit_protocol::{ArtifactDetail, ArtifactKind, ArtifactRevisionMeta, ArtifactSummary};

    let core = OrbitAppCore::open_in_memory().expect("open");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_art".into(),
        hostname: "art-box".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let now = Utc::now();
    let art_a_v5 = ArtifactSummary {
        artifact_id: "art_a".into(),
        workspace_id: "ws_1".into(),
        agent_id: Some("ag_1".into()),
        title: "Dashboard".into(),
        kind: ArtifactKind::Html,
        language: Some("html".into()),
        mime_type: Some("text/html".into()),
        resource_uri: None,
        mcp_server_name: None,
        version: 5,
        byte_len: 100,
        created_at: now,
        updated_at: now,
    };
    let art_b_v1 = ArtifactSummary {
        artifact_id: "art_b".into(),
        workspace_id: "ws_2".into(),
        agent_id: Some("ag_2".into()),
        title: "Spec".into(),
        kind: ArtifactKind::Markdown,
        language: None,
        mime_type: Some("text/markdown".into()),
        resource_uri: None,
        mcp_server_name: None,
        version: 1,
        byte_len: 50,
        created_at: now,
        updated_at: now,
    };

    // Seed host cache via registered unsolicited unfiltered ListArtifacts request
    let init_req_id = Uuid::new_v4();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts
            .get_mut("host_art")
            .expect("host")
            .unsolicited_unfiltered_artifact_reqs
            .insert(init_req_id);
    }
    core.handle_inbound_wire(
        "host_art",
        WireMessage::ArtifactsSnapshot {
            request_id: init_req_id,
            artifacts: vec![art_a_v5.clone(), art_b_v1.clone()],
        },
    );
    assert_eq!(core.cached_artifacts("host_art", None, None).len(), 2);

    // 1. Reading historical v1 of art_a (latest is v5) must NOT downgrade cache to v1
    let mut art_a_v1_summary = art_a_v5.clone();
    art_a_v1_summary.version = 1;
    core.handle_inbound_wire(
        "host_art",
        WireMessage::ArtifactContent {
            request_id: Uuid::new_v4(),
            artifact: Box::new(ArtifactDetail {
                summary: art_a_v1_summary,
                content: "<div>old v1</div>".into(),
                revisions: vec![
                    ArtifactRevisionMeta {
                        version: 5,
                        created_at: now,
                        summary_note: None,
                        byte_len: 100,
                    },
                    ArtifactRevisionMeta {
                        version: 1,
                        created_at: now,
                        summary_note: None,
                        byte_len: 17,
                    },
                ],
            }),
        },
    );
    let after_hist = core.cached_artifacts("host_art", Some("ws_1"), None);
    assert_eq!(after_hist.len(), 1);
    assert_eq!(after_hist[0].version, 5);

    // 2. Late/unknown timed-out filtered snapshot for ws_1 must merge, NOT wipe ws_2!
    core.handle_inbound_wire(
        "host_art",
        WireMessage::ArtifactsSnapshot {
            request_id: Uuid::new_v4(),
            artifacts: vec![art_a_v5],
        },
    );
    let after_late = core.cached_artifacts("host_art", None, None);
    assert_eq!(
        after_late.len(),
        2,
        "unknown/late filtered snapshot must not wipe other workspaces' cached artifacts"
    );
}

#[test]
fn is_registered_local_cwd_enforces_local_registered_roots() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let offer = PairingOffer {
        host_id: "host_local_cwd_test".into(),
        hostname: "macbook".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let registered_dir =
        std::env::temp_dir().join(format!("orbit_reg_cwd_{}", uuid::Uuid::new_v4()));
    let nested_dir = registered_dir.join("packages").join("web");
    let unregistered_dir =
        std::env::temp_dir().join(format!("orbit_unreg_cwd_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&nested_dir).expect("mkdir nested");
    std::fs::create_dir_all(&unregistered_dir).expect("mkdir unreg");

    let reg_str = registered_dir.to_string_lossy().to_string();
    let nested_str = nested_dir.to_string_lossy().to_string();
    let unreg_str = unregistered_dir.to_string_lossy().to_string();

    // Remote host (`is_local == false`) must always be rejected even when registered.
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut("host_local_cwd_test").expect("host");
        h.is_local = false;
        h.discovered_projects.push(DiscoveredProject {
            path: reg_str.clone(),
            name: "reg".into(),
            git_branch: None,
            is_git_repo: true,
            last_modified_unix: 0,
            nested_git_repos: Vec::new(),
        });
    }
    assert!(!core.is_registered_local_cwd("host_local_cwd_test", &reg_str));

    // Flip to local host: registered root + nested subdir pass; `/`, `~`, `$HOME`, and unregistered fail.
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut("host_local_cwd_test").expect("host");
        h.is_local = true;
    }
    assert!(core.is_registered_local_cwd("host_local_cwd_test", &reg_str));
    assert!(core.is_registered_local_cwd("host_local_cwd_test", &nested_str));
    assert!(!core.is_registered_local_cwd("host_local_cwd_test", "/"));
    assert!(!core.is_registered_local_cwd("host_local_cwd_test", "~"));
    assert!(!core.is_registered_local_cwd("host_local_cwd_test", ""));
    assert!(!core.is_registered_local_cwd("host_local_cwd_test", &unreg_str));
    if let Some(home) = crate::desktop_ops::resolve_user_home() {
        assert!(!core.is_registered_local_cwd("host_local_cwd_test", &home.to_string_lossy()));
    }

    let _ = std::fs::remove_dir_all(&registered_dir);
    let _ = std::fs::remove_dir_all(&unregistered_dir);
}

#[test]
fn provider_subagent_catchup_paginates_resubscribes_and_cleans_on_agent_deleted() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let now = Utc::now();
    let host_id = "h_sub_page";
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_p1".into(),
            AgentSummary {
                agent_id: "ag_p1".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp".into(),
                title: "Parent".into(),
                provider: ProviderKind::Antigravity,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                latest_seq: 1,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: Vec::new(),
            },
        );
        mem.caught_up_agents.insert("ag_p1".into());
        mem.rewound_agents.insert("ag_p1".into());
        hosts.insert(host_id.into(), mem);
    }

    // 1. Open provider subagent timeline -> tracks subscription and queues SubscribeProviderSubagent
    core.open_provider_subagent_timeline(host_id, "ag_p1", "sub_a");
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(
            h.subscribed_provider_subagents
                .contains_key(&("ag_p1".to_string(), "sub_a".to_string()))
        );
        // Clear initial outbox so we can observe follow-up pagination messages cleanly
        h.transient_requests.clear();
    }

    // 2. Catchup page 1 with `has_more = true` must enqueue follow-up `since_seq = 2`
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m1".into(),
                        text: "page1-a".into(),
                        streaming: false,
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m2".into(),
                        text: "page1-b".into(),
                        streaming: false,
                    },
                },
            ],
            has_more: true,
        },
    );
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(
            h.transient_requests.iter().any(|m| matches!(
                m,
                WireMessage::SubscribeProviderSubagent {
                    parent_agent_id,
                    subagent_id,
                    since_seq: 2,
                    ..
                } if parent_agent_id == "ag_p1" && subagent_id == "sub_a"
            )),
            "has_more=true must trigger follow-up SubscribeProviderSubagent with since_seq=2"
        );
        h.transient_requests.clear();

        // 3. Reconnect helper must resubscribe active provider subagent at latest seq = 2
        let resubs = collect_provider_subagent_resubscriptions(h);
        assert_eq!(resubs, vec![("ag_p1".into(), "sub_a".into(), 2)]);
    }

    // A reconnect may return only in-place changes below the cached maximum.
    // The next page must retain the original filter, even when no event was inserted.
    let replay = |page| WireMessage::ProviderSubagentTimelineCatchup {
        request_id: Uuid::new_v4(),
        parent_agent_id: "ag_p1".into(),
        subagent_id: "sub_a".into(),
        events: vec![ProviderSubagentEvent {
            seq: 1,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "edited".into(),
                streaming: false,
            },
        }],
        has_more: true,
        page,
    };
    let mut page = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 2,
        after_seq: 0,
    };
    core.handle_inbound_wire(host_id, replay(Some(page)));
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(h.transient_requests.iter().any(|m| matches!(
            m,
            WireMessage::SubscribeProviderSubagent {
                since_seq: 2,
                after_seq: Some(1),
                ..
            }
        )));
        h.transient_requests.clear();
    }
    // Neither a nonadvancing cursor nor a repeated legacy page should loop.
    page.after_seq = 1;
    core.handle_inbound_wire(host_id, replay(Some(page)));
    core.handle_inbound_wire(host_id, replay(None));
    assert!(
        core.hosts
            .read()
            .expect("hosts")
            .get(host_id)
            .expect("host")
            .transient_requests
            .is_empty()
    );

    // 4. Empty catchup with `has_more = true` must NOT infinite-loop
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: Vec::new(),
            has_more: true,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(
            h.transient_requests.is_empty(),
            "empty catchup must not loop even if has_more=true"
        );
    }

    // 5. Logical item replacement on live/catchup (mutated seq replaces older superseded seq)
    //    and page-boundary live event ahead of catchup still triggers follow-up pagination!
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(ProviderSubagentEvent {
                seq: 10,
                parent_agent_id: "ag_p1".into(),
                subagent_id: "sub_a".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "wake_th_1".into(),
                    text: "v1".into(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(ProviderSubagentEvent {
                seq: 12,
                parent_agent_id: "ag_p1".into(),
                subagent_id: "sub_a".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "wake_th_1".into(),
                    text: "v2-expanded".into(),
                },
            }),
        },
    );
    {
        let timeline = core.provider_subagent_timeline(host_id, "ag_p1", "sub_a");
        let th_events: Vec<_> = timeline
                .iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantThinking { item_id, .. } if item_id == "wake_th_1"))
                .collect();
        assert_eq!(
            th_events.len(),
            1,
            "superseded seq 10 must be replaced in memory by seq 12"
        );
        assert_eq!(th_events[0].seq, 12);
    }

    // Now catchup delivers older page [seq 3, seq 4] with has_more=true while live seq 12 is already cached!
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts
            .get_mut(host_id)
            .expect("host")
            .transient_requests
            .clear();
    }
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: vec![
                ProviderSubagentEvent {
                    seq: 3,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m3".into(),
                        text: "page2-a".into(),
                        streaming: false,
                    },
                },
                ProviderSubagentEvent {
                    seq: 4,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m4".into(),
                        text: "page2-b".into(),
                        streaming: false,
                    },
                },
            ],
            has_more: true,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(
            h.transient_requests.iter().any(|m| matches!(
                m,
                WireMessage::SubscribeProviderSubagent {
                    parent_agent_id,
                    subagent_id,
                    since_seq: 4,
                    ..
                } if parent_agent_id == "ag_p1" && subagent_id == "sub_a"
            )),
            "catchup inserting new seqs below live seq 12 must still paginate with since_seq=4"
        );
    }

    // 6. Evicting finished timelines removes them from `subscribed_provider_subagents` (prevents reconnect thrash)
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        let mut descs = Vec::new();
        for i in 0..10 {
            let sid = format!("sub_evict_{i}");
            descs.push(ProviderSubagentDescriptor {
                subagent_id: sid.clone(),
                parent_agent_id: "ag_p1".into(),
                parent_subagent_id: None,
                title: sid.clone(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            });
            let k = ("ag_p1".to_string(), sid);
            h.subscribed_provider_subagents.insert(k.clone(), None);
            h.provider_subagent_timelines.insert(k.clone(), Vec::new());
            h.touch_provider_subagent_lru(&k);
        }
        h.provider_subagents.insert("ag_p1".into(), descs);
        h.enforce_provider_subagent_timeline_bounds(None);
        assert!(
            !h.subscribed_provider_subagents
                .contains_key(&("ag_p1".to_string(), "sub_evict_0".to_string())),
            "evicted finished subagent must also be removed from subscribed_provider_subagents"
        );
    }

    // 7. AgentDeleted must prune subagent timelines, active subagent, subscriptions, caches, and sets
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentDeleted {
            agent_id: "ag_p1".into(),
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(h.provider_subagent_timelines.is_empty());
        assert!(h.provider_subagent_access_order.is_empty());
        assert!(h.active_provider_subagent.is_none());
        assert!(h.subscribed_provider_subagents.is_empty());
        assert!(!h.stage_cache.contains_key("ag_p1"));
        assert!(!h.caught_up_agents.contains("ag_p1"));
        assert!(!h.rewound_agents.contains("ag_p1"));
    }
}

#[test]
fn export_host_pairing_uri_preserves_secret_and_rejects_empty() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let secret = orbit_crypto::generate_pairing_secret();
    let offer = PairingOffer {
        host_id: "host_export_1".into(),
        hostname: "workstation".into(),
        label: None,
        daemon_pubkey_b64: "pk_export_1".into(),
        direct_endpoints: vec!["ws://192.168.1.99:6868/ws".into()],
        relay_url: Some("wss://relay.example.com:7878".into()),
        pairing_secret: secret.clone(),
    };
    let uri = offer.to_qr_uri().expect("qr");
    core.pair_host(&uri).expect("pair host");

    let exported_uri = core
        .export_host_pairing_uri("host_export_1")
        .expect("export pairing uri");
    let decoded = PairingOffer::from_qr_uri(&exported_uri).expect("decode exported");
    assert_eq!(decoded.host_id, "host_export_1");
    assert_eq!(decoded.pairing_secret, secret);
    assert_eq!(decoded.direct_endpoints, offer.direct_endpoints);
    assert_eq!(decoded.relay_url, offer.relay_url);

    // Clearing the secret must fail closed rather than emitting a dummy secret
    {
        let mut guard = core.hosts.write().expect("hosts");
        guard
            .get_mut("host_export_1")
            .expect("host")
            .profile
            .pairing_secret
            .clear();
    }
    assert!(core.export_host_pairing_uri("host_export_1").is_err());
}

#[test]
fn qr_pairing_preserves_friendly_label_across_welcome_hostname_update() {
    let desktop = OrbitAppCore::open_in_memory().expect("desktop");
    let secret = orbit_crypto::generate_pairing_secret();
    let raw_fqdn = "ip-172-31-10-220.ap-southeast-1.compute.internal";
    let initial_offer = PairingOffer {
        host_id: "host_devbox".into(),
        hostname: raw_fqdn.into(),
        label: None,
        daemon_pubkey_b64: "pk_devbox".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com/ws/e2ee".into()),
        pairing_secret: secret.clone(),
    };
    desktop
        .pair_host(&initial_offer.to_qr_uri().expect("qr"))
        .expect("pair desktop");
    desktop
        .update_host_config(
            "host_devbox",
            None,
            None,
            Some("devbox".into()),
            None,
            None,
            None,
            false,
        )
        .expect("set desktop ssh alias");

    let exported_uri = desktop
        .export_host_pairing_uri("host_devbox")
        .expect("export uri");
    let decoded = PairingOffer::from_qr_uri(&exported_uri).expect("decode uri");
    assert_eq!(decoded.hostname, raw_fqdn);
    assert_eq!(decoded.label.as_deref(), Some("devbox"));

    // Mobile scans the exported QR (no ssh_info)
    let mobile = OrbitAppCore::open_in_memory().expect("mobile");
    let card = mobile.pair_host(&exported_uri).expect("pair mobile");
    assert_eq!(card.display_name, "devbox");
    assert_eq!(card.custom_name.as_deref(), Some("devbox"));
    assert_eq!(card.hostname, raw_fqdn);

    // Subsequent Welcome carrying raw OS FQDN MUST NOT wipe `devbox`
    mobile.handle_inbound_wire(
        "host_devbox",
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: "host_devbox".into(),
                hostname: raw_fqdn.into(),
                os: "linux".into(),
                arch: "aarch64".into(),
                daemon_version: "0.12.1".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                public_key_b64: "pk_devbox".into(),
                direct_endpoints: vec![],
                relay_url: None,
                available_providers: vec![],
                supports_exact_create_mode: true,
                supports_media_preview: true,
                supports_rich_side_sessions: true,
                supports_safe_queue_flush: true,
                board_cas_supported: true,
                composer_draft_sync_supported: true,
            }),
        },
    );
    let after_welcome = mobile
        .fleet_overview()
        .hosts
        .into_iter()
        .find(|h| h.host_id == "host_devbox")
        .expect("host_devbox card");
    assert_eq!(after_welcome.display_name, "devbox");

    // Re-pairing an already user-renamed host preserves the existing local custom_name
    mobile
        .update_host_config(
            "host_devbox",
            Some("my-gpu-box".into()),
            None,
            None,
            None,
            None,
            None,
            false,
        )
        .expect("rename");
    let repaired = mobile.pair_host(&exported_uri).expect("re-pair");
    assert_eq!(repaired.display_name, "my-gpu-box");
    assert_eq!(repaired.custom_name.as_deref(), Some("my-gpu-box"));
}

#[test]
fn mesh_connected_hosts_label_provides_safe_transient_display_fallback() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let raw_fqdn = "ip-172-31-10-220.ap-southeast-1.compute.internal";
    let mac_offer = PairingOffer {
        host_id: "host_mac".into(),
        hostname: "jessdeMacBook-Pro".into(),
        label: None,
        daemon_pubkey_b64: "pk_mac".into(),
        direct_endpoints: vec!["ws://192.168.1.10:6868/ws".into()],
        relay_url: None,
        pairing_secret: "sec_mac".into(),
    };
    let ec2_offer = PairingOffer {
        host_id: "host_ec2".into(),
        hostname: raw_fqdn.into(),
        label: None,
        daemon_pubkey_b64: "pk_ec2".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com/ws/e2ee".into()),
        pairing_secret: "sec_ec2".into(),
    };
    core.pair_host(&mac_offer.to_qr_uri().expect("mac qr"))
        .expect("pair mac");
    core.pair_host(&ec2_offer.to_qr_uri().expect("ec2 qr"))
        .expect("pair ec2");

    struct Events(Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for Events {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("events").push(event);
        }
    }
    let events = Arc::new(Events(Mutex::new(Vec::new())));
    core.subscribe(Arc::clone(&events) as Arc<dyn CoreEventSubscriber>);

    // Wrong pubkey MUST be ignored (cryptographic identity binding)
    let t1 = Utc::now();
    core.handle_inbound_wire(
        "host_mac",
        WireMessage::ConnectedHostsSnapshot {
            request_id: Uuid::new_v4(),
            hosts: vec![ConnectedHostSummary {
                registration_id: "ch_wrong_pk".into(),
                host_id: Some("host_ec2".into()),
                label: "spoofed".into(),
                daemon_pubkey_b64: "pk_other".into(),
                direct_endpoints: vec![],
                relay_url: None,
                enabled: true,
                status: orbit_protocol::ConnectedHostStatus::Online,
                last_error: None,
                available_providers: vec![],
                hostname: Some(raw_fqdn.into()),
                daemon_version: Some("0.12.1".into()),
                updated_at: t1,
            }],
        },
    );
    let card_spoof = core
        .fleet_overview()
        .hosts
        .into_iter()
        .find(|h| h.host_id == "host_ec2")
        .expect("ec2");
    assert_eq!(card_spoof.display_name, raw_fqdn);

    // Authenticated matching pubkey + host_id with friendly label adopts `devbox` transiently
    events.0.lock().expect("events").clear();
    core.handle_inbound_wire(
        "host_mac",
        WireMessage::ConnectedHostsSnapshot {
            request_id: Uuid::new_v4(),
            hosts: vec![ConnectedHostSummary {
                registration_id: "ch_devbox".into(),
                host_id: Some("host_ec2".into()),
                label: "devbox".into(),
                daemon_pubkey_b64: "pk_ec2".into(),
                direct_endpoints: vec![],
                relay_url: None,
                enabled: true,
                status: orbit_protocol::ConnectedHostStatus::Online,
                last_error: None,
                available_providers: vec![],
                hostname: Some(raw_fqdn.into()),
                daemon_version: Some("0.12.1".into()),
                updated_at: t1,
            }],
        },
    );
    let card_adopted = core
        .fleet_overview()
        .hosts
        .into_iter()
        .find(|h| h.host_id == "host_ec2")
        .expect("ec2");
    assert_eq!(card_adopted.display_name, "devbox");
    assert_eq!(card_adopted.custom_name, None);

    // Emits FleetChanged + HostChanged for host_ec2
    let mut saw_fleet = false;
    let mut saw_ec2_host_changed = false;
    for ev in events.0.lock().expect("events").drain(..) {
        match ev {
            CoreNotification::FleetChanged { .. } => saw_fleet = true,
            CoreNotification::HostChanged { host_id, .. } if host_id == "host_ec2" => {
                saw_ec2_host_changed = true;
            }
            _ => {}
        }
    }
    assert!(saw_fleet);
    assert!(saw_ec2_host_changed);

    // Exporting QR from the device that learned `devbox` propagates `label: Some("devbox")`
    let reexported = PairingOffer::from_qr_uri(
        &core
            .export_host_pairing_uri("host_ec2")
            .expect("reexport uri"),
    )
    .expect("decode reexport");
    assert_eq!(reexported.hostname, raw_fqdn);
    assert_eq!(reexported.label.as_deref(), Some("devbox"));

    // Saving unrelated config (with empty custom_name when none was set) keeps `devbox`
    core.update_host_config(
        "host_ec2",
        Some(String::new()),
        None,
        None,
        None,
        None,
        None,
        false,
    )
    .expect("noop config save");
    assert_eq!(
        core.fleet_overview()
            .hosts
            .into_iter()
            .find(|h| h.host_id == "host_ec2")
            .expect("ec2")
            .display_name,
        "devbox"
    );

    // Explicit custom_name overrides mesh label, and explicitly clearing it resets to hostname
    core.update_host_config(
        "host_ec2",
        Some("custom-box".into()),
        None,
        None,
        None,
        None,
        None,
        false,
    )
    .expect("set custom");
    assert_eq!(
        core.fleet_overview()
            .hosts
            .into_iter()
            .find(|h| h.host_id == "host_ec2")
            .expect("ec2")
            .display_name,
        "custom-box"
    );
    core.update_host_config(
        "host_ec2",
        Some(String::new()),
        None,
        None,
        None,
        None,
        None,
        false,
    )
    .expect("clear custom");
    assert_eq!(
        core.fleet_overview()
            .hosts
            .into_iter()
            .find(|h| h.host_id == "host_ec2")
            .expect("ec2")
            .display_name,
        raw_fqdn
    );

    // Removing the peer that supplied connected_hosts also clears fallback
    core.handle_inbound_wire(
        "host_mac",
        WireMessage::ConnectedHostUpdated {
            host: Box::new(ConnectedHostSummary {
                registration_id: "ch_devbox".into(),
                host_id: Some("host_ec2".into()),
                label: "devbox-v2".into(),
                daemon_pubkey_b64: "pk_ec2".into(),
                direct_endpoints: vec![],
                relay_url: None,
                enabled: true,
                status: orbit_protocol::ConnectedHostStatus::Online,
                last_error: None,
                available_providers: vec![],
                hostname: Some(raw_fqdn.into()),
                daemon_version: Some("0.12.1".into()),
                updated_at: t1 + chrono::Duration::seconds(5),
            }),
        },
    );
    assert_eq!(
        core.fleet_overview()
            .hosts
            .into_iter()
            .find(|h| h.host_id == "host_ec2")
            .expect("ec2")
            .display_name,
        "devbox-v2"
    );
    core.handle_inbound_wire(
        "host_mac",
        WireMessage::ConnectedHostRemoved {
            registration_id: "ch_devbox".into(),
        },
    );
    assert_eq!(
        core.fleet_overview()
            .hosts
            .into_iter()
            .find(|h| h.host_id == "host_ec2")
            .expect("ec2")
            .display_name,
        raw_fqdn
    );
}

#[test]
fn has_running_subagents_tracks_orbit_children_cross_host_and_provider_subagents() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    let make_host = |host_id: &str| {
        HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: format!("{host_id}.local"),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        })
    };

    let make_summary = |agent_id: &str,
                        status: AgentStatus,
                        parent_agent_id: Option<&str>,
                        parent_host_id: Option<&str>,
                        archived: bool| AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: "ws_1".into(),
        title: format!("Agent {agent_id}"),
        cwd: "/repo".into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        created_at: now,
        updated_at: now,
        latest_seq: 1,
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        timeline_epoch: 1,
        archived_at: archived.then_some(now),
        parent_agent_id: parent_agent_id.map(ToOwned::to_owned),
        parent_host_id: parent_host_id.map(ToOwned::to_owned),
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
    };

    {
        let mut h1 = make_host("h1");
        h1.agents.insert(
            "ag_parent".into(),
            make_summary("ag_parent", AgentStatus::Idle, None, None, false),
        );
        let h2 = make_host("h2");
        let mut hosts = core.hosts.write().expect("hosts write");
        hosts.insert("h1".into(), h1);
        hosts.insert("h2".into(), h2);
    }

    let parent_has_sub = |core: &OrbitAppCore| -> (bool, bool, bool) {
        let detail = core.host_detail("h1").expect("h1 detail");
        let in_detail = detail
            .agents
            .iter()
            .find(|a| a.agent_id == "ag_parent")
            .expect("parent in detail")
            .has_running_subagents;
        let sidebar = core.fleet_sidebar(
            crate::sidebar::SidebarProjectSort::Recent,
            crate::sidebar::SidebarThreadFilter::All,
            "",
            Some("h1"),
            Some("ag_parent"),
            Some("/repo"),
        );
        let in_sidebar = sidebar
            .projects
            .iter()
            .flat_map(|p| p.conversations.iter())
            .find(|c| c.agent.agent_id == "ag_parent")
            .expect("parent in sidebar")
            .agent
            .has_running_subagents;
        let in_stage = core
            .agent_stage_delta("h1", "ag_parent", 0)
            .agent
            .expect("parent in stage")
            .has_running_subagents;
        (in_detail, in_sidebar, in_stage)
    };

    // Initially Idle with no subagents -> false everywhere
    assert_eq!(parent_has_sub(&core), (false, false, false));

    // 1. Running same-host child Orbit agent -> true across detail, sidebar, stage
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_child_local",
                AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                Some("ag_parent"),
                None,
                false,
            )),
        },
    );
    assert_eq!(parent_has_sub(&core), (true, true, true));

    // Archiving the running child clears the indicator
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_child_local",
                AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                Some("ag_parent"),
                None,
                true,
            )),
        },
    );
    assert_eq!(parent_has_sub(&core), (false, false, false));

    // 2. Running cross-host child Orbit agent targeting h1/ag_parent -> true
    core.handle_inbound_wire(
        "h2",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_child_remote",
                AgentStatus::AwaitingPermission {
                    turn_id: "t_perm".into(),
                    request_id: "perm_1".into(),
                },
                Some("ag_parent"),
                Some("h1"),
                false,
            )),
        },
    );
    assert_eq!(parent_has_sub(&core), (true, true, true));

    // Child completes to Idle -> false
    core.handle_inbound_wire(
        "h2",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_child_remote",
                AgentStatus::Idle,
                Some("ag_parent"),
                Some("h1"),
                false,
            )),
        },
    );
    assert_eq!(parent_has_sub(&core), (false, false, false));

    // 3. Running provider-native subagent -> true, then Completed -> false
    core.handle_inbound_wire(
        "h1",
        WireMessage::ProviderSubagentUpdated {
            subagent: Box::new(orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_1".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Codebase Researcher".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            }),
        },
    );
    assert_eq!(parent_has_sub(&core), (true, true, true));

    core.handle_inbound_wire(
        "h1",
        WireMessage::ProviderSubagentUpdated {
            subagent: Box::new(orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_1".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Codebase Researcher".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            }),
        },
    );
    assert_eq!(parent_has_sub(&core), (false, false, false));

    // 4. Multi-hop grandchild (`h1::ag_parent -> h2::ag_mid -> h2::ag_grand`) stays consistent
    //    across clean-cache fast reads and full builds, and ignores archived/closed/errored
    //    provider-subagent parents & armed timers on archived/closed agents.
    core.handle_inbound_wire(
        "h2",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_mid",
                AgentStatus::Idle,
                Some("ag_parent"),
                Some(" h1 "),
                false,
            )),
        },
    );
    core.handle_inbound_wire(
        "h2",
        WireMessage::AgentCreated {
            request_id: Uuid::new_v4(),
            agent: Box::new(make_summary(
                "ag_grand",
                AgentStatus::Running {
                    turn_id: "t_grand".into(),
                },
                Some("ag_mid"),
                None,
                false,
            )),
        },
    );
    // First read builds cache; second read hits clean-cache fast path (`agent_has_running_subagents`).
    let built_stage_card = core
        .agent_stage_delta("h1", "ag_parent", 0)
        .agent
        .expect("parent card on build");
    let warm_stage_card = core
        .agent_stage_delta("h1", "ag_parent", built_stage_card.latest_seq)
        .agent
        .expect("parent card on warm cache");
    assert!(built_stage_card.has_running_subagents);
    assert!(warm_stage_card.has_running_subagents);
    assert_eq!(parent_has_sub(&core), (true, true, true));

    // Settle grandchild via TimelineLive StatusChanged -> ancestor stages invalidate cleanly
    core.handle_inbound_wire(
        "h2",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: "ag_grand".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::StatusChanged {
                    status: AgentStatus::Idle,
                },
            }),
        },
    );
    assert_eq!(parent_has_sub(&core), (false, false, false));

    // Stale Running provider subagent on an Errored/Closed/Archived parent is ignored
    core.handle_inbound_wire(
        "h1",
        WireMessage::ProviderSubagentUpdated {
            subagent: Box::new(orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_stale".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Stale".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            }),
        },
    );
    assert_eq!(parent_has_sub(&core), (true, true, true));
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentUpdated {
            agent: Box::new(make_summary(
                "ag_parent",
                AgentStatus::Error {
                    message: "crashed".into(),
                    recoverable: true,
                },
                None,
                None,
                false,
            )),
        },
    );
    assert_eq!(parent_has_sub(&core), (false, false, false));
}

fn core_with_stage_turns(count: u64) -> Arc<OrbitAppCore> {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    let mut mem = HostMemoryState::new(SavedHostProfile {
        host_id: "h_win".into(),
        hostname: "win-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 7474,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });

    let mut events = Vec::new();
    for t in 0..count {
        events.push(TimelineEvent {
            seq: t * 2 + 1,
            epoch: 1,
            agent_id: "ag_win".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: format!("u_{t}"),
                text: format!("Prompt #{t}"),
                badges: Vec::new(),
            },
        });
        events.push(TimelineEvent {
            seq: t * 2 + 2,
            epoch: 1,
            agent_id: "ag_win".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: format!("a_{t}"),
                text: format!("Reply #{t}"),
                streaming: false,
            },
        });
    }
    mem.timelines.insert("ag_win".into(), events.into());
    core.hosts
        .write()
        .expect("hosts write")
        .insert("h_win".into(), mem);

    core
}

#[test]
fn coalesce_timeline_updates_existing_item_id_in_place_across_user_prompt() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();

    let mem = HostMemoryState::new(SavedHostProfile {
        host_id: "h_dedup".into(),
        hostname: "dedup-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 7474,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    core.hosts
        .write()
        .expect("hosts write")
        .insert("h_dedup".into(), mem);

    // Turn 1: UserPrompt -> Thinking -> streaming AssistantMessage (`msg_turn_1`)
    for ev in [
        TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag_dedup".into(),
            turn_id: Some("t1".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "First question".into(),
                badges: Vec::new(),
            },
        },
        TimelineEvent {
            seq: 2,
            epoch: 1,
            agent_id: "ag_dedup".into(),
            turn_id: Some("t1".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantThinking {
                item_id: "th_turn_1".into(),
                text: "Initial thought".into(),
            },
        },
        TimelineEvent {
            seq: 3,
            epoch: 1,
            agent_id: "ag_dedup".into(),
            turn_id: Some("t1".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "msg_turn_1".into(),
                text: "Partial answer".into(),
                streaming: true,
            },
        },
        // Intervening Turn 2 UserPrompt arrives before Turn 1's late final events
        TimelineEvent {
            seq: 4,
            epoch: 1,
            agent_id: "ag_dedup".into(),
            turn_id: Some("t2".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "Follow-up question".into(),
                badges: Vec::new(),
            },
        },
    ] {
        core.handle_inbound_wire(
            "h_dedup",
            WireMessage::TimelineLive {
                event: Box::new(ev),
            },
        );
    }

    // Prime stage cache before late Turn 1 completions arrive
    let before = core.agent_stage_delta("h_dedup", "ag_dedup", 0);
    assert_eq!(before.changed_turns.len(), 2);
    assert!(before.changed_turns[0].has_active_item);

    // Late finalizations for `th_turn_1` and `msg_turn_1` arrive AFTER Turn 2's UserPrompt
    core.handle_inbound_wire(
        "h_dedup",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_dedup".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "th_turn_1".into(),
                    text: "Initial thought refined".into(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        "h_dedup",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 6,
                epoch: 1,
                agent_id: "ag_dedup".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_turn_1".into(),
                    text: "Partial answer completed.".into(),
                    streaming: false,
                },
            }),
        },
    );

    // Verify raw timeline kept original positions and did NOT duplicate `msg_turn_1` or `th_turn_1`
    {
        let hosts = core.hosts.read().expect("hosts read");
        let list = hosts
            .get("h_dedup")
            .expect("host")
            .timelines
            .get("ag_dedup")
            .expect("timeline");
        assert_eq!(
            list.len(),
            4,
            "must update in place without adding duplicates"
        );
        assert!(matches!(
            &list[1].payload,
            TimelinePayload::AssistantThinking { item_id, text }
                if item_id == "th_turn_1" && text == "Initial thought refined"
        ));
        assert!(matches!(
            &list[2].payload,
            TimelinePayload::AssistantMessage { item_id, text, streaming: false }
                if item_id == "msg_turn_1" && text == "Partial answer completed."
        ));
        assert!(matches!(
            &list[3].payload,
            TimelinePayload::UserPrompt { message_id, .. } if message_id == "u2"
        ));
    }

    // Verify stage reflects Turn 1 settled cleanly and Turn 2 has zero duplicated Turn 1 reply
    let stage = core.agent_stage("h_dedup", "ag_dedup");
    assert_eq!(stage.turns.len(), 2);
    assert!(!stage.turns[0].has_active_item);
    assert!(matches!(
        &stage.turns[0].terminal_reply,
        Some(TimelineItemView::AssistantMessage { item_id, text, streaming: false, .. })
            if item_id == "msg_turn_1" && text == "Partial answer completed."
    ));
    assert!(stage.turns[1].live_segments.is_empty());
    assert!(stage.turns[1].terminal_reply.is_none());
}

#[test]
fn outline_prompts_self_heals_stale_has_older_until_origin_reached() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_heal".into(),
            hostname: "heal-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_heal".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_heal".into(),
            AgentSummary {
                agent_id: "ag_heal".into(),
                workspace_id: "ws_heal".into(),
                cwd: "/tmp/heal".into(),
                title: "Heal Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: HashMap::new(),
                latest_seq: 200,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
            },
        );
        guard.insert("h_heal".into(), mem);
    }

    // Simulate stale catchup with has_older_history = false, while daemon outline_prompts
    // proves Turn 1 started at seq 10 (earlier than loaded oldest_seq = 100).
    core.handle_inbound_wire(
        "h_heal",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_heal".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: vec![
                TimelineOutlinePrompt {
                    seq: 10,
                    preview: "Earliest prompt".into(),
                },
                TimelineOutlinePrompt {
                    seq: 100,
                    preview: "Later prompt".into(),
                },
            ],
            events: vec![
                TimelineEvent {
                    seq: 100,
                    epoch: 1,
                    agent_id: "ag_heal".into(),
                    turn_id: Some("t10".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u10".into(),
                        text: "Later prompt".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 101,
                    epoch: 1,
                    agent_id: "ag_heal".into(),
                    turn_id: Some("t10".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a10".into(),
                        text: "Later reply".into(),
                        streaming: false,
                    },
                },
            ],
        },
    );
    let d0 = core.agent_stage_delta_windowed("h_heal", "ag_heal", 0, None, Some(24), None);
    assert_eq!(d0.oldest_loaded_seq, 100);
    assert!(
        d0.has_older_history,
        "outline_prompts earlier than oldest_loaded_seq must self-heal has_older_history"
    );

    // Once daemon authoritatively reports has_more_older = false on TimelineHistoryPage,
    // timeline_reached_origin stops further requests cleanly.
    core.handle_inbound_wire(
        "h_heal",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_heal".into(),
            events: Vec::new(),
            has_more_older: false,
        },
    );
    let d1 = core.agent_stage_delta_windowed(
        "h_heal",
        "ag_heal",
        d0.revision,
        Some(d0.aux_revision),
        Some(24),
        Some(0),
    );
    assert!(!d1.has_older_history);
}

#[test]
fn aux_revision_remains_stable_when_status_event_does_not_change_aux() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_aux".into(),
            hostname: "aux-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_aux".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        mem.agents.insert(
            "ag_aux".into(),
            AgentSummary {
                agent_id: "ag_aux".into(),
                workspace_id: "ws_aux".into(),
                cwd: "/tmp/aux".into(),
                title: "Aux Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: HashMap::new(),
                latest_seq: 2,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
            },
        );
        guard.insert("h_aux".into(), mem);
    }

    core.handle_inbound_wire(
        "h_aux",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_aux".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_aux".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u1".into(),
                        text: "Hi".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag_aux".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a1".into(),
                        text: "Hello".into(),
                        streaming: false,
                    },
                },
            ],
        },
    );
    let d0 = core.agent_stage_delta_windowed("h_aux", "ag_aux", 0, None, Some(24), None);

    // Emit a StatusChanged event that keeps status Idle (no change to diffs/gates/insights).
    core.handle_inbound_wire(
        "h_aux",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: "ag_aux".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::StatusChanged {
                    status: AgentStatus::Idle,
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta_windowed(
        "h_aux",
        "ag_aux",
        d0.revision,
        Some(d0.aux_revision),
        Some(24),
        Some(d0.window_start_turn_index),
    );
    assert_eq!(d1.aux_revision, d0.aux_revision);
    assert!(d1.aux_unchanged);
}

#[test]
fn welcome_adopts_daemon_relay_and_apply_relay_to_fleet_updates_all_hosts() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut guard = core.hosts.write().expect("lock");
        for (hid, relay) in [
            ("h1", None),
            ("h2", Some("ws://old.example:7878".to_string())),
        ] {
            guard.insert(
                hid.into(),
                HostMemoryState::new(SavedHostProfile {
                    host_id: hid.into(),
                    hostname: hid.into(),
                    custom_name: None,
                    ssh_alias: None,
                    route_mode: HostRouteMode::Auto,
                    remote_daemon_port: 6868,
                    custom_direct_endpoint: None,
                    daemon_pubkey_b64: format!("pk_{hid}"),
                    direct_endpoints: vec![],
                    relay_url: relay,
                    pairing_secret: String::new(),
                    pairing_secret_updated_at_ms: 0,
                    mesh_participate: true,
                    state: HostConnectionState::Disconnected,
                }),
            );
        }
    }

    core.handle_inbound_wire(
        "h1",
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: "h1".into(),
                hostname: "h1".into(),
                os: "macos".into(),
                arch: "aarch64".into(),
                public_key_b64: "pk_h1".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.9.7".into(),
                available_providers: vec![],
                relay_url: Some("https://relay.example.com".into()),
                direct_endpoints: vec![],
                supports_safe_queue_flush: false,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    assert_eq!(
        core.hosts
            .read()
            .expect("read")
            .get("h1")
            .expect("h1")
            .profile
            .relay_url
            .as_deref(),
        Some("wss://relay.example.com")
    );

    let ssh_key = orbit_relay_transport::generate_ssh_tunnel_key().expect("ssh key");
    let ssh_uri = format!(
        "ssh+relay://ec2-user@1.2.3.4:22/7878?key={}",
        ssh_key.seed_b64
    );
    let updated = core.apply_relay_to_fleet(&ssh_uri).expect("apply relay");
    assert_eq!(updated, 2);
    let hosts = core.hosts.read().expect("read");
    assert_eq!(
        hosts.get("h1").expect("h1").profile.relay_url.as_deref(),
        Some(ssh_uri.as_str())
    );
    assert_eq!(
        hosts.get("h2").expect("h2").profile.relay_url.as_deref(),
        Some(ssh_uri.as_str())
    );
    assert!(
        core.store
            .list_pending_outbox("h1")
            .expect("rows")
            .iter()
            .map(|r| serde_json::from_str::<WireMessage>(&r.payload_json).expect("wire"))
            .any(|m| matches!(
                m,
                WireMessage::ConfigureHostRelay {
                    relay_url: Some(url),
                    ..
                } if url == ssh_uri
            ))
    );
}

#[test]
fn open_in_memory_without_local_discovery_starts_empty() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    assert!(core.fleet_overview().hosts.is_empty());
}

#[test]
fn remote_host_is_never_local_and_strips_loopback_endpoints() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");
    let offer = PairingOffer {
        host_id: kp.host_id().expect("host_id"),
        hostname: "ip-172-31-33-74.ap-southeast-1.compute.internal".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: vec![
            "ws://127.0.0.1:6868/ws".into(),
            "ws://10.0.0.5:6868/ws".into(),
        ],
        relay_url: None,
        pairing_secret: "test-secret-0123456789abcdef0123456789abcdef".into(),
    };
    let card = core
        .pair_host_internal(
            &offer.to_qr_uri().expect("qr uri"),
            Some(("devbox".into(), Some(6868))),
        )
        .expect("pair ssh host");
    assert!(!card.is_local, "SSH-paired host must never be marked local");
    assert!(
        !card
            .direct_endpoints
            .iter()
            .any(|u| u.contains("127.0.0.1")),
        "remote host must strip stale loopback endpoints: {:?}",
        card.direct_endpoints
    );
    assert_eq!(card.display_name, "devbox");
}

#[test]
fn waiting_timer_is_not_active_subagent_and_sets_has_armed_timers() {
    assert!(!agent_status_is_active_for_subagent(
        &AgentStatus::Waiting {
            turn_id: Some("bgwait_1".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                timers: 1,
                ..Default::default()
            },
        }
    ));
    assert!(agent_status_is_active_for_subagent(
        &AgentStatus::AutonomousWakeup {
            turn_id: "wk_1".into(),
            source: "background_task".into(),
        }
    ));

    let now = Utc::now();
    let ag = AgentSummary {
        agent_id: "ag_timer".into(),
        workspace_id: "ws_1".into(),
        cwd: "/repo".into(),
        title: "Timer Thread".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Auto,
        status: AgentStatus::Waiting {
            turn_id: Some("bgwait_t".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                timers: 1,
                ..Default::default()
            },
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 5,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 5,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    let card = agent_to_card_view_with_timers(&ag, None, false, false);
    assert!(!card.is_running);
    assert!(card.has_armed_timers);

    let idle_with_cond_timer = AgentSummary {
        status: AgentStatus::Idle,
        ..ag
    };
    let card2 = agent_to_card_view_with_timers(&idle_with_cond_timer, None, false, true);
    assert!(!card2.is_running);
    assert!(card2.has_armed_timers);
}

#[test]
fn native_steer_routes_goal_progress_on_late_delivery_and_history_replay() {
    use orbit_protocol::AgentMessageDeliveryStatus;

    let core = core_with_stage_turns(0);
    let event = |seq, tid: &str, payload| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "ag_win".into(),
        turn_id: Some(tid.into()),
        timestamp: Utc::now(),
        payload,
    };
    let prompt = |id: &str| TimelinePayload::UserPrompt {
        message_id: id.into(),
        text: id.into(),
        badges: if id == "objective" {
            vec![PromptBadge {
                kind: "slash".into(),
                label: "/goal".into(),
                path: None,
            }]
        } else {
            vec![]
        },
    };
    let delivery = |id: &str, status| TimelinePayload::AgentMessageDeliveryUpdated {
        message_id: id.into(),
        status,
        delivery_turn_id: Some("running".into()),
        blocking_turn_id: None,
        timestamp_ms: 1000,
    };
    let reply = |id: &str| TimelinePayload::AssistantMessage {
        item_id: id.into(),
        text: id.into(),
        streaming: false,
    };
    let tool = |status| TimelinePayload::ToolCall {
        call_id: "tool".into(),
        status,
        detail: ToolCallDetail::Search {
            query: "test".into(),
            scope: None,
        },
        background_task: None,
    };
    let events = [
        event(1, "running", prompt("objective")),
        event(2, "running", reply("before")),
        event(3, "dispatch", prompt("steer")),
        event(4, "running", tool(ToolCallStatus::Running)),
        event(
            5,
            "running",
            delivery("steer", AgentMessageDeliveryStatus::Dispatched),
        ),
        event(6, "running", tool(ToolCallStatus::Completed)),
        event(7, "other", prompt("queued")),
        event(
            8,
            "other",
            delivery("queued", AgentMessageDeliveryStatus::Queued),
        ),
        event(9, "running", reply("after")),
        event(
            10,
            "running",
            delivery("steer", AgentMessageDeliveryStatus::Settled),
        ),
    ];
    let push = |ev: &TimelineEvent| {
        core.handle_inbound_wire(
            "h_win",
            WireMessage::TimelineLive {
                event: Box::new(ev.clone()),
            },
        )
    };
    for ev in &events[..4] {
        push(ev);
    }
    let before = core.agent_stage("h_win", "ag_win");
    assert!(before.turns[0].has_active_item);
    assert!(!before.turns[1].has_visible_body);

    push(&events[4]);
    let delta = core.agent_stage_delta("h_win", "ag_win", before.revision);
    assert_eq!(delta.replace_from_turn_index, 0);
    assert!(!delta.changed_turns[0].has_active_item);
    assert!(delta.changed_turns[1].has_active_item);
    let update = core.agent_timeline_delta("h_win", "ag_win", 4);
    assert!(matches!(update.upserted_items.as_slice(),
        [TimelineItemView::UserPrompt { seq: 3, turn_id: Some(tid), .. }] if tid == "running"));

    for ev in &events[5..] {
        push(ev);
        let _ = core.agent_stage("h_win", "ag_win");
    }
    let live = core.agent_stage("h_win", "ag_win");
    let projected = project_timeline_items(&events, None);
    let replay = stage::process_timeline_turns_slice(&projected, 0, 0, None);
    for turns in [&live.turns, &replay.turns] {
        assert_eq!(turns.len(), 3);
        assert_eq!(turns[0].footer_reply_text.as_deref(), Some("before"));
        assert_eq!(turns[1].anchor_seq, 3);
        assert_eq!(turns[1].footer_reply_text.as_deref(), Some("after"));
        assert!(matches!(
            turns[1].folded_steps.as_slice(),
            [TimelineItemView::ToolCall { status: ToolCallStatus::Completed, call_id, .. }] if call_id == "tool"
        ));
        assert!(!turns[2].has_visible_body);
    }
}

#[test]
fn agent_message_delivery_updates_fold_in_place_across_stage_and_stage_delta() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock hosts");
        guard.insert(
            "h_deliv".into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: "h_deliv".into(),
                hostname: "h_deliv".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk_deliv".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            }),
        );
    }
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: "h_deliv".into(),
                hostname: "h_deliv".into(),
                os: "macos".into(),
                arch: "aarch64".into(),
                public_key_b64: "pk_deliv".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.10.0".into(),
                available_providers: vec![],
                relay_url: None,
                direct_endpoints: vec![],
                supports_safe_queue_flush: false,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::WorkspacesSnapshot {
            request_id: Uuid::nil(),
            workspaces: vec![orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_deliv".into(),
                source_cwd: Some("/tmp/ws".into()),
                cwd: "/tmp/ws".into(),
                title: "Delivery Fold".into(),
                is_worktree: false,
                git_branch: None,
                base_ref: None,
                updated_at: now,
                archived_at: None,
                background: false,
                project_root: None,
                mission_goal: None,
                is_curated: false,
                parent_workspace_id: None,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
            }],
        },
    );
    let ag_summary = orbit_protocol::AgentSummary {
        agent_id: "ag_deliv".into(),
        workspace_id: "ws_deliv".into(),
        cwd: "/tmp/ws".into(),
        title: "Parent".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "turn_p1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 3,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::AgentsSnapshot {
            request_id: Uuid::nil(),
            agents: vec![ag_summary],
        },
    );
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::TimelineCatchup {
            request_id: Uuid::nil(),
            agent_id: "ag_deliv".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_deliv".into(),
                    turn_id: Some("turn_p1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "up_1".into(),
                        text: "Initial task".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag_deliv".into(),
                    turn_id: Some("turn_p1".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantThinking {
                        item_id: "th_1".into(),
                        text: "thinking".into(),
                    },
                },
                TimelineEvent {
                    seq: 3,
                    epoch: 1,
                    agent_id: "ag_deliv".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AgentMessage {
                        message_id: "am_fold_1".into(),
                        kind: orbit_protocol::AgentMessageKind::FinishNotification,
                        source_agent_id: Some("ag_sub".into()),
                        source_host_id: Some("h_deliv".into()),
                        source_title: Some("Worker".into()),
                        event: Some("finished".into()),
                        text: "done".into(),
                        permission_context: None,
                        delivery_status: Some(orbit_protocol::AgentMessageDeliveryStatus::Queued),
                        delivery_turn_id: None,
                        blocking_turn_id: Some("turn_p1".into()),
                        queued_at_ms: Some(1_000),
                        dispatched_at_ms: None,
                        settled_at_ms: None,
                    },
                },
            ],
        },
    );

    fn find_agent_message(
        turns: &[crate::stage::StageTurnView],
        start_offset: usize,
    ) -> Option<(usize, &TimelineItemView)> {
        turns.iter().enumerate().find_map(|(offset, turn)| {
            if let Some(item @ TimelineItemView::AgentMessage { .. }) = turn.agent_message.as_ref()
            {
                return Some((start_offset + offset, item));
            }
            if let Some(item) = turn.live_segments.iter().find_map(|seg| match seg {
                crate::stage::TurnLiveSegmentView::AgentMessage { item, .. } => Some(item),
                _ => None,
            }) {
                return Some((start_offset + offset, item));
            }
            turn.folded_steps
                .iter()
                .find(|it| matches!(it, TimelineItemView::AgentMessage { .. }))
                .map(|item| (start_offset + offset, item))
        })
    }

    let stage0 = core.agent_stage("h_deliv", "ag_deliv");
    let turns_len0 = stage0.turns.len();
    let (msg_turn_idx, msg_item0) =
        find_agent_message(&stage0.turns, 0).expect("queued agent_message turn present");
    match msg_item0 {
        TimelineItemView::AgentMessage {
            message_id,
            delivery_status,
            delivery_turn_id,
            blocking_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert_eq!(message_id, "am_fold_1");
            assert_eq!(
                *delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Queued)
            );
            assert!(delivery_turn_id.is_none());
            assert_eq!(blocking_turn_id.as_deref(), Some("turn_p1"));
            assert_eq!(*queued_at_ms, Some(1_000));
            assert!(dispatched_at_ms.is_none());
            assert!(settled_at_ms.is_none());
        }
        other => panic!("unexpected agent_message view: {other:?}"),
    }

    // Incremental Dispatched delivery update folds onto the original turn via agent_stage_delta.
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 4,
                epoch: 1,
                agent_id: "ag_deliv".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "am_fold_1".into(),
                    status: orbit_protocol::AgentMessageDeliveryStatus::Dispatched,
                    delivery_turn_id: Some("turn_p2".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 2_500,
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta("h_deliv", "ag_deliv", stage0.revision);
    assert_eq!(d1.total_turn_count as usize, turns_len0);
    assert!(d1.replace_from_turn_index as usize <= msg_turn_idx);
    let (found_delta_idx, delta_item) =
        find_agent_message(&d1.changed_turns, d1.replace_from_turn_index as usize)
            .expect("folded agent_message in delta");
    assert_eq!(found_delta_idx, msg_turn_idx);
    match delta_item {
        TimelineItemView::AgentMessage {
            delivery_status,
            delivery_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert_eq!(
                *delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Dispatched)
            );
            assert_eq!(delivery_turn_id.as_deref(), Some("turn_p2"));
            assert_eq!(*queued_at_ms, Some(1_000));
            assert_eq!(*dispatched_at_ms, Some(2_500));
            assert!(settled_at_ms.is_none());
        }
        other => panic!("unexpected delta agent_message: {other:?}"),
    }

    // Settled update advances status and timestamp in place across both stage and delta.
    core.handle_inbound_wire(
        "h_deliv",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_deliv".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "am_fold_1".into(),
                    status: orbit_protocol::AgentMessageDeliveryStatus::Settled,
                    delivery_turn_id: Some("turn_p2".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 4_000,
                },
            }),
        },
    );
    let d2 = core.agent_stage_delta("h_deliv", "ag_deliv", d1.revision);
    assert_eq!(d2.total_turn_count as usize, turns_len0);
    let stage2 = core.agent_stage("h_deliv", "ag_deliv");
    assert_eq!(stage2.turns.len(), turns_len0);
    let (found_stage2_idx, stage2_item) =
        find_agent_message(&stage2.turns, 0).expect("settled agent_message");
    assert_eq!(found_stage2_idx, msg_turn_idx);
    match stage2_item {
        TimelineItemView::AgentMessage {
            delivery_status,
            delivery_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert_eq!(
                *delivery_status,
                Some(orbit_protocol::AgentMessageDeliveryStatus::Settled)
            );
            assert_eq!(delivery_turn_id.as_deref(), Some("turn_p2"));
            assert_eq!(*queued_at_ms, Some(1_000));
            assert_eq!(*dispatched_at_ms, Some(2_500));
            assert_eq!(*settled_at_ms, Some(4_000));
        }
        other => panic!("unexpected settled agent_message: {other:?}"),
    }

    // interrupt_agent_and_continue dispatches InterruptTurn { preserve_queue: true }.
    let (session_handle, mut out_rx) = crate::HostSessionHandle::new_test_channel();
    {
        let mut hosts = core.hosts.write().expect("write hosts");
        hosts.get_mut("h_deliv").expect("h_deliv").session = Some(session_handle);
    }
    core.interrupt_agent_and_continue("h_deliv", "ag_deliv");
    let sent = core.runtime.block_on(async {
        tokio::time::timeout(std::time::Duration::from_secs(2), out_rx.recv())
            .await
            .expect("interrupt frame dispatched")
            .expect("channel open")
    });
    match sent {
        crate::OutboundPayload::Wire(WireMessage::InterruptTurn {
            agent_id,
            preserve_queue,
            ..
        }) => {
            assert_eq!(agent_id, "ag_deliv");
            assert!(preserve_queue);
        }
        other => panic!("unexpected outbound payload: {other:?}"),
    }
}

#[test]
fn client_preview_tunnel_bounded_queue_rejects_empty_and_overflow_and_refunds_bytes() {
    use base64::Engine as _;

    // 1. Empty frame rejected + cancels tunnel.
    {
        let tid = Uuid::new_v4();
        let (tx, _rx) = tokio::sync::mpsc::channel(MAX_PREVIEW_TUNNEL_QUEUED_FRAMES);
        let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let mut active = HashMap::new();
        active.insert(
            tid,
            PreviewTunnelSink {
                tx,
                queued_bytes,
                cancel_tx,
            },
        );
        let err = enqueue_client_preview_tunnel_data(&mut active, tid, "")
            .expect_err("empty frame must fail");
        assert!(err.contains("empty"));
        assert!(!active.contains_key(&tid));
        assert!(*cancel_rx.borrow());
    }

    // 2. Frame count cap (64 frames) rejects 65th frame non-blockingly and refunds bytes on drop.
    {
        let tid = Uuid::new_v4();
        let (tx, rx) = tokio::sync::mpsc::channel(MAX_PREVIEW_TUNNEL_QUEUED_FRAMES);
        let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let mut active = HashMap::new();
        active.insert(
            tid,
            PreviewTunnelSink {
                tx,
                queued_bytes: Arc::clone(&queued_bytes),
                cancel_tx,
            },
        );
        let b64 = base64::engine::general_purpose::STANDARD.encode(b"01234567");
        for _ in 0..MAX_PREVIEW_TUNNEL_QUEUED_FRAMES {
            enqueue_client_preview_tunnel_data(&mut active, tid, &b64).expect("within frame cap");
        }
        assert_eq!(
            queued_bytes.load(std::sync::atomic::Ordering::Acquire),
            MAX_PREVIEW_TUNNEL_QUEUED_FRAMES * 8
        );
        let err = enqueue_client_preview_tunnel_data(&mut active, tid, &b64)
            .expect_err("65th frame must overflow");
        assert!(err.contains("frame queue overflow"));
        assert!(!active.contains_key(&tid));
        assert!(*cancel_rx.borrow());
        drop(rx);
        assert_eq!(queued_bytes.load(std::sync::atomic::Ordering::Acquire), 0);
    }

    // 3. Byte cap (4 MiB) rejects overflow before hitting frame cap.
    {
        let tid = Uuid::new_v4();
        let (tx, rx) = tokio::sync::mpsc::channel(MAX_PREVIEW_TUNNEL_QUEUED_FRAMES);
        let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let mut active = HashMap::new();
        active.insert(
            tid,
            PreviewTunnelSink {
                tx,
                queued_bytes: Arc::clone(&queued_bytes),
                cancel_tx,
            },
        );
        let b64 = base64::engine::general_purpose::STANDARD
            .encode(vec![0xCDu8; MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES]);
        let max_chunks = MAX_PREVIEW_TUNNEL_QUEUED_BYTES / MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES;
        for _ in 0..max_chunks {
            enqueue_client_preview_tunnel_data(&mut active, tid, &b64).expect("within byte cap");
        }
        let err = enqueue_client_preview_tunnel_data(&mut active, tid, &b64)
            .expect_err("exceeding 4 MiB byte cap must overflow");
        assert!(err.contains("byte buffer overflow"));
        assert!(!active.contains_key(&tid));
        assert!(*cancel_rx.borrow());
        drop(rx);
        assert_eq!(queued_bytes.load(std::sync::atomic::Ordering::Acquire), 0);
    }
}

#[test]
fn apply_relay_to_fleet_updates_fleet_network_and_syncs_metadata() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let offer1 = PairingOffer {
        host_id: kp1.host_id().expect("id1"),
        hostname: "host-a".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64,
        direct_endpoints: vec!["ws://10.0.0.10:6868/ws".into()],
        relay_url: Some("ssh+relay://ec2-user@1.2.3.4:22/7878?key=legacy".into()),
        pairing_secret: "sec1".into(),
    };
    let offer2 = PairingOffer {
        host_id: kp2.host_id().expect("id2"),
        hostname: "host-b".into(),
        label: None,
        daemon_pubkey_b64: kp2.public_key_b64,
        direct_endpoints: vec!["ws://10.0.0.11:6868/ws".into()],
        relay_url: None,
        pairing_secret: "sec2".into(),
    };
    core.pair_host(&offer1.to_qr_uri().expect("uri1"))
        .expect("pair 1");
    core.pair_host(&offer2.to_qr_uri().expect("uri2"))
        .expect("pair 2");

    let count = core
        .apply_relay_to_fleet("https://cf-mesh.trycloudflare.com?ft=fleet_tok_1")
        .expect("apply relay");
    assert_eq!(count, 2);

    let net = load_fleet_network_from_store(&core.store).expect("fleet network");
    assert_eq!(
        net.primary_relay_url.as_deref(),
        Some("wss://cf-mesh.trycloudflare.com?ft=fleet_tok_1")
    );
    assert_eq!(
        net.relay_urls.first().map(String::as_str),
        Some("wss://cf-mesh.trycloudflare.com?ft=fleet_tok_1")
    );
    for h in core.fleet_overview().hosts {
        assert_eq!(
            h.relay_url.as_deref(),
            Some("wss://cf-mesh.trycloudflare.com?ft=fleet_tok_1")
        );
    }
}

#[test]
fn client_preview_tunnel_open_timeout_and_listener_close_send_remote_close() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    let (session_handle, mut out_rx) = crate::HostSessionHandle::new_test_channel();
    let host_id = "h_preview_cleanup";
    {
        let mut hosts = core.hosts.write().expect("write hosts");
        let mut h = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.to_string(),
            hostname: "remote-devbox".to_string(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_preview".to_string(),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example".to_string()),
            pairing_secret: "secret".to_string(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineRelay,
        });
        h.session = Some(session_handle.clone());
        hosts.insert(host_id.to_string(), h);
    }

    // 1. Open timeout MUST clean up maps AND send PreviewTunnelClose { reason: "open_timeout" }.
    let timeout_req_id = Uuid::new_v4();
    let timeout_tid = Uuid::new_v4();
    let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
    let (down_tx, _down_rx) = tokio::sync::mpsc::channel(4);
    let (cancel_tx, _cancel_rx) = tokio::sync::watch::channel(false);
    {
        let mut hosts = core.hosts.write().expect("write hosts");
        let h = hosts.get_mut(host_id).expect("host");
        h.pending_rpcs.insert_typed(timeout_req_id, ack_tx);
        h.active_preview_tunnels.insert(
            timeout_tid,
            PreviewTunnelSink {
                tx: down_tx,
                queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                cancel_tx,
            },
        );
    }

    let err = core
        .runtime
        .block_on(await_preview_tunnel_open_ack(
            &core,
            host_id,
            &session_handle,
            timeout_req_id,
            timeout_tid,
            ack_rx,
            Duration::from_millis(25),
        ))
        .expect_err("timed-out open must return Err");
    assert!(err.contains("Timed out"));
    {
        let hosts = core.hosts.read().expect("read hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(!h.pending_rpcs.contains_key(&timeout_req_id));
        assert!(!h.active_preview_tunnels.contains_key(&timeout_tid));
    }
    let close_msg = core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), out_rx.recv())
            .await
            .expect("PreviewTunnelClose sent on timeout")
            .expect("channel open")
    });
    assert!(
        matches!(
            close_msg,
            crate::OutboundPayload::Wire(WireMessage::PreviewTunnelClose {
                tunnel_id,
                reason: Some(ref r),
            }) if tunnel_id == timeout_tid && r == "open_timeout"
        ),
        "unexpected open-timeout wire frame: {close_msg:?}"
    );

    // 2. Closing a listener MUST abort all tracked active connections AND send
    //    PreviewTunnelClose for every active tunnel_id!
    let req1 = Uuid::new_v4();
    let tid1 = Uuid::new_v4();
    let req2 = Uuid::new_v4();
    let tid2 = Uuid::new_v4();
    let (accept_handle, conn1_handle, conn2_handle) = core.runtime.block_on(async {
        let accept = tokio::spawn(std::future::pending::<()>()).abort_handle();
        let c1 = tokio::spawn(std::future::pending::<()>()).abort_handle();
        let c2 = tokio::spawn(std::future::pending::<()>()).abort_handle();
        (accept, c1, c2)
    });
    let connections = Arc::new(std::sync::Mutex::new(PreviewListenerConnections {
        closed: false,
        conns: HashMap::from([
            (
                tid1,
                TrackedPreviewConnection {
                    request_id: req1,
                    abort_handle: conn1_handle.clone(),
                },
            ),
            (
                tid2,
                TrackedPreviewConnection {
                    request_id: req2,
                    abort_handle: conn2_handle.clone(),
                },
            ),
        ]),
    }));
    {
        let mut hosts = core.hosts.write().expect("write hosts");
        let h = hosts.get_mut(host_id).expect("host");
        for tid in [tid1, tid2] {
            let (dtx, _drx) = tokio::sync::mpsc::channel(4);
            let (ctx, _crx) = tokio::sync::watch::channel(false);
            h.active_preview_tunnels.insert(
                tid,
                PreviewTunnelSink {
                    tx: dtx,
                    queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                    cancel_tx: ctx,
                },
            );
        }
        h.active_preview_listeners.insert(
            (5173, Some("web--app.localhost".to_string())),
            ActivePreviewListener {
                session_gen: h.session_gen,
                target_port: 5173,
                proxy_host: Some("web--app.localhost".to_string()),
                local_port: 54321,
                local_url: "http://127.0.0.1:54321".to_string(),
                session: session_handle.clone(),
                runtime: core.runtime.clone(),
                connections,
                task: accept_handle.clone(),
            },
        );
    }

    let closed = core
        .close_remote_preview_tunnel(host_id, 5173, Some("web--app.localhost".to_string()))
        .expect("close listener");
    assert!(closed);

    let mut closed_tids = std::collections::HashSet::new();
    core.runtime.block_on(async {
        for _ in 0..2 {
            let msg = tokio::time::timeout(Duration::from_secs(2), out_rx.recv())
                .await
                .expect("listener close frame")
                .expect("channel open");
            match msg {
                crate::OutboundPayload::Wire(WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some(ref r),
                }) if r == "listener_closed" => {
                    closed_tids.insert(tunnel_id);
                }
                other => panic!("unexpected listener close payload: {other:?}"),
            }
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while !(accept_handle.is_finished()
            && conn1_handle.is_finished()
            && conn2_handle.is_finished())
            && tokio::time::Instant::now() < deadline
        {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    });
    assert!(closed_tids.contains(&tid1));
    assert!(closed_tids.contains(&tid2));
    assert!(accept_handle.is_finished());
    assert!(conn1_handle.is_finished());
    assert!(conn2_handle.is_finished());
    let hosts = core.hosts.read().expect("read hosts");
    let h = hosts.get(host_id).expect("host");
    assert!(!h.active_preview_tunnels.contains_key(&tid1));
    assert!(!h.active_preview_tunnels.contains_key(&tid2));
}

#[test]
fn welcome_merges_shareable_direct_endpoints_and_filters_loopback() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "spark".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://192.168.50.50:6868/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    core.handle_inbound_wire(
        &hid,
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: hid.clone(),
                hostname: "spark".into(),
                os: "linux".into(),
                arch: "aarch64".into(),
                public_key_b64: kp.public_key_b64,
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.10.4".into(),
                available_providers: vec![],
                relay_url: None,
                direct_endpoints: vec![
                    "ws://127.0.0.1:6868/ws".into(),
                    "ws://100.102.176.111:6868/ws".into(),
                ],
                supports_safe_queue_flush: false,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );

    let guard = core.hosts.read().expect("read hosts");
    let eps = &guard.get(&hid).expect("host").profile.direct_endpoints;
    assert!(eps.contains(&"ws://192.168.50.50:6868/ws".to_string()));
    assert!(eps.contains(&"ws://100.102.176.111:6868/ws".to_string()));
    assert!(!eps.contains(&"ws://127.0.0.1:6868/ws".to_string()));
}

#[test]
fn propagate_fleet_relay_upgrades_legacy_ssh_relay_and_skips_unauthenticated_legacy() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h1 = kp1.host_id().expect("h1");
    let h2 = kp2.host_id().expect("h2");
    let legacy_url = "ssh+relay://ec2-user@198.51.100.42:22/7878?key=old";

    let offer1 = PairingOffer {
        host_id: h1.clone(),
        hostname: "legacy-host".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64,
        direct_endpoints: vec![],
        relay_url: Some(legacy_url.into()),
        pairing_secret: "s1".into(),
    };
    let offer2 = PairingOffer {
        host_id: h2.clone(),
        hostname: "clean-host".into(),
        label: None,
        daemon_pubkey_b64: kp2.public_key_b64,
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "s2".into(),
    };
    core.pair_host(&offer1.to_qr_uri().expect("u1"))
        .expect("p1");
    core.pair_host(&offer2.to_qr_uri().expect("u2"))
        .expect("p2");

    // Must NOT spray legacy non-`ft=` ssh+relay:// onto hosts without it
    core.propagate_fleet_relay_to_online_hosts(legacy_url);
    {
        let guard = core.hosts.read().expect("read");
        assert_eq!(guard.get(&h2).expect("h2").profile.relay_url, None);
    }

    // Authenticated Cloudflare / ft= relay MUST upgrade BOTH None and legacy non-`ft=` hosts
    let modern_url = "wss://cayman-test.trycloudflare.com?ft=fleet_secret_1";
    core.propagate_fleet_relay_to_online_hosts(modern_url);
    let guard = core.hosts.read().expect("read");
    assert_eq!(
        guard.get(&h1).expect("h1").profile.relay_url.as_deref(),
        Some(modern_url)
    );
    assert_eq!(
        guard.get(&h2).expect("h2").profile.relay_url.as_deref(),
        Some(modern_url)
    );
}

#[test]
fn fim_and_pr_patrol_rpcs_use_pending_oneshot_maps_and_fail_on_disconnect() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    let (session_handle, mut out_rx) = crate::HostSessionHandle::new_test_channel();
    let host_id = "h_fim_patrol";
    {
        let mut hosts = core.hosts.write().expect("write hosts");
        let mut h = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.to_string(),
            hostname: "patrol-box".to_string(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_patrol".to_string(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "secret".to_string(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        h.session = Some(session_handle.clone());
        hosts.insert(host_id.to_string(), h);
    }

    // 1. Correlated success reply via handle_inbound_wire resolves get_fim_config.
    let core_reply = Arc::clone(&core);
    let cfg = core.runtime.block_on(async {
        let rpc = core.get_fim_config(host_id);
        let responder = async {
            let Some(crate::OutboundPayload::Wire(WireMessage::GetFimConfig { request_id })) =
                out_rx.recv().await
            else {
                panic!("expected GetFimConfig wire frame");
            };
            core_reply.handle_inbound_wire(
                host_id,
                WireMessage::FimConfigState {
                    request_id,
                    config: FimConfig {
                        model: Some("qwen2.5-coder:7b".into()),
                        ..FimConfig::default()
                    },
                },
            );
        };
        let (res, ()) = tokio::join!(rpc, responder);
        res.expect("fim config response")
    });
    assert_eq!(cfg.model.as_deref(), Some("qwen2.5-coder:7b"));

    // 2. Correlated RpcError resolves predict_inline_edit with an error immediately.
    let core_err = Arc::clone(&core);
    let pred_err = core.runtime.block_on(async {
        let rpc = core.predict_inline_edit(
            host_id,
            InlineEditInput {
                cwd: "/repo".into(),
                file_path: "src/lib.rs".into(),
                language: Some("rust".into()),
                prefix: "let x = ".into(),
                suffix: ";".into(),
                cursor_line: 1,
                cursor_col: 8,
            },
        );
        let responder = async {
            let Some(crate::OutboundPayload::Wire(WireMessage::PredictInlineEdit {
                request_id,
                ..
            })) = out_rx.recv().await
            else {
                panic!("expected PredictInlineEdit wire frame");
            };
            core_err.handle_inbound_wire(
                host_id,
                WireMessage::RpcError {
                    request_id: Some(request_id),
                    code: "fim_busy".into(),
                    message: "Too many pending predictions".into(),
                },
            );
        };
        let (res, ()) = tokio::join!(rpc, responder);
        res.expect_err("expected rpc error")
    });
    assert!(pred_err.contains("fim_busy"));

    // 3. Unexpected disconnect drains pending_pr_patrols promptly (never waits 130s).
    let core_disc = Arc::clone(&core);
    let start = std::time::Instant::now();
    let patrol_err = core.runtime.block_on(async {
        let rpc = core.run_pr_patrol(host_id, "/repo".into(), None, None, None, false);
        let disconnector = async {
            let Some(crate::OutboundPayload::Wire(WireMessage::RunPrPatrol { .. })) =
                out_rx.recv().await
            else {
                panic!("expected RunPrPatrol wire frame");
            };
            core_disc.handle_unexpected_disconnect(host_id, None);
        };
        let (res, ()) = tokio::join!(rpc, disconnector);
        res.expect_err("expected disconnect error")
    });
    assert!(start.elapsed() < Duration::from_secs(2));
    assert!(
        patrol_err.to_ascii_lowercase().contains("disconnect")
            || patrol_err.to_ascii_lowercase().contains("lost")
            || !patrol_err.is_empty()
    );
}

#[test]
fn welcome_upgrades_legacy_ssh_relay_to_modern_cloudflare_relay_and_promotes_fleet_primary() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h1 = kp1.host_id().expect("h1");
    let h2 = kp2.host_id().expect("h2");
    let legacy_url = "ssh+relay://ec2-user@198.51.100.42:22/7878?key=old";
    let modern_url = "wss://cayman-welcome-upgrade.trycloudflare.com?ft=fleet_secret_w1";

    assert!(!should_adopt_daemon_relay(
        Some(legacy_url),
        modern_url,
        false,
        true
    ));
    assert!(should_adopt_daemon_relay(
        Some(legacy_url),
        modern_url,
        false,
        false
    ));
    assert!(should_adopt_daemon_relay(
        Some("wss://old-cf.trycloudflare.com?ft=fleet_secret_w1"),
        modern_url,
        true,
        false
    ));
    assert!(!should_adopt_daemon_relay(
        Some("wss://custom-other.trycloudflare.com?ft=fleet_secret_w1"),
        modern_url,
        false,
        false
    ));

    for (hid, name, pubkey, sec) in [
        (&h1, "spark-box", kp1.public_key_b64.clone(), "s1"),
        (&h2, "mac-box", kp2.public_key_b64.clone(), "s2"),
    ] {
        let offer = PairingOffer {
            host_id: hid.clone(),
            hostname: name.into(),
            label: None,
            daemon_pubkey_b64: pubkey,
            direct_endpoints: vec![],
            relay_url: Some(legacy_url.into()),
            pairing_secret: sec.into(),
        };
        core.pair_host(&offer.to_qr_uri().expect("uri"))
            .expect("pair");
    }

    let stale_net = crate::cloud_sync::SyncedFleetNetwork {
        fleet_id: None,
        primary_relay_url: Some(legacy_url.into()),
        primary_relay_host_id: Some(h2.clone()),
        relay_urls: vec![legacy_url.into()],
        updated_at_ms: 100,
    };
    save_fleet_network_to_store(&core.store, &stale_net).expect("save fleet network");

    core.handle_inbound_wire(
        &h1,
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: h1.clone(),
                hostname: "spark-box".into(),
                os: "linux".into(),
                arch: "aarch64".into(),
                public_key_b64: kp1.public_key_b64.clone(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.11.0".into(),
                available_providers: vec![],
                relay_url: Some(modern_url.into()),
                direct_endpoints: vec!["ws://127.0.0.1:6868/ws".into()],
                supports_safe_queue_flush: true,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );

    {
        let guard = core.hosts.read().expect("read hosts");
        assert_eq!(
            guard.get(&h1).expect("h1").profile.relay_url.as_deref(),
            Some(modern_url)
        );
        assert_eq!(
            guard.get(&h2).expect("h2").profile.relay_url.as_deref(),
            Some(modern_url)
        );
    }
    let persisted_net =
        load_fleet_network_from_store(&core.store).expect("persisted fleet network");
    assert_eq!(persisted_net.primary_relay_url.as_deref(), Some(modern_url));
    assert_eq!(
        persisted_net.primary_relay_host_id.as_deref(),
        Some(h1.as_str())
    );

    // Pending manual relay override must protect against stale Welcome overwrite until ack.
    let manual_url = "wss://manual-override.trycloudflare.com?ft=fleet_secret_w1";
    {
        let mut guard = core.hosts.write().expect("write hosts");
        let h = guard.get_mut(&h1).expect("h1");
        h.profile.relay_url = Some(manual_url.into());
        h.pending_relay_override = true;
    }
    core.handle_inbound_wire(
        &h1,
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: h1.clone(),
                hostname: "spark-box".into(),
                os: "linux".into(),
                arch: "aarch64".into(),
                public_key_b64: kp1.public_key_b64,
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.11.0".into(),
                available_providers: vec![],
                relay_url: Some(modern_url.into()),
                direct_endpoints: vec![],
                supports_safe_queue_flush: true,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    assert_eq!(
        core.hosts
            .read()
            .expect("read")
            .get(&h1)
            .expect("h1")
            .profile
            .relay_url
            .as_deref(),
        Some(manual_url)
    );
    core.handle_inbound_wire(
        &h1,
        WireMessage::HostRelayConfigured {
            request_id: Uuid::new_v4(),
            relay_url: Some(manual_url.into()),
        },
    );
    assert!(
        !core
            .hosts
            .read()
            .expect("read")
            .get(&h1)
            .expect("h1")
            .pending_relay_override
    );
}

#[test]
fn ensure_fleet_relay_fabric_upgrades_legacy_primary_and_propagates_to_offline_hosts() {
    let tmp_db =
        std::env::temp_dir().join(format!("orbit-relay-fabric-upgrade-{}.db", Uuid::new_v4()));
    {
        let core = OrbitAppCore::open_with_options_and_key(&tmp_db, false, Some([7; 32]))
            .expect("open core");
        let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
        let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
        let h1 = kp1.host_id().expect("h1");
        let h2 = kp2.host_id().expect("h2");
        let legacy_url = "ssh+relay://ec2-user@198.51.100.42:22/7878?key=old";
        let modern_url = "wss://fabric-modern.trycloudflare.com?ft=fleet_secret_f2";

        core.pair_host(
            &PairingOffer {
                host_id: h1.clone(),
                hostname: "offline-legacy".into(),
                label: None,
                daemon_pubkey_b64: kp1.public_key_b64,
                direct_endpoints: vec![],
                relay_url: Some(legacy_url.into()),
                pairing_secret: "s1".into(),
            }
            .to_qr_uri()
            .expect("u1"),
        )
        .expect("p1");
        core.pair_host(
            &PairingOffer {
                host_id: h2.clone(),
                hostname: "modern-host".into(),
                label: None,
                daemon_pubkey_b64: kp2.public_key_b64,
                direct_endpoints: vec![],
                relay_url: Some(modern_url.into()),
                pairing_secret: "s2".into(),
            }
            .to_qr_uri()
            .expect("u2"),
        )
        .expect("p2");

        save_fleet_network_to_store(
            &core.store,
            &crate::cloud_sync::SyncedFleetNetwork {
                fleet_id: None,
                primary_relay_url: Some(legacy_url.into()),
                primary_relay_host_id: Some(h1.clone()),
                relay_urls: vec![legacy_url.into()],
                updated_at_ms: 10,
            },
        )
        .expect("seed legacy fleet net");

        core.runtime
            .block_on(core.ensure_fleet_relay_fabric_async());

        let upgraded_net =
            load_fleet_network_from_store(&core.store).expect("upgraded fleet network");
        assert_eq!(upgraded_net.primary_relay_url.as_deref(), Some(modern_url));
        assert_eq!(
            core.hosts
                .read()
                .expect("read")
                .get(&h1)
                .expect("h1")
                .profile
                .relay_url
                .as_deref(),
            Some(modern_url)
        );
        let persisted_hosts = core
            .store
            .list_client_hosts()
            .expect("list persisted hosts");
        let stored_h1 = persisted_hosts
            .iter()
            .find(|h| h.host_id == h1)
            .expect("stored h1");
        assert_eq!(stored_h1.relay_url.as_deref(), Some(modern_url));
    }
    let _ = std::fs::remove_file(&tmp_db);
}

#[test]
fn cloud_sync_backfills_auto_unlock_key_gist_for_pre_v011_vault_and_respects_manual_mode() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockBackfillGist {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
    }

    let state = Arc::new(MockBackfillGist::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_1",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_1",
                                            "html_url": "https://gist.github.com/octocat/gist_key_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_1") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "ETag: \"v1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_1") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_1") | ("PATCH", "/gists/gist_vault_1") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"v2\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("DELETE", "/gists/gist_key_1") => {
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    // 1. Seed a pre-v0.11.0 passphrase-protected vault with NO key gist yet.
    let salt = orbit_crypto::generate_vault_salt_b64();
    let seed_key = orbit_crypto::derive_vault_key(
        "legacy-passphrase-123",
        &salt,
        orbit_crypto::VaultKdfParams::default(),
    )
    .expect("derive seed key");
    let seed_payload = crate::cloud_sync::CloudVaultPayload {
        schema_version: crate::cloud_sync::CLOUD_VAULT_SCHEMA_VERSION,
        revision: 1,
        updated_at_ms: now_unix_ms(),
        ..Default::default()
    };
    let seed_client = GitHubCloudClient::with_bases(&base_url, &base_url);
    rt.block_on(crate::cloud_sync::push_vault_payload(
        &seed_client,
        "gho_pre_v011",
        None,
        &seed_key,
        &seed_payload,
    ))
    .expect("seed pre-v0.11.0 vault");
    assert!(state.key_content.lock().expect("lock").is_none());

    // 2. Device A logs in (Locked because key gist is absent) and unlocks -> key gist backfilled!
    let device_a = OrbitAppCore::open_in_memory_with_discovery(false).expect("device a");
    device_a.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let st_locked = device_a
        .cloud_sync_login_with_token("gho_pre_v011")
        .expect("login a");
    assert_eq!(st_locked.state, crate::cloud_sync::CloudSyncState::Locked);
    device_a
        .cloud_sync_unlock_with_passphrase("legacy-passphrase-123")
        .expect("unlock a");
    assert!(state.key_content.lock().expect("lock").is_some());
    assert!(
        load_sync_config_from_store(&device_a.store)
            .key_gist_id
            .is_some()
    );

    // 3. Cached-key device upgrading from v0.10.x (key_gist_id=None, key cached) also backfills on sync.
    *state.key_content.lock().expect("lock") = None;
    {
        let mut cfg = load_sync_config_from_store(&device_a.store);
        cfg.key_gist_id = None;
        save_sync_config_to_store(&device_a.store, &cfg).expect("clear key gist id");
    }
    device_a.cloud_sync_now().expect("sync backfills key gist");
    assert!(state.key_content.lock().expect("lock").is_some());

    // 4. Enabling manual mode verifies passphrase, deletes key gist & propagates flag so peer C does NOT recreate it.
    device_a
        .cloud_sync_enable_manual_passphrase("legacy-passphrase-123")
        .expect("enable manual");
    device_a.cloud_sync_now().expect("push manual flag");
    assert!(state.key_content.lock().expect("lock").is_none());

    let device_c = OrbitAppCore::open_in_memory_with_discovery(false).expect("device c");
    device_c.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let st_c = device_c
        .cloud_sync_login_with_token("gho_pre_v011")
        .expect("login c");
    assert_eq!(st_c.state, crate::cloud_sync::CloudSyncState::Locked);
    device_c
        .cloud_sync_unlock_with_passphrase("legacy-passphrase-123")
        .expect("unlock c");
    assert!(!device_c.cloud_sync_status().instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_none());
}

#[test]
fn cloud_sync_auto_scheduler_coalesces_dirty_bursts_and_backs_off_on_rate_limit() {
    use std::sync::atomic::{AtomicBool, AtomicU32};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockStormServer {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
        gists_list_calls: AtomicU32,
        get_vault_calls: AtomicU32,
        patch_vault_calls: AtomicU32,
        force_rate_limit: AtomicBool,
    }

    let state = Arc::new(MockStormServer::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            if st.force_rate_limit.load(Ordering::SeqCst)
                                && (path.starts_with("/gists"))
                            {
                                let reset_ts = (now_unix_ms() / 1000).saturating_add(180);
                                let rl_headers = format!(
                                    "x-ratelimit-remaining: 0\r\nx-ratelimit-reset: {reset_ts}\r\n"
                                );
                                let body = serde_json::json!({
                                    "message": "API rate limit exceeded for user ID 1"
                                })
                                .to_string();
                                let raw = format!(
                                    "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\n{rl_headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                                    body.len()
                                );
                                let _ = sock.write_all(raw.as_bytes()).await;
                                return;
                            }

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    st.gists_list_calls.fetch_add(1, Ordering::SeqCst);
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_1",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_1",
                                            "html_url": "https://gist.github.com/octocat/gist_key_1",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_1") => {
                                    st.get_vault_calls.fetch_add(1, Ordering::SeqCst);
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "ETag: \"etag_get_1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_1") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_1") | ("PATCH", "/gists/gist_vault_1") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_1",
                                                "html_url": "https://gist.github.com/octocat/gist_key_1"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        st.patch_vault_calls.fetch_add(1, Ordering::SeqCst);
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"etag_push_1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_1",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_1"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    core.pair_host(
        &PairingOffer {
            host_id: kp.host_id().expect("hid"),
            hostname: "storm-box".into(),
            label: None,
            daemon_pubkey_b64: kp.public_key_b64,
            direct_endpoints: vec![],
            relay_url: Some("wss://storm.trycloudflare.com?ft=tok".into()),
            pairing_secret: "sec".into(),
        }
        .to_qr_uri()
        .expect("uri"),
    )
    .expect("pair");
    core.cloud_sync_login_with_token("gho_storm_tok")
        .expect("login");

    let cfg_after_login = load_sync_config_from_store(&core.store);
    assert_eq!(
        cfg_after_login.last_etag.as_deref(),
        Some("\"etag_push_1\"")
    );

    // Reset counters & last_auto_ms, then fire a burst of dirty auto-sync triggers.
    state.gists_list_calls.store(0, Ordering::SeqCst);
    state.get_vault_calls.store(0, Ordering::SeqCst);
    state.patch_vault_calls.store(0, Ordering::SeqCst);
    core.cloud_sync_last_auto_ms.store(0, Ordering::SeqCst);

    core.cloud_sync_update_preferences(HashMap::from([(
        "theme".to_string(),
        serde_json::json!("dark"),
    )]))
    .expect("update pref");
    for i in 0..20 {
        core.schedule_cloud_auto_sync(i % 2 == 0);
    }

    core.runtime.block_on(async {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < deadline {
            if core.cloud_sync_last_auto_ms.load(Ordering::SeqCst) > 0
                && !core.cloud_sync_in_flight.load(Ordering::SeqCst)
                && state.patch_vault_calls.load(Ordering::SeqCst) >= 1
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        tokio::time::sleep(Duration::from_millis(150)).await;
    });

    assert_eq!(state.gists_list_calls.load(Ordering::SeqCst), 0);
    assert_eq!(state.get_vault_calls.load(Ordering::SeqCst), 1);
    assert_eq!(state.patch_vault_calls.load(Ordering::SeqCst), 1);

    // Simulated 403 rate limit records backoff window and user-facing message.
    state.force_rate_limit.store(true, Ordering::SeqCst);
    let now_before = unix_ms_now();
    let err = core.cloud_sync_now().expect_err("expected 403 rate limit");
    assert!(err.to_string().to_ascii_lowercase().contains("rate"));
    assert!(
        core.cloud_sync_backoff_until_ms.load(Ordering::SeqCst)
            >= now_before.saturating_add(50_000)
    );
    let err_msg = core
        .cloud_sync_status()
        .last_error
        .expect("last_error recorded");
    assert!(err_msg.contains("rate limit") && err_msg.contains("paused"));
}

#[test]
fn interrupt_optimistic_agent_settles_locally_and_cancels_on_agent_created() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    let profile = SavedHostProfile {
        host_id: "host_opt_cancel".into(),
        hostname: "opt-cancel-box".into(),
        custom_name: Some("Opt Cancel Box".into()),
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk_opt_cancel".into(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    };
    {
        let mut guard = core.hosts.write().expect("hosts");
        let mut state = HostMemoryState::new(profile);
        state.session = Some(handle);
        guard.insert("host_opt_cancel".into(), state);
    }

    let opt_id = core.create_agent_with_config(CreateAgentRequest {
        host_id: "host_opt_cancel",
        cwd: "/tmp/big_repo",
        extra_dirs: Vec::new(),
        provider: ProviderKind::Antigravity,
        model: Some("gemini-4-neon".into()),
        effort: None,
        fast_mode: None,
        mode: SessionMode::FullAccess,
        initial_prompt: "你好",
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
        acp_agent_id: None,
    });
    assert!(opt_id.starts_with("opt_"));
    assert!(
        core.host_detail("host_opt_cancel")
            .expect("detail")
            .agents
            .into_iter()
            .find(|a| a.agent_id == opt_id)
            .expect("opt card")
            .is_running
    );

    let create_frame = core.runtime.block_on(rx.recv()).expect("create frame");
    let (create_req_id, create_receipt) = match create_frame {
        crate::OutboundPayload::ConfirmedWire(WireMessage::CreateAgent(req), receipt) => {
            (req.request_id, receipt)
        }
        other => panic!("expected confirmed CreateAgent frame, got {other:?}"),
    };
    create_receipt.send(Ok(())).expect("ack create");

    // Cancel while still in optimistic `opt_*` state
    core.interrupt_agent("host_opt_cancel", &opt_id);

    // Local UI state must immediately stop spinning (not is_running), and NO `InterruptTurn`
    // with `opt_*` may be dispatched to the daemon.
    let card_after_cancel = core
        .host_detail("host_opt_cancel")
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| a.agent_id == opt_id)
        .expect("opt card after cancel");
    assert!(!card_after_cancel.is_running);
    assert!(
        rx.try_recv().is_err(),
        "cancelling opt_* must not emit InterruptTurn with synthetic opt_* ID"
    );

    // Now `AgentCreated` arrives from daemon (with status Initializing) -> client keeps it
    // Idle AND dispatches `InterruptTurn` for the real `ag_*` ID!
    let now = Utc::now();
    let real_agent = AgentSummary {
        agent_id: "ag_real_cancelled".into(),
        workspace_id: "ws_real".into(),
        cwd: "/tmp/big_repo".into(),
        title: "你好".into(),
        provider: ProviderKind::Antigravity,
        model: Some("gemini-4-neon".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Initializing,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    core.handle_inbound_wire(
        "host_opt_cancel",
        WireMessage::AgentCreated {
            request_id: create_req_id,
            agent: Box::new(real_agent.clone()),
        },
    );
    // Even if a stale `AgentUpdated(Initializing)` broadcast arrives right after `AgentCreated`,
    // the cancelled session must NOT regress back to running.
    core.handle_inbound_wire(
        "host_opt_cancel",
        WireMessage::AgentUpdated {
            agent: Box::new(real_agent.clone()),
        },
    );

    let real_card = core
        .host_detail("host_opt_cancel")
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| a.agent_id == "ag_real_cancelled")
        .expect("real card");
    assert!(!real_card.is_running);

    // Must observe `InterruptTurn` queued/dispatched for `ag_real_cancelled` (alongside
    // `SubscribeTimeline` from `open_agent_timeline`).
    let mut saw_real_interrupt = false;
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while std::time::Instant::now() < deadline && !saw_real_interrupt {
        match core
            .runtime
            .block_on(async { tokio::time::timeout(Duration::from_millis(500), rx.recv()).await })
        {
            Ok(Some(crate::OutboundPayload::ConfirmedWire(
                WireMessage::InterruptTurn { agent_id, .. },
                receipt,
            ))) => {
                receipt.send(Ok(())).expect("ack interrupt");
                if agent_id == "ag_real_cancelled" {
                    saw_real_interrupt = true;
                }
            }
            Ok(Some(crate::OutboundPayload::Wire(_)))
            | Ok(Some(crate::OutboundPayload::Terminal(_))) => {}
            Ok(Some(crate::OutboundPayload::ConfirmedWire(_, receipt))) => {
                let _ = receipt.send(Ok(()));
            }
            Ok(None) | Err(_) => break,
        }
    }
    assert!(
        saw_real_interrupt,
        "client must forward InterruptTurn to real agent_id once AgentCreated resolves"
    );

    // Also verify the race where `AgentCreated` arrives right before the UI calls
    // `interrupt_agent` using the stale `opt_*` ID stored in `replaced_optimistic_agents`.
    let opt_id2 = core.create_agent_with_config(CreateAgentRequest {
        host_id: "host_opt_cancel",
        cwd: "/tmp/big_repo",
        extra_dirs: Vec::new(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: None,
        mode: SessionMode::FullAccess,
        initial_prompt: "race test",
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
        acp_agent_id: None,
    });
    let create_req_id2 = loop {
        match core
            .runtime
            .block_on(async { tokio::time::timeout(Duration::from_millis(500), rx.recv()).await })
        {
            Ok(Some(crate::OutboundPayload::ConfirmedWire(
                WireMessage::CreateAgent(req),
                receipt,
            ))) => {
                receipt.send(Ok(())).expect("ack create 2");
                break req.request_id;
            }
            Ok(Some(crate::OutboundPayload::ConfirmedWire(_, receipt))) => {
                let _ = receipt.send(Ok(()));
            }
            Ok(Some(crate::OutboundPayload::Wire(_)))
            | Ok(Some(crate::OutboundPayload::Terminal(_))) => {}
            other => panic!("unexpected outbound payload before second CreateAgent: {other:?}"),
        }
    };
    let mut real_agent2 = real_agent;
    real_agent2.agent_id = "ag_real_replaced".into();
    real_agent2.status = AgentStatus::Initializing;
    core.handle_inbound_wire(
        "host_opt_cancel",
        WireMessage::AgentCreated {
            request_id: create_req_id2,
            agent: Box::new(real_agent2),
        },
    );
    core.interrupt_agent("host_opt_cancel", &opt_id2);
    let replaced_card = core
        .host_detail("host_opt_cancel")
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| a.agent_id == "ag_real_replaced")
        .expect("replaced real card");
    assert!(!replaced_card.is_running);

    let mut saw_replaced_interrupt = false;
    let deadline2 = std::time::Instant::now() + Duration::from_secs(3);
    while std::time::Instant::now() < deadline2 && !saw_replaced_interrupt {
        match core
            .runtime
            .block_on(async { tokio::time::timeout(Duration::from_millis(500), rx.recv()).await })
        {
            Ok(Some(crate::OutboundPayload::ConfirmedWire(
                WireMessage::InterruptTurn { agent_id, .. },
                receipt,
            ))) => {
                receipt.send(Ok(())).expect("ack interrupt 2");
                if agent_id == "ag_real_replaced" {
                    saw_replaced_interrupt = true;
                }
            }
            Ok(Some(crate::OutboundPayload::Wire(WireMessage::InterruptTurn {
                agent_id, ..
            }))) => {
                if agent_id == "ag_real_replaced" {
                    saw_replaced_interrupt = true;
                }
            }
            Ok(Some(crate::OutboundPayload::Wire(_)))
            | Ok(Some(crate::OutboundPayload::Terminal(_))) => {}
            Ok(Some(crate::OutboundPayload::ConfirmedWire(_, receipt))) => {
                let _ = receipt.send(Ok(()));
            }
            Ok(None) | Err(_) => break,
        }
    }
    assert!(
        saw_replaced_interrupt,
        "interrupting stale opt_* ID after replacement must forward InterruptTurn to real agent_id"
    );
}

#[test]
fn cloud_sync_enable_manual_passphrase_reencrypts_random_vault_and_survives_logout() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockGistState {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
    }

    let state = Arc::new(MockGistState::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_reg",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_reg",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_reg",
                                            "html_url": "https://gist.github.com/octocat/gist_key_reg",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_reg") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "ETag: \"v-reg-2\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_reg",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_reg",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_reg") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_reg",
                                                "html_url": "https://gist.github.com/octocat/gist_key_reg",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists")
                                | ("PATCH", "/gists/gist_key_reg")
                                | ("PATCH", "/gists/gist_vault_reg") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_reg",
                                                "html_url": "https://gist.github.com/octocat/gist_key_reg"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"v-reg-2\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_reg",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_reg"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("DELETE", "/gists/gist_key_reg") => {
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    // 1. Zero-passphrase setup (random vault key) with real fleet/project/preference data.
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("open core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let host_id = kp.host_id().expect("host_id");
    let offer = PairingOffer {
        host_id: host_id.clone(),
        hostname: "precious-workstation".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: vec!["ws://192.168.10.20:6868/ws".into()],
        relay_url: Some("wss://relay.example.com?ft=tok123".into()),
        pairing_secret: "secret_xyz".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("pair uri"))
        .expect("pair host");
    let proj = core
        .upsert_project(
            None,
            &host_id,
            "MissionCriticalRepo",
            vec!["/srv/repo".into()],
        )
        .expect("upsert project");
    core.cloud_sync_update_preferences(HashMap::from([(
        "theme".to_string(),
        serde_json::json!("dark"),
    )]))
    .expect("update prefs");

    let login_status = core
        .cloud_sync_login_with_token("gho_random_vault_tok")
        .expect("zero-passphrase login");
    assert_eq!(login_status.state, crate::cloud_sync::CloudSyncState::Ready);
    assert!(login_status.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_some());
    assert!(state.vault_content.lock().expect("lock").is_some());

    // 2. Enable manual passphrase mode with a new recovery passphrase.
    let manual_status = core
        .cloud_sync_enable_manual_passphrase("orbit-recovery-pass-2026")
        .expect("enable manual passphrase");
    assert_eq!(
        manual_status.state,
        crate::cloud_sync::CloudSyncState::Ready
    );
    assert!(!manual_status.instant_unlock_enabled);
    assert!(
        state.key_content.lock().expect("lock").is_none(),
        "auto-key must be deleted after passphrase verification succeeds"
    );
    assert!(
        load_sync_config_from_store(&core.store).require_manual_passphrase,
        "persisted config must record require_manual_passphrase = true"
    );

    // 3. Sign out and wipe local hosts/projects, simulating fresh sign-in after logout.
    core.cloud_sync_logout(true).expect("logout");
    assert!(core.fleet_overview().hosts.is_empty());
    assert!(core.fleet_overview().projects.is_empty());

    // 4. Sign back in -> Locked, then unlock with the new passphrase and verify full recovery.
    let relogin = core
        .cloud_sync_login_with_token("gho_random_vault_tok")
        .expect("re-login");
    assert_eq!(relogin.state, crate::cloud_sync::CloudSyncState::Locked);
    assert!(relogin.remote_vault_exists);

    let unlocked = core
        .cloud_sync_unlock_with_passphrase("orbit-recovery-pass-2026")
        .expect("unlock with new passphrase");
    assert_eq!(unlocked.hosts_added, 1);
    assert_eq!(unlocked.projects_added, 1);

    let fleet = core.fleet_overview();
    assert_eq!(fleet.hosts.len(), 1);
    assert_eq!(fleet.hosts[0].host_id, host_id);
    assert_eq!(fleet.hosts[0].hostname, "precious-workstation");
    assert_eq!(fleet.projects.len(), 1);
    assert_eq!(fleet.projects[0].project_id, proj.project_id);
    assert_eq!(fleet.projects[0].name, "MissionCriticalRepo");
    assert_eq!(
        core.cloud_sync_get_preferences().get("theme"),
        Some(&serde_json::json!("dark"))
    );
    assert!(
        !core.cloud_sync_status().instant_unlock_enabled,
        "manual passphrase mode must stay enabled after re-login"
    );
    assert!(
        state.key_content.lock().expect("lock").is_none(),
        "auto-key must not be silently recreated after unlock"
    );
}

#[test]
fn cloud_sync_enable_manual_passphrase_path_a_keeps_salt_without_reencrypting() {
    use std::sync::atomic::AtomicU32;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockPathAServer {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
        patch_vault_calls: AtomicU32,
        delete_key_calls: AtomicU32,
    }

    let state = Arc::new(MockPathAServer::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_a",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_a",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_a",
                                            "html_url": "https://gist.github.com/octocat/gist_key_a",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_a") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "ETag: \"va1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_a",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_a",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_a") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_a",
                                                "html_url": "https://gist.github.com/octocat/gist_key_a",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_a") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_a",
                                                "html_url": "https://gist.github.com/octocat/gist_key_a"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"va1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_a",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_a"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("PATCH", "/gists/gist_vault_a") => {
                                    st.patch_vault_calls.fetch_add(1, Ordering::SeqCst);
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    let c = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                        .as_str()
                                        .unwrap_or("")
                                        .to_string();
                                    *st.vault_content.lock().expect("lock") = Some(c);
                                    (
                                        "200 OK",
                                        "ETag: \"va2\"\r\n",
                                        serde_json::json!({
                                            "id": "gist_vault_a",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_a"
                                        })
                                        .to_string(),
                                    )
                                }
                                ("DELETE", "/gists/gist_key_a") => {
                                    st.delete_key_calls.fetch_add(1, Ordering::SeqCst);
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    // Seed a passphrase-derived vault plus its companion auto-unlock key gist.
    let seed_key =
        orbit_crypto::derive_new_vault_key("existing-vault-pass").expect("derive seed key");
    let original_salt = seed_key.salt_b64.clone();
    let seed_payload = crate::cloud_sync::CloudVaultPayload {
        schema_version: crate::cloud_sync::CLOUD_VAULT_SCHEMA_VERSION,
        revision: 1,
        updated_at_ms: now_unix_ms(),
        ..Default::default()
    };
    let seed_client = GitHubCloudClient::with_bases(&base_url, &base_url);
    rt.block_on(async {
        crate::cloud_sync::push_vault_payload(
            &seed_client,
            "gho_path_a",
            None,
            &seed_key,
            &seed_payload,
        )
        .await
        .expect("seed vault");
        seed_client
            .save_auto_unlock_key_gist("gho_path_a", None, &seed_key)
            .await
            .expect("seed auto key");
    });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let st = core
        .cloud_sync_login_with_token("gho_path_a")
        .expect("login");
    assert_eq!(st.state, crate::cloud_sync::CloudSyncState::Ready);
    assert!(state.key_content.lock().expect("lock").is_some());

    let patches_before = state.patch_vault_calls.load(Ordering::SeqCst);
    let enabled = core
        .cloud_sync_enable_manual_passphrase("existing-vault-pass")
        .expect("path A enable manual");
    assert!(!enabled.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_none());
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        state.patch_vault_calls.load(Ordering::SeqCst),
        patches_before,
        "Path A must not re-encrypt or PATCH the vault"
    );

    let raw_env = state
        .vault_content
        .lock()
        .expect("lock")
        .clone()
        .expect("vault still present");
    let env: orbit_crypto::EncryptedVaultEnvelope =
        serde_json::from_str(&raw_env).expect("parse envelope");
    assert_eq!(
        env.salt_b64, original_salt,
        "Path A must preserve the existing remote envelope salt"
    );
}

#[test]
fn cloud_sync_enable_manual_passphrase_keeps_auto_key_when_verification_fails() {
    use std::sync::atomic::{AtomicBool, AtomicU32};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockVerifyFailServer {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
        return_stale_on_patch: AtomicBool,
        corrupt_after_patch: AtomicBool,
        corrupt_next_get: AtomicBool,
        delete_key_calls: AtomicU32,
    }

    let state = Arc::new(MockVerifyFailServer::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_vf",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_vf",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_vf",
                                            "html_url": "https://gist.github.com/octocat/gist_key_vf",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_vf") => {
                                    if let Some(mut c) =
                                        st.vault_content.lock().expect("lock").clone()
                                    {
                                        if st.corrupt_next_get.swap(false, Ordering::SeqCst)
                                            && let Ok(mut env) = serde_json::from_str::<
                                                orbit_crypto::EncryptedVaultEnvelope,
                                            >(&c)
                                        {
                                            env.ciphertext_b64 = "AAAA".into();
                                            c = serde_json::to_string(&env).unwrap_or(c);
                                        }
                                        (
                                            "200 OK",
                                            "ETag: \"vf1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_vf",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_vf",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_vf") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_vf",
                                                "html_url": "https://gist.github.com/octocat/gist_key_vf",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_vf") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_vf",
                                                "html_url": "https://gist.github.com/octocat/gist_key_vf"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"vf1\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_vf",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_vf"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("PATCH", "/gists/gist_vault_vf") => {
                                    if !st.return_stale_on_patch.load(Ordering::SeqCst) {
                                        let parsed: serde_json::Value =
                                            serde_json::from_str(body_str).unwrap_or_default();
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        if st.corrupt_after_patch.swap(false, Ordering::SeqCst) {
                                            st.corrupt_next_get.store(true, Ordering::SeqCst);
                                        }
                                    } else {
                                        // Simulate stale remote envelope: keep old content on server.
                                    }
                                    (
                                        "200 OK",
                                        "ETag: \"vf2\"\r\n",
                                        serde_json::json!({
                                            "id": "gist_vault_vf",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_vf"
                                        })
                                        .to_string(),
                                    )
                                }
                                ("DELETE", "/gists/gist_key_vf") => {
                                    st.delete_key_calls.fetch_add(1, Ordering::SeqCst);
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let host_id = kp.host_id().expect("host_id");
    let offer = PairingOffer {
        host_id: host_id.clone(),
        hostname: "survives-verify-fail".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: vec!["ws://192.168.1.99:6868/ws".into()],
        relay_url: None,
        pairing_secret: "sec_vf".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");
    core.cloud_sync_login_with_token("gho_verify_fail")
        .expect("login");
    assert!(state.key_content.lock().expect("lock").is_some());

    // Case 1: server returns stale (old) envelope on read-back after PATCH.
    state.return_stale_on_patch.store(true, Ordering::SeqCst);
    let err = core
        .cloud_sync_enable_manual_passphrase("new-pass-stale")
        .expect_err("stale readback must fail verification");
    assert!(
        err.to_string().contains("verification failed"),
        "unexpected error: {err}"
    );
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 0);
    assert!(state.key_content.lock().expect("lock").is_some());
    assert!(!load_sync_config_from_store(&core.store).require_manual_passphrase);
    assert!(core.cloud_sync_status().instant_unlock_enabled);

    // Vault must still auto-unlock on a fresh device because auto-key was preserved.
    let fresh = OrbitAppCore::open_in_memory_with_discovery(false).expect("fresh");
    fresh.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    let fresh_st = fresh
        .cloud_sync_login_with_token("gho_verify_fail")
        .expect("fresh auto-unlock");
    assert_eq!(fresh_st.state, crate::cloud_sync::CloudSyncState::Ready);
    assert_eq!(fresh.fleet_overview().hosts.len(), 1);
    assert_eq!(fresh.fleet_overview().hosts[0].host_id, host_id);

    // Case 2: server accepts PATCH, then returns corrupted ciphertext on read-back.
    state.return_stale_on_patch.store(false, Ordering::SeqCst);
    state.corrupt_after_patch.store(true, Ordering::SeqCst);
    let err2 = core
        .cloud_sync_enable_manual_passphrase("new-pass-corrupt")
        .expect_err("tampered readback must fail verification");
    assert!(
        err2.to_string().contains("verification failed"),
        "unexpected error: {err2}"
    );
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 0);
    assert!(state.key_content.lock().expect("lock").is_some());
    assert!(!load_sync_config_from_store(&core.store).require_manual_passphrase);
}

#[test]
fn cloud_sync_set_manual_passphrase_mode_true_is_rejected_and_false_still_works() {
    use std::sync::atomic::AtomicU32;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct MockRejectServer {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
        delete_key_calls: AtomicU32,
    }

    let state = Arc::new(MockRejectServer::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n",
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_rej",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_rej",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_rej",
                                            "html_url": "https://gist.github.com/octocat/gist_key_rej",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    ("200 OK", "", serde_json::Value::Array(items).to_string())
                                }
                                ("GET", "/gists/gist_vault_rej") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "ETag: \"rej2\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_rej",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_rej",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_rej") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_rej",
                                                "html_url": "https://gist.github.com/octocat/gist_key_rej",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", "", "{}".into())
                                    }
                                }
                                ("POST", "/gists")
                                | ("PATCH", "/gists/gist_key_rej")
                                | ("PATCH", "/gists/gist_vault_rej") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            "",
                                            serde_json::json!({
                                                "id": "gist_key_rej",
                                                "html_url": "https://gist.github.com/octocat/gist_key_rej"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        (
                                            "200 OK",
                                            "ETag: \"rej2\"\r\n",
                                            serde_json::json!({
                                                "id": "gist_vault_rej",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_rej"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("DELETE", "/gists/gist_key_rej") => {
                                    st.delete_key_calls.fetch_add(1, Ordering::SeqCst);
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", "", String::new())
                                }
                                _ => ("404 Not Found", "", "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    // Signed-out call to set_manual_passphrase_mode(true) is also rejected without mutating config.
    assert!(core.cloud_sync_set_manual_passphrase_mode(true).is_err());
    assert!(!load_sync_config_from_store(&core.store).require_manual_passphrase);

    // Signed-in zero-passphrase vault: legacy set_manual_passphrase_mode(true) must reject and keep auto-key.
    core.cloud_sync_login_with_token("gho_rej_tok")
        .expect("login");
    let key_before = state.key_content.lock().expect("lock").clone();
    assert!(key_before.is_some());
    let cfg_before = load_sync_config_from_store(&core.store);

    let err = core
        .cloud_sync_set_manual_passphrase_mode(true)
        .expect_err("legacy true entry must be rejected");
    assert!(
        err.to_string().contains("passphrase"),
        "unexpected error: {err}"
    );
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 0);
    assert_eq!(state.key_content.lock().expect("lock").clone(), key_before);
    let cfg_after = load_sync_config_from_store(&core.store);
    assert_eq!(
        cfg_after.require_manual_passphrase,
        cfg_before.require_manual_passphrase
    );
    assert_eq!(
        cfg_after.require_manual_passphrase_updated_at_ms,
        cfg_before.require_manual_passphrase_updated_at_ms
    );
    assert_eq!(cfg_after.key_gist_id, cfg_before.key_gist_id);

    // Turning manual mode ON via the verified API and then OFF via set_manual_passphrase_mode(false) still works.
    let manual = core
        .cloud_sync_enable_manual_passphrase("verified-pass-for-toggle")
        .expect("enable manual via verified api");
    assert!(!manual.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_none());

    let instant = core
        .cloud_sync_set_manual_passphrase_mode(false)
        .expect("disable manual mode republishes auto-key");
    assert!(instant.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_some());
}

#[test]
fn cloud_sync_disable_manual_passphrase_serializes_with_cloud_sync_mutex() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let published_key_content: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let published_key_content = Arc::clone(&published_key_content);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let published = Arc::clone(&published_key_content);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");
                            let parsed: serde_json::Value =
                                serde_json::from_str(body_str).unwrap_or_default();
                            if let Some(content) = parsed["files"]
                                [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                .as_str()
                            {
                                *published.lock().expect("lock") = Some(content.to_string());
                            }
                            let resp_body = serde_json::json!({
                                "id": "gist_key_serialized",
                                "html_url": "https://gist.github.com/octocat/gist_key_serialized"
                            })
                            .to_string();
                            let raw = format!(
                                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    // Seed signed-in manual-passphrase state with an initial key and auto-sync disabled so
    // no background auto-sync task interferes with assertions.
    let old_key = orbit_crypto::generate_random_vault_key();
    let mut initial_cfg = PersistedCloudSyncConfig {
        github_access_token: Some("gho_mutex_tok".into()),
        github_login: Some("octocat".into()),
        gist_id: Some("gist_vault_old".into()),
        require_manual_passphrase: true,
        require_manual_passphrase_updated_at_ms: 100,
        auto_sync_enabled: false,
        ..PersistedCloudSyncConfig::default()
    };
    initial_cfg.set_derived_key(&old_key);
    save_sync_config_to_store(&core.store, &initial_cfg).expect("save initial");

    // Hold `cloud_sync_mutex` to simulate an active sync / passphrase rotation in flight.
    let hold_guard = core
        .runtime
        .block_on(Arc::clone(&core.cloud_sync_mutex).lock_owned());

    let started = Arc::new(AtomicBool::new(false));
    let finished = Arc::new(AtomicBool::new(false));
    let worker = {
        let core = Arc::clone(&core);
        let started = Arc::clone(&started);
        let finished = Arc::clone(&finished);
        std::thread::spawn(move || {
            started.store(true, Ordering::SeqCst);
            let res = core.cloud_sync_set_manual_passphrase_mode(false);
            finished.store(true, Ordering::SeqCst);
            res
        })
    };

    while !started.load(Ordering::SeqCst) {
        std::thread::sleep(Duration::from_millis(2));
    }
    std::thread::sleep(Duration::from_millis(40));
    assert!(
        !finished.load(Ordering::SeqCst),
        "cloud_sync_set_manual_passphrase_mode(false) must wait for cloud_sync_mutex"
    );
    assert!(
        load_sync_config_from_store(&core.store).require_manual_passphrase,
        "config must not be mutated before acquiring cloud_sync_mutex"
    );

    // While still holding the lock, simulate the in-flight operation rotating the vault key
    // and updating `gist_id` + `last_etag`.
    let rotated_key = orbit_crypto::generate_random_vault_key();
    let mut rotated_cfg = load_sync_config_from_store(&core.store);
    rotated_cfg.gist_id = Some("gist_vault_rotated".into());
    rotated_cfg.last_etag = Some("\"rot_etag_2\"".into());
    rotated_cfg.set_derived_key(&rotated_key);
    save_sync_config_to_store(&core.store, &rotated_cfg).expect("save rotated");

    // Release the lock and let `cloud_sync_set_manual_passphrase_mode(false)` proceed.
    drop(hold_guard);

    let status = worker
        .join()
        .expect("worker thread join")
        .expect("disable manual passphrase should succeed");
    assert!(status.instant_unlock_enabled);
    assert_eq!(status.state, crate::cloud_sync::CloudSyncState::Ready);
    assert!(
        !core.cloud_sync_in_flight.load(Ordering::SeqCst),
        "cloud_sync_in_flight must be cleared after completion"
    );

    let persisted = load_sync_config_from_store(&core.store);
    assert!(!persisted.require_manual_passphrase);
    assert_eq!(persisted.gist_id.as_deref(), Some("gist_vault_rotated"));
    assert_eq!(persisted.last_etag.as_deref(), Some("\"rot_etag_2\""));
    assert_eq!(
        persisted.key_gist_id.as_deref(),
        Some("gist_key_serialized")
    );
    assert_eq!(
        persisted.derived_key().expect("key").key_b64(),
        rotated_key.key_b64(),
        "rotated key must not be clobbered by stale pre-lock config"
    );

    let uploaded = published_key_content
        .lock()
        .expect("lock")
        .clone()
        .expect("auto-unlock key gist must be published");
    assert!(
        uploaded.contains(rotated_key.key_b64().as_str()),
        "published auto-unlock key gist must contain the rotated key"
    );
}

#[test]
fn cloud_sync_enable_manual_passphrase_preconditions_leave_state_unchanged() {
    use std::sync::atomic::AtomicU32;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct CountingServer {
        requests: AtomicU32,
    }

    let state = Arc::new(CountingServer::default());
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 4096];
                            let _ = sock.read(&mut buf).await;
                            st.requests.fetch_add(1, Ordering::SeqCst);
                            let raw = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);

    // (a) Signed out -> error, config unchanged, 0 remote calls.
    let cfg_signed_out = load_sync_config_from_store(&core.store);
    assert!(
        core.cloud_sync_enable_manual_passphrase("some-pass")
            .is_err()
    );
    assert_eq!(state.requests.load(Ordering::SeqCst), 0);
    let after_signed_out = load_sync_config_from_store(&core.store);
    assert_eq!(
        after_signed_out.require_manual_passphrase,
        cfg_signed_out.require_manual_passphrase
    );
    assert_eq!(after_signed_out.last_error, cfg_signed_out.last_error);

    // (b) Signed in + unlocked, empty / whitespace passphrase -> error, config unchanged, 0 remote calls.
    {
        let mut cfg = load_sync_config_from_store(&core.store);
        cfg.github_access_token = Some("gho_precond_tok".into());
        cfg.github_login = Some("octocat".into());
        cfg.key_gist_id = Some("gist_key_pre".into());
        let key = orbit_crypto::generate_random_vault_key();
        cfg.set_derived_key(&key);
        save_sync_config_to_store(&core.store, &cfg).expect("seed unlocked cfg");
    }
    let cfg_unlocked = load_sync_config_from_store(&core.store);
    assert!(core.cloud_sync_enable_manual_passphrase("").is_err());
    assert!(
        core.cloud_sync_enable_manual_passphrase("   \t\n ")
            .is_err()
    );
    assert_eq!(state.requests.load(Ordering::SeqCst), 0);
    let after_empty = load_sync_config_from_store(&core.store);
    assert_eq!(after_empty.key_gist_id, cfg_unlocked.key_gist_id);
    assert_eq!(after_empty.cached_key_b64, cfg_unlocked.cached_key_b64);
    assert!(!after_empty.require_manual_passphrase);
    assert_eq!(after_empty.last_error, cfg_unlocked.last_error);

    // (c) Signed in + locked (no cached derived key) -> error, config unchanged, 0 remote calls.
    {
        let mut cfg = load_sync_config_from_store(&core.store);
        cfg.clear_derived_key();
        save_sync_config_to_store(&core.store, &cfg).expect("seed locked cfg");
    }
    let cfg_locked = load_sync_config_from_store(&core.store);
    assert!(
        core.cloud_sync_enable_manual_passphrase("valid-pass")
            .is_err()
    );
    assert_eq!(state.requests.load(Ordering::SeqCst), 0);
    let after_locked = load_sync_config_from_store(&core.store);
    assert_eq!(after_locked.key_gist_id, cfg_locked.key_gist_id);
    assert!(after_locked.cached_key_b64.is_none());
    assert!(!after_locked.require_manual_passphrase);
    assert_eq!(after_locked.last_error, cfg_locked.last_error);
}

#[test]
fn cloud_sync_enable_manual_passphrase_rejects_stale_etag_until_synced() {
    use std::sync::atomic::AtomicU32;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    struct MockEtagServer {
        vault_content: Mutex<Option<String>>,
        key_content: Mutex<Option<String>>,
        current_etag: Mutex<String>,
        patch_vault_calls: AtomicU32,
        delete_key_calls: AtomicU32,
    }

    let state = Arc::new(MockEtagServer {
        vault_content: Mutex::new(None),
        key_content: Mutex::new(None),
        current_etag: Mutex::new("\"etag-v1\"".to_string()),
        patch_vault_calls: AtomicU32::new(0),
        delete_key_calls: AtomicU32::new(0),
    });
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let base_url = rt.block_on({
            let state = Arc::clone(&state);
            async move {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                    .await
                    .expect("bind");
                let addr = listener.local_addr().expect("addr");
                tokio::spawn(async move {
                    loop {
                        let Ok((mut sock, _)) = listener.accept().await else {
                            break;
                        };
                        let st = Arc::clone(&state);
                        tokio::spawn(async move {
                            let mut buf = vec![0u8; 65_536];
                            let n = sock.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                return;
                            }
                            let req = String::from_utf8_lossy(&buf[..n]).to_string();
                            let first_line = req.lines().next().unwrap_or("");
                            let parts: Vec<&str> = first_line.split_whitespace().collect();
                            let method = parts.first().copied().unwrap_or("");
                            let path = parts.get(1).copied().unwrap_or("");
                            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("");

                            let (status, headers, resp_body) = match (method, path) {
                                ("GET", "/user") => (
                                    "200 OK",
                                    "X-OAuth-Scopes: gist\r\n".to_string(),
                                    serde_json::json!({
                                        "login": "octocat",
                                        "name": "The Octocat",
                                        "avatar_url": null
                                    })
                                    .to_string(),
                                ),
                                ("GET", p) if p.starts_with("/gists?") => {
                                    let mut items = Vec::new();
                                    if st.vault_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_vault_etag",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_etag",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {} }
                                        }));
                                    }
                                    if st.key_content.lock().expect("lock").is_some() {
                                        items.push(serde_json::json!({
                                            "id": "gist_key_etag",
                                            "html_url": "https://gist.github.com/octocat/gist_key_etag",
                                            "files": { crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {} }
                                        }));
                                    }
                                    (
                                        "200 OK",
                                        String::new(),
                                        serde_json::Value::Array(items).to_string(),
                                    )
                                }
                                ("GET", "/gists/gist_vault_etag") => {
                                    if let Some(c) = st.vault_content.lock().expect("lock").clone() {
                                        let etag = st.current_etag.lock().expect("lock").clone();
                                        (
                                            "200 OK",
                                            format!("ETag: {etag}\r\n"),
                                            serde_json::json!({
                                                "id": "gist_vault_etag",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_etag",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", String::new(), "{}".into())
                                    }
                                }
                                ("GET", "/gists/gist_key_etag") => {
                                    if let Some(c) = st.key_content.lock().expect("lock").clone() {
                                        (
                                            "200 OK",
                                            String::new(),
                                            serde_json::json!({
                                                "id": "gist_key_etag",
                                                "html_url": "https://gist.github.com/octocat/gist_key_etag",
                                                "files": {
                                                    crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME: {
                                                        "content": c,
                                                        "truncated": false
                                                    }
                                                }
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        ("404 Not Found", String::new(), "{}".into())
                                    }
                                }
                                ("POST", "/gists") | ("PATCH", "/gists/gist_key_etag") => {
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    if let Some(c) = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_KEY_GIST_FILENAME]["content"]
                                        .as_str()
                                    {
                                        *st.key_content.lock().expect("lock") = Some(c.to_string());
                                        (
                                            "200 OK",
                                            String::new(),
                                            serde_json::json!({
                                                "id": "gist_key_etag",
                                                "html_url": "https://gist.github.com/octocat/gist_key_etag"
                                            })
                                            .to_string(),
                                        )
                                    } else {
                                        let c = parsed["files"]
                                            [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                            .as_str()
                                            .unwrap_or("")
                                            .to_string();
                                        *st.vault_content.lock().expect("lock") = Some(c);
                                        let etag = st.current_etag.lock().expect("lock").clone();
                                        (
                                            "200 OK",
                                            format!("ETag: {etag}\r\n"),
                                            serde_json::json!({
                                                "id": "gist_vault_etag",
                                                "html_url": "https://gist.github.com/octocat/gist_vault_etag"
                                            })
                                            .to_string(),
                                        )
                                    }
                                }
                                ("PATCH", "/gists/gist_vault_etag") => {
                                    st.patch_vault_calls.fetch_add(1, Ordering::SeqCst);
                                    let parsed: serde_json::Value =
                                        serde_json::from_str(body_str).unwrap_or_default();
                                    let c = parsed["files"]
                                        [crate::cloud_sync::CLOUD_VAULT_GIST_FILENAME]["content"]
                                        .as_str()
                                        .unwrap_or("")
                                        .to_string();
                                    *st.vault_content.lock().expect("lock") = Some(c);
                                    *st.current_etag.lock().expect("lock") =
                                        "\"etag-v3\"".to_string();
                                    (
                                        "200 OK",
                                        "ETag: \"etag-v3\"\r\n".to_string(),
                                        serde_json::json!({
                                            "id": "gist_vault_etag",
                                            "html_url": "https://gist.github.com/octocat/gist_vault_etag"
                                        })
                                        .to_string(),
                                    )
                                }
                                ("DELETE", "/gists/gist_key_etag") => {
                                    st.delete_key_calls.fetch_add(1, Ordering::SeqCst);
                                    *st.key_content.lock().expect("lock") = None;
                                    ("204 No Content", String::new(), String::new())
                                }
                                _ => ("404 Not Found", String::new(), "{}".into()),
                            };
                            let raw = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                                resp_body.len()
                            );
                            let _ = sock.write_all(raw.as_bytes()).await;
                        });
                    }
                });
                format!("http://{addr}")
            }
        });

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.set_cloud_sync_github_bases_for_test(&base_url, &base_url);
    core.cloud_sync_login_with_token("gho_etag_tok")
        .expect("login");
    assert_eq!(
        load_sync_config_from_store(&core.store)
            .last_etag
            .as_deref(),
        Some("\"etag-v1\"")
    );

    // Simulate another device advancing the remote vault's ETag without this device syncing yet.
    *state.current_etag.lock().expect("lock") = "\"etag-v2-peer\"".to_string();

    let err = core
        .cloud_sync_enable_manual_passphrase("fresh-pass-after-sync")
        .expect_err("stale local ETag must abort Path B before pushing");
    assert!(
        err.to_string().contains("Sync Now"),
        "unexpected error: {err}"
    );
    assert_eq!(state.patch_vault_calls.load(Ordering::SeqCst), 0);
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 0);
    assert!(state.key_content.lock().expect("lock").is_some());
    assert!(!load_sync_config_from_store(&core.store).require_manual_passphrase);

    // Running Sync Now refreshes local ETag to match remote, then enabling manual mode succeeds.
    core.cloud_sync_now().expect("sync now refreshes etag");
    assert_eq!(
        load_sync_config_from_store(&core.store)
            .last_etag
            .as_deref(),
        Some("\"etag-v2-peer\"")
    );
    let enabled = core
        .cloud_sync_enable_manual_passphrase("fresh-pass-after-sync")
        .expect("enable succeeds after sync");
    assert!(!enabled.instant_unlock_enabled);
    assert!(state.key_content.lock().expect("lock").is_none());
    assert_eq!(state.delete_key_calls.load(Ordering::SeqCst), 1);
}

#[test]
fn tun_benchmark_endpoint_and_direct_only_fleet_relay_rules() {
    assert!(crate::cloud_sync::is_tun_benchmark_endpoint(
        "http://198.18.0.1:6868"
    ));
    assert!(crate::cloud_sync::is_tun_benchmark_endpoint(
        "198.19.12.4:6868"
    ));
    assert!(!crate::cloud_sync::is_tun_benchmark_endpoint(
        "http://192.168.1.20:6868"
    ));

    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h1 = kp1.host_id().expect("h1");
    let h2 = kp2.host_id().expect("h2");

    let offer1 = PairingOffer {
        host_id: h1.clone(),
        hostname: "direct-only-host".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64,
        direct_endpoints: vec!["http://127.0.0.1:18868".into()],
        relay_url: None,
        pairing_secret: "s1".into(),
    };
    let offer2 = PairingOffer {
        host_id: h2.clone(),
        hostname: "auto-host".into(),
        label: None,
        daemon_pubkey_b64: kp2.public_key_b64,
        direct_endpoints: vec!["http://127.0.0.1:18869".into()],
        relay_url: None,
        pairing_secret: "s2".into(),
    };
    core.pair_host(&offer1.to_qr_uri().expect("u1"))
        .expect("p1");
    core.pair_host(&offer2.to_qr_uri().expect("u2"))
        .expect("p2");

    {
        let mut hosts = core.hosts.write().expect("write");
        hosts.get_mut(&h1).expect("h1").profile.route_mode = HostRouteMode::DirectOnly;
        hosts.get_mut(&h2).expect("h2").profile.route_mode = HostRouteMode::Auto;
    }

    let relay_url = "wss://relay.example.com?ft=fleet_secret_1";
    core.propagate_fleet_relay_to_online_hosts(relay_url);

    let hosts = core.hosts.read().expect("read");
    assert_eq!(
        hosts.get(&h1).expect("h1").profile.relay_url,
        None,
        "DirectOnly host must never auto-inherit fleet relay"
    );
    assert_eq!(
        hosts.get(&h2).expect("h2").profile.relay_url.as_deref(),
        Some(relay_url),
        "Auto host must receive authenticated fleet relay"
    );
}

#[test]
fn safe_queue_flush_capability_negotiation_and_reorder_rollback() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "legacy-v4".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16868/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");
    // Pin host to deterministic in-memory test transport (prevent background dial race).
    {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
    }

    // 1. Old v4 daemon Welcome payload omits `supports_safe_queue_flush`.
    let legacy_host_json = serde_json::json!({
        "host_id": hid,
        "hostname": "legacy-v4",
        "os": "linux",
        "arch": "aarch64",
        "public_key_b64": kp.public_key_b64,
        "protocol_version": 4,
        "daemon_version": "0.11.6",
        "available_providers": []
    });
    let legacy_host: orbit_protocol::HostInfo =
        serde_json::from_value(legacy_host_json).expect("decode legacy v4 HostInfo");
    assert!(
        !legacy_host.supports_safe_queue_flush,
        "old v4 HostInfo must decode supports_safe_queue_flush as false"
    );
    core.handle_inbound_wire(
        &hid,
        WireMessage::Welcome {
            host: Box::new(legacy_host),
        },
    );
    let detail_old = core.host_detail(&hid).expect("detail");
    assert!(detail_old.host.supports_server_queue);
    assert!(!detail_old.host.supports_safe_queue_flush);

    let err_old = core
        .flush_queued_prompt_now_preserving_gates(&hid, "ag_1", "q_1")
        .expect_err("must reject protective flush on legacy v4 daemon");
    assert!(
        err_old.contains("does not support gate-preserving queue flush"),
        "unexpected error: {err_old}"
    );

    // 2. New daemon Welcome payload advertises `supports_safe_queue_flush: true`.
    core.handle_inbound_wire(
        &hid,
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: hid.clone(),
                hostname: "modern-v4".into(),
                os: "linux".into(),
                arch: "aarch64".into(),
                public_key_b64: kp.public_key_b64,
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.11.7".into(),
                available_providers: vec![],
                relay_url: None,
                direct_endpoints: vec![],
                supports_safe_queue_flush: true,
                board_cas_supported: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    let detail_new = core.host_detail(&hid).expect("detail");
    assert!(detail_new.host.supports_safe_queue_flush);

    // 3. Pending unresolved QuestionRequest on target agent also blocks protective flush.
    let now = Utc::now();
    core.handle_inbound_wire(
        &hid,
        WireMessage::AgentsSnapshot {
            request_id: Uuid::nil(),
            agents: vec![AgentSummary {
                agent_id: "ag_1".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/ws".into(),
                title: "Worker".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: vec![
                    QueuedPromptView {
                        queue_id: "q_a".into(),
                        display_text: "A".into(),
                        badges: vec![],
                        created_at: now,
                    },
                    QueuedPromptView {
                        queue_id: "q_b".into(),
                        display_text: "B".into(),
                        badges: vec![],
                        created_at: now,
                    },
                ],
                latest_seq: 1,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            }],
        },
    );
    core.handle_inbound_wire(
        &hid,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                agent_id: "ag_1".into(),
                seq: 1,
                epoch: 1,
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::QuestionRequest {
                    request_id: "qreq_1".into(),
                    questions: vec![orbit_protocol::QuestionItem {
                        id: "q1".into(),
                        header: None,
                        question: "Proceed?".into(),
                        options: vec!["Yes".into()],
                        is_multi_select: false,
                    }],
                },
            }),
        },
    );
    let err_q = core
        .flush_queued_prompt_now_preserving_gates(&hid, "ag_1", "q_a")
        .expect_err("unresolved question must block protective flush");
    assert!(err_q.contains("Resolve pending approval"));

    // 4. Optimistic queue reorder rolls back to exact previous order on RpcError.
    core.reorder_queued_prompts(&hid, "ag_1", vec!["q_b".into(), "q_a".into()]);
    let req_id = {
        let guard = core.hosts.read().expect("read");
        let h = guard.get(&hid).expect("host");
        let ids: Vec<&str> = h
            .agents
            .get("ag_1")
            .expect("ag")
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.as_str())
            .collect();
        assert_eq!(ids, vec!["q_b", "q_a"]);
        h.pending_queue_reorders.get("ag_1").expect("pending").0
    };
    core.handle_inbound_wire(
        &hid,
        WireMessage::RpcError {
            request_id: Some(req_id),
            code: "reorder_queued_prompts_failed".into(),
            message: "simulated rejection".into(),
        },
    );
    let rolled_back_ids: Vec<String> = core
        .hosts
        .read()
        .expect("read")
        .get(&hid)
        .expect("host")
        .agents
        .get("ag_1")
        .expect("ag")
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.clone())
        .collect();
    assert_eq!(rolled_back_ids, vec!["q_a", "q_b"]);
}

#[test]
fn r3_01_safe_queue_flush_bound_to_session_gen_and_pre_welcome_window_sends_zero() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "reconn-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16868/ws".into()],
        relay_url: Some("wss://relay.example.invalid".into()),
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    // 1. Generation 1 connects to a modern daemon advertising `supports_safe_queue_flush = true`.
    let (handle1, _rx1) = crate::HostSessionHandle::new_test_channel();
    let gen1 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.session = Some(handle1);
        h.session_gen
    };
    let modern_welcome = orbit_protocol::HostInfo {
        host_id: hid.clone(),
        hostname: "reconn-host".into(),
        os: "linux".into(),
        arch: "aarch64".into(),
        public_key_b64: kp.public_key_b64.clone(),
        protocol_version: orbit_protocol::PROTOCOL_VERSION,
        daemon_version: "0.11.7".into(),
        available_providers: vec![],
        relay_url: None,
        direct_endpoints: vec![],
        supports_safe_queue_flush: true,
        board_cas_supported: false,
        composer_draft_sync_supported: false,
        supports_rich_side_sessions: false,
        supports_exact_create_mode: false,
        supports_media_preview: false,
    };
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen1),
        WireMessage::Welcome {
            host: Box::new(modern_welcome.clone()),
        },
    );
    assert!(
        core.host_detail(&hid)
            .expect("detail")
            .host
            .supports_safe_queue_flush
    );

    // 2. Reconfigure route with `reconnect = true` -> capability MUST clear immediately & gen bumps.
    let card_after_reconf = core
        .update_host_config(
            &hid,
            None,
            Some(HostRouteMode::RelayOnly),
            None,
            None,
            None,
            None,
            true,
        )
        .expect("reconfigure");
    assert!(
        !card_after_reconf.supports_safe_queue_flush,
        "reconfiguring route must clear supports_safe_queue_flush immediately"
    );

    // 3. Publish a brand-new Relay handle (`welcome_host: None`) BEFORE Welcome arrives!
    let (handle2, mut rx2) = crate::HostSessionHandle::new_test_channel();
    let gen2 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.supports_safe_queue_flush = false;
        h.session = Some(handle2);
        h.session_gen
    };
    assert_ne!(gen1, gen2);

    // A stale gen1 Welcome arriving late must NOT flip capability on gen2!
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen1),
        WireMessage::Welcome {
            host: Box::new(modern_welcome.clone()),
        },
    );
    assert!(
        !core
            .host_detail(&hid)
            .expect("detail")
            .host
            .supports_safe_queue_flush
    );

    // Both async and sync protective flush during the pre-Welcome window MUST fail and send 0 frames!
    let err_async = core
        .runtime
        .block_on(core.flush_queued_prompt_now_preserving_gates_async(&hid, "ag_1", "q_1"))
        .expect_err("pre-Welcome protective flush must be rejected");
    assert!(err_async.contains("does not support gate-preserving queue flush"));
    let err_sync = core
        .flush_queued_prompt_now_preserving_gates(&hid, "ag_1", "q_1")
        .expect_err("pre-Welcome sync protective flush must be rejected");
    assert!(err_sync.contains("does not support gate-preserving queue flush"));
    assert!(
        rx2.try_recv().is_err(),
        "zero protective flush frames may be transmitted before current-gen Welcome arrives"
    );

    // 4. Once current-gen Welcome advertises true, async flush transmits on rx2 and awaits Ack.
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen2),
        WireMessage::Welcome {
            host: Box::new(modern_welcome),
        },
    );
    let core_ack = Arc::clone(&core);
    let hid_ack = hid.clone();
    let res = core.runtime.block_on(async move {
        let flush_fut =
            core_ack.flush_queued_prompt_now_preserving_gates_async(&hid_ack, "ag_1", "q_1");
        let responder = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx2.recv())
                .await
                .expect("recv timeout")
                .expect("wire msg");
            match wire {
                crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow {
                    request_id,
                    steer_only_if_no_pending_gates,
                    ..
                }) => {
                    assert!(steer_only_if_no_pending_gates);
                    core_ack.handle_inbound_wire_for_gen(
                        &hid_ack,
                        Some(gen2),
                        WireMessage::Ack { request_id },
                    );
                }
                other => panic!("expected FlushQueuedPromptNow, got {other:?}"),
            }
        };
        let (flush_res, ()) = tokio::join!(flush_fut, responder);
        flush_res
    });
    assert!(res.is_ok(), "confirmed safe flush must succeed: {res:?}");
}

#[test]
fn r3_06_r3_07_r3_10_async_queue_reorder_preserves_c_remove_rollback_and_answer_ack() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "async-rpc-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16868/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.session = Some(handle);
        h.agents.insert(
            "ag_1".into(),
            AgentSummary {
                agent_id: "ag_1".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/ws".into(),
                title: "Worker".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: vec![
                    QueuedPromptView {
                        queue_id: "q_a".into(),
                        display_text: "A".into(),
                        badges: vec![],
                        created_at: now,
                    },
                    QueuedPromptView {
                        queue_id: "q_b".into(),
                        display_text: "B".into(),
                        badges: vec![],
                        created_at: now,
                    },
                ],
                latest_seq: 1,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            },
        );
    }

    // 1. Reorder [q_b, q_a], concurrently enqueue q_c while in-flight, then reject reorder -> [q_a, q_b, q_c]!
    let core_r = Arc::clone(&core);
    let hid_r = hid.clone();
    core.runtime.block_on(async move {
        let reorder_fut =
            core_r.reorder_queued_prompts_async(&hid_r, "ag_1", vec!["q_b".into(), "q_a".into()]);
        let responder = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("msg");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::ReorderQueuedPrompts {
                    request_id,
                    ..
                }) => request_id,
                other => panic!("expected ReorderQueuedPrompts, got {other:?}"),
            };
            // Concurrently enqueue q_c BEFORE reorder rejection arrives!
            let _ = core_r.enqueue_prompt(
                &hid_r,
                "ag_1",
                "C",
                Some("C".into()),
                vec![],
                Some("q_c".into()),
            );
            // Drain the EnqueuePrompt wire message
            let _ = tokio::time::timeout(Duration::from_secs(1), rx.recv()).await;
            core_r.handle_inbound_wire(
                &hid_r,
                WireMessage::RpcError {
                    request_id: Some(req_id),
                    code: "reorder_failed".into(),
                    message: "rejected".into(),
                },
            );
        };
        let (res, ()) = tokio::join!(reorder_fut, responder);
        assert!(res.is_err());

        let ids_after: Vec<String> = core_r
            .hosts
            .read()
            .expect("read")
            .get(&hid_r)
            .expect("host")
            .agents
            .get("ag_1")
            .expect("ag")
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.clone())
            .collect();
        assert_eq!(
            ids_after,
            vec!["q_a", "q_b", "q_c"],
            "failed reorder rollback must preserve concurrently added item q_c"
        );

        // 2. remove_queued_prompt_async restores item at original slot on RpcError.
        let rem_fut = core_r.remove_queued_prompt_async(&hid_r, "ag_1", "q_b");
        let rem_resp = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("msg");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::RemoveQueuedPrompt {
                    request_id,
                    ..
                }) => request_id,
                other => panic!("expected RemoveQueuedPrompt, got {other:?}"),
            };
            core_r.handle_inbound_wire(
                &hid_r,
                WireMessage::RpcError {
                    request_id: Some(req_id),
                    code: "remove_failed".into(),
                    message: "denied".into(),
                },
            );
        };
        let (rem_res, ()) = tokio::join!(rem_fut, rem_resp);
        assert!(rem_res.is_err());
        let ids_after_rem: Vec<String> = core_r
            .hosts
            .read()
            .expect("read")
            .get(&hid_r)
            .expect("host")
            .agents
            .get("ag_1")
            .expect("ag")
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.clone())
            .collect();
        assert_eq!(ids_after_rem, vec!["q_a", "q_b", "q_c"]);

        // 3. send_prompt_with_meta_async rolls back optimistic UserPrompt on RpcError.
        let send_fut = core_r.send_prompt_with_meta_async(
            &hid_r,
            "ag_1",
            "hello",
            Some("hello".into()),
            vec![],
        );
        let send_resp = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("msg");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::SendPrompt(req)) => req.request_id,
                other => panic!("expected SendPrompt, got {other:?}"),
            };
            core_r.handle_inbound_wire(
                &hid_r,
                WireMessage::RpcError {
                    request_id: Some(req_id),
                    code: "send_prompt_failed".into(),
                    message: "busy".into(),
                },
            );
        };
        let (send_res, ()) = tokio::join!(send_fut, send_resp);
        assert!(send_res.is_err());
        let timeline_len = core_r
            .hosts
            .read()
            .expect("read")
            .get(&hid_r)
            .expect("host")
            .timelines
            .get("ag_1")
            .map_or(0, |list| list.len());
        assert_eq!(
            timeline_len, 0,
            "rejected async SendPrompt must roll back its optimistic seq=0 UserPrompt"
        );

        // 4. answer_question_async propagates daemon RpcError and resolves Ok on Ack.
        let ans_err_fut =
            core_r.answer_question_async(&hid_r, "ag_1", "qreq_1", vec![vec!["Yes".into()]]);
        let ans_err_resp = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("msg");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::AnswerQuestion {
                    request_id, ..
                }) => request_id,
                other => panic!("expected AnswerQuestion, got {other:?}"),
            };
            core_r.handle_inbound_wire(
                &hid_r,
                WireMessage::RpcError {
                    request_id: Some(req_id),
                    code: "answer_question_failed".into(),
                    message: "expired".into(),
                },
            );
        };
        let (ans_err, ()) = tokio::join!(ans_err_fut, ans_err_resp);
        assert!(ans_err.is_err());

        let ans_ok_fut =
            core_r.answer_question_async(&hid_r, "ag_1", "qreq_1", vec![vec!["Yes".into()]]);
        let ans_ok_resp = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("msg");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::AnswerQuestion {
                    request_id, ..
                }) => request_id,
                other => panic!("expected AnswerQuestion, got {other:?}"),
            };
            core_r.handle_inbound_wire(&hid_r, WireMessage::Ack { request_id: req_id });
        };
        let (ans_ok, ()) = tokio::join!(ans_ok_fut, ans_ok_resp);
        assert!(ans_ok.is_ok());
    });
}

#[test]
fn project_timeline_preserves_legacy_agent_message_fields_and_dedups_user_prompt_slash() {
    let now = Utc::now();
    let events = vec![
            TimelineEvent {
                agent_id: "ag_compat".into(),
                seq: 1,
                epoch: 1,
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "/plan Show the result.".into(),
                    badges: vec![orbit_protocol::PromptBadge {
                        kind: "slash".into(),
                        label: "/plan".into(),
                        path: None,
                    }],
                },
            },
            TimelineEvent {
                agent_id: "ag_compat".into(),
                seq: 2,
                epoch: 1,
                turn_id: Some("t2".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u2".into(),
                    text: "Attached file: `src/parser.rs` explains how the parser works.".into(),
                    badges: vec![],
                },
            },
            TimelineEvent {
                agent_id: "ag_compat".into(),
                seq: 3,
                epoch: 1,
                turn_id: Some("t3".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u3".into(),
                    text: "Attached image file: `/tmp/shot.png`\nCheck this layout".into(),
                    badges: vec![],
                },
            },
            TimelineEvent {
                agent_id: "ag_compat".into(),
                seq: 4,
                epoch: 1,
                turn_id: Some("t4".into()),
                timestamp: now,
                payload: TimelinePayload::AgentMessage {
                    message_id: "am_env".into(),
                    kind: orbit_protocol::AgentMessageKind::DirectMessage,
                    source_agent_id: None,
                    source_host_id: None,
                    source_title: None,
                    event: None,
                    text: "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"child\" source-host-id=\"A\" source-agent-title=\"Worker\" event=\"sent\">\nPlease review\n</orbit-system>".into(),
                    permission_context: None,
                    delivery_status: None,
                    delivery_turn_id: None,
                    blocking_turn_id: None,
                    queued_at_ms: None,
                    dispatched_at_ms: None,
                    settled_at_ms: None,
                },
            },
        ];
    let items = crate::viewmodel::project_timeline_items(&events, None);
    assert_eq!(items.len(), 4);
    match &items[0] {
        TimelineItemView::UserPrompt {
            display_text,
            slash_directive,
            ..
        } => {
            assert_eq!(display_text, "Show the result.");
            assert_eq!(slash_directive.as_deref(), Some("/plan"));
        }
        other => panic!("expected UserPrompt, got {other:?}"),
    }
    match &items[1] {
        TimelineItemView::UserPrompt {
            display_text,
            inferred_badges,
            ..
        } => {
            assert_eq!(
                display_text,
                "Attached file: `src/parser.rs` explains how the parser works."
            );
            assert!(inferred_badges.is_empty());
        }
        other => panic!("expected UserPrompt, got {other:?}"),
    }
    match &items[2] {
        TimelineItemView::UserPrompt {
            display_text,
            badges,
            inferred_badges,
            ..
        } => {
            assert_eq!(display_text, "Check this layout");
            assert!(
                badges.is_empty(),
                "existing badges field must stay untouched"
            );
            assert_eq!(inferred_badges.len(), 1);
            assert_eq!(inferred_badges[0].kind, "image");
            assert_eq!(inferred_badges[0].label, "shot.png");
            assert_eq!(inferred_badges[0].path.as_deref(), Some("/tmp/shot.png"));
        }
        other => panic!("expected UserPrompt, got {other:?}"),
    }
    match &items[3] {
        TimelineItemView::AgentMessage {
            source_agent_id,
            source_host_id,
            source_title,
            event,
            display_source_agent_id,
            display_source_host_id,
            display_source_title,
            display_event,
            clean_text,
            ..
        } => {
            assert_eq!(
                *source_agent_id, None,
                "legacy source_agent_id must stay None"
            );
            assert_eq!(
                *source_host_id, None,
                "legacy source_host_id must stay None"
            );
            assert_eq!(*source_title, None, "legacy source_title must stay None");
            assert_eq!(*event, None, "legacy event must stay None");
            assert_eq!(display_source_agent_id.as_deref(), Some("child"));
            assert_eq!(display_source_host_id.as_deref(), Some("A"));
            assert_eq!(display_source_title.as_deref(), Some("Worker"));
            assert_eq!(display_event.as_deref(), Some("sent"));
            assert_eq!(clean_text.as_deref(), Some("Please review"));
        }
        other => panic!("expected AgentMessage, got {other:?}"),
    }
}

#[test]
fn r4_01_stale_dial_identity_mismatch_preserves_new_generation_sqlite_replica() {
    let dir = std::env::temp_dir().join(format!("orbit_r4_01_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let db_path = dir.join("client.db");
    let core = OrbitAppCore::open(&db_path, false).expect("open sqlite core");

    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "r4-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16869/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    // Record an older dial generation, then advance to a newer active generation with real
    // persisted SQLite workspace, agent, and timeline data.
    let (handle_new, _rx_new) = crate::HostSessionHandle::new_test_channel();
    let (stale_dial_gen, new_gen) = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        let old_gen = h.session_gen.wrapping_add(10);
        let live_gen = old_gen.wrapping_add(1);
        h.session_gen = live_gen;
        h.session = Some(handle_new);
        (old_gen, live_gen)
    };
    let now = Utc::now();
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(new_gen),
        WireMessage::WorkspaceUpdated {
            workspace: Box::new(orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_live".into(),
                title: "Live WS".into(),
                cwd: "/tmp/ws_live".into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            }),
        },
    );
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(new_gen),
        WireMessage::AgentUpdated {
            agent: Box::new(orbit_protocol::AgentSummary {
                agent_id: "ag_live".into(),
                workspace_id: "ws_live".into(),
                cwd: "/tmp/ws_live".into(),
                title: "Live Agent".into(),
                provider: orbit_protocol::ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 1,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: std::collections::HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 1,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            }),
        },
    );
    let live_ev = TimelineEvent {
        seq: 1,
        epoch: 1,
        agent_id: "ag_live".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "u_live_1".into(),
            text: "preserved across stale dial mismatch".into(),
            badges: vec![],
        },
    };
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(new_gen),
        WireMessage::TimelineLive {
            event: Box::new(live_ev.clone()),
        },
    );
    core.store
        .upsert_replica_timeline_event_for_host(&hid, &live_ev)
        .expect("seed host-attributed sqlite replica event");
    let pre_events = core
        .store
        .fetch_replica_timeline("ag_live", 50)
        .expect("load pre");
    assert_eq!(pre_events.len(), 1);

    // Deliver the stale dial's `HostIdentityMismatch` error -> MUST be a complete no-op!
    core.handle_connect_host_error(
        &hid,
        stale_dial_gen,
        ClientCoreError::HostIdentityMismatch {
            expected: hid.clone(),
            actual: "wrong_host_id".into(),
        },
    );

    let post_events = core
        .store
        .fetch_replica_timeline("ag_live", 50)
        .expect("load post");
    assert_eq!(
        post_events.len(),
        1,
        "stale dial HostIdentityMismatch MUST NOT wipe newer generation SQLite timeline replica"
    );
    let detail = core.host_detail(&hid).expect("detail");
    assert_eq!(detail.agents.len(), 1);
    assert_eq!(detail.workspaces.len(), 1);
    assert!(
        core.hosts
            .read()
            .expect("read")
            .get(&hid)
            .expect("host")
            .session
            .is_some(),
        "active generation handle must remain intact"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r4_02_full_channel_flush_aborts_on_generation_swap_with_zero_old_channel_frames() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "full-chan-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16870/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    // Fill all 32 slots of the test channel so `reserve_wire_permit().await` blocks outside lock.
    core.runtime.block_on(async {
        for _ in 0..32 {
            handle1
                .send_wire(WireMessage::Ping { ts_ms: 1 })
                .await
                .expect("fill slot");
        }
    });
    let gen1 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.supports_safe_queue_flush = true;
        h.session = Some(handle1);
        h.session_gen
    };

    let core_bg = Arc::clone(&core);
    let core_swap = Arc::clone(&core);
    let hid_bg = hid.clone();
    let flush_res = core.runtime.block_on(async move {
        let flush_task = tokio::spawn(async move {
            core_bg
                .flush_queued_prompt_now_preserving_gates_async(&hid_bg, "ag_1", "q_full")
                .await
        });
        tokio::time::sleep(Duration::from_millis(30)).await;

        // Swap to next generation with a fresh channel while flush is awaiting old capacity.
        let (handle2, mut rx2) = crate::HostSessionHandle::new_test_channel();
        {
            let mut guard = core_swap.hosts.write().expect("write");
            let h = guard.get_mut(&hid).expect("host");
            h.session_gen = gen1.wrapping_add(1);
            h.supports_safe_queue_flush = true;
            h.session = Some(handle2);
        }

        // Drain all 32 filler frames from old channel so old permit resolves.
        let mut old_flush_count = 0usize;
        for _ in 0..32 {
            if let Some(crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow {
                ..
            })) = rx1.recv().await
            {
                old_flush_count += 1;
            }
        }

        let res = flush_task.await.expect("join flush");
        while let Ok(payload) = rx1.try_recv() {
            if matches!(
                payload,
                crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow { .. })
            ) {
                old_flush_count += 1;
            }
        }
        let mut new_flush_count = 0usize;
        while let Ok(payload) = rx2.try_recv() {
            if matches!(
                payload,
                crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow { .. })
            ) {
                new_flush_count += 1;
            }
        }
        (res, old_flush_count, new_flush_count)
    });

    assert!(
        flush_res.0.is_err(),
        "superseded flush must fail with Err after generation swap"
    );
    assert_eq!(
        flush_res.1, 0,
        "old superseded channel MUST receive 0 FlushQueuedPromptNow frames"
    );
    assert_eq!(
        flush_res.2, 0,
        "new channel MUST receive 0 stale FlushQueuedPromptNow frames"
    );
}

#[test]
fn r4_08_send_prompt_with_meta_reuses_stable_message_id_and_skips_confirmed_timeline() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "dedup-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16871/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    // Attempt 1: send with stable `u_q_item1`, then simulate disconnect before Ack!
    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    let gen1 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.session = Some(handle1);
        h.session_gen
    };
    let first_msg_id = core.runtime.block_on(async {
        let send_fut = core.send_prompt_with_meta_and_id_async(
            &hid,
            "ag_1",
            "retry prompt",
            Some("retry prompt".into()),
            vec![],
            Some("u_q_item1".into()),
        );
        let drop_fut = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx1.recv())
                .await
                .expect("recv1 timeout")
                .expect("wire1");
            let msg_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::SendPrompt(req)) => req.message_id,
                other => panic!("expected SendPrompt, got {other:?}"),
            };
            // Drop all pending acks (simulating disconnect before Ack arrives).
            if let Ok(mut guard) = core.hosts.write()
                && let Some(h) = guard.get_mut(&hid)
            {
                h.pending_rpcs.clear();
                h.session = None;
            }
            msg_id
        };
        let (res1, msg_id1) = tokio::join!(send_fut, drop_fut);
        assert!(res1.is_err(), "disconnect before Ack must return Err");
        msg_id1
    });
    assert_eq!(first_msg_id.as_deref(), Some("u_q_item1"));

    // Attempt 2 (reconnect, timeline does NOT yet have u_q_item1): MUST reuse identical message_id!
    let (handle2, mut rx2) = crate::HostSessionHandle::new_test_channel();
    let gen2 = gen1.wrapping_add(1);
    {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = gen2;
        h.session = Some(handle2);
    }
    let second_msg_id = core.runtime.block_on(async {
        let send_fut = core.send_prompt_with_meta_and_id_async(
            &hid,
            "ag_1",
            "retry prompt",
            Some("retry prompt".into()),
            vec![],
            Some("u_q_item1".into()),
        );
        let ack_fut = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx2.recv())
                .await
                .expect("recv2 timeout")
                .expect("wire2");
            let (req_id, msg_id) = match wire {
                crate::OutboundPayload::Wire(WireMessage::SendPrompt(req)) => {
                    (req.request_id, req.message_id)
                }
                other => panic!("expected SendPrompt, got {other:?}"),
            };
            core.handle_inbound_wire_for_gen(
                &hid,
                Some(gen2),
                WireMessage::Ack { request_id: req_id },
            );
            msg_id
        };
        let (res2, msg_id2) = tokio::join!(send_fut, ack_fut);
        assert!(res2.is_ok(), "retry with Ack must succeed: {res2:?}");
        msg_id2
    });
    assert_eq!(second_msg_id, first_msg_id);

    // Attempt 3: authoritative timeline (`seq > 0`) already contains `u_q_item1` ->
    // MUST settle `Ok(())` without transmitting a duplicate wire frame!
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen2),
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("t5".into()),
                timestamp: Utc::now(),
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_q_item1".into(),
                    text: "retry prompt".into(),
                    badges: vec![],
                },
            }),
        },
    );
    core.runtime.block_on(async {
        core.send_prompt_with_meta_and_id_async(
            &hid,
            "ag_1",
            "retry prompt",
            Some("retry prompt".into()),
            vec![],
            Some("u_q_item1".into()),
        )
        .await
        .expect("already-confirmed timeline prompt must settle Ok without resending");
        assert!(
            rx2.try_recv().is_err(),
            "already-confirmed prompt must emit 0 outbound SendPrompt frames"
        );
    });
}

#[test]
fn r5_02_full_channel_flush_cancels_immediately_on_generation_swap_without_draining_old() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "r5-02-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16872/ws".into()],
        relay_url: Some("wss://relay.example.invalid".into()),
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    // Fill all 32 slots and KEEP them full (never draining rx1 before expecting cancellation!).
    core.runtime.block_on(async {
        for _ in 0..32 {
            handle1
                .send_wire(WireMessage::Ping { ts_ms: 1 })
                .await
                .expect("fill slot");
        }
    });
    let gen1 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.supports_safe_queue_flush = true;
        h.session = Some(handle1);
        let _ = h.session_gen_tx.send(h.session_gen);
        h.session_gen
    };

    let core_bg = Arc::clone(&core);
    let core_swap = Arc::clone(&core);
    let hid_bg = hid.clone();
    let (elapsed, flush_res, old_flushes, new_flushes) = core.runtime.block_on(async move {
        let flush_task = tokio::spawn(async move {
            core_bg
                .flush_queued_prompt_now_preserving_gates_async(&hid_bg, "ag_1", "q_r5_02")
                .await
        });
        tokio::time::sleep(Duration::from_millis(30)).await;

        // Swap to a brand-new Relay handle (pre-Welcome: supports_safe_queue_flush = false)
        // WITHOUT draining any slots from rx1.
        let started = std::time::Instant::now();
        let (handle2, mut rx2) = crate::HostSessionHandle::new_test_channel();
        {
            let mut guard = core_swap.hosts.write().expect("write");
            let h = guard.get_mut(&hid).expect("host");
            h.session_gen = gen1.wrapping_add(1);
            h.supports_safe_queue_flush = false;
            h.session = Some(handle2);
            let _ = h.session_gen_tx.send(h.session_gen);
        }

        let res = tokio::time::timeout(Duration::from_secs(2), flush_task)
            .await
            .expect("flush must cancel immediately on generation swap instead of hanging 20.5s")
            .expect("join flush");
        let elapsed = started.elapsed();

        let mut old_flushes = 0usize;
        while let Ok(payload) = rx1.try_recv() {
            if matches!(
                payload,
                crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow { .. })
            ) {
                old_flushes += 1;
            }
        }
        let mut new_flushes = 0usize;
        while let Ok(payload) = rx2.try_recv() {
            if matches!(
                payload,
                crate::OutboundPayload::Wire(WireMessage::FlushQueuedPromptNow { .. })
            ) {
                new_flushes += 1;
            }
        }
        (elapsed, res, old_flushes, new_flushes)
    });

    assert!(flush_res.is_err());
    assert!(
        elapsed < Duration::from_secs(1),
        "generation swap must cancel permit wait immediately, took {elapsed:?}"
    );
    assert_eq!(old_flushes, 0);
    assert_eq!(new_flushes, 0);
}

#[test]
fn r5_05_optimistic_enqueue_projection_distinguished_from_authoritative_and_rpc_error_recorded() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let hid = kp.host_id().expect("hid");
    let offer = PairingOffer {
        host_id: hid.clone(),
        hostname: "r5-05-host".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: vec!["ws://127.0.0.1:16873/ws".into()],
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    let session_gen = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.connecting_in_flight = true;
        h.session_gen = h.session_gen.wrapping_add(10);
        h.session = Some(handle);
        let _ = h.session_gen_tx.send(h.session_gen);
        h.session_gen
    };
    let now = Utc::now();
    let make_ag = |queued: Vec<QueuedPromptView>| orbit_protocol::AgentSummary {
        agent_id: "ag_opt".into(),
        workspace_id: "ws_opt".into(),
        cwd: "/tmp/ws_opt".into(),
        title: "Opt Agent".into(),
        provider: orbit_protocol::ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "t_run".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: std::collections::HashMap::new(),
        attention: orbit_protocol::AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: queued,
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::AgentUpdated {
            agent: Box::new(make_ag(vec![])),
        },
    );

    // 1. Enqueue `q_rej`: before daemon reply, HostDetail marks `is_optimistic = true`.
    let qid1 = core.enqueue_prompt(
        &hid,
        "ag_opt",
        "rejected item",
        Some("rejected item".into()),
        vec![],
        Some("q_rej".into()),
    );
    assert_eq!(qid1, "q_rej");
    let req_id1 = core.runtime.block_on(async {
        let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("recv timeout")
            .expect("wire");
        match wire {
            crate::OutboundPayload::Wire(WireMessage::EnqueuePrompt { request_id, .. }) => {
                request_id
            }
            crate::OutboundPayload::ConfirmedWire(
                WireMessage::EnqueuePrompt { request_id, .. },
                ack_tx,
            ) => {
                let _ = ack_tx.send(Ok(()));
                request_id
            }
            other => panic!("expected EnqueuePrompt, got {other:?}"),
        }
    });

    let detail_pre = core.host_detail(&hid).expect("detail pre");
    let ag_pre = detail_pre
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_opt")
        .expect("ag_opt");
    assert_eq!(ag_pre.queued_prompts.len(), 1);
    assert_eq!(ag_pre.queued_prompts[0].queue_id, "q_rej");
    assert!(
        ag_pre.queued_prompts[0].is_optimistic,
        "unconfirmed client-local enqueue MUST have is_optimistic = true"
    );
    assert!(ag_pre.rejected_queue_ids.is_empty());

    // 2. Daemon rejects with RpcError -> rolled back AND exposed in `rejected_queue_ids`.
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::RpcError {
            request_id: Some(req_id1),
            code: "enqueue_failed".into(),
            message: "policy denied".into(),
        },
    );
    let detail_post_err = core.host_detail(&hid).expect("detail post err");
    let ag_post_err = detail_post_err
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_opt")
        .expect("ag_opt");
    assert!(ag_post_err.queued_prompts.is_empty());
    assert_eq!(ag_post_err.rejected_queue_ids, vec!["q_rej"]);

    // 3. Enqueue `q_ok` and receive authoritative AgentUpdated -> `is_optimistic = false`.
    let _ = core.enqueue_prompt(
        &hid,
        "ag_opt",
        "accepted item",
        Some("accepted item".into()),
        vec![],
        Some("q_ok".into()),
    );
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::AgentUpdated {
            agent: Box::new(make_ag(vec![QueuedPromptView {
                queue_id: "q_ok".into(),
                display_text: "accepted item".into(),
                badges: vec![],
                created_at: now,
            }])),
        },
    );
    let detail_confirmed = core.host_detail(&hid).expect("detail confirmed");
    let ag_confirmed = detail_confirmed
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_opt")
        .expect("ag_opt");
    assert_eq!(ag_confirmed.queued_prompts.len(), 1);
    assert_eq!(ag_confirmed.queued_prompts[0].queue_id, "q_ok");
    assert!(
        !ag_confirmed.queued_prompts[0].is_optimistic,
        "daemon-confirmed queue row MUST have is_optimistic = false"
    );
}

#[test]
fn r6_03_disconnect_preserves_optimistic_flag_and_reconnect_empty_snapshot_marks_rejected() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let hid = "h_r6_03".to_string();
    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    let gen1 = 10u64;
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "R6-03 Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.connecting_in_flight = true;
        mem.reconnect_scheduled = true;
        mem.session_gen = gen1;
        mem.session = Some(handle1);
        let _ = mem.session_gen_tx.send(gen1);
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }
    let now = Utc::now();
    let make_ag = |queued: Vec<QueuedPromptView>| orbit_protocol::AgentSummary {
        agent_id: "ag_r6_03".into(),
        workspace_id: "ws_r6_03".into(),
        cwd: "/tmp/ws_r6_03".into(),
        title: "R6-03 Agent".into(),
        provider: orbit_protocol::ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "t_r6_03".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: std::collections::HashMap::new(),
        attention: orbit_protocol::AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: queued,
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen1),
        WireMessage::AgentUpdated {
            agent: Box::new(make_ag(vec![])),
        },
    );

    // 1. Enqueue `q_drop`: local transport write succeeds, daemon Ack has NOT arrived yet.
    let _ = core.enqueue_prompt(
        &hid,
        "ag_r6_03",
        "lost across disconnect",
        Some("lost across disconnect".into()),
        vec![],
        Some("q_drop".into()),
    );
    core.runtime.block_on(async {
        let wire = tokio::time::timeout(Duration::from_secs(2), rx1.recv())
            .await
            .expect("recv")
            .expect("wire");
        if let crate::OutboundPayload::ConfirmedWire(_, ack_tx) = wire {
            let _ = ack_tx.send(Ok(()));
        }
        // Wait deterministically for the transport-write receipt to delete the SQLite outbox
        // entry (so `has_pending_outbox == false`, matching the exact R6-03 disconnect path).
        for _ in 0..100 {
            if core
                .store
                .has_pending_outbox(&hid)
                .is_ok_and(|pending| !pending)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    });
    assert!(
        !core.store.has_pending_outbox(&hid).expect("outbox check"),
        "outbox must be drained after transport ConfirmedWire receipt"
    );
    let detail_1 = core.host_detail(&hid).expect("detail 1");
    let ag_1 = detail_1
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_r6_03")
        .expect("ag_1");
    assert_eq!(ag_1.queued_prompts.len(), 1);
    assert!(
        ag_1.queued_prompts[0].is_optimistic,
        "HostDetail #1 must mark unconfirmed enqueue as is_optimistic = true"
    );

    // 2. Production disconnect BEFORE daemon Ack -> pending_queue_adds cleared,
    //    yet HostDetail #2 MUST STILL mark `q_drop` as `is_optimistic = true` (R6-03)!
    core.handle_unexpected_disconnect(&hid, Some(gen1));
    let detail_2 = core.host_detail(&hid).expect("detail 2");
    let ag_2 = detail_2
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_r6_03")
        .expect("ag_2");
    assert_eq!(ag_2.queued_prompts.len(), 1);
    assert!(
        ag_2.queued_prompts[0].is_optimistic,
        "HostDetail #2 after disconnect MUST NEVER downgrade unconfirmed row to is_optimistic = false (R6-03)"
    );

    // 3. Reconnect on new generation & receive authoritative empty AgentsSnapshot ->
    //    HostDetail #3 MUST NOT present `q_drop` as confirmed AND marks it in rejected_queue_ids!
    let (handle2, _rx2) = crate::HostSessionHandle::new_test_channel();
    let gen2 = {
        let mut guard = core.hosts.write().expect("write");
        let h = guard.get_mut(&hid).expect("host");
        h.profile.state = HostConnectionState::OnlineDirect;
        h.session_gen = h.session_gen.wrapping_add(1);
        h.session = Some(handle2);
        let _ = h.session_gen_tx.send(h.session_gen);
        h.session_gen
    };
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(gen2),
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![make_ag(vec![])],
        },
    );
    let detail_3 = core.host_detail(&hid).expect("detail 3");
    let ag_3 = detail_3
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_r6_03")
        .expect("ag_3");
    assert!(ag_3.queued_prompts.is_empty());
    assert_eq!(
        ag_3.rejected_queue_ids,
        vec!["q_drop"],
        "HostDetail #3 after reconnect empty snapshot must mark lost unconfirmed enqueue rejected for retry (R6-03)"
    );
}

#[test]
fn r6_04_send_prompt_with_behavior_and_id_async_awaits_ack_and_rolls_back_on_rpc_error() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let hid = "h_r6_04".to_string();
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    let session_gen = 10u64;
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "R6-04 Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.connecting_in_flight = true;
        mem.reconnect_scheduled = true;
        mem.session_gen = session_gen;
        mem.session = Some(handle);
        let _ = mem.session_gen_tx.send(session_gen);
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }
    let err = core.runtime.block_on(async {
        let send_fut = core.send_prompt_with_behavior_and_id_async(
            &hid,
            "ag_r6_04",
            "steer retry",
            Some("steer retry".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("u_q_r6_04".into()),
        );
        let reject_fut = async {
            let wire = tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("recv")
                .expect("wire");
            let req_id = match wire {
                crate::OutboundPayload::Wire(WireMessage::SendPrompt(req)) => {
                    assert_eq!(req.active_turn_behavior, ActiveTurnBehavior::Steer);
                    assert_eq!(req.message_id.as_deref(), Some("u_q_r6_04"));
                    req.request_id
                }
                other => panic!("expected Wire(SendPrompt), got {other:?}"),
            };
            // Reject with RpcError -> future MUST return Err (NOT synchronous Ok) (R6-04).
            core.handle_inbound_wire_for_gen(
                &hid,
                Some(session_gen),
                WireMessage::RpcError {
                    request_id: Some(req_id),
                    code: "steer_denied".into(),
                    message: "rejected by daemon".into(),
                },
            );
        };
        let (res, ()) = tokio::join!(send_fut, reject_fut);
        res.expect_err("RpcError must reject send_prompt_with_behavior_and_id_async")
    });
    assert!(err.contains("rejected by daemon"));
}

#[test]
fn r8_02_delayed_turn_recovery_groups_subsequent_live_reply_under_original_turn() {
    let now = Utc::now();
    let mk_ev = |seq: u64, turn_id: &str, payload: TimelinePayload| TimelineEvent {
        agent_id: "ag_r8_02".into(),
        seq,
        epoch: 1,
        turn_id: Some(turn_id.to_string()),
        timestamp: now,
        payload,
    };
    let events = vec![
        mk_ev(
            1,
            "turn_b",
            TimelinePayload::UserPrompt {
                message_id: "u_b".into(),
                text: "Prompt B".into(),
                badges: vec![],
            },
        ),
        mk_ev(
            2,
            "turn_b",
            TimelinePayload::AssistantMessage {
                item_id: "asst_b1".into(),
                text: "new-reply".into(),
                streaming: false,
            },
        ),
        mk_ev(
            3,
            "turn_a",
            TimelinePayload::UserPrompt {
                message_id: "u_q_a".into(),
                text: "Prompt A".into(),
                badges: vec![],
            },
        ),
        mk_ev(
            4,
            "turn_a",
            TimelinePayload::AssistantMessage {
                item_id: "asst_a1".into(),
                text: "old-reply".into(),
                streaming: false,
            },
        ),
        mk_ev(
            5,
            "turn_b",
            TimelinePayload::AssistantMessage {
                item_id: "asst_b2".into(),
                text: "b-later-final".into(),
                streaming: false,
            },
        ),
    ];

    let extract_assistant_texts = |turn: &stage::StageTurnView| -> Vec<String> {
        turn.live_segments
            .iter()
            .filter_map(|seg| match seg {
                stage::TurnLiveSegmentView::AssistantMessage {
                    item: TimelineItemView::AssistantMessage { text, .. },
                    ..
                } => Some(text.clone()),
                _ => None,
            })
            .collect()
    };

    // 1. Batch projection via `project_timeline_items` + `process_timeline_turns_slice`:
    let projected = project_timeline_items(&events, Some("/repo"));
    let turns = stage::process_timeline_turns_slice(&projected, 0, 0, Some("/repo")).turns;
    assert_eq!(turns.len(), 2);
    assert_eq!(
        extract_assistant_texts(&turns[0]),
        vec!["new-reply".to_string(), "b-later-final".to_string()]
    );
    assert_eq!(
        extract_assistant_texts(&turns[1]),
        vec!["old-reply".to_string()]
    );

    // 2. Live incremental `OrbitAppCore` projection (event-by-event `TimelineLive` with
    // tail widening on seq 5):
    let core = OrbitAppCore::open_in_memory().expect("core");
    let hid = "host_r8_02".to_string();
    let (handle, _rx) = crate::HostSessionHandle::new_test_channel();
    let session_gen = 1u64;
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "R8-02 Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = session_gen;
        mem.session = Some(handle);
        let _ = mem.session_gen_tx.send(session_gen);
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![AgentSummary {
                agent_id: "ag_r8_02".into(),
                workspace_id: "ws_1".into(),
                cwd: "/repo".into(),
                title: "R8-02 Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "turn_b".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            }],
        },
    );
    // Deliver seq 1..4 first and project stage so cached turns = [Turn B, Turn A].
    for ev in &events[..4] {
        core.handle_inbound_wire_for_gen(
            &hid,
            Some(session_gen),
            WireMessage::TimelineLive {
                event: Box::new(ev.clone()),
            },
        );
    }
    let mid_stage = core.agent_stage_delta(&hid, "ag_r8_02", 0);
    assert_eq!(mid_stage.total_turn_count, 2);

    // Now deliver seq 5 (`b-later-final`, `turn_id = Some("turn_b")`) incrementally!
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::TimelineLive {
            event: Box::new(events[4].clone()),
        },
    );
    let live_stage = core.agent_stage_delta(&hid, "ag_r8_02", mid_stage.revision);
    assert_eq!(
        live_stage.replace_from_turn_index, 0,
        "incremental delta MUST widen replace_from_turn_index back to Turn B (0)"
    );
    assert_eq!(live_stage.changed_turns.len(), 2);
    assert_eq!(
        extract_assistant_texts(&live_stage.changed_turns[0]),
        vec!["new-reply".to_string(), "b-later-final".to_string()],
        "incremental OrbitAppCore stage MUST attach b-later-final back to Turn B (R8-02)"
    );
    assert_eq!(
        extract_assistant_texts(&live_stage.changed_turns[1]),
        vec!["old-reply".to_string()],
        "Turn A MUST contain ONLY old-reply (R8-02)"
    );

    // 3. R9-02 Counterexample ①: seq 6 is a normal Turn C UserPrompt -> incremental delta
    // MUST match full cold projection turn-by-turn (b-later-final ONLY in B, NEVER duplicated in A!).
    let seq6_turn_c = mk_ev(
        6,
        "turn_c",
        TimelinePayload::UserPrompt {
            message_id: "u_c".into(),
            text: "Prompt C".into(),
            badges: vec![],
        },
    );
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::TimelineLive {
            event: Box::new(seq6_turn_c.clone()),
        },
    );
    let inc_c_delta = core.agent_stage_delta(&hid, "ag_r8_02", live_stage.revision);
    assert_eq!(
        inc_c_delta.replace_from_turn_index, 0,
        "seq 6 Turn C MUST fixpoint-widen back to Turn B (0) because seq 5 in suffix belongs to B (R9-02)"
    );
    let inc_c_full = core.agent_stage_delta(&hid, "ag_r8_02", 0);
    let mut events_with_c = events.clone();
    events_with_c.push(seq6_turn_c);
    let cold_c = stage::process_timeline_turns_slice(
        &project_timeline_items(&events_with_c, Some("/repo")),
        0,
        0,
        Some("/repo"),
    )
    .turns;
    assert_eq!(inc_c_full.changed_turns.len(), 3);
    assert_eq!(cold_c.len(), 3);
    for (idx, (inc_turn, cold_turn)) in inc_c_full
        .changed_turns
        .iter()
        .zip(cold_c.iter())
        .enumerate()
    {
        assert_eq!(
            extract_assistant_texts(inc_turn),
            extract_assistant_texts(cold_turn),
            "R9-02 Turn C counterexample: incremental turn {idx} MUST equal cold turn {idx}"
        );
    }
    assert_eq!(
        extract_assistant_texts(&inc_c_full.changed_turns[0]),
        vec!["new-reply".to_string(), "b-later-final".to_string()]
    );
    assert_eq!(
        extract_assistant_texts(&inc_c_full.changed_turns[1]),
        vec!["old-reply".to_string()]
    );
    assert!(extract_assistant_texts(&inc_c_full.changed_turns[2]).is_empty());

    // 4. R9-02 Counterexample ②: fresh core with seq 1..=5, then seq 6 is a subsequent
    // Turn A assistant reply (`a-later-final`) -> incremental MUST equal cold turn-by-turn!
    let core2 = OrbitAppCore::open_in_memory().expect("core2");
    let (handle2, _rx2) = crate::HostSessionHandle::new_test_channel();
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "R9-02 Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = session_gen;
        mem.session = Some(handle2);
        let _ = mem.session_gen_tx.send(session_gen);
        core2.hosts.write().expect("write").insert(hid.clone(), mem);
    }
    core2.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![AgentSummary {
                agent_id: "ag_r8_02".into(),
                workspace_id: "ws_1".into(),
                cwd: "/repo".into(),
                title: "R9-02 Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "turn_b".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            }],
        },
    );
    for ev in &events {
        core2.handle_inbound_wire_for_gen(
            &hid,
            Some(session_gen),
            WireMessage::TimelineLive {
                event: Box::new(ev.clone()),
            },
        );
        let _ = core2.agent_stage_delta(&hid, "ag_r8_02", 0);
    }
    let rev_before_a2 = core2.agent_stage_delta(&hid, "ag_r8_02", 0).revision;
    let seq6_turn_a_reply = mk_ev(
        6,
        "turn_a",
        TimelinePayload::AssistantMessage {
            item_id: "asst_a2".into(),
            text: "a-later-final".into(),
            streaming: false,
        },
    );
    core2.handle_inbound_wire_for_gen(
        &hid,
        Some(session_gen),
        WireMessage::TimelineLive {
            event: Box::new(seq6_turn_a_reply.clone()),
        },
    );
    let inc_a2_delta = core2.agent_stage_delta(&hid, "ag_r8_02", rev_before_a2);
    assert_eq!(
        inc_a2_delta.replace_from_turn_index, 0,
        "seq 6 Turn A reply MUST fixpoint-widen back to Turn B (0) (R9-02)"
    );
    let inc_a2_full = core2.agent_stage_delta(&hid, "ag_r8_02", 0);
    let mut events_with_a2 = events.clone();
    events_with_a2.push(seq6_turn_a_reply);
    let cold_a2 = stage::process_timeline_turns_slice(
        &project_timeline_items(&events_with_a2, Some("/repo")),
        0,
        0,
        Some("/repo"),
    )
    .turns;
    assert_eq!(inc_a2_full.changed_turns.len(), 2);
    assert_eq!(cold_a2.len(), 2);
    for (idx, (inc_turn, cold_turn)) in inc_a2_full
        .changed_turns
        .iter()
        .zip(cold_a2.iter())
        .enumerate()
    {
        assert_eq!(
            extract_assistant_texts(inc_turn),
            extract_assistant_texts(cold_turn),
            "R9-02 Turn A reply counterexample: incremental turn {idx} MUST equal cold turn {idx}"
        );
    }
    assert_eq!(
        extract_assistant_texts(&inc_a2_full.changed_turns[0]),
        vec!["new-reply".to_string(), "b-later-final".to_string()]
    );
    assert_eq!(
        extract_assistant_texts(&inc_a2_full.changed_turns[1]),
        vec!["old-reply".to_string(), "a-later-final".to_string()]
    );
}

fn setup_connected_git_test_core() -> (
    Arc<OrbitAppCore>,
    String,
    tokio::sync::mpsc::Receiver<crate::OutboundPayload>,
) {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let host_id = "host_git_test".to_string();
    let (handle, rx) = crate::HostSessionHandle::new_test_channel();
    let mut mem = HostMemoryState::new(SavedHostProfile {
        host_id: host_id.clone(),
        hostname: "git-test-host".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::DirectOnly,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    mem.session_gen = 1;
    mem.session = Some(handle);
    core.hosts
        .write()
        .expect("hosts")
        .insert(host_id.clone(), mem);
    (core, host_id, rx)
}

fn recv_git_diff_request(
    core: &OrbitAppCore,
    rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>,
) -> (Uuid, String, Option<String>, bool) {
    let frame = core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("timeout")
            .expect("wire")
    });
    match frame {
        crate::OutboundPayload::Wire(WireMessage::GetGitDiff {
            request_id,
            cwd,
            path,
            staged,
        }) => (request_id, cwd, path, staged),
        other => panic!("expected WireMessage::GetGitDiff, got {other:?}"),
    }
}

#[test]
fn git_diff_isolates_concurrent_modes_and_drops_out_of_order_same_mode() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // 1. Concurrent Unstaged (req_u) and Staged (req_s) on identical (cwd, path)
    core.fetch_git_diff(&host_id, "/repo", Some("f"), false);
    let (req_u, _, path_u, staged_u) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(path_u.as_deref(), Some("f"));
    assert!(!staged_u);

    core.fetch_git_diff(&host_id, "/repo", Some("f"), true);
    let (req_s, _, path_s, staged_s) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(path_s.as_deref(), Some("f"));
    assert!(staged_s);

    // Staged arrives first, late Unstaged arrives second -> strictly isolated!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_s,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+index-only\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_u,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+worktree-only\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );

    let view_s = core.git_review_for_mode(&host_id, "/repo", Some("f"), true);
    assert!(view_s.staged);
    assert_eq!(view_s.diff_revision, 1);
    assert!(view_s.raw_diff.contains("+index-only"));
    assert!(!view_s.raw_diff.contains("+worktree-only"));

    let view_u = core.git_review_for_mode(&host_id, "/repo", Some("f"), false);
    assert!(!view_u.staged);
    assert_eq!(view_u.diff_revision, 2);
    assert!(view_u.raw_diff.contains("+worktree-only"));
    assert!(!view_u.raw_diff.contains("+index-only"));

    // 2. Same-mode out-of-order: req1 then req2; req2 arrives first, req1 arrives late -> req1 dropped!
    core.fetch_git_diff(&host_id, "/repo", Some("f"), false);
    let (req1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo", Some("f"), false);
    let (req2, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req2,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+newer-v2\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let after_req2 = core.git_review_for_mode(&host_id, "/repo", Some("f"), false);
    assert_eq!(after_req2.diff_revision, 3);
    assert!(after_req2.raw_diff.contains("+newer-v2"));

    // Late req1 MUST be dropped by `req_seq` guard!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req1,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+stale-v1\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let after_stale = core.git_review_for_mode(&host_id, "/repo", Some("f"), false);
    assert_eq!(after_stale.diff_revision, 3);
    assert!(after_stale.raw_diff.contains("+newer-v2"));
    assert!(!after_stale.raw_diff.contains("+stale-v1"));
}

#[test]
fn git_diff_isolates_whole_repo_none_from_literal_all_and_background_refreshes() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // 3. Whole-repo None vs literal file Some("__all__") (same-mode & cross-mode)
    core.fetch_git_diff(&host_id, "/repo", None, false);
    let (req_whole_u, _, p_wu, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_wu, None);

    core.fetch_git_diff(&host_id, "/repo", Some("./__all__"), false);
    let (req_file_u, _, p_fu, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_fu.as_deref(), Some("__all__"));

    core.fetch_git_diff(&host_id, "/repo", None, true);
    let (req_whole_s, _, p_ws, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_ws, None);

    core.fetch_git_diff(&host_id, "/repo", Some("__all__"), true);
    let (req_file_s, _, p_fs, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_fs.as_deref(), Some("__all__"));

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_whole_u,
            cwd: "/repo".into(),
            path: None,
            unified_diff: "diff --git a/__all__ b/__all__\n+whole-u\ndiff --git a/g b/g\n+g-u\n"
                .into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_file_u,
            cwd: "/repo".into(),
            path: Some("__all__".into()),
            unified_diff: "diff --git a/__all__ b/__all__\n+file-all-u\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_whole_s,
            cwd: "/repo".into(),
            path: None,
            unified_diff: "diff --git a/f b/f\n+whole-s\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_file_s,
            cwd: "/repo".into(),
            path: Some("__all__".into()),
            unified_diff: "diff --git a/__all__ b/__all__\n+file-all-s\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );

    let whole_u = core.git_review_for_mode(&host_id, "/repo", None, false);
    let file_u = core.git_review_for_mode(&host_id, "/repo", Some("__all__"), false);
    let whole_s = core.git_review_for_mode(&host_id, "/repo", None, true);
    let file_s = core.git_review_for_mode(&host_id, "/repo", Some("./__all__"), true);

    assert!(whole_u.raw_diff.contains("+whole-u") && whole_u.raw_diff.contains("+g-u"));
    assert!(file_u.raw_diff.contains("+file-all-u") && !file_u.raw_diff.contains("+g-u"));
    assert!(whole_s.raw_diff.contains("+whole-s") && !whole_s.raw_diff.contains("+whole-u"));
    assert!(file_s.raw_diff.contains("+file-all-s") && !file_s.raw_diff.contains("+whole-s"));

    // 4. Auto whole-repo Unstaged (e.g. AgentRewound) and auto whole-repo Staged (mutation)
    //    NEVER contaminate opposite mode slots or single-file slots!
    let prev_whole_s_rev = whole_s.diff_revision;
    let prev_file_s_rev = file_s.diff_revision;
    core.fetch_git_diff(&host_id, "/repo", None, false);
    let (req_rewind_u, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_rewind_u,
            cwd: "/repo".into(),
            path: None,
            unified_diff: "diff --git a/f b/f\n+restored-worktree\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", None, true)
            .diff_revision,
        prev_whole_s_rev
    );
    assert!(
        core.git_review_for_mode(&host_id, "/repo", None, true)
            .raw_diff
            .contains("+whole-s")
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("__all__"), true)
            .diff_revision,
        prev_file_s_rev
    );

    let prev_whole_u_rev = core
        .git_review_for_mode(&host_id, "/repo", None, false)
        .diff_revision;
    core.fetch_git_diff(&host_id, "/repo", None, true);
    let (req_mut_s, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_mut_s,
            cwd: "/repo".into(),
            path: None,
            unified_diff: "diff --git a/f b/f\n+mut-auto-staged\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", None, false)
            .diff_revision,
        prev_whole_u_rev
    );
    assert!(
        core.git_review_for_mode(&host_id, "/repo", None, false)
            .raw_diff
            .contains("+restored-worktree")
    );
}

#[test]
fn git_diff_revision_ignores_status_bumps_on_unchanged_empty_large_and_preserves_spaces_and_disconnect()
 {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // 5. GitStatusResponse NEVER increments diff_revision; unchanged / empty / >32 KiB
    //    GitDiffResponse ALWAYS strictly increments diff_revision.
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "big.txt".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            }),
        },
    );
    let before_diff = core.git_review_for_mode(&host_id, "/repo", Some("big.txt"), false);
    assert_eq!(before_diff.diff_revision, 0);
    assert!(before_diff.status.is_some());

    // >32 KiB diff body
    let large_body = format!(
        "diff --git a/big.txt b/big.txt\n--- a/big.txt\n+++ b/big.txt\n@@ -0,0 +1,2 @@\n+{}\n+tail-v1\n",
        "x".repeat(33_000)
    );
    core.fetch_git_diff(&host_id, "/repo", Some("big.txt"), false);
    let (req_l1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_l1,
            cwd: "/repo".into(),
            path: Some("big.txt".into()),
            unified_diff: large_body.clone(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v1 = core.git_review_for_mode(&host_id, "/repo", Some("big.txt"), false);
    assert_eq!(v1.diff_revision, 1);

    // Identical unchanged body refresh still strictly increments diff_revision!
    core.fetch_git_diff(&host_id, "/repo", Some("big.txt"), false);
    let (req_l2, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_l2,
            cwd: "/repo".into(),
            path: Some("big.txt".into()),
            unified_diff: large_body,
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v2 = core.git_review_for_mode(&host_id, "/repo", Some("big.txt"), false);
    assert_eq!(v2.diff_revision, 2);

    // Another GitStatusResponse leaves diff_revision untouched at 2
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 1,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            }),
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("big.txt"), false)
            .diff_revision,
        2
    );

    // Empty diff body ("") strictly increments diff_revision (2 -> 3)
    core.fetch_git_diff(&host_id, "/repo", Some("big.txt"), false);
    let (req_empty, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_empty,
            cwd: "/repo".into(),
            path: Some("big.txt".into()),
            unified_diff: String::new(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v3 = core.git_review_for_mode(&host_id, "/repo", Some("big.txt"), false);
    assert_eq!(v3.diff_revision, 3);
    assert!(v3.raw_diff.is_empty());

    // 6a. Trailing space path `"report.txt "` & `"./report.txt "` strictly isolated from `"report.txt"`
    core.fetch_git_diff(&host_id, "/repo", Some("report.txt"), false);
    let (req_trimmed, _, p_trimmed, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_trimmed.as_deref(), Some("report.txt"));

    core.fetch_git_diff(&host_id, "/repo", Some("./report.txt "), false);
    let (req_spaced, _, p_spaced, _) = recv_git_diff_request(&core, &mut rx);
    assert_eq!(p_spaced.as_deref(), Some("report.txt "));

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_trimmed,
            cwd: "/repo".into(),
            path: Some("report.txt".into()),
            unified_diff: "diff --git a/report.txt b/report.txt\n+trimmed-only\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_spaced,
            cwd: "/repo".into(),
            path: Some("report.txt ".into()),
            unified_diff: "--- /dev/null\n+++ b/report.txt \n@@ -0,0 +1,1 @@\n+spaced-only\n"
                .into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let view_trimmed = core.git_review_for_mode(&host_id, "/repo", Some("report.txt"), false);
    let view_spaced = core.git_review_for_mode(&host_id, "/repo", Some("report.txt "), false);
    let view_dot_spaced = core.git_review_for_mode(&host_id, "/repo", Some("./report.txt "), false);
    assert!(view_trimmed.raw_diff.contains("+trimmed-only"));
    assert!(!view_trimmed.raw_diff.contains("+spaced-only"));
    assert!(view_spaced.raw_diff.contains("+spaced-only"));
    assert_eq!(view_dot_spaced.raw_diff, view_spaced.raw_diff);
    assert_eq!(view_dot_spaced.diff_revision, view_spaced.diff_revision);

    // 6b. Disconnect purges in-flight pending_git_diff_requests -> late reply is dropped!
    core.fetch_git_diff(&host_id, "/repo", Some("after_drop.txt"), false);
    let (req_pre_drop, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_unexpected_disconnect(&host_id, Some(1));
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_pre_drop,
            cwd: "/repo".into(),
            path: Some("after_drop.txt".into()),
            unified_diff: "diff --git a/after_drop.txt b/after_drop.txt\n+stale-after-disconnect\n"
                .into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let dropped_view = core.git_review_for_mode(&host_id, "/repo", Some("after_drop.txt"), false);
    assert_eq!(dropped_view.diff_revision, 0);
    assert!(dropped_view.raw_diff.is_empty());

    // Unknown request_id is also dropped!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: Uuid::new_v4(),
            cwd: "/repo".into(),
            path: Some("after_drop.txt".into()),
            unified_diff: "diff --git a/after_drop.txt b/after_drop.txt\n+unknown-req\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("after_drop.txt"), false)
            .diff_revision,
        0
    );
}

#[test]
fn git_diff_watermark_drops_stale_u1_after_mutation_eviction_and_while_u2_in_flight() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // Case A (R13-P1-2): U1 & U2 dispatched -> U2 arrives -> GitMutationResult clears cache
    // with empty files -> late U1 MUST be dropped (diff_revision stays 0, raw_diff empty).
    core.fetch_git_diff(&host_id, "/repo", Some("README.md"), false);
    let (u1_id, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo", Some("README.md"), false);
    let (u2_id, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: u2_id,
            cwd: "/repo".into(),
            path: Some("README.md".into()),
            unified_diff: "diff --git a/README.md b/README.md\n+u2-body\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let after_u2 = core.git_review_for_mode(&host_id, "/repo", Some("README.md"), false);
    assert_eq!(after_u2.diff_revision, 1);
    assert!(after_u2.raw_diff.contains("+u2-body"));

    // Mutation succeeds with clean empty status -> evicts cache AND invalidates pre-mutation U1!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo".into(),
            result: Box::new(GitMutationOutcome::FilesUnstaged {
                paths: vec!["README.md".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    let after_evict = core.git_review_for_mode(&host_id, "/repo", Some("README.md"), false);
    assert_eq!(after_evict.diff_revision, 0);
    assert!(after_evict.raw_diff.is_empty());

    // Late U1 arrives after mutation cache eviction -> MUST be rejected!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: u1_id,
            cwd: "/repo".into(),
            path: Some("README.md".into()),
            unified_diff: "diff --git a/README.md b/README.md\n+old-uncommitted\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let after_late_u1 = core.git_review_for_mode(&host_id, "/repo", Some("README.md"), false);
    assert_eq!(after_late_u1.diff_revision, 0);
    assert!(after_late_u1.raw_diff.is_empty());
    assert!(after_late_u1.diff_files.is_empty());

    // Case B (R13-P1-2): U1 & U2 both in-flight -> U1 arrives FIRST -> MUST be dropped so
    // refreshing view stays unconfirmed until U2 arrives!
    core.fetch_git_diff(&host_id, "/repo", Some("app.rs"), false);
    let (in_flight_u1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo", Some("app.rs"), false);
    let (in_flight_u2, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: in_flight_u1,
            cwd: "/repo".into(),
            path: Some("app.rs".into()),
            unified_diff: "diff --git a/app.rs b/app.rs\n+old-of-two\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let while_waiting_u2 = core.git_review_for_mode(&host_id, "/repo", Some("app.rs"), false);
    assert_eq!(while_waiting_u2.diff_revision, 0);
    assert!(while_waiting_u2.raw_diff.is_empty());

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: in_flight_u2,
            cwd: "/repo".into(),
            path: Some("app.rs".into()),
            unified_diff: "diff --git a/app.rs b/app.rs\n+new-of-two\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let after_in_flight_u2 = core.git_review_for_mode(&host_id, "/repo", Some("app.rs"), false);
    assert_eq!(after_in_flight_u2.diff_revision, 2);
    assert!(after_in_flight_u2.raw_diff.contains("+new-of-two"));
    assert!(!after_in_flight_u2.raw_diff.contains("+old-of-two"));
}

#[test]
fn git_diff_canonical_cwd_key_isolates_same_basename_users_and_merges_dot_aliases() {
    // Pure key normalization & idempotence checks
    assert_eq!(canonical_git_cwd_key("/repo/.", None), "/repo");
    assert_eq!(canonical_git_cwd_key("/a/./b/", None), "/a/b");
    assert_eq!(canonical_git_cwd_key("/repo/dir ", None), "/repo/dir ");
    assert_eq!(
        canonical_git_cwd_key(r"/repo/foo\bar/.", None),
        r"/repo/foo\bar"
    );
    assert_eq!(canonical_git_cwd_key("~/proj/.", None), "~/proj");
    assert_eq!(
        canonical_git_cwd_key("~/proj/.", Some("/Users/owner/")),
        "/Users/owner/proj"
    );
    let win_drive = canonical_git_cwd_key(r"C:\Users\owner\.\proj\", None);
    assert_eq!(win_drive, "C:/Users/owner/proj");
    assert_eq!(canonical_git_cwd_key(&win_drive, None), win_drive);
    let win_unc = canonical_git_cwd_key(r"\\server\share\.\proj\", None);
    assert_eq!(win_unc, "//server/share/proj");
    assert_eq!(canonical_git_cwd_key(&win_unc, None), win_unc);

    // R13-P1-3 Part 1: Without authoritative home dir, `/Users/owner/proj`,
    // `/Users/customer/proj`, and `~/proj` are 3 strictly isolated slots!
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    core.fetch_git_diff(&host_id, "/Users/owner/proj", Some("f"), false);
    let (req_owner, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/Users/customer/proj", Some("f"), false);
    let (req_customer, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "~/proj", Some("f"), false);
    let (req_tilde, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_owner,
            cwd: "/Users/owner/proj".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+owner-content\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_customer,
            cwd: "/Users/customer/proj".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+customer-content\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_tilde,
            cwd: "~/proj".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+home-updated\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );

    let v_owner = core.git_review_for_mode(&host_id, "/Users/owner/proj", Some("f"), false);
    let v_customer = core.git_review_for_mode(&host_id, "/Users/customer/proj", Some("f"), false);
    let v_tilde = core.git_review_for_mode(&host_id, "~/proj", Some("f"), false);
    assert!(v_owner.raw_diff.contains("+owner-content"));
    assert!(v_customer.raw_diff.contains("+customer-content"));
    assert!(!v_customer.raw_diff.contains("+home-updated"));
    assert!(v_tilde.raw_diff.contains("+home-updated"));

    // R13-P1-3 Part 2: `/repo` and `/repo/.` share a single cache entry and revision!
    core.fetch_git_diff(&host_id, "/repo", Some("f"), false);
    let (req_r1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_r1,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+repo-v1\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.fetch_git_diff(&host_id, "/repo/.", Some("f"), false);
    let (req_r2, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_r2,
            cwd: "/repo/.".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+repo-v2\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let view_plain = core.git_review_for_mode(&host_id, "/repo", Some("f"), false);
    let view_dot = core.git_review_for_mode(&host_id, "/repo/.", Some("f"), false);
    assert_eq!(view_plain.diff_revision, view_dot.diff_revision);
    assert_eq!(view_plain.raw_diff, view_dot.raw_diff);
    assert!(view_plain.raw_diff.contains("+repo-v2"));

    // R13-P1-3 Part 3: With explicit authoritative_home_dir = `/Users/owner`, `~/proj` maps
    // strictly to `/Users/owner/proj` and NEVER touches `/Users/customer/proj`!
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts
            .get_mut(&host_id)
            .expect("host")
            .authoritative_home_dir = Some("/Users/owner".to_string());
    }
    core.fetch_git_diff(&host_id, "~/proj", Some("f"), false);
    let (req_auth_tilde, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_auth_tilde,
            cwd: "~/proj".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+owner-home-expanded\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_owner_after = core.git_review_for_mode(&host_id, "/Users/owner/proj/.", Some("f"), false);
    let v_customer_after =
        core.git_review_for_mode(&host_id, "/Users/customer/proj", Some("f"), false);
    assert!(v_owner_after.raw_diff.contains("+owner-home-expanded"));
    assert!(v_customer_after.raw_diff.contains("+customer-content"));
    assert!(!v_customer_after.raw_diff.contains("+owner-home-expanded"));
}

#[test]
fn legacy_three_arg_git_review_prefers_latest_diff_revision_per_path_across_other_file_requests() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // Part 1 (R13-P1-4): Cache f/S (rev 1) -> cache f/U (rev 2) -> request g/S ->
    // 3-arg git_review(H, /repo, Some("f")) MUST still return f/U (rev 2), while explicit
    // false -> rev 2 and explicit true -> rev 1!
    core.fetch_git_diff(&host_id, "/repo", Some("f"), true);
    let (req_fs, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fs,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+index-only\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );

    core.fetch_git_diff(&host_id, "/repo", Some("f"), false);
    let (req_fu, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fu,
            cwd: "/repo".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+worktree-newer\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );

    let before_g = core.git_review(&host_id, "/repo", Some("f"));
    assert!(!before_g.staged);
    assert_eq!(before_g.diff_revision, 2);
    assert!(before_g.raw_diff.contains("+worktree-newer"));

    // Request g/S in the same cwd (updates cwd-level last_git_diff_staged to true)
    core.fetch_git_diff(&host_id, "/repo", Some("g"), true);
    let (_req_gs, _, _, _) = recv_git_diff_request(&core, &mut rx);

    let after_g_legacy = core.git_review(&host_id, "/repo", Some("f"));
    assert!(!after_g_legacy.staged);
    assert_eq!(after_g_legacy.diff_revision, 2);
    assert!(after_g_legacy.raw_diff.contains("+worktree-newer"));

    let explicit_u = core.git_review_for_mode(&host_id, "/repo", Some("f"), false);
    let explicit_s = core.git_review_for_mode(&host_id, "/repo", Some("f"), true);
    assert_eq!(explicit_u.diff_revision, 2);
    assert!(explicit_u.raw_diff.contains("+worktree-newer"));
    assert_eq!(explicit_s.diff_revision, 1);
    assert!(explicit_s.raw_diff.contains("+index-only"));

    // Part 2 (R13-P1-4): When `only_u.txt` has ONLY Unstaged cached (never Staged), requesting
    // another file's Staged (`other.txt/S`) MUST NOT make 3-arg git_review return empty!
    core.fetch_git_diff(&host_id, "/repo2", Some("only_u.txt"), false);
    let (req_only_u, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_only_u,
            cwd: "/repo2".into(),
            path: Some("only_u.txt".into()),
            unified_diff: "diff --git a/only_u.txt b/only_u.txt\n+only-u-body\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.fetch_git_diff(&host_id, "/repo2", Some("other.txt"), true);
    let (_req_other_s, _, _, _) = recv_git_diff_request(&core, &mut rx);

    let legacy_only_u = core.git_review(&host_id, "/repo2", Some("only_u.txt"));
    assert!(!legacy_only_u.staged);
    assert!(legacy_only_u.diff_revision > 0);
    assert!(legacy_only_u.raw_diff.contains("+only-u-body"));
}

#[test]
fn posix_double_slash_backslash_cwd_never_collides_and_windows_unc_stays_idempotent() {
    use crate::viewmodel::{
        GitPathFlavor, canonical_git_cwd_key, canonical_git_cwd_key_for_flavor,
    };

    // 1. Direct helper tests (R14-P1-4):
    // Unknown platform: `//tmp/aa\bb` MUST NOT convert `\` to `/`!
    assert_eq!(canonical_git_cwd_key(r"//tmp/aa\bb", None), r"//tmp/aa\bb");
    assert_eq!(canonical_git_cwd_key("//tmp/aa/bb", None), "//tmp/aa/bb");
    assert_ne!(
        canonical_git_cwd_key(r"//tmp/aa\bb", None),
        canonical_git_cwd_key("//tmp/aa/bb", None)
    );
    // Windows UNC backslash input normalizes to `//server/share/dir` and stays idempotent!
    let unc_norm = canonical_git_cwd_key(r"\\server\share\.\proj\", None);
    assert_eq!(unc_norm, "//server/share/proj");
    assert_eq!(canonical_git_cwd_key(&unc_norm, None), unc_norm);
    assert_eq!(
        canonical_git_cwd_key("//server/share/./proj/", None),
        unc_norm
    );
    // Confirmed POSIX host: `//tmp/aa\bb` collapses leading `//` to `/tmp/aa\bb` (same inode)
    // while keeping `\` literal (distinct from `/tmp/aa/bb` and `//tmp/aa/bb`).
    assert_eq!(
        canonical_git_cwd_key_for_flavor(r"//tmp/aa\bb", None, GitPathFlavor::Posix),
        r"/tmp/aa\bb"
    );
    assert_eq!(
        canonical_git_cwd_key_for_flavor("//tmp/aa/bb", None, GitPathFlavor::Posix),
        "/tmp/aa/bb"
    );
    // Confirmed Windows host: `//server/share\proj` and `\\server\share\proj` both match!
    assert_eq!(
        canonical_git_cwd_key_for_flavor(r"//server/share\proj", None, GitPathFlavor::Windows),
        "//server/share/proj"
    );

    // 2. Full `OrbitAppCore` host-scoped isolation test with `//tmp/aa\bb` vs `//tmp/aa/bb`:
    let (core, host_id, mut rx) = setup_connected_git_test_core();
    // Unknown platform remote host (`is_local = false`, `authoritative_home_dir = None`):
    core.fetch_git_diff(&host_id, r"//tmp/aa\bb", Some("f"), false);
    let (req_bs, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_bs,
            cwd: r"//tmp/aa\bb".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+single-dir-body\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.fetch_git_diff(&host_id, "//tmp/aa/bb", Some("f"), false);
    let (req_nested, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_nested,
            cwd: "//tmp/aa/bb".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+nested-dir-body\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_bs = core.git_review_for_mode(&host_id, r"//tmp/aa\bb", Some("f"), false);
    let v_nested = core.git_review_for_mode(&host_id, "//tmp/aa/bb", Some("f"), false);
    assert!(v_bs.raw_diff.contains("+single-dir-body"));
    assert!(!v_bs.raw_diff.contains("+nested-dir-body"));
    assert!(v_nested.raw_diff.contains("+nested-dir-body"));
    assert!(!v_nested.raw_diff.contains("+single-dir-body"));

    // Confirmed POSIX host (explicit POSIX home `/Users/dev`): `//tmp/aa\bb` and `/tmp/aa\bb`
    // address the same inode while remaining isolated from `//tmp/aa/bb` and `/tmp/aa/bb`.
    {
        let mut guard = core.hosts.write().expect("hosts write lock");
        guard
            .get_mut(&host_id)
            .expect("host")
            .authoritative_home_dir = Some("/Users/dev".into());
    }
    core.fetch_git_diff(&host_id, r"//tmp/aa\bb", Some("f"), false);
    let (req_posix_bs, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_posix_bs,
            cwd: r"//tmp/aa\bb".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+posix-single-dir\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.fetch_git_diff(&host_id, "//tmp/aa/bb", Some("f"), false);
    let (req_posix_nested, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_posix_nested,
            cwd: "//tmp/aa/bb".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+posix-nested-dir\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_posix_single = core.git_review_for_mode(&host_id, r"/tmp/aa\bb", Some("f"), false);
    let v_posix_double = core.git_review_for_mode(&host_id, r"//tmp/aa\bb", Some("f"), false);
    let v_posix_nested = core.git_review_for_mode(&host_id, "/tmp/aa/bb", Some("f"), false);
    assert!(v_posix_single.raw_diff.contains("+posix-single-dir"));
    assert_eq!(v_posix_single.diff_revision, v_posix_double.diff_revision);
    assert!(v_posix_nested.raw_diff.contains("+posix-nested-dir"));
    assert!(!v_posix_single.raw_diff.contains("+posix-nested-dir"));
}

#[test]
fn mutation_redispatches_remaining_in_flight_single_file_and_retains_utf8_confirmed_diff() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // 1. Pre-confirm a UTF-8 file `说明.txt` (R14-P1-6) BEFORE staging sibling `f`.
    core.fetch_git_diff(&host_id, "/repo", Some("说明.txt"), false);
    let (req_utf8, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_utf8,
            cwd: "/repo".into(),
            path: Some("说明.txt".into()),
            unified_diff: "diff --git a/说明.txt b/说明.txt\n+utf8-confirmed\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("说明.txt"), false)
            .diff_revision,
        1
    );

    // 2. While staging `f` is in flight, user opens `g` (dispatches pre-mutation `g/U`),
    //    has an in-flight refresh for literal UTF-8 `说明.txt/U`, AND has an unrelated stale
    //    request for `cleaned.txt/U` in flight.
    core.fetch_git_diff(&host_id, "/repo", Some("g"), false);
    let (req_g_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo", Some("说明.txt"), false);
    let (req_utf8_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo", Some("cleaned.txt"), false);
    let (req_cleaned_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    // 3. `f`'s Stage succeeds with `status` containing `f` (staged), `g` (unstaged), and
    //    literal unquoted `说明.txt` (unstaged), while `cleaned.txt` is no longer dirty.
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "说明.txt".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );

    // R17-P1-2 / R17-P1-4: All pre-mutation worktree cached diffs are unconditionally evicted
    // while post-mutation status preserves literal unquoted `说明.txt` (R14-P1-6).
    let utf8_after_evict = core.git_review_for_mode(&host_id, "/repo", Some("说明.txt"), false);
    assert_eq!(utf8_after_evict.diff_revision, 0);
    assert!(
        utf8_after_evict
            .status
            .as_ref()
            .is_some_and(|s| s.files.iter().any(|e| e.path == "说明.txt" && !e.staged))
    );

    // R14-P1-5 / R14-P1-6: Both `g/U` and literal UTF-8 `说明.txt/U` MUST be automatically
    // re-dispatched with NEW request_ids while `cleaned.txt/U` MUST NOT be re-dispatched!
    let mut redispatched = HashMap::new();
    for _ in 0..2 {
        let (req_id, cwd, path, staged) = recv_git_diff_request(&core, &mut rx);
        assert_eq!(cwd, "/repo");
        assert!(!staged);
        redispatched.insert(path.expect("path"), req_id);
    }
    assert!(
        rx.try_recv().is_err(),
        "cleaned.txt must NOT be re-dispatched when absent from post-mutation status"
    );
    let req_g_post = *redispatched.get("g").expect("g redispatched");
    let req_utf8_post = *redispatched.get("说明.txt").expect("说明.txt redispatched");
    assert_ne!(req_g_post, req_g_pre);
    assert_ne!(req_utf8_post, req_utf8_pre);

    // Pre-mutation replies for `g`, `说明.txt`, and `cleaned.txt` MUST still be dropped!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_g_pre,
            cwd: "/repo".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/g b/g\n+stale-g-pre-mutation\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_utf8_pre,
            cwd: "/repo".into(),
            path: Some("说明.txt".into()),
            unified_diff: "diff --git a/说明.txt b/说明.txt\n+stale-utf8-pre\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_cleaned_pre,
            cwd: "/repo".into(),
            path: Some("cleaned.txt".into()),
            unified_diff: "diff --git a/cleaned.txt b/cleaned.txt\n+stale-cleaned\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("g"), false)
            .diff_revision,
        0
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("说明.txt"), false)
            .diff_revision,
        0
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo", Some("cleaned.txt"), false)
            .diff_revision,
        0
    );

    // Post-mutation replies for `g/U` and `说明.txt/U` MUST be accepted and confirm!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_g_post,
            cwd: "/repo".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/g b/g\n+g-working\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_utf8_post,
            cwd: "/repo".into(),
            path: Some("说明.txt".into()),
            unified_diff: "diff --git a/说明.txt b/说明.txt\n+utf8-confirmed\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let g_after = core.git_review_for_mode(&host_id, "/repo", Some("g"), false);
    assert_eq!(g_after.diff_revision, 2);
    assert!(g_after.raw_diff.contains("+g-working"));
    let utf8_after = core.git_review_for_mode(&host_id, "/repo", Some("说明.txt"), false);
    assert_eq!(utf8_after.diff_revision, 3);
    assert!(utf8_after.raw_diff.contains("+utf8-confirmed"));
}

#[test]
fn mutation_redispatches_untracked_dir_subdir_cwd_and_dir_query_while_rejecting_stale_u1() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // Case 1 (R15-P1-3): Root cwd requests untracked `bucket/new.txt`, while porcelain status
    // collapses the untracked directory to `bucket/`.
    core.fetch_git_diff(&host_id, "/repo_a", Some("bucket/new.txt"), false);
    let (req_untracked_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo_a", Some("bucket2/other.txt"), false);
    let (_req_sibling_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_a".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_a".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "bucket/".into(),
                        status: "??".into(),
                        staged: false,
                        untracked: true,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    let (req_untracked_post, cwd_a, path_a, staged_a) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_untracked_post, req_untracked_pre);
    assert_eq!(cwd_a, "/repo_a");
    assert_eq!(path_a.as_deref(), Some("bucket/new.txt"));
    assert!(!staged_a);
    assert!(
        rx.try_recv().is_err(),
        "unrelated `bucket2/other.txt` must NOT match `bucket/`"
    );
    // Pre-mutation reply dropped; post-mutation reply confirmed!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_untracked_pre,
            cwd: "/repo_a".into(),
            path: Some("bucket/new.txt".into()),
            unified_diff: "--- /dev/null\n+++ b/bucket/new.txt\n+stale\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo_a", Some("bucket/new.txt"), false)
            .diff_revision,
        0
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_untracked_post,
            cwd: "/repo_a".into(),
            path: Some("bucket/new.txt".into()),
            unified_diff: "--- /dev/null\n+++ b/bucket/new.txt\n+g-working\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_a = core.git_review_for_mode(&host_id, "/repo_a", Some("bucket/new.txt"), false);
    assert!(v_a.diff_revision > 0);
    assert!(v_a.raw_diff.contains("+g-working"));

    // Case 2 (R15-P1-3): Subdirectory cwd `/repo_b/pkg` requests `g`, while porcelain status
    // lists repo-root-relative `pkg/g` (and duplicate in-flight `g` requests deduplicate to 1!).
    core.fetch_git_diff(&host_id, "/repo_b/pkg", Some("g"), false);
    let (req_sub_pre1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo_b/pkg", Some("g"), false);
    let (_req_sub_pre2, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_b/pkg".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["pkg/f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_b/pkg".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "pkg/f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some("pkg".into()),
                repo_root: None,
            })),
        },
    );
    let (req_sub_post, cwd_b, path_b, staged_b) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_sub_post, req_sub_pre1);
    assert_eq!(cwd_b, "/repo_b/pkg");
    assert_eq!(path_b.as_deref(), Some("g"));
    assert!(!staged_b);
    assert!(
        rx.try_recv().is_err(),
        "duplicate invalidated `g` requests must deduplicate to a single re-dispatch"
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_sub_post,
            cwd: "/repo_b/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+g-working\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_b = core.git_review_for_mode(&host_id, "/repo_b/pkg", Some("g"), false);
    assert!(v_b.diff_revision > 0);
    assert!(v_b.raw_diff.contains("+g-working"));

    // Case 3 (R15-P1-3): Directory query `d` while porcelain status lists child file `d/g`
    // (and unrelated `docs/g` must NOT match directory `d`).
    core.fetch_git_diff(&host_id, "/repo_c", Some("d"), false);
    let (req_dir_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo_c", Some("other_dir"), false);
    let (_req_other_dir_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_c".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_c".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "d/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    let (req_dir_post, cwd_c, path_c, staged_c) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_dir_post, req_dir_pre);
    assert_eq!(cwd_c, "/repo_c");
    assert_eq!(path_c.as_deref(), Some("d"));
    assert!(!staged_c);
    assert!(rx.try_recv().is_err());
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_dir_post,
            cwd: "/repo_c".into(),
            path: Some("d".into()),
            unified_diff: "diff --git a/d/g b/d/g\n+g-working\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let v_c = core.git_review_for_mode(&host_id, "/repo_c", Some("d"), false);
    assert!(v_c.diff_revision > 0);
    assert!(v_c.raw_diff.contains("+g-working"));

    // Negative control: clean repo (`files: []`) never re-dispatches and still drops stale U1!
    core.fetch_git_diff(&host_id, "/repo_clean", Some("d"), false);
    let (req_clean_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_clean".into(),
            result: Box::new(GitMutationOutcome::FilesUnstaged {
                paths: vec!["d/g".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_clean".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    assert!(
        rx.try_recv().is_err(),
        "clean repo must emit 0 re-dispatches"
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_clean_pre,
            cwd: "/repo_clean".into(),
            path: Some("d".into()),
            unified_diff: "diff --git a/d/g b/d/g\n+stale-after-clean\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo_clean", Some("d"), false)
            .diff_revision,
        0
    );
}

#[test]
fn repo_prefix_isolates_same_basename_root_file_and_staged_mode_evicts_am_to_a_unstaged() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // 1. R16-P1-1: Root `README.md` is confirmed (`+old-uncommitted`), then restored clean,
    //    while ONLY `f` (staged) and `other/README.md` (unstaged) remain dirty.
    //    Root `README.md` MUST be evicted (`diff_revision == 0`, 0 diff files) AND an in-flight
    //    U1 for root `README.md` MUST NOT trigger any re-dispatch!
    core.fetch_git_diff(&host_id, "/repo_same", Some("README.md"), false);
    let (req_root_1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_root_1,
            cwd: "/repo_same".into(),
            path: Some("README.md".into()),
            unified_diff: "diff --git a/README.md b/README.md\n+old-uncommitted\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo_same", Some("README.md"), false)
            .diff_revision,
        1
    );

    // Also leave a pre-mutation in-flight U1 for root `README.md`
    core.fetch_git_diff(&host_id, "/repo_same", Some("README.md"), false);
    let (req_root_inflight, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_same".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_same".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "other/README.md".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    assert!(
        rx.try_recv().is_err(),
        "clean root README.md must emit 0 re-dispatches even when other/README.md is dirty"
    );
    let root_after = core.git_review_for_mode(&host_id, "/repo_same", Some("README.md"), false);
    assert_eq!(root_after.diff_revision, 0);
    assert!(root_after.diff_files.is_empty());
    assert!(root_after.raw_diff.is_empty());

    // Late U1 reply MUST also be dropped!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_root_inflight,
            cwd: "/repo_same".into(),
            path: Some("README.md".into()),
            unified_diff: "diff --git a/README.md b/README.md\n+late-old-uncommitted\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo_same", Some("README.md"), false)
            .diff_revision,
        0
    );

    // 2. R16-P1-2: `AM -> A ` transition on single-file `f/U`:
    //    `f/U` was ALREADY confirmed with `+worktree-only` before Stage ack arrived; Stage
    //    moves `f` to `A ` (staged=true ONLY, NO staged=false).
    //    `f/U` MUST be evicted immediately (`diff_revision == 0`, 0 diff files, 0 re-dispatches),
    //    while an in-flight `f/S` STILL matching `staged=true` IS re-dispatched once!
    core.fetch_git_diff(&host_id, "/repo_am", Some("f"), false);
    let (req_fu, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fu,
            cwd: "/repo_am".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+worktree-only\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert!(
        core.git_review_for_mode(&host_id, "/repo_am", Some("f"), false)
            .diff_revision
            > 0
    );
    // Leave both `f/U` and `f/S` in-flight when Stage completes (`AM -> A `)
    core.fetch_git_diff(&host_id, "/repo_am", Some("f"), false);
    let (req_fu_inflight, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/repo_am", Some("f"), true);
    let (req_fs_inflight, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo_am".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo_am".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "A".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );

    // `f/U` MUST be evicted immediately and NOT re-dispatched!
    let fu_after = core.git_review_for_mode(&host_id, "/repo_am", Some("f"), false);
    assert_eq!(fu_after.diff_revision, 0);
    assert!(fu_after.diff_files.is_empty());
    assert!(fu_after.raw_diff.is_empty());

    // ONLY `f/S` (staged=true) is re-dispatched with a fresh UUID!
    let (req_fs_post, cwd_fs, path_fs, staged_fs) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_fs_post, req_fs_inflight);
    assert_eq!(cwd_fs, "/repo_am");
    assert_eq!(path_fs.as_deref(), Some("f"));
    assert!(staged_fs);
    assert!(
        rx.try_recv().is_err(),
        "f/U must NOT be re-dispatched when status has ONLY staged=true for f"
    );

    // Pre-mutation replies for `f/U` and `f/S` are dropped; post-mutation `f/S` confirms!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fu_inflight,
            cwd: "/repo_am".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+stale-worktree\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/repo_am", Some("f"), false)
            .diff_revision,
        0
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fs_post,
            cwd: "/repo_am".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+index-updated\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let fs_after = core.git_review_for_mode(&host_id, "/repo_am", Some("f"), true);
    assert!(fs_after.diff_revision > 0);
    assert!(fs_after.raw_diff.contains("+index-updated"));
}

#[test]
fn round17_worktree_eviction_cross_cwd_sync_untracked_dir_and_legacy_daemon_fallback() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    // Capture emitted `CoreNotification::GitChanged` cwds for R17-P1-2 verification.
    struct GitChangedRecorder(Arc<Mutex<Vec<String>>>);
    impl CoreEventSubscriber for GitChangedRecorder {
        fn on_notification(&self, event: CoreNotification) {
            if let CoreNotification::GitChanged { cwd, .. } = event
                && let Ok(mut g) = self.0.lock()
            {
                g.push(cwd);
            }
        }
    }
    let git_changed_cwds = Arc::new(Mutex::new(Vec::<String>::new()));
    core.subscribe(Arc::new(GitChangedRecorder(Arc::clone(&git_changed_cwds))));

    // 1. R17-P1-2: Root `/tmp/wt` stages `pkg/f` while sibling `/tmp/wt/pkg` has confirmed
    //    `f/U` (`+working-sub`), trailing-space `/tmp/wt ` has confirmed `f/U`, and nested
    //    sub-repo `/tmp/wt/nested` (with its own `repo_prefix: Some("")`) has confirmed `f/U`.
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/wt/nested".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/wt/pkg", Some("f"), false);
    let (req_sub_f, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/tmp/wt ", Some("f"), false);
    let (req_spaced_f, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/tmp/wt/nested", Some("f"), false);
    let (req_nested_f, _, _, _) = recv_git_diff_request(&core, &mut rx);

    for (rid, c, body, r_root, r_prefix) in [
        (
            req_sub_f,
            "/tmp/wt/pkg",
            "diff --git a/pkg/f b/pkg/f\n+working-sub\n",
            Some("/tmp/wt".to_string()),
            Some("pkg".to_string()),
        ),
        (
            req_spaced_f,
            "/tmp/wt ",
            "diff --git a/f b/f\n+spaced-repo\n",
            Some("/tmp/wt ".to_string()),
            Some(String::new()),
        ),
        (
            req_nested_f,
            "/tmp/wt/nested",
            "diff --git a/f b/f\n+nested-repo\n",
            Some("/tmp/wt/nested".to_string()),
            Some(String::new()),
        ),
    ] {
        core.handle_inbound_wire(
            &host_id,
            WireMessage::GitDiffResponse {
                request_id: rid,
                cwd: c.into(),
                path: Some("f".into()),
                unified_diff: body.into(),
                repo_root: r_root,
                repo_prefix: r_prefix,
            },
        );
        // R22-P1-1: cold cwds (`/tmp/wt/pkg`, `/tmp/wt `) auto-dispatch 1 GetGitStatus;
        // `/tmp/wt/nested` already has status so emits 0.
        if c != "/tmp/wt/nested" {
            match core.runtime.block_on(async {
                tokio::time::timeout(Duration::from_secs(2), rx.recv())
                    .await
                    .expect("wire timeout")
                    .expect("wire closed")
            }) {
                crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
                    assert_eq!(cwd, c);
                }
                other => panic!("expected auto GetGitStatus for cold {c}, got {other:?}"),
            }
        }
    }
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/wt/pkg", Some("f"), false)
            .diff_revision
            > 0
    );
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/wt ", Some("f"), false)
            .diff_revision
            > 0
    );
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/wt/nested", Some("f"), false)
            .diff_revision
            > 0
    );

    // Also place an in-flight `g/U` in `/tmp/wt/pkg` while `pkg/g` remains unstaged.
    core.fetch_git_diff(&host_id, "/tmp/wt/pkg", Some("g"), false);
    let (req_sub_g_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/wt".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["pkg/f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/wt".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "pkg/f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );

    // Subdir `/tmp/wt/pkg` `f/U` MUST be evicted immediately & receive updated status with
    // `repo_prefix == Some("pkg")` plus a `GitChanged` notification!
    let sub_f_after = core.git_review_for_mode(&host_id, "/tmp/wt/pkg", Some("f"), false);
    assert_eq!(sub_f_after.diff_revision, 0);
    assert!(sub_f_after.diff_files.is_empty());
    assert!(sub_f_after.raw_diff.is_empty());
    let sub_status = sub_f_after.status.expect("sibling status synced");
    assert_eq!(sub_status.cwd, "/tmp/wt/pkg");
    assert_eq!(sub_status.repo_prefix.as_deref(), Some("pkg"));

    let notified = git_changed_cwds.lock().expect("lock").clone();
    assert!(notified.iter().any(|c| c == "/tmp/wt"));
    assert!(
        notified.iter().any(|c| c == "/tmp/wt/pkg"),
        "root mutation must notify sibling subdir `/tmp/wt/pkg`: {notified:?}"
    );
    assert!(!notified.iter().any(|c| c == "/tmp/wt "));
    assert!(!notified.iter().any(|c| c == "/tmp/wt/nested"));

    // Distinct repos (`/tmp/wt ` and nested `/tmp/wt/nested`) remain 100% isolated!
    let spaced_after = core.git_review_for_mode(&host_id, "/tmp/wt ", Some("f"), false);
    assert!(spaced_after.diff_revision > 0);
    assert!(spaced_after.raw_diff.contains("+spaced-repo"));
    let nested_after = core.git_review_for_mode(&host_id, "/tmp/wt/nested", Some("f"), false);
    assert!(nested_after.diff_revision > 0);
    assert!(nested_after.raw_diff.contains("+nested-repo"));

    // Subdir in-flight `g/U` was invalidated & re-dispatched with a NEW UUID; coalesced
    // post-mutation `GetGitStatus` frames for `/tmp/wt` / `/tmp/wt/pkg` may be enqueued in
    // arbitrary HashMap order relative to `GetGitDiff`.
    let mut re_dispatched_diff = None;
    while re_dispatched_diff.is_none() {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout waiting for post-mutation git diff")
                .expect("wire closed")
        });
        match frame {
            crate::OutboundPayload::Wire(WireMessage::GetGitDiff {
                request_id,
                cwd,
                path,
                staged,
            }) => {
                re_dispatched_diff = Some((request_id, cwd, path, staged));
            }
            crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
                assert!(cwd == "/tmp/wt" || cwd == "/tmp/wt/pkg");
            }
            other => panic!("unexpected wire after root mutation in round17: {other:?}"),
        }
    }
    let (req_sub_g_post, cwd_sub_g, path_sub_g, staged_sub_g) =
        re_dispatched_diff.expect("re-dispatched GetGitDiff");
    assert_ne!(req_sub_g_post, req_sub_g_pre);
    assert_eq!(cwd_sub_g, "/tmp/wt/pkg");
    assert_eq!(path_sub_g.as_deref(), Some("g"));
    assert!(!staged_sub_g);
    let recv_round17_git_diff = |rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>| loop {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("wire")
        });
        match frame {
            crate::OutboundPayload::Wire(WireMessage::GetGitDiff {
                request_id,
                cwd,
                path,
                staged,
            }) => return (request_id, cwd, path, staged),
            crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. })
                if cwd == "/tmp/wt" || cwd == "/tmp/wt/pkg" => {}
            other => panic!("expected WireMessage::GetGitDiff, got {other:?}"),
        }
    };
    while let Ok(frame) = rx.try_recv() {
        match frame {
            crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
                assert!(cwd == "/tmp/wt" || cwd == "/tmp/wt/pkg");
            }
            other => panic!("unexpected extra wire in round17: {other:?}"),
        }
    }

    // 2. R17-P1-4: Untracked directory summary (`bucket/`) MUST NOT preserve a stale confirmed
    //    body for deleted `bucket/removed.txt` after a mutation!
    core.fetch_git_diff(
        &host_id,
        "/tmp/bucket_repo",
        Some("bucket/removed.txt"),
        false,
    );
    let (req_bucket, _, _, _) = recv_round17_git_diff(&mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_bucket,
            cwd: "/tmp/bucket_repo".into(),
            path: Some("bucket/removed.txt".into()),
            unified_diff: "--- /dev/null\n+++ b/bucket/removed.txt\n+obsolete-body\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert!(
        core.git_review_for_mode(
            &host_id,
            "/tmp/bucket_repo",
            Some("bucket/removed.txt"),
            false
        )
        .diff_revision
            > 0
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/bucket_repo".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/bucket_repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "bucket/".into(),
                        status: "??".into(),
                        staged: false,
                        untracked: true,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    let removed_after = core.git_review_for_mode(
        &host_id,
        "/tmp/bucket_repo",
        Some("bucket/removed.txt"),
        false,
    );
    assert_eq!(
        removed_after.diff_revision, 0,
        "R17-P1-4: deleted untracked child MUST be evicted even when `bucket/` summary remains"
    );
    assert!(removed_after.diff_files.is_empty());
    assert!(removed_after.raw_diff.is_empty());

    // 3. R17-P1-5: Legacy daemon omitting `repo_prefix` (`None`) on subdir `/tmp/legacy/pkg`
    //    conservatively re-dispatches in-flight `g/U` when any unstaged file exists, drops old
    //    UUID, and emits 0 re-dispatches when clean or staged-only!
    core.fetch_git_diff(&host_id, "/tmp/legacy/pkg", Some("g"), false);
    let (req_leg_pre, _, _, _) = recv_round17_git_diff(&mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/legacy/pkg".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/legacy/pkg".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "pkg/f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: None,
                repo_root: None,
            })),
        },
    );
    let (req_leg_post, cwd_leg, path_leg, staged_leg) = recv_round17_git_diff(&mut rx);
    assert_ne!(req_leg_post, req_leg_pre);
    assert_eq!(cwd_leg, "/tmp/legacy/pkg");
    assert_eq!(path_leg.as_deref(), Some("g"));
    assert!(!staged_leg);
    // Old UUID dropped, new UUID confirmed:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_leg_pre,
            cwd: "/tmp/legacy/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+stale-legacy\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/tmp/legacy/pkg", Some("g"), false)
            .diff_revision,
        0
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_leg_post,
            cwd: "/tmp/legacy/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+g-working\n".into(),
            repo_root: None,
            repo_prefix: None,
        },
    );
    let leg_after = core.git_review_for_mode(&host_id, "/tmp/legacy/pkg", Some("g"), false);
    assert!(leg_after.diff_revision > 0);
    assert!(leg_after.raw_diff.contains("+g-working"));

    // Negative control for legacy daemon (`repo_prefix: None`): staged-only status emits 0
    // re-dispatches for an in-flight unstaged request!
    core.fetch_git_diff(&host_id, "/tmp/legacy_staged/pkg", Some("g"), false);
    let (_req_leg_s_pre, _, _, _) = recv_round17_git_diff(&mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/legacy_staged/pkg".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/legacy_staged/pkg".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "pkg/f".into(),
                    status: "A".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: None,
                repo_root: None,
            })),
        },
    );
    while let Ok(frame) = rx.try_recv() {
        match frame {
            crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. })
                if cwd == "/tmp/wt" || cwd == "/tmp/wt/pkg" => {}
            other => panic!(
                "legacy daemon with staged-only status must emit 0 re-dispatches for unstaged requests, got {other:?}"
            ),
        }
    }
}

#[test]
fn round18_authoritative_repo_root_isolates_cold_nested_repo_syncs_symlinks_and_redispatches_whole_repo_none()
 {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    struct GitChangedRecorder(Arc<Mutex<Vec<String>>>);
    impl CoreEventSubscriber for GitChangedRecorder {
        fn on_notification(&self, event: CoreNotification) {
            if let CoreNotification::GitChanged { cwd, .. } = event
                && let Ok(mut g) = self.0.lock()
            {
                g.push(cwd);
            }
        }
    }
    let git_changed_cwds = Arc::new(Mutex::new(Vec::<String>::new()));
    core.subscribe(Arc::new(GitChangedRecorder(Arc::clone(&git_changed_cwds))));

    // 1. R18-P1-1: Independent nested repo `/outer/vendor` receives its `GitDiffResponse`
    //    (`+independent-body`) BEFORE its first `GitStatusResponse`. Outer `/outer` then
    //    stages `f`. Outer MUST NOT clear `/outer/vendor`, copy outer status to it, or notify it!
    core.fetch_git_diff(&host_id, "/outer/vendor", Some("f"), false);
    let (req_vendor, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_vendor,
            cwd: "/outer/vendor".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+independent-body\n".into(),
            repo_root: Some("/private/outer/vendor".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // R22-P1-1: first cold diff on `/outer/vendor` auto-dispatches 1 GetGitStatus.
    match core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("wire timeout")
            .expect("wire closed")
    }) {
        crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
            assert_eq!(cwd, "/outer/vendor");
        }
        other => panic!("expected auto GetGitStatus for /outer/vendor, got {other:?}"),
    }
    let vendor_pre = core.git_review_for_mode(&host_id, "/outer/vendor", Some("f"), false);
    assert!(vendor_pre.diff_revision > 0);
    assert!(vendor_pre.raw_diff.contains("+independent-body"));

    // Also start TWO completely cold-start in-flight diffs (neither status nor diff arrived yet):
    // (a) independent `/outer/vendor2` (`f/U`)
    // (b) same-worktree cold subdir `/outer/cold_pkg` (`g/U`)
    core.fetch_git_diff(&host_id, "/outer/vendor2", Some("f"), false);
    let (req_vendor2_cold, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/outer/cold_pkg", Some("g"), false);
    let (req_cold_pkg_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/outer".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/outer".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "cold_pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/outer".into()),
            })),
        },
    );
    let notified_after_outer = git_changed_cwds.lock().expect("lock").clone();
    assert_eq!(notified_after_outer, vec!["/outer".to_string()]);
    let vendor_after = core.git_review_for_mode(&host_id, "/outer/vendor", Some("f"), false);
    assert_eq!(vendor_after.diff_revision, vendor_pre.diff_revision);
    assert!(vendor_after.raw_diff.contains("+independent-body"));
    assert!(
        vendor_after.status.is_none(),
        "outer status must NEVER be copied onto independent nested vendor repo"
    );

    // Cold independent `/outer/vendor2` reply arrives -> accepted cleanly because its
    // authoritative `repo_root` has no mutation watermark!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_vendor2_cold,
            cwd: "/outer/vendor2".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+vendor2-independent\n".into(),
            repo_root: Some("/private/outer/vendor2".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // R22-P1-1: first cold diff on `/outer/vendor2` auto-dispatches 1 GetGitStatus.
    match core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("wire timeout")
            .expect("wire closed")
    }) {
        crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
            assert_eq!(cwd, "/outer/vendor2");
        }
        other => panic!("expected auto GetGitStatus for /outer/vendor2, got {other:?}"),
    }
    let v2_after = core.git_review_for_mode(&host_id, "/outer/vendor2", Some("f"), false);
    assert!(v2_after.diff_revision > 0);
    assert!(v2_after.raw_diff.contains("+vendor2-independent"));

    // Cold same-worktree `/outer/cold_pkg` stale pre-mutation reply arrives -> rejected by
    // `latest_mutation_watermark_by_repo_root["/private/outer"]` and re-dispatched ONCE!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_cold_pkg_pre,
            cwd: "/outer/cold_pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/cold_pkg/g b/cold_pkg/g\n+stale-cold-pkg\n".into(),
            repo_root: Some("/private/outer".into()),
            repo_prefix: Some("cold_pkg".into()),
        },
    );
    let cold_pkg_rejected = core.git_review_for_mode(&host_id, "/outer/cold_pkg", Some("g"), false);
    assert_eq!(cold_pkg_rejected.diff_revision, 0);
    assert!(cold_pkg_rejected.diff_in_flight);
    let (req_cold_pkg_post, cwd_cp, path_cp, staged_cp) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_cold_pkg_post, req_cold_pkg_pre);
    assert_eq!(cwd_cp, "/outer/cold_pkg");
    assert_eq!(path_cp.as_deref(), Some("g"));
    assert!(!staged_cp);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_cold_pkg_post,
            cwd: "/outer/cold_pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/cold_pkg/g b/cold_pkg/g\n+fresh-cold-pkg\n".into(),
            repo_root: Some("/private/outer".into()),
            repo_prefix: Some("cold_pkg".into()),
        },
    );
    let cold_pkg_confirmed =
        core.git_review_for_mode(&host_id, "/outer/cold_pkg", Some("g"), false);
    assert!(cold_pkg_confirmed.diff_revision > 0);
    assert!(!cold_pkg_confirmed.diff_in_flight);
    assert!(cold_pkg_confirmed.raw_diff.contains("+fresh-cold-pkg"));

    // 2. R18-P1-2: Real dir `/real/repo` and POSIX directory symlink `/alias/link_repo` both
    //    report `repo_prefix = ""` and identical authoritative `repo_root = "/private/real/repo"`.
    //    Staging `f` via `/real/repo` MUST evict `/alias/link_repo` `f/U`, sync its status
    //    preserving `cwd = "/alias/link_repo"` and `repo_prefix = ""`, and notify it, while
    //    leaving trailing-space sibling `/real/repo ` untouched!
    for (c, root) in [
        ("/real/repo", "/private/real/repo"),
        ("/alias/link_repo", "/private/real/repo"),
        ("/real/repo ", "/private/real/repo "),
    ] {
        core.handle_inbound_wire(
            &host_id,
            WireMessage::GitStatusResponse {
                request_id: Uuid::new_v4(),
                status: Box::new(GitStatusSnapshot {
                    cwd: c.into(),
                    is_git_repo: true,
                    branch: Some("main".into()),
                    upstream: None,
                    ahead: 0,
                    behind: 0,
                    files: vec![orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    }],
                    nested_git_repos: vec![],
                    repo_prefix: Some(String::new()),
                    repo_root: Some(root.into()),
                }),
            },
        );
        core.fetch_git_diff(&host_id, c, Some("f"), false);
        let (rid, _, _, _) = recv_git_diff_request(&core, &mut rx);
        core.handle_inbound_wire(
            &host_id,
            WireMessage::GitDiffResponse {
                request_id: rid,
                cwd: c.into(),
                path: Some("f".into()),
                unified_diff: format!("diff --git a/f b/f\n+body-{c}\n"),
                repo_root: Some(root.into()),
                repo_prefix: Some(String::new()),
            },
        );
    }

    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/real/repo".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/real/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/real/repo".into()),
            })),
        },
    );
    let link_after = core.git_review_for_mode(&host_id, "/alias/link_repo", Some("f"), false);
    assert_eq!(link_after.diff_revision, 0);
    assert!(link_after.diff_files.is_empty());
    let link_status = link_after.status.expect("symlink status synced");
    assert_eq!(link_status.cwd, "/alias/link_repo");
    assert_eq!(link_status.repo_prefix.as_deref(), Some(""));
    assert_eq!(link_status.repo_root.as_deref(), Some("/private/real/repo"));
    let alias_notified = git_changed_cwds.lock().expect("lock").clone();
    assert!(alias_notified.iter().any(|c| c == "/real/repo"));
    assert!(alias_notified.iter().any(|c| c == "/alias/link_repo"));
    assert!(!alias_notified.iter().any(|c| c == "/real/repo "));
    let spaced_still_ok = core.git_review_for_mode(&host_id, "/real/repo ", Some("f"), false);
    assert!(spaced_still_ok.diff_revision > 0);
    assert!(spaced_still_ok.raw_diff.contains("+body-/real/repo "));

    // 3. R18-P1-3 + R18-N1: Root `/wtree` stages `f` while subdir `/wtree/pkg` has an in-flight
    //    whole-repo `path: None, staged: false` request AND `/wtree` has a confirmed `f/S` with
    //    an in-flight `f/S` refresh! Assert BOTH `("/wtree/pkg", None, U)` AND `("/wtree", Some("f"), S)`
    //    are re-dispatched ONCE each with `diff_in_flight == true`, old UUIDs dropped, and
    //    fresh replies confirm cleanly!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/wtree/pkg".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "pkg/g".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some("pkg".into()),
                repo_root: Some("/private/wtree".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/wtree", Some("f"), true);
    let (req_fs_init, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_fs_init,
            cwd: "/wtree".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+index-only\n".into(),
            repo_root: Some("/private/wtree".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // R22-P1-1: cold `/wtree` auto-dispatches 1 GetGitStatus on first diff; deliver it before
    // the subsequent root mutation so `/wtree` has a baseline status.
    let req_wtree_st = match core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("wire timeout")
            .expect("wire closed")
    }) {
        crate::OutboundPayload::Wire(WireMessage::GetGitStatus { request_id, cwd }) => {
            assert_eq!(cwd, "/wtree");
            request_id
        }
        other => panic!("expected auto GetGitStatus for cold /wtree, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_wtree_st,
            status: Box::new(GitStatusSnapshot {
                cwd: "/wtree".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "A".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/wtree".into()),
            }),
        },
    );
    // Launch in-flight whole-repo `None/U` in `/wtree/pkg` AND in-flight refresh `f/S` in `/wtree`
    core.fetch_git_diff(&host_id, "/wtree/pkg", None, false);
    let (req_pkg_none_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/wtree", Some("f"), true);
    let (req_fs_refresh_pre, _, _, _) = recv_git_diff_request(&core, &mut rx);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/wtree".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/wtree".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "A".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/wtree".into()),
            })),
        },
    );

    let mut redispatched_slots = HashMap::new();
    for _ in 0..2 {
        let (rid, c, p, s) = recv_git_diff_request(&core, &mut rx);
        redispatched_slots.insert((c, p, s), rid);
    }
    assert!(
        rx.try_recv().is_err(),
        "must re-dispatch strictly once per invalidated slot"
    );
    let req_pkg_none_post = *redispatched_slots
        .get(&("/wtree/pkg".to_string(), None, false))
        .expect("R18-P1-3: subdir whole-repo None/U must be re-dispatched");
    let req_fs_post = *redispatched_slots
        .get(&("/wtree".to_string(), Some("f".to_string()), true))
        .expect("R18-N1: in-flight f/S must be re-dispatched once");
    assert_ne!(req_pkg_none_post, req_pkg_none_pre);
    assert_ne!(req_fs_post, req_fs_refresh_pre);

    // Both slots report `diff_revision == 0` AND `diff_in_flight == true` immediately!
    let pkg_none_view = core.git_review_for_mode(&host_id, "/wtree/pkg", None, false);
    assert_eq!(pkg_none_view.diff_revision, 0);
    assert!(pkg_none_view.diff_in_flight);
    let fs_view = core.git_review_for_mode(&host_id, "/wtree", Some("f"), true);
    assert_eq!(fs_view.diff_revision, 0);
    assert!(fs_view.diff_in_flight);

    // Pre-mutation whole-repo reply dropped; post-mutation reply confirms `+g-working`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_pkg_none_pre,
            cwd: "/wtree/pkg".into(),
            path: None,
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+stale-whole-repo\n".into(),
            repo_root: Some("/private/wtree".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/wtree/pkg", None, false)
            .diff_revision,
        0
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_pkg_none_post,
            cwd: "/wtree/pkg".into(),
            path: None,
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+g-working\n".into(),
            repo_root: Some("/private/wtree".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    let pkg_none_confirmed = core.git_review_for_mode(&host_id, "/wtree/pkg", None, false);
    assert!(pkg_none_confirmed.diff_revision > 0);
    assert!(!pkg_none_confirmed.diff_in_flight);
    assert!(pkg_none_confirmed.raw_diff.contains("+g-working"));
}

#[test]
fn round19_repo_root_rebind_stale_identity_guard_status_seq_rpc_error_and_double_cold_reply() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    struct GitChangedRecorder(Arc<Mutex<Vec<String>>>);
    impl CoreEventSubscriber for GitChangedRecorder {
        fn on_notification(&self, event: CoreNotification) {
            if let CoreNotification::GitChanged { cwd, .. } = event
                && let Ok(mut g) = self.0.lock()
            {
                g.push(cwd);
            }
        }
    }
    let git_changed_cwds = Arc::new(Mutex::new(Vec::<String>::new()));
    core.subscribe(Arc::new(GitChangedRecorder(Arc::clone(&git_changed_cwds))));

    // 1. R19-P1-1: Same `cwd` (`/tmp/rebind_link`) changes physical `repo_root` from A -> B.
    //    First confirm `f/U = +worktree-only` under A; an ordinary same-root status refresh
    //    for A MUST retain the confirmed diff cache, whereas a `GitStatusResponse` with
    //    `repo_root = B` MUST immediately evict A's cached diff (`diff_revision == 0`), drain
    //    any old in-flight UUIDs, update the root mapping to B, and emit `GitChanged`.
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/rebind_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/repo_a".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/rebind_link", Some("f"), false);
    let (req_a1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_a1,
            cwd: "/tmp/rebind_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+worktree-only\n".into(),
            repo_root: Some("/private/repo_a".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let rev_a = core
        .git_review_for_mode(&host_id, "/tmp/rebind_link", Some("f"), false)
        .diff_revision;
    assert!(rev_a > 0);

    // Same physical root refresh (`repo_root == A`): confirmed cache stays intact!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/rebind_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/repo_a".into()),
            }),
        },
    );
    let still_a = core.git_review_for_mode(&host_id, "/tmp/rebind_link", Some("f"), false);
    assert_eq!(
        still_a.diff_revision, rev_a,
        "fixed-target same-root status refresh must preserve confirmed diff cache"
    );
    assert!(still_a.raw_diff.contains("+worktree-only"));

    // Now repoint `/tmp/rebind_link` to repo B (`repo_root = /private/repo_b`):
    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/rebind_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/repo_b".into()),
            }),
        },
    );
    let after_rebind = core.git_review_for_mode(&host_id, "/tmp/rebind_link", Some("f"), false);
    assert_eq!(
        after_rebind.diff_revision, 0,
        "R19-P1-1: switching physical repo_root MUST immediately evict old repo A diff"
    );
    assert!(after_rebind.raw_diff.is_empty());
    assert_eq!(
        after_rebind
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/repo_b")
    );
    assert!(
        git_changed_cwds
            .lock()
            .expect("lock")
            .iter()
            .any(|c| c == "/tmp/rebind_link")
    );

    // 2. R19-P1-2: Late/expired diff reply from Repo A (`req_a_old`, carrying `repo_root = A`)
    //    arriving AFTER symlink switched to Repo B and refreshed (`+second-working`) MUST NOT
    //    overwrite `git_repo_root_by_cwd`, so a subsequent Stage on B's real path STILL
    //    notifies and evicts `/tmp/stale_id_link`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/stale_id_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/stale_a".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/stale_id_link", Some("f"), false);
    let (req_a_old, _, _, _) = recv_git_diff_request(&core, &mut rx);

    // Switch link to B (`repo_root = /private/stale_b`); the drained in-flight `f/U` is
    // re-dispatched under a fresh UUID (`req_b_fresh`)!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/stale_id_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/stale_b".into()),
            }),
        },
    );
    let (req_b_fresh, _, _, _) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_b_fresh, req_a_old);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_b_fresh,
            cwd: "/tmp/stale_id_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/stale_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // Also test a SECOND stale-identity path where a cold link dispatched `req_cold_a` BEFORE
    // any status arrived, then switched to B, received B's status & confirmed B's diff, and
    // THEN received `req_cold_a` (still present in pending if not drained, or dropped by seq):
    core.fetch_git_diff(&host_id, "/tmp/cold_switch_link", Some("f"), false);
    let (req_cold_a, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/cold_switch_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/stale_b".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/cold_switch_link", Some("f"), false);
    let (req_cold_b, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_cold_b,
            cwd: "/tmp/cold_switch_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/stale_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // Deliver BOTH stale Repo A replies now!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_a_old,
            cwd: "/tmp/stale_id_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+stale-a\n".into(),
            repo_root: Some("/private/stale_a".into()),
            repo_prefix: Some(String::new()),
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_cold_a,
            cwd: "/tmp/cold_switch_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+stale-cold-a\n".into(),
            repo_root: Some("/private/stale_a".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // Stage `f` on Repo B's real path -> BOTH links MUST still map to `/private/stale_b`,
    // be notified, and have `f/U` evicted to `diff_revision == 0`!
    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/real/stale_b".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/real/stale_b".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/stale_b".into()),
            })),
        },
    );
    let stale_notified = git_changed_cwds.lock().expect("lock").clone();
    assert!(stale_notified.iter().any(|c| c == "/tmp/stale_id_link"));
    assert!(stale_notified.iter().any(|c| c == "/tmp/cold_switch_link"));
    assert_eq!(
        core.git_review_for_mode(&host_id, "/tmp/stale_id_link", Some("f"), false)
            .diff_revision,
        0
    );
    assert_eq!(
        core.git_review_for_mode(&host_id, "/tmp/cold_switch_link", Some("f"), false)
            .diff_revision,
        0
    );

    // 3. R19-P1-3: Late cold `GitDiffResponse` MUST NOT roll back a newer `GitStatusResponse`
    //    already delivered for `/tmp/r19_seq/pkg`!
    core.fetch_git_diff(&host_id, "/tmp/r19_seq/pkg", Some("g"), false);
    let (req_seq_cold, _, _, _) = recv_git_diff_request(&core, &mut rx);
    // Root stages unrelated `f` while `pkg/g` is still unstaged in the mutation snapshot:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/r19_seq".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r19_seq".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r19_seq".into()),
            })),
        },
    );
    // Subsequently, real `git add -- pkg/g` completes and a NEWER `GitStatusResponse` arrives
    // for `/tmp/r19_seq/pkg` showing `pkg/g` is now ONLY `staged: true`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r19_seq/pkg".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some("pkg".into()),
                repo_root: Some("/private/r19_seq".into()),
            }),
        },
    );
    // Now the late cold `req_seq_cold` arrives: body rejected by watermark, status MUST NOT
    // roll back to unstaged, and exact U re-dispatch MUST be 0!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_seq_cold,
            cwd: "/tmp/r19_seq/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+stale-g\n".into(),
            repo_root: Some("/private/r19_seq".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    assert!(
        rx.try_recv().is_err(),
        "R19-P1-3: newer staged-only status MUST suppress unstaged re-dispatch (0 fetches)"
    );
    let seq_after = core.git_review_for_mode(&host_id, "/tmp/r19_seq/pkg", Some("g"), false);
    assert_eq!(seq_after.diff_revision, 0);
    assert!(!seq_after.diff_in_flight);
    let pkg_g_entries: Vec<bool> = seq_after
        .status
        .expect("status present")
        .files
        .into_iter()
        .filter(|e| e.path == "pkg/g")
        .map(|e| e.staged)
        .collect();
    assert_eq!(
        pkg_g_entries,
        vec![true],
        "R19-P1-3: late cold diff MUST NEVER roll back newer GitStatusResponse to unstaged"
    );

    // 4. R19-P1-4: `WireMessage::RpcError` for a `GetGitDiff` UUID MUST remove that pending
    //    request so `diff_in_flight` becomes `false` and notify `cwd`, while preserving any
    //    newer live UUID on the same slot!
    core.fetch_git_diff(&host_id, "/tmp/r19_err", Some("f"), false);
    let (req_err1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/r19_err", Some("f"), false)
            .diff_in_flight
    );
    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_err1),
            code: "git_diff_error".into(),
            message: "No such file or directory (os error 2)".into(),
        },
    );
    assert!(
        !core
            .git_review_for_mode(&host_id, "/tmp/r19_err", Some("f"), false)
            .diff_in_flight,
        "R19-P1-4: RpcError MUST settle diff_in_flight to false"
    );
    assert!(
        git_changed_cwds
            .lock()
            .expect("lock")
            .iter()
            .any(|c| c == "/tmp/r19_err")
    );

    // Overlapping old + new UUID on the same slot: RpcError on old UUID MUST keep
    // `diff_in_flight == true` for the newer UUID!
    core.fetch_git_diff(&host_id, "/tmp/r19_err", Some("f"), false);
    let (req_err_old, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/tmp/r19_err", Some("f"), false);
    let (req_err_new, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_err_old),
            code: "git_diff_error".into(),
            message: "stale error".into(),
        },
    );
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/r19_err", Some("f"), false)
            .diff_in_flight,
        "RpcError for superseded UUID must preserve newer live UUID's diff_in_flight"
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_err_new,
            cwd: "/tmp/r19_err".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+worktree-only\n".into(),
            repo_root: Some("/private/r19_err".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // R22-P1-1: first cold diff on `/tmp/r19_err` auto-dispatches 1 GetGitStatus.
    match core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .expect("wire timeout")
            .expect("wire closed")
    }) {
        crate::OutboundPayload::Wire(WireMessage::GetGitStatus { cwd, .. }) => {
            assert_eq!(cwd, "/tmp/r19_err");
        }
        other => panic!("expected auto GetGitStatus for /tmp/r19_err, got {other:?}"),
    }
    let err_recovered = core.git_review_for_mode(&host_id, "/tmp/r19_err", Some("f"), false);
    assert!(err_recovered.diff_revision > 0);
    assert!(!err_recovered.diff_in_flight);
    assert!(err_recovered.raw_diff.contains("+worktree-only"));

    // 5. R19-N1: Two cold pre-mutation requests (`req_c1`, `req_c2`) for `/tmp/r19_n1/pkg` `g/U`.
    //    `req_c2` arrives first -> triggers ONE recovery `req_c3` -> `req_c3` confirms
    //    `+fresh-g` (`source_req_seq >= watermark`). Then `req_c1` arrives -> MUST emit 0
    //    extra re-dispatches and keep `+fresh-g` and `diff_in_flight == false` intact!
    core.fetch_git_diff(&host_id, "/tmp/r19_n1/pkg", Some("g"), false);
    let (req_c1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/tmp/r19_n1/pkg", Some("g"), false);
    let (req_c2, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/tmp/r19_n1".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r19_n1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "pkg/g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r19_n1".into()),
            })),
        },
    );
    // `req_c2` arrives -> rejected & dispatches recovery `req_c3`:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_c2,
            cwd: "/tmp/r19_n1/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+stale-c2\n".into(),
            repo_root: Some("/private/r19_n1".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    let (req_c3, _, _, _) = recv_git_diff_request(&core, &mut rx);
    assert_ne!(req_c3, req_c1);
    assert_ne!(req_c3, req_c2);
    // `req_c3` confirms `+fresh-g`:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_c3,
            cwd: "/tmp/r19_n1/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+fresh-g\n".into(),
            repo_root: Some("/private/r19_n1".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    let rev_fresh = core
        .git_review_for_mode(&host_id, "/tmp/r19_n1/pkg", Some("g"), false)
        .diff_revision;
    assert!(rev_fresh > 0);
    // Now the OTHER cold pre-mutation reply `req_c1` arrives -> 0 extra re-dispatches!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_c1,
            cwd: "/tmp/r19_n1/pkg".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/pkg/g b/pkg/g\n+stale-c1\n".into(),
            repo_root: Some("/private/r19_n1".into()),
            repo_prefix: Some("pkg".into()),
        },
    );
    assert!(
        rx.try_recv().is_err(),
        "R19-N1: second cold pre-mutation reply MUST emit 0 extra re-dispatches after recovery"
    );
    let after_c1 = core.git_review_for_mode(&host_id, "/tmp/r19_n1/pkg", Some("g"), false);
    assert_eq!(after_c1.diff_revision, rev_fresh);
    assert!(!after_c1.diff_in_flight);
    assert!(after_c1.raw_diff.contains("+fresh-g"));
}

#[test]
fn round20_status_dispatch_order_subdir_prefix_rebind_origin_mutation_and_review_meta() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    struct GitChangedRecorder(Arc<Mutex<Vec<String>>>);
    impl CoreEventSubscriber for GitChangedRecorder {
        fn on_notification(&self, event: CoreNotification) {
            if let CoreNotification::GitChanged { cwd, .. } = event
                && let Ok(mut g) = self.0.lock()
            {
                g.push(cwd);
            }
        }
    }
    let git_changed_cwds = Arc::new(Mutex::new(Vec::<String>::new()));
    core.subscribe(Arc::new(GitChangedRecorder(Arc::clone(&git_changed_cwds))));

    let recv_wire = |core: &OrbitAppCore,
                     rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>|
     -> WireMessage {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("wire")
        });
        match frame {
            crate::OutboundPayload::Wire(msg) => msg,
            other => panic!("unexpected outbound payload: {other:?}"),
        }
    };

    // 1. R20-P1-1: Already-cleared (`diff_revision == 0`) link in Repo A switches to dirty
    //    Repo B -> `cwd_identity_epoch` increments (`0 -> 1`) and `status_revision` advances.
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_p1_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_a".into()),
            }),
        },
    );
    let before_rebind = core.git_review_for_mode(&host_id, "/tmp/r20_p1_1", Some("f"), false);
    assert_eq!(before_rebind.diff_revision, 0);
    assert_eq!(before_rebind.cwd_identity_epoch, 0);
    let status_rev_a = before_rebind.status_revision;
    assert!(status_rev_a > 0);

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_p1_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_b".into()),
            }),
        },
    );
    let after_rebind = core.git_review_for_mode(&host_id, "/tmp/r20_p1_1", Some("f"), false);
    assert_eq!(after_rebind.cwd_identity_epoch, 1);
    assert!(after_rebind.status_revision > status_rev_a);
    assert_eq!(
        after_rebind
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/r20_b")
    );

    // 2. R20-P1-2: Same physical worktree (`repo_root == "/private/mono"`), link switches from
    //    `repo_prefix: "one"` (confirmed `+one-working`) to `repo_prefix: "two"`.
    //    Must increment `cwd_identity_epoch`, evict `+one-working`, drop stale `one` diff
    //    without reverting prefix, and accept fresh `two` diff!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_sub_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "one/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "two/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some("one".into()),
                repo_root: Some("/private/mono".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/r20_sub_link", Some("f"), false);
    let (req_one, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_one,
            cwd: "/tmp/r20_sub_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/one/f b/one/f\n+one-working\n".into(),
            repo_root: Some("/private/mono".into()),
            repo_prefix: Some("one".into()),
        },
    );
    let one_confirmed = core.git_review_for_mode(&host_id, "/tmp/r20_sub_link", Some("f"), false);
    assert!(one_confirmed.diff_revision > 0);
    assert!(one_confirmed.raw_diff.contains("+one-working"));
    assert_eq!(one_confirmed.cwd_identity_epoch, 0);

    // Same-root same-prefix refresh keeps cache & epoch intact:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_sub_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "one/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "two/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some("one".into()),
                repo_root: Some("/private/mono".into()),
            }),
        },
    );
    let still_one = core.git_review_for_mode(&host_id, "/tmp/r20_sub_link", Some("f"), false);
    assert_eq!(still_one.diff_revision, one_confirmed.diff_revision);
    assert_eq!(still_one.cwd_identity_epoch, 0);

    // Switch link within same repo from `one` -> `two`:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_sub_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "one/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "two/f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some("two".into()),
                repo_root: Some("/private/mono".into()),
            }),
        },
    );
    let switched_two = core.git_review_for_mode(&host_id, "/tmp/r20_sub_link", Some("f"), false);
    assert_eq!(
        switched_two.diff_revision, 0,
        "R20-P1-2: same-repo subdir prefix switch one->two MUST evict old cached diff"
    );
    assert_eq!(switched_two.cwd_identity_epoch, 1);
    assert!(switched_two.raw_diff.is_empty());

    // 3. R20-P1-3: Two real `fetch_git_status` calls arrive out of order (second first, first
    //    second) -> first MUST be dropped with ZERO rollback, ZERO status_revision bump, and
    //    ZERO GitChanged notification!
    core.fetch_git_status(&host_id, "/tmp/r20_status_order");
    let req_st1 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_status(&host_id, "/tmp/r20_status_order");
    let req_st2 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };

    // Deliver newer `req_st2` (staged-only `[true]`) FIRST:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_st2,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_status_order".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_order".into()),
            }),
        },
    );
    let rev_after_st2 = core
        .git_review_for_mode(&host_id, "/tmp/r20_status_order", Some("f"), false)
        .status_revision;
    assert!(rev_after_st2 > 0);

    // Now deliver stale earlier `req_st1` (`[true, false]`) SECOND:
    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_st1,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_status_order".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_order".into()),
            }),
        },
    );
    let after_stale_st1 =
        core.git_review_for_mode(&host_id, "/tmp/r20_status_order", Some("f"), false);
    let f_staged_flags: Vec<bool> = after_stale_st1
        .status
        .expect("status present")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(
        f_staged_flags,
        vec![true],
        "R20-P1-3: out-of-order older GitStatusResponse MUST NOT roll back newer status"
    );
    assert_eq!(after_stale_st1.status_revision, rev_after_st2);
    assert!(
        git_changed_cwds.lock().expect("lock").is_empty(),
        "dropped out-of-order GitStatusResponse must emit 0 GitChanged notifications"
    );

    // 4. R20-P1-4: Stage dispatched while `/tmp/r20_mut_link` points to Repo A (while
    //    `/real/r20_mut_a` also has cached `f/U`). Link repoints to Repo B and confirms
    //    `+second-working`. Then Repo A's `GitMutationResult` arrives -> resolves Ok, evicts
    //    & notifies `/real/r20_mut_a`, leaves `/tmp/r20_mut_link` pointing to B with
    //    `+second-working` intact, emits 0 notifications and 0 routine diff refreshes on B!
    for (c, root, body) in [
        ("/tmp/r20_mut_link", "/private/r20_mut_a", "+first-a"),
        ("/real/r20_mut_a", "/private/r20_mut_a", "+first-a"),
    ] {
        core.handle_inbound_wire(
            &host_id,
            WireMessage::GitStatusResponse {
                request_id: Uuid::new_v4(),
                status: Box::new(GitStatusSnapshot {
                    cwd: c.into(),
                    is_git_repo: true,
                    branch: Some("main".into()),
                    upstream: None,
                    ahead: 0,
                    behind: 0,
                    files: vec![orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    }],
                    nested_git_repos: vec![],
                    repo_prefix: Some(String::new()),
                    repo_root: Some(root.into()),
                }),
            },
        );
        core.fetch_git_diff(&host_id, c, Some("f"), false);
        let (rid, _, _, _) = recv_git_diff_request(&core, &mut rx);
        core.handle_inbound_wire(
            &host_id,
            WireMessage::GitDiffResponse {
                request_id: rid,
                cwd: c.into(),
                path: Some("f".into()),
                unified_diff: format!("diff --git a/f b/f\n{body}\n"),
                repo_root: Some(root.into()),
                repo_prefix: Some(String::new()),
            },
        );
    }

    // Launch real `git_stage_files_on_host` while `/tmp/r20_mut_link` points to A:
    let stage_core = Arc::clone(&core);
    let stage_host = host_id.clone();
    let stage_task = core.runtime.spawn(async move {
        stage_core
            .git_stage_files_on_host(&stage_host, "/tmp/r20_mut_link", vec!["f".into()], false)
            .await
    });
    let req_stage = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };

    // Repoint `/tmp/r20_mut_link` to Repo B and confirm `+second-working`:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_mut_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_mut_b".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/r20_mut_link", Some("f"), false);
    let (req_b_diff, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_b_diff,
            cwd: "/tmp/r20_mut_link".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r20_mut_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let b_rev = core
        .git_review_for_mode(&host_id, "/tmp/r20_mut_link", Some("f"), false)
        .diff_revision;
    assert!(b_rev > 0);

    // Now deliver Repo A's withheld `GitMutationResult`!
    git_changed_cwds.lock().expect("lock").clear();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_stage,
            cwd: "/tmp/r20_mut_link".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_mut_link".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_mut_a".into()),
            })),
        },
    );
    let stage_res = core
        .runtime
        .block_on(async { tokio::time::timeout(Duration::from_secs(2), stage_task).await })
        .expect("stage timeout")
        .expect("stage join");
    assert!(
        stage_res.is_ok(),
        "stale origin mutation must still resolve Ok"
    );
    // Zero routine GetGitDiff or GetGitStatus dispatched on rebound `/tmp/r20_mut_link`:
    assert!(
        rx.try_recv().is_err(),
        "R20-P1-4: rebound origin cwd must emit 0 routine post-mutation refreshes"
    );
    let b_after = core.git_review_for_mode(&host_id, "/tmp/r20_mut_link", Some("f"), false);
    assert_eq!(b_after.diff_revision, b_rev);
    assert!(b_after.raw_diff.contains("+second-working"));
    assert_eq!(
        b_after.status.as_ref().and_then(|s| s.repo_root.as_deref()),
        Some("/private/r20_mut_b")
    );
    // Real Repo A path WAS evicted and notified, while rebound link was NOT notified!
    let a_after = core.git_review_for_mode(&host_id, "/real/r20_mut_a", Some("f"), false);
    assert_eq!(a_after.diff_revision, 0);
    let notified_after_rebound = git_changed_cwds.lock().expect("lock").clone();
    assert!(
        notified_after_rebound
            .iter()
            .any(|c| c == "/real/r20_mut_a")
    );
    assert!(
        !notified_after_rebound
            .iter()
            .any(|c| c == "/tmp/r20_mut_link")
    );

    // 5. R20-P1-5 + R20-P1-6: `last_diff_error_revision` increments even with non-zero cached
    //    `diff_revision` (while superseded UUID errors do NOT bump it), AND sibling `g/U`
    //    `GitDiffResponse` NEVER increments `status_revision`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_err_meta".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "g".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_err_meta".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    let (req_f_init, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_f_init,
            cwd: "/tmp/r20_err_meta".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+old-working\n".into(),
            repo_root: Some("/private/r20_err_meta".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let f_before_err = core.git_review_for_mode(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    assert!(f_before_err.diff_revision > 0);
    assert_eq!(f_before_err.last_diff_error_revision, 0);
    let st_rev_1 = f_before_err.status_revision;

    // Manual refresh on `f/U` fails with `RpcError` while `diff_revision > 0`:
    core.fetch_git_diff(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    let (req_f_fail, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_f_fail),
            code: "git_diff_error".into(),
            message: "No such file or directory".into(),
        },
    );
    let f_after_err = core.git_review_for_mode(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    assert_eq!(f_after_err.diff_revision, f_before_err.diff_revision);
    assert!(!f_after_err.diff_in_flight);
    assert!(f_after_err.last_diff_error_revision > 0);
    assert_eq!(f_after_err.status_revision, st_rev_1);

    // Sibling `g/U` diff succeeds on the SAME `cwd` -> MUST NOT increment `status_revision`!
    core.fetch_git_diff(&host_id, "/tmp/r20_err_meta", Some("g"), false);
    let (req_g_ok, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_g_ok,
            cwd: "/tmp/r20_err_meta".into(),
            path: Some("g".into()),
            unified_diff: "diff --git a/g b/g\n+g-sibling\n".into(),
            repo_root: Some("/private/r20_err_meta".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let f_after_sib = core.git_review_for_mode(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    assert_eq!(
        f_after_sib.status_revision, st_rev_1,
        "R20-P1-6: sibling file GitDiffResponse MUST NOT increment status_revision"
    );

    // Fresh `GitStatusResponse` DOES increment `status_revision`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r20_err_meta".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r20_err_meta".into()),
            }),
        },
    );
    let f_after_new_st = core.git_review_for_mode(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    assert!(f_after_new_st.status_revision > st_rev_1);

    // Superseded older UUID `RpcError` MUST NOT bump `last_diff_error_revision`!
    let err_rev_before_superseded = f_after_new_st.last_diff_error_revision;
    core.fetch_git_diff(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    let (req_old_f, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.fetch_git_diff(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    let (_req_new_f, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_old_f),
            code: "git_diff_error".into(),
            message: "stale".into(),
        },
    );
    let f_after_superseded_err =
        core.git_review_for_mode(&host_id, "/tmp/r20_err_meta", Some("f"), false);
    assert_eq!(
        f_after_superseded_err.last_diff_error_revision,
        err_rev_before_superseded
    );
    assert!(f_after_superseded_err.diff_in_flight);
}

#[test]
fn round21_diff_first_rebind_mutation_completion_seq_and_error_status_rev() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    let recv_wire = |core: &OrbitAppCore,
                     rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>|
     -> WireMessage {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("timeout")
                .expect("wire")
        });
        match frame {
            crate::OutboundPayload::Wire(msg) => msg,
            other => panic!("unexpected outbound payload: {other:?}"),
        }
    };

    // 1. R21-P1-1: Routine whole-repo diff arrives BEFORE Repo B's `GitStatusResponse` after
    //    link repointed A -> B: MUST increment `cwd_identity_epoch` (0 -> 1) AND immediately
    //    evict Repo A's clean status (`status == None`, `status_identity_epoch == 0 != 1`).
    //    Once Repo B's real `GitStatusResponse` arrives, `status_identity_epoch == 1 == epoch`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_diff_first".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_a".into()),
            }),
        },
    );
    let init_a = core.git_review_for_mode(&host_id, "/tmp/r21_diff_first", Some("f"), false);
    assert_eq!(init_a.cwd_identity_epoch, 0);
    assert_eq!(init_a.status_identity_epoch, 0);
    assert!(init_a.status.is_some());

    // Routine whole-repo `(link, None, U)` dispatched before link repointed to B:
    core.fetch_git_diff(&host_id, "/tmp/r21_diff_first", None, false);
    let (req_routine_whole, _, _, _) = recv_git_diff_request(&core, &mut rx);
    // Daemon reads Repo B for that routine whole-repo diff BEFORE B's status arrives!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_routine_whole,
            cwd: "/tmp/r21_diff_first".into(),
            path: None,
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r21_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let after_diff_only =
        core.git_review_for_mode(&host_id, "/tmp/r21_diff_first", Some("f"), false);
    assert_eq!(after_diff_only.cwd_identity_epoch, 1);
    assert!(
        after_diff_only.status.is_none(),
        "R21-P1-1: diff revealing A->B MUST evict Repo A's stale clean status immediately"
    );
    assert_eq!(after_diff_only.status_identity_epoch, 0);
    // R22-P1-1: diff revealing A->B automatically dispatches ONE verification GetGitStatus!
    let req_auto_verify_b = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r21_diff_first");
            request_id
        }
        other => panic!("expected auto verification GetGitStatus, got {other:?}"),
    };

    // Now Repo B's real `GitStatusResponse` arrives for that verification query:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_auto_verify_b,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_diff_first".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_b".into()),
            }),
        },
    );
    let after_b_status =
        core.git_review_for_mode(&host_id, "/tmp/r21_diff_first", Some("f"), false);
    assert_eq!(after_b_status.cwd_identity_epoch, 1);
    assert_eq!(after_b_status.status_identity_epoch, 1);
    assert_eq!(
        after_b_status
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/r21_b")
    );

    // 2. R21-P1-2 (Order A & Order B): Overlapping `GetGitStatus` dispatched AFTER Stage
    //    starts (`dispatch_seq = 2 > 1`) that sampled pre-write `[false]` MUST lose to
    //    `GitMutationResult` (`[true]`) in BOTH arrival orders!
    // Order A: overlapping `GetGitStatus` (`[false]`) arrives BEFORE `GitMutationResult` (`[true]`):
    let stage_core_a = Arc::clone(&core);
    let stage_host_a = host_id.clone();
    let stage_task_a = core.runtime.spawn(async move {
        stage_core_a
            .git_stage_files_on_host(&stage_host_a, "/tmp/r21_ord_a", vec!["f".into()], false)
            .await
    });
    let req_stage_a = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };
    core.fetch_git_status(&host_id, "/tmp/r21_ord_a");
    let req_overlap_a = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    // Pre-write `[false]` arrives first:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_overlap_a,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_ord_a".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_ord_a".into()),
            }),
        },
    );
    // Post-write `GitMutationResult` (`[true]`) arrives second -> MUST overwrite `[false]`!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_stage_a,
            cwd: "/tmp/r21_ord_a".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_ord_a".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_ord_a".into()),
            })),
        },
    );
    assert!(
        core.runtime
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), stage_task_a).await })
            .expect("timeout")
            .expect("join")
            .is_ok()
    );
    // R22-P1-2: Because `req_overlap_a` was already accepted during `stage_task_a`'s flight,
    // the client cannot prove daemon sampling order between the already-accepted read and the
    // write receipt—so core enters `status_reverify_pending = true`, emits strictly ONE
    // coalesced post-completion `GetGitStatus` (0 speculative `GetGitDiff`), and switches to
    // the authoritative `[true]` snapshot once that re-verification reply lands!
    let req_recheck_a = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r21_ord_a");
            assert_ne!(request_id, req_overlap_a);
            request_id
        }
        other => {
            panic!("expected coalesced reverify GetGitStatus after stage A, got {other:?}")
        }
    };
    assert!(rx.try_recv().is_err());
    assert!(
        core.git_review_for_mode(&host_id, "/tmp/r21_ord_a", Some("f"), true)
            .status_reverify_pending
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_recheck_a,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_ord_a".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_ord_a".into()),
            }),
        },
    );
    let ord_a_after_recheck = core.git_review_for_mode(&host_id, "/tmp/r21_ord_a", Some("f"), true);
    assert!(!ord_a_after_recheck.status_reverify_pending);
    let ord_a_flags: Vec<bool> = ord_a_after_recheck
        .status
        .expect("status present")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(
        ord_a_flags,
        vec![true],
        "R21-P1-2 Order A: authoritative post-completion reverify MUST converge to [true]"
    );

    // Order B: `GitMutationResult` (`[true]`) arrives FIRST while overlapping `GetGitStatus`
    // (`[false]`) is STILL in flight -> MUST reject `[false]` on arrival AND coalesce 1 fresh
    // post-mutation `GetGitStatus`!
    let stage_core_b = Arc::clone(&core);
    let stage_host_b = host_id.clone();
    let stage_task_b = core.runtime.spawn(async move {
        stage_core_b
            .git_stage_files_on_host(&stage_host_b, "/tmp/r21_ord_b", vec!["f".into()], false)
            .await
    });
    let req_stage_b = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };
    core.fetch_git_status(&host_id, "/tmp/r21_ord_b");
    let req_overlap_b = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_stage_b,
            cwd: "/tmp/r21_ord_b".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_ord_b".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_ord_b".into()),
            })),
        },
    );
    assert!(
        core.runtime
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), stage_task_b).await })
            .expect("timeout")
            .expect("join")
            .is_ok()
    );
    // Should emit the coalesced post-mutation GetGitStatus + routine GetGitDiff:
    let mut saw_coalesced_status = None;
    for _ in 0..2 {
        match recv_wire(&core, &mut rx) {
            WireMessage::GetGitStatus { request_id, cwd } => {
                assert_eq!(cwd, "/tmp/r21_ord_b");
                assert_ne!(request_id, req_overlap_b);
                saw_coalesced_status = Some(request_id);
            }
            WireMessage::GetGitDiff { .. } => {}
            other => panic!("unexpected wire after stage B: {other:?}"),
        }
    }
    assert!(saw_coalesced_status.is_some());
    // Now stale pre-write `req_overlap_b` (`[false]`) arrives -> MUST be rejected!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_overlap_b,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_ord_b".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_ord_b".into()),
            }),
        },
    );
    let ord_b_flags: Vec<bool> = core
        .git_review_for_mode(&host_id, "/tmp/r21_ord_b", Some("f"), true)
        .status
        .expect("status present")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(
        ord_b_flags,
        vec![true],
        "R21-P1-2 Order B: late pre-write overlapping GetGitStatus MUST be rejected"
    );

    // 3. R21-P1-3: `last_diff_error_status_revision` captures the exact `status_revision` at
    //    the instant `RpcError` settled, distinguishing (Error -> Status) from (Status -> Error)
    //    even when both arrive in the SAME coalesced UI frame!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_err_frame".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_err_frame".into()),
            }),
        },
    );
    let st1 = core
        .git_review_for_mode(&host_id, "/tmp/r21_err_frame", Some("f"), false)
        .status_revision;
    assert!(st1 > 0);

    // Case 3a: Error settles at `st1`, then Status advances to `st2` BEFORE UI reads!
    core.fetch_git_diff(&host_id, "/tmp/r21_err_frame", Some("f"), false);
    let (req_err_first, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_err_first),
            code: "git_diff_error".into(),
            message: "No such file or directory".into(),
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_err_frame".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_err_frame".into()),
            }),
        },
    );
    let snap_err_before_st =
        core.git_review_for_mode(&host_id, "/tmp/r21_err_frame", Some("f"), false);
    assert!(snap_err_before_st.last_diff_error_revision > 0);
    assert_eq!(snap_err_before_st.last_diff_error_status_revision, st1);
    assert!(
        snap_err_before_st.status_revision > snap_err_before_st.last_diff_error_status_revision,
        "R21-P1-3: error followed by status in same frame MUST expose status_revision > last_diff_error_status_revision"
    );

    // Case 3b (reverse control): Status advances to `st3`, THEN Error settles at `st3`!
    core.fetch_git_diff(&host_id, "/tmp/r21_err_frame", Some("f"), false);
    let (req_err_after_st, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r21_err_frame".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r21_err_frame".into()),
            }),
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_err_after_st),
            code: "git_diff_error".into(),
            message: "No such file or directory".into(),
        },
    );
    let snap_st_before_err =
        core.git_review_for_mode(&host_id, "/tmp/r21_err_frame", Some("f"), false);
    assert_eq!(
        snap_st_before_err.status_revision, snap_st_before_err.last_diff_error_status_revision,
        "R21-P1-3 reverse control: status followed by error MUST expose status_revision == last_diff_error_status_revision"
    );
}

#[test]
fn round22_diff_first_reverify_conflict_guard_and_delayed_mutation_overlap_recheck() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    let recv_wire = |core: &Arc<OrbitAppCore>,
                     rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>|
     -> WireMessage {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("wire timeout")
                .expect("wire closed")
        });
        match frame {
            crate::OutboundPayload::Wire(msg) => msg,
            other => panic!("unexpected outbound payload: {other:?}"),
        }
    };

    // 1. R22-P1-1 Part A: Single-refresh split across symlink A -> B, Order 1
    //    (B's exact `f/U` diff arrives FIRST, THEN A's old status arrives SECOND):
    //    - Diff B establishes B (`epoch = 1`), confirms `+second-working`, evicts A's status,
    //      and automatically dispatches ONE verification `GetGitStatus` (`req_verify_1`).
    //    - Late conflicting status A (dispatched before B was established) MUST NOT rebind
    //      back to A, MUST NOT evict B's confirmed diff, and emits 0 duplicate `GetGitStatus`
    //      while `req_verify_1` is already in flight!
    //    - When `req_verify_1` returns B's status, `status_identity_epoch == 1 == epoch` and
    //      `+second-working` remains confirmed!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    // Single refresh dispatches status + diff:
    core.fetch_git_status(&host_id, "/tmp/r22_split_1");
    let req_s_a1 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r22_split_1", Some("f"), false);
    let (req_d_b1, _, _, _) = recv_git_diff_request(&core, &mut rx);

    // Order 1: deliver B's diff FIRST!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_b1,
            cwd: "/tmp/r22_split_1".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r22_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let req_verify_1 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r22_split_1");
            assert_ne!(request_id, req_s_a1);
            request_id
        }
        other => panic!("expected verification GetGitStatus for B, got {other:?}"),
    };
    let after_d_b1 = core.git_review_for_mode(&host_id, "/tmp/r22_split_1", Some("f"), false);
    assert_eq!(after_d_b1.cwd_identity_epoch, 1);
    assert!(after_d_b1.status.is_none());
    assert!(after_d_b1.diff_revision > 0);
    assert!(after_d_b1.raw_diff.contains("+second-working"));

    // Now deliver A's conflicting pre-switch status SECOND -> MUST NOT revert to A or wipe diff!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_a1,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    assert!(
        rx.try_recv().is_err(),
        "R22-P1-1: no duplicate verification GetGitStatus while req_verify_1 is already in flight"
    );
    let after_stale_s_a1 = core.git_review_for_mode(&host_id, "/tmp/r22_split_1", Some("f"), false);
    assert_eq!(
        after_stale_s_a1.cwd_identity_epoch, 1,
        "R22-P1-1: pre-identity conflicting status A MUST NOT bump epoch 1 -> 2"
    );
    assert_eq!(after_stale_s_a1.diff_revision, after_d_b1.diff_revision);
    assert!(after_stale_s_a1.raw_diff.contains("+second-working"));

    // Deliver `req_verify_1` returning B's real status:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_verify_1,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_b".into()),
            }),
        },
    );
    let after_verify_1 = core.git_review_for_mode(&host_id, "/tmp/r22_split_1", Some("f"), false);
    assert_eq!(after_verify_1.cwd_identity_epoch, 1);
    assert_eq!(after_verify_1.status_identity_epoch, 1);
    assert_eq!(
        after_verify_1
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/r22_b")
    );
    assert_eq!(after_verify_1.diff_revision, after_d_b1.diff_revision);
    assert!(after_verify_1.raw_diff.contains("+second-working"));

    // True flip-back control: a NEW `GetGitStatus` dispatched AFTER B was established that
    // genuinely observes disk flipped back to A MUST cleanly rebind B -> A (`epoch 1 -> 2`)!
    core.fetch_git_status(&host_id, "/tmp/r22_split_1");
    let req_flip_back = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_flip_back,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_1".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    let after_flip_back = core.git_review_for_mode(&host_id, "/tmp/r22_split_1", Some("f"), false);
    assert_eq!(after_flip_back.cwd_identity_epoch, 2);
    assert_eq!(after_flip_back.status_identity_epoch, 2);
    assert_eq!(after_flip_back.diff_revision, 0);

    // 2. R22-P1-1 Part B: Single-refresh split, Order 2 (A's status arrives FIRST, THEN B's
    //    diff arrives SECOND — BOTH warm link AND cold link!):
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_2".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    core.fetch_git_status(&host_id, "/tmp/r22_split_2");
    let req_s_a2 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r22_split_2", Some("f"), false);
    let (req_d_b2, _, _, _) = recv_git_diff_request(&core, &mut rx);
    // Deliver A's status FIRST:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_a2,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_2".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    // Deliver B's diff SECOND -> MUST NOT be dropped as stale_pre_switch_reply!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_b2,
            cwd: "/tmp/r22_split_2".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r22_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let req_verify_2 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r22_split_2");
            request_id
        }
        other => panic!("expected auto verification GetGitStatus for Order 2, got {other:?}"),
    };
    let after_d_b2 = core.git_review_for_mode(&host_id, "/tmp/r22_split_2", Some("f"), false);
    assert_eq!(after_d_b2.cwd_identity_epoch, 1);
    assert!(after_d_b2.status.is_none());
    assert!(after_d_b2.diff_revision > 0);
    assert!(after_d_b2.raw_diff.contains("+second-working"));
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_verify_2,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_2".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_b".into()),
            }),
        },
    );
    let after_verify_2 = core.git_review_for_mode(&host_id, "/tmp/r22_split_2", Some("f"), false);
    assert_eq!(after_verify_2.cwd_identity_epoch, 1);
    assert_eq!(after_verify_2.status_identity_epoch, 1);
    assert_eq!(after_verify_2.diff_revision, after_d_b2.diff_revision);

    // Cold link Order 2 control (`/tmp/r22_split_cold`, no prior status):
    core.fetch_git_status(&host_id, "/tmp/r22_split_cold");
    let req_s_cold = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r22_split_cold", Some("f"), false);
    let (req_d_cold, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_cold,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_split_cold".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_a".into()),
            }),
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_cold,
            cwd: "/tmp/r22_split_cold".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r22_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let _ = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r22_split_cold");
            request_id
        }
        other => panic!("expected cold verification GetGitStatus, got {other:?}"),
    };
    let cold_after = core.git_review_for_mode(&host_id, "/tmp/r22_split_cold", Some("f"), false);
    assert_eq!(cold_after.cwd_identity_epoch, 1);
    assert!(cold_after.diff_revision > 0);
    assert!(cold_after.raw_diff.contains("+second-working"));

    // 3. R22-P1-2: Delayed Stage ack (`[true]`) arriving AFTER user edited `f` and an
    //    overlapping `GetGitStatus` (`[true, false]`) + `GetGitDiff` (`+edited-after-stage`)
    //    ALREADY returned and cleared `pending_git_status_requests` MUST coalesce ONE fresh
    //    post-completion `GetGitStatus` so `[true, false]` is automatically restored!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_delayed".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_delayed".into()),
            }),
        },
    );
    let stage_core = Arc::clone(&core);
    let stage_host = host_id.clone();
    let stage_task = core.runtime.spawn(async move {
        stage_core
            .git_stage_files_on_host(&stage_host, "/tmp/r22_delayed", vec!["f".into()], false)
            .await
    });
    let req_stage = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };
    // Stage wrote disk (`[true]`), ack held back; user edits `f` and refreshes -> BOTH status
    // and diff return and settle BEFORE the delayed Stage ack lands!
    core.fetch_git_status(&host_id, "/tmp/r22_delayed");
    let req_post_edit_st = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_post_edit_st,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_delayed".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_delayed".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/r22_delayed", Some("f"), false);
    let (req_post_edit_diff, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_post_edit_diff,
            cwd: "/tmp/r22_delayed".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+edited-after-stage\n".into(),
            repo_root: Some("/private/r22_delayed".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let before_delayed_ack =
        core.git_review_for_mode(&host_id, "/tmp/r22_delayed", Some("f"), false);
    assert!(before_delayed_ack.diff_revision > 0);
    assert!(before_delayed_ack.raw_diff.contains("+edited-after-stage"));

    // Now deliver the delayed Stage ack (`[true]`):
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_stage,
            cwd: "/tmp/r22_delayed".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_delayed".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_delayed".into()),
            })),
        },
    );
    assert!(
        core.runtime
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), stage_task).await })
            .expect("timeout")
            .expect("join")
            .is_ok()
    );
    // T2 (after delayed Stage ack, BEFORE recheck returns): MUST coalesce strictly ONE
    // post-completion GetGitStatus (0 speculative GetGitDiff), set `status_reverify_pending`,
    // AND preserve last-confirmed `[true, false]`, `diff_revision`, and `+edited-after-stage`!
    let req_recheck = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r22_delayed");
            assert_ne!(request_id, req_post_edit_st);
            request_id
        }
        other => panic!("expected ONLY coalesced reverify GetGitStatus, got {other:?}"),
    };
    assert!(rx.try_recv().is_err());
    let during_reverify = core.git_review_for_mode(&host_id, "/tmp/r22_delayed", Some("f"), false);
    assert!(during_reverify.status_reverify_pending);
    assert_eq!(
        during_reverify.diff_revision, before_delayed_ack.diff_revision,
        "R22-P1-2 T2: MUST preserve confirmed diff_revision across reverify wait window"
    );
    assert!(during_reverify.raw_diff.contains("+edited-after-stage"));
    let during_flags: Vec<bool> = during_reverify
        .status
        .expect("status preserved during reverify")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(
        during_flags,
        vec![true, false],
        "R22-P1-2 T2: MUST NOT roll back status to stale [true] while reverify is pending"
    );
    let rev_after_ack = during_reverify.status_revision;

    // T3: Post-completion recheck returns `[true, false]` -> clears `status_reverify_pending`,
    // advances `status_revision`, and invalidates pre-reverify diff for authoritative refresh!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_recheck,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_delayed".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_delayed".into()),
            }),
        },
    );
    let after_recheck = core.git_review_for_mode(&host_id, "/tmp/r22_delayed", Some("f"), false);
    assert!(!after_recheck.status_reverify_pending);
    assert!(after_recheck.status_revision > rev_after_ack);
    assert_eq!(after_recheck.diff_revision, 0);
    let recheck_flags: Vec<bool> = after_recheck
        .status
        .expect("status present")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(recheck_flags, vec![true, false]);

    // 4. R22-P1-2 Negative Control: Ordinary Stage with NO overlapping status read MUST emit
    //    ZERO extra `GetGitStatus` requests (only the single routine `GetGitDiff`)!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_no_overlap".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_no_overlap".into()),
            }),
        },
    );
    let clean_stage_core = Arc::clone(&core);
    let clean_stage_host = host_id.clone();
    let clean_stage_task = core.runtime.spawn(async move {
        clean_stage_core
            .git_stage_files_on_host(
                &clean_stage_host,
                "/tmp/r22_no_overlap",
                vec!["f".into()],
                false,
            )
            .await
    });
    let req_clean_stage = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_clean_stage,
            cwd: "/tmp/r22_no_overlap".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r22_no_overlap".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r22_no_overlap".into()),
            })),
        },
    );
    assert!(
        core.runtime
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(2), clean_stage_task).await
            })
            .expect("timeout")
            .expect("join")
            .is_ok()
    );
    match recv_wire(&core, &mut rx) {
        WireMessage::GetGitDiff { cwd, .. } => assert_eq!(cwd, "/tmp/r22_no_overlap"),
        other => {
            panic!("expected ONLY routine GetGitDiff on non-overlapping Stage, got {other:?}")
        }
    }
    assert!(
        rx.try_recv().is_err(),
        "R22-P1-2 negative control: non-overlapping Stage MUST emit 0 extra GetGitStatus"
    );
}

#[test]
fn round23_cold_diff_first_guard_and_reverify_wait_preserves_confirmed_state() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    let recv_wire = |core: &Arc<OrbitAppCore>,
                     rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>|
     -> WireMessage {
        let frame = core.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), rx.recv())
                .await
                .expect("wire timeout")
                .expect("wire closed")
        });
        match frame {
            crate::OutboundPayload::Wire(msg) => msg,
            other => panic!("unexpected outbound payload: {other:?}"),
        }
    };

    // 1. R22-P1-1 Cold-start "clean A / dirty B" — B's diff arrives FIRST, A's earlier status SECOND!
    core.fetch_git_status(&host_id, "/tmp/r23_cold_cd");
    let req_s_a1 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r23_cold_cd", Some("f"), false);
    let (req_d_b1, _, _, _) = recv_git_diff_request(&core, &mut rx);
    // Deliver B's diff FIRST on cold link:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_b1,
            cwd: "/tmp/r23_cold_cd".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+second-working\n".into(),
            repo_root: Some("/private/r23_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // Because `req_s_a1` is still in flight, 0 redundant GetGitStatus yet:
    assert!(rx.try_recv().is_err());
    let after_cold_diff = core.git_review_for_mode(&host_id, "/tmp/r23_cold_cd", Some("f"), false);
    assert_eq!(after_cold_diff.cwd_identity_epoch, 1);
    assert!(after_cold_diff.diff_revision > 0);
    assert!(after_cold_diff.raw_diff.contains("+second-working"));

    // Now deliver earlier-sampled A status (`repo_root = A`, clean) SECOND -> MUST be rejected!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_a1,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_cold_cd".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_a".into()),
            }),
        },
    );
    let req_verify_cd = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r23_cold_cd");
            assert_ne!(request_id, req_s_a1);
            request_id
        }
        other => panic!("expected cold conflict verification GetGitStatus, got {other:?}"),
    };
    assert!(rx.try_recv().is_err());
    let after_conflict_a = core.git_review_for_mode(&host_id, "/tmp/r23_cold_cd", Some("f"), false);
    assert_eq!(after_conflict_a.cwd_identity_epoch, 1);
    assert!(after_conflict_a.status.is_none());
    assert_eq!(
        after_conflict_a.diff_revision,
        after_cold_diff.diff_revision
    );
    assert!(after_conflict_a.raw_diff.contains("+second-working"));

    // Deliver verification status for B -> converges cleanly to B!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_verify_cd,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_cold_cd".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_b".into()),
            }),
        },
    );
    let after_verify_cd = core.git_review_for_mode(&host_id, "/tmp/r23_cold_cd", Some("f"), false);
    assert_eq!(after_verify_cd.cwd_identity_epoch, 1);
    assert_eq!(after_verify_cd.status_identity_epoch, 1);
    assert_eq!(
        after_verify_cd
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/r23_b")
    );
    assert_eq!(after_verify_cd.diff_revision, after_cold_diff.diff_revision);
    assert!(rx.try_recv().is_err());

    // 2. R22-P1-1 Cold-start "dirty A / clean B" — B's clean diff FIRST, A's dirty status SECOND:
    //    MUST reject A, emit 1 verification GetGitStatus, emit 0 extra GetGitDiff for clean B!
    core.fetch_git_status(&host_id, "/tmp/r23_cold_dc");
    let req_s_a2 = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r23_cold_dc", Some("f"), false);
    let (req_d_b2, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_b2,
            cwd: "/tmp/r23_cold_dc".into(),
            path: Some("f".into()),
            unified_diff: String::new(),
            repo_root: Some("/private/r23_b_clean".into()),
            repo_prefix: Some(String::new()),
        },
    );
    let clean_b_rev = core
        .git_review_for_mode(&host_id, "/tmp/r23_cold_dc", Some("f"), false)
        .diff_revision;
    assert!(clean_b_rev > 0);
    // Earlier dirty A status arrives SECOND -> rejected, 1 verification GetGitStatus, 0 GetGitDiff!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_a2,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_cold_dc".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_a_dirty".into()),
            }),
        },
    );
    let req_verify_dc = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r23_cold_dc");
            request_id
        }
        other => panic!("expected clean-B verification GetGitStatus, got {other:?}"),
    };
    assert!(
        rx.try_recv().is_err(),
        "dirty A / clean B MUST emit 0 target f/U GetGitDiff fetches"
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_verify_dc,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_cold_dc".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_b_clean".into()),
            }),
        },
    );
    let after_dc = core.git_review_for_mode(&host_id, "/tmp/r23_cold_dc", Some("f"), false);
    assert_eq!(after_dc.cwd_identity_epoch, 1);
    assert_eq!(after_dc.status_identity_epoch, 1);
    assert_eq!(after_dc.diff_revision, clean_b_rev);
    assert_eq!(
        after_dc
            .status
            .as_ref()
            .and_then(|s| s.repo_root.as_deref()),
        Some("/private/r23_b_clean")
    );
    assert!(rx.try_recv().is_err());

    // 3. R22-P1-1 Cold-start controls: (a) NO in-flight status when first diff arrives ->
    //    auto-dispatches 1 GetGitStatus; (b) pre-identity status RpcError -> auto-dispatches
    //    1 bounded verification GetGitStatus (0 infinite retries if that also errors);
    //    (c) normal no-switch cold start (B diff then B status) -> 0 extra GetGitStatus!
    core.fetch_git_diff(&host_id, "/tmp/r23_cold_nost", Some("f"), false);
    let (req_nost, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_nost,
            cwd: "/tmp/r23_cold_nost".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+solo\n".into(),
            repo_root: Some("/private/r23_solo".into()),
            repo_prefix: Some(String::new()),
        },
    );
    match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { cwd, .. } => assert_eq!(cwd, "/tmp/r23_cold_nost"),
        other => panic!(
            "expected auto GetGitStatus when cold diff had no status in flight, got {other:?}"
        ),
    }
    assert!(rx.try_recv().is_err());

    core.fetch_git_status(&host_id, "/tmp/r23_cold_err");
    let req_s_err = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r23_cold_err", Some("f"), false);
    let (req_d_err, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_err,
            cwd: "/tmp/r23_cold_err".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+b-body\n".into(),
            repo_root: Some("/private/r23_err_b".into()),
            repo_prefix: Some(String::new()),
        },
    );
    assert!(rx.try_recv().is_err());
    // Pre-identity `req_s_err` fails with RpcError -> dispatches strictly 1 post-identity verify!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_s_err),
            code: "git_status_error".into(),
            message: "transient error".into(),
        },
    );
    let req_s_retry = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r23_cold_err");
            assert_ne!(request_id, req_s_err);
            request_id
        }
        other => {
            panic!("expected bounded verification retry after pre-identity RpcError, got {other:?}")
        }
    };
    // If that post-identity verification query ALSO errors -> 0 further retries!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(req_s_retry),
            code: "git_status_error".into(),
            message: "still failing".into(),
        },
    );
    assert!(rx.try_recv().is_err());

    // Normal no-switch cold start: B diff then matching B status -> 0 extra GetGitStatus!
    core.fetch_git_status(&host_id, "/tmp/r23_cold_ok");
    let req_s_ok = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    core.fetch_git_diff(&host_id, "/tmp/r23_cold_ok", Some("f"), false);
    let (req_d_ok, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_d_ok,
            cwd: "/tmp/r23_cold_ok".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+ok\n".into(),
            repo_root: Some("/private/r23_ok".into()),
            repo_prefix: Some(String::new()),
        },
    );
    assert!(rx.try_recv().is_err());
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_s_ok,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_cold_ok".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_ok".into()),
            }),
        },
    );
    assert!(rx.try_recv().is_err());
    let ok_view = core.git_review_for_mode(&host_id, "/tmp/r23_cold_ok", Some("f"), false);
    assert_eq!(ok_view.cwd_identity_epoch, 1);
    assert_eq!(ok_view.status_identity_epoch, 1);
    assert!(ok_view.diff_revision > 0);

    // 4. R22-P1-2 Three-timepoint test (T1 / T2 / T3) with BOTH already-returned post-write
    //    read `[true, false]` AND an additional still-in-flight overlapping read `[false]`:
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_both_ov".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_both_ov".into()),
            }),
        },
    );
    let st_core = Arc::clone(&core);
    let st_host = host_id.clone();
    let st_task = core.runtime.spawn(async move {
        st_core
            .git_stage_files_on_host(&st_host, "/tmp/r23_both_ov", vec!["f".into()], false)
            .await
    });
    let req_stage_ov = match recv_wire(&core, &mut rx) {
        WireMessage::GitStageFiles { request_id, .. } => request_id,
        other => panic!("expected GitStageFiles, got {other:?}"),
    };
    // Read #1 (post-write edit) returns & confirms `[true, false]` + 112B `+edited-after-stage`:
    core.fetch_git_status(&host_id, "/tmp/r23_both_ov");
    let req_ov_done = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected GetGitStatus, got {other:?}"),
    };
    // Read #2 remains IN FLIGHT while Stage ack lands:
    core.fetch_git_status(&host_id, "/tmp/r23_both_ov");
    let req_ov_inflight = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, .. } => request_id,
        other => panic!("expected in-flight GetGitStatus, got {other:?}"),
    };
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_ov_done,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_both_ov".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_both_ov".into()),
            }),
        },
    );
    core.fetch_git_diff(&host_id, "/tmp/r23_both_ov", Some("f"), false);
    let (req_ov_diff, _, _, _) = recv_git_diff_request(&core, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitDiffResponse {
            request_id: req_ov_diff,
            cwd: "/tmp/r23_both_ov".into(),
            path: Some("f".into()),
            unified_diff: "diff --git a/f b/f\n+edited-after-stage\n".into(),
            repo_root: Some("/private/r23_both_ov".into()),
            repo_prefix: Some(String::new()),
        },
    );
    // T1 assertions:
    let t1 = core.git_review_for_mode(&host_id, "/tmp/r23_both_ov", Some("f"), false);
    assert!(!t1.status_reverify_pending);
    assert!(t1.diff_revision > 0);
    assert!(t1.raw_diff.contains("+edited-after-stage"));

    // Deliver delayed Stage ack (`[true]`):
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: req_stage_ov,
            cwd: "/tmp/r23_both_ov".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["f".into()],
                all: false,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_both_ov".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: true,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_both_ov".into()),
            })),
        },
    );
    assert!(
        core.runtime
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), st_task).await })
            .expect("timeout")
            .expect("join")
            .is_ok()
    );
    // T2 assertions: BOTH already-returned + still-in-flight reads coalesce to strictly ONE
    // `req_recheck_both` (0 speculative `GetGitDiff`), `status_reverify_pending == true`,
    // `[true, false]` & `t1.diff_revision` & `+edited-after-stage` ALL preserved!
    let req_recheck_both = match recv_wire(&core, &mut rx) {
        WireMessage::GetGitStatus { request_id, cwd } => {
            assert_eq!(cwd, "/tmp/r23_both_ov");
            assert_ne!(request_id, req_ov_done);
            assert_ne!(request_id, req_ov_inflight);
            request_id
        }
        other => panic!("expected 1 coalesced reverify GetGitStatus, got {other:?}"),
    };
    assert!(rx.try_recv().is_err());
    let t2 = core.git_review_for_mode(&host_id, "/tmp/r23_both_ov", Some("f"), false);
    assert!(t2.status_reverify_pending);
    assert_eq!(t2.diff_revision, t1.diff_revision);
    assert!(t2.raw_diff.contains("+edited-after-stage"));
    let t2_flags: Vec<bool> = t2
        .status
        .expect("T2 status preserved")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(t2_flags, vec![true, false]);

    // Late in-flight pre-write `[false]` arrives during T2 -> MUST be rejected with 0 side effects!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_ov_inflight,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_both_ov".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![orbit_protocol::GitFileEntry {
                    path: "f".into(),
                    status: "M".into(),
                    staged: false,
                    untracked: false,
                }],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_both_ov".into()),
            }),
        },
    );
    let t2_after_late = core.git_review_for_mode(&host_id, "/tmp/r23_both_ov", Some("f"), false);
    assert!(t2_after_late.status_reverify_pending);
    assert_eq!(t2_after_late.diff_revision, t1.diff_revision);
    let t2_late_flags: Vec<bool> = t2_after_late
        .status
        .expect("T2 status still preserved")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(t2_late_flags, vec![true, false]);

    // T3: Authoritative recheck `[true, false]` arrives -> clears `status_reverify_pending`,
    // advances `status_revision`, and invalidates pre-reverify diff for fresh fetch!
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: req_recheck_both,
            status: Box::new(GitStatusSnapshot {
                cwd: "/tmp/r23_both_ov".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: true,
                        untracked: false,
                    },
                    orbit_protocol::GitFileEntry {
                        path: "f".into(),
                        status: "M".into(),
                        staged: false,
                        untracked: false,
                    },
                ],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: Some("/private/r23_both_ov".into()),
            }),
        },
    );
    let t3 = core.git_review_for_mode(&host_id, "/tmp/r23_both_ov", Some("f"), false);
    assert!(!t3.status_reverify_pending);
    assert!(t3.status_revision > t1.status_revision);
    assert_eq!(t3.diff_revision, 0);
    let t3_flags: Vec<bool> = t3
        .status
        .expect("T3 authoritative status")
        .files
        .into_iter()
        .filter(|e| e.path == "f")
        .map(|e| e.staged)
        .collect();
    assert_eq!(t3_flags, vec![true, false]);
}

#[test]
fn git_review_never_fuzzy_matches_tilde_cache_against_unrelated_absolute_path() {
    let (core, host_id, mut rx) = setup_connected_git_test_core();

    let pa_diff = "diff --git a/pa-only.txt b/pa-only.txt\n--- a/pa-only.txt\n+++ b/pa-only.txt\n@@ -1 +1 @@\n-old\n+new\n";
    let worker_diff = "diff --git a/worker-only.txt b/worker-only.txt\n--- a/worker-only.txt\n+++ b/worker-only.txt\n@@ -1 +1 @@\n-a\n+b\n";

    let deliver_diff =
        |cwd: &str,
         path: Option<&str>,
         diff: &str,
         rx: &mut tokio::sync::mpsc::Receiver<crate::OutboundPayload>| {
            core.fetch_git_diff(&host_id, cwd, path, false);
            let (req_id, _, _, _) = recv_git_diff_request(&core, rx);
            core.handle_inbound_wire(
                &host_id,
                WireMessage::GitDiffResponse {
                    request_id: req_id,
                    cwd: cwd.into(),
                    path: path.map(ToOwned::to_owned),
                    unified_diff: diff.into(),
                    repo_root: None,
                    repo_prefix: None,
                },
            );
        };

    // Cache PA diff/status under daemon shorthand `~/project`
    deliver_diff("~/project", None, pa_diff, &mut rx);
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitStatusResponse {
            request_id: Uuid::new_v4(),
            status: Box::new(GitStatusSnapshot {
                cwd: "~/project".into(),
                is_git_repo: true,
                branch: Some("pa-branch".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            }),
        },
    );

    // Without authoritative home, querying `/home/worker/project` MUST miss (empty, never `pa-only.txt`)
    let cold_worker = core.git_review(&host_id, "/home/worker/project", None);
    assert!(
        cold_worker.diff_files.is_empty(),
        "~/project cache must never leak into /home/worker/project"
    );
    assert!(cold_worker.status.is_none());

    // With authoritative home `/home/pa`, `/home/pa/project` matches `~/project`, while `/home/worker/project` STILL misses
    {
        let mut hosts = core.hosts.write().expect("write");
        hosts
            .get_mut(&host_id)
            .expect("host")
            .authoritative_home_dir = Some("/home/pa".into());
    }
    let auth_pa = core.git_review(&host_id, "/home/pa/project", None);
    assert_eq!(auth_pa.diff_files.len(), 1);
    assert_eq!(auth_pa.diff_files[0].path, "pa-only.txt");
    let auth_worker_miss = core.git_review(&host_id, "/home/worker/project", None);
    assert!(auth_worker_miss.diff_files.is_empty());
    assert!(auth_worker_miss.status.is_none());

    // Once `/home/worker/project` arrives, it resolves cleanly without mixing with `~/project`
    deliver_diff("/home/worker/project", None, worker_diff, &mut rx);
    let hydrated_worker = core.git_review(&host_id, "/home/worker/project", None);
    assert_eq!(hydrated_worker.diff_files.len(), 1);
    assert_eq!(hydrated_worker.diff_files[0].path, "worker-only.txt");

    // POSIX literal backslash directory `/tmp/team\project` vs `/tmp/team/project` must stay distinct
    deliver_diff("/tmp/team\\project", None, worker_diff, &mut rx);
    deliver_diff("/tmp/team/project", None, pa_diff, &mut rx);
    assert_eq!(
        core.git_review(&host_id, "/tmp/team\\project", None)
            .diff_files[0]
            .path,
        "worker-only.txt"
    );
    assert_eq!(
        core.git_review(&host_id, "/tmp/team/project", None)
            .diff_files[0]
            .path,
        "pa-only.txt"
    );

    // Structured `(cwd, Option<path>, staged)` keys MUST eliminate `::` delimiter collisions both on
    // reads and on `GitMutationResult` eviction!
    let colon_diff = "diff --git a/team::index.txt b/team::index.txt\n--- a/team::index.txt\n+++ b/team::index.txt\n@@ -1 +1 @@\n-old\n+new\n";
    let release_diff = "diff --git a/release::notes.txt b/release::notes.txt\n--- a/release::notes.txt\n+++ b/release::notes.txt\n@@ -1 +1 @@\n-v1\n+v2\n";
    deliver_diff("/repo", Some("team::index.txt"), colon_diff, &mut rx);
    deliver_diff("/repo", Some("release::notes.txt"), release_diff, &mut rx);
    // Querying `(/repo::team, Some("index.txt"))` MUST miss (never collide with `(/repo, Some("team::index.txt"))`)
    let colon_collision_probe = core.git_review(&host_id, "/repo::team", Some("index.txt"));
    assert!(
        colon_collision_probe.diff_files.is_empty(),
        "structured git_diffs keys must never collide across `::` boundaries"
    );
    assert!(colon_collision_probe.raw_diff.is_empty());
    assert_eq!(
        core.git_review(&host_id, "/repo", Some("team::index.txt"))
            .diff_files[0]
            .path,
        "team::index.txt"
    );

    // Empty-files `GitMutationResult` for `/repo` MUST evict `release::notes.txt` cleanly
    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitMutationResult {
            request_id: Uuid::new_v4(),
            cwd: "/repo".into(),
            result: Box::new(orbit_protocol::GitMutationOutcome::FilesStaged {
                paths: vec![],
                all: true,
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );
    assert!(
        core.git_review(&host_id, "/repo", Some("release::notes.txt"))
            .raw_diff
            .is_empty(),
        "empty GitMutationResult must evict cached files whose names contain `::`"
    );
    assert!(
        core.git_review(&host_id, "/repo", Some("team::index.txt"))
            .raw_diff
            .is_empty()
    );

    // Legal POSIX directory names differing only by trailing whitespace (`/tmp/project` vs
    // `/tmp/project `) MUST remain strictly distinct in both lookup and eviction.
    deliver_diff("/tmp/project", None, worker_diff, &mut rx);
    deliver_diff("/tmp/project ", None, pa_diff, &mut rx);
    assert_eq!(
        core.git_review(&host_id, "/tmp/project", None).diff_files[0].path,
        "worker-only.txt"
    );
    assert_eq!(
        core.git_review(&host_id, "/tmp/project ", None).diff_files[0].path,
        "pa-only.txt"
    );
    assert!(!crate::viewmodel::git_cache_paths_equivalent(
        "/tmp/project",
        "/tmp/project ",
        None
    ));
    assert!(crate::viewmodel::git_cache_paths_equivalent(
        "\\\\server\\share\\p",
        "//server/share/p",
        None
    ));
    assert!(!crate::viewmodel::git_cache_paths_equivalent(
        "C:\\", "C:", None
    ));
    assert!(crate::viewmodel::git_cache_paths_equivalent(
        "C:\\", "C:/", None
    ));
}

#[test]
fn welcome_reconcile_cleans_tun_and_stale_endpoints_and_respects_loopback_mode() {
    // 1. Direct unit checks on `reconcile_welcome_direct_endpoints`
    assert_eq!(
        reconcile_welcome_direct_endpoints(
            &[
                "ws://198.18.0.1:6868/ws".into(),
                "ws://192.168.50.50:6868/ws".into(),
            ],
            &["ws://127.0.0.1:6868/ws".into()],
            false,
            false,
        ),
        Vec::<String>::new(),
        "remote loopback-only daemon must clear stale LAN/TUN endpoints"
    );
    assert_eq!(
        reconcile_welcome_direct_endpoints(
            &[
                "ws://127.0.0.1:6868/ws".into(),
                "ws://198.18.0.1:6868/ws".into(),
            ],
            &["ws://127.0.0.1:16868/ws".into()],
            true,
            false,
        ),
        vec!["ws://127.0.0.1:16868/ws".to_string()],
        "local daemon must retain/update loopback while excluding TUN IPs"
    );
    assert_eq!(
        reconcile_welcome_direct_endpoints(
            &[
                "ws://127.0.0.1:6868/ws".into(),
                "ws://192.168.50.10:6868/ws".into(),
            ],
            &["ws://127.0.0.1:6868/ws".into()],
            false,
            true,
        ),
        vec!["ws://127.0.0.1:6868/ws".to_string()],
        "SSH / OnlineDirect remote host keeps its loopback tunnel endpoint"
    );
    assert_eq!(
        reconcile_welcome_direct_endpoints(
            &[
                "ws://198.18.0.1:6868/ws".into(),
                "ws://192.168.50.10:6868/ws".into(),
            ],
            &[
                "ws://198.18.0.1:6868/ws".into(),
                "ws://192.168.50.99:6868/ws".into(),
            ],
            false,
            false,
        ),
        vec![
            "ws://192.168.50.99:6868/ws".to_string(),
            "ws://192.168.50.10:6868/ws".to_string(),
        ],
        "fresh shareable endpoints are prioritized first while preserving shareable peers and dropping TUN fake IPs"
    );

    // 2. End-to-end `OrbitAppCore::handle_inbound_wire(Welcome)` + `sync_fleet_connected_hosts`
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let closed_relay = core.runtime.block_on(async {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let a = l.local_addr().expect("addr");
        drop(l);
        a
    });
    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let h1_id = kp1.host_id().expect("id1");
    let offer1 = orbit_crypto::PairingOffer {
        host_id: h1_id.clone(),
        hostname: "spark-host".into(),
        label: None,
        daemon_pubkey_b64: kp1.public_key_b64.clone(),
        direct_endpoints: vec![
            "ws://198.18.0.1:6868/ws".into(),
            "ws://192.168.1.99:6868/ws".into(),
        ],
        relay_url: Some(format!("ws://{closed_relay}")),
        pairing_secret: "secret-welcome-reconcile-1".into(),
    };
    core.pair_host(&offer1.to_qr_uri().expect("uri1"))
        .expect("pair h1");
    let stored_after_pair = core
        .store
        .list_client_hosts()
        .expect("list")
        .into_iter()
        .find(|h| h.host_id == h1_id)
        .expect("stored h1");
    assert_eq!(
        stored_after_pair.direct_endpoints,
        vec!["ws://192.168.1.99:6868/ws".to_string()],
        "pair_host must strip 198.18.* immediately"
    );

    core.handle_inbound_wire(
        &h1_id,
        WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: h1_id.clone(),
                hostname: "spark-host".into(),
                os: "linux".into(),
                arch: "x86_64".into(),
                public_key_b64: kp1.public_key_b64,
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.11.16".into(),
                available_providers: vec![],
                relay_url: Some(format!("ws://{closed_relay}")),
                direct_endpoints: vec![
                    "ws://127.0.0.1:6868/ws".into(),
                    "ws://198.18.0.1:6868/ws".into(),
                ],
                board_cas_supported: false,
                supports_safe_queue_flush: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
            }),
        },
    );
    let stored_after_welcome = core
        .store
        .list_client_hosts()
        .expect("list")
        .into_iter()
        .find(|h| h.host_id == h1_id)
        .expect("stored h1");
    assert!(
        stored_after_welcome.direct_endpoints.is_empty(),
        "remote loopback-only Welcome must clear stale LAN/TUN endpoints in SQLite, got {:?}",
        stored_after_welcome.direct_endpoints
    );

    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h2_id = kp2.host_id().expect("id2");
    let offer2 = orbit_crypto::PairingOffer {
        host_id: h2_id.clone(),
        hostname: "peer-host".into(),
        label: None,
        daemon_pubkey_b64: kp2.public_key_b64,
        direct_endpoints: vec![
            "ws://127.0.0.1:6868/ws".into(),
            "ws://198.18.0.1:6868/ws".into(),
            "ws://192.168.50.54:6868/ws".into(),
        ],
        relay_url: Some(format!("ws://{closed_relay}")),
        pairing_secret: "secret-welcome-reconcile-2".into(),
    };
    core.pair_host(&offer2.to_qr_uri().expect("uri2"))
        .expect("pair h2");

    let (session_h1, mut out_h1) = HostSessionHandle::new_test_channel();
    let (session_h2, mut out_h2) = HostSessionHandle::new_test_channel();
    let session_h2_inject = session_h2.clone();
    {
        let mut guard = core.hosts.write().expect("hosts");
        let state1 = guard.get_mut(&h1_id).expect("h1 state");
        state1.connect_attempt_gen = state1.connect_attempt_gen.wrapping_add(1);
        state1.connecting_in_flight = false;
        state1.session = Some(session_h1);
        state1.profile.state = HostConnectionState::OnlineRelay;
        let state2 = guard.get_mut(&h2_id).expect("h2 state");
        state2.connect_attempt_gen = state2.connect_attempt_gen.wrapping_add(1);
        state2.connecting_in_flight = false;
        state2.session = Some(session_h2);
        state2.profile.state = HostConnectionState::OnlineRelay;
    }
    let expected_mesh_id = core.active_mesh_id();
    let synced = core.sync_fleet_connected_hosts(&h1_id);
    assert_eq!(synced, 1);

    let mesh_clone = expected_mesh_id.clone();
    let h1_clone = h1_id.clone();
    let synced_member = core.runtime.block_on(async {
        let responder = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(100), out_h2.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    if let WireMessage::IssueMeshToken {
                        request_id,
                        mesh_id,
                        peer_host_id,
                        ..
                    } = wire
                    {
                        assert_eq!(mesh_id, mesh_clone);
                        assert_eq!(peer_host_id, h1_clone);
                        session_h2_inject.inject_test_wire(WireMessage::MeshTokenIssued {
                            request_id,
                            token: Box::new(orbit_protocol::MeshTokenSummary {
                                token_id: "mt_test_h2_for_h1".into(),
                                mesh_id,
                                peer_host_id,
                                label: "spark-host".into(),
                                allowed_host_ids: vec![],
                                created_at: chrono::Utc::now(),
                                expires_at: None,
                                revoked_at: None,
                                last_used_at: None,
                            }),
                            secret: "scoped_token_secret_never_master".into(),
                        });
                        return;
                    }
                }
            }
        });

        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        let mut found = None;
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(payload)) =
                tokio::time::timeout(Duration::from_millis(100), out_h1.recv()).await
            {
                let wire = match payload {
                    crate::OutboundPayload::Wire(w)
                    | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                    crate::OutboundPayload::Terminal(_) => continue,
                };
                if let WireMessage::SyncMeshMembers {
                    mesh_id, members, ..
                } = wire
                {
                    assert_eq!(mesh_id, expected_mesh_id);
                    found = members.into_iter().next();
                    break;
                }
            }
        }
        let _ = responder.await;
        found
    });
    let synced_member = synced_member.expect("SyncMeshMembers must be emitted");
    assert_eq!(
        synced_member.direct_endpoints,
        vec!["ws://192.168.50.54:6868/ws".to_string()],
        "mesh sync must strip both loopback and 198.18.* endpoints"
    );
    assert_eq!(synced_member.token_id.as_deref(), Some("mt_test_h2_for_h1"));
    assert_eq!(
        synced_member.auth_secret,
        "scoped_token_secret_never_master"
    );
    assert_ne!(synced_member.auth_secret, "secret-welcome-reconcile-2");
}

#[test]
fn scoped_mesh_opt_out_and_initial_cloud_sync_delete_guard() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let mesh_a = core.active_mesh_id();
    assert!(!mesh_a.is_empty());
    assert_eq!(core.active_mesh_id(), mesh_a);

    let kp1 = orbit_crypto::HostIdentityKeypair::generate().expect("kp1");
    let kp2 = orbit_crypto::HostIdentityKeypair::generate().expect("kp2");
    let h1_id = kp1.host_id().expect("h1");
    let h2_id = kp2.host_id().expect("h2");
    for (hid, name, pk, sec) in [
        (&h1_id, "mac-a", &kp1.public_key_b64, "sec_h1"),
        (&h2_id, "devbox", &kp2.public_key_b64, "sec_h2"),
    ] {
        let offer = orbit_crypto::PairingOffer {
            host_id: hid.clone(),
            hostname: name.into(),
            label: None,
            daemon_pubkey_b64: pk.clone(),
            direct_endpoints: vec!["ws://192.168.1.50:6868/ws".into()],
            relay_url: None,
            pairing_secret: sec.into(),
        };
        core.pair_host(&offer.to_qr_uri().expect("uri"))
            .expect("pair");
    }

    // Simulate Cloud Sync signed in BEFORE first pull completes -> delete guard suppresses tombstones
    let mut sync_cfg = crate::cloud_sync::load_sync_config_from_store(&core.store);
    sync_cfg.github_access_token = Some("gho_test_signed_in".into());
    sync_cfg.github_login = Some("alice".into());
    crate::cloud_sync::save_sync_config_to_store(&core.store, &sync_cfg).expect("save sync cfg");

    let (s1, mut out1) = HostSessionHandle::new_test_channel();
    let (s2, mut out2) = HostSessionHandle::new_test_channel();
    {
        let mut guard = core.hosts.write().expect("hosts");
        guard.get_mut(&h1_id).expect("h1").session = Some(s1);
        guard.get_mut(&h2_id).expect("h2").session = Some(s2);
    }

    // Opt out devbox via toggle
    let toggled = core
        .set_host_mesh_participate(&h2_id, false)
        .expect("opt out devbox");
    assert!(!toggled.mesh_participate);

    // First reconcile before initial cloud pull MUST keep removed_hosts empty (delete guard)
    let _ = core
        .runtime
        .block_on(core.reconcile_fleet_mesh_async(Some(&h1_id)));
    let sync_while_guarded = core.runtime.block_on(async {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(payload)) =
                tokio::time::timeout(Duration::from_millis(80), out1.recv()).await
            {
                let wire = match payload {
                    crate::OutboundPayload::Wire(w)
                    | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                    crate::OutboundPayload::Terminal(_) => continue,
                };
                if let WireMessage::SyncMeshMembers {
                    members,
                    removed_hosts,
                    ..
                } = wire
                {
                    return Some((members, removed_hosts));
                }
            }
        }
        None
    });
    let (members_guarded, removed_guarded) = sync_while_guarded.expect("sync guarded");
    assert!(members_guarded.is_empty());
    assert!(removed_guarded.is_empty());

    // Drain initial RevokeMeshToken frames
    let mut saw_revoke_on_h2 = false;
    while let Ok(payload) = out2.try_recv() {
        let wire = match payload {
            crate::OutboundPayload::Wire(w) | crate::OutboundPayload::ConfirmedWire(w, _) => w,
            _ => continue,
        };
        if matches!(wire, WireMessage::RevokeMeshToken { .. }) {
            saw_revoke_on_h2 = true;
        }
    }
    assert!(saw_revoke_on_h2, "opting out must emit RevokeMeshToken");

    // Drain any second guarded SyncMeshMembers frame emitted by the async reconcile
    // triggered inside `set_host_mesh_participate` before lifting the initial pull guard.
    while out1.try_recv().is_ok() {}

    // Once initial cloud pull finishes, reconcile sends the opt-out tombstone
    core.cloud_initial_pull_done.store(true, Ordering::SeqCst);
    let _ = core
        .runtime
        .block_on(core.reconcile_fleet_mesh_async(Some(&h1_id)));
    let sync_after_pull = core.runtime.block_on(async {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        let mut last_removed = None;
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(payload)) =
                tokio::time::timeout(Duration::from_millis(80), out1.recv()).await
            {
                let wire = match payload {
                    crate::OutboundPayload::Wire(w)
                    | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                    crate::OutboundPayload::Terminal(_) => continue,
                };
                if let WireMessage::SyncMeshMembers { removed_hosts, .. } = wire {
                    if removed_hosts.contains_key(&h2_id) {
                        return Some(removed_hosts);
                    }
                    last_removed = Some(removed_hosts);
                }
            }
        }
        last_removed
    });
    let removed_after_pull = sync_after_pull.expect("sync after pull");
    assert!(removed_after_pull.contains_key(&h2_id));
}

#[test]
fn is_pre_scoped_mesh_daemon_version_matrix() {
    assert!(OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.11.15"),
        Some(4)
    ));
    assert!(OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("v0.11.14"),
        Some(4)
    ));
    assert!(OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.11.15-rc1"),
        Some(4)
    ));
    assert!(OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.10.99"),
        Some(4)
    ));
    assert!(OrbitAppCore::is_pre_scoped_mesh_daemon(None, Some(3)));
    assert!(!OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.11.16"),
        Some(4)
    ));
    assert!(!OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.11.18"),
        Some(4)
    ));
    assert!(!OrbitAppCore::is_pre_scoped_mesh_daemon(
        Some("0.12.0"),
        Some(4)
    ));
    assert!(!OrbitAppCore::is_pre_scoped_mesh_daemon(None, Some(4)));
    assert!(!OrbitAppCore::is_pre_scoped_mesh_daemon(None, None));
}

#[test]
fn reconcile_fleet_mesh_mixed_version_preserves_legacy_peers_without_leaking_modern_master() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let closed_relay = core.runtime.block_on(async {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let a = l.local_addr().expect("addr");
        drop(l);
        a
    });

    let kp_modern = orbit_crypto::HostIdentityKeypair::generate().expect("kp_modern");
    let kp_legacy = orbit_crypto::HostIdentityKeypair::generate().expect("kp_legacy");
    let kp_fail = orbit_crypto::HostIdentityKeypair::generate().expect("kp_fail");
    let h_modern = kp_modern.host_id().expect("h_modern");
    let h_legacy = kp_legacy.host_id().expect("h_legacy");
    let h_fail = kp_fail.host_id().expect("h_fail");

    for (hid, name, pk, sec, ep) in [
        (
            &h_modern,
            "modern-node",
            &kp_modern.public_key_b64,
            "sec_modern",
            "ws://192.168.50.10:6868/ws",
        ),
        (
            &h_legacy,
            "legacy-mac",
            &kp_legacy.public_key_b64,
            "sec_legacy",
            "ws://192.168.50.11:6868/ws",
        ),
        (
            &h_fail,
            "modern-fail",
            &kp_fail.public_key_b64,
            "sec_modern_fail",
            "ws://192.168.50.12:6868/ws",
        ),
    ] {
        let offer = orbit_crypto::PairingOffer {
            host_id: hid.clone(),
            hostname: name.into(),
            label: None,
            daemon_pubkey_b64: pk.clone(),
            direct_endpoints: vec![ep.into()],
            relay_url: Some(format!("ws://{closed_relay}")),
            pairing_secret: sec.into(),
        };
        core.pair_host(&offer.to_qr_uri().expect("uri"))
            .expect("pair");
    }

    let (s_modern, mut out_modern) = HostSessionHandle::new_test_channel();
    let (s_legacy, mut out_legacy) = HostSessionHandle::new_test_channel();
    let (s_fail, mut out_fail) = HostSessionHandle::new_test_channel();
    {
        let mut guard = core.hosts.write().expect("hosts");
        for (hid, sess, ver) in [
            (&h_modern, s_modern.clone(), "0.11.16"),
            (&h_legacy, s_legacy.clone(), "0.11.15"),
            (&h_fail, s_fail.clone(), "0.11.16"),
        ] {
            let st = guard.get_mut(hid).expect("host state");
            st.connect_attempt_gen = st.connect_attempt_gen.wrapping_add(1);
            st.connecting_in_flight = false;
            if let Some(abort) = st.connect_abort.take() {
                abort.abort();
            }
            st.session = Some(sess);
            st.daemon_version = Some(ver.into());
            st.daemon_protocol_version = Some(4);
            st.profile.state = HostConnectionState::OnlineRelay;
        }
    }

    let mesh_id = core.active_mesh_id();
    let (
        synced_a,
        synced_members_a,
        saw_issue_on_legacy,
        synced_b,
        legacy_adds,
        saw_sync_mesh_on_legacy,
    ) = core.runtime.block_on(async {
        let s_fail_inj = s_fail.clone();
        let fail_task = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(50), out_fail.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    if let WireMessage::IssueMeshToken { request_id, .. } = wire {
                        s_fail_inj.inject_test_wire(WireMessage::RpcError {
                            request_id: Some(request_id),
                            code: "issue_failed".into(),
                            message: "denied".into(),
                        });
                        return out_fail;
                    }
                }
            }
            out_fail
        });

        let s_mod_inj = s_modern.clone();
        let mod_task = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            let mut captured = None;
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(50), out_modern.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    if let WireMessage::SyncMeshMembers {
                        request_id,
                        members,
                        ..
                    } = wire
                    {
                        captured = Some(members);
                        s_mod_inj.inject_test_wire(WireMessage::ConnectedHostsSnapshot {
                            request_id,
                            hosts: Vec::new(),
                        });
                        break;
                    }
                }
            }
            (out_modern, captured)
        });

        let started = std::time::Instant::now();
        let synced_a = core.reconcile_fleet_mesh_async(Some(&h_modern)).await;
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "0.11.15 peer must bypass 5s IssueMeshToken RPC timeout"
        );

        let mut out_fail = fail_task.await.expect("fail task");
        let (mut out_modern, synced_members_a) = mod_task.await.expect("mod task");

        let mut saw_issue_on_legacy = false;
        while let Ok(payload) = out_legacy.try_recv() {
            let wire = match payload {
                crate::OutboundPayload::Wire(w) | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                crate::OutboundPayload::Terminal(_) => continue,
            };
            if matches!(wire, WireMessage::IssueMeshToken { .. }) {
                saw_issue_on_legacy = true;
            }
        }
        while out_modern.try_recv().is_ok() {}
        while out_fail.try_recv().is_ok() {}

        // Subtest B: syncing TO a 0.11.15 target uses legacy AddConnectedHost without mesh_id/token_id
        let s_mod_inj = s_modern.clone();
        let mesh_clone = mesh_id.clone();
        let leg_clone = h_legacy.clone();
        let mod_task_b = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(50), out_modern.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    if let WireMessage::IssueMeshToken {
                        request_id,
                        mesh_id,
                        peer_host_id,
                        ..
                    } = wire
                    {
                        assert_eq!(mesh_id, mesh_clone);
                        assert_eq!(peer_host_id, leg_clone);
                        s_mod_inj.inject_test_wire(WireMessage::MeshTokenIssued {
                            request_id,
                            token: Box::new(orbit_protocol::MeshTokenSummary {
                                token_id: "mt_mod_to_leg".into(),
                                mesh_id,
                                peer_host_id,
                                label: "legacy-mac".into(),
                                allowed_host_ids: vec![],
                                created_at: chrono::Utc::now(),
                                expires_at: None,
                                revoked_at: None,
                                last_used_at: None,
                            }),
                            secret: "scoped_secret_for_legacy".into(),
                        });
                        break;
                    }
                }
            }
        });

        let s_fail_inj = s_fail.clone();
        let fail_task_b = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(50), out_fail.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    if let WireMessage::IssueMeshToken { request_id, .. } = wire {
                        s_fail_inj.inject_test_wire(WireMessage::RpcError {
                            request_id: Some(request_id),
                            code: "issue_failed".into(),
                            message: "denied".into(),
                        });
                        break;
                    }
                }
            }
        });

        let s_leg_inj = s_legacy.clone();
        let leg_task_b = tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
            let mut adds = Vec::new();
            let mut saw_sync_mesh = false;
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(payload)) =
                    tokio::time::timeout(Duration::from_millis(80), out_legacy.recv()).await
                {
                    let wire = match payload {
                        crate::OutboundPayload::Wire(w)
                        | crate::OutboundPayload::ConfirmedWire(w, _) => w,
                        crate::OutboundPayload::Terminal(_) => continue,
                    };
                    match wire {
                        WireMessage::SyncMeshMembers { .. } => {
                            saw_sync_mesh = true;
                        }
                        WireMessage::AddConnectedHost {
                            request_id,
                            pairing_uri,
                            mesh_id,
                            token_id,
                            ..
                        } => {
                            adds.push((pairing_uri, mesh_id, token_id));
                            s_leg_inj.inject_test_wire(WireMessage::ConnectedHostAdded {
                                request_id,
                                host: Box::new(orbit_protocol::ConnectedHostSummary {
                                    registration_id: "reg_modern".into(),
                                    host_id: None,
                                    label: "modern-node".into(),
                                    daemon_pubkey_b64: String::new(),
                                    direct_endpoints: vec![],
                                    relay_url: None,
                                    enabled: true,
                                    status: orbit_protocol::ConnectedHostStatus::Online,
                                    last_error: None,
                                    available_providers: vec![],
                                    hostname: None,
                                    daemon_version: None,
                                    updated_at: chrono::Utc::now(),
                                }),
                            });
                            break;
                        }
                        _ => {}
                    }
                }
            }
            (adds, saw_sync_mesh)
        });

        let synced_b = core.reconcile_fleet_mesh_async(Some(&h_legacy)).await;
        let _ = tokio::join!(mod_task_b, fail_task_b);
        let (legacy_adds, saw_sync_mesh_on_legacy) = leg_task_b.await.expect("leg task");
        (
            synced_a,
            synced_members_a,
            saw_issue_on_legacy,
            synced_b,
            legacy_adds,
            saw_sync_mesh_on_legacy,
        )
    });

    assert!(
        !saw_issue_on_legacy,
        "0.11.15 peer must not receive IssueMeshToken"
    );
    assert_eq!(synced_a, 1);
    let synced_members_a = synced_members_a.expect("SyncMeshMembers must reach h_modern");
    assert_eq!(synced_members_a.len(), 1);
    assert_eq!(synced_members_a[0].host_id, h_legacy);
    assert!(synced_members_a[0].token_id.is_none());
    assert_eq!(synced_members_a[0].auth_secret, "sec_legacy");
    assert!(
        !synced_members_a.iter().any(|m| m.host_id == h_fail),
        "modern peer failure must never fall back to master secret"
    );

    assert!(
        !saw_sync_mesh_on_legacy,
        "0.11.15 target must receive AddConnectedHost instead of SyncMeshMembers"
    );
    assert_eq!(synced_b, 1);
    assert_eq!(legacy_adds.len(), 1);
    let (uri, sent_mesh_id, sent_token_id) = &legacy_adds[0];
    assert!(sent_mesh_id.is_none());
    assert!(sent_token_id.is_none());
    let parsed = orbit_crypto::PairingOffer::from_qr_uri(uri).expect("parse legacy uri");
    assert_eq!(parsed.host_id, h_modern);
    assert_eq!(parsed.pairing_secret, "scoped_secret_for_legacy");
}

#[test]
fn connect_host_preempts_stalled_handshake_on_reconnect_and_network_change() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (bh_addr, bh_task) = core.runtime.block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind blackhole");
        let addr = listener.local_addr().expect("addr");
        let task = tokio::spawn(async move {
            let mut kept = Vec::new();
            while let Ok((sock, _)) = listener.accept().await {
                kept.push(sock);
            }
        });
        (addr, task)
    });

    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let host_id = kp.host_id().expect("id");
    let offer = orbit_crypto::PairingOffer {
        host_id: host_id.clone(),
        hostname: "blackhole-spark".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: vec!["ws://198.18.0.1:6868/ws".into()],
        relay_url: Some(format!("ws://{bh_addr}")),
        pairing_secret: "secret-preemption-test-1234".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let wait_gen = |min_gen: u64| -> (u64, HostConnectionState) {
        for _ in 0..50 {
            if let Ok(guard) = core.hosts.read()
                && let Some(h) = guard.get(&host_id)
                && h.connect_attempt_gen >= min_gen
                && h.connecting_in_flight
            {
                return (h.connect_attempt_gen, h.profile.state);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("timed out waiting for connect_attempt_gen >= {min_gen}");
    };

    let (gen1, state1) = wait_gen(1);
    assert_eq!(state1, HostConnectionState::ConnectingRelay);

    core.reconnect_host_async(host_id.clone());
    let (gen2, state2) = wait_gen(gen1 + 1);
    assert_eq!(state2, HostConnectionState::ConnectingRelay);

    core.update_host_config(
        &host_id,
        None,
        Some(HostRouteMode::RelayOnly),
        None,
        None,
        None,
        None,
        true,
    )
    .expect("update_host_config");
    let (gen3, state3) = wait_gen(gen2 + 1);
    assert_eq!(state3, HostConnectionState::ConnectingRelay);

    core.on_network_changed();
    let (gen4, state4) = wait_gen(gen3 + 1);
    assert_eq!(state4, HostConnectionState::ConnectingRelay);
    assert!(gen1 < gen2 && gen2 < gen3 && gen3 < gen4);

    core.remove_host(&host_id).expect("remove host");
    std::thread::sleep(Duration::from_millis(40));
    assert!(core.host_detail(&host_id).is_none());
    bh_task.abort();
}

#[test]
fn connect_all_hosts_preserves_online_and_connecting_hosts_and_dials_disconnected() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (bh_addr, bh_task) = core.runtime.block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind blackhole");
        let addr = listener.local_addr().expect("addr");
        let task = tokio::spawn(async move {
            let mut kept = Vec::new();
            while let Ok((sock, _)) = listener.accept().await {
                kept.push(sock);
            }
        });
        (addr, task)
    });

    let add_host = |name: &str| -> String {
        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
        let host_id = kp.host_id().expect("id");
        let profile = SavedHostProfile {
            host_id: host_id.clone(),
            hostname: name.into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::RelayOnly,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: kp.public_key_b64,
            direct_endpoints: vec![],
            relay_url: Some(format!("ws://{bh_addr}")),
            pairing_secret: format!("secret-{name}"),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        };
        core.hosts
            .write()
            .expect("hosts")
            .insert(host_id.clone(), HostMemoryState::new(profile));
        host_id
    };

    let online_id = add_host("online-host");
    let connecting_id = add_host("connecting-host");
    let offline_id = add_host("offline-host");

    let (online_session, _online_rx) = HostSessionHandle::new_test_channel();
    {
        let mut guard = core.hosts.write().expect("hosts");
        let online = guard.get_mut(&online_id).expect("online");
        online.profile.state = HostConnectionState::OnlineRelay;
        online.session = Some(online_session);
        online.session_gen = 7;
        online.connect_attempt_gen = 3;

        let connecting = guard.get_mut(&connecting_id).expect("connecting");
        connecting.profile.state = HostConnectionState::ConnectingRelay;
        connecting.connecting_in_flight = true;
        connecting.connect_started_at = Some(std::time::Instant::now());
        connecting.connect_attempt_gen = 5;
    }

    core.connect_all_hosts();

    let guard = core.hosts.read().expect("hosts");
    let online = guard.get(&online_id).expect("online");
    assert_eq!(online.profile.state, HostConnectionState::OnlineRelay);
    assert!(online.session.is_some());
    assert_eq!(online.session_gen, 7);
    assert_eq!(online.connect_attempt_gen, 3);

    let connecting = guard.get(&connecting_id).expect("connecting");
    assert_eq!(
        connecting.profile.state,
        HostConnectionState::ConnectingRelay
    );
    assert!(connecting.connecting_in_flight);
    assert_eq!(connecting.connect_attempt_gen, 5);

    let offline = guard.get(&offline_id).expect("offline");
    assert_eq!(offline.profile.state, HostConnectionState::ConnectingRelay);
    assert!(offline.connecting_in_flight);
    assert_eq!(offline.connect_attempt_gen, 1);
    drop(guard);

    let _ = core.remove_host(&online_id);
    let _ = core.remove_host(&connecting_id);
    let _ = core.remove_host(&offline_id);
    bh_task.abort();
}

#[test]
fn stage_cache_build_drops_hosts_lock_and_tail_jump_replaces_stale_window() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let host_id = "h_stage_tail";
    let agent_id = "ag_stage_tail";
    let now = Utc::now();

    let make_ev = |seq: u64, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: agent_id.into(),
        turn_id: Some(format!("turn_{seq}")),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: format!("u_{seq}"),
            text: text.into(),
            badges: Vec::new(),
        },
    };

    let stale_evs: Vec<TimelineEvent> = (1..=10)
        .map(|s| make_ev(s, &format!("stale {s}")))
        .collect();
    core.store
        .upsert_replica_timeline_events_batch_for_host(host_id, &stale_evs)
        .expect("seed replica");

    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "tail-host".into(),
            custom_name: Some("Tail Host".into()),
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: "secret".into(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            agent_id.into(),
            AgentSummary {
                agent_id: agent_id.into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Tail Test".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 500,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 10,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
        );
        mem.timelines.insert(agent_id.into(), stale_evs.into());
        mem.mark_stage_dirty(agent_id, 0, true);
        hosts.insert(host_id.into(), mem);
    }

    // Verify lock-split stage build succeeds cleanly and concurrent read lock isn't held across computation.
    let stage1 = core.agent_stage(host_id, agent_id);
    assert_eq!(stage1.turns.len(), 10);

    // Simulate stale-cursor TimelineCatchup jumping from seq 10 -> 491..500 with has_older_history=true.
    let jump_evs: Vec<TimelineEvent> = (491..=500)
        .map(|s| make_ev(s, &format!("fresh tail {s}")))
        .collect();
    core.handle_inbound_wire(
        host_id,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent_id.into(),
            events: jump_evs,
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
        },
    );

    let stage2 = core.agent_stage(host_id, agent_id);
    assert_eq!(
        stage2.turns.len(),
        10,
        "stale pre-gap turns must be replaced on tail jump"
    );
    assert_eq!(stage2.latest_seq, 500);
    assert!(
        core.hosts
            .read()
            .expect("hosts")
            .get(host_id)
            .expect("mem")
            .timeline_has_older
            .get(agent_id)
            .copied()
            .unwrap_or(false),
        "timeline_has_older must stay true after tail jump"
    );
    let (replica_after, _) = core
        .store
        .fetch_replica_timeline_tail(agent_id, 50)
        .expect("replica");
    assert_eq!(
        replica_after.first().map(|e| e.seq),
        Some(491),
        "replica must discard pre-gap stale rows on tail jump"
    );
}

#[test]
fn archive_and_delete_agent_cascade_archive_cross_host_subagents_and_clear_needs_you() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let now = Utc::now();

    let make_host_state = |host_id: &str, name: &str| {
        HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: name.into(),
            custom_name: Some(name.into()),
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "secret".into(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        })
    };

    let make_agent = |agent_id: &str,
                      parent_host: Option<&str>,
                      parent_agent: Option<&str>,
                      status: AgentStatus,
                      labels: HashMap<String, String>| {
        AgentSummary {
            agent_id: agent_id.into(),
            workspace_id: format!("ws_{agent_id}"),
            cwd: "/home/user/proj".into(),
            title: agent_id.into(),
            provider: ProviderKind::Antigravity,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status,
            parent_agent_id: parent_agent.map(ToOwned::to_owned),
            parent_host_id: parent_host.map(ToOwned::to_owned),
            latest_seq: 10,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 10,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }
    };

    let mut host_a = make_host_state("host_zyh", "zyh");
    let mut host_b = make_host_state("host_spark", "spark-8a6c");

    let mut sub_labels = HashMap::new();
    sub_labels.insert("orbit.session_tier".into(), "subagent".into());
    let mut open_tab_labels = sub_labels.clone();
    open_tab_labels.insert("orbit.open_tab.pane1".into(), "true".into());
    let mut conv_labels = HashMap::new();
    conv_labels.insert("orbit.session_tier".into(), "conversation".into());

    host_a.agents.insert(
        "ag_parent_del".into(),
        make_agent(
            "ag_parent_del",
            None,
            None,
            AgentStatus::Idle,
            conv_labels.clone(),
        ),
    );
    host_a.agents.insert(
        "ag_parent_arch".into(),
        make_agent(
            "ag_parent_arch",
            None,
            None,
            AgentStatus::Idle,
            conv_labels.clone(),
        ),
    );

    // Stuck cross-host subagent of ag_parent_del (exactly the spark-8a6c scenario!)
    host_b.agents.insert(
        "ag_child_stuck".into(),
        make_agent(
            "ag_child_stuck",
            Some("host_zyh"),
            Some("ag_parent_del"),
            AgentStatus::AwaitingPermission {
                turn_id: "t1".into(),
                request_id: "perm_stuck".into(),
            },
            sub_labels.clone(),
        ),
    );
    // Open-tab cross-host subagent must NOT be silently archived
    host_b.agents.insert(
        "ag_child_opentab".into(),
        make_agent(
            "ag_child_opentab",
            Some("host_zyh"),
            Some("ag_parent_del"),
            AgentStatus::Idle,
            open_tab_labels,
        ),
    );
    // Cross-host subagent of ag_parent_arch
    host_b.agents.insert(
        "ag_child_arch".into(),
        make_agent(
            "ag_child_arch",
            Some("host_zyh"),
            Some("ag_parent_arch"),
            AgentStatus::AwaitingPermission {
                turn_id: "t2".into(),
                request_id: "perm_stuck_2".into(),
            },
            sub_labels,
        ),
    );
    // Unrelated top-level conversation on host_b must remain untouched
    host_b.agents.insert(
        "ag_unrelated".into(),
        make_agent("ag_unrelated", None, None, AgentStatus::Idle, conv_labels),
    );

    {
        let mut guard = core.hosts.write().expect("hosts write");
        guard.insert("host_zyh".into(), host_a);
        guard.insert("host_spark".into(), host_b);
    }

    // Internal subagents NEVER leak into Personal Agent's Conversation-dimension `needs_you`
    // (their permission gates bubble onto their root Conversation in the Left Sidebar instead).
    let before = core.personal_agent_briefing(None);
    assert_eq!(
        before.counts.needs_you, 0,
        "internal cross-host subagents must never enter Personal Agent needs_you"
    );
    let sidebar_before = core.fleet_sidebar(
        crate::sidebar::SidebarProjectSort::Recent,
        crate::sidebar::SidebarThreadFilter::All,
        "",
        None,
        None,
        None,
    );
    assert_eq!(
        sidebar_before.needs_attention.len(),
        2,
        "both parent conversations should surface in Left Sidebar needs_attention while subagents await approval"
    );

    // 1. Deleting ag_parent_del on host_zyh must cascade-archive ag_child_stuck on host_spark
    core.delete_agent("host_zyh", "ag_parent_del");
    {
        let guard = core.hosts.read().expect("hosts read");
        let spark = guard.get("host_spark").expect("spark");
        let stuck = spark.agents.get("ag_child_stuck").expect("stuck");
        assert!(stuck.archived_at.is_some());
        assert_eq!(stuck.status, AgentStatus::Closed);
        let opentab = spark.agents.get("ag_child_opentab").expect("opentab");
        assert!(opentab.archived_at.is_none());
        let unrelated = spark.agents.get("ag_unrelated").expect("unrelated");
        assert!(unrelated.archived_at.is_none());
    }
    assert_eq!(core.personal_agent_briefing(None).counts.needs_you, 0);
    assert_eq!(
        core.fleet_sidebar(
            crate::sidebar::SidebarProjectSort::Recent,
            crate::sidebar::SidebarThreadFilter::All,
            "",
            None,
            None,
            None,
        )
        .needs_attention
        .len(),
        1
    );

    // 2. Archiving ag_parent_arch on host_zyh must cascade-archive ag_child_arch on host_spark
    core.archive_agent("host_zyh", "ag_parent_arch");
    {
        let guard = core.hosts.read().expect("hosts read");
        let spark = guard.get("host_spark").expect("spark");
        let child_arch = spark.agents.get("ag_child_arch").expect("child_arch");
        assert!(child_arch.archived_at.is_some());
        assert_eq!(child_arch.status, AgentStatus::Closed);
    }
    assert_eq!(core.personal_agent_briefing(None).counts.needs_you, 0);
    assert!(
        core.fleet_sidebar(
            crate::sidebar::SidebarProjectSort::Recent,
            crate::sidebar::SidebarThreadFilter::All,
            "",
            None,
            None,
            None,
        )
        .needs_attention
        .is_empty(),
        "Left Sidebar needs_attention must drop to 0 once cross-host subagents are cascaded"
    );
}

#[test]
fn mark_agent_read_clears_errored_conversation_from_personal_agent_needs_you() {
    let core = Arc::new(OrbitAppCore::open_in_memory_with_discovery(false).expect("core"));
    let now = Utc::now();
    let mut host = HostMemoryState::new(SavedHostProfile {
        host_id: "host_err".into(),
        hostname: "devbox".into(),
        custom_name: Some("devbox".into()),
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "secret".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    let mut conv_labels = HashMap::new();
    conv_labels.insert("orbit.session_tier".into(), "conversation".into());
    host.agents.insert(
        "ag_err_conv".into(),
        AgentSummary {
            agent_id: "ag_err_conv".into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp/proj".into(),
            title: "Build pipeline".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Error {
                message: "API 503".into(),
                recoverable: true,
            },
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 12,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: conv_labels,
            attention: AttentionState::Error,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 8,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        },
    );
    core.hosts
        .write()
        .expect("hosts write")
        .insert("host_err".into(), host);

    let before = core.personal_agent_briefing(None);
    assert_eq!(before.counts.needs_you, 1);
    assert_eq!(before.needs_you[0].agent_id, "ag_err_conv");

    core.mark_agent_read("host_err", "ag_err_conv");

    let after = core.personal_agent_briefing(None);
    assert_eq!(
        after.counts.needs_you, 0,
        "viewing or dismissing an errored conversation via mark_agent_read must immediately clear it from Personal Agent needs_you"
    );
    assert!(after.needs_you.is_empty());
}

#[test]
fn host_detail_agents_and_monotonic_human_prompt_merge_stay_consistent_across_reconnect() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let host_id = "host_sort_test";
    let t_create_a = chrono::DateTime::parse_from_rfc3339("2026-12-01T08:00:00Z")
        .expect("ts")
        .with_timezone(&chrono::Utc);
    let t_create_b = chrono::DateTime::parse_from_rfc3339("2026-12-01T09:00:00Z")
        .expect("ts")
        .with_timezone(&chrono::Utc);
    let t_human_a = chrono::DateTime::parse_from_rfc3339("2026-12-01T11:00:00Z")
        .expect("ts")
        .with_timezone(&chrono::Utc);
    let t_human_b = chrono::DateTime::parse_from_rfc3339("2026-12-01T10:00:00Z")
        .expect("ts")
        .with_timezone(&chrono::Utc);
    let t_noise_b = chrono::DateTime::parse_from_rfc3339("2026-12-01T15:00:00Z")
        .expect("ts")
        .with_timezone(&chrono::Utc);

    let mk_ag = |id: &str,
                 created: chrono::DateTime<chrono::Utc>,
                 updated: chrono::DateTime<chrono::Utc>,
                 human: Option<chrono::DateTime<chrono::Utc>>| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_peer".into(),
        cwd: "/repo".into(),
        title: id.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: created,
        updated_at: updated,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(updated),
        last_human_prompt_at: human,
        queued_prompts: Vec::new(),
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    {
        let mut guard = core.hosts.write().expect("hosts write");
        let host = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "test-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_sort".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        guard.insert(host_id.into(), host);
    }

    // Initial snapshot: ag_a has newer last_human_prompt_at (11:00) than ag_b (10:00),
    // while ag_b has a much newer updated_at (15:00).
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![
                mk_ag("ag_b", t_create_b, t_noise_b, Some(t_human_b)),
                mk_ag("ag_a", t_create_a, t_human_a, Some(t_human_a)),
            ],
        },
    );

    let detail = core.host_detail(host_id).expect("detail");
    let order: Vec<&str> = detail.agents.iter().map(|a| a.agent_id.as_str()).collect();
    assert_eq!(
        order,
        vec!["ag_a", "ag_b"],
        "HostDetailView.agents (consumed by iOS/Android/Harmony peer lists) must sort by last_human_prompt_at DESC"
    );

    // Stale AgentUpdated / reconnect snapshot with None or older last_human_prompt_at must NEVER regress ag_a.
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentUpdated {
            agent: Box::new(mk_ag("ag_a", t_create_a, t_noise_b, Some(t_human_b))),
        },
    );
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![
                mk_ag("ag_b", t_create_b, t_noise_b, Some(t_human_b)),
                mk_ag("ag_a", t_create_a, t_noise_b, None),
            ],
        },
    );
    let detail_after_stale = core.host_detail(host_id).expect("detail after stale");
    let ag_a_after = detail_after_stale
        .agents
        .iter()
        .find(|a| a.agent_id == "ag_a")
        .expect("ag_a");
    assert_eq!(
        ag_a_after.last_human_prompt_at_rfc3339.as_deref(),
        Some(t_human_a.to_rfc3339().as_str()),
        "client-core must preserve last_human_prompt_at monotonically across stale updates and reconnect snapshots"
    );
    assert_eq!(
        detail_after_stale
            .agents
            .iter()
            .map(|a| a.agent_id.as_str())
            .collect::<Vec<_>>(),
        vec!["ag_a", "ag_b"]
    );
}

#[test]
fn quota_refresh_helper_enforces_debounce_and_connect_cooldown() {
    let mut last_sent = None;
    let t0 = std::time::Instant::now();

    assert!(should_send_quota_refresh(
        &mut last_sent,
        t0,
        EXPLICIT_QUOTA_REFRESH_DEBOUNCE
    ));
    assert!(!should_send_quota_refresh(
        &mut last_sent,
        t0 + Duration::from_secs(4),
        EXPLICIT_QUOTA_REFRESH_DEBOUNCE
    ));
    assert!(should_send_quota_refresh(
        &mut last_sent,
        t0 + EXPLICIT_QUOTA_REFRESH_DEBOUNCE,
        EXPLICIT_QUOTA_REFRESH_DEBOUNCE
    ));

    let t1 = t0 + EXPLICIT_QUOTA_REFRESH_DEBOUNCE;
    assert!(!should_send_quota_refresh(
        &mut last_sent,
        t1 + Duration::from_secs(29),
        CONNECT_QUOTA_REFRESH_COOLDOWN
    ));
    assert!(should_send_quota_refresh(
        &mut last_sent,
        t1 + CONNECT_QUOTA_REFRESH_COOLDOWN,
        CONNECT_QUOTA_REFRESH_COOLDOWN
    ));

    // Verify OrbitAppCore::refresh_quotas suppresses rapid back-to-back dispatches.
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_quota_debounce";
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        guard.insert(
            host_id.into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: host_id.into(),
                hostname: "Debounce Host".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk_debounce".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::Disconnected,
            }),
        );
    }

    core.refresh_quotas(host_id);
    core.refresh_quotas(host_id);
    core.refresh_quotas(host_id);

    let queued = {
        let guard = core.hosts.read().expect("hosts lock");
        guard
            .get(host_id)
            .expect("host exists")
            .transient_requests
            .iter()
            .filter(|m| matches!(m, WireMessage::RefreshQuotas { .. }))
            .count()
    };
    assert_eq!(
        queued, 1,
        "rapid repeated refresh_quotas calls must be debounced to a single RefreshQuotas frame"
    );
}

#[test]
fn composer_draft_updated_emits_only_draft_notification_and_ignores_stale_revision() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_draft_sync";
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        guard.insert(
            host_id.into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: host_id.into(),
                hostname: "Draft Host".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk_draft".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            }),
        );
    }

    struct DraftSub(std::sync::Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for DraftSub {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }
    let sub = Arc::new(DraftSub(std::sync::Mutex::new(Vec::new())));
    core.subscribe(sub.clone());

    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftUpdated {
            draft: Box::new(orbit_protocol::ComposerDraftState {
                scope_key: "ag_1".into(),
                text: "hello remote".into(),
                config: None,
                revision: 5,
                updated_at_ms: 5_000,
                origin_client_id: Some("other_device".into()),
            }),
        },
    );

    {
        let mut events = sub.0.lock().expect("lock");
        assert_eq!(
            events.len(),
            1,
            "composer draft update must emit ONLY ComposerDraftChanged (zero Fleet/Host/Timeline churn)"
        );
        match events.pop().expect("event") {
            CoreNotification::ComposerDraftChanged {
                host_id: h,
                scope_key,
                ..
            } => {
                assert_eq!(h, host_id);
                assert_eq!(scope_key, "ag_1");
            }
            other => panic!("expected only ComposerDraftChanged, got {other:?}"),
        }
    }
    assert_eq!(
        core.synced_composer_draft(host_id, "ag_1")
            .expect("cached draft")
            .text,
        "hello remote"
    );

    // Stale revision must be dropped with zero notification
    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftUpdated {
            draft: Box::new(orbit_protocol::ComposerDraftState {
                scope_key: "ag_1".into(),
                text: "stale text".into(),
                config: None,
                revision: 4,
                updated_at_ms: 4_000,
                origin_client_id: Some("other_device".into()),
            }),
        },
    );
    assert!(sub.0.lock().expect("lock").is_empty());
    assert_eq!(
        core.synced_composer_draft(host_id, "ag_1")
            .expect("cached draft unchanged")
            .text,
        "hello remote"
    );
}

#[test]
fn pending_agent_config_guard_prevents_stale_flicker_and_rolls_back_on_rpc_error() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_cfg_guard";
    let now = Utc::now();
    let initial_agent = AgentSummary {
        agent_id: "ag_guard".into(),
        workspace_id: "ws_guard".into(),
        cwd: "/tmp/repo".into(),
        title: "Guard Test".into(),
        provider: ProviderKind::Codex,
        model: Some("gpt-5.4".into()),
        effort: Some(ReasoningEffort::Medium),
        fast_mode: true,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        queued_prompts: vec![],
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        let mut host = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "Guard Host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_guard".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        host.agents.insert("ag_guard".into(), initial_agent.clone());
        guard.insert(host_id.into(), host);
    }

    // Optimistically change model + effort + fast_mode atomically
    core.set_agent_config_with_fast_mode(
        host_id,
        "ag_guard",
        Some("o3".into()),
        Some(ReasoningEffort::High),
        Some(false),
    );

    let request_id = {
        let guard = core.hosts.read().expect("hosts lock");
        let host = guard.get(host_id).expect("host");
        let ag = host.agents.get("ag_guard").expect("agent");
        assert_eq!(ag.model.as_deref(), Some("o3"));
        assert_eq!(ag.effort, Some(ReasoningEffort::High));
        assert!(!ag.fast_mode);
        host.pending_config_guards
            .get("ag_guard")
            .expect("guard installed")
            .req_id
    };

    // An intermediate stale AgentUpdated with old model must NOT flicker back to gpt-5.4
    let mut stale = initial_agent.clone();
    stale.latest_seq = 2;
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentUpdated {
            agent: Box::new(stale),
        },
    );
    {
        let guard = core.hosts.read().expect("hosts lock");
        let ag = guard
            .get(host_id)
            .expect("host")
            .agents
            .get("ag_guard")
            .expect("agent");
        assert_eq!(
            ag.model.as_deref(),
            Some("o3"),
            "pending guard must suppress stale model flicker"
        );
        assert_eq!(ag.effort, Some(ReasoningEffort::High));
        assert!(!ag.fast_mode);
    }

    // Matching RpcError rolls back cleanly to authoritative server values
    core.handle_inbound_wire(
        host_id,
        WireMessage::RpcError {
            request_id: Some(request_id),
            code: "invalid_model".into(),
            message: "rejected".into(),
        },
    );
    {
        let guard = core.hosts.read().expect("hosts lock");
        let host = guard.get(host_id).expect("host");
        assert!(!host.pending_config_guards.contains_key("ag_guard"));
        let ag = host.agents.get("ag_guard").expect("agent");
        assert_eq!(ag.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(ag.effort, Some(ReasoningEffort::Medium));
        assert!(ag.fast_mode);
    }
}

#[test]
fn sync_composer_draft_respects_host_capability_flag() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_cap_gate";
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        let mut host = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "Legacy Host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_cap".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        host.composer_draft_sync_supported = false;
        guard.insert(host_id.into(), host);
    }

    // Legacy daemon without composer_draft_sync_supported must never queue coalesced drafts
    core.sync_composer_draft(host_id, "ag_1", "ignored on old daemon", None, false);
    assert!(
        core.draft_coalescer
            .pending
            .lock()
            .expect("lock")
            .is_empty(),
        "legacy daemon without composer_draft_sync_supported must not enqueue coalesced drafts"
    );
    assert_eq!(
        core.hosts
            .read()
            .expect("lock")
            .get(host_id)
            .expect("host")
            .composer_draft_client_seq
            .get("ag_1")
            .copied()
            .unwrap_or(0),
        0
    );

    // Enabling capability updates HostCardView advertisement cleanly
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        guard
            .get_mut(host_id)
            .expect("host")
            .composer_draft_sync_supported = true;
    }
    assert!(
        core.host_detail(host_id)
            .expect("detail")
            .host
            .composer_draft_sync_supported,
        "HostCardView must advertise composer_draft_sync_supported"
    );
}

#[test]
fn composer_draft_clear_cancels_coalescer_diffs_empty_snapshot_and_preserves_submit_clear() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_draft_clear_edge";
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        let mut host = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "Clear Edge Host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_clear".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        host.composer_draft_sync_supported = true;
        host.last_sent_composer_draft
            .insert("ag_1".into(), (String::new(), None));
        guard.insert(host_id.into(), host);
    }

    // 1. P0-2: Rapid type then one-shot delete back to last_sent cancels queued coalescer frame
    //    even without an active wire session by priming `pending` directly and verifying
    //    `sync_composer_draft` removes it when returning to unchanged `""`.
    {
        let mut pending = core.draft_coalescer.pending.lock().expect("pending lock");
        pending.insert(
            (host_id.into(), "ag_1".into()),
            PendingComposerDraftSend {
                scope_key: "ag_1".into(),
                text: "stale typed text".into(),
                config: None,
                updated_at_ms: 100,
                due_at: std::time::Instant::now() + Duration::from_secs(10),
            },
        );
    }
    core.sync_composer_draft(host_id, "ag_1", "", None, true);
    assert!(
        !core
            .draft_coalescer
            .pending
            .lock()
            .expect("pending lock")
            .contains_key(&(host_id.into(), "ag_1".into())),
        "returning to last_sent empty string must cancel pending non-empty coalescer entry"
    );

    // 2. Submit clear preservation: `cancel_non_empty_pending_composer_draft` cancels non-empty
    //    stale typing frames but preserves an explicit empty clear queued right before submit.
    {
        let mut pending = core.draft_coalescer.pending.lock().expect("pending lock");
        pending.insert(
            (host_id.into(), "ag_clear".into()),
            PendingComposerDraftSend {
                scope_key: "ag_clear".into(),
                text: String::new(),
                config: None,
                updated_at_ms: 200,
                due_at: std::time::Instant::now(),
            },
        );
        pending.insert(
            (host_id.into(), "ag_stale".into()),
            PendingComposerDraftSend {
                scope_key: "ag_stale".into(),
                text: "unsent typing".into(),
                config: None,
                updated_at_ms: 200,
                due_at: std::time::Instant::now() + Duration::from_secs(10),
            },
        );
    }
    core.cancel_non_empty_pending_composer_draft(host_id, "ag_clear");
    core.cancel_non_empty_pending_composer_draft(host_id, "ag_stale");
    {
        let pending = core.draft_coalescer.pending.lock().expect("pending lock");
        assert!(
            pending.contains_key(&(host_id.into(), "ag_clear".into())),
            "explicit empty clear frame must be preserved across submit"
        );
        assert!(
            !pending.contains_key(&(host_id.into(), "ag_stale".into())),
            "stale non-empty typing frame must be cancelled on submit"
        );
    }

    // 3. P0-3 & daemon-restart revision reset: empty snapshot notifies removed scopes, and
    //    resetting session state clears cached revisions so post-restart rev=1 applies.
    struct DraftSub(std::sync::Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for DraftSub {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }
    let sub = Arc::new(DraftSub(std::sync::Mutex::new(Vec::new())));
    core.subscribe(sub.clone());

    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftUpdated {
            draft: Box::new(orbit_protocol::ComposerDraftState {
                scope_key: "ag_1".into(),
                text: "typed on desktop".into(),
                config: None,
                revision: 42,
                updated_at_ms: 42_000,
                origin_client_id: Some("desktop_a".into()),
            }),
        },
    );
    sub.0.lock().expect("lock").clear();

    // Empty snapshot on reconnect must emit ComposerDraftChanged for removed scope `ag_1`
    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftsSnapshot { drafts: vec![] },
    );
    {
        let events = sub.0.lock().expect("lock");
        assert!(
            events.iter().any(|ev| matches!(
                ev,
                CoreNotification::ComposerDraftChanged { host_id: h, scope_key, .. }
                    if h == host_id && scope_key == "ag_1"
            )),
            "empty ComposerDraftsSnapshot must notify previously-synced scope removal, got {events:?}"
        );
    }
    assert!(core.synced_composer_draft(host_id, "ag_1").is_none());

    // Re-insert rev=42, simulate disconnect reset, then verify daemon restart rev=1 applies!
    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftUpdated {
            draft: Box::new(orbit_protocol::ComposerDraftState {
                scope_key: "ag_1".into(),
                text: "before restart".into(),
                config: None,
                revision: 42,
                updated_at_ms: 42_000,
                origin_client_id: Some("desktop_a".into()),
            }),
        },
    );
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        let host = guard.get_mut(host_id).expect("host");
        reset_host_composer_draft_session_state(host);
    }
    core.handle_inbound_wire(
        host_id,
        WireMessage::ComposerDraftUpdated {
            draft: Box::new(orbit_protocol::ComposerDraftState {
                scope_key: "ag_1".into(),
                text: "after restart".into(),
                config: None,
                revision: 1,
                updated_at_ms: 43_000,
                origin_client_id: Some("desktop_a".into()),
            }),
        },
    );
    assert_eq!(
        core.synced_composer_draft(host_id, "ag_1")
            .expect("post-restart draft applied")
            .text,
        "after restart"
    );
}

#[test]
fn send_prompt_failed_notice_pruned_on_committed_prompt_and_preserves_running_turn() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "host_late_ack_prune";
    let now = Utc::now();
    let req_id = Uuid::new_v4();
    let mut agent = AgentSummary {
        agent_id: "ag_late".into(),
        workspace_id: "ws_late".into(),
        cwd: "/tmp/repo".into(),
        title: "Late Ack Test".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "turn_real_1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        queued_prompts: vec![],
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    {
        let mut guard = core.hosts.write().expect("hosts lock");
        let mut host = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "Late Ack Host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_late".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        host.agents.insert("ag_late".into(), agent.clone());
        host.agent_req_by_req_id.insert(req_id, "ag_late".into());
        guard.insert(host_id.into(), host);
    }

    // 1. Follow-up `send_prompt_failed` while agent is running a real turn must NOT clobber
    //    `Running { turn_id: "turn_real_1" }` back to Idle, and records the seq==0 Notice.
    core.handle_inbound_wire(
        host_id,
        WireMessage::RpcError {
            request_id: Some(req_id),
            code: "send_prompt_failed".into(),
            message: "timed out waiting for driver delivery acknowledgment for `u_late_1`".into(),
        },
    );
    {
        let guard = core.hosts.read().expect("hosts lock");
        let host = guard.get(host_id).expect("host");
        assert_eq!(
            host.agents.get("ag_late").expect("agent").status,
            AgentStatus::Running {
                turn_id: "turn_real_1".into(),
            },
            "send_prompt_failed must not clobber an active real turn status"
        );
        let tl = host.timelines.get("ag_late").expect("timeline");
        assert!(
                tl.iter().any(|ev| ev.seq == 0
                    && matches!(&ev.payload, TimelinePayload::Notice { message, .. } if message.contains("u_late_1"))),
                "expected seq==0 send_prompt_failed notice before commit"
            );
    }

    // 2. When the daemon's autonomous late-delivery finalizer commits authoritative
    //    `UserPrompt { message_id: "u_late_1" }` (seq > 0), the stale seq==0 error notice
    //    must be pruned automatically.
    agent.latest_seq = 2;
    core.handle_inbound_wire(
        host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 2,
                epoch: 0,
                agent_id: "ag_late".into(),
                turn_id: Some("turn_late_1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_late_1".into(),
                    text: "hello".into(),
                    badges: vec![],
                },
            }),
        },
    );
    {
        let guard = core.hosts.read().expect("hosts lock");
        let tl = guard
            .get(host_id)
            .expect("host")
            .timelines
            .get("ag_late")
            .expect("timeline");
        assert!(
                !tl.iter().any(|ev| ev.seq == 0
                    && matches!(&ev.payload, TimelinePayload::Notice { message, .. } if message.contains("send_prompt_failed"))),
                "authoritative UserPrompt commit must prune stale client-local send_prompt_failed notice"
            );
    }
}

#[test]
fn dual_path_ui_prefs_sync_reconciles_daemon_and_seed_without_clobbering_newer_remote() {
    let core = OrbitAppCore::open_in_memory().expect("open core");

    // 1. Seed legacy local defaults (receives ts=1, only_if_unset)
    let seeded = core
        .seed_ui_preferences_if_unset(orbit_protocol::ClientUiPreferencesPatch {
            sidebar_sort_mode: Some(orbit_protocol::SidebarSortMode::Recent),
            active_turn_send_behavior: Some(orbit_protocol::ActiveTurnSendBehavior::Queue),
            collapsed_project_ids: Some(std::collections::BTreeMap::from([(
                "proj_seed".to_string(),
                true,
            )])),
            ..Default::default()
        })
        .expect("seed ui prefs");
    assert_eq!(
        seeded.sidebar_sort_mode,
        orbit_protocol::SidebarSortMode::Recent
    );
    assert_eq!(seeded.collapsed_project_ids, vec!["proj_seed".to_string()]);

    // 2. Simulate Channel 1 Daemon sync carrying newer explicit changes from another device
    let mut remote_prefs = orbit_protocol::ClientUiPrefsState::default();
    remote_prefs.apply_patch(
        orbit_protocol::ClientUiPreferencesPatch {
            sidebar_sort_mode: Some(orbit_protocol::SidebarSortMode::Alphabetical),
            sidebar_filter_mode: Some(orbit_protocol::SidebarFilterMode::ActiveUnread),
            active_turn_send_behavior: Some(orbit_protocol::ActiveTurnSendBehavior::Steer),
            collapsed_workspace_ids: Some(std::collections::BTreeMap::from([(
                "ws_remote".to_string(),
                true,
            )])),
            ..Default::default()
        },
        1_796_000_000_000,
        false,
    );
    let host_sync = orbit_protocol::HostSyncState {
        client_ui_prefs: Some(remote_prefs),
        updated_at_ms: 1_796_000_000_000,
        ..Default::default()
    };
    core.reconcile_host_sync_state("host_a", host_sync, true);

    let after_remote = core.ui_preferences();
    assert_eq!(
        after_remote.sidebar_sort_mode,
        orbit_protocol::SidebarSortMode::Alphabetical,
        "real remote timestamp must beat ts=1 seeded legacy value"
    );
    assert_eq!(
        after_remote.sidebar_filter_mode,
        orbit_protocol::SidebarFilterMode::ActiveUnread
    );
    assert_eq!(
        after_remote.active_turn_send_behavior,
        orbit_protocol::ActiveTurnSendBehavior::Steer
    );
    assert_eq!(
        after_remote.collapsed_project_ids,
        vec!["proj_seed".to_string()]
    );
    assert_eq!(
        after_remote.collapsed_workspace_ids,
        vec!["ws_remote".to_string()]
    );

    // 3. Re-seeding afterwards must NOT overwrite already-populated remote fields
    let after_reseed = core
        .seed_ui_preferences_if_unset(orbit_protocol::ClientUiPreferencesPatch {
            sidebar_sort_mode: Some(orbit_protocol::SidebarSortMode::Recent),
            active_turn_send_behavior: Some(orbit_protocol::ActiveTurnSendBehavior::Queue),
            ..Default::default()
        })
        .expect("reseed");
    assert_eq!(
        after_reseed.sidebar_sort_mode,
        orbit_protocol::SidebarSortMode::Alphabetical
    );
    assert_eq!(
        after_reseed.active_turn_send_behavior,
        orbit_protocol::ActiveTurnSendBehavior::Steer
    );

    // 4. Local explicit update wins and emits new revision
    let updated = core
        .update_ui_preferences(orbit_protocol::ClientUiPreferencesPatch {
            collapsed_project_ids: Some(std::collections::BTreeMap::from([(
                "proj_seed".to_string(),
                false,
            )])),
            dismissed_goal_ids_add: Some(vec!["goal_42".to_string()]),
            ..Default::default()
        })
        .expect("update ui prefs");
    assert!(updated.collapsed_project_ids.is_empty());
    assert_eq!(updated.dismissed_goal_ids, vec!["goal_42".to_string()]);
}

#[test]
fn open_agent_timeline_with_empty_replica_preserves_resubscription_and_cleans_on_delete() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    {
        let mut guard = core.hosts.write().expect("lock");
        let mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_sub".into(),
            hostname: "sub-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_sub".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        guard.insert("h_sub".into(), mem);
    }

    // Open an agent with NO local SQLite replica (`h.timelines` stays empty).
    core.open_agent_timeline("h_sub", "ag_cold_mobile");

    let resubs = {
        let guard = core.hosts.read().expect("lock");
        let h = guard.get("h_sub").expect("host");
        assert!(
            !h.timelines.contains_key("ag_cold_mobile"),
            "precondition: cold replica must not fabricate empty timelines entry"
        );
        core.collect_timeline_resubscriptions(h)
    };
    assert_eq!(
        resubs,
        vec![("ag_cold_mobile".to_string(), 0)],
        "reconnect / foreground / lag resubscribe must still include cold-opened agent"
    );

    core.delete_agent("h_sub", "ag_cold_mobile");
    let after_delete = {
        let guard = core.hosts.read().expect("lock");
        let h = guard.get("h_sub").expect("host");
        core.collect_timeline_resubscriptions(h)
    };
    assert!(after_delete.is_empty());
}

fn timeline_gap_agent(now: chrono::DateTime<Utc>) -> AgentSummary {
    AgentSummary {
        agent_id: "ag_gap".into(),
        workspace_id: "ws_gap".into(),
        cwd: "/tmp/gap".into(),
        title: "Gap Agent".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Running {
            turn_id: "t1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: AttentionState::None,
        archived_at: None,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        labels: HashMap::new(),
        latest_seq: 1,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
    }
}

#[test]
fn summary_reconciliation_scopes_resets_to_the_current_host_and_generation() {
    let core = core_with_stage_turns(2);
    let mut agent = timeline_gap_agent(Utc::now());
    agent.agent_id = "ag_win".into();
    agent.latest_seq = 4;
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let first = hosts.get_mut("h_win").expect("first host");
        first.session_gen = 2;
        let mut profile = first.profile.clone();
        profile.host_id = "other".into();
        let mut other = HostMemoryState::new(profile);
        other.agents.insert(agent.agent_id.clone(), agent.clone());
        other.timelines.insert(
            agent.agent_id.clone(),
            first.timelines["ag_win"].events.clone().into(),
        );
        hosts.insert("other".into(), other);
    }
    let snapshot = |host, generation, seq| {
        let mut summary = agent.clone();
        summary.latest_seq = seq;
        core.handle_inbound_wire_for_gen(
            host,
            Some(generation),
            WireMessage::AgentsSnapshot {
                request_id: Uuid::new_v4(),
                agents: vec![summary],
            },
        );
        core.replica_writer.flush_sync();
    };
    for host in ["h_win", "other"] {
        core.store
            .set_replica_contiguous_seq_for_host(host, "ag_win", 4)
            .expect("seed cursor");
    }
    // An obsolete generation must not consume initial hydration or clear the cursor.
    snapshot("h_win", 1, 2);
    assert!(!core.hosts.read().expect("hosts")["h_win"].initial_agents_hydrated);
    snapshot("h_win", 2, 4);
    snapshot("h_win", 2, 2);
    // Only the first snapshot may infer a rewind from a regressed sequence alone.
    snapshot("other", 0, 2);
    assert_eq!(
        core.safe_catchup_since_seq_for_host("h_win", "ag_win", 4),
        4
    );
    assert_eq!(
        core.safe_catchup_since_seq_for_host("other", "ag_win", 4),
        0
    );
    let hosts = core.hosts.read().expect("hosts");
    assert_eq!(hosts["h_win"].agents["ag_win"].latest_seq, 4);
    assert_eq!(hosts["h_win"].timelines["ag_win"].max_seq, 4);
    assert!(!hosts["other"].timelines.contains_key("ag_win"));
}

#[test]
fn timeline_gap_watchdog_resubscribes_when_agent_updated_advances_without_live_events() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (session, mut out) = HostSessionHandle::new_test_channel();
    let now = Utc::now();
    let initial_agent = timeline_gap_agent(now);
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_gap".into(),
            hostname: "gap-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_gap".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session = Some(session);
        guard.insert("h_gap".into(), mem);
    }
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![initial_agent.clone()],
        },
    );

    core.open_agent_timeline("h_gap", "ag_gap");
    // Drain initial SubscribeTimeline sent by open_agent_timeline.
    core.runtime.block_on(async {
        let msg = tokio::time::timeout(Duration::from_secs(2), out.recv())
            .await
            .expect("initial sub timeout")
            .expect("initial sub");
        assert!(matches!(
            msg,
            crate::OutboundPayload::Wire(WireMessage::SubscribeTimeline { ref agent_id, .. })
                if agent_id == "ag_gap"
        ));
    });

    // Initial catchup reaches seq 1 and advances the contiguous replica cursor to 1.
    let initial_ev = TimelineEvent {
        seq: 1,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: "u1".into(),
            text: "hello".into(),
            badges: Vec::new(),
        },
    };
    core.store
        .upsert_replica_timeline_events_batch(std::slice::from_ref(&initial_ev))
        .expect("persist seq 1");
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_gap".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![initial_ev],
        },
    );

    // Server broadcasts AgentUpdated with latest_seq = 12, but TimelineLive never arrives.
    let mut updated = initial_agent;
    updated.latest_seq = 12;
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::AgentUpdated {
            agent: Box::new(updated.clone()),
        },
    );

    // Self-healing watchdog must automatically send SubscribeTimeline catchup from seq 1.
    core.runtime.block_on(async {
        let msg = tokio::time::timeout(Duration::from_secs(2), out.recv())
            .await
            .expect("gap watchdog must emit SubscribeTimeline")
            .expect("wire");
        assert!(
            matches!(
                msg,
                crate::OutboundPayload::Wire(WireMessage::SubscribeTimeline {
                    ref agent_id,
                    since_seq: 1,
                    ..
                }) if agent_id == "ag_gap"
            ),
            "unexpected outbound message: {msg:?}"
        );
    });

    // Watchdog catchup arrives up to seq 12.
    let resync_ev = TimelineEvent {
        seq: 12,
        epoch: 1,
        agent_id: "ag_gap".into(),
        turn_id: Some("t1".into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: "a12".into(),
            text: "resynced".into(),
            streaming: true,
        },
    };
    core.store
        .upsert_replica_timeline_events_batch(std::slice::from_ref(&resync_ev))
        .expect("persist seq 12");
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_gap".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![resync_ev],
        },
    );

    // When TimelineLive delivers seq 13 promptly, watchdog must NOT emit a redundant resubscribe.
    updated.latest_seq = 13;
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::AgentUpdated {
            agent: Box::new(updated),
        },
    );
    core.handle_inbound_wire(
        "h_gap",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 13,
                epoch: 1,
                agent_id: "ag_gap".into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a13".into(),
                    text: "caught up live".into(),
                    streaming: false,
                },
            }),
        },
    );
    core.runtime.block_on(async {
        let unexpected = tokio::time::timeout(Duration::from_millis(120), out.recv()).await;
        assert!(
            unexpected.is_err(),
            "watchdog should stay silent when TimelineLive closes the gap, got {unexpected:?}"
        );
    });
}

#[test]
fn prewarm_preserves_active_pins_and_skips_up_to_date_wire_traffic() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (session, mut out) = HostSessionHandle::new_test_channel();
    let now = Utc::now();
    let make_agent = |id: &str, latest_seq: u64| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_pw".into(),
        cwd: "/tmp/pw".into(),
        title: id.into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: AttentionState::None,
        archived_at: None,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        labels: HashMap::new(),
        latest_seq,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
    };
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_pw".into(),
            hostname: "pw-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_pw".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session = Some(session);
        mem.active_timeline_agent_id = Some("ag_primary".into());
        mem.active_provider_subagent = Some(("ag_primary".into(), "ps_open".into()));
        mem.provider_subagent_timelines.insert(
            ("ag_primary".into(), "ps_warm".into()),
            vec![ProviderSubagentEvent {
                parent_agent_id: "ag_primary".into(),
                subagent_id: "ps_warm".into(),
                seq: 1,
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_sub".into(),
                    text: "already warm".into(),
                    badges: Vec::new(),
                },
            }],
        );
        guard.insert("h_pw".into(), mem);
    }
    core.handle_inbound_wire(
        "h_pw",
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![
                make_agent("ag_primary", 0),
                make_agent("ag_cold", 10),
                make_agent("ag_empty", 0),
            ],
        },
    );

    // Cold agent with latest_seq=10 dispatches SubscribeTimeline WITHOUT clobbering active pin
    // and WITHOUT materializing a bogus empty stage_cache entry.
    assert!(!core.prewarm_agent_timeline("h_pw", "ag_cold", true, true));
    // Empty agent (latest_seq=0) sends no remote traffic.
    assert!(!core.prewarm_agent_timeline("h_pw", "ag_empty", true, true));
    // Warm settled provider subagent with only_if_empty=true skips wire traffic & keeps active pin.
    assert!(core.prewarm_provider_subagent_timeline("h_pw", "ag_primary", "ps_warm", true));
    // Cold provider subagent sends SubscribeProviderSubagent & keeps active pin.
    assert!(!core.prewarm_provider_subagent_timeline("h_pw", "ag_primary", "ps_cold", true));

    {
        let guard = core.hosts.read().expect("lock");
        let h = guard.get("h_pw").expect("host");
        assert_eq!(h.active_timeline_agent_id.as_deref(), Some("ag_primary"));
        assert_eq!(
            h.active_provider_subagent.as_ref(),
            Some(&("ag_primary".into(), "ps_open".into()))
        );
        assert!(!h.stage_cache.contains_key("ag_cold"));
    }

    core.runtime.block_on(async {
        let m1 = tokio::time::timeout(Duration::from_secs(2), out.recv())
            .await
            .expect("m1 timeout")
            .expect("m1");
        assert!(matches!(
            m1,
            crate::OutboundPayload::Wire(WireMessage::SubscribeTimeline { ref agent_id, .. })
                if agent_id == "ag_cold"
        ));
        let m2 = tokio::time::timeout(Duration::from_secs(2), out.recv())
            .await
            .expect("m2 timeout")
            .expect("m2");
        assert!(matches!(
            m2,
            crate::OutboundPayload::Wire(WireMessage::SubscribeProviderSubagent {
                ref subagent_id,
                ..
            }) if subagent_id == "ps_cold"
        ));
        let extra = tokio::time::timeout(Duration::from_millis(80), out.recv()).await;
        assert!(extra.is_err(), "unexpected extra wire frame: {extra:?}");
    });

    // Once ag_cold catches up to seq 10, prewarm warms stage_cache with zero wire traffic.
    core.handle_inbound_wire(
        "h_pw",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_cold".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![TimelineEvent {
                seq: 10,
                epoch: 1,
                agent_id: "ag_cold".into(),
                turn_id: Some("t10".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u10".into(),
                    text: "cached".into(),
                    badges: Vec::new(),
                },
            }],
        },
    );
    assert!(core.prewarm_agent_timeline("h_pw", "ag_cold", true, true));
    {
        let guard = core.hosts.read().expect("lock");
        let h = guard.get("h_pw").expect("host");
        assert!(h.stage_cache.contains_key("ag_cold"));
    }
    core.runtime.block_on(async {
        let extra = tokio::time::timeout(Duration::from_millis(80), out.recv()).await;
        assert!(
            extra.is_err(),
            "up-to-date prewarm sent wire frame: {extra:?}"
        );
    });
}

#[test]
fn pending_rpc_table_typed_resolution_type_safety_fail_and_disconnect() {
    let mut table = PendingRpcTable::default();
    assert!(table.is_empty());
    assert_eq!(table.len(), 0);

    // 1. Register & resolve typed reply
    let id_ok = Uuid::new_v4();
    let mut rx_ok = table.register::<String>(id_ok);
    assert_eq!(table.len(), 1);
    assert!(table.contains_key(&id_ok));
    assert!(table.resolve::<String>(id_ok, "hello".to_string()));
    assert_eq!(rx_ok.try_recv().expect("ok reply"), Ok("hello".to_string()));
    assert!(table.is_empty());

    // 2. Type-mismatch safety: wrong reply type returns false and preserves the waiter
    //    so a subsequent reply of the expected type still resolves cleanly (e.g., Ack vs typed).
    let id_mismatch = Uuid::new_v4();
    let mut rx_mismatch = table.register::<u64>(id_mismatch);
    assert!(!table.resolve::<String>(id_mismatch, "wrong".to_string()));
    assert!(table.contains_key(&id_mismatch));
    assert!(matches!(
        rx_mismatch.try_recv(),
        Err(tokio::sync::oneshot::error::TryRecvError::Empty)
    ));
    assert!(table.resolve::<u64>(id_mismatch, 42));
    assert_eq!(rx_mismatch.try_recv().expect("ok after mismatch"), Ok(42));

    // 3. Explicit fail_rpc
    let id_fail = Uuid::new_v4();
    let mut rx_fail = table.register::<u32>(id_fail);
    assert!(table.fail_rpc(id_fail, "[err] boom".to_string()));
    assert_eq!(
        rx_fail.try_recv().expect("err reply"),
        Err("[err] boom".to_string())
    );

    // 4. fail_all delivers Err(reason) to normal waiters and drops drop-on-disconnect waiters
    let id_normal = Uuid::new_v4();
    let mut rx_normal = table.register::<bool>(id_normal);
    let id_drop = Uuid::new_v4();
    let (tx_drop, mut rx_drop) = tokio::sync::oneshot::channel::<Result<bool, String>>();
    table.insert_typed_drop_on_disconnect(id_drop, tx_drop);
    assert_eq!(table.len(), 2);

    table.fail_all("disconnected");
    assert!(table.is_empty());
    assert_eq!(
        rx_normal.try_recv().expect("normal err"),
        Err("disconnected".to_string())
    );
    assert!(
        matches!(
            rx_drop.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Closed)
        ),
        "drop-on-disconnect waiter must observe channel closed on fail_all"
    );
}

#[test]
fn host_memory_state_enforce_memory_cache_bounds_trims_all_twelve_maps() {
    let now = Utc::now();
    let mut h = HostMemoryState::new(SavedHostProfile {
        host_id: "h_bounds".into(),
        hostname: "bounds".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: String::new(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });

    for i in 0..100usize {
        h.git_diffs.insert(
            (format!("/repo/{i}"), None, false),
            StoredGitDiff {
                raw_cwd: format!("/repo/{i}"),
                unified_diff: String::new(),
                diff_revision: i as u64 + 1,
                source_req_seq: i as u64 + 1,
            },
        );
        h.git_statuses.insert(
            format!("/repo/{i}"),
            GitStatusSnapshot {
                cwd: format!("/repo/{i}"),
                is_git_repo: true,
                branch: Some("main".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: Vec::new(),
                nested_git_repos: Vec::new(),
                repo_root: None,
                repo_prefix: None,
            },
        );
        h.git_status_revision_by_cwd
            .insert(format!("/repo/{i}"), i as u64 + 1);
        h.workspace_files
            .insert(format!("/repo/{i}"), vec!["a.rs".into()]);
        h.workspace_boards.insert(
            format!("ws_{i}"),
            WorkspaceBoardSnapshot {
                workspace_id: format!("ws_{i}"),
                content: String::new(),
                revision: 1,
                updated_by: None,
                updated_at: now,
                board_path: None,
            },
        );
        let evs: Vec<WorkspaceEventRecord> = (0..250)
            .map(|seq| WorkspaceEventRecord {
                seq: seq as u64 + 1,
                workspace_id: format!("ws_{i}"),
                kind: WorkspaceEventKind::BoardUpdated,
                agent_id: None,
                agent_handle: None,
                summary: format!("ev {seq}"),
                file_path: None,
                created_at: now,
            })
            .collect();
        h.workspace_events.insert(format!("ws_{i}"), evs);
        h.workspace_scripts.insert(format!("ws_{i}"), Vec::new());
        let runs: Vec<ScheduleRunRecord> = (0..130)
            .map(|r| ScheduleRunRecord {
                run_id: format!("r_{i}_{r}"),
                schedule_id: format!("sch_{i}"),
                workspace_id: None,
                status: orbit_protocol::ScheduleRunStatus::Succeeded,
                started_at: now,
                finished_at: Some(now),
                summary: None,
                error: None,
                agent_id: None,
            })
            .collect();
        h.schedule_runs.insert(format!("sch_{i}"), runs);
    }

    for i in 0..300usize {
        h.full_outline_prompts.insert(format!("ag_{i}"), Vec::new());
        h.replaced_optimistic_agents
            .insert(format!("opt_{i}"), format!("real_{i}"));
        h.cancelled_optimistic_req_ids.insert(Uuid::new_v4());
        h.synced_composer_drafts.insert(
            format!("scope_{i}"),
            orbit_protocol::ComposerDraftState {
                scope_key: format!("scope_{i}"),
                text: format!("draft {i}"),
                config: None,
                revision: 1,
                updated_at_ms: i as i64,
                origin_client_id: None,
            },
        );
    }
    // Protect `keep_ag`
    h.full_outline_prompts.insert("keep_ag".into(), Vec::new());

    h.enforce_memory_cache_bounds("keep_ag");

    assert!(h.git_diffs.len() <= 64);
    // Newest diff revision must be retained over oldest
    assert!(
        h.git_diffs
            .contains_key(&("/repo/99".to_string(), None, false))
    );
    assert!(
        !h.git_diffs
            .contains_key(&("/repo/0".to_string(), None, false))
    );
    assert!(h.git_statuses.len() <= 64);
    assert!(h.workspace_files.len() <= 32);
    assert!(h.full_outline_prompts.len() <= 128);
    assert!(h.full_outline_prompts.contains_key("keep_ag"));
    assert!(h.workspace_boards.len() <= 64);
    assert!(h.workspace_events.len() <= 64);
    assert!(h.workspace_events.values().all(|v| v.len() <= 200));
    assert!(h.workspace_scripts.len() <= 64);
    assert!(h.schedule_runs.len() <= 64);
    assert!(h.schedule_runs.values().all(|v| v.len() <= 100));
    assert!(h.replaced_optimistic_agents.len() <= 256);
    assert!(h.cancelled_optimistic_req_ids.len() <= 256);
    assert!(h.synced_composer_drafts.len() <= 128);
}

#[test]
fn topic_coalescer_bounds_slot_map_lazily_without_idle_eviction_tasks() {
    let mut coalescer: TopicCoalescer<CoalesceTopic, u64> = TopicCoalescer::new(16);
    let t0 = tokio::time::Instant::now();
    let interval = Duration::from_millis(20);
    let retention = Duration::from_millis(40);

    // Insert 20 distinct leading-edge topics at t0 -> map stays bounded by soft/hard cap
    for i in 0..20usize {
        let (emit_now, sched) = coalescer.record(
            CoalesceTopic::Host(format!("h_{i}")),
            t0,
            interval,
            retention,
            |slot| *slot = Some(i as u64),
        );
        assert!(emit_now);
        assert!(sched.is_none());
    }
    // After retention elapses, inserting one more topic triggers lazy pruning of all 20 idle slots!
    let t1 = t0 + retention + Duration::from_millis(10);
    let (emit_now, _) = coalescer.record(
        CoalesceTopic::Host("h_fresh".into()),
        t1,
        interval,
        retention,
        |slot| *slot = Some(999),
    );
    assert!(emit_now);
    assert_eq!(
        coalescer.len(),
        1,
        "lazy pruning must evict expired idle slots without background tasks"
    );
}

#[test]
fn fleet_sidebar_and_git_review_caches_hit_and_invalidate_cleanly() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let host_id = "h_cache";
    {
        let mut guard = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "cache-box".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.git_diffs.insert(
            ("/repo".into(), None, false),
            StoredGitDiff {
                raw_cwd: "/repo".into(),
                unified_diff:
                    "diff --git a/a.rs b/a.rs\n--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-old\n+new\n"
                        .into(),
                diff_revision: 1,
                source_req_seq: 1,
            },
        );
        guard.insert(host_id.into(), mem);
    }

    let sb1 = core.fleet_sidebar(
        crate::sidebar::SidebarProjectSort::Recent,
        crate::sidebar::SidebarThreadFilter::All,
        "",
        None,
        None,
        None,
    );
    let sb2 = core.fleet_sidebar(
        crate::sidebar::SidebarProjectSort::Recent,
        crate::sidebar::SidebarThreadFilter::All,
        "",
        None,
        None,
        None,
    );
    assert_eq!(sb1.revision, sb2.revision);
    assert_eq!(core.sidebar_cache.lock().expect("lock").entries.len(), 1);

    let gr1 = core.git_review_for_mode(host_id, "/repo", None, false);
    let gr2 = core.git_review_for_mode(host_id, "/repo", None, false);
    assert_eq!(gr1.diff_revision, 1);
    assert_eq!(gr1.diff_files.len(), 1);
    assert_eq!(gr2.diff_files.len(), 1);
    assert_eq!(core.git_review_cache.lock().expect("lock").len(), 1);

    // Bump diff_revision -> cache misses and parses new diff
    {
        let mut guard = core.hosts.write().expect("hosts");
        let mem = guard.get_mut(host_id).expect("host");
        mem.git_diffs.insert(
                ("/repo".into(), None, false),
                StoredGitDiff {
                    raw_cwd: "/repo".into(),
                    unified_diff: "diff --git a/b.rs b/b.rs\n--- a/b.rs\n+++ b/b.rs\n@@ -1 +1 @@\n-x\n+y\n".into(),
                    diff_revision: 2,
                    source_req_seq: 2,
                },
            );
    }
    let gr3 = core.git_review_for_mode(host_id, "/repo", None, false);
    assert_eq!(gr3.diff_revision, 2);
    assert_eq!(gr3.diff_files[0].path, "b.rs");
}

#[test]
fn file_backed_app_core_drops_cleanly_without_arc_cycle_or_tokio_drop_panic() {
    let db_path = std::env::temp_dir().join(format!(
        "orbit-app-core-drop-{}.sqlite",
        uuid::Uuid::new_v4()
    ));
    let weak = {
        let core = OrbitAppCore::open_with_master_key(&db_path, Some([0x42; 32]))
            .expect("open file-backed core");
        let w = Arc::downgrade(&core);
        // Drop the final strong Arc from inside an async Tokio worker context to verify
        // OwnedRuntime never panics with "Cannot drop a runtime in a context where blocking is not allowed".
        let outer_rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("outer rt");
        outer_rt.block_on(async move {
            drop(core);
        });
        w
    };
    // Background ETag poller and draft coalescer hold Weak<OrbitAppCore>, so dropping the owner releases the core.
    assert!(
        weak.upgrade().is_none(),
        "OrbitAppCore leaked via strong Arc cycle in background task"
    );
    let _ = std::fs::remove_file(&db_path);
    let _ = std::fs::remove_file(format!("{}-wal", db_path.display()));
    let _ = std::fs::remove_file(format!("{}-shm", db_path.display()));
}

#[test]
fn open_with_master_key_and_mobile_rpc_succeed_on_512k_ios_stack() {
    let db_path = std::env::temp_dir().join(format!(
        "orbit-app-core-512k-{}.sqlite",
        uuid::Uuid::new_v4()
    ));
    let db_for_thread = db_path.clone();
    std::thread::Builder::new()
        .name("ios-512k-sim".into())
        .stack_size(512 * 1024)
        .spawn(move || {
            let core = OrbitAppCore::open_with_master_key(&db_for_thread, Some([0x24; 32]))
                .expect("open on 512k stack");
            let val = core.run_mobile_rpc(async { 42u32 });
            assert_eq!(val, 42);
            // Also verify re-entrant invocation from inside Tokio runtime.
            let nested = core.run_mobile_rpc(async { core.run_mobile_rpc(async { 99u32 }) });
            assert_eq!(nested, 99);
            drop(core);
        })
        .expect("spawn 512k thread")
        .join()
        .expect("512k thread panicked");
    let _ = std::fs::remove_file(&db_path);
    let _ = std::fs::remove_file(format!("{}-wal", db_path.display()));
    let _ = std::fs::remove_file(format!("{}-shm", db_path.display()));
}

#[test]
fn archive_workspace_confirmed_updates_local_workspace_and_agent_cache_immediately_on_ack() {
    use crate::OutboundPayload;
    use crate::sidebar::{SidebarProjectSort, SidebarThreadFilter};
    use orbit_protocol::WorkspaceSetupStatus;

    const HOST: &str = "ws-archive-ack-host";
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let (session, mut out) = HostSessionHandle::new_test_channel();
    let now = Utc::now();

    let make_ws = |id: &str, title: &str| WorkspaceSummary {
        workspace_id: id.into(),
        title: title.into(),
        cwd: "/repo".into(),
        git_branch: Some("main".into()),
        is_worktree: false,
        source_cwd: Some("/repo".into()),
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::default(),
        mission_goal: None,
        project_root: Some("/repo".into()),
        board_revision: 0,
        title_locked: true,
        auto_clustered: false,
        is_curated: true,
        updated_at: now,
    };
    let make_agent = |id: &str, ws_id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: ws_id.into(),
        cwd: "/repo".into(),
        title: format!("Agent {id}"),
        provider: ProviderKind::Codex,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        read_seq: 1,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        queued_prompts: Vec::new(),
    };

    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: HOST.into(),
        hostname: HOST.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    state.session = Some(session.clone());
    state.workspaces = vec![
        make_ws("ws_archive_all", "Archive All Group"),
        make_ws("ws_disband", "Disband Group"),
    ];
    state
        .agents
        .insert("ag_1".into(), make_agent("ag_1", "ws_archive_all"));
    state
        .agents
        .insert("ag_2".into(), make_agent("ag_2", "ws_disband"));
    core.hosts
        .write()
        .expect("hosts")
        .insert(HOST.into(), state);

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("rt");
    rt.block_on(async {
        // 1. Archive all (`keep_agents_unclassified = false`): reply with ONLY Ack (no WorkspaceUpdated yet).
        let daemon_all = async {
            let OutboundPayload::Wire(WireMessage::ArchiveWorkspace {
                request_id,
                workspace_id,
                keep_agents_unclassified,
            }) = out.recv().await.expect("archive_all request")
            else {
                panic!("expected ArchiveWorkspace wire message");
            };
            assert_eq!(workspace_id, "ws_archive_all");
            assert!(!keep_agents_unclassified);
            session.inject_test_wire(WireMessage::Ack { request_id });
        };
        let (res_all, _) = tokio::join!(
            core.archive_workspace_confirmed(HOST, "ws_archive_all", false),
            daemon_all
        );
        res_all.expect("archive_workspace_confirmed(false) must succeed");

        let sb_after_all = core.fleet_sidebar(
            SidebarProjectSort::Recent,
            SidebarThreadFilter::All,
            "",
            Some(HOST),
            None,
            None,
        );
        assert!(
            !sb_after_all
                .projects
                .iter()
                .any(|p| p.workspaces.iter().any(|w| w.workspace_id == "ws_archive_all")),
            "archived curated workspace must vanish from sidebar immediately on Ack"
        );
        assert!(
            !sb_after_all
                .projects
                .iter()
                .any(|p| p.conversations.iter().any(|c| c.agent.agent_id == "ag_1")),
            "agents in archived workspace must vanish immediately when keep_agents_unclassified=false"
        );

        // 2. Disband (`keep_agents_unclassified = true`): workspace disappears while agent moves to unclassified.
        let daemon_disband = async {
            let OutboundPayload::Wire(WireMessage::ArchiveWorkspace {
                request_id,
                workspace_id,
                keep_agents_unclassified,
            }) = out.recv().await.expect("disband request")
            else {
                panic!("expected ArchiveWorkspace wire message");
            };
            assert_eq!(workspace_id, "ws_disband");
            assert!(keep_agents_unclassified);
            session.inject_test_wire(WireMessage::Ack { request_id });
        };
        let (res_disband, _) = tokio::join!(
            core.archive_workspace_confirmed(HOST, "ws_disband", true),
            daemon_disband
        );
        res_disband.expect("archive_workspace_confirmed(true) must succeed");

        let sb_after_disband = core.fleet_sidebar(
            SidebarProjectSort::Recent,
            SidebarThreadFilter::All,
            "",
            Some(HOST),
            None,
            None,
        );
        assert!(
            !sb_after_disband
                .projects
                .iter()
                .any(|p| p.workspaces.iter().any(|w| w.workspace_id == "ws_disband")),
            "disbanded curated workspace must vanish from sidebar immediately on Ack"
        );
        assert!(
            sb_after_disband.projects.iter().any(|p| p
                .unclassified_conversations
                .iter()
                .any(|c| c.agent.agent_id == "ag_2")),
            "agent in disbanded workspace must remain visible in unclassified conversations"
        );
    });
}

#[test]
fn pending_side_question_stream_extends_idle_deadline_and_respects_max_cap() {
    let (tx, _rx) = tokio::sync::mpsc::unbounded_channel();
    let mut st = super::state::PendingSideQuestionStream::new(tx);
    let now = Instant::now();
    let idle = Duration::from_secs(150);
    let max = Duration::from_secs(630);

    // Recent activity pushes idle deadline past initial started_at + idle when still below max.
    st.started_at = now - Duration::from_secs(100);
    st.last_activity_at = now;
    let (dl1, hit_max1) = st.next_timeout_deadline(idle, max);
    assert!(!hit_max1);
    assert_eq!(dl1, now + idle);
    assert!(dl1 > st.started_at + idle);

    // Once last_activity_at + idle exceeds started_at + max, clamp to hard cap.
    st.started_at = now - Duration::from_secs(550);
    st.last_activity_at = now;
    let (dl2, hit_max2) = st.next_timeout_deadline(idle, max);
    assert!(hit_max2);
    assert_eq!(dl2, st.started_at + max);
}

#[test]
fn resolve_registered_local_cwd_for_external_open_handles_tilde_and_registered_roots() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let offer = PairingOffer {
        host_id: "host_ext_open_test".into(),
        hostname: "macbook".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer.to_qr_uri().expect("uri"))
        .expect("pair");

    let root = std::env::temp_dir().join(format!("orbit_ext_open_{}", uuid::Uuid::new_v4()));
    let registered_dir = root.join("registered");
    let nested_dir = registered_dir.join("docs");
    let outside_dir = root.join("outside");
    std::fs::create_dir_all(&nested_dir).expect("mkdir nested");
    std::fs::create_dir_all(&outside_dir).expect("mkdir outside");
    let nested_pdf = nested_dir.join("report.pdf");
    let outside_pdf = outside_dir.join("escape.pdf");
    std::fs::write(&nested_pdf, b"%PDF-1.4\n").expect("write nested pdf");
    std::fs::write(&outside_pdf, b"%PDF-1.4\n").expect("write outside pdf");

    let reg_canon = std::fs::canonicalize(&registered_dir).expect("canon reg");
    let reg_str = registered_dir.to_string_lossy().to_string();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut("host_ext_open_test").expect("host");
        h.is_local = true;
        h.discovered_projects.push(DiscoveredProject {
            path: reg_str.clone(),
            name: "registered".into(),
            git_branch: None,
            is_git_repo: true,
            last_modified_unix: 0,
            nested_git_repos: Vec::new(),
        });
    }

    assert_eq!(
        core.resolve_registered_local_cwd_for_external_open(
            "host_ext_open_test",
            "~",
            &nested_pdf.to_string_lossy(),
        ),
        Some(reg_canon.to_string_lossy().to_string()),
        "registered project file opened from cwd=~ should resolve to the registered root"
    );
    assert_eq!(
        core.resolve_registered_local_cwd_for_external_open(
            "host_ext_open_test",
            &reg_str,
            "docs/report.pdf",
        ),
        Some(reg_str.clone()),
        "already-registered cwd must pass through directly"
    );
    assert_eq!(
        core.resolve_registered_local_cwd_for_external_open(
            "host_ext_open_test",
            "~",
            &outside_pdf.to_string_lossy(),
        ),
        None,
        "unregistered external path must stay blocked"
    );
    assert_eq!(
        core.resolve_registered_local_cwd_for_external_open(
            "host_ext_open_test",
            "~",
            &format!("{}/../../outside/escape.pdf", registered_dir.display()),
        ),
        None,
        "parent-dir traversal must stay blocked"
    );

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn local_host_read_workspace_file_authorizes_agent_referenced_temp_files_across_memory_and_replica()
{
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("kp");
    let offer_local = PairingOffer {
        host_id: "host_local_tmp_test".into(),
        hostname: "macbook".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64.clone(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec".into(),
    };
    core.pair_host(&offer_local.to_qr_uri().expect("uri"))
        .expect("pair local");
    let offer_other = PairingOffer {
        host_id: "host_other_tmp_test".into(),
        hostname: "devbox".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "sec2".into(),
    };
    core.pair_host(&offer_other.to_qr_uri().expect("uri"))
        .expect("pair other");

    let root = std::env::temp_dir().join(format!("orbit_app_tmp_{}", uuid::Uuid::new_v4()));
    let ws = root.join("workspace");
    let logs = root.join("logs");
    std::fs::create_dir_all(&ws).expect("mkdir ws");
    std::fs::create_dir_all(&logs).expect("mkdir logs");

    let mem_log = logs.join("mem_check.log");
    let subagent_log = logs.join("subagent_check.log");
    let replica_log = logs.join("replica_check.log");
    let other_host_log = logs.join("other_host.log");
    let unreferenced_log = logs.join("unreferenced.log");

    std::fs::write(&mem_log, "mem ok\n").expect("write mem");
    std::fs::write(&subagent_log, "sub ok\n").expect("write sub");
    std::fs::write(&replica_log, "replica ok\n").expect("write replica");
    std::fs::write(&other_host_log, "other host ok\n").expect("write other host");
    std::fs::write(&unreferenced_log, "denied\n").expect("write unref");

    let now = Utc::now();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut("host_local_tmp_test").expect("local host");
        h.is_local = true;

        let mut mem_tl = CachedTimeline::default();
        mem_tl.push(TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag_mem".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::ToolCall {
                call_id: "call_mem".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: mem_log.to_string_lossy().to_string(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        });
        h.timelines.insert("ag_mem".into(), mem_tl);

        h.provider_subagent_timelines.insert(
            ("ag_mem".into(), "sub_1".into()),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_mem".into(),
                subagent_id: "sub_1".into(),
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "call_sub".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: subagent_log.to_string_lossy().to_string(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            }],
        );
    }

    // Populate client_replica_events for replica_log (host_local_tmp_test) and other_host_log (host_other_tmp_test)
    core.store
        .upsert_replica_timeline_event_for_host(
            "host_local_tmp_test",
            &TimelineEvent {
                seq: 10,
                epoch: 1,
                agent_id: "ag_old".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "call_replica".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: replica_log.to_string_lossy().to_string(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            },
        )
        .expect("insert replica event");
    core.store
        .upsert_replica_timeline_event_for_host(
            "host_other_tmp_test",
            &TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_other".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "call_other".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: other_host_log.to_string_lossy().to_string(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            },
        )
        .expect("insert other host replica event");

    let ws_str = ws.to_string_lossy().to_string();
    core.runtime.block_on(async {
        for (path, expected_content) in [
            (&mem_log, "mem ok\n"),
            (&subagent_log, "sub ok\n"),
            (&replica_log, "replica ok\n"),
        ] {
            let view = core
                .read_workspace_file_on_host(
                    "host_local_tmp_test",
                    &ws_str,
                    &path.to_string_lossy(),
                )
                .await
                .unwrap_or_else(|e| panic!("expected {} to succeed: {e}", path.display()));
            assert_eq!(view.content, expected_content);
            assert!(!view.writable, "temp file view must remain read-only");
        }

        for denied in [&unreferenced_log, &other_host_log] {
            assert!(
                core.read_workspace_file_on_host(
                    "host_local_tmp_test",
                    &ws_str,
                    &denied.to_string_lossy(),
                )
                .await
                .is_err(),
                "expected {} to remain denied",
                denied.display()
            );
        }
    });

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn git_branch_checked_out_updates_status_repos_workspaces_and_pending_rpc() {
    let (core, host_id, _rx) = setup_connected_git_test_core();
    let req_id = Uuid::new_v4();
    let (tx, mut rpc_rx) =
        tokio::sync::oneshot::channel::<Result<orbit_protocol::GitCheckoutBranchResult, String>>();
    let now = Utc::now();

    {
        let mut guard = core.hosts.write().expect("hosts");
        let h = guard.get_mut(&host_id).expect("host");
        h.pending_rpcs.insert_typed(req_id, tx);
        h.git_repos_by_cwd.insert(
            "/repo".into(),
            crate::contract::GitReposInspectionView {
                path: "/repo".into(),
                is_git_repo: true,
                git_branch: Some("main".into()),
                nested_git_repos: vec![],
            },
        );
        h.workspaces.push(WorkspaceSummary {
            workspace_id: "ws_active".into(),
            cwd: "/repo".into(),
            project_root: None,
            title: "Active".into(),
            mission_goal: None,
            is_worktree: false,
            git_branch: Some("main".into()),
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        });
        h.workspaces.push(WorkspaceSummary {
            workspace_id: "ws_archived".into(),
            cwd: "/repo".into(),
            project_root: None,
            title: "Archived".into(),
            mission_goal: None,
            is_worktree: false,
            git_branch: Some("main".into()),
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: Some(now),
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        });
        h.discovered_projects.push(DiscoveredProject {
            path: "/repo".into(),
            name: "repo".into(),
            git_branch: Some("main".into()),
            is_git_repo: true,
            last_modified_unix: 0,
            nested_git_repos: vec![],
        });
    }

    core.handle_inbound_wire(
        &host_id,
        WireMessage::GitBranchCheckedOut {
            request_id: req_id,
            cwd: "/repo".into(),
            result: Box::new(orbit_protocol::GitCheckoutBranchResult {
                branch: "feat/new-branch".into(),
                created: true,
                previous_branch: Some("main".into()),
            }),
            status: Some(Box::new(GitStatusSnapshot {
                cwd: "/repo".into(),
                is_git_repo: true,
                branch: Some("feat/new-branch".into()),
                upstream: None,
                ahead: 0,
                behind: 0,
                files: vec![],
                nested_git_repos: vec![],
                repo_prefix: Some(String::new()),
                repo_root: None,
            })),
        },
    );

    let review = core.git_review_for_mode(&host_id, "/repo", None, false);
    assert_eq!(
        review.status.as_ref().and_then(|s| s.branch.as_deref()),
        Some("feat/new-branch")
    );

    let insp = core
        .git_repos_inspection(&host_id, "/repo")
        .expect("repo inspection");
    assert_eq!(insp.git_branch.as_deref(), Some("feat/new-branch"));

    let guard = core.hosts.read().expect("hosts");
    let h = guard.get(&host_id).expect("host");
    let active_ws = h
        .workspaces
        .iter()
        .find(|w| w.workspace_id == "ws_active")
        .expect("active ws");
    let archived_ws = h
        .workspaces
        .iter()
        .find(|w| w.workspace_id == "ws_archived")
        .expect("archived ws");
    assert_eq!(active_ws.git_branch.as_deref(), Some("feat/new-branch"));
    assert_eq!(archived_ws.git_branch.as_deref(), Some("main"));
    assert_eq!(
        h.discovered_projects[0].git_branch.as_deref(),
        Some("feat/new-branch")
    );
    drop(guard);

    let resolved = rpc_rx
        .try_recv()
        .expect("pending rpc resolved")
        .expect("rpc ok");
    assert_eq!(resolved.branch, "feat/new-branch");
    assert!(resolved.created);
    assert_eq!(resolved.previous_branch.as_deref(), Some("main"));
}

#[test]
fn git_branches_local_fallback_triggers_on_legacy_daemon_invalid_wire_message() {
    let root = std::env::temp_dir().join(format!(
        "orbit_client_core_branch_fb_{}_{}",
        std::process::id(),
        Utc::now().timestamp_nanos_opt().unwrap_or(0)
    ));
    let repo = root.join("repo");
    std::fs::create_dir_all(&repo).expect("create repo");
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .current_dir(&repo)
            .env("GIT_TERMINAL_PROMPT", "0")
            .args(args)
            .output()
            .expect("run git");
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    };
    git(&["init", "-b", "main"]);
    git(&["config", "user.name", "Orbit Test"]);
    git(&["config", "user.email", "test@orbit.local"]);
    std::fs::write(repo.join("README.md"), "hello\n").expect("write readme");
    git(&["add", "README.md"]);
    git(&["commit", "-m", "initial"]);

    let repo_canon = std::fs::canonicalize(&repo).expect("canon repo");
    let repo_str = repo_canon.to_string_lossy().to_string();

    let (core, host_id, mut rx) = setup_connected_git_test_core();
    {
        let mut guard = core.hosts.write().expect("hosts");
        let h = guard.get_mut(&host_id).expect("host");
        h.is_local = true;
        h.discovered_projects.push(DiscoveredProject {
            path: repo_str.clone(),
            name: "repo".into(),
            git_branch: Some("main".into()),
            is_git_repo: true,
            last_modified_unix: 0,
            nested_git_repos: vec![],
        });
    }

    let responder_core = Arc::clone(&core);
    let responder_host = host_id.clone();
    let responder = core.runtime.spawn(async move {
        let mut handled_rpcs = 0usize;
        while let Some(payload) = rx.recv().await {
            if let crate::OutboundPayload::Wire(
                WireMessage::GitListBranches { request_id, .. }
                | WireMessage::GitCheckoutBranch { request_id, .. },
            ) = payload
            {
                responder_core.handle_inbound_wire(
                    &responder_host,
                    WireMessage::RpcError {
                        request_id: Some(request_id),
                        code: "invalid_wire_message".into(),
                        message:
                            "Failed to decode wire message: unknown variant `git_list_branches`"
                                .into(),
                    },
                );
                handled_rpcs += 1;
                if handled_rpcs >= 2 {
                    break;
                }
            }
        }
    });

    core.runtime.block_on(async {
        let listed = core
            .git_list_branches_on_host(&host_id, &repo_str)
            .await
            .expect("local fallback list branches");
        assert_eq!(listed.current_branch.as_deref(), Some("main"));
        assert!(
            listed
                .branches
                .iter()
                .any(|b| b.name == "main" && b.is_current)
        );

        let checked = core
            .git_checkout_branch_on_host(&host_id, &repo_str, "feat/fallback", true, None)
            .await
            .expect("local fallback create + checkout branch");
        assert!(checked.created);
        assert_eq!(checked.branch, "feat/fallback");
        assert_eq!(checked.previous_branch.as_deref(), Some("main"));
    });

    responder.abort();

    let guard = core.hosts.read().expect("hosts");
    let h = guard.get(&host_id).expect("host");
    assert_eq!(
        h.discovered_projects[0].git_branch.as_deref(),
        Some("feat/fallback")
    );
    drop(guard);

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn send_prompt_rpc_error_rolls_back_optimistic_prompt_and_recovery_turn_stays_ordered() {
    let (core, host_id, _rx) = setup_connected_git_test_core();
    let now = Utc::now();
    let agent_id = "ag_order_test";

    {
        let mut guard = core.hosts.write().expect("hosts");
        let h = guard.get_mut(&host_id).expect("host");
        h.agents.insert(
            agent_id.into(),
            AgentSummary {
                agent_id: agent_id.into(),
                workspace_id: "ws_order".into(),
                cwd: "/repo".into(),
                title: "Order Test".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 5,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: Vec::new(),
                read_seq: 5,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
        );
    }

    core.handle_inbound_wire(
        &host_id,
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: agent_id.into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m5".into(),
                    text: "previous reply".into(),
                    streaming: false,
                },
            }],
        },
    );

    // 1. User sends "继续" -> fails shim spawn (`RpcError { code: "send_prompt_failed" }`).
    core.send_prompt(&host_id, agent_id, "继续");
    let failed_req_id = core
        .store
        .list_pending_outbox(&host_id)
        .expect("list outbox")
        .into_iter()
        .find_map(
            |row| match serde_json::from_str::<WireMessage>(&row.payload_json).ok()? {
                WireMessage::SendPrompt(req) if req.prompt == "继续" => Some(req.request_id),
                _ => None,
            },
        )
        .expect("queued SendPrompt for 继续");

    core.handle_inbound_wire(
        &host_id,
        WireMessage::RpcError {
            request_id: Some(failed_req_id),
            code: "send_prompt_failed".into(),
            message: "failed to spawn agy shim: pty error: shim exited early".into(),
        },
    );

    let after_err = core.agent_timeline(&host_id, agent_id);
    assert!(
        !after_err.items.iter().any(|it| matches!(
            it,
            TimelineItemView::UserPrompt { text, .. } if text == "继续"
        )),
        "failed optimistic prompt must be rolled back on send_prompt RpcError"
    );
    assert!(
        after_err.items.iter().any(|it| matches!(
            it,
            TimelineItemView::Notice { level, message, .. }
                if level == "error" && message.contains("[send_prompt_failed]")
        )),
        "send_prompt_failed notice should still be visible until a recovery prompt commits"
    );

    // 2. User recovers by sending "重试" -> daemon commits UserPrompt (seq 6) and reply (seq 7).
    core.send_prompt(&host_id, agent_id, "重试");
    let (retry_req_id, retry_msg_id) = core
        .store
        .list_pending_outbox(&host_id)
        .expect("list outbox 2")
        .into_iter()
        .find_map(
            |row| match serde_json::from_str::<WireMessage>(&row.payload_json).ok()? {
                WireMessage::SendPrompt(req) if req.prompt == "重试" => {
                    Some((req.request_id, req.message_id.expect("stable message id")))
                }
                _ => None,
            },
        )
        .expect("queued SendPrompt for 重试");
    core.handle_inbound_wire(
        &host_id,
        WireMessage::Ack {
            request_id: retry_req_id,
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 6,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t2".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: retry_msg_id,
                    text: "重试".into(),
                    badges: Vec::new(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        &host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 7,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t2".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m7".into(),
                    text: "recovery reply".into(),
                    streaming: false,
                },
            }),
        },
    );

    let final_tl = core.agent_timeline(&host_id, agent_id);
    assert_eq!(final_tl.items.len(), 3);
    assert!(matches!(
        &final_tl.items[0],
        TimelineItemView::AssistantMessage { text, .. } if text == "previous reply"
    ));
    assert!(matches!(
        &final_tl.items[1],
        TimelineItemView::UserPrompt { text, seq: 6, .. } if text == "重试"
    ));
    assert!(matches!(
        &final_tl.items[2],
        TimelineItemView::AssistantMessage { text, seq: 7, .. } if text == "recovery reply"
    ));

    let stage = core.agent_stage(&host_id, agent_id);
    let last_turn = stage.turns.last().expect("recovery turn in stage");
    assert!(matches!(
        &last_turn.user_prompt,
        Some(TimelineItemView::UserPrompt { text, .. }) if text == "重试"
    ));
    assert!(matches!(
        &last_turn.terminal_reply,
        Some(TimelineItemView::AssistantMessage { text, .. }) if text == "recovery reply"
    ));
    assert!(last_turn.notices.is_empty());
}

#[test]
fn coalesce_timeline_out_of_order_optimistic_commit_preserves_seq_order() {
    let now = Utc::now();
    let mut list = Vec::new();
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 1,
            epoch: 1,
            agent_id: "ag".into(),
            turn_id: Some("t1".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "reply1".into(),
                streaming: false,
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 0,
            epoch: 1,
            agent_id: "ag".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "opt_p1".into(),
                text: "orphan".into(),
                badges: Vec::new(),
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 0,
            epoch: 1,
            agent_id: "ag".into(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "opt_p2".into(),
                text: "second".into(),
                badges: Vec::new(),
            },
        },
    );

    // Commit P2 out-of-order ahead of orphaned P1, then stream P2's assistant reply.
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 2,
            epoch: 1,
            agent_id: "ag".into(),
            turn_id: Some("t2".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "opt_p2".into(),
                text: "second".into(),
                badges: Vec::new(),
            },
        },
    );
    coalesce_or_push_timeline(
        &mut list,
        TimelineEvent {
            seq: 3,
            epoch: 1,
            agent_id: "ag".into(),
            turn_id: Some("t2".into()),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "m3".into(),
                text: "reply2".into(),
                streaming: false,
            },
        },
    );

    let seqs: Vec<u64> = list.iter().map(|e| e.seq).collect();
    assert_eq!(seqs, vec![1, 2, 3, 0]);
}

#[test]
fn prepend_older_reuses_suffix_arcs_and_stamps_exact_turn_indices() {
    let now = Utc::now();
    let mut list = CachedTimeline::default();
    let make_prompt = |seq: u64, turn: &str, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "ag".into(),
        turn_id: Some(turn.into()),
        timestamp: now,
        payload: TimelinePayload::UserPrompt {
            message_id: format!("m_{seq}"),
            text: text.into(),
            badges: Vec::new(),
        },
    };
    let make_reply = |seq: u64, turn: &str, text: &str| TimelineEvent {
        seq,
        epoch: 1,
        agent_id: "ag".into(),
        turn_id: Some(turn.into()),
        timestamp: now,
        payload: TimelinePayload::AssistantMessage {
            item_id: format!("a_{seq}"),
            text: text.into(),
            streaming: false,
        },
    };

    // Initial tail (turns 3 and 4)
    for ev in [
        make_prompt(5, "t3", "prompt 3"),
        make_reply(6, "t3", "reply 3"),
        make_prompt(7, "t4", "prompt 4"),
        make_reply(8, "t4", "reply 4"),
    ] {
        list.push(ev);
    }
    let tail_arc_before = Arc::clone(&list.events[3]);

    // Prepend older page (turns 1 and 2)
    list.prepend_older(vec![
        make_prompt(1, "t1", "prompt 1"),
        make_reply(2, "t1", "reply 1"),
        make_prompt(3, "t2", "prompt 2"),
        make_reply(4, "t2", "reply 2"),
    ]);

    let seqs: Vec<u64> = list.events.iter().map(|e| e.seq).collect();
    assert_eq!(seqs, vec![1, 2, 3, 4, 5, 6, 7, 8]);
    assert!(
        Arc::ptr_eq(&tail_arc_before, &list.events[7]),
        "prepend_older must preserve suffix Arc pointer identity without cloning/unwrapping"
    );
}

#[test]
fn media_server_streams_local_file_with_http_206_range_and_rejects_bad_token() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let root = std::env::temp_dir().join(format!("orbit_media_srv_{}", Uuid::new_v4()));
    std::fs::create_dir_all(&root).expect("mkdir");
    let mut png = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    png.extend((0..256u32).map(|i| (i & 0xFF) as u8));
    std::fs::write(root.join("sample.png"), &png).expect("write png");

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: "local-host".into(),
        hostname: "local-host".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "test-key".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "paired".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    });
    state.is_local = true;
    core.hosts
        .write()
        .expect("hosts")
        .insert("local-host".into(), state);

    let resolved = core
        .resolve_media_url("local-host", &root.to_string_lossy(), "sample.png")
        .expect("resolve local media url");
    let stripped = resolved.url.strip_prefix("http://").expect("http prefix");
    let (addr, path) = stripped.split_once('/').expect("host/path");
    let req_path = format!("/{path}");

    core.runtime.block_on(async {
        // 1. Valid Range request -> 206 Partial Content with exact bytes
        let mut stream = tokio::net::TcpStream::connect(addr).await.expect("connect");
        let req = format!(
            "GET {req_path} HTTP/1.1\r\nHost: {addr}\r\nRange: bytes=8-23\r\nConnection: close\r\n\r\n"
        );
        stream.write_all(req.as_bytes()).await.expect("write req");
        let mut resp = Vec::new();
        stream.read_to_end(&mut resp).await.expect("read resp");
        let sep = resp
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("header separator");
        let hdr = String::from_utf8_lossy(&resp[..sep]);
        let body = &resp[sep + 4..];
        assert!(hdr.starts_with("HTTP/1.1 206 Partial Content"), "hdr={hdr}");
        assert!(hdr.contains("Content-Type: image/png"), "hdr={hdr}");
        assert!(
            hdr.contains(&format!("Content-Range: bytes 8-23/{}", png.len())),
            "hdr={hdr}"
        );
        assert_eq!(body, &png[8..24]);

        for (method, range, status, content_range) in [
            ("HEAD", "bytes=-16", "206 Partial Content", format!("bytes 248-263/{}", png.len())),
            ("GET", "bytes=500-", "416 Range Not Satisfiable", format!("bytes */{}", png.len())),
        ] {
            let mut stream = tokio::net::TcpStream::connect(addr).await.expect("connect");
            let request = format!(
                "{method} {req_path} HTTP/1.1\r\nHost: {addr}\r\nRange: {range}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).await.expect("write req");
            let mut response = String::new();
            stream.read_to_string(&mut response).await.expect("read resp");
            let (headers, body) = response.split_once("\r\n\r\n").expect("headers and body");
            assert!(headers.starts_with(&format!("HTTP/1.1 {status}")));
            assert!(headers.contains(&format!("Content-Range: {content_range}")));
            assert!(body.is_empty());
        }

        // 2. Forged token -> 403 Forbidden
        let mut stream2 = tokio::net::TcpStream::connect(addr)
            .await
            .expect("connect 2");
        let bad_req = format!(
            "GET /m/forgedtoken/1/sample.png HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n"
        );
        stream2
            .write_all(bad_req.as_bytes())
            .await
            .expect("write bad req");
        let mut resp2 = Vec::new();
        stream2.read_to_end(&mut resp2).await.expect("read resp 2");
        let hdr2 = String::from_utf8_lossy(&resp2);
        assert!(hdr2.starts_with("HTTP/1.1 403 Forbidden"), "hdr2={hdr2}");
    });

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn mobile_background_suppresses_non_critical_emissions_and_resyncs_on_foreground() {
    struct Capture(Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for Capture {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let capture = Arc::new(Capture(Mutex::new(Vec::new())));
    core.subscribe(capture.clone());

    let host_id = "bg-host".to_string();
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: host_id.clone(),
        hostname: "bg-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "secret".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineRelay,
    });
    state.active_timeline_agent_id = Some("agent-active".into());
    core.hosts
        .write()
        .expect("hosts")
        .insert(host_id.clone(), state);

    core.on_app_background();
    assert!(core.app_in_background.load(Ordering::Acquire));

    core.emit(|revision| CoreNotification::FleetChanged { revision });
    core.emit(|revision| CoreNotification::HostChanged {
        revision,
        host_id: host_id.clone(),
    });
    core.emit(|revision| CoreNotification::TimelineChanged {
        revision,
        host_id: host_id.clone(),
        agent_id: "agent-active".into(),
    });
    assert!(
        capture.0.lock().expect("lock").is_empty(),
        "background mode must suppress routine UI notifications"
    );
    assert!(core.pending_bg_resync.load(Ordering::Acquire));

    core.on_app_foreground();
    assert!(!core.app_in_background.load(Ordering::Acquire));
    assert!(!core.pending_bg_resync.load(Ordering::Acquire));
    let events = capture.0.lock().expect("lock");
    assert!(
        events
            .iter()
            .any(|e| matches!(e, CoreNotification::FleetChanged { .. })),
        "foreground resync must emit FleetChanged"
    );
    assert!(
        events.iter().any(
            |e| matches!(e, CoreNotification::HostChanged { host_id: h, .. } if h == &host_id)
        ),
        "foreground resync must emit HostChanged"
    );
}

#[test]
fn mobile_replica_flush_cannot_reenter_background_after_foreground() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    core.mark_app_background();
    assert!(core.app_in_background.load(Ordering::Acquire));
    core.on_app_foreground();
    core.flush_mobile_replica();
    assert!(!core.app_in_background.load(Ordering::Acquire));
}

#[test]
fn mobile_memory_pressure_trims_inactive_caches_and_preserves_active_agent() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let host_id = "mem-host".to_string();
    let mut state = HostMemoryState::new(SavedHostProfile {
        host_id: host_id.clone(),
        hostname: "mem-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "secret".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineRelay,
    });
    state.active_timeline_agent_id = Some("agent-keep".into());
    state
        .timelines
        .insert("agent-keep".into(), CachedTimeline::default());
    state
        .timelines
        .insert("agent-idle".into(), CachedTimeline::default());
    state.git_diffs.insert(
        ("/repo".into(), None, false),
        StoredGitDiff {
            raw_cwd: "/repo".into(),
            unified_diff: "diff --git".into(),
            diff_revision: 1,
            source_req_seq: 1,
        },
    );
    state
        .workspace_files
        .insert("/repo".into(), vec!["README.md".into()]);
    core.hosts
        .write()
        .expect("hosts")
        .insert(host_id.clone(), state);

    core.on_memory_pressure(1);
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(&host_id).expect("host");
        assert!(h.timelines.contains_key("agent-keep"));
        assert!(!h.timelines.contains_key("agent-idle"));
        assert!(!h.git_diffs.is_empty());
    }

    core.on_memory_pressure(2);
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(&host_id).expect("host");
        assert!(h.timelines.contains_key("agent-keep"));
        assert!(h.git_diffs.is_empty());
        assert!(h.workspace_files.is_empty());
    }
}

#[test]
fn pong_rtt_updates_emit_host_changed_only_above_threshold() {
    struct Capture(Mutex<Vec<CoreNotification>>);
    impl CoreEventSubscriber for Capture {
        fn on_notification(&self, event: CoreNotification) {
            self.0.lock().expect("lock").push(event);
        }
    }

    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let capture = Arc::new(Capture(Mutex::new(Vec::new())));
    core.subscribe(capture.clone());

    let host_id = "rtt-host".to_string();
    let state = HostMemoryState::new(SavedHostProfile {
        host_id: host_id.clone(),
        hostname: "rtt-box".into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: "secret".into(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineRelay,
    });
    core.hosts
        .write()
        .expect("hosts")
        .insert(host_id.clone(), state);

    let now_ms = unix_ms_now();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::Pong {
            ts_ms: now_ms.saturating_sub(20),
        },
    );
    {
        let events = capture.0.lock().expect("lock");
        assert_eq!(events.len(), 1);
        assert!(matches!(
            &events[0],
            CoreNotification::HostChanged { host_id: h, .. } if h == &host_id
        ));
    }
    capture.0.lock().expect("lock").clear();

    let now_ms2 = unix_ms_now();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::Pong {
            ts_ms: now_ms2.saturating_sub(30),
        },
    );
    assert!(
        capture.0.lock().expect("lock").is_empty(),
        "minor RTT jitter < 40ms must not emit UI notifications"
    );

    let now_ms3 = unix_ms_now();
    core.handle_inbound_wire(
        &host_id,
        WireMessage::Pong {
            ts_ms: now_ms3.saturating_sub(150),
        },
    );
    {
        let events = capture.0.lock().expect("lock");
        assert_eq!(events.len(), 1);
        assert!(matches!(
            &events[0],
            CoreNotification::HostChanged { host_id: h, .. } if h == &host_id
        ));
    }
}

#[test]
fn mobile_network_offline_state_updates_flags_and_skips_reconnect() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    assert!(core.network_online.load(Ordering::Acquire));
    assert!(!core.network_is_cellular.load(Ordering::Acquire));

    core.on_network_state_changed(false, false);
    assert!(!core.network_online.load(Ordering::Acquire));
    assert!(!core.network_is_cellular.load(Ordering::Acquire));

    core.on_network_state_changed(true, true);
    assert!(core.network_online.load(Ordering::Acquire));
    assert!(core.network_is_cellular.load(Ordering::Acquire));
}

#[test]
fn zyh_orphaned_optimistic_prompt_is_pruned_after_disconnect_catchup_and_never_sticks_at_bottom() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let hid = "h_zyh_repro".to_string();
    let aid = "ag_zyh_repro".to_string();
    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    let now = Utc::now();
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "ZYH Repro Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = 1;
        mem.session = Some(handle1);
        let _ = mem.session_gen_tx.send(1);
        mem.agents.insert(
            aid.clone(),
            AgentSummary {
                agent_id: aid.clone(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp".into(),
                title: "EDM".into(),
                provider: ProviderKind::Antigravity,
                acp_agent_id: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 10,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: Default::default(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: vec![],
                read_seq: 10,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
        );
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }

    // 1. Seed initial history ending at seq 10
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(1),
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: aid.clone(),
            events: vec![
                TimelineEvent {
                    seq: 9,
                    epoch: 1,
                    agent_id: aid.clone(),
                    turn_id: Some("turn_0".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u_0".into(),
                        text: "initial".into(),
                        badges: vec![],
                    },
                },
                TimelineEvent {
                    seq: 10,
                    epoch: 1,
                    agent_id: aid.clone(),
                    turn_id: Some("turn_0".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a_0".into(),
                        text: "initial reply".into(),
                        streaming: false,
                    },
                },
            ],
            outline_prompts: vec![],
            has_more: false,
            has_older_history: true,
        },
    );

    // 2. Desktop sends lost prompt via fire-and-forget send_prompt_with_behavior
    let lost_text = "日本的 你去日本的panda后台看邮件模板编号 217、216、212";
    core.send_prompt_with_behavior(
        &hid,
        &aid,
        lost_text,
        Some(lost_text.into()),
        vec![],
        ActiveTurnBehavior::Steer,
    );

    let frame = core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx1.recv())
            .await
            .expect("recv")
            .expect("frame")
    });
    match frame {
        crate::OutboundPayload::ConfirmedWire(WireMessage::SendPrompt(_), receipt) => {
            receipt.send(Ok(())).expect("local write ok");
        }
        other => panic!("unexpected frame: {other:?}"),
    }
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.store.has_pending_outbox(&hid).expect("outbox") {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("outbox drained");
    });

    // 3. Disconnect before daemon Ack, reconnect, and receive authoritative catchup WITHOUT lost prompt
    core.handle_unexpected_disconnect(&hid, Some(1));
    let (handle2, _rx2) = crate::HostSessionHandle::new_test_channel();
    {
        let mut hosts = core.hosts.write().expect("write");
        let h = hosts.get_mut(&hid).expect("host");
        h.session_gen = 2;
        h.session = Some(handle2);
        let _ = h.session_gen_tx.send(2);
    }
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(2),
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: aid.clone(),
            events: vec![],
            outline_prompts: vec![],
            has_more: false,
            has_older_history: true,
        },
    );

    // 4. Subsequent turns arrive via TimelineLive
    for ev in [
        TimelineEvent {
            seq: 11,
            epoch: 1,
            agent_id: aid.clone(),
            turn_id: Some("turn_1".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u_q".into(),
                text: "？".into(),
                badges: vec![],
            },
        },
        TimelineEvent {
            seq: 12,
            epoch: 1,
            agent_id: aid.clone(),
            turn_id: Some("turn_2".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u_retry".into(),
                text: format!("你看不到我说的这句话吗！{lost_text}"),
                badges: vec![],
            },
        },
        TimelineEvent {
            seq: 13,
            epoch: 1,
            agent_id: aid.clone(),
            turn_id: Some("turn_3".into()),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: "u_edm".into(),
                text: "现在我们做的这个什么edm bulider有要求模型吗".into(),
                badges: vec![],
            },
        },
    ] {
        core.handle_inbound_wire_for_gen(
            &hid,
            Some(2),
            WireMessage::TimelineLive {
                event: Box::new(ev),
            },
        );
    }

    let delta = core.agent_stage_delta_with_options(&hid, &aid, 0, None, None);
    let prompts: Vec<(u64, String)> = delta
        .changed_turns
        .iter()
        .filter_map(|t| match &t.user_prompt {
            Some(crate::viewmodel::TimelineItemView::UserPrompt { seq, text, .. }) => {
                Some((*seq, text.clone()))
            }
            _ => None,
        })
        .collect();
    assert!(
        prompts.iter().all(|(seq, _)| *seq > 0),
        "orphaned seq==0 prompt must be pruned after authoritative catchup, got: {prompts:?}"
    );
    assert_eq!(
        prompts.last().expect("last").1,
        "现在我们做的这个什么edm bulider有要求模型吗"
    );
}

#[test]
fn zyh_optimistic_prompt_committed_before_disconnect_is_preserved_on_reconnect_catchup() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let hid = "h_zyh_ok".to_string();
    let aid = "ag_zyh_ok".to_string();
    let (handle1, mut rx1) = crate::HostSessionHandle::new_test_channel();
    let now = Utc::now();
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "ZYH Ok Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = 1;
        mem.session = Some(handle1);
        let _ = mem.session_gen_tx.send(1);
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }
    core.send_prompt_with_behavior_and_id(
        &hid,
        &aid,
        "delivered before drop",
        Some("delivered before drop".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_committed_drop".into()),
    );
    let frame = core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), rx1.recv())
            .await
            .expect("recv")
            .expect("frame")
    });
    if let crate::OutboundPayload::ConfirmedWire(_, receipt) = frame {
        receipt.send(Ok(())).expect("ok");
    }
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.store.has_pending_outbox(&hid).expect("outbox") {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("outbox drained");
    });

    core.handle_unexpected_disconnect(&hid, Some(1));
    let (handle2, _rx2) = crate::HostSessionHandle::new_test_channel();
    {
        let mut hosts = core.hosts.write().expect("write");
        let h = hosts.get_mut(&hid).expect("host");
        h.session_gen = 2;
        h.session = Some(handle2);
        let _ = h.session_gen_tx.send(2);
    }
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(2),
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: aid.clone(),
            events: vec![TimelineEvent {
                seq: 21,
                epoch: 1,
                agent_id: aid.clone(),
                turn_id: Some("t_21".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_committed_drop".into(),
                    text: "delivered before drop".into(),
                    badges: vec![],
                },
            }],
            outline_prompts: vec![],
            has_more: false,
            has_older_history: false,
        },
    );
    let delta = core.agent_stage_delta_with_options(&hid, &aid, 0, None, None);
    let prompts: Vec<(u64, String)> = delta
        .changed_turns
        .iter()
        .filter_map(|t| match &t.user_prompt {
            Some(crate::viewmodel::TimelineItemView::UserPrompt { seq, text, .. }) => {
                Some((*seq, text.clone()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(prompts, vec![(21, "delivered before drop".to_string())]);
}

#[test]
fn zyh_outbox_eviction_rolls_back_optimistic_prompt_immediately() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let hid = "h_zyh_evict".to_string();
    let aid = "ag_zyh_evict".to_string();
    let now = Utc::now();
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "ZYH Evict Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = 1;
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }

    // Seed one committed prompt via TimelineCatchup, then one optimistic prompt via send_prompt
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(1),
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: aid.clone(),
            events: vec![TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: aid.clone(),
                turn_id: Some("t_1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_1".into(),
                    text: "earlier prompt".into(),
                    badges: vec![],
                },
            }],
            outline_prompts: vec![],
            has_more: false,
            has_older_history: false,
        },
    );
    core.send_prompt_with_behavior_and_id(
        &hid,
        &aid,
        "doomed optimistic prompt",
        Some("doomed optimistic prompt".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_evicted".into()),
    );

    let (mutated_timeline, _) = {
        let mut hosts = core.hosts.write().expect("write");
        hosts
            .get_mut(&hid)
            .expect("host")
            .rollback_optimistic_prompt_by_message_id(&aid, "u_evicted")
    };
    assert!(mutated_timeline);

    let delta = core.agent_stage_delta_with_options(&hid, &aid, 0, None, None);
    let prompts: Vec<(u64, String)> = delta
        .changed_turns
        .iter()
        .filter_map(|t| match &t.user_prompt {
            Some(crate::viewmodel::TimelineItemView::UserPrompt { seq, text, .. }) => {
                Some((*seq, text.clone()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(prompts, vec![(1, "earlier prompt".to_string())]);
}

#[test]
fn cloud_sync_auth_expired_disables_etag_polling_and_exposes_structured_backoff() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let future_backoff_ms = crate::cloud_sync::now_unix_ms() + 120_000;
    // 1. AuthExpired error suppresses background ETag polling while keeping token state visible
    let mut cfg = crate::cloud_sync::PersistedCloudSyncConfig {
        provider: crate::cloud_sync::CloudSyncProviderKind::GithubGist,
        auto_sync_enabled: true,
        github_access_token: Some("gho_revoked_token".into()),
        github_login: Some("alice".into()),
        gist_id: Some("gist_123".into()),
        last_error: Some("GitHub API error 401: Bad credentials".into()),
        last_error_kind: Some(crate::cloud_sync::CloudSyncErrorKind::AuthExpired),
        backoff_until_ms: None,
        ..Default::default()
    };
    cfg.set_derived_key(&orbit_crypto::generate_random_vault_key());
    crate::cloud_sync::save_sync_config_to_store(&core.store, &cfg).expect("save cfg");
    let st_auth = core.cloud_sync_status();
    assert!(
        !core
            .cloud_sync_poll_eligible
            .load(std::sync::atomic::Ordering::Acquire),
        "AuthExpired must stop background ETag polling until user signs in again"
    );
    assert_eq!(
        st_auth.last_error_kind,
        Some(crate::cloud_sync::CloudSyncErrorKind::AuthExpired)
    );
    assert_eq!(st_auth.retry_after_unix_ms, None);

    // 2. RateLimited error exposes retry_after_unix_ms without marking auth expired
    cfg.last_error = Some("GitHub API rate limit reached (HTTP 429)".into());
    cfg.last_error_kind = Some(crate::cloud_sync::CloudSyncErrorKind::RateLimited);
    cfg.backoff_until_ms = Some(future_backoff_ms);
    crate::cloud_sync::save_sync_config_to_store(&core.store, &cfg).expect("save cfg 2");
    let st_rate = core.cloud_sync_status();
    assert!(
        core.cloud_sync_poll_eligible
            .load(std::sync::atomic::Ordering::Acquire),
        "RateLimited must keep account eligible for polling after backoff expires"
    );
    assert_eq!(
        st_rate.last_error_kind,
        Some(crate::cloud_sync::CloudSyncErrorKind::RateLimited)
    );
    assert_eq!(st_rate.retry_after_unix_ms, Some(future_backoff_ms));
}

#[test]
fn checked_writes_require_live_binding_and_preserve_pending_creation() {
    let (core, host, mut rx) = setup_connected_git_test_core();
    core.runtime.block_on(async {
        let write = |slot| core.write_terminal_input_slot_checked(&host, slot, b"x");
        assert_eq!(write(0).await, Err("invalid terminal slot".into()));
        assert!(write(1).await.is_err());
        let request = Uuid::new_v4();
        let change = |f: &dyn Fn(&mut HostMemoryState)| {
            let mut hosts = core.hosts.write().expect("hosts");
            f(hosts.get_mut(&host).expect("host"));
        };
        change(&|h| {
            h.slot_confirmed_gen.insert(1, h.session_gen);
        });
        assert!(write(1).await.is_err());
        change(&|h| {
            h.slot_terminal_ids.insert(1, "old".into());
        });
        write(1).await.expect("live binding");
        assert!(matches!(
            rx.try_recv(),
            Ok(crate::OutboundPayload::Terminal(_))
        ));
        change(&|h| {
            h.slot_confirmed_gen.clear();
        });
        assert!(write(1).await.is_err());
        change(&|h| {
            h.slot_confirmed_gen.insert(1, h.session_gen);
        });
        while rx.capacity() > 0 {
            write(1).await.expect("fill transport");
        }
        let pending = core.write_terminal_input_checked(&host, "old", b"pending");
        tokio::pin!(pending);
        tokio::select! {
            biased;
            early = &mut pending => panic!("expected backpressure, got {early:?}"),
            _ = tokio::task::yield_now() => {}
        }
        change(&|h| {
            h.begin_pending_slot_create(1, request, true);
        });
        assert!(write(1).await.is_err());
        rx.try_recv().expect("free one frame");
        assert_eq!(pending.await, Err("terminal attachment changed".into()));
        assert_eq!(
            core.write_terminal_input_checked(&host, "old", b"x").await,
            Err("terminal not attached".into())
        );
        assert_eq!(core.ensure_terminal_attached(&host, "old"), Some(2));
        change(&|h| {
            assert!(h.pending_slot_create_by_req.contains_key(&request));
            h.blocked_terminal_slots.extend(3..=250);
        });
        assert_eq!(core.ensure_terminal_attached(&host, "other"), None);
        change(&|h| {
            assert!(h.pending_slot_create_by_req.contains_key(&request));
        });
    });
}

#[test]
fn checked_attachment_exhaustion_preserves_detached_bindings_and_pending_creation() {
    let (core, host, mut out) = setup_connected_git_test_core();
    let attach = |h: &str, t: &str| core.ensure_terminal_attached_checked(h, t);
    assert_eq!(
        attach("", "other"),
        Err("host_id and terminal_id are required".into())
    );
    assert_eq!(
        attach(&host, " "),
        Err("host_id and terminal_id are required".into())
    );
    assert_eq!(
        attach("missing", "other"),
        Err("host `missing` not found".into())
    );
    let request = Uuid::new_v4();
    let bindings = {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(&host).expect("host");
        h.begin_pending_slot_create(1, request, true);
        for slot in 2..=250 {
            h.slot_terminal_ids.insert(slot, format!("detached-{slot}"));
        }
        h.slot_terminal_ids.clone()
    };
    assert_eq!(
        attach(&host, "other"),
        Err("no available terminal slot".into())
    );
    assert_eq!(core.ensure_terminal_attached(&host, "other"), None);
    let hosts = core.hosts.read().expect("hosts");
    let h = hosts.get(&host).expect("host");
    assert_eq!(h.slot_terminal_ids, bindings);
    assert!(h.pending_slot_create_by_req.contains_key(&request));
    assert!(h.pending_slot_create_by_slot.contains_key(&1));
    assert!(out.try_recv().is_err());
}

#[test]
fn reconnect_preserves_full_slots_and_pending_creation() {
    for pending in [false, true] {
        let (core, host, _out) = setup_connected_git_test_core();
        let _subscriber = core.subscribe_terminal_binary(&host, "extra");
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(&host).expect("host");
        let request = Uuid::new_v4();
        if pending {
            h.begin_pending_slot_create(1, request, true);
        }
        for slot in (if pending { 2 } else { 1 })..=250 {
            h.slot_terminal_ids.insert(slot, format!("existing-{slot}"));
        }
        let before = h.slot_terminal_ids.clone();
        let attaches = core.collect_reconnect_terminal_attaches(&host, h, 2, &[]);
        assert_eq!(h.slot_terminal_ids, before);
        assert_eq!(attaches.len(), before.len());
        assert!(
            attaches
                .iter()
                .all(|(_, slot, tid)| before.get(slot) == Some(tid))
        );
        if pending {
            assert!(h.pending_slot_create_by_req.contains_key(&request));
            assert!(!h.pending_slot_attach_by_slot.contains_key(&1));
        }
    }
}

#[test]
fn provider_subagent_reconnect_does_not_skip_unfinished_history_after_live_event() {
    let core = core_with_stage_turns(0);
    let event = |seq| ProviderSubagentEvent {
        seq,
        parent_agent_id: "ag_win".into(),
        subagent_id: "child".into(),
        timestamp: Utc::now(),
        payload: TimelinePayload::AssistantMessage {
            item_id: format!("m{seq}"),
            text: format!("message {seq}"),
            streaming: false,
        },
    };
    let catchup = |events, page: Option<orbit_protocol::ProviderSubagentPageCursor>| {
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            parent_agent_id: "ag_win".into(),
            subagent_id: "child".into(),
            events,
            has_more: page.is_some(),
            page,
        }
    };
    let resubscribe = || {
        let hosts = core.hosts.read().expect("hosts");
        collect_provider_subagent_resubscriptions(&hosts["h_win"])
    };
    core.open_provider_subagent_timeline("h_win", "ag_win", "child");
    let first = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 0,
        after_seq: 0,
    };
    core.handle_inbound_wire("h_win", catchup(vec![event(1)], Some(first)));
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(3)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
    core.open_provider_subagent_timeline("h_win", "ag_win", "child");
    assert!(matches!(
        core.hosts.read().expect("hosts")["h_win"]
            .transient_requests
            .last(),
        Some(WireMessage::SubscribeProviderSubagent {
            since_seq: 0,
            after_seq: None,
            ..
        })
    ));
    let old_gen = core.hosts.read().expect("hosts")["h_win"]
        .session_gen
        .wrapping_sub(1);
    core.handle_inbound_wire_for_gen("h_win", Some(old_gen), catchup(vec![], None));
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
    core.handle_inbound_wire("h_win", catchup(vec![event(1), event(2)], None));
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 3)]);
    let events = core.provider_subagent_timeline("h_win", "ag_win", "child");
    assert_eq!(
        events.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![1, 2, 3]
    );

    let edits = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 3,
        after_seq: 0,
    };
    core.handle_inbound_wire("h_win", catchup(vec![event(1)], Some(edits)));
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(5)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 3)]);
    core.hosts
        .write()
        .expect("hosts")
        .get_mut("h_win")
        .expect("host")
        .trim_for_memory_pressure(true);
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
}
