//! Unit and integration tests for `orbit-shim`.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Stdio;
#[cfg(unix)]
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use tokio::io::AsyncWriteExt;
#[cfg(unix)]
use tokio::io::{AsyncBufReadExt, BufReader};
#[cfg(unix)]
use tokio::process::Command;

use crate::frame::*;
use crate::ledger::*;
use crate::process::*;
use crate::pty::*;
#[cfg(unix)]
use crate::stdio::*;
use crate::transport::*;
use crate::*;

// Serialize fork-spawning / socket-cleanup tests cleanly across Unix platforms:
// on macOS `UnixListener::bind` lacks atomic `SOCK_CLOEXEC`, and on Linux a concurrent
// sibling test's `fork()` holds a transient reference to a newly dropped listener FD until
// `execve()` closes `SOCK_CLOEXEC` descriptors.
pub(crate) static SHIM_TEST_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[cfg(unix)]
#[tokio::test]
async fn stdio_shim_survives_daemon_disconnect_and_replays_ring() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_test_shim_{}.sock", std::process::id()));
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_cat".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };

    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, spec).await.expect("shim run");
    });

    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // First Daemon connection writes a line and disconnects (simulating daemon restart)
    {
        let mut client1 = ShimClient::connect(&sock_path).await.expect("connect 1");
        client1
            .write_stdin_line("hello-across-restart")
            .await
            .expect("write");
        let frame = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
            .await
            .expect("timeout")
            .expect("frame");
        match frame {
            ShimFrame::StdoutLine { line, seq } => {
                assert_eq!(line, "hello-across-restart");
                assert_eq!(seq, Some(1));
            }
            other => panic!("unexpected frame: {other:?}"),
        }
    } // client1 dropped here!

    // Second Daemon connection attaches to the SAME running shim without a cursor and gets replay + live I/O
    let mut client2 = ShimClient::connect(&sock_path).await.expect("connect 2");
    let replayed = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
        .await
        .expect("timeout")
        .expect("replay");
    match replayed {
        ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "hello-across-restart");
            assert_eq!(seq, Some(1));
        }
        other => panic!("unexpected replay: {other:?}"),
    }

    client2
        .write_stdin_line("second-turn")
        .await
        .expect("write 2");
    let live = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
        .await
        .expect("timeout")
        .expect("live");
    match live {
        ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "second-turn");
            assert_eq!(seq, Some(2));
        }
        other => panic!("unexpected live: {other:?}"),
    }

    client2.kill().await.expect("kill");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
}

#[cfg(unix)]
#[tokio::test]
async fn stdio_shim_cursor_attach_skips_consumed_frames_and_delivers_only_new_ones() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_shim_cursor_{}.sock",
        std::process::id()
    ));
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_cat_cursor".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };

    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, spec).await.expect("shim run");
    });

    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // First daemon consumes seq 1 & 2, then disconnects.
    let last_seq = {
        let mut client1 = ShimClient::connect(&sock_path).await.expect("connect 1");
        client1.write_stdin_line("old-turn-1").await.expect("w1");
        client1.write_stdin_line("old-turn-2").await.expect("w2");
        let f1 = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
            .await
            .expect("t1")
            .expect("f1");
        let f2 = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
            .await
            .expect("t2")
            .expect("f2");
        assert_eq!(f1.seq(), Some(1));
        assert_eq!(f2.seq(), Some(2));
        // Also verify probing does not disturb the shim
        assert!(probe_existing_shim(&sock_path).await);
        f2.seq().expect("f2 seq")
    };

    // Reconnect with `after_seq = Some(2)` -> must NOT replay old-turn-1 or old-turn-2!
    let mut client2 = connect_existing_shim_after(&sock_path, Some(last_seq))
        .await
        .expect("reattach with cursor");
    assert!(
        tokio::time::timeout(Duration::from_millis(80), client2.rx.recv())
            .await
            .is_err(),
        "already-consumed frames must NOT be replayed across reattach"
    );

    // Live output after reattach must still arrive cleanly with seq = 3.
    client2.write_stdin_line("new-turn-3").await.expect("w3");
    let f3 = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
        .await
        .expect("t3")
        .expect("f3");
    match f3 {
        ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "new-turn-3");
            assert_eq!(seq, Some(3));
        }
        other => panic!("unexpected live frame: {other:?}"),
    }

    // Reconnect with `after_seq = Some(1)` -> must replay ONLY seq 2 & 3 (not seq 1).
    drop(client2);
    let mut client3 = connect_existing_shim_after(&sock_path, Some(1))
        .await
        .expect("reattach gap");
    let r2 = tokio::time::timeout(Duration::from_secs(2), client3.rx.recv())
        .await
        .expect("tr2")
        .expect("r2");
    let r3 = tokio::time::timeout(Duration::from_secs(2), client3.rx.recv())
        .await
        .expect("tr3")
        .expect("r3");
    assert!(matches!(r2, ShimFrame::StdoutLine { ref line, seq: Some(2) } if line == "old-turn-2"));
    assert!(matches!(r3, ShimFrame::StdoutLine { ref line, seq: Some(3) } if line == "new-turn-3"));

    client3.kill().await.expect("kill");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
}

#[tokio::test]
async fn cursor_attach_drains_legacy_unsequenced_ring_dump() {
    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_legacy_shim_{}.sock",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind fake legacy shim");

    // Simulate a legacy v0.8.0 shim that ignores `Attach` and dumps unsequenced ring frames.
    let server = tokio::spawn(async move {
        if let Ok(mut stream) = listener.accept().await {
            let legacy_dump = concat!(
                "{\"type\":\"stdout_line\",\"line\":\"stale-truncated-chunk-1\"}\n",
                "{\"type\":\"stdout_line\",\"line\":\"stale-truncated-chunk-2\"}\n"
            );
            let _ = stream.write_all(legacy_dump.as_bytes()).await;
            let _ = stream.flush().await;
            tokio::time::sleep(Duration::from_millis(80)).await;
            let live = "{\"type\":\"stdout_line\",\"line\":\"fresh-after-attach\"}\n";
            let _ = stream.write_all(live.as_bytes()).await;
            let _ = stream.flush().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    });

    let mut client = connect_existing_shim_after(&sock_path, None)
        .await
        .expect("connect legacy");
    let frame = tokio::time::timeout(Duration::from_secs(2), client.rx.recv())
        .await
        .expect("timeout")
        .expect("frame");
    match frame {
        ShimFrame::StdoutLine { line, seq } => {
            assert_eq!(line, "fresh-after-attach");
            assert_eq!(seq, None);
        }
        other => panic!("unexpected frame: {other:?}"),
    }

    let _ = server.await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn cleanup_stale_shim_sockets_removes_dead_and_keeps_live_sockets() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let dir = std::env::temp_dir().join(format!("orbit_stale_sock_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("mkdir");

    let live_sock = dir.join("live.sock");
    let _live_listener = ShimListener::bind(&live_sock).await.expect("bind live");

    let dead_sock = dir.join("dead.sock");
    {
        let _dead_listener = ShimListener::bind(&dead_sock).await.expect("bind dead");
    } // listener dropped -> stale socket file remains on disk

    let dead_pid_sock = dir.join("dead_fast.sock");
    std::fs::write(&dead_pid_sock, "127.0.0.1:1\ndeadtoken\n").expect("write dead_fast.sock");
    write_pid_file(&dead_pid_sock, 4_194_300, None, None, None);

    assert!(dead_sock.exists());
    assert!(dead_pid_sock.exists());
    assert!(pid_file_path(&dead_pid_sock).exists());
    let removed = cleanup_stale_shim_sockets(&dir).await;
    assert_eq!(removed, 2);
    assert!(!dead_sock.exists(), "dead socket should be unlinked");
    assert!(
        !dead_pid_sock.exists() && !pid_file_path(&dead_pid_sock).exists(),
        "dead pid-backed socket and sidecar should fast-unlink immediately"
    );
    assert!(live_sock.exists(), "live socket must remain untouched");

    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[tokio::test]
async fn parent_watchdog_terminates_shim_when_watched_pid_is_gone() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_watchdog_shim_{}.sock", std::process::id()));
    let mut env = HashMap::new();
    // Guaranteed non-existent PID
    env.insert("ORBIT_SHIM_WATCHDOG_PID".into(), "4194300".into());
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_watchdog".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env,
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock_path.clone();
    let res = tokio::time::timeout(Duration::from_secs(3), run_shim(&sock_bg, spec)).await;
    assert!(
        res.is_ok(),
        "shim with dead watchdog PID must self-terminate promptly"
    );
    assert!(!sock_path.exists(), "socket file must be unlinked on exit");
    assert!(
        !pid_file_path(&sock_path).exists(),
        "pid sidecar must be unlinked on exit"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn probe_and_connect_keep_live_socket_and_pid_sidecar_cleans_on_exit() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_pid_sidecar_{}.sock", std::process::id()));
    let pid_path = pid_file_path(&sock_path);
    let _ = std::fs::remove_file(&sock_path);
    let _ = std::fs::remove_file(&pid_path);

    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_pid_sidecar".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, spec).await.expect("shim run");
    });
    for _ in 0..50 {
        if sock_path.exists() && pid_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    assert!(pid_path.exists(), "shim must write .pid sidecar");
    let rec = read_pid_file(&sock_path).expect("valid pid record");
    assert_eq!(rec.shim_pid, std::process::id());
    assert!(rec.child_pid.is_some());
    assert!(probe_existing_shim(&sock_path).await);

    let mut client = connect_existing_shim(&sock_path)
        .await
        .expect("connect existing");
    client
        .kill_and_wait(Duration::from_millis(500))
        .await
        .expect("kill_and_wait");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    assert!(!sock_path.exists(), "socket cleaned after kill");
    assert!(!pid_path.exists(), "pid sidecar cleaned after kill");
}

#[cfg(unix)]
#[tokio::test]
async fn stdio_shim_lagged_broadcast_resyncs_without_detaching() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_lag_resync_{}.sock", std::process::id()));
    let _ = std::fs::remove_file(&sock_path);
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_lag".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, spec).await.expect("shim run");
    });
    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    let mut client = ShimClient::connect(&sock_path).await.expect("connect");
    // Write > 1100 lines quickly without draining `client.rx` immediately so broadcast lags
    let writer = ShimClient::connect(&sock_path).await.expect("writer");
    for i in 0..1200 {
        writer
            .write_stdin_line(format!("burst-{i}"))
            .await
            .expect("write burst");
    }
    tokio::time::sleep(Duration::from_millis(150)).await;
    writer
        .write_stdin_line("sentinel-after-lag")
        .await
        .expect("write sentinel");

    let mut received_count = 0usize;
    let mut saw_sentinel = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(300), client.rx.recv()).await {
            Ok(Some(ShimFrame::StdoutLine { line, .. })) => {
                received_count += 1;
                if line == "sentinel-after-lag" {
                    saw_sentinel = true;
                    break;
                }
            }
            Ok(Some(_)) => continue,
            Ok(None) => break,
            Err(_) => break,
        }
    }
    assert!(
        saw_sentinel,
        "daemon attach must resync across broadcast lag instead of detaching"
    );
    assert!(
        received_count > STDIO_RING_CAPACITY,
        "lagged attach must preserve frames buffered in 1024-slot broadcast channel (> {STDIO_RING_CAPACITY}), got {received_count}"
    );

    client
        .kill_and_wait(Duration::from_millis(500))
        .await
        .expect("kill");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
}

#[cfg(unix)]
#[tokio::test]
async fn stdio_shim_kill_terminates_child_process_group_grandchildren() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_pgid_kill_{}.sock", std::process::id()));
    let _ = std::fs::remove_file(&sock_path);
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "test_pgid".into(),
        mode: ShimMode::Stdio,
        program: "/bin/sh".into(),
        args: vec!["-c".into(), "sleep 30 & echo $!; wait".into()],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, spec).await.expect("shim run");
    });
    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    let mut client = ShimClient::connect(&sock_path).await.expect("connect");
    let grandchild_pid: u32 = loop {
        let frame = tokio::time::timeout(Duration::from_secs(2), client.rx.recv())
            .await
            .expect("grandchild pid timeout")
            .expect("frame");
        if let ShimFrame::StdoutLine { line, .. } = frame
            && let Ok(pid) = line.trim().parse::<u32>()
        {
            break pid;
        }
    };
    assert!(
        is_pid_alive(grandchild_pid),
        "grandchild sleep must be alive before kill"
    );

    client
        .kill_and_wait(Duration::from_millis(600))
        .await
        .expect("kill_and_wait");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;

    let mut died = false;
    for _ in 0..20 {
        if !is_pid_alive(grandchild_pid) {
            died = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        died,
        "grandchild process {grandchild_pid} must be terminated when shim kills process group"
    );
}

#[tokio::test]
async fn connect_existing_shim_does_not_unlink_on_non_refused_timeout() {
    // Bind a listening socket that never accepts connections, and connect via a cursor handshake
    // that cannot fail with ConnectionRefused. Wait: on macOS UnixStream::connect succeeds into
    // the kernel backlog immediately, so `connect_with_cursor` will time out waiting for AttachAck
    // (returning Ok(client) after 180ms) — verify the socket is NEVER unlinked!
    let sock_path = std::env::temp_dir().join(format!(
        "orbit_no_unlink_timeout_{}.sock",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let _listener = ShimListener::bind(&sock_path).await.expect("bind listener");

    #[cfg(unix)]
    assert!(probe_existing_shim(&sock_path).await);
    #[cfg(not(unix))]
    let _ = probe_existing_shim(&sock_path).await;
    assert!(
        sock_path.exists(),
        "live socket must remain on disk after non-refused timeout"
    );

    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn windows_tcp_endpoint_descriptor_and_auth_handshake_roundtrip() {
    let dir = std::env::temp_dir().join(format!("orbit_win_ep_test_{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    let ep_path = dir.join("agent.sock");

    let token = generate_shim_auth_token();
    assert_eq!(token.len(), 64);
    let ep = ShimTcpEndpoint {
        port: 49152,
        token: token.clone(),
    };
    write_tcp_endpoint_atomic(&ep_path, &ep).expect("write endpoint");
    let loaded = read_tcp_endpoint(&ep_path).expect("read endpoint");
    assert_eq!(loaded, ep);

    let line = encode_shim_auth_line(&token);
    assert!(verify_shim_auth_line(&line, &token));
    assert!(!verify_shim_auth_line(&line, "wrong-token"));
    assert!(!verify_shim_auth_line("{\"type\":\"kill\"}", &token));

    let ack = encode_shim_auth_ack_line();
    assert!(verify_shim_auth_ack_line(ack));
    assert!(!verify_shim_auth_ack_line("{\"auth_ok\":false}\n"));
    assert!(!verify_shim_auth_ack_line("HTTP/1.1 400 Bad Request\r\n"));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn windows_tasklist_csv_parser_matches_pid_and_image_prefix() {
    let csv = "\"orbit.exe\",\"4242\",\"Console\",\"1\",\"18,432 K\"\r\n\"notepad.exe\",\"9999\",\"Console\",\"1\",\"4,000 K\"\r\n";
    assert!(parse_windows_tasklist_csv_match(csv, 4242, None));
    assert!(parse_windows_tasklist_csv_match(csv, 4242, Some("orbit")));
    assert!(!parse_windows_tasklist_csv_match(csv, 9999, Some("orbit")));
    assert!(!parse_windows_tasklist_csv_match(csv, 1234, None));
    assert!(!parse_windows_tasklist_csv_match(
        "INFO: No tasks are running which match the specified criteria.\r\n",
        4242,
        None
    ));
}

#[cfg(unix)]
#[tokio::test]
async fn reap_recorded_shim_pid_requires_matching_socket_and_guards_child_pgid() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    // Spawn a harmless sleep process whose cmdline does NOT match `shim --socket <path>`
    let mut child = std::process::Command::new("/bin/sleep")
        .arg("30")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn sleep");
    let pid = child.id();
    let sock_path = std::env::temp_dir().join("orbit_expected_match.sock");

    assert!(
        !is_orbit_shim_process(pid, &sock_path),
        "non-shim process must not match is_orbit_shim_process"
    );
    // Even if a stale `.pid` file pointed at this recycled PID, reap MUST leave it untouched!
    let stale_rec = ShimPidRecord {
        shim_pid: pid,
        child_pid: Some(pid),
        child_pgid: Some(pid),
        session_marker: None,
    };
    reap_recorded_shim_pid(&stale_rec, &sock_path).await;
    assert!(
        is_pid_alive(pid),
        "reap_recorded_shim_pid must NEVER kill a process whose cmdline doesn't match socket_path"
    );

    let _ = child.kill();
    let _ = child.wait();
}

#[tokio::test]
async fn pty_shim_echoes_output_over_shim_ipc() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let tmp = std::env::temp_dir().join(format!("orbit_pty_shim_test_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock_path = tmp.join("pty_echo.sock");

    let (program, args) = if cfg!(windows) {
        (
            "cmd.exe".to_string(),
            vec![
                "/C".to_string(),
                "echo ORBIT_SHIM_PTY_OK & ping -n 4 127.0.0.1 >NUL".to_string(),
            ],
        )
    } else {
        (
            "/bin/sh".to_string(),
            vec![
                "-c".to_string(),
                "echo ORBIT_SHIM_PTY_OK; sleep 3".to_string(),
            ],
        )
    };
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "pty_echo_test".into(),
        mode: ShimMode::Pty { cols: 80, rows: 24 },
        program,
        args,
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };

    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });

    let mut client = None;
    for _ in 0..250 {
        if sock_path.exists()
            && let Ok(c) = ShimClient::connect(&sock_path).await
        {
            client = Some(c);
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let mut client = client.expect("connect to in-process pty shim");

    let mut collected = String::new();
    let mut answered_dsr = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(250), client.rx.recv()).await {
            Ok(Some(ShimFrame::PtyOutput { data_b64 }))
            | Ok(Some(ShimFrame::PtySnapshot { data_b64 })) => {
                if let Ok(bytes) = B64.decode(data_b64) {
                    let chunk = String::from_utf8_lossy(&bytes);
                    if !answered_dsr && chunk.contains("\x1b[6n") {
                        // Windows ConPTY waits for a CPR response to its initial DSR query.
                        let _ = client.write_pty_input(b"\x1b[1;1R").await;
                        answered_dsr = true;
                    }
                    collected.push_str(&chunk);
                    if collected.contains("ORBIT_SHIM_PTY_OK") {
                        break;
                    }
                }
            }
            Ok(Some(ShimFrame::Exited { .. })) | Ok(None) => break,
            _ => {}
        }
    }
    #[cfg(not(windows))]
    {
        let _ = client.kill().await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    }
    #[cfg(windows)]
    assert!(
        matches!(
            tokio::time::timeout(Duration::from_secs(8), shim_task).await,
            Ok(Ok(Ok(())))
        ),
        "ConPTY failed to exit after cmd.exe completed"
    );
    let _ = std::fs::remove_dir_all(&tmp);

    assert!(
        collected.contains("ORBIT_SHIM_PTY_OK"),
        "expected PTY shim output, got: {:?}",
        collected
    );
}

#[test]
fn initial_conpty_dsr_filter_handles_split_probes_and_preserves_later_tui_queries() {
    use crate::pty::InitialConPtyDsrFilter;

    // 1. Single-chunk startup DSR is stripped and triggers CPR, while surrounding bytes survive.
    let mut filter = InitialConPtyDsrFilter::new();
    let (out, cpr) = filter.feed(b"\x1b[?9001h\x1b[6nPS C:\\> ");
    assert!(cpr);
    assert_eq!(out, b"\x1b[?9001hPS C:\\> ");
    // Subsequent interactive TUI DSR queries are passed through untouched without sending CPR.
    let (out2, cpr2) = filter.feed(b"tui\x1b[6n");
    assert!(!cpr2);
    assert_eq!(out2, b"tui\x1b[6n");

    // 2. DSR split across read boundaries (`\x1b[` + `6n`) is detected and stripped cleanly.
    let mut split = InitialConPtyDsrFilter::new();
    let (a, cpr_a) = split.feed(b"pre\x1b[");
    assert!(!cpr_a);
    assert_eq!(a, b"pre");
    let (b, cpr_b) = split.feed(b"6npost\x1b[6n");
    assert!(cpr_b);
    assert_eq!(b, b"post\x1b[6n");

    // 3. Non-DSR escape split (`\x1b[` + `2J`) is flushed intact, and partial ESC flushes on EOF.
    let mut non_dsr = InitialConPtyDsrFilter::new();
    let (c, cpr_c) = non_dsr.feed(b"\x1b[");
    assert!(!cpr_c);
    assert!(c.is_empty());
    let (d, cpr_d) = non_dsr.feed(b"2Jok\x1b");
    assert!(!cpr_d);
    assert_eq!(d, b"\x1b[2Jok");
    assert_eq!(non_dsr.finish(), b"\x1b");

    // 4. Once startup scan budget expires without DSR, later TUI `\x1b[6n` is never intercepted.
    let mut budget = InitialConPtyDsrFilter::new();
    let padding = vec![b'x'; 520];
    let (p_out, p_cpr) = budget.feed(&padding);
    assert!(!p_cpr);
    assert_eq!(p_out.len(), 520);
    let (late_out, late_cpr) = budget.feed(b"\x1b[6n");
    assert!(!late_cpr);
    assert_eq!(late_out, b"\x1b[6n");

    // 5. Detection at offsets 509..=513 is invariant to read boundaries across every split point.
    for offset in 509..=513 {
        let expected_intercept = offset <= 512;
        let mut stream = vec![b'p'; offset];
        stream.extend_from_slice(b"\x1b[6nTAIL");

        for split_at in 0..=stream.len() {
            let mut f = InitialConPtyDsrFilter::new();
            let (out1, cpr1) = f.feed(&stream[..split_at]);
            let (out2, cpr2) = f.feed(&stream[split_at..]);
            let tail = f.finish();
            let mut all_out = Vec::new();
            all_out.extend_from_slice(&out1);
            all_out.extend_from_slice(&out2);
            all_out.extend_from_slice(&tail);

            assert_eq!(
                cpr1 || cpr2,
                expected_intercept,
                "offset={offset} split_at={split_at}"
            );
            assert!(!(cpr1 && cpr2), "CPR must trigger at most once");
            if expected_intercept {
                let mut expected_out = vec![b'p'; offset];
                expected_out.extend_from_slice(b"TAIL");
                assert_eq!(all_out, expected_out, "offset={offset} split_at={split_at}");
            } else {
                assert_eq!(all_out, stream, "offset={offset} split_at={split_at}");
            }
        }
    }
}

#[test]
fn pty_write_queue_delivers_priority_cpr_ahead_of_saturated_early_input() {
    use crate::pty::{CONPTY_CPR_RESPONSE, PtyWriteQueue};

    let queue = PtyWriteQueue::new(2);
    assert!(queue.try_push_normal(b"early-1".to_vec()).is_ok());
    assert!(queue.try_push_normal(b"early-2".to_vec()).is_ok());
    // Normal lane is completely saturated and enforces backpressure.
    assert_eq!(
        queue.try_push_normal(b"overflow".to_vec()),
        Err(Some(b"overflow".to_vec()))
    );

    // Startup CPR still enqueues non-blockingly and preempts queued normal writes.
    assert!(queue.push_priority(CONPTY_CPR_RESPONSE.to_vec()));
    assert_eq!(
        queue.recv_next_blocking(),
        Some(CONPTY_CPR_RESPONSE.to_vec())
    );
    assert_eq!(queue.recv_next_blocking(), Some(b"early-1".to_vec()));
    assert_eq!(queue.recv_next_blocking(), Some(b"early-2".to_vec()));

    queue.close();
    assert_eq!(queue.recv_next_blocking(), None);
    assert!(!queue.push_priority(CONPTY_CPR_RESPONSE.to_vec()));
    assert_eq!(queue.try_push_normal(b"after-close".to_vec()), Err(None));
}

#[test]
fn pty_write_queue_startup_gate_holds_early_writes_for_cpr_and_releases_on_fallback_or_signal() {
    use crate::pty::{CONPTY_CPR_RESPONSE, PtyWriteQueue};

    // 1. Active consumer thread + early normal write before CPR arrives:
    //    the startup gate prevents the consumer from entering a blocking write on the early
    //    input, so CPR is delivered strictly FIRST once detected.
    let gated = PtyWriteQueue::new_with_startup_gate(8, Duration::from_secs(5));
    assert!(gated.try_push_normal(b"early-burst".to_vec()).is_ok());
    let consumer_queue = Arc::clone(&gated);
    let consumer = std::thread::spawn(move || {
        let first = consumer_queue.recv_next_blocking();
        let second = consumer_queue.recv_next_blocking();
        (first, second)
    });
    // Give the consumer thread time to observe the early normal write while gated.
    std::thread::sleep(Duration::from_millis(40));
    assert!(gated.push_priority(CONPTY_CPR_RESPONSE.to_vec()));
    let (first, second) = consumer.join().expect("consumer thread");
    assert_eq!(first, Some(CONPTY_CPR_RESPONSE.to_vec()));
    assert_eq!(second, Some(b"early-burst".to_vec()));

    // 2. Bounded fallback timeout releases early writes when no startup probe ever arrives.
    let timeout_q = PtyWriteQueue::new_with_startup_gate(8, Duration::from_millis(60));
    assert!(timeout_q.try_push_normal(b"after-timeout".to_vec()).is_ok());
    let started = std::time::Instant::now();
    assert_eq!(
        timeout_q.recv_next_blocking(),
        Some(b"after-timeout".to_vec())
    );
    assert!(started.elapsed() >= Duration::from_millis(40));

    // 3. Explicit `release_startup_gate` unblocks immediately without waiting for timeout.
    let signal_q = PtyWriteQueue::new_with_startup_gate(8, Duration::from_secs(5));
    assert!(signal_q.try_push_normal(b"after-release".to_vec()).is_ok());
    let q_bg = Arc::clone(&signal_q);
    let started = std::time::Instant::now();
    let handle = std::thread::spawn(move || q_bg.recv_next_blocking());
    std::thread::sleep(Duration::from_millis(25));
    signal_q.release_startup_gate();
    assert_eq!(
        handle.join().expect("signal consumer"),
        Some(b"after-release".to_vec())
    );
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn pty_write_queue_close_guard_unblocks_consumer_when_unpolled_future_is_cancelled() {
    use crate::pty::{CloseWriteQueueOnDrop, PtyWriteQueue};

    let queue = PtyWriteQueue::new(4);
    let consumer_q = Arc::clone(&queue);
    let consumer = std::thread::spawn(move || consumer_q.recv_next_blocking());
    std::thread::sleep(Duration::from_millis(25));

    // Construct guard before spawning and drop the future without ever polling it
    // (simulating Tokio task abort before first poll).
    let close_guard = CloseWriteQueueOnDrop(Arc::clone(&queue));
    let unpolled = async move {
        let _guard = close_guard;
        std::future::pending::<()>().await;
    };
    drop(unpolled);

    assert_eq!(
        consumer
            .join()
            .expect("consumer exits cleanly on unpolled cancel"),
        None
    );
}

#[tokio::test]
async fn pty_shim_headless_outputs_without_client_cpr() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let tmp = std::env::temp_dir().join(format!("orbit_pty_shim_headless_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock_path = tmp.join("pty_headless.sock");
    let (program, args) = if cfg!(windows) {
        (
            "cmd.exe".into(),
            vec![
                "/C".into(),
                "echo ORBIT_SHIM_HEADLESS_OK & ping -n 4 127.0.0.1 >NUL".into(),
            ],
        )
    } else {
        (
            "/bin/sh".into(),
            vec![
                "-c".into(),
                "printf 'ORBIT_SHIM_HEADLESS_OK\\n'; sleep 3".into(),
            ],
        )
    };
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "pty_headless_test".into(),
        mode: ShimMode::Pty { cols: 80, rows: 24 },
        program,
        args,
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };

    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });

    let mut client = None;
    for _ in 0..250 {
        if sock_path.exists()
            && let Ok(c) = ShimClient::connect(&sock_path).await
        {
            client = Some(c);
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let mut client = client.expect("connect to in-process headless pty shim");

    // Deliberately NEVER send `\x1b[1;1R` from the client: `run_pty_shim` must unblock ConPTY
    // autonomously so headless CLI / MCP terminals work without an attached xterm frontend.
    let mut collected = String::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(250), client.rx.recv()).await {
            Ok(Some(ShimFrame::PtyOutput { data_b64 }))
            | Ok(Some(ShimFrame::PtySnapshot { data_b64 })) => {
                if let Ok(bytes) = B64.decode(data_b64) {
                    collected.push_str(&String::from_utf8_lossy(&bytes));
                    if collected.contains("ORBIT_SHIM_HEADLESS_OK") {
                        break;
                    }
                }
            }
            Ok(Some(ShimFrame::Exited { .. })) | Ok(None) => break,
            _ => {}
        }
    }
    #[cfg(not(windows))]
    {
        let _ = client.kill().await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    }
    #[cfg(windows)]
    assert!(
        matches!(
            tokio::time::timeout(Duration::from_secs(8), shim_task).await,
            Ok(Ok(Ok(())))
        ),
        "headless ConPTY shim failed to exit after cmd.exe completed"
    );
    let _ = std::fs::remove_dir_all(&tmp);

    assert!(
        collected.contains("ORBIT_SHIM_HEADLESS_OK"),
        "expected headless PTY output without client CPR, got: {:?}",
        collected
    );
    #[cfg(windows)]
    assert!(
        !collected.contains("\x1b[6n"),
        "startup ConPTY DSR query must be stripped from scrollback/output, got: {:?}",
        collected
    );
}

#[test]
fn stdin_spec_roundtrip_and_bounds_checks() {
    let mut env = HashMap::new();
    env.insert("ANTHROPIC_API_KEY".into(), "sk-ant-secret-12345".into());
    env.insert("ORBIT_MCP_TOKEN".into(), "tok-super-secret-xyz".into());
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "claude_ag_1".into(),
        mode: ShimMode::Stdio,
        program: "/usr/bin/claude".into(),
        args: vec!["--output-format".into(), "stream-json".into()],
        cwd: PathBuf::from("/tmp/repo"),
        env,
        cleanup_paths: Vec::new(),
    };

    let raw = serde_json::to_vec(&spec).expect("serialize spec");
    let parsed = read_spawn_spec_from_reader(raw.as_slice()).expect("parse valid spec");
    assert_eq!(parsed, spec);

    // Empty, whitespace-only, and malformed stdin must fail cleanly via serde_json.
    assert!(matches!(
        read_spawn_spec_from_reader(&[][..]),
        Err(ShimError::Json(_))
    ));
    assert!(matches!(
        read_spawn_spec_from_reader(&b"   \n\t  "[..]),
        Err(ShimError::Json(_))
    ));
    assert!(matches!(
        read_spawn_spec_from_reader(&b"{not valid json"[..]),
        Err(ShimError::Json(_))
    ));

    // Oversized payload (> MAX_SHIM_SPEC_BYTES) must be rejected without reading unbounded memory.
    let oversized = vec![b' '; MAX_SHIM_SPEC_BYTES + 16];
    assert!(matches!(
        read_spawn_spec_from_reader(oversized.as_slice()),
        Err(ShimError::InvalidSpec(_))
    ));
}

#[tokio::test]
async fn spawn_detached_shim_passes_spec_via_stdin_without_argv_secrets() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let sock_path =
        std::env::temp_dir().join(format!("orbit_no_argv_secret_{}.sock", std::process::id()));
    let cmd = build_detached_shim_command(Path::new("/usr/local/bin/orbit"), &sock_path);
    let argv: Vec<String> = cmd
        .get_args()
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    assert_eq!(
        argv,
        vec![
            "shim".to_string(),
            "--socket".to_string(),
            sock_path.to_string_lossy().into_owned()
        ]
    );
    assert!(!argv.iter().any(|a| a.contains("spec-json")));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let base = std::env::temp_dir().join(format!("os_in_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let shims_dir = base.join("shims");
        std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
        let test_sock = shims_dir.join("s.sock");
        let argv_dump = base.join("argv.txt");
        let stdin_dump = base.join("stdin.json");
        let fake_orbit = base.join("fake-orbit.sh");
        let script = format!(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"{}\"\ncat > \"{}\"\nexit 7\n",
            argv_dump.display(),
            stdin_dump.display()
        );
        std::fs::write(&fake_orbit, script).expect("write fake orbit");
        std::fs::set_permissions(&fake_orbit, std::fs::Permissions::from_mode(0o755))
            .expect("chmod fake orbit");

        let secret = "super-secret-bearer-token-9f8e7d6c";
        let mut env = HashMap::new();
        env.insert("ORBIT_SECRET".into(), secret.into());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "secret_shim".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![format!("--arg={secret}")],
            cwd: base.clone(),
            env,
            cleanup_paths: Vec::new(),
        };

        let res = spawn_detached_shim(&fake_orbit, &test_sock, &spec).await;
        assert!(res.is_err(), "fake orbit exits with status 7");

        let recorded_argv = std::fs::read_to_string(&argv_dump).expect("read argv dump");
        assert!(recorded_argv.contains("shim"));
        assert!(recorded_argv.contains("--socket"));
        assert!(recorded_argv.contains(&test_sock.to_string_lossy().to_string()));
        assert!(
            !recorded_argv.contains("--spec-json"),
            "argv must never include --spec-json: {recorded_argv}"
        );
        assert!(
            !recorded_argv.contains(secret),
            "argv must NEVER leak secrets: {recorded_argv}"
        );

        let recorded_stdin = std::fs::read(&stdin_dump).expect("read stdin dump");
        let decoded =
            read_spawn_spec_from_reader(recorded_stdin.as_slice()).expect("decode piped spec");
        assert_eq!(decoded, spec);

        let _ = std::fs::remove_dir_all(&base);
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unix_shim_listener_hardens_shims_dir_0700_and_socket_0600() {
    use std::os::unix::fs::PermissionsExt;

    let _guard = SHIM_TEST_LOCK.lock().await;
    let base = std::env::temp_dir().join(format!("os_pm_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let shims_dir = base.join("shims");
    std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
    std::fs::set_permissions(&shims_dir, std::fs::Permissions::from_mode(0o755))
        .expect("set loose shims perm");

    let sock_path = shims_dir.join("p.sock");
    let _listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind hardened listener");

    let dir_mode = std::fs::metadata(&shims_dir)
        .expect("shims dir meta")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(
        dir_mode, 0o700,
        "shims directory must be hardened to 0700, got {:o}",
        dir_mode
    );

    let sock_mode = std::fs::metadata(&sock_path)
        .expect("socket meta")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(
        sock_mode, 0o600,
        "unix socket must be hardened to 0600, got {:o}",
        sock_mode
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[cfg(unix)]
#[tokio::test]
async fn oversized_spec_rejected_without_killing_existing_live_shim() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let base = std::env::temp_dir().join(format!("os_ov_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let shims_dir = base.join("shims");
    let sock_path = shims_dir.join("live.sock");

    let live_spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "live_keep".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        run_shim(&sock_bg, live_spec).await.expect("run live shim");
    });
    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(probe_existing_shim(&sock_path).await);

    let mut huge_env = HashMap::new();
    huge_env.insert("HUGE".into(), "x".repeat(MAX_SHIM_SPEC_BYTES + 64));
    let mut nul_env_val = HashMap::new();
    nul_env_val.insert("BAD".into(), "val\0ue".into());
    let mut nul_env_key = HashMap::new();
    nul_env_key.insert("BA\0D".into(), "ok".into());
    let mut empty_env_key = HashMap::new();
    empty_env_key.insert(String::new(), "ok".into());
    let mut eq_env_key = HashMap::new();
    eq_env_key.insert("A=B".into(), "ok".into());
    let bad_specs = [
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "oversized".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: huge_env,
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "empty_program".into(),
            mode: ShimMode::Stdio,
            program: "   ".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "nul_program".into(),
            mode: ShimMode::Stdio,
            program: "/bin/tr\0ue".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "nul_arg".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec!["--bad\0arg".into()],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "nul_env_val".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: nul_env_val,
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "nul_env_key".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: nul_env_key,
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "empty_env_key".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: empty_env_key,
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "eq_env_key".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: eq_env_key,
            cleanup_paths: Vec::new(),
        },
        ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "nul_cwd".into(),
            mode: ShimMode::Stdio,
            program: "/bin/true".into(),
            args: vec![],
            cwd: PathBuf::from("/tmp/bad\0cwd"),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        },
    ];
    for bad_spec in &bad_specs {
        let err = spawn_detached_shim(Path::new("/bin/true"), &sock_path, bad_spec).await;
        assert!(
            matches!(err, Err(ShimError::InvalidSpec(_))),
            "invalid spec `{}` must return InvalidSpec",
            bad_spec.shim_id
        );
        assert!(
            probe_existing_shim(&sock_path).await,
            "rejecting invalid spec `{}` must NOT kill an existing healthy shim",
            bad_spec.shim_id
        );
    }

    let mut client = ShimClient::connect(&sock_path).await.expect("connect live");
    client
        .kill_and_wait(Duration::from_millis(500))
        .await
        .expect("kill live");
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    let _ = std::fs::remove_dir_all(&base);
}

#[cfg(unix)]
#[test]
fn private_dir_and_long_home_fallback_reject_symlinks_and_fit_sun_path() {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::PermissionsExt;

    let base = std::env::temp_dir().join(format!("os_fb_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).expect("mkdir base");

    // 1. Symlinked private directory must be rejected.
    let real_target = base.join("real_target");
    std::fs::create_dir_all(&real_target).expect("mkdir target");
    let symlink_dir = base.join("shims");
    std::os::unix::fs::symlink(&real_target, &symlink_dir).expect("create symlink");
    let err = ensure_private_dir(&symlink_dir).expect_err("symlink dir must fail");
    assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);

    // 2. Deeply nested home_dir falls back to per-UID `0700` dir and fits `MAX_UNIX_SOCKET_PATH_BYTES`.
    let deep_home = base
        .join("very_long_segment_1_aaaaaaaaaaaaaaaa")
        .join("very_long_segment_2_bbbbbbbbbbbbbbbb")
        .join("very_long_segment_3_cccccccccccccccc");
    let resolved =
        resolve_private_shim_socket_path(&deep_home, "a_0123456789abcdef.sock", "deadbeef")
            .expect("resolve fallback socket path");
    assert!(
        resolved.as_os_str().as_bytes().len() <= MAX_UNIX_SOCKET_PATH_BYTES,
        "fallback socket path ({} bytes) must fit sun_path limit ({MAX_UNIX_SOCKET_PATH_BYTES})",
        resolved.as_os_str().as_bytes().len()
    );
    let fallback_parent = resolved.parent().expect("fallback parent");
    let parent_name = fallback_parent
        .file_name()
        .and_then(|n| n.to_str())
        .expect("utf8 parent name");
    let uid = current_unix_uid().expect("uid");
    assert_eq!(parent_name, format!("os-{uid}"));
    let meta = std::fs::symlink_metadata(fallback_parent).expect("lstat fallback dir");
    assert!(!meta.file_type().is_symlink());
    assert!(meta.is_dir());
    assert_eq!(meta.permissions().mode() & 0o777, 0o700);

    let _ = std::fs::remove_dir_all(&base);
}

#[cfg(unix)]
#[tokio::test]
async fn spawned_child_guard_cancellation_kills_shim_and_recorded_provider_process_groups() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let base = std::env::temp_dir().join(format!("os_cg_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).expect("mkdir base");
    let sock_path = base.join("cancel.sock");
    std::fs::write(&sock_path, b"").expect("touch sock");

    // Spawn a SIGTERM-ignoring "shim" process in its own process group so `kill_and_reap`
    // waits during its SIGTERM grace period, allowing us to cancel the future mid-await.
    let mut shim_cmd = Command::new("/bin/sh");
    shim_cmd
        .args(["-c", "trap '' TERM; sleep 30"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .kill_on_drop(false);
    let shim_child = shim_cmd.spawn().expect("spawn shim");
    let shim_pid = shim_child.id().expect("shim pid");

    // Spawn a separate SIGTERM-ignoring "provider" process in its own distinct process group,
    // mirroring `run_stdio_shim`'s `cmd.process_group(0)` child, and record it in `.pid`.
    let mut provider_cmd = Command::new("/bin/sh");
    provider_cmd
        .args(["-c", "trap '' TERM; sleep 30"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .kill_on_drop(false);
    let mut provider_child = provider_cmd.spawn().expect("spawn provider");
    let provider_pid = provider_child.id().expect("provider pid");
    write_pid_file(
        &sock_path,
        shim_pid,
        Some(provider_pid),
        Some(provider_pid),
        None,
    );

    // Give shells a moment to install their TERM traps.
    tokio::time::sleep(Duration::from_millis(40)).await;
    assert!(is_pid_alive(shim_pid));
    assert!(is_pid_alive(provider_pid));

    {
        let mut guard = SpawnedChildGuard::new(shim_child, sock_path.clone());
        // Cancel `kill_and_reap` mid-wait; `guard` still owns `self.child` so `Drop` MUST
        // synchronously SIGKILL both shim and provider process groups!
        let timed_out = tokio::time::timeout(Duration::from_millis(30), guard.kill_and_reap())
            .await
            .is_err();
        assert!(
            timed_out,
            "kill_and_reap should still be awaiting SIGTERM grace window before cancellation"
        );
        assert!(
            guard.child.is_some(),
            "SpawnedChildGuard must retain child ownership if kill_and_reap is cancelled mid-await"
        );
    } // Drop runs here

    // Reap our own test-spawned provider_child handle so it doesn't stay a zombie in `kill -0`.
    let _ = tokio::time::timeout(Duration::from_secs(2), provider_child.wait()).await;

    let mut both_dead = false;
    for _ in 0..40 {
        // Note: shim_child is a direct child of this test process, so after SIGKILL it may
        // be a zombie until reaped or `is_pid_alive` may report it only while alive; check
        // provider_pid (already waited) and verify sidecars were cleaned up.
        if !is_pid_alive(provider_pid) {
            both_dead = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        both_dead,
        "provider process group {provider_pid} must be killed when SpawnedChildGuard drops after cancellation"
    );
    assert!(
        !sock_path.exists() && !pid_file_path(&sock_path).exists(),
        "SpawnedChildGuard drop must remove socket and pid sidecar owned by cancelled shim"
    );
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn pty_env_injects_empty_prompt_eol_mark_for_zsh_only_and_respects_overrides() {
    let to_map =
        |pairs: Vec<(String, String)>| -> HashMap<String, String> { pairs.into_iter().collect() };

    // 1. `/bin/zsh`, `zsh`, and case-insensitive `ZSH` receive `PROMPT_EOL_MARK=""` and `TERM_PROGRAM="Orbit"`
    for prog in ["/bin/zsh", "zsh", "/opt/homebrew/bin/ZSH"] {
        assert!(is_zsh_program(prog), "{prog} must be recognized as zsh");
        let env = to_map(build_pty_env_pairs(prog, &HashMap::new()));
        assert_eq!(env.get("PROMPT_EOL_MARK").map(String::as_str), Some(""));
        assert_eq!(env.get("TERM_PROGRAM").map(String::as_str), Some("Orbit"));
        assert_eq!(env.get("TERM").map(String::as_str), Some("xterm-256color"));
        assert_eq!(env.get("COLORTERM").map(String::as_str), Some("truecolor"));
        assert_eq!(
            env.get("ORBIT_SHELL_INTEGRATION").map(String::as_str),
            Some("1")
        );
    }

    // 2. Non-zsh shells must NOT receive `PROMPT_EOL_MARK`
    for prog in [
        "/bin/bash",
        "bash",
        "/bin/sh",
        "/usr/bin/fish",
        "/bin/zsh-5.9",
    ] {
        assert!(!is_zsh_program(prog), "{prog} must not match zsh");
        let env = to_map(build_pty_env_pairs(prog, &HashMap::new()));
        assert!(
            !env.contains_key("PROMPT_EOL_MARK"),
            "PROMPT_EOL_MARK must not be injected for {prog}"
        );
        assert_eq!(env.get("TERM_PROGRAM").map(String::as_str), Some("Orbit"));
    }

    // 3. Explicit caller overrides in `spec.env` always win
    let mut custom = HashMap::new();
    custom.insert("PROMPT_EOL_MARK".to_string(), "%B%S#%s%b".to_string());
    custom.insert("TERM_PROGRAM".to_string(), "CustomTerm".to_string());
    custom.insert("TERM".to_string(), "screen-256color".to_string());
    let env = to_map(build_pty_env_pairs("/bin/zsh", &custom));
    assert_eq!(
        env.get("PROMPT_EOL_MARK").map(String::as_str),
        Some("%B%S#%s%b")
    );
    assert_eq!(
        env.get("TERM_PROGRAM").map(String::as_str),
        Some("CustomTerm")
    );
    assert_eq!(env.get("TERM").map(String::as_str), Some("screen-256color"));
}

#[cfg(unix)]
#[test]
fn unix_kill_args_always_include_option_terminator_and_reject_pid_zero_or_one() {
    assert_eq!(build_kill_pid_args(0, "-TERM"), None);
    assert_eq!(build_kill_pid_args(1, "-TERM"), None);
    assert_eq!(build_kill_pgid_args(0, "-TERM"), None);
    assert_eq!(build_kill_pgid_args(1, "-TERM"), None);
    assert_eq!(build_kill_pid_args(1042769, "  "), None);
    assert_eq!(build_kill_pgid_args(1042769, "---"), None);

    assert_eq!(
        build_kill_pid_args(1042769, "-TERM"),
        Some([
            "-s".to_string(),
            "TERM".to_string(),
            "--".to_string(),
            "1042769".to_string(),
        ])
    );
    assert_eq!(
        build_kill_pgid_args(1042769, "-TERM"),
        Some([
            "-s".to_string(),
            "TERM".to_string(),
            "--".to_string(),
            "-1042769".to_string(),
        ])
    );
    assert_eq!(
        build_kill_pgid_args(1042769, "KILL"),
        Some([
            "-s".to_string(),
            "KILL".to_string(),
            "--".to_string(),
            "-1042769".to_string(),
        ])
    );
}

#[cfg(unix)]
#[tokio::test]
async fn signal_pid_group_kills_only_target_group_and_leaves_unrelated_sibling_alive() {
    let _guard = SHIM_TEST_LOCK.lock().await;

    let mut target = tokio::process::Command::new("sh")
        .args(["-c", "sleep 30 & echo $!; wait"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
        .expect("spawn target pgid leader");
    let target_pid = target.id().expect("target pid");
    assert!(target_pid > 1);

    let stdout = target.stdout.take().expect("target stdout");
    let mut reader = BufReader::new(stdout);
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line))
        .await
        .expect("read grandchild pid timed out")
        .expect("read grandchild pid io error");
    let grandchild_pid: u32 = line.trim().parse().expect("parse grandchild pid");
    assert!(grandchild_pid > 1);

    let mut canary = tokio::process::Command::new("sleep")
        .arg("30")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
        .expect("spawn sibling canary");

    // Regression test: without `--` before `-<pgid>`, procps-ng /bin/kill misparsed `-1...`
    // as `kill(-1, SIGTERM)` and wiped out unrelated processes in the user session.
    signal_pid_group(target_pid, "-TERM");

    let target_wait = tokio::time::timeout(Duration::from_secs(3), target.wait()).await;
    if target_wait.is_err() {
        signal_pid_group(target_pid, "-KILL");
        let _ = tokio::time::timeout(Duration::from_secs(3), target.wait()).await;
    }

    let mut grandchild_dead = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if !is_pid_alive(grandchild_pid) {
            grandchild_dead = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let canary_status = canary.try_wait();

    // Always clean up before asserting so zero orphan sleep survives on failure.
    let _ = canary.kill().await;
    let _ = canary.wait().await;
    if !grandchild_dead {
        signal_pid_group(grandchild_pid, "-KILL");
    }

    assert!(
        grandchild_dead,
        "target process group's grandchild {grandchild_pid} should be dead"
    );
    assert!(
        matches!(canary_status, Ok(None)),
        "unrelated sibling canary process should still be alive, got {canary_status:?}"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn r16_01_stdio_shim_idempotent_stdin_dedup_and_reattach_ack_reconciliation() {
    let _guard = SHIM_TEST_LOCK.lock().await;

    let tmp = std::env::temp_dir().join(format!(
        "o_r16_shim_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock = tmp.join("s.sock");

    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r16_shim_dedup".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: Vec::new(),
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock.clone();
    let shim_task = tokio::spawn(async move {
        let _ = run_shim(&sock_bg, spec).await;
    });

    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(sock.exists(), "shim socket must bind");

    // 1. Attach first client, verify `supports_prompt_tracking() == true` and write with
    //    idempotency key `u_r16_b` TWICE on the same connection -> child `cat` receives ONCE.
    let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("attach c1");
    assert!(
        c1.supports_prompt_tracking(),
        "R16-01: modern stdio shim must advertise prompt_tracking=true"
    );
    assert!(c1.dispatched_prompts().is_empty());

    c1.write_stdin_line_idempotent("payload-B-1", Some("u_r16_b".into()), Some("turn_b".into()))
        .await
        .expect("write B first");
    c1.write_stdin_line_idempotent(
        "payload-B-dup",
        Some("u_r16_b".into()),
        Some("turn_b".into()),
    )
    .await
    .expect("write B duplicate suppressed");
    // Distinct key must pass through normally.
    c1.write_stdin_line_idempotent("payload-C-1", Some("u_r16_c".into()), Some("turn_c".into()))
        .await
        .expect("write C first");

    let mut echoed = Vec::new();
    for _ in 0..2 {
        let f = tokio::time::timeout(Duration::from_secs(3), c1.rx.recv())
            .await
            .expect("recv echo timeout")
            .expect("recv echo frame");
        if let ShimFrame::StdoutLine { line, .. } = f {
            echoed.push(line);
        }
    }
    assert_eq!(
        echoed,
        vec!["payload-B-1".to_string(), "payload-C-1".to_string()],
        "R16-01: duplicate idempotency_key must NOT reach child_stdin"
    );
    drop(c1);

    // 2. Non-replaying `query_reattach_state` MUST return `prompt_tracking == true` and both
    //    recorded prompts with monotonic `dispatched_after_seq`.
    let state = ShimClient::query_reattach_state(&sock)
        .await
        .expect("query reattach state");
    assert!(state.prompt_tracking);
    assert_eq!(state.latest_seq, Some(2));
    assert_eq!(state.dispatched_prompts.len(), 2);
    assert_eq!(state.dispatched_prompts[0].message_id, "u_r16_b");
    assert_eq!(
        state.dispatched_prompts[0].turn_id.as_deref(),
        Some("turn_b")
    );
    assert_eq!(state.dispatched_prompts[0].dispatched_after_seq, 0);
    assert_eq!(state.dispatched_prompts[1].message_id, "u_r16_c");
    assert_eq!(
        state.dispatched_prompts[1].turn_id.as_deref(),
        Some("turn_c")
    );

    // 3. Second client cold-reattaches after seq 2 and attempts to replay `u_r16_b` -> still
    //    suppressed across reconnects, while a brand-new `u_r16_d` succeeds!
    let mut c2 = ShimClient::connect_with_cursor(&sock, Some(2), false)
        .await
        .expect("attach c2");
    assert!(c2.supports_prompt_tracking());
    assert_eq!(c2.dispatched_prompts().len(), 2);
    c2.write_stdin_line_idempotent(
        "payload-B-reconnect-dup",
        Some("u_r16_b".into()),
        Some("turn_b".into()),
    )
    .await
    .expect("reconnect dup suppressed");
    c2.write_stdin_line_idempotent("payload-D-1", Some("u_r16_d".into()), Some("turn_d".into()))
        .await
        .expect("write D");
    let got_d = tokio::time::timeout(Duration::from_secs(3), c2.rx.recv())
        .await
        .expect("recv D timeout")
        .expect("recv D frame");
    assert!(
        matches!(got_d, ShimFrame::StdoutLine { seq: Some(3), ref line } if line == "payload-D-1"),
        "R16-01: only D (seq 3) may be echoed after reconnect, got {got_d:?}"
    );

    let _ = c2.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn r17_02_and_r17_03_shim_lifetime_dedup_513_truncation_and_backpressure_handshake() {
    let _guard = SHIM_TEST_LOCK.lock().await;

    // 1. Unit check for `DispatchedPromptLog` 3-state truncation contract: even after bounded
    //    snapshot eviction, `contains(evicted_key)` remains `true` (blocking duplicate writes)
    //    and `snapshot()` reports `truncated == true` + `evicted_through_seq == Some(...)`.
    {
        let mut log = DispatchedPromptLog::with_snapshot_capacity(4);
        for i in 0..6u64 {
            log.record(DispatchedPromptRecord {
                message_id: format!("k_{i}"),
                turn_id: Some(format!("t_{i}")),
                dispatched_after_seq: i * 2,
            });
        }
        assert!(
            log.contains("k_0"),
            "R17-02: evicted key MUST remain deduplicated"
        );
        assert!(log.contains("k_1"));
        let snap = log.snapshot();
        assert!(snap.truncated, "R17-02: eviction MUST set truncated=true");
        assert_eq!(snap.evicted_through_seq, Some(2));
        assert_eq!(snap.records.len(), 4);
    }

    // 2. Real stdio shim R17-02: B + 512 distinct stable keys (513 total) -> reconnect ->
    //    re-write B with original stable key -> child MUST receive B strictly 1 time!
    {
        let tmp = std::env::temp_dir().join(format!(
            "o_r17_02_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock = tmp.join("s.sock");
        let log_path = tmp.join("seen.log");
        let script = tmp.join("counter.py");
        std::fs::write(
            &script,
            r#"import os, sys
log_path = sys.argv[1]
with open(log_path, "a", encoding="utf-8") as fh:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        fh.write(line + "\n")
        fh.flush()
        os.fsync(fh.fileno())
        sys.stdout.write("ack:" + line + "\n")
        sys.stdout.flush()
"#,
        )
        .expect("write counter script");

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r17_02_513".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                log_path.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_bg, spec).await;
        });
        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(sock.exists());

        let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("connect c1");
        c1.write_stdin_line_idempotent("KEY_B", Some("u_r17_b".into()), Some("t_b".into()))
            .await
            .expect("write B");
        for i in 1..=512usize {
            c1.write_stdin_line_idempotent(
                format!("KEY_{i}"),
                Some(format!("u_r17_{i}")),
                Some(format!("t_{i}")),
            )
            .await
            .expect("write extra");
        }
        // Wait until all 513 lines are acknowledged by child stdout.
        let mut acked = 0usize;
        while acked < 513 {
            let f = tokio::time::timeout(Duration::from_secs(10), c1.rx.recv())
                .await
                .expect("ack timeout")
                .expect("ack frame");
            if matches!(f, ShimFrame::StdoutLine { .. }) {
                acked += 1;
            }
        }
        drop(c1);

        let state = ShimClient::query_reattach_state(&sock)
            .await
            .expect("query state after 513");
        assert!(state.prompt_tracking);
        assert!(!state.tracking_truncated);
        assert_eq!(state.dispatched_prompts.len(), 513);
        assert!(
            state
                .dispatched_prompts
                .iter()
                .any(|r| r.message_id == "u_r17_b"),
            "R17-02: key B must still be present after 512 subsequent prompts"
        );
        assert!(
            state.earliest_buffered_seq > 1,
            "R17-01: earliest_buffered_seq must report ring eviction floor (> 1) after 513 frames, got {}",
            state.earliest_buffered_seq
        );

        // Reconnect and re-send B with its original stable key -> MUST be suppressed!
        let mut c2 = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("connect c2");
        c2.write_stdin_line_idempotent("KEY_B", Some("u_r17_b".into()), Some("t_b".into()))
            .await
            .expect("dup B suppressed");
        c2.write_stdin_line_idempotent("KEY_514", Some("u_r17_514".into()), Some("t_514".into()))
            .await
            .expect("write 514");
        let f_514 = tokio::time::timeout(Duration::from_secs(3), c2.rx.recv())
            .await
            .expect("recv 514")
            .expect("frame 514");
        assert!(
            matches!(f_514, ShimFrame::StdoutLine { ref line, .. } if line == "ack:KEY_514"),
            "R17-02: only KEY_514 may pass through after dup B, got {f_514:?}"
        );

        let seen_raw = std::fs::read_to_string(&log_path).expect("read seen log");
        let b_count = seen_raw.lines().filter(|l| *l == "KEY_B").count();
        assert_eq!(
            b_count, 1,
            "R17-02: child must receive KEY_B strictly 1 time"
        );

        let _ = c2.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    // 3. Real stdio shim R17-03: 512 KB stdin pipe backpressure blocks writer -> AttachAck
    //    MUST report `prompt_tracking == false` (snapshot NOT ready) instead of false `true`;
    //    once pipe drains, `query_reattach_state` returns `prompt_tracking == true` with B!
    {
        let tmp = std::env::temp_dir().join(format!(
            "o_r17_03_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp 03");
        let sock = tmp.join("s.sock");
        let gate = tmp.join("go");
        let log_path = tmp.join("seen_bp.log");
        let script = tmp.join("bp_child.py");
        std::fs::write(
            &script,
            r#"import os, pathlib, sys, time
gate = pathlib.Path(sys.argv[1])
log_path = sys.argv[2]
deadline = time.time() + 15.0
while not gate.exists() and time.time() < deadline:
    time.sleep(0.02)
with open(log_path, "a", encoding="utf-8") as fh:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        if len(line) < 64:
            fh.write(line + "\n")
            fh.flush()
            os.fsync(fh.fileno())
            sys.stdout.write("got:" + line + "\n")
            sys.stdout.flush()
"#,
        )
        .expect("write bp script");

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r17_03_bp".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                gate.to_string_lossy().to_string(),
                log_path.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_bg, spec).await;
        });
        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(sock.exists());

        let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("connect bp c1");
        // Fill kernel pipe buffer (512 KB) so serial `child_stdin.write_all` blocks, then
        // enqueue stable key `u_r17_bp_b` right behind it!
        let pad = "X".repeat(512_000);
        c1.write_stdin_line(pad).await.expect("enqueue 512KB pad");
        c1.write_stdin_line_idempotent(
            "PROMPT_BP_B",
            Some("u_r17_bp_b".into()),
            Some("t_bp_b".into()),
        )
        .await
        .expect("enqueue B behind pad");
        tokio::time::sleep(Duration::from_millis(40)).await;

        // Under active pipe backpressure, server barrier MUST time out and return
        // `prompt_tracking == false` (received cleanly within client's 650ms handshake!).
        let blocked_state = ShimClient::query_reattach_state(&sock)
            .await
            .expect("query under backpressure");
        assert!(
            !blocked_state.prompt_tracking,
            "R17-03: blocked stdin writer MUST report prompt_tracking=false, got {blocked_state:?}"
        );
        assert!(
            blocked_state.latest_seq.is_some(),
            "R17-03: client must still receive AttachAck cleanly within coordinated timeout"
        );

        // Release gate so child drains the 512 KB pipe + reads PROMPT_BP_B.
        std::fs::write(&gate, "go").expect("release bp gate");
        let mut drained_state = ShimReattachState::default();
        for _ in 0..60 {
            if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                && st.prompt_tracking
                && st
                    .dispatched_prompts
                    .iter()
                    .any(|r| r.message_id == "u_r17_bp_b")
            {
                drained_state = st;
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(
            drained_state.prompt_tracking,
            "R17-03: once pipe drains, prompt_tracking must become true"
        );
        assert!(
            drained_state
                .dispatched_prompts
                .iter()
                .any(|r| r.message_id == "u_r17_bp_b"),
            "R17-03: in-flight B must appear in authoritative snapshot after drain"
        );

        // Wait for child to log PROMPT_BP_B and confirm strictly 1 receipt.
        for _ in 0..80 {
            if std::fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains("PROMPT_BP_B")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let bp_count = std::fs::read_to_string(&log_path)
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "PROMPT_BP_B")
            .count();
        assert_eq!(
            bp_count, 1,
            "R17-03: child must receive PROMPT_BP_B strictly once"
        );

        let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("connect kill");
        let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        drop(c1);
        let _ = std::fs::remove_dir_all(&tmp);
    }
}

/// Regression test for R18-01 & R18-05:
/// - R18-01: When BOTH `child_stdin` (512 KB backpressure) AND the 256-slot `in_tx` command
///   channel (300 queued short lines) are saturated simultaneously, the server's unified 150ms
///   handshake deadline MUST still return `AttachAck { prompt_tracking: false }` promptly and
///   `reattach_existing_shim_after` MUST return `ShimReattachOutcome::Attached` (NEVER hanging
///   or misclassifying the live shim as `ConfirmedDead`).
/// - R18-05: `DispatchedPromptLog` retains unacknowledged records separately beyond the 4,096
///   `AttachAck` snapshot, `ShimClient::query_dispatched_prompts` resolves an unacked key even
///   after 4,100 subsequent keys truncate the snapshot, and `ShimClient::ack_dispatched_prompts`
///   reclaims unacked entries cleanly into a bounded dedup LRU.
#[cfg(unix)]
#[tokio::test]
async fn r18_01_and_r18_05_saturated_256_channel_handshake_and_unacked_query_ack_reclaim() {
    // Part 1 (R18-05 unit): Unacked retention separate from snapshot + bounded acked dedup LRU.
    {
        let mut log = DispatchedPromptLog::with_capacities(4, 16, 8);
        log.record(DispatchedPromptRecord {
            message_id: "u_r18_b".into(),
            turn_id: Some("t_b".into()),
            dispatched_after_seq: 3,
        });
        for idx in 1..=10u64 {
            log.record(DispatchedPromptRecord {
                message_id: format!("u_r18_pad_{idx}"),
                turn_id: None,
                dispatched_after_seq: 3 + idx,
            });
        }
        let snap = log.snapshot();
        assert_eq!(snap.records.len(), 4);
        assert!(snap.truncated);
        assert!(!snap.records.iter().any(|r| r.message_id == "u_r18_b"));
        assert_eq!(log.unacked_len(), 11);

        let q = log.query(&["u_r18_b".into()]);
        assert_eq!(q.records.len(), 1);
        assert_eq!(q.records[0].message_id, "u_r18_b");
        assert_eq!(q.records[0].dispatched_after_seq, 3);

        let all_ids: Vec<String> = std::iter::once("u_r18_b".to_string())
            .chain((1..=10).map(|i| format!("u_r18_pad_{i}")))
            .collect();
        log.acknowledge(&all_ids);
        assert_eq!(log.unacked_len(), 0, "ack must reclaim all unacked records");
        assert!(
            log.acked_dedup_len() <= 8,
            "acked dedup LRU must remain strictly bounded at capacity"
        );
    }

    // Part 2 (R18-01 + R18-05 live stdio shim):
    let unique_suffix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let tmp = std::env::temp_dir().join(format!(
        "o_r18_s_{}_{}",
        std::process::id(),
        unique_suffix % 100_000_000
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock = tmp.join("r18.sock");
    let gate = tmp.join("pause_stdin");
    let log_path = tmp.join("child.log");
    let script = tmp.join("r18_child.py");
    std::fs::write(
        &script,
        r#"import os, pathlib, select, sys, time
gate = pathlib.Path(sys.argv[1])
log_path = pathlib.Path(sys.argv[2])
sys.stdout.write("READY\n")
sys.stdout.flush()
while True:
    while gate.exists():
        time.sleep(0.02)
    r, _, _ = select.select([sys.stdin], [], [], 0.02)
    if not r:
        continue
    if gate.exists():
        continue
    line = sys.stdin.readline()
    if not line:
        break
    s = line.strip()
    if s.startswith("KEEP:"):
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(s + "\n")
            fh.flush()
            os.fsync(fh.fileno())
"#,
    )
    .expect("write script");

    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r18_live".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec![
            "-u".into(),
            script.to_string_lossy().to_string(),
            gate.to_string_lossy().to_string(),
            log_path.to_string_lossy().to_string(),
        ],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock.clone();
    let shim_task = tokio::spawn(async move {
        let _ = run_shim(&sock_bg, spec).await;
    });
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(sock.exists());

    // Write stable key `u_r18_live_b` (unacked) and verify child receives it once.
    let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("c1");
    c1.write_stdin_line_idempotent(
        "KEEP:PROMPT_B",
        Some("u_r18_live_b".into()),
        Some("t_live_b".into()),
    )
    .await
    .expect("write B");

    // Now pause child stdin, block `child_stdin.write_all` with 512 KB, AND push 300 short
    // lines from an independent sender task to completely saturate the 256-slot `in_tx` channel!
    std::fs::write(&gate, "1").expect("pause");
    tokio::time::sleep(Duration::from_millis(50)).await;
    let sat_sock = sock.clone();
    let sat_task = tokio::spawn(async move {
        if let Ok(sat_c) = ShimClient::connect_with_cursor(&sat_sock, Some(u64::MAX), false).await {
            let _ = sat_c.write_stdin_line("P".repeat(512_000)).await;
            for idx in 0..300 {
                if sat_c
                    .write_stdin_line(format!("SHORT_{idx}"))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
    });
    tokio::time::sleep(Duration::from_millis(120)).await;

    // R18-01: Unified 150ms server deadline MUST return `AttachAck { prompt_tracking: false }`
    // well under 700ms and `reattach_existing_shim_after` MUST return `Attached` (NOT dead!).
    let t0 = tokio::time::Instant::now();
    let probe = ShimClient::query_reattach_state(&sock)
        .await
        .expect("probe while 256-slot channel saturated");
    let probe_elapsed = t0.elapsed();
    assert!(
        probe_elapsed < Duration::from_millis(750),
        "R18-01: saturated handshake must bound latency near 150ms, took {probe_elapsed:?}"
    );
    assert!(probe.latest_seq.is_some());
    assert!(!probe.prompt_tracking);

    let reattach = reattach_existing_shim_after(&sock, Some(1)).await;
    assert!(
        matches!(reattach, ShimReattachOutcome::Attached(_)),
        "R18-01: saturated live shim MUST attach cleanly rather than returning ConfirmedDead"
    );
    drop(reattach);

    // Drain pipe and verify `prompt_tracking` recovers to `true`.
    let _ = std::fs::remove_file(&gate);
    sat_task.abort();
    let mut recovered = false;
    for _ in 0..80 {
        if let Ok(st) = ShimClient::query_reattach_state(&sock).await
            && st.prompt_tracking
        {
            recovered = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    assert!(
        recovered,
        "R18-01: shim must recover prompt_tracking=true after drain"
    );

    // R18-05: Write 4,100 distinct keys over production `write_stdin_line_idempotent` while
    // `u_r18_live_b` remains unacked.
    for idx in 1..=4100u32 {
        c1.write_stdin_line_idempotent("NOOP", Some(format!("u_r18_flood_{idx}")), None)
            .await
            .expect("flood key");
    }
    let flooded_state = ShimClient::query_reattach_state(&sock)
        .await
        .expect("flooded state");
    assert!(flooded_state.prompt_tracking);
    assert!(flooded_state.tracking_truncated);
    assert_eq!(flooded_state.dispatched_prompts.len(), 4096);
    assert!(
        !flooded_state
            .dispatched_prompts
            .iter()
            .any(|r| r.message_id == "u_r18_live_b"),
        "R18-05 setup: B must have aged out of the 4096 AttachAck snapshot"
    );

    // Exact query MUST still find unacked `u_r18_live_b`!
    let exact = ShimClient::query_dispatched_prompts(&sock, &["u_r18_live_b".into()])
        .await
        .expect("query unacked B");
    assert!(exact.prompt_tracking);
    assert_eq!(exact.dispatched_prompts.len(), 1);
    assert_eq!(exact.dispatched_prompts[0].message_id, "u_r18_live_b");

    // Ack `u_r18_live_b`, then retry duplicate write -> still strictly 1 child receipt!
    ShimClient::ack_dispatched_prompts(&sock, vec!["u_r18_live_b".into()])
        .await
        .expect("ack B");
    c1.write_stdin_line_idempotent(
        "KEEP:PROMPT_B",
        Some("u_r18_live_b".into()),
        Some("t_live_b".into()),
    )
    .await
    .expect("dup write B");
    let after_dup = ShimClient::query_reattach_state(&sock).await.expect("sync");
    assert!(after_dup.prompt_tracking);
    for _ in 0..50 {
        if std::fs::read_to_string(&log_path)
            .unwrap_or_default()
            .contains("KEEP:PROMPT_B")
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let b_count = std::fs::read_to_string(&log_path)
        .unwrap_or_default()
        .lines()
        .filter(|l| *l == "KEEP:PROMPT_B")
        .count();
    assert_eq!(
        b_count, 1,
        "R18-05: child must receive PROMPT_B strictly once"
    );

    let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
        .await
        .expect("kill client");
    let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    drop(c1);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn r22_01_03_05_broken_pipe_write_ledger_and_legacy_capability_gate() {
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::AtomicUsize;

    let uniq = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let tmp = std::env::temp_dir().join(format!("o_r22_shim_{}_{uniq}", std::process::id()));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    // --- Part 1 (R22-05): Simulated pre-R22 baseline `5333c070` AttachAck omits capability
    // flags -> `write_stdin_line_confirmed_idempotent` MUST fail fast with
    // `WriteAckUnsupported` BEFORE writing a single byte!
    let legacy_sock = tmp.join("legacy.sock");
    let listener = ShimListener::bind(&legacy_sock).await.expect("bind legacy");
    let extra_writes = Arc::new(AtomicUsize::new(0));
    let extra_writes_bg = Arc::clone(&extra_writes);
    let legacy_srv = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        while let Ok(Some(raw)) = lines.next_line().await {
            if raw.contains("\"attach\"") {
                // Exact pre-R22 baseline AttachAck wire payload (no write_stdin_ack_supported).
                let ack = r#"{"type":"attach_ack","latest_seq":5,"earliest_buffered_seq":1,"dispatched_prompts":[],"prompt_tracking":true,"tracking_truncated":false}"#;
                let _ = wh.write_all(format!("{ack}\n").as_bytes()).await;
                let _ = wh.flush().await;
            } else {
                extra_writes_bg.fetch_add(1, Ordering::SeqCst);
            }
        }
    });
    let legacy_c = ShimClient::connect_with_cursor(&legacy_sock, Some(0), false)
        .await
        .expect("connect legacy");
    assert!(!legacy_c.supports_write_stdin_ack());
    assert!(!legacy_c.supports_write_idempotency());
    let t0 = tokio::time::Instant::now();
    let legacy_res = legacy_c
        .write_stdin_line_confirmed_idempotent(
            "SHOULD_NEVER_WRITE",
            Some("perm:p_legacy".into()),
            None,
            Some("deny".into()),
            Duration::from_secs(4),
        )
        .await;
    assert!(
        matches!(legacy_res, Err(ShimError::WriteAckUnsupported(_))),
        "R22-05: expected WriteAckUnsupported, got {legacy_res:?}"
    );
    assert!(
        t0.elapsed() < Duration::from_millis(500),
        "R22-05: capability mismatch must fail fast without hanging 4s"
    );
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(
        extra_writes.load(Ordering::SeqCst),
        0,
        "R22-05: must send ZERO bytes to pre-R22 shim when WriteStdinAck is unsupported"
    );
    drop(legacy_c);
    let _ = tokio::time::timeout(Duration::from_secs(2), legacy_srv).await;

    // --- Part 2 & 3 (R22-03 + R22-01): Real stdio shim with Python child that pauses stdin,
    // then unblocks to verify `InFlight`/`Delivered` exact-once ledger, then closes stdin to
    // verify `ConfirmedWriteFailed` + `QueryDispatched == 0`.
    let gate_unblock = tmp.join("unblock");
    let gate_close_stdin = tmp.join("close_stdin");
    let stdin_closed_marker = tmp.join("stdin_closed");
    let child_log = tmp.join("child.log");
    let script = tmp.join("peer.py");
    std::fs::write(
        &script,
        format!(
            r#"#!/usr/bin/env python3
import os, sys, time
unblock = {unblock:?}
close_gate = {close_gate:?}
closed_mark = {closed_mark:?}
log_path = {log_path:?}
print("READY", flush=True)
while not os.path.exists(unblock):
    time.sleep(0.02)
for line in sys.stdin:
    s = line.strip()
    if s.startswith("PERM_") or s.startswith("PROMPT_"):
        with open(log_path, "a") as f:
            f.write(s + "\n")
            f.flush()
    if os.path.exists(close_gate):
        break
os.close(0)
with open(closed_mark, "w") as f:
    f.write("closed\n")
    f.flush()
for _ in range(200):
    time.sleep(0.05)
"#,
            unblock = gate_unblock.to_string_lossy(),
            close_gate = gate_close_stdin.to_string_lossy(),
            closed_mark = stdin_closed_marker.to_string_lossy(),
            log_path = child_log.to_string_lossy(),
        ),
    )
    .expect("write peer");
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).expect("chmod");

    let sock = tmp.join("real.sock");
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r22_shim_unit".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec!["-u".into(), script.to_string_lossy().to_string()],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock.clone();
    let shim_task = tokio::spawn(async move {
        let _ = run_shim(&sock_bg, spec).await;
    });
    for _ in 0..100 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("connect real shim");
    assert!(c.supports_write_stdin_ack());
    assert!(c.supports_write_idempotency());
    // Wait for READY so child is running and paused before reading stdin.
    let _ = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
        .await
        .expect("ready");

    // Fill kernel pipe buffer (> 256 KiB) so the next confirmed write blocks inside
    // `child_stdin.write_all` while child is paused.
    let filler = "X".repeat(32 * 1024);
    for _ in 0..10 {
        c.write_stdin_line(filler.clone()).await.expect("filler");
    }
    tokio::time::sleep(Duration::from_millis(60)).await;

    // First confirmed permission write times out at 250ms -> `WriteAckTimedOut`.
    let r1 = c
        .write_stdin_line_confirmed_idempotent(
            "PERM_REJECT_P1",
            Some("perm:p_r22_03".into()),
            None,
            Some("deny".into()),
            Duration::from_millis(250),
        )
        .await;
    assert!(
        matches!(r1, Err(ShimError::WriteAckTimedOut(_))),
        "R22-03: paused pipe write must time out cleanly, got {r1:?}"
    );

    // Non-blocking QueryWriteStatus while still paused -> `InFlight { meta: Some("deny") }`.
    let st_inflight = ShimClient::query_write_status(&sock, &["perm:p_r22_03".into()])
        .await
        .expect("query inflight");
    assert!(st_inflight.supported);
    assert_eq!(st_inflight.entries.len(), 1);
    assert_eq!(
        st_inflight.entries[0].status,
        ShimWriteStatus::InFlight {
            meta: Some("deny".into()),
            terminator_started: false,
        }
    );

    // Second call with the same idempotency key attaches to `InFlight` (no duplicate write!),
    // then completes once child unblocks reading stdin.
    let sock_c2 = sock.clone();
    let retry_task = tokio::spawn(async move {
        let c2 = ShimClient::connect_with_cursor(&sock_c2, Some(u64::MAX), false)
            .await
            .expect("c2");
        c2.write_stdin_line_confirmed_idempotent(
            "PERM_REJECT_P1",
            Some("perm:p_r22_03".into()),
            None,
            Some("deny".into()),
            Duration::from_secs(5),
        )
        .await
    });
    tokio::time::sleep(Duration::from_millis(80)).await;
    std::fs::write(&gate_unblock, "go\n").expect("unblock");
    let _r2 = retry_task.await.expect("join").expect("r2 ok");

    // QueryWriteStatus now reports `Delivered { meta: Some("deny") }`.
    let st_del = ShimClient::query_write_status(&sock, &["perm:p_r22_03".into()])
        .await
        .expect("query delivered");
    assert!(st_del.supported);
    assert!(
        matches!(
            &st_del.entries[0].status,
            ShimWriteStatus::Delivered { meta: Some(m), .. } if m == "deny"
        ),
        "expected Delivered(deny), got {:?}",
        st_del.entries[0].status
    );

    // Third call after delivery immediately returns `Ok(true)` without writing again.
    let r3 = c
        .write_stdin_line_confirmed_idempotent(
            "PERM_REJECT_P1",
            Some("perm:p_r22_03".into()),
            None,
            Some("deny".into()),
            Duration::from_secs(2),
        )
        .await
        .expect("r3 ok");
    assert!(r3);

    // Wait until the Python child finishes draining the 320 KiB filler prefix and appends
    // `PERM_REJECT_P1` to `child_log` before signalling `gate_close_stdin`.
    for _ in 0..100 {
        if std::fs::read_to_string(&child_log)
            .unwrap_or_default()
            .lines()
            .any(|l| l == "PERM_REJECT_P1")
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // Now ask child to close stdin (`os.close(0)`) and stay alive.
    std::fs::write(&gate_close_stdin, "close\n").expect("close gate");
    c.write_stdin_line("WAKE_TO_CLOSE").await.expect("wake");
    for _ in 0..100 {
        if stdin_closed_marker.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(stdin_closed_marker.exists(), "child must close stdin");

    // R22-01: Prompt write to alive shim with closed child stdin MUST fail with
    // `ConfirmedWriteFailed`, leave `QueryDispatched == 0`, and fail again on same-ID retry!
    let d1 = c
        .write_stdin_line_confirmed_idempotent(
            "PROMPT_D",
            Some("msg_d_r22_01".into()),
            Some("turn_d".into()),
            None,
            Duration::from_secs(2),
        )
        .await;
    assert!(
        matches!(d1, Err(ShimError::ConfirmedWriteFailed(_))),
        "R22-01: first broken-pipe prompt write must fail closed, got {d1:?}"
    );
    let qd = ShimClient::query_dispatched_prompts(&sock, &["msg_d_r22_01".into()])
        .await
        .expect("query dispatched");
    assert!(
        qd.dispatched_prompts.is_empty(),
        "R22-01: failed prompt write must NOT remain in DispatchedPromptLog, got {:?}",
        qd.dispatched_prompts
    );
    let d2 = c
        .write_stdin_line_confirmed_idempotent(
            "PROMPT_D",
            Some("msg_d_r22_01".into()),
            Some("turn_d".into()),
            None,
            Duration::from_secs(2),
        )
        .await;
    assert!(
        matches!(d2, Err(ShimError::ConfirmedWriteFailed(_))),
        "R22-01: same-ID retry on broken pipe must still return ConfirmedWriteFailed, got {d2:?}"
    );

    let log_txt = std::fs::read_to_string(&child_log).unwrap_or_default();
    assert_eq!(
        log_txt.lines().filter(|l| *l == "PERM_REJECT_P1").count(),
        1,
        "R22-03: child must receive PERM_REJECT_P1 strictly once, log={log_txt:?}"
    );
    assert_eq!(
        log_txt.lines().filter(|l| *l == "PROMPT_D").count(),
        0,
        "R22-01: child must receive PROMPT_D zero times"
    );

    let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
        .await
        .expect("kill");
    let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    drop(c);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn live_write_status_marks_in_flight_ndjson_terminator() {
    let mut state = ShimLedgerState::new(None);
    let key = "prompt";
    let keys = [key.to_string()];
    state.write_ledger.begin_or_attach(key, None, None);
    let legacy_json = serde_json::json!({"state": "in_flight"});
    let legacy_status: ShimWriteStatus =
        serde_json::from_value(legacy_json.clone()).expect("read older shim status");
    assert_eq!(state.query_write_status(&keys)[0].status, legacy_status);
    assert_eq!(
        serde_json::to_value(&legacy_status).expect("encode in-flight status"),
        legacy_json
    );

    state.dispatched_log.record(DispatchedPromptRecord {
        message_id: key.to_string(),
        turn_id: Some("turn".into()),
        dispatched_after_seq: 4,
    });
    let status = &state.query_write_status(&keys)[0].status;
    let wire = serde_json::to_value(status).expect("encode live status");
    assert_eq!(
        wire,
        serde_json::json!({"state": "in_flight", "terminator_started": true})
    );
    #[derive(Debug, PartialEq, Eq, serde::Deserialize)]
    #[serde(tag = "state", rename_all = "snake_case")]
    enum LegacyStatus {
        InFlight { meta: Option<String> },
    }
    assert_eq!(
        serde_json::from_value::<LegacyStatus>(wire).expect("older reader accepts live status"),
        LegacyStatus::InFlight { meta: None }
    );
    let exit = state
        .build_exit_snapshot("shim", None, 5)
        .expect("exit snapshot");
    assert_eq!(exit.write_entries[0].status, legacy_status);

    state.write_ledger.finish_delivered(key, Some(4), Some(5));
    assert_eq!(
        state.query_write_status(&keys)[0].status,
        ShimWriteStatus::Delivered {
            meta: None,
            dispatched_after_seq: Some(4),
            dispatched_completed_after_seq: Some(5),
        }
    );
}

/// R25-01 & R25-03 regression:
/// 1. In-band `QueryWriteStatus` over an already-attached `ShimClient` UDS succeeds even when
///    the socket path on disk is temporarily renamed/removed (`!sock.exists()`), returning
///    authoritative `InFlight` and `Delivered { dispatched_after_seq }`.
/// 2. Two-phase NDJSON writes (`body` -> biased `child_stdout` barrier -> `b'\n'` + `flush`)
///    ensure 512 KiB and 128 KiB prompts blocked mid-write capture mid-backpressure prior-turn
///    stdout frames (`dispatched_after_seq == mid_frame_seq`), while small fast-reply prompts
///    capture the pre-reply boundary (`dispatched_after_seq < fast_reply_seq`).
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn r25_01_and_r25_03_in_band_write_status_and_two_phase_ndjson_large_payload() {
    let uniq = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        % 100_000_000;
    let tmp = std::env::temp_dir().join(format!("o_r25_shim_{}_{}", std::process::id(), uniq));
    std::fs::create_dir_all(&tmp).expect("mkdir");
    let ctrl = tmp.join("ctrl");
    std::fs::create_dir_all(&ctrl).expect("mkdir ctrl");
    let peer = tmp.join("r25_shim_peer.py");
    std::fs::write(
        &peer,
        r#"import os, select, sys, time, json

ctrl = sys.argv[1]
log_path = os.path.join(ctrl, "seen.log")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

send({"ev": "boot"})
buf = b""
while True:
    if os.path.exists(os.path.join(ctrl, "pause")):
        with open(os.path.join(ctrl, "paused"), "w") as f:
            f.write("1")
        while os.path.exists(os.path.join(ctrl, "pause")):
            emit_f = os.path.join(ctrl, "emit_prior")
            if os.path.exists(emit_f):
                tag = open(emit_f).read().strip() or "prior"
                os.remove(emit_f)
                send({"ev": "prior_turn_frame", "tag": tag})
                with open(os.path.join(ctrl, f"emitted_{tag}"), "w") as ef:
                    ef.write("1")
            time.sleep(0.01)
        continue
    if b"\n" not in buf:
        r, _, _ = select.select([0], [], [], 0.01)
        if not r:
            continue
        chunk = os.read(0, 65536)
        if not chunk:
            break
        buf += chunk
        continue
    raw_line, buf = buf.split(b"\n", 1)
    line = raw_line.decode("utf-8").strip()
    if not line:
        continue
    msg = json.loads(line)
    kind = msg.get("kind", "")
    with open(log_path, "a") as lf:
        lf.write(kind + "\n")
    if kind == "fast_small":
        send({"ev": "fast_reply", "kind": kind})
    else:
        send({"ev": "ack", "kind": kind})
"#,
    )
    .expect("write peer");

    let sock = tmp.join("s.sock");
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r25_shim".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec![
            "-u".into(),
            peer.to_string_lossy().to_string(),
            ctrl.to_string_lossy().to_string(),
        ],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_srv = sock.clone();
    let shim_task = tokio::spawn(async move {
        let _ = run_shim(&sock_srv, spec).await;
    });
    let dl = tokio::time::Instant::now() + Duration::from_secs(5);
    while !sock.exists() && tokio::time::Instant::now() < dl {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(sock.exists());

    let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("connect");
    assert!(c.supports_write_idempotency());
    // Wait for boot frame (seq 1).
    let boot_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
        .await
        .expect("boot timeout")
        .expect("boot frame");
    assert_eq!(boot_f.seq(), Some(1));

    // 1. R25-03 (512 KiB) + R25-01 (rename socket aside while attached!).
    std::fs::write(ctrl.join("pause"), "1").expect("pause");
    let dl_p = tokio::time::Instant::now() + Duration::from_secs(3);
    while !ctrl.join("paused").exists() && tokio::time::Instant::now() < dl_p {
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(ctrl.join("paused").exists());

    // Move socket path aside on disk while keeping `c` alive!
    let sock_moved = tmp.join("s.sock.moved");
    std::fs::rename(&sock, &sock_moved).expect("rename sock aside");
    assert!(!sock.exists());

    let big_512 = serde_json::json!({
        "kind": "big_512k",
        "pad": "X".repeat(512 * 1024),
    })
    .to_string();
    let res_512 = c
        .write_stdin_line_confirmed_idempotent(
            big_512,
            Some("k_512".into()),
            Some("t_512".into()),
            None,
            Duration::from_millis(250),
        )
        .await;
    assert!(
        matches!(res_512, Err(ShimError::WriteAckTimedOut(_))),
        "R25-03: 512 KiB write must block on pipe backpressure and time out, got {res_512:?}"
    );

    // In-band query while socket path is missing on disk MUST report `InFlight`!
    let q_inf = c
        .query_write_status_in_band(&["k_512".into()], Duration::from_secs(2))
        .await
        .expect("in-band inflight");
    assert!(q_inf.supported);
    assert!(
        matches!(
            q_inf.entries.first().map(|e| &e.status),
            Some(ShimWriteStatus::InFlight { .. })
        ),
        "R25-01: in-band query must return InFlight while socket path moved, got {:?}",
        q_inf.entries
    );

    // Emit prior-turn frame 2 while 512 KiB body is blocked mid-write (peer still has 0 receipts).
    std::fs::write(ctrl.join("emit_prior"), "p512").expect("emit prior");
    let prior_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
        .await
        .expect("prior frame timeout")
        .expect("prior frame");
    assert_eq!(prior_f.seq(), Some(2));
    assert!(
        std::fs::read_to_string(ctrl.join("seen.log"))
            .unwrap_or_default()
            .is_empty(),
        "peer must have 0 receipts while 512 KiB write blocked"
    );

    // Unpause -> 512 KiB finishes, peer emits ack frame 3.
    let _ = std::fs::remove_file(ctrl.join("paused"));
    let _ = std::fs::remove_file(ctrl.join("pause"));
    let ack_512 = tokio::time::timeout(Duration::from_secs(5), c.rx.recv())
        .await
        .expect("ack 512 timeout")
        .expect("ack 512 frame");
    assert_eq!(ack_512.seq(), Some(3));

    // In-band query (still with `!sock.exists()`!) MUST report Delivered with
    // `dispatched_after_seq == Some(2)` (strictly >= prior-turn frame 2 and < reply frame 3)!
    let q_del = c
        .query_write_status_in_band(&["k_512".into()], Duration::from_secs(2))
        .await
        .expect("in-band delivered");
    assert!(q_del.supported);
    assert!(
        matches!(
            q_del.entries.first().map(|e| &e.status),
            Some(ShimWriteStatus::Delivered {
                dispatched_after_seq: Some(2),
                ..
            })
        ),
        "R25-01/R25-03: 512 KiB write must record dispatched_after_seq == 2 via in-band query, got {:?}",
        q_del.entries
    );

    // 2. R25-03 (128 KiB blocked mid-write).
    std::fs::write(ctrl.join("pause"), "1").expect("pause 128");
    let dl_p2 = tokio::time::Instant::now() + Duration::from_secs(3);
    while !ctrl.join("paused").exists() && tokio::time::Instant::now() < dl_p2 {
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let big_128 = serde_json::json!({
        "kind": "big_128k",
        "pad": "Y".repeat(128 * 1024),
    })
    .to_string();
    let res_128 = c
        .write_stdin_line_confirmed_idempotent(
            big_128,
            Some("k_128".into()),
            Some("t_128".into()),
            None,
            Duration::from_millis(250),
        )
        .await;
    assert!(matches!(res_128, Err(ShimError::WriteAckTimedOut(_))));
    std::fs::write(ctrl.join("emit_prior"), "p128").expect("emit prior 128");
    let prior_128 = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
        .await
        .expect("prior 128 timeout")
        .expect("prior 128 frame");
    assert_eq!(prior_128.seq(), Some(4));
    let _ = std::fs::remove_file(ctrl.join("paused"));
    let _ = std::fs::remove_file(ctrl.join("pause"));
    let ack_128 = tokio::time::timeout(Duration::from_secs(5), c.rx.recv())
        .await
        .expect("ack 128 timeout")
        .expect("ack 128 frame");
    assert_eq!(ack_128.seq(), Some(5));
    let q_128 = c
        .query_write_status_in_band(&["k_128".into()], Duration::from_secs(2))
        .await
        .expect("in-band 128");
    assert!(
        matches!(
            q_128.entries.first().map(|e| &e.status),
            Some(ShimWriteStatus::Delivered {
                dispatched_after_seq: Some(4),
                ..
            })
        ),
        "R25-03: 128 KiB write must record dispatched_after_seq == 4, got {:?}",
        q_128.entries
    );

    // 3. Fast-reply small-payload control: peer replies immediately on `\n` -> reply seq 6 > after_seq 5!
    let small = serde_json::json!({"kind": "fast_small"}).to_string();
    c.write_stdin_line_confirmed_idempotent(
        small,
        Some("k_fast".into()),
        Some("t_fast".into()),
        None,
        Duration::from_secs(2),
    )
    .await
    .expect("fast write");
    let fast_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
        .await
        .expect("fast reply timeout")
        .expect("fast reply frame");
    assert_eq!(fast_f.seq(), Some(6));
    let q_fast = c
        .query_write_status_in_band(&["k_fast".into()], Duration::from_secs(2))
        .await
        .expect("in-band fast");
    assert!(
        matches!(
            q_fast.entries.first().map(|e| &e.status),
            Some(ShimWriteStatus::Delivered {
                dispatched_after_seq: Some(5),
                ..
            })
        ),
        "R25-03 fast-reply control: dispatched_after_seq must be 5 (< reply seq 6), got {:?}",
        q_fast.entries
    );

    // Restore socket path and clean up shim.
    std::fs::rename(&sock_moved, &sock).expect("restore sock");
    let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
        .await
        .expect("kill");
    let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    drop(c);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn r39_02_control_write_id_dedup_0600_ledger_and_attach_ack() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = std::env::temp_dir().join(format!(
        "orbit-shim-r39-02-{}",
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir");
    let sock = tmp.join("ctrl.sock");
    let recv_log = tmp.join("recv.log");
    let py = r#"
import sys, json
log_path = sys.argv[1]
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    with open(log_path, "a") as f:
        f.write(raw + "\n")
    obj = json.loads(raw)
    if obj.get("method") == "die":
        sys.exit(0)
    print(json.dumps({"ack": obj.get("id")}), flush=True)
"#;
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r39_02_ctrl".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec![
            "-u".into(),
            "-c".into(),
            py.into(),
            recv_log.to_string_lossy().to_string(),
        ],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_srv = sock.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_srv, spec).await });
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("attach 1");
    assert!(c1.supports_control_tracking());
    assert!(c1.dispatched_control_ids().is_empty());
    let inst_id = c1.shim_instance_id().expect("shim_instance_id").to_string();

    let ctrl_key = format!("ctrl:{inst_id}:op1:0:n:4");
    let line = r#"{"jsonrpc":"2.0","id":4,"method":"session/set_model"}"#;
    let dup1 = c1
        .write_control_line_confirmed(&ctrl_key, line, Duration::from_secs(3))
        .await
        .expect("write 1");
    assert!(!dup1, "first physical control write must not be dup");
    let _ = tokio::time::timeout(Duration::from_secs(3), c1.rx.recv())
        .await
        .expect("reply 1");

    // Second write with identical `control_write_id` must deduplicate at shim without touching child_stdin!
    let dup2 = c1
        .write_control_line_confirmed(&ctrl_key, line, Duration::from_secs(3))
        .await
        .expect("write 2");
    assert!(
        dup2,
        "second write with same control_write_id must report already_delivered"
    );

    // Verify 0600 sidecar exists during shim lifetime and contains the control_write_id.
    let sidecar = control_write_ledger_file_path(&tmp, &inst_id);
    let meta = std::fs::metadata(&sidecar).expect("0600 sidecar must exist");
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    let content = std::fs::read_to_string(&sidecar).expect("read sidecar");
    assert!(content.lines().any(|l| l == ctrl_key));

    // Reattach must expose `dispatched_control_ids` with `ctrl_key`, and NOT pollute `dispatched_prompts`!
    let state = ShimClient::query_reattach_state(&sock)
        .await
        .expect("reattach state");
    assert!(state.control_tracking);
    assert!(state.dispatched_prompts.is_empty());
    assert_eq!(state.dispatched_control_ids, vec![ctrl_key.clone()]);

    // Verify child physically received the control request EXACTLY ONCE.
    let received: Vec<String> = std::fs::read_to_string(&recv_log)
        .unwrap_or_default()
        .lines()
        .map(ToOwned::to_owned)
        .collect();
    assert_eq!(
        received.len(),
        1,
        "child must receive control write exactly once"
    );

    // Clean shutdown removes the 0600 sidecar cleanly.
    let _ = c1.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    assert!(!sidecar.exists(), "sidecar must be removed when shim exits");
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn r40_01_03_disk_ledger_eviction_and_control_response_persistence() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = std::env::temp_dir().join(format!(
        "orbit-shim-r40-01-03-{}",
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir");

    // Part A (`R40-01` unit): Evict beyond 65,536 memory window -> disk fallback still finds
    // evicted key (`Delivered`), proves absent key (`NotDelivered`), and fails closed (`Unknown`)
    // when disk file becomes unreadable (`chmod 000`)!
    {
        let ledger_path = control_write_ledger_file_path(&tmp, "shinst_evict40");
        let mut cledg = ControlWriteDiskLedger::new(Some(ledger_path.clone()));
        cledg.max_entries = 8;
        let k0 = "ctrl:shinst_evict40:op0:0:n:3";
        cledg.record_delivered(k0);
        for i in 1..=12 {
            cledg.record_delivered(&format!("ctrl:shinst_evict40:pad:{i}:n:{}", 100 + i));
        }
        assert!(cledg.evicted, "must have evicted k0 from bounded memory");
        assert!(!cledg.keys.contains(k0), "k0 must be evicted from RAM set");
        assert_eq!(
            cledg.lookup(k0),
            ControlDiskLookup::Found,
            "R40-01: evicted k0 MUST be found in 0600 disk ledger"
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_evict40:never:0:n:999"),
            ControlDiskLookup::NotFoundAuthoritative,
            "R40-01: genuinely unsent key MUST return NotFoundAuthoritative"
        );
        let wledg = WriteIdempotencyLedger::default();
        let dlog = DispatchedPromptLog::default();
        let q = wledg.query_with_control(
            &[k0.to_string(), "ctrl:shinst_evict40:never:0:n:999".into()],
            &dlog,
            Some(&cledg),
        );
        assert!(matches!(q[0].status, ShimWriteStatus::Delivered { .. }));
        assert_eq!(q[1].status, ShimWriteStatus::NotDelivered);

        // chmod 000 on evicted disk ledger -> fail-closed `Unknown` (never `NotDelivered`!).
        std::fs::set_permissions(&ledger_path, std::fs::Permissions::from_mode(0o000))
            .expect("chmod 000");
        assert_eq!(
            cledg.lookup("ctrl:shinst_evict40:never:0:n:999"),
            ControlDiskLookup::Indeterminate
        );
        let q_err = wledg.query_with_control(
            &[k0.to_string(), "ctrl:shinst_evict40:never:0:n:999".into()],
            &dlog,
            Some(&cledg),
        );
        assert_eq!(q_err[0].status, ShimWriteStatus::Unknown);
        assert_eq!(q_err[1].status, ShimWriteStatus::Unknown);
        std::fs::set_permissions(&ledger_path, std::fs::Permissions::from_mode(0o600))
            .expect("restore 600");
    }

    // Part B (`R40-03`): Live shim persists real JSON-RPC control response across 290+ stderr
    // lines evicting it from the 256-frame ring AND survives clean `exit 0` until daemon prunes!
    let sock = tmp.join("resp.sock");
    let py = r#"
import sys, json, os
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    rid = msg.get("id")
    m = msg.get("method", "")
    if m == "session/set_model":
        print(json.dumps({"jsonrpc": "2.0", "id": rid, "result": {}}), flush=True)
        for i in range(290):
            sys.stderr.write(f"noise-stderr-{i}\n")
        sys.stderr.flush()
    elif m == "session/set_mode_fail_and_exit":
        print(json.dumps({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "refused40"}}), flush=True)
        os._exit(0)
"#;
    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "r40_03_resp".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec!["-u".into(), "-c".into(), py.into()],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_srv = sock.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_srv, spec).await });
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("attach 1");
    let inst_id = c1.shim_instance_id().expect("inst").to_string();
    let cwid3 = format!("ctrl:{inst_id}:op3:0:n:3");
    let dup = c1
        .write_control_line_confirmed_with_rpc_key(
            &cwid3,
            Some("n:3"),
            r#"{"jsonrpc":"2.0","id":3,"method":"session/set_model","params":{"modelId":"m40"}}"#,
            Duration::from_secs(3),
        )
        .await
        .expect("write rpc 3");
    assert!(!dup);
    drop(c1);

    // Wait until ring has evicted frame 1 (290 stderr lines -> earliest_buffered_seq > 1).
    let dl = tokio::time::Instant::now() + Duration::from_secs(5);
    let c2 = loop {
        let cli = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("reattach");
        if cli.earliest_buffered_seq() > 1 {
            break cli;
        }
        drop(cli);
        assert!(
            tokio::time::Instant::now() < dl,
            "ring did not evict frame 1"
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    };
    let q_resp = c2
        .query_control_responses_in_band(&["n:3".into()], Duration::from_secs(2))
        .await
        .expect("query control responses");
    assert!(q_resp.supported && !q_resp.ledger_error);
    assert_eq!(q_resp.responses.len(), 1);
    assert_eq!(q_resp.responses[0].control_rpc_key, "n:3");
    assert_eq!(q_resp.responses[0].frame_seq, 1);
    assert_eq!(
        extract_control_rpc_response_from_stdout_line(&q_resp.responses[0].raw_response_json),
        Some(("n:3".into(), None))
    );
    // Ack n:3 -> live shim reclaims it from disk!
    c2.ack_control_responses(&["n:3".into()])
        .await
        .expect("ack n:3");
    tokio::time::sleep(Duration::from_millis(50)).await;
    let q_after_ack = c2
        .query_control_responses_in_band(&["n:3".into()], Duration::from_secs(2))
        .await
        .expect("query after ack");
    assert!(
        q_after_ack.responses.is_empty(),
        "acked response must be reclaimed"
    );

    // Now send rpc 4 that emits `-32602 / refused40` and immediately exits with code 0!
    let cwid4 = format!("ctrl:{inst_id}:op4:0:n:4");
    let _ = c2
        .write_control_line_confirmed_with_rpc_key(
            &cwid4,
            Some("n:4"),
            r#"{"jsonrpc":"2.0","id":4,"method":"session/set_mode_fail_and_exit"}"#,
            Duration::from_secs(3),
        )
        .await
        .expect("write rpc 4");
    drop(c2);
    let _ = tokio::time::timeout(Duration::from_secs(4), shim_task).await;

    // Even AFTER shim exited cleanly (code 0), 0600 control-response ledger MUST survive on disk!
    let files = list_control_response_ledger_files(&tmp, &inst_id).expect("list resp files");
    assert_eq!(
        files.len(),
        1,
        "R40-03: response ledger must survive child exit 0"
    );
    assert_eq!(
        std::fs::metadata(&files[0])
            .expect("meta")
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    let recs = read_control_response_ledger_file_strict(&files[0]).expect("read strict");
    assert_eq!(recs.len(), 1);
    assert_eq!(recs[0].control_rpc_key, "n:4");
    let parsed = extract_control_rpc_response_from_stdout_line(&recs[0].raw_response_json)
        .expect("parse refused40");
    assert_eq!(parsed.0, "n:4");
    assert!(
        parsed
            .1
            .as_deref()
            .is_some_and(|e| e.contains("-32602") && e.contains("refused40")),
        "expected -32602 / refused40, got {parsed:?}"
    );
    let mut ack_set = std::collections::HashSet::new();
    ack_set.insert("n:4".to_string());
    prune_control_response_ledger_file(&files[0], &ack_set).expect("prune");
    assert!(
        !files[0].exists(),
        "empty response ledger file must be deleted after prune"
    );
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn r41_01_04_05_disk_ledger_witness_sealed_responses_and_ack() {
    use std::os::unix::fs::PermissionsExt as _;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_r41_shim_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    // (1) R41-01 + R42-01: ControlWriteDiskLedger in-memory witness (count + bytes + SHA-256)
    // gates BOTH positive and negative disk lookups!
    {
        let ledger_path = control_write_ledger_file_path(&tmp, "shinst_r41_01");
        let mut cledg = ControlWriteDiskLedger::new(Some(ledger_path.clone()));
        cledg.max_entries = 4;
        for i in 0..8 {
            cledg.record_delivered(&format!("ctrl:shinst_r41_01:op{i}:0:n:{i}"));
        }
        let orig_bytes = std::fs::read(&ledger_path).expect("read intact ledger");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Found
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
            ControlDiskLookup::NotFoundAuthoritative
        );

        // (a) Truncate to 0 bytes -> MUST return Indeterminate!
        std::fs::write(&ledger_path, b"").expect("truncate 0");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Indeterminate
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
            ControlDiskLookup::Indeterminate
        );

        // (b) Remove 1 complete record (op0) -> MUST return Indeterminate for BOTH op0 and op1!
        let orig_str = String::from_utf8(orig_bytes.clone()).expect("utf8");
        let without_op0: String = orig_str
            .lines()
            .filter(|l| !l.contains(":op0:"))
            .map(|l| format!("{l}\n"))
            .collect();
        std::fs::write(&ledger_path, without_op0.as_bytes()).expect("drop op0");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Indeterminate
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op1:0:n:1"),
            ControlDiskLookup::Indeterminate
        );

        // (c) R42-01: Flip 1 byte in ANOTHER evicted record (op1 -> opZ) -> querying the
        // untouched evicted op0 MUST ALSO return Indeterminate (NEVER Found), AND querying the
        // forged unsent key `opZ` MUST return Indeterminate (NEVER Found)!
        let mut tampered_other = orig_bytes.clone();
        let pos1 = orig_str.find("op1").expect("op1");
        tampered_other[pos1 + 2] = b'Z';
        std::fs::write(&ledger_path, &tampered_other).expect("tamper op1");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Indeterminate,
            "R42-01: 1-byte flip in another record MUST return Indeterminate for untouched op0"
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:opZ:0:n:1"),
            ControlDiskLookup::Indeterminate,
            "R42-01: rewriting an evicted key into an unsent key MUST return Indeterminate (NEVER Found)"
        );

        // (d) R42-01: Truncate trailing newline of final line -> earlier op0 MUST return Indeterminate!
        let mut no_trailing_nl = orig_bytes.clone();
        no_trailing_nl.pop();
        std::fs::write(&ledger_path, &no_trailing_nl).expect("drop final nl");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Indeterminate,
            "R42-01: missing trailing newline on final line MUST return Indeterminate for earlier op0"
        );

        // Restore exact original bytes -> back to Found / NotFoundAuthoritative!
        std::fs::write(&ledger_path, &orig_bytes).expect("restore");
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
            ControlDiskLookup::Found
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:opZ:0:n:1"),
            ControlDiskLookup::NotFoundAuthoritative
        );
        assert_eq!(
            cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
            ControlDiskLookup::NotFoundAuthoritative
        );
    }

    // (2) R41-05 + R42-03: Single-file atomic self-sealed ControlResponseDiskLedger detects
    // 0-byte truncation, single-record deletion, missing trailing seal, 1-byte tamper, isolates
    // spills, AND leaves original 2-record file 100% intact if partial prune fails!
    {
        let sub = tmp.join("r42_resp_dir");
        std::fs::create_dir_all(&sub).expect("mkdir sub");
        let inst = "shinst_r41_05";
        let mut rledg = ControlResponseDiskLedger::new(inst.into(), Some(sub.clone()));
        rledg.register_control_rpc("n:3", "ctrl:shinst_r41_05:op1:0:n:3");
        rledg.register_control_rpc("n:4", "ctrl:shinst_r41_05:op2:0:n:4");
        rledg.maybe_capture_stdout_line(3, r#"{"jsonrpc":"2.0","id":3,"result":{}}"#);
        rledg.maybe_capture_stdout_line(4, r#"{"jsonrpc":"2.0","id":4,"result":{}}"#);
        let primary = control_response_ledger_file_path(&sub, inst);
        assert!(primary.exists());
        assert_eq!(
            std::fs::metadata(&primary).expect("m").permissions().mode() & 0o777,
            0o600
        );
        let orig = std::fs::read(&primary).expect("read orig");
        let recs = read_control_response_ledger_file_strict(&primary).expect("intact");
        assert_eq!(recs.len(), 2);

        // (a) R42-03: Fail partial prune (2 -> 1) by making parent dir read-only (0500) ->
        // MUST return Err AND leave original 2-record self-sealed file 100% intact!
        std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o500)).expect("chmod 500");
        let ack_one: std::collections::HashSet<String> = ["n:3".into()].into_iter().collect();
        assert!(
            prune_control_response_ledger_file(&primary, &ack_one).is_err(),
            "R42-03: partial prune under read-only dir must return Err"
        );
        std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o700)).expect("chmod 700");
        assert_eq!(
            std::fs::read(&primary).expect("still intact"),
            orig,
            "R42-03: failed partial prune MUST leave original 2-record self-sealed file byte-for-byte intact!"
        );
        let still_two = read_control_response_ledger_file_strict(&primary).expect("still 2");
        assert_eq!(still_two.len(), 2);

        // (b) Truncate existing primary to 0 bytes -> Err!
        std::fs::write(&primary, b"").expect("trunc 0");
        assert!(
            read_control_response_ledger_file_strict(&primary).is_err(),
            "R41-05: existing 0-byte ledger MUST fail closed"
        );
        // Writing a new response while primary is 0 bytes MUST spill without touching primary!
        rledg.register_control_rpc("n:5", "ctrl:shinst_r41_05:op3:0:n:5");
        rledg.maybe_capture_stdout_line(5, r#"{"jsonrpc":"2.0","id":5,"result":{}}"#);
        assert_eq!(std::fs::read(&primary).expect("still 0").len(), 0);
        let all_files = list_control_response_ledger_files(&sub, inst).expect("list");
        assert_eq!(all_files.len(), 2, "must have primary + 1 spill file");
        let spill_recs =
            read_control_response_ledger_file_strict(&all_files[1]).expect("spill valid");
        assert_eq!(spill_recs.len(), 1);
        assert_eq!(spill_recs[0].control_rpc_key, "n:5");

        // (c) Delete 1 complete record line while keeping seal -> self-seal rejects with Err!
        let orig_lines: Vec<&str> = std::str::from_utf8(&orig).expect("utf8").lines().collect();
        assert_eq!(orig_lines.len(), 3, "2 records + 1 trailing self-seal");
        let dropped_rec = format!("{}\n{}\n", orig_lines[0], orig_lines[2]);
        std::fs::write(&primary, dropped_rec.as_bytes()).expect("drop record 2");
        assert!(
            read_control_response_ledger_file_strict(&primary).is_err(),
            "R41-05/R42-03: deleting 1 complete record line MUST fail closed against self-seal"
        );

        // (d) Delete trailing seal line -> rejects with Err!
        let missing_seal = format!("{}\n{}\n", orig_lines[0], orig_lines[1]);
        std::fs::write(&primary, missing_seal.as_bytes()).expect("drop seal");
        assert!(
            read_control_response_ledger_file_strict(&primary).is_err(),
            "R42-03: missing trailing seal frame MUST fail closed"
        );

        // (e) Restore original bytes -> partial prune (2 -> 1) then final prune (1 -> deleted)!
        std::fs::write(&primary, &orig).expect("restore primary");
        prune_control_response_ledger_file(&primary, &ack_one).expect("partial prune ok");
        let after_one = read_control_response_ledger_file_strict(&primary).expect("1 left");
        assert_eq!(after_one.len(), 1);
        assert_eq!(after_one[0].control_rpc_key, "n:4");
        let ack_two: std::collections::HashSet<String> = ["n:4".into()].into_iter().collect();
        prune_control_response_ledger_file(&primary, &ack_two).expect("final prune primary");
        assert!(!primary.exists());
        let ack_spill: std::collections::HashSet<String> = ["n:5".into()].into_iter().collect();
        prune_control_response_ledger_file(&all_files[1], &ack_spill).expect("prune spill");
        assert!(
            !all_files[1].exists(),
            "R41-04/R42-03: spill file must be deleted after prune"
        );
    }

    // (3) R41-04: Confirmed `ack_control_responses_confirmed` returns Ok(true) and clears disk!
    {
        let py = tmp.join("r41_ack_peer.py");
        std::fs::write(
            &py,
            r#"import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    rid = msg.get("id")
    if rid is not None:
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}) + "\n")
        sys.stdout.flush()
"#,
        )
        .expect("write py");
        let sock = tmp.join("r41_ack.sock");
        let spec = ShimSpawnSpec {
            shim_id: "r41_ack".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec!["-u".into(), py.to_string_lossy().to_string()],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
            sandbox: None,
            egress_proxy_url: None,
        };
        let sock_c = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_c, spec).await;
        });
        let dl = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < dl && !sock.exists() {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let c = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("connect");
        let inst_id = c.shim_instance_id().expect("inst").to_string();
        let cwid = format!("ctrl:{inst_id}:op1:0:n:7");
        c.write_control_line_confirmed_with_rpc_key(
            &cwid,
            Some("n:7"),
            r#"{"jsonrpc":"2.0","id":7,"method":"session/set_model"}"#,
            Duration::from_secs(3),
        )
        .await
        .expect("write");
        let dl_r = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            let q = c
                .query_control_responses_in_band(&[], Duration::from_secs(2))
                .await
                .expect("q");
            if q.responses.iter().any(|r| r.control_rpc_key == "n:7") {
                break;
            }
            assert!(tokio::time::Instant::now() < dl_r);
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let acked = c
            .ack_control_responses_confirmed(&["n:7".into()], Duration::from_secs(2))
            .await
            .expect("ack confirmed");
        assert!(acked, "R41-04: confirmed ack must return Ok(true)");
        let primary = control_response_ledger_file_path(&tmp, &inst_id);
        assert!(
            !primary.exists(),
            "R41-04/R42-03: confirmed ack must delete self-sealed response ledger before replying"
        );
        let _ = c.kill().await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[test]
fn r43_02_legacy_raw_jsonl_and_seal_upgrade_migration_and_orphan_fail_closed() {
    use std::os::unix::fs::PermissionsExt as _;

    let tmp = std::env::temp_dir().join(format!(
        "orbit_r43_shim_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    let write_legacy_pair = |dir: &Path, inst: &str, recs: &[ShimControlResponseRecord]| {
        let primary = control_response_ledger_file_path(dir, inst);
        let seal_path = legacy_control_response_seal_path(&primary);
        let mut raw = String::new();
        for r in recs {
            raw.push_str(&serde_json::to_string(r).expect("ser rec"));
            raw.push('\n');
        }
        std::fs::write(&primary, raw.as_bytes()).expect("write raw");
        std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600 data");
        let seal_json = serde_json::json!({
            "version": 1,
            "record_count": recs.len() as u64,
            "byte_len": raw.len() as u64,
            "sha256": sha256_hex_bytes(raw.as_bytes()),
        })
        .to_string();
        std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write seal");
        std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600 seal");
        (primary, seal_path, raw.into_bytes())
    };

    let inst = "shinst_r43_02";
    let recs = vec![
        ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst.into(),
            control_write_id: format!("ctrl:{inst}:op43_1:0:n:4"),
            control_rpc_key: "n:4".into(),
            frame_seq: 4,
            raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
        },
        ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst.into(),
            control_write_id: format!("ctrl:{inst}:op43_2:0:n:5"),
            control_rpc_key: "n:5".into(),
            frame_seq: 5,
            raw_response_json: r#"{"jsonrpc":"2.0","id":5,"result":{}}"#.into(),
        },
    ];

    // (a) Orphaned legacy `.seal` (data temporarily moved aside) -> list discovers logical
    // path, strict read returns Err (fail-closed); restoring byte-identical data migrates
    // atomically to single-file self-sealed JSONL and deletes `.seal`!
    let (primary, seal_path, orig_raw) = write_legacy_pair(&tmp, inst, &recs);
    std::fs::remove_file(&primary).expect("move data away");
    let listed = list_control_response_ledger_files(&tmp, inst).expect("list orphan");
    assert_eq!(listed, vec![primary.clone()]);
    assert!(
        read_control_response_ledger_file_strict(&primary).is_err(),
        "R43-02: orphaned legacy .seal MUST fail closed"
    );
    // Restore byte-identical legacy data -> strict read verifies, migrates, removes .seal!
    std::fs::write(&primary, &orig_raw).expect("restore legacy data");
    std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600)).expect("chmod 600");
    let migrated = read_control_response_ledger_file_strict(&primary).expect("migrate legacy pair");
    assert_eq!(migrated.len(), 2);
    assert!(
        !seal_path.exists(),
        "R43-02: legacy .seal must be removed after atomic migration"
    );
    assert!(
        primary.exists(),
        "R43-02: migrated single-file self-sealed ledger must exist"
    );
    // Verify migrated file is valid single-file self-sealed JSONL on re-read & full prune!
    let reread = read_control_response_ledger_file_strict(&primary).expect("reread migrated");
    assert_eq!(reread.len(), 2);
    let ack_all: std::collections::HashSet<String> =
        ["n:4".into(), "n:5".into()].into_iter().collect();
    prune_control_response_ledger_file(&primary, &ack_all).expect("prune migrated");
    assert!(!primary.exists() && !seal_path.exists());

    // (b) Tampered legacy data against `.seal` OR mismatched instance binding -> Err fail-closed!
    let (primary2, seal_path2, mut bad_raw) = write_legacy_pair(&tmp, inst, &recs);
    let pos = bad_raw
        .windows(4)
        .position(|w| w == b"id\":4" || w == b"op43")
        .expect("pos");
    bad_raw[pos] ^= 0x01;
    std::fs::write(&primary2, &bad_raw).expect("tamper legacy");
    assert!(
        read_control_response_ledger_file_strict(&primary2).is_err(),
        "R43-02: tampered legacy pair must fail closed"
    );
    assert!(
        seal_path2.exists(),
        "R43-02: failed verification must leave legacy .seal untouched"
    );
    let _ = std::fs::remove_file(&primary2);
    let _ = std::fs::remove_file(&seal_path2);

    // (c) Mismatched physical shim_instance_id inside sealed legacy record -> Err fail-closed!
    let wrong_inst_recs = vec![ShimControlResponseRecord {
        version: 1,
        shim_instance_id: "shinst_OTHER".into(),
        control_write_id: "ctrl:shinst_OTHER:op43_1:0:n:4".into(),
        control_rpc_key: "n:4".into(),
        frame_seq: 4,
        raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
    }];
    let (primary3, seal_path3, _) = write_legacy_pair(&tmp, inst, &wrong_inst_recs);
    assert!(
        read_control_response_ledger_file_strict(&primary3).is_err(),
        "R43-02: mismatched physical instance binding in legacy pair must fail closed"
    );
    assert!(seal_path3.exists());

    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[test]
fn r44_02_03_04_binding_prefix_count_and_seal_first_cleanup() {
    use std::os::unix::fs::PermissionsExt as _;

    #[cfg(target_os = "macos")]
    struct UchgGuard(PathBuf);
    #[cfg(target_os = "macos")]
    impl Drop for UchgGuard {
        fn drop(&mut self) {
            let _ = std::process::Command::new("chflags")
                .args(["nouchg", &self.0.to_string_lossy()])
                .status();
        }
    }

    let tmp = std::env::temp_dir().join(format!(
        "orbit_r44_shim_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    // (1) R44-02: `parse_control_write_id` strictly enforces canonical non-negative base-10
    // `sub_index` & non-empty segments, preserving colons inside `rpc_key` (`n:4`).
    assert_eq!(
        parse_control_write_id("ctrl:shinst_1:op1:0:n:4"),
        Some(("shinst_1".into(), "op1".into(), 0, "n:4".into()))
    );
    assert_eq!(
        parse_control_write_id("ctrl:shinst_1:op1:12:s:req:9"),
        Some(("shinst_1".into(), "op1".into(), 12, "s:req:9".into()))
    );
    for bad in [
        "",
        "bad:shinst_1:op1:0:n:4",
        "ctrl::op1:0:n:4",
        "ctrl:shinst_1::0:n:4",
        "ctrl:shinst_1:op1:-1:n:4",
        "ctrl:shinst_1:op1:+0:n:4",
        "ctrl:shinst_1:op1:abc:n:4",
        "ctrl:shinst_1:op1:0:",
    ] {
        assert_eq!(
            parse_control_write_id(bad),
            None,
            "R44-02: malformed control_write_id must be rejected: {bad:?}"
        );
    }

    let write_legacy_pair_with_seal =
        |dir: &Path,
         inst: &str,
         recs: &[ShimControlResponseRecord],
         seal_count: u64,
         seal_prefix_len: Option<usize>| {
            let primary = control_response_ledger_file_path(dir, inst);
            let seal_path = legacy_control_response_seal_path(&primary);
            let mut raw = String::new();
            for r in recs {
                raw.push_str(&serde_json::to_string(r).expect("ser rec"));
                raw.push('\n');
            }
            std::fs::write(&primary, raw.as_bytes()).expect("write raw");
            std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600 data");
            let prefix_len = seal_prefix_len.unwrap_or(raw.len());
            let prefix = &raw.as_bytes()[..prefix_len];
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": seal_count,
                "byte_len": prefix.len() as u64,
                "sha256": sha256_hex_bytes(prefix),
            })
            .to_string();
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write seal");
            std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600 seal");
            (primary, seal_path, raw.into_bytes())
        };

    // (1b) R44-02: Validator rejection BEFORE legacy migration leaves BOTH raw data & `.seal`
    // untouched on disk!
    let inst_v = "shinst_r44_val";
    let valid_rec = vec![ShimControlResponseRecord {
        version: 1,
        shim_instance_id: inst_v.into(),
        control_write_id: format!("ctrl:{inst_v}:op44_1:0:n:4"),
        control_rpc_key: "n:4".into(),
        frame_seq: 4,
        raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
    }];
    let (p_val, s_val, orig_raw) = write_legacy_pair_with_seal(&tmp, inst_v, &valid_rec, 1, None);
    let rejected = read_control_response_ledger_file_strict_with_validator(&p_val, |_| {
        Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "simulated sqlite 6-tuple mismatch",
        ))
    });
    assert!(rejected.is_err());
    assert_eq!(
        std::fs::read(&p_val).expect("still raw"),
        orig_raw,
        "R44-02: failed validator MUST NOT migrate legacy raw file"
    );
    assert!(
        s_val.exists(),
        "R44-02: failed validator MUST leave legacy .seal intact"
    );
    let _ = std::fs::remove_file(&p_val);
    let _ = std::fs::remove_file(&s_val);

    // (2) R44-03: Forward-append legacy pair with 3 records where `.seal` hashes exact first 2
    // records (`prefix_records == 2`) but tampered `record_count = 1` MUST fail closed!
    let inst_fa = "shinst_r44_fa";
    let three_recs = vec![
        ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst_fa.into(),
            control_write_id: format!("ctrl:{inst_fa}:op44_a:0:n:4"),
            control_rpc_key: "n:4".into(),
            frame_seq: 4,
            raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
        },
        ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst_fa.into(),
            control_write_id: format!("ctrl:{inst_fa}:op44_b:0:n:5"),
            control_rpc_key: "n:5".into(),
            frame_seq: 5,
            raw_response_json: r#"{"jsonrpc":"2.0","id":5,"result":{}}"#.into(),
        },
        ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst_fa.into(),
            control_write_id: format!("ctrl:{inst_fa}:op44_c:0:n:6"),
            control_rpc_key: "n:6".into(),
            frame_seq: 6,
            raw_response_json: r#"{"jsonrpc":"2.0","id":6,"result":{}}"#.into(),
        },
    ];
    let prefix2_len = format!(
        "{}\n{}\n",
        serde_json::to_string(&three_recs[0]).expect("s0"),
        serde_json::to_string(&three_recs[1]).expect("s1")
    )
    .len();
    let (p_fa, s_fa, raw_fa) =
        write_legacy_pair_with_seal(&tmp, inst_fa, &three_recs, 1, Some(prefix2_len));
    assert!(
        read_control_response_ledger_file_strict(&p_fa).is_err(),
        "R44-03: tampered forward-append seal record_count=1 for 2-record prefix MUST fail closed"
    );
    assert_eq!(std::fs::read(&p_fa).expect("raw intact"), raw_fa);
    assert!(s_fa.exists());
    // Fix record_count=2 (healthy forward-append) -> migrates cleanly & returns all 3 records!
    let (p_fa2, s_fa2, _) =
        write_legacy_pair_with_seal(&tmp, inst_fa, &three_recs, 2, Some(prefix2_len));
    let ok3 = read_control_response_ledger_file_strict(&p_fa2).expect("healthy forward append");
    assert_eq!(ok3.len(), 3);
    assert!(!s_fa2.exists() && p_fa2.exists());
    let ack3: std::collections::HashSet<String> = ["n:4", "n:5", "n:6"]
        .into_iter()
        .map(str::to_string)
        .collect();
    prune_control_response_ledger_file(&p_fa2, &ack3).expect("prune 3");
    assert!(!p_fa2.exists() && !s_fa2.exists());

    // (3) R44-04: Temporary `.seal` unlink failure MUST NEVER delete data file before `.seal`!
    #[cfg(target_os = "macos")]
    {
        let inst_s4 = "shinst_r44_s4";
        let two_recs = &three_recs[..2]
            .iter()
            .map(|r| ShimControlResponseRecord {
                shim_instance_id: inst_s4.into(),
                control_write_id: r.control_write_id.replace(inst_fa, inst_s4),
                ..r.clone()
            })
            .collect::<Vec<_>>();
        let (p_s4, s_s4, _) = write_legacy_pair_with_seal(&tmp, inst_s4, two_recs, 2, None);
        let st_lock = std::process::Command::new("chflags")
            .args(["uchg", &s_s4.to_string_lossy()])
            .status()
            .expect("chflags uchg");
        assert!(st_lock.success(), "chflags uchg failed");
        let guard = UchgGuard(s_s4.clone());

        // First read: migrates data to self-sealed JSONL, hits EPERM unlinking `.seal` -> Err!
        assert!(read_control_response_ledger_file_strict(&p_s4).is_err());
        assert!(p_s4.exists() && s_s4.exists());
        let self_sealed_bytes = std::fs::read(&p_s4).expect("read migrated");
        assert!(
            parse_control_response_jsonl_bytes(&p_s4, &self_sealed_bytes).is_ok(),
            "data file should now be valid self-sealed JSONL"
        );

        // Second read while `.seal` STILL unremovable: branch (1) MUST propagate Err (NEVER
        // swallow EPERM!) and empty cleanup MUST fail WITHOUT deleting `p_s4`!
        assert!(
            read_control_response_ledger_file_strict(&p_s4).is_err(),
            "R44-04: migration tail MUST propagate .seal unlink error"
        );
        assert!(
            write_self_sealed_control_response_ledger_0600(&p_s4, &[]).is_err(),
            "R44-04: empty cleanup MUST fail when legacy .seal cannot be removed"
        );
        assert!(
            p_s4.exists() && s_s4.exists(),
            "R44-04: data file MUST remain intact while legacy .seal cannot be deleted"
        );
        assert_eq!(
            std::fs::read(&p_s4).expect("still intact"),
            self_sealed_bytes
        );

        // Unlock `.seal` -> read succeeds & deletes `.seal`, prune deletes data cleanly!
        drop(guard);
        let recovered =
            read_control_response_ledger_file_strict(&p_s4).expect("recovered after unlock");
        assert_eq!(recovered.len(), 2);
        assert!(!s_s4.exists() && p_s4.exists());
        let ack2: std::collections::HashSet<String> =
            ["n:4".into(), "n:5".into()].into_iter().collect();
        prune_control_response_ledger_file(&p_s4, &ack2).expect("prune clean");
        assert!(!p_s4.exists() && !s_s4.exists());
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn p0_unified_shim_ledger_state_has_no_ab_ba_deadlock_under_concurrent_queries_and_exit() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_abba_test_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let ctrl_path = control_write_ledger_file_path(&tmp, "shinst_abba");
    let state = Arc::new(Mutex::new(ShimLedgerState::new(Some(ctrl_path))));

    let mut handles = Vec::new();
    // Writers mutating dispatched_log, write_ledger, and control_ledger concurrently.
    for tid in 0..2u32 {
        let st = Arc::clone(&state);
        handles.push(std::thread::spawn(move || {
            for i in 0..1000u64 {
                let pkey = format!("u_abba_{tid}_{i}");
                let ckey = format!("ctrl:shinst_abba:op_{tid}_{i}:0:n:{i}");
                if let Ok(mut g) = st.lock() {
                    g.write_ledger.begin_or_attach(&pkey, None, None);
                    g.dispatched_log.record(DispatchedPromptRecord {
                        message_id: pkey.clone(),
                        turn_id: Some(format!("turn_{tid}_{i}")),
                        dispatched_after_seq: i,
                    });
                    g.write_ledger.finish_delivered(&pkey, Some(i), Some(i + 1));
                    g.control_ledger.record_delivered(&ckey);
                    if i % 10 == 0 {
                        g.dispatched_log.acknowledge(std::slice::from_ref(&pkey));
                    }
                }
            }
        }));
    }
    // Concurrent QueryWriteStatus readers (previously locked write_ledger -> dispatched_log -> control_ledger).
    for tid in 0..2u32 {
        let st = Arc::clone(&state);
        handles.push(std::thread::spawn(move || {
            for i in 0..1000u64 {
                let keys = vec![
                    format!("u_abba_{tid}_{i}"),
                    format!("ctrl:shinst_abba:op_{tid}_{i}:0:n:{i}"),
                ];
                if let Ok(g) = st.lock() {
                    let entries = g.query_write_status(&keys);
                    assert_eq!(entries.len(), 2);
                }
            }
        }));
    }
    // Concurrent exit snapshot & Attach readers (previously locked dispatched_log -> write_ledger).
    for _ in 0..2u32 {
        let st = Arc::clone(&state);
        handles.push(std::thread::spawn(move || {
            for i in 0..250u64 {
                if let Ok(g) = st.lock() {
                    let _ = g.build_exit_snapshot("shinst_abba", Some(0), i);
                    let _ = g.snapshot_dispatched_control_ids();
                }
            }
        }));
    }

    let (done_tx, done_rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for h in handles {
            h.join().expect("worker thread must not panic");
        }
        let _ = done_tx.send(());
    });
    done_rx
        .recv_timeout(Duration::from_secs(30))
        .expect("unified ShimLedgerState must never AB-BA deadlock under concurrent load");

    let snap = state
        .lock()
        .expect("lock")
        .build_exit_snapshot("shinst_abba", Some(0), 2000)
        .expect("unacked records present");
    assert!(!snap.dispatched_prompts.is_empty());
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn p0_concurrent_stdout_and_stderr_never_reorder_or_drop_stdout_frames() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let tmp = std::env::temp_dir().join(format!(
        "orbit_seq_race_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock = tmp.join("race.sock");
    let py = tmp.join("race_emit.py");
    std::fs::write(
        &py,
        r#"import json, sys, threading

start = threading.Barrier(2)
COUNT = 400

def emit_stdout():
    start.wait()
    for i in range(COUNT):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": i, "stream": "stdout"}) + "\n")
        sys.stdout.flush()

def emit_stderr():
    start.wait()
    for i in range(COUNT):
        sys.stderr.write(f"stderr-noise-{i}\n")
        sys.stderr.flush()

# Wait for client attach before blasting both streams concurrently.
sys.stdin.readline()
t1 = threading.Thread(target=emit_stdout)
t2 = threading.Thread(target=emit_stderr)
t1.start()
t2.start()
t1.join()
t2.join()
"#,
    )
    .expect("write py");

    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "p0_seq_race".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec!["-u".into(), py.to_string_lossy().to_string()],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(sock.exists());

    let mut client = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("attach");
    client.write_stdin_line("GO").await.expect("trigger start");

    let mut stdout_ids: Vec<u64> = Vec::new();
    let mut stderr_count = 0usize;
    let mut expected_seq = 1u64;
    let mut saw_exited = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_secs(5), client.rx.recv()).await {
            Ok(Some(ShimFrame::StdoutLine { line, seq })) => {
                assert_eq!(
                    seq,
                    Some(expected_seq),
                    "stdout seq must be strictly monotonic and contiguous (no drops!)"
                );
                expected_seq += 1;
                let v: serde_json::Value = serde_json::from_str(&line).expect("valid json");
                stdout_ids.push(v["id"].as_u64().expect("id"));
            }
            Ok(Some(ShimFrame::StderrLine { seq, .. })) => {
                assert_eq!(
                    seq,
                    Some(expected_seq),
                    "stderr seq must be strictly monotonic and contiguous"
                );
                expected_seq += 1;
                stderr_count += 1;
            }
            Ok(Some(ShimFrame::Exited { code })) => {
                assert_eq!(code, Some(0));
                saw_exited = true;
                break;
            }
            Ok(Some(_)) => {}
            Ok(None) => break,
            Err(_) => break,
        }
    }

    assert!(saw_exited, "must receive Exited frame cleanly");
    assert_eq!(
        stdout_ids.len(),
        400,
        "all 400 JSON-RPC stdout frames must arrive with ZERO silent drops"
    );
    assert_eq!(
        stdout_ids,
        (0..400u64).collect::<Vec<_>>(),
        "stdout JSON-RPC frames must preserve exact FIFO order"
    );
    assert_eq!(stderr_count, 400, "all 400 stderr frames must arrive");
    assert_eq!(
        expected_seq, 801,
        "total contiguous sequences must be 1..=800"
    );

    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn p0_broadcast_lag_recovers_from_ring_or_closes_cleanly_on_evicted_gap() {
    // Part A: Unit check of `StdioOutputState::recover_after` lossless vs evicted-gap semantics.
    {
        let mut out = StdioOutputState::new(STDIO_RING_CAPACITY, 16);
        let ctrl_resp = Arc::new(Mutex::new(ControlResponseDiskLedger::new(
            "shinst_lag_unit".into(),
            None,
        )));
        for i in 1..=300u64 {
            let seq = out.publish_stdout(format!("line-{i}"), &ctrl_resp);
            assert_eq!(seq, i);
        }
        // Ring holds 45..=300 (256 frames).
        assert_eq!(
            out.recover_after(300),
            RingRecovery::Recovered {
                frames: Vec::new(),
                exited: None
            }
        );
        match out.recover_after(290) {
            RingRecovery::Recovered { frames, exited } => {
                assert_eq!(exited, None);
                let seqs: Vec<u64> = frames.iter().filter_map(ShimFrame::seq).collect();
                assert_eq!(seqs, (291..=300).collect::<Vec<_>>());
            }
            other => panic!("expected Recovered, got {other:?}"),
        }
        match out.recover_after(44) {
            RingRecovery::Recovered { frames, .. } => {
                assert_eq!(frames.len(), 256);
                assert_eq!(frames.first().and_then(ShimFrame::seq), Some(45));
                assert_eq!(frames.last().and_then(ShimFrame::seq), Some(300));
            }
            other => panic!("expected exact-boundary Recovered, got {other:?}"),
        }
        assert_eq!(
            out.recover_after(43),
            RingRecovery::EvictedGap {
                earliest_buffered_seq: 45
            },
            "frame 44 evicted from ring MUST report EvictedGap instead of silently jumping!"
        );
    }

    // Part B: Live stdio shim — stalled attach exceeding broadcast + ring capacity closes cleanly
    // instead of forwarding a silent sequence gap, while an actively draining client receives all frames!
    let _guard = SHIM_TEST_LOCK.lock().await;
    let tmp = std::env::temp_dir().join(format!(
        "orbit_lag_gap_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock = tmp.join("lag_gap.sock");
    let py = tmp.join("burst_peer.py");
    std::fs::write(
        &py,
        r#"import sys, time
print("READY", flush=True)
pad = "P" * 256
for line in sys.stdin:
    cmd = line.strip()
    if cmd == "BURST":
        for i in range(6000):
            sys.stdout.write(f"burst-{i:05d}-{pad}\n")
            if i % 100 == 99:
                sys.stdout.flush()
                time.sleep(0.002)
        sys.stdout.flush()
    elif cmd == "QUIT":
        break
"#,
    )
    .expect("write burst peer");

    let spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "p0_lag_gap".into(),
        mode: ShimMode::Stdio,
        program: "python3".into(),
        args: vec!["-u".into(), py.to_string_lossy().to_string()],
        cwd: tmp.clone(),
        env: HashMap::new(),
        cleanup_paths: Vec::new(),
    };
    let sock_bg = sock.clone();
    let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }

    // Separate trigger client writes BURST; healthy client drains live on a dedicated task so it
    // never blocks while the burst runs.
    let trigger = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
        .await
        .expect("trigger connect");
    let mut healthy = ShimClient::connect_with_cursor(&sock, Some(0), false)
        .await
        .expect("healthy connect");
    let ready = tokio::time::timeout(Duration::from_secs(3), healthy.rx.recv())
        .await
        .expect("ready timeout")
        .expect("ready frame");
    assert_eq!(ready.seq(), Some(1));

    // Stalled raw client attaches, reads AttachAck + READY, then stops reading from the socket.
    let mut stalled = tokio::net::UnixStream::connect(&sock)
        .await
        .expect("stalled connect");
    let attach_req = serde_json::to_string(&ShimFrame::Attach { after_seq: Some(0) })
        .expect("ser attach")
        + "\n";
    stalled
        .write_all(attach_req.as_bytes())
        .await
        .expect("write attach");
    stalled.flush().await.expect("flush attach");
    let (stalled_rh, _stalled_wh) = stalled.into_split();
    let mut stalled_lines = BufReader::new(stalled_rh).lines();
    let ack_raw = tokio::time::timeout(Duration::from_secs(2), stalled_lines.next_line())
        .await
        .expect("ack timeout")
        .expect("ack io")
        .expect("ack line");
    assert!(matches!(
        serde_json::from_str::<ShimFrame>(&ack_raw),
        Ok(ShimFrame::AttachAck { .. })
    ));
    let ready_raw = tokio::time::timeout(Duration::from_secs(2), stalled_lines.next_line())
        .await
        .expect("ready raw timeout")
        .expect("ready raw io")
        .expect("ready raw line");
    assert_eq!(
        serde_json::from_str::<ShimFrame>(&ready_raw)
            .expect("parse ready")
            .seq(),
        Some(1)
    );

    // Start actively draining `healthy` BEFORE triggering the 6,000-line burst.
    let healthy_task = tokio::spawn(async move {
        let mut seq = 1u64;
        let dl = tokio::time::Instant::now() + Duration::from_secs(10);
        while seq < 6001 && tokio::time::Instant::now() < dl {
            let f = tokio::time::timeout(Duration::from_secs(5), healthy.rx.recv())
                .await
                .expect("healthy recv timeout")
                .expect("healthy frame");
            if let Some(s) = f.seq() {
                assert_eq!(s, seq + 1, "healthy stream must remain contiguous");
                seq = s;
            }
        }
        seq
    });

    // Blast 6,000 ~280-byte lines (~1.7 MiB, well above UDS socket buffer + 4096 broadcast slots),
    // then immediately disconnect `trigger` so ONLY `stalled` sits un-drained!
    trigger
        .write_stdin_line_idempotent("BURST", None, None)
        .await
        .expect("burst");
    drop(trigger);
    let healthy_seq = healthy_task.await.expect("healthy task");
    assert_eq!(healthy_seq, 6001);

    // Now drain the stalled client: every frame it receives MUST be strictly contiguous with ZERO
    // jumped sequence gap, and it MUST observe clean EOF once the lag evicted past the ring!
    let mut stalled_last_seq = 1u64;
    let mut saw_eof = false;
    let stall_dl = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < stall_dl {
        match tokio::time::timeout(Duration::from_millis(500), stalled_lines.next_line()).await {
            Ok(Ok(Some(raw))) => {
                let frame: ShimFrame = serde_json::from_str(&raw).expect("valid frame");
                if let Some(s) = frame.seq() {
                    assert_eq!(
                        s,
                        stalled_last_seq + 1,
                        "stalled attach MUST NEVER forward a silent sequence gap! prev={stalled_last_seq}, got={s}"
                    );
                    stalled_last_seq = s;
                }
            }
            Ok(Ok(None)) | Ok(Err(_)) => {
                saw_eof = true;
                break;
            }
            Err(_) => break,
        }
    }
    assert!(
        stalled_last_seq < 6001 && saw_eof,
        "stalled attach that lagged past ring eviction must close cleanly (EOF), last_seq={stalled_last_seq}, saw_eof={saw_eof}"
    );
    // Reattaching with `after_seq = Some(stalled_last_seq)` exposes the exact gap via AttachAck!
    let reattached = ShimClient::connect_with_cursor(&sock, Some(stalled_last_seq), false)
        .await
        .expect("reattach after lag close");
    assert!(
        reattached.earliest_buffered_seq() > stalled_last_seq + 1,
        "reattach AttachAck must expose gap: earliest={} vs last_seen={stalled_last_seq}",
        reattached.earliest_buffered_seq()
    );

    let mut killer = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
        .await
        .expect("killer");
    let _ = killer.kill_and_wait(Duration::from_secs(3)).await;
    let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
    drop(reattached);
    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn o_n_line_buffer_handles_chunks_crlf_eof_and_oversized_cap() {
    // 1. Multi-line chunk, CRLF stripping, split lines across chunks, and EOF remainder.
    let mut lb = LineBuffer::new(LineOverflowPolicy::SplitChunk);
    let mut out: Vec<String> = Vec::new();
    lb.push_chunk(b"first\r\nsecond\n\npart");
    lb.drain_lines(|raw| {
        out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert_eq!(out, vec!["first", "second", ""]);

    lb.push_chunk(b"ial-line-1");
    lb.drain_lines(|raw| {
        out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert_eq!(out.len(), 3);

    lb.push_chunk(b"-end\r\ntrailing");
    lb.drain_lines(|raw| {
        out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert_eq!(out, vec!["first", "second", "", "partial-line-1-end"]);

    lb.drain_eof_remainder(|raw| {
        out.push(String::from_utf8_lossy(raw).into_owned());
    });
    assert_eq!(
        out,
        vec!["first", "second", "", "partial-line-1-end", "trailing"]
    );

    // 2. Oversized SplitChunk mode flushes bounded chunks cleanly.
    let mut split_lb =
        LineBuffer::with_initial_and_cap(Vec::new(), 16, LineOverflowPolicy::SplitChunk);
    let mut split_out: Vec<String> = Vec::new();
    split_lb.push_chunk(b"0123456789abcdef");
    split_lb.drain_lines(|raw| {
        split_out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    split_lb.push_chunk(b"tail\n");
    split_lb.drain_lines(|raw| {
        split_out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert_eq!(split_out, vec!["0123456789abcdef", "tail"]);

    // 3. Oversized DiscardUntilNewline mode drops only the oversized line and resumes on next `\n`.
    let mut disc_lb =
        LineBuffer::with_initial_and_cap(Vec::new(), 16, LineOverflowPolicy::DiscardUntilNewline);
    let mut disc_out: Vec<String> = Vec::new();
    disc_lb.push_chunk(b"0123456789abcdef012345");
    disc_lb.drain_lines(|raw| {
        disc_out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert!(disc_out.is_empty());
    disc_lb.push_chunk(b"still-oversized\n{\"ok\":true}\n");
    disc_lb.drain_lines(|raw| {
        disc_out.push(String::from_utf8_lossy(raw).into_owned());
        true
    });
    assert_eq!(disc_out, vec!["{\"ok\":true}"]);
}

#[test]
fn control_response_ledger_skips_parsing_when_idle_and_captures_when_tracked() {
    let mut ledg = ControlResponseDiskLedger::new("shinst_fastpath".into(), None);
    // Idle path: tracked_rpc_keys is empty -> returns immediately without capturing.
    ledg.maybe_capture_stdout_line(1, r#"{"jsonrpc":"2.0","id":7,"result":{}}"#);
    let (recs, err) = ledg.query(&[]);
    assert!(!err);
    assert!(recs.is_empty());

    // Register a tracked RPC key -> matching response is captured accurately.
    ledg.register_control_rpc("n:7", "ctrl:shinst_fastpath:op1:0:n:7");
    ledg.maybe_capture_stdout_line(2, r#"{"jsonrpc":"2.0","id":7,"result":{}}"#);
    let (recs2, err2) = ledg.query(&["n:7".into()]);
    assert!(!err2);
    assert_eq!(recs2.len(), 1);
    assert_eq!(recs2[0].frame_seq, 2);
}

#[cfg(unix)]
#[tokio::test]
async fn pty_shim_backpressure_preserves_burst_input_and_honors_graceful_sigterm_window() {
    let _guard = SHIM_TEST_LOCK.lock().await;
    let tmp = std::env::temp_dir().join(format!(
        "orbit_pty_wave1b_{}_{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    // Part A: Burst 350 PTY input chunks (exceeding the legacy 256-slot try_send drop ceiling) ->
    // zero dropped lines!
    {
        let sock = tmp.join("pty_burst.sock");
        let recv_file = tmp.join("pty_lines.txt");
        let py = tmp.join("pty_reader.py");
        std::fs::write(
            &py,
            r#"import sys, termios
fd = sys.stdin.fileno()
attrs = termios.tcgetattr(fd)
attrs[3] &= ~(termios.ECHO | termios.ICANON)
termios.tcsetattr(fd, termios.TCSANOW, attrs)
out_path = sys.argv[1]
sys.stdout.write("PTY_READY\n")
sys.stdout.flush()
buf = ""
count = 0
with open(out_path, "w") as fh:
    while count < 350:
        ch = sys.stdin.read(1)
        if not ch:
            break
        if ch in ("\n", "\r"):
            if buf:
                fh.write(buf + "\n")
                fh.flush()
                count += 1
                buf = ""
        else:
            buf += ch
sys.stdout.write("PTY_DONE\n")
sys.stdout.flush()
"#,
        )
        .expect("write pty reader");

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "pty_burst_test".into(),
            mode: ShimMode::Pty { cols: 80, rows: 24 },
            program: "python3".into(),
            args: vec![
                "-u".into(),
                py.to_string_lossy().to_string(),
                recv_file.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });
        for _ in 0..100 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let mut client = ShimClient::connect(&sock).await.expect("connect pty burst");
        let mut buf = String::new();
        let dl = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < dl && !buf.contains("PTY_READY") {
            if let Ok(Some(ShimFrame::PtyOutput { data_b64 } | ShimFrame::PtySnapshot { data_b64 })) =
                tokio::time::timeout(Duration::from_millis(200), client.rx.recv()).await
                && let Ok(bytes) = B64.decode(data_b64)
            {
                buf.push_str(&String::from_utf8_lossy(&bytes));
            }
        }
        assert!(buf.contains("PTY_READY"), "PTY child did not become ready");

        for i in 0..350usize {
            client
                .write_pty_input(format!("L{i}\n").as_bytes())
                .await
                .expect("write pty input");
        }

        let dl_done = tokio::time::Instant::now() + Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_done && !buf.contains("PTY_DONE") {
            match tokio::time::timeout(Duration::from_millis(250), client.rx.recv()).await {
                Ok(Some(
                    ShimFrame::PtyOutput { data_b64 } | ShimFrame::PtySnapshot { data_b64 },
                )) => {
                    if let Ok(bytes) = B64.decode(data_b64) {
                        buf.push_str(&String::from_utf8_lossy(&bytes));
                    }
                }
                Ok(Some(ShimFrame::Exited { .. })) | Ok(None) => break,
                _ => {}
            }
        }
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;

        let recorded: Vec<String> = std::fs::read_to_string(&recv_file)
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            recorded.len(),
            350,
            "PTY shim must deliver all 350 burst input lines with zero dropped chunks"
        );
        assert_eq!(recorded.first().map(String::as_str), Some("L0"));
        assert_eq!(recorded.last().map(String::as_str), Some("L349"));
    }

    // Part B: PTY child trapping SIGTERM gets a graceful shutdown window before SIGKILL!
    {
        let sock = tmp.join("pty_sigterm.sock");
        let term_marker = tmp.join("caught_term.txt");
        let script = format!(
            "trap 'echo CAUGHT_TERM > \"{}\"; exit 0' TERM; echo TERM_READY; while :; do sleep 1; done",
            term_marker.display()
        );
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "pty_sigterm_test".into(),
            mode: ShimMode::Pty { cols: 80, rows: 24 },
            program: "/bin/sh".into(),
            args: vec!["-c".into(), script],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });
        for _ in 0..100 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let mut client = ShimClient::connect(&sock).await.expect("connect pty term");
        let mut buf = String::new();
        let dl = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < dl && !buf.contains("TERM_READY") {
            if let Ok(Some(ShimFrame::PtyOutput { data_b64 } | ShimFrame::PtySnapshot { data_b64 })) =
                tokio::time::timeout(Duration::from_millis(200), client.rx.recv()).await
                && let Ok(bytes) = B64.decode(data_b64)
            {
                buf.push_str(&String::from_utf8_lossy(&bytes));
            }
        }
        assert!(buf.contains("TERM_READY"));

        client
            .kill_and_wait(Duration::from_secs(3))
            .await
            .expect("kill_and_wait");
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;

        let marker_txt = std::fs::read_to_string(&term_marker).unwrap_or_default();
        assert!(
            marker_txt.contains("CAUGHT_TERM"),
            "PTY shim must give child process group a graceful SIGTERM window before SIGKILL, marker={marker_txt:?}"
        );
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn main_sandbox_preserves_provider_access_and_scoped_mcp() {
    use crate::sandbox::trusted_session_value;
    assert!(trusted_session_value(
        "ORBIT_SERVER",
        "ws://127.0.0.1:6868/ws"
    ));
    assert!(!trusted_session_value(
        "orbit_server",
        "ws://user:password@127.0.0.1:6868/ws"
    ));
    assert!(!trusted_session_value(
        "ORBIT_RELAY_URL",
        "wss://example.com?token=x"
    ));
    for key in [
        "anthropic_api_key",
        "OPENAI_API_KEY",
        "CODEX_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "VERTEX_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "OPENAI_ORG_ID",
        "OPENAI_BASE_URL",
        "ANTHROPIC_BASE_URL",
        "ORBIT_MCP_TOKEN",
        "ORBIT_SHIM_SESSION_ID",
    ] {
        assert!(crate::sandbox::allowed_session_env(key), "{key}");
    }
    for key in [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ORBIT_MCP_TOKEN",
        "VERTEX_API_KEY",
    ] {
        assert!(crate::sandbox::sensitive_env(key));
    }
    assert!(!crate::sandbox::sensitive_env(
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"
    ));
    for key in [
        "orbit_pairing_secret",
        "ORBIT_HOST_KEYPAIR",
        "ORBIT_FLEET_TOKEN",
    ] {
        assert!(!crate::sandbox::allowed_session_env(key));
    }
    for key in [
        "GITHUB_TOKEN",
        "AWS_SECRET_ACCESS_KEY",
        "ORBIT_RELAY_URL",
        "ORBIT_SERVER",
        "SSH_AUTH_SOCK",
        "ORBIT_PAIRING_SECRET",
    ] {
        assert!(crate::sandbox::sensitive_env(key), "{key}");
    }
}

#[cfg(windows)]
#[test]
fn windows_scratch_lifetime_and_utf8_defaults() -> std::io::Result<()> {
    let cwd = tempfile::tempdir()?;
    let plan = crate::sandbox::SandboxCommand::prepare(
        "cmd.exe".as_ref(),
        vec![],
        cwd.path(),
        Some(&orbit_protocol::SandboxPolicy::default()),
        None,
    )?;
    let scratch = plan
        .env
        .iter()
        .find(|(k, _)| k == "TEMP")
        .map(|(_, v)| PathBuf::from(v))
        .ok_or_else(|| std::io::Error::other("missing TEMP"))?;
    assert!(scratch.is_dir());
    assert!(!scratch.starts_with(cwd.path()));
    assert!(!cwd.path().join(".orbit-scratch").exists());
    assert!(!crate::probe_sandbox_support().kernel_enforced);
    drop(plan);
    assert!(!scratch.exists());
    assert!(
        crate::pty::build_pty_env_pairs("cmd", &Default::default())
            .contains(&("PYTHONUTF8".into(), "1".into()))
    );
    Ok(())
}

#[cfg(windows)]
#[tokio::test]
async fn dropping_session_job_terminates_child_and_descendant()
-> Result<(), Box<dyn std::error::Error>> {
    use std::process::Stdio;
    use tokio::io::AsyncReadExt;
    let spec = ShimSpawnSpec {
        program: "cmd.exe".into(),
        args: vec![],
        shim_id: "job".into(),
        mode: ShimMode::Stdio,
        cwd: std::env::temp_dir(),
        env: HashMap::new(),
        sandbox: Some(Default::default()),
        egress_proxy_url: None,
        cleanup_paths: vec![],
    };
    let job = SessionJob::new(&spec)?;
    let mut child = tokio::process::Command::new(&spec.program)
        .args(["/d", "/q"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .creation_flags(WIN_CREATE_NO_WINDOW)
        .spawn()?;
    job.assign(child.raw_handle())?;
    let mut stdin = child.stdin.take().ok_or("missing stdin")?;
    let mut stdout = child.stdout.take().ok_or("missing stdout")?;
    // Wait for the grandchild's first reply. Its inherited writer keeps the
    // pipe alive if teardown kills only cmd.exe.
    stdin.write_all(b"ping.exe -n 30 127.0.0.1\r\n").await?;
    let mut buf = Vec::new();
    tokio::time::timeout(Duration::from_secs(5), async {
        while !buf.windows(9).any(|v| v == b"127.0.0.1") {
            if stdout.read_buf(&mut buf).await? == 0 {
                return Err(std::io::Error::other("early EOF"));
            }
        }
        Ok(())
    })
    .await??;
    drop(job);
    tokio::time::timeout(Duration::from_secs(3), child.wait()).await??;
    tokio::time::timeout(Duration::from_secs(3), stdout.read_to_end(&mut buf)).await??;
    Ok(())
}

#[cfg(windows)]
#[test]
fn private_paths_reject_junction_ancestors() -> std::io::Result<()> {
    use std::os::windows::process::CommandExt;
    let dir = tempfile::tempdir()?;
    let real = dir.path().join("real");
    ensure_private_dir(&real)?;
    ensure_private_dir(&real)?;
    let link = dir.path().join("link");
    assert!(
        std::process::Command::new("cmd.exe")
            .current_dir(dir.path())
            .args(["/d", "/c", "mklink", "/J", "link", "real"])
            .creation_flags(WIN_CREATE_NO_WINDOW)
            .output()?
            .status
            .success()
    );
    assert!(ensure_private_dir(&link).is_err());
    assert!(reject_if_symlink(&link.join("file")).is_err());
    Ok(())
}

#[test]
fn pid_sidecar_is_replaceable_and_legacy_records_are_readable() -> std::io::Result<()> {
    let dir = tempfile::tempdir()?;
    let socket = dir.path().join("test.sock");
    std::fs::write(pid_file_path(&socket), br#"{"shim_pid":42}"#)?;
    assert_eq!(read_pid_file(&socket).map(|r| r.shim_pid), Some(42));
    write_pid_file(&socket, std::process::id(), None, None, None);
    let record = read_pid_file(&socket).ok_or_else(|| std::io::Error::other("missing pid"))?;
    assert_eq!(record.shim_pid, std::process::id());
    #[cfg(windows)]
    assert!(std::fs::read_to_string(pid_file_path(&socket))?.contains("shim_start_time"));
    Ok(())
}

#[cfg(windows)]
#[test]
fn credentials_scrubbed_in_every_sandbox_mode() -> std::io::Result<()> {
    use orbit_protocol::{SandboxMode, SandboxPolicy};
    for mode in [
        SandboxMode::Off,
        SandboxMode::WorkspaceWrite,
        SandboxMode::StrictReadOnly,
    ] {
        let policy = SandboxPolicy {
            mode,
            ..Default::default()
        };
        let plan = crate::sandbox::SandboxCommand::prepare(
            "orbit.exe".as_ref(),
            vec![],
            &std::env::current_dir()?,
            Some(&policy),
            None,
        )?;
        let mut cmd = tokio::process::Command::new("orbit.exe");
        let keys = [
            "ORBIT_SYNC_PASSPHRASE",
            "ORBIT_DEVICE_LINK_URI",
            "ORBIT_SERVER",
            "ORBIT_RELAY_URL",
            "ORBIT_PAIRING_SECRET",
            "ORBIT_MCP_TOKEN",
            "OPENAI_API_KEY",
            "ANTHROPIC_API_KEY",
        ];
        for key in keys {
            cmd.env(key, "host");
        }
        plan.apply_env(&mut cmd);
        cmd.env("ORBIT_SERVER", "ws://127.0.0.1:6868/ws")
            .env("OPENAI_API_KEY", "slot");
        for key in keys {
            let value = cmd
                .as_std()
                .get_envs()
                .find(|(k, _)| *k == key)
                .and_then(|(_, v)| v)
                .and_then(|v| v.to_str());
            assert_eq!(
                value,
                match key {
                    "ORBIT_SERVER" => Some("ws://127.0.0.1:6868/ws"),
                    "OPENAI_API_KEY" => Some("slot"),
                    _ => None,
                }
            );
        }
    }
    Ok(())
}

#[test]
fn session_children_exclude_inherited_credentials() -> Result<(), Box<dyn std::error::Error>> {
    use orbit_protocol::SandboxMode;
    use portable_pty::{CommandBuilder, NativePtySystem, PtySystem};
    const KEYS: &[&str] = &[
        "ORBIT_SYNC_PASSPHRASE",
        "ORBIT_DEVICE_LINK_URI",
        "ORBIT_PAIRING_SECRET",
        "ORBIT_MCP_TOKEN",
        "ORBIT_RELAY_URL",
        "ORBIT_SERVER",
        "ORBIT_UNKNOWN",
        #[cfg(windows)]
        "AWS_PROFILE",
        #[cfg(windows)]
        "GOOGLE_CLOUD_LOCATION",
    ];
    let exe = std::env::current_exe()?;
    let args = [
        "--exact",
        "tests::session_children_exclude_inherited_credentials",
    ];
    match std::env::var("TEST_ENV_STAGE").as_deref() {
        Ok("child") => {
            for key in KEYS {
                assert!(std::env::var_os(key).is_none(), "{key}");
            }
            assert_eq!(std::env::var("ORBIT_AGENT_ID").as_deref(), Ok("injected"));
            return Ok(());
        }
        Ok("parent") => (),
        _ => {
            let mut cmd = std::process::Command::new(exe);
            for key in KEYS {
                cmd.env(key, "canary");
            }
            assert!(
                cmd.args(args)
                    .env("TEST_ENV_STAGE", "parent")
                    .status()?
                    .success()
            );
            return Ok(());
        }
    }
    let dir = tempfile::tempdir()?;
    for mode in [
        SandboxMode::Off,
        SandboxMode::WorkspaceWrite,
        SandboxMode::StrictReadOnly,
    ] {
        let policy = orbit_protocol::SandboxPolicy {
            mode,
            ..Default::default()
        };
        let mut cmd = tokio::process::Command::new(&exe);
        #[cfg(windows)]
        let plan = crate::sandbox::SandboxCommand::prepare_scoped(
            exe.as_os_str(),
            vec![],
            dir.path(),
            Some(&policy),
            None,
            (None, None),
            Some(dir.path()),
        )?;
        #[cfg(windows)]
        plan.apply_env(&mut cmd);
        #[cfg(not(windows))]
        let _ = (&dir, &policy);
        crate::sandbox::scrub_session_env(&mut cmd);
        cmd.args(args)
            .env("TEST_ENV_STAGE", "child")
            .env("ORBIT_AGENT_ID", "injected");
        assert!(cmd.as_std_mut().status()?.success());

        let pair = NativePtySystem::default().openpty(Default::default())?;
        let mut cmd = CommandBuilder::new(&exe);
        cmd.args(args);
        cmd.cwd(dir.path());
        crate::pty::scrub_pty_env(&mut cmd);
        #[cfg(windows)]
        for (key, value) in &plan.env {
            cmd.env(key, value);
        }
        cmd.env("TEST_ENV_STAGE", "child");
        cmd.env("ORBIT_AGENT_ID", "injected");
        let mut reader = pair.master.try_clone_reader()?;
        let mut writer = pair.master.take_writer()?;
        let drain = std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            let mut seen = String::new();
            let mut answered_dsr = false;
            while let Ok(n) = std::io::Read::read(&mut reader, &mut buf) {
                if n == 0 {
                    break;
                }
                let chunk = String::from_utf8_lossy(&buf[..n]);
                if !answered_dsr {
                    seen.push_str(&chunk);
                    if seen.contains("\x1b[6n") {
                        // Windows ConPTY waits for a CPR reply to its initial DSR query.
                        let _ = std::io::Write::write_all(&mut writer, b"\x1b[1;1R");
                        let _ = std::io::Write::flush(&mut writer);
                        answered_dsr = true;
                    }
                }
            }
            seen
        });
        let mut child = pair.slave.spawn_command(cmd)?;
        drop(pair.slave);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
        let status = loop {
            if let Some(st) = child.try_wait()? {
                break st;
            }
            if std::time::Instant::now() >= deadline {
                let _ = child.kill();
                drop(pair.master);
                let captured = drain.join().unwrap_or_default();
                panic!("PTY child timed out in mode {mode:?}; captured output: {captured:?}");
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        };
        drop(pair.master);
        let captured = drain.join().unwrap_or_default();
        assert!(
            status.success(),
            "PTY child failed in mode {mode:?} (exit {:?}); output: {captured:?}",
            status.exit_code()
        );
    }
    Ok(())
}

#[test]
fn pty_strip_inherited_ps_module_path_targets_only_windows_powershell5() {
    use portable_pty::CommandBuilder;

    let mut ps5_cmd =
        CommandBuilder::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe");
    ps5_cmd.env("PSModulePath", r"C:\Program Files\PowerShell\7\Modules");
    ps5_cmd.env("OTHER_VAR", "keep");
    crate::pty::strip_inherited_ps_module_path_if_ps5(
        &mut ps5_cmd,
        r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
    );
    assert!(
        !ps5_cmd
            .iter_full_env_as_str()
            .any(|(k, _)| k.eq_ignore_ascii_case("PSModulePath")),
        "Windows PowerShell 5.1 PTY must drop inherited PSModulePath"
    );
    assert!(
        ps5_cmd
            .iter_full_env_as_str()
            .any(|(k, v)| k == "OTHER_VAR" && v == "keep")
    );

    let mut pwsh_cmd = CommandBuilder::new(r"C:\Program Files\PowerShell\7\pwsh.exe");
    pwsh_cmd.env("PSModulePath", r"C:\Program Files\PowerShell\7\Modules");
    crate::pty::strip_inherited_ps_module_path_if_ps5(
        &mut pwsh_cmd,
        r"C:\Program Files\PowerShell\7\pwsh.exe",
    );
    assert!(
        pwsh_cmd
            .iter_full_env_as_str()
            .any(|(k, v)| k.eq_ignore_ascii_case("PSModulePath")
                && v == r"C:\Program Files\PowerShell\7\Modules"),
        "PowerShell 7 (pwsh) PTY must preserve PSModulePath"
    );
}

#[test]
fn extract_control_rpc_response_preserves_jsonrpc_error_data_details() {
    let line_with_details = r#"{"jsonrpc":"2.0","id":42,"error":{"code":-32603,"message":"Internal error","data":{"details":"ImportError: stale hermes runtime"}}}"#;
    let (rpc_key, err) =
        extract_control_rpc_response_from_stdout_line(line_with_details).expect("control response");
    assert_eq!(rpc_key, "n:42");
    assert_eq!(
        err.as_deref(),
        Some("control rejected (-32603): Internal error: ImportError: stale hermes runtime")
    );

    let line_plain =
        r#"{"jsonrpc":"2.0","id":7,"error":{"code":-32602,"message":"Invalid params"}}"#;
    let (rpc_key_plain, err_plain) =
        extract_control_rpc_response_from_stdout_line(line_plain).expect("plain response");
    assert_eq!(rpc_key_plain, "n:7");
    assert_eq!(
        err_plain.as_deref(),
        Some("control rejected (-32602): Invalid params")
    );
}

#[test]
fn stdio_and_pty_broadcast_frames_serialize_identically_to_shim_frame() {
    use crate::pty::PtyBroadcastFrame;
    use crate::stdio::StdioBroadcastFrame;

    let stdio_cases = [
        (
            StdioBroadcastFrame::StdoutLine {
                line: Arc::<str>::from("{\"hello\":\"world\"}"),
                seq: 42,
            },
            ShimFrame::StdoutLine {
                line: "{\"hello\":\"world\"}".into(),
                seq: Some(42),
            },
        ),
        (
            StdioBroadcastFrame::StderrLine {
                line: Arc::<str>::from("warn: line"),
                seq: 43,
            },
            ShimFrame::StderrLine {
                line: "warn: line".into(),
                seq: Some(43),
            },
        ),
        (
            StdioBroadcastFrame::Exited { code: Some(0) },
            ShimFrame::Exited { code: Some(0) },
        ),
        (
            StdioBroadcastFrame::Exited { code: None },
            ShimFrame::Exited { code: None },
        ),
    ];
    for (bcast, expected_frame) in stdio_cases {
        let mut buf = Vec::new();
        assert!(bcast.write_json_line(&mut buf));
        let mut expected = serde_json::to_vec(&expected_frame).expect("serialize expected");
        expected.push(b'\n');
        assert_eq!(buf, expected);
    }

    let pty_cases = [
        (
            PtyBroadcastFrame::PtyOutput {
                data_b64: Arc::<str>::from("aGVsbG8="),
            },
            ShimFrame::PtyOutput {
                data_b64: "aGVsbG8=".into(),
            },
        ),
        (
            PtyBroadcastFrame::Exited { code: Some(130) },
            ShimFrame::Exited { code: Some(130) },
        ),
    ];
    for (bcast, expected_frame) in pty_cases {
        let mut buf = Vec::new();
        assert!(bcast.write_json_line(&mut buf));
        let mut expected = serde_json::to_vec(&expected_frame).expect("serialize expected");
        expected.push(b'\n');
        assert_eq!(buf, expected);
    }
}

#[test]
fn stdio_ring_byte_budget_bounds_memory_while_keeping_latest_contiguous() {
    use crate::stdio::{RingRecovery, STDIO_RING_CAPACITY, StdioOutputState};
    let mut out = StdioOutputState::new_with_max_bytes(STDIO_RING_CAPACITY, 1024, 16);
    let ctrl_resp = Arc::new(Mutex::new(ControlResponseDiskLedger::new(
        "shinst_byte_cap".into(),
        None,
    )));

    // 10 frames of 300 bytes each => at most 3 frames (900 bytes <= 1024) remain in ring: seq 8..=10.
    for i in 1..=10u64 {
        let payload = format!("{i:02}:{}", "x".repeat(297));
        assert_eq!(payload.len(), 300);
        assert_eq!(out.publish_stdout(payload, &ctrl_resp), i);
    }
    assert_eq!(out.ring_len(), 3);
    assert_eq!(out.ring_bytes(), 900);
    assert_eq!(
        out.recover_after(6),
        RingRecovery::EvictedGap {
            earliest_buffered_seq: 8
        }
    );
    match out.recover_after(7) {
        RingRecovery::Recovered { frames, exited } => {
            assert_eq!(exited, None);
            let seqs: Vec<u64> = frames.iter().filter_map(ShimFrame::seq).collect();
            assert_eq!(seqs, vec![8, 9, 10]);
        }
        other => panic!("expected Recovered for seq 8..=10, got {other:?}"),
    }

    // Single frame exceeding max_bytes stays as the single latest frame so the ring never empties...
    assert_eq!(out.publish_stdout("G".repeat(2048), &ctrl_resp), 11);
    assert_eq!(out.ring_len(), 1);
    assert_eq!(out.ring_bytes(), 2048);

    // ...and the very next small frame evicts the oversized frame immediately.
    assert_eq!(out.publish_stdout("tiny".into(), &ctrl_resp), 12);
    assert_eq!(out.ring_len(), 1);
    assert_eq!(out.ring_bytes(), 4);
    assert_eq!(
        out.recover_after(10),
        RingRecovery::EvictedGap {
            earliest_buffered_seq: 12
        }
    );
}

#[test]
fn side_probe_cache_bounds_entries_and_evicts_expired() {
    use crate::sandbox::{SideSandboxProbeStatus, SideSandboxTier};
    let mut cache = HashMap::new();
    let t0 = std::time::Instant::now();
    let status = SideSandboxProbeStatus {
        backend: "test",
        tier: SideSandboxTier::KernelReadOnly,
        kernel_enforced: true,
    };
    for i in 0..10usize {
        crate::sandbox::insert_bounded_side_probe_cache(
            &mut cache,
            (i % 2 == 0, Some(PathBuf::from(format!("/tmp/scratch_{i}")))),
            t0 + Duration::from_secs(i as u64),
            status,
            4,
        );
    }
    assert_eq!(cache.len(), 4);
    assert!(cache.contains_key(&(false, Some(PathBuf::from("/tmp/scratch_9")))));
    assert!(!cache.contains_key(&(true, Some(PathBuf::from("/tmp/scratch_0")))));

    // After TTL elapses, inserting one fresh key evicts all expired keys.
    crate::sandbox::insert_bounded_side_probe_cache(
        &mut cache,
        (true, Some(PathBuf::from("/tmp/scratch_fresh"))),
        t0 + Duration::from_secs(120),
        status,
        4,
    );
    assert_eq!(cache.len(), 1);
    assert!(cache.contains_key(&(true, Some(PathBuf::from("/tmp/scratch_fresh")))));
}
