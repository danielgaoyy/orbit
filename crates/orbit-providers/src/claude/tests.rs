use super::*;
use orbit_protocol::ReasoningEffort;
use orbit_shim::ShimWriteHalf;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use std::time::Duration;
use tokio::io::AsyncWriteExt;

pub(super) fn test_claude_cfg(
    fork_sid: Option<&str>,
    native_fork_only: bool,
) -> SessionLaunchConfig {
    SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_claude_fork_test".into(),
        provider: ProviderKind::ClaudeCode,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: std::env::temp_dir().join("orbit_claude_unused.sock"),
        runtime_dir: std::env::temp_dir().join("orbit_claude_test_runtime"),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("sonnet".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: fork_sid.map(ToOwned::to_owned),
        native_fork_only,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: Some(
            "[Prior Conversation Context in this Workspace]\nUser: hi".into(),
        ),
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    }
}

pub(super) fn sample_cfg(fast_mode: bool) -> SessionLaunchConfig {
    SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_claude_test".into(),
        provider: ProviderKind::ClaudeCode,
        executable: PathBuf::from("/usr/bin/claude"),
        orbit_exe: PathBuf::from("/usr/bin/orbit"),
        shim_socket: PathBuf::from("/tmp/claude.sock"),
        runtime_dir: std::env::temp_dir().join("orbit_claude_sample_runtime"),
        cwd: PathBuf::from("/repo"),
        extra_dirs: Vec::new(),
        attachments_dir: None,
        model: Some("claude-opus-4-6".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode,
        mode: SessionMode::AcceptEdits,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: Vec::new(),
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    }
}

async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
    let frame = ShimFrame::StdoutLine {
        seq: Some(*seq),
        line: v.to_string(),
    };
    *seq += 1;
    let mut enc = serde_json::to_string(&frame).expect("enc");
    enc.push('\n');
    let _ = wh.write_all(enc.as_bytes()).await;
    let _ = wh.flush().await;
}

mod control;
mod turns;

#[test]
fn build_claude_user_frame_omits_empty_session_id() {
    let frame_empty = build_claude_user_frame("", Vec::new(), false);
    assert!(frame_empty.get("session_id").is_none());

    let frame_set = build_claude_user_frame("forked-sess-456", Vec::new(), true);
    assert_eq!(
        frame_set.get("session_id").and_then(|v| v.as_str()),
        Some("forked-sess-456")
    );
    assert_eq!(
        frame_set.get("priority").and_then(|v| v.as_str()),
        Some("next")
    );
}

#[tokio::test]
async fn claude_fork_aborts_when_init_returns_parent_session_id() {
    use orbit_shim::ShimListener;

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_claude_fork_guard_{}.sock",
        Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock claude shim");

    let server = tokio::spawn(async move {
        let mut stream = listener.accept().await.expect("accept");
        let frames = [
            ShimFrame::AttachAck {
                latest_seq: 0,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: false,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            },
            ShimFrame::StdoutLine {
                seq: Some(1),
                line: json!({
                    "type": "system",
                    "subtype": "init",
                    "session_id": "parent-sess-999",
                    "model": "sonnet"
                })
                .to_string(),
            },
        ];
        for f in frames {
            let mut enc = serde_json::to_string(&f).expect("encode");
            enc.push('\n');
            let _ = stream.write_all(enc.as_bytes()).await;
        }
        let _ = stream.flush().await;
        tokio::time::sleep(Duration::from_millis(200)).await;
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (_cmd_tx, cmd_rx) = mpsc::channel(8);
    let (evt_tx, mut evt_rx) = mpsc::channel(16);
    let mut cfg = test_claude_cfg(Some("parent-sess-999"), true);
    cfg.shim_socket = sock_path.clone();

    let actor = tokio::spawn(run_claude_actor(
        cfg,
        String::new(),
        shim,
        false,
        true,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    ));

    let mut saw_session_init = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await {
        if matches!(ev, DriverEvent::SessionInitialized { .. }) {
            saw_session_init = true;
        }
    }
    assert!(
        !saw_session_init,
        "Claude fork must NEVER emit SessionInitialized when init returns parent session_id"
    );
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn sanitize_claude_visible_text_borrows_clean_prose_and_filters_diagnostics() {
    let clean = "\nHello from Claude!\n\nParagraph 2.\n";
    match super::sanitize_claude_visible_text(clean) {
        std::borrow::Cow::Borrowed(slice) => {
            assert_eq!(slice, "Hello from Claude!\n\nParagraph 2.");
        }
        std::borrow::Cow::Owned(_) => {
            panic!("tag-free prose must take zero-allocation Cow::Borrowed fast path")
        }
    }

    let noisy = "\n[ede_diagnostic] trace\n\nFirst line\n\nInterrupted by user.\nSecond line\n[Request interrupted by user for tool use]\n";
    let filtered = super::sanitize_claude_visible_text(noisy);
    assert_eq!(filtered.as_ref(), "First line\n\nSecond line");

    let crlf = "\r\nLine A\r\nLine B\r\n";
    let crlf_clean = super::sanitize_claude_visible_text(crlf);
    assert_eq!(crlf_clean.as_ref(), "Line A\nLine B");
}
