mod common;

use std::time::Duration;

use common::{
    assert_wait, create_workspace_rpc_result, default_create_workspace_request, free_addr,
    make_host_profile, new_temp_dir, wait_until_sync,
};
use orbit_client_core::{
    ClientCoreError, HostConnectionState, HostRouteMode, app_core::OrbitAppCore, connect_direct,
    connect_smart,
};
use orbit_daemon::{DaemonConfig, DaemonPersistedConfig, DaemonRuntime, run_daemon};

#[tokio::test]
async fn same_machine_multi_user_daemons_auto_isolate_ports_and_block_cross_talk() {
    let base_tmp = new_temp_dir("multi_user_iso");
    let home_a = base_tmp.join("home_ec2_user");
    let home_b = base_tmp.join("home_gj");
    std::fs::create_dir_all(&home_a).expect("mkdir a");
    std::fs::create_dir_all(&home_b).expect("mkdir b");

    let shared_addr = free_addr().await;

    let rt_a = DaemonRuntime::bootstrap(&home_a).await.expect("rt a");
    let host_id_a = rt_a.host_info.host_id.clone();
    let pubkey_a = rt_a.keypair.public_key_b64.clone();
    let secret_a = rt_a.pairing_secret.clone();
    drop(rt_a);

    let rt_b = DaemonRuntime::bootstrap(&home_b).await.expect("rt b");
    let host_id_b = rt_b.host_info.host_id.clone();
    let pubkey_b = rt_b.keypair.public_key_b64.clone();
    let secret_b = rt_b.pairing_secret.clone();
    drop(rt_b);
    assert_ne!(host_id_a, host_id_b);
    assert_ne!(secret_a, secret_b);

    // 1. Start user A's daemon on `shared_addr`
    let home_a_bg = home_a.clone();
    tokio::spawn(async move {
        let _ = run_daemon(DaemonConfig {
            home_dir: home_a_bg,
            listen_addr: shared_addr,
            explicit_listen: false,
            relay_url: None,
        })
        .await;
    });
    let http = reqwest::Client::new();
    assert_wait(
        Duration::from_secs(10),
        || async {
            http.get(format!("http://{shared_addr}/healthz"))
                .send()
                .await
                .is_ok_and(|r| r.status().is_success())
        },
        &format!("user A daemon must become ready on {shared_addr}"),
    )
    .await;

    // 2. Start user B's daemon ALSO requesting the EXACT SAME `shared_addr`!
    //    `run_daemon` must automatically isolate user B onto a conflict-free port in `6868..=6999`
    //    and persist it to `home_b/config.json`!
    let home_b_bg = home_b.clone();
    tokio::spawn(async move {
        let _ = run_daemon(DaemonConfig {
            home_dir: home_b_bg,
            listen_addr: shared_addr,
            explicit_listen: false,
            relay_url: None,
        })
        .await;
    });
    let ready_b = common::wait_until(Duration::from_secs(10), || async {
        if let Some(addr) = DaemonPersistedConfig::load(&home_b).listen_addr {
            http.get(format!("http://{addr}/healthz"))
                .send()
                .await
                .is_ok_and(|r| r.status().is_success())
        } else {
            false
        }
    })
    .await;
    assert!(ready_b, "user B daemon must become ready on isolated port");
    let isolated_addr_b = DaemonPersistedConfig::load(&home_b)
        .listen_addr
        .expect("user B must persist its auto-isolated listen_addr");
    assert_ne!(
        isolated_addr_b.port(),
        shared_addr.port(),
        "user B must never collide with user A's port"
    );

    // Verify `/healthz` returns distinct cryptographic `host_id`s for user A and user B!
    let hz_a: serde_json::Value = http
        .get(format!("http://{shared_addr}/healthz"))
        .send()
        .await
        .expect("healthz a")
        .json()
        .await
        .expect("json a");
    let hz_b: serde_json::Value = http
        .get(format!("http://{isolated_addr_b}/healthz"))
        .send()
        .await
        .expect("healthz b")
        .json()
        .await
        .expect("json b");
    assert_eq!(hz_a["host_id"].as_str(), Some(host_id_a.as_str()));
    assert_eq!(hz_b["host_id"].as_str(), Some(host_id_b.as_str()));

    // 3. Strict Auth + Identity Enforcement:
    //    (a) With user B's own pairing_secret pointing at user A's port, user A's `/ws` rejects at HTTP 401!
    let mut misconfigured_b_own_secret = make_host_profile(
        &host_id_b,
        "same-ec2-host",
        &pubkey_b,
        vec![format!("ws://{shared_addr}/ws")],
        None,
        &secret_b,
        HostRouteMode::DirectOnly,
    );
    misconfigured_b_own_secret.custom_name = Some("gj".into());
    misconfigured_b_own_secret.remote_daemon_port = shared_addr.port();
    let auth_err = connect_smart(&misconfigured_b_own_secret, None)
        .await
        .err()
        .expect("must reject cross-user pairing secret");
    assert!(
        matches!(auth_err, ClientCoreError::Ws(_)),
        "expected WS 401 auth rejection, got {auth_err:?}"
    );

    //    (b) Defense-in-depth: even if given user A's secret, `connect_smart` MUST reject
    //        immediately on `Welcome` with `HostIdentityMismatch`!
    let mut misconfigured_b = misconfigured_b_own_secret;
    misconfigured_b.pairing_secret = secret_a.clone();
    let err = connect_smart(&misconfigured_b, None)
        .await
        .err()
        .expect("must reject mismatched daemon identity");
    assert!(
        matches!(err, ClientCoreError::HostIdentityMismatch { .. }),
        "expected HostIdentityMismatch, got {err:?}"
    );

    // 4. Simultaneous Multi-User Operation in a single OrbitAppCore:
    //    Create a workspace on user A and verify user B has 0 leaked workspaces!
    let client_a = connect_direct(&format!("ws://{shared_addr}/ws"), &secret_a, None)
        .await
        .expect("connect a");
    create_workspace_rpc_result(
        &client_a,
        default_create_workspace_request(
            home_a.to_string_lossy(),
            Some("ec2_user_only_repo".into()),
        ),
        Duration::from_secs(20),
    )
    .await
    .expect("create workspace on user A");

    let offer_a = orbit_crypto::PairingOffer {
        host_id: host_id_a.clone(),
        hostname: "ec2-shared".into(),
        label: None,
        daemon_pubkey_b64: pubkey_a,
        direct_endpoints: vec![format!("ws://{shared_addr}/ws")],
        relay_url: None,
        pairing_secret: secret_a,
    };
    let offer_b = orbit_crypto::PairingOffer {
        host_id: host_id_b.clone(),
        hostname: "ec2-shared".into(),
        label: None,
        daemon_pubkey_b64: pubkey_b,
        direct_endpoints: vec![format!("ws://{isolated_addr_b}/ws")],
        relay_url: None,
        pairing_secret: secret_b,
    };

    let core = OrbitAppCore::open_in_memory().expect("core");
    core.pair_host(&offer_a.to_qr_uri().expect("qr a"))
        .expect("pair a");
    core.pair_host(&offer_b.to_qr_uri().expect("qr b"))
        .expect("pair b");

    let _ = wait_until_sync(Duration::from_secs(3), || {
        let da = core.host_detail(&host_id_a).expect("detail a");
        let db = core.host_detail(&host_id_b).expect("detail b");
        da.host.connection_state == HostConnectionState::OnlineDirect
            && db.host.connection_state == HostConnectionState::OnlineDirect
            && !da.workspaces.is_empty()
    })
    .await;

    let detail_a = core.host_detail(&host_id_a).expect("detail a");
    let detail_b = core.host_detail(&host_id_b).expect("detail b");
    assert_eq!(
        detail_a.host.connection_state,
        HostConnectionState::OnlineDirect
    );
    assert_eq!(
        detail_b.host.connection_state,
        HostConnectionState::OnlineDirect
    );
    assert_eq!(detail_a.host.remote_daemon_port, shared_addr.port());
    assert_eq!(detail_b.host.remote_daemon_port, isolated_addr_b.port());
    assert_eq!(
        detail_a.workspaces.len(),
        1,
        "user A should see its own workspace"
    );
    assert_eq!(detail_a.workspaces[0].title, "ec2_user_only_repo");
    assert!(
        detail_b.workspaces.is_empty() && detail_b.agents.is_empty(),
        "user B must NEVER see user A's workspaces or sessions!"
    );
}
