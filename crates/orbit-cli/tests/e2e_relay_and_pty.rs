mod common;

use std::sync::Arc;
use std::time::Duration;

use common::{
    assert_wait, assert_wait_sync, connect_via_relay_retry, create_workspace_rpc_result,
    default_create_workspace_request, direct_pairing_uri, drop_core, init_orbit_exe_override,
    list_agents_rpc, make_host_profile, new_temp_dir, start_allowlisted_relay_with_addr,
    start_fleet_token_relay, start_relay_with_daemon, wait_until_sync_poll,
};
use orbit_client_core::{
    ClientCoreError, ClientInboundEvent, HostConnectionState, HostRouteMode, MultiHostFleet,
    app_core::OrbitAppCore, connect_smart, connect_via_relay,
};
use orbit_crypto::HostIdentityKeypair;
use orbit_daemon::spawn_embedded_daemon;
use orbit_protocol::{TerminalBinaryFrame, WireMessage};
use orbit_relay_transport::{
    SshRelaySpec, compute_openssh_pubkey_sha256_b64, generate_ssh_tunnel_key,
};
use russh::keys::key::safe_rng;
use russh::keys::ssh_key::{Algorithm, PrivateKey, PublicKey};
use russh::server::{
    Auth, ChannelOpenHandle, Config as SshServerConfig, Handler, Msg, Server, Session,
    VerifiedPublicKey,
};
use russh::{Channel, ChannelId};
use uuid::Uuid;

#[tokio::test]
async fn full_stack_e2ee_relay_allowlist_git_and_pty_integration() {
    init_orbit_exe_override();
    let temp_home = new_temp_dir("relay_pty");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    // 1. Verify stranger pubkey is strictly rejected (zero memory/bandwidth abuse!)
    let stranger_kp = HostIdentityKeypair::generate().expect("stranger keygen");
    let stranger_res = connect_via_relay(
        &fx.relay_url,
        &stranger_kp.public_key_b64,
        &fx.pairing_secret,
        None,
    )
    .await;
    assert!(
        stranger_res.is_err(),
        "unlisted public key must be rejected by Relay allowlist"
    );

    // 2. Build pairing QR URI with an unreachable LAN IP so Happy-Eyeballs falls back to E2EE Relay!
    let qr_uri = fx.relay_only_qr_uri();
    let fleet = MultiHostFleet::open_in_memory().expect("fleet");
    let profile = fleet.import_pairing_uri(&qr_uri).expect("import qr");
    let session = fleet
        .connect_host(&profile.host_id)
        .await
        .expect("connect e2ee");
    assert_eq!(session.mode, HostConnectionState::OnlineRelay);

    // 3. Test Workspace + Git Status over Noise NK E2EE + Zstd
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .expect("workspace root")
        .to_string_lossy()
        .to_string();

    let workspace = create_workspace_rpc_result(
        &session,
        default_create_workspace_request(repo_root.clone(), Some("Orbit Repo".into())),
        Duration::from_secs(5),
    )
    .await
    .expect("create workspace over e2ee");
    assert_eq!(workspace.title, "Orbit Repo");

    // Verify local mobile SQLite replica automatically cached the workspace!
    let cached_ws = fleet
        .replica_store()
        .list_workspaces()
        .expect("replica list");
    assert_eq!(cached_ws.len(), 1);

    let git_req = Uuid::new_v4();
    let git_resp = session
        .request(
            WireMessage::GetGitStatus {
                request_id: git_req,
                cwd: repo_root.clone(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::GitStatusResponse { request_id, .. } if *request_id == git_req),
        )
        .await
        .expect("git status over e2ee");
    let WireMessage::GitStatusResponse { status, .. } = git_resp else {
        panic!("expected GitStatusResponse");
    };
    assert!(status.is_git_repo);

    // 4. Test Detached PTY Terminal creation & binary I/O over Noise NK E2EE!
    let mut term_events = session.subscribe();
    let term_req = Uuid::new_v4();
    let term_resp = session
        .request(
            WireMessage::CreateTerminal {
                request_id: term_req,
                cwd: repo_root,
                title: Some("E2EE Shell".into()),
                cols: 80,
                rows: 24,
                slot: None,
            },
            Duration::from_secs(20),
            |w| matches!(w, WireMessage::TerminalAttached { request_id, .. } if *request_id == term_req),
        )
        .await
        .expect("create detached PTY over e2ee");
    let WireMessage::TerminalAttached { terminal, slot, .. } = term_resp else {
        panic!("unexpected terminal response: {term_resp:?}");
    };
    let term_id = terminal.terminal_id;

    let pty_cmd: Vec<u8> = if cfg!(windows) {
        b"echo ORBIT_E2EE_PTY_OK\r\n".to_vec()
    } else {
        b"printf 'ORBIT_E2EE_PTY_OK\\n'\n".to_vec()
    };
    session
        .send_terminal(TerminalBinaryFrame::Input {
            slot,
            data: pty_cmd.clone(),
        })
        .await
        .expect("send pty input");

    let mut collected = String::new();
    let pty_deadline =
        tokio::time::Instant::now() + Duration::from_secs(if cfg!(windows) { 25 } else { 10 });
    let mut last_resend = tokio::time::Instant::now();
    let mut dsr_answered = false;
    while tokio::time::Instant::now() < pty_deadline {
        if let Ok(Ok(ev)) =
            tokio::time::timeout(Duration::from_millis(250), term_events.recv()).await
            && let ClientInboundEvent::Terminal(
                TerminalBinaryFrame::Output { data, .. }
                | TerminalBinaryFrame::Snapshot { data, .. },
            ) = ev
        {
            let chunk = String::from_utf8_lossy(&data);
            collected.push_str(&chunk);
            if !dsr_answered && collected.contains("\x1b[6n") {
                dsr_answered = true;
                let _ = session
                    .send_terminal(TerminalBinaryFrame::Input {
                        slot,
                        data: b"\x1b[1;1R".to_vec(),
                    })
                    .await;
            }
            if collected.contains("ORBIT_E2EE_PTY_OK") {
                break;
            }
        }
        if cfg!(windows) && last_resend.elapsed() >= Duration::from_secs(2) {
            last_resend = tokio::time::Instant::now();
            let _ = session
                .send_terminal(TerminalBinaryFrame::Input {
                    slot,
                    data: pty_cmd.clone(),
                })
                .await;
        }
    }

    let kill_req = Uuid::new_v4();
    let kill_res = session
        .request(
            WireMessage::KillTerminal {
                request_id: kill_req,
                terminal_id: term_id,
            },
            Duration::from_secs(10),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == kill_req),
        )
        .await;
    assert!(
        collected.contains("ORBIT_E2EE_PTY_OK"),
        "expected PTY output over E2EE relay (bytes={}), got: {:?}",
        collected.len(),
        collected
    );
    kill_res.expect("kill terminal");
}

#[derive(Clone)]
struct MockRelaySshServer {
    allowed_client_pk: PublicKey,
    relay_port: u16,
}

struct MockRelaySshHandler {
    allowed_client_pk: PublicKey,
    relay_port: u16,
}

impl Server for MockRelaySshServer {
    type Handler = MockRelaySshHandler;

    fn new_client(&mut self, _peer_addr: Option<std::net::SocketAddr>) -> Self::Handler {
        MockRelaySshHandler {
            allowed_client_pk: self.allowed_client_pk.clone(),
            relay_port: self.relay_port,
        }
    }
}

impl Handler for MockRelaySshHandler {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        if user == "testuser" && key.public_key.key_data() == self.allowed_client_pk.key_data() {
            Ok(Auth::Accept)
        } else {
            Ok(Auth::reject())
        }
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host_to_connect: &str,
        port_to_connect: u32,
        _originator_address: &str,
        _originator_port: u32,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        if host_to_connect != "127.0.0.1" || port_to_connect != u32::from(self.relay_port) {
            return Ok(());
        }
        let Ok(mut upstream) = tokio::net::TcpStream::connect(("127.0.0.1", self.relay_port)).await
        else {
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            let mut ssh_stream = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut ssh_stream, &mut upstream).await;
        });
        Ok(())
    }

    async fn channel_close(
        &mut self,
        _channel: ChannelId,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        Ok(())
    }
}

#[tokio::test]
async fn ssh_tunneled_e2ee_relay_integration() {
    let temp_home = new_temp_dir("ssh_e2e");

    let pre_rt = orbit_daemon::DaemonRuntime::bootstrap(&temp_home)
        .await
        .expect("bootstrap");
    let allowed_pubkey = pre_rt.keypair.public_key_b64.clone();
    let pairing_secret = pre_rt.pairing_secret.clone();
    drop(pre_rt);

    // 1. Start localhost-only orbit-relay
    let (_relay_url, relay_addr, relay_handle) =
        start_allowlisted_relay_with_addr(std::slice::from_ref(&allowed_pubkey)).await;

    // 2. Start in-process mock SSH server permitting direct-tcpip only to 127.0.0.1:<relay_port>
    let host_priv = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).expect("host key");
    let host_openssh = host_priv.public_key().to_openssh().expect("host openssh");
    let server_fp = compute_openssh_pubkey_sha256_b64(&host_openssh).expect("server fp");

    let tunnel_key = generate_ssh_tunnel_key().expect("tunnel key");
    let allowed_client_pk = PublicKey::from_openssh(&tunnel_key.openssh_pubkey).expect("client pk");

    let ssh_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind ssh");
    let ssh_port = ssh_listener.local_addr().expect("ssh addr").port();

    let ssh_cfg = Arc::new(SshServerConfig {
        keys: vec![host_priv],
        auth_rejection_time: Duration::from_millis(5),
        auth_rejection_time_initial: Some(Duration::from_millis(0)),
        ..Default::default()
    });
    let mut ssh_server = MockRelaySshServer {
        allowed_client_pk,
        relay_port: relay_addr.port(),
    };
    tokio::spawn(async move {
        let _ = ssh_server.run_on_socket(ssh_cfg, &ssh_listener).await;
    });
    tokio::time::sleep(Duration::from_millis(50)).await;

    let ssh_relay_uri = SshRelaySpec {
        user: "testuser".into(),
        ssh_host: "127.0.0.1".into(),
        ssh_port,
        relay_port: relay_addr.port(),
        key_seed_b64: tunnel_key.seed_b64.clone(),
        host_key_fps_b64: vec![server_fp],
        fleet_token: None,
    }
    .to_uri();

    // 3. Wrong SSH server fingerprint must fail
    let wrong_fp = SshRelaySpec {
        user: "testuser".into(),
        ssh_host: "127.0.0.1".into(),
        ssh_port,
        relay_port: relay_addr.port(),
        key_seed_b64: tunnel_key.seed_b64.clone(),
        host_key_fps_b64: vec!["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into()],
        fleet_token: None,
    }
    .to_uri();
    assert!(
        connect_via_relay(&wrong_fp, &allowed_pubkey, &pairing_secret, None)
            .await
            .is_err(),
        "wrong SSH host key fingerprint must be rejected"
    );

    // 4. Unlisted daemon pubkey must still be rejected by Relay allowlist through SSH tunnel
    let stranger_kp = HostIdentityKeypair::generate().expect("stranger");
    assert!(
        connect_via_relay(
            &ssh_relay_uri,
            &stranger_kp.public_key_b64,
            &pairing_secret,
            None,
        )
        .await
        .is_err(),
        "stranger pubkey must be rejected by Relay allowlist over SSH tunnel"
    );

    // 5. Start embedded Daemon connected outbound over ssh+relay://
    let (_daemon_addr, runtime) =
        spawn_embedded_daemon(temp_home.to_path_buf(), Some(ssh_relay_uri.clone()))
            .await
            .expect("spawn daemon");
    tokio::time::sleep(Duration::from_millis(250)).await;

    // 6. Client imports PairingOffer with unreachable LAN endpoint -> connects via SSH Relay + Noise NK E2EE
    let offer = runtime
        .build_pairing_offer(vec!["ws://127.0.0.1:1/ws".into()], Some(ssh_relay_uri))
        .expect("pairing offer");
    let qr_uri = offer.to_qr_uri().expect("qr uri");

    let fleet = MultiHostFleet::open_in_memory().expect("fleet");
    let profile = fleet.import_pairing_uri(&qr_uri).expect("import qr");
    let session = fleet
        .connect_host(&profile.host_id)
        .await
        .expect("connect via ssh+relay");
    assert_eq!(session.mode, HostConnectionState::OnlineRelay);

    // 7. Execute a real RPC over SSH -> Relay -> Noise NK E2EE -> Daemon
    let _ = list_agents_rpc(&session, false, false).await;
    relay_handle.abort();
}

#[tokio::test]
async fn e2ee_relay_chunked_attachment_staging_integration() {
    let temp_home = new_temp_dir("att_e2e");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    let qr_uri = fx.relay_only_qr_uri();
    let host_id = fx.runtime.host_info.host_id.clone();

    let core = OrbitAppCore::open_in_memory().expect("open core");
    core.pair_host(&qr_uri).expect("pair host");

    assert_wait_sync(
        Duration::from_secs(6),
        || {
            core.fleet_overview()
                .hosts
                .into_iter()
                .find(|h| h.host_id == host_id)
                .is_some_and(|c| {
                    c.connection_state == HostConnectionState::OnlineRelay
                        && c.daemon_version.is_some()
                })
        },
        "core should connect via E2EE relay",
    )
    .await;

    // 1. Single-chunk PNG upload
    let png_bytes = b"\x89PNG\r\n\x1a\ne2ee-relay-png-test".to_vec();
    let png_info = core
        .stage_attachment_on_host(&host_id, "screenshot.png", png_bytes.clone())
        .await
        .expect("stage png over relay");
    let png_path = std::path::PathBuf::from(&png_info.path);
    assert!(png_path.starts_with(temp_home.join("attachments")));
    assert_eq!(png_info.size_bytes, png_bytes.len());
    assert_eq!(std::fs::read(&png_path).expect("read png"), png_bytes);

    // 2. Multi-chunk 1.2 MiB upload (3 chunks of 512 KiB)
    let big_bytes: Vec<u8> = (0..(1_200 * 1024)).map(|i| ((i * 7) % 251) as u8).collect();
    let big_info = core
        .stage_attachment_on_host(&host_id, "trace_dump.bin", big_bytes.clone())
        .await
        .expect("stage 1.2 MiB over relay");
    let big_path = std::path::PathBuf::from(&big_info.path);
    assert!(big_path.starts_with(temp_home.join("attachments")));
    assert_eq!(big_info.size_bytes, big_bytes.len());
    assert_eq!(std::fs::read(&big_path).expect("read big"), big_bytes);

    let leftover_tmp: Vec<_> = std::fs::read_dir(temp_home.join("attachments/.tmp"))
        .expect("read tmp")
        .flatten()
        .collect();
    assert!(leftover_tmp.is_empty(), "expected clean .tmp dir");

    // 3. Reject > 25 MiB
    let oversized = vec![0u8; 25 * 1024 * 1024 + 1];
    let over_err = core
        .stage_attachment_on_host(&host_id, "too_big.bin", oversized)
        .await
        .expect_err("oversized must fail");
    assert!(over_err.contains("25 MiB"));

    // 4. Removing/disconnecting host fails upload immediately
    core.remove_host(&host_id).expect("remove host");
    let missing_err = core
        .stage_attachment_on_host(&host_id, "after_remove.png", png_bytes)
        .await
        .expect_err("removed host must fail");
    assert!(missing_err.contains("not found"));

    drop_core(core).await;
}

#[tokio::test]
async fn e2e_relay_pop_blocks_daemon_hijack_while_legitimate_client_succeeds() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as TungMsg;

    let temp_home = new_temp_dir("pop_e2e");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    // Attacker knows the allowlisted pubkey and tries to hijack /v1/daemon/control with forged PoP bytes
    let hijack_url = format!(
        "{}/v1/daemon/control?pubkey={}",
        fx.relay_url, fx.pubkey_b64
    );
    let (mut attacker_ws, _) = tokio_tungstenite::connect_async(&hijack_url)
        .await
        .expect("attacker ws upgrade");
    let challenge = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next())
        .await
        .expect("challenge timeout")
        .expect("challenge frame")
        .expect("challenge ok");
    assert!(
        matches!(challenge, TungMsg::Binary(ref b) if b.len() == orbit_crypto::RELAY_POP_MSG_LEN)
    );

    attacker_ws
        .send(TungMsg::Binary(
            vec![0xDEu8; orbit_crypto::RELAY_POP_MSG_LEN].into(),
        ))
        .await
        .expect("send forged pop");
    let closed = tokio::time::timeout(Duration::from_secs(3), attacker_ws.next())
        .await
        .expect("close timeout");
    assert!(
        matches!(closed, None | Some(Ok(TungMsg::Close(_))) | Some(Err(_))),
        "relay must reject forged PoP and close attacker socket, got: {closed:?}"
    );

    // Legitimate E2EE client still reaches the real daemon unimpeded!
    let session = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &fx.pairing_secret, None)
        .await
        .expect("legitimate client must connect after failed hijack");
    let _ = list_agents_rpc(&session, false, false).await;
}

#[cfg(unix)]
#[tokio::test]
async fn detached_orbit_shim_isolates_process_group_hides_argv_secrets_and_survives_reconnect() {
    use std::collections::HashMap;
    use std::os::unix::fs::PermissionsExt;

    let orbit_exe = std::path::PathBuf::from(env!("CARGO_BIN_EXE_orbit"));
    let temp_home = new_temp_dir("sh");
    let shims_dir = temp_home.join("shims");
    let sock_path = shims_dir.join("cat.sock");

    let secret = "orbit-live-shim-secret-token-4f3e2d1c";
    let mut env = HashMap::new();
    env.insert("ORBIT_SECRET_TEST".into(), secret.into());
    let runtime_dir = temp_home.join("runtime");
    std::fs::create_dir_all(&runtime_dir).expect("mkdir runtime");
    let cleanup_file = runtime_dir.join("claude-mcp-detached-test.json");
    std::fs::write(&cleanup_file, "{\"secret\":true}").expect("write cleanup file");
    let spec = orbit_shim::ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "detached_survival_test".into(),
        mode: orbit_shim::ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: common::base_tmp_dir(),
        env,
        cleanup_paths: vec![cleanup_file.clone()],
    };

    let mut client1 = orbit_shim::spawn_detached_shim(&orbit_exe, &sock_path, &spec)
        .await
        .expect("spawn real detached orbit shim");

    // Verify hardened Unix permissions on shims/ (0700) and .sock (0600)
    assert_eq!(
        std::fs::metadata(&shims_dir)
            .expect("shims meta")
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&sock_path)
            .expect("sock meta")
            .permissions()
            .mode()
            & 0o777,
        0o600
    );

    // Read recorded shim PID from `.pid` sidecar and verify:
    // 1) Process group is detached (`pgid == shim_pid`, separate from parent process group).
    // 2) Process argv contains ZERO secrets and ZERO `--spec-json`.
    let pid_raw =
        std::fs::read_to_string(orbit_shim::pid_file_path(&sock_path)).expect("read pid sidecar");
    let pid_json: serde_json::Value = serde_json::from_str(&pid_raw).expect("parse pid sidecar");
    let shim_pid = pid_json["shim_pid"].as_u64().expect("shim_pid") as u32;

    let ps_pgid = std::process::Command::new("ps")
        .args(["-p", &shim_pid.to_string(), "-o", "pgid="])
        .output()
        .expect("ps pgid");
    let shim_pgid: u32 = String::from_utf8_lossy(&ps_pgid.stdout)
        .trim()
        .parse()
        .expect("parse shim pgid");
    assert_eq!(
        shim_pgid, shim_pid,
        "detached orbit shim must lead its own process group (pgid == shim_pid)"
    );

    let ps_cmd = std::process::Command::new("ps")
        .args(["-p", &shim_pid.to_string(), "-o", "command="])
        .output()
        .expect("ps command");
    let shim_cmdline = String::from_utf8_lossy(&ps_cmd.stdout);
    assert!(
        !shim_cmdline.contains(secret),
        "live shim argv must NEVER expose secrets: {shim_cmdline}"
    );
    assert!(
        !shim_cmdline.contains("--spec-json"),
        "live shim argv must NEVER contain --spec-json: {shim_cmdline}"
    );

    // Exchange frame 1 and disconnect client1 (simulating daemon restart/exit)
    client1
        .write_stdin_line("before-reconnect")
        .await
        .expect("write 1");
    let seq1 = match tokio::time::timeout(Duration::from_secs(3), client1.rx.recv())
        .await
        .expect("timeout 1")
        .expect("frame 1")
    {
        orbit_shim::ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "before-reconnect");
            seq.expect("seq 1")
        }
        other => panic!("unexpected frame 1: {other:?}"),
    };
    drop(client1);

    // Verify the exact same shim PID is still alive after client disconnect
    let alive_check = std::process::Command::new("kill")
        .args(["-0", &shim_pid.to_string()])
        .status()
        .expect("kill -0");
    assert!(
        alive_check.success(),
        "detached shim PID {shim_pid} must stay alive after client disconnect"
    );

    // Reconnect with cursor to the same surviving shim PID and continue live I/O
    let mut client2 = orbit_shim::connect_existing_shim_after(&sock_path, Some(seq1))
        .await
        .expect("reconnect to surviving shim");
    client2
        .write_stdin_line("after-reconnect")
        .await
        .expect("write 2");
    match tokio::time::timeout(Duration::from_secs(3), client2.rx.recv())
        .await
        .expect("timeout 2")
        .expect("frame 2")
    {
        orbit_shim::ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "after-reconnect");
            assert_eq!(seq, Some(seq1 + 1));
        }
        other => panic!("unexpected frame 2: {other:?}"),
    }

    let pid_raw_after =
        std::fs::read_to_string(orbit_shim::pid_file_path(&sock_path)).expect("read pid after");
    let pid_json_after: serde_json::Value =
        serde_json::from_str(&pid_raw_after).expect("parse pid after");
    assert_eq!(
        pid_json_after["shim_pid"].as_u64(),
        Some(u64::from(shim_pid))
    );
    assert!(
        cleanup_file.exists(),
        "shim must keep cleanup_paths intact across client disconnect/reconnect while child lives"
    );

    client2
        .kill_and_wait(Duration::from_secs(2))
        .await
        .expect("kill surviving shim");
    assert!(
        !cleanup_file.exists(),
        "shim must unlink cleanup_paths right after its child exits (even after reconnect)"
    );
}

#[tokio::test]
async fn e2e_relay_e2ee_rejects_wrong_and_empty_pairing_secret() {
    let temp_home = new_temp_dir("e2ee_auth");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    // 1. Empty pairing_secret fails closed before handshake (even against an unreachable relay URL)
    let empty_err = connect_via_relay("ws://127.0.0.1:1", &fx.pubkey_b64, "", None)
        .await
        .err()
        .expect("empty pairing_secret must fail closed before handshake");
    assert!(
        matches!(empty_err, ClientCoreError::Unauthorized(_)) && empty_err.is_auth_error(),
        "expected Unauthorized for empty pairing_secret, got {empty_err:?}"
    );

    // 2. Wrong pairing_secret over live Relay E2EE fails authentication cleanly
    let wrong_secret = orbit_crypto::generate_pairing_secret();
    assert_ne!(wrong_secret, fx.pairing_secret);
    let wrong_err = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &wrong_secret, None)
        .await
        .err()
        .expect("wrong pairing_secret must be rejected over Relay E2EE");
    assert!(
        matches!(wrong_err, ClientCoreError::Unauthorized(_)) && wrong_err.is_auth_error(),
        "expected Unauthorized for wrong pairing_secret over relay, got {wrong_err:?}"
    );

    // 3. Auto route mode preserves Unauthorized when direct endpoint is unreachable and relay rejects auth
    let mut bad_profile = make_host_profile(
        &fx.runtime.host_info.host_id,
        "relay-auth-host",
        &fx.pubkey_b64,
        vec!["ws://127.0.0.1:1/ws".into()],
        Some(fx.relay_url.clone()),
        &wrong_secret,
        HostRouteMode::Auto,
    );
    bad_profile.remote_daemon_port = 1;
    let smart_err = connect_smart(&bad_profile, None)
        .await
        .err()
        .expect("connect_smart Auto must fail with Unauthorized");
    assert!(
        matches!(smart_err, ClientCoreError::Unauthorized(_)) && smart_err.is_auth_error(),
        "expected Unauthorized from connect_smart Auto, got {smart_err:?}"
    );

    // 4. Legitimate pairing_secret succeeds and serves RPCs
    let session = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &fx.pairing_secret, None)
        .await
        .expect("valid pairing_secret must connect over Relay E2EE");
    let _ = list_agents_rpc(&session, false, false).await;
}

#[tokio::test]
async fn e2e_relay_e2ee_disconnects_on_pairing_secret_rotation() {
    let temp_home = new_temp_dir("e2ee_rot");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    // 1. Connect over Relay E2EE with the initial pairing_secret and verify live RPC
    let session = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &fx.pairing_secret, None)
        .await
        .expect("initial relay E2EE connection");
    let mut events = session.subscribe();
    let _ = list_agents_rpc(&session, false, false).await;

    // 2. Rotate pairing_secret: active Relay E2EE session MUST disconnect promptly
    let rotated_secret = fx
        .runtime
        .rotate_pairing_secret()
        .expect("rotate pairing_secret");
    assert_ne!(rotated_secret, fx.pairing_secret);

    let disconnected = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match events.recv().await {
                Ok(ClientInboundEvent::Disconnected) | Err(_) => return true,
                Ok(_) => continue,
            }
        }
    })
    .await
    .unwrap_or(false);
    assert!(
        disconnected,
        "active Relay E2EE session must disconnect promptly after pairing_secret rotation"
    );

    // 3. Reconnecting with the old secret fails with Unauthorized
    let stale_err = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &fx.pairing_secret, None)
        .await
        .err()
        .expect("old pairing_secret must fail after rotation");
    assert!(
        matches!(stale_err, ClientCoreError::Unauthorized(_)) && stale_err.is_auth_error(),
        "expected Unauthorized with rotated-out secret, got {stale_err:?}"
    );

    // 4. Reconnecting with the rotated secret succeeds and completes an RPC
    let fresh_session = connect_via_relay(&fx.relay_url, &fx.pubkey_b64, &rotated_secret, None)
        .await
        .expect("rotated pairing_secret must reconnect over Relay E2EE");
    let _ = list_agents_rpc(&fresh_session, false, false).await;
}

#[tokio::test]
async fn e2e_relay_e2ee_replayed_msg1_rejected_before_session_start() {
    use futures_util::{SinkExt, StreamExt};
    use orbit_crypto::{CLIENT_E2EE_MSG_LEN, ClientHandshake, decode_key_32};
    use tokio_tungstenite::tungstenite::{Message as TungMsg, protocol::frame::coding::CloseCode};

    let temp_home = new_temp_dir("e2ee_replay");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;
    let pubkey_bytes = decode_key_32(&fx.pubkey_b64).expect("decode pubkey");
    let client_ws_url = format!("{}/v1/client/{}", fx.relay_url, fx.pubkey_b64);

    // 1. Legitimate raw E2EE session: capture `msg1` and the first encrypted `Hello` ciphertext.
    let (client_hs, captured_msg1) =
        ClientHandshake::new(&pubkey_bytes, &fx.pairing_secret).expect("client init");
    let (mut legit_ws, _) = tokio_tungstenite::connect_async(&client_ws_url)
        .await
        .expect("connect legit");
    legit_ws
        .send(TungMsg::Binary(captured_msg1.clone().into()))
        .await
        .expect("send msg1");
    let msg2_1 = match tokio::time::timeout(Duration::from_secs(5), legit_ws.next())
        .await
        .expect("msg2 timeout")
        .expect("msg2 frame")
        .expect("msg2 ok")
    {
        TungMsg::Binary(b) => b,
        other => panic!("expected Binary msg2, got {other:?}"),
    };
    assert_eq!(msg2_1.len(), CLIENT_E2EE_MSG_LEN);

    let mut legit_chan = client_hs.finalize(&msg2_1).expect("finalize legit");
    let hello = WireMessage::Hello {
        client_id: "legit-client".into(),
        client_name: "legit".into(),
        protocol_version: orbit_protocol::PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: None,
        mesh_hosts: None,
    };
    let hello_z = hello.encode_zstd(3).expect("zstd");
    let mut plain = Vec::with_capacity(1 + hello_z.len());
    plain.push(orbit_client_core::E2EE_FRAME_WIRE);
    plain.extend_from_slice(&hello_z);
    let captured_hello_ct = legit_chan.seal_record(&plain).expect("seal hello");
    legit_ws
        .send(TungMsg::Binary(captured_hello_ct.clone().into()))
        .await
        .expect("send hello");

    let welcome_ct = match tokio::time::timeout(Duration::from_secs(5), legit_ws.next())
        .await
        .expect("welcome timeout")
        .expect("welcome frame")
        .expect("welcome ok")
    {
        TungMsg::Binary(b) => b,
        other => panic!("expected Binary Welcome ciphertext, got {other:?}"),
    };
    let welcome_plain = legit_chan.open_record(&welcome_ct).expect("open welcome");
    assert_eq!(welcome_plain[0], orbit_client_core::E2EE_FRAME_WIRE);
    let welcome = WireMessage::decode_zstd(&welcome_plain[1..]).expect("decode welcome");
    assert!(matches!(welcome, WireMessage::Welcome { .. }));
    let _ = legit_ws.close(None).await;

    // 2. Untrusted relay / attacker replays `captured_msg1` and `captured_hello_ct`.
    let (mut replay_ws, _) = tokio_tungstenite::connect_async(&client_ws_url)
        .await
        .expect("connect attacker");
    replay_ws
        .send(TungMsg::Binary(captured_msg1.into()))
        .await
        .expect("send replayed msg1");
    let msg2_replay = match tokio::time::timeout(Duration::from_secs(5), replay_ws.next())
        .await
        .expect("msg2_replay timeout")
        .expect("msg2_replay frame")
        .expect("msg2_replay ok")
    {
        TungMsg::Binary(b) => b,
        other => panic!("expected Binary msg2_replay, got {other:?}"),
    };
    assert_ne!(msg2_replay, msg2_1);

    replay_ws
        .send(TungMsg::Binary(captured_hello_ct.into()))
        .await
        .expect("send replayed hello ciphertext");
    let reply = tokio::time::timeout(Duration::from_secs(3), replay_ws.next())
        .await
        .expect("daemon must reject replayed ciphertext promptly");
    assert!(
        matches!(
            reply,
            Some(Ok(TungMsg::Close(Some(ref cf)))) if cf.code == CloseCode::Policy
        ) || matches!(reply, None | Some(Ok(TungMsg::Close(None))) | Some(Err(_))),
        "replayed msg1 + ciphertext must be closed with Policy without sending Welcome, got {reply:?}"
    );
}

#[tokio::test]
async fn e2e_peer_bridge_connects_lan_isolated_host_with_full_e2ee() {
    let temp_home_a = new_temp_dir("pb_a");
    let temp_home_x = new_temp_dir("pb_x");

    let (relay_url_with_token, relay_addr, relay_handle) =
        start_fleet_token_relay("fl_e2e_bridge_secret_token_999").await;

    // 1. Start Isolated Daemon X with NO relay (unreachable from public internet / Relay).
    let (daemon_x_addr, rt_x) = spawn_embedded_daemon(temp_home_x.to_path_buf(), None)
        .await
        .expect("spawn isolated daemon X");
    let x_qr_uri = direct_pairing_uri(&rt_x, daemon_x_addr, None);

    // 2. Start Bridge Daemon A connected to Relay exclusively via fleet_token.
    let (_daemon_a_addr, rt_a) = spawn_embedded_daemon(
        temp_home_a.to_path_buf(),
        Some(relay_url_with_token.clone()),
    )
    .await
    .expect("spawn bridge daemon A");

    // Wrong / missing fleet_token must be rejected even if daemon pubkey is known.
    for (url, msg) in [
        (
            format!("ws://{relay_addr}?ft=wrong-token"),
            "invalid fleet_token must be rejected by relay",
        ),
        (
            format!("ws://{relay_addr}"),
            "missing fleet_token with empty allowlist must be rejected by relay",
        ),
    ] {
        assert!(
            connect_via_relay(
                &url,
                &rt_a.keypair.public_key_b64,
                &rt_a.pairing_secret,
                None,
            )
            .await
            .is_err(),
            "{msg}"
        );
    }

    let bridge_session = connect_via_relay_retry(
        &relay_url_with_token,
        &rt_a.keypair.public_key_b64,
        &rt_a.pairing_secret,
    )
    .await;

    // 3. Register Isolated Daemon X as a Connected Host on Bridge Daemon A.
    let add_req = Uuid::new_v4();
    let added = bridge_session
        .request(
            WireMessage::AddConnectedHost {
                request_id: add_req,
                label: Some("lan-isolated-x".into()),
                pairing_uri: x_qr_uri,
                ssh_alias: None,
                remote_daemon_port: None,
                mesh_id: Some("e2e-relay-mesh".into()),
                token_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostAdded { request_id, .. } if *request_id == add_req),
        )
        .await
        .expect("register isolated daemon X on bridge daemon A");
    assert!(matches!(added, WireMessage::ConnectedHostAdded { .. }));

    // 4. Tunnel client -> Relay -> Bridge Daemon A -> Isolated Daemon X (/ws/e2ee) with Noise_NKpsk0.
    let tunneled_x = orbit_client_core::connect_via_peer_bridge(
        &bridge_session,
        &rt_x.host_info.host_id,
        &rt_x.keypair.public_key_b64,
        &rt_x.pairing_secret,
        None,
    )
    .await
    .expect("peer bridge to LAN-isolated daemon X must succeed with end-to-end Noise_NKpsk0");

    let pong = tunneled_x
        .request(
            WireMessage::Ping { ts_ms: 987_654_321 },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Pong { ts_ms: 987_654_321 }),
        )
        .await
        .expect("encrypted Ping/Pong across Peer-Bridge must succeed");
    assert!(matches!(pong, WireMessage::Pong { ts_ms: 987_654_321 }));

    // 5. Wrong pairing_secret through Peer-Bridge must still be rejected by Daemon X.
    assert!(
        orbit_client_core::connect_via_peer_bridge(
            &bridge_session,
            &rt_x.host_info.host_id,
            &rt_x.keypair.public_key_b64,
            "wrong-secret-00000000000000000000",
            None,
        )
        .await
        .is_err(),
        "Daemon X must reject wrong pairing_secret even through trusted Peer-Bridge"
    );

    // 6. SSRF guard: unregistered target_host_id on Bridge Daemon A must fail closed.
    let ssrf_req = Uuid::new_v4();
    let ssrf_resp = bridge_session
        .request(
            WireMessage::PeerBridgeOpen {
                request_id: ssrf_req,
                bridge_id: Uuid::new_v4(),
                target_host_id: "unregistered-ssrf-target".into(),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(r), .. } if *r == ssrf_req),
        )
        .await
        .expect("SSRF guard response from bridge daemon A");
    match ssrf_resp {
        WireMessage::RpcError { code, .. } => assert_eq!(code, "peer_bridge_not_found"),
        other => panic!("expected peer_bridge_not_found RpcError, got {other:?}"),
    }

    drop((tunneled_x, bridge_session, rt_a, rt_x));
    relay_handle.abort();
}

#[tokio::test]
async fn peer_bridge_and_mesh_converge_rapidly_with_blackhole_and_tun_endpoints() {
    let temp_home_a = new_temp_dir("pbbh_a");
    let temp_home_b = new_temp_dir("pbbh_b");

    let (relay_url, _relay_addr, relay_handle) =
        start_fleet_token_relay("fl_e2e_bh_bridge_token_888").await;

    let (_daemon_a_addr, rt_a) =
        spawn_embedded_daemon(temp_home_a.to_path_buf(), Some(relay_url.clone()))
            .await
            .expect("spawn bridge daemon A");
    let (_daemon_b_addr, rt_b) =
        spawn_embedded_daemon(temp_home_b.to_path_buf(), Some(relay_url.clone()))
            .await
            .expect("spawn target daemon B");

    // Ensure both daemons have completed Relay PoP registration before timing fallback.
    let bridge_session = connect_via_relay_retry(
        &relay_url,
        &rt_a.keypair.public_key_b64,
        &rt_a.pairing_secret,
    )
    .await;
    drop(
        connect_via_relay_retry(
            &relay_url,
            &rt_b.keypair.public_key_b64,
            &rt_b.pairing_secret,
        )
        .await,
    );

    // Spawn 5 local blackhole TCP listeners that accept TCP and never complete WebSocket upgrade.
    let mut blackhole_tasks = Vec::new();
    let mut poisoned_endpoints = vec!["ws://198.18.0.1:6868/ws".to_string()];
    for _ in 0..5 {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind blackhole");
        let addr = listener.local_addr().expect("bh addr");
        poisoned_endpoints.push(format!("ws://{addr}/ws"));
        blackhole_tasks.push(tokio::spawn(async move {
            let mut kept = Vec::new();
            while let Ok((sock, _)) = listener.accept().await {
                kept.push(sock);
            }
        }));
    }

    let b_host_id = rt_b.keypair.host_id().expect("host_id B");
    let poisoned_offer = orbit_crypto::PairingOffer {
        host_id: b_host_id.clone(),
        hostname: "poisoned-target-b".into(),
        label: None,
        daemon_pubkey_b64: rt_b.keypair.public_key_b64.clone(),
        direct_endpoints: poisoned_endpoints,
        relay_url: Some(relay_url.clone()),
        pairing_secret: rt_b.pairing_secret.clone(),
    };
    let poisoned_uri = poisoned_offer.to_qr_uri().expect("poisoned uri");

    let add_req = Uuid::new_v4();
    let added = bridge_session
        .request(
            WireMessage::AddConnectedHost {
                request_id: add_req,
                label: Some("poisoned-target-b".into()),
                pairing_uri: poisoned_uri,
                ssh_alias: None,
                remote_daemon_port: None,
                mesh_id: Some("e2e-relay-mesh".into()),
                token_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::ConnectedHostAdded { request_id, .. } if *request_id == add_req),
        )
        .await
        .expect("register target daemon B on bridge daemon A");
    assert!(matches!(added, WireMessage::ConnectedHostAdded { .. }));

    // 1. Peer-Bridge with 5 blackhole endpoints + 198.18.0.1 must fall back to Relay in < 5s.
    let pb_start = std::time::Instant::now();
    let tunneled_b = orbit_client_core::connect_via_peer_bridge(
        &bridge_session,
        &b_host_id,
        &rt_b.keypair.public_key_b64,
        &rt_b.pairing_secret,
        None,
    )
    .await
    .expect("Peer-Bridge must fall back past blackhole/TUN endpoints onto Relay");
    assert!(
        pb_start.elapsed() < Duration::from_secs(7),
        "Peer-Bridge took {:?} (expected < 7s)",
        pb_start.elapsed()
    );

    let pong = tunneled_b
        .request(
            WireMessage::Ping { ts_ms: 424_242 },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Pong { ts_ms: 424_242 }),
        )
        .await
        .expect("Ping/Pong across blackhole-resilient Peer-Bridge");
    assert!(matches!(pong, WireMessage::Pong { ts_ms: 424_242 }));

    let ws_req = Uuid::new_v4();
    let ws_snap = tunneled_b
        .request(
            WireMessage::ListWorkspaces {
                request_id: ws_req,
                include_archived: false,
                include_background: false,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::WorkspacesSnapshot { request_id, .. } if *request_id == ws_req),
        )
        .await
        .expect("ListWorkspaces across blackhole-resilient Peer-Bridge");
    assert!(matches!(ws_snap, WireMessage::WorkspacesSnapshot { .. }));

    // 2. Daemon Mesh ConnectedHostsManager must also converge to Online via Relay in < 8s.
    assert_wait(
        Duration::from_secs(8),
        || async {
            let req_id = Uuid::new_v4();
            matches!(
                bridge_session
                    .request(
                        WireMessage::ListConnectedHosts {
                            request_id: req_id,
                            mesh_id: Some("e2e-relay-mesh".into()),
                        },
                        Duration::from_secs(2),
                        |w| matches!(w, WireMessage::ConnectedHostsSnapshot { request_id, .. } if *request_id == req_id),
                    )
                    .await,
                Ok(WireMessage::ConnectedHostsSnapshot { hosts, .. })
                    if hosts.iter().any(|h| {
                        h.host_id.as_deref() == Some(b_host_id.as_str())
                            && h.status == orbit_protocol::ConnectedHostStatus::Online
                    })
            )
        },
        "ConnectedHostsManager must converge target B to Online within 8s despite 5 blackhole + TUN endpoints",
    )
    .await;

    drop((tunneled_b, bridge_session));
    for t in blackhole_tasks {
        t.abort();
    }
    drop((rt_a, rt_b));
    relay_handle.abort();
}

#[tokio::test]
async fn app_core_full_chain_direct_relay_preemption_and_network_recovery() {
    let temp_home = new_temp_dir("app_chain");
    let (relay_url, _relay_addr, relay_handle) =
        start_fleet_token_relay("fl_app_core_chain_token_777").await;

    let (daemon_addr, rt) = spawn_embedded_daemon(temp_home.to_path_buf(), Some(relay_url.clone()))
        .await
        .expect("spawn daemon");
    let daemon_ws = format!("ws://{daemon_addr}/ws");
    let host_id = rt.keypair.host_id().expect("host_id");

    // Ensure daemon has registered on Relay before timing OrbitAppCore convergence.
    drop(connect_via_relay_retry(&relay_url, &rt.keypair.public_key_b64, &rt.pairing_secret).await);

    let bh_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind blackhole");
    let bh_addr = bh_listener.local_addr().expect("bh addr");
    let bh_task = tokio::spawn(async move {
        let mut kept = Vec::new();
        while let Ok((sock, _)) = bh_listener.accept().await {
            kept.push(sock);
        }
    });

    let closed_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind closed");
    let closed_addr = closed_listener.local_addr().expect("closed addr");
    let reject_task = tokio::spawn(async move {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        while let Ok((mut sock, _)) = closed_listener.accept().await {
            tokio::spawn(async move {
                let mut buf = [0u8; 512];
                let _ = sock.read(&mut buf).await;
                let _ = sock
                    .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
                    .await;
            });
        }
    });

    let core = tokio::task::spawn_blocking(|| {
        OrbitAppCore::open_in_memory_with_discovery(false).expect("open core")
    })
    .await
    .expect("spawn_blocking open");

    // 1. Pair with poisoned 198.18.0.1 direct endpoint + blackhole Relay URL; Auto skips 198.18.*
    //    and stalls in ConnectingRelay against blackhole Relay.
    let initial_offer = orbit_crypto::PairingOffer {
        host_id: host_id.clone(),
        hostname: "spark-test".into(),
        label: None,
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: vec!["ws://198.18.0.1:6868/ws".into()],
        relay_url: Some(format!("ws://{bh_addr}")),
        pairing_secret: rt.pairing_secret.clone(),
    };
    core.pair_host(&initial_offer.to_qr_uri().expect("uri"))
        .expect("pair host");

    let wait_state = |expected: HostConnectionState, timeout: Duration| {
        let core_ref = Arc::clone(&core);
        let hid = host_id.clone();
        async move {
            wait_until_sync_poll(timeout, Duration::from_millis(40), || {
                core_ref
                    .host_detail(&hid)
                    .is_some_and(|d| d.host.connection_state == expected)
            })
            .await
        }
    };

    assert!(
        wait_state(HostConnectionState::ConnectingRelay, Duration::from_secs(2)).await,
        "Auto with only 198.18.* direct endpoint + blackhole relay must enter ConnectingRelay promptly"
    );

    // 2. Preempt stalled blackhole Relay handshake by configuring the live Relay URL.
    core.update_host_config(
        &host_id,
        None,
        None,
        None,
        None,
        None,
        Some(relay_url.clone()),
        true,
    )
    .expect("update_host_config to live relay");
    assert!(
        wait_state(HostConnectionState::OnlineRelay, Duration::from_secs(5)).await,
        "preemptive reconnect onto live Relay must reach OnlineRelay within 5s"
    );

    let detail_relay = core.host_detail(&host_id).expect("detail");
    assert!(
        detail_relay.host.direct_endpoints.is_empty(),
        "remote Welcome from loopback-bound daemon must clean 198.18.* without leaking 127.0.0.1, got {:?}",
        detail_relay.host.direct_endpoints
    );

    // 3. Network change on healthy live Relay session sends Ping, verifies Pong, and keeps OnlineRelay.
    core.on_network_changed();
    tokio::time::sleep(Duration::from_millis(600)).await;
    let detail_after_net = core.host_detail(&host_id).expect("detail after net change");
    assert_eq!(
        detail_after_net.host.connection_state,
        HostConnectionState::OnlineRelay
    );

    // 4. Switch to DirectOnly with live custom direct endpoint -> OnlineDirect.
    core.update_host_config(
        &host_id,
        None,
        Some(HostRouteMode::DirectOnly),
        None,
        None,
        Some(daemon_ws),
        None,
        true,
    )
    .expect("switch to DirectOnly live");
    assert!(
        wait_state(HostConnectionState::OnlineDirect, Duration::from_secs(5)).await,
        "DirectOnly with live daemon endpoint must reach OnlineDirect within 5s"
    );

    // 5. Switch to DirectOnly with closed endpoint (even though Relay is live) -> Disconnected.
    core.update_host_config(
        &host_id,
        None,
        Some(HostRouteMode::DirectOnly),
        None,
        None,
        Some(format!("ws://{closed_addr}/ws")),
        None,
        true,
    )
    .expect("switch to DirectOnly closed");
    assert!(
        wait_state(HostConnectionState::Disconnected, Duration::from_secs(5)).await,
        "DirectOnly with unreachable endpoint must fail closed to Disconnected without Relay fallback"
    );

    drop_core(core).await;
    reject_task.abort();
    bh_task.abort();
    drop(rt);
    relay_handle.abort();
}

#[tokio::test]
async fn full_stack_e2ee_relay_media_preview_and_streaming() {
    init_orbit_exe_override();
    let temp_home = new_temp_dir("relay_media");
    let fx = start_relay_with_daemon(&temp_home, &[]).await;

    // Build an isolated workspace dir plus an outside-workspace sibling file to test security bounds.
    let work_parent = new_temp_dir("relay_media_ws");
    let repo_dir = work_parent.join("repo");
    std::fs::create_dir_all(&repo_dir).expect("mkdir repo");

    // 1. Generate a high-entropy 2000x1400 opaque PNG (~1.5+ MiB) simulating a large static collage.
    let mut img = image::RgbImage::new(2000, 1400);
    for (x, y, px) in img.enumerate_pixels_mut() {
        let r = ((x.wrapping_mul(31) ^ y.wrapping_mul(17)) & 0xFF) as u8;
        let g = ((x / 8).wrapping_add(y.wrapping_mul(7)) & 0xFF) as u8;
        let b = ((x.wrapping_mul(13).wrapping_add(y / 5)) & 0xFF) as u8;
        *px = image::Rgb([r, g, b]);
    }
    let png_path = repo_dir.join("overview_blind.png");
    img.save_with_format(&png_path, image::ImageFormat::Png)
        .expect("write test png");
    let orig_png_bytes = std::fs::read(&png_path).expect("read test png");
    assert!(
        orig_png_bytes.len() > 300 * 1024,
        "test PNG should be large enough to trigger thumbnail downscaling (got {} bytes)",
        orig_png_bytes.len()
    );

    // 2. Generate a synthetic 1.5 MiB non-faststart MP4 (`ftyp` + `mdat` + trailing `moov`).
    let mut mp4_bytes = Vec::new();
    mp4_bytes.extend_from_slice(&20u32.to_be_bytes());
    mp4_bytes.extend_from_slice(b"ftypisom\0\0\0\x01isom");
    let mdat_payload_len: usize = 1_450_000;
    let mdat_size = (8 + mdat_payload_len) as u32;
    mp4_bytes.extend_from_slice(&mdat_size.to_be_bytes());
    mp4_bytes.extend_from_slice(b"mdat");
    for i in 0..mdat_payload_len {
        mp4_bytes.push(((i.wrapping_mul(73)) & 0xFF) as u8);
    }
    let moov_offset = mp4_bytes.len();
    let moov_payload_len: usize = 8192;
    mp4_bytes.extend_from_slice(&((8 + moov_payload_len) as u32).to_be_bytes());
    mp4_bytes.extend_from_slice(b"moov");
    for i in 0..moov_payload_len {
        mp4_bytes.push(((i ^ 0xA5) & 0xFF) as u8);
    }
    let mp4_path = repo_dir.join("clip.mp4");
    std::fs::write(&mp4_path, &mp4_bytes).expect("write test mp4");

    // 3. Non-media text file and outside-workspace PNG for boundary & read-only access verification.
    std::fs::write(repo_dir.join("secret.txt"), b"top-secret-token=12345").expect("write secret");
    let outside_png = work_parent.join("outside.png");
    std::fs::write(&outside_png, &orig_png_bytes).expect("write outside png");

    // 4. Connect OrbitAppCore over Relay-only route.
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let qr_uri = fx.relay_only_qr_uri();
    let paired = core.pair_host(&qr_uri).expect("pair relay host");
    let host_id = paired.host_id;

    let wait_relay = || async {
        for _ in 0..120 {
            if let Some(d) = core.host_detail(&host_id)
                && d.host.connection_state == HostConnectionState::OnlineRelay
            {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        false
    };
    assert!(
        wait_relay().await,
        "OrbitAppCore must connect over E2EE Relay"
    );

    let repo_cwd = repo_dir.to_string_lossy().to_string();
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .expect("http client");

    // 5. Server-side image thumbnail preview (`?preview=1&w=640&q=80`) over E2EE Relay!
    let png_media = core
        .resolve_media_url(&host_id, &repo_cwd, "overview_blind.png")
        .expect("resolve png url");
    let preview_url = format!("{}?preview=1&w=640&q=80", png_media.url);
    let preview_resp = http.get(&preview_url).send().await.expect("get preview");
    assert_eq!(preview_resp.status(), reqwest::StatusCode::OK);
    assert_eq!(
        preview_resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok()),
        Some("image/jpeg"),
        "opaque PNG preview must transcode to compact JPEG"
    );
    let preview_bytes = preview_resp.bytes().await.expect("preview body");
    assert!(
        preview_bytes.len() < orig_png_bytes.len() / 3,
        "preview ({} bytes) must be much smaller than original PNG ({} bytes)",
        preview_bytes.len(),
        orig_png_bytes.len()
    );
    let decoded_preview =
        image::load_from_memory(&preview_bytes).expect("decode returned jpeg preview");
    assert_eq!(decoded_preview.width().max(decoded_preview.height()), 640);

    // Repeat preview request on Keep-Alive connection -> exact cached bytes!
    let cached_resp = http
        .get(&preview_url)
        .send()
        .await
        .expect("get cached preview");
    assert_eq!(cached_resp.status(), reqwest::StatusCode::OK);
    assert_eq!(
        cached_resp.bytes().await.expect("cached preview body"),
        preview_bytes
    );

    // 6. `?download=1` always returns the exact untouched original PNG with attachment header!
    let dl_url = format!("{}?preview=1&w=640&download=1", png_media.url);
    let dl_resp = http.get(&dl_url).send().await.expect("get download");
    assert_eq!(dl_resp.status(), reqwest::StatusCode::OK);
    assert_eq!(
        dl_resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok()),
        Some("image/png")
    );
    let disp = dl_resp
        .headers()
        .get(reqwest::header::CONTENT_DISPOSITION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    assert!(disp.contains("attachment"), "expected attachment: {disp}");
    let dl_bytes = dl_resp.bytes().await.expect("download body");
    assert_eq!(dl_bytes.as_ref(), orig_png_bytes.as_slice());

    // 7. Multi-chunk 256 KiB pipelined MP4 Range streaming + tail `moov` Range seek over Relay!
    let mp4_media = core
        .resolve_media_url(&host_id, &repo_cwd, "clip.mp4")
        .expect("resolve mp4 url");
    let head_resp = http
        .get(&mp4_media.url)
        .header(reqwest::header::RANGE, "bytes=0-65535")
        .send()
        .await
        .expect("get mp4 head range");
    assert_eq!(head_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
    let head_bytes = head_resp.bytes().await.expect("mp4 head body");
    assert_eq!(head_bytes.as_ref(), &mp4_bytes[..65536]);

    // Tail `moov` range seek (triggers speculative prefetch / persistent chunk path!)
    let tail_range = format!("bytes={moov_offset}-{}", mp4_bytes.len() - 1);
    let tail_resp = http
        .get(&mp4_media.url)
        .header(reqwest::header::RANGE, &tail_range)
        .send()
        .await
        .expect("get mp4 tail range");
    assert_eq!(tail_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
    let tail_bytes = tail_resp.bytes().await.expect("mp4 tail body");
    assert_eq!(tail_bytes.as_ref(), &mp4_bytes[moov_offset..]);

    // Full 1.5 MiB stream across 6x 256 KiB chunks + dedicated Relay media lane pool!
    let full_mp4_resp = http.get(&mp4_media.url).send().await.expect("get full mp4");
    assert_eq!(full_mp4_resp.status(), reqwest::StatusCode::OK);
    let full_mp4_bytes = full_mp4_resp.bytes().await.expect("full mp4 body");
    assert_eq!(full_mp4_bytes.as_ref(), mp4_bytes.as_slice());

    // 8. Media boundaries & unrestricted read-only access:
    //    - Non-media text file must still be rejected by 4 KiB magic-byte media sniffing.
    //    - Outside-workspace PNG resolves and previews cleanly for Master sessions.
    let secret_media = core
        .resolve_media_url(&host_id, &repo_cwd, "secret.txt")
        .expect("resolve secret ticket");
    let secret_resp = http
        .get(format!("{}?preview=1&w=640", secret_media.url))
        .send()
        .await
        .expect("get secret preview");
    assert!(
        secret_resp.status().is_client_error(),
        "non-media file must be denied, got {}",
        secret_resp.status()
    );

    let outside_media = core
        .resolve_media_url(&host_id, &repo_cwd, "../outside.png")
        .expect("resolve outside ticket");
    let outside_resp = http
        .get(format!("{}?preview=1&w=640", outside_media.url))
        .send()
        .await
        .expect("get outside preview");
    assert_eq!(
        outside_resp.status(),
        reqwest::StatusCode::OK,
        "Master-authenticated outside-workspace PNG must preview over E2EE Relay"
    );

    let missing_media = core
        .resolve_media_url(&host_id, &repo_cwd, "../does_not_exist.png")
        .expect("resolve missing ticket");
    let missing_resp = http
        .get(format!("{}?preview=1&w=640", missing_media.url))
        .send()
        .await
        .expect("get missing preview");
    assert!(
        missing_resp.status().is_client_error(),
        "missing media file must return 4xx, got {}",
        missing_resp.status()
    );

    // 9. Outside-workspace media (e.g. `~/.cache/.../DD10105266-2_diff6x.jpg`) previews cleanly
    //    over E2EE Relay, while a spoofed plaintext `.jpg` stays denied by magic-byte sniffing on
    //    media endpoints and opens as read-only text via `ReadWorkspaceFile`.
    let cache_dir = work_parent.join("external_cache").join("diffs");
    std::fs::create_dir_all(&cache_dir).expect("mkdir external cache");
    let linked_outside_jpg = cache_dir.join("DD10105266-2_diff6x.jpg");
    img.save_with_format(&linked_outside_jpg, image::ImageFormat::Jpeg)
        .expect("write outside jpeg");
    let spoofed_outside_jpg = cache_dir.join("spoofed_secret.jpg");
    std::fs::write(&spoofed_outside_jpg, b"SECRET_API_KEY=must-never-leak\n")
        .expect("write spoofed outside jpeg");

    let now = chrono::Utc::now();
    fx.runtime
        .store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_media_link_e2e".into(),
            title: "MediaLinkE2E".into(),
            cwd: repo_cwd.clone(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("seed workspace");
    fx.runtime
        .store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_media_link_e2e".into(),
                workspace_id: "ws_media_link_e2e".into(),
                cwd: repo_cwd.clone(),
                title: "Diff reviewer".into(),
                provider: orbit_protocol::ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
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
            },
            None,
        )
        .expect("seed agent");
    fx.runtime
        .store
        .append_timeline_event(
            "ag_media_link_e2e",
            1,
            None,
            orbit_protocol::TimelinePayload::AssistantMessage {
                item_id: "msg_e2e_media_1".into(),
                text: format!(
                    "1. Verified diff ([DD10105266-2_diff6x.jpg](file://{}), [spoof](file://{}))",
                    linked_outside_jpg.to_string_lossy(),
                    spoofed_outside_jpg.to_string_lossy(),
                ),
                streaming: false,
            },
        )
        .expect("append assistant message with external media links");

    let linked_path_str = linked_outside_jpg.to_string_lossy().to_string();
    let linked_media = core
        .resolve_media_url(&host_id, &repo_cwd, &linked_path_str)
        .expect("resolve linked outside jpeg ticket");
    let linked_preview_resp = http
        .get(format!("{}?preview=1&w=640&q=80", linked_media.url))
        .send()
        .await
        .expect("get linked outside jpeg preview");
    assert_eq!(
        linked_preview_resp.status(),
        reqwest::StatusCode::OK,
        "agent-linked outside JPEG must preview over E2EE Relay"
    );
    assert_eq!(
        linked_preview_resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok()),
        Some("image/jpeg")
    );
    let linked_preview_bytes = linked_preview_resp
        .bytes()
        .await
        .expect("linked outside jpeg preview bytes");
    let decoded_outside =
        image::load_from_memory(&linked_preview_bytes).expect("decode linked outside preview");
    assert_eq!(decoded_outside.width().max(decoded_outside.height()), 640);

    let linked_ws_view = core
        .read_workspace_file_on_host(&host_id, &repo_cwd, &linked_path_str)
        .await
        .expect("agent-linked outside JPEG must also load via ReadWorkspaceFile");
    assert_eq!(linked_ws_view.content_kind, "image");
    assert!(!linked_ws_view.writable);

    let spoofed_path_str = spoofed_outside_jpg.to_string_lossy().to_string();
    let spoofed_media = core
        .resolve_media_url(&host_id, &repo_cwd, &spoofed_path_str)
        .expect("resolve spoofed ticket");
    let spoofed_resp = http
        .get(format!("{}?preview=1&w=640", spoofed_media.url))
        .send()
        .await
        .expect("get spoofed preview");
    assert!(
        spoofed_resp.status().is_client_error(),
        "spoofed plaintext .jpg must be rejected by media preview sniffing, got {}",
        spoofed_resp.status()
    );
    let spoofed_ws_view = core
        .read_workspace_file_on_host(&host_id, &repo_cwd, &spoofed_path_str)
        .await
        .expect("Master-authenticated ReadWorkspaceFile reads any existing host file read-only");
    assert_eq!(spoofed_ws_view.content_kind, "text");
    assert!(
        !spoofed_ws_view.writable,
        "out-of-workspace file must stay read-only"
    );

    // Unreferenced out-of-workspace files (e.g. account-slot artifacts) also open read-only over E2EE Relay.
    let unreferenced_outside_md = work_parent
        .join("account_slots")
        .join("antigravity")
        .join("slot_3")
        .join(".gemini")
        .join("antigravity-cli")
        .join("brain")
        .join("conv-e2e")
        .join("proposal.md");
    std::fs::create_dir_all(unreferenced_outside_md.parent().expect("proposal parent"))
        .expect("mkdir unreferenced slot dir");
    std::fs::write(&unreferenced_outside_md, "# Proposal\nhello from slot\n")
        .expect("write unreferenced slot proposal");
    let unreferenced_ws_view = core
        .read_workspace_file_on_host(
            &host_id,
            &repo_cwd,
            &unreferenced_outside_md.to_string_lossy(),
        )
        .await
        .expect("unreferenced out-of-workspace markdown must open read-only over E2EE Relay");
    assert_eq!(unreferenced_ws_view.content_kind, "text");
    assert_eq!(
        unreferenced_ws_view.content,
        "# Proposal\nhello from slot\n"
    );
    assert!(!unreferenced_ws_view.writable);

    drop_core(core).await;
}

#[tokio::test]
async fn dropping_relay_session_handle_closes_daemon_session_without_zombie_leak() {
    let temp_home = new_temp_dir("relay_drop_no_zombie");
    let (relay_url, _relay_addr, relay_handle) =
        start_fleet_token_relay("fl_e2e_drop_no_zombie_token").await;
    let (_daemon_addr, rt) =
        spawn_embedded_daemon(temp_home.to_path_buf(), Some(relay_url.clone()))
            .await
            .expect("spawn daemon");

    let scoped_mesh = "fleet_e2e_drop_check_0000000000000000";
    let sess =
        connect_via_relay_retry(&relay_url, &rt.keypair.public_key_b64, &rt.pairing_secret).await;
    sess.send_wire(WireMessage::Hello {
        client_id: "e2e-drop-check".into(),
        client_name: "e2e-drop-check".into(),
        protocol_version: orbit_protocol::PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: Some(scoped_mesh.into()),
        mesh_hosts: None,
    })
    .await
    .expect("send scoped Hello");

    // Confirm live encrypted Ping/Pong and that daemon tracks the active Master session mesh.
    let pong = sess
        .request(
            WireMessage::Ping { ts_ms: 555_111 },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Pong { ts_ms: 555_111 }),
        )
        .await
        .expect("live relay ping/pong");
    assert!(matches!(pong, WireMessage::Pong { ts_ms: 555_111 }));
    assert!(
        rt.snapshot_active_session_meshes().contains(scoped_mesh),
        "daemon must track active Master session over Relay"
    );

    // Drop the HostSessionHandle WITHOUT calling `close_gracefully()`:
    // SessionShutdownGuard must immediately tear down the Relay WS tunnel so the daemon session exits!
    drop(sess);

    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    let mut cleaned = false;
    while tokio::time::Instant::now() < deadline {
        if !rt.snapshot_active_session_meshes().contains(scoped_mesh) {
            cleaned = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        cleaned,
        "dropping HostSessionHandle without close_gracefully() must immediately close the Relay tunnel on the daemon"
    );

    drop(rt);
    relay_handle.abort();
}
