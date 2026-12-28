use super::*;

#[test]
fn extract_response_request_id_recognizes_agent_forked() {
    let req_id = Uuid::new_v4();
    let now = Utc::now();
    let msg = WireMessage::AgentForked {
        request_id: req_id,
        agent: Box::new(orbit_protocol::AgentSummary {
            agent_id: "ag_fork".into(),
            workspace_id: "ws_1".into(),
            cwd: "/tmp/repo".into(),
            title: "Forked".into(),
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: orbit_protocol::AgentStatus::Idle,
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
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 2,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: Some("ag_src".into()),
            forked_at_seq: Some(2),
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }),
        workspace: None,
    };
    assert_eq!(extract_response_request_id(&msg), Some(req_id));
}

#[test]
fn extract_response_request_id_recognizes_workspace_file_responses() {
    let req_id = Uuid::new_v4();
    let read_resp = WireMessage::WorkspaceFileContentResponse(Box::new(
        orbit_protocol::WorkspaceFileContentResponsePayload {
            request_id: req_id,
            cwd: "/tmp/repo".into(),
            path: "a.rs".into(),
            resolved_path: "/tmp/repo/a.rs".into(),
            content_kind: "text".into(),
            mime_type: Some("text/plain".into()),
            content: "fn main() {}\n".into(),
            size_bytes: 13,
            truncated: false,
            etag: Some("abc".into()),
            mtime_unix_ms: Some(1),
            writable: true,
            line_ending: Some("lf".into()),
            offset_bytes: 0,
            next_offset_bytes: 13,
            etag_mismatch: false,
        },
    ));
    let write_resp = WireMessage::WorkspaceFileWritten {
        request_id: req_id,
        cwd: "/tmp/repo".into(),
        path: "a.rs".into(),
        etag: "def".into(),
        size_bytes: 14,
        mtime_unix_ms: Some(2),
        conflict: None,
    };
    let mutate_resp = WireMessage::WorkspaceEntryMutated {
        request_id: req_id,
        cwd: "/tmp/repo".into(),
        path: "a.rs".into(),
        new_path: Some("b.rs".into()),
        action: "renamed".into(),
    };
    assert_eq!(extract_response_request_id(&read_resp), Some(req_id));
    assert_eq!(extract_response_request_id(&write_resp), Some(req_id));
    assert_eq!(extract_response_request_id(&mutate_resp), Some(req_id));
}

#[test]
fn extract_response_request_id_recognizes_external_mcp_responses() {
    let req_id = Uuid::new_v4();
    let snap = WireMessage::ExternalMcpServersSnapshot {
        request_id: req_id,
        servers: Vec::new(),
    };
    let probe = WireMessage::ExternalMcpProbeResponse {
        request_id: req_id,
        server_id: "orbit_user:github".into(),
        result: Box::new(orbit_protocol::McpProbeResult {
            ok: true,
            server_name: Some("github".into()),
            server_version: Some("1.0.0".into()),
            protocol_version: Some("2025-03-26".into()),
            tools: Vec::new(),
            prompts: Vec::new(),
            latency_ms: 12,
            error: None,
            probed_at_ms: 1_760_000_000_000,
        }),
    };
    assert_eq!(extract_response_request_id(&snap), Some(req_id));
    assert_eq!(extract_response_request_id(&probe), Some(req_id));
}

#[test]
fn extract_response_request_id_recognizes_conditional_timer_responses() {
    let req_id = Uuid::new_v4();
    let rec = orbit_protocol::ConditionalTimerRecord {
        timer_id: "tmr_1".into(),
        agent_id: "ag_1".into(),
        workspace_id: "ws_1".into(),
        prompt: "Ping".into(),
        duration_seconds: 60,
        condition: orbit_protocol::TimerCondition::AnyMessage,
        state: orbit_protocol::ConditionalTimerState::Armed,
        created_at_ms: 1,
        fire_at_ms: 61_000,
        resolved_at_ms: None,
        resolved_reason: None,
    };
    assert_eq!(
        extract_response_request_id(&WireMessage::ConditionalTimerCreated {
            request_id: req_id,
            timer: Box::new(rec.clone()),
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::ConditionalTimersSnapshot {
            request_id: req_id,
            timers: vec![rec.clone()],
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::ConditionalTimerUpdated {
            request_id: req_id,
            timer: Box::new(rec),
        }),
        Some(req_id)
    );
}

#[test]
fn extract_response_request_id_recognizes_browser_responses() {
    let req_id = Uuid::new_v4();
    let sess = orbit_protocol::BrowserSessionSummary {
        session_id: "br_1".into(),
        agent_id: Some("ag_1".into()),
        url: "http://localhost:3000".into(),
        title: "App".into(),
        viewport_width: 1280,
        viewport_height: 800,
        headless: true,
        element_count: 1,
        console_errors: Vec::new(),
        recent_actions: Vec::new(),
        last_screenshot_base64: None,
        updated_at_ms: 1,
    };
    assert_eq!(
        extract_response_request_id(&WireMessage::BrowserSessionsSnapshot {
            request_id: req_id,
            sessions: vec![sess.clone()],
            policy: orbit_protocol::BrowserPolicyConfig::default(),
            chrome_binary: None,
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::BrowserSessionUpdated {
            request_id: req_id,
            session: Box::new(sess.clone()),
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::BrowserActionResponse {
            request_id: req_id,
            session: Box::new(sess),
            elements: Vec::new(),
            screenshot_base64: None,
            text_excerpt: None,
            captcha_detected: false,
            picked_element: None,
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::PreviewTunnelOpened {
            request_id: req_id,
            tunnel_id: Uuid::new_v4(),
            target_port: 5173,
        }),
        Some(req_id)
    );
}

#[test]
fn extract_response_request_id_recognizes_workflow_responses() {
    let req_id = Uuid::new_v4();
    let run = orbit_protocol::WorkflowRunRecord {
        run_id: "wf_1".into(),
        name: "Batch".into(),
        kind: orbit_protocol::WorkflowKind::BatchCsv,
        workspace_cwd: "/tmp/repo".into(),
        owner_agent_id: None,
        status: orbit_protocol::WorkflowRunStatus::Running,
        max_concurrency: 2,
        verify_command: None,
        winner_step_id: None,
        steps: Vec::new(),
        created_at_ms: 1,
        updated_at_ms: 1,
        finished_at_ms: None,
    };
    assert_eq!(
        extract_response_request_id(&WireMessage::WorkflowRunUpdated {
            request_id: req_id,
            run: Box::new(run.clone()),
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::WorkflowRunsSnapshot {
            request_id: req_id,
            runs: vec![run],
        }),
        Some(req_id)
    );
}

#[test]
fn prepare_direct_peer_endpoints_filters_tun_benchmark_and_orders_tiers() {
    let prepared = prepare_direct_peer_endpoints(&[
        "ws://198.18.0.1:6868/ws".into(),
        "192.168.139.5:6868".into(),
        "ws://192.168.50.50:6868/ws".into(),
        "ws://198.19.10.1:6868/ws".into(),
        "127.0.0.1:6868".into(),
        "ws://192.168.50.50:6868/ws".into(),
        "".into(),
    ]);
    assert_eq!(
        prepared,
        vec![
            "ws://127.0.0.1:6868/ws",
            "ws://192.168.50.50:6868/ws",
            "ws://192.168.139.5:6868/ws",
        ]
    );
}

#[test]
fn extract_response_request_id_recognizes_mesh_token_responses() {
    let req_id = Uuid::new_v4();
    let summary = orbit_protocol::MeshTokenSummary {
        token_id: "mt_test".into(),
        mesh_id: "mesh_alice".into(),
        peer_host_id: "host_devbox".into(),
        label: "Devbox".into(),
        allowed_host_ids: vec![],
        created_at: Utc::now(),
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    assert_eq!(
        extract_response_request_id(&WireMessage::MeshTokenIssued {
            request_id: req_id,
            token: Box::new(summary.clone()),
            secret: "tok_secret".into(),
        }),
        Some(req_id)
    );
    assert_eq!(
        extract_response_request_id(&WireMessage::MeshTokensSnapshot {
            request_id: req_id,
            tokens: vec![summary],
        }),
        Some(req_id)
    );
}

#[tokio::test]
async fn sync_mesh_members_lww_tombstones_colliding_labels_and_fail_closed() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
    let mgr = ConnectedHostsManager::new("host_devbox".into(), Arc::clone(&store));

    // 1. Alice and Bob both register peers labeled "MacBook Pro" with distinct host_ids
    let alice_members = vec![MeshMemberSpec {
        host_id: "host_mac_alice".into(),
        label: "MacBook Pro".into(),
        daemon_pubkey_b64: "pk_alice".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com".into()),
        auth_secret: "tok_alice".into(),
        token_id: Some("mt_alice".into()),
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some("alice-mac.local".into()),
        available_providers: vec![orbit_protocol::ProviderKind::ClaudeCode],
        updated_at_ms: 100,
    }];
    let bob_members = vec![MeshMemberSpec {
        host_id: "host_mac_bob".into(),
        label: "MacBook Pro".into(),
        daemon_pubkey_b64: "pk_bob".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com".into()),
        auth_secret: "tok_bob".into(),
        token_id: Some("mt_bob".into()),
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some("bob-mac.local".into()),
        available_providers: vec![orbit_protocol::ProviderKind::Codex],
        updated_at_ms: 100,
    }];

    let (alice_sum, _) = mgr
        .sync_mesh_members("mesh_alice", alice_members, HashMap::new())
        .await
        .expect("sync alice");
    assert_eq!(alice_sum.len(), 1);
    assert_eq!(
        alice_sum[0].available_providers,
        vec![orbit_protocol::ProviderKind::ClaudeCode]
    );
    assert_eq!(alice_sum[0].hostname.as_deref(), Some("alice-mac.local"));

    let (bob_sum, _) = mgr
        .sync_mesh_members("mesh_bob", bob_members, HashMap::new())
        .await
        .expect("sync bob");
    assert_eq!(bob_sum.len(), 1);

    // Unscoped resolve must fail closed when >= 2 meshes exist
    assert!(mgr.resolve_effective_mesh_id(None).is_err());
    assert!(mgr.resolve_host_id("MacBook Pro").await.is_none());

    // Scoped resolution disambiguates identical labels cleanly
    let alice_scope = MeshScope::new("mesh_alice", []).expect("scope");
    let bob_scope = MeshScope::new("mesh_bob", []).expect("scope");
    assert_eq!(
        mgr.resolve_host_id_for_scope(Some(&alice_scope), "MacBook Pro")
            .await
            .expect("resolve alice host")
            .as_deref(),
        Some("host_mac_alice")
    );
    assert_eq!(
        mgr.resolve_host_id_for_scope(Some(&bob_scope), "MacBook Pro")
            .await
            .expect("resolve bob host")
            .as_deref(),
        Some("host_mac_bob")
    );

    // 2. Delete Alice's member at ts=200; stale iPhone sync at ts=150 MUST NOT resurrect it
    let mut removals = HashMap::new();
    removals.insert("host_mac_alice".to_string(), 200);
    let (after_del, removed_regs) = mgr
        .sync_mesh_members("mesh_alice", vec![], removals)
        .await
        .expect("delete");
    assert!(after_del.is_empty());
    assert_eq!(removed_regs.len(), 1);

    let stale_iphone = vec![MeshMemberSpec {
        host_id: "host_mac_alice".into(),
        label: "MacBook Pro".into(),
        daemon_pubkey_b64: "pk_alice".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com".into()),
        auth_secret: "tok_old".into(),
        token_id: Some("mt_old".into()),
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some("alice-mac.local".into()),
        available_providers: vec![],
        updated_at_ms: 150,
    }];
    let (after_stale, _) = mgr
        .sync_mesh_members("mesh_alice", stale_iphone, HashMap::new())
        .await
        .expect("stale sync");
    assert!(after_stale.is_empty());

    // 3. Re-add at ts=300 clears tombstone cleanly
    let re_add = vec![MeshMemberSpec {
        host_id: "host_mac_alice".into(),
        label: "Alice Mac Rebuilt".into(),
        daemon_pubkey_b64: "pk_alice".into(),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com".into()),
        auth_secret: "tok_new".into(),
        token_id: Some("mt_new".into()),
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some("alice-mac.local".into()),
        available_providers: vec![],
        updated_at_ms: 300,
    }];
    let (after_readd, _) = mgr
        .sync_mesh_members("mesh_alice", re_add, HashMap::new())
        .await
        .expect("readd");
    assert_eq!(after_readd.len(), 1);
    assert_eq!(after_readd[0].label, "Alice Mac Rebuilt");
}

#[tokio::test]
async fn resolve_effective_mesh_id_legacy_default_and_enabled_only_rules() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
    let mgr = ConnectedHostsManager::new("host_devbox".into(), Arc::clone(&store));

    let insert_row = |reg_id: &str, mesh_id: &str, host_id: &str, label: &str, enabled: bool| {
        let now = chrono::Utc::now();
        store
            .upsert_connected_host(&StoredConnectedHost {
                registration_id: reg_id.into(),
                mesh_id: mesh_id.into(),
                host_id: Some(host_id.into()),
                label: label.into(),
                daemon_pubkey_b64: format!("pk_{host_id}"),
                direct_endpoints: Vec::new(),
                relay_url: Some("wss://relay.example.com".into()),
                pairing_secret: "sec".into(),
                token_id: None,
                ssh_alias: None,
                remote_daemon_port: None,
                cached_hostname: None,
                cached_providers: Vec::new(),
                updated_at_ms: 100,
                enabled,
                created_at: now,
                updated_at: now,
            })
            .expect("upsert connected host");
    };

    // Case 1: ["default", "fleet_a"] -> unscoped falls back to "default"
    insert_row("reg_def", "default", "host_legacy", "Legacy Peer", true);
    insert_row("reg_fa", "fleet_a", "host_fa", "Alice Peer", true);
    assert_eq!(
        mgr.resolve_effective_mesh_id(None)
            .expect("resolve default"),
        "default"
    );
    assert_eq!(
        resolve_mesh_id_from_store(&store, None).expect("store resolve default"),
        "default"
    );

    // Case 2: ["default", "fleet_a", "fleet_b"] -> unscoped still resolves "default",
    // while explicit fleet_a / fleet_b remain strictly isolated
    insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", true);
    assert_eq!(
        mgr.resolve_effective_mesh_id(None)
            .expect("resolve default among 3 meshes"),
        "default"
    );
    let fa_scope = MeshScope::new("fleet_a", Vec::<String>::new()).expect("fa scope");
    let fb_scope = MeshScope::new("fleet_b", Vec::<String>::new()).expect("fb scope");
    assert_eq!(
        mgr.resolve_host_id_for_scope(Some(&fa_scope), "Bob Peer")
            .await
            .expect("fa query bob"),
        None
    );
    assert_eq!(
        mgr.resolve_host_id_for_scope(Some(&fb_scope), "Bob Peer")
            .await
            .expect("fb query bob")
            .as_deref(),
        Some("host_fb")
    );

    // Case 3: Disabled "default" + disabled "fleet_b" -> only enabled "fleet_a" active -> resolves "fleet_a"
    insert_row("reg_def", "default", "host_legacy", "Legacy Peer", false);
    insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", false);
    assert_eq!(
        mgr.resolve_effective_mesh_id(None)
            .expect("resolve sole enabled fleet_a"),
        "fleet_a"
    );

    // Case 4: ["mesh_alice", "mesh_bob"] with no "default" -> STILL fails closed for unscoped
    store.delete_connected_host("reg_def").expect("del def");
    insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", true);
    let err = mgr
        .resolve_effective_mesh_id(None)
        .expect_err("non-default multiple meshes must still fail closed");
    assert!(
        err.to_string().contains("multiple isolated meshes"),
        "unexpected error: {err}"
    );
}

#[tokio::test]
async fn incomplete_add_cannot_undo_a_saved_or_simultaneous_removal() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
    let manager = ConnectedHostsManager::new("local".into(), Arc::clone(&store));
    let member = MeshMemberSpec {
        host_id: "peer".into(),
        label: "Peer".into(),
        daemon_pubkey_b64: "pk_peer".into(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        auth_secret: "test".into(),
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: None,
        available_providers: Vec::new(),
        updated_at_ms: 300,
    };
    for mesh in ["simultaneous", "saved"] {
        let mut incomplete = member.clone();
        let mut removals = HashMap::new();
        if mesh == "saved" {
            store
                .upsert_mesh_tombstone(mesh, "peer", 200)
                .expect("record removal");
            incomplete.auth_secret.clear();
        } else {
            removals.insert("peer".to_string(), 200);
            incomplete.daemon_pubkey_b64.clear();
        }
        let (hosts, _) = manager
            .sync_mesh_members(mesh, vec![incomplete], removals)
            .await
            .expect("ignore incomplete add");
        assert!(hosts.is_empty());
        let stale = MeshMemberSpec {
            updated_at_ms: 150,
            ..member.clone()
        };
        let (hosts, _) = manager
            .sync_mesh_members(mesh, vec![stale], HashMap::new())
            .await
            .expect("replay");
        assert!(hosts.is_empty(), "{mesh} deletion lost on replay");
        assert_eq!(
            store
                .get_mesh_tombstone(mesh, "peer")
                .expect("read removal"),
            Some(200)
        );

        let (hosts, _) = manager
            .sync_mesh_members(mesh, vec![member.clone()], HashMap::new())
            .await
            .expect("valid add");
        assert_eq!(hosts.len(), 1);
        assert_eq!(
            store
                .get_mesh_tombstone(mesh, "peer")
                .expect("read removal"),
            None
        );
    }
}

#[tokio::test]
async fn start_all_cleans_up_pre_upgrade_zombie_fleets_and_default_shadows() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
    let now = Utc::now();

    let fleet_zombie = "fleet_11111111111111111111111111111111";
    let fleet_active = "fleet_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let fleet_bob = "fleet_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    let insert = |reg: &str, mesh: &str, hid: &str, pk: &str, ts_ms: i64| {
        store
            .upsert_connected_host(&StoredConnectedHost {
                registration_id: reg.into(),
                mesh_id: mesh.into(),
                host_id: Some(hid.into()),
                label: hid.into(),
                daemon_pubkey_b64: pk.into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: "sec_test_1234567890".into(),
                token_id: None,
                ssh_alias: None,
                remote_daemon_port: Some(6868),
                cached_hostname: Some(hid.into()),
                cached_providers: vec![],
                updated_at_ms: ts_ms,
                enabled: true,
                created_at: now,
                updated_at: now,
            })
            .expect("insert");
    };

    // Pre-upgrade DB with default shadow, zombie fleet, active fleet, and distinct tenant Bob.
    insert("reg_def_shadow", DEFAULT_MESH_ID, "peer_a", "pk_a", 100);
    insert("reg_zombie_a", fleet_zombie, "peer_a", "pk_a", 200);
    insert("reg_active_a", fleet_active, "peer_a", "pk_a", 500);
    insert("reg_active_b", fleet_active, "peer_b", "pk_b", 500);
    insert("reg_bob_mac", fleet_bob, "peer_bob", "pk_bob", 300);

    let manager = ConnectedHostsManager::new("host_self".into(), Arc::clone(&store));
    manager.start_all().await;

    assert!(
        store
            .list_connected_hosts_for_mesh(DEFAULT_MESH_ID)
            .expect("default")
            .is_empty(),
        "startup cleanup must drop default shadow rows"
    );
    assert!(
        store
            .list_connected_hosts_for_mesh(fleet_zombie)
            .expect("zombie")
            .is_empty(),
        "startup cleanup must retire pre-upgrade zombie fleet before spawning link tasks"
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_active)
            .expect("active")
            .len(),
        2
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_bob)
            .expect("bob")
            .len(),
        1
    );

    // Only the 3 legitimate registrations (2 active + 1 bob) should have live link tasks!
    let live_link_count = manager.links.read().await.len();
    assert_eq!(
        live_link_count, 3,
        "only non-zombie registrations may spawn LiveHostLink tasks"
    );
}
