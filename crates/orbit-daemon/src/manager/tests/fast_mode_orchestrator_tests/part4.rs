use super::*;

/// Round 39 real-shim + deterministic-peer + fault-injection end-to-end regression suite
/// covering ALL FOUR P1 findings (`R39-01` ~ `R39-04`):
/// - Part 1 (`R39-01`): Interleaved two-op combo updates on Claude (online + cold reattach)
///   plus 3-field ACP combo verifying superseded sub-item (`effort=high`) is atomically
///   cancelled with 0 writes to peer while non-superseded fields advance and peer config +
///   SQLite WAL stay 100% identical (`new-combo39 / low`); also re-verifies `R38-02`
///   single-field out-of-order control.
/// - Part 2 (`R39-02`): Crash after SQLite `dispatched` commit and BEFORE physical
///   `shim.stdin` write (both step-0 and step-1 windows) recovers via `AttachAck`
///   `dispatched_control_ids` + `QueryWriteStatus` to `applied` with peer count 1/1; plus
///   delivered-but-unacked control proving peer receives strictly 1 delivery.
/// - Part 3 (`R39-03`): Offline child exit (code 0) while daemon is down converges dead
///   instance ops on cold boot (`write_failed / cancelled / cancelled`) before new prompt E
///   and persists across subsequent reattach; plus `AliveButBusy` live-shim protection control.
/// - Part 4 (`R39-04`): Claude peer emits real success `control_response` -> SQLite trigger
///   rejects settlement -> peer exits & marks `Closed` -> restart #1 with trigger still active
///   preserves `0600` handoff & `'dispatched'` -> drop trigger -> restart #2 settles
///   `agents.model = Some("m-native")`, `resolved_at_shim_seq > 0`, `applied`, and cleans
///   handoff file to 0 bytes/files; restart #3 stays settled.
#[cfg(unix)]
#[tokio::test]
async fn r39_01_02_03_04_combo_supersede_crash_before_write_offline_exit_and_0600_handoff() {
    use std::os::unix::fs::PermissionsExt;

    let home_dir = PathBuf::from(format!(
        "/tmp/o_r39_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_dir_all(&home_dir);
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r39_acp_peer".into(),
            name: "R39 Real Shim ACP Peer".into(),
            description: "R39 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r39_acp_peer");

    let claude_peer_py = home_dir.join("r39_claude_peer.py");
    std::fs::write(
        &claude_peer_py,
        r#"import json, os, sys, threading, time

ctrl = sys.argv[1]
adopted_path = os.path.join(ctrl, "adopted_config.json")
ctrl_log = os.path.join(ctrl, "controls.jsonl")
state = {"model": None, "effort": None, "mode": "default", "efforts_received": [], "models_received": []}
state_lock = threading.Lock()
out_lock = threading.Lock()

def emit(obj):
    with out_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def save_state():
    with open(adopted_path, "w") as f:
        json.dump(state, f)

emit({"type": "system", "subtype": "init", "session_id": "r39_claude_sess_1"})

def handle_control(req_id, subtype, req):
    if subtype == "set_model":
        model = req.get("model")
        with state_lock:
            state["models_received"].append(model)
            state["model"] = model
            save_state()
        if model and os.path.exists(os.path.join(ctrl, f"hold_model_{model}")):
            while os.path.exists(os.path.join(ctrl, f"hold_model_{model}")):
                time.sleep(0.02)
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})
        if os.path.exists(os.path.join(ctrl, "exit_after_model_reply")):
            time.sleep(0.15)
            os._exit(0)
    elif subtype == "apply_flag_settings":
        eff = (req.get("settings") or {}).get("effortLevel")
        with state_lock:
            state["efforts_received"].append(eff)
            state["effort"] = eff
            save_state()
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})
    elif subtype == "set_permission_mode":
        mode = req.get("mode")
        with state_lock:
            state["mode"] = mode
            save_state()
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})
    else:
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    if msg.get("type") == "control_request":
        req_id = msg.get("request_id", "")
        req = msg.get("request") or {}
        subtype = req.get("subtype", "")
        with open(ctrl_log, "a") as f:
            f.write(json.dumps({"request_id": req_id, "subtype": subtype, "request": req}) + "\n")
        threading.Thread(target=handle_control, args=(req_id, subtype, req), daemon=True).start()
    elif msg.get("type") == "user":
        content = ""
        m = msg.get("message") or {}
        if isinstance(m.get("content"), str):
            content = m["content"]
        emit({
            "type": "assistant",
            "message": {"content": [{"type": "text", "text": f"CLAUDE_ACK:{content}"}]},
        })
        emit({"type": "result", "subtype": "success", "session_id": "r39_claude_sess_1"})
"#,
    )
    .expect("write claude peer");

    let acp_peer_py = home_dir.join("r39_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, sys, threading, time

ctrl = sys.argv[1]
ctrl_log = os.path.join(ctrl, "controls.jsonl")
adopted_path = os.path.join(ctrl, "adopted_config.json")
state = {"mode": "default", "model": None, "effort": None, "counts": {}, "models_received": []}
lock = threading.Lock()
out_lock = threading.Lock()

def emit(obj):
    with out_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def save_state():
    with open(adopted_path, "w") as f:
        json.dump(state, f)

def handle_delayed_control(rid, method, params):
    if method == "session/set_mode":
        if os.path.exists(os.path.join(ctrl, "exit_on_set_mode_before_reply")):
            while os.path.exists(os.path.join(ctrl, "hold_exit_signal")):
                time.sleep(0.02)
            os._exit(0)
        while os.path.exists(os.path.join(ctrl, "hold_set_mode_reply")):
            time.sleep(0.02)
        with lock:
            state["mode"] = params.get("modeId")
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_model":
        m = params.get("modelId")
        with lock:
            state["models_received"].append(m)
            state["model"] = m
            save_state()
        while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
            time.sleep(0.02)
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_config_option":
        v = params.get("value")
        with lock:
            state["effort"] = v
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r39_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}, {"id": "acceptEdits"}]},
                "configOptions": [{"id": "reasoning_effort", "category": "thought_level", "currentValue": "medium", "options": [{"value": "low"}, {"value": "medium"}, {"value": "high"}]}],
            },
        })
    elif method in ("session/set_mode", "session/set_model", "session/set_config_option"):
        with lock:
            state["counts"][method] = state["counts"].get(method, 0) + 1
            save_state()
        with open(ctrl_log, "a") as f:
            f.write(json.dumps({"id": rid, "method": method, "params": params}) + "\n")
        threading.Thread(target=handle_delayed_control, args=(rid, method, params), daemon=True).start()
    elif method == "session/prompt":
        text = ""
        for p in params.get("prompt") or []:
            if isinstance(p, dict) and p.get("type") == "text":
                text += p.get("text", "")
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"ACP_ACK:{text}"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let spawn_py_shim = |tag: &str, script: &Path, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r39_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r39".into(),
                    title: "R39".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r39".into(),
                "tok_r39".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str, provider: ProviderKind, acp_id: Option<&str>| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r39".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider,
        acp_agent_id: acp_id.map(ToOwned::to_owned),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3 python");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3 python");
        assert!(
            out.status.success(),
            "sqlite3 query failed: {sql}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect()
    };

    // =========================================================================
    // PART 1 (`R39-01`): Claude interleaved combo updates (online + cold reattach)
    // + 3-field ACP combo where middle `model` is superseded while trailing `effort` advances
    // =========================================================================
    for cold_reattach_variant in [false, true] {
        let suffix = if cold_reattach_variant {
            "reattach"
        } else {
            "online"
        };
        let aid = format!("ag_r39_01_{suffix}");
        let ctrl = home_dir.join(format!("ctrl_r39_01_{suffix}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join(format!("r39_01_{suffix}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(&format!("01_{suffix}"), &claude_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let inst1 = {
            let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("connect claude shim");
            let inst = c.shim_instance_id().expect("inst").to_string();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init frame");
            inst
        };

        let ag = mk_agent(&aid, ProviderKind::ClaudeCode, None);
        store1
            .upsert_agent(&ag, Some("r39_claude_sess_1"))
            .expect("ag");
        store1
            .reset_agent_shim_generation_with_instance(
                &aid,
                &format!("gen_r39_01_{suffix}"),
                &inst1,
            )
            .expect("gen");
        let _ =
            store1.set_agent_shim_cursor_for_generation(&aid, &format!("gen_r39_01_{suffix}"), 1);
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                Some("r39_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn claude 01");

        // Hold Op1's first sub-item (`old-combo39`) reply!
        std::fs::write(ctrl.join("hold_model_old-combo39"), "1").expect("hold old");
        let orch1_op1 = Arc::clone(&orch1);
        let aid_op1 = aid.clone();
        let op1_task = tokio::spawn(async move {
            orch1_op1
                .update_agent(
                    &aid_op1,
                    None,
                    Some("old-combo39".into()),
                    Some(ReasoningEffort::High),
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
        });
        // Wait until peer physically receives `old-combo39` so Op1 is definitely reserved + step 0 dispatched!
        let dl_r = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_r {
            let raw = std::fs::read_to_string(ctrl.join("controls.jsonl")).unwrap_or_default();
            if raw.contains("old-combo39") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // Now run Op2 `(new-combo39, Low)` to full completion while Op1's step 0 is held!
        orch1
            .update_agent(
                &aid,
                None,
                Some("new-combo39".into()),
                Some(ReasoningEffort::Low),
                None,
                None,
                None,
                None,
                None,
            )
            .await
            .expect("R39-01: Op2 (new-combo39, Low) must succeed");

        let all_ops = query_sql_lines(
            &db,
            &format!(
                "SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid}' GROUP BY op_id ORDER BY MIN(rpc_id_num)"
            ),
        );
        assert_eq!(all_ops.len(), 2, "R39-01: expected exactly 2 control ops");
        let op1_id = all_ops[0].clone();
        let op2_id = all_ops[1].clone();

        if cold_reattach_variant {
            // Detach Daemon #1 BEFORE releasing held `old-combo39` reply!
            detach_daemon_keep_shim(orch1, &aid).await;
            let _ = op1_task.await;
            drop(store1);
            let _ = std::fs::remove_file(ctrl.join("hold_model_old-combo39"));
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;

            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
            let g2 = orch2.bump_generation(&aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r39_claude_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach 01");
            let dl_settle = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_settle {
                if let Ok(Some(st)) = orch2.get_control_operation_status(&op1_id).await
                    && st.status == "partially_applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let st1 = orch2
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("op1");
            let st2 = orch2
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("op2");
            assert_eq!(
                st1.status, "partially_applied",
                "R39-01 reattach: Op1 must be partially_applied, got {st1:?}"
            );
            assert_eq!(st1.items[0].status, "applied");
            assert_eq!(st1.items[1].status, "cancelled");
            assert!(
                st1.items[1].error_message.contains(&op2_id),
                "R39-01 reattach: superseded error must name Op2, got {}",
                st1.items[1].error_message
            );
            assert_eq!(st2.status, "applied");
            let ag_final = store2.get_agent(&aid).expect("get").expect("ag");
            assert_eq!(ag_final.model.as_deref(), Some("new-combo39"));
            assert_eq!(ag_final.effort, Some(ReasoningEffort::Low));
            detach_daemon_keep_shim(orch2, &aid).await;
        } else {
            // Release held `old-combo39` reply while Daemon #1 is online!
            let _ = std::fs::remove_file(ctrl.join("hold_model_old-combo39"));
            let op1_res = tokio::time::timeout(std::time::Duration::from_secs(6), op1_task)
                .await
                .expect("op1 join timeout")
                .expect("op1 panic");
            assert!(
                op1_res.is_err(),
                "R39-01 online: Op1 MUST NOT falsely return Ok when effort=high was superseded!"
            );
            let st1 = orch1
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("op1");
            let st2 = orch1
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("op2");
            assert_eq!(
                st1.status, "partially_applied",
                "R39-01 online: Op1 must be partially_applied, got {st1:?}"
            );
            assert_eq!(st1.items[0].status, "applied");
            assert_eq!(st1.items[1].status, "cancelled");
            assert!(st1.items[1].error_message.contains(&op2_id));
            assert_eq!(st2.status, "applied");
            let ag_final = store1.get_agent(&aid).expect("get").expect("ag");
            assert_eq!(ag_final.model.as_deref(), Some("new-combo39"));
            assert_eq!(ag_final.effort, Some(ReasoningEffort::Low));
            detach_daemon_keep_shim(orch1, &aid).await;
        }
        // Read back the PEER's actual adopted config file: MUST match SQLite (`new-combo39 / low`)
        // and MUST NEVER have received `high`!
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["model"].as_str(), Some("new-combo39"));
        assert_eq!(adopted["effort"].as_str(), Some("low"));
        let efforts_recv: Vec<&str> = adopted["efforts_received"]
            .as_array()
            .expect("arr")
            .iter()
            .filter_map(|v| v.as_str())
            .collect();
        assert_eq!(
            efforts_recv,
            vec!["low"],
            "R39-01 ({suffix}): peer MUST NEVER receive superseded `high`, got {efforts_recv:?}"
        );
        kill_shim_path(&sock, shim_task).await;
    }

    // (1b) 3-field ACP combo `(mode=Plan, model=old-acp39, effort=High)` interleaved with
    // newer single-field `model=new-acp39`: middle `model` is superseded (0 writes of
    // `old-acp39`), while trailing non-superseded `effort=High` STILL dispatches & applies!
    {
        let aid = "ag_r39_01_acp_3field";
        let ctrl = home_dir.join("ctrl_r39_01_acp_3field");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r39_01_acp_3field.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01_acp3", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid, ProviderKind::Acp, Some("r39_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r39_01_acp3")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn acp 3field");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r39_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        std::fs::write(ctrl.join("hold_set_mode_reply"), "1").expect("hold mode");
        let orch1_op1 = Arc::clone(&orch1);
        let op1_task = tokio::spawn(async move {
            orch1_op1
                .update_agent(
                    aid,
                    None,
                    Some("old-acp39".into()),
                    Some(ReasoningEffort::High),
                    None,
                    Some(SessionMode::Plan),
                    None,
                    None,
                    None,
                )
                .await
        });
        let dl_m = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m {
            let raw = std::fs::read_to_string(ctrl.join("controls.jsonl")).unwrap_or_default();
            if raw.contains("session/set_mode") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        orch1
            .set_agent_model(aid, Some("new-acp39".into()))
            .await
            .expect("R39-01 3field: Op2 set_agent_model(new-acp39) must succeed");

        let _ = std::fs::remove_file(ctrl.join("hold_set_mode_reply"));
        let op1_res = tokio::time::timeout(std::time::Duration::from_secs(6), op1_task)
            .await
            .expect("3field join")
            .expect("3field panic");
        assert!(
            op1_res.is_err(),
            "R39-01 3field: Op1 with superseded middle field must return Err"
        );

        let all_ops = query_sql_lines(
            &db,
            "SELECT op_id FROM shim_control_operations WHERE agent_id = 'ag_r39_01_acp_3field' GROUP BY op_id ORDER BY MIN(rpc_id_num)",
        );
        assert_eq!(all_ops.len(), 2);
        let st1 = orch1
            .get_control_operation_status(&all_ops[0])
            .await
            .expect("q1")
            .expect("op1");
        assert_eq!(st1.status, "partially_applied");
        assert_eq!(st1.items.len(), 3);
        assert_eq!(st1.items[0].status, "applied");
        assert_eq!(st1.items[1].status, "cancelled");
        assert!(st1.items[1].error_message.contains(&all_ops[1]));
        assert_eq!(
            st1.items[2].status, "applied",
            "R39-01 3field: trailing non-superseded effort MUST advance & apply!"
        );

        let ag_f = store1.get_agent(aid).expect("get").expect("ag");
        assert_eq!(ag_f.mode, SessionMode::Plan);
        assert_eq!(ag_f.model.as_deref(), Some("new-acp39"));
        assert_eq!(ag_f.effort, Some(ReasoningEffort::High));
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["mode"].as_str(), Some("plan"));
        assert_eq!(adopted["model"].as_str(), Some("new-acp39"));
        assert_eq!(adopted["effort"].as_str(), Some("high"));
        let models_recv: Vec<&str> = adopted["models_received"]
            .as_array()
            .expect("arr")
            .iter()
            .filter_map(|v| v.as_str())
            .collect();
        assert_eq!(
            models_recv,
            vec!["new-acp39"],
            "R39-01 3field: peer MUST NEVER receive superseded `old-acp39`, got {models_recv:?}"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R39-02`): Crash-after-dispatched-before-write (step 0 & step 1)
    // + delivered-but-unacked control (strictly 1 delivery)
    // =========================================================================
    for window in ["step0_crash", "step1_crash", "delivered_control"] {
        let aid = format!("ag_r39_02_{window}");
        let ctrl = home_dir.join(format!("ctrl_r39_02_{window}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join(format!("r39_02_{window}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(&format!("02_{window}"), &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(&aid, ProviderKind::Acp, Some("r39_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        let sgen = format!("gen_r39_02_{window}");
        store1
            .reset_agent_shim_generation(&aid, &sgen)
            .expect("gen");
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn acp 02");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(&aid).ok().flatten().as_deref() == Some("r39_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(&aid);
        assert!(!sinst.is_empty());

        let plan_json = serde_json::to_string(&SessionMode::Plan).expect("plan");
        let op_id = format!("ctrl_r39_02_{window}");
        if window == "step0_crash" {
            // Simulate crash right AFTER step 0 committed as `dispatched` and BEFORE writing shim!
            detach_daemon_keep_shim(orch1, &aid).await;
            store1
                .reserve_and_persist_control_op_batch_with_payloads(
                    &aid,
                    &sgen,
                    &sinst,
                    10,
                    Some(&op_id),
                    &[
                        orbit_store::ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_mode",
                            target_field: "mode",
                            target_value: &plan_json,
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"sessionId":"r39_acp_sess_1","modeId":"plan"}}"#,
                        },
                        orbit_store::ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "claim39",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"sessionId":"r39_acp_sess_1","modelId":"claim39"}}"#,
                        },
                    ],
                )
                .expect("reserve step0");
            assert_eq!(
                store1
                    .claim_shim_control_op_item_for_dispatch(&op_id, 0, false)
                    .expect("claim 0"),
                orbit_store::ControlOpDispatchClaim::Claimed
            );
            drop(store1);
        } else if window == "step1_crash" {
            // Step 0 completes normally; simulate crash AFTER step 1 committed `dispatched` and BEFORE writing shim!
            detach_daemon_keep_shim(orch1, &aid).await;
            let rows = store1
                .reserve_and_persist_control_op_batch_with_payloads(
                    &aid,
                    &sgen,
                    &sinst,
                    10,
                    Some(&op_id),
                    &[
                        orbit_store::ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_mode",
                            target_field: "mode",
                            target_value: &plan_json,
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"sessionId":"r39_acp_sess_1","modeId":"plan"}}"#,
                        },
                        orbit_store::ControlOpBatchItem {
                            kind: "control",
                            turn_id: "",
                            method: "session/set_model",
                            target_field: "model",
                            target_value: "claim39",
                            wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"sessionId":"r39_acp_sess_1","modelId":"claim39"}}"#,
                        },
                    ],
                )
                .expect("reserve step1");
            assert_eq!(
                store1
                    .claim_shim_control_op_item_for_dispatch(&op_id, 0, false)
                    .expect("claim 0"),
                orbit_store::ControlOpDispatchClaim::Claimed
            );
            // Physically deliver step 0 via shim so step 0 is genuinely applied!
            let shim_c = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("conn");
            let cwid0 = orbit_providers::driver::control_write_idempotency_key(
                &sinst, &op_id, 0, &rows[0].1,
            );
            shim_c
                .write_control_line_confirmed(&cwid0, &rows[0].2, std::time::Duration::from_secs(3))
                .await
                .expect("write 0");
            drop(shim_c);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
            store1
                .settle_shim_control_op_item(&aid, &sgen, &sinst, &rows[0].1, "applied", "", 10)
                .expect("settle 0");
            // Now claim step 1 as `dispatched` WITHOUT writing to shim!
            assert_eq!(
                store1
                    .claim_shim_control_op_item_for_dispatch(&op_id, 1, false)
                    .expect("claim 1"),
                orbit_store::ControlOpDispatchClaim::Claimed
            );
            drop(store1);
        } else {
            // `delivered_control`: step 0 IS physically written to shim (peer holds reply),
            // daemon crashes & cold-reattaches -> MUST NOT resend step 0 (peer count == 1)!
            std::fs::write(ctrl.join("hold_set_mode_reply"), "1").expect("hold mode");
            *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
            let err = orch1
                .update_agent(
                    &aid,
                    None,
                    Some("claim39".into()),
                    None,
                    None,
                    Some(SessionMode::Plan),
                    None,
                    None,
                    None,
                )
                .await
                .expect_err("held mode must time out");
            let real_op_id = err
                .to_string()
                .split("op_id=")
                .nth(1)
                .map(|s| s.trim().trim_end_matches(')').to_string())
                .expect("op_id");
            detach_daemon_keep_shim(orch1, &aid).await;
            drop(store1);

            // Cold-reattach while reply is STILL held -> verify 0 duplicate writes!
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
            let g2 = orch2.bump_generation(&aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r39_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach delivered");
            tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            let _ = std::fs::remove_file(ctrl.join("hold_set_mode_reply"));
            let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_c {
                if let Ok(Some(st)) = orch2.get_control_operation_status(&real_op_id).await
                    && st.status == "applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let st = orch2
                .get_control_operation_status(&real_op_id)
                .await
                .expect("q")
                .expect("st");
            assert_eq!(st.status, "applied");
            let adopted: serde_json::Value = serde_json::from_str(
                &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
            )
            .expect("json");
            assert_eq!(
                adopted["counts"]["session/set_mode"].as_u64(),
                Some(1),
                "R39-02 control: already-delivered step 0 must arrive STRICTLY ONCE!"
            );
            assert_eq!(adopted["counts"]["session/set_model"].as_u64(), Some(1));
            detach_daemon_keep_shim(orch2, &aid).await;
            kill_shim_path(&sock, shim_task).await;
            continue;
        }

        // Cold-reattach Daemon #2 for `step0_crash` & `step1_crash`!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(&aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r39_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 02");
        let dl_ok = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
        while tokio::time::Instant::now() < dl_ok {
            if let Ok(Some(st)) = orch2.get_control_operation_status(&op_id).await
                && st.status == "applied"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let st = orch2
            .get_control_operation_status(&op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(
            st.status, "applied",
            "R39-02 ({window}): must recover to applied, got {st:?}"
        );
        let ag_ok = store2.get_agent(&aid).expect("get").expect("ag");
        assert_eq!(ag_ok.mode, SessionMode::Plan);
        assert_eq!(ag_ok.model.as_deref(), Some("claim39"));
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["counts"]["session/set_mode"].as_u64(), Some(1));
        assert_eq!(adopted["counts"]["session/set_model"].as_u64(), Some(1));
        detach_daemon_keep_shim(orch2, &aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R39-03`): Offline normal exit (code 0) converges dead instance
    // ops to `write_failed/cancelled/cancelled` on cold start + AliveButBusy control
    // =========================================================================
    {
        let aid = "ag_r39_03_offline_exit";
        let ctrl = home_dir.join("ctrl_r39_03");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("exit_on_set_mode_before_reply"), "1").expect("exit flag");
        std::fs::write(ctrl.join("hold_exit_signal"), "1").expect("hold exit");
        let db = home_dir.join("r39_03.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("03", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid, ProviderKind::Acp, Some("r39_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r39_03")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 03");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r39_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // Dispatch 3-step (mode, model, effort), wait for timeout, detach Daemon #1!
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
        let err = orch1
            .update_agent(
                aid,
                None,
                Some("m-offline-dead".into()),
                Some(ReasoningEffort::High),
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect_err("3-step held op must time out");
        let op_id = err
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id");
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // AliveButBusy protection control: move socket temporarily while shim PID is STILL alive!
        let sock_hidden = home_dir.join("shims/r39_03_hidden.sock");
        std::fs::rename(&sock, &sock_hidden).expect("hide sock");
        {
            let (_store_busy, orch_busy) = build_orch(&db, &home_dir).await;
            orch_busy.reattach_or_recover_agents().await;
            let st_busy = orch_busy
                .get_control_operation_status(&op_id)
                .await
                .expect("q busy")
                .expect("st busy");
            assert_eq!(
                st_busy.items[0].status, "dispatched",
                "R39-03 control: AliveButBusy live shim MUST NOT be falsely marked write_failed!"
            );
        }
        std::fs::rename(&sock_hidden, &sock).expect("restore sock");

        // Now let the child exit cleanly (exit code 0) while daemon is offline!
        let _ = std::fs::remove_file(ctrl.join("hold_exit_signal"));
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_dead = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_dead
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // Cold-start Daemon #2 (`reattach_or_recover_agents`) -> MUST immediately settle
        // old op to `write_failed / cancelled / cancelled` with explicit error!
        let (_store2, orch2) = build_orch(&db, &home_dir).await;
        orch2.reattach_or_recover_agents().await;
        let st2 = orch2
            .get_control_operation_status(&op_id)
            .await
            .expect("q2")
            .expect("st2");
        assert_eq!(
            st2.status, "write_failed",
            "R39-03: aggregate must be write_failed, got {st2:?}"
        );
        assert_eq!(st2.items.len(), 3);
        assert_eq!(st2.items[0].status, "write_failed");
        assert!(!st2.items[0].error_message.is_empty());
        assert_eq!(st2.items[1].status, "cancelled");
        assert_eq!(st2.items[2].status, "cancelled");

        // Cold-start Daemon #3: stays cleanly converged!
        let (_store3, orch3) = build_orch(&db, &home_dir).await;
        orch3.reattach_or_recover_agents().await;
        let st3 = orch3
            .get_control_operation_status(&op_id)
            .await
            .expect("q3")
            .expect("st3");
        assert_eq!(st3.status, "write_failed");
        assert_eq!(st3.items[0].status, "write_failed");
        assert_eq!(st3.items[1].status, "cancelled");
        assert_eq!(st3.items[2].status, "cancelled");
    }

    // =========================================================================
    // PART 4 (`R39-04`): Claude peer emits success reply -> SQLite trigger
    // rejects -> peer exits & marks Closed -> 0600 handoff survives restart #1
    // under trigger -> settles & cleans on restart #2 after trigger removed!
    // Covers BOTH single-field (`applied`) AND 2-step combo (`partially_applied`).
    // =========================================================================
    for combo_handoff in [false, true] {
        let tag = if combo_handoff { "combo" } else { "single" };
        let aid = format!("ag_r39_04_{tag}");
        let ctrl = home_dir.join(format!("ctrl_r39_04_{tag}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("exit_after_model_reply"), "1").expect("exit after reply");
        let db = home_dir.join(format!("r39_04_{tag}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(&format!("04_{tag}"), &claude_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let inst1 = {
            let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("connect claude shim 04");
            let inst = c.shim_instance_id().expect("inst").to_string();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init frame");
            inst
        };

        let ag = mk_agent(&aid, ProviderKind::ClaudeCode, None);
        store1
            .upsert_agent(&ag, Some("r39_claude_sess_1"))
            .expect("ag");
        store1
            .reset_agent_shim_generation_with_instance(&aid, &format!("gen_r39_04_{tag}"), &inst1)
            .expect("gen");
        let _ = store1.set_agent_shim_cursor_for_generation(&aid, &format!("gen_r39_04_{tag}"), 1);
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                Some("r39_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 04");

        run_sql(
            &db,
            "CREATE TRIGGER reject_r39_04_applied BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.status = 'applied'
                 BEGIN
                     SELECT RAISE(ABORT, 'settle39-before-process-exit');
                 END;",
        );

        let err = if combo_handoff {
            orch1
                .update_agent(
                    &aid,
                    None,
                    Some("m-native".into()),
                    Some(ReasoningEffort::High),
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
                .expect_err("R39-04 combo: trigger rejection MUST return Err")
        } else {
            orch1
                .set_agent_model(&aid, Some("m-native".into()))
                .await
                .expect_err("R39-04 single: trigger rejection MUST return Err")
        };
        assert!(
            err.to_string().contains("settle39-before-process-exit"),
            "R39-04 ({tag}): expected trigger error, got: {err}"
        );
        // Wait for Claude peer to exit cleanly & daemon to mark agent Closed.
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_cl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_cl {
            if matches!(
                store1.get_agent(&aid).ok().flatten().map(|a| a.status),
                Some(AgentStatus::Closed)
            ) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let handoff_path = store1
            .control_settlement_handoff_path()
            .expect("handoff path");
        assert!(
            handoff_path.exists(),
            "R39-04 ({tag}): 0600 handoff file must exist on disk"
        );
        assert_eq!(
            std::fs::metadata(&handoff_path)
                .expect("meta")
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        let op_id = query_sql_lines(
            &db,
            &format!("SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid}' LIMIT 1"),
        )
        .into_iter()
        .next()
        .expect("op_id");
        drop(orch1);
        drop(store1);

        // Restart #1 while trigger is STILL active: must NOT clobber to write_failed & must retain handoff!
        {
            let (_store_still_blocked, orch_still_blocked) = build_orch(&db, &home_dir).await;
            orch_still_blocked.reattach_or_recover_agents().await;
            let st_b = orch_still_blocked
                .get_control_operation_status(&op_id)
                .await
                .expect("qb")
                .expect("stb");
            assert_eq!(
                st_b.items[0].status, "dispatched",
                "R39-04 ({tag}): dead cleanup MUST NOT overwrite handoff-protected op to write_failed!"
            );
            assert!(
                handoff_path.exists(),
                "R39-04 ({tag}): handoff must survive failed restart"
            );
        }

        // Drop trigger -> Restart #2 MUST settle `agents.model = m-native`, `resolved_at_shim_seq > 0`,
        // status `applied` / `partially_applied`, AND reclaim handoff file!
        run_sql(&db, "DROP TRIGGER reject_r39_04_applied;");
        let expected_agg = if combo_handoff {
            "partially_applied"
        } else {
            "applied"
        };
        {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            orch2.reattach_or_recover_agents().await;
            let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
            assert_eq!(
                ag2.model.as_deref(),
                Some("m-native"),
                "R39-04 ({tag}): agents.model must settle to m-native!"
            );
            if combo_handoff {
                assert_eq!(
                    ag2.effort, None,
                    "R39-04 combo: unexecuted step 1 effort must remain None!"
                );
            }
            let st2 = orch2
                .get_control_operation_status(&op_id)
                .await
                .expect("q2")
                .expect("st2");
            assert_eq!(
                st2.status, expected_agg,
                "R39-04 ({tag}): unexpected aggregate {st2:?}"
            );
            assert_eq!(st2.items[0].status, "applied");
            assert!(
                st2.items[0].resolved_at_shim_seq > 0,
                "R39-04 ({tag}): resolved_at_shim_seq must be > 0, got {}",
                st2.items[0].resolved_at_shim_seq
            );
            if combo_handoff {
                assert_eq!(st2.items[1].status, "cancelled");
            }
            let binding_seq: i64 = query_sql_lines(
                &db,
                &format!("SELECT resolved_at_shim_seq FROM shim_rpc_bindings WHERE agent_id = '{aid}' LIMIT 1"),
            )
            .into_iter()
            .next()
            .expect("binding seq")
            .parse()
            .expect("i64");
            assert!(
                binding_seq > 0,
                "R39-04 ({tag}): shim_rpc_bindings.resolved_at_shim_seq must be > 0!"
            );
            assert!(
                !handoff_path.exists(),
                "R39-04 ({tag}): handoff file must be deleted after SQLite settlement succeeds!"
            );
        }

        // Restart #3: stays cleanly settled!
        {
            let (store3, orch3) = build_orch(&db, &home_dir).await;
            orch3.reattach_or_recover_agents().await;
            let ag3 = store3.get_agent(&aid).expect("get3").expect("ag3");
            assert_eq!(ag3.model.as_deref(), Some("m-native"));
            let st3 = orch3
                .get_control_operation_status(&op_id)
                .await
                .expect("q3")
                .expect("st3");
            assert_eq!(st3.status, expected_agg);
        }
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end Round 40 regression covering ALL 5 P1 findings + 1 Nit (`R40-01` ~ `R40-05` + `N40-01`):
/// 1. `R40-01`: Evicting `control_write_id` past the 65,536 memory window via real
///    `write_control_line_confirmed` still detects `Delivered` via the `0600` disk ledger on
///    both `QueryWriteStatus` and `WriteStdin`, so cold reattach delivers RPC 3 strictly ONCE
///    (while an unseen key returns `NotDelivered`).
/// 2. `R40-02`: Holding the FIRST `QueryWriteStatusAck` for 2.4s via a live UDS proxy in front
///    of the real shim during crash-before-write cold reattach does NOT block Prompt E and
///    automatically retries with bounded backoff on the SAME live connection, settling mode +
///    model cleanly with 1/1 peer deliveries.
/// 3. `R40-03`: Real peer control replies (`result={}` and `-32602 / refused40`) emitted while
///    the daemon is offline survive both clean `exit 0` AND 290+ stderr 256-frame ring eviction
///    via `orbit-shim`'s persistent `0600` control-response ledger (reclaimed strictly after
///    SQLite commit), while truly reply-less `exit 0` still converges to `write_failed`.
/// 4. `R40-04`: A delayed `0600` handoff replay from older physical instance `inst_1`
///    (`m-native`, RPC 3) records `applied` + `resolved_at_shim_seq > 0` without ever
///    regressing `agents.model` away from newer instance `inst_2`'s `newer40` (RPC 3).
/// 5. `R40-05`: `chmod 000` on `<db>.control-settlement.jsonl` pauses dead `write_failed`
///    cleanup fail-closed (`dispatched` preserved), routes a second concurrent handoff
///    (`other40`) to an isolated `0600` `.spill-*.jsonl` without overwriting the primary file,
///    and settles + reclaims BOTH files cleanly once readability and SQLite recover.
/// 6. `N40-01`: Normal interleaved supersession reports `partially applied: superseded ...`
///    WITHOUT misleading `"transport failure"` wording.
#[cfg(unix)]
#[tokio::test]
async fn r40_01_02_03_04_05_n40_01_comprehensive_control_resilience() {
    use std::os::unix::fs::PermissionsExt as _;

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r40_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let ws_dir = home_dir.join("ws");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r40_acp_peer".into(),
            name: "R40 Real Shim ACP Peer".into(),
            description: "R40 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r40_acp_peer");

    let acp_peer_py = home_dir.join("r40_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
ctrl_log = os.path.join(ctrl, "controls.jsonl")
state_path = os.path.join(ctrl, "adopted_config.json")
lock = threading.Lock()
state = {"mode": "default", "model": None, "effort": "medium", "models_received": [], "counts": {}}

def save_state():
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.replace(tmp, state_path)

save_state()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def handle_delayed_control(rid, method, params):
    if method == "session/set_mode":
        while os.path.exists(os.path.join(ctrl, "hold_set_mode_reply")):
            time.sleep(0.02)
        if os.path.exists(os.path.join(ctrl, "exit_on_set_mode_before_reply")):
            while os.path.exists(os.path.join(ctrl, "hold_exit_signal")):
                time.sleep(0.02)
            os._exit(0)
        with lock:
            state["mode"] = params.get("modeId")
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_model":
        m = params.get("modelId")
        while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
            time.sleep(0.02)
        if os.path.exists(os.path.join(ctrl, f"exit_before_reply_{m}")):
            os._exit(0)
        if os.path.exists(os.path.join(ctrl, f"reject_model_{m}")):
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "refused40"}})
            if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
                time.sleep(0.05)
                os._exit(0)
            return
        with lock:
            state["models_received"].append(m)
            state["model"] = m
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
        if os.path.exists(os.path.join(ctrl, f"flood_stderr_after_{m}")):
            for i in range(295):
                sys.stderr.write(f"r40_stderr_noise_{i}\n")
            sys.stderr.flush()
            with open(os.path.join(ctrl, "stderr_flood_done"), "w") as f:
                f.write("done\n")
        if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
            time.sleep(0.05)
            os._exit(0)
    elif method == "session/set_config_option":
        v = params.get("value")
        with lock:
            state["effort"] = v
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "r40/noop":
        continue
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r40_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}, {"id": "acceptEdits"}]},
                "configOptions": [{"id": "reasoning_effort", "category": "thought_level", "currentValue": "medium", "options": [{"value": "low"}, {"value": "medium"}, {"value": "high"}]}],
            },
        })
    elif method in ("session/set_mode", "session/set_model", "session/set_config_option"):
        with lock:
            state["counts"][method] = state["counts"].get(method, 0) + 1
            save_state()
        with open(ctrl_log, "a") as f:
            f.write(json.dumps({"id": rid, "method": method, "params": params}) + "\n")
        threading.Thread(target=handle_delayed_control, args=(rid, method, params), daemon=True).start()
    elif method == "session/prompt":
        text = ""
        for p in params.get("prompt") or []:
            if isinstance(p, dict) and p.get("type") == "text":
                text += p.get("text", "")
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"ACP40_ACK:{text}"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let claude_peer_py = home_dir.join("r40_claude_peer.py");
    std::fs::write(
        &claude_peer_py,
        r#"import json, os, sys, threading, time
ctrl = sys.argv[1]
ctrl_log = os.path.join(ctrl, "controls.jsonl")
state_path = os.path.join(ctrl, "adopted_config.json")
lock = threading.Lock()
state = {"model": None, "effort": None, "models_received": [], "efforts_received": []}

def save_state():
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.replace(tmp, state_path)

save_state()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

emit({"type": "system", "subtype": "init", "session_id": "r40_claude_sess_1"})

def handle_control(req_id, req):
    sub = req.get("subtype", "")
    if sub == "set_model":
        m = req.get("model")
        while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
            time.sleep(0.02)
        with lock:
            state["models_received"].append(m)
            state["model"] = m
            save_state()
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})
        if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
            time.sleep(0.06)
            os._exit(0)
    elif sub == "apply_flag_settings":
        eff = (req.get("settings") or {}).get("effortLevel")
        with lock:
            state["efforts_received"].append(eff)
            state["effort"] = eff
            save_state()
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})
    else:
        emit({"type": "control_response", "response": {"subtype": "success", "request_id": req_id}})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    if msg.get("type") == "control_request":
        req_id = msg.get("request_id", "")
        req = msg.get("request") or {}
        with open(ctrl_log, "a") as f:
            f.write(json.dumps({"request_id": req_id, "request": req}) + "\n")
        threading.Thread(target=handle_control, args=(req_id, req), daemon=True).start()
"#,
    )
    .expect("write claude peer");

    let spawn_py_shim = |tag: &str, script: &Path, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r40_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r40".into(),
                    title: "R40".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r40".into(),
                "tok_r40".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str, provider: ProviderKind, acp_id: Option<&str>| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r40".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider,
        acp_agent_id: acp_id.map(ToOwned::to_owned),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3 python");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3 python");
        assert!(out.status.success(), "sqlite3 query failed: {sql}");
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect()
    };

    // =========================================================================
    // PART 1 (`R40-01`): Evict original `control_write_id` past 65,536 memory
    // entries via production `write_control_line_confirmed` -> disk ledger proves
    // `Delivered`, unseen key returns `NotDelivered`, cold reattach delivers ONCE!
    // =========================================================================
    {
        let aid = "ag_r40_01_eviction";
        let ctrl = home_dir.join("ctrl_r40_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_m-native"), "1").expect("hold");
        let db = home_dir.join("r40_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid, ProviderKind::Acp, Some("r40_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r40_01")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 01");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r40_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        assert!(!sinst.is_empty());

        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
        let err = orch1
            .set_agent_model(aid, Some("m-native".into()))
            .await
            .expect_err("held m-native must time out");
        let op_id = err
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id");
        let rpc_key = query_sql_lines(
            &db,
            &format!("SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op_id}' LIMIT 1"),
        )
        .into_iter()
        .next()
        .expect("rpc_key");
        let orig_cwid =
            orbit_providers::driver::control_write_idempotency_key(&sinst, &op_id, 0, &rpc_key);
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Pad 65,538 distinct keys via production `write_control_line_confirmed` so `orig_cwid`
        // is completely evicted from RAM's 65,536-entry window!
        {
            let pad_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("pad connect");
            assert!(
                pad_cli
                    .dispatched_control_ids()
                    .iter()
                    .any(|k| k == &orig_cwid),
                "R40-01: orig_cwid must start in AttachAck"
            );
            let noop_line = r#"{"jsonrpc":"2.0","method":"r40/noop","params":{}}"#;
            for i in 0..65_538u32 {
                let k = format!("ctrl:{sinst}:pad:0:n:{i}");
                pad_cli
                    .write_control_line_confirmed(&k, noop_line, std::time::Duration::from_secs(5))
                    .await
                    .expect("pad write");
            }
        }

        // Re-verify: evicted from AttachAck (65,536 window), YET QueryWriteStatus proves
        // `Delivered` via the `0600` disk ledger while an unseen key proves `NotDelivered`!
        {
            let verify_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("verify connect");
            assert_eq!(verify_cli.dispatched_control_ids().len(), 65_536);
            assert!(
                !verify_cli
                    .dispatched_control_ids()
                    .iter()
                    .any(|k| k == &orig_cwid),
                "R40-01: orig_cwid must be evicted from 65,536 RAM window"
            );
            let unseen = format!("ctrl:{sinst}:never:0:n:999999");
            let q = verify_cli
                .query_write_status_in_band(
                    &[orig_cwid.clone(), unseen.clone()],
                    std::time::Duration::from_secs(5),
                )
                .await
                .expect("qws");
            assert!(q.supported);
            let map: HashMap<String, orbit_shim::ShimWriteStatus> = q
                .entries
                .into_iter()
                .map(|e| (e.idempotency_key, e.status))
                .collect();
            assert!(
                matches!(
                    map.get(&orig_cwid),
                    Some(orbit_shim::ShimWriteStatus::Delivered { .. })
                ),
                "R40-01: evicted orig_cwid MUST still return Delivered via 0600 disk ledger, got {:?}",
                map.get(&orig_cwid)
            );
            assert!(
                matches!(
                    map.get(&unseen),
                    Some(orbit_shim::ShimWriteStatus::NotDelivered)
                ),
                "R40-01: unseen key on intact disk ledger MUST return NotDelivered, got {:?}",
                map.get(&unseen)
            );
        }

        // Cold-reattach Daemon #2 while reply is STILL held -> verify ZERO duplicate writes!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r40_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 01");
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        let adopted_mid: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(
            adopted_mid["counts"]["session/set_model"].as_u64(),
            Some(1),
            "R40-01: evicted key MUST NOT be re-dispatched on cold reattach!"
        );

        // Release reply -> settles cleanly to applied with peer count STILL strictly 1!
        let _ = std::fs::remove_file(ctrl.join("hold_model_m-native"));
        let dl_ok = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
        while tokio::time::Instant::now() < dl_ok {
            if let Ok(Some(st)) = orch2.get_control_operation_status(&op_id).await
                && st.status == "applied"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let st = orch2
            .get_control_operation_status(&op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(st.status, "applied");
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("m-native")
        );
        let adopted_end: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(
            adopted_end["counts"]["session/set_model"].as_u64(),
            Some(1),
            "R40-01: physical peer deliveries of RPC 3 MUST remain strictly 1!"
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R40-02`): Holding FIRST `QueryWriteStatusAck` for 2.4s via UDS
    // proxy does NOT stall Prompt E and auto-recovers on the SAME live connection!
    // =========================================================================
    {
        use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _};

        let aid = "ag_r40_02_retry";
        let ctrl = home_dir.join("ctrl_r40_02");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r40_02.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("02", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid, ProviderKind::Acp, Some("r40_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r40_02")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 02");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r40_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        assert!(!sinst.is_empty());

        // Simulate crash AFTER step 0 claimed `dispatched` and BEFORE writing shim!
        detach_daemon_keep_shim(orch1, aid).await;
        let plan_json = serde_json::to_string(&SessionMode::Plan).expect("plan");
        let op_id = "ctrl_r40_02_proxy_retry";
        store1
            .reserve_and_persist_control_op_batch_with_payloads(
                aid,
                "gen_r40_02",
                &sinst,
                10,
                Some(op_id),
                &[
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"sessionId":"r40_acp_sess_1","modeId":"plan"}}"#,
                    },
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "claim40",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"sessionId":"r40_acp_sess_1","modelId":"claim40"}}"#,
                    },
                ],
            )
            .expect("reserve 02");
        assert_eq!(
            store1
                .claim_shim_control_op_item_for_dispatch(op_id, 0, false)
                .expect("claim 0"),
            orbit_store::ControlOpDispatchClaim::Claimed
        );
        drop(store1);

        // Move real shim socket aside & interpose a UDS proxy at `sock` that holds ONLY the
        // FIRST `QueryWriteStatusAck` for 2.4 seconds!
        let backend_sock = home_dir.join("shims/r40_02_backend.sock");
        std::fs::rename(&sock, &backend_sock).expect("rename backend sock");
        let delayed_first_qws = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let delayed_flag_clone = Arc::clone(&delayed_first_qws);
        let listener = tokio::net::UnixListener::bind(&sock).expect("bind proxy");
        let backend_clone = backend_sock.clone();
        let proxy_task = tokio::spawn(async move {
            while let Ok((client_stream, _)) = listener.accept().await {
                let b_sock = backend_clone.clone();
                let d_flag = Arc::clone(&delayed_flag_clone);
                tokio::spawn(async move {
                    let Ok(server_stream) = tokio::net::UnixStream::connect(&b_sock).await else {
                        return;
                    };
                    let (c_r, mut c_w) = client_stream.into_split();
                    let (s_r, mut s_w) = server_stream.into_split();
                    let c2s = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(c_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if s_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let s2c = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(s_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if line.contains("\"query_write_status_ack\"")
                                && !d_flag.swap(true, std::sync::atomic::Ordering::SeqCst)
                            {
                                // Hold the FIRST QueryWriteStatusAck for 2.4s (exceeding the 1s
                                // timeout so attempt #1 times out and bounded backoff retry #2
                                // runs on the SAME live connection!).
                                let held = line.clone();
                                line.clear();
                                tokio::time::sleep(std::time::Duration::from_millis(2400)).await;
                                if c_w.write_all(held.as_bytes()).await.is_err() {
                                    break;
                                }
                                continue;
                            }
                            if c_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let _ = tokio::join!(c2s, s2c);
                });
            }
        });

        // Cold-reattach Daemon #2 ONCE through the proxy!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r40_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 02 via proxy");

        // Send unrelated Prompt E while connection is live — MUST complete cleanly!
        orch2
            .send_prompt(aid, "E_prompt_r40_02".into())
            .await
            .expect("Prompt E must succeed");

        // Wait up to 8s on the SAME live connection (NO second restart!) for bounded backoff
        // retry to recover BOTH mode & model to `applied`!
        let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_rec {
            if let Ok(Some(st)) = orch2.get_control_operation_status(op_id).await
                && st.status == "applied"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
        assert!(
            delayed_first_qws.load(std::sync::atomic::Ordering::SeqCst),
            "R40-02: proxy must have intercepted & delayed the first QueryWriteStatusAck"
        );
        let st = orch2
            .get_control_operation_status(op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(
            st.status, "applied",
            "R40-02: MUST auto-recover on the SAME live connection without a second restart, got {st:?}"
        );
        let ag_ok = store2.get_agent(aid).expect("g").expect("a");
        assert_eq!(ag_ok.mode, SessionMode::Plan);
        assert_eq!(ag_ok.model.as_deref(), Some("claim40"));
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["counts"]["session/set_mode"].as_u64(), Some(1));
        assert_eq!(adopted["counts"]["session/set_model"].as_u64(), Some(1));

        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&sock);
        kill_shim_path(&backend_sock, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R40-03`): Offline `exit 0` after real success (`applied`), real
    // rejection (`-32602 / refused40`), truly reply-less `exit 0` (`write_failed`),
    // AND live 290+ stderr ring eviction (`applied` + ledger reclaimed)!
    // =========================================================================
    for case in [
        "offline_exit_ok",
        "offline_exit_reject",
        "offline_exit_noreply",
        "live_ring_evict",
    ] {
        let aid = format!("ag_r40_03_{case}");
        let ctrl = home_dir.join(format!("ctrl_r40_03_{case}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let model_name = format!("m-{case}");
        std::fs::write(ctrl.join(format!("hold_model_{model_name}")), "1").expect("hold");
        match case {
            "offline_exit_ok" => {
                std::fs::write(ctrl.join(format!("exit_after_reply_{model_name}")), "1")
                    .expect("exit");
            }
            "offline_exit_reject" => {
                std::fs::write(ctrl.join(format!("reject_model_{model_name}")), "1")
                    .expect("reject");
                std::fs::write(ctrl.join(format!("exit_after_reply_{model_name}")), "1")
                    .expect("exit");
            }
            "offline_exit_noreply" => {
                std::fs::write(ctrl.join(format!("exit_before_reply_{model_name}")), "1")
                    .expect("exit");
            }
            "live_ring_evict" => {
                std::fs::write(ctrl.join(format!("flood_stderr_after_{model_name}")), "1")
                    .expect("flood");
            }
            _ => unreachable!(),
        }
        let db = home_dir.join(format!("r40_03_{case}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(&format!("03_{case}"), &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(&aid, ProviderKind::Acp, Some("r40_acp_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(&aid, &format!("gen_r40_03_{case}"))
            .expect("gen");
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 03");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(&aid).ok().flatten().as_deref() == Some("r40_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(&aid);
        assert!(!sinst.is_empty());

        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
        let err = if case == "offline_exit_reject" {
            orch1
                .update_agent(
                    &aid,
                    None,
                    Some(model_name.clone()),
                    Some(ReasoningEffort::High),
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
                .expect_err("held combo must time out")
        } else {
            orch1
                .set_agent_model(&aid, Some(model_name.clone()))
                .await
                .expect_err("held model must time out")
        };
        let op_id = err
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id");
        detach_daemon_keep_shim(orch1, &aid).await;
        drop(store1);

        // Release the held control reply while Daemon is completely offline!
        let _ = std::fs::remove_file(ctrl.join(format!("hold_model_{model_name}")));

        let resp_ledger_path =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);

        if case == "live_ring_evict" {
            // Wait for 295 stderr lines to push the control reply completely out of the 256-frame ring!
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_f && !ctrl.join("stderr_flood_done").exists() {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(ctrl.join("stderr_flood_done").exists());
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            assert!(
                resp_ledger_path.exists(),
                "R40-03 live_ring_evict: 0600 control-response ledger must exist"
            );
            assert_eq!(
                std::fs::metadata(&resp_ledger_path)
                    .expect("meta")
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );

            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(&aid).expect("g2").expect("a2");
            let g2 = orch2.bump_generation(&aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r40_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach live_ring_evict");
            let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_s {
                if let Ok(Some(st)) = orch2.get_control_operation_status(&op_id).await
                    && st.status == "applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let st2 = orch2
                .get_control_operation_status(&op_id)
                .await
                .expect("q")
                .expect("st");
            assert_eq!(
                st2.status, "applied",
                "R40-03 live_ring_evict: ring-evicted reply MUST settle to applied, got {st2:?}"
            );
            assert_eq!(
                store2
                    .get_agent(&aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some(model_name.as_str())
            );
            let dl_del = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
            while tokio::time::Instant::now() < dl_del && resp_ledger_path.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(
                !resp_ledger_path.exists(),
                "R40-03 live_ring_evict: shim response ledger MUST be reclaimed after SQLite commit"
            );
            detach_daemon_keep_shim(orch2, &aid).await;
            kill_shim_path(&sock, shim_task).await;
        } else {
            // Wait for child + shim to exit cleanly (`exit 0`)!
            let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
            let dl_dead = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_dead
                && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
            {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            if case != "offline_exit_noreply" {
                assert!(
                    resp_ledger_path.exists(),
                    "R40-03 ({case}): 0600 shim response ledger MUST survive clean exit 0!"
                );
                assert_eq!(
                    std::fs::metadata(&resp_ledger_path)
                        .expect("meta")
                        .permissions()
                        .mode()
                        & 0o777,
                    0o600
                );
            }

            let (store2, orch2) = build_orch(&db, &home_dir).await;
            orch2.reattach_or_recover_agents().await;
            let st2 = orch2
                .get_control_operation_status(&op_id)
                .await
                .expect("q")
                .expect("st");
            let ag2 = store2.get_agent(&aid).expect("g2").expect("a2");
            match case {
                "offline_exit_ok" => {
                    assert_eq!(
                        st2.status, "applied",
                        "R40-03 offline_exit_ok: MUST settle to applied (NOT write_failed), got {st2:?}"
                    );
                    assert_eq!(ag2.model.as_deref(), Some(model_name.as_str()));
                    assert!(!resp_ledger_path.exists());
                }
                "offline_exit_reject" => {
                    assert_eq!(
                        st2.status, "rejected",
                        "R40-03 offline_exit_reject: MUST preserve rejected, got {st2:?}"
                    );
                    assert!(
                        st2.items[0].error_message.contains("-32602")
                            && st2.items[0].error_message.contains("refused40"),
                        "R40-03 offline_exit_reject: must retain -32602 / refused40, got {}",
                        st2.items[0].error_message
                    );
                    assert_eq!(st2.items[1].status, "cancelled");
                    assert_eq!(ag2.model, None);
                    assert_eq!(ag2.effort, None);
                    assert!(!resp_ledger_path.exists());
                }
                "offline_exit_noreply" => {
                    assert_eq!(
                        st2.status, "write_failed",
                        "R40-03 offline_exit_noreply: reply-less exit 0 MUST still be write_failed, got {st2:?}"
                    );
                    assert_eq!(ag2.model, None);
                }
                _ => unreachable!(),
            }
        }
    }

    // =========================================================================
    // PART 4 (`R40-04`): Delayed `0600` handoff from older physical instance
    // `inst_1` (`m-native`) MUST NEVER overwrite newer `inst_2` (`newer40`)!
    // =========================================================================
    {
        let aid = "ag_r40_04_cross_inst";
        let ctrl1 = home_dir.join("ctrl_r40_04_inst1");
        let ctrl2 = home_dir.join("ctrl_r40_04_inst2");
        std::fs::create_dir_all(&ctrl1).expect("mkdir1");
        std::fs::create_dir_all(&ctrl2).expect("mkdir2");
        std::fs::write(ctrl1.join("exit_after_reply_m-native"), "1").expect("exit1");
        let db = home_dir.join("r40_04.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task1 = spawn_py_shim("04_inst1", &claude_peer_py, &ctrl1, &sock);
        wait_sock(&sock).await;
        let inst1 = {
            let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("conn1");
            let inst = c.shim_instance_id().expect("inst1").to_string();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init1");
            inst
        };

        let ag = mk_agent(aid, ProviderKind::ClaudeCode, None);
        store1
            .upsert_agent(&ag, Some("r40_claude_sess_1"))
            .expect("ag");
        store1
            .reset_agent_shim_generation_with_instance(aid, "gen_r40_04_1", &inst1)
            .expect("gen1");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, "gen_r40_04_1", 1);
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                Some("r40_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn inst1");

        // Reject ONLY `m-native` settlement so `inst_1` spills into `0600` handoff while
        // `inst_2`'s `newer40` commits cleanly!
        run_sql(
            &db,
            "CREATE TRIGGER reject_r40_04_old BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.status = 'applied' AND NEW.target_value = 'm-native'
                 BEGIN
                     SELECT RAISE(ABORT, 'block-old-inst-m-native');
                 END;",
        );
        let err1 = orch1
            .set_agent_model(aid, Some("m-native".into()))
            .await
            .expect_err("inst_1 m-native must hit trigger");
        assert!(err1.to_string().contains("block-old-inst-m-native"));
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task1).await;
        let dl_c1 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_c1
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let op1_id = query_sql_lines(
            &db,
            &format!("SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid}' LIMIT 1"),
        )
        .into_iter()
        .next()
        .expect("op1_id");
        drop(orch1);
        drop(store1);

        // Spawn fresh physical instance `inst_2` and apply `newer40`!
        let shim_task2 = spawn_py_shim("04_inst2", &claude_peer_py, &ctrl2, &sock);
        wait_sock(&sock).await;
        let inst2 = {
            let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("conn2");
            let inst = c.shim_instance_id().expect("inst2").to_string();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init2");
            inst
        };
        assert_ne!(inst1, inst2);

        let (store2, orch2) = build_orch(&db, &home_dir).await;
        store2
            .reset_agent_shim_generation_with_instance(aid, "gen_r40_04_2", &inst2)
            .expect("gen2");
        let _ = store2.set_agent_shim_cursor_for_generation(aid, "gen_r40_04_2", 1);
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r40_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("spawn inst2");
        orch2
            .set_agent_model(aid, Some("newer40".into()))
            .await
            .expect("R40-04: inst_2 newer40 MUST succeed");
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("newer40")
        );
        let op2_id = query_sql_lines(
            &db,
            &format!(
                "SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid}' AND target_value = 'newer40' LIMIT 1"
            ),
        )
        .into_iter()
        .next()
        .expect("op2_id");
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);

        // Drop trigger & restart Daemon #3 and Daemon #4: old handoff settles `op1 = applied`,
        // deletes handoff file, AND `agents.model` STRICTLY STAYS `newer40`!
        run_sql(&db, "DROP TRIGGER reject_r40_04_old;");
        for _ in 0..2 {
            let (store_n, orch_n) = build_orch(&db, &home_dir).await;
            orch_n.reattach_or_recover_agents().await;
            assert_eq!(
                store_n
                    .get_agent(aid)
                    .expect("gn")
                    .expect("an")
                    .model
                    .as_deref(),
                Some("newer40"),
                "R40-04: delayed older-instance handoff MUST NEVER regress agents.model to m-native!"
            );
            let st1 = orch_n
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("s1");
            let st2 = orch_n
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("s2");
            assert_eq!(st1.status, "applied");
            assert!(st1.items[0].resolved_at_shim_seq > 0);
            assert_eq!(st2.status, "applied");
            assert!(
                !store_n
                    .control_settlement_handoff_path()
                    .expect("hp")
                    .exists()
            );
            detach_daemon_keep_shim(orch_n, aid).await;
        }
        kill_shim_path(&sock, shim_task2).await;
    }

    // =========================================================================
    // PART 5 (`R40-05`): `chmod 000` primary handoff pauses dead `write_failed`
    // cleanup fail-closed, spills `other40` to isolated `0600` `.spill-*.jsonl`,
    // and recovers + reclaims BOTH once readability & SQLite recover!
    // =========================================================================
    {
        let aid1 = "ag_r40_05_a";
        let aid2 = "ag_r40_05_b";
        let ctrl1 = home_dir.join("ctrl_r40_05_a");
        let ctrl2 = home_dir.join("ctrl_r40_05_b");
        std::fs::create_dir_all(&ctrl1).expect("m1");
        std::fs::create_dir_all(&ctrl2).expect("m2");
        std::fs::write(ctrl1.join("exit_after_reply_m-native"), "1").expect("e1");
        std::fs::write(ctrl2.join("exit_after_reply_other40"), "1").expect("e2");
        let db = home_dir.join("r40_05.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock1 = orch1.shim_socket_path("a", aid1).expect("s1");
        let shim_task1 = spawn_py_shim("05_a", &acp_peer_py, &ctrl1, &sock1);
        wait_sock(&sock1).await;

        let ag1 = mk_agent(aid1, ProviderKind::Acp, Some("r40_acp_peer"));
        store1.upsert_agent(&ag1, None).expect("ag1");
        store1
            .reset_agent_shim_generation(aid1, "gen_r40_05_a")
            .expect("g1");
        let g1 = orch1.bump_generation(aid1).await;
        orch1
            .spawn_and_wire_driver(
                &ag1,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 05a");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid1).ok().flatten().as_deref() == Some("r40_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        run_sql(
            &db,
            "CREATE TRIGGER reject_r40_05_all BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.status = 'applied'
                 BEGIN
                     SELECT RAISE(ABORT, 'block-r40-05-settle');
                 END;",
        );
        let _ = orch1
            .set_agent_model(aid1, Some("m-native".into()))
            .await
            .expect_err("op1 must fail into handoff");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task1).await;
        let dl_d1 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d1
            && (sock1.exists() || orbit_shim::is_recorded_shim_alive(&sock1))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let op1_id = query_sql_lines(
            &db,
            &format!("SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid1}' LIMIT 1"),
        )
        .into_iter()
        .next()
        .expect("op1");
        let primary_handoff = store1
            .control_settlement_handoff_path()
            .expect("primary handoff");
        assert!(primary_handoff.exists());
        drop(orch1);
        drop(store1);

        // Revoke read/write permission (`chmod 000`) on primary handoff!
        std::fs::set_permissions(&primary_handoff, std::fs::Permissions::from_mode(0o000))
            .expect("chmod 000");

        // Cold-start Daemon #2 while primary is `000`: op1 MUST STAY `dispatched` (NEVER
        // `write_failed`!), AND a second op `other40` spills cleanly to `.spill-*.jsonl`!
        let op2_id = {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            orch2.reattach_or_recover_agents().await;
            let st1_locked = orch2
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("s1");
            assert_eq!(
                st1_locked.items[0].status, "dispatched",
                "R40-05: unreadable handoff MUST pause dead write_failed cleanup (got {st1_locked:?})"
            );

            // Trigger a second handoff (`other40`) during the SAME `chmod 000` window!
            let sock2 = orch2.shim_socket_path("a", aid2).expect("s2");
            let shim_task2 = spawn_py_shim("05_b", &acp_peer_py, &ctrl2, &sock2);
            wait_sock(&sock2).await;
            let ag2 = mk_agent(aid2, ProviderKind::Acp, Some("r40_acp_peer"));
            store2.upsert_agent(&ag2, None).expect("ag2");
            store2
                .reset_agent_shim_generation(aid2, "gen_r40_05_b")
                .expect("g2");
            let g2 = orch2.bump_generation(aid2).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    None,
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("spawn 05b");
            let dl2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl2 {
                if store2.get_persistence_ref(aid2).ok().flatten().as_deref()
                    == Some("r40_acp_sess_1")
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            let _ = orch2
                .set_agent_model(aid2, Some("other40".into()))
                .await
                .expect_err("op2 must spill into isolated 0600 file");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task2).await;
            let dl_d2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_d2
                && (sock2.exists() || orbit_shim::is_recorded_shim_alive(&sock2))
            {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            query_sql_lines(
                &db,
                &format!(
                    "SELECT op_id FROM shim_control_operations WHERE agent_id = '{aid2}' LIMIT 1"
                ),
            )
            .into_iter()
            .next()
            .expect("op2")
        };

        // Verify isolated 0600 self-sealed spill file exists while primary is still intact!
        let spill_files: Vec<PathBuf> = std::fs::read_dir(&home_dir)
            .expect("rd")
            .filter_map(|e| e.ok().map(|x| x.path()))
            .filter(|p| {
                p.file_name().and_then(|n| n.to_str()).is_some_and(|n| {
                    n.contains("r40_05.db.control-settlement.spill-") && n.ends_with(".jsonl")
                })
            })
            .collect();
        assert_eq!(
            spill_files.len(),
            1,
            "R40-05: second handoff must create isolated spill file without touching primary"
        );
        assert_eq!(
            std::fs::metadata(&spill_files[0])
                .expect("m")
                .permissions()
                .mode()
                & 0o777,
            0o600
        );

        // Restore permissions & drop trigger -> restart MUST settle BOTH op1 and op2 to
        // `applied` and delete BOTH primary and spill files!
        std::fs::set_permissions(&primary_handoff, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600");
        run_sql(&db, "DROP TRIGGER reject_r40_05_all;");
        {
            let (store3, orch3) = build_orch(&db, &home_dir).await;
            orch3.reattach_or_recover_agents().await;
            let st1 = orch3
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("s1");
            let st2 = orch3
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("s2");
            assert_eq!(
                st1.status, "applied",
                "R40-05: op1 MUST settle to applied after chmod 600, got {st1:?}"
            );
            assert_eq!(
                st2.status, "applied",
                "R40-05: op2 MUST settle to applied from spill file, got {st2:?}"
            );
            assert_eq!(
                store3
                    .get_agent(aid1)
                    .expect("g1")
                    .expect("a1")
                    .model
                    .as_deref(),
                Some("m-native")
            );
            assert_eq!(
                store3
                    .get_agent(aid2)
                    .expect("g2")
                    .expect("a2")
                    .model
                    .as_deref(),
                Some("other40")
            );
            assert!(!primary_handoff.exists());
            assert!(!spill_files[0].exists());
        }
    }

    // =========================================================================
    // PART 6 (`N40-01`): Normal interleaved supersession reports
    // `partially applied: superseded ...` WITHOUT `"transport failure"`!
    // =========================================================================
    {
        let aid = "ag_n40_01_wording";
        let ctrl = home_dir.join("ctrl_n40_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("n40_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("n40", &claude_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let inst1 = {
            let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("conn");
            let inst = c.shim_instance_id().expect("inst").to_string();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init");
            inst
        };
        let ag = mk_agent(aid, ProviderKind::ClaudeCode, None);
        store1
            .upsert_agent(&ag, Some("r40_claude_sess_1"))
            .expect("ag");
        store1
            .reset_agent_shim_generation_with_instance(aid, "gen_n40_01", &inst1)
            .expect("gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, "gen_n40_01", 1);
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                Some("r40_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn n40");

        std::fs::write(ctrl.join("hold_model_old-n40"), "1").expect("hold");
        let orch_bg = Arc::clone(&orch1);
        let op1_task = tokio::spawn(async move {
            orch_bg
                .update_agent(
                    aid,
                    None,
                    Some("old-n40".into()),
                    Some(ReasoningEffort::High),
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
        });
        let dl_r = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_r {
            if std::fs::read_to_string(ctrl.join("controls.jsonl"))
                .unwrap_or_default()
                .contains("old-n40")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        orch1
            .update_agent(
                aid,
                None,
                Some("new-n40".into()),
                Some(ReasoningEffort::Low),
                None,
                None,
                None,
                None,
                None,
            )
            .await
            .expect("Op2 must succeed");
        let _ = std::fs::remove_file(ctrl.join("hold_model_old-n40"));
        let op1_err = tokio::time::timeout(std::time::Duration::from_secs(6), op1_task)
            .await
            .expect("join")
            .expect("panic")
            .expect_err("Op1 must return partial Err");
        let err_text = op1_err.to_string();
        assert!(
            err_text.contains("partially applied:")
                && err_text.contains("superseded by newer control operation"),
            "N40-01: expected accurate partial-applied supersession reason, got: {err_text}"
        );
        assert!(
            !err_text.contains("transport failure"),
            "N40-01: normal supersession MUST NOT mention `transport failure`, got: {err_text}"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end Round 41 regression covering ALL 5 P1 invariants (`R41-01` ~ `R41-05`):
/// 1. `R41-01`: After 65,538 real `write_control_line_confirmed` writes evict RPC 3 from RAM,
///    truncating the `0600` disk ledger to 0 bytes OR removing 1 complete record causes
///    `QueryWriteStatus` to return `Unknown` (NEVER `NotDelivered`), cold reattach AND direct
///    `WriteStdin` both refuse duplicate delivery (physical peer count strictly == 1).
/// 2. `R41-02`: (a) Confirmed `Failed(Broken pipe)` on reattach settles immediately to
///    `write_failed` with **0 outbound `WriteStdin`** observed by a live UDS proxy;
///    (b) 512 KiB backpressure request observed as `InFlight` on reattach keeps polling via
///    bounded backoff on the SAME live connection and converges to `write_failed` once child
///    closes stdin!
/// 3. `R41-03`: Pre-R40 schema DB (without `op_seq` / `agent_field_versions`) holding two
///    same-instance in-flight `dispatched` model updates (RPC 4 -> `first41`, RPC 5 ->
///    `second41`) upgrades cleanly via `OrbitStore::open` (`0` rows `op_seq <= 0`) and yields
///    `agents.model == Some("second41")` under BOTH in-order (4 -> 5) and reverse (5 -> 4)
///    replies (surviving cold reattach), while delayed older-instance receipts never regress it.
/// 4. `R41-04`: (a) Dropping `AckControlResponses` via live UDS proxy keeps the `0600` shim
///    response ledger until forwarding recovers and reattach reclaims BOTH ledger and `.seal`
///    to 0 bytes; (b) SQLite trigger rejection -> DB handoff -> peer exit -> drop trigger ->
///    restart cleans BOTH DB handoff + `.seal` AND dead shim control-response ledger + `.seal`
///    to 0 bytes!
/// 5. `R41-05`: Existing `0600` shim control-response primary ledger truncated to 0 bytes (and
///    separately 1-line deleted) pauses dead `write_failed` cleanup (`op1` stays `dispatched`),
///    while an independent spill (`op2`) still settles `applied`; restoring original bytes and
///    restarting settles `op1` to `applied` and deletes ALL ledger + `.seal` files!
#[cfg(unix)]
#[tokio::test]
async fn r41_01_02_03_04_05_comprehensive_control_invariants() {
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r41_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let ws_dir = home_dir.join("ws");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r41_acp_peer".into(),
            name: "R41 Real Shim ACP Peer".into(),
            description: "R41 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r41_acp_peer");

    let acp_peer_py = home_dir.join("r41_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
state_path = os.path.join(ctrl, "adopted_config.json")
lock = threading.Lock()
state = {"mode": "default", "model": None, "effort": "medium", "models_received": [], "counts": {}}

def save_state():
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.replace(tmp, state_path)

save_state()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def handle_delayed_control(rid, method, params):
    if method == "session/set_mode":
        while os.path.exists(os.path.join(ctrl, "hold_set_mode_reply")):
            time.sleep(0.02)
        with lock:
            state["mode"] = params.get("modeId")
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_model":
        m = params.get("modelId")
        while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
            time.sleep(0.02)
        with lock:
            state["models_received"].append(m)
            state["model"] = m
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
        if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
            time.sleep(0.06)
            os._exit(0)
    elif method == "session/set_config_option":
        v = params.get("value")
        with lock:
            state["effort"] = v
            save_state()
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})

buf = b""
while True:
    if os.path.exists(os.path.join(ctrl, "close_stdin_now")):
        try:
            sys.stdin.close()
        except Exception:
            pass
        try:
            os.close(0)
        except OSError:
            pass
        with open(os.path.join(ctrl, "stdin_closed"), "w") as f:
            f.write("closed\n")
        while not os.path.exists(os.path.join(ctrl, "allow_exit_after_close")):
            time.sleep(0.05)
        os._exit(0)
    if os.path.exists(os.path.join(ctrl, "pause_reading_stdin")):
        p_mark = os.path.join(ctrl, "stdin_paused")
        if not os.path.exists(p_mark):
            with open(p_mark, "w") as f:
                f.write("paused\n")
        time.sleep(0.02)
        continue
    if b"\n" not in buf:
        try:
            ready, _, _ = select.select([0], [], [], 0.02)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "allow_exit_after_close")):
                time.sleep(0.05)
            os._exit(0)
        if not ready:
            continue
        try:
            chunk = os.read(0, 4096)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "allow_exit_after_close")):
                time.sleep(0.05)
            os._exit(0)
        if not chunk:
            if buf:
                raw_bytes = buf
                buf = b""
            else:
                if os.path.exists(os.path.join(ctrl, "close_stdin_now")):
                    while not os.path.exists(os.path.join(ctrl, "allow_exit_after_close")):
                        time.sleep(0.05)
                break
        else:
            buf += chunk
            if b"\n" not in buf:
                continue
            raw_bytes, buf = buf.split(b"\n", 1)
    else:
        raw_bytes, buf = buf.split(b"\n", 1)
    raw = raw_bytes.decode("utf-8", errors="replace").strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "r41/noop":
        continue
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r41_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}, {"id": "acceptEdits"}]},
                "configOptions": [{"id": "reasoning_effort", "category": "thought_level", "currentValue": "medium", "options": [{"value": "low"}, {"value": "medium"}, {"value": "high"}]}],
            },
        })
    elif method in ("session/set_mode", "session/set_model", "session/set_config_option"):
        with lock:
            state["counts"][method] = state["counts"].get(method, 0) + 1
            save_state()
        threading.Thread(target=handle_delayed_control, args=(rid, method, params), daemon=True).start()
    elif method == "session/prompt":
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACP41_OK"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let spawn_py_shim = |tag: &str, script: &Path, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r41_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r41".into(),
                    title: "R41".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r41".into(),
                "tok_r41".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r41".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r41_acp_peer".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3");
        assert!(out.status.success(), "sqlite3 query failed: {sql}");
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect()
    };

    // =========================================================================
    // PART 1 (`R41-01`): Evict RPC 3 past 65,536 memory window -> truncate
    // 0600 disk ledger to 0 bytes AND drop 1 complete record -> QueryWriteStatus
    // MUST return `Unknown` (NEVER `NotDelivered`), cold reattach AND direct
    // WriteStdin MUST keep physical peer deliveries strictly == 1!
    // =========================================================================
    {
        let aid = "ag_r41_01_witness";
        let ctrl = home_dir.join("ctrl_r41_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_m-native"), "1").expect("hold");
        let db = home_dir.join("r41_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_01")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 01");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
        let err = orch1
            .set_agent_model(aid, Some("m-native".into()))
            .await
            .expect_err("held must timeout");
        let op_id = err
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id");
        let rpc_key = query_sql_lines(
            &db,
            &format!("SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op_id}' LIMIT 1"),
        )[0]
        .clone();
        let orig_cwid =
            orbit_providers::driver::control_write_idempotency_key(&sinst, &op_id, 0, &rpc_key);
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Pad 65,538 distinct keys so `orig_cwid` is evicted from the 65,536 RAM window!
        {
            let pad_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("pad");
            let noop_line = r#"{"jsonrpc":"2.0","method":"r41/noop","params":{}}"#;
            for i in 0..65_538u32 {
                let k = format!("ctrl:{sinst}:pad:0:n:{i}");
                pad_cli
                    .write_control_line_confirmed(&k, noop_line, std::time::Duration::from_secs(5))
                    .await
                    .expect("pad write");
            }
        }

        let disk_ledger =
            orbit_shim::control_write_ledger_file_path(&home_dir.join("shims"), &sinst);
        let orig_disk = std::fs::read(&disk_ledger).expect("read disk ledger");

        // Damage variant A: truncate 0600 file to 0 bytes; variant B: remove 1 complete record (`orig_cwid`)!
        for damage in ["zero_bytes", "drop_one_line"] {
            if damage == "zero_bytes" {
                std::fs::write(&disk_ledger, b"").expect("truncate 0");
            } else {
                let s = String::from_utf8(orig_disk.clone()).expect("utf8");
                let dropped: String = s
                    .lines()
                    .filter(|l| l.trim() != orig_cwid)
                    .map(|l| format!("{l}\n"))
                    .collect();
                std::fs::write(&disk_ledger, dropped.as_bytes()).expect("drop 1 line");
            }

            // Direct QueryWriteStatus MUST return `Unknown` (NEVER `NotDelivered`)!
            let q = ShimClient::query_write_status(&sock, std::slice::from_ref(&orig_cwid))
                .await
                .expect("qws");
            assert!(
                matches!(
                    q.entries.first().map(|e| &e.status),
                    Some(orbit_shim::ShimWriteStatus::Unknown)
                ),
                "R41-01 ({damage}): damaged ledger MUST return Unknown, got {:?}",
                q.entries
            );

            // Direct active WriteStdin with `orig_cwid` MUST fail-closed (NEVER duplicate)!
            let direct_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("direct cli");
            assert!(
                direct_cli
                    .write_control_line_confirmed(
                        &orig_cwid,
                        r#"{"jsonrpc":"2.0","id":3,"method":"session/set_model","params":{"sessionId":"r41_acp_sess_1","modelId":"m-native"}}"#,
                        std::time::Duration::from_secs(2),
                    )
                    .await
                    .is_err(),
                "R41-01 ({damage}): direct WriteStdin on Indeterminate ledger MUST fail closed!"
            );
            drop(direct_cli);

            // Cold-reattach Daemon #2 while ledger is damaged -> MUST NOT re-dispatch!
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
            let g2 = orch2.bump_generation(aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r41_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach damaged");
            tokio::time::sleep(std::time::Duration::from_millis(350)).await;
            let adopted: serde_json::Value = serde_json::from_str(
                &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
            )
            .expect("json");
            assert_eq!(
                adopted["counts"]["session/set_model"].as_u64(),
                Some(1),
                "R41-01 ({damage}): physical peer deliveries MUST stay strictly 1!"
            );
            detach_daemon_keep_shim(orch2, aid).await;
            drop(store2);
        }

        // Restore intact ledger & release reply -> settles cleanly with peer count STILL 1!
        std::fs::write(&disk_ledger, &orig_disk).expect("restore");
        let _ = std::fs::remove_file(ctrl.join("hold_model_m-native"));
        let (store3, orch3) = build_orch(&db, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("g3").expect("a3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                PathBuf::from("true"),
                Some("r41_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach restored");
        let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
        while tokio::time::Instant::now() < dl_s {
            if let Ok(Some(st)) = orch3.get_control_operation_status(&op_id).await
                && st.status == "applied"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let st_final = orch3
            .get_control_operation_status(&op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(
            st_final.status, "applied",
            "R41-01: restored ledger must settle op to applied, got {st_final:?}"
        );
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["counts"]["session/set_model"].as_u64(), Some(1));
        detach_daemon_keep_shim(orch3, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R41-02`):
    // (2a) Confirmed `Failed(Broken pipe)` on reattach -> 0 outbound `WriteStdin`
    //      and immediate `write_failed` settlement (+ cancelled step 1)!
    // (2b) 512 KiB backpressure `InFlight` on reattach -> child closes stdin ->
    //      SAME live connection backoff polls `Failed` and settles `write_failed`!
    // =========================================================================
    {
        // (2a) Confirmed `Failed(Broken pipe)` observed via UDS proxy -> ZERO outbound WriteStdin!
        let aid = "ag_r41_02_failed";
        let ctrl = home_dir.join("ctrl_r41_02a");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r41_02a.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("02a", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_02a")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 02a");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        detach_daemon_keep_shim(orch1, aid).await;

        let plan_json = serde_json::to_string(&SessionMode::Plan).expect("plan");
        let op_id = "ctrl_r41_02a_failed";
        let rows = store1
            .reserve_and_persist_control_op_batch_with_payloads(
                aid,
                "gen_r41_02a",
                &sinst,
                10,
                Some(op_id),
                &[
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_mode",
                        target_field: "mode",
                        target_value: &plan_json,
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode","params":{"sessionId":"r41_acp_sess_1","modeId":"plan"}}"#,
                    },
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "never41",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model","params":{"sessionId":"r41_acp_sess_1","modelId":"never41"}}"#,
                    },
                ],
            )
            .expect("reserve");
        assert_eq!(
            store1
                .claim_shim_control_op_item_for_dispatch(op_id, 0, false)
                .expect("claim"),
            orbit_store::ControlOpDispatchClaim::Claimed
        );
        let cwid0 =
            orbit_providers::driver::control_write_idempotency_key(&sinst, op_id, 0, &rows[0].1);
        drop(store1);

        // Child closes stdin while keeping process alive, and shim records `Failed(Broken pipe)`!
        std::fs::write(ctrl.join("close_stdin_now"), "1").expect("close stdin");
        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        while tokio::time::Instant::now() < dl_c && !ctrl.join("stdin_closed").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        {
            let probe_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("probe");
            assert!(
                probe_cli
                    .write_control_line_confirmed(
                        &cwid0,
                        &rows[0].2,
                        std::time::Duration::from_secs(2),
                    )
                    .await
                    .is_err()
            );
        }
        let q_chk = ShimClient::query_write_status(&sock, std::slice::from_ref(&cwid0))
            .await
            .expect("q");
        assert!(
            matches!(
                q_chk.entries.first().map(|e| &e.status),
                Some(orbit_shim::ShimWriteStatus::Failed { .. })
            ),
            "R41-02a setup: shim must report Failed(Broken pipe), got {:?}",
            q_chk.entries
        );

        // Interpose UDS proxy that counts ANY outbound `WriteStdin` carrying `cwid0`!
        let backend_sock = home_dir.join("shims/r41_02a_backend.sock");
        std::fs::rename(&sock, &backend_sock).expect("rename");
        let outbound_write_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let owc_clone = Arc::clone(&outbound_write_count);
        let cwid0_match = cwid0.clone();
        let listener = tokio::net::UnixListener::bind(&sock).expect("bind");
        let b_clone = backend_sock.clone();
        let proxy_task = tokio::spawn(async move {
            while let Ok((client_stream, _)) = listener.accept().await {
                let b = b_clone.clone();
                let owc = Arc::clone(&owc_clone);
                let cm = cwid0_match.clone();
                tokio::spawn(async move {
                    let Ok(server_stream) = tokio::net::UnixStream::connect(&b).await else {
                        return;
                    };
                    let (c_r, mut c_w) = client_stream.into_split();
                    let (s_r, mut s_w) = server_stream.into_split();
                    let c2s = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(c_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if line.contains("\"write_stdin\"") && line.contains(&cm) {
                                owc.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                            }
                            if s_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let s2c = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(s_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if c_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let _ = tokio::join!(c2s, s2c);
                });
            }
        });

        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r41_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 02a");
        let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_f {
            if let Ok(Some(st)) = orch2.get_control_operation_status(op_id).await
                && st.status == "write_failed"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let st2 = orch2
            .get_control_operation_status(op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(st2.status, "write_failed");
        assert_eq!(st2.items[0].status, "write_failed");
        assert_eq!(st2.items[1].status, "cancelled");
        assert_eq!(
            outbound_write_count.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "R41-02a: Failed(Broken pipe) MUST trigger ZERO outbound WriteStdin resends!"
        );
        std::fs::write(ctrl.join("allow_exit_after_close"), "1").expect("allow exit");
        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&sock);
        kill_shim_path(&backend_sock, shim_task).await;
    }

    {
        // (2b) 512 KiB backpressure `InFlight` on reattach -> later stdin closes ->
        // SAME live connection backoff polls `Failed` and converges to `write_failed`!
        let aid = "ag_r41_02_inflight";
        let ctrl = home_dir.join("ctrl_r41_02b");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r41_02b.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("02b", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_02b")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 02b");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        detach_daemon_keep_shim(orch1, aid).await;

        let big_model = format!("m_{}", "x".repeat(1024 * 1024));
        let op_id = "ctrl_r41_02b_inflight";
        let big_template = serde_json::json!({
            "jsonrpc": "2.0",
            "method": "session/set_model",
            "params": {"sessionId": "r41_acp_sess_1", "modelId": big_model}
        })
        .to_string();
        let rows = store1
            .reserve_and_persist_control_op_batch_with_payloads(
                aid,
                "gen_r41_02b",
                &sinst,
                10,
                Some(op_id),
                &[orbit_store::ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: &big_model,
                    wire_template_json: &big_template,
                }],
            )
            .expect("reserve 512k");
        assert_eq!(
            store1
                .claim_shim_control_op_item_for_dispatch(op_id, 0, false)
                .expect("claim 512k"),
            orbit_store::ControlOpDispatchClaim::Claimed
        );
        let cwid0 =
            orbit_providers::driver::control_write_idempotency_key(&sinst, op_id, 0, &rows[0].1);
        drop(store1);

        // Pause child stdin reading and wait deterministically for Python loop handshake!
        std::fs::write(ctrl.join("pause_reading_stdin"), "1").expect("pause");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        while tokio::time::Instant::now() < dl_p && !ctrl.join("stdin_paused").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(
            ctrl.join("stdin_paused").exists(),
            "peer did not pause stdin"
        );
        let sock_bg = sock.clone();
        let cwid_bg = cwid0.clone();
        let payload_bg = rows[0].2.clone();
        let _bg_write = tokio::spawn(async move {
            if let Ok(cli) = ShimClient::connect_with_cursor(&sock_bg, Some(u64::MAX), false).await
            {
                let _ = cli
                    .write_control_line_confirmed(
                        &cwid_bg,
                        &payload_bg,
                        std::time::Duration::from_millis(120),
                    )
                    .await;
            }
        });
        let dl_inf = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        while tokio::time::Instant::now() < dl_inf {
            if let Ok(q) = ShimClient::query_write_status(&sock, std::slice::from_ref(&cwid0)).await
                && matches!(
                    q.entries.first().map(|e| &e.status),
                    Some(orbit_shim::ShimWriteStatus::InFlight { .. })
                )
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let q_inf = ShimClient::query_write_status(&sock, std::slice::from_ref(&cwid0))
            .await
            .expect("q inf");
        assert!(
            matches!(
                q_inf.entries.first().map(|e| &e.status),
                Some(orbit_shim::ShimWriteStatus::InFlight { .. })
            ),
            "R41-02b setup: 512 KiB write must be InFlight on reattach, got {:?}",
            q_inf.entries
        );

        // Cold-reattach Daemon #2 while write is `InFlight`!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r41_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 02b");
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        // Now child closes stdin -> InFlight transitions to Failed(Broken pipe) -> SAME live
        // connection backoff MUST detect it and settle to `write_failed`!
        std::fs::write(ctrl.join("close_stdin_now"), "1").expect("close stdin");
        let dl_conv = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_conv {
            if let Ok(Some(st)) = orch2.get_control_operation_status(op_id).await
                && st.status == "write_failed"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        let st_end = orch2
            .get_control_operation_status(op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(
            st_end.status, "write_failed",
            "R41-02b: InFlight -> Failed MUST converge to write_failed on SAME connection, got {st_end:?}"
        );
        std::fs::write(ctrl.join("allow_exit_after_close"), "1").expect("allow exit");
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R41-03`): Pre-R40 upgraded DB with TWO in-flight same-instance
    // `dispatched` model updates (RPC 4 -> `first41`, RPC 5 -> `second41`)
    // released in order 4 -> 5 MUST end at `agents.model == Some("second41")`!
    // =========================================================================
    {
        let aid = "ag_r41_03_upgrade";
        let ctrl = home_dir.join("ctrl_r41_03");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_first41"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_second41"), "1").expect("hold2");
        let db = home_dir.join("r41_03.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("03", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_03")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 03");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let _ = orch1.set_agent_model(aid, Some("first41".into())).await;
        let _ = orch1.set_agent_model(aid, Some("second41".into())).await;
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Downgrade `shim_control_operations` + drop `agent_field_versions` to exact pre-R40 schema!
        run_sql(
            &db,
            "CREATE TABLE shim_control_ops_old AS
                 SELECT op_id, sub_index, agent_id, shim_generation_id, shim_instance_id,
                        rpc_key, rpc_id_num, method, target_field, target_value, request_payload,
                        status, error_message, resolved_at_shim_seq, created_at, updated_at
                 FROM shim_control_operations;
                 DROP TABLE shim_control_operations;
                 DROP TABLE agent_field_versions;
                 CREATE TABLE shim_control_operations (
                     op_id                TEXT NOT NULL,
                     sub_index            INTEGER NOT NULL DEFAULT 0,
                     agent_id             TEXT NOT NULL,
                     shim_generation_id   TEXT NOT NULL,
                     shim_instance_id     TEXT NOT NULL DEFAULT '',
                     rpc_key              TEXT NOT NULL,
                     rpc_id_num           INTEGER NOT NULL DEFAULT 0,
                     method               TEXT NOT NULL DEFAULT '',
                     target_field         TEXT NOT NULL DEFAULT '',
                     target_value         TEXT NOT NULL DEFAULT '',
                     request_payload      TEXT NOT NULL DEFAULT '',
                     status               TEXT NOT NULL DEFAULT 'reserved',
                     error_message        TEXT NOT NULL DEFAULT '',
                     resolved_at_shim_seq INTEGER NOT NULL DEFAULT 0,
                     created_at           TEXT NOT NULL,
                     updated_at           TEXT NOT NULL,
                     PRIMARY KEY (op_id, sub_index)
                 );
                 INSERT INTO shim_control_operations SELECT * FROM shim_control_ops_old;
                 DROP TABLE shim_control_ops_old;",
        );

        // Cold-reattach Daemon #2 (upgrades DB via `OrbitStore::open`), then release 4 -> 5 IN ORDER!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let zero_rows = query_sql_lines(
            &db,
            "SELECT COUNT(*) FROM shim_control_operations WHERE op_seq <= 0",
        );
        assert_eq!(zero_rows, vec!["0"], "R41-03: 0 rows may have op_seq <= 0");
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r41_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 03");
        let _ = std::fs::remove_file(ctrl.join("hold_model_first41"));
        let dl_m1 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m1 {
            if store2
                .get_agent(aid)
                .ok()
                .flatten()
                .and_then(|a| a.model)
                .as_deref()
                == Some("first41")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let _ = std::fs::remove_file(ctrl.join("hold_model_second41"));
        let dl_m2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m2 {
            if store2
                .get_agent(aid)
                .ok()
                .flatten()
                .and_then(|a| a.model)
                .as_deref()
                == Some("second41")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("second41"),
            "R41-03: upgraded DB with in-order 4 -> 5 MUST reach second41!"
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 4 (`R41-04`):
    // (4a) Drop `AckControlResponses` via live UDS proxy -> reattach reclaims
    //      BOTH shim response ledger AND `.seal` to 0 bytes!
    // (4b) SQLite trigger rejection -> DB handoff -> peer exit -> drop trigger
    //      -> restart cleans BOTH DB handoff + `.seal` AND dead shim response
    //      ledger + `.seal` to 0 bytes!
    // =========================================================================
    {
        // (4a) Dropped `AckControlResponses` reclaimed on reattach!
        let aid = "ag_r41_04_ack_drop";
        let ctrl = home_dir.join("ctrl_r41_04a");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r41_04a.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let backend_sock = home_dir.join("shims/r41_04a_backend.sock");
        let shim_task = spawn_py_shim("04a", &acp_peer_py, &ctrl, &backend_sock);
        wait_sock(&backend_sock).await;
        let drop_ack_flag = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let dropped_any_ack = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let daf_c = Arc::clone(&drop_ack_flag);
        let daa_c = Arc::clone(&dropped_any_ack);
        let listener = tokio::net::UnixListener::bind(&sock).expect("bind 04a");
        let b_c = backend_sock.clone();
        let proxy_task = tokio::spawn(async move {
            while let Ok((client_stream, _)) = listener.accept().await {
                let b = b_c.clone();
                let daf = Arc::clone(&daf_c);
                let daa = Arc::clone(&daa_c);
                tokio::spawn(async move {
                    let Ok(server_stream) = tokio::net::UnixStream::connect(&b).await else {
                        return;
                    };
                    let (c_r, mut c_w) = client_stream.into_split();
                    let (s_r, mut s_w) = server_stream.into_split();
                    let c2s = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(c_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if line.contains("\"ack_control_responses\"")
                                && daf.load(std::sync::atomic::Ordering::SeqCst)
                            {
                                daa.store(true, std::sync::atomic::Ordering::SeqCst);
                                line.clear();
                                continue;
                            }
                            if s_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let s2c = tokio::spawn(async move {
                        let mut br = tokio::io::BufReader::new(s_r);
                        let mut line = String::new();
                        while br.read_line(&mut line).await.unwrap_or(0) > 0 {
                            if c_w.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                            line.clear();
                        }
                    });
                    let _ = tokio::join!(c2s, s2c);
                });
            }
        });

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_04a")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 04a");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        orch1
            .set_agent_model(aid, Some("m-ack-drop".into()))
            .await
            .expect("set_agent_model succeeds despite dropped ack");
        assert!(dropped_any_ack.load(std::sync::atomic::Ordering::SeqCst));
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        assert!(
            resp_file.exists(),
            "R41-04a setup: dropped AckControlResponses leaves self-sealed response file on disk"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Restore forwarding and cold-reattach -> MUST reclaim self-sealed response ledger!
        drop_ack_flag.store(false, std::sync::atomic::Ordering::SeqCst);
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r41_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 04a");
        let dl_del = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_del && resp_file.exists() {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            !resp_file.exists(),
            "R41-04a: reattach MUST reclaim dropped-ack response ledger to 0 bytes!"
        );
        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&sock);
        kill_shim_path(&backend_sock, shim_task).await;
    }

    {
        // (4b) DB handoff settlement after process exit MUST also clean dead shim response ledger!
        let aid = "ag_r41_04_handoff_clean";
        let ctrl = home_dir.join("ctrl_r41_04b");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("exit_after_reply_m-handoff41"), "1").expect("exit");
        let db = home_dir.join("r41_04b.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("04b", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_04b")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 04b");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        run_sql(
            &db,
            "CREATE TRIGGER reject_r41_04b BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.status = 'applied'
                 BEGIN
                     SELECT RAISE(ABORT, 'block-r41-04b');
                 END;",
        );
        let _ = orch1
            .set_agent_model(aid, Some("m-handoff41".into()))
            .await
            .expect_err("must hit trigger");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let handoff_file = store1.control_settlement_handoff_path().expect("hp");
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        assert!(handoff_file.exists());
        assert!(resp_file.exists());
        drop(orch1);
        drop(store1);

        run_sql(&db, "DROP TRIGGER reject_r41_04b;");
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        orch2.reattach_or_recover_agents().await;
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("m-handoff41")
        );
        assert!(
            !handoff_file.exists(),
            "R41-04b: DB handoff must be deleted"
        );
        assert!(
            !resp_file.exists(),
            "R41-04b: dead shim response ledger MUST ALSO be deleted after handoff settlement!"
        );
    }

    // =========================================================================
    // PART 5 (`R41-05`): Existing primary shim response ledger truncated to 0
    // bytes (while independent spill settles op2) MUST preserve op1 as
    // `dispatched` (NEVER `write_failed`); restoring original bytes settles op1
    // to `applied` and clears ALL self-sealed ledger files!
    // =========================================================================
    {
        let aid = "ag_r41_05_zero_trunc";
        let ctrl = home_dir.join("ctrl_r41_05");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_m-first41"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_m-spill41"), "1").expect("hold2");
        std::fs::write(ctrl.join("exit_after_reply_m-spill41"), "1").expect("exit2");
        let db = home_dir.join("r41_05.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("05", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r41_05")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 05");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r41_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let err1 = orch1
            .set_agent_model(aid, Some("m-first41".into()))
            .await
            .expect_err("op1 timeout");
        let op1_id = err1
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op1");
        let err2 = orch1
            .set_agent_model(aid, Some("m-spill41".into()))
            .await
            .expect_err("op2 timeout");
        let op2_id = err2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op2");
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Release op1 offline -> creates primary self-sealed response ledger!
        let _ = std::fs::remove_file(ctrl.join("hold_model_m-first41"));
        let primary =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_p && !primary.exists() {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let orig_primary_bytes = std::fs::read(&primary).expect("read primary");
        assert!(!orig_primary_bytes.is_empty());

        // Truncate existing primary to 0 bytes -> then release op2 -> op2 MUST spill into
        // isolated 0600 file and exit cleanly without touching primary!
        std::fs::write(&primary, b"").expect("truncate primary to 0");
        let _ = std::fs::remove_file(ctrl.join("hold_model_m-spill41"));
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(std::fs::read(&primary).expect("still 0").len(), 0);

        // Restart #1 while primary is 0 bytes: op2 MUST settle to `applied` from spill AND
        // op1 MUST stay `dispatched` (NEVER `write_failed`!)!
        {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            orch2.reattach_or_recover_agents().await;
            let st1 = orch2
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("s1");
            let st2 = orch2
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("s2");
            assert_eq!(
                st1.status, "dispatched",
                "R41-05: 0-byte truncated primary MUST keep op1 dispatched (NEVER write_failed), got {st1:?}"
            );
            assert_eq!(
                st2.status, "applied",
                "R41-05: independent spill op2 MUST settle to applied, got {st2:?}"
            );
            assert_eq!(
                store2
                    .get_agent(aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m-spill41")
            );
        }

        // Restore original primary bytes -> Restart #2 MUST settle op1 to `applied` (keeping
        // newer `m-spill41` on `agents.model`) and delete ALL self-sealed ledger files!
        std::fs::write(&primary, &orig_primary_bytes).expect("restore primary");
        {
            let (store3, orch3) = build_orch(&db, &home_dir).await;
            orch3.reattach_or_recover_agents().await;
            let st1 = orch3
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("s1");
            assert_eq!(
                st1.status, "applied",
                "R41-05: restored primary MUST settle op1 to applied, got {st1:?}"
            );
            assert_eq!(
                store3
                    .get_agent(aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m-spill41"),
                "R41-05/R40-04: older op1 replay must preserve newer m-spill41!"
            );
            let remaining =
                orbit_shim::list_control_response_ledger_files(&home_dir.join("shims"), &sinst)
                    .expect("list");
            assert!(
                remaining.is_empty() && !primary.exists(),
                "R41-05/R42-03: ALL response ledger files must be reclaimed, found {remaining:?}"
            );
        }
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 42 end-to-end verification (`R42-01` ~ `R42-03`) against real stdio `orbit-shim`,
/// production `AcpGenericDriver`, real `OrbitStore` SQLite, and deterministic ACP peer:
/// 1. `R42-01`: Evict RPC 3 (`orig_cwid`) past 65,536 RAM window with 65,538 keys ->
///    (a) flip 1 byte in ANOTHER record -> `QueryWriteStatus([orig_cwid]) == Unknown` and
///        active `WriteStdin` fails closed (`Err`), physical peer count strictly 1;
///    (b) rewrite 1 char of an evicted test key into an unsent key -> query before/after/
///        restored is `NotDelivered -> Unknown -> NotDelivered` (NEVER `Delivered`).
/// 2. `R42-02`: Same-instance RPC 4 (`first41`) & RPC 5 (`second41`) restored to pre-R40
///    `op_seq = 0`, settle RPC 4 via production `settle_shim_control_op_item` (`first41 /
///    model.version = 1`, `source_op_id = ''`) while RPC 5 stays `dispatched` -> cold restart
///    upgrades DB (`op_seq = 1, 2`, `model.version = 1` NOT `3`) -> release RPC 5 -> both
///    `applied`, `agents.model == Some("second41")`, survives turn E + cold restart!
/// 3. `R42-03`: Single-file POSIX-atomic self-sealed JSONL (zero companion `.seal` files):
///    (a) Shim control-response ledger holding 2 replies -> fail partial prune (2 -> 1) via
///        read-only dir (`chmod 0500`) -> `ack_control_responses_confirmed` returns `Ok(false)`
///        while original 2-record file stays byte-for-byte intact -> restore dir + peer exit +
///        cold restart -> settles BOTH RPCs (`applied`) & deletes file to 0 bytes;
///    (b) DB control-settlement handoff holding 2 records -> trigger blocks RPC 5 + read-only
///        dir fails partial rewrite -> original 2-record file stays 100% intact -> restore dir
///        + drop trigger + cold restart -> settles RPC 5 (`applied`) & deletes file to 0 bytes!
#[cfg(unix)]
#[tokio::test]
async fn r42_01_02_03_disk_witness_upgrade_version_and_atomic_self_seal() {
    use std::os::unix::fs::PermissionsExt as _;

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r42_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let ws_dir = home_dir.join("ws");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r42_acp_peer".into(),
            name: "R42 Real Shim ACP Peer".into(),
            description: "R42 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r42_acp_peer");

    let acp_peer_py = home_dir.join("r42_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
state_path = os.path.join(ctrl, "adopted_config.json")
lock = threading.Lock()
state = {"model": None, "models_received": [], "counts": {}}

def save_state():
    tmp = state_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.replace(tmp, state_path)

save_state()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def handle_delayed_model(rid, m):
    while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
        time.sleep(0.02)
    with lock:
        state["models_received"].append(m)
        state["model"] = m
        save_state()
    emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
        time.sleep(0.08)
        os._exit(0)

while True:
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    ready, _, _ = select.select([sys.stdin], [], [], 0.02)
    if not ready:
        continue
    raw = sys.stdin.readline()
    if not raw:
        break
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "r42/noop":
        continue
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r42_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}]},
            },
        })
    elif method == "session/set_model":
        m = params.get("modelId")
        with lock:
            state["counts"][method] = state["counts"].get(method, 0) + 1
            save_state()
        threading.Thread(target=handle_delayed_model, args=(rid, m), daemon=True).start()
    elif method == "session/prompt":
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACP42_OK"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let spawn_py_shim = |tag: &str, script: &Path, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r42_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r42".into(),
                    title: "R42".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r42".into(),
                "tok_r42".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r42".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r42_acp_peer".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3");
        assert!(out.status.success(), "sqlite3 query failed: {sql}");
        String::from_utf8(out.stdout)
            .expect("utf8")
            .lines()
            .map(str::to_string)
            .collect()
    };

    // =========================================================================
    // PART 1 (`R42-01`): Unified integrity witness gates BOTH positive and
    // negative disk verdicts on evicted control keys!
    // =========================================================================
    {
        let aid = "ag_r42_01_witness";
        let ctrl = home_dir.join("ctrl_r42_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_m-r42"), "1").expect("hold");
        let db = home_dir.join("r42_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r42_01")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 01");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r42_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(250));
        let err = orch1
            .set_agent_model(aid, Some("m-r42".into()))
            .await
            .expect_err("held must timeout");
        let op_id = err
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id");
        let rpc_key = query_sql_lines(
            &db,
            &format!("SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op_id}' LIMIT 1"),
        )[0]
        .clone();
        let orig_cwid =
            orbit_providers::driver::control_write_idempotency_key(&sinst, &op_id, 0, &rpc_key);
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Pad 65,538 distinct keys so `orig_cwid` and `pad:0:n:0` / `pad:0:n:1` are evicted!
        {
            let pad_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("pad");
            let noop_line = r#"{"jsonrpc":"2.0","method":"r42/noop","params":{}}"#;
            for i in 0..65_538u32 {
                let k = format!("ctrl:{sinst}:pad:0:n:{i}");
                pad_cli
                    .write_control_line_confirmed(&k, noop_line, std::time::Duration::from_secs(5))
                    .await
                    .expect("pad write");
            }
        }

        let disk_ledger =
            orbit_shim::control_write_ledger_file_path(&home_dir.join("shims"), &sinst);
        let orig_disk = std::fs::read(&disk_ledger).expect("read disk ledger");
        let orig_str = String::from_utf8(orig_disk.clone()).expect("utf8");

        // Unsent key derived by flipping 1 char of evicted `pad:0:n:1` -> `pad:0:n:X`.
        let pad1_key = format!("ctrl:{sinst}:pad:0:n:1");
        let unsent_key = format!("ctrl:{sinst}:pad:0:n:X");
        // Before tamper: `orig_cwid` == Delivered, `unsent_key` == NotDelivered!
        let q_before =
            ShimClient::query_write_status(&sock, &[orig_cwid.clone(), unsent_key.clone()])
                .await
                .expect("q before");
        assert!(matches!(
            q_before.entries[0].status,
            orbit_shim::ShimWriteStatus::Delivered { .. }
        ));
        assert!(matches!(
            q_before.entries[1].status,
            orbit_shim::ShimWriteStatus::NotDelivered
        ));

        // (a) Flip 1 byte in ANOTHER evicted record (`pad:0:n:1` -> `pad:0:n:X`)!
        let mut tampered = orig_disk.clone();
        let needle = format!("{pad1_key}\n");
        let pos = orig_str.find(&needle).expect("find pad1");
        tampered[pos + pad1_key.len() - 1] = b'X';
        std::fs::write(&disk_ledger, &tampered).expect("write tampered");

        // BOTH `orig_cwid` AND forged `unsent_key` MUST return `Unknown` (NEVER `Delivered`)!
        let q_after =
            ShimClient::query_write_status(&sock, &[orig_cwid.clone(), unsent_key.clone()])
                .await
                .expect("q after");
        assert!(
            matches!(
                q_after.entries[0].status,
                orbit_shim::ShimWriteStatus::Unknown
            ),
            "R42-01(a): 1-byte flip in another record MUST return Unknown for orig_cwid, got {:?}",
            q_after.entries[0]
        );
        assert!(
            matches!(
                q_after.entries[1].status,
                orbit_shim::ShimWriteStatus::Unknown
            ),
            "R42-01(b): rewritten evicted key MUST return Unknown (NEVER Delivered), got {:?}",
            q_after.entries[1]
        );
        // Active retry on `orig_cwid` MUST fail closed (NOT Ok(true))!
        let direct_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("direct");
        assert!(
            direct_cli
                .write_control_line_confirmed(
                    &orig_cwid,
                    r#"{"jsonrpc":"2.0","id":3,"method":"session/set_model","params":{"sessionId":"r42_acp_sess_1","modelId":"m-r42"}}"#,
                    std::time::Duration::from_secs(2),
                )
                .await
                .is_err(),
            "R42-01: active write on tampered disk ledger MUST return uncertain error!"
        );
        drop(direct_cli);

        // Restore exact original bytes -> `orig_cwid` == Delivered, `unsent_key` == NotDelivered!
        std::fs::write(&disk_ledger, &orig_disk).expect("restore");
        let q_restored =
            ShimClient::query_write_status(&sock, &[orig_cwid.clone(), unsent_key.clone()])
                .await
                .expect("q restored");
        assert!(matches!(
            q_restored.entries[0].status,
            orbit_shim::ShimWriteStatus::Delivered { .. }
        ));
        assert!(matches!(
            q_restored.entries[1].status,
            orbit_shim::ShimWriteStatus::NotDelivered
        ));

        // Release reply & reattach -> settles to `applied`, physical peer count strictly 1!
        let _ = std::fs::remove_file(ctrl.join("hold_model_m-r42"));
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r42_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 01");
        let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
        while tokio::time::Instant::now() < dl_s {
            if let Ok(Some(st)) = orch2.get_control_operation_status(&op_id).await
                && st.status == "applied"
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let st_r42 = orch2
            .get_control_operation_status(&op_id)
            .await
            .expect("q")
            .expect("st");
        assert_eq!(
            st_r42.status, "applied",
            "R42-01: restored ledger must settle op to applied, got {st_r42:?}"
        );
        let adopted: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(ctrl.join("adopted_config.json")).expect("adopted"),
        )
        .expect("json");
        assert_eq!(adopted["counts"]["session/set_model"].as_u64(), Some(1));
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R42-02`): Upgrading a DB where legacy RPC 4 (`op_seq=0`) already
    // settled (`first41 / version=1`) and RPC 5 (`op_seq=0`) is still in-flight
    // MUST allow RPC 5 (`second41`) to commit and survive turn E + cold restart!
    // =========================================================================
    {
        let aid = "ag_r42_02_upgrade";
        let ctrl = home_dir.join("ctrl_r42_02");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_first41"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_second41"), "1").expect("hold2");
        let db = home_dir.join("r42_02.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("02", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r42_02")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 02");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r42_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let err1 = orch1
            .set_agent_model(aid, Some("first41".into()))
            .await
            .expect_err("op1 timeout");
        let op1_id = err1
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op1");
        let err2 = orch1
            .set_agent_model(aid, Some("second41".into()))
            .await
            .expect_err("op2 timeout");
        let op2_id = err2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op2");
        let rpc1_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, aid).await;

        // Reproduce exact R42-02 pre-upgrade state: both rows `op_seq = 0`, settle RPC 4 via
        // production `settle_shim_control_op_item` (WAL -> `first41 / model.version = 1`),
        // clear `source_op_id` to match pre-R42 schema, keep RPC 5 `dispatched` with `op_seq=0`.
        run_sql(
            &db,
            "UPDATE shim_control_operations SET op_seq = 0;
                 DELETE FROM agent_field_versions;
                 DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
        );
        let out4 = store1
            .settle_shim_control_op_item(aid, "gen_r42_02", &sinst, &rpc1_key, "applied", "", 3)
            .expect("settle4")
            .expect("some4");
        assert!(out4.applied_to_agent);
        run_sql(&db, "UPDATE agent_field_versions SET source_op_id = '';");
        drop(store1);

        // Cold restart Daemon #2 (triggers `OrbitStore::open` migration), reattach, release both!
        let _ = std::fs::remove_file(ctrl.join("hold_model_first41"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_second41"));
        {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
            let g2 = orch2.bump_generation(aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r42_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach 02");
            let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_s {
                if let Ok(Some(st2)) = orch2.get_control_operation_status(&op2_id).await
                    && st2.status == "applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert_eq!(
                orch2
                    .get_control_operation_status(&op2_id)
                    .await
                    .expect("q2")
                    .expect("st2")
                    .status,
                "applied"
            );
            assert_eq!(
                store2
                    .get_agent(aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("second41"),
                "R42-02: WAL MUST advance to second41 after upgrade!"
            );
            // Run follow-up turn E and verify WAL stays `second41`!
            orch2
                .send_prompt(aid, "turn E check".into())
                .await
                .expect("send E");
            let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_e {
                if store2
                    .get_agent(aid)
                    .ok()
                    .flatten()
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                    && store2
                        .last_assistant_message_text(aid)
                        .ok()
                        .flatten()
                        .is_some_and(|t| t.contains("ACP42_OK"))
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            detach_daemon_keep_shim(orch2, aid).await;
        }
        // Cold restart Daemon #3 -> WAL STILL `second41`!
        {
            let (store3, _orch3) = build_orch(&db, &home_dir).await;
            assert_eq!(
                store3
                    .get_agent(aid)
                    .expect("g3")
                    .expect("a3")
                    .model
                    .as_deref(),
                Some("second41")
            );
        }
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R42-03`): Single-file POSIX-atomic self-sealed JSONL eliminates
    // two-file `.seal` partial-prune wedging on BOTH shim and DB handoff paths!
    // =========================================================================
    {
        let aid = "ag_r42_03_atomic";
        let shims_sub = home_dir.join("r42_03_home");
        std::fs::create_dir_all(shims_sub.join("shims")).expect("mkdir shims_sub");
        orbit_providers::upsert_custom_acp_agent(
            &shims_sub,
            orbit_protocol::AcpAgentSpec {
                id: "r42_acp_peer".into(),
                name: "R42 Real Shim ACP Peer".into(),
                description: "R42 deterministic ACP peer".into(),
                command: "true".into(),
                args: Vec::new(),
                env: HashMap::new(),
                install_hint: None,
                homepage: None,
                version: None,
                source: orbit_protocol::AcpAgentSource::Custom,
                enabled: true,
            },
        )
        .expect("register custom acp on shims_sub");
        let ctrl = home_dir.join("ctrl_r42_03");
        std::fs::create_dir_all(&ctrl).expect("mkdir ctrl");
        std::fs::write(ctrl.join("hold_model_m42_p1"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_m42_p2"), "1").expect("hold2");
        let db = shims_sub.join("r42_03.db");
        let (store1, orch1) = build_orch(&db, &shims_sub).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), shims_sub.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r42_03".into(),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                acp_peer_py.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        });
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r42_03")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 03");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r42_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let err1 = orch1
            .set_agent_model(aid, Some("m42_p1".into()))
            .await
            .expect_err("op1 timeout");
        let op1_id = err1
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op1");
        let err2 = orch1
            .set_agent_model(aid, Some("m42_p2".into()))
            .await
            .expect_err("op2 timeout");
        let op2_id = err2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op2");
        let rpc1_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Release BOTH replies offline -> both land in ONE single self-sealed JSONL file!
        let _ = std::fs::remove_file(ctrl.join("hold_model_m42_p1"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_m42_p2"));
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&shims_sub.join("shims"), &sinst);
        let dl_2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_2 {
            if let Ok(recs) = orbit_shim::read_control_response_ledger_file_strict(&resp_file)
                && recs.len() == 2
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let orig_resp_bytes = std::fs::read(&resp_file).expect("read 2-rec resp");
        assert_eq!(
            orbit_shim::read_control_response_ledger_file_strict(&resp_file)
                .expect("strict 2")
                .len(),
            2
        );
        // Verify ZERO separate `.seal` file exists!
        let mut legacy_seal = resp_file.as_os_str().to_os_string();
        legacy_seal.push(".seal");
        assert!(!PathBuf::from(legacy_seal).exists());

        // Inject filesystem error during partial ack of ONLY RPC 4 by making `shims` dir 0500!
        let shims_dir = shims_sub.join("shims");
        let ack_cli = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("ack cli");
        std::fs::set_permissions(&shims_dir, std::fs::Permissions::from_mode(0o500))
            .expect("chmod 500 shims");
        let ack_ok = ack_cli
            .ack_control_responses_confirmed(
                std::slice::from_ref(&rpc1_key),
                std::time::Duration::from_secs(3),
            )
            .await
            .expect("ack call");
        assert!(
            !ack_ok,
            "R42-03: partial prune under read-only dir must return Ok(false)"
        );
        std::fs::set_permissions(&shims_dir, std::fs::Permissions::from_mode(0o700))
            .expect("chmod 700 shims");
        drop(ack_cli);
        assert_eq!(
            std::fs::read(&resp_file).expect("read after failed partial prune"),
            orig_resp_bytes,
            "R42-03: failed partial prune MUST leave original 2-record self-sealed file 100% intact!"
        );

        // Exit peer cleanly -> cold restart recovers BOTH ops from intact 2-record file & deletes it!
        std::fs::write(ctrl.join("exit_now"), "1").expect("exit_now");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let (store2, orch2) = build_orch(&db, &shims_sub).await;
        orch2.reattach_or_recover_agents().await;
        assert_eq!(
            orch2
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("st1")
                .status,
            "applied"
        );
        assert_eq!(
            orch2
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("st2")
                .status,
            "applied"
        );
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("g")
                .expect("a")
                .model
                .as_deref(),
            Some("m42_p2")
        );
        assert!(
            !resp_file.exists(),
            "R42-03: self-sealed response ledger must be reclaimed to 0 bytes!"
        );
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 43 end-to-end verification (`R43-01` & `R43-02`) against real stdio `orbit-shim`,
/// production `AcpGenericDriver`, real `OrbitStore` SQLite, and deterministic ACP peer:
/// 1. `R43-01`: Legacy `op_seq = 0` RPC 4 (`first41`) settled -> local `different-local43`
///    (ver=2) -> local re-select `first41` (ver=3) -> idempotent handoff replay of RPC 4 MUST
///    NOT refresh RPC 4 `updated_at`; stripping `source_op_id` and restarting upgrades
///    `model.version` 3 -> 5 (NOT 1) so releasing RPC 5 (`second41`) marks both `applied`
///    while preserving user's local `first41` across turn E and cold restart!
/// 2. `R43-02`: Round 42 legacy `(raw JSONL + 0600 .seal)` pairs on BOTH shim response ledger
///    AND DB settlement handoff paths:
///    - Orphaned `.seal` (data moved aside) keeps ops `dispatched / dispatched` (NEVER
///      `write_failed`);
///    - Restoring byte-identical legacy data and restarting verifies seal + bindings,
///      atomically migrates, settles BOTH ops to `applied / applied`, updates `agents.model`,
///      and deletes both data and `.seal` to 0 residual files!
#[cfg(unix)]
#[tokio::test]
async fn r43_01_02_upgrade_same_value_reselect_and_legacy_seal_pairs() {
    use sha2::Digest as _;
    use std::os::unix::fs::PermissionsExt as _;

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r43_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let ws_dir = home_dir.join("ws");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r43_acp_peer".into(),
            name: "R43 Real Shim ACP Peer".into(),
            description: "R43 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r43_acp_peer");

    let acp_peer_py = home_dir.join("r43_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def handle_delayed_model(rid, m):
    while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
        time.sleep(0.02)
    emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    if os.path.exists(os.path.join(ctrl, f"exit_after_reply_{m}")):
        time.sleep(0.08)
        os._exit(0)

while True:
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    ready, _, _ = select.select([sys.stdin], [], [], 0.02)
    if not ready:
        continue
    raw = sys.stdin.readline()
    if not raw:
        break
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r43_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}]},
            },
        })
    elif method == "session/set_model":
        m = params.get("modelId")
        threading.Thread(target=handle_delayed_model, args=(rid, m), daemon=True).start()
    elif method == "session/prompt":
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACP43_OK"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let sha256_hex = |data: &[u8]| -> String {
        let digest = sha2::Sha256::digest(data);
        let mut hex = String::with_capacity(64);
        for b in digest {
            use std::fmt::Write as _;
            let _ = write!(hex, "{b:02x}");
        }
        hex
    };

    let spawn_py_shim = |tag: &str, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r43_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                acp_peer_py.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r43".into(),
                    title: "R43".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r43".into(),
                "tok_r43".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r43".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r43_acp_peer".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3");
        assert!(out.status.success(), "sqlite3 query failed: {sql}");
        String::from_utf8(out.stdout)
            .expect("utf8")
            .lines()
            .map(str::to_string)
            .collect()
    };

    // =========================================================================
    // PART 1 (`R43-01`): Same-value local re-selection + RPC 4 handoff replay
    // before pre-R42 schema upgrade MUST preserve `first41` (ver 3 -> 5)!
    // =========================================================================
    {
        let aid = "ag_r43_01_reselect";
        let ctrl = home_dir.join("ctrl_r43_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_first41"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_second41"), "1").expect("hold2");
        let db = home_dir.join("r43_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01", &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r43_01")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 01");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r43_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let err1 = orch1
            .set_agent_model(aid, Some("first41".into()))
            .await
            .expect_err("op1 timeout");
        let op1_id = err1
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op1");
        let err2 = orch1
            .set_agent_model(aid, Some("second41".into()))
            .await
            .expect_err("op2 timeout");
        let op2_id = err2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op2");
        let rpc1_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, aid).await;

        run_sql(
            &db,
            "UPDATE shim_control_operations SET op_seq = 0;
                 DELETE FROM agent_field_versions;
                 DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
        );
        let out4 = store1
            .settle_shim_control_op_item(aid, "gen_r43_01", &sinst, &rpc1_key, "applied", "", 3)
            .expect("settle4")
            .expect("some4");
        assert!(out4.applied_to_agent);
        let orig_ts = query_sql_lines(
            &db,
            &format!("SELECT updated_at FROM shim_control_operations WHERE op_id = '{op1_id}'"),
        )[0]
        .clone();

        // Local change to `different-local43` (ver=2) then back to `first41` (ver=3)!
        store1
            .update_agent_model(aid, Some("different-local43"), None)
            .expect("local diff");
        store1
            .update_agent_model(aid, Some("first41"), None)
            .expect("local reselect");
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        // Replay RPC 4 via durable handoff!
        store1
            .persist_control_settlement_handoff(&orbit_store::DurableControlSettlementRecord {
                version: 1,
                agent_id: aid.into(),
                shim_generation_id: "gen_r43_01".into(),
                shim_instance_id: sinst.clone(),
                op_id: op1_id.clone(),
                sub_index: 0,
                rpc_key: rpc1_key.clone(),
                frame_seq: 3,
                target_field: "model".into(),
                target_value: "first41".into(),
                status: "applied".into(),
                error_message: String::new(),
            })
            .expect("handoff rpc4");
        let _ = store1
            .replay_control_settlement_handoff_report(None)
            .expect("replay rpc4");
        let after_ts = query_sql_lines(
            &db,
            &format!("SELECT updated_at FROM shim_control_operations WHERE op_id = '{op1_id}'"),
        )[0]
        .clone();
        assert_eq!(
            after_ts, orig_ts,
            "R43-01: terminal op updated_at must stay immutable"
        );
        // Strip `source_op_id` column to exact pre-R42 schema!
        run_sql(
            &db,
            "CREATE TABLE agent_field_versions_old (
                     agent_id TEXT NOT NULL,
                     field TEXT NOT NULL,
                     version INTEGER NOT NULL DEFAULT 0,
                     updated_at TEXT NOT NULL,
                     PRIMARY KEY (agent_id, field)
                 );
                 INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                     SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                 DROP TABLE agent_field_versions;
                 ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
        );
        drop(store1);

        let _ = std::fs::remove_file(ctrl.join("hold_model_first41"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_second41"));
        {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
            let g2 = orch2.bump_generation(aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r43_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach 01");
            let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
            while tokio::time::Instant::now() < dl_s {
                if let Ok(Some(st2)) = orch2.get_control_operation_status(&op2_id).await
                    && st2.status == "applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert_eq!(
                orch2
                    .get_control_operation_status(&op2_id)
                    .await
                    .expect("q2")
                    .expect("st2")
                    .status,
                "applied"
            );
            assert_eq!(
                store2
                    .get_agent(aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("first41"),
                "R43-01: WAL MUST preserve user's local re-selected first41!"
            );
            orch2
                .send_prompt(aid, "turn E check".into())
                .await
                .expect("send E");
            let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            let mut saw_reply = false;
            let mut last_st = None;
            while tokio::time::Instant::now() < dl_e {
                saw_reply = store2
                    .last_assistant_message_text(aid)
                    .ok()
                    .flatten()
                    .is_some_and(|t| t.contains("ACP43_OK"));
                last_st = store2.get_agent(aid).ok().flatten().map(|a| a.status);
                if saw_reply && last_st == Some(AgentStatus::Idle) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert!(
                saw_reply && last_st == Some(AgentStatus::Idle),
                "R43-01 turn E: saw_reply={saw_reply}, last_st={last_st:?}"
            );
            detach_daemon_keep_shim(orch2, aid).await;
        }
        {
            let (store3, _orch3) = build_orch(&db, &home_dir).await;
            assert_eq!(
                store3
                    .get_agent(aid)
                    .expect("g3")
                    .expect("a3")
                    .model
                    .as_deref(),
                Some("first41")
            );
        }
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R43-02`): Round 42 legacy `(raw JSONL + 0600 .seal)` upgrade
    // on BOTH shim control-response ledger AND DB control-settlement handoff!
    // =========================================================================
    for test_db_handoff in [false, true] {
        let aid = if test_db_handoff {
            "ag_r43_02_db_legacy"
        } else {
            "ag_r43_02_shim_legacy"
        };
        let tag = if test_db_handoff { "02db" } else { "02sh" };
        let ctrl = home_dir.join(format!("ctrl_r43_{tag}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir ctrl");
        std::fs::write(ctrl.join("hold_model_m43_a"), "1").expect("h1");
        std::fs::write(ctrl.join("hold_model_m43_b"), "1").expect("h2");
        let db = home_dir.join(format!("r43_{tag}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim(tag, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        let sgen = format!("gen_r43_{tag}");
        store1.reset_agent_shim_generation(aid, &sgen).expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 02");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r43_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let err1 = orch1
            .set_agent_model(aid, Some("m43_a".into()))
            .await
            .expect_err("op1 timeout");
        let op1_id = err1
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op1");
        let err2 = orch1
            .set_agent_model(aid, Some("m43_b".into()))
            .await
            .expect_err("op2 timeout");
        let op2_id = err2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op2");
        let rpc1_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        let rpc2_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op2_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, aid).await;

        // Release both replies offline, wait for them to land, then exit shim cleanly!
        let _ = std::fs::remove_file(ctrl.join("hold_model_m43_a"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_m43_b"));
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        let dl_2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_2 {
            if let Ok(recs) = orbit_shim::read_control_response_ledger_file_strict(&resp_file)
                && recs.len() == 2
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let captured_recs =
            orbit_shim::read_control_response_ledger_file_strict(&resp_file).expect("2 recs");
        assert_eq!(captured_recs.len(), 2);
        std::fs::write(ctrl.join("exit_now"), "1").expect("exit_now");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // Convert material into exact Round 42 legacy `(raw JSONL + 0600 .seal)` pair!
        let (legacy_data_path, legacy_seal_path, legacy_raw_bytes) = if test_db_handoff {
            let _ = std::fs::remove_file(&resp_file);
            let hp = store1.control_settlement_handoff_path().expect("hp");
            let sp = OrbitStore::legacy_control_settlement_seal_path(&hp);
            let hrecs = vec![
                orbit_store::DurableControlSettlementRecord {
                    version: 1,
                    agent_id: aid.into(),
                    shim_generation_id: sgen.clone(),
                    shim_instance_id: sinst.clone(),
                    op_id: op1_id.clone(),
                    sub_index: 0,
                    rpc_key: rpc1_key.clone(),
                    frame_seq: captured_recs[0].frame_seq,
                    target_field: "model".into(),
                    target_value: "m43_a".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
                orbit_store::DurableControlSettlementRecord {
                    version: 1,
                    agent_id: aid.into(),
                    shim_generation_id: sgen.clone(),
                    shim_instance_id: sinst.clone(),
                    op_id: op2_id.clone(),
                    sub_index: 0,
                    rpc_key: rpc2_key.clone(),
                    frame_seq: captured_recs[1].frame_seq,
                    target_field: "model".into(),
                    target_value: "m43_b".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
            ];
            let mut raw = String::new();
            for r in &hrecs {
                raw.push_str(&serde_json::to_string(r).expect("ser h"));
                raw.push('\n');
            }
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": hrecs.len() as u64,
                "byte_len": raw.len() as u64,
                "sha256": sha256_hex(raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&sp, format!("{seal_json}\n")).expect("write db seal");
            std::fs::set_permissions(&sp, std::fs::Permissions::from_mode(0o600))
                .expect("chmod seal");
            (hp, sp, raw.into_bytes())
        } else {
            let _ = std::fs::remove_file(&resp_file);
            let sp = orbit_shim::legacy_control_response_seal_path(&resp_file);
            let mut raw = String::new();
            for r in &captured_recs {
                raw.push_str(&serde_json::to_string(r).expect("ser r"));
                raw.push('\n');
            }
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": captured_recs.len() as u64,
                "byte_len": raw.len() as u64,
                "sha256": sha256_hex(raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&sp, format!("{seal_json}\n")).expect("write shim seal");
            std::fs::set_permissions(&sp, std::fs::Permissions::from_mode(0o600))
                .expect("chmod seal");
            (resp_file.clone(), sp, raw.into_bytes())
        };
        drop(store1);

        // Step A: Restart while ONLY orphaned `.seal` exists (data file absent) -> MUST keep
        // BOTH ops `dispatched / dispatched` (NEVER mark `write_failed`!)!
        {
            let (_store2, orch2) = build_orch(&db, &home_dir).await;
            orch2.reattach_or_recover_agents().await;
            let st1 = orch2
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("st1");
            let st2 = orch2
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("st2");
            assert_eq!(
                st1.status, "dispatched",
                "R43-02 ({tag}): orphaned .seal MUST keep op1 dispatched, got {st1:?}"
            );
            assert_eq!(
                st2.status, "dispatched",
                "R43-02 ({tag}): orphaned .seal MUST keep op2 dispatched, got {st2:?}"
            );
            assert!(legacy_seal_path.exists());
        }

        // Step B: Restore byte-identical legacy data file -> restart MUST verify, atomically
        // migrate, settle BOTH to `applied / applied`, update model to `m43_b`, and delete BOTH!
        std::fs::write(&legacy_data_path, &legacy_raw_bytes).expect("restore legacy data");
        std::fs::set_permissions(&legacy_data_path, std::fs::Permissions::from_mode(0o600))
            .expect("chmod data");
        {
            let (store3, orch3) = build_orch(&db, &home_dir).await;
            orch3.reattach_or_recover_agents().await;
            let st1 = orch3
                .get_control_operation_status(&op1_id)
                .await
                .expect("q1")
                .expect("st1");
            let st2 = orch3
                .get_control_operation_status(&op2_id)
                .await
                .expect("q2")
                .expect("st2");
            assert_eq!(
                st1.status, "applied",
                "R43-02 ({tag}): restored legacy pair MUST settle op1 to applied, got {st1:?}"
            );
            assert_eq!(
                st2.status, "applied",
                "R43-02 ({tag}): restored legacy pair MUST settle op2 to applied, got {st2:?}"
            );
            assert_eq!(
                store3
                    .get_agent(aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m43_b")
            );
            assert!(
                !legacy_data_path.exists() && !legacy_seal_path.exists(),
                "R43-02 ({tag}): both legacy data and .seal must be deleted after settlement"
            );
        }
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end Round 44 regression covering all 4 P1 findings against real stdio `orbit-shim`,
/// production `AcpGenericDriver`, SQLite WAL, and deterministic ACP peer:
/// 1. `R44-01`: Unrelated local `mode = Plan` write (global ver 1) before RPC 4 (`first41`,
///    global ver 2) on pre-R42 schema upgrade MUST NOT block RPC 5 (`second41`), surviving
///    turn E and cold restart.
/// 2. `R44-02`: Crossed `op_id` and nonexistent `sub_index` in legacy `(raw + .seal)` pairs
///    on BOTH shim control-response ledger and DB handoff MUST fail closed (0 settled, 0
///    migration) until valid 6-tuple-matched material is restored.
/// 3. `R44-03`: Forward-append 3-record legacy pair whose `.seal` hashes exact first 2
///    records with tampered `record_count = 1` MUST fail closed on BOTH paths; healthy
///    `record_count = 2` migrates & settles all 3 cleanly.
/// 4. `R44-04`: Temporary `.seal` unlink failure (`chflags uchg` on macOS) across repeated
///    restarts MUST NEVER delete the self-sealed data file ahead of `.seal`; once unlocked,
///    BOTH paths converge cleanly to `applied / applied / write_failed` with 0 files on disk!
#[cfg(unix)]
#[tokio::test]
async fn r44_01_02_03_04_mode_upgrade_six_tuple_prefix_count_and_seal_cleanup() {
    use sha2::Digest as _;
    use std::os::unix::fs::PermissionsExt as _;

    #[cfg(target_os = "macos")]
    struct UchgGuard(PathBuf);
    #[cfg(target_os = "macos")]
    impl Drop for UchgGuard {
        fn drop(&mut self) {
            let _ = std::process::Command::new("chflags")
                .args(["nouchg", &self.0.to_string_lossy()])
                .status();
        }
    }

    let home_dir = std::env::temp_dir().join(format!(
        "o_r44_{}_{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    let ws_dir = home_dir.join("ws");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r44_acp_peer".into(),
            name: "R44 ACP Peer".into(),
            description: "R44 deterministic ACP peer".into(),
            command: "true".into(),
            args: Vec::new(),
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("register custom acp r44_acp_peer");

    let acp_peer_py = home_dir.join("r44_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def handle_delayed_model(rid, m):
    if os.path.exists(os.path.join(ctrl, f"drop_model_{m}")):
        with open(os.path.join(ctrl, f"dropped_{m}"), "w") as f:
            f.write("1")
        return
    while os.path.exists(os.path.join(ctrl, f"hold_model_{m}")):
        time.sleep(0.02)
    emit({"jsonrpc": "2.0", "id": rid, "result": {}})

while True:
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    ready, _, _ = select.select([sys.stdin], [], [], 0.02)
    if not ready:
        continue
    raw = sys.stdin.readline()
    if not raw:
        break
    raw = raw.strip()
    if not raw:
        continue
    try:
        msg = json.loads(raw)
    except Exception:
        continue
    rid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method in ("session/new", "session/load"):
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r44_acp_sess_1",
                "modes": {"availableModes": [{"id": "default"}, {"id": "plan"}]},
            },
        })
    elif method == "session/set_model":
        m = params.get("modelId")
        threading.Thread(target=handle_delayed_model, args=(rid, m), daemon=True).start()
    elif method == "session/prompt":
        emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACP44_OK"}}}})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let sha256_hex = |data: &[u8]| -> String {
        let digest = sha2::Sha256::digest(data);
        let mut hex = String::with_capacity(64);
        for b in digest {
            use std::fmt::Write as _;
            let _ = write!(hex, "{b:02x}");
        }
        hex
    };

    let spawn_py_shim = |tag: &str, ctrl: &Path, sock: &Path| {
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r44_{tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                acp_peer_py.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_c = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket did not come up: {}", p.display());
        }
    };

    let now_ts = Utc::now();
    let build_orch = |db: &Path, home: &Path| {
        let db_p = db.to_path_buf();
        let home_p = home.to_path_buf();
        let ws_p = ws_dir.clone();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open db"));
            store
                .upsert_workspace(&WorkspaceSummary {
                    workspace_id: "ws_r44".into(),
                    title: "R44".into(),
                    cwd: ws_p.to_string_lossy().to_string(),
                    git_branch: None,
                    is_worktree: false,
                    updated_at: now_ts,
                    source_cwd: None,
                    base_ref: None,
                    parent_workspace_id: None,
                    archived_at: None,
                    background: false,
                    setup_status: WorkspaceSetupStatus::default(),
                    mission_goal: None,
                    project_root: None,
                    board_revision: 0,
                    title_locked: false,
                    auto_clustered: false,
                    is_curated: false,
                })
                .expect("upsert ws");
            let orch = AgentOrchestrator::new(
                home_p.clone(),
                "host_r44".into(),
                "tok_r44".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_p),
            )
            .await;
            (store, orch)
        }
    };

    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r44".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r44_acp_peer".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now_ts),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now_ts,
        updated_at: now_ts,
    };

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid_s = aid.to_string();
        async move {
            let entry_opt = orch.live_agents.write().await.remove(&aid_s);
            if let Some(entry) = entry_opt {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
                drop(entry.evt_tx);
            }
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let kill_shim_path = |sock: &Path, shim_task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if s.exists()
                && let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await
            {
                let _ = cli.kill().await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
        }
    };

    let run_sql = |db: &Path, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let query_sql_lines = |db: &Path, sql: &str| -> Vec<String> {
        let out = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute(sys.argv[2]).fetchall(); c.close(); print('\\n'.join(str(r[0]) for r in rows))",
                db.to_str().expect("db"),
                sql,
            ])
            .output()
            .expect("query sqlite3");
        assert!(out.status.success(), "sqlite3 query failed: {sql}");
        String::from_utf8(out.stdout)
            .expect("utf8")
            .lines()
            .map(str::to_string)
            .collect()
    };

    let extract_op_id = |err: anyhow::Error| -> String {
        err.to_string()
            .split("op_id=")
            .nth(1)
            .map(|s| s.trim().trim_end_matches(')').to_string())
            .expect("op_id in timeout error")
    };

    // =========================================================================
    // PART 1 (`R44-01`): Local `mode = Plan` (global ver 1) -> RPC 4 (`first41`,
    // global ver 2) -> pre-R42 upgrade -> RPC 5 MUST update WAL to `second41`!
    // =========================================================================
    {
        let aid = "ag_r44_01_mode";
        let ctrl = home_dir.join("ctrl_r44_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_first41"), "1").expect("hold1");
        std::fs::write(ctrl.join("hold_model_second41"), "1").expect("hold2");
        let db = home_dir.join("r44_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_py_shim("01", &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(aid);
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r44_01")
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn 01");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r44_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let op1_id = extract_op_id(
            orch1
                .set_agent_model(aid, Some("first41".into()))
                .await
                .expect_err("op1"),
        );
        let op2_id = extract_op_id(
            orch1
                .set_agent_model(aid, Some("second41".into()))
                .await
                .expect_err("op2"),
        );
        let rpc1_key = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, aid).await;

        run_sql(
            &db,
            "UPDATE shim_control_operations SET op_seq = 0;
                 DELETE FROM agent_field_versions;
                 DELETE FROM host_kv WHERE key = 'agent_field_version_seq';",
        );
        // Local `mode = Plan` acquires global version 1; NO local model write!
        store1
            .update_agent_mode(aid, &SessionMode::Plan)
            .expect("mode plan");
        let out4 = store1
            .settle_shim_control_op_item(aid, "gen_r44_01", &sinst, &rpc1_key, "applied", "", 3)
            .expect("settle4")
            .expect("some4");
        assert!(out4.applied_to_agent);
        run_sql(
            &db,
            "CREATE TABLE agent_field_versions_old (
                     agent_id TEXT NOT NULL,
                     field TEXT NOT NULL,
                     version INTEGER NOT NULL DEFAULT 0,
                     updated_at TEXT NOT NULL,
                     PRIMARY KEY (agent_id, field)
                 );
                 INSERT INTO agent_field_versions_old (agent_id, field, version, updated_at)
                     SELECT agent_id, field, version, updated_at FROM agent_field_versions;
                 DROP TABLE agent_field_versions;
                 ALTER TABLE agent_field_versions_old RENAME TO agent_field_versions;",
        );
        drop(store1);

        let _ = std::fs::remove_file(ctrl.join("hold_model_first41"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_second41"));
        {
            let (store2, orch2) = build_orch(&db, &home_dir).await;
            let ag2 = store2.get_agent(aid).expect("g2").expect("a2");
            let g2 = orch2.bump_generation(aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    PathBuf::from("true"),
                    Some("r44_acp_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach 01");
            let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
            while tokio::time::Instant::now() < dl_s {
                if let Ok(Some(st2)) = orch2.get_control_operation_status(&op2_id).await
                    && st2.status == "applied"
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert_eq!(
                orch2
                    .get_control_operation_status(&op2_id)
                    .await
                    .expect("q2")
                    .expect("st2")
                    .status,
                "applied"
            );
            let ag_mid = store2.get_agent(aid).expect("g").expect("a");
            assert_eq!(
                ag_mid.model.as_deref(),
                Some("second41"),
                "R44-01: WAL MUST update to second41 even after unrelated mode=Plan write!"
            );
            assert_eq!(ag_mid.mode, SessionMode::Plan);
            orch2
                .send_prompt(aid, "turn E check".into())
                .await
                .expect("send E");
            let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            let mut saw_reply = false;
            let mut last_st = None;
            while tokio::time::Instant::now() < dl_e {
                saw_reply = store2
                    .last_assistant_message_text(aid)
                    .ok()
                    .flatten()
                    .is_some_and(|t| t.contains("ACP44_OK"));
                last_st = store2.get_agent(aid).ok().flatten().map(|a| a.status);
                if saw_reply && last_st == Some(AgentStatus::Idle) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert!(
                saw_reply && last_st == Some(AgentStatus::Idle),
                "R44-01 turn E: saw_reply={saw_reply}, last_st={last_st:?}"
            );
            detach_daemon_keep_shim(orch2, aid).await;
        }
        {
            let (store3, _orch3) = build_orch(&db, &home_dir).await;
            assert_eq!(
                store3
                    .get_agent(aid)
                    .expect("g3")
                    .expect("a3")
                    .model
                    .as_deref(),
                Some("second41")
            );
        }
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R44-02` + `R44-03`): Crossed op_id, nonexistent sub_index, AND
    // forward-append tampered prefix record_count on BOTH shim & DB paths!
    // =========================================================================
    for test_db_handoff in [false, true] {
        let tag = if test_db_handoff { "23db" } else { "23sh" };
        let aid = format!("ag_r44_{tag}");
        let ctrl = home_dir.join(format!("ctrl_r44_{tag}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        for m in ["m44_1", "m44_2", "m44_3"] {
            std::fs::write(ctrl.join(format!("hold_model_{m}")), "1").expect("hold");
        }
        let db = home_dir.join(format!("r44_{tag}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(tag, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(&aid);
        store1.upsert_agent(&ag, None).expect("ag");
        let sgen = format!("gen_r44_{tag}");
        store1
            .reset_agent_shim_generation(&aid, &sgen)
            .expect("gen");
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(&aid).ok().flatten().as_deref() == Some("r44_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(&aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let op1_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_1".into()))
                .await
                .expect_err("op1"),
        );
        let op2_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_2".into()))
                .await
                .expect_err("op2"),
        );
        let op3_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_3".into()))
                .await
                .expect_err("op3"),
        );
        let rk1 = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        let rk2 = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op2_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        let rk3 = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op3_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        detach_daemon_keep_shim(orch1, &aid).await;

        for m in ["m44_1", "m44_2", "m44_3"] {
            let _ = std::fs::remove_file(ctrl.join(format!("hold_model_{m}")));
        }
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        let dl_3 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_3 {
            if let Ok(recs) = orbit_shim::read_control_response_ledger_file_strict(&resp_file)
                && recs.len() == 3
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let captured_raw =
            orbit_shim::read_control_response_ledger_file_strict(&resp_file).expect("3 recs");
        assert_eq!(captured_raw.len(), 3);
        let captured = vec![
            captured_raw
                .iter()
                .find(|r| r.control_rpc_key == rk1)
                .cloned()
                .expect("rec rk1"),
            captured_raw
                .iter()
                .find(|r| r.control_rpc_key == rk2)
                .cloned()
                .expect("rec rk2"),
            captured_raw
                .iter()
                .find(|r| r.control_rpc_key == rk3)
                .cloned()
                .expect("rec rk3"),
        ];
        std::fs::write(ctrl.join("exit_now"), "1").expect("exit");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        let hp = store1.control_settlement_handoff_path().expect("hp");
        drop(store1);
        let (data_path, seal_path) = if test_db_handoff {
            let _ = std::fs::remove_file(&resp_file);
            (
                hp.clone(),
                OrbitStore::legacy_control_settlement_seal_path(&hp),
            )
        } else {
            let _ = std::fs::remove_file(&resp_file);
            (
                resp_file.clone(),
                orbit_shim::legacy_control_response_seal_path(&resp_file),
            )
        };

        let write_legacy_lines = |lines: &[String], seal_count: u64, prefix_lines: usize| {
            let mut raw = String::new();
            let mut pfx_len = 0usize;
            for (i, line) in lines.iter().enumerate() {
                raw.push_str(line);
                raw.push('\n');
                if i + 1 == prefix_lines {
                    pfx_len = raw.len();
                }
            }
            let pfx = &raw.as_bytes()[..pfx_len];
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": seal_count,
                "byte_len": pfx.len() as u64,
                "sha256": sha256_hex(pfx),
            })
            .to_string();
            std::fs::write(&data_path, raw.as_bytes()).expect("w data");
            std::fs::set_permissions(&data_path, std::fs::Permissions::from_mode(0o600))
                .expect("c600");
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("w seal");
            std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                .expect("c600s");
            raw.into_bytes()
        };

        let build_lines = |override_op1: &str, override_sub1: i64| -> Vec<String> {
            if test_db_handoff {
                let hrecs = [
                    orbit_store::DurableControlSettlementRecord {
                        version: 1,
                        agent_id: aid.clone(),
                        shim_generation_id: sgen.clone(),
                        shim_instance_id: sinst.clone(),
                        op_id: override_op1.into(),
                        sub_index: override_sub1,
                        rpc_key: rk1.clone(),
                        frame_seq: captured[0].frame_seq,
                        target_field: "model".into(),
                        target_value: "m44_1".into(),
                        status: "applied".into(),
                        error_message: String::new(),
                    },
                    orbit_store::DurableControlSettlementRecord {
                        version: 1,
                        agent_id: aid.clone(),
                        shim_generation_id: sgen.clone(),
                        shim_instance_id: sinst.clone(),
                        op_id: op2_id.clone(),
                        sub_index: 0,
                        rpc_key: rk2.clone(),
                        frame_seq: captured[1].frame_seq,
                        target_field: "model".into(),
                        target_value: "m44_2".into(),
                        status: "applied".into(),
                        error_message: String::new(),
                    },
                    orbit_store::DurableControlSettlementRecord {
                        version: 1,
                        agent_id: aid.clone(),
                        shim_generation_id: sgen.clone(),
                        shim_instance_id: sinst.clone(),
                        op_id: op3_id.clone(),
                        sub_index: 0,
                        rpc_key: rk3.clone(),
                        frame_seq: captured[2].frame_seq,
                        target_field: "model".into(),
                        target_value: "m44_3".into(),
                        status: "applied".into(),
                        error_message: String::new(),
                    },
                ];
                hrecs
                    .iter()
                    .map(|r| serde_json::to_string(r).expect("ser h"))
                    .collect()
            } else {
                let mut srecs = captured.clone();
                srecs[0].control_write_id = format!(
                    "ctrl:{sinst}:{override_op1}:{override_sub1}:{}",
                    srecs[0].control_rpc_key
                );
                srecs
                    .iter()
                    .map(|r| serde_json::to_string(r).expect("ser s"))
                    .collect()
            }
        };

        // (a) R44-02 crossed op_id (`op2_id` on rpc1) -> ALL 3 stay dispatched & 0 migration!
        let crossed_raw = write_legacy_lines(&build_lines(&op2_id, 0), 3, 3);
        {
            let (_s, orch) = build_orch(&db, &home_dir).await;
            orch.reattach_or_recover_agents().await;
            for oid in [&op1_id, &op2_id, &op3_id] {
                assert_eq!(
                    orch.get_control_operation_status(oid)
                        .await
                        .expect("q")
                        .expect("st")
                        .status,
                    "dispatched",
                    "R44-02 ({tag}): crossed op_id MUST keep {oid} dispatched"
                );
            }
            assert_eq!(std::fs::read(&data_path).expect("raw"), crossed_raw);
            assert!(seal_path.exists());
        }

        // (b) R44-02 nonexistent sub_index (99) -> ALL 3 stay dispatched & 0 migration!
        let badsub_raw = write_legacy_lines(&build_lines(&op1_id, 99), 3, 3);
        {
            let (_s, orch) = build_orch(&db, &home_dir).await;
            orch.reattach_or_recover_agents().await;
            for oid in [&op1_id, &op2_id, &op3_id] {
                assert_eq!(
                    orch.get_control_operation_status(oid)
                        .await
                        .expect("q")
                        .expect("st")
                        .status,
                    "dispatched",
                    "R44-02 ({tag}): nonexistent sub_index MUST keep {oid} dispatched"
                );
            }
            assert_eq!(std::fs::read(&data_path).expect("raw"), badsub_raw);
            assert!(seal_path.exists());
        }

        // (c) R44-03 forward-append 3 records, prefix 2 records, tampered seal_count = 1 ->
        // ALL 3 stay dispatched & 0 migration!
        let good_lines = build_lines(&op1_id, 0);
        let fa_bad_raw = write_legacy_lines(&good_lines, 1, 2);
        {
            let (_s, orch) = build_orch(&db, &home_dir).await;
            orch.reattach_or_recover_agents().await;
            for oid in [&op1_id, &op2_id, &op3_id] {
                assert_eq!(
                    orch.get_control_operation_status(oid)
                        .await
                        .expect("q")
                        .expect("st")
                        .status,
                    "dispatched",
                    "R44-03 ({tag}): tampered forward-append prefix count MUST keep {oid} dispatched"
                );
            }
            assert_eq!(std::fs::read(&data_path).expect("raw"), fa_bad_raw);
            assert!(seal_path.exists());
        }

        // (d) Healthy forward-append control (seal_count = 2 for 2-record prefix) -> migrates,
        // settles ALL 3 to `applied`, WAL = `m44_3`, 0 files remain!
        let _ = write_legacy_lines(&good_lines, 2, 2);
        {
            let (store_ok, orch_ok) = build_orch(&db, &home_dir).await;
            orch_ok.reattach_or_recover_agents().await;
            for oid in [&op1_id, &op2_id, &op3_id] {
                assert_eq!(
                    orch_ok
                        .get_control_operation_status(oid)
                        .await
                        .expect("q")
                        .expect("st")
                        .status,
                    "applied",
                    "R44-03 ({tag}): healthy forward-append MUST settle {oid} to applied"
                );
            }
            assert_eq!(
                store_ok
                    .get_agent(&aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m44_3")
            );
            assert!(!data_path.exists() && !seal_path.exists());
        }
    }

    // =========================================================================
    // PART 3 (`R44-04` on macOS): 3 model updates -> peer replies to first 2,
    // ignores 3rd, exits cleanly -> lock legacy `.seal` with `chflags uchg` ->
    // TWO consecutive restarts MUST NOT delete self-sealed data file -> unlock
    // `.seal` -> restart converges to `applied / applied / write_failed` & 0 files!
    // =========================================================================
    #[cfg(target_os = "macos")]
    for test_db_handoff in [false, true] {
        let tag = if test_db_handoff { "04db" } else { "04sh" };
        let aid = format!("ag_r44_{tag}");
        let ctrl = home_dir.join(format!("ctrl_r44_{tag}"));
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_model_m44_u1"), "1").expect("h1");
        std::fs::write(ctrl.join("hold_model_m44_u2"), "1").expect("h2");
        std::fs::write(ctrl.join("drop_model_m44_u3"), "1").expect("d3");
        let db = home_dir.join(format!("r44_{tag}.db"));
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_py_shim(tag, &ctrl, &sock);
        wait_sock(&sock).await;

        let ag = mk_agent(&aid);
        store1.upsert_agent(&ag, None).expect("ag");
        let sgen = format!("gen_r44_{tag}");
        store1
            .reset_agent_shim_generation(&aid, &sgen)
            .expect("gen");
        let g1 = orch1.bump_generation(&aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("spawn");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(&aid).ok().flatten().as_deref() == Some("r44_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let sinst = store1.get_agent_shim_instance_id(&aid);
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(200));
        let op1_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_u1".into()))
                .await
                .expect_err("op1"),
        );
        let op2_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_u2".into()))
                .await
                .expect_err("op2"),
        );
        let op3_id = extract_op_id(
            orch1
                .set_agent_model(&aid, Some("m44_u3".into()))
                .await
                .expect_err("op3"),
        );
        let rk1 = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op1_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        let rk2 = query_sql_lines(
            &db,
            &format!(
                "SELECT rpc_key FROM shim_control_operations WHERE op_id = '{op2_id}' LIMIT 1"
            ),
        )[0]
        .clone();
        let dl_drop = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_drop && !ctrl.join("dropped_m44_u3").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("dropped_m44_u3").exists());
        detach_daemon_keep_shim(orch1, &aid).await;

        let _ = std::fs::remove_file(ctrl.join("hold_model_m44_u1"));
        let _ = std::fs::remove_file(ctrl.join("hold_model_m44_u2"));
        let resp_file =
            orbit_shim::control_response_ledger_file_path(&home_dir.join("shims"), &sinst);
        let dl_2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_2 {
            if let Ok(recs) = orbit_shim::read_control_response_ledger_file_strict(&resp_file)
                && recs.len() == 2
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let captured_raw =
            orbit_shim::read_control_response_ledger_file_strict(&resp_file).expect("2 recs");
        assert_eq!(captured_raw.len(), 2);
        let captured = vec![
            captured_raw
                .iter()
                .find(|r| r.control_rpc_key == rk1)
                .cloned()
                .expect("rec rk1"),
            captured_raw
                .iter()
                .find(|r| r.control_rpc_key == rk2)
                .cloned()
                .expect("rec rk2"),
        ];
        std::fs::write(ctrl.join("exit_now"), "1").expect("exit");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), shim_task).await;
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d
            && (sock.exists() || orbit_shim::is_recorded_shim_alive(&sock))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        let hp = store1.control_settlement_handoff_path().expect("hp");
        drop(store1);
        let (data_path, seal_path) = if test_db_handoff {
            let _ = std::fs::remove_file(&resp_file);
            let sp = OrbitStore::legacy_control_settlement_seal_path(&hp);
            let hrecs = [
                orbit_store::DurableControlSettlementRecord {
                    version: 1,
                    agent_id: aid.clone(),
                    shim_generation_id: sgen.clone(),
                    shim_instance_id: sinst.clone(),
                    op_id: op1_id.clone(),
                    sub_index: 0,
                    rpc_key: rk1.clone(),
                    frame_seq: captured[0].frame_seq,
                    target_field: "model".into(),
                    target_value: "m44_u1".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
                orbit_store::DurableControlSettlementRecord {
                    version: 1,
                    agent_id: aid.clone(),
                    shim_generation_id: sgen.clone(),
                    shim_instance_id: sinst.clone(),
                    op_id: op2_id.clone(),
                    sub_index: 0,
                    rpc_key: rk2.clone(),
                    frame_seq: captured[1].frame_seq,
                    target_field: "model".into(),
                    target_value: "m44_u2".into(),
                    status: "applied".into(),
                    error_message: String::new(),
                },
            ];
            let mut raw = String::new();
            for r in &hrecs {
                raw.push_str(&serde_json::to_string(r).expect("ser h"));
                raw.push('\n');
            }
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": 2,
                "byte_len": raw.len() as u64,
                "sha256": sha256_hex(raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&hp, raw.as_bytes()).expect("w hp");
            std::fs::set_permissions(&hp, std::fs::Permissions::from_mode(0o600)).expect("c");
            std::fs::write(&sp, format!("{seal_json}\n")).expect("w sp");
            std::fs::set_permissions(&sp, std::fs::Permissions::from_mode(0o600)).expect("c");
            (hp, sp)
        } else {
            let _ = std::fs::remove_file(&resp_file);
            let sp = orbit_shim::legacy_control_response_seal_path(&resp_file);
            let mut raw = String::new();
            for r in &captured {
                raw.push_str(&serde_json::to_string(r).expect("ser s"));
                raw.push('\n');
            }
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": 2,
                "byte_len": raw.len() as u64,
                "sha256": sha256_hex(raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&resp_file, raw.as_bytes()).expect("w rp");
            std::fs::set_permissions(&resp_file, std::fs::Permissions::from_mode(0o600))
                .expect("c");
            std::fs::write(&sp, format!("{seal_json}\n")).expect("w sp");
            std::fs::set_permissions(&sp, std::fs::Permissions::from_mode(0o600)).expect("c");
            (resp_file, sp)
        };

        let st_lock = std::process::Command::new("chflags")
            .args(["uchg", &seal_path.to_string_lossy()])
            .status()
            .expect("chflags uchg");
        assert!(st_lock.success());
        let guard = UchgGuard(seal_path.clone());

        // TWO consecutive restarts while `.seal` is immutable: BOTH data AND `.seal` MUST stay
        // paired on disk (NEVER deleting data to manufacture an orphaned `.seal`!)
        for attempt in 1..=2 {
            let (_s, orch) = build_orch(&db, &home_dir).await;
            orch.reattach_or_recover_agents().await;
            assert!(
                data_path.exists() && seal_path.exists(),
                "R44-04 ({tag} attempt {attempt}): data file MUST stay paired with unremovable .seal!"
            );
            assert_eq!(
                orch.get_control_operation_status(&op3_id)
                    .await
                    .expect("q3")
                    .expect("st3")
                    .status,
                "dispatched"
            );
        }

        // Restore `.seal` removability -> next restart converges cleanly to
        // `applied / applied / write_failed`, `model = m44_u2`, and 0 files!
        drop(guard);
        {
            let (store_f, orch_f) = build_orch(&db, &home_dir).await;
            orch_f.reattach_or_recover_agents().await;
            assert_eq!(
                orch_f
                    .get_control_operation_status(&op1_id)
                    .await
                    .expect("q1")
                    .expect("st1")
                    .status,
                "applied"
            );
            assert_eq!(
                orch_f
                    .get_control_operation_status(&op2_id)
                    .await
                    .expect("q2")
                    .expect("st2")
                    .status,
                "applied"
            );
            assert_eq!(
                orch_f
                    .get_control_operation_status(&op3_id)
                    .await
                    .expect("q3")
                    .expect("st3")
                    .status,
                "write_failed",
                "R44-04 ({tag}): unanswered 3rd op MUST converge to write_failed after .seal unlock!"
            );
            assert_eq!(
                store_f
                    .get_agent(&aid)
                    .expect("g")
                    .expect("a")
                    .model
                    .as_deref(),
                Some("m44_u2")
            );
            assert!(
                !data_path.exists() && !seal_path.exists(),
                "R44-04 ({tag}): 0 ledger/seal files must remain after recovery"
            );
        }
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn read_hermes_personal_memories_reads_user_and_memory_markdown_with_bounds() {
    let dir = std::env::temp_dir().join(format!("orbit-hermes-mem-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("create dir");
    std::fs::write(
        dir.join("USER.md"),
        "Name: Zicheng\nPrefers concise Chinese replies.",
    )
    .expect("write USER.md");
    std::fs::write(
        dir.join("MEMORY.md"),
        "Default mode: Full Access on Mac Studio.",
    )
    .expect("write MEMORY.md");

    let rendered = read_hermes_personal_memories(&dir)
        .await
        .expect("must read ~/.hermes/memories/*.md");
    assert!(rendered.starts_with("<hermes-personal-memory>"));
    assert!(rendered.contains("## USER.md"));
    assert!(rendered.contains("Zicheng"));
    assert!(rendered.contains("## MEMORY.md"));
    assert!(rendered.contains("Full Access"));
    assert!(rendered.ends_with("</hermes-personal-memory>"));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn startup_recovery_and_self_healing_clear_stale_awaiting_permission_gates() {
    let (home_dir, store, orch) = test_orchestrator("stale_awaiting_perm").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    let make_ws = |id: &str| WorkspaceSummary {
        workspace_id: id.into(),
        title: "Repo".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::Idle,
        mission_goal: None,
        project_root: Some(ws_dir.to_string_lossy().to_string()),
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    };
    let make_ag = |id: &str, ws_id: &str, status: AgentStatus, attn: AttentionState| AgentSummary {
        agent_id: id.into(),
        workspace_id: ws_id.into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: attn,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    store.upsert_workspace(&make_ws("ws_1")).expect("ws_1");

    // 1. Startup recovery settles persisted AwaitingPermission + open timeline permission &
    //    question gates + AttentionState::Permission + warning notice cleanly to Closed.
    store
        .upsert_agent(
            &make_ag(
                "ag_restart_perm",
                "ws_1",
                AgentStatus::AwaitingPermission {
                    turn_id: "t_1".into(),
                    request_id: "perm_restart_1".into(),
                },
                AttentionState::Permission,
            ),
            Some("sess_resume_1"),
        )
        .expect("ag_restart_perm");
    store
        .append_timeline_event(
            "ag_restart_perm",
            1,
            Some("t_1"),
            TimelinePayload::PermissionRequest {
                request_id: "perm_restart_1".into(),
                title: "ls -la".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("append perm");
    store
        .append_timeline_event(
            "ag_restart_perm",
            1,
            Some("t_1"),
            TimelinePayload::QuestionRequest {
                request_id: "q_restart_1".into(),
                questions: vec![],
            },
        )
        .expect("append question");

    let _ = orch.reattach_or_recover_agents().await;

    let recovered = store
        .get_agent("ag_restart_perm")
        .expect("get")
        .expect("present");
    assert_eq!(recovered.status, AgentStatus::Closed);
    assert_eq!(recovered.attention, AttentionState::None);
    assert_eq!(
        store.get_persistence_ref("ag_restart_perm").expect("ref"),
        Some("sess_resume_1".to_string()),
        "persistence_ref must remain intact so next prompt resumes seamlessly"
    );
    let (open_p, open_q) = store
        .list_unresolved_timeline_gates("ag_restart_perm")
        .expect("unresolved");
    assert!(open_p.is_empty(), "open permission must be settled");
    assert!(open_q.is_empty(), "open question must be settled");
    let events = store
        .fetch_recent_timeline("ag_restart_perm", 20)
        .expect("timeline");
    assert!(events.iter().any(|e| matches!(
        &e.payload,
        TimelinePayload::Notice { level, message }
            if level == "warning" && message.contains("Daemon restarted while awaiting approval")
    )));

    // 2. Interrupting a live agent stuck in ghost AwaitingPermission (empty daemon gate maps)
    //    must tear down the wedged runtime, resolve timeline gates, and settle to Idle.
    store
        .upsert_agent(
            &make_ag(
                "ag_ghost_int",
                "ws_1",
                AgentStatus::AwaitingPermission {
                    turn_id: "t_g".into(),
                    request_id: "perm_ghost_1".into(),
                },
                AttentionState::Permission,
            ),
            None,
        )
        .expect("ag_ghost_int");
    store
        .append_timeline_event(
            "ag_ghost_int",
            1,
            Some("t_g"),
            TimelinePayload::PermissionRequest {
                request_id: "perm_ghost_1".into(),
                title: "git push".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("append ghost perm");
    let (cmd_tx, _cmd_rx) = mpsc::channel(4);
    let ghost_gen = orch.bump_generation("ag_ghost_int").await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_ghost_int".into(),
        LiveAgentEntry {
            generation: ghost_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.interrupt_agent("ag_ghost_int")
        .await
        .expect("interrupt ghost");
    let after_int = store
        .get_agent("ag_ghost_int")
        .expect("get")
        .expect("present");
    assert_eq!(after_int.status, AgentStatus::Idle);
    assert_eq!(after_int.attention, AttentionState::None);
    assert!(
        store
            .list_unresolved_timeline_gates("ag_ghost_int")
            .expect("gates")
            .0
            .is_empty(),
        "interrupt on ghost approval must resolve persisted PermissionRequest"
    );

    // 3. Resolving permission on a non-live agent must settle open timeline gate & Closed status.
    store
        .upsert_agent(
            &make_ag(
                "ag_dead_perm",
                "ws_1",
                AgentStatus::AwaitingPermission {
                    turn_id: "t_d".into(),
                    request_id: "perm_dead_1".into(),
                },
                AttentionState::Permission,
            ),
            None,
        )
        .expect("ag_dead_perm");
    store
        .append_timeline_event(
            "ag_dead_perm",
            1,
            Some("t_d"),
            TimelinePayload::PermissionRequest {
                request_id: "perm_dead_1".into(),
                title: "rm -rf".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "shell".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        )
        .expect("append dead perm");
    orch.resolve_permission("ag_dead_perm", "perm_dead_1".into(), "deny".into())
        .await
        .expect("resolve dead perm");
    let after_dead = store
        .get_agent("ag_dead_perm")
        .expect("get")
        .expect("present");
    assert_eq!(after_dead.status, AgentStatus::Closed);
    assert_eq!(after_dead.attention, AttentionState::None);
    assert!(
        store
            .list_unresolved_timeline_gates("ag_dead_perm")
            .expect("gates")
            .0
            .is_empty()
    );

    // 4. delete_agent must cascade-archive same-workspace non-open-tab local managed subagents.
    store
        .upsert_agent(
            &make_ag(
                "ag_del_parent",
                "ws_1",
                AgentStatus::Idle,
                AttentionState::None,
            ),
            None,
        )
        .expect("parent");
    let mut local_child = make_ag(
        "ag_del_child",
        "ws_1",
        AgentStatus::AwaitingPermission {
            turn_id: "t_c".into(),
            request_id: "perm_child_1".into(),
        },
        AttentionState::Permission,
    );
    local_child.parent_agent_id = Some("ag_del_parent".into());
    store.upsert_agent(&local_child, None).expect("child");

    orch.delete_agent("ag_del_parent")
        .await
        .expect("delete parent");
    assert!(store.get_agent("ag_del_parent").expect("get").is_none());
    let child_after = store
        .get_agent("ag_del_child")
        .expect("get child")
        .expect("child preserved as archived");
    assert!(child_after.archived_at.is_some());
    assert_eq!(child_after.status, AgentStatus::Closed);
    assert_eq!(child_after.attention, AttentionState::None);

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn human_prompt_timestamp_advances_only_on_trusted_human_send_and_enqueue_not_worker_streaming_drain_or_moves()
 {
    let (home_dir, store, orch) = test_orchestrator("human_prompt_mgr").await;

    let t0 = Utc::now() - chrono::Duration::hours(1);
    for (ws_id, title) in [("ws_a", "Group A"), ("ws_b", "Group B")] {
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: ws_id.into(),
                title: title.into(),
                cwd: home_dir.to_string_lossy().into_owned(),
                git_branch: None,
                is_worktree: false,
                updated_at: t0,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: Some(home_dir.to_string_lossy().into_owned()),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: true,
            })
            .expect("upsert ws");
    }

    let ag = AgentSummary {
        agent_id: "ag_hp".into(),
        workspace_id: "ws_a".into(),
        cwd: home_dir.to_string_lossy().into_owned(),
        title: "Human Prompt Test".into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: t0,
        updated_at: t0,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(t0),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: Some("lead".into()),
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store.upsert_agent(&ag, Some("pers_hp")).expect("upsert ag");

    let (cmd_tx, mut raw_rx) = mpsc::channel(32);
    let (fwd_tx, mut cmd_rx) = mpsc::unbounded_channel();
    let _mock_driver = tokio::spawn(async move {
        while let Some(cmd) = raw_rx.recv().await {
            let ack = match &cmd {
                DriverCommand::SendPrompt {
                    message_id,
                    delivery_receipt,
                    ..
                } => delivery_receipt.clone().map(|r| (r, message_id.clone())),
                _ => None,
            };
            let _ = fwd_tx.send(cmd);
            if let Some((receipt, msg_id)) = ack {
                receipt.acknowledge(msg_id);
            }
        }
    });
    let agent_gen = orch.bump_generation("ag_hp").await;
    orch.live_agents.write().await.insert(
        "ag_hp".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: tokio::spawn(async {}).abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Direct human send advances last_human_prompt_at; duplicate message_id retry does not.
    orch.send_prompt_with_options(
        "ag_hp",
        "First real user prompt".into(),
        None,
        vec![],
        ActiveTurnBehavior::Steer,
        Some("msg_hp_1".into()),
    )
    .await
    .expect("send 1");
    let _ = cmd_rx.recv().await;
    let ts_after_send = store
        .get_agent("ag_hp")
        .expect("get")
        .expect("some")
        .last_human_prompt_at
        .expect("set after human send");

    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.send_prompt_with_options(
        "ag_hp",
        "First real user prompt".into(),
        None,
        vec![],
        ActiveTurnBehavior::Steer,
        Some("msg_hp_1".into()),
    )
    .await
    .expect("dup send");
    assert_eq!(
        store
            .get_agent("ag_hp")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(ts_after_send),
        "duplicate message_id retry must not re-advance last_human_prompt_at"
    );

    // 2. Worker completion / peer message, streaming output, status transitions, and move workspace
    //    must NOT advance last_human_prompt_at (while still updating updated_at / last_activity_at).
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.dispatch_coalesced_batch(crate::messaging::CoalescedDispatchBatch {
        recipient_id: "ag_hp".into(),
        wire_prompt: "Worker finished".into(),
        active_turn_behavior: ActiveTurnBehavior::Queue,
        session_mode: None,
        unarchive: false,
        entries: vec![crate::messaging::QueuedAgentMessage {
            recipient_id: "ag_hp".into(),
            message_id: "am_worker_1".into(),
            body: "Worker finished".into(),
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
            source: crate::messaging::AgentPromptSource {
                kind: orbit_protocol::AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_worker".into()),
                source_host_id: None,
                source_title: Some("Worker".into()),
                event: Some("finished".into()),
                permission_context: None,
            },
        }],
    })
    .await
    .expect("worker batch");
    let _ = cmd_rx.recv().await;

    orch.ingest_driver_event(
        "ag_hp",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t_run".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_hp",
        agent_gen,
        DriverEvent::AssistantText {
            item_id: "m_stream".into(),
            text: "streaming reply".into(),
            streaming: false,
        },
    )
    .await;
    orch.ingest_driver_event(
        "ag_hp",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    orch.move_agent_to_workspace_v2("ag_hp", Some("ws_b".to_string()), None, false)
        .await
        .expect("move ws");

    let after_non_human = store.get_agent("ag_hp").expect("get").expect("some");
    assert_eq!(
        after_non_human.last_human_prompt_at,
        Some(ts_after_send),
        "worker receipt, streaming, status transitions, and moving workspace must not alter last_human_prompt_at"
    );
    assert!(after_non_human.updated_at > ts_after_send);

    // 3. Enqueue while busy advances last_human_prompt_at once; flushing/draining later does NOT re-advance.
    store
        .update_agent_status(
            "ag_hp",
            &AgentStatus::Running {
                turn_id: "t_busy".into(),
            },
        )
        .expect("set running");
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.enqueue_user_prompt(
        "ag_hp",
        "Queued human follow-up".into(),
        None,
        vec![],
        Some("q_hp_1".into()),
    )
    .await
    .expect("enqueue");
    let ts_after_enqueue = store
        .get_agent("ag_hp")
        .expect("get")
        .expect("some")
        .last_human_prompt_at
        .expect("set on enqueue");
    assert!(
        ts_after_enqueue > ts_after_send,
        "successful enqueue while busy must advance last_human_prompt_at"
    );

    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.flush_queued_user_prompt_now("ag_hp", "q_hp_1")
        .await
        .expect("flush queued");
    let _ = cmd_rx.recv().await;
    assert_eq!(
        store
            .get_agent("ag_hp")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(ts_after_enqueue),
        "flushing an already-enqueued human prompt must not double-advance last_human_prompt_at"
    );

    // 4. Post-flush retry with the same queue_id (via enqueue_user_prompt OR send_prompt_with_options)
    //    must remain idempotent and NOT re-advance last_human_prompt_at.
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.enqueue_user_prompt(
        "ag_hp",
        "Queued human follow-up".into(),
        None,
        vec![],
        Some("q_hp_1".into()),
    )
    .await
    .expect("post-flush enqueue retry");
    let ag_post_flush = store.get_agent("ag_hp").expect("get").expect("some");
    assert!(
        ag_post_flush.queued_prompts.is_empty(),
        "post-flush retry of consumed queue_id must not re-enqueue"
    );
    assert_eq!(
        ag_post_flush.last_human_prompt_at,
        Some(ts_after_enqueue),
        "post-flush enqueue retry must not re-advance last_human_prompt_at"
    );

    // 5. Option A redirect (SendPrompt while AwaitingPermission) preserves message_id as queue_id
    //    and deduplicates retries while queued.
    store
        .update_agent_status(
            "ag_hp",
            &AgentStatus::AwaitingPermission {
                turn_id: "t_gate".into(),
                request_id: "req_gate_1".into(),
            },
        )
        .expect("set awaiting perm");
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.send_prompt_with_options(
        "ag_hp",
        "Option A queued prompt".into(),
        None,
        vec![],
        ActiveTurnBehavior::Steer,
        Some("msg_opt_a_1".into()),
    )
    .await
    .expect("option a redirect");
    let ag_opt_a = store.get_agent("ag_hp").expect("get").expect("some");
    let ts_after_opt_a = ag_opt_a.last_human_prompt_at.expect("set after option a");
    assert!(ts_after_opt_a > ts_after_enqueue);
    assert_eq!(
        ag_opt_a.queued_prompts[0].queue_id, "msg_opt_a_1",
        "Option A redirect must preserve message_id as queue_id"
    );

    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.send_prompt_with_options(
        "ag_hp",
        "Option A queued prompt".into(),
        None,
        vec![],
        ActiveTurnBehavior::Steer,
        Some("msg_opt_a_1".into()),
    )
    .await
    .expect("option a retry");
    let ag_opt_a_retry = store.get_agent("ag_hp").expect("get").expect("some");
    assert_eq!(
        ag_opt_a_retry.queued_prompts.len(),
        1,
        "Option A retry with same message_id must not create duplicate queue item"
    );
    assert_eq!(
        ag_opt_a_retry.last_human_prompt_at,
        Some(ts_after_opt_a),
        "Option A retry with same message_id must not re-advance last_human_prompt_at"
    );
    let _ = store.remove_queued_prompt("ag_hp", "msg_opt_a_1");

    // 6. Idle enqueue_user_prompt preserves queue_id as message_id so retries deduplicate.
    store
        .update_agent_status("ag_hp", &AgentStatus::Idle)
        .expect("set idle");
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.enqueue_user_prompt(
        "ag_hp",
        "Idle fast-path prompt".into(),
        None,
        vec![],
        Some("q_idle_fast_1".into()),
    )
    .await
    .expect("idle enqueue");
    let _ = cmd_rx.recv().await;
    let ts_after_idle_q = store
        .get_agent("ag_hp")
        .expect("get")
        .expect("some")
        .last_human_prompt_at
        .expect("set after idle enqueue");
    assert!(ts_after_idle_q > ts_after_opt_a);

    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.enqueue_user_prompt(
        "ag_hp",
        "Idle fast-path prompt".into(),
        None,
        vec![],
        Some("q_idle_fast_1".into()),
    )
    .await
    .expect("idle enqueue retry");
    assert_eq!(
        store
            .get_agent("ag_hp")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(ts_after_idle_q),
        "idle enqueue retry with same queue_id must not re-advance last_human_prompt_at"
    );

    // 7. Blocked PrePromptSubmit hook rejects prompt and leaves last_human_prompt_at unchanged.
    #[cfg(unix)]
    {
        orch.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: "hk_block_hp".into(),
                    name: "Block Prompt".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PrePromptSubmit,
                    matcher: None,
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), "echo blocked >&2; exit 2".into()],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert hook");
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        let blocked_res = orch
            .send_prompt_with_options(
                "ag_hp",
                "Should be blocked by hook".into(),
                None,
                vec![],
                ActiveTurnBehavior::Steer,
                Some("msg_blocked_1".into()),
            )
            .await;
        assert!(
            blocked_res.is_err(),
            "blocking PrePromptSubmit hook must reject prompt"
        );
        assert_eq!(
            store
                .get_agent("ag_hp")
                .expect("get")
                .expect("some")
                .last_human_prompt_at,
            Some(ts_after_idle_q),
            "rejected PrePromptSubmit hook must not advance last_human_prompt_at"
        );
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn queued_prompt_post_persistence_channel_failure_requeues_and_redelivers_exactly_once() {
    let (home_dir, store, orch) = test_orchestrator("redeliver").await;
    let t0 = Utc::now() - chrono::Duration::hours(1);

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_r".into(),
            title: "Redeliver WS".into(),
            cwd: home_dir.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: t0,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: Some(home_dir.to_string_lossy().into_owned()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_redeliver".into(),
                workspace_id: "ws_r".into(),
                cwd: home_dir.to_string_lossy().into_owned(),
                title: "Redeliver Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Running {
                    turn_id: "t_busy".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: t0,
                updated_at: t0,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(t0),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    // 1. Enqueue while busy -> stamps last_human_prompt_at once.
    orch.enqueue_user_prompt(
        "ag_redeliver",
        "Recoverable queued prompt".into(),
        None,
        vec![],
        Some("q_fail_1".into()),
    )
    .await
    .expect("enqueue");
    let ts_enqueued = store
        .get_agent("ag_redeliver")
        .expect("get")
        .expect("some")
        .last_human_prompt_at
        .expect("stamped on enqueue");

    // 2. Trigger failure directly via production `flush_queued_user_prompt_now` with a full
    //    capacity-1 channel whose receiver drops mid-send. Production flush must return Err,
    //    persist ZERO ghost `UserPrompt` rows before confirmed delivery, AND keep/restore
    //    the queued item at front!
    let (full_tx, full_rx) = mpsc::channel::<DriverCommand>(1);
    full_tx
        .try_send(DriverCommand::Interrupt)
        .expect("fill capacity-1 channel");
    orch.live_agents.write().await.insert(
        "ag_redeliver".into(),
        LiveAgentEntry {
            generation: orch.bump_generation("ag_redeliver").await,
            cmd_tx: full_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: tokio::spawn(async {}).abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        drop(full_rx);
    });
    let first_err = orch
        .flush_queued_user_prompt_now("ag_redeliver", "q_fail_1")
        .await;
    assert!(
        first_err.is_err(),
        "closing channel mid-send must return Err from flush_queued_user_prompt_now"
    );
    assert!(
        store
            .find_user_prompt_turn_id("ag_redeliver", "u_q_q_fail_1")
            .expect("find turn id")
            .is_none(),
        "two-phase commit must not persist a ghost UserPrompt before confirmed delivery"
    );
    assert_eq!(
        store
            .get_agent("ag_redeliver")
            .expect("get")
            .expect("some")
            .queued_prompts
            .iter()
            .map(|q| q.queue_id.as_str())
            .collect::<Vec<_>>(),
        vec!["q_fail_1"],
        "failed flush_queued_user_prompt_now must automatically preserve/restore the queued item"
    );

    // 3. Recover live driver and flush/retry -> must deliver EXACTLY ONCE, persist one
    //    UserPrompt timeline row, and NOT re-advance last_human_prompt_at.
    let (recovered_tx, mut recovered_raw_rx) = mpsc::channel::<DriverCommand>(8);
    let (recovered_fwd_tx, mut recovered_rx) = mpsc::unbounded_channel::<DriverCommand>();
    let _recovered_mock = tokio::spawn(async move {
        while let Some(cmd) = recovered_raw_rx.recv().await {
            let ack = match &cmd {
                DriverCommand::SendPrompt {
                    message_id,
                    delivery_receipt,
                    ..
                } => delivery_receipt.clone().map(|r| (r, message_id.clone())),
                _ => None,
            };
            let _ = recovered_fwd_tx.send(cmd);
            if let Some((receipt, msg_id)) = ack {
                receipt.acknowledge(msg_id);
            }
        }
    });
    orch.live_agents.write().await.insert(
        "ag_redeliver".into(),
        LiveAgentEntry {
            generation: orch.bump_generation("ag_redeliver").await,
            cmd_tx: recovered_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: tokio::spawn(async {}).abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    orch.flush_queued_user_prompt_now("ag_redeliver", "q_fail_1")
        .await
        .expect("redeliver after driver recovery");
    let delivered_turn_id = match recovered_rx.try_recv() {
        Ok(DriverCommand::SendPrompt {
            turn_id, prompt, ..
        }) => {
            assert!(prompt.contains("Recoverable queued prompt"));
            turn_id
        }
        other => panic!("expected SendPrompt redelivery, got {other:?}"),
    };
    assert_eq!(
        store
            .find_user_prompt_turn_id("ag_redeliver", "u_q_q_fail_1")
            .expect("find turn id")
            .flatten()
            .as_deref(),
        Some(delivered_turn_id.as_str()),
        "committed UserPrompt row must record the exact delivered turn_id"
    );
    assert!(
        recovered_rx.try_recv().is_err(),
        "must deliver exactly once"
    );

    let (events, _) = store
        .fetch_timeline_since("ag_redeliver", 0, 50)
        .expect("timeline");
    let matching_prompts = events
        .iter()
        .filter(|e| {
            matches!(
                &e.payload,
                TimelinePayload::UserPrompt { message_id, .. }
                    if message_id == "u_q_q_fail_1" || message_id == "q_fail_1"
            )
        })
        .count();
    assert_eq!(
        matching_prompts, 1,
        "redelivery must commit exactly one UserPrompt row without duplicates"
    );
    assert_eq!(
        store
            .get_agent("ag_redeliver")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(ts_enqueued),
        "redelivery must not re-advance last_human_prompt_at"
    );

    // 4. Subsequent retries after successful delivery must be idempotent no-ops.
    store
        .update_agent_status("ag_redeliver", &AgentStatus::Idle)
        .expect("idle");
    orch.send_prompt_with_options(
        "ag_redeliver",
        "Recoverable queued prompt".into(),
        None,
        vec![],
        ActiveTurnBehavior::Steer,
        Some("q_fail_1".into()),
    )
    .await
    .expect("post-success retry");
    assert!(
        recovered_rx.try_recv().is_err(),
        "already-delivered message_id must not redeliver again"
    );
    assert_eq!(
        store
            .get_agent("ag_redeliver")
            .expect("get")
            .expect("some")
            .last_human_prompt_at,
        Some(ts_enqueued)
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[test]
fn bug08_boxed_driver_spawn_future_stays_bounded_on_2mb_tokio_worker() {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .thread_stack_size(2 * 1024 * 1024)
        .enable_all()
        .build()
        .expect("build 2mb tokio runtime");

    rt.block_on(async {
        let (tmp, _store, orch) = test_orchestrator("bug08").await;

        let dummy_summary = AgentSummary {
            agent_id: "ag_bug08_size".into(),
            workspace_id: "ws_bug08".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            title: "Stack Size Check".into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
            created_at: Utc::now(),
            updated_at: Utc::now(),
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: None,
            last_human_prompt_at: None,
            queued_prompts: vec![],
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };

        // Verify `spawn_and_wire_driver` does NOT inline `spawn_and_wire_driver_locked` +
        // `spawn_provider_session` onto the caller's stack frame.
        let spawn_fut = orch.spawn_and_wire_driver(
            &dummy_summary,
            PathBuf::from("/nonexistent/codex"),
            None,
            None,
            false,
            None,
            false,
            999,
        );
        let spawn_fut_bytes = std::mem::size_of_val(&spawn_fut);
        drop(spawn_fut);
        assert!(
            spawn_fut_bytes < 4096,
            "spawn_and_wire_driver future must stay boxed and small (got {spawn_fut_bytes} bytes)"
        );
        // Execute on the 2 MB worker thread (stale expected_gen exits cleanly without spawning).
        let err = tokio::spawn(async move {
            let orch_bg = orch;
            let summary_bg = dummy_summary;
            orch_bg
                .spawn_and_wire_driver(
                    &summary_bg,
                    PathBuf::from("/nonexistent/codex"),
                    None,
                    None,
                    false,
                    None,
                    false,
                    999,
                )
                .await
        })
        .await
        .expect("join 2mb worker");
        assert!(err.is_err());

        let _ = std::fs::remove_dir_all(&tmp);
    });
}

#[tokio::test]
async fn remove_queued_user_prompt_deletes_unsent_item_and_broadcasts_update() {
    let (tmp, store, orch) = test_orchestrator("remove_unsent_q").await;
    let mut rx = orch.broadcast_tx.subscribe();
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_rm_q".into(),
            title: "RM Q".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_rm_q".into(),
                workspace_id: "ws_rm_q".into(),
                cwd: tmp.to_string_lossy().into_owned(),
                title: "Remove Queue".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t_cur".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    store
        .enqueue_agent_prompt("ag_rm_q", "q_1", "first follow-up", "first follow-up", &[])
        .expect("enq 1");
    store
        .enqueue_agent_prompt(
            "ag_rm_q",
            "q_2",
            "second follow-up",
            "second follow-up",
            &[],
        )
        .expect("enq 2");

    orch.remove_queued_user_prompt("ag_rm_q", "q_1")
        .await
        .expect("remove unsent queued prompt must succeed");

    let ag = store
        .get_agent("ag_rm_q")
        .expect("get")
        .expect("agent exists");
    assert_eq!(ag.queued_prompts.len(), 1);
    assert_eq!(ag.queued_prompts[0].queue_id, "q_2");

    let broadcast = rx.try_recv().expect("AgentUpdated broadcast");
    match broadcast {
        DaemonBroadcast::AgentUpdated(updated) => {
            assert_eq!(updated.agent_id, "ag_rm_q");
            assert_eq!(updated.queued_prompts.len(), 1);
            assert_eq!(updated.queued_prompts[0].queue_id, "q_2");
        }
        other => panic!("expected AgentUpdated broadcast, got {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn live_composer_draft_sync_enforces_monotonic_rev_rejects_stale_and_truncates_64kib() {
    let (tmp, _store, orch) = test_orchestrator("live_draft").await;
    let mut rx = orch.broadcast_tx.subscribe();

    let session_a = Uuid::new_v4();
    let cfg = orbit_protocol::ComposerDraftConfig {
        provider: Some(ProviderKind::Codex),
        acp_agent_id: None,
        model: Some("gpt-5.4".into()),
        effort: Some(ReasoningEffort::High),
        fast_mode: Some(true),
        mode: Some(SessionMode::FullAccess),
    };

    // 1. Initial publish assigns revision 1 and broadcasts with exact origin_session_id
    let d1 = orch
        .sync_live_composer_draft(
            session_a,
            orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
            "hello".into(),
            Some(cfg.clone()),
            "client_a".into(),
            1,
            1_000,
        )
        .expect("first draft must be accepted");
    assert_eq!(d1.revision, 1);
    assert_eq!(d1.text, "hello");
    assert_eq!(d1.config.as_ref(), Some(&cfg));
    match rx.try_recv().expect("broadcast 1") {
        DaemonBroadcast::ComposerDraftUpdated {
            origin_session_id,
            draft,
        } => {
            assert_eq!(origin_session_id, session_a);
            assert_eq!(draft.revision, 1);
            assert_eq!(draft.text, "hello");
        }
        other => panic!("unexpected broadcast: {other:?}"),
    }

    // 2. Out-of-order client_seq from same client is rejected with zero broadcast
    assert!(
        orch.sync_live_composer_draft(
            session_a,
            orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
            "stale".into(),
            Some(cfg.clone()),
            "client_a".into(),
            1,
            1_001,
        )
        .is_none()
    );
    assert!(rx.try_recv().is_err());

    // 3. >64 KiB text is cleanly truncated on UTF-8 boundary
    let huge = "中".repeat(orbit_protocol::MAX_SYNCED_COMPOSER_DRAFT_BYTES);
    let d2 = orch
        .sync_live_composer_draft(
            session_a,
            "ag_draft_1",
            huge,
            None,
            "client_a".into(),
            2,
            1_002,
        )
        .expect("oversized draft truncated cleanly");
    assert_eq!(d2.revision, 2);
    assert!(d2.text.len() <= orbit_protocol::MAX_SYNCED_COMPOSER_DRAFT_BYTES);
    assert!(d2.text.is_char_boundary(d2.text.len()));
    let _ = rx.try_recv().expect("broadcast 2");

    // 4. Clearing __draft__ text with preserve_config=true clears text but keeps config intact
    orch.clear_live_composer_draft(
        session_a,
        orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
        true,
    );
    let snapshot = orch.snapshot_live_composer_drafts();
    let new_session = snapshot
        .iter()
        .find(|d| d.scope_key == orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE)
        .expect("__draft__ preserved with config");
    assert!(new_session.text.is_empty());
    assert_eq!(new_session.config.as_ref(), Some(&cfg));
    assert_eq!(new_session.revision, 3);

    // 5. Clearing an agent draft with preserve_config=false removes it completely
    orch.clear_live_composer_draft(session_a, "ag_draft_1", false);
    assert!(
        !orch
            .snapshot_live_composer_drafts()
            .iter()
            .any(|d| d.scope_key == "ag_draft_1")
    );
    // Drain broadcasts from steps 4 and 5
    while rx.try_recv().is_ok() {}

    // 6. Unconditional clear broadcasts even when daemon memory has no entry for the scope
    //    (e.g., sender submitted before 80ms coalescer flushed or after daemon restart).
    orch.clear_live_composer_draft(session_a, "ag_never_flushed", false);
    assert!(
        rx.try_recv().is_err(),
        "default clear stays silent for missing scope"
    );

    orch.clear_live_composer_draft_with_options(session_a, "ag_never_flushed", false, true);
    match rx.try_recv().expect("unconditional clear broadcast") {
        DaemonBroadcast::ComposerDraftUpdated {
            origin_session_id,
            draft,
        } => {
            assert_eq!(origin_session_id, session_a);
            assert_eq!(draft.scope_key, "ag_never_flushed");
            assert!(draft.text.is_empty());
            assert!(draft.config.is_none());
            assert!(draft.origin_client_id.is_none());
            assert_eq!(draft.revision, 5);
        }
        other => panic!("expected ComposerDraftUpdated, got {other:?}"),
    }
    assert!(
        !orch
            .snapshot_live_composer_drafts()
            .iter()
            .any(|d| d.scope_key == "ag_never_flushed"),
        "unconditional clear must not leave empty entry in memory"
    );

    // 7. Unconditional clear on config-only __draft__ still broadcasts clear while preserving config.
    orch.clear_live_composer_draft_with_options(
        session_a,
        orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
        true,
        true,
    );
    match rx
        .try_recv()
        .expect("unconditional __draft__ clear broadcast")
    {
        DaemonBroadcast::ComposerDraftUpdated { draft, .. } => {
            assert_eq!(
                draft.scope_key,
                orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE
            );
            assert!(draft.text.is_empty());
            assert_eq!(draft.config.as_ref(), Some(&cfg));
            assert_eq!(draft.revision, 6);
        }
        other => panic!("expected ComposerDraftUpdated, got {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn set_agent_config_with_fast_mode_updates_atomically_and_broadcasts_once() {
    let (tmp, store, orch) = test_orchestrator("atomic_cfg").await;
    let mut rx = orch.broadcast_tx.subscribe();

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_cfg".into(),
            title: "Atomic Cfg".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_cfg".into(),
                workspace_id: "ws_cfg".into(),
                cwd: tmp.to_string_lossy().into_owned(),
                title: "Cfg Agent".into(),
                provider: ProviderKind::Codex,
                model: Some("gpt-5.4".into()),
                effort: Some(ReasoningEffort::Medium),
                fast_mode: true,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    orch.set_agent_config_with_fast_mode(
        "ag_cfg",
        Some("o3".into()),
        Some(ReasoningEffort::High),
        Some(false),
    )
    .await
    .expect("atomic config update must succeed");

    let ag = store
        .get_agent("ag_cfg")
        .expect("get")
        .expect("agent exists");
    assert_eq!(ag.model.as_deref(), Some("o3"));
    assert_eq!(ag.effort, Some(ReasoningEffort::High));
    assert!(!ag.fast_mode);

    match rx.try_recv().expect("single AgentUpdated broadcast") {
        DaemonBroadcast::AgentUpdated(updated) => {
            assert_eq!(updated.agent_id, "ag_cfg");
            assert_eq!(updated.model.as_deref(), Some("o3"));
            assert_eq!(updated.effort, Some(ReasoningEffort::High));
            assert!(!updated.fast_mode);
        }
        other => panic!("expected AgentUpdated broadcast, got {other:?}"),
    }
    assert!(
        rx.try_recv().is_err(),
        "atomic config update must emit exactly one broadcast"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn pre_dequeue_delivery_ack_timeout_cancels_prepared_and_prevents_orphan_dispatch() {
    let (tmp, store, orch) = test_orchestrator("pre_dequeue_cancel").await;
    let now = Utc::now();
    let aid = "ag_pre_cancel";
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_pre".into(),
            title: "Pre Cancel".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_pre".into(),
                cwd: tmp.to_string_lossy().into_owned(),
                title: "Pre Cancel Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    *orch.prompt_delivery_receipt_timeout.write().await = Some(Duration::from_millis(80));
    let mut cmd_rx = orch.attach_mock_live_agent_for_test(aid).await;

    let err = orch
        .send_prompt_with_options(
            aid,
            "PROMPT_SHOULD_CANCEL".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_pre_cancel_1".into()),
        )
        .await
        .expect_err("must time out while driver does not dequeue");
    assert!(
        err.to_string()
            .contains("timed out waiting for driver delivery acknowledgment"),
        "unexpected error: {err}"
    );
    assert!(
        store
            .get_pending_prompt_dispatch(aid, "u_pre_cancel_1")
            .expect("query pending")
            .is_none(),
        "pre-dequeue timeout must cleanly cancel SQLite 'prepared' row"
    );

    // When the driver eventually dequeues the stale command, `try_begin_dispatch` MUST return
    // `false` so the driver skips it with 0 bytes written and 0 orphan turns.
    match cmd_rx.try_recv().expect("queued SendPrompt") {
        DriverCommand::SendPrompt {
            delivery_receipt: Some(receipt),
            ..
        } => {
            assert!(
                !receipt.try_begin_dispatch(),
                "cancelled pre-dequeue prompt must fail try_begin_dispatch()"
            );
        }
        other => panic!("expected SendPrompt with receipt, got {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn wait_for_driver_ready_prevents_false_ack_timeout_during_slow_boot() {
    let (tmp, store, orch) = test_orchestrator("slow_boot_ready").await;
    let now = Utc::now();
    let aid = "ag_slow_boot";
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_boot".into(),
            title: "Slow Boot".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_boot".into(),
                cwd: tmp.to_string_lossy().into_owned(),
                title: "Slow Boot Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    // Delivery ack timeout (120ms) is SHORTER than boot duration (250ms), proving
    // `wait_for_driver_ready` gates the send before the delivery-ack clock starts.
    *orch.prompt_delivery_receipt_timeout.write().await = Some(Duration::from_millis(120));
    let mut cmd_rx = orch.attach_mock_live_agent_for_test(aid).await;
    let live_gen = orch.current_generation(aid).await;
    let (ready_tx, ready_rx) =
        tokio::sync::watch::channel(orbit_providers::DriverReadiness::Booting);
    orch.slots.with_state_mut(aid, |st| {
        st.driver_readiness = Some((live_gen, ready_rx));
    });

    let driver_task = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(250)).await;
        let _ = ready_tx.send(orbit_providers::DriverReadiness::Ready);
        if let Some(DriverCommand::SendPrompt {
            message_id,
            delivery_receipt: Some(receipt),
            ..
        }) = cmd_rx.recv().await
        {
            assert!(receipt.try_begin_dispatch());
            receipt.acknowledge(message_id);
        }
    });

    orch.send_prompt_with_options(
        aid,
        "HELLO_AFTER_BOOT".into(),
        None,
        Vec::new(),
        ActiveTurnBehavior::Steer,
        Some("u_boot_ok_1".into()),
    )
    .await
    .expect("send_prompt must wait for DriverReadiness::Ready instead of timing out");
    driver_task.await.expect("driver task");
    assert!(
        store
            .has_user_prompt_message_id(aid, "u_boot_ok_1")
            .expect("has prompt"),
        "UserPrompt must be committed after slow boot completes"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn late_confirmed_turn_activated_autonomously_finalizes_without_client_retry() {
    let (tmp, store, orch) = test_orchestrator("late_auto_finalize").await;
    let now = Utc::now();
    let aid = "ag_late_auto";
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_late_auto".into(),
            title: "Late Auto Finalize".into(),
            cwd: tmp.to_string_lossy().into_owned(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: aid.into(),
                workspace_id: "ws_late_auto".into(),
                cwd: tmp.to_string_lossy().into_owned(),
                title: "Late Auto Finalize Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                queued_prompts: vec![],
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("agent");

    *orch.prompt_delivery_receipt_timeout.write().await = Some(Duration::from_millis(80));
    let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(16);
    let (evt_tx, mut evt_rx) = mpsc::channel::<DriverEvent>(64);
    let generation = orch.bump_generation(aid).await;
    let orch_ingest = Arc::clone(&orch);
    let ingest_task = tokio::spawn(async move {
        while let Some(ev) = evt_rx.recv().await {
            let _ = orch_ingest
                .ingest_driver_event_checked_with_shim_source(aid, generation, ev, 0, "")
                .await;
        }
    });
    orch.live_agents.write().await.insert(
        aid.into(),
        LiveAgentEntry {
            generation,
            cmd_tx,
            evt_tx: Some(evt_tx.downgrade()),
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: ingest_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Driver claims dispatch (`try_begin_dispatch() == true`) BEFORE the 80ms timeout, then
    // takes 180ms to complete upstream delivery (causing `send_prompt` to time out with
    // `'prepared'` preserved), and finally emits TurnActivated + reply + Idle.
    let driver_task = tokio::spawn(async move {
        if let Some(DriverCommand::SendPrompt {
            turn_id,
            message_id,
            delivery_receipt: Some(receipt),
            ..
        }) = cmd_rx.recv().await
        {
            assert!(receipt.try_begin_dispatch());
            tokio::time::sleep(Duration::from_millis(180)).await;
            receipt.acknowledge_on(message_id, &evt_tx, &turn_id).await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Running {
                    turn_id: turn_id.clone(),
                }))
                .await;
            let _ = evt_tx
                .send(DriverEvent::AssistantText {
                    item_id: format!("msg_{turn_id}_1"),
                    text: "LATE_REPLY_OK".into(),
                    streaming: false,
                })
                .await;
            let _ = evt_tx
                .send(DriverEvent::StatusChanged(AgentStatus::Idle))
                .await;
        }
    });

    let err = orch
        .send_prompt_with_options(
            aid,
            "LATE_PROMPT".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_late_auto_1".into()),
        )
        .await
        .expect_err("initial send must time out before slow delivery finishes");
    assert!(
        err.to_string()
            .contains("timed out waiting for driver delivery acknowledgment"),
        "unexpected err: {err}"
    );

    driver_task.await.expect("driver task");

    // WITHOUT ANY CLIENT RETRY, autonomous late-delivery finalizer must commit UserPrompt,
    // drain LATE_REPLY_OK strictly after UserPrompt, clear pending_prompt_dispatches, and
    // return agent status to Idle.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    loop {
        let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("timeline");
        let has_user = evs.iter().any(|e| {
            matches!(&e.payload, TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_late_auto_1")
        });
        let has_reply = evs.iter().any(|e| {
            matches!(&e.payload, TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "LATE_REPLY_OK")
        });
        let is_idle = store
            .get_agent(aid)
            .expect("get")
            .is_some_and(|a| a.status == AgentStatus::Idle);
        let pending_cleared = store
            .get_pending_prompt_dispatch(aid, "u_late_auto_1")
            .expect("pending")
            .is_none();
        if has_user && has_reply && is_idle && pending_cleared {
            let user_ev = evs
                .iter()
                .find(|e| matches!(&e.payload, TimelinePayload::UserPrompt { message_id, .. } if message_id == "u_late_auto_1"))
                .expect("user ev");
            let reply_ev = evs
                .iter()
                .find(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, .. } if text == "LATE_REPLY_OK"))
                .expect("reply ev");
            assert!(
                user_ev.seq < reply_ev.seq,
                "UserPrompt seq {} must precede reply seq {}",
                user_ev.seq,
                reply_ev.seq
            );
            assert_eq!(user_ev.turn_id, reply_ev.turn_id);
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "timed out waiting for autonomous late-delivery finalizer: has_user={has_user} has_reply={has_reply} is_idle={is_idle} pending_cleared={pending_cleared}"
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    ingest_task.abort();
    let _ = std::fs::remove_dir_all(&tmp);
}

fn make_settlement_test_agent(
    agent_id: &str,
    ws_id: &str,
    cwd: &str,
    status: AgentStatus,
    parent_agent_id: Option<&str>,
) -> AgentSummary {
    let now = Utc::now();
    AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: ws_id.into(),
        cwd: cwd.into(),
        title: format!("Agent {agent_id}"),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status,
        parent_agent_id: parent_agent_id.map(ToOwned::to_owned),
        parent_host_id: None,
        latest_seq: 1,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: Some(now),
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: Some("Final answer summary".into()),
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    }
}

fn seed_settlement_workspace(store: &OrbitStore, ws_id: &str, cwd: &str) {
    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: ws_id.into(),
            title: "Settlement WS".into(),
            cwd: cwd.into(),
            git_branch: Some("main".into()),
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: Some(cwd.into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert workspace");
}

#[tokio::test]
async fn deferred_settlement_holds_finished_while_subagent_runs_and_cancels_on_reactive_wakeup() {
    let (tmp, store, orch) = test_orchestrator("defer_wakeup").await;
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(120)));
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_def", &cwd);

    let parent = make_settlement_test_agent(
        "ag_parent",
        "ws_def",
        &cwd,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        None,
    );
    let child = make_settlement_test_agent(
        "ag_child",
        "ws_def",
        &cwd,
        AgentStatus::Running {
            turn_id: "c1".into(),
        },
        Some("ag_parent"),
    );
    store.upsert_agent(&parent, None).expect("insert parent");
    store.upsert_agent(&child, None).expect("insert child");

    let p_gen = orch.bump_generation("ag_parent").await;
    let c_gen = orch.bump_generation("ag_child").await;
    let mut rx = orch.broadcast_tx.subscribe();

    // 1. Parent finishes its turn while child is still Running -> MUST NOT mark Finished or emit SessionSettled.
    orch.ingest_driver_event(
        "ag_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let p_after = store.get_agent("ag_parent").expect("get").expect("some");
    assert_eq!(
        p_after.attention,
        AttentionState::None,
        "parent must not become Finished while managed child is running"
    );
    let enriched = orch.enrich_agent_summaries_async_work(vec![p_after]).await;
    assert!(
        enriched[0].has_pending_async_work,
        "enriched ListAgents summary must report has_pending_async_work=true"
    );

    let mut saw_settled = false;
    while let Ok(ev) = rx.try_recv() {
        if matches!(ev, DaemonBroadcast::SessionSettled { .. }) {
            saw_settled = true;
        }
    }
    assert!(
        !saw_settled,
        "SessionSettled must not fire while child runs"
    );

    // 2. Child finishes -> parent enters 120ms handoff grace window (still has_pending_async_work=true).
    orch.ingest_driver_event(
        "ag_child",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let p_mid = store.get_agent("ag_parent").expect("get").expect("some");
    assert_eq!(p_mid.attention, AttentionState::None);
    assert!(orch.cached_has_pending_async_work(&p_mid));

    // 3. Before grace expires, parent wakes up into Running (turn t2) -> cancels silent settlement!
    orch.ingest_driver_event(
        "ag_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t2".into(),
        }),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(160)).await;
    while let Ok(ev) = rx.try_recv() {
        assert!(
            !matches!(ev, DaemonBroadcast::SessionSettled { .. }),
            "grace timer must be canceled once parent wakes up"
        );
    }

    // 4. Parent finishes final synthesis turn t2 with zero pending async work -> Finished + SessionSettled ONCE.
    orch.ingest_driver_event(
        "ag_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let p_final = store.get_agent("ag_parent").expect("get").expect("some");
    assert_eq!(p_final.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&p_final));

    let mut settled_count = 0usize;
    while let Ok(ev) = rx.try_recv() {
        if matches!(ev, DaemonBroadcast::SessionSettled { ref agent_id, .. } if agent_id == "ag_parent")
        {
            settled_count += 1;
        }
    }
    assert_eq!(
        settled_count, 1,
        "SessionSettled must fire exactly once at final settlement"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn deferred_settlement_marks_finished_after_grace_when_silent_subagent_ends() {
    let (tmp, store, orch) = test_orchestrator("defer_silent").await;
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(60)));
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_sil", &cwd);

    let parent = make_settlement_test_agent(
        "ag_parent_s",
        "ws_sil",
        &cwd,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        None,
    );
    let child = make_settlement_test_agent(
        "ag_child_s",
        "ws_sil",
        &cwd,
        AgentStatus::Running {
            turn_id: "c1".into(),
        },
        Some("ag_parent_s"),
    );
    store.upsert_agent(&parent, None).expect("insert parent");
    store.upsert_agent(&child, None).expect("insert child");

    let p_gen = orch.bump_generation("ag_parent_s").await;
    let c_gen = orch.bump_generation("ag_child_s").await;
    let mut rx = orch.broadcast_tx.subscribe();

    orch.ingest_driver_event(
        "ag_parent_s",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_parent_s")
            .expect("get")
            .expect("some")
            .attention,
        AttentionState::None
    );

    // Child settles silently without waking parent -> after 60ms grace, parent settles cleanly.
    orch.ingest_driver_event(
        "ag_child_s",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    let mut saw_settled = false;
    while tokio::time::Instant::now() < deadline {
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, DaemonBroadcast::SessionSettled { ref agent_id, .. } if agent_id == "ag_parent_s")
            {
                saw_settled = true;
            }
        }
        if saw_settled {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        saw_settled,
        "silent subagent completion must settle deferred parent after grace window"
    );
    let p_final = store.get_agent("ag_parent_s").expect("get").expect("some");
    assert_eq!(p_final.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&p_final));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn manual_interrupt_suppresses_finished_attention_and_session_settled() {
    let (tmp, store, orch) = test_orchestrator("interrupt_no_finish").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_int", &cwd);

    let ag = make_settlement_test_agent(
        "ag_stop",
        "ws_int",
        &cwd,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        None,
    );
    store.upsert_agent(&ag, None).expect("insert");
    let ag_gen = orch.bump_generation("ag_stop").await;
    let mut rx = orch.broadcast_tx.subscribe();

    // Simulate user hitting Stop (`interrupt_agent` sets `suppress_auto_drain`).
    orch.slots.with_state_mut("ag_stop", |st| {
        st.suppress_auto_drain = true;
    });
    orch.ingest_driver_event(
        "ag_stop",
        ag_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let after = store.get_agent("ag_stop").expect("get").expect("some");
    assert_eq!(
        after.attention,
        AttentionState::None,
        "manual interrupt must not mark AttentionState::Finished"
    );
    while let Ok(ev) = rx.try_recv() {
        assert!(
            !matches!(ev, DaemonBroadcast::SessionSettled { .. }),
            "manual interrupt must never emit SessionSettled"
        );
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn paused_goal_does_not_block_settlement_while_running_goal_defers_it() {
    let (tmp, store, orch) = test_orchestrator("goal_settle").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_goal", &cwd);

    let ag = make_settlement_test_agent(
        "ag_goal",
        "ws_goal",
        &cwd,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        None,
    );
    store.upsert_agent(&ag, None).expect("insert");
    let ag_gen = orch.bump_generation("ag_goal").await;

    let now_ms = Utc::now().timestamp_millis().max(0) as u64;
    let running_goal = orbit_protocol::GoalRunRecord {
        goal_id: "goal_1".into(),
        agent_id: "ag_goal".into(),
        workspace_id: "ws_goal".into(),
        objective: "Ship tests".into(),
        criteria: vec![],
        verify_command: None,
        max_iterations: 5,
        current_iteration: 1,
        max_duration_secs: 0,
        status: orbit_protocol::GoalStatus::Running,
        last_verify_exit_code: None,
        last_verify_output: None,
        consecutive_identical_failures: 0,
        pause_reason: None,
        paused_by_user: false,
        active_duration_secs: 0,
        started_at_ms: now_ms,
        updated_at_ms: now_ms,
        finished_at_ms: None,
    };
    store
        .upsert_goal_run(&running_goal, None)
        .expect("insert running goal");

    orch.ingest_driver_event(
        "ag_goal",
        ag_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let during_running_goal = store.get_agent("ag_goal").expect("get").expect("some");
    assert_eq!(
        during_running_goal.attention,
        AttentionState::None,
        "Running goal must defer Finished attention"
    );
    assert!(orch.cached_has_pending_async_work(&during_running_goal));

    // Pause the goal and run a new turn -> Paused goal must NOT block settlement.
    let mut paused_goal = running_goal.clone();
    paused_goal.status = orbit_protocol::GoalStatus::Paused;
    store
        .upsert_goal_run(&paused_goal, None)
        .expect("pause goal");

    orch.ingest_driver_event(
        "ag_goal",
        ag_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t2".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_goal",
        ag_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let after_paused = store.get_agent("ag_goal").expect("get").expect("some");
    assert_eq!(
        after_paused.attention,
        AttentionState::Finished,
        "Paused goal must not block session settlement"
    );
    assert!(!orch.cached_has_pending_async_work(&after_paused));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn daemon_restart_recovers_deferred_settlement_and_dedups_pending_async_broadcasts() {
    let (tmp, store, orch_before) = test_orchestrator("restart_defer").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_rst", &cwd);

    let parent = make_settlement_test_agent(
        "ag_parent_rst",
        "ws_rst",
        &cwd,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        None,
    );
    let child = make_settlement_test_agent(
        "ag_child_rst",
        "ws_rst",
        &cwd,
        AgentStatus::Running {
            turn_id: "c1".into(),
        },
        Some("ag_parent_rst"),
    );
    store.upsert_agent(&parent, None).expect("insert parent");
    store.upsert_agent(&child, None).expect("insert child");

    // Parent finishes while child is running -> deferred in `orch_before`.
    let p_gen = orch_before.bump_generation("ag_parent_rst").await;
    orch_before
        .ingest_driver_event(
            "ag_parent_rst",
            p_gen,
            DriverEvent::StatusChanged(AgentStatus::Idle),
        )
        .await;
    assert_eq!(
        store
            .get_agent("ag_parent_rst")
            .expect("get")
            .expect("some")
            .attention,
        AttentionState::None
    );

    // Simulate daemon hot-restart: brand-new `AgentOrchestrator` backed by the same SQLite store
    // (empty in-memory `deferred_finish_agents` and `pending_async_agents`).
    let orch_after = AgentOrchestrator::new(
        tmp.clone(),
        "host_test".into(),
        "tok_test".into(),
        Arc::new(RwLock::new(0u16)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(tmp.clone()),
    )
    .await;
    orch_after.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(60)));
    orch_after.recover_deferred_settlement_state().await;

    let p_rec = store
        .get_agent("ag_parent_rst")
        .expect("get")
        .expect("some");
    assert!(
        orch_after.cached_has_pending_async_work(&p_rec),
        "restart recovery must hydrate pending_async_agents"
    );

    // Repeated refresh_agent_async_work_flag while still pending must NOT spam AgentUpdated!
    let mut rx = orch_after.broadcast_tx.subscribe();
    orch_after
        .refresh_agent_async_work_flag("ag_parent_rst")
        .await;
    orch_after
        .refresh_agent_async_work_flag("ag_parent_rst")
        .await;
    assert!(
        rx.try_recv().is_err(),
        "unchanged pending_async_agents flag must not emit redundant AgentUpdated broadcasts"
    );

    // Surviving child now finishes -> recovered deferred state MUST settle parent cleanly!
    let c_gen = orch_after.bump_generation("ag_child_rst").await;
    orch_after
        .ingest_driver_event(
            "ag_child_rst",
            c_gen,
            DriverEvent::StatusChanged(AgentStatus::Idle),
        )
        .await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    let mut saw_settled = false;
    while tokio::time::Instant::now() < deadline {
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, DaemonBroadcast::SessionSettled { ref agent_id, .. } if agent_id == "ag_parent_rst")
            {
                saw_settled = true;
            }
        }
        if saw_settled {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        saw_settled,
        "restarted daemon must still emit SessionSettled after recovered child finishes"
    );
    let p_final = store
        .get_agent("ag_parent_rst")
        .expect("get")
        .expect("some");
    assert_eq!(p_final.attention, AttentionState::Finished);
    assert!(!orch_after.cached_has_pending_async_work(&p_final));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn nested_subagent_defers_its_own_and_parent_settlement_without_emitting_subagent_push() {
    let (tmp, store, orch) = test_orchestrator("subagent_nested_defer").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_nested", &cwd);
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(60)));

    let root = make_settlement_test_agent(
        "ag_root",
        "ws_nested",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_r".into(),
        },
        None,
    );
    let mid = make_settlement_test_agent(
        "ag_mid_sub",
        "ws_nested",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_m".into(),
        },
        Some("ag_root"),
    );
    let leaf = make_settlement_test_agent(
        "ag_leaf_sub",
        "ws_nested",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_l".into(),
        },
        Some("ag_mid_sub"),
    );
    store.upsert_agent(&root, None).expect("insert root");
    store.upsert_agent(&mid, None).expect("insert mid");
    store.upsert_agent(&leaf, None).expect("insert leaf");

    let mut rx = orch.broadcast_tx.subscribe();
    let r_gen = orch.bump_generation("ag_root").await;
    let m_gen = orch.bump_generation("ag_mid_sub").await;
    let l_gen = orch.bump_generation("ag_leaf_sub").await;

    // Root and middle subagent both pause at Idle while leaf grandchild is still running.
    orch.ingest_driver_event(
        "ag_root",
        r_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    orch.ingest_driver_event(
        "ag_mid_sub",
        m_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let root_mid = store.get_agent("ag_root").expect("get").expect("some");
    let child_mid = store.get_agent("ag_mid_sub").expect("get").expect("some");
    assert_eq!(root_mid.attention, AttentionState::None);
    assert_eq!(child_mid.attention, AttentionState::None);
    assert!(
        orch.cached_has_pending_async_work(&root_mid),
        "root must remain pending while grandchild runs"
    );
    assert!(
        orch.cached_has_pending_async_work(&child_mid),
        "middle subagent must remain pending while grandchild runs"
    );

    // Leaf grandchild finishes -> middle subagent enters grace window (keeping both pending),
    // then settles without emitting SessionSettled for the subagent, and root settles with SessionSettled!
    orch.ingest_driver_event(
        "ag_leaf_sub",
        l_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    let mut settled_session_ids = Vec::new();
    while tokio::time::Instant::now() < deadline {
        while let Ok(ev) = rx.try_recv() {
            if let DaemonBroadcast::SessionSettled { agent_id, .. } = ev {
                settled_session_ids.push(agent_id);
            }
        }
        let r_now = store.get_agent("ag_root").expect("get").expect("some");
        if settled_session_ids.iter().any(|id| id == "ag_root")
            && r_now.attention == AttentionState::Finished
            && !orch.cached_has_pending_async_work(&r_now)
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    while let Ok(ev) = rx.try_recv() {
        if let DaemonBroadcast::SessionSettled { agent_id, .. } = ev {
            settled_session_ids.push(agent_id);
        }
    }

    let child_final = store.get_agent("ag_mid_sub").expect("get").expect("some");
    let root_final = store.get_agent("ag_root").expect("get").expect("some");
    assert_eq!(child_final.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&child_final));
    assert_eq!(root_final.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&root_final));
    assert_eq!(
        settled_session_ids,
        vec!["ag_root".to_string()],
        "SessionSettled push broadcast must fire ONLY once for top-level root, never for subagents"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn no_grace_child_async_clear_propagates_to_deferred_parent() {
    let (tmp, store, orch) = test_orchestrator("no_grace_child_clear").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_ng", &cwd);
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(60)));

    let root = make_settlement_test_agent(
        "ag_root_ng",
        "ws_ng",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_r".into(),
        },
        None,
    );
    let mut child = make_settlement_test_agent(
        "ag_child_ng",
        "ws_ng",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_c".into(),
        },
        Some("ag_root_ng"),
    );
    // Non-None attention forces `can_arm_grace = false` on the child when its own async work clears.
    child.attention = AttentionState::ManualUnread;
    let leaf = make_settlement_test_agent(
        "ag_leaf_ng",
        "ws_ng",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_l".into(),
        },
        Some("ag_child_ng"),
    );
    store.upsert_agent(&root, None).expect("insert root");
    store.upsert_agent(&child, None).expect("insert child");
    store.upsert_agent(&leaf, None).expect("insert leaf");

    let mut rx = orch.broadcast_tx.subscribe();
    let r_gen = orch.bump_generation("ag_root_ng").await;
    let c_gen = orch.bump_generation("ag_child_ng").await;
    let l_gen = orch.bump_generation("ag_leaf_ng").await;

    // Root and child both go Idle while leaf is still running.
    orch.ingest_driver_event(
        "ag_root_ng",
        r_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    orch.ingest_driver_event(
        "ag_child_ng",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    assert_eq!(
        store
            .get_agent("ag_root_ng")
            .expect("get")
            .expect("some")
            .attention,
        AttentionState::None
    );
    assert!(orch.cached_has_pending_async_work(
        &store.get_agent("ag_child_ng").expect("get").expect("some")
    ));

    // Simulate direct async-dependency clear on child (no deferred grace on child due to ManualUnread):
    // First settle leaf in store without going through ingest ancestor walk, then call
    // `on_async_dependency_settled("ag_child_ng")` directly (the exact path hit by timers/goals/subscriptions).
    let mut leaf_done = store.get_agent("ag_leaf_ng").expect("get").expect("some");
    leaf_done.status = AgentStatus::Idle;
    store.upsert_agent(&leaf_done, None).expect("update leaf");
    let _ = l_gen;
    orch.on_async_dependency_settled("ag_child_ng").await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    let mut saw_root_settled = false;
    while tokio::time::Instant::now() < deadline {
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, DaemonBroadcast::SessionSettled { ref agent_id, .. } if agent_id == "ag_root_ng")
            {
                saw_root_settled = true;
            }
        }
        let r_now = store.get_agent("ag_root_ng").expect("get").expect("some");
        if saw_root_settled
            && r_now.attention == AttentionState::Finished
            && !orch.cached_has_pending_async_work(&r_now)
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    assert!(
        saw_root_settled,
        "parent must receive ancestor propagation and emit SessionSettled when child clears via no-grace path"
    );
    let r_final = store.get_agent("ag_root_ng").expect("get").expect("some");
    assert_eq!(r_final.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&r_final));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn full_access_defense_in_depth_respects_deny_rules_and_plan_gates_and_restores_plan_exit() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit-full-access-defense-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create ws");
    let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig {
            default_session_mode: Some(SessionMode::FullAccess),
            ..OrchestrationConfig::default()
        })),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_fa".into(),
            title: "Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let make_agent = |id: &str, mode: SessionMode| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_fa".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: id.into(),
        provider: ProviderKind::OpenCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode,
        status: AgentStatus::Running {
            turn_id: "t1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };

    store
        .upsert_agent(&make_agent("ag_fa", SessionMode::FullAccess), None)
        .expect("upsert ag_fa");
    store
        .upsert_agent(&make_agent("ag_plan", SessionMode::Plan), None)
        .expect("upsert ag_plan");

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let gen_fa = orch.bump_generation("ag_fa").await;
    let dummy_fa = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_fa".into(),
        LiveAgentEntry {
            generation: gen_fa,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_fa.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Standard leaked permission request in FullAccess -> daemon auto-approves with "allow".
    orch.ingest_driver_event(
        "ag_fa",
        gen_fa,
        DriverEvent::PermissionRequest {
            request_id: "perm_fa_1".into(),
            title: "Run tests".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match cmd_rx.try_recv().expect("auto allow 1") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_fa_1");
            assert_eq!(decision, "allow");
        }
        other => panic!("unexpected driver cmd: {other:?}"),
    }
    assert!(
        orch.list_pending_permissions(Some("ag_fa"))
            .await
            .is_empty()
    );

    // 2. Provider offering only allow_always + deny -> FullAccess fallback selects allow_always.
    orch.ingest_driver_event(
        "ag_fa",
        gen_fa,
        DriverEvent::PermissionRequest {
            request_id: "perm_fa_2".into(),
            title: "Write file".into(),
            detail: ToolCallDetail::FileEdit {
                path: "src/lib.rs".into(),
                unified_diff: None,
            },
            allowed_decisions: vec!["allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match cmd_rx.try_recv().expect("auto allow_always 2") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_fa_2");
            assert_eq!(decision, "allow_always");
        }
        other => panic!("unexpected driver cmd: {other:?}"),
    }

    // 3. Explicit Deny rule MUST NEVER be bypassed by FullAccess fallback!
    orch.upsert_permission_rule(orbit_protocol::UpsertPermissionRuleInput {
        id: None,
        scope_kind: orbit_protocol::PermissionRuleScopeKind::Host,
        project_cwd: None,
        provider: None,
        tool_kind: orbit_protocol::PermissionRuleToolKind::Shell,
        pattern_kind: orbit_protocol::PermissionRulePatternKind::CommandPrefix,
        pattern: "rm -rf".into(),
        decision: orbit_protocol::PermissionRuleDecision::Deny,
        source: orbit_protocol::PermissionRuleSource::Manual,
        note: Some("Block rm -rf".into()),
    })
    .expect("upsert deny rule");

    orch.ingest_driver_event(
        "ag_fa",
        gen_fa,
        DriverEvent::PermissionRequest {
            request_id: "perm_fa_deny".into(),
            title: "Destructive command".into(),
            detail: ToolCallDetail::Shell {
                command: "rm -rf /tmp/foo".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match cmd_rx.try_recv().expect("auto deny") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_fa_deny");
            assert_eq!(decision, "deny");
        }
        other => panic!("unexpected driver cmd: {other:?}"),
    }

    // 4. Plan approval gate MUST NEVER be auto-approved even if agent is FullAccess!
    orch.ingest_driver_event(
        "ag_fa",
        gen_fa,
        DriverEvent::PermissionRequest {
            request_id: "perm_fa_plan".into(),
            title: "Review Plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["approve_and_build".into(), "dismiss".into()],
            plan_approval: Some(orbit_protocol::PlanApprovalPayload {
                plan_markdown: "# Plan\n- Step 1".into(),
                plan_title: Some("Plan".into()),
                plan_file_path: None,
                plan_file_backed: false,
                allowed_prompts: vec![],
                summary: None,
                source: None,
            }),
        },
    )
    .await;
    assert!(
        cmd_rx.try_recv().is_err(),
        "FullAccess fallback must never auto-approve plan_approval gates"
    );
    assert_eq!(orch.list_pending_permissions(Some("ag_fa")).await.len(), 1);

    // 5. Plan approval exit (`ApproveAndBuild`, target_mode: None) on a Plan-started session
    // restores account `orch_config.default_session_mode` (`FullAccess`) instead of Default.
    let (plan_cmd_tx, mut plan_cmd_rx) = mpsc::channel(8);
    let gen_plan = orch.bump_generation("ag_plan").await;
    let dummy_plan = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_plan".into(),
        LiveAgentEntry {
            generation: gen_plan,
            cmd_tx: plan_cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_plan.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.ingest_driver_event(
        "ag_plan",
        gen_plan,
        DriverEvent::PermissionRequest {
            request_id: "plan_exit_1".into(),
            title: "ExitPlanMode".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["approve_and_build".into(), "dismiss".into()],
            plan_approval: Some(orbit_protocol::PlanApprovalPayload {
                plan_markdown: "# Plan\n- Ship".into(),
                plan_title: Some("Plan".into()),
                plan_file_path: None,
                plan_file_backed: false,
                allowed_prompts: vec![],
                summary: None,
                source: None,
            }),
        },
    )
    .await;
    orch.resolve_plan_approval(
        "ag_plan",
        "plan_exit_1".into(),
        orbit_protocol::PlanApprovalAction::ApproveAndBuild,
        None,
        None,
        None,
    )
    .await
    .expect("resolve plan approval");

    match plan_cmd_rx.try_recv().expect("plan resolve cmd") {
        DriverCommand::ResolvePlanApproval { target_mode, .. } => {
            assert_eq!(target_mode, SessionMode::FullAccess);
        }
        other => panic!("unexpected plan cmd: {other:?}"),
    }
    let ag_plan_after = store.get_agent("ag_plan").expect("get").expect("exists");
    assert_eq!(ag_plan_after.mode, SessionMode::FullAccess);

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn full_access_transition_reconciles_ordinary_pending_and_preserves_protected_gates() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit-fa-transition-reconcile-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create ws");
    let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_rec".into(),
            title: "Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    store
        .upsert_agent(
            &AgentSummary {
                agent_id: "ag_rec".into(),
                workspace_id: "ws_rec".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "ag_rec".into(),
                provider: ProviderKind::OpenCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::AwaitingPermission {
                    turn_id: "t1".into(),
                    request_id: "perm_ok".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::Permission,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            },
            None,
        )
        .expect("upsert agent");

    // Add an explicit Deny rule that MUST NOT be auto-approved during FullAccess transition.
    orch.upsert_permission_rule(orbit_protocol::UpsertPermissionRuleInput {
        id: None,
        scope_kind: orbit_protocol::PermissionRuleScopeKind::Host,
        project_cwd: None,
        provider: None,
        tool_kind: orbit_protocol::PermissionRuleToolKind::Shell,
        pattern_kind: orbit_protocol::PermissionRulePatternKind::CommandPrefix,
        pattern: "rm -rf".into(),
        decision: orbit_protocol::PermissionRuleDecision::Deny,
        source: orbit_protocol::PermissionRuleSource::Manual,
        note: Some("Block rm -rf".into()),
    })
    .expect("upsert deny rule");

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let gen_rec = orch.bump_generation("ag_rec").await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_rec".into(),
        LiveAgentEntry {
            generation: gen_rec,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Background responder that confirms both SetMode and ResolvePermission receipts cleanly.
    let resolved_cmds = Arc::new(std::sync::Mutex::new(Vec::<(String, String)>::new()));
    let resolved_cmds_bg = Arc::clone(&resolved_cmds);
    let driver_task = tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                DriverCommand::SetMode { ack: Some(tx), .. } => {
                    tx.send(orbit_providers::driver::ControlCommandOutcome::applied_local_only());
                }
                DriverCommand::ResolvePermission {
                    request_id,
                    decision,
                    delivery_receipt,
                } => {
                    resolved_cmds_bg
                        .lock()
                        .expect("lock")
                        .push((request_id, decision));
                    if let Some(r) = delivery_receipt {
                        r.confirm_ok();
                    }
                }
                _ => {}
            }
        }
    });

    let mut pending = orch.pending_permissions.write().await;
    // 1. Ordinary pending permission -> MUST be auto-resolved once with "allow".
    pending.insert(
        ("ag_rec".into(), "perm_ok".into()),
        orbit_protocol::PendingPermissionSummary {
            agent_id: "ag_rec".into(),
            agent_title: "ag_rec".into(),
            workspace_id: "ws_rec".into(),
            request_id: "perm_ok".into(),
            title: "Run cargo test".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
            created_at: now,
        },
    );
    // 2. Human-only pending permission -> MUST remain pending.
    pending.insert(
        ("ag_rec".into(), "perm_human".into()),
        orbit_protocol::PendingPermissionSummary {
            agent_id: "ag_rec".into(),
            agent_title: "ag_rec".into(),
            workspace_id: "ws_rec".into(),
            request_id: "perm_human".into(),
            title: "Chained shell".into(),
            detail: ToolCallDetail::Shell {
                command: "git status && git diff".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: true,
            router_recommendation: None,
            created_at: now,
        },
    );
    // 3. Plan approval gate -> MUST remain pending.
    pending.insert(
        ("ag_rec".into(), "perm_plan".into()),
        orbit_protocol::PendingPermissionSummary {
            agent_id: "ag_rec".into(),
            agent_title: "ag_rec".into(),
            workspace_id: "ws_rec".into(),
            request_id: "perm_plan".into(),
            title: "ExitPlanMode".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: "{}".into(),
            },
            allowed_decisions: vec!["approve_and_build".into(), "dismiss".into()],
            guardian_assessment: None,
            plan_approval: Some(orbit_protocol::PlanApprovalPayload {
                plan_markdown: "# Plan".into(),
                plan_title: Some("Plan".into()),
                plan_file_path: None,
                plan_file_backed: false,
                allowed_prompts: vec![],
                summary: None,
                source: None,
            }),
            human_only: true,
            router_recommendation: None,
            created_at: now,
        },
    );
    // 4. Explicit Deny-rule matched command -> MUST remain pending (never auto-allowed).
    pending.insert(
        ("ag_rec".into(), "perm_deny_rule".into()),
        orbit_protocol::PendingPermissionSummary {
            agent_id: "ag_rec".into(),
            agent_title: "ag_rec".into(),
            workspace_id: "ws_rec".into(),
            request_id: "perm_deny_rule".into(),
            title: "Destructive".into(),
            detail: ToolCallDetail::Shell {
                command: "rm -rf /tmp/foo".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            guardian_assessment: None,
            plan_approval: None,
            human_only: false,
            router_recommendation: None,
            created_at: now,
        },
    );
    drop(pending);

    orch.set_session_mode("ag_rec", SessionMode::FullAccess)
        .await
        .expect("set FullAccess");

    let dispatched = resolved_cmds.lock().expect("lock").clone();
    assert_eq!(
        dispatched,
        vec![("perm_ok".to_string(), "allow".to_string())]
    );

    let remaining_ids: Vec<String> = orch
        .list_pending_permissions(Some("ag_rec"))
        .await
        .into_iter()
        .map(|p| p.request_id)
        .collect();
    assert!(!remaining_ids.contains(&"perm_ok".to_string()));
    assert!(remaining_ids.contains(&"perm_human".to_string()));
    assert!(remaining_ids.contains(&"perm_plan".to_string()));
    assert!(remaining_ids.contains(&"perm_deny_rule".to_string()));

    driver_task.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn delivered_plan_journal_survives_transient_pre_sweep_failure_and_replays_followup_once() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit_plan_sweep_rec_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&home_dir).expect("mkdir home");
    let db_path = home_dir.join("orbit.db");
    let store = Arc::new(orbit_store::OrbitStore::open(&db_path).expect("open store"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_test".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        crate::hooks::HooksEngine::new(home_dir.clone()),
    )
    .await;
    let now = Utc::now();

    store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_plan_rec".into(),
            title: "Plan Rec".into(),
            cwd: home_dir.to_string_lossy().to_string(),
            source_cwd: None,
            is_worktree: false,
            git_branch: None,
            base_ref: None,
            parent_workspace_id: None,
            updated_at: now,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let agent = orbit_protocol::AgentSummary {
        agent_id: "ag_plan_rec".into(),
        workspace_id: "ws_plan_rec".into(),
        cwd: home_dir.to_string_lossy().to_string(),
        title: "Codex Plan".into(),
        provider: ProviderKind::Acp,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Plan,
        status: AgentStatus::AwaitingPermission {
            request_id: "cplan_sweep_1".into(),
            turn_id: "t1".into(),
        },
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::Permission,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: Some("nonexistent_test_acp_binary".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    store.upsert_agent(&agent, None).expect("upsert agent");

    let plan_payload = orbit_protocol::PlanApprovalPayload {
        plan_markdown: "# Plan\n1. Build feature".into(),
        plan_title: Some("Plan".into()),
        plan_file_path: None,
        summary: None,
        plan_file_backed: false,
        allowed_prompts: Vec::new(),
        source: Some("codex_plan".into()),
    };
    let pending_summary = orbit_protocol::PendingPermissionSummary {
        agent_id: "ag_plan_rec".into(),
        agent_title: "Codex Plan".into(),
        workspace_id: "ws_plan_rec".into(),
        request_id: "cplan_sweep_1".into(),
        title: "Plan Approval".into(),
        detail: ToolCallDetail::Generic {
            tool_name: "ExitPlanMode".into(),
            arguments_json: "{}".into(),
        },
        allowed_decisions: vec!["allow".into(), "deny".into()],
        guardian_assessment: None,
        plan_approval: Some(plan_payload.clone()),
        human_only: true,
        router_recommendation: None,
        created_at: now,
    };

    store
        .append_timeline_event(
            "ag_plan_rec",
            1,
            Some("t1"),
            TimelinePayload::PermissionRequest {
                request_id: "cplan_sweep_1".into(),
                title: "Plan Approval".into(),
                detail: pending_summary.detail.clone(),
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: Some(plan_payload),
            },
        )
        .expect("append perm req");

    let delivered_rec = DeliveredPlanApprovalRecord {
        agent_id: "ag_plan_rec".into(),
        request_id: "cplan_sweep_1".into(),
        provider: ProviderKind::Acp,
        pending: pending_summary,
        action: orbit_protocol::PlanApprovalAction::ApproveAndBuild,
        effective_target_mode: SessionMode::FullAccess,
        effective_edited: None,
        feedback: None,
        driver_is_live: true,
        state: "delivered".into(),
        followup_message_id: "plan_followup_cplan_sweep_1".into(),
    };
    orch.write_plan_approval_journal(&delivered_rec)
        .expect("write delivered plan journal");

    // Fail ONLY the pre-sweep SQLite commit, simulating a transient DB error right before
    // orphan cleanup runs on an agent whose shim has exited.
    orch.fail_pre_sweep_plan_flush_once
        .store(true, Ordering::Release);
    let _ = orch.reattach_or_recover_agents().await;

    // Wait briefly for the startup background replay task (which will commit SQLite to
    // `approved` + `FullAccess`, then fail to spawn the nonexistent test binary so the
    // journal remains durable as `sqlite_committed` for the follow-up).
    for _ in 0..50 {
        if store
            .get_resolved_permission_decision("ag_plan_rec", "cplan_sweep_1")
            .expect("query decision")
            .is_some()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(
        store
            .get_resolved_permission_decision("ag_plan_rec", "cplan_sweep_1")
            .expect("query decision")
            .as_deref(),
        Some(orbit_protocol::PlanApprovalAction::ApproveAndBuild.as_decision_str()),
        "orphan cleanup must NEVER cancel a provider-confirmed plan approval"
    );
    assert_eq!(
        store
            .get_agent("ag_plan_rec")
            .expect("get agent")
            .expect("agent exists")
            .mode,
        SessionMode::FullAccess
    );

    // Attach a stub live driver that acknowledges `SendPrompt` receipts cleanly, then replay
    // twice to confirm the follow-up is sent exactly once and the journal is cleaned up.
    let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(8);
    let followups_rec = Arc::new(std::sync::Mutex::new(Vec::<Option<String>>::new()));
    let followups_bg = Arc::clone(&followups_rec);
    let stub_driver = tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            if let DriverCommand::SendPrompt { ref message_id, .. } = cmd {
                followups_bg.lock().expect("lock").push(message_id.clone());
                cmd.acknowledge_delivery();
            }
        }
    });
    let gen_live = orch.bump_generation("ag_plan_rec").await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_plan_rec".into(),
        LiveAgentEntry {
            generation: gen_live,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    // Wait until any in-flight startup replay task settles, then invoke replay twice.
    for _ in 0..50 {
        if !orch
            .in_flight_plan_approvals
            .read()
            .await
            .contains_key(&("ag_plan_rec".into(), "cplan_sweep_1".into()))
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    orch.replay_plan_approval_journals(Some("ag_plan_rec"))
        .await;
    orch.replay_plan_approval_journals(Some("ag_plan_rec"))
        .await;

    let followups = followups_rec.lock().expect("lock").clone();
    assert_eq!(
        followups,
        vec![Some("plan_followup_cplan_sweep_1".to_string())],
        "approved build follow-up must be delivered exactly once"
    );
    assert!(
        orch.load_plan_approval_journal_entry("ag_plan_rec", "cplan_sweep_1")
            .is_none(),
        "durable plan approval journal must be removed after both SQLite commit and follow-up succeed"
    );

    stub_driver.abort();
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn build_handoff_context_retains_tail_tools_and_chronological_budget() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_handoff_tail_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let store = OrbitStore::open(dir.join("orbit.db")).expect("open store");
    let cwd_str = dir.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_handoff_tail", &cwd_str);
    let mut ag = make_settlement_test_agent(
        "ag_handoff_1000",
        "ws_handoff_tail",
        &cwd_str,
        AgentStatus::Idle,
        None,
    );
    ag.provider = ProviderKind::Codex;
    store.upsert_agent(&ag, None).expect("upsert");

    // 1,000 turns * 3 events = 3,000 events (> 2,000 window).
    for i in 0..1000u32 {
        let tid = format!("t_{i}");
        store
            .append_timeline_event(
                &ag.agent_id,
                1,
                Some(&tid),
                TimelinePayload::UserPrompt {
                    message_id: format!("m_{i}"),
                    text: format!("U{i:05} {}", "x".repeat(40)),
                    badges: Vec::new(),
                },
            )
            .expect("user");
        store
            .append_timeline_event(
                &ag.agent_id,
                1,
                Some(&tid),
                TimelinePayload::ToolCall {
                    call_id: format!("c_{i}"),
                    status: orbit_protocol::ToolCallStatus::Completed,
                    detail: orbit_protocol::ToolCallDetail::FileEdit {
                        path: format!("src/file_{i}.rs"),
                        unified_diff: None,
                    },
                    background_task: None,
                },
            )
            .expect("tool");
        store
            .append_timeline_event(
                &ag.agent_id,
                1,
                Some(&tid),
                TimelinePayload::AssistantMessage {
                    item_id: format!("a_{i}"),
                    text: format!("A{i:05} {}", "y".repeat(600)),
                    streaming: false,
                },
            )
            .expect("assistant");
    }

    let ctx = AgentOrchestrator::build_handoff_context_from_store(&store, &ag.agent_id)
        .expect("handoff context");
    assert!(ctx.chars().count() <= 65_536);
    assert!(ctx.contains("U00999"), "latest user prompt missing: {ctx}");
    assert!(ctx.contains("A00999"), "latest assistant missing");
    assert!(ctx.contains("src/file_999.rs"), "latest tool call missing");
    assert!(ctx.contains("omitted"), "omission marker missing");
    assert!(
        !ctx.contains("U00000"),
        "oldest turn must be omitted before newest"
    );
    let pos_990 = ctx.find("U00990").expect("U00990");
    let pos_999 = ctx.find("U00999").expect("U00999");
    assert!(
        pos_990 < pos_999,
        "handoff must preserve chronological order"
    );

    // Second agent: 60 giant turns (3,000-char user + 900-char assistant) must stay <= 65,536
    // chars and chronological.
    let mut ag2 = make_settlement_test_agent(
        "ag_handoff_60_giant",
        "ws_handoff_tail",
        &cwd_str,
        AgentStatus::Idle,
        None,
    );
    ag2.provider = ProviderKind::ClaudeCode;
    store.upsert_agent(&ag2, None).expect("upsert2");
    for i in 0..60u32 {
        let tid = format!("tg_{i}");
        store
            .append_timeline_event(
                &ag2.agent_id,
                1,
                Some(&tid),
                TimelinePayload::UserPrompt {
                    message_id: format!("mg_{i}"),
                    text: format!("UG{i:03} {}", "u".repeat(3000)),
                    badges: Vec::new(),
                },
            )
            .expect("user2");
        store
            .append_timeline_event(
                &ag2.agent_id,
                1,
                Some(&tid),
                TimelinePayload::AssistantMessage {
                    item_id: format!("ag_{i}"),
                    text: format!("AG{i:03} {}", "a".repeat(900)),
                    streaming: false,
                },
            )
            .expect("assistant2");
    }
    let ctx2 = AgentOrchestrator::build_handoff_context_from_store(&store, &ag2.agent_id)
        .expect("handoff2");
    assert!(ctx2.chars().count() <= 65_536);
    assert!(ctx2.contains("UG059"), "latest giant prompt missing");
    assert!(
        ctx2.find("UG055").expect("UG055") < ctx2.find("UG059").expect("UG059"),
        "giant turn handoff must remain chronological"
    );

    // Third check: streaming partial assistant output is preserved with an explicit marker.
    store
        .append_timeline_event(
            &ag2.agent_id,
            1,
            Some("tg_partial"),
            TimelinePayload::AssistantMessage {
                item_id: "ag_partial".into(),
                text: "Partial streamed draft before switch".into(),
                streaming: true,
            },
        )
        .expect("partial assistant");
    let ctx3 = AgentOrchestrator::build_handoff_context_from_store(&store, &ag2.agent_id)
        .expect("handoff3");
    assert!(
        ctx3.contains(
            "Assistant (interrupted partial output): Partial streamed draft before switch"
        )
    );

    // Fourth check: finalized partial output immediately before an interrupted-switch notice keeps
    // the `(interrupted partial output)` label even after `streaming` flips to `false`.
    store
        .append_timeline_event(
            &ag2.agent_id,
            1,
            Some("tg_fin_partial"),
            TimelinePayload::UserPrompt {
                message_id: "u_fp".into(),
                text: "Finish report".into(),
                badges: Vec::new(),
            },
        )
        .expect("user fp");
    store
        .append_timeline_event(
            &ag2.agent_id,
            1,
            Some("tg_fin_partial"),
            TimelinePayload::AssistantMessage {
                item_id: "a_fp".into(),
                text: "Half-finished report".into(),
                streaming: false,
            },
        )
        .expect("assistant fp");
    store
        .append_timeline_event(
            &ag2.agent_id,
            1,
            None,
            TimelinePayload::Notice {
                level: "info".into(),
                message:
                    "Interrupted current turn and switched to Codex · Backup (context restored)"
                        .into(),
            },
        )
        .expect("notice fp");
    let ctx4 = AgentOrchestrator::build_handoff_context_from_store(&store, &ag2.agent_id)
        .expect("handoff4");
    assert!(ctx4.contains("Assistant (interrupted partial output): Half-finished report"));

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn codex_child_orphaned_provider_subagent_settles_on_idle_and_parent_settles() {
    let (tmp, store, orch) = test_orchestrator("codex_orphan_psub").await;
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(50)));
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_csub", &cwd);

    let parent = make_settlement_test_agent(
        "ag_parent_csub",
        "ws_csub",
        &cwd,
        AgentStatus::Running {
            turn_id: "p1".into(),
        },
        None,
    );
    let mut child = make_settlement_test_agent(
        "ag_codex_child",
        "ws_csub",
        &cwd,
        AgentStatus::Running {
            turn_id: "c1".into(),
        },
        Some("ag_parent_csub"),
    );
    child.provider = ProviderKind::Codex;
    store.upsert_agent(&parent, None).expect("parent");
    store.upsert_agent(&child, None).expect("child");

    // Orphaned Codex collab provider subagent left in Running in SQLite.
    let now = Utc::now();
    store
        .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: "call_orphan_1".into(),
            parent_agent_id: "ag_codex_child".into(),
            parent_subagent_id: None,
            title: "Orphan Codex Collab".into(),
            subtitle: Some("Codex".into()),
            model: Some("gpt-5.4".into()),
            status: orbit_protocol::ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        })
        .expect("upsert orphan sub");

    let p_gen = orch.bump_generation("ag_parent_csub").await;
    orch.ingest_driver_event(
        "ag_parent_csub",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_parent_csub")
            .expect("get")
            .expect("some")
            .attention,
        AttentionState::None,
        "parent must defer finish while Codex child is running"
    );

    let mut rx = orch.broadcast_tx.subscribe();
    let c_gen = orch.bump_generation("ag_codex_child").await;
    orch.ingest_driver_event(
        "ag_codex_child",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    let subs = store
        .list_provider_subagents("ag_codex_child")
        .expect("list subs");
    assert_eq!(subs.len(), 1);
    assert_eq!(
        subs[0].status,
        orbit_protocol::ProviderSubagentStatus::Completed,
        "Codex transition to Idle must settle orphaned Running provider_subagents"
    );
    let child_after = store
        .get_agent("ag_codex_child")
        .expect("get child")
        .expect("child");
    assert!(
        !orch.cached_has_pending_async_work(&child_after),
        "Codex child must not retain has_pending_async_work after settling to Idle"
    );

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    let mut saw_settled = false;
    while tokio::time::Instant::now() < deadline {
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, DaemonBroadcast::SessionSettled { ref agent_id, .. } if agent_id == "ag_parent_csub")
            {
                saw_settled = true;
            }
        }
        if saw_settled {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        saw_settled,
        "parent must emit SessionSettled once Codex child and its orphaned collab subagent settle"
    );
    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn managed_child_error_settles_provider_subagents_and_tracks_over_64_descendants() {
    let (tmp, store, orch) = test_orchestrator("over_64_subs").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_many", &cwd);

    let parent =
        make_settlement_test_agent("ag_parent_many", "ws_many", &cwd, AgentStatus::Idle, None);
    store.upsert_agent(&parent, None).expect("parent");

    // Create 70 settled children + 1 running child #71 (> old MAX_VISITED = 64).
    for idx in 0..70u32 {
        let done_child = make_settlement_test_agent(
            &format!("ag_done_{idx:03}"),
            "ws_many",
            &cwd,
            AgentStatus::Idle,
            Some("ag_parent_many"),
        );
        store.upsert_agent(&done_child, None).expect("done child");
    }
    let active_child = make_settlement_test_agent(
        "ag_active_071",
        "ws_many",
        &cwd,
        AgentStatus::Running {
            turn_id: "t71".into(),
        },
        Some("ag_parent_many"),
    );
    store
        .upsert_agent(&active_child, None)
        .expect("active child");
    let now = Utc::now();
    store
        .upsert_provider_subagent(&orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: "ps_err_1".into(),
            parent_agent_id: "ag_active_071".into(),
            parent_subagent_id: None,
            title: "Running child sub".into(),
            subtitle: None,
            model: None,
            status: orbit_protocol::ProviderSubagentStatus::Running,
            created_at: now,
            updated_at: now,
        })
        .expect("upsert ps");

    assert!(
        AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_parent_many",
            &AgentStatus::Idle
        )
        .active_managed_subagents,
        "parent with >64 children must still detect active descendant #71"
    );

    // Transition child #71 to Error -> orphaned provider subagent settles to Failed and parent clears.
    let c_gen = orch.bump_generation("ag_active_071").await;
    orch.ingest_driver_event(
        "ag_active_071",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Error {
            message: "boom".into(),
            recoverable: true,
        }),
    )
    .await;

    let subs = store
        .list_provider_subagents("ag_active_071")
        .expect("subs");
    assert_eq!(
        subs[0].status,
        orbit_protocol::ProviderSubagentStatus::Failed
    );
    assert!(
        !AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_parent_many",
            &AgentStatus::Idle
        )
        .any(),
        "parent must clear pending async work once child #71 transitions to Error"
    );
    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn sibling_peer_finish_subscription_does_not_mark_idle_caller_working_while_owned_subagent_does()
 {
    let (tmp, store, orch) = test_orchestrator("peer_vs_owned_sub").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_peer", &cwd);
    let now = Utc::now();

    let peer_a = make_settlement_test_agent("ag_peer_a", "ws_peer", &cwd, AgentStatus::Idle, None);
    let peer_b = make_settlement_test_agent(
        "ag_peer_b",
        "ws_peer",
        &cwd,
        AgentStatus::Running {
            turn_id: "tb_1".into(),
        },
        None,
    );
    let mut hidden_sub = make_settlement_test_agent(
        "ag_hidden_sub",
        "ws_peer",
        &cwd,
        AgentStatus::Running {
            turn_id: "ts_1".into(),
        },
        Some("ag_peer_a"),
    );
    hidden_sub
        .labels
        .insert("orbit.session_tier".into(), "subagent".into());
    let mut router =
        make_settlement_test_agent("ag_router", "ws_peer", &cwd, AgentStatus::Idle, None);
    router
        .labels
        .insert("orbit.role".into(), "personal_router".into());
    let mut routed_conv = make_settlement_test_agent(
        "ag_routed_conv",
        "ws_peer",
        &cwd,
        AgentStatus::Running {
            turn_id: "tr_1".into(),
        },
        None,
    );
    routed_conv
        .labels
        .insert("orbit.routed_by_agent".into(), "ag_router".into());

    store.upsert_agent(&peer_a, None).expect("peer a");
    store.upsert_agent(&peer_b, None).expect("peer b");
    store.upsert_agent(&router, None).expect("router");
    store.upsert_agent(&routed_conv, None).expect("routed");

    // 1. Sibling peer subscription (`message_peer(notify_on_finish=true)` with `require_parent_owner=false`)
    //    on an independent top-level Conversation MUST NOT mark idle `peer_a` as working.
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_peer_ab".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_peer_b".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert peer sub");
    let work_a = AgentOrchestrator::compute_pending_async_work_in_store(
        &store,
        "ag_peer_a",
        &AgentStatus::Idle,
    );
    assert!(
        !work_a.pending_finish_subscriptions && !work_a.any(),
        "idle conversation watching a sibling top-level peer must not report pending_finish_subscriptions: {work_a:?}"
    );
    let enriched = orch
        .enrich_agent_summaries_async_work(vec![peer_a.clone()])
        .await;
    assert!(
        !enriched[0].has_pending_async_work,
        "enriched ListAgents summary must report has_pending_async_work=false for sibling peer watch"
    );

    // 2. Self-subscription or subscription to dead/missing target must never mark pending.
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_self".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_peer_a".into(),
            target_host_id: None,
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert self sub");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_missing".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_does_not_exist".into(),
            target_host_id: None,
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert missing sub");
    assert!(
        !AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_peer_a",
            &AgentStatus::Idle
        )
        .any(),
        "self or missing target subscriptions must never keep caller pending"
    );

    // 3. Owned hidden subagent subscription DOES mark parent pending.
    store.upsert_agent(&hidden_sub, None).expect("hidden sub");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_owned_sub".into(),
            caller_agent_id: "ag_peer_a".into(),
            child_agent_id: "ag_hidden_sub".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert owned sub");
    let work_with_sub = AgentOrchestrator::compute_pending_async_work_in_store(
        &store,
        "ag_peer_a",
        &AgentStatus::Idle,
    );
    assert!(
        work_with_sub.pending_finish_subscriptions && work_with_sub.active_managed_subagents,
        "owned hidden subagent must report pending async work"
    );

    // 4. PersonalRouter routed conversation (`require_parent_owner=true`) DOES mark router pending.
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_router".into(),
            caller_agent_id: "ag_router".into(),
            child_agent_id: "ag_routed_conv".into(),
            target_host_id: None,
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert router sub");
    assert!(
        AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_router",
            &AgentStatus::Idle
        )
        .pending_finish_subscriptions,
        "require_parent_owner=true subscription must retain pending async work"
    );

    // 5. Remote host subscription (`target_host_id = Some(...)`) DOES mark caller pending.
    let remote_caller =
        make_settlement_test_agent("ag_remote_caller", "ws_peer", &cwd, AgentStatus::Idle, None);
    store
        .upsert_agent(&remote_caller, None)
        .expect("remote caller");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_remote".into(),
            caller_agent_id: "ag_remote_caller".into(),
            child_agent_id: "ag_remote_worker".into(),
            target_host_id: Some("host_other".into()),
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("insert remote sub");
    assert!(
        AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_remote_caller",
            &AgentStatus::Idle
        )
        .pending_finish_subscriptions,
        "remote host finish subscription must keep caller pending until settled"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn cyclic_finish_subscriptions_break_cleanly_while_acyclic_chains_stay_pending() {
    let (tmp, store, _orch) = test_orchestrator("cycle_vs_dag").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_cyc", &cwd);
    let now = Utc::now();

    let make_sub = |id: &str, status: AgentStatus, parent: Option<&str>| {
        let mut ag = make_settlement_test_agent(id, "ws_cyc", &cwd, status, parent);
        ag.labels
            .insert("orbit.session_tier".into(), "subagent".into());
        ag
    };

    // 1. 2-node all-Idle cycle: s1 <-> s2
    store
        .upsert_agent(&make_sub("ag_s1", AgentStatus::Idle, None), None)
        .expect("s1");
    store
        .upsert_agent(&make_sub("ag_s2", AgentStatus::Idle, None), None)
        .expect("s2");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_12".into(),
            caller_agent_id: "ag_s1".into(),
            child_agent_id: "ag_s2".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("fs_12");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_21".into(),
            caller_agent_id: "ag_s2".into(),
            child_agent_id: "ag_s1".into(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("fs_21");
    assert!(
        !AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
            &store,
            "ag_s2",
            &AgentStatus::Idle,
            None,
            Some("ag_s1"),
            None,
        ),
        "2-node mutual cycle must not report pending work when excluding caller"
    );
    assert!(
        !AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_s1",
            &AgentStatus::Idle
        )
        .any(),
        "pure all-Idle 2-node cycle must not report pending async work"
    );

    // 2. 3-node all-Idle cycle + tadpole: p -> a -> b -> c -> a
    store
        .upsert_agent(&make_sub("ag_tp", AgentStatus::Idle, None), None)
        .expect("tp");
    store
        .upsert_agent(&make_sub("ag_ca", AgentStatus::Idle, None), None)
        .expect("ca");
    store
        .upsert_agent(&make_sub("ag_cb", AgentStatus::Idle, None), None)
        .expect("cb");
    store
        .upsert_agent(&make_sub("ag_cc", AgentStatus::Idle, None), None)
        .expect("cc");
    for (id, caller, child) in [
        ("fs_tp_a", "ag_tp", "ag_ca"),
        ("fs_a_b", "ag_ca", "ag_cb"),
        ("fs_b_c", "ag_cb", "ag_cc"),
        ("fs_c_a", "ag_cc", "ag_ca"),
    ] {
        store
            .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
                id: id.into(),
                caller_agent_id: caller.into(),
                child_agent_id: child.into(),
                target_host_id: None,
                require_parent_owner: false,
                delivered_perm_ids: Vec::new(),
                created_at: now,
                min_settled_seq: None,
            })
            .expect("insert cycle edge");
    }
    assert!(
        !AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
            &store,
            "ag_ca",
            &AgentStatus::Idle,
            None,
            Some("ag_tp"),
            None,
        ),
        "3-node cycle reachable from caller must break cleanly without deadlocking"
    );
    assert!(
        !AgentOrchestrator::compute_pending_async_work_in_store(
            &store,
            "ag_tp",
            &AgentStatus::Idle
        )
        .any(),
        "tadpole graph ending in pure Idle cycle must not stay stuck pending"
    );

    // 3. Acyclic 3-node DAG: root (Idle) -> mid (Idle) -> leaf (Running) MUST stay pending.
    store
        .upsert_agent(
            &make_settlement_test_agent("ag_dag_root", "ws_cyc", &cwd, AgentStatus::Idle, None),
            None,
        )
        .expect("root");
    store
        .upsert_agent(
            &make_sub("ag_dag_mid", AgentStatus::Idle, Some("ag_dag_root")),
            None,
        )
        .expect("mid");
    store
        .upsert_agent(
            &make_sub(
                "ag_dag_leaf",
                AgentStatus::Running {
                    turn_id: "tl".into(),
                },
                Some("ag_dag_mid"),
            ),
            None,
        )
        .expect("leaf");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_dag_rm".into(),
            caller_agent_id: "ag_dag_root".into(),
            child_agent_id: "ag_dag_mid".into(),
            target_host_id: None,
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("dag rm");
    store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_dag_ml".into(),
            caller_agent_id: "ag_dag_mid".into(),
            child_agent_id: "ag_dag_leaf".into(),
            target_host_id: None,
            require_parent_owner: true,
            delivered_perm_ids: Vec::new(),
            created_at: now,
            min_settled_seq: None,
        })
        .expect("dag ml");
    assert!(
        AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
            &store,
            "ag_dag_mid",
            &AgentStatus::Idle,
            None,
            Some("ag_dag_root"),
            None,
        ),
        "acyclic DAG with running grandchild must stay pending"
    );

    // 4. Acyclic leaf transition handoff: leaf becomes Idle (0 subs) -> mid STILL holds off
    //    root briefly until `fs_dag_ml` is delivered and deleted!
    store
        .upsert_agent(
            &make_sub("ag_dag_leaf", AgentStatus::Idle, Some("ag_dag_mid")),
            None,
        )
        .expect("leaf idle");
    assert!(
        AgentOrchestrator::agent_has_non_cyclic_pending_async_work_excluding(
            &store,
            "ag_dag_mid",
            &AgentStatus::Idle,
            None,
            Some("ag_dag_root"),
            None,
        ),
        "acyclic owned leaf waiting on finish delivery must stay pending until subscription deletes"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn structured_waiting_on_counts_timers_subagents_and_excludes_handoff_grace() {
    let (tmp, store, orch) = test_orchestrator("waiting_ssot").await;
    orch.set_deferred_settlement_grace_for_tests(Some(Duration::from_millis(120)));
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_wait", &cwd);

    let parent = make_settlement_test_agent(
        "ag_wait_parent",
        "ws_wait",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_p1".into(),
        },
        None,
    );
    let child = make_settlement_test_agent(
        "ag_wait_child",
        "ws_wait",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_c1".into(),
        },
        Some("ag_wait_parent"),
    );
    store.upsert_agent(&parent, None).expect("parent");
    store.upsert_agent(&child, None).expect("child");

    // Arm a conditional timer on parent as well -> 1 subagent + 1 timer simultaneously.
    let now_ms = chrono::Utc::now().timestamp_millis().max(0) as u64;
    store
        .insert_conditional_timer(&orbit_protocol::ConditionalTimerRecord {
            timer_id: "tmr_wait_1".into(),
            agent_id: "ag_wait_parent".into(),
            workspace_id: "ws_wait".into(),
            prompt: "check".into(),
            condition: orbit_protocol::TimerCondition::Never,
            fire_at_ms: now_ms + 600_000,
            duration_seconds: 600,
            state: orbit_protocol::ConditionalTimerState::Armed,
            created_at_ms: now_ms,
            resolved_at_ms: None,
            resolved_reason: None,
        })
        .expect("timer");

    let p_gen = orch.bump_generation("ag_wait_parent").await;
    let c_gen = orch.bump_generation("ag_wait_child").await;

    // Parent finishes foreground turn while both child & timer are active.
    orch.ingest_driver_event(
        "ag_wait_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let p1 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    let enriched1 = orch.enrich_agent_summaries_async_work(vec![p1]).await;
    assert!(enriched1[0].has_pending_async_work);
    assert_eq!(
        enriched1[0].waiting_on,
        Some(orbit_protocol::AgentWaitingSummary {
            timers: 1,
            subagents: 1,
            background_tasks: 0,
            goals: 0,
        }),
        "waiting_on must accurately report both 1 timer and 1 running subagent"
    );

    // Cancel the timer -> only 1 subagent remains.
    store
        .transition_conditional_timer(
            "tmr_wait_1",
            orbit_protocol::ConditionalTimerState::Armed,
            orbit_protocol::ConditionalTimerState::CanceledManual,
            now_ms + 1,
            Some("canceled"),
        )
        .expect("cancel timer");
    orch.on_async_dependency_settled("ag_wait_parent").await;
    let p2 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    let enriched2 = orch.enrich_agent_summaries_async_work(vec![p2]).await;
    assert_eq!(
        enriched2[0].waiting_on,
        Some(orbit_protocol::AgentWaitingSummary {
            timers: 0,
            subagents: 1,
            background_tasks: 0,
            goals: 0,
        })
    );

    // Child finishes -> parent enters 120ms notification grace window:
    // `has_pending_async_work` stays true for handoff continuity, while `waiting_on` MUST
    // IMMEDIATELY clear to `None` (never polluted by grace window!).
    orch.ingest_driver_event(
        "ag_wait_child",
        c_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let p3 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    assert!(orch.cached_has_pending_async_work(&p3));
    assert_eq!(
        orch.cached_waiting_on(&p3),
        None,
        "waiting_on MUST clear immediately during notification grace window"
    );
    let enriched3 = orch.enrich_agent_summaries_async_work(vec![p3]).await;
    assert!(enriched3[0].has_pending_async_work);
    assert_eq!(enriched3[0].waiting_on, None);

    // After grace expires -> fully settled Idle with both flags cleared.
    tokio::time::sleep(Duration::from_millis(220)).await;
    let p4 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    assert_eq!(p4.attention, AttentionState::Finished);
    assert!(!orch.cached_has_pending_async_work(&p4));
    assert_eq!(orch.cached_waiting_on(&p4), None);

    // Mixed provider background tasks (2 timers + 1 regular bg task):
    // (1) While still `Running`, `has_pending_async_work` and `waiting_on` MUST agree across
    //     both `enrich_agent_summaries_async_work` and `refresh_agent_async_work_flag` (P1-4).
    // (2) When transitioning to `AutonomousWakeup { source: "waiting:3 background tasks" }`,
    //     total must NOT double-count timers into background_tasks (timers=2, bg=1, NOT 5) (P1-5).
    orch.ingest_driver_event(
        "ag_wait_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t_mix".into(),
        }),
    )
    .await;
    for (cid, tool, bg_label) in [
        ("call_tmr_1", "schedule", "timer: 10m"),
        ("call_tmr_2", "schedule", "timer: 20m"),
        ("call_bg_1", "run_command", "background command"),
    ] {
        store
            .append_timeline_event_deduped_with_shim_source(
                "ag_wait_parent",
                1,
                Some("t_mix"),
                TimelinePayload::ToolCall {
                    call_id: cid.into(),
                    status: orbit_protocol::ToolCallStatus::Running,
                    detail: orbit_protocol::ToolCallDetail::Generic {
                        tool_name: tool.into(),
                        arguments_json: "{}".into(),
                    },
                    background_task: Some(orbit_protocol::BackgroundTaskInfo {
                        task_id: None,
                        label: Some(bg_label.into()),
                        log_path: None,
                    }),
                },
                0,
                "",
            )
            .expect("append bg tool");
    }
    orch.refresh_agent_async_work_flag("ag_wait_parent").await;
    let p5 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    assert!(
        orch.cached_has_pending_async_work(&p5),
        "open provider_bg_tasks while Running must set has_pending_async_work=true"
    );
    let enriched5 = orch.enrich_agent_summaries_async_work(vec![p5]).await;
    assert!(enriched5[0].has_pending_async_work);
    assert_eq!(
        enriched5[0].waiting_on,
        Some(orbit_protocol::AgentWaitingSummary {
            timers: 2,
            subagents: 0,
            background_tasks: 1,
            goals: 0,
        })
    );

    orch.ingest_driver_event(
        "ag_wait_parent",
        p_gen,
        DriverEvent::StatusChanged(AgentStatus::Waiting {
            turn_id: Some("bg_mix".into()),
            waiting_on: orbit_protocol::AgentWaitingSummary {
                timers: 2,
                subagents: 0,
                background_tasks: 1,
                goals: 0,
            },
        }),
    )
    .await;
    let p6 = store
        .get_agent("ag_wait_parent")
        .expect("get")
        .expect("some");
    let enriched6 = orch.enrich_agent_summaries_async_work(vec![p6]).await;
    assert!(enriched6[0].has_pending_async_work);
    assert_eq!(
        enriched6[0].waiting_on,
        Some(orbit_protocol::AgentWaitingSummary {
            timers: 2,
            subagents: 0,
            background_tasks: 1,
            goals: 0,
        }),
        "mixed waiting:3 background tasks with 2 timers + 1 bg task must NOT double-count"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn subagent_max_duration_watchdog_disarms_after_initial_turn_settles() {
    let (tmp, store, orch) = test_orchestrator("max_dur_disarm").await;
    let cwd = tmp.to_string_lossy().to_string();
    seed_settlement_workspace(&store, "ws_md", &cwd);

    // Worker 1 finishes Turn 1 quickly (Idle) and starts Turn 2 on the SAME launch generation:
    // Turn 1's watchdog MUST have disarmed at Idle and MUST NOT kill Turn 2.
    let mut w1 = make_settlement_test_agent(
        "ag_md_reuse",
        "ws_md",
        &cwd,
        AgentStatus::Initializing,
        None,
    );
    store.upsert_agent(&w1, None).expect("upsert w1");
    let g1 = orch.bump_generation("ag_md_reuse").await;
    let mut rx1 = orch.broadcast_tx.subscribe();
    let orch_wd1 = Arc::clone(&orch);
    let wd1 = tokio::spawn(async move {
        orch_wd1
            .run_subagent_max_duration_watchdog(
                "ag_md_reuse",
                g1,
                Duration::from_millis(120),
                120,
                &mut rx1,
            )
            .await;
    });

    // Boot Idle -> Turn 1 Running -> Turn 1 Idle (disarms watchdog!)
    for status in [
        AgentStatus::Idle,
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
        AgentStatus::Idle,
    ] {
        w1.status = status;
        store.upsert_agent(&w1, None).expect("update w1");
        let _ = orch
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(w1.clone()));
    }
    tokio::time::timeout(Duration::from_secs(1), wd1)
        .await
        .expect("watchdog must disarm immediately once Turn 1 settles to Idle")
        .expect("wd1 join");

    // Turn 2 runs past the original 120ms budget on the same generation and stays Running.
    w1.status = AgentStatus::Running {
        turn_id: "t2".into(),
    };
    store.upsert_agent(&w1, None).expect("start t2");
    let _ = orch
        .broadcast_tx
        .send(DaemonBroadcast::AgentUpdated(w1.clone()));
    tokio::time::sleep(Duration::from_millis(180)).await;
    let w1_now = store
        .get_agent("ag_md_reuse")
        .expect("get w1")
        .expect("some");
    assert!(
        matches!(w1_now.status, AgentStatus::Running { ref turn_id } if turn_id == "t2"),
        "Turn 2 on reused driver must not be killed by Turn 1's disarmed watchdog: {:?}",
        w1_now.status
    );

    // Worker 2 stays stuck Running in Turn 1 past its 80ms budget: watchdog MUST mark Error.
    let w2 = make_settlement_test_agent(
        "ag_md_stuck",
        "ws_md",
        &cwd,
        AgentStatus::Running {
            turn_id: "t_stuck".into(),
        },
        None,
    );
    store.upsert_agent(&w2, None).expect("upsert w2");
    let g2 = orch.bump_generation("ag_md_stuck").await;
    let mut rx2 = orch.broadcast_tx.subscribe();
    orch.run_subagent_max_duration_watchdog(
        "ag_md_stuck",
        g2,
        Duration::from_millis(80),
        80,
        &mut rx2,
    )
    .await;
    let w2_now = store
        .get_agent("ag_md_stuck")
        .expect("get w2")
        .expect("some");
    assert!(
        matches!(
            w2_now.status,
            AgentStatus::Error { ref message, recoverable: true }
                if message == "Subagent timed out after 80s"
        ),
        "Turn 1 exceeding max_duration_secs must still time out cleanly: {:?}",
        w2_now.status
    );

    // Worker 3 pauses in AwaitingPermission past its 80ms budget: countdown MUST pause and NOT kill it!
    let mut w3 = make_settlement_test_agent(
        "ag_md_perm_pause",
        "ws_md",
        &cwd,
        AgentStatus::AwaitingPermission {
            turn_id: "t_perm".into(),
            request_id: "req_perm".into(),
        },
        None,
    );
    store.upsert_agent(&w3, None).expect("upsert w3");
    let g3 = orch.bump_generation("ag_md_perm_pause").await;
    let orch_wd3 = Arc::clone(&orch);
    let mut rx3 = orch.broadcast_tx.subscribe();
    let wd3 = tokio::spawn(async move {
        orch_wd3
            .run_subagent_max_duration_watchdog(
                "ag_md_perm_pause",
                g3,
                Duration::from_millis(80),
                80,
                &mut rx3,
            )
            .await;
    });
    tokio::time::sleep(Duration::from_millis(160)).await;
    let w3_during = store
        .get_agent("ag_md_perm_pause")
        .expect("get w3")
        .expect("some");
    assert!(
        matches!(w3_during.status, AgentStatus::AwaitingPermission { .. }),
        "AwaitingPermission must pause max_duration_secs countdown instead of killing worker: {:?}",
        w3_during.status
    );
    w3.status = AgentStatus::Idle;
    store.upsert_agent(&w3, None).expect("settle w3");
    let _ = orch.broadcast_tx.send(DaemonBroadcast::AgentUpdated(w3));
    tokio::time::timeout(Duration::from_secs(1), wd3)
        .await
        .expect("wd3 must disarm cleanly once permission resolves and worker finishes")
        .expect("wd3 join");

    let _ = std::fs::remove_dir_all(&tmp);
}
