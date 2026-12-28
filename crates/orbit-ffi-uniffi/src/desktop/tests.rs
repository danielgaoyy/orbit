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

#[test]
fn ssh_daemon_upgrade_result_unpacks_version_summary_pair_uri_and_redacts_debug() {
    use crate::desktop::host_ops::format_ssh_daemon_upgrade_result;

    let res = format_ssh_daemon_upgrade_result(
        "  orbit 0.9.4  ".into(),
        Some("  orbit://pair/super-secret-token  ".into()),
    );
    assert_eq!(res.summary, "Upgraded to orbit 0.9.4");
    assert_eq!(res.upgraded_version.as_deref(), Some("orbit 0.9.4"));
    assert_eq!(
        res.pair_uri.as_deref(),
        Some("orbit://pair/super-secret-token")
    );
    let dbg = format!("{res:?}");
    assert!(dbg.contains("<redacted>"));
    assert!(!dbg.contains("super-secret-token"));

    let fallback = format_ssh_daemon_upgrade_result("orbit upgraded".into(), Some("   ".into()));
    assert_eq!(fallback.summary, "Upgraded remote daemon");
    assert_eq!(fallback.upgraded_version, None);
    assert_eq!(fallback.pair_uri, None);
}

#[test]
fn terminal_by_id_resize_and_auto_attach_retry_guards() {
    use crate::desktop::terminal::should_attempt_initial_terminal_attach;

    assert!(should_attempt_initial_terminal_attach(
        "terminal not attached"
    ));
    assert!(!should_attempt_initial_terminal_attach(
        "terminal attachment changed"
    ));
    assert!(!should_attempt_initial_terminal_attach("host not found"));
    assert!(!should_attempt_initial_terminal_attach(""));

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();

    assert!(
        bridge
            .resize_terminal_by_id("".into(), "term-1".into(), 80, 24)
            .is_err()
    );
    assert!(
        bridge
            .resize_terminal_by_id("host-a".into(), "   ".into(), 80, 24)
            .is_err()
    );
    assert!(
        bridge
            .resize_terminal_by_id("host-a".into(), "term-1".into(), 0, u16::MAX)
            .is_ok()
    );

    assert!(
        bridge
            .write_terminal_input_by_id_bytes("".into(), "term-1".into(), b"ls\n".to_vec())
            .is_err()
    );
    assert!(
        bridge
            .write_terminal_input_by_id_bytes("host-a".into(), "term-1".into(), Vec::new())
            .is_ok()
    );
    // Unknown terminal on missing host fails immediately without waiting for the 2s retry loop.
    let started = Instant::now();
    assert!(
        bridge
            .write_terminal_input_by_id_bytes("host-a".into(), "term-unknown".into(), b"hi".into())
            .is_err()
    );
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[test]
fn create_session_with_profile_preserves_profile_id_on_optimistic_agent() {
    use crate::{FfiCreateSessionRequest, FfiProviderKind, FfiSessionMode};

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_prof".into(),
        hostname: "orbit-mac".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(offer.to_qr_uri().expect("uri"))
        .expect("pair host");

    let bridge = core.desktop_bridge();
    let req = FfiCreateSessionRequest {
        host_id: "host_prof".into(),
        cwd: "/tmp/repo".into(),
        extra_dirs: Vec::new(),
        provider: FfiProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: Some("claude-opus-5-5".into()),
        effort: None,
        fast_mode: Some(true),
        mode: FfiSessionMode::Default,
        initial_prompt: "Test profile session".into(),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
        account_slot_id: None,
        command_invocation: None,
    };

    let opt_id = bridge.create_session_with_profile(req.clone(), Some("  prof_reviewer  ".into()));
    let detail = core.inner.host_detail("host_prof").expect("host_detail");
    let created = detail
        .agents
        .iter()
        .find(|a| a.agent_id == opt_id)
        .expect("optimistic agent exists");
    assert_eq!(created.profile_id.as_deref(), Some("prof_reviewer"));

    let blank_opt_id = bridge.create_session_with_profile(req, Some("   ".into()));
    let detail2 = core.inner.host_detail("host_prof").expect("host_detail");
    let created2 = detail2
        .agents
        .iter()
        .find(|a| a.agent_id == blank_opt_id)
        .expect("second optimistic agent exists");
    assert_eq!(created2.profile_id, None);
}

#[test]
fn desktop_multi_thread_btw_json_parsing_and_for_key_methods() {
    use crate::desktop::session_ops::parse_desktop_ask_side_question_request;
    use crate::{FfiSideQuestionEvent, SideQuestionListener};

    struct NoopListener;
    impl SideQuestionListener for NoopListener {
        fn on_side_question_event(&self, _event: FfiSideQuestionEvent) {}
    }

    let rich_json = serde_json::json!({
        "host_id": "  host_1 ",
        "agent_id": "ag_1",
        "cwd": "/repo",
        "provider": "claude_code",
        "question": "Explain this diff",
        "thread_key": "  thread_alpha  ",
        "attachments": [{
            "path": "/tmp/shot.png",
            "display_name": "shot.png",
            "mime_type": "image/png"
        }],
        "quotes": [{
            "label": "src/lib.rs:10",
            "content": "fn main() {}",
            "path": "src/lib.rs",
            "start_line": 10,
            "end_line": 12
        }],
        "force_fresh_fork": true,
        "entry_id": "ent_1"
    })
    .to_string();

    let parsed = parse_desktop_ask_side_question_request(&rich_json).expect("parse rich btw");
    assert_eq!(parsed.host_id, "host_1");
    assert_eq!(parsed.thread_key.as_deref(), Some("thread_alpha"));
    assert_eq!(parsed.attachments.len(), 1);
    assert_eq!(parsed.attachments[0].path, "/tmp/shot.png");
    assert_eq!(parsed.quotes.len(), 1);
    assert_eq!(parsed.quotes[0].label, "src/lib.rs:10");
    assert!(parsed.force_fresh_fork);
    assert_eq!(parsed.context_summary, "");

    // Explicit null values for optional/defaulted fields must deserialize cleanly.
    let null_fields_json = serde_json::json!({
        "host_id": "host_1",
        "cwd": "/repo",
        "provider": "codex",
        "question": "Quick check?",
        "context_summary": null,
        "attachments": null,
        "quotes": null,
        "force_fresh_fork": null,
        "thread_key": null
    })
    .to_string();
    let parsed_nulls =
        parse_desktop_ask_side_question_request(&null_fields_json).expect("parse nulls");
    assert_eq!(parsed_nulls.context_summary, "");
    assert!(parsed_nulls.attachments.is_empty());
    assert!(parsed_nulls.quotes.is_empty());
    assert!(!parsed_nulls.force_fresh_fork);
    assert_eq!(parsed_nulls.thread_key, None);

    // Blank host_id and invalid JSON fail closed.
    let blank_host_json = serde_json::json!({
        "host_id": "   ",
        "cwd": "/repo",
        "provider": "codex",
        "question": "Hi"
    })
    .to_string();
    assert!(parse_desktop_ask_side_question_request(&blank_host_json).is_err());

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();
    assert!(
        bridge
            .ask_side_question_json("{bad".into(), Arc::new(NoopListener))
            .is_err()
    );
    assert!(
        bridge
            .ask_side_question_json(rich_json, Arc::new(NoopListener))
            .is_err()
    );
    assert!(
        bridge
            .get_side_question_thread_for_key_json(" ".into(), None, "/repo".into(), None)
            .is_err()
    );
    assert_eq!(
        bridge
            .get_side_question_thread_for_key_json(
                "host_1".into(),
                Some("ag_1".into()),
                "/repo".into(),
                Some("thread_alpha".into()),
            )
            .expect("unsupported rich side session returns None"),
        None
    );
    assert!(
        bridge
            .reset_side_question_thread_for_key(" ".into(), None, "/repo".into(), None, true)
            .is_err()
    );
    bridge
        .reset_side_question_thread_for_key(
            "host_1".into(),
            Some("ag_1".into()),
            "/repo".into(),
            Some("thread_alpha".into()),
            true,
        )
        .expect("unsupported rich side session reset returns Ok");
}

#[test]
fn desktop_create_schedule_json_supports_new_agent_full_fields_and_existing_agent() {
    use orbit_protocol::{ProviderKind, ScheduleTarget, SessionMode};

    use crate::desktop::session_ops::parse_desktop_create_schedule_request;

    let new_agent_json = serde_json::json!({
        "host_id": "  host_1 ",
        "name": "Nightly Audit",
        "cron_expr": "0 2 * * *",
        "timezone": "UTC",
        "prompt": "Audit repo",
        "target": {
            "type": "new_agent",
            "cwd": "/repo",
            "provider": "claude_code",
            "mode": "plan",
            "mode_exact": true,
            "profile_id": "prof_sec",
            "worktree": true,
            "base_ref": "origin/main",
            "archive_on_finish": false,
            "background": true
        },
        "max_runs": 10
    })
    .to_string();

    let parsed_new = parse_desktop_create_schedule_request(&new_agent_json).expect("new_agent");
    assert_eq!(parsed_new.host_id, "host_1");
    assert_eq!(parsed_new.timezone.as_deref(), Some("UTC"));
    assert_eq!(parsed_new.max_runs, Some(10));
    match parsed_new.target {
        ScheduleTarget::NewAgent(cfg) => {
            assert_eq!(cfg.cwd, "/repo");
            assert_eq!(cfg.provider, ProviderKind::ClaudeCode);
            assert_eq!(cfg.mode, SessionMode::Plan);
            assert!(cfg.mode_exact);
            assert_eq!(cfg.profile_id.as_deref(), Some("prof_sec"));
            assert!(cfg.worktree);
            assert_eq!(cfg.base_ref.as_deref(), Some("origin/main"));
            assert!(!cfg.archive_on_finish);
            assert!(cfg.background);
        }
        other => panic!("expected NewAgent target, got {other:?}"),
    }

    let existing_agent_json = serde_json::json!({
        "host_id": "host_1",
        "name": "Ping existing",
        "cron_expr": "*/30 * * * *",
        "prompt": "Status check",
        "target": {
            "type": "existing_agent",
            "agent_id": "  ag_42  "
        }
    })
    .to_string();

    let parsed_existing =
        parse_desktop_create_schedule_request(&existing_agent_json).expect("existing_agent");
    assert_eq!(
        parsed_existing.target,
        ScheduleTarget::ExistingAgent {
            agent_id: "ag_42".into()
        }
    );

    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();
    bridge
        .create_schedule_json(new_agent_json)
        .expect("create new_agent schedule");
    bridge
        .create_schedule_json(existing_agent_json)
        .expect("create existing_agent schedule");

    assert!(bridge.create_schedule_json("{bad".into()).is_err());
    let empty_existing_id = serde_json::json!({
        "host_id": "host_1",
        "name": "Bad",
        "cron_expr": "* * * * *",
        "prompt": "Hi",
        "target": { "type": "existing_agent", "agent_id": "  " }
    })
    .to_string();
    assert!(bridge.create_schedule_json(empty_existing_id).is_err());
}

#[test]
fn remove_queued_prompt_confirmed_validates_args_and_fails_when_disconnected() {
    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();

    assert!(
        bridge
            .remove_queued_prompt_confirmed(" ".into(), "ag_1".into(), "q_1".into())
            .is_err()
    );
    assert!(
        bridge
            .remove_queued_prompt_confirmed("host_1".into(), "".into(), "q_1".into())
            .is_err()
    );
    assert!(
        bridge
            .remove_queued_prompt_confirmed("host_1".into(), "ag_1".into(), "  ".into())
            .is_err()
    );

    let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keypair");
    let offer = orbit_crypto::PairingOffer {
        host_id: "host_q".into(),
        hostname: "orbit-mac".into(),
        label: None,
        daemon_pubkey_b64: kp.public_key_b64,
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: "secret".into(),
    };
    core.pair_host(offer.to_qr_uri().expect("uri"))
        .expect("pair host");

    let err = bridge
        .remove_queued_prompt_confirmed("host_q".into(), "ag_1".into(), "q_1".into())
        .expect_err("disconnected host must fail confirmed removal");
    let FfiOrbitError::Core { detail } = err;
    assert!(
        detail.contains("disconnected"),
        "expected disconnected error, got: {detail}"
    );
}

#[test]
fn voice_rpc_errors_preserve_structured_json_code_and_message() {
    use orbit_client_core::VoiceRpcError;

    use crate::desktop::workbench::ffi_voice_err;

    let FfiOrbitError::Core { detail } = ffi_voice_err(VoiceRpcError {
        code: "voice_client_tts_required".into(),
        message: "Use client speech synthesis".into(),
    });
    let parsed: VoiceRpcError =
        serde_json::from_str(&detail).expect("ffi_voice_err detail must be valid JSON");
    assert_eq!(parsed.code, "voice_client_tts_required");
    assert_eq!(parsed.message, "Use client speech synthesis");

    // End-to-end voice RPC failure through OrbitDesktopCore preserves structured JSON payload.
    let core = OrbitMobileCore::open_in_memory().expect("in-memory");
    let bridge = core.desktop_bridge();
    let FfiOrbitError::Core { detail } = bridge
        .get_voice_config_json("missing-host".into())
        .expect_err("missing host must return VoiceRpcError JSON");
    let parsed_rpc: VoiceRpcError =
        serde_json::from_str(&detail).expect("voice RPC error detail must parse as VoiceRpcError");
    assert_eq!(parsed_rpc.code, "voice_transport_error");
    assert!(!parsed_rpc.message.is_empty());

    let FfiOrbitError::Core { detail: tts_detail } = bridge
        .synthesize_voice_speech_json("missing-host".into(), "hello".into(), None, None)
        .expect_err("missing host TTS must return VoiceRpcError JSON");
    let parsed_tts: VoiceRpcError =
        serde_json::from_str(&tts_detail).expect("voice TTS error detail must parse as JSON");
    assert_eq!(parsed_tts.code, "voice_transport_error");
}
