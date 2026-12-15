use super::*;

#[tokio::test]
async fn codex_collab_v2_subagents_settle_orphaned_placeholders_and_settle_on_turn_completed() {
    use orbit_shim::ShimListener;

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_codex_collab_v2_{}.sock",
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
                            "result": { "thread": { "id": "thr_collab_1" }, "model": "gpt-5.4" }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({ "id": id, "result": { "turn": { "id": "nat_col_1" } } }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "item/started",
                            "params": {
                                "threadId": "thr_collab_1",
                                "item": {
                                    "id": "call_c1",
                                    "type": "collabAgentToolCall",
                                    "tool": "spawnAgent",
                                    "status": "inProgress",
                                    "senderThreadId": "thr_collab_1",
                                    "receiverThreadIds": [],
                                    "agentsStates": {},
                                    "prompt": "Audit dataset"
                                }
                            }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "item/completed",
                            "params": {
                                "threadId": "thr_collab_1",
                                "item": {
                                    "id": "call_c1",
                                    "type": "collabAgentToolCall",
                                    "tool": "spawnAgent",
                                    "status": "completed",
                                    "senderThreadId": "thr_collab_1",
                                    "receiverThreadIds": ["thr_sub_1"],
                                    "agentsStates": {
                                        "thr_sub_1": {
                                            "status": "running",
                                            "message": "Harvesting records"
                                        }
                                    },
                                    "prompt": "Audit dataset"
                                }
                            }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": {
                                "threadId": "thr_collab_1",
                                "turn": { "id": "nat_col_1", "status": "completed" }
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
            turn_id: "t_col_1".into(),
            prompt: "spawn sub".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send");

    let mut latest_status_by_sub: HashMap<String, ProviderSubagentStatus> = HashMap::new();
    let mut saw_sub_timeline = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        match ev {
            DriverEvent::ProviderSubagentUpsert(desc) => {
                latest_status_by_sub.insert(desc.subagent_id, desc.status);
            }
            DriverEvent::ProviderSubagentTimeline { subagent_id, .. }
                if subagent_id == "thr_sub_1" =>
            {
                saw_sub_timeline = true;
            }
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }

    assert!(saw_sub_timeline, "must forward v2 agentsStates message");
    assert_eq!(
        latest_status_by_sub.get("call_c1"),
        Some(&ProviderSubagentStatus::Completed),
        "placeholder call_c1 emitted on item/started must be settled when real receiverThreadIds arrive"
    );
    assert_eq!(
        latest_status_by_sub.get("thr_sub_1"),
        Some(&ProviderSubagentStatus::Completed),
        "running Codex collab subagent must settle on turn/completed so parent never stays stuck Working..."
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}
