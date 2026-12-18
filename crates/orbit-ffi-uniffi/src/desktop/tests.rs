//! Integration & unit tests for the `--features desktop-ffi` native bridge.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::desktop::FfiDesktopOpenRequest;
use crate::{FfiOrbitError, OrbitMobileCore};

struct TempDirGuard(PathBuf);
impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir(prefix: &str) -> TempDirGuard {
    let dir = std::env::temp_dir().join(format!(
        "{prefix}-{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    TempDirGuard(dir)
}

#[test]
fn open_desktop_enforces_exclusive_lock_key_seed_and_structured_errors() {
    let dir = temp_dir("orbit-ffi-desktop-open");
    let legacy_path = dir.0.join("desktop-client.sqlite");
    let macos_path = dir.0.join("macos-client.sqlite");

    // Seed a legacy unkeyed database.
    let legacy = OrbitMobileCore::open(legacy_path.to_string_lossy().into_owned()).expect("legacy");
    drop(legacy);

    let key = vec![0x33u8; 32];
    let core = OrbitMobileCore::open_desktop(FfiDesktopOpenRequest {
        db_path: macos_path.to_string_lossy().into_owned(),
        auto_discover_local_daemon: false,
        master_key_bytes: Some(key.clone()),
        require_exclusive_lock: true,
        lock_retry_timeout_ms: None,
        backup_seed_from: Some(legacy_path.to_string_lossy().into_owned()),
        worker_threads: Some(4),
    })
    .expect("open_desktop");

    assert_eq!(core.inner.configured_worker_threads(), 4);

    // Second open_desktop without retry fails closed with structured DATABASE_LOCKED prefix.
    let locked_err = OrbitMobileCore::open_desktop(FfiDesktopOpenRequest {
        db_path: macos_path.to_string_lossy().into_owned(),
        auto_discover_local_daemon: false,
        master_key_bytes: Some(key.clone()),
        require_exclusive_lock: true,
        lock_retry_timeout_ms: None,
        backup_seed_from: None,
        worker_threads: Some(4),
    })
    .err()
    .expect("second open must fail");
    let FfiOrbitError::Core { detail } = locked_err;
    assert!(
        detail.starts_with("DATABASE_LOCKED: "),
        "expected DATABASE_LOCKED prefix, got: {detail}"
    );

    // Desktop bridge queries work on non-mobile host.
    let bridge = core.desktop_bridge();
    let machine = bridge
        .get_local_machine_info()
        .expect("get_local_machine_info");
    assert!(!machine.os_arch.is_empty());
    let editors = bridge
        .list_external_editors()
        .expect("list_external_editors");
    assert!(!editors.is_empty());

    drop(bridge);
    drop(core);

    // Unkeyed open_desktop of keyed DB returns structured MASTER_KEY_REQUIRED prefix.
    let unkeyed_err = OrbitMobileCore::open_desktop(FfiDesktopOpenRequest {
        db_path: macos_path.to_string_lossy().into_owned(),
        auto_discover_local_daemon: false,
        master_key_bytes: None,
        require_exclusive_lock: true,
        lock_retry_timeout_ms: None,
        backup_seed_from: None,
        worker_threads: None,
    })
    .err()
    .expect("unkeyed open must fail");
    let FfiOrbitError::Core { detail } = unkeyed_err;
    assert!(
        detail.starts_with("MASTER_KEY_REQUIRED: "),
        "expected MASTER_KEY_REQUIRED prefix, got: {detail}"
    );
}

#[test]
fn open_desktop_reports_seed_failed_prefix_for_corrupt_source() {
    let dir = temp_dir("orbit-ffi-desktop-corrupt");
    let corrupt_src = dir.0.join("corrupt.sqlite");
    let dst = dir.0.join("macos-client.sqlite");
    std::fs::write(&corrupt_src, b"not-a-sqlite-file").expect("write corrupt");

    let err = OrbitMobileCore::open_desktop(FfiDesktopOpenRequest {
        db_path: dst.to_string_lossy().into_owned(),
        auto_discover_local_daemon: false,
        master_key_bytes: Some(vec![0x11u8; 32]),
        require_exclusive_lock: true,
        lock_retry_timeout_ms: None,
        backup_seed_from: Some(corrupt_src.to_string_lossy().into_owned()),
        worker_threads: None,
    })
    .err()
    .expect("corrupt seed must fail");
    let FfiOrbitError::Core { detail } = err;
    assert!(
        detail.starts_with("SEED_FAILED: "),
        "expected SEED_FAILED prefix, got: {detail}"
    );
}

#[test]
fn terminal_byte_stream_pulls_timeout_and_close_wakes_blocked_waiter_immediately() {
    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();
    let stream = bridge
        .open_terminal_byte_stream("host-a".into(), "term-1".into(), Some(1))
        .expect("open stream");

    assert_eq!(core.inner.active_terminal_binary_subscriber_count(), 1);
    assert!(!stream.is_closed());

    // Short timeout with no inbound bytes yields Ok(None).
    let timed_out = stream.next_chunk(20).expect("timeout poll");
    assert_eq!(timed_out, None);

    // Closing from another thread wakes a long-blocking next_chunk immediately (lock-free).
    let stream_bg = Arc::clone(&stream);
    let started = Instant::now();
    let closer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(40));
        stream_bg.close();
    });
    let closed_chunk = stream
        .next_chunk(5_000)
        .expect("close wake")
        .expect("closed marker chunk");
    closer.join().expect("closer thread");

    assert!(closed_chunk.closed);
    assert!(closed_chunk.bytes.is_empty());
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "close() must wake next_chunk immediately without waiting for timeout"
    );
    assert!(stream.is_closed());
    assert_eq!(core.inner.active_terminal_binary_subscriber_count(), 0);
}

#[test]
fn desktop_bridge_enforces_concurrent_reader_slot_zero_and_local_open_gates() {
    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();

    // Slots outside 1..=250 are rejected rather than silently remapped.
    for invalid_slot in [0u8, 251u8] {
        assert!(
            bridge
                .write_terminal_input_bytes("host-a".into(), invalid_slot, b"ls\n".to_vec())
                .is_err()
        );
        assert!(
            bridge
                .resize_terminal_slot_checked("host-a".into(), invalid_slot, 80, 24)
                .is_err()
        );
    }

    // Non-local host external file open fails closed.
    let open_err = bridge
        .open_local_file_externally("remote-host".into(), "/".into(), "/etc/hosts".into())
        .expect_err("remote host external open must fail");
    let FfiOrbitError::Core { detail } = open_err;
    assert!(detail.contains("local host"));

    // Empty host_id rejected on mutating settings endpoints.
    assert!(bridge.delete_profile("  ".into(), "p1".into()).is_err());
    assert!(
        bridge
            .add_connected_host("".into(), None, "orbit://pair/abc".into(), None, None)
            .is_err()
    );

    // Concurrent `next_chunk` on the same stream fails fast with CONCURRENT_READER.
    let stream = bridge
        .open_terminal_byte_stream("host-a".into(), "term-concurrent".into(), Some(1))
        .expect("open stream");
    let s1 = Arc::clone(&stream);
    let s2 = Arc::clone(&stream);
    let reader = std::thread::spawn(move || s1.next_chunk(500));
    std::thread::sleep(Duration::from_millis(30));
    let concurrent_err = s2
        .next_chunk(500)
        .expect_err("concurrent reader must be rejected");
    let FfiOrbitError::Core { detail } = concurrent_err;
    assert!(
        detail.starts_with("CONCURRENT_READER: "),
        "expected CONCURRENT_READER prefix, got: {detail}"
    );
    stream.close();
    let _ = reader.join();
}

#[test]
fn desktop_json_dto_contract_roundtrip_and_invalid_json_guards() {
    use orbit_protocol::{
        AccountIsolationKind, BrowserPolicyConfig, FimConfig, HookScope, MigrationConflict,
        OrbitPluginUiSlot, OrchestrationConfig, PersonalRouterConfig, ProviderKind, SandboxPolicy,
        VoiceConfig,
    };

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();

    // Canonical Group C/D/E JSON DTOs must round-trip cleanly through serde_json.
    fn assert_roundtrip<T>(value: &T)
    where
        T: serde::Serialize + serde::de::DeserializeOwned + PartialEq + std::fmt::Debug,
    {
        let raw = serde_json::to_string(value).expect("serialize DTO");
        let parsed: T = serde_json::from_str(&raw).expect("deserialize DTO");
        assert_eq!(&parsed, value);
    }

    assert_roundtrip(&FimConfig::default());
    assert_roundtrip(&VoiceConfig::default());
    assert_roundtrip(&BrowserPolicyConfig::default());
    assert_roundtrip(&SandboxPolicy::default());
    assert_roundtrip(&PersonalRouterConfig::default());
    assert_roundtrip(&OrchestrationConfig::default());
    assert_roundtrip(&ProviderKind::ClaudeCode);
    assert_roundtrip(&AccountIsolationKind::EnvDir);
    assert_roundtrip(&HookScope::UserGlobal);
    assert_roundtrip(&MigrationConflict::Skip);
    assert_roundtrip(&OrbitPluginUiSlot::SidePanelTab);

    // Malformed JSON payloads fail closed before any host RPC dispatch.
    let bad_fim = bridge
        .update_fim_config_json("host-a".into(), "{not-json".into())
        .expect_err("malformed FimConfig JSON must fail");
    let FfiOrbitError::Core { detail } = bad_fim;
    assert!(
        detail.contains("FimConfig"),
        "expected typed JSON error detail, got: {detail}"
    );

    let bad_provider = bridge
        .start_account_slot_login_json(
            "host-a".into(),
            "\"not_a_provider\"".into(),
            None,
            None,
            None,
            false,
        )
        .expect_err("unknown ProviderKind JSON must fail");
    let FfiOrbitError::Core { detail } = bad_provider;
    assert!(
        detail.contains("ProviderKind"),
        "expected ProviderKind error detail, got: {detail}"
    );

    let bad_sandbox = bridge
        .update_sandbox_config_json("host-a".into(), Some(r#"{"mode":"invalid_mode"}"#.into()))
        .expect_err("malformed SandboxPolicy JSON must fail");
    let FfiOrbitError::Core { detail } = bad_sandbox;
    assert!(
        detail.contains("SandboxPolicy"),
        "expected SandboxPolicy error detail, got: {detail}"
    );
}

#[cfg(unix)]
#[test]
fn open_term_relay_enforces_handshake_unlinks_socket_and_closes_cleanly() {
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;
    use std::path::Path;

    use orbit_client_core::term_relay::{
        HANDSHAKE_ACK, TAG_DETACH, decode_secret_b64, encode_handshake,
        validate_socket_before_connect,
    };

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();
    let session = bridge
        .open_term_relay("host-a".into(), "term-relay-e2e".into(), Some(2))
        .expect("open_term_relay");

    // Redacted Debug must never expose the auth token.
    let dbg = format!("{session:?}");
    assert!(dbg.contains("<redacted>"));
    assert!(!dbg.contains(&session.auth_token_b64));

    let sock_path = Path::new(&session.socket_path);
    assert!(sock_path.exists());
    assert!(validate_socket_before_connect(sock_path).is_ok());

    // Wrong token must be rejected without closing the listener for the legitimate peer.
    let mut bad = UnixStream::connect(sock_path).expect("connect bad");
    bad.set_read_timeout(Some(Duration::from_secs(2))).ok();
    let bad_frame = encode_handshake(&[0xAAu8; 32]);
    bad.write_all(&bad_frame).expect("write bad");
    bad.flush().ok();
    let mut bad_ack = [0u8; 2];
    assert!(bad.read_exact(&mut bad_ack).is_err());

    // Legitimate peer completes handshake and gets `OK`, after which socket is unlinked.
    let secret = decode_secret_b64(&session.auth_token_b64).expect("decode secret");
    let mut good = UnixStream::connect(sock_path).expect("connect good");
    good.set_read_timeout(Some(Duration::from_secs(2))).ok();
    good.write_all(&encode_handshake(&secret))
        .expect("write good");
    good.flush().expect("flush good");
    let mut ack = [0u8; 2];
    good.read_exact(&mut ack).expect("read ack");
    assert_eq!(&ack, HANDSHAKE_ACK);

    // Wait briefly for server task to unlink the single-use socket.
    let deadline = Instant::now() + Duration::from_secs(2);
    while sock_path.exists() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        !sock_path.exists(),
        "single-use term-relay socket should be unlinked immediately after authorized peer connects"
    );

    // Send graceful TAG_DETACH frame and close relay handle cleanly.
    let detach_frame = [TAG_DETACH, 0, 0, 0, 0];
    let _ = good.write_all(&detach_frame);
    let _ = good.flush();
    bridge.close_term_relay(session.relay_id);
}
