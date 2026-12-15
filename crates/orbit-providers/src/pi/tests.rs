use super::commands::prepend_handoff_context;
use super::*;
use crate::driver::OrbitMcpLaunchSpec;
#[cfg(unix)]
use crate::driver::PromptOrigin;
#[cfg(unix)]
use orbit_protocol::{ActiveTurnBehavior, ToolCallDetail, ToolCallStatus};
use orbit_protocol::{ProviderKind, ReasoningEffort};
#[cfg(unix)]
use orbit_shim::{ShimFrame, ShimSpawnSpec};
use serde_json::Value;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::AtomicU64;
#[cfg(unix)]
use std::time::Duration;
use uuid::Uuid;

#[cfg(unix)]
fn write_mock_script(dir: &Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    std::fs::write(&path, body).expect("write mock script");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
        .expect("chmod mock script");
    path
}

#[cfg(unix)]
async fn start_inprocess_shim(
    sock_path: PathBuf,
    spec: ShimSpawnSpec,
) -> (tokio::task::JoinHandle<()>, ShimClient) {
    let sock_bg = sock_path.clone();
    let (err_tx, mut err_rx) = tokio::sync::oneshot::channel::<String>();
    let handle = tokio::spawn(async move {
        if let Err(err) = orbit_shim::run_shim(&sock_bg, spec).await {
            let _ = err_tx.send(err.to_string());
        }
    });
    for _ in 0..400 {
        if let Ok(err) = err_rx.try_recv() {
            panic!("in-process orbit shim exited before ready: {err}");
        }
        if sock_path.exists()
            && let Ok(client) = ShimClient::connect(&sock_path).await
        {
            return (handle, client);
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    panic!("timed out waiting for in-process orbit shim socket");
}

fn make_test_cfg(
    agent_id: &str,
    script: &Path,
    sock_path: &Path,
    cwd: &Path,
    seq_tracker: Arc<AtomicU64>,
) -> SessionLaunchConfig {
    SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: agent_id.to_string(),
        provider: ProviderKind::Pi,
        executable: script.to_path_buf(),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.to_path_buf(),
        runtime_dir: cwd.to_path_buf(),
        cwd: cwd.to_path_buf(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("anthropic/claude-sonnet-4-5".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: seq_tracker,
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    }
}

#[test]
fn pi_spawn_spec_includes_rpc_session_model_thinking_and_handoff() {
    let seq = Arc::new(AtomicU64::new(0));
    let mut cfg = make_test_cfg(
        "ag_spec",
        Path::new("/usr/local/bin/pi"),
        Path::new("/tmp/pi.sock"),
        Path::new("/tmp"),
        seq,
    );
    cfg.resume_session_id = Some("/tmp/prev.jsonl".into());
    cfg.system_prompt_append = Some("Be concise".into());

    let with_resume = build_pi_spawn_spec(&cfg, true, None);
    assert_eq!(
        with_resume.args,
        vec![
            "--mode",
            "rpc",
            "--session",
            "/tmp/prev.jsonl",
            "--model",
            "anthropic/claude-sonnet-4-5",
            "--thinking",
            "high",
            "--append-system-prompt",
            "Be concise",
        ]
    );
    assert_eq!(
        with_resume.env.get("NO_COLOR").map(String::as_str),
        Some("1")
    );

    let without_resume = build_pi_spawn_spec(&cfg, false, None);
    assert!(!without_resume.args.contains(&"--session".to_string()));

    let combined = prepend_handoff_context(
        Some("[Prior Conversation Context in this Workspace]\nPrev".into()),
        "Continue",
    );
    assert!(combined.contains("[Prior Conversation Context in this Workspace]"));
    assert!(combined.ends_with("Continue"));
    assert_eq!(
        prepend_handoff_context(
            Some("[Prior Conversation Context in this Workspace]\nPrev".into()),
            &combined
        ),
        combined
    );
}

#[cfg(unix)]
#[tokio::test]
async fn pi_rpc_streams_thinking_text_tools_steer_abort_and_config_over_shim() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_pi_test_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let log_file = tmp.join("received_commands.log");
    let sock_path = tmp.join("pi.sock");

    let mock_script = write_mock_script(
        &tmp,
        "mock_pi.sh",
        &format!(
            r#"#!/bin/sh
LOG="{}"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  case "$line" in
    *'"type":"get_state"'*)
      printf '%s\n' '{{"type":"response","id":"pi_cmd_1","command":"get_state","success":true,"data":{{"sessionId":"pi-sess-42","sessionFile":"/tmp/pi-sess-42.jsonl","model":{{"provider":"anthropic","id":"claude-sonnet-4-5"}}}}}}'
      ;;
    *'"message":"run demo"'*'"type":"prompt"'*)
      printf '%s\n' '{{"type":"response","command":"prompt","success":true}}'
      printf '%s\n' '{{"type":"agent_start"}}'
      printf '%s\n' '{{"type":"turn_start"}}'
      printf '%s\n' '{{"type":"message_start","message":{{"role":"assistant"}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"thinking_delta","delta":"Checking "}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"thinking_delta","delta":"repo"}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"thinking_end"}}}}'
      printf '%s\n' '{{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{{"command":"echo hi"}}}}'
      printf '%s\n' '{{"type":"tool_execution_update","toolCallId":"call_1","toolName":"bash","partialResult":{{"content":[{{"type":"text","text":"hi"}}]}} }}'
      printf '%s\n' '{{"type":"tool_execution_end","toolCallId":"call_1","toolName":"bash","result":{{"content":[{{"type":"text","text":"hi\n"}}],"details":{{"exitCode":0}}}},"isError":false}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":"Hello "}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":"from Pi!"}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_end"}}}}'
      printf '%s\n' '{{"type":"message_end","message":{{"role":"assistant","content":[{{"type":"text","text":"Hello from Pi!"}}]}}}}'
      printf '%s\n' '{{"type":"turn_end"}}'
      printf '%s\n' '{{"type":"agent_end"}}'
      ;;
    *'"message":"long task"'*'"type":"prompt"'*)
      printf '%s\n' '{{"type":"response","command":"prompt","success":true}}'
      printf '%s\n' '{{"type":"agent_start"}}'
      printf '%s\n' '{{"type":"turn_start"}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":"Working..."}}}}'
      ;;
    *'"type":"steer"'*)
      printf '%s\n' '{{"type":"response","command":"steer","success":true}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":" steered!"}}}}'
      ;;
    *'"type":"abort"'*)
      printf '%s\n' '{{"type":"response","command":"abort","success":true}}'
      printf '%s\n' '{{"type":"turn_end"}}'
      printf '%s\n' '{{"type":"agent_end"}}'
      ;;
    *'"type":"set_model"'*)
      printf '%s\n' '{{"type":"response","command":"set_model","success":true}}'
      ;;
    *'"type":"set_thinking_level"'*)
      printf '%s\n' '{{"type":"response","command":"set_thinking_level","success":true}}'
      ;;
  esac
done
"#,
            log_file.display()
        ),
    );

    let seq_tracker = Arc::new(AtomicU64::new(0));
    let cfg = make_test_cfg(
        "ag_pi_1",
        &mock_script,
        &sock_path,
        &tmp,
        Arc::clone(&seq_tracker),
    );
    let spec = build_pi_spawn_spec(&cfg, true, None);
    let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;

    let (cmd_tx, cmd_rx) = mpsc::channel(32);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let actor = tokio::spawn(run_pi_actor(cfg, shim_client, false, cmd_rx, evt_tx));

    // 1. Boot: SessionInitialized + Idle
    let mut init_ref = None;
    let mut init_model = None;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized {
                persistence_ref,
                model,
            } => {
                init_ref = Some(persistence_ref);
                init_model = model;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(init_ref.as_deref(), Some("/tmp/pi-sess-42.jsonl"));
    assert_eq!(init_model.as_deref(), Some("anthropic/claude-sonnet-4-5"));

    // 2. First turn: thinking, tool call start/update/end, streaming text -> finalized text -> Idle
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_1".into(),
            prompt: "run demo".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut last_thinking = String::new();
    let mut saw_tool_running = false;
    let mut saw_tool_completed = false;
    let mut final_text = String::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn 1 timeout")
            .expect("ev");
        match ev {
            DriverEvent::ThinkingText { text, .. } => last_thinking = text,
            DriverEvent::ToolCall {
                call_id,
                status,
                detail:
                    ToolCallDetail::Shell {
                        command, exit_code, ..
                    },
                ..
            } => {
                assert_eq!(call_id, "call_1");
                assert_eq!(command, "echo hi");
                if status == ToolCallStatus::Running {
                    saw_tool_running = true;
                } else if status == ToolCallStatus::Completed {
                    saw_tool_completed = true;
                    assert_eq!(exit_code, Some(0));
                }
            }
            DriverEvent::AssistantText {
                text,
                streaming: false,
                ..
            } => {
                final_text = text;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(last_thinking, "Checking repo");
    assert!(saw_tool_running);
    assert!(saw_tool_completed);
    assert_eq!(final_text, "Hello from Pi!");

    // 3. Config update: bare model inherits cached provider from `get_state`, then explicit `openai/gpt-5`
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: Some("claude-opus-4-5".into()),
            effort: None,
            fast_mode: None,
            ack: None,
        })
        .await
        .expect("set bare model");
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: Some("openai/gpt-5".into()),
            effort: Some(ReasoningEffort::Xhigh),
            fast_mode: None,
            ack: None,
        })
        .await
        .expect("set config");

    // 4. Mid-turn steer + abort
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_2".into(),
            prompt: "long task".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send long task");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("long task start")
            .expect("ev");
        if matches!(
            ev,
            DriverEvent::AssistantText {
                streaming: true,
                ..
            }
        ) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_2_steer".into(),
            prompt: "focus on tests".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send steer");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("steer delta")
            .expect("ev");
        if let DriverEvent::AssistantText { text, .. } = ev
            && text.contains("steered!")
        {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("send abort");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("abort settle")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    assert!(seq_tracker.load(Ordering::Relaxed) >= 10);

    let recorded = std::fs::read_to_string(&log_file).expect("read command log");
    assert!(recorded.contains("\"modelId\":\"claude-opus-4-5\""));
    assert!(recorded.contains("\"provider\":\"anthropic\""));
    assert!(recorded.contains("\"type\":\"set_model\""));
    assert!(recorded.contains("\"provider\":\"openai\""));
    assert!(recorded.contains("\"modelId\":\"gpt-5\""));
    assert!(recorded.contains("\"type\":\"set_thinking_level\""));
    assert!(recorded.contains("\"level\":\"xhigh\""));
    assert!(recorded.contains("\"type\":\"steer\""));
    assert!(recorded.contains("\"type\":\"abort\""));

    let _ = cmd_tx.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn pi_reattach_preserves_cursor_and_continues_in_flight_turn() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_pi_reattach_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock_path = tmp.join("pi_reattach.sock");
    let trigger_file = tmp.join("continue.flag");

    let mock_script = write_mock_script(
        &tmp,
        "mock_pi_reattach.sh",
        &format!(
            r#"#!/bin/sh
FLAG="{}"
while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      printf '%s\n' '{{"type":"response","id":"pi_cmd_1","command":"get_state","success":true,"data":{{"sessionId":"pi-live-99"}}}}'
      ;;
    *'"type":"prompt"'*)
      printf '%s\n' '{{"type":"agent_start"}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":"Before restart."}}}}'
      while [ ! -f "$FLAG" ]; do
        sleep 0.05
      done
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_delta","delta":"After restart."}}}}'
      printf '%s\n' '{{"type":"message_update","assistantMessageEvent":{{"type":"text_end"}}}}'
      printf '%s\n' '{{"type":"agent_end"}}'
      ;;
  esac
done
"#,
            trigger_file.display()
        ),
    );

    let seq_tracker_1 = Arc::new(AtomicU64::new(0));
    let cfg1 = make_test_cfg(
        "ag_pi_reattach",
        &mock_script,
        &sock_path,
        &tmp,
        Arc::clone(&seq_tracker_1),
    );
    let spec = build_pi_spawn_spec(&cfg1, false, None);
    let (shim_task, shim_client_1) = start_inprocess_shim(sock_path.clone(), spec).await;

    let (cmd_tx1, cmd_rx1) = mpsc::channel(16);
    let (evt_tx1, mut evt_rx1) = mpsc::channel(64);
    let actor1 = tokio::spawn(run_pi_actor(cfg1, shim_client_1, false, cmd_rx1, evt_tx1));

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx1
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_reattach".into(),
            prompt: "go".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
            .await
            .expect("pre-restart delta")
            .expect("ev");
        if let DriverEvent::AssistantText { text, .. } = ev
            && text == "Before restart."
        {
            break;
        }
    }

    let saved_seq = seq_tracker_1.load(Ordering::Relaxed);
    assert!(saved_seq > 0);
    drop(cmd_tx1);
    let _ = tokio::time::timeout(Duration::from_secs(2), actor1).await;

    let shim_client_2 = orbit_shim::connect_existing_shim_after(&sock_path, Some(saved_seq))
        .await
        .expect("reattach existing shim");
    let seq_tracker_2 = Arc::new(AtomicU64::new(saved_seq));
    let mut cfg2 = make_test_cfg(
        "ag_pi_reattach",
        &mock_script,
        &sock_path,
        &tmp,
        Arc::clone(&seq_tracker_2),
    );
    cfg2.reattach_existing_shim = true;
    cfg2.shim_after_seq = Some(saved_seq);
    cfg2.resume_session_id = Some("pi-live-99".into());
    cfg2.persisted_active_turn_id = Some("turn_reattach".into());
    cfg2.persisted_turn_step_seq = 1;

    let (cmd_tx2, cmd_rx2) = mpsc::channel(16);
    let (evt_tx2, mut evt_rx2) = mpsc::channel(64);
    let actor2 = tokio::spawn(run_pi_actor(cfg2, shim_client_2, true, cmd_rx2, evt_tx2));

    std::fs::write(&trigger_file, b"go").expect("write trigger");

    let mut saw_before_dup = false;
    let mut post_item_id = None;
    let mut post_text = None;
    let mut settled = false;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx2.recv()).await {
        match ev {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                if text.contains("Before restart.") {
                    saw_before_dup = true;
                }
                if !streaming {
                    post_item_id = Some(item_id);
                    post_text = Some(text);
                }
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                settled = true;
                break;
            }
            _ => {}
        }
    }

    assert!(
        !saw_before_dup,
        "cursor-aware shim reattach must not duplicate pre-restart deltas"
    );
    assert_eq!(post_item_id.as_deref(), Some("pi_msg_turn_reattach_2"));
    assert_eq!(post_text.as_deref(), Some("After restart."));
    assert!(settled);
    assert!(seq_tracker_2.load(Ordering::Relaxed) > saved_seq);

    let _ = cmd_tx2.send(DriverCommand::Shutdown).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor2).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    let _ = std::fs::remove_dir_all(&tmp);
}

#[cfg(unix)]
#[tokio::test]
async fn pi_queue_steer_and_interrupt_and_drain_queue_delivery_lifecycle() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_pi_deliv_{}.sock",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let cmds_seen: Arc<tokio::sync::Mutex<Vec<(String, String)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let cmds_bg = Arc::clone(&cmds_seen);
    let (release_t1_tx, mut release_t1_rx) = mpsc::channel::<()>(2);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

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

        let mut holding_slow = false;
        loop {
            tokio::select! {
                _ = release_t1_rx.recv() => {
                    if holding_slow {
                        holding_slow = false;
                        send_stdout(&mut wh, &mut seq, json!({ "type": "agent_end" })).await;
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                    let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    match ty {
                        "get_state" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "response",
                                    "id": val["id"],
                                    "command": "get_state",
                                    "success": true,
                                    "data": { "sessionId": "pi-deliv-1" }
                                }),
                            )
                            .await;
                        }
                        "prompt" => {
                            let msg = val
                                .get("message")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            cmds_bg.lock().await.push(("prompt".into(), msg.clone()));
                            send_stdout(&mut wh, &mut seq, json!({ "type": "agent_start" }))
                                .await;
                            if msg.starts_with("SLOW_") {
                                holding_slow = true;
                            } else {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({ "type": "agent_end" }),
                                )
                                .await;
                            }
                        }
                        "steer" => {
                            let msg = val
                                .get("message")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            cmds_bg.lock().await.push(("steer".into(), msg));
                        }
                        "abort" => {
                            cmds_bg.lock().await.push(("abort".into(), String::new()));
                            if holding_slow {
                                holding_slow = false;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({ "type": "agent_end" }),
                                )
                                .await;
                            }
                        }
                        other => {
                            cmds_bg.lock().await.push((other.into(), String::new()));
                        }
                    }
                }
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(32);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let cfg = make_test_cfg(
        "ag_pi_deliv",
        Path::new("/bin/true"),
        &sock_path,
        &std::env::temp_dir(),
        Arc::new(AtomicU64::new(0)),
    );
    let actor = tokio::spawn(run_pi_actor(cfg, shim, false, cmd_rx, evt_tx));

    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::Idle)
        ) {
            break;
        }
    }

    // 1. Slow turn -> Queue held in driver (not follow_up!) + native Steer -> natural settle drains Queue
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "SLOW_1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t1");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_q1".into(),
            prompt: "Q1".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_q1".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("q1");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_s1".into(),
            prompt: "STEER_1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_s1".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("s1");
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert!(
        !cmds_seen
            .lock()
            .await
            .iter()
            .any(|(c, _)| c == "abort" || c == "follow_up"),
        "Queue must stay in driver until agent_end; Steer must not abort"
    );

    release_t1_tx.send(()).await.expect("release");
    let mut q1_states = Vec::new();
    let mut s1_states = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("idle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } => {
                if message_ids == vec!["msg_q1".to_string()] {
                    q1_states.push(status);
                } else if message_ids == vec!["msg_s1".to_string()] {
                    s1_states.push(status);
                }
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if q1_states.contains(&AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(
        s1_states,
        vec![
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );
    assert_eq!(
        q1_states,
        vec![
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );

    // 2. InterruptAndDrainQueue sends abort and preserves FIFO queue
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "SLOW_2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t2");
    tokio::time::sleep(Duration::from_millis(40)).await;
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_q2".into(),
            prompt: "Q2".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_q2".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("q2");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_q3".into(),
            prompt: "Q3".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_q3".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("q3");
    cmd_tx
        .send(DriverCommand::InterruptAndDrainQueue)
        .await
        .expect("interrupt drain");

    let mut q3_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("idle 2")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } => {
                assert_ne!(status, AgentMessageDeliveryStatus::Dropped);
                if message_ids == vec!["msg_q3".to_string()]
                    && status == AgentMessageDeliveryStatus::Settled
                {
                    q3_settled = true;
                }
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if q3_settled => break,
            _ => {}
        }
    }
    assert_eq!(
        *cmds_seen.lock().await,
        vec![
            ("prompt".into(), "SLOW_1".into()),
            ("steer".into(), "STEER_1".into()),
            ("prompt".into(), "Q1".into()),
            ("prompt".into(), "SLOW_2".into()),
            ("abort".into(), String::new()),
            ("prompt".into(), "Q2".into()),
            ("prompt".into(), "Q3".into()),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn pi_mcp_config_writes_0600_file_sets_env_and_cleanup_paths_without_argv_secrets_and_reaps_stale()
{
    let root = std::env::temp_dir().join(format!("orbit-pi-mcp-test-{}", Uuid::new_v4()));
    let runtime_dir = root.join("runtime");
    let mcp = OrbitMcpLaunchSpec {
        server_name: "orbit".to_string(),
        http_url: "http://127.0.0.1:6868/mcp/agents?caller_agent_id=ag_pi_sec".to_string(),
        bearer_token: "super-secret-pi-token-98765".to_string(),
        stdio_command: PathBuf::from("/usr/local/bin/orbit"),
        stdio_args: vec!["mcp".to_string()],
    };

    let guard = write_pi_mcp_config_file(&runtime_dir, "ag_pi_sec", &mcp)
        .expect("write private pi MCP config");
    let cfg_path = guard.path().expect("guard path").to_path_buf();
    assert!(cfg_path.is_absolute(), "MCP config path must be absolute");
    assert!(cfg_path.exists());
    let file_name = cfg_path
        .file_name()
        .and_then(|n| n.to_str())
        .expect("file name");
    assert!(
        file_name.starts_with("mcp-pi-ag_pi_sec-") && file_name.ends_with(".json"),
        "unexpected file name: {file_name}"
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let file_mode = std::fs::metadata(&cfg_path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(file_mode, 0o600, "pi MCP config must be 0600");
        let dir_mode = std::fs::metadata(&runtime_dir)
            .expect("dir metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700, "runtime dir must be 0700");
    }

    let content: Value = serde_json::from_str(
        &std::fs::read_to_string(&cfg_path).expect("read written pi MCP json"),
    )
    .expect("parse written pi MCP json");
    assert_eq!(
        content
            .pointer("/mcpServers/orbit/url")
            .and_then(Value::as_str),
        Some(mcp.http_url.as_str())
    );
    assert_eq!(
        content
            .pointer("/mcpServers/orbit/headers/Authorization")
            .and_then(Value::as_str),
        Some("Bearer super-secret-pi-token-98765")
    );

    let seq = Arc::new(AtomicU64::new(0));
    let mut cfg = make_test_cfg(
        "ag_pi_sec",
        Path::new("/usr/local/bin/pi"),
        Path::new("/tmp/pi-sec.sock"),
        &root,
        seq,
    );
    cfg.mcp_spec = Some(mcp.clone());
    let spec = build_pi_spawn_spec(&cfg, false, Some(&cfg_path));
    for arg in &spec.args {
        assert!(
            !arg.contains(&mcp.bearer_token) && !arg.contains("Authorization"),
            "bearer token must never appear in pi argv: {arg}"
        );
    }
    assert_eq!(
        spec.env.get("ORBIT_MCP_CONFIG").map(String::as_str),
        Some(cfg_path.to_string_lossy().as_ref())
    );
    assert_eq!(
        spec.env.get("PI_MCP_CONFIG").map(String::as_str),
        Some(cfg_path.to_string_lossy().as_ref())
    );
    assert_eq!(spec.cleanup_paths, vec![cfg_path.clone()]);

    // Dropping an armed guard cleans up the file (simulating spawn failure).
    drop(guard);
    assert!(!cfg_path.exists(), "dropping armed guard must unlink file");

    // Disarmed guard leaves file for shim cleanup & startup reaper tests.
    let mut keep_guard =
        write_pi_mcp_config_file(&runtime_dir, "ag_alive", &mcp).expect("write alive");
    let keep_path = keep_guard.path().expect("keep path").to_path_buf();
    keep_guard.disarm();

    let mut stale_guard =
        write_pi_mcp_config_file(&runtime_dir, "ag_dead", &mcp).expect("write dead");
    let stale_path = stale_guard.path().expect("stale path").to_path_buf();
    stale_guard.disarm();

    let candidates = snapshot_pi_mcp_config_files(&runtime_dir);
    assert_eq!(candidates.len(), 2);

    // A fresh file written after snapshot for the same dead id must NEVER be reaped.
    let mut fresh_guard =
        write_pi_mcp_config_file(&runtime_dir, "ag_dead", &mcp).expect("write fresh");
    let fresh_path = fresh_guard.path().expect("fresh path").to_path_buf();
    fresh_guard.disarm();

    let surviving: HashSet<String> = ["ag_alive".to_string()].into_iter().collect();
    let reaped = reap_snapshotted_pi_mcp_configs(&candidates, &surviving);
    assert_eq!(reaped, 1);
    assert!(keep_path.exists());
    assert!(!stale_path.exists());
    assert!(fresh_path.exists());

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn pi_spawn_spec_passes_session_dir_and_strips_internal_marker() {
    let root = std::env::temp_dir().join(format!("orbit_pi_sdir_{}", Uuid::new_v4()));
    std::fs::create_dir_all(&root).expect("mkdir");
    let sock = root.join("shim.sock");
    let seq = Arc::new(AtomicU64::new(0));
    let mut cfg = make_test_cfg("ag_sdir", &root.join("mock-pi"), &sock, &root, seq);
    cfg.extra_env.insert(
        "ORBIT_PI_SESSION_DIR".into(),
        root.join("slot-sessions").to_string_lossy().to_string(),
    );
    cfg.extra_env.insert(
        "PI_CODING_AGENT_DIR".into(),
        root.join("slot-agent").to_string_lossy().to_string(),
    );
    let spec = build_pi_spawn_spec(&cfg, false, None);
    let pos = spec
        .args
        .iter()
        .position(|a| a == "--session-dir")
        .expect("--session-dir arg must be passed");
    assert_eq!(
        spec.args.get(pos + 1).map(String::as_str),
        Some(root.join("slot-sessions").to_string_lossy().as_ref())
    );
    assert!(
        !spec.env.contains_key("ORBIT_PI_SESSION_DIR"),
        "internal ORBIT_PI_SESSION_DIR marker must not leak into child env"
    );
    assert!(spec.env.contains_key("PI_CODING_AGENT_DIR"));
    let _ = std::fs::remove_dir_all(&root);
}

#[cfg(unix)]
#[tokio::test]
async fn pi_auto_compaction_events_emit_live_and_completed_notices() {
    let tmp = std::env::temp_dir().join(format!(
        "orbit_pi_auto_compact_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");
    let sock_path = tmp.join("pi.sock");
    let mock_script = write_mock_script(
        &tmp,
        "mock_pi_compact.sh",
        r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      printf '%s\n' '{"type":"response","id":"pi_cmd_1","command":"get_state","success":true,"data":{"sessionId":"pi-sess-compact"}}'
      ;;
    *'"message":"compact auto"'*'"type":"prompt"'*)
      printf '%s\n' '{"type":"response","command":"prompt","success":true}'
      printf '%s\n' '{"type":"agent_start"}'
      printf '%s\n' '{"type":"auto_compaction_start","reason":"threshold"}'
      printf '%s\n' '{"type":"auto_compaction_end","aborted":false,"tokensBefore":142000}'
      printf '%s\n' '{"type":"auto_compaction_start","reason":"threshold"}'
      printf '%s\n' '{"type":"auto_compaction_end","aborted":true,"tokensBefore":140000}'
      printf '%s\n' '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Done."}]}}'
      printf '%s\n' '{"type":"turn_end"}'
      printf '%s\n' '{"type":"agent_end"}'
      ;;
  esac
done
"#,
    );

    let seq_tracker = Arc::new(AtomicU64::new(0));
    let cfg = make_test_cfg(
        "ag_pi_compact",
        &mock_script,
        &sock_path,
        &tmp,
        Arc::clone(&seq_tracker),
    );
    let spec = build_pi_spawn_spec(&cfg, true, None);
    let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;

    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let actor = tokio::spawn(run_pi_actor(cfg, shim_client, false, cmd_rx, evt_tx));

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_compact".into(),
            prompt: "compact auto".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_compact".into()],
            message_id: Some("msg_compact".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut events = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        let is_idle = matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle));
        events.push(ev);
        if is_idle {
            break;
        }
    }

    let live_count = events
        .iter()
        .filter(|e| matches!(e, DriverEvent::Notice { level, .. } if level == "compaction_live"))
        .count();
    assert_eq!(live_count, 2);

    let done_msgs: Vec<&str> = events
        .iter()
        .filter_map(|e| match e {
            DriverEvent::Notice { level, message } if level == "compaction" => {
                Some(message.as_str())
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        done_msgs,
        vec!["Context compacted automatically (from 142k tokens)"]
    );
    assert!(events.iter().any(|e| matches!(
        e,
        DriverEvent::ContextTelemetry {
            prompt_tokens: 0,
            ..
        }
    )));

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    shim_task.abort();
    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn try_build_pi_spawn_spec_unwraps_node_cmd_for_multiline_prompt_and_rejects_raw_batch() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_pi_win_launch_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let cli_dir = dir
        .join("node_modules")
        .join("@mariozechner")
        .join("pi-coding-agent")
        .join("dist");
    std::fs::create_dir_all(&cli_dir).expect("mkdir");
    let node_exe = dir.join("node.exe");
    let cli_js = cli_dir.join("cli.js");
    let pi_cmd = dir.join("pi.cmd");
    let raw_batch = dir.join("pi-raw.cmd");
    std::fs::write(&node_exe, "MZ").expect("write node.exe");
    std::fs::write(&cli_js, "console.log('pi');").expect("write cli.js");
    std::fs::write(
        &pi_cmd,
        "@ECHO off\r\n\"%~dp0\\node.exe\" \"%~dp0\\node_modules\\@mariozechner\\pi-coding-agent\\dist\\cli.js\" %*\r\n",
    )
    .expect("write pi.cmd");
    std::fs::write(&raw_batch, "@echo off\r\necho custom %*\r\n").expect("write pi-raw.cmd");

    let mut cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_pi_win".into(),
        provider: ProviderKind::Pi,
        executable: pi_cmd,
        orbit_exe: PathBuf::from("orbit"),
        shim_socket: dir.join("pi.sock"),
        runtime_dir: dir.clone(),
        cwd: dir.clone(),
        extra_dirs: Vec::new(),
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: Some("Line 1\nLine 2\r\nLine 3".into()),
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: Vec::new(),
        persisted_deferred_prompts: Vec::new(),
        persisted_settled_turn_ids: HashSet::new(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: Vec::new(),
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    // 1. Standard npm `.cmd` shim unwraps to `node.exe` and accepts multiline system prompt
    let spec = try_build_pi_spawn_spec(&cfg, false, None).expect("unwrapped node spec");
    assert_eq!(spec.program, node_exe.to_string_lossy());
    assert_eq!(
        spec.args.first().map(String::as_str),
        Some(cli_js.to_string_lossy().as_ref())
    );
    assert!(spec.args.iter().any(|a| a == "Line 1\nLine 2\r\nLine 3"));

    // 2. Non-Node raw `.cmd` returns an actionable error on multiline system prompt
    cfg.executable = raw_batch;
    let err = try_build_pi_spawn_spec(&cfg, false, None)
        .expect_err("raw batch wrapper must reject multiline system prompt");
    assert!(err.contains("cmd.exe"));

    let _ = std::fs::remove_dir_all(&dir);
}
