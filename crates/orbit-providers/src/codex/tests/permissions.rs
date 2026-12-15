use super::*;

#[cfg(unix)]
#[tokio::test]
async fn codex_steer_during_gates_startup_priority_multi_gate_and_interrupt_cancels_gates() {
    use orbit_shim::ShimListener;
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cdx_gates_{}.sock",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let turns_bg = Arc::clone(&started_turns);
    let steer_count = Arc::new(AtomicUsize::new(0));
    let steer_bg = Arc::clone(&steer_count);
    let gate_replies: Arc<tokio::sync::Mutex<Vec<(u64, Value)>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let gate_bg = Arc::clone(&gate_replies);
    let (release_startup_tx, mut release_startup_rx) = mpsc::channel::<()>(2);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut next_turn = 0u64;
        let mut held_startup_rpc: Option<u64> = None;
        let mut active_gated_turn: Option<String> = None;
        let mut gates_answered = 0usize;
        let mut holding_int_turn: Option<String> = None;

        loop {
            tokio::select! {
                Some(()) = release_startup_rx.recv() => {
                    if let Some(rid) = held_startup_rpc.take() {
                        next_turn += 1;
                        let nt = format!("nt_{next_turn}");
                        send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": rid, "result": {"turn": {"id": nt}}})).await;
                        send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                        send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw) else { continue; };
                    let Ok(val) = serde_json::from_str::<Value>(&line) else { continue; };
                    let method = val.get("method").and_then(|v| v.as_str());
                    if method.is_none()
                        && let Some(rid) = val.get("id").and_then(|v| v.as_u64())
                    {
                        gate_bg.lock().await.push((rid, val["result"].clone()));
                        if rid == 501 || rid == 502 {
                            gates_answered += 1;
                            if gates_answered == 2
                                && let Some(nt) = active_gated_turn.take()
                            {
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                            }
                        }
                        continue;
                    }
                    match method.unwrap_or("") {
                        "initialize" => {
                            send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                        }
                        "thread/start" => {
                            send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"thread": {"id": "thr_gates"}, "model": "gpt-5.4"}})).await;
                        }
                        "turn/start" => {
                            let text = val.pointer("/params/input/0/text").and_then(|v| v.as_str()).unwrap_or("").to_string();
                            turns_bg.lock().await.push(text.clone());
                            if text == "STARTUP_HOLD" {
                                held_startup_rpc = val["id"].as_u64();
                            } else if text == "TWO_GATES" {
                                next_turn += 1;
                                let nt = format!("nt_{next_turn}");
                                active_gated_turn = Some(nt.clone());
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({
                                    "id": 501,
                                    "method": "item/commandExecution/requestApproval",
                                    "params": { "command": "echo gated" }
                                })).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({
                                    "id": 502,
                                    "method": "item/tool/requestUserInput",
                                    "params": {
                                        "questions": [{
                                            "id": "q_env",
                                            "question": "Pick env?",
                                            "options": [{"label": "staging"}]
                                        }]
                                    }
                                })).await;
                            } else if text == "GATE_THEN_INTERRUPT" {
                                next_turn += 1;
                                let nt = format!("nt_{next_turn}");
                                holding_int_turn = Some(nt.clone());
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({
                                    "id": 601,
                                    "method": "item/commandExecution/requestApproval",
                                    "params": { "command": "echo int_cmd" }
                                })).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({
                                    "id": 602,
                                    "method": "item/tool/requestUserInput",
                                    "params": {
                                        "questions": [{
                                            "id": "q_int",
                                            "question": "Cancel me?",
                                            "options": [{"label": "yes"}]
                                        }]
                                    }
                                })).await;
                            } else {
                                next_turn += 1;
                                let nt = format!("nt_{next_turn}");
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/started", "params": {"turn": {"id": nt}}})).await;
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})).await;
                            }
                        }
                        "turn/steer" => {
                            steer_bg.fetch_add(1, Ordering::SeqCst);
                            send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                        }
                        "turn/interrupt" => {
                            send_mock_codex_stdout(&mut wh, &mut seq, json!({"id": val["id"], "result": {}})).await;
                            if let Some(nt) = holding_int_turn.take() {
                                send_mock_codex_stdout(&mut wh, &mut seq, json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "interrupted"}}})).await;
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
    cfg.agent_id = "ag_cdx_gates".into();
    cfg.mode = SessionMode::Default;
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

    // 1. Startup window: Human Steer must drain AHEAD of earlier Agent Queue!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_s0".into(),
            prompt: "STARTUP_HOLD".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("startup hold");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_ag0".into(),
            prompt: "AGENT_STARTUP_Q".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["m_ag0".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("agent q");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_hu0".into(),
            prompt: "HUMAN_STARTUP_STEER".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_hu0".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("human steer");
    tokio::time::sleep(Duration::from_millis(40)).await;
    release_startup_tx.send(()).await.expect("release startup");
    let mut saw_ag0_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("startup drain")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_ag0".to_string()] => {
                saw_ag0_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_ag0_settled => break,
            _ => {}
        }
    }

    // 2. Two gates (approval + question): Steer must queue (ZERO turn/steer), resolving only
    //    approval must keep AwaitingPermission(cq_502), resolving question resumes & drains!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_two".into(),
            prompt: "TWO_GATES".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("two gates");
    let mut saw_perm = false;
    let mut saw_q = false;
    while !(saw_perm && saw_q) {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("two gates arrival")
            .expect("ev");
        match ev {
            DriverEvent::PermissionRequest { request_id, .. } if request_id == "cperm_501" => {
                saw_perm = true;
            }
            DriverEvent::QuestionRequest { request_id, .. } if request_id == "cq_502" => {
                saw_q = true;
            }
            _ => {}
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_gated_steer".into(),
            prompt: "HUMAN_STEER_BEHIND_GATES".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_gs".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("gated steer");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("gs queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            ..
        } = ev
            && message_ids == vec!["m_gs".to_string()]
        {
            assert_eq!(status, AgentMessageDeliveryStatus::Queued);
            break;
        }
    }
    assert_eq!(
        steer_count.load(Ordering::SeqCst),
        0,
        "Codex must NOT send turn/steer while approvals/questions are pending"
    );

    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: "cperm_501".into(),
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve 501");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("post 501 status")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                panic!("Codex must NOT emit Running while cq_502 question is still pending");
            }
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { request_id, .. })
                if request_id == "cq_502" =>
            {
                break;
            }
            _ => {}
        }
    }

    cmd_tx
        .send(DriverCommand::AnswerQuestion {
            request_id: "cq_502".into(),
            answers: vec![vec!["staging".into()]],
        })
        .await
        .expect("answer 502");
    let mut saw_running_after_502 = false;
    let mut saw_gs_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("drain gs")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { turn_id }) if turn_id == "t_two" => {
                saw_running_after_502 = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_gs".to_string()] => {
                saw_gs_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_gs_settled => break,
            _ => {}
        }
    }
    assert!(saw_running_after_502);
    assert_eq!(steer_count.load(Ordering::SeqCst), 0);

    // 3. Interrupt while approval + question are open MUST decline approval & answer empty to question!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_int".into(),
            prompt: "GATE_THEN_INTERRUPT".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("gate int");
    let mut p601 = false;
    let mut q602 = false;
    while !(p601 && q602) {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("601+602")
            .expect("ev");
        match ev {
            DriverEvent::PermissionRequest { request_id, .. } if request_id == "cperm_601" => {
                p601 = true;
            }
            DriverEvent::QuestionRequest { request_id, .. } if request_id == "cq_602" => {
                q602 = true;
            }
            _ => {}
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_int_rep".into(),
            prompt: "AFTER_GATE_INTERRUPT".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_int_rep".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("interrupt gates");
    let mut saw_int_rep_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("int rep settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_int_rep".to_string()] => {
                saw_int_rep_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_int_rep_settled => break,
            _ => {}
        }
    }
    let replies = gate_replies.lock().await;
    assert!(
        replies
            .iter()
            .any(|(id, res)| *id == 601 && res["decision"] == "decline"),
        "Interrupt must decline lingering approval 601: {replies:?}"
    );
    assert!(
        replies
            .iter()
            .any(|(id, res)| *id == 602 && res["answers"] == json!({})),
        "Interrupt must cancel lingering question 602: {replies:?}"
    );
    assert_eq!(
        *started_turns.lock().await,
        vec![
            "STARTUP_HOLD".to_string(),
            "HUMAN_STARTUP_STEER".to_string(),
            "AGENT_STARTUP_Q".to_string(),
            "TWO_GATES".to_string(),
            "HUMAN_STEER_BEHIND_GATES".to_string(),
            "GATE_THEN_INTERRUPT".to_string(),
            "AFTER_GATE_INTERRUPT".to_string(),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn codex_synthetic_plan_gate_interrupt_and_interrupt_and_drain_queue_never_deadlock() {
    use orbit_shim::ShimListener;
    use std::sync::Arc;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cdx_plangate_{}.sock",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let started_turns: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let turns_bg = Arc::clone(&started_turns);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut next_turn = 0u64;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            match val.get("method").and_then(|v| v.as_str()).unwrap_or("") {
                "initialize" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"id": val["id"], "result": {}}),
                    )
                    .await;
                }
                "thread/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"id": val["id"], "result": {"thread": {"id": "thr_plan"}, "model": "gpt-5.4"}}),
                    )
                    .await;
                }
                "turn/start" => {
                    next_turn += 1;
                    let nt = format!("nt_{next_turn}");
                    let text = val
                        .pointer("/params/input/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    turns_bg.lock().await.push(text.clone());
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"id": val["id"], "result": {"turn": {"id": nt}}}),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"method": "turn/started", "params": {"turn": {"id": nt}}}),
                    )
                    .await;
                    if text.starts_with("MAKE_PLAN") {
                        send_mock_codex_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "method": "item/completed",
                                "params": {
                                    "item": {
                                        "id": format!("plan_{next_turn}"),
                                        "type": "proposedPlan",
                                        "text": "# Plan\n\n- Step 1"
                                    }
                                }
                            }),
                        )
                        .await;
                    }
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}}),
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
    let (cmd_tx, cmd_rx) = mpsc::channel(32);
    let (evt_tx, mut evt_rx) = mpsc::channel(128);
    let mut cfg = sample_cfg(false);
    cfg.agent_id = "ag_cdx_plan".into();
    cfg.mode = SessionMode::Plan;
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

    // Scenario 1: Open synthetic plan gate -> Steer queues (Option A), then explicit Interrupt
    // clears the synthetic plan gate and immediately dispatches `turn/start` (NO deadlock!).
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "tp1".into(),
            prompt: "MAKE_PLAN_1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("tp1");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("synthetic gate 1")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
        ) {
            break;
        }
    }

    // Steer queues behind synthetic gate without cancelling it.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_steer_behind".into(),
            prompt: "STEER_QUEUED_BEHIND_PLAN".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_sb".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("steer behind plan");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("sb queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            ..
        } = ev
            && message_ids == vec!["m_sb".to_string()]
        {
            assert_eq!(status, AgentMessageDeliveryStatus::Queued);
            break;
        }
    }

    // Explicit Interrupt clears synthetic gate and immediately dispatches replacement prompt,
    // and once that finishes, STEER_QUEUED_BEHIND_PLAN also drains cleanly!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_flush_now".into(),
            prompt: "FLUSH_CLEARS_PLAN_GATE".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_flush".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("flush interrupt");
    let mut saw_flush_dispatched = false;
    let mut saw_sb_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("flush + drain settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Dispatched,
                ..
            } if message_ids == vec!["m_flush".to_string()] => {
                saw_flush_dispatched = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_sb".to_string()] => {
                saw_sb_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_sb_settled => break,
            _ => {}
        }
    }
    assert!(saw_flush_dispatched);

    // Scenario 2: DriverCommand::Interrupt clears synthetic plan gate and emits Idle.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "tp2".into(),
            prompt: "MAKE_PLAN_2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("tp2");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("synthetic gate 2")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
        ) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::Interrupt)
        .await
        .expect("hard interrupt");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle after plan interrupt")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::Idle)
        ) {
            break;
        }
    }

    // Scenario 3: DriverCommand::InterruptAndDrainQueue clears synthetic plan gate and drains queued prompt!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "tp3".into(),
            prompt: "MAKE_PLAN_3".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("tp3");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("synthetic gate 3")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { .. })
        ) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_drain_3".into(),
            prompt: "DRAIN_BEHIND_PLAN_3".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_d3".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("queue behind plan 3");
    cmd_tx
        .send(DriverCommand::InterruptAndDrainQueue)
        .await
        .expect("interrupt and drain plan 3");
    let mut saw_d3_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("d3 settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_d3".to_string()] => {
                saw_d3_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_d3_settled => break,
            _ => {}
        }
    }
    assert_eq!(
        *started_turns.lock().await,
        vec![
            "MAKE_PLAN_1".to_string(),
            "FLUSH_CLEARS_PLAN_GATE".to_string(),
            "STEER_QUEUED_BEHIND_PLAN".to_string(),
            "MAKE_PLAN_2".to_string(),
            "MAKE_PLAN_3".to_string(),
            "DRAIN_BEHIND_PLAN_3".to_string(),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

/// `R36-04`: Directly tests `run_codex_actor(..., is_reattached = false, ...)` on both fresh
/// `thread/start` and `thread/resume`-fallback `thread/start`:
/// 1. Normal fresh boot advances watermark from `2 -> 3` before `thread/start(2)` hits stdin.
/// 2. Watermark rejection on initial `thread/start` writes 0 `thread/start` and emits
///    `AgentStatus::Error` carrying the exact persistence error.
/// 3. Watermark rejection on `thread/resume` fallback `thread/start` writes 0 `thread/start`
///    and emits `AgentStatus::Error` carrying the exact persistence error.

#[tokio::test]
async fn codex_full_access_auto_approves_permissions_grant_and_legacy_review_requests() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_codex_full_access_req_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let approval_replies: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let replies_bg = Arc::clone(&approval_replies);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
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
        })
        .expect("ack");
        ack.push('\n');
        let _ = wh.write_all(ack.as_bytes()).await;
        let _ = wh.flush().await;

        let mut seen_replies = 0usize;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if rpc.get("method").is_none() && rpc.get("result").is_some() {
                replies_bg.lock().await.push(rpc.clone());
                seen_replies += 1;
                if seen_replies >= 3 {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "turn": { "id": "nat_fa_1", "status": "completed" } }
                        }),
                    )
                    .await;
                    break;
                }
                continue;
            }
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "thread/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": { "thread": { "id": "thr_fa_1" }, "model": "gpt-5.4" }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": id, "result": { "turn": { "id": "nat_fa_1" } } }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": 901,
                            "method": "item/permissions/requestApproval",
                            "params": {
                                "itemId": "perm_grant_1",
                                "reason": "Need network access",
                                "permissions": { "network": { "enabled": true } }
                            }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": 902,
                            "method": "execCommandApproval",
                            "params": {
                                "callId": "legacy_exec_1",
                                "command": ["cargo", "test"],
                                "cwd": "/repo"
                            }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": 903,
                            "method": "applyPatchApproval",
                            "params": {
                                "callId": "legacy_patch_1",
                                "fileChanges": { "src/lib.rs": { "type": "update" } }
                            }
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
        .expect("connect mock");
    let (cmd_tx, cmd_rx) = mpsc::channel(16);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let mut cfg = sample_cfg(false);
    cfg.shim_socket = sock_path.clone();
    cfg.mode = SessionMode::FullAccess;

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

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_fa".into(),
            prompt: "run all".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut saw_permission_prompt = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::PermissionRequest { .. } => saw_permission_prompt = true,
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }

    assert!(
        !saw_permission_prompt,
        "Codex FullAccess must auto-approve permissions/requestApproval, execCommandApproval, and applyPatchApproval without prompting"
    );
    let replies = approval_replies.lock().await;
    assert_eq!(replies.len(), 3);
    assert_eq!(replies[0]["id"], json!(901));
    assert_eq!(
        replies[0]["result"],
        json!({ "permissions": { "network": { "enabled": true } }, "scope": "session" })
    );
    assert_eq!(replies[1]["id"], json!(902));
    assert_eq!(replies[1]["result"], json!({ "decision": "approved" }));
    assert_eq!(replies[2]["id"], json!(903));
    assert_eq!(replies[2]["result"], json!({ "decision": "approved" }));

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn codex_string_rpc_id_server_requests_and_server_request_resolved_never_hang() {
    use orbit_shim::ShimListener;

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_codex_str_rpc_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let replies: Arc<AsyncMutex<Vec<Value>>> = Arc::new(AsyncMutex::new(Vec::new()));
    let replies_bg = Arc::clone(&replies);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        send_mock_codex_attach_ack(&mut wh).await;

        let mut seen_replies = 0usize;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if rpc.get("method").is_none() && rpc.get("result").is_some() {
                replies_bg.lock().await.push(rpc);
                seen_replies += 1;
                if seen_replies >= 2 {
                    // Send a string-ID approval request, then resolve it via `serverRequest/resolved`.
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": "req_str_3",
                            "method": "item/commandExecution/requestApproval",
                            "params": { "command": ["echo", "hi"], "cwd": "/tmp" }
                        }),
                    )
                    .await;
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "serverRequest/resolved",
                            "params": { "threadId": "thr_str_1", "requestId": "req_str_3" }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "threadId": "thr_str_1", "turn": { "id": "nat_str_1", "status": "completed" } }
                        }),
                    )
                    .await;
                    break;
                }
                continue;
            }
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
                            "result": { "thread": { "id": "thr_str_1" }, "model": "gpt-5.4" }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": id, "result": { "turn": { "id": "nat_str_1" } } }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": "req_str_1",
                            "method": "mcpServer/elicitation/request",
                            "params": { "serverName": "test", "message": "enter token" }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": "req_str_2",
                            "method": "item/tool/call",
                            "params": { "tool": "unknown_dynamic_tool", "arguments": {} }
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

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_str_1".into(),
            prompt: "test string ids".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send");

    let mut saw_awaiting_perm = false;
    let mut saw_resumed_running = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { request_id, .. })
                if request_id == "cperm_req_str_3" =>
            {
                saw_awaiting_perm = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Running { .. }) if saw_awaiting_perm => {
                saw_resumed_running = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }

    assert!(saw_awaiting_perm, "string RPC ID approval must open gate");
    assert!(
        saw_resumed_running,
        "serverRequest/resolved must clear AwaitingPermission back to Running"
    );
    let rep = replies.lock().await;
    assert_eq!(rep.len(), 2);
    assert_eq!(rep[0]["id"], json!("req_str_1"));
    assert_eq!(
        rep[0]["result"],
        json!({ "action": "decline", "content": null })
    );
    assert_eq!(rep[1]["id"], json!("req_str_2"));
    assert_eq!(
        rep[1]["result"],
        json!({ "contentItems": [], "success": false })
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}
