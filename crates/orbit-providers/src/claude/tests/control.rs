use super::*;

#[tokio::test]
async fn claude_live_fast_mode_tracks_multiple_requests_and_surfaces_policy_errors() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_claude_fast_ctrl_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_reqs: Arc<tokio::sync::Mutex<Vec<String>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_reqs);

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

        let mut count = 0usize;
        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if val.get("type").and_then(|v| v.as_str()) == Some("control_request")
                && val.pointer("/request/subtype").and_then(|v| v.as_str())
                    == Some("apply_flag_settings")
            {
                let rid = val
                    .get("request_id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                observed_bg.lock().await.push(rid.clone());
                count += 1;
                match count {
                    1 => {
                        // Real policy error -> must emit level="error" and revert active_fast_mode
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "control_response",
                                "response": {
                                    "subtype": "error",
                                    "request_id": rid,
                                    "error": "Fast mode is disabled by organization policy"
                                }
                            }),
                        )
                        .await;
                    }
                    2 => {
                        // Retry after revert -> unsupported subtype -> info notice
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "control_response",
                                "response": {
                                    "subtype": "error",
                                    "request_id": rid,
                                    "error": "Unknown control request subtype: apply_flag_settings"
                                }
                            }),
                        )
                        .await;
                        break;
                    }
                    _ => {}
                }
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

    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_ctrl_1".into(),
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
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // First toggle ON -> rejected by org policy
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(true),
            ack: None,
        })
        .await
        .expect("toggle 1");
    let notice1 = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("notice 1 timeout")
            .expect("ev");
        if !matches!(
            ev,
            DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
        ) {
            break ev;
        }
    };
    match notice1 {
        DriverEvent::Notice { level, message } => {
            assert_eq!(level, "error");
            assert!(
                message.contains("organization policy"),
                "unexpected message: {message}"
            );
        }
        other => panic!("expected error Notice, got {other:?}"),
    }

    // Because active_fast_mode was reverted to false on rejection, retrying `Some(true)`
    // MUST emit a second control_request rather than being deduplicated!
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(true),
            ack: None,
        })
        .await
        .expect("toggle 2");
    let notice2 = loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("notice 2 timeout")
            .expect("ev");
        if !matches!(
            ev,
            DriverEvent::ShimFrameBegin { .. } | DriverEvent::ShimFrameBoundary { .. }
        ) {
            break ev;
        }
    };
    match notice2 {
        DriverEvent::Notice { level, message } => {
            assert_eq!(level, "info");
            assert!(
                message.contains("takes effect on next Claude session restart"),
                "unexpected message: {message}"
            );
        }
        other => panic!("expected info Notice, got {other:?}"),
    }

    assert_eq!(observed_reqs.lock().await.len(), 2);

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn claude_system_init_backfills_default_model_and_live_set_effort_sends_effort_level() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_claude_model_effort_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_reqs: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_reqs);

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

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(req) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let typ = req.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if typ == "control_request" {
                observed_bg.lock().await.push(req.clone());
                let rid = req.get("request_id").and_then(|v| v.as_str()).unwrap_or("");
                send_stdout(
                    &mut wh,
                    &mut seq,
                    json!({
                        "type": "control_response",
                        "response": { "subtype": "success", "request_id": rid }
                    }),
                )
                .await;
            } else if typ == "user" {
                send_stdout(
                    &mut wh,
                    &mut seq,
                    json!({
                        "type": "system",
                        "subtype": "init",
                        "session_id": "sess_claude_default_1",
                        "model": "claude-opus-5-5"
                    }),
                )
                .await;
                send_stdout(
                    &mut wh,
                    &mut seq,
                    json!({
                        "type": "result",
                        "subtype": "success",
                        "is_error": false
                    }),
                )
                .await;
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
    cfg.model = None;
    cfg.effort = None;

    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_claude_default_1".into(),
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
            turn_id: "turn_cl_1".into(),
            prompt: "hi".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");

    let mut backfilled_model: Option<String> = None;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized { model, .. } if model.is_some() => {
                backfilled_model = model;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(backfilled_model.as_deref(), Some("claude-opus-5-5"));

    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: Some(ReasoningEffort::High),
            fast_mode: None,
            ack: None,
        })
        .await
        .expect("send SetConfig effort");
    // Wait briefly for the driver loop to write the control_request
    tokio::time::sleep(Duration::from_millis(120)).await;

    let reqs = observed_reqs.lock().await;
    assert!(
        reqs.iter().any(|r| {
            r.pointer("/request/subtype").and_then(|v| v.as_str()) == Some("apply_flag_settings")
                && r.pointer("/request/settings/effortLevel")
                    .and_then(|v| v.as_str())
                    == Some("high")
        }),
        "expected apply_flag_settings with effortLevel=high, got: {reqs:?}"
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn claude_steer_during_pending_perms_queues_ahead_multi_perm_status_and_interrupt_denies_gates()
 {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cld_opt_a_{}.sock",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    type PromptLog = Arc<tokio::sync::Mutex<Vec<(String, Option<String>)>>>;
    type ControlLog = Arc<tokio::sync::Mutex<Vec<(String, String, Option<bool>)>>>;

    let prompts_seen: PromptLog = Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let prompts_bg = Arc::clone(&prompts_seen);
    let ctrl_responses: ControlLog = Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let ctrl_bg = Arc::clone(&ctrl_responses);

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, mut wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut seq: u64 = 1;
        let mut allowed_in_t1 = 0usize;
        let mut holding_t2 = false;

        while let Ok(Some(raw)) = lines.next_line().await {
            let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            match val.get("type").and_then(|v| v.as_str()).unwrap_or("") {
                "user" => {
                    let text = val
                        .pointer("/message/content/0/text")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let prio = val
                        .get("priority")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned);
                    prompts_bg.lock().await.push((text.clone(), prio));
                    if text == "TWO_PERMS" {
                        for (rid, tuid, cmd) in
                            [("creq_1", "tu_1", "echo p1"), ("creq_2", "tu_2", "echo p2")]
                        {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "control_request",
                                    "request_id": rid,
                                    "request": {
                                        "subtype": "can_use_tool",
                                        "tool_name": "Bash",
                                        "tool_use_id": tuid,
                                        "input": { "command": cmd }
                                    }
                                }),
                            )
                            .await;
                        }
                    } else if text == "PERM_THEN_INTERRUPT" {
                        holding_t2 = true;
                        send_stdout(
                            &mut wh,
                            &mut seq,
                            json!({
                                "type": "control_request",
                                "request_id": "creq_int",
                                "request": {
                                    "subtype": "can_use_tool",
                                    "tool_name": "Bash",
                                    "tool_use_id": "tu_int",
                                    "input": { "command": "rm -rf /tmp/x" }
                                }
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
                                "result": format!("ok:{text}")
                            }),
                        )
                        .await;
                    }
                }
                "control_response" => {
                    let rid = val
                        .pointer("/response/request_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let behavior = val
                        .pointer("/response/response/behavior")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let intr = val
                        .pointer("/response/response/interrupt")
                        .and_then(|v| v.as_bool());
                    ctrl_bg.lock().await.push((rid.clone(), behavior, intr));
                    if rid == "creq_1" || rid == "creq_2" {
                        allowed_in_t1 += 1;
                        if allowed_in_t1 == 2 {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "type": "result",
                                    "subtype": "success",
                                    "is_error": false,
                                    "result": "t1_done"
                                }),
                            )
                            .await;
                        }
                    }
                }
                "control_request"
                    if val.pointer("/request/subtype").and_then(|v| v.as_str())
                        == Some("interrupt")
                        && holding_t2 =>
                {
                    holding_t2 = false;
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
    cfg.agent_id = "ag_cld_opt_a".into();
    cfg.shim_socket = sock_path.clone();
    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess_cld_opt_a".into(),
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
            turn_id: "t1".into(),
            prompt: "TWO_PERMS".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t1");
    let mut perm_ids = Vec::new();
    while perm_ids.len() < 2 {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("two perms")
            .expect("ev");
        if let DriverEvent::PermissionRequest { request_id, .. } = ev {
            perm_ids.push(request_id);
        }
    }

    // Queue an Agent prompt and send a Human Steer while permissions are open.
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_ag".into(),
            prompt: "AGENT_Q".into(),
            behavior: ActiveTurnBehavior::Queue,
            origin: PromptOrigin::Agent,
            message_ids: vec!["m_ag".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("agent q");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_hu".into(),
            prompt: "HUMAN_STEER_GATED".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_hu".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("human steer");

    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("human steer queued")
            .expect("ev");
        if let DriverEvent::PromptDeliveryUpdated {
            message_ids,
            status,
            ..
        } = ev
            && message_ids == vec!["m_hu".to_string()]
        {
            assert_eq!(
                status,
                AgentMessageDeliveryStatus::Queued,
                "Claude Steer during pending permission MUST queue non-destructively"
            );
            break;
        }
    }
    assert_eq!(
        *prompts_seen.lock().await,
        vec![("TWO_PERMS".to_string(), None)],
        "Claude MUST NOT write priority:next user frame while permissions are pending"
    );

    // Resolving perm 1 must keep status AwaitingPermission(perm_ids[1]).
    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: perm_ids[0].clone(),
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve p1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("post p1 status")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { .. }) => {
                panic!("Claude must NOT emit Running while second permission is still pending");
            }
            DriverEvent::StatusChanged(AgentStatus::AwaitingPermission { request_id, .. })
                if request_id == perm_ids[1] =>
            {
                break;
            }
            _ => {}
        }
    }

    // Resolving perm 2 restores Running, finishes t1, drains HUMAN_STEER_GATED ahead of AGENT_Q.
    cmd_tx
        .send(DriverCommand::ResolvePermission {
            request_id: perm_ids[1].clone(),
            decision: "allow".into(),
            delivery_receipt: None,
        })
        .await
        .expect("resolve p2");
    let mut saw_running_after_p2 = false;
    let mut saw_ag_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("drain settle")
            .expect("ev");
        match ev {
            DriverEvent::StatusChanged(AgentStatus::Running { turn_id }) if turn_id == "t1" => {
                saw_running_after_p2 = true;
            }
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_ag".to_string()] => {
                saw_ag_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_ag_settled => break,
            _ => {}
        }
    }
    assert!(saw_running_after_p2);

    // Phase 2: Interrupt while a control_request is pending MUST send deny+interrupt response!
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "PERM_THEN_INTERRUPT".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: vec![],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("t2");
    loop {
        if matches!(
            tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("t2 perm")
                .expect("ev"),
            DriverEvent::PermissionRequest { .. }
        ) {
            break;
        }
    }
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_rep".into(),
            prompt: "REPLACEMENT_AFTER_INT".into(),
            behavior: ActiveTurnBehavior::Interrupt,
            origin: PromptOrigin::Human,
            message_ids: vec!["m_rep".into()],
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("interrupt rep");
    let mut saw_rep_settled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("rep settle")
            .expect("ev");
        match ev {
            DriverEvent::PromptDeliveryUpdated {
                message_ids,
                status: AgentMessageDeliveryStatus::Settled,
                ..
            } if message_ids == vec!["m_rep".to_string()] => {
                saw_rep_settled = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) if saw_rep_settled => break,
            _ => {}
        }
    }
    assert!(
        ctrl_responses
            .lock()
            .await
            .iter()
            .any(|(rid, beh, intr)| rid == "creq_int" && beh == "deny" && *intr == Some(true)),
        "Interrupt MUST deny pending control_request with interrupt=true to prevent CLI deadlock"
    );
    assert_eq!(
        *prompts_seen.lock().await,
        vec![
            ("TWO_PERMS".to_string(), None),
            ("HUMAN_STEER_GATED".to_string(), None),
            ("AGENT_Q".to_string(), None),
            ("PERM_THEN_INTERRUPT".to_string(), None),
            ("REPLACEMENT_AFTER_INT".to_string(), None),
        ]
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn claude_full_access_auto_approves_tool_but_preserves_questions_and_plans() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "o_cld_full_acc_{}.sock",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");

    let server = tokio::spawn(async move {
        let stream = listener.accept().await.expect("accept");
        let (rh, _wh) = stream.into_split();
        let mut lines = BufReader::new(rh).lines();
        let mut captured = Vec::new();
        while let Ok(Some(raw)) = lines.next_line().await {
            if let Ok(ShimFrame::WriteStdin { line, .. }) = serde_json::from_str::<ShimFrame>(&raw)
            {
                captured.push(line);
                break;
            }
        }
        captured
    });

    let shim = orbit_shim::ShimClient::connect(&sock_path)
        .await
        .expect("connect shim");
    let (evt_tx, mut evt_rx) = mpsc::channel(16);
    let mut pending_perms = HashMap::new();
    let mut pending_order = VecDeque::new();
    let resolved_perms = crate::driver::ResolvedPermissionTracker::default();
    let turn_id = Some("t1".to_string());
    let cwd = std::env::temp_dir();

    // 1. Regular Bash tool request under FullAccess MUST auto-approve with zero human prompt.
    let bash_req = json!({
        "type": "control_request",
        "request_id": "creq_full_1",
        "request": {
            "subtype": "can_use_tool",
            "tool_name": "Bash",
            "tool_use_id": "tu_full_1",
            "input": { "command": "cargo test" }
        }
    });
    handle_claude_control_request(
        &bash_req,
        &SessionMode::FullAccess,
        &cwd,
        None,
        None,
        &turn_id,
        Some(1),
        &shim,
        &mut pending_perms,
        &mut pending_order,
        &resolved_perms,
        &evt_tx,
    )
    .await;
    assert!(
        pending_perms.is_empty(),
        "FullAccess Bash request must not enqueue pending human permission"
    );
    assert!(
        evt_rx.try_recv().is_err(),
        "FullAccess Bash request must not emit PermissionRequest"
    );

    let captured = tokio::time::timeout(Duration::from_secs(2), server)
        .await
        .expect("server finish")
        .expect("server join");
    assert_eq!(captured.len(), 1);
    let resp: Value = serde_json::from_str(&captured[0]).expect("parse control_response");
    assert_eq!(
        resp.pointer("/response/request_id").and_then(Value::as_str),
        Some("creq_full_1")
    );
    assert_eq!(
        resp.pointer("/response/response/behavior")
            .and_then(Value::as_str),
        Some("allow")
    );

    // 2. AskUserQuestion MUST still prompt the human even under FullAccess.
    let question_req = json!({
        "type": "control_request",
        "request_id": "creq_q_1",
        "request": {
            "subtype": "can_use_tool",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "tu_q_1",
            "input": { "questions": [{ "question": "Proceed?" }] }
        }
    });
    handle_claude_control_request(
        &question_req,
        &SessionMode::FullAccess,
        &cwd,
        None,
        None,
        &turn_id,
        Some(2),
        &shim,
        &mut pending_perms,
        &mut pending_order,
        &resolved_perms,
        &evt_tx,
    )
    .await;
    assert_eq!(pending_perms.len(), 1);
    let mut saw_question = false;
    while let Ok(ev) = evt_rx.try_recv() {
        if matches!(ev, DriverEvent::QuestionRequest { .. }) {
            saw_question = true;
        }
    }
    assert!(
        saw_question,
        "AskUserQuestion must still emit QuestionRequest"
    );

    // 3. ExitPlanMode MUST still prompt the human even under FullAccess.
    let plan_req = json!({
        "type": "control_request",
        "request_id": "creq_plan_1",
        "request": {
            "subtype": "can_use_tool",
            "tool_name": "ExitPlanMode",
            "tool_use_id": "tu_plan_1",
            "input": { "plan": "# Plan\n1. Do work" }
        }
    });
    handle_claude_control_request(
        &plan_req,
        &SessionMode::FullAccess,
        &cwd,
        None,
        None,
        &turn_id,
        Some(3),
        &shim,
        &mut pending_perms,
        &mut pending_order,
        &resolved_perms,
        &evt_tx,
    )
    .await;
    assert_eq!(pending_perms.len(), 2);
    let mut saw_plan_perm = false;
    while let Ok(ev) = evt_rx.try_recv() {
        if matches!(
            ev,
            DriverEvent::PermissionRequest {
                plan_approval: Some(_),
                ..
            }
        ) {
            saw_plan_perm = true;
        }
    }
    assert!(
        saw_plan_perm,
        "ExitPlanMode must still emit PermissionRequest with plan_approval"
    );

    let _ = std::fs::remove_file(&sock_path);
}
