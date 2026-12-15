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
