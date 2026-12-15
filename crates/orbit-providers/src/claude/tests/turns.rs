use super::*;

#[cfg(unix)]
#[tokio::test]
async fn claude_queue_steer_and_interrupt_and_drain_queue_delivery_lifecycle() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cld_deliv_{}.sock",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    type SeenPrompts = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
    let prompts_seen: SeenPrompts = Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);
    let interrupt_cancel_queued: Arc<tokio::sync::Mutex<Vec<Option<bool>>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let int_bg = Arc::clone(&interrupt_cancel_queued);
    let (release_t1_tx, mut release_t1_rx) = mpsc::channel::<()>(2);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        let mut holding_slow = false;
        loop {
            tokio::select! {
                _ = release_t1_rx.recv() => {
                    if holding_slow {
                        holding_slow = false;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "result",
                                "subtype": "success",
                                "is_error": false,
                                "result": "slow finished"
                            }),
                        )
                        .await;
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
                        "user" => {
                            let text = val
                                .pointer("/message/content/0/text")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            let priority = val
                                .get("priority")
                                .and_then(|v| v.as_str())
                                .map(ToOwned::to_owned);
                            prompts_bg.lock().await.push((text.clone(), priority.clone()));
                            if priority.as_deref() == Some("next") {
                                // Native mid-turn steer doesn't terminate active turn by itself
                            } else if text.starts_with("SLOW_") {
                                holding_slow = true;
                            } else {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": format!("ok:{text}")
                                    }),
                                )
                                .await;
                            }
                        }
                        "control_request"
                            if val.pointer("/request/subtype").and_then(|v| v.as_str())
                                == Some("interrupt") =>
                        {
                            let cq = val
                                .pointer("/request/cancel_queued")
                                .and_then(|v| v.as_bool());
                            int_bg.lock().await.push(cq);
                            let rid = val["request_id"].clone();
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "control_response",
                                    "response": { "subtype": "success", "request_id": rid }
                                }),
                            )
                            .await;
                            if holding_slow {
                                holding_slow = false;
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "type": "result",
                                        "subtype": "success",
                                        "is_error": false,
                                        "result": "interrupted"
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
    cfg.agent_id = "ag_cld_deliv".into();
    cfg.shim_socket = sock_path.clone();
    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_cld_deliv".into(),
        shim,
        false,
        false,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    ));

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

    // 1. Slow turn -> Queue (0 interrupts) + native Steer (`priority: "next"`, 0 interrupts)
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
    assert!(interrupt_cancel_queued.lock().await.is_empty());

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

    // 2. InterruptAndDrainQueue sends cancel_queued=false and preserves FIFO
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
    assert_eq!(*interrupt_cancel_queued.lock().await, vec![Some(false)]);
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            ("SLOW_1".into(), None),
            ("STEER_1".into(), Some("next".into())),
            ("Q1".into(), None),
            ("SLOW_2".into(), None),
            ("Q2".into(), None),
            ("Q3".into(), None),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn claude_human_chained_steer_x3_serializes_without_dropping_final_turn() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cld_steer3_{}.sock",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    type SeenPrompts = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
    let prompts_seen: SeenPrompts = Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        let mut holding_slow = false;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let ty = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match ty {
                "user" => {
                    let text = val
                        .pointer("/message/content/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let priority = val
                        .get("priority")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned);
                    prompts_bg.lock().await.push((text.clone(), priority));
                    if text.starts_with("SLOW_") {
                        holding_slow = true;
                    } else {
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "result",
                                "subtype": "success",
                                "is_error": false,
                                "result": format!("ok:{text}")
                            }),
                        )
                        .await;
                    }
                }
                "control_request"
                    if val.pointer("/request/subtype").and_then(|v| v.as_str())
                        == Some("interrupt") =>
                {
                    let rid = val["request_id"].clone();
                    send_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "type": "control_response",
                            "response": { "subtype": "success", "request_id": rid }
                        }),
                    )
                    .await;
                    if holding_slow {
                        holding_slow = false;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "result",
                                "subtype": "success",
                                "is_error": false,
                                "result": "interrupted"
                            }),
                        )
                        .await;
                    }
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
    cfg.agent_id = "ag_cld_steer3".into();
    cfg.shim_socket = sock_path.clone();
    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_cld_steer3".into(),
        shim,
        false,
        false,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    ));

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

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_base".into(),
            prompt: "SLOW_BASE".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["msg_base".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("base");
    for (idx, (tid, prompt, mid)) in [
        ("t_sa", "STEER_A", "msg_sa"),
        ("t_sb", "STEER_B", "msg_sb"),
        ("t_sc", "STEER_C_FINAL", "msg_sc"),
    ]
    .into_iter()
    .enumerate()
    {
        if idx == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: tid.into(),
                prompt: prompt.into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: vec![mid.into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("steer");
    }

    let mut sc_states = Vec::new();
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
            } if message_ids == vec!["msg_sc".to_string()] => {
                sc_states.push(status);
            }
            DriverEvent::StatusChanged(AgentStatus::Idle)
                if sc_states.contains(&AgentMessageDeliveryStatus::Settled) =>
            {
                break;
            }
            _ => {}
        }
    }
    assert_eq!(
        sc_states,
        vec![
            AgentMessageDeliveryStatus::Queued,
            AgentMessageDeliveryStatus::Dispatched,
            AgentMessageDeliveryStatus::Settled,
        ]
    );
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            ("SLOW_BASE".into(), None),
            ("STEER_A".into(), None),
            ("STEER_B".into(), None),
            ("STEER_C_FINAL".into(), None),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn claude_bg_waiting_status_and_post_turn_wakeup_prevent_off_by_one() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cld_bgwait_{}.sock",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let prompts_seen: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);
    let (ctl_tx, mut ctl_rx) = mpsc::channel::<&'static str>(8);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;

        loop {
            tokio::select! {
                Some(action) = ctl_rx.recv() => {
                    match action {
                        "bg1_done_silent" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "system",
                                    "subtype": "task_notification",
                                    "task_id": "bg_t1",
                                    "status": "completed",
                                    "summary": "bg1 finished"
                                }),
                            )
                            .await;
                        }
                        "start_wakeup" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "system",
                                    "subtype": "task_notification",
                                    "task_id": "bg_t2",
                                    "status": "completed",
                                    "summary": "bg2 finished"
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "stream_event",
                                    "event": { "type": "message_start", "message": { "id": "wake_m1" } }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "stream_event",
                                    "event": { "type": "content_block_start", "index": 0, "content_block": { "type": "text" } }
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "stream_event",
                                    "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "WAKE_SUMMARY" } }
                                }),
                            )
                            .await;
                        }
                        "finish_wakeup" => {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "WAKE_SUMMARY"
                                }),
                            )
                            .await;
                        }
                        _ => {}
                    }
                }
                maybe_line = lines.next_line() => {
                    let Ok(Some(raw)) = maybe_line else { break; };
                    let Ok(ShimFrame::WriteStdin { line, .. }) =
                        serde_json::from_str::<ShimFrame>(&raw)
                    else {
                        continue;
                    };
                    let Ok(val) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    if val.get("type").and_then(|v| v.as_str()) == Some("user") {
                        let text = val
                            .pointer("/message/content/0/text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        prompts_bg.lock().await.push(text.clone());
                        if text == "LAUNCH_BG1" {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "system",
                                    "subtype": "task_started",
                                    "task_id": "bg_t1",
                                    "tool_use_id": "tu_bg1",
                                    "task_type": "local_bash",
                                    "description": "sleep 60"
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "launched bg1"
                                }),
                            )
                            .await;
                        } else if text == "LAUNCH_BG2" {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "system",
                                    "subtype": "task_started",
                                    "task_id": "bg_t2",
                                    "tool_use_id": "tu_bg2",
                                    "task_type": "local_bash",
                                    "description": "cargo check"
                                }),
                            )
                            .await;
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "launched bg2"
                                }),
                            )
                            .await;
                        } else {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": format!("reply:{text}")
                                }),
                            )
                            .await;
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
    let mut cfg = sample_cfg(false);
    cfg.agent_id = "ag_cld_bgwait".into();
    cfg.shim_socket = sock_path.clone();
    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_cld_bgwait".into(),
        shim,
        false,
        false,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    ));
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

    // 1. Foreground turn finishes while bg_t1 is still running -> MUST enter bgwait_* (NOT Idle).
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_bg1".into(),
            prompt: "LAUNCH_BG1".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("launch bg1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("bgwait status")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Idle) => {
                panic!(
                    "Claude must enter waiting:* bgwait status while bg_bash_tasks is non-empty"
                );
            }
            DriverEvent::StatusChanged(
                ref st @ AgentStatus::Waiting {
                    turn_id: Some(ref turn_id),
                    waiting_on,
                },
            ) if st.is_waiting()
                && !st.is_foreground_busy()
                && waiting_on.background_tasks == 1 =>
            {
                assert!(turn_id.starts_with("bgwait_"));
                break;
            }
            _ => {}
        }
    }

    // When last bg_bash_task settles via task_notification with no foreground turn -> Idle!
    ctl_tx.send("bg1_done_silent").await.expect("bg1 done");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle after last bg")
                .expect("ev"),
            DriverEvent::StatusChanged(AgentStatus::Idle)
        ) {
            break;
        }
    }

    // 2. Launch bg_t2, enter bgwait_*, then trigger post-turn autonomous wakeup and send a human
    //    Steer mid-wakeup -> MUST queue until wakeup's result arrives (zero off-by-one!).
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_bg2".into(),
            prompt: "LAUNCH_BG2".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("launch bg2");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("bgwait 2")
            .expect("ev");
        if let DriverEvent::StatusChanged(ref st) = ev
            && st.is_waiting()
        {
            break;
        }
    }

    ctl_tx.send("start_wakeup").await.expect("start wakeup");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("active wakeup")
            .expect("ev");
        if let DriverEvent::StatusChanged(
            ref st @ AgentStatus::AutonomousWakeup { ref turn_id, .. },
        ) = ev
            && st.is_foreground_busy()
            && turn_id.starts_with("wakeup_")
        {
            break;
        }
    }

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_mid_wake".into(),
            prompt: "USER_MID_WAKEUP".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_mid_wake".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send mid wakeup");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("mid wake queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            ..
        } = ev
            && message_ids == vec!["m_mid_wake".to_string()]
        {
            assert_eq!(status, AgentMessageDeliveryStatus::Queued);
            break;
        }
    }
    assert_eq!(
        *prompts_seen.lock().await,
        vec!["LAUNCH_BG1".to_string(), "LAUNCH_BG2".to_string()],
        "USER_MID_WAKEUP must wait for wakeup result before writing to stdin"
    );

    // Now wakeup emits its `"result"` -> USER_MID_WAKEUP dispatches as its own turn and receives
    // its own reply (`reply:USER_MID_WAKEUP`), proving zero off-by-one!
    ctl_tx.send("finish_wakeup").await.expect("finish wakeup");
    let mut saw_mid_reply = false;
    let mut saw_mid_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("mid wake reply")
            .expect("ev");
        match ev {
            DriverEvent::AssistantText { text, .. } if text == "reply:USER_MID_WAKEUP" => {
                saw_mid_reply = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_mid_wake".to_string()] => {
                saw_mid_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_mid_settled => break,
            _ => {}
        }
    }
    assert!(saw_mid_reply);

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn claude_reattach_segment_guard_dedups_covered_seq_isolates_ambiguous_legacy_and_hydrates_historical()
 {
    // 1. Unit check for historical open-segment hydration helper.
    let mut active_msg_id = String::new();
    let mut streamed_blocks = HashMap::new();
    let mut emitted = false;
    let mut guard = crate::driver::ReattachSegmentGuard::default();
    let mut deferred = crate::driver::DeferredOpenSegments::default();
    let mut historical = HashMap::from([(
        "turn_h".to_string(),
        vec![
            crate::driver::PersistedOpenSegment {
                item_id: "msg_h_0".into(),
                text: "Persisted ".into(),
                covered_through_shim_seq: 7,
                first_source_shim_seq: 5,
            },
            crate::driver::PersistedOpenSegment {
                item_id: "msg_h_1".into(),
                text: "Deferred ".into(),
                covered_through_shim_seq: 12,
                first_source_shim_seq: 9,
            },
        ],
    )]);
    hydrate_claude_turn_open_segments(
        &mut active_msg_id,
        &mut streamed_blocks,
        &mut emitted,
        &mut guard,
        &mut deferred,
        "turn_h",
        7,
        &mut historical,
    );
    assert_eq!(active_msg_id, "msg_h");
    assert!(emitted);
    assert_eq!(
        streamed_blocks.get(&0).map(|(_, t)| t.as_str()),
        Some("Persisted ")
    );
    assert!(!streamed_blocks.contains_key(&1));
    assert_eq!(deferred.take("msg_h_1").as_deref(), Some("Deferred "));

    // 2. End-to-end offline reattach replay covering:
    //    (a) covered_through_shim_seq dedup on msg_live_0
    //    (b) ambiguous_ring_evicted_legacy isolation on msg_live_1 -> msg_live_1__reconcile_replay
    let (shim, frame_tx) = orbit_shim::ShimClient::from_offline_replay_stream(
        1,
        25,
        Vec::new(),
        Vec::new(),
        Some("shim_claude_guard".to_string()),
    );
    let mut cfg = test_claude_cfg(None, false);
    cfg.agent_id = "ag_claude_guard".into();
    cfg.reattach_existing_shim = true;
    cfg.shim_after_seq = Some(10);
    cfg.shim_seq_tracker = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(10));
    cfg.persisted_active_turn_id = Some("turn_live".into());
    cfg.persisted_open_assistant_segments = vec![
        ("msg_live_0".into(), "Hello ".into()),
        ("msg_live_1".into(), "OldLegacy ".into()),
    ];
    cfg.persisted_reattach_state.open_segment_provenance = HashMap::from([
        (
            "msg_live_0".into(),
            crate::driver::OpenSegmentReattachProvenance {
                covered_through_shim_seq: 12,
                first_source_shim_seq: 8,
                has_legacy_unsequenced: false,
                ambiguous_ring_evicted_legacy: false,
            },
        ),
        (
            "msg_live_1".into(),
            crate::driver::OpenSegmentReattachProvenance {
                covered_through_shim_seq: 0,
                first_source_shim_seq: 0,
                has_legacy_unsequenced: true,
                ambiguous_ring_evicted_legacy: true,
            },
        ),
    ]);

    let (_cmd_tx, cmd_rx) = mpsc::channel(8);
    let (evt_tx, mut evt_rx) = mpsc::channel(64);
    let actor = tokio::spawn(Box::pin(run_claude_actor(
        cfg,
        "sess_guard".into(),
        shim,
        true,
        false,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    )));

    // Seq 11 <= 12 (covered): MUST NOT double-append "Hello ".
    let _ = frame_tx
        .send(orbit_shim::ShimFrame::StdoutLine {
            seq: Some(11),
            line: json!({
                "type": "stream_event",
                "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "Hello " } }
            })
            .to_string(),
        })
        .await;
    // Seq 13 > 12: MUST append "World" onto preloaded "Hello ".
    let _ = frame_tx
        .send(orbit_shim::ShimFrame::StdoutLine {
            seq: Some(13),
            line: json!({
                "type": "stream_event",
                "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "text_delta", "text": "World" } }
            })
            .to_string(),
        })
        .await;
    // Seq 14: ambiguous legacy block index 1 MUST isolate to msg_live_1__reconcile_replay.
    let _ = frame_tx
        .send(orbit_shim::ShimFrame::StdoutLine {
            seq: Some(14),
            line: json!({
                "type": "stream_event",
                "event": { "type": "content_block_delta", "index": 1, "delta": { "type": "text_delta", "text": "AfterGap" } }
            })
            .to_string(),
        })
        .await;
    let _ = frame_tx
        .send(orbit_shim::ShimFrame::StdoutLine {
            seq: Some(15),
            line: json!({
                "type": "stream_event",
                "event": { "type": "content_block_stop", "index": 1 }
            })
            .to_string(),
        })
        .await;
    let _ = frame_tx
        .send(orbit_shim::ShimFrame::Exited { code: Some(0) })
        .await;

    let mut texts: Vec<(String, String, bool)> = Vec::new();
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv()).await {
        if let DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } = ev
        {
            texts.push((item_id, text, streaming));
        } else if matches!(ev, DriverEvent::Exited { .. }) {
            break;
        }
    }
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;

    assert_eq!(
        texts,
        vec![
            ("msg_live_0".to_string(), "Hello World".to_string(), true),
            (
                "msg_live_1__reconcile_replay".to_string(),
                "AfterGap".to_string(),
                true
            ),
            (
                "msg_live_1__reconcile_replay".to_string(),
                "AfterGap".to_string(),
                true
            ),
        ]
    );
}
