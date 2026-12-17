use super::*;

#[cfg(unix)]
#[tokio::test]
async fn codex_turn_start_rpc_error_clears_running_and_startup_interrupt_fires_on_turn_started() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_cdx_err_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let interrupted_turn_ids: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let int_bg = Arc::clone(&interrupted_turn_ids);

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
        }

        let mut turn_start_count = 0u32;
        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                continue;
            };
            let ShimFrame::WriteStdin { line, .. } = frame else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "thread/start" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": req["id"],
                            "result": { "thread": { "id": "thr_err_test" } }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    turn_start_count += 1;
                    if turn_start_count == 1 {
                        // Reject first turn/start with RPC error
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": req["id"],
                                "error": {
                                    "code": -32602,
                                    "message": "Invalid request: missing field `model`"
                                }
                            }),
                        )
                        .await;
                    } else if turn_start_count == 2 {
                        // Delay `turn/started` slightly so Interrupt arrives during startup window
                        tokio::time::sleep(Duration::from_millis(60)).await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": req["id"],
                                "result": {}
                            }),
                        )
                        .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/started",
                                "params": { "turn": { "id": "nat_turn_2" } }
                            }),
                        )
                        .await;
                    }
                }
                "turn/interrupt" => {
                    let tid = req
                        .pointer("/params/turnId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    int_bg.lock().await.push(tid.clone());
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "turn": { "id": tid, "status": "interrupted" } }
                        }),
                    )
                    .await;
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_cdx_err".into(),
        provider: ProviderKind::Codex,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gpt-5.4".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::Plan,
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
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // 1. First `turn/start` returns RPC error -> driver must transition out of Running to Error!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_err_1".into(),
            prompt: "bad turn".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("err wait")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::Error {
            message,
            recoverable,
        }) = ev
        {
            assert!(recoverable);
            assert!(message.contains("missing field"));
            break;
        }
    }

    // 2. Second `turn/start` can now dispatch cleanly (not stuck in Running!), and Interrupt
    // during the `turn/start`..`turn/started` startup window must fire once `turn/started` arrives!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_win_2".into(),
            prompt: "slow startup".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 2");
    // Wait for Running status (meaning `turn/start` was sent, before `turn/started` arrives)
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("running wait")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Running { .. })) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("interrupt during startup window");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("idle wait")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }
    assert_eq!(
        *interrupted_turn_ids.lock().await,
        vec!["nat_turn_2".to_string()],
        "startup-window Interrupt must fire turn/interrupt as soon as turn/started delivers native_turn_id"
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn codex_queue_steer_and_interrupt_and_drain_queue_delivery_lifecycle() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_cdx_deliv_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let interrupt_count = Arc::new(AtomicUsize::new(0));
    let int_bg = Arc::clone(&interrupt_count);
    let steer_count = Arc::new(AtomicUsize::new(0));
    let steer_bg = Arc::clone(&steer_count);
    let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let turns_bg = Arc::clone(&started_turns);
    let (finish_t1_tx, mut finish_t1_rx) = mpsc::channel::<()>(2);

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
        }

        let mut active_nat_tid: Option<String> = None;
        let mut turn_num = 0usize;
        loop {
            tokio::select! {
                _ = finish_t1_rx.recv() => {
                    if let Some(tid) = active_nat_tid.take() {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "turn": { "id": tid, "status": "completed" } }
                            }),
                        )
                        .await;
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw_line)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                        continue;
                    };
                    let Ok(req) = serde_json::from_str::<Value>(&line) else { continue; };
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    match method {
                        "thread/start" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "result": { "thread": { "id": "thr_deliv" } }
                                }),
                            )
                            .await;
                        }
                        "turn/start" => {
                            turn_num += 1;
                            let nat_tid = format!("nat_{turn_num}");
                            let text = req
                                .pointer("/params/input/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            turns_bg.lock().await.push(text.clone());
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "result": { "turn": { "id": nat_tid } }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "turn/started",
                                    "params": { "turn": { "id": nat_tid } }
                                }),
                            )
                            .await;
                            if text.starts_with("SLOW_") {
                                active_nat_tid = Some(nat_tid);
                            } else {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "turn/completed",
                                        "params": { "turn": { "id": nat_tid, "status": "completed" } }
                                    }),
                                )
                                .await;
                            }
                        }
                        "turn/steer" => {
                            steer_bg.fetch_add(1, Ordering::SeqCst);
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "result": {}
                                }),
                            )
                            .await;
                        }
                        "turn/interrupt" => {
                            int_bg.fetch_add(1, Ordering::SeqCst);
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "id": req["id"],
                                    "result": {}
                                }),
                            )
                            .await;
                            if let Some(tid) = active_nat_tid.take() {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "method": "turn/completed",
                                        "params": { "turn": { "id": tid, "status": "interrupted" } }
                                    }),
                                )
                                .await;
                            }
                        }
                        _ => {}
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
    let mut cfg = sample_cfg(false);
    cfg.agent_id = "ag_cdx_deliv".into();
    cfg.shim_socket = sock_path.clone();
    let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));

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

    // 1. Slow turn -> Queue (0 interrupts) + native Steer (0 interrupts) -> natural settle drains Queue
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_s1".into(),
            prompt: "SLOW_1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("slow 1");
    tokio::time::sleep(Duration::from_millis(60)).await;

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
        .expect("queue");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_steer".into(),
            prompt: "NATIVE_STEER".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Agent,
            message_ids: vec!["msg_steer".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("steer");
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(interrupt_count.load(Ordering::SeqCst), 0);
    assert_eq!(steer_count.load(Ordering::SeqCst), 1);

    finish_t1_tx.send(()).await.expect("finish t1");

    let mut q1_events = Vec::new();
    let mut steer_events = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("phase 1 settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status,
                ..
            } => {
                if message_ids == vec!["msg_q1".to_string()] {
                    q1_events.push(status);
                } else if message_ids == vec!["msg_steer".to_string()] {
                    steer_events.push(status);
                }
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if q1_events.contains(&AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(interrupt_count.load(Ordering::SeqCst), 0);
    assert_eq!(
        steer_events,
        vec![
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );
    assert_eq!(
        q1_events,
        vec![
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );

    // 2. InterruptAndDrainQueue interrupts active turn and preserves FIFO queue
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_s2".into(),
            prompt: "SLOW_2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("slow 2");
    tokio::time::sleep(Duration::from_millis(60)).await;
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
            .expect("phase 2 settle")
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
    assert_eq!(interrupt_count.load(Ordering::SeqCst), 1);
    assert_eq!(
        *started_turns.lock().await,
        vec!["SLOW_1", "Q1", "SLOW_2", "Q2", "Q3"]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn codex_settles_stuck_turn_on_thread_status_idle_error_and_closed_without_turn_completed() {
    use orbit_shim::ShimListener;

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_codex_fallback_settle_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        send_mock_codex_attach_ack(&mut wh).await;

        let mut turn_num = 0u32;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "initialize" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": id, "result": { "capabilities": {} } }),
                    )
                    .await;
                }
                "thread/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": { "thread": { "id": "thr_stuck_1" }, "model": "gpt-5.4" }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    turn_num += 1;
                    let nat_id = format!("nat_fb_{turn_num}");
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": id, "result": { "turn": { "id": nat_id } } }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/started",
                            "params": { "threadId": "thr_stuck_1", "turn": { "id": nat_id } }
                        }),
                    )
                    .await;
                    match turn_num {
                        1 => {
                            // An unrelated child thread going idle must NOT settle the parent!
                            send_mock_codex_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "thread/status/changed",
                                    "params": {
                                        "threadId": "thr_other_child",
                                        "status": { "type": "idle" }
                                    }
                                }),
                            )
                            .await;
                            tokio::time::sleep(Duration::from_millis(120)).await;
                            // Main thread transitions to idle WITHOUT `turn/completed`.
                            send_mock_codex_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "thread/status/changed",
                                    "params": {
                                        "threadId": "thr_stuck_1",
                                        "status": { "type": "idle" }
                                    }
                                }),
                            )
                            .await;
                        }
                        2 => {
                            // Non-retriable `error` notification WITHOUT `turn/completed`.
                            send_mock_codex_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "error",
                                    "params": {
                                        "threadId": "thr_stuck_1",
                                        "turnId": nat_id,
                                        "willRetry": false,
                                        "error": { "message": "upstream fatal failure" }
                                    }
                                }),
                            )
                            .await;
                        }
                        _ => {
                            // Unexpected `thread/closed` mid-turn.
                            send_mock_codex_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "method": "thread/closed",
                                    "params": { "threadId": "thr_stuck_1" }
                                }),
                            )
                            .await;
                        }
                    }
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut cfg = sample_cfg(false);
    cfg.shim_socket = sock_path.clone();

    let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Turn 1: child idle ignored; main thread idle settles cleanly without `turn/completed`.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fb_1".into(),
            prompt: "turn 1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 1");
    let started_t1 = tokio::time::Instant::now();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("t1 timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }
    assert!(
        started_t1.elapsed() >= Duration::from_millis(120),
        "child thread idle must not settle parent turn before main thread goes idle"
    );

    // Turn 2: non-retriable `error` settles to Error without `turn/completed`.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fb_2".into(),
            prompt: "turn 2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 2");
    let err_msg = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("t2 timeout")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::Error { message, .. }) = ev {
            break message;
        }
    };
    assert!(err_msg.contains("upstream fatal failure"));

    // Turn 3: `thread/closed` settles immediately to Error.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fb_3".into(),
            prompt: "turn 3".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send 3");
    let closed_msg = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("t3 timeout")
            .expect("ev");
        if let DriverEvent::StatusChanged(AgentStatus::Error { message, .. }) = ev {
            break message;
        }
    };
    assert!(closed_msg.contains("closed"));

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn codex_reattach_segment_guard_isolates_ambiguous_legacy_dedups_covered_seq_and_hydrates_historical_open_segments()
 {
    let mut msg_accum = HashMap::new();
    let mut thought_accum = HashMap::new();
    let mut reattach_guard = crate::driver::ReattachSegmentGuard::default();
    let mut deferred_open_segments = crate::driver::DeferredOpenSegments::default();
    let mut tool_detail_cache = crate::driver::ToolCallCache::default();
    let mut collab_subagents = CodexCollabSubagentTracker::default();
    let mut usage_tracker = CodexTurnUsageTracker::default();
    let mut native_turn_id = Some("turn_hist".to_string());
    let mut client_turn_id = Some("turn_hist".to_string());
    let mut thread_observed_active = true;
    let mut pending_fallback = None;
    let mut pending_plan = None;
    let mut pending_gate = None;
    let mut pending_gate_order = VecDeque::new();
    let (evt_tx, mut evt_rx) = mpsc::channel(32);

    // 1. Historical open-segment hydration populates immediate (`<= boot_seq`) and deferred (`> boot_seq`).
    let mut historical: HashMap<String, Vec<crate::driver::PersistedOpenSegment>> =
        HashMap::from([(
            "turn_hist".to_string(),
            vec![
                crate::driver::PersistedOpenSegment {
                    item_id: "item_covered".to_string(),
                    text: "Hello ".to_string(),
                    covered_through_shim_seq: 10,
                    first_source_shim_seq: 8,
                },
                crate::driver::PersistedOpenSegment {
                    item_id: "item_deferred".to_string(),
                    text: "Deferred ".to_string(),
                    covered_through_shim_seq: 15,
                    first_source_shim_seq: 12,
                },
            ],
        )]);
    hydrate_codex_turn_open_segments(
        &mut msg_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        "turn_hist",
        10,
        &mut historical,
    );
    assert_eq!(
        msg_accum.get("item_covered").map(String::as_str),
        Some("Hello ")
    );
    assert!(
        !msg_accum.contains_key("item_deferred"),
        "post-boot open segment must stay deferred until replay reaches it"
    );

    // 2. Replayed delta with seq <= covered_through_shim_seq MUST be skipped (no double-append).
    handle_codex_notification(
        "ag_1",
        "thr_1",
        "item/agentMessage/delta",
        &json!({ "threadId": "thr_1", "itemId": "item_covered", "delta": "Hello " }),
        &SessionMode::FullAccess,
        false,
        false,
        Some(10),
        &mut native_turn_id,
        &mut client_turn_id,
        &mut thread_observed_active,
        &mut pending_fallback,
        &mut collab_subagents,
        &mut msg_accum,
        &mut thought_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        &mut tool_detail_cache,
        &mut pending_plan,
        &mut pending_gate,
        &mut pending_gate_order,
        &mut usage_tracker,
        &evt_tx,
    )
    .await;
    assert!(
        evt_rx.try_recv().is_err(),
        "covered delta must not re-emit or double-append"
    );
    assert_eq!(
        msg_accum.get("item_covered").map(String::as_str),
        Some("Hello ")
    );

    // 3. Post-cursor delta (`seq = 11 > 10`) appends cleanly onto preloaded text.
    handle_codex_notification(
        "ag_1",
        "thr_1",
        "item/agentMessage/delta",
        &json!({ "threadId": "thr_1", "itemId": "item_covered", "delta": "World" }),
        &SessionMode::FullAccess,
        false,
        false,
        Some(11),
        &mut native_turn_id,
        &mut client_turn_id,
        &mut thread_observed_active,
        &mut pending_fallback,
        &mut collab_subagents,
        &mut msg_accum,
        &mut thought_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        &mut tool_detail_cache,
        &mut pending_plan,
        &mut pending_gate,
        &mut pending_gate_order,
        &mut usage_tracker,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("delta event") {
        DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } => {
            assert_eq!(item_id, "item_covered");
            assert_eq!(text, "Hello World");
            assert!(streaming);
        }
        other => panic!("unexpected event: {other:?}"),
    }

    // 4. Deferred post-boot segment pops on first post-covered delta (`seq = 16 > 15`).
    handle_codex_notification(
        "ag_1",
        "thr_1",
        "item/agentMessage/delta",
        &json!({ "threadId": "thr_1", "itemId": "item_deferred", "delta": "Tail" }),
        &SessionMode::FullAccess,
        false,
        false,
        Some(16),
        &mut native_turn_id,
        &mut client_turn_id,
        &mut thread_observed_active,
        &mut pending_fallback,
        &mut collab_subagents,
        &mut msg_accum,
        &mut thought_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        &mut tool_detail_cache,
        &mut pending_plan,
        &mut pending_gate,
        &mut pending_gate_order,
        &mut usage_tracker,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("deferred delta event") {
        DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } => {
            assert_eq!(item_id, "item_deferred");
            assert_eq!(text, "Deferred Tail");
            assert!(streaming);
        }
        other => panic!("unexpected event: {other:?}"),
    }

    // 5. Ambiguous ring-evicted legacy segment isolates deltas & completed events to `__reconcile_replay`.
    reattach_guard.insert_provenance(
        "item_ambig".to_string(),
        crate::driver::OpenSegmentReattachProvenance {
            covered_through_shim_seq: 0,
            first_source_shim_seq: 0,
            has_legacy_unsequenced: true,
            ambiguous_ring_evicted_legacy: true,
        },
    );
    handle_codex_notification(
        "ag_1",
        "thr_1",
        "item/agentMessage/delta",
        &json!({ "threadId": "thr_1", "itemId": "item_ambig", "delta": "tail-only" }),
        &SessionMode::FullAccess,
        false,
        false,
        Some(20),
        &mut native_turn_id,
        &mut client_turn_id,
        &mut thread_observed_active,
        &mut pending_fallback,
        &mut collab_subagents,
        &mut msg_accum,
        &mut thought_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        &mut tool_detail_cache,
        &mut pending_plan,
        &mut pending_gate,
        &mut pending_gate_order,
        &mut usage_tracker,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("ambig delta") {
        DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } => {
            assert_eq!(item_id, "item_ambig__reconcile_replay");
            assert_eq!(text, "tail-only");
            assert!(streaming);
        }
        other => panic!("unexpected event: {other:?}"),
    }
    handle_codex_notification(
        "ag_1",
        "thr_1",
        "item/completed",
        &json!({
            "threadId": "thr_1",
            "item": { "type": "agentMessage", "id": "item_ambig", "text": "tail-only" }
        }),
        &SessionMode::FullAccess,
        false,
        false,
        Some(21),
        &mut native_turn_id,
        &mut client_turn_id,
        &mut thread_observed_active,
        &mut pending_fallback,
        &mut collab_subagents,
        &mut msg_accum,
        &mut thought_accum,
        &mut reattach_guard,
        &mut deferred_open_segments,
        &mut tool_detail_cache,
        &mut pending_plan,
        &mut pending_gate,
        &mut pending_gate_order,
        &mut usage_tracker,
        &evt_tx,
    )
    .await;
    match evt_rx.try_recv().expect("ambig completed") {
        DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } => {
            assert_eq!(item_id, "item_ambig__reconcile_replay");
            assert_eq!(text, "tail-only");
            assert!(
                streaming,
                "reconcile replay completion must keep streaming=true"
            );
        }
        other => panic!("unexpected event: {other:?}"),
    }
}

#[cfg(unix)]
#[tokio::test]
async fn codex_reattach_hydrates_persisted_native_turn_id_and_steers_immediately() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_cdx_reatt_nat_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let observed_methods: Arc<tokio::sync::Mutex<Vec<(String, Value)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let obs_bg = Arc::clone(&observed_methods);
    let steer_seen = Arc::new(tokio::sync::Notify::new());
    let steer_seen_bg = Arc::clone(&steer_seen);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let _attach = lines.next_line().await;
        let ack = ShimFrame::AttachAck {
            latest_seq: 10,
            earliest_buffered_seq: 1,
            dispatched_prompts: Vec::new(),
            prompt_tracking: true,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: Some("shinst_reatt_nat".into()),
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
        };
        let mut ack_line = serde_json::to_string(&ack).expect("ser ack");
        ack_line.push('\n');
        let _ = wh.write_all(ack_line.as_bytes()).await;
        let _ = wh.flush().await;

        let mut seq = 11u64;
        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req
                .get("method")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            obs_bg.lock().await.push((method.clone(), req.clone()));
            if method == "turn/steer" {
                steer_seen_bg.notify_one();
                let frame = ShimFrame::StdoutLine {
                    seq: Some(seq),
                    line: json!({ "id": req["id"], "result": { "turnId": "nat_persisted_1" } })
                        .to_string(),
                };
                seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(10), false)
        .await
        .expect("connect reattach");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_cdx_reatt_nat".into(),
        provider: ProviderKind::Codex,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gpt-5.4".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        resume_session_id: Some("thr_reatt_nat".into()),
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: true,
        shim_after_seq: Some(10),
        shim_seq_tracker: Arc::new(AtomicU64::new(10)),
        persisted_active_turn_id: Some("turn_live_1".into()),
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
    };
    cfg.persisted_reattach_state.persisted_native_turn_id = Some("nat_persisted_1".into());

    let actor = tokio::spawn(run_codex_actor(cfg, shim, true, cmd_rx, evt_tx));

    // Wait for SessionInitialized on reattach
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("init")
            .expect("ev");
        if matches!(ev, DriverEvent::SessionInitialized { .. }) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_steer_1".into(),
            prompt: "steer right after restart".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_steer_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send steer");

    // Must immediately emit PromptDeliveryUpdated(Dispatched) targeting turn_live_1!
    let mut saw_dispatched = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
            && matches!(
                ev,
                DriverEvent::PromptDeliveryUpdated {
                    ref turn_id,
                    ref message_ids,
                    status: AgentMessageDeliveryStatus::Dispatched,
                    ..
                } if turn_id == "turn_live_1" && message_ids == &vec!["u_steer_1".to_string()]
            )
        {
            saw_dispatched = true;
            break;
        }
    }
    assert!(
        saw_dispatched,
        "reattach with persisted_native_turn_id must dispatch turn/steer immediately"
    );
    tokio::time::timeout(Duration::from_secs(2), steer_seen.notified())
        .await
        .expect("mock shim must observe turn/steer");

    let methods = observed_methods.lock().await.clone();
    assert_eq!(
        methods.len(),
        1,
        "expected only turn/steer, got: {methods:?}"
    );
    assert_eq!(methods[0].0, "turn/steer");
    assert_eq!(
        methods[0]
            .1
            .pointer("/params/threadId")
            .and_then(Value::as_str),
        Some("thr_reatt_nat")
    );
    assert_eq!(
        methods[0]
            .1
            .pointer("/params/expectedTurnId")
            .and_then(Value::as_str),
        Some("nat_persisted_1")
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn codex_reattach_recovers_native_turn_id_from_notification_and_on_demand_probe() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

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

    // --- Subcase A: Legacy reattach without persisted_native_turn_id recovers from notification `turnId` ---
    {
        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_cdx_reatt_ntf_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed: Arc<tokio::sync::Mutex<Vec<(String, Value)>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let obs_bg = Arc::clone(&observed);
        let steer_seen = Arc::new(tokio::sync::Notify::new());
        let steer_seen_bg = Arc::clone(&steer_seen);
        let (emit_notif_tx, mut emit_notif_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let _attach = lines.next_line().await;
            let ack = ShimFrame::AttachAck {
                latest_seq: 20,
                earliest_buffered_seq: 1,
                dispatched_prompts: Vec::new(),
                prompt_tracking: true,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: Some("shinst_ntf".into()),
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            };
            let mut ack_line = serde_json::to_string(&ack).expect("ser ack");
            ack_line.push('\n');
            let _ = wh.write_all(ack_line.as_bytes()).await;
            let _ = wh.flush().await;

            let mut seq = 21u64;
            loop {
                tokio::select! {
                    Some(()) = emit_notif_rx.recv() => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "item/agentMessage/delta",
                                "params": {
                                    "threadId": "thr_ntf",
                                    "turnId": "nat_from_notif",
                                    "itemId": "m_1",
                                    "delta": "still working"
                                }
                            }),
                        )
                        .await;
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw_line) else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else { continue; };
                        let method = req.get("method").and_then(Value::as_str).unwrap_or("").to_string();
                        obs_bg.lock().await.push((method.clone(), req.clone()));
                        if method == "turn/steer" {
                            steer_seen_bg.notify_one();
                            send_stdout(&mut wh, &mut seq, json!({ "id": req["id"], "result": { "turnId": "nat_from_notif" } })).await;
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(20), false)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_cdx_ntf".into(),
            provider: ProviderKind::Codex,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("gpt-5.4".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            resume_session_id: Some("thr_ntf".into()),
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: true,
            shim_after_seq: Some(20),
            shim_seq_tracker: Arc::new(AtomicU64::new(20)),
            persisted_active_turn_id: Some("turn_ntf_1".into()),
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
        };
        let actor = tokio::spawn(run_codex_actor(cfg, shim, true, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("init")
                .expect("ev");
            if matches!(ev, DriverEvent::SessionInitialized { .. }) {
                break;
            }
        }
        emit_notif_tx.send(()).await.expect("emit notif");

        let mut saw_bound = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
                && matches!(
                    ev,
                    DriverEvent::NativeTurnBound {
                        ref turn_id,
                        ref native_turn_id,
                    } if turn_id == "turn_ntf_1" && native_turn_id == "nat_from_notif"
                )
            {
                saw_bound = true;
                break;
            }
        }
        assert!(
            saw_bound,
            "Codex must opportunistically recover native_turn_id from notification params.turnId"
        );

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_ntf_steer".into(),
                prompt: "steer after notif".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: Some("u_ntf_steer".into()),
                delivery_receipt: None,
            })
            .await
            .expect("send steer");

        let mut saw_dispatched = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
                && matches!(
                    ev,
                    DriverEvent::PromptDeliveryUpdated {
                        ref turn_id,
                        ref message_ids,
                        status: AgentMessageDeliveryStatus::Dispatched,
                        ..
                    } if turn_id == "turn_ntf_1" && message_ids == &vec!["u_ntf_steer".to_string()]
                )
            {
                saw_dispatched = true;
                break;
            }
        }
        assert!(saw_dispatched);
        tokio::time::timeout(Duration::from_secs(2), steer_seen.notified())
            .await
            .expect("mock shim must observe turn/steer after notif recovery");
        let calls = observed.lock().await.clone();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].0, "turn/steer");
        assert_eq!(
            calls[0]
                .1
                .pointer("/params/expectedTurnId")
                .and_then(Value::as_str),
            Some("nat_from_notif")
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    // --- Subcase B: Quiet reattach without persisted_native_turn_id probes `thread/turns/list`
    // on Steer (promotes steer to `turn/steer`) AND on Interrupt (fires `turn/interrupt`) ---
    for test_interrupt in [false, true] {
        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_cdx_probe_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");
        let observed: Arc<tokio::sync::Mutex<Vec<(String, Value)>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let obs_bg = Arc::clone(&observed);
        let steer_seen = Arc::new(tokio::sync::Notify::new());
        let steer_seen_bg = Arc::clone(&steer_seen);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let _attach = lines.next_line().await;
            let ack = ShimFrame::AttachAck {
                latest_seq: 30,
                earliest_buffered_seq: 1,
                dispatched_prompts: Vec::new(),
                prompt_tracking: true,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: Some("shinst_probe".into()),
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            };
            let mut ack_line = serde_json::to_string(&ack).expect("ser ack");
            ack_line.push('\n');
            let _ = wh.write_all(ack_line.as_bytes()).await;
            let _ = wh.flush().await;

            let mut seq = 31u64;
            while let Ok(Some(raw_line)) = lines.next_line().await {
                let Ok(ShimFrame::WriteStdin { line, .. }) =
                    serde_json::from_str::<ShimFrame>(&raw_line)
                else {
                    continue;
                };
                let Ok(req) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let method = req
                    .get("method")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                obs_bg.lock().await.push((method.clone(), req.clone()));
                match method.as_str() {
                    "thread/turns/list" => {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "id": req["id"],
                                "result": {
                                    "data": [{
                                        "id": "nat_from_probe",
                                        "status": "inProgress",
                                        "items": []
                                    }]
                                }
                            }),
                        )
                        .await;
                    }
                    "turn/steer" => {
                        steer_seen_bg.notify_one();
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({ "id": req["id"], "result": { "turnId": "nat_from_probe" } }),
                        )
                        .await;
                    }
                    "turn/interrupt" => {
                        send_stdout(&mut wh, &mut seq, json!({ "id": req["id"], "result": {} }))
                            .await;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "turn/completed",
                                "params": { "threadId": "thr_probe", "turn": { "id": "nat_from_probe", "status": "interrupted" } }
                            }),
                        )
                        .await;
                    }
                    _ => {}
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(30), false)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let cfg = SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: "ag_cdx_probe".into(),
            provider: ProviderKind::Codex,
            executable: PathBuf::from("/bin/true"),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.clone(),
            runtime_dir: std::env::temp_dir(),
            cwd: std::env::temp_dir(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("gpt-5.4".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            resume_session_id: Some("thr_probe".into()),
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: true,
            shim_after_seq: Some(30),
            shim_seq_tracker: Arc::new(AtomicU64::new(30)),
            persisted_active_turn_id: Some("turn_probe_1".into()),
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
        };
        let actor = tokio::spawn(run_codex_actor(cfg, shim, true, cmd_rx, evt_tx));
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("init")
                .expect("ev");
            if matches!(ev, DriverEvent::SessionInitialized { .. }) {
                break;
            }
        }

        if test_interrupt {
            cmd_tx
                .send(DriverCommand::Interrupt)
                .await
                .expect("send interrupt");
            let mut saw_bound = false;
            let mut saw_idle = false;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while tokio::time::Instant::now() < deadline && !(saw_bound && saw_idle) {
                if let Ok(Some(ev)) =
                    tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
                {
                    match ev {
                        DriverEvent::NativeTurnBound {
                            turn_id,
                            native_turn_id,
                        } if turn_id == "turn_probe_1" && native_turn_id == "nat_from_probe" => {
                            saw_bound = true;
                        }
                        DriverEvent::StatusChanged(AgentStatus::Idle) => {
                            saw_idle = true;
                        }
                        _ => {}
                    }
                }
            }
            assert!(saw_bound && saw_idle);
            let calls = observed.lock().await.clone();
            assert_eq!(calls.len(), 2, "expected probe + interrupt, got: {calls:?}");
            assert_eq!(calls[0].0, "thread/turns/list");
            assert_eq!(calls[1].0, "turn/interrupt");
            assert_eq!(
                calls[1].1.pointer("/params/turnId").and_then(Value::as_str),
                Some("nat_from_probe")
            );
        } else {
            cmd_tx
                .send(DriverCommand::SendPrompt {
                    turn_id: "turn_probe_steer".into(),
                    prompt: "steer quiet reattached turn".into(),
                    behavior: ActiveTurnBehavior::Steer,
                    origin: PromptOrigin::Human,
                    message_ids: Vec::new(),
                    message_id: Some("u_probe_steer".into()),
                    delivery_receipt: None,
                })
                .await
                .expect("send steer");
            let mut saw_bound = false;
            let mut saw_dispatched = false;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while tokio::time::Instant::now() < deadline && !(saw_bound && saw_dispatched) {
                if let Ok(Some(ev)) =
                    tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
                {
                    match ev {
                        DriverEvent::NativeTurnBound {
                            turn_id,
                            native_turn_id,
                        } if turn_id == "turn_probe_1" && native_turn_id == "nat_from_probe" => {
                            saw_bound = true;
                        }
                        DriverEvent::PromptDeliveryUpdated {
                            turn_id,
                            message_ids,
                            status: AgentMessageDeliveryStatus::Dispatched,
                            ..
                        } if turn_id == "turn_probe_1"
                            && message_ids == vec!["u_probe_steer".to_string()] =>
                        {
                            saw_dispatched = true;
                        }
                        _ => {}
                    }
                }
            }
            assert!(
                saw_bound && saw_dispatched,
                "quiet reattached steer must probe thread/turns/list and promote directly to turn/steer"
            );
            tokio::time::timeout(Duration::from_secs(2), steer_seen.notified())
                .await
                .expect("mock shim must observe promoted turn/steer");
            let calls = observed.lock().await.clone();
            assert_eq!(calls.len(), 2, "expected probe + steer, got: {calls:?}");
            assert_eq!(calls[0].0, "thread/turns/list");
            assert_eq!(calls[1].0, "turn/steer");
            assert_eq!(
                calls[1]
                    .1
                    .pointer("/params/expectedTurnId")
                    .and_then(Value::as_str),
                Some("nat_from_probe")
            );
        }

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }
}

#[cfg(unix)]
#[tokio::test]
async fn codex_turn_started_emits_native_turn_bound_and_preserves_startup_queue_contract() {
    use orbit_shim::{ShimListener, ShimWriteHalf};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let short_id: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let sock_path = std::env::temp_dir().join(format!("o_cdx_start_str_{short_id}.sock"));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let observed: Arc<tokio::sync::Mutex<Vec<(String, Value)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let obs_bg = Arc::clone(&observed);
    let steer_seen = Arc::new(tokio::sync::Notify::new());
    let steer_seen_bg = Arc::clone(&steer_seen);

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

        let mut turn_num = 0u32;
        while let Ok(Some(raw_line)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) =
                serde_json::from_str::<ShimFrame>(&raw_line)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let method = req
                .get("method")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            obs_bg.lock().await.push((method.clone(), req.clone()));
            match method.as_str() {
                "thread/start" => {
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": req["id"],
                            "result": { "thread": { "id": "thr_start_str" } }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    turn_num += 1;
                    let nat_id = format!("nat_start_{turn_num}");
                    send_stdout(&mut wh, &mut seq, json!({ "id": req["id"], "result": {} })).await;
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/started",
                            "params": { "threadId": "thr_start_str", "turn": { "id": nat_id } }
                        }),
                    )
                    .await;
                }
                "turn/steer" => {
                    steer_seen_bg.notify_one();
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": req["id"], "result": { "turnId": "nat_start_1" } }),
                    )
                    .await;
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "threadId": "thr_start_str", "turn": { "id": "nat_start_1", "status": "completed" } }
                        }),
                    )
                    .await;
                }
                _ => {}
            }
        }
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let cfg = SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_cdx_start_str".into(),
        provider: ProviderKind::Codex,
        executable: PathBuf::from("/bin/true"),
        orbit_exe: PathBuf::from("/bin/true"),
        shim_socket: sock_path.clone(),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: vec![],
        attachments_dir: None,
        model: Some("gpt-5.4".into()),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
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
        persisted_running_bg_tasks: vec![],
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };

    let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_start_1".into(),
            prompt: "initial turn".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_start_1".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send 1");
    let mut saw_bound = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
            && matches!(
                ev,
                DriverEvent::NativeTurnBound {
                    ref turn_id,
                    ref native_turn_id,
                } if turn_id == "t_start_1" && native_turn_id == "nat_start_1"
            )
        {
            saw_bound = true;
            break;
        }
    }
    assert!(
        saw_bound,
        "turn/started must emit DriverEvent::NativeTurnBound so daemon persists provider_turn_id"
    );

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_start_2".into(),
            prompt: "mid-turn steer".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: Some("u_start_2".into()),
            delivery_receipt: None,
        })
        .await
        .expect("send steer");

    let mut saw_dispatched = false;
    let mut saw_idle = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline && !(saw_dispatched && saw_idle) {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), evt_rx.recv()).await
        {
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    turn_id,
                    message_ids,
                    status: AgentMessageDeliveryStatus::Dispatched,
                    ..
                } if turn_id == "t_start_1" && message_ids == vec!["u_start_2".to_string()] => {
                    saw_dispatched = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => {
                    saw_idle = true;
                }
                _ => {}
            }
        }
    }
    assert!(saw_dispatched && saw_idle);
    tokio::time::timeout(Duration::from_secs(2), steer_seen.notified())
        .await
        .expect("mock shim must observe turn/steer");

    let calls = observed.lock().await.clone();
    let turn_start_count = calls.iter().filter(|(m, _)| m == "turn/start").count();
    let turn_steer_calls: Vec<_> = calls.iter().filter(|(m, _)| m == "turn/steer").collect();
    assert_eq!(turn_start_count, 1);
    assert_eq!(turn_steer_calls.len(), 1);
    assert_eq!(
        turn_steer_calls[0]
            .1
            .pointer("/params/expectedTurnId")
            .and_then(Value::as_str),
        Some("nat_start_1")
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}
