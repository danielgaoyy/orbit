use super::*;
use orbit_protocol::{MeshScope, ScheduleKind, ScheduleSpec, ScheduleStatus, ScheduleTarget};

fn connected_host(reg: &str, mesh: &str, hid: &str, label: &str) -> StoredConnectedHost {
    let now = Utc::now();
    StoredConnectedHost {
        registration_id: reg.into(),
        mesh_id: mesh.into(),
        host_id: Some(hid.into()),
        label: label.into(),
        daemon_pubkey_b64: format!("pk_{hid}"),
        direct_endpoints: vec![],
        relay_url: Some("wss://relay.example.com".into()),
        pairing_secret: format!("sec_{reg}"),
        token_id: Some(format!("tok_{reg}")),
        ssh_alias: None,
        remote_daemon_port: Some(6868),
        cached_hostname: Some(format!("hn_{hid}")),
        cached_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms: 100,
        enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[test]
fn connected_host_cache_preserves_edits_and_cannot_recreate_a_peer() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let mut row = connected_host("reg", "mesh", "peer", "Old");
    store.upsert_connected_host(&row).expect("register");
    let read = || store.get_connected_host("reg").expect("read");
    let refresh = || {
        store
            .update_connected_host_cache("reg", "peer", "new", &[ProviderKind::Codex])
            .expect("cache")
    };
    row.label = "Edited".into();
    row.updated_at_ms += 1;
    store.upsert_connected_host(&row).expect("rename");
    refresh();
    row.cached_hostname = Some("new".into());
    row.cached_providers = vec![ProviderKind::Codex];
    assert_eq!(read().as_ref(), Some(&row));
    let expected = std::slice::from_ref(&row);
    assert_eq!(
        store
            .get_connected_host_by_host_id("peer")
            .expect("host")
            .as_ref(),
        Some(&row)
    );
    assert_eq!(store.list_connected_hosts().expect("all"), expected);
    assert_eq!(
        store.list_connected_hosts_for_mesh("mesh").expect("scoped"),
        expected
    );
    assert_eq!(
        store
            .get_connected_host_in_mesh("mesh", "peer")
            .expect("in mesh")
            .as_ref(),
        Some(&row)
    );
    store
        .update_connected_host_cache("reg", "peer", "", &[])
        .expect("empty");
    store
        .update_connected_host_cache("reg", "other", "unrelated", &[])
        .expect("other peer");
    assert_eq!(read().as_ref(), Some(&row));

    row.enabled = false;
    row.cached_hostname = Some("offline".into());
    store.upsert_connected_host(&row).expect("disable");
    refresh();
    assert_eq!(read().as_ref(), Some(&row));
    store.delete_connected_host("reg").expect("remove");
    refresh();
    assert!(read().is_none());
}

#[test]
fn scoped_connected_hosts_tombstones_and_mesh_tokens_lifecycle() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();

    store
        .upsert_connected_host(&connected_host(
            "ch_a",
            "mesh_alice",
            "host_mac_a",
            "MacBook Pro",
        ))
        .expect("alice host");
    store
        .upsert_connected_host(&connected_host(
            "ch_b",
            "mesh_bob",
            "host_mac_b",
            "MacBook Pro",
        ))
        .expect("bob host");

    assert_eq!(
        store
            .list_distinct_connected_host_meshes()
            .expect("list distinct meshes"),
        vec!["mesh_alice", "mesh_bob"]
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh("mesh_alice")
            .expect("list alice mesh")
            .len(),
        1
    );
    assert_eq!(
        store
            .get_connected_host_in_mesh("mesh_bob", "host_mac_a")
            .expect("query bob mesh"),
        None
    );
    assert_eq!(
        store
            .get_connected_host_in_mesh("mesh_bob", "host_mac_b")
            .expect("query bob host b")
            .expect("bob host b exists")
            .cached_hostname
            .as_deref(),
        Some("hn_host_mac_b")
    );

    // LWW Tombstones
    store
        .upsert_mesh_tombstone("mesh_alice", "host_old", 500)
        .expect("tombstone 500");
    store
        .upsert_mesh_tombstone("mesh_alice", "host_old", 300)
        .expect("older tombstone ignored");
    assert_eq!(
        store
            .get_mesh_tombstone("mesh_alice", "host_old")
            .expect("get tombstone"),
        Some(500)
    );
    assert_eq!(
        store
            .list_mesh_tombstones("mesh_alice")
            .expect("list tombstones")
            .get("host_old"),
        Some(&500)
    );
    store
        .clear_mesh_tombstone("mesh_alice", "host_old")
        .expect("clear");
    assert_eq!(
        store
            .get_mesh_tombstone("mesh_alice", "host_old")
            .expect("tombstone cleared"),
        None
    );

    // Scoped Mesh Tokens
    let tok_active = StoredMeshToken {
        token_id: "mt_1".into(),
        mesh_id: "mesh_alice".into(),
        peer_host_id: "host_devbox".into(),
        label: "Devbox".into(),
        secret: "secret_token_alpha_1234567890".into(),
        allowed_host_ids: vec!["host_spark".into()],
        created_at: now,
        expires_at: Some(now + chrono::Duration::hours(1)),
        revoked_at: None,
        last_used_at: None,
    };
    let tok_bob = StoredMeshToken {
        token_id: "mt_bob".into(),
        mesh_id: "mesh_bob".into(),
        peer_host_id: "host_devbox".into(),
        label: "Devbox".into(),
        secret: "secret_token_bob_1234567890".into(),
        allowed_host_ids: vec!["host_mac_b".into()],
        created_at: now,
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    let tok_expired = StoredMeshToken {
        token_id: "mt_exp".into(),
        mesh_id: "mesh_alice".into(),
        peer_host_id: "host_old".into(),
        label: "Old".into(),
        secret: "secret_expired_1234567890".into(),
        allowed_host_ids: vec![],
        created_at: now - chrono::Duration::hours(2),
        expires_at: Some(now - chrono::Duration::minutes(5)),
        revoked_at: None,
        last_used_at: None,
    };
    store.upsert_mesh_token(&tok_active).expect("upsert active");
    store.upsert_mesh_token(&tok_bob).expect("upsert bob");
    store
        .upsert_mesh_token(&tok_expired)
        .expect("upsert expired");

    assert!(
        store
            .find_active_mesh_token_by_secret("secret_token_alpha_1234567890", now)
            .expect("find active token")
            .is_some()
    );
    assert!(
        store
            .find_active_mesh_token_by_secret("secret_expired_1234567890", now)
            .expect("find expired token")
            .is_none()
    );
    assert!(
        store
            .is_mesh_token_active("mt_1", "secret_token_alpha_1234567890", now)
            .expect("check active token")
    );
    assert!(
        !store
            .is_mesh_token_active("mt_1", "wrong", now)
            .expect("wrong token check")
    );

    assert_eq!(store.prune_expired_mesh_tokens(now).expect("prune"), 1);
    assert_eq!(store.list_mesh_tokens(None).expect("all meshes").len(), 2);
    assert_eq!(
        store.list_mesh_tokens(Some("mesh_bob")).expect("bob mesh"),
        [tok_bob]
    );
    // Cross-mesh revocation scoped to mesh_alice must NEVER revoke Bob's token by token_id
    assert_eq!(
        store
            .revoke_mesh_tokens(Some("mt_bob"), Some("mesh_alice"), None, now)
            .expect("cross-mesh revoke"),
        0
    );
    assert!(
        store
            .is_mesh_token_active("mt_bob", "secret_token_bob_1234567890", now)
            .expect("bob token remains active")
    );

    let revoked = store
        .revoke_mesh_tokens(Some("mt_1"), Some("mesh_alice"), None, now)
        .expect("revoke");
    assert_eq!(revoked, 1);
    assert!(
        !store
            .is_mesh_token_active("mt_1", "secret_token_alpha_1234567890", now)
            .expect("revoked token inactive")
    );
    assert!(
        store
            .find_active_mesh_token_by_secret("secret_token_alpha_1234567890", now)
            .expect("lookup revoked")
            .is_none()
    );

    // Schedule mesh_scope persistence
    let sched = ScheduleSpec {
        schedule_id: "sch_scoped".into(),
        kind: ScheduleKind::Schedule,
        name: "Nightly".into(),
        cron_expr: "0 2 * * *".into(),
        timezone: None,
        prompt: "Run".into(),
        status: ScheduleStatus::Active,
        target: ScheduleTarget::ExistingAgent {
            agent_id: "ag_1".into(),
        },
        max_runs: None,
        run_count: 0,
        expires_at: None,
        last_run_at: None,
        next_run_at: None,
        created_by_agent: None,
        mesh_scope: MeshScope::new("mesh_alice", vec!["host_spark".into()]),
        created_at: now,
        updated_at: now,
    };
    store.upsert_schedule(&sched).expect("upsert sched");
    let loaded_sched = store
        .get_schedule("sch_scoped")
        .expect("get schedule")
        .expect("schedule present");
    assert_eq!(loaded_sched.mesh_scope, sched.mesh_scope);
}

#[test]
fn migrate_mesh_scope_and_token_scope_matching_preserve_unrelated_meshes() {
    let store = OrbitStore::open_in_memory().expect("in-memory store");
    let now = Utc::now();

    let ws = orbit_protocol::WorkspaceSummary {
        workspace_id: "ws_mig".into(),
        cwd: "/tmp/mig".into(),
        title: "mig".into(),
        project_root: Some("/tmp/mig".into()),
        git_branch: Some("main".into()),
        is_worktree: false,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
        mission_goal: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
        updated_at: now,
    };
    store.upsert_workspace(&ws).expect("upsert ws");

    let mk_agent = |id: &str, mesh_id: &str, hosts: Option<&str>, ts: chrono::DateTime<Utc>| {
        let mut labels = HashMap::new();
        labels.insert(orbit_protocol::LABEL_MESH_ID.to_string(), mesh_id.into());
        if let Some(h) = hosts {
            labels.insert(orbit_protocol::LABEL_MESH_HOSTS.to_string(), h.into());
        }
        orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_mig".into(),
            cwd: "/tmp/mig".into(),
            title: id.into(),
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::FullAccess,
            status: orbit_protocol::AgentStatus::Idle,
            attention: orbit_protocol::AttentionState::None,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
            latest_seq: 0,
            timeline_epoch: 0,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_phase: None,
            foreground_started_at_ms: None,
            last_activity_at: Some(ts),
            last_human_prompt_at: Some(ts),
            created_at: ts,
            updated_at: ts,
        }
    };

    let older_ts = now - chrono::Duration::hours(2);
    store
        .upsert_agent(&mk_agent("ag_old_1", "mesh_old", None, older_ts), None)
        .expect("ag_old_1");
    store
        .upsert_agent(
            &mk_agent("ag_old_narrow", "mesh_old", Some("host_a"), older_ts),
            None,
        )
        .expect("ag_old_narrow");
    store
        .upsert_agent(&mk_agent("ag_bob", "mesh_bob", None, older_ts), None)
        .expect("ag_bob");

    let mk_sched = |id: &str, mesh_id: &str| ScheduleSpec {
        schedule_id: id.into(),
        kind: ScheduleKind::Schedule,
        name: id.into(),
        cron_expr: "0 2 * * *".into(),
        timezone: None,
        prompt: "Run".into(),
        status: ScheduleStatus::Active,
        target: ScheduleTarget::ExistingAgent {
            agent_id: "ag_old_1".into(),
        },
        max_runs: None,
        run_count: 0,
        expires_at: None,
        last_run_at: None,
        next_run_at: None,
        created_by_agent: None,
        mesh_scope: MeshScope::new(mesh_id, vec!["host_a".into()]),
        created_at: older_ts,
        updated_at: older_ts,
    };
    store
        .upsert_schedule(&mk_sched("sch_old", "mesh_old"))
        .expect("sch_old");
    store
        .upsert_schedule(&mk_sched("sch_bob", "mesh_bob"))
        .expect("sch_bob");

    let (mig_agents, mig_scheds) = store
        .migrate_mesh_scope("mesh_old", "mesh_new")
        .expect("migrate_mesh_scope");
    assert_eq!(mig_agents.len(), 2);
    assert_eq!(mig_scheds.len(), 1);

    let ag1 = store.get_agent("ag_old_1").expect("get").expect("exists");
    assert_eq!(
        ag1.mesh_scope(),
        MeshScope::new("mesh_new", Vec::<String>::new())
    );
    assert_eq!(
        ag1.updated_at, older_ts,
        "mesh migration must preserve agent updated_at"
    );

    let ag_narrow = store
        .get_agent("ag_old_narrow")
        .expect("get")
        .expect("exists");
    assert_eq!(
        ag_narrow.mesh_scope(),
        MeshScope::new("mesh_new", vec!["host_a".into()])
    );

    let ag_bob = store.get_agent("ag_bob").expect("get").expect("exists");
    assert_eq!(
        ag_bob.mesh_scope(),
        MeshScope::new("mesh_bob", Vec::<String>::new()),
        "unrelated tenant mesh must stay untouched"
    );

    let sch_old = store.get_schedule("sch_old").expect("get").expect("exists");
    assert_eq!(
        sch_old.mesh_scope,
        MeshScope::new("mesh_new", vec!["host_a".into()])
    );
    let sch_bob = store.get_schedule("sch_bob").expect("get").expect("exists");
    assert_eq!(
        sch_bob.mesh_scope,
        MeshScope::new("mesh_bob", vec!["host_a".into()])
    );

    // Token scope matching check for in-place allowlist expansion
    let mut tok = StoredMeshToken {
        token_id: "mt_exp".into(),
        mesh_id: "mesh_new".into(),
        peer_host_id: "host_peer".into(),
        label: "Peer".into(),
        secret: "secret_expand_token_1234567890".into(),
        allowed_host_ids: vec!["host_a".into(), "host_b".into()],
        created_at: now,
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    store.upsert_mesh_token(&tok).expect("upsert tok");
    assert!(
        store
            .is_mesh_token_active_matching_scope(
                "mt_exp",
                &tok.secret,
                &["host_b".into(), "host_a".into()],
                now,
            )
            .expect("match")
    );
    tok.allowed_host_ids.push("host_c".into());
    store.upsert_mesh_token(&tok).expect("expand tok");
    assert!(
        !store
            .is_mesh_token_active_matching_scope(
                "mt_exp",
                &tok.secret,
                &["host_a".into(), "host_b".into()],
                now,
            )
            .expect("stale narrow scope must fail match")
    );
    assert!(
        store
            .is_mesh_token_active_matching_scope(
                "mt_exp",
                &tok.secret,
                &["host_a".into(), "host_b".into(), "host_c".into()],
                now,
            )
            .expect("expanded scope must match")
    );
}

#[test]
fn migrate_mesh_scope_retires_old_connected_hosts_tombstones_and_tokens() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();

    store
        .upsert_connected_host(&connected_host("reg_old", "fleet_old", "host_peer", "Peer"))
        .expect("old connected host");
    store
        .upsert_connected_host(&connected_host("reg_new", "fleet_new", "host_peer", "Peer"))
        .expect("new connected host");
    store
        .upsert_connected_host(&connected_host(
            "reg_bob",
            "mesh_bob",
            "host_bob_mac",
            "Bob Mac",
        ))
        .expect("bob connected host");
    store
        .upsert_mesh_tombstone("fleet_old", "host_removed", 1234)
        .expect("old tombstone");
    store
        .upsert_mesh_tombstone("mesh_bob", "host_bob_removed", 1234)
        .expect("bob tombstone");

    let tok_old = StoredMeshToken {
        token_id: "mt_old".into(),
        mesh_id: "fleet_old".into(),
        peer_host_id: "host_peer".into(),
        label: "Peer".into(),
        secret: "sec_old_tok_1234567890".into(),
        allowed_host_ids: vec!["host_peer".into()],
        created_at: now,
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    let tok_bob = StoredMeshToken {
        token_id: "mt_bob".into(),
        mesh_id: "mesh_bob".into(),
        peer_host_id: "host_bob_mac".into(),
        label: "Bob Mac".into(),
        secret: "sec_bob_tok_1234567890".into(),
        allowed_host_ids: vec!["host_bob_mac".into()],
        created_at: now,
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    store.upsert_mesh_token(&tok_old).expect("tok_old");
    store.upsert_mesh_token(&tok_bob).expect("tok_bob");

    let outcome = store
        .migrate_mesh_scope_with_cleanup("fleet_old", "fleet_new", now)
        .expect("migrate_mesh_scope_with_cleanup");
    assert_eq!(outcome.retired_registrations.len(), 1);
    assert_eq!(outcome.retired_registrations[0].0, "fleet_old");
    assert_eq!(outcome.retired_registrations[0].1, "reg_old");
    assert_eq!(outcome.revoked_token_count, 1);

    assert!(
        store
            .list_connected_hosts_for_mesh("fleet_old")
            .expect("list old")
            .is_empty(),
        "migrated source mesh MUST NOT retain zombie connected_hosts"
    );
    assert!(
        store
            .list_mesh_tombstones("fleet_old")
            .expect("old tombstones")
            .is_empty()
    );
    assert!(
        !store
            .is_mesh_token_active("mt_old", &tok_old.secret, now)
            .expect("old token revoked")
    );

    // Target mesh and unrelated Bob tenant remain completely intact
    assert_eq!(
        store
            .list_connected_hosts_for_mesh("fleet_new")
            .expect("list new")
            .len(),
        1
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh("mesh_bob")
            .expect("list bob")
            .len(),
        1
    );
    assert!(
        store
            .is_mesh_token_active("mt_bob", &tok_bob.secret, now)
            .expect("bob token intact")
    );
    assert_eq!(
        store
            .get_mesh_tombstone("mesh_bob", "host_bob_removed")
            .expect("bob tombstone intact"),
        Some(1234)
    );
}

#[test]
fn cleanup_duplicate_and_zombie_fleets_handles_upgrade_without_breaking_multitenant() {
    let store = OrbitStore::open_in_memory().expect("open store");
    let now = Utc::now();
    let older_ts = now - chrono::Duration::hours(2);

    let ws = orbit_protocol::WorkspaceSummary {
        workspace_id: "ws_up".into(),
        cwd: "/tmp/up".into(),
        title: "up".into(),
        project_root: Some("/tmp/up".into()),
        git_branch: Some("main".into()),
        is_worktree: false,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
        mission_goal: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
        updated_at: older_ts,
    };
    store.upsert_workspace(&ws).expect("upsert ws");

    let mk_row = |reg: &str, mesh: &str, hid: &str, pk: &str, ts_ms: i64, tok: Option<&str>| {
        let mut r = connected_host(reg, mesh, hid, hid);
        r.daemon_pubkey_b64 = pk.into();
        r.updated_at_ms = ts_ms;
        r.token_id = tok.map(ToOwned::to_owned);
        r
    };

    let fleet_real = "fleet_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let fleet_zombie_empty = "fleet_11111111111111111111111111111111";
    let fleet_zombie_idle = "fleet_22222222222222222222222222222222";
    let fleet_bob = "fleet_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let fleet_carol_live = "fleet_cccccccccccccccccccccccccccccccc";

    // Self-registration row (should be removed)
    store
        .upsert_connected_host(&mk_row(
            "reg_self",
            fleet_real,
            "host_self",
            "pk_self",
            5000,
            None,
        ))
        .expect("self");

    // Duplicate same-mesh rows for host_b inside fleet_real (keep freshest reg_real_b_new)
    store
        .upsert_connected_host(&mk_row(
            "reg_real_b_old",
            fleet_real,
            "host_b",
            "pk_b",
            4000,
            None,
        ))
        .expect("dup old");
    store
        .upsert_connected_host(&mk_row(
            "reg_real_b_new",
            fleet_real,
            "host_b",
            "pk_b",
            9_000_000_000_000,
            Some("mt_real_b"),
        ))
        .expect("dup new");
    store
        .upsert_connected_host(&mk_row(
            "reg_real_c",
            fleet_real,
            "host_c",
            "pk_c",
            9_000_000_000_000,
            Some("mt_real_c"),
        ))
        .expect("real c");

    // Legacy "default" has BOTH a duplicate shadow (host_b) AND a distinct legacy peer (host_legacy)
    store
        .upsert_connected_host(&mk_row(
            "reg_def_shadow",
            DEFAULT_MESH_ID,
            "host_b",
            "pk_b",
            1000,
            None,
        ))
        .expect("def shadow");
    store
        .upsert_connected_host(&mk_row(
            "reg_def_distinct",
            DEFAULT_MESH_ID,
            "host_legacy",
            "pk_legacy",
            1000,
            None,
        ))
        .expect("def distinct");

    // Zombie empty shell shadowing {host_b, host_c}
    store
        .upsert_connected_host(&mk_row(
            "reg_z1_b",
            fleet_zombie_empty,
            "host_b",
            "pk_b",
            2000,
            Some("mt_z1_b"),
        ))
        .expect("z1 b");
    store
        .upsert_connected_host(&mk_row(
            "reg_z1_c",
            fleet_zombie_empty,
            "host_c",
            "pk_c",
            2000,
            Some("mt_z1_c"),
        ))
        .expect("z1 c");

    // Zombie pre-PR#316 fleet shadowing {host_b} with an old idle conversation & active mesh token
    store
        .upsert_connected_host(&mk_row(
            "reg_z2_b",
            fleet_zombie_idle,
            "host_b",
            "pk_b",
            3000,
            Some("mt_z2_b"),
        ))
        .expect("z2 b");
    let tok_z2 = StoredMeshToken {
        token_id: "mt_z2_tok".into(),
        mesh_id: fleet_zombie_idle.into(),
        peer_host_id: "host_b".into(),
        label: "B".into(),
        secret: "sec_z2_1234567890".into(),
        allowed_host_ids: vec!["host_b".into()],
        created_at: older_ts,
        expires_at: None,
        revoked_at: None,
        last_used_at: None,
    };
    store.upsert_mesh_token(&tok_z2).expect("tok z2");

    let mk_agent = |id: &str, mesh_id: &str, status: AgentStatus| {
        let mut labels = HashMap::new();
        labels.insert(orbit_protocol::LABEL_MESH_ID.to_string(), mesh_id.into());
        orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_up".into(),
            cwd: "/tmp/up".into(),
            title: id.into(),
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::FullAccess,
            status,
            attention: orbit_protocol::AttentionState::None,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
            latest_seq: 0,
            timeline_epoch: 0,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_phase: None,
            foreground_started_at_ms: None,
            last_activity_at: Some(older_ts),
            last_human_prompt_at: Some(older_ts),
            created_at: older_ts,
            updated_at: older_ts,
        }
    };
    store
        .upsert_agent(
            &mk_agent("ag_z2_idle", fleet_zombie_idle, AgentStatus::Idle),
            None,
        )
        .expect("ag z2");

    // Legitimate Tenant Bob: shares host_b BUT also has distinct host_bob_mac -> MUST survive
    store
        .upsert_connected_host(&mk_row(
            "reg_bob_b",
            fleet_bob,
            "host_b",
            "pk_b",
            2500,
            Some("mt_bob_b"),
        ))
        .expect("bob b");
    store
        .upsert_connected_host(&mk_row(
            "reg_bob_mac",
            fleet_bob,
            "host_bob_mac",
            "pk_bob_mac",
            2500,
            Some("mt_bob_mac"),
        ))
        .expect("bob mac");

    // Legitimate Tenant Carol: subset {host_b} BUT has an actively connected Master session -> MUST survive
    store
        .upsert_connected_host(&mk_row(
            "reg_carol_b",
            fleet_carol_live,
            "host_b",
            "pk_b",
            2500,
            Some("mt_carol_b"),
        ))
        .expect("carol b");

    let active_sessions = HashSet::from([fleet_carol_live.to_string()]);
    let report = store
        .cleanup_duplicate_and_zombie_fleets(
            "host_self",
            None,
            &HashSet::new(),
            &active_sessions,
            now,
        )
        .expect("cleanup startup");

    assert!(report.has_changes());
    assert_eq!(report.retired_meshes.len(), 2);
    assert_eq!(report.revoked_token_count, 1);

    // Self-row and duplicate inside fleet_real removed; fleet_real keeps exactly {host_b(new), host_c}
    let real_rows = store
        .list_connected_hosts_for_mesh(fleet_real)
        .expect("real rows");
    assert_eq!(real_rows.len(), 2);
    assert!(
        real_rows
            .iter()
            .any(|r| r.registration_id == "reg_real_b_new")
    );
    assert!(real_rows.iter().any(|r| r.registration_id == "reg_real_c"));

    // Legacy default dropped host_b shadow, kept distinct host_legacy
    let def_rows = store
        .list_connected_hosts_for_mesh(DEFAULT_MESH_ID)
        .expect("def rows");
    assert_eq!(def_rows.len(), 1);
    assert_eq!(def_rows[0].host_id.as_deref(), Some("host_legacy"));

    // Both zombie meshes retired & z2 token revoked & z2 idle agent migrated cleanly to fleet_real
    assert!(
        store
            .list_connected_hosts_for_mesh(fleet_zombie_empty)
            .expect("z1")
            .is_empty()
    );
    assert!(
        store
            .list_connected_hosts_for_mesh(fleet_zombie_idle)
            .expect("z2")
            .is_empty()
    );
    assert!(
        !store
            .is_mesh_token_active("mt_z2_tok", &tok_z2.secret, now)
            .expect("z2 tok revoked")
    );
    let migrated_ag = store
        .get_agent("ag_z2_idle")
        .expect("get ag")
        .expect("ag exists");
    assert_eq!(
        migrated_ag.mesh_scope(),
        MeshScope::new(fleet_real, Vec::<String>::new())
    );

    // Legitimate multi-tenant meshes Bob and Carol are 100% preserved
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_bob)
            .expect("bob")
            .len(),
        2
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_carol_live)
            .expect("carol")
            .len(),
        1
    );

    // SyncMeshMembers pass also cleans up a zombie fleet whose peer was previously removed from active fleet
    let fleet_zombie_removed = "fleet_33333333333333333333333333333333";
    store
        .upsert_connected_host(&mk_row(
            "reg_z3_del",
            fleet_zombie_removed,
            "host_deleted_old",
            "pk_del_old",
            1500,
            Some("mt_z3"),
        ))
        .expect("z3");
    let removed_set = HashSet::from(["host_deleted_old".to_string()]);
    let sync_report = store
        .cleanup_duplicate_and_zombie_fleets(
            "host_self",
            Some(fleet_real),
            &removed_set,
            &active_sessions,
            now,
        )
        .expect("cleanup sync");
    assert_eq!(sync_report.retired_meshes.len(), 1);
    assert_eq!(sync_report.retired_meshes[0].0, fleet_zombie_removed);
    assert!(
        store
            .list_connected_hosts_for_mesh(fleet_zombie_removed)
            .expect("z3 gone")
            .is_empty()
    );
}

#[test]
fn cleanup_retires_orphan_mesh_tokens_fixes_auth_heal_timestamp_inversion_and_records_retired_meshes()
 {
    let store = OrbitStore::open_in_memory().expect("store");
    let now = Utc::now();
    let now_ms = now.timestamp_millis();
    let older_ts = now - chrono::Duration::hours(6);
    let newer_tok_ts = now - chrono::Duration::seconds(30);

    let fleet_real = "fleet_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let fleet_d763 = "fleet_d7630000000000000000000000000000";
    let fleet_ea83 = "fleet_ea830000000000000000000000000000";
    let fleet_bob = "fleet_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let fleet_next = "fleet_ffffffffffffffffffffffffffffffff";
    let named_tenant = "mesh_named_tenant";

    let mk_row = |reg: &str, mesh: &str, hid: &str, pk: &str, ts_ms: i64| {
        let mut r = connected_host(reg, mesh, hid, hid);
        r.daemon_pubkey_b64 = pk.into();
        r.updated_at_ms = ts_ms;
        r.token_id = Some(format!("mt_{reg}"));
        r
    };
    let mk_tok =
        |tid: &str, mesh: &str, peer: &str, created: chrono::DateTime<Utc>| StoredMeshToken {
            token_id: tid.into(),
            mesh_id: mesh.into(),
            peer_host_id: peer.into(),
            label: peer.into(),
            secret: format!("sec_{tid}_abcdef123456"),
            allowed_host_ids: vec![peer.into()],
            created_at: created,
            expires_at: None,
            revoked_at: None,
            last_used_at: None,
        };

    // 1. Real 5-peer Fleet paired weeks ago (old updated_at_ms = 1_000) + 5 active tokens
    //    plus 1 stale duplicate token for `(fleet_real, gj)` and 1 bogus self-peer token.
    for (hid, pk) in [
        ("gj", "pk_gj"),
        ("devbox", "pk_devbox"),
        ("ip-172-31-33-74", "pk_aws"),
        ("mac-mini", "pk_mini"),
        ("studio", "pk_studio"),
    ] {
        store
            .upsert_connected_host(&mk_row(
                &format!("reg_real_{hid}"),
                fleet_real,
                hid,
                pk,
                1_000,
            ))
            .expect("real host");
        store
            .upsert_mesh_token(&mk_tok(
                &format!("mt_real_{hid}"),
                fleet_real,
                hid,
                older_ts,
            ))
            .expect("real tok");
    }
    store
        .upsert_mesh_token(&mk_tok(
            "mt_real_gj_dup_old",
            fleet_real,
            "gj",
            older_ts - chrono::Duration::hours(2),
        ))
        .expect("dup tok");
    store
        .upsert_mesh_token(&mk_tok("mt_real_self", fleet_real, "host_self", older_ts))
        .expect("self tok");

    // 2. Orphan inbound zombie `fleet_d763`: 0 connected_hosts rows, 3 newer inbound tokens!
    for peer in ["gj", "devbox", "ip-172-31-33-74"] {
        store
            .upsert_mesh_token(&mk_tok(
                &format!("mt_d763_{peer}"),
                fleet_d763,
                peer,
                newer_tok_ts,
            ))
            .expect("d763 tok");
    }

    // 3. Auth-healed 1-peer zombie subset `fleet_ea83`: updated_at_ms bumped to `now_ms + 60_000`
    //    (timestamp inversion!) plus 1 active inbound token.
    store
        .upsert_connected_host(&mk_row(
            "reg_ea83_aws",
            fleet_ea83,
            "ip-172-31-33-74",
            "pk_aws",
            now_ms + 60_000,
        ))
        .expect("ea83 host");
    store
        .upsert_mesh_token(&mk_tok(
            "mt_ea83_aws",
            fleet_ea83,
            "ip-172-31-33-74",
            newer_tok_ts,
        ))
        .expect("ea83 tok");

    // 4. Legitimate separate tenant `fleet_bob` (distinct peer) + named tenant inbound-only token
    store
        .upsert_connected_host(&mk_row(
            "reg_bob_only",
            fleet_bob,
            "host_bob_only",
            "pk_bob_only",
            500,
        ))
        .expect("bob host");
    store
        .upsert_mesh_token(&mk_tok("mt_bob_only", fleet_bob, "host_bob_only", older_ts))
        .expect("bob tok");
    store
        .upsert_mesh_token(&mk_tok("mt_named_gj", named_tenant, "gj", older_ts))
        .expect("named tenant tok");

    // Startup cleanup (no active sessions) must retire BOTH `fleet_d763` and `fleet_ea83` into
    // `fleet_real`, dedupe `(fleet_real, gj)`, revoke self token, and keep `fleet_bob` + `named_tenant`.
    let report = store
        .cleanup_duplicate_and_zombie_fleets(
            "host_self",
            None,
            &HashSet::new(),
            &HashSet::new(),
            now,
        )
        .expect("startup cleanup");

    assert!(report.has_changes());
    assert_eq!(report.retired_meshes.len(), 2);
    assert!(
        report
            .retired_meshes
            .contains(&(fleet_d763.to_string(), fleet_real.to_string()))
    );
    assert!(
        report
            .retired_meshes
            .contains(&(fleet_ea83.to_string(), fleet_real.to_string()))
    );
    assert_eq!(
        store.get_retired_mesh_target(fleet_d763).expect("ret d763"),
        Some(fleet_real.to_string())
    );
    assert_eq!(
        store.get_retired_mesh_target(fleet_ea83).expect("ret ea83"),
        Some(fleet_real.to_string())
    );
    assert_eq!(
        store.get_retired_mesh_target(fleet_real).expect("ret real"),
        None
    );

    // Remaining active tokens: 5 (fleet_real) + 1 (fleet_bob) + 1 (named_tenant) = 7
    let active_tokens = store.list_active_mesh_tokens(now).expect("active tokens");
    assert_eq!(active_tokens.len(), 7);
    assert_eq!(
        active_tokens
            .iter()
            .filter(|t| t.mesh_id == fleet_real)
            .count(),
        5
    );
    assert!(
        !active_tokens
            .iter()
            .any(|t| t.mesh_id == fleet_d763 || t.mesh_id == fleet_ea83)
    );
    assert!(active_tokens.iter().any(|t| t.token_id == "mt_bob_only"));
    assert!(active_tokens.iter().any(|t| t.token_id == "mt_named_gj"));
    assert!(
        store
            .list_connected_hosts_for_mesh(fleet_ea83)
            .expect("ea83 rows")
            .is_empty()
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_real)
            .expect("real rows")
            .len(),
        5
    );
    assert_eq!(
        store
            .list_connected_hosts_for_mesh(fleet_bob)
            .expect("bob rows")
            .len(),
        1
    );

    // Chained retirement: migrating `fleet_real -> fleet_next` rewrites `fleet_d763 -> fleet_next`
    let _ = store
        .migrate_mesh_scope_with_cleanup(fleet_real, fleet_next, now)
        .expect("chain migrate");
    assert_eq!(
        store
            .get_retired_mesh_target(fleet_d763)
            .expect("chained d763"),
        Some(fleet_next.to_string())
    );
    assert_eq!(
        store
            .get_retired_mesh_target(fleet_real)
            .expect("chained real"),
        Some(fleet_next.to_string())
    );
    assert_eq!(
        store
            .get_retired_mesh_target(fleet_next)
            .expect("next active"),
        None
    );
}
