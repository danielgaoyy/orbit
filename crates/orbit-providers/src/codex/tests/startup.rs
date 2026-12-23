use super::*;
use crate::codex::launch::codex_startup_mutex_for;

#[tokio::test]
async fn codex_live_fast_mode_toggle_updates_subsequent_turn_start() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_codex_fast_toggle_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_turns: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_bg = Arc::clone(&observed_turns);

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
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "thread/start" => {
                    assert!(rpc["params"].get("serviceTier").is_none());
                    assert!(rpc["params"].get("service_tier").is_none());
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": {
                                "thread": { "id": "thr_live_1" },
                                "model": "gpt-5.4"
                            }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    let turn_idx = {
                        let mut guard = observed_bg.lock().await;
                        guard.push(rpc["params"].clone());
                        guard.len()
                    };
                    let nat_tid = format!("nat_turn_{turn_idx}");
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": { "turn": { "id": nat_tid } }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "turn": { "id": nat_tid, "status": "completed" } }
                        }),
                    )
                    .await;
                    if turn_idx >= 2 {
                        break;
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

    // Toggle fast mode ON without specifying model/effort -> must preserve existing model & effort!
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(true),
            ack: None,
        })
        .await
        .expect("toggle on");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t1".into(),
            prompt: "first".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("prompt 1");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn 1 timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    // Toggle fast mode OFF -> next turn omits service_tier
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(false),
            ack: None,
        })
        .await
        .expect("toggle off");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t2".into(),
            prompt: "second".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("prompt 2");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn 2 timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    let turns = observed_turns.lock().await;
    assert_eq!(turns.len(), 2);
    assert_eq!(turns[0]["serviceTier"], json!("fast"));
    assert!(turns[0].get("service_tier").is_none());
    assert_eq!(turns[0]["model"], json!("gpt-5.4"));
    assert_eq!(turns[0]["effort"], json!("medium"));
    assert_eq!(
        turns[1].as_object().expect("turn 2 obj").get("serviceTier"),
        Some(&Value::Null)
    );
    assert_eq!(turns[1]["model"], json!("gpt-5.4"));
    assert_eq!(turns[1]["effort"], json!("medium"));

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn codex_start_fast_true_then_toggle_false_sends_null_service_tier() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_codex_fast_reset_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_thread_start: Arc<tokio::sync::Mutex<Option<Value>>> =
        Arc::new(tokio::sync::Mutex::new(None));
    let observed_turns: Arc<tokio::sync::Mutex<Vec<Value>>> =
        Arc::new(tokio::sync::Mutex::new(Vec::new()));
    let observed_ts_bg = Arc::clone(&observed_thread_start);
    let observed_turns_bg = Arc::clone(&observed_turns);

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
            let Ok(rpc) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = rpc.get("id").cloned().unwrap_or(Value::Null);
            let method = rpc.get("method").and_then(|v| v.as_str()).unwrap_or("");
            match method {
                "thread/start" => {
                    *observed_ts_bg.lock().await = Some(rpc["params"].clone());
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": {
                                "thread": { "id": "thr_fast_init" },
                                "model": "gpt-5.4"
                            }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    observed_turns_bg.lock().await.push(rpc["params"].clone());
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": { "turn": { "id": "nat_turn_reset" } }
                        }),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "turn": { "id": "nat_turn_reset", "status": "completed" } }
                        }),
                    )
                    .await;
                    break;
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
    let mut cfg = sample_cfg(true);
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

    // Disable fast mode on a session that booted with `fast_mode: true`
    cmd_tx
        .send(DriverCommand::SetConfig {
            model: None,
            effort: None,
            fast_mode: Some(false),
            ack: None,
        })
        .await
        .expect("toggle off");
    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "t_reset".into(),
            prompt: "standard tier please".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("prompt");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    let ts = observed_thread_start
        .lock()
        .await
        .clone()
        .expect("thread/start observed");
    assert_eq!(ts["serviceTier"], json!("fast"));

    let turns = observed_turns.lock().await;
    assert_eq!(turns.len(), 1);
    assert_eq!(
        turns[0].as_object().expect("turn obj").get("serviceTier"),
        Some(&Value::Null),
        "toggling true -> false must emit explicit null serviceTier to override -c service_tier=fast"
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[tokio::test]
async fn codex_resume_preserves_requested_model_over_stale_thread_model() {
    use orbit_shim::ShimListener;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let sock_path = std::env::temp_dir().join(format!(
        "orbit_test_codex_resume_model_{}.sock",
        uuid::Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = ShimListener::bind(&sock_path)
        .await
        .expect("bind mock shim");
    let observed_resume_params: Arc<tokio::sync::Mutex<Option<Value>>> =
        Arc::new(tokio::sync::Mutex::new(None));
    let observed_turn_model: Arc<tokio::sync::Mutex<Option<String>>> =
        Arc::new(tokio::sync::Mutex::new(None));
    let resume_bg = Arc::clone(&observed_resume_params);
    let turn_bg = Arc::clone(&observed_turn_model);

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
                        json!({"id": id, "result": {"userAgent": "codex/test"}}),
                    )
                    .await;
                }
                "thread/resume" => {
                    *resume_bg.lock().await = rpc.get("params").cloned();
                    // Stale thread returns old model `gpt-6.1-sol` even when `gpt-6.1-terra` was requested.
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "id": id,
                            "result": {
                                "thread": { "id": "thr_stale_1" },
                                "model": "gpt-6.1-sol"
                            }
                        }),
                    )
                    .await;
                }
                "turn/start" => {
                    let m = rpc
                        .pointer("/params/model")
                        .and_then(|v| v.as_str())
                        .map(ToOwned::to_owned);
                    *turn_bg.lock().await = m;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({"id": id, "result": {"turn": {"id": "t_res_1"}}}),
                    )
                    .await;
                    send_mock_codex_stdout(
                        &mut wh,
                        &mut seq,
                        json!({
                            "method": "turn/completed",
                            "params": { "turn": { "id": "t_res_1", "status": "completed" } }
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
    cfg.resume_session_id = Some("thr_stale_1".into());
    cfg.model = Some("gpt-6.1-terra".into());

    let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
    let mut init_model: Option<String> = None;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("boot timeout")
            .expect("ev");
        match ev {
            DriverEvent::SessionInitialized { model, .. } => init_model = model,
            DriverEvent::StatusChanged(AgentStatus::Idle) => break,
            _ => {}
        }
    }
    assert_eq!(init_model.as_deref(), Some("gpt-6.1-terra"));

    cmd_tx
        .send(DriverCommand::SendPrompt {
            turn_id: "turn_res_1".into(),
            prompt: "hello".into(),
            behavior: ActiveTurnBehavior::Steer,
            origin: PromptOrigin::Human,
            message_ids: Vec::new(),
            message_id: None,
            delivery_receipt: None,
        })
        .await
        .expect("send prompt");
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
            .await
            .expect("turn timeout")
            .expect("ev");
        if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
            break;
        }
    }

    let resume_p = observed_resume_params
        .lock()
        .await
        .clone()
        .expect("thread/resume params");
    assert_eq!(resume_p["model"], json!("gpt-6.1-terra"));
    assert_eq!(
        observed_turn_model.lock().await.as_deref(),
        Some("gpt-6.1-terra")
    );

    drop(cmd_tx);
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = std::fs::remove_file(&sock_path);
}

#[cfg(unix)]
#[tokio::test]
async fn r36_04_fresh_boot_and_resume_fallback_fail_closed_on_watermark_error() {
    use std::sync::atomic::{AtomicBool, AtomicI64};

    struct ToggleWatermarkStore {
        next_wm: AtomicI64,
        reject_reserve: AtomicBool,
        reject_after_first: AtomicBool,
        reserve_calls: AtomicI64,
    }

    impl crate::driver::RpcBindingStore for ToggleWatermarkStore {
        fn reserve_rpc_id(&self, _sgen: &str, _sinst: &str, min_id: i64) -> Result<i64, String> {
            let n = self.reserve_calls.fetch_add(1, Ordering::SeqCst);
            if self.reject_reserve.load(Ordering::SeqCst)
                || (self.reject_after_first.load(Ordering::SeqCst) && n >= 1)
            {
                return Err("SQLite trigger blocked shim_rpc_id_watermarks".to_string());
            }
            let prev = self.next_wm.load(Ordering::SeqCst);
            let allocated = min_id.max(1).max(prev);
            self.next_wm
                .store(allocated.saturating_add(1), Ordering::SeqCst);
            Ok(allocated)
        }

        fn reserve_and_persist_rpc_binding(
            &self,
            sgen: &str,
            sinst: &str,
            min_id: i64,
            _kind: crate::driver::RpcBindingKind,
            _turn_id: &str,
            _method: &str,
        ) -> Result<i64, String> {
            self.reserve_rpc_id(sgen, sinst, min_id)
        }

        fn reserve_and_persist_rpc_bindings_batch(
            &self,
            sgen: &str,
            sinst: &str,
            min_id: i64,
            items: &[(crate::driver::RpcBindingKind, &str, &str)],
        ) -> Result<Vec<i64>, String> {
            let mut out = Vec::with_capacity(items.len());
            let mut cur = min_id;
            for _ in items {
                let id = self.reserve_rpc_id(sgen, sinst, cur)?;
                cur = id + 1;
                out.push(id);
            }
            Ok(out)
        }

        fn persist_exact_rpc_binding(
            &self,
            _sgen: &str,
            _sinst: &str,
            _binding: &crate::driver::PersistedRpcBinding,
        ) -> Result<(), String> {
            Ok(())
        }

        fn delete_rpc_binding(&self, _sgen: &str, _sinst: &str, _rpc_key: &str) {}

        fn mark_rpc_binding_resolved(
            &self,
            _sgen: &str,
            _sinst: &str,
            _rpc_key: &str,
            _resolved_at_shim_seq: u64,
        ) {
        }
    }

    let run_case = |label: &str,
                    resume_tid: Option<String>,
                    reject_all: bool,
                    reject_after_first: bool| {
        let label = label.to_string();
        async move {
            let sock_path = std::env::temp_dir().join(format!(
                "orbit-r36-04-{label}-{}.sock",
                uuid::Uuid::new_v4().simple()
            ));
            let _ = std::fs::remove_file(&sock_path);
            let listener = tokio::net::UnixListener::bind(&sock_path).expect("bind sock");
            let observed_methods = Arc::new(tokio::sync::Mutex::new(Vec::<(String, u64)>::new()));
            let obs_srv = Arc::clone(&observed_methods);
            let server = tokio::spawn(async move {
                use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
                let (stream, _) = listener.accept().await.expect("accept");
                let (rh, mut wh) = stream.into_split();
                let mut lines = tokio::io::BufReader::new(rh).lines();
                let attach = lines.next_line().await.expect("attach").expect("eof");
                assert!(attach.contains("attach"), "expected attach frame: {attach}");
                let ack = serde_json::to_string(&orbit_shim::ShimFrame::AttachAck {
                    latest_seq: 0,
                    earliest_buffered_seq: 0,
                    dispatched_prompts: Vec::new(),
                    prompt_tracking: true,
                    tracking_truncated: false,
                    evicted_through_seq: Some(0),
                    write_stdin_ack_supported: true,
                    write_idempotency_supported: true,
                    shim_instance_id: Some("inst_r36_04".into()),
                    exit_ledger_path: None,
                    dispatched_control_ids: Vec::new(),
                    control_tracking: false,
                })
                .expect("ack");
                wh.write_all(format!("{ack}\n").as_bytes())
                    .await
                    .expect("write ack");
                let mut seq = 0u64;
                while let Ok(Some(raw)) = lines.next_line().await {
                    let Ok(frame) = serde_json::from_str::<orbit_shim::ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        orbit_shim::ShimFrame::WriteStdin { line, .. } => {
                            if let Ok(v) = serde_json::from_str::<Value>(&line)
                                && let Some(m) = v.get("method").and_then(Value::as_str)
                                && let Some(id) = v.get("id").and_then(Value::as_u64)
                            {
                                obs_srv.lock().await.push((m.to_string(), id));
                                seq += 1;
                                let resp = if m == "thread/resume" {
                                    json!({"id": id, "error": {"code": -32000, "message": "resume-missing"}})
                                } else {
                                    json!({"id": id, "result": {"thread": {"id": "thr_ok"}}})
                                };
                                let out =
                                    serde_json::to_string(&orbit_shim::ShimFrame::StdoutLine {
                                        seq: Some(seq),
                                        line: resp.to_string(),
                                    })
                                    .expect("ser");
                                let _ = wh.write_all(format!("{out}\n").as_bytes()).await;
                            }
                        }
                        orbit_shim::ShimFrame::Kill => break,
                        _ => {}
                    }
                }
            });

            let shim = orbit_shim::ShimClient::connect_with_cursor(&sock_path, Some(0), false)
                .await
                .expect("connect shim");
            let wm_store = Arc::new(ToggleWatermarkStore {
                next_wm: AtomicI64::new(1),
                reject_reserve: AtomicBool::new(reject_all),
                reject_after_first: AtomicBool::new(reject_after_first),
                reserve_calls: AtomicI64::new(0),
            });
            let mut cfg = sample_cfg(false);
            cfg.agent_id = format!("ag_r36_04_{label}");
            cfg.shim_socket = sock_path.clone();
            cfg.resume_session_id = resume_tid;
            cfg.persisted_reattach_state.shim_generation_id = format!("gen_{label}");
            cfg.persisted_reattach_state.rpc_binding_store =
                Some(crate::driver::RpcBindingStoreHandle::new(
                    Arc::clone(&wm_store) as Arc<dyn crate::driver::RpcBindingStore>,
                ));
            let (cmd_tx, cmd_rx) = mpsc::channel(16);
            let (evt_tx, mut evt_rx) = mpsc::channel(32);
            let actor = tokio::spawn(run_codex_actor(cfg, shim, false, cmd_rx, evt_tx));
            let mut err_seen: Option<String> = None;
            let mut saw_idle = false;
            let dl = tokio::time::Instant::now() + Duration::from_secs(4);
            while tokio::time::Instant::now() < dl {
                match tokio::time::timeout(Duration::from_millis(500), evt_rx.recv()).await {
                    Ok(Some(DriverEvent::StatusChanged(AgentStatus::Error {
                        message, ..
                    }))) => {
                        err_seen = Some(message);
                        break;
                    }
                    Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) => {
                        saw_idle = true;
                        break;
                    }
                    Ok(None) => break,
                    _ => {}
                }
            }
            let _ = cmd_tx.send(DriverCommand::Shutdown).await;
            let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
            let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
            let _ = std::fs::remove_file(&sock_path);
            let methods = observed_methods.lock().await.clone();
            (
                wm_store.next_wm.load(Ordering::SeqCst),
                methods,
                err_seen,
                saw_idle,
            )
        }
    };

    // 1. Control: normal fresh boot -> thread/start(2) & watermark=3!
    let (wm_ok, methods_ok, err_ok, idle_ok) = run_case("ok", None, false, false).await;
    assert!(idle_ok && err_ok.is_none());
    assert_eq!(methods_ok, vec![("thread/start".to_string(), 2)]);
    assert_eq!(wm_ok, 3);

    // 2. Initial boot watermark rejection -> 0 thread/start & AgentStatus::Error!
    let (wm_rej, methods_rej, err_rej, idle_rej) = run_case("rej_init", None, true, false).await;
    assert!(!idle_rej);
    assert!(
        err_rej
            .as_deref()
            .is_some_and(|m| m.contains("SQLite trigger blocked shim_rpc_id_watermarks")),
        "expected watermark error, got: {err_rej:?}"
    );
    assert!(
        methods_rej.is_empty(),
        "must send 0 thread/start: {methods_rej:?}"
    );
    assert_eq!(wm_rej, 1);

    // 3. Resume fails -> fallback thread/start watermark rejection -> 0 thread/start & Error!
    let (wm_fb, methods_fb, err_fb, idle_fb) =
        run_case("rej_fb", Some("thr_old".into()), false, true).await;
    assert!(!idle_fb);
    assert!(
        err_fb
            .as_deref()
            .is_some_and(|m| m.contains("SQLite trigger blocked shim_rpc_id_watermarks")),
        "expected fallback watermark error, got: {err_fb:?}"
    );
    assert_eq!(
        methods_fb,
        vec![("thread/resume".to_string(), 2)],
        "must send 0 fallback thread/start after resume error: {methods_fb:?}"
    );
    assert_eq!(wm_fb, 3);
}

#[test]
fn codex_startup_mutex_buckets_by_canonical_codex_home_and_rollout_transfer_sanitizes() {
    let root = std::env::temp_dir().join(format!(
        "orbit_codex_transfer_unit_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let pre_create = root.join("slot_precreate").join("nested");
    let lock_pre = codex_startup_mutex_for(&pre_create);
    std::fs::create_dir_all(&pre_create).expect("mkdir pre_create");
    let lock_post = codex_startup_mutex_for(&pre_create);
    assert!(
        Arc::ptr_eq(&lock_pre, &lock_post),
        "mutex lookup before vs after first mkdir must return identical mutex"
    );

    let home_a = root.join("slot_1");
    let home_b = root.join("slot_2");
    let sess_dir = home_a.join("sessions").join("2026").join("12").join("05");
    std::fs::create_dir_all(&sess_dir).expect("mkdir");
    std::fs::create_dir_all(&home_b).expect("mkdir b");

    let lock_a = codex_startup_mutex_for(&home_a);
    let lock_a2 = codex_startup_mutex_for(&home_a.join("."));
    let lock_b = codex_startup_mutex_for(&home_b);
    assert!(
        Arc::ptr_eq(&lock_a, &lock_a2),
        "canonical alias must share lock"
    );
    assert!(
        !Arc::ptr_eq(&lock_a, &lock_b),
        "distinct CODEX_HOME slots must not share lock"
    );

    let rollout = sess_dir.join("rollout-thr_test_1.jsonl");
    let lines = [
        serde_json::json!({"ordinal": 0, "type": "session_meta", "id": "thr_test_1", "creator_user_id": "usr_1"}),
        serde_json::json!({"ordinal": 1, "type": "response_item", "payload": {"id": "rs_secret", "type": "reasoning", "encrypted_content": "opaque"}}),
        serde_json::json!({"ordinal": 5, "type": "response_item", "payload": {"id": "msg_1", "type": "message", "role": "user", "content": [{"type": "input_text", "text": "hello"}]}}),
        serde_json::json!({"ordinal": 9, "type": "response_item", "payload": {"id": "msg_2", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "hi back"}]}}),
    ];
    std::fs::write(
        &rollout,
        lines
            .iter()
            .map(|v| serde_json::to_string(v).expect("json"))
            .collect::<Vec<_>>()
            .join("\n"),
    )
    .expect("write rollout");

    let report = transfer_codex_rollout(&home_a, &home_b, "thr_test_1").expect("transfer rollout");
    assert_eq!(report.stripped_reasoning_items, 1);
    assert_eq!(report.synthesized_event_msgs, 1);

    let transferred = std::fs::read_to_string(&report.target_rollout_path).expect("read out");
    assert!(!transferred.contains("rs_secret"));
    assert!(!transferred.contains("encrypted_content"));
    assert!(!transferred.contains("creator_user_id"));
    assert!(transferred.contains("hi back"));
    assert!(transferred.contains("item_completed"));

    let out_records: Vec<Value> = transferred
        .lines()
        .map(|l| serde_json::from_str(l).expect("parse out"))
        .collect();
    for (idx, rec) in out_records.iter().enumerate() {
        assert_eq!(
            rec["ordinal"].as_u64(),
            Some(idx as u64),
            "ordinals must be contiguous"
        );
    }

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn transfer_codex_rollout_detects_mid_tool_loop_and_corrupted_lines() {
    let root =
        std::env::temp_dir().join(format!("orbit-codex-midloop-test-{}", uuid::Uuid::new_v4()));
    let home_a = root.join("home_a");
    let home_b = root.join("home_b");
    let sess_dir = home_a.join("sessions").join("2026").join("12").join("23");
    std::fs::create_dir_all(&sess_dir).expect("mkdir");
    std::fs::create_dir_all(&home_b).expect("mkdir b");

    // 1. Complete paired function_call + function_call_output -> mid_tool_loop == false
    let ok_path = sess_dir.join("rollout-thr_ok.jsonl");
    let ok_lines = [
        serde_json::json!({"ordinal": 0, "type": "session_meta", "id": "thr_ok"}),
        serde_json::json!({"ordinal": 1, "type": "response_item", "payload": {"type": "function_call", "call_id": "call_1", "name": "shell"}}),
        serde_json::json!({"ordinal": 2, "type": "response_item", "payload": {"type": "function_call_output", "call_id": "call_1", "output": "ok"}}),
    ];
    std::fs::write(
        &ok_path,
        ok_lines
            .iter()
            .map(|v| serde_json::to_string(v).expect("json"))
            .collect::<Vec<_>>()
            .join("\n"),
    )
    .expect("write ok");
    let report_ok = transfer_codex_rollout(&home_a, &home_b, "thr_ok").expect("ok transfer");
    assert!(!report_ok.mid_tool_loop);

    // 2. Unpaired function_call -> mid_tool_loop == true
    let mid_path = sess_dir.join("rollout-thr_mid.jsonl");
    let mid_lines = [
        serde_json::json!({"ordinal": 0, "type": "session_meta", "id": "thr_mid"}),
        serde_json::json!({"ordinal": 1, "type": "response_item", "payload": {"type": "function_call", "call_id": "call_open", "name": "shell"}}),
    ];
    std::fs::write(
        &mid_path,
        mid_lines
            .iter()
            .map(|v| serde_json::to_string(v).expect("json"))
            .collect::<Vec<_>>()
            .join("\n"),
    )
    .expect("write mid");
    let report_mid = transfer_codex_rollout(&home_a, &home_b, "thr_mid").expect("mid transfer");
    assert!(report_mid.mid_tool_loop);

    // 3. Corrupted trailing JSONL line -> mid_tool_loop == true
    let bad_path = sess_dir.join("rollout-thr_corrupt.jsonl");
    std::fs::write(
        &bad_path,
        "{\"ordinal\":0,\"type\":\"session_meta\",\"id\":\"thr_corrupt\"}\n{\"truncated\":",
    )
    .expect("write corrupt");
    let report_bad =
        transfer_codex_rollout(&home_a, &home_b, "thr_corrupt").expect("corrupt transfer");
    assert!(report_bad.mid_tool_loop);

    let _ = std::fs::remove_dir_all(&root);
}
