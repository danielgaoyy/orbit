use super::*;

/// End-to-end real-shim + deterministic ACP peer regression covering all Round 27 findings
/// (`R27-01`, `R27-02`, `R27-03`, paired with `R27-04` covered in `orbit-providers`):
/// - `R27-01a`: 513 chunks buffered while `Unknown` (256-frame shim ring wraps to `262..=517`,
///   SQLite cursor stays `4`) -> abrupt daemon drop simulating OS exit -> cold reattach in a
///   fresh orchestrator streams the deterministic cross-process journal + live ring without
///   duplication -> full **4,104/4,104** byte D reply (`part001|`..`part513|`), 1/1/1 receipts
///   on the same PID, and **0** leftover `pending_attr_*.jsonl` files.
/// - `R27-01b`: Deleting the attribution journal before cold reattach simulates an
///   irrecoverable frame gap (`5..=261`) -> `[reattach_frame_gap_detected]` warning `Notice`
///   is persisted and D's truncated reply is NEVER finalized as `streaming = false`.
/// - `R27-02`: 513 chunks drained by the 250 ms timer while D's end RPC is still held MUST NOT
///   mark the still-live provider `Closed` -> subsequent `live-tail` + end RPC on the SAME ACP
///   PID produces ONE continuous finalized D message (**4,113/4,113** bytes), 0 leftover files.
/// - `R27-03a/b/c`: Peer emits Frame 5 (`DDD-final`) + Frame 6 (matching D end RPC) and exits
///   cleanly with code 0 while `Unknown`:
///   - (3a) With verified exit ledger intact (same manager & reopened manager, proxy socket
///     still listening), retrying D commits `UserPrompt(D)` -> `Assistant("DDD-final",
///     streaming=false)` locally via read-only offline replay with **0** duplicate sends,
///     `cursor == 6`, and **0** leftover journal/exit-ledger files;
///   - (3b) With exit ledger missing (genuinely ambiguous), retrying D returns explicit `Err`
///     with **0** duplicate sends while preserving `'prepared'` and the journal on disk;
///   - (3c) Replacing the dead backend with a fresh physical shim `S2` under
///     `reattach_existing_shim = true` immediately mints a new generation + instance so `S2`'s
///     empty ledger NEVER cancels `D`'s `'prepared'` row and NEVER receives `PROMPT_D`.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r27_01_02_03_cross_process_journal_replay_eof_and_exit_recovery() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r27_{short}"));
    let work_dir = home_dir.join("w");
    let db_path = home_dir.join("orbit.db");
    std::fs::create_dir_all(&work_dir).expect("mkdir");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r27_peer".into(),
            name: "R27 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R27-01/02/03".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r27");

    let peer_script = home_dir.join("r27_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")
pids_log = os.path.join(ctrl, "pids.log")
with open(pids_log, "a") as pf:
    pf.write(str(os.getpid()) + "\n")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def wait_while_paused():
    with open(os.path.join(ctrl, "paused_ready"), "w") as f:
        f.write("1")
    while not os.path.exists(os.path.join(ctrl, "unpause_stdin")):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        time.sleep(0.015)

def prompt_text_of(params):
    parts = []
    for item in params.get("prompt", []):
        if isinstance(item, dict) and item.get("type") == "text":
            parts.append(item.get("text", ""))
    return "".join(parts)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r27_sess_1"}})
    elif method == "session/prompt":
        txt = prompt_text_of(msg.get("params", {}))
        tag = txt.split("::", 1)[0]
        with open(prompts_log, "a") as lf:
            lf.write(tag + "\n")
        if tag == "PROMPT_A":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r27_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                wait_while_paused()
        elif tag == "PROMPT_D":
            chunks_file = os.path.join(ctrl, "d_chunk_count")
            if os.path.exists(chunks_file):
                cnt = int(open(chunks_file).read().strip())
                for i in range(1, cnt + 1):
                    send({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "r27_sess_1",
                            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{i:03d}|"}},
                        },
                    })
            else:
                send({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "r27_sess_1",
                        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "DDD-final"}},
                    },
                })
            if os.path.exists(os.path.join(ctrl, "hold_d_end")):
                with open(os.path.join(ctrl, "d_chunk_sent_holding_end"), "w") as hf:
                    hf.write("1")
                while not os.path.exists(os.path.join(ctrl, "release_d_end")):
                    if os.path.exists(os.path.join(ctrl, "exit_now")):
                        os._exit(0)
                    tail_flag = os.path.join(ctrl, "emit_live_tail")
                    if os.path.exists(tail_flag):
                        os.remove(tail_flag)
                        send({
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": {
                                "sessionId": "r27_sess_1",
                                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "live-tail"}},
                            },
                        })
                        with open(os.path.join(ctrl, "live_tail_emitted"), "w") as tf:
                            tf.write("1")
                    time.sleep(0.015)
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            with open(os.path.join(ctrl, "d_end_sent"), "w") as ef:
                ef.write("1")
            if os.path.exists(os.path.join(ctrl, "exit_after_d")):
                sys.stdout.flush()
                sys.exit(0)
        elif tag == "PROMPT_E":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r27_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r27_acp_peer.py");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r27".into(),
        title: "R27 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r27".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r27_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };

    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r27_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r27/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false)
                .await
                .expect("connect pad");
            for _ in 0..10 {
                c_pad
                    .write_stdin_line(filler.clone())
                    .await
                    .expect("write pad");
            }
            drop(c_pad);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };

    let spawn_unknown_proxy =
        |front: std::path::PathBuf,
         back: std::path::PathBuf,
         force_unknown: Arc<std::sync::atomic::AtomicBool>| {
            let _ = std::fs::remove_file(&front);
            let listener = UnixListener::bind(&front).expect("bind r27 proxy");
            tokio::spawn(async move {
                while let Ok((client_stream, _)) = listener.accept().await {
                    let back_p = back.clone();
                    let fu = Arc::clone(&force_unknown);
                    tokio::spawn(async move {
                        let Ok(server_stream) = UnixStream::connect(&back_p).await else {
                            return;
                        };
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_in = Arc::clone(&c_write);
                        let fu_in = Arc::clone(&fu);
                        let t1 = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if fu_in.load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let keys: Vec<String> = v
                                        .get("idempotency_keys")
                                        .and_then(|k| k.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                                                .collect()
                                        })
                                        .unwrap_or_default();
                                    let entries: Vec<serde_json::Value> = keys
                                        .into_iter()
                                        .map(|k| {
                                            serde_json::json!({
                                                "idempotency_key": k,
                                                "status": { "state": "unknown" }
                                            })
                                        })
                                        .collect();
                                    let mut ack = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": entries,
                                        "supported": true,
                                    });
                                    if let Some(q) = qid {
                                        ack["query_id"] = q;
                                    }
                                    let mut out = ack.to_string();
                                    out.push('\n');
                                    let mut guard = c_write_in.lock().await;
                                    let _ = guard.write_all(out.as_bytes()).await;
                                    let _ = guard.flush().await;
                                    continue;
                                }
                                let mut buf = line;
                                buf.push('\n');
                                if s_write.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = s_write.flush().await;
                            }
                        });
                        let t2 = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let mut buf = line;
                                buf.push('\n');
                                let mut guard = c_write.lock().await;
                                if guard.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = guard.flush().await;
                            }
                        });
                        let _ = tokio::join!(t1, t2);
                    });
                }
            })
        };

    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r27".into(),
                "tok_r27".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
            }
            drop(o);
        }
    };

    let count_attr_journals = |dir: &std::path::Path, prefix: &str| -> usize {
        std::fs::read_dir(dir)
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .is_some_and(|n| n.starts_with(prefix) && n.ends_with(".jsonl"))
            })
            .count()
    };

    let count_exit_ledgers = |dirs: &[std::path::PathBuf], inst: &str| -> usize {
        let expected = format!(".orbit-shim-exit-{inst}.json");
        dirs.iter().filter(|d| d.join(&expected).exists()).count()
    };

    // =========================================================================================
    // 1. R27-01a (P0) & R27-01b (Gap Fail-Closed): 513 chunks while Unknown (ring wraps to
    //    262..=517, cursor pinned at 4) -> abrupt daemon drop simulating OS exit ->
    //    (a) cold reattach recovers ALL 513 chunks (4,104/4,104 bytes) + 0 leftover journals;
    //    (b) deleting the journal forces an irrecoverable gap -> `[reattach_frame_gap_detected]`
    //        Notice persisted and truncated reply NEVER finalized as `streaming = false`.
    // =========================================================================================
    for (aid, delete_journal_before_reattach) in
        [("ag_r27_01_full", false), ("ag_r27_01_gap", true)]
    {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r27_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r27_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );

        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("d_chunk_count"), "513").expect("513 chunks");
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold_d_end");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while !ctrl.join("d_chunk_sent_holding_end").exists() && tokio::time::Instant::now() < dl_c
        {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("d_chunk_sent_holding_end").exists());

        // Wait until ALL 513 chunks (frames 5..=517) have been persisted into the cross-process
        // attribution journal while SQLite cursor stays pinned at 4!
        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(517)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let inspected_pre =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert!(
            inspected_pre
                .iter()
                .any(|j| j.min_seq == Some(5) && j.max_seq == Some(517) && j.frame_count == 513),
            "R27-01 ({aid}): journal must persist all 513 frames (5..=517) from Frame #1, got {inspected_pre:?}"
        );
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        // Confirm the 256-frame shim ring genuinely wrapped past frame 5 (`earliest_buffered_seq == 262`)!
        let ring_state = ShimClient::query_reattach_state(&back_sock)
            .await
            .expect("query ring");
        assert!(
            ring_state.earliest_buffered_seq > 5,
            "R27-01 ({aid}): expected wrapped 256-frame ring (earliest > 5), got {}",
            ring_state.earliest_buffered_seq
        );

        // Simulate sudden OS daemon exit (abort ingest & drop orchestrator + store, keep shim).
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        assert!(
            count_attr_journals(&journal_dir, &j_prefix) >= 1,
            "R27-01 ({aid}): persisted attribution journal MUST survive daemon exit"
        );

        if delete_journal_before_reattach {
            for j in &inspected_pre {
                let _ = std::fs::remove_file(&j.path);
            }
        }

        // Second daemon process: restore queries, cold reattach, release D end RPC, retry D!
        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r27_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");

        std::fs::write(ctrl.join("release_d_end"), "1").expect("release d end");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D");

        if !delete_journal_before_reattach {
            let expected_d: String = (1..=513).map(|i| format!("part{i:03}|")).collect();
            let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            while tokio::time::Instant::now() < dl_d {
                let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl d");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == &expected_d
                    )
                }) && store2
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                    && count_attr_journals(&journal_dir, &j_prefix) == 0
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            }

            orch2
                .send_prompt_with_options(
                    aid,
                    "PROMPT_E".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_e_{aid}")),
                )
                .await
                .expect("send E");
            let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_e {
                let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl e");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                    )
                }) && store2
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }

            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
            let turn_of = |t: &str| {
                evs.iter()
                    .find_map(|e| match &e.payload {
                        TimelinePayload::UserPrompt { text, .. } if text == t => e.turn_id.clone(),
                        _ => None,
                    })
                    .unwrap_or_else(|| panic!("missing UserPrompt {t}"))
            };
            let msgs = |tid: &str| -> Vec<(String, bool)> {
                evs.iter()
                    .filter(|e| e.turn_id.as_deref() == Some(tid))
                    .filter_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            text, streaming, ..
                        } => Some((text.clone(), *streaming)),
                        _ => None,
                    })
                    .collect()
            };
            assert_eq!(
                msgs(&turn_of("PROMPT_A")),
                vec![("AAA-final".into(), false)]
            );
            let d_msgs = msgs(&turn_of("PROMPT_D"));
            assert_eq!(d_msgs.len(), 1, "R27-01a: expected 1 finalized D message");
            assert!(
                !d_msgs[0].1 && d_msgs[0].0.len() == 4104 && d_msgs[0].0 == expected_d,
                "R27-01a: D reply MUST be full 4,104/4,104 bytes starting with part001|, got len={} prefix={:?}",
                d_msgs[0].0.len(),
                d_msgs[0].0.chars().take(24).collect::<String>()
            );
            assert_eq!(
                msgs(&turn_of("PROMPT_E")),
                vec![("EEE-final".into(), false)]
            );
            assert_eq!(
                count_attr_journals(&journal_dir, &j_prefix),
                0,
                "R27-01a: 0 leftover attribution journal files after cursor advance"
            );
            let prompts_seen: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
                .expect("prompts.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(prompts_seen, vec!["PROMPT_A", "PROMPT_D", "PROMPT_E"]);
            let pids_seen: Vec<String> = std::fs::read_to_string(ctrl.join("pids.log"))
                .expect("pids.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(
                pids_seen.len(),
                1,
                "R27-01a: must keep single original ACP PID"
            );
        } else {
            // R27-01b: Wait for D end RPC to be processed, then verify fail-closed gap notice
            // AND that NO truncated D reply was published as `streaming == false`!
            let dl_g = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_g {
                let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl gap");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::Notice { message, .. }
                            if message.contains("[reattach_frame_gap_detected]")
                    )
                }) && store2
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            }
            let (evs, _) = store2
                .fetch_timeline_since(aid, 0, 100)
                .expect("tl gap final");
            let has_gap_notice = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::Notice { level, message }
                        if level == "warning"
                            && message.contains("[reattach_frame_gap_detected]")
                            && message.contains("5..=261")
                )
            });
            assert!(
                has_gap_notice,
                "R27-01b: expected [reattach_frame_gap_detected] warning notice reporting 5..=261, got {evs:?}"
            );
            let turn_d = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .expect("turn D");
            let finalized_truncated = evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_d.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            streaming: false,
                            ..
                        }
                    )
            });
            assert!(
                !finalized_truncated,
                "R27-01b: gap-incomplete D reply MUST NEVER be finalized as streaming=false!"
            );
        }

        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R27-02 (P1): 513 chunks drained by 250 ms timer while D end RPC is STILL held ->
    //    provider MUST remain live (NOT Closed!), then `live-tail` + end RPC on SAME ACP PID
    //    must produce ONE single 4,113-byte finalized D message and 0 leftover files!
    // =========================================================================================
    {
        let aid = "ag_r27_02_replay_eof";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r27_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r27_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );

        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("d_chunk_count"), "513").expect("513 chunks");
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold_d_end");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while !ctrl.join("d_chunk_sent_holding_end").exists() && tokio::time::Instant::now() < dl_c
        {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(517)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Restore ledger queries while D end RPC is STILL held -> 250ms timer drains all 513
        // buffered chunks (including disk spill #513) and hits local replay EOF!
        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        tokio::time::sleep(std::time::Duration::from_millis(650)).await;

        // Provider MUST still be alive in `live_agents` and NOT marked `Closed`!
        let still_live = orch
            .live_agents
            .read()
            .await
            .get(aid)
            .is_some_and(|e| !e.cmd_tx.is_closed());
        let cur_status = store.get_agent(aid).expect("get").expect("ag").status;
        assert!(
            still_live && cur_status != AgentStatus::Closed,
            "R27-02: draining 513-chunk spill to EOF MUST NOT exit/close live provider! live={still_live} status={cur_status:?}"
        );

        // Now emit `live-tail` and release D's real end RPC on the SAME live ACP PID!
        std::fs::write(ctrl.join("emit_live_tail"), "1").expect("emit_live_tail");
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !ctrl.join("live_tail_emitted").exists() && tokio::time::Instant::now() < dl_t {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        std::fs::write(ctrl.join("release_d_end"), "1").expect("release d end");

        orch.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(msg_id_d.clone()),
        )
        .await
        .expect("retry D");

        let mut expected_d: String = (1..=513).map(|i| format!("part{i:03}|")).collect();
        expected_d.push_str("live-tail");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_d {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == &expected_d
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
                && count_attr_journals(&journal_dir, &j_prefix) == 0
                && store.get_agent_shim_cursor(aid) == Some(519)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }

        let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_d = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let d_msgs: Vec<(String, bool)> = evs
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(
            d_msgs.len(),
            1,
            "R27-02: continuous 513 chunks + live-tail MUST stay 1 single AssistantMessage, got {}",
            d_msgs.len()
        );
        assert!(
            !d_msgs[0].1 && d_msgs[0].0.len() == 4113 && d_msgs[0].0 == expected_d,
            "R27-02: expected full 4,113 bytes (`part001|..part513|live-tail`), got len={}",
            d_msgs[0].0.len()
        );
        assert_eq!(store.get_agent_shim_cursor(aid), Some(519));
        assert_eq!(count_attr_journals(&journal_dir, &j_prefix), 0);
        let pids_seen: Vec<String> = std::fs::read_to_string(ctrl.join("pids.log"))
            .expect("pids.log")
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            pids_seen.len(),
            1,
            "R27-02: must remain on single original ACP PID"
        );

        detach_daemon_keep_shim(orch, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 3. R27-03a/b/c (P0): Peer receives D (after_seq=4), emits Frame 5 (`DDD-final`) +
    //    Frame 6 (matching D end RPC), and exits cleanly with code 0 while Unknown!
    // =========================================================================================
    for (aid, reopen_manager, remove_exit_ledger_file, attach_fresh_s2) in [
        ("ag_r27_03a_same", false, false, false),
        ("ag_r27_03a_reopen", true, false, false),
        ("ag_r27_03b_ambig", true, true, false),
        ("ag_r27_03c_fresh_s2", false, true, true),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let shims_dir = front_sock.parent().expect("shims dir").to_path_buf();
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r27_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r27_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        let inst_1 = store.get_agent_shim_instance_id(aid);
        assert!(
            !inst_1.is_empty(),
            "R27-03 ({aid}): physical shim_instance_id must be recorded on attach"
        );

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );

        // Force Unknown, instruct peer to emit `DDD-final` (frame 5) + matching D end RPC
        // (frame 6) and immediately exit cleanly with code 0!
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("exit_after_d"), "1").expect("exit_after_d");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_exit = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_exit {
            let is_closed = store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Closed);
            let live_empty = !orch.live_agents.read().await.contains_key(aid);
            if is_closed && live_empty {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;

        // Verify post-exit invariant BEFORE retry: 0 UserPrompt(D), 0 Assistant(D),
        // state == 'prepared', cursor == 4, preserved journal WITH ExitPreserved on disk!
        assert_eq!(
            store.get_agent(aid).expect("get").expect("ag").status,
            AgentStatus::Closed
        );
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));
        let prep_row = store
            .get_pending_prompt_dispatch(aid, &msg_id_d)
            .expect("get prep")
            .expect("prepared row");
        assert_eq!(prep_row.state, "prepared");
        assert_eq!(prep_row.shim_instance_id, inst_1);
        let (evs_pre, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl pre");
        assert!(
            !evs_pre.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D"
            )),
            "R27-03 ({aid}): UserPrompt(D) must be 0 right after Unknown clean exit"
        );
        let journals_post_exit =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert!(
            journals_post_exit.iter().any(|j| j.exit_preserved.is_some()
                && j.min_seq == Some(5)
                && j.max_seq == Some(6)),
            "R27-03 ({aid}): Exited while Unknown MUST preserve frames 5..=6 + ExitPreserved (NEVER clear!), got {journals_post_exit:?}"
        );

        let ledger_dirs = vec![home_dir.clone(), shims_dir.clone()];
        if remove_exit_ledger_file {
            for d in &ledger_dirs {
                orbit_shim::remove_exit_ledger(&orbit_shim::exit_ledger_file_path(d, &inst_1));
            }
        }

        // Keep proxy socket listening on disk, restore queries, and test retry!
        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        let (active_store, active_orch) = if reopen_manager {
            drop(orch);
            drop(store);
            build_orch(&db_path, &home_dir).await
        } else {
            (store, orch)
        };

        if attach_fresh_s2 {
            // R27-03c: Replace the dead backend with a brand-new physical shim `S2` (distinct
            // `shim_instance_id`), reattach with `reattach_existing_shim = true`, verify new
            // generation & instance are minted, and confirm `S2`'s empty ledger NEVER cancels
            // `D`'s `'prepared'` row or delivers `PROMPT_D` to `S2`!
            proxy_task.abort();
            let _ = std::fs::remove_file(&front_sock);
            let ctrl_s2 = home_dir.join(format!("ctrl_{aid}_s2"));
            let s2_task = spawn_real_acp_shim(aid, &ctrl_s2, &front_sock);
            wait_sock(&front_sock).await;
            drop(init_acp_shim(&front_sock).await);

            let ag_s2 = active_store.get_agent(aid).expect("get").expect("ag");
            let g_s2 = active_orch.bump_generation(aid).await;
            active_orch
                .spawn_and_wire_driver(
                    &ag_s2,
                    std::path::PathBuf::from("true"),
                    Some("r27_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g_s2,
                )
                .await
                .expect("attach S2");

            let (_, new_gen) = active_store
                .ensure_agent_shim_generation(aid, "")
                .expect("cur gen");
            let inst_2 = active_store.get_agent_shim_instance_id(aid);
            assert_ne!(
                new_gen, gen_id,
                "R27-03c: fresh physical shim S2 MUST mint a brand-new shim_generation_id"
            );
            assert!(
                !inst_2.is_empty() && inst_2 != inst_1,
                "R27-03c: fresh physical shim S2 MUST record a distinct shim_instance_id"
            );

            // Retrying D while S2 is live MUST return Err (delivery uncertain) with 0 sends to S2!
            let retry_err = active_orch
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await;
            assert!(
                retry_err.is_err(),
                "R27-03c: S2's empty ledger MUST NEVER cancel S1's prepared D or resend D"
            );
            assert_eq!(
                active_store
                    .get_pending_prompt_dispatch(aid, &msg_id_d)
                    .expect("get prep")
                    .expect("prep still exists")
                    .state,
                "prepared"
            );
            assert!(count_attr_journals(&journal_dir, &j_prefix) >= 1);

            // Sending unrelated PROMPT_E works cleanly on S2 without ever sending PROMPT_D!
            active_orch
                .send_prompt_with_options(
                    aid,
                    "PROMPT_E".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_e_{aid}")),
                )
                .await
                .expect("send E on S2");
            let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_e {
                let (evs, _) = active_store
                    .fetch_timeline_since(aid, 0, 100)
                    .expect("tl e");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                    )
                }) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let s2_prompts: Vec<String> = std::fs::read_to_string(ctrl_s2.join("prompts.log"))
                .expect("s2 prompts.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(
                s2_prompts,
                vec!["PROMPT_E"],
                "R27-03c: S2 MUST receive ONLY PROMPT_E and NEVER PROMPT_D!"
            );

            detach_daemon_keep_shim(active_orch, aid).await;
            kill_shim_path(&front_sock, &ctrl_s2, s2_task).await;
        } else if remove_exit_ledger_file {
            // R27-03b: Exit ledger missing -> retry returns explicit Err, 0 duplicate sends,
            // `'prepared'` & preserved journal stay intact on disk!
            let retry_res = active_orch
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await;
            assert!(
                retry_res.is_err(),
                "R27-03b: missing exit ledger MUST fail closed with delivery-uncertain Err"
            );
            assert_eq!(
                active_store
                    .get_pending_prompt_dispatch(aid, &msg_id_d)
                    .expect("get prep")
                    .expect("prep still exists")
                    .state,
                "prepared"
            );
            assert!(
                count_attr_journals(&journal_dir, &j_prefix) >= 1,
                "R27-03b: preserved journal must remain on disk while delivery is uncertain"
            );
            let prompts_seen: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
                .expect("prompts.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(prompts_seen, vec!["PROMPT_A", "PROMPT_D"]);
            let pids_seen: Vec<String> = std::fs::read_to_string(ctrl.join("pids.log"))
                .expect("pids.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(pids_seen.len(), 1);

            proxy_task.abort();
            let _ = std::fs::remove_file(&front_sock);
        } else {
            // R27-03a: Verified exit ledger intact -> retry recovers original `DDD-final`
            // locally via read-only offline replay with ZERO duplicate sends, chronological
            // `UserPrompt(D) -> Assistant("DDD-final", streaming=false)`, cursor == 6, and
            // ZERO leftover journal/exit-ledger files!
            active_orch
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
                .expect("R27-03a: offline exit-ledger recovery retry MUST succeed");

            let (evs, _) = active_store
                .fetch_timeline_since(aid, 0, 100)
                .expect("tl recovered");
            let up_d = evs
                .iter()
                .find(|e| matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D"))
                .expect("R27-03a: UserPrompt(D) must be committed");
            let tid_d = up_d.turn_id.as_deref().expect("turn D id");
            let asst_d: Vec<(u64, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(tid_d))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text, streaming, ..
                    } => Some((e.seq, text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                asst_d.len(),
                1,
                "R27-03a ({aid}): expected exactly 1 finalized D reply, got {asst_d:?}"
            );
            assert_eq!(asst_d[0].1, "DDD-final");
            assert!(!asst_d[0].2, "R27-03a ({aid}): D reply must be finalized");
            assert!(
                up_d.seq < asst_d[0].0,
                "R27-03a ({aid}): UserPrompt(D) (seq={}) MUST strictly precede Assistant(D) (seq={})",
                up_d.seq,
                asst_d[0].0
            );
            assert_eq!(
                active_store.get_agent_shim_cursor(aid),
                Some(6),
                "R27-03a ({aid}): cursor must advance to 6 after offline recovery"
            );
            assert!(
                active_store
                    .get_pending_prompt_dispatch(aid, &msg_id_d)
                    .expect("get prep")
                    .is_none(),
                "R27-03a ({aid}): pending_prompt_dispatches(D) must be cleared after recovery"
            );
            assert_eq!(
                count_attr_journals(&journal_dir, &j_prefix),
                0,
                "R27-03a ({aid}): 0 leftover attribution journal files after recovery"
            );
            assert_eq!(
                count_exit_ledgers(&ledger_dirs, &inst_1),
                0,
                "R27-03a ({aid}): 0 leftover exit-ledger files after recovery"
            );
            let prompts_seen: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
                .expect("prompts.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(
                prompts_seen,
                vec!["PROMPT_A", "PROMPT_D"],
                "R27-03a ({aid}): 0 duplicate deliveries of PROMPT_D!"
            );
            let pids_seen: Vec<String> = std::fs::read_to_string(ctrl.join("pids.log"))
                .expect("pids.log")
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            assert_eq!(
                pids_seen.len(),
                1,
                "R27-03a ({aid}): ZERO second ACP processes spawned!"
            );

            proxy_task.abort();
            let _ = std::fs::remove_file(&front_sock);
        }
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Comprehensive Round 28 end-to-end real-shim + ACP peer + SQLite regression suite covering:
/// - `R28-01` (P0): Disjoint journals (`5..=261`, `300..=517`) merged with live shim ring
///   (`262..=517`) recover full 4,104/4,104 bytes; overlapping journals (`5..=280`, `240..=517`)
///   and single-file repeated frames deduplicate cleanly to 4,104/4,104 bytes; same-seq content
///   conflicts fail closed without finalizing.
/// - `R28-02` (P0): Deleting the journal (`5..=261` missing) persists `(turn_D, 5..=261)` into
///   SQLite `unrecovered_turn_frame_gaps`, keeps D at `streaming = true` across BOTH the 2nd
///   and 3rd daemon processes EVEN AFTER retrying D and completing brand-new prompt E
///   (`EEE-final`, `streaming = false`).
/// - `R28-03` (P0) + `N28-01` (Nit): Dead-shim offline recovery with missing internal frame 6
///   (frames 5, 7, 8 present) fails closed via O(k)-RAM streaming Pass 1 (preserving `'prepared'`,
///   journal, and exit ledger) and succeeds with exact 29/29 bytes once intact.
/// - `R28-04` (P1): Missing `shim_instance_id` AND unsupported version `987` (with marker
///   `FOREIGN|`) are both rejected and NEVER enter D's timeline.
/// - `N28-02` (Nit): Retrying an already-settled `client_message_id` 6× on the same manager
///   and 6× on a reopened manager short-circuits to `Ok(())` with 0 extra idle ACP processes.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r28_01_02_03_04_n28_01_02_comprehensive_regressions() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r28_{short}"));
    let work_dir = home_dir.join("w");
    let db_path = home_dir.join("orbit.db");
    std::fs::create_dir_all(&work_dir).expect("mkdir");

    let peer_script = home_dir.join("r28_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")
pids_log = os.path.join(ctrl, "pids.log")
with open(pids_log, "a") as pf:
    pf.write(str(os.getpid()) + "\n")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def wait_while_paused():
    with open(os.path.join(ctrl, "paused_ready"), "w") as f:
        f.write("1")
    while not os.path.exists(os.path.join(ctrl, "unpause_stdin")):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        time.sleep(0.015)

def prompt_text_of(params):
    parts = []
    for item in params.get("prompt", []):
        if isinstance(item, dict) and item.get("type") == "text":
            parts.append(item.get("text", ""))
    return "".join(parts)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r28_sess_1"}})
    elif method == "session/prompt":
        txt = prompt_text_of(msg.get("params", {}))
        tag = txt.split("::", 1)[0]
        with open(prompts_log, "a") as lf:
            lf.write(tag + "\n")
        if tag == "PROMPT_A":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r28_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                wait_while_paused()
        elif tag == "PROMPT_D":
            chunks_file = os.path.join(ctrl, "d_chunk_count")
            if os.path.exists(os.path.join(ctrl, "d_three_chunks")):
                for part in ["DDD-head|", "DDD-middle|", "DDD-final"]:
                    send({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "r28_sess_1",
                            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": part}},
                        },
                    })
            elif os.path.exists(chunks_file):
                cnt = int(open(chunks_file).read().strip())
                for i in range(1, cnt + 1):
                    send({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "r28_sess_1",
                            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{i:03d}|"}},
                        },
                    })
            else:
                send({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "r28_sess_1",
                        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "DDD-final"}},
                    },
                })
            if os.path.exists(os.path.join(ctrl, "hold_d_end")):
                with open(os.path.join(ctrl, "d_chunk_sent_holding_end"), "w") as hf:
                    hf.write("1")
                while not os.path.exists(os.path.join(ctrl, "release_d_end")):
                    if os.path.exists(os.path.join(ctrl, "exit_now")):
                        os._exit(0)
                    time.sleep(0.015)
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            with open(os.path.join(ctrl, "d_end_sent"), "w") as ef:
                ef.write("1")
            if os.path.exists(os.path.join(ctrl, "exit_after_d")):
                sys.stdout.flush()
                sys.exit(0)
        elif tag == "PROMPT_E":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r28_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r28_acp_peer.py");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r28_peer".into(),
            name: "R28 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R28 regressions".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: orbit_protocol::AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r28");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r28".into(),
        title: "R28 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r28".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r28_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r28".into(),
                "tok_r28".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r28_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r28/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false)
                .await
                .expect("connect pad");
            for _ in 0..10 {
                c_pad
                    .write_stdin_line(filler.clone())
                    .await
                    .expect("write pad");
            }
            drop(c_pad);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };
    let spawn_unknown_proxy =
        |front: std::path::PathBuf,
         back: std::path::PathBuf,
         force_unknown: Arc<std::sync::atomic::AtomicBool>| {
            let _ = std::fs::remove_file(&front);
            let listener = UnixListener::bind(&front).expect("bind r28 proxy");
            tokio::spawn(async move {
                while let Ok((client_stream, _)) = listener.accept().await {
                    let back_p = back.clone();
                    let fu = Arc::clone(&force_unknown);
                    tokio::spawn(async move {
                        let Ok(server_stream) = UnixStream::connect(&back_p).await else {
                            return;
                        };
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_in = Arc::clone(&c_write);
                        let fu_in = Arc::clone(&fu);
                        let t1 = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if fu_in.load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let keys: Vec<String> = v
                                        .get("idempotency_keys")
                                        .and_then(|k| k.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                                                .collect()
                                        })
                                        .unwrap_or_default();
                                    let entries: Vec<serde_json::Value> = keys
                                        .into_iter()
                                        .map(|k| {
                                            serde_json::json!({
                                                "idempotency_key": k,
                                                "status": { "state": "unknown" }
                                            })
                                        })
                                        .collect();
                                    let mut ack = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": entries,
                                        "supported": true,
                                    });
                                    if let Some(q) = qid {
                                        ack["query_id"] = q;
                                    }
                                    let mut out = ack.to_string();
                                    out.push('\n');
                                    let mut guard = c_write_in.lock().await;
                                    let _ = guard.write_all(out.as_bytes()).await;
                                    let _ = guard.flush().await;
                                    continue;
                                }
                                let mut buf = line;
                                buf.push('\n');
                                if s_write.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = s_write.flush().await;
                            }
                        });
                        let t2 = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let mut buf = line;
                                buf.push('\n');
                                let mut guard = c_write.lock().await;
                                if guard.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = guard.flush().await;
                            }
                        });
                        let _ = tokio::join!(t1, t2);
                    });
                }
            })
        };

    let expected_513: String = (1..=513).map(|i| format!("part{i:03}|")).collect();

    // =========================================================================================
    // 1. R28-01 + R28-04: Multi-segment disjoint (5..=261 + 300..=517), overlapping (5..=280 +
    //    240..=517), single-file repeated frame, cross-file conflict, missing shim_instance_id,
    //    and unsupported version 987!
    // =========================================================================================
    #[derive(Clone, Copy)]
    enum JournalMutation {
        DisjointWithRingHole,
        OverlappingSegments,
        SingleFileDuplicate,
        CrossFileConflict,
        MissingInstanceIdForeign,
        UnsupportedVersion987Foreign,
    }
    for (aid, mode) in [
        ("ag_r28_01_disjoint", JournalMutation::DisjointWithRingHole),
        ("ag_r28_01_overlap", JournalMutation::OverlappingSegments),
        ("ag_r28_01_dup", JournalMutation::SingleFileDuplicate),
        ("ag_r28_01_conflict", JournalMutation::CrossFileConflict),
        (
            "ag_r28_04_noinst",
            JournalMutation::MissingInstanceIdForeign,
        ),
        (
            "ag_r28_04_v987",
            JournalMutation::UnsupportedVersion987Foreign,
        ),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r28_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r28_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("d_chunk_count"), "513").expect("513");
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(517)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        let raw = std::fs::read_to_string(&orig_path).expect("read orig journal");
        let mut raw_lines: Vec<String> = raw.lines().map(ToOwned::to_owned).collect();
        let hdr_line = raw_lines.remove(0);
        assert_eq!(raw_lines.len(), 513);

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let _ = std::fs::remove_file(&orig_path);

        let expect_clean_4104 = matches!(
            mode,
            JournalMutation::DisjointWithRingHole
                | JournalMutation::OverlappingSegments
                | JournalMutation::SingleFileDuplicate
        );
        match mode {
            JournalMutation::DisjointWithRingHole => {
                // 5..=261 (indices 0..257) + 300..=517 (indices 295..513) -> hole 262..=299 in live ring!
                let mut p1 = vec![hdr_line.clone()];
                p1.extend(raw_lines[0..257].iter().cloned());
                let mut p2 = vec![hdr_line.clone()];
                p2.extend(raw_lines[295..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write seg1");
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_300.jsonl")),
                    p2.join("\n") + "\n",
                )
                .expect("write seg2");
            }
            JournalMutation::OverlappingSegments => {
                // 5..=280 (0..276) + 240..=517 (235..513) -> 41 overlapping frames!
                let mut p1 = vec![hdr_line.clone()];
                p1.extend(raw_lines[0..276].iter().cloned());
                let mut p2 = vec![hdr_line.clone()];
                p2.extend(raw_lines[235..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write ov1");
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_240.jsonl")),
                    p2.join("\n") + "\n",
                )
                .expect("write ov2");
            }
            JournalMutation::SingleFileDuplicate => {
                // Repeat frame 6 verbatim inside the single journal!
                let mut p1 = vec![hdr_line.clone(), raw_lines[0].clone(), raw_lines[1].clone()];
                p1.extend(raw_lines[1..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write dup");
            }
            JournalMutation::CrossFileConflict => {
                // Two files disagree on frame 100 (`part096|` vs `CONFLICT`)!
                let mut p1 = vec![hdr_line.clone()];
                p1.extend(raw_lines[0..260].iter().cloned());
                let mut p2 = vec![hdr_line.clone()];
                let mut mutated = raw_lines[95].replace("part096|", "CONFLICT");
                if mutated == raw_lines[95] {
                    mutated = raw_lines[95].replace("part", "XXXX");
                }
                p2.push(mutated);
                p2.extend(raw_lines[96..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write c1");
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_100.jsonl")),
                    p2.join("\n") + "\n",
                )
                .expect("write c2");
            }
            JournalMutation::MissingInstanceIdForeign => {
                let mut hv: serde_json::Value = serde_json::from_str(&hdr_line).expect("hv");
                hv.as_object_mut().expect("obj").remove("shim_instance_id");
                let mut p1 = vec![hv.to_string()];
                p1.push(raw_lines[0].replace("part001|", "FOREIGN|"));
                p1.extend(raw_lines[1..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write noinst");
            }
            JournalMutation::UnsupportedVersion987Foreign => {
                let mut hv: serde_json::Value = serde_json::from_str(&hdr_line).expect("hv");
                hv["version"] = serde_json::json!(987);
                let mut p1 = vec![hv.to_string()];
                p1.push(raw_lines[0].replace("part001|", "FOREIGN|"));
                p1.extend(raw_lines[1..513].iter().cloned());
                std::fs::write(
                    journal_dir.join(format!("{j_prefix}_5.jsonl")),
                    p1.join("\n") + "\n",
                )
                .expect("write v987");
            }
        }

        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r28_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");

        std::fs::write(ctrl.join("release_d_end"), "1").expect("release d end");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D");

        let dl_res = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_res {
            if store2
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl");
                if expect_clean_4104 {
                    if evs.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage { text, streaming: false, .. }
                                if text == &expected_513
                        )
                    }) {
                        break;
                    }
                } else if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::Notice { message, .. }
                            if message.contains("[reattach_frame_gap_detected]")
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_d = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let d_msgs: Vec<(String, bool)> = evs
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();

        if expect_clean_4104 {
            assert_eq!(
                d_msgs.len(),
                1,
                "R28-01 ({aid}): expected 1 finalized D reply"
            );
            assert!(
                !d_msgs[0].1 && d_msgs[0].0.len() == 4104 && d_msgs[0].0 == expected_513,
                "R28-01 ({aid}): expected exact 4,104/4,104 bytes, got len={}",
                d_msgs[0].0.len()
            );
        } else {
            assert!(
                !d_msgs.iter().any(|(t, _)| t.contains("FOREIGN|")),
                "R28-04 ({aid}): rejected journal marker FOREIGN| MUST NEVER enter timeline!"
            );
            assert!(
                !d_msgs.iter().any(|(_, st)| !*st),
                "R28-01/R28-04 ({aid}): conflicted/rejected journal gap MUST NEVER finalize as streaming=false!"
            );
            assert!(
                !store2
                    .list_unrecovered_turn_frame_gaps(aid)
                    .expect("list gaps")
                    .is_empty(),
                "R28-01/R28-04 ({aid}): unrecovered gap must be persisted in SQLite"
            );
        }

        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R28-02 (P0): Missing 5..=261 persists across 2nd AND 3rd daemon process restarts —
    //    even after retrying D and completing NEW prompt E, D MUST remain `streaming = true`!
    // =========================================================================================
    {
        let aid = "ag_r28_02_persist_gap";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r28_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r28_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("d_chunk_count"), "513").expect("513");
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(517)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        // Drop 1st process and delete journal -> true unrecoverable gap 5..=261!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        for j in orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix) {
            let _ = std::fs::remove_file(&j.path);
        }

        // 2nd process cold reattach + release D end + retry D -> D stays streaming=true!
        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r28_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 2");
        std::fs::write(ctrl.join("release_d_end"), "1").expect("release d end");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_p2 {
            if store2
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(
            store2
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps p2")
                .len(),
            1
        );

        // Drop 2nd process, open 3rd process, cold reattach, retry D, AND complete NEW prompt E!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r28_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach 3");

        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p3");
        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E p3");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl e");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "EEE-final"
                )
            }) && store3
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        let (evs3, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3");
        let turn_d = evs3
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let turn_e = evs3
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_E" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn E");
        let d_rows: Vec<(String, bool)> = evs3
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        let e_rows: Vec<(String, bool)> = evs3
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_e.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(e_rows, vec![("EEE-final".into(), false)]);
        assert!(
            !d_rows.is_empty() && d_rows.iter().all(|(_, st)| *st),
            "R28-02: truncated D MUST stay streaming=true even after 3rd process + completed E! got {d_rows:?}"
        );
        assert!(
            !store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps p3")
                .is_empty(),
            "R28-02: persisted gap record must remain in SQLite"
        );

        detach_daemon_keep_shim(orch3, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 3. R28-03 (P0) + N28-01 + N28-02 (Nit): Dead-shim offline recovery with missing middle
    //    frame 6 fails closed (preserving prepared + journal + exit ledger); intact journal
    //    recovers exact 29/29 bytes; then 6× retries on same manager + 6× retries on reopened
    //    manager ALL short-circuit Ok with 0 extra idle ACP PIDs!
    // =========================================================================================
    {
        let aid = "ag_r28_03_hole_and_n28_02";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let shims_dir = front_sock.parent().expect("shims dir").to_path_buf();
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r28_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r28_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        let inst_1 = store.get_agent_shim_instance_id(aid);

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );

        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("d_three_chunks"), "1").expect("3 chunks");
        std::fs::write(ctrl.join("exit_after_d"), "1").expect("exit_after_d");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_exit = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_exit {
            let is_closed = store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Closed);
            if is_closed && !orch.live_agents.read().await.contains_key(aid) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;

        // Remove ONLY internal Frame 6 (`DDD-middle|`) from preserved journal (leaving 5, 7, 8)!
        let post_j = orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(post_j.len(), 1);
        let j_path = post_j[0].path.clone();
        let intact_journal = std::fs::read_to_string(&j_path).expect("read intact");
        let hole_journal: String = intact_journal
            .lines()
            .filter(|l| !l.contains("DDD-middle|"))
            .collect::<Vec<_>>()
            .join("\n")
            + "\n";
        std::fs::write(&j_path, &hole_journal).expect("write hole journal");

        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        drop(orch);
        drop(store);

        // Reopen manager -> retry D MUST FAIL CLOSED (missing frame 6), keeping prepared + files!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let hole_err = orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect_err("R28-03: missing internal frame 6 MUST fail closed");
        assert!(
            hole_err.to_string().contains("6..=6"),
            "R28-03: error must cite missing frame 6, got {hole_err}"
        );
        assert_eq!(
            store2
                .get_pending_prompt_dispatch(aid, &msg_id_d)
                .expect("get prep")
                .expect("prep still intact")
                .state,
            "prepared"
        );
        assert!(
            j_path.exists(),
            "R28-03: journal must remain intact on failure"
        );
        assert!(
            orbit_shim::exit_ledger_file_path(&shims_dir, &inst_1).exists()
                || orbit_shim::exit_ledger_file_path(&home_dir, &inst_1).exists(),
            "R28-03: exit ledger must remain intact on failure"
        );

        // Restore intact journal -> retry D recovers exact 29/29 bytes `DDD-head|DDD-middle|DDD-final`!
        std::fs::write(&j_path, &intact_journal).expect("restore intact");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("intact offline recovery");
        let (evs_ok, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl ok");
        let turn_d = evs_ok
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let d_text = evs_ok
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } if e.turn_id.as_deref() == Some(turn_d.as_str()) => Some(text.clone()),
                _ => None,
            })
            .expect("final D");
        assert_eq!(d_text, "DDD-head|DDD-middle|DDD-final");
        assert_eq!(d_text.len(), 29);

        // N28-02: Re-point `r28_peer` to real python script so ANY driver spawn would record a
        // 2nd PID in `pids.log`; then retry settled `msg_id_d` 6× on same manager AND 6× on
        // reopened manager -> ALL 12/12 Ok, live_agents stays empty, strictly 1 PID total!
        orbit_providers::upsert_custom_acp_agent(
            &home_dir,
            orbit_protocol::AcpAgentSpec {
                id: "r28_peer".into(),
                name: "R28 Real Shim ACP Peer".into(),
                description: "N28-02 spawn probe".into(),
                command: "python3".into(),
                args: vec![
                    "-u".into(),
                    peer_script.to_string_lossy().to_string(),
                    ctrl.to_string_lossy().to_string(),
                ],
                env: HashMap::new(),
                install_hint: None,
                homepage: None,
                version: None,
                source: orbit_protocol::AcpAgentSource::Custom,
                enabled: true,
            },
        )
        .expect("update acp spec");
        for _ in 0..6 {
            orch2
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
                .expect("N28-02 same-manager settled retry");
        }
        assert!(
            !orch2.live_agents.read().await.contains_key(aid),
            "N28-02: settled retries MUST NOT start an idle driver"
        );
        drop(orch2);
        drop(store2);
        let (_store3, orch3) = build_orch(&db_path, &home_dir).await;
        for _ in 0..6 {
            orch3
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
                .expect("N28-02 reopened-manager settled retry");
        }
        assert!(
            !orch3.live_agents.read().await.contains_key(aid),
            "N28-02: reopened-manager settled retries MUST NOT start an idle driver"
        );
        let pids_seen: Vec<String> = std::fs::read_to_string(ctrl.join("pids.log"))
            .expect("pids.log")
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            pids_seen.len(),
            1,
            "N28-02: 12 settled retries MUST keep strictly 1 original ACP PID, got {pids_seen:?}"
        );

        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Comprehensive Round 29 end-to-end regression suite (`R29-01`..`R29-06`) exercising real
/// `orbit-shim`, real SQLite (`OrbitStore`), and a deterministic local ACP peer:
/// - `R29-01` + `R29-03`: Journal `5..=518` (including real `END_RPC` at 518) with frame 333
///   mutated (`DIFFBAD|` vs live ring `part329|`) -> blocks conflict BEFORE `DIFFBAD|` or
///   `streaming=false` ever enters SQLite, persists exact `[333, 333]` with non-empty physical
///   `shim_instance_id`, preserves `333..=333` across a second reattach + completed prompt E
///   when left unfixed, AND atomically rebuilds `4,104/4,104` `streaming=false` once repaired!
/// - `R29-02`: Temporary SQLite `BEFORE INSERT` trigger blocking `unrecovered_turn_frame_gaps`
///   propagates `Err` to the recovery caller without mutating `pending_prompt_dispatches` or
///   cursor, so removing the trigger and reattaching persists `5..=261` and never finalizes
///   truncated D even after E completes.
/// - `R29-04`: After reproducing real `5..=261` gap (`2,048` bytes `streaming=true`), restoring
///   the original 513-frame journal byte-for-byte atomically rebuilds D to `4,104/4,104`
///   `streaming=false`, clears gap + journal, completes E, and remains `4,104` after restart!
/// - `R29-05`: Dead-shim exit ledger `latest_seq=8` + forged frames `9` / `9,10` appended to
///   journal -> fails closed with zero out-of-bounds tool rows and cursor strictly `<= 8`,
///   preserving `'prepared'` + journal + exit ledger until clean `5..=8` is restored.
/// - `R29-06`: Physical instance isolation — S1 gap `31..=31` survives S2 completing 18 prompts
///   (ring `1..=38`) and cold-reattaching S2; `clear_unrecovered_turn_frame_gap_covered`
///   rejects mismatched/empty generation or physical instance IDs.
#[cfg(unix)]
#[tokio::test]
async fn r29_01_02_03_04_05_06_comprehensive_regressions() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let uniq = Uuid::new_v4().simple().to_string();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r29_{}", &uniq[..8]));
    let work_dir = home_dir.join("work");
    let shims_dir = home_dir.join("shims");
    let db_path = home_dir.join("orbit.db");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    std::fs::create_dir_all(&shims_dir).expect("mkdir shims");

    let peer_script = home_dir.join("r29_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
with open(os.path.join(ctrl, "pids.log"), "a") as pf:
    pf.write(str(os.getpid()) + "\n")

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_for(flag):
    p = os.path.join(ctrl, flag)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            sys.exit(0)
        time.sleep(0.01)

d_count = 0
for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    mid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "r29_sess_1"}})
    elif method == "session/prompt":
        prompt_text = ""
        for blk in params.get("prompt") or []:
            if isinstance(blk, dict) and blk.get("type") == "text":
                prompt_text += blk.get("text", "")
        if "PROMPT_A" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r29_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-reply"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                with open(os.path.join(ctrl, "paused_ready"), "w") as f:
                    f.write("1")
                wait_for("unpause_stdin")
        elif "PROMPT_D" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            if os.path.exists(os.path.join(ctrl, "short_d_and_exit")):
                for part in ["DDD-head|", "DDD-middle|", "DDD-final"]:
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r29_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": part}}}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                time.sleep(0.05)
                sys.exit(0)
            for i in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r29_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{i:03}|"}}}})
            if os.path.exists(os.path.join(ctrl, "hold_d_end")):
                wait_for("release_d_end")
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r29_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-reply"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_S2_" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r29_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"S2-ok-{prompt_text}"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r29 peer");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r29_peer".into(),
            name: "R29 Real Shim ACP Peer".into(),
            description: "R29 regression peer".into(),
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
    .expect("register r29 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r29".into(),
        title: "R29 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r29".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r29_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r29".into(),
                "tok_r29".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r29_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r29/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false)
                .await
                .expect("connect pad");
            for _ in 0..10 {
                c_pad
                    .write_stdin_line(filler.clone())
                    .await
                    .expect("write pad");
            }
            drop(c_pad);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };
    let spawn_unknown_proxy =
        |front: std::path::PathBuf,
         back: std::path::PathBuf,
         force_unknown: Arc<std::sync::atomic::AtomicBool>| {
            let _ = std::fs::remove_file(&front);
            let listener = UnixListener::bind(&front).expect("bind r29 proxy");
            tokio::spawn(async move {
                while let Ok((client_stream, _)) = listener.accept().await {
                    let back_p = back.clone();
                    let fu = Arc::clone(&force_unknown);
                    tokio::spawn(async move {
                        let Ok(server_stream) = UnixStream::connect(&back_p).await else {
                            return;
                        };
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_in = Arc::clone(&c_write);
                        let fu_in = Arc::clone(&fu);
                        let t1 = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if fu_in.load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let keys: Vec<String> = v
                                        .get("idempotency_keys")
                                        .and_then(|k| k.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                                                .collect()
                                        })
                                        .unwrap_or_default();
                                    let entries: Vec<serde_json::Value> = keys
                                        .into_iter()
                                        .map(|k| {
                                            serde_json::json!({
                                                "idempotency_key": k,
                                                "status": { "state": "unknown" }
                                            })
                                        })
                                        .collect();
                                    let mut ack = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": entries,
                                        "supported": true,
                                    });
                                    if let Some(q) = qid {
                                        ack["query_id"] = q;
                                    }
                                    let mut out = ack.to_string();
                                    out.push('\n');
                                    let mut guard = c_write_in.lock().await;
                                    let _ = guard.write_all(out.as_bytes()).await;
                                    let _ = guard.flush().await;
                                    continue;
                                }
                                let mut buf = line;
                                buf.push('\n');
                                if s_write.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = s_write.flush().await;
                            }
                        });
                        let t2 = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let mut buf = line;
                                buf.push('\n');
                                let mut guard = c_write.lock().await;
                                if guard.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = guard.flush().await;
                            }
                        });
                        let _ = tokio::join!(t1, t2);
                    });
                }
            })
        };

    let expected_513: String = (1..=513).map(|i| format!("part{i:03}|")).collect();

    // =========================================================================================
    // 1. R29-01 (P0) + R29-03 (P1): Journal 5..=518 (including real END_RPC at 518) with ONLY
    //    frame 333 mutated `part329|` -> `DIFFBAD|` against intact live ring 262..=518.
    //    - Process 2 reattach + retry D: ZERO `DIFFBAD|` in SQLite, NEVER `streaming=false`,
    //      cursor < 333, EXACT gap `333..=333` with NON-EMPTY physical `shim_instance_id`.
    //    - Process 3 reattach keeping conflict unfixed + complete E: E finishes cleanly,
    //      gap `333..=333` stays intact (NEVER deleted), D still has ZERO `DIFFBAD|` & streaming=true.
    //    - Process 4 repair frame 333 back to `part329|` -> atomically rebuilds D to exact
    //      4,104/4,104 `streaming=false`, clears gap & journal!
    // =========================================================================================
    {
        let aid = "ag_r29_01_03_lockstep";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        let init_c = init_acp_shim(&back_sock).await;
        let real_inst_id = init_c.shim_instance_id().expect("real inst id").to_string();
        drop(init_c);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r29_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r29_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        // Let ALL 513 chunks AND real END_RPC (seq 518) enter the attribution journal!
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(518)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        assert_eq!(orig_journals[0].max_seq, Some(518));
        let intact_raw = std::fs::read_to_string(&orig_path).expect("read intact 5..=518");
        assert!(intact_raw.contains("part329|"));
        let tampered_raw = intact_raw.replacen("part329|", "DIFFBAD|", 1);
        assert_ne!(intact_raw, tampered_raw);

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        std::fs::write(&orig_path, &tampered_raw).expect("write tampered 333");
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        // Process 2: cold reattach + retry D -> MUST block DIFFBAD| and streaming=false!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p2 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D")
            }) && store2
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs2, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
        let turn_d = evs2
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let d_msgs2: Vec<(String, bool)> = evs2
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert!(
            !d_msgs2.iter().any(|(t, _)| t.contains("DIFFBAD|")),
            "R29-01: tampered DIFFBAD| MUST NEVER enter SQLite timeline!"
        );
        assert!(
            !d_msgs2.iter().any(|(_, st)| !*st),
            "R29-01: conflicted D MUST NEVER finalize as streaming=false!"
        );
        assert!(
            store2.get_agent_shim_cursor(aid).unwrap_or(0) < 333,
            "R29-01: shim cursor MUST stay < 333, got {:?}",
            store2.get_agent_shim_cursor(aid)
        );
        let gaps2 = store2.list_unrecovered_turn_frame_gaps(aid).expect("gaps2");
        assert_eq!(
            gaps2.len(),
            1,
            "R29-03: expected exact 1 conflict gap row, got {gaps2:?}"
        );
        assert_eq!(gaps2[0].turn_id, turn_d);
        assert_eq!(gaps2[0].gap_start_seq, 333);
        assert_eq!(gaps2[0].gap_end_seq, 333);
        assert_eq!(gaps2[0].shim_generation_id, gen_id);
        assert_eq!(
            gaps2[0].shim_instance_id, real_inst_id,
            "R29-03: conflict gap row MUST carry exact non-empty physical shim_instance_id"
        );

        // Process 3: keep conflict at 333 UNFIXED -> reattach + complete NEW prompt E!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E p3");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-reply"
                )
            }) && store3
                .get_agent(aid)
                .expect("get3")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps3 = store3.list_unrecovered_turn_frame_gaps(aid).expect("gaps3");
        assert_eq!(
            gaps3.len(),
            1,
            "R29-03: unfixed conflict 333..=333 MUST NOT be cleared on reattach + E, got {gaps3:?}"
        );
        assert_eq!((gaps3[0].gap_start_seq, gaps3[0].gap_end_seq), (333, 333));
        assert_eq!(gaps3[0].shim_instance_id, real_inst_id);
        let (evs3, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3 final");
        assert!(
            !evs3.iter().any(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, .. } if text.contains("DIFFBAD|"))),
            "R29-03: DIFFBAD| MUST still be absent after E"
        );
        assert!(
            !evs3
                .iter()
                .any(|e| e.turn_id.as_deref() == Some(turn_d.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            streaming: false,
                            ..
                        }
                    )),
            "R29-03: D MUST still remain streaming=true while 333 conflict is unfixed"
        );

        // Process 4: repair frame 333 back to `part329|` -> atomic rebuild to exact 4,104/4,104!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        std::fs::write(&orig_path, &intact_raw).expect("repair frame 333");
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4 repaired");
        let dl_p4 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p4 {
            if store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4")
                .is_empty()
            {
                let (evs, _) = store4.fetch_timeline_since(aid, 0, 100).expect("tl4");
                if evs.iter().any(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == &expected_513
                        )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4 final")
                .is_empty(),
            "R29-03/R29-04: repaired conflict must clear gap atomically after rebuild"
        );
        let (evs4, _) = store4.fetch_timeline_since(aid, 0, 100).expect("tl4 final");
        let d_final4: Vec<(String, bool)> = evs4
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_final4.len(), 1);
        assert!(!d_final4[0].1 && d_final4[0].0 == expected_513);
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch4, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R29-02 (P0) + R29-04 (P1):
    //    - Trigger rejecting INSERT INTO `unrecovered_turn_frame_gaps` MUST propagate Err and
    //      preserve all recovery evidence (never swallow with `unwrap_or(true)`!).
    //    - Dropping trigger -> Process 3 persists `5..=261`, keeps D at 2,048 `streaming=true`.
    //    - Restoring intact 513-frame journal before Process 4 -> atomically rebuilds D to
    //      exact 4,104/4,104 `streaming=false`, clears gap & journal, completes E, and remains
    //      4,104 `streaming=false` across Process 5 restart!
    // =========================================================================================
    {
        let aid = "ag_r29_02_04_trigger_and_rebuild";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r29_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r29_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(518)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        let backup_journal_bytes = std::fs::read(&orig_path).expect("backup intact journal");

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        // Delete the sole journal so 5..=261 is genuinely irrecoverable!
        std::fs::remove_file(&orig_path).expect("delete journal");
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        // R29-02: Install SQLite trigger rejecting INSERT into `unrecovered_turn_frame_gaps`!
        {
            let status = std::process::Command::new("python3")
                .arg("-c")
                .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(\"CREATE TRIGGER r29_02_block_gap_insert BEFORE INSERT ON unrecovered_turn_frame_gaps BEGIN SELECT RAISE(ABORT, 'r29_02_simulated_gap_insert_failure'); END;\"); c.commit(); c.close()")
                .arg(&db_path)
                .status()
                .expect("install sqlite trigger");
            assert!(status.success(), "install sqlite trigger failed");
        }
        let (store_fault, orch_fault) = build_orch(&db_path, &home_dir).await;
        let ag_fault = store_fault.get_agent(aid).expect("get").expect("ag");
        let g_fault = orch_fault.bump_generation(aid).await;
        let fault_res = orch_fault
            .spawn_and_wire_driver(
                &ag_fault,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g_fault,
            )
            .await;
        assert!(
            fault_res.is_err(),
            "R29-02: gap INSERT failure MUST propagate Err to recovery caller instead of Ok!"
        );
        assert_eq!(
            store_fault
                .get_pending_prompt_dispatch(aid, &msg_id_d)
                .expect("get prep")
                .expect("prep preserved")
                .state,
            "prepared",
            "R29-02: failed gap persistence MUST leave pending_prompt_dispatches as 'prepared'"
        );
        assert_eq!(store_fault.get_agent_shim_cursor(aid), Some(4));
        assert!(
            store_fault
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps")
                .is_empty()
        );
        drop(orch_fault);
        drop(store_fault);

        // Remove trigger -> Process 3 reattaches, persists 5..=261, retries D -> 2,048 streaming=true!
        {
            let status = std::process::Command::new("python3")
                .arg("-c")
                .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript('DROP TRIGGER r29_02_block_gap_insert;'); c.commit(); c.close()")
                .arg(&db_path)
                .status()
                .expect("drop sqlite trigger");
            assert!(status.success(), "drop sqlite trigger failed");
        }
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3 after trigger removed");
        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p3");
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p3 {
            let (evs, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D")
            }) && evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: true,
                        ..
                    } if text.starts_with("part259|") && text.len() == 2040
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps3 = store3.list_unrecovered_turn_frame_gaps(aid).expect("gaps3");
        assert_eq!(gaps3.len(), 1);
        assert_eq!((gaps3[0].gap_start_seq, gaps3[0].gap_end_seq), (5, 262));
        let (evs3, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3");
        let turn_d = evs3
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let d_msgs3: Vec<(String, bool)> = evs3
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_msgs3.len(), 1);
        assert!(
            d_msgs3[0].1 && d_msgs3[0].0.len() == 2040,
            "R29-02: D MUST stay 2,040 streaming=true after trigger recovery, got len={} streaming={}",
            d_msgs3[0].0.len(),
            d_msgs3[0].1
        );

        // R29-04: Restore intact 513-frame journal byte-for-byte before Process 4 -> atomic rebuild!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        std::fs::write(&orig_path, &backup_journal_bytes).expect("restore intact 513 journal");

        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4 rebuild");
        orch4
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E p4");
        let dl_p4 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p4 {
            if store4.get_agent_shim_cursor(aid).unwrap_or(0) >= 520
                && store4
                    .list_unrecovered_turn_frame_gaps(aid)
                    .expect("gaps4")
                    .is_empty()
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                let (evs, _) = store4.fetch_timeline_since(aid, 0, 100).expect("tl4");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "EEE-reply"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4")
                .is_empty(),
            "R29-04: gap row must be cleared atomically after rebuild"
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty(),
            "R29-04: attribution journals must be cleaned up after atomic rebuild commit"
        );
        assert!(store4.get_agent_shim_cursor(aid).unwrap_or(0) >= 520);
        let (evs4, _) = store4.fetch_timeline_since(aid, 0, 100).expect("tl4 final");
        let d_msgs4: Vec<(String, bool)> = evs4
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_msgs4.len(), 1, "R29-04: D must have 1 rebuilt row");
        assert!(
            !d_msgs4[0].1 && d_msgs4[0].0.len() == 4104 && d_msgs4[0].0 == expected_513,
            "R29-04: D MUST atomically rebuild to 4,104/4,104 streaming=false, got len={} streaming={}",
            d_msgs4[0].0.len(),
            d_msgs4[0].1
        );

        // Process 5 restart -> D permanently remains 4,104/4,104 streaming=false!
        detach_daemon_keep_shim(orch4, aid).await;
        drop(store4);
        let (store5, orch5) = build_orch(&db_path, &home_dir).await;
        let ag5 = store5.get_agent(aid).expect("get5").expect("ag5");
        let g5 = orch5.bump_generation(aid).await;
        orch5
            .spawn_and_wire_driver(
                &ag5,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g5,
            )
            .await
            .expect("reattach p5");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        let (evs5, _) = store5.fetch_timeline_since(aid, 0, 100).expect("tl5");
        let d_msgs5: Vec<(String, bool)> = evs5
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_msgs5.len(), 1);
        assert!(!d_msgs5[0].1 && d_msgs5[0].0 == expected_513);

        detach_daemon_keep_shim(orch5, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 3. R29-05 (P1): Dead-shim offline recovery with exit watermark `latest_seq=8` and forged
    //    trailing frame 9 (and 9, 10) appended to the journal -> MUST fail closed with ZERO
    //    out-of-bounds tool events and cursor strictly <= 8!
    // =========================================================================================
    {
        let aid = "ag_r29_05_exit_upper_bound";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        let init_c = init_acp_shim(&back_sock).await;
        let inst_1 = init_c.shim_instance_id().expect("inst1").to_string();
        drop(init_c);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r29_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r29_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("short_d_and_exit"), "1").expect("short_d_and_exit");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let _ = tokio::time::timeout(std::time::Duration::from_secs(10), shim_task).await;
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        let _ = std::fs::remove_file(&front_sock);
        let _ = std::fs::remove_file(&back_sock);

        let journals = orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(journals.len(), 1);
        let j_path = journals[0].path.clone();
        let intact_journal = std::fs::read_to_string(&j_path).expect("read intact 5..=8");
        let forged_frame_9 =
            serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Frame {
                frame: orbit_shim::ShimFrame::StdoutLine {
                    line: serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "r29_sess_1",
                            "update": {
                                "sessionUpdate": "tool_call",
                                "toolCallId": "forged_tc_9",
                                "title": "after-authoritative-exit",
                                "kind": "execute",
                                "status": "completed",
                                "rawInput": { "command": "echo after-authoritative-exit" }
                            }
                        }
                    })
                    .to_string(),
                    seq: Some(9),
                },
            })
            .expect("frame 9");
        let forged_frame_10 =
            serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Frame {
                frame: orbit_shim::ShimFrame::StdoutLine {
                    line: serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": "r29_sess_1",
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": { "type": "text", "text": "FORGED_10" }
                            }
                        }
                    })
                    .to_string(),
                    seq: Some(10),
                },
            })
            .expect("frame 10");

        // Insert forged frame 9 before exit_preserved (preserving original exit metadata!)
        let mut lines_with_9: Vec<String> = Vec::new();
        let mut inserted_9 = false;
        for line in intact_journal.lines() {
            if !inserted_9 && line.contains("exit_preserved") {
                lines_with_9.push(forged_frame_9.clone());
                inserted_9 = true;
            }
            lines_with_9.push(line.to_string());
        }
        if !inserted_9 {
            lines_with_9.push(forged_frame_9.clone());
        }
        std::fs::write(&j_path, lines_with_9.join("\n") + "\n").expect("write forged 9");

        force_unknown.store(false, std::sync::atomic::Ordering::Release);
        drop(orch);
        drop(store);

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        for attempt in 0..2 {
            if attempt == 1 {
                let mut lines_with_9_10 = lines_with_9.clone();
                lines_with_9_10.insert(
                    lines_with_9_10.len().saturating_sub(1),
                    forged_frame_10.clone(),
                );
                std::fs::write(&j_path, lines_with_9_10.join("\n") + "\n")
                    .expect("write forged 9+10");
            }
            let oob_err = orch2
                .send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
                .expect_err("R29-05: forged frame > exit watermark 8 MUST fail closed");
            assert!(
                oob_err.to_string().contains("out-of-bounds"),
                "R29-05: error must explain out-of-bounds frame, got {oob_err}"
            );
            assert_eq!(store2.get_agent_shim_cursor(aid), Some(4));
            let (evs_bad, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl");
            assert!(
                !evs_bad.iter().any(|e| matches!(
                    &e.payload,
                    TimelinePayload::ToolCall { call_id, .. } if call_id == "forged_tc_9"
                )),
                "R29-05: forged frame 9 tool call MUST NEVER enter SQLite!"
            );
            assert_eq!(
                store2
                    .get_pending_prompt_dispatch(aid, &msg_id_d)
                    .expect("get prep")
                    .expect("prep kept")
                    .state,
                "prepared"
            );
            assert!(j_path.exists());
            assert!(
                orbit_shim::exit_ledger_file_path(&shims_dir, &inst_1).exists()
                    || orbit_shim::exit_ledger_file_path(&home_dir, &inst_1).exists()
            );
        }

        // Restore exact in-bounds 5..=8 journal -> recovers exact 29/29 bytes with cursor == 8!
        std::fs::write(&j_path, &intact_journal).expect("restore clean 5..=8");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("clean 5..=8 recovery");
        assert_eq!(store2.get_agent_shim_cursor(aid), Some(8));
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );

        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
    }

    // =========================================================================================
    // 4. R29-06 (P1): Physical instance isolation — S1 gap `31..=31` MUST NEVER be cleared
    //    by new physical instance S2 producing frames `1..=38` and cold-reattaching S2!
    // =========================================================================================
    {
        let aid = "ag_r29_06_physical_inst_isolation";
        let ctrl_s2 = home_dir.join(format!("ctrl_{aid}_s2"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock_s2 = orch.shim_socket_path("a", aid).expect("sock s2");

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r29_sess_1")).expect("upsert");
        let gen_s1 = format!("gen_{aid}_s1");
        let inst_s1 = format!("shinst_{aid}_s1");
        let turn_d_s1 = format!("turn_d_{aid}_s1");
        store
            .reset_agent_shim_generation_with_instance(aid, &gen_s1, &inst_s1)
            .expect("gen s1");
        store
            .append_timeline_event(
                aid,
                1,
                Some(&turn_d_s1),
                TimelinePayload::UserPrompt {
                    message_id: format!("u_d_{aid}_s1"),
                    text: "PROMPT_D_S1".into(),
                    badges: Vec::new(),
                },
            )
            .expect("up s1");
        store
            .append_timeline_event(
                aid,
                1,
                Some(&turn_d_s1),
                TimelinePayload::AssistantMessage {
                    item_id: format!("acp_msg_{turn_d_s1}_1"),
                    text: "X".repeat(4096),
                    streaming: true,
                },
            )
            .expect("partial s1");
        store
            .record_unrecovered_turn_frame_gap(&orbit_store::StoredTurnFrameGap {
                agent_id: aid.into(),
                turn_id: turn_d_s1.clone(),
                shim_generation_id: gen_s1.clone(),
                shim_instance_id: inst_s1.clone(),
                gap_start_seq: 31,
                gap_end_seq: 31,
                reason: "S1 missing frame 31".into(),
                expected_frame_sha256: None,
                rejected_frame_sha256: None,
                reconcile_after_shim_seq: 30,
                confirmed_open_segment: orbit_store::GapOpenSegmentSnapshotState::ConfirmedNone,
            })
            .expect("record s1 gap 31..=31");

        // Direct store-level isolation checks (`clear_unrecovered_turn_frame_gap_covered`)
        assert_eq!(
            store
                .clear_unrecovered_turn_frame_gap_covered(aid, &turn_d_s1, &gen_s1, "", 1, 38)
                .expect("empty inst"),
            0,
            "R29-06: empty shim_instance_id MUST delete 0 rows"
        );
        assert_eq!(
            store
                .clear_unrecovered_turn_frame_gap_covered(
                    aid,
                    &turn_d_s1,
                    &gen_s1,
                    "shinst_other",
                    1,
                    38,
                )
                .expect("wrong inst"),
            0,
            "R29-06: wrong physical shim_instance_id MUST delete 0 rows"
        );
        assert_eq!(
            store
                .clear_unrecovered_turn_frame_gap_covered(
                    aid,
                    &turn_d_s1,
                    "gen_other",
                    &inst_s1,
                    1,
                    38,
                )
                .expect("wrong gen"),
            0,
            "R29-06: wrong shim_generation_id MUST delete 0 rows"
        );

        // Start brand-new physical shim S2 with different physical instance ID, run 18 prompts
        // producing S2 ring frames `1..=38`, then cold-reattach S2 -> S1 gap `31..=31` MUST stay!
        let shim_s2 = spawn_real_acp_shim(aid, &ctrl_s2, &sock_s2);
        wait_sock(&sock_s2).await;
        let init_s2 = init_acp_shim(&sock_s2).await;
        let inst_s2 = init_s2.shim_instance_id().expect("inst s2").to_string();
        assert_ne!(inst_s2, inst_s1);
        drop(init_s2);

        let gen_s2 = format!("gen_{aid}_s2");
        store
            .reset_agent_shim_generation_with_instance(aid, &gen_s2, &inst_s2)
            .expect("gen s2");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_s2, 2)
            .expect("cur s2");
        let g_s2 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r29_sess_1".into()),
            None,
            false,
            None,
            true,
            g_s2,
        )
        .await
        .expect("attach s2");

        for i in 1..=18u32 {
            orch.send_prompt_with_options(
                aid,
                format!("PROMPT_S2_{i}"),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_s2_{aid}_{i}")),
            )
            .await
            .expect("send s2 prompt");
            let expected_reply = format!("S2-ok-PROMPT_S2_{i}");
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 200).expect("tl s2");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == &expected_reply
                    )
                }) && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
        }
        assert!(
            store.get_agent_shim_cursor(aid).unwrap_or(0) >= 38,
            "expected S2 ring/cursor >= 38, got {:?}",
            store.get_agent_shim_cursor(aid)
        );
        assert_eq!(
            store
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps before s2 reattach")
                .len(),
            1
        );

        // Cold-reattach S2 with S2 ring covering 1..=38 -> S1's `31..=31` MUST survive intact!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store_s2b, orch_s2b) = build_orch(&db_path, &home_dir).await;
        let ag_s2b = store_s2b.get_agent(aid).expect("get s2b").expect("ag s2b");
        let g_s2b = orch_s2b.bump_generation(aid).await;
        orch_s2b
            .spawn_and_wire_driver(
                &ag_s2b,
                std::path::PathBuf::from("true"),
                Some("r29_sess_1".into()),
                None,
                false,
                None,
                true,
                g_s2b,
            )
            .await
            .expect("cold reattach s2");
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;

        let gaps_after_s2 = store_s2b
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("gaps after s2 reattach");
        assert_eq!(
            gaps_after_s2.len(),
            1,
            "R29-06: S2 frames 1..=38 MUST NEVER delete S1's 31..=31 gap, got {gaps_after_s2:?}"
        );
        assert_eq!(gaps_after_s2[0].turn_id, turn_d_s1);
        assert_eq!(gaps_after_s2[0].shim_generation_id, gen_s1);
        assert_eq!(gaps_after_s2[0].shim_instance_id, inst_s1);
        assert_eq!(
            (gaps_after_s2[0].gap_start_seq, gaps_after_s2[0].gap_end_seq),
            (31, 31)
        );
        let (evs_s2b, _) = store_s2b.fetch_timeline_since(aid, 0, 200).expect("tl s2b");
        let s1_open = evs_s2b.iter().any(|e| {
            e.turn_id.as_deref() == Some(turn_d_s1.as_str())
                && matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: true,
                        ..
                    } if text.len() == 4096
                )
        });
        assert!(
            s1_open,
            "R29-06: S1's 4,096-byte open reply MUST remain streaming=true"
        );

        detach_daemon_keep_shim(orch_s2b, aid).await;
        kill_shim_path(&sock_s2, &ctrl_s2, shim_s2).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end real-shim regression covering ALL THREE Round 30 findings (`R30-01`, `R30-02`,
/// `R30-03`):
/// - `R30-03` (P1): On frame-333 conflict, independent SQLite read immediately verifies
///   `confirmed_shim_cursor == 4`, ZERO post-conflict/unconfirmed rows (`>= 5` / `>= 333` /
///   `source_shim_seq=518` / `part259|..part513|` / `DIFFBAD|`) for conflicted turn D, while
///   unrelated subsequent turns (`PROMPT_F_1..48`, `PROMPT_E`) complete normally!
/// - `R30-01` (P0): Persisted conflict gap stores structured `(expected_frame_sha256,
///   rejected_frame_sha256, reconcile_after_shim_seq)`. After 48 follow-up turns naturally
///   evict frame 333 out of the surviving shim's 256-frame ring (`359..=614`), cold reattach
///   with the unmodified tampered journal STILL rejects it (0 `DIFFBAD` in SQLite/FTS, gap &
///   journal intact, cursor 4), whereas repairing ONLY frame 333 back to `part329|` atomically
///   rebuilds D to exact 4,104 bytes (`SHA-256 = 910c534c...`, FTS `DIFFBAD == 0`)!
/// - `R30-02` (P0): Multi-segment turn D (`_1 = "D-confirmed-before-gap"` 22B + completed tool
///   confirmed `<= cursor 6`, then gap `7..=264` in second segment) rebuilds `_2` (4,104B)
///   strictly in `source_shim_seq > 6` while preserving exact `seq`, `item_id`, text, and FTS
///   of confirmed `_1` and tool row, matching the no-gap control 100% across cold restarts!
#[cfg(unix)]
#[tokio::test]
async fn r30_01_02_03_comprehensive_regressions() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use sha2::{Digest, Sha256};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r30_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    let peer_script = home_dir.join("r30_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
d_count = 0

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_for(flag):
    path = os.path.join(ctrl, flag)
    while not os.path.exists(path):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            sys.exit(0)
        time.sleep(0.01)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    mid = msg.get("id")
    if method == "r30/backpressure_pad":
        continue
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "r30_sess_1"}})
    elif method == "session/prompt":
        prompt_text = ""
        for item in msg.get("params", {}).get("prompt", []):
            if isinstance(item, dict) and item.get("type") == "text":
                prompt_text += item.get("text", "")
        if "PROMPT_A" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-ok"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                with open(os.path.join(ctrl, "paused_ready"), "w") as f:
                    f.write("1")
                wait_for("unpause_stdin")
        elif "PROMPT_D_MULTI" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            # Frame 5: confirmed Segment 1 (`_1`, 22 bytes)
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "D-confirmed-before-gap"}}}})
            # Frame 6: completed tool call (finalizes `_1` and advances confirmed cursor to 6!)
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "tool_call", "toolCallId": "tc_r30_1", "title": "confirmed-pre-gap-tool", "kind": "execute", "status": "completed", "rawInput": {"command": "echo pre-gap"}}}})
            if os.path.exists(os.path.join(ctrl, "wait_for_seg2")):
                wait_for("allow_seg2")
            # Frames 7..=519: 513 chunks for Segment 2 (`_2`, 4,104 bytes)
            for idx in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}}})
            # Frame 520: END_RPC
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            for idx in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-reply"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_F_" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r30_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"F-reply-{prompt_text}"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r30 peer");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r30_peer".into(),
            name: "R30 Real Shim ACP Peer".into(),
            description: "R30 regression peer".into(),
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
    .expect("register r30 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r30".into(),
        title: "R30 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r30".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r30_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r30".into(),
                "tok_r30".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r30_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r30/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false)
                .await
                .expect("connect pad");
            for _ in 0..10 {
                c_pad
                    .write_stdin_line(filler.clone())
                    .await
                    .expect("write pad");
            }
            drop(c_pad);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };
    let spawn_unknown_proxy =
        |front: std::path::PathBuf,
         back: std::path::PathBuf,
         force_unknown: Arc<std::sync::atomic::AtomicBool>| {
            let _ = std::fs::remove_file(&front);
            let listener = UnixListener::bind(&front).expect("bind r30 proxy");
            tokio::spawn(async move {
                while let Ok((client_stream, _)) = listener.accept().await {
                    let back_p = back.clone();
                    let fu = Arc::clone(&force_unknown);
                    tokio::spawn(async move {
                        let Ok(server_stream) = UnixStream::connect(&back_p).await else {
                            return;
                        };
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_in = Arc::clone(&c_write);
                        let fu_in = Arc::clone(&fu);
                        let t1 = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if fu_in.load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let keys: Vec<String> = v
                                        .get("idempotency_keys")
                                        .and_then(|k| k.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                                                .collect()
                                        })
                                        .unwrap_or_default();
                                    let entries: Vec<serde_json::Value> = keys
                                        .into_iter()
                                        .map(|k| {
                                            serde_json::json!({
                                                "idempotency_key": k,
                                                "status": { "state": "unknown" }
                                            })
                                        })
                                        .collect();
                                    let mut ack = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": entries,
                                        "supported": true,
                                    });
                                    if let Some(q) = qid {
                                        ack["query_id"] = q;
                                    }
                                    let mut out = ack.to_string();
                                    out.push('\n');
                                    let mut guard = c_write_in.lock().await;
                                    let _ = guard.write_all(out.as_bytes()).await;
                                    let _ = guard.flush().await;
                                    continue;
                                }
                                let mut buf = line;
                                buf.push('\n');
                                if s_write.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = s_write.flush().await;
                            }
                        });
                        let t2 = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let mut buf = line;
                                buf.push('\n');
                                let mut guard = c_write.lock().await;
                                if guard.write_all(buf.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = guard.flush().await;
                            }
                        });
                        let _ = tokio::join!(t1, t2);
                    });
                }
            })
        };

    let independent_fts_count = |db: &std::path::Path, aid: &str, needle: &str| -> usize {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT COUNT(*) FROM timeline_events_fts WHERE agent_id = ? AND timeline_events_fts MATCH ?', (sys.argv[2], f'\"{sys.argv[3]}\"')).fetchone(); print(r[0]); c.close()")
            .arg(db)
            .arg(aid)
            .arg(needle)
            .output()
            .expect("sqlite fts query");
        assert!(
            out.status.success(),
            "fts query failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse::<usize>()
            .expect("parse fts count")
    };

    let independent_turn_source_seqs = |db: &std::path::Path,
                                        aid: &str,
                                        tid: &str|
     -> Vec<(i64, String, i64, String)> {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import json, sqlite3, sys; c = sqlite3.connect(sys.argv[1]); rows = c.execute('SELECT seq, COALESCE(event_type, \"\"), COALESCE(source_shim_seq, 0), payload_json FROM timeline_events WHERE agent_id = ? AND turn_id = ? ORDER BY seq ASC', (sys.argv[2], sys.argv[3])).fetchall(); print(json.dumps(rows)); c.close()")
            .arg(db)
            .arg(aid)
            .arg(tid)
            .output()
            .expect("sqlite turn rows query");
        assert!(
            out.status.success(),
            "turn rows query failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice(&out.stdout).expect("parse turn rows json")
    };

    let expected_513: String = (1..=513).map(|i| format!("part{i:03}|")).collect();
    let expected_513_sha = {
        let mut h = Sha256::new();
        h.update(expected_513.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_513_sha,
        "910c534cbec578a086a67b86a5cd7150d33a2247f422922e1e1b20059a82a93f"
    );

    // =========================================================================================
    // 1. R30-03 (P1) + R30-01 (P0):
    //    - Frame 333 conflict (journal `DIFFBAD|` vs live ring `part329|`) -> Process 2
    //      records exact gap `333..=333` with authoritative `expected_frame_sha256` &
    //      `rejected_frame_sha256`, freezes cursor at 4, and writes ZERO post-conflict/
    //      unconfirmed `timeline_events` rows (`>= 5` / `>= 333` / `518`) for turn D!
    //    - Run 48 follow-up prompts (`PROMPT_F_1..48`) so frame 333 naturally exits the 256-
    //      frame live shim ring (`359..=614`) while keeping the tampered journal unmodified!
    //    - Process 3 cold reattach with unmodified tampered journal + `PROMPT_E` -> MUST
    //      reject tampered journal (0 `DIFFBAD` in SQLite & FTS, gap & journal preserved,
    //      cursor stays 4, `PROMPT_E` completes cleanly)!
    //    - Process 4 repair ONLY frame 333 back to `part329|` -> MUST rebuild exact 4,104B
    //      (`SHA-256 = 910c534c...`, `streaming=false`, FTS `DIFFBAD == 0`, gap & journal 0)!
    // =========================================================================================
    {
        let aid = "ag_r30_01_03_evicted_conflict";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        let init_c = init_acp_shim(&back_sock).await;
        let real_inst_id = init_c.shim_instance_id().expect("real inst id").to_string();
        drop(init_c);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r30_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r30_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(518)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        let intact_raw = std::fs::read_to_string(&orig_path).expect("read intact 5..=518");
        let tampered_raw = intact_raw.replacen("part329|", "DIFFBAD|", 1);
        assert_ne!(intact_raw, tampered_raw);

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        std::fs::write(&orig_path, &tampered_raw).expect("write tampered 333");
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        // Process 2: Cold reattach + retry D -> verify R30-03 immediately via independent SQLite!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p2 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D")
            }) && store2
                .get_agent(aid)
                .expect("get2")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        // R30-03 assertions on independent SQLite connection!
        let ind_store2 = OrbitStore::open(&db_path).expect("ind store 2");
        assert_eq!(
            ind_store2.get_agent_shim_cursor(aid),
            Some(4),
            "R30-03: persisted shim cursor MUST stay frozen at 4"
        );
        let gaps2 = ind_store2
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("gaps2");
        assert_eq!(gaps2.len(), 1);
        let turn_d = gaps2[0].turn_id.clone();
        assert_eq!((gaps2[0].gap_start_seq, gaps2[0].gap_end_seq), (333, 333));
        assert_eq!(gaps2[0].shim_instance_id, real_inst_id);
        assert_eq!(gaps2[0].reconcile_after_shim_seq, 4);
        let exp_333_sha = gaps2[0]
            .expected_frame_sha256
            .clone()
            .expect("R30-01: expected_frame_sha256 MUST be persisted");
        let rej_333_sha = gaps2[0]
            .rejected_frame_sha256
            .clone()
            .expect("R30-01: rejected_frame_sha256 MUST be persisted");
        assert_eq!(exp_333_sha.len(), 64);
        assert_eq!(rej_333_sha.len(), 64);
        assert_ne!(exp_333_sha, rej_333_sha);

        let d_rows2 = independent_turn_source_seqs(&db_path, aid, &turn_d);
        for (seq, ev_type, src_seq, payload_json) in &d_rows2 {
            assert!(
                *src_seq < 5,
                "R30-03: independent SQLite MUST NOT contain any post-conflict/unconfirmed row for D (seq={seq}, type={ev_type}, source_shim_seq={src_seq})"
            );
            assert_ne!(
                ev_type, "assistant_message",
                "R30-03: conflicted turn D MUST NOT write partial post-conflict assistant_message to SQLite (payload={payload_json})"
            );
            assert!(
                !payload_json.contains("part513|") && !payload_json.contains("DIFFBAD|"),
                "R30-03: post-conflict text leaked into SQLite: {payload_json}"
            );
        }
        assert_eq!(independent_fts_count(&db_path, aid, "DIFFBAD"), 0);
        drop(ind_store2);

        // Advance the real surviving shim ring past frame 333 with 48 normal follow-up prompts!
        for i in 1..=48u32 {
            let ptext = format!("PROMPT_F_{i}");
            let expected_f = format!("F-reply-{ptext}");
            orch2
                .send_prompt_with_options(
                    aid,
                    ptext,
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_f_{aid}_{i}")),
                )
                .await
                .expect("send F");
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_f {
                let (evs, _) = store2.fetch_timeline_since(aid, 0, 400).expect("tl f");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == &expected_f
                    )
                }) && store2
                    .get_agent(aid)
                    .expect("get f")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        }
        // Verify frame 333 has naturally exited the surviving shim's 256-frame ring!
        let ring_after_48 = ShimClient::query_reattach_state(&back_sock)
            .await
            .expect("query ring after 48");
        assert!(
            ring_after_48.earliest_buffered_seq > 333,
            "R30-01 precondition: frame 333 MUST have naturally exited live ring, got earliest={}",
            ring_after_48.earliest_buffered_seq
        );
        assert_eq!(
            std::fs::read_to_string(&orig_path).expect("tampered still intact"),
            tampered_raw,
            "R30-01 precondition: journal on disk MUST still be the unmodified tampered file"
        );

        // Process 3 (R30-01 Branch a): Cold reattach with UNMODIFIED tampered journal after
        // frame 333 naturally exited the ring -> MUST STILL reject `DIFFBAD|`!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E p3");
        let dl_e3 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_e3 {
            let (evs, _) = store3.fetch_timeline_since(aid, 0, 500).expect("tl3");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-reply"
                )
            }) && store3
                .get_agent(aid)
                .expect("get3")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let ind_store3 = OrbitStore::open(&db_path).expect("ind store 3");
        assert_eq!(
            ind_store3.get_agent_shim_cursor(aid),
            Some(4),
            "R30-01: cursor MUST stay frozen at 4 while tampered journal is unfixed"
        );
        let gaps3 = ind_store3
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("gaps3");
        assert_eq!(
            gaps3.len(),
            1,
            "R30-01: gap 333..=333 MUST remain persisted after ring eviction + unfixed journal"
        );
        assert_eq!(
            gaps3[0].expected_frame_sha256.as_deref(),
            Some(exp_333_sha.as_str())
        );
        assert_eq!(
            gaps3[0].rejected_frame_sha256.as_deref(),
            Some(rej_333_sha.as_str())
        );
        assert!(
            orig_path.exists(),
            "R30-01: recovery journal MUST be retained while conflict is unresolved"
        );
        assert_eq!(
            independent_fts_count(&db_path, aid, "DIFFBAD"),
            0,
            "R30-01: FTS MUST NEVER index DIFFBAD|"
        );
        let d_rows3 = independent_turn_source_seqs(&db_path, aid, &turn_d);
        assert!(
            !d_rows3
                .iter()
                .any(|(_, t, _, p)| t == "assistant_message" || p.contains("DIFFBAD|")),
            "R30-01: unmodified tampered journal MUST NEVER publish DIFFBAD| into D: {d_rows3:?}"
        );
        drop(ind_store3);

        // Process 4 (R30-01 Branch b): Repair ONLY frame 333 back to `part329|` while frame
        // 333 is STILL evicted from live ring -> MUST pass digest verification and rebuild
        // exact 4,104 bytes with SHA-256 `910c534c...`!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        std::fs::write(&orig_path, &intact_raw).expect("repair frame 333");
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4 repaired");
        let dl_p4 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p4 {
            if store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4")
                .is_empty()
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                let (evs, _) = store4.fetch_timeline_since(aid, 0, 500).expect("tl4");
                if evs.iter().any(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == &expected_513
                        )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let ind_store4 = OrbitStore::open(&db_path).expect("ind store 4");
        assert!(
            ind_store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4")
                .is_empty(),
            "R30-01 control: repaired frame 333 matching expected_frame_sha256 MUST clear gap"
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty(),
            "R30-01 control: journals MUST be cleaned after verified atomic commit"
        );
        let (evs4, _) = ind_store4.fetch_timeline_since(aid, 0, 500).expect("tl4");
        let d_final4: Vec<(String, bool)> = evs4
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_final4.len(), 1);
        assert!(!d_final4[0].1);
        assert_eq!(d_final4[0].0.len(), 4104);
        let actual_sha = {
            let mut h = Sha256::new();
            h.update(d_final4[0].0.as_bytes());
            format!("{:x}", h.finalize())
        };
        assert_eq!(actual_sha, expected_513_sha);
        assert_eq!(independent_fts_count(&db_path, aid, "DIFFBAD"), 0);
        assert!(independent_fts_count(&db_path, aid, "part329") >= 1);
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );
        drop(ind_store4);

        detach_daemon_keep_shim(orch4, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R30-02 (P0): Multi-segment turn D (`_1 = "D-confirmed-before-gap"` 22B + completed
    //    tool `tc_r30_1` confirmed `<= cursor 6`, then gap `7..=264` in second segment):
    //    - No-gap control confirms `_1` (22B, FTS=1) < tool < `_2` (4,104B, FTS=1).
    //    - Gap + rebuild restores `_2` (4,104B) at `seq > tool` while preserving exact `seq`,
    //      `_1` ID, 22-byte text, and FTS=1 of confirmed first segment across cold restarts!
    // =========================================================================================
    {
        // (a) No-gap control
        let aid_ctl = "ag_r30_02_control";
        let ctrl_ctl = home_dir.join(format!("ctrl_{aid_ctl}"));
        let (store_ctl, orch_ctl) = build_orch(&db_path, &home_dir).await;
        let sock_ctl = orch_ctl.shim_socket_path("a", aid_ctl).expect("sock ctl");
        let gen_ctl = format!("gen_{aid_ctl}");
        let shim_ctl = spawn_real_acp_shim(aid_ctl, &ctrl_ctl, &sock_ctl);
        wait_sock(&sock_ctl).await;
        drop(init_acp_shim(&sock_ctl).await);
        let ag_ctl = mk_agent(aid_ctl);
        store_ctl
            .upsert_agent(&ag_ctl, Some("r30_sess_1"))
            .expect("upsert ctl");
        store_ctl
            .reset_agent_shim_generation(aid_ctl, &gen_ctl)
            .expect("gen ctl");
        store_ctl
            .set_agent_shim_cursor_for_generation(aid_ctl, &gen_ctl, 2)
            .expect("cur 2 ctl");
        let g_ctl = orch_ctl.bump_generation(aid_ctl).await;
        orch_ctl
            .spawn_and_wire_driver(
                &ag_ctl,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g_ctl,
            )
            .await
            .expect("attach ctl");
        orch_ctl
            .send_prompt_with_options(
                aid_ctl,
                "PROMPT_A".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_a_{aid_ctl}")),
            )
            .await
            .expect("send A ctl");
        let dl_ca = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_ca {
            if store_ctl.get_agent_shim_cursor(aid_ctl) == Some(4)
                && store_ctl
                    .get_agent(aid_ctl)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        orch_ctl
            .send_prompt_with_options(
                aid_ctl,
                "PROMPT_D_MULTI".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_d_{aid_ctl}")),
            )
            .await
            .expect("send D_MULTI ctl");
        let dl_cd = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_cd {
            if store_ctl.get_agent_shim_cursor(aid_ctl).unwrap_or(0) >= 520
                && store_ctl
                    .get_agent(aid_ctl)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs_ctl, _) = store_ctl
            .fetch_timeline_since(aid_ctl, 0, 100)
            .expect("tl ctl");
        let turn_d_ctl = evs_ctl
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D_MULTI" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn D ctl");
        let ctl_segs: Vec<(u64, String, String, bool)> = evs_ctl
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d_ctl.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming,
                } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        let ctl_tool_seq = evs_ctl
            .iter()
            .find_map(|e| {
                (e.turn_id.as_deref() == Some(turn_d_ctl.as_str())
                    && matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_r30_1"))
                .then_some(e.seq)
            })
            .expect("ctl tool seq");
        assert_eq!(ctl_segs.len(), 2, "control must have 2 assistant segments");
        assert!(
            ctl_segs[0].1.ends_with("_1")
                && ctl_segs[0].2 == "D-confirmed-before-gap"
                && !ctl_segs[0].3
        );
        assert!(ctl_segs[0].0 < ctl_tool_seq && ctl_tool_seq < ctl_segs[1].0);
        assert!(ctl_segs[1].1.ends_with("_2") && ctl_segs[1].2 == expected_513 && !ctl_segs[1].3);
        assert_eq!(
            independent_fts_count(&db_path, aid_ctl, "D-confirmed-before-gap"),
            1
        );
        assert_eq!(independent_fts_count(&db_path, aid_ctl, "part001"), 1);
        detach_daemon_keep_shim(orch_ctl, aid_ctl).await;
        drop(store_ctl);
        kill_shim_path(&sock_ctl, &ctrl_ctl, shim_ctl).await;

        // (b) Multi-segment gap + atomic rebuild
        let aid = "ag_r30_02_multi_rebuild";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_c = init_acp_shim(&sock).await;
        let real_inst_id = init_c.shim_instance_id().expect("inst").to_string();
        drop(init_c);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r30_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation_with_instance(aid, &gen_id, &real_inst_id)
            .expect("gen+inst");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r30_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if store.get_agent_shim_cursor(aid) == Some(4)
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        // Pause peer between confirmed Segment 1 + tool (cursor 6) and Segment 2 (frames 7..=520)
        std::fs::write(ctrl.join("wait_for_seg2"), "1").expect("wait_for_seg2");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_D_MULTI".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_d_{aid}")),
        )
        .await
        .expect("send D_MULTI");
        let dl_seg1 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_seg1 {
            if store.get_agent_shim_cursor(aid) == Some(6) {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
                let has_seg1 = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "D-confirmed-before-gap"
                    )
                });
                let has_tc = evs.iter().any(|e| {
                    matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_r30_1")
                });
                if has_seg1 && has_tc {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(6));
        let (evs_pre, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl pre");
        let turn_d = evs_pre
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D_MULTI" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn D");
        let (orig_seq_1, orig_item_id_1) = evs_pre
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: false,
                } if e.turn_id.as_deref() == Some(turn_d.as_str())
                    && text == "D-confirmed-before-gap" =>
                {
                    Some((e.seq, item_id.clone()))
                }
                _ => None,
            })
            .expect("confirmed seg 1");
        assert!(orig_item_id_1.ends_with("_1"));
        let orig_tool_seq = evs_pre
            .iter()
            .find_map(|e| {
                (e.turn_id.as_deref() == Some(turn_d.as_str())
                    && matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_r30_1"))
                .then_some(e.seq)
            })
            .expect("confirmed tool seq");
        assert!(orig_seq_1 < orig_tool_seq);

        // Detach daemon 1, capture real shim frames 7..=520 via independent reader into a valid
        // v1 journal saved outside `journal_dir`, so Segment 2 overflows the 256-frame ring!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);

        let mut tap = ShimClient::connect_with_cursor(&sock, Some(6), false)
            .await
            .expect("connect tap");
        std::fs::write(ctrl.join("allow_seg2"), "1").expect("allow_seg2");
        let mut seg2_journal_lines = Vec::new();
        seg2_journal_lines.push(
            serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Header(
                orbit_providers::driver::AttributionJournalHeader {
                    version: orbit_providers::driver::ATTRIBUTION_JOURNAL_VERSION,
                    agent_id: aid.to_string(),
                    shim_generation_id: gen_id.clone(),
                    shim_instance_id: Some(real_inst_id.clone()),
                    exit_ledger_path: None,
                },
            ))
            .expect("header"),
        );
        let mut max_tapped = 6u64;
        let dl_tap = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while max_tapped < 520 && tokio::time::Instant::now() < dl_tap {
            if let Ok(Some(frame)) =
                tokio::time::timeout(std::time::Duration::from_secs(2), tap.rx.recv()).await
                && let Some(s) = frame.seq()
                && s > 6
            {
                max_tapped = max_tapped.max(s);
                seg2_journal_lines.push(
                    serde_json::to_string(
                        &orbit_providers::driver::AttributionJournalLine::Frame { frame },
                    )
                    .expect("frame json"),
                );
            }
        }
        drop(tap);
        assert_eq!(max_tapped, 520, "must tap full Segment 2 frames 7..=520");
        let seg2_journal_content = seg2_journal_lines.join("\n") + "\n";

        // Process 2 (WITHOUT Segment 2 journal): detects gap 7..=264 with reconcile_after_shim_seq=6,
        // retains `_1` + tool untouched, writes partial `_2` (`streaming=true`) at seq > tool!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p2 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
            let has_partial_2 = evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_d.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            item_id,
                            text,
                            streaming: true,
                        } if item_id.ends_with("_2") && text.len() >= 2000
                    )
            });
            if has_partial_2
                && store2
                    .get_agent(aid)
                    .expect("get2")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps2 = store2.list_unrecovered_turn_frame_gaps(aid).expect("gaps2");
        assert_eq!(gaps2.len(), 1);
        assert_eq!(gaps2[0].turn_id, turn_d);
        assert_eq!(gaps2[0].gap_start_seq, 7);
        assert_eq!(gaps2[0].reconcile_after_shim_seq, 6);
        assert_eq!(store2.get_agent_shim_cursor(aid), Some(6));
        let (evs2, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
        let notice_seq_2 = evs2
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::Notice { message, .. }
                    if e.turn_id.as_deref() == Some(turn_d.as_str())
                        && message.contains("[reattach_frame_gap_detected]") =>
                {
                    Some(e.seq)
                }
                _ => None,
            })
            .expect("R31-04: gap detection notice seq");
        let partial_seq_2 = evs2
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    streaming: true,
                    ..
                } if e.turn_id.as_deref() == Some(turn_d.as_str()) && item_id.ends_with("_2") => {
                    Some(e.seq)
                }
                _ => None,
            })
            .expect("partial _2 seq");
        assert!(
            orig_seq_1 < orig_tool_seq
                && orig_tool_seq < notice_seq_2
                && notice_seq_2 < partial_seq_2,
            "R31-04: append-only timeline seq order MUST hold (_1={} < tool={} < notice={} < _2={})",
            orig_seq_1,
            orig_tool_seq,
            notice_seq_2,
            partial_seq_2
        );

        // Process 3: Restore exact 514-frame Segment 2 journal -> atomic rebuild MUST repair
        // ONLY `_2` at `partial_seq_2` while preserving confirmed `_1` (`orig_seq_1`, 22B,
        // FTS=1), tool (`orig_tool_seq`), and immutable diagnostic notice (`notice_seq_2`)!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let restored_journal_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(&restored_journal_path, &seg2_journal_content)
            .expect("write restored seg2 journal");

        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3 rebuild");
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p3 {
            if store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .is_empty()
                && store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .is_empty(),
            "R30-02: gap must clear atomically after Segment 2 rebuild"
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty(),
            "R30-02: journals must be reclaimed after atomic rebuild"
        );
        assert!(store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520);

        let verify_multi_state = |st: &OrbitStore, label: &str| {
            let (evs, _) = st.fetch_timeline_since(aid, 0, 100).expect("tl");
            let segs: Vec<(u64, String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                segs.len(),
                2,
                "R30-02 ({label}): MUST retain BOTH confirmed _1 and rebuilt _2, got {segs:?}"
            );
            assert_eq!(segs[0].0, orig_seq_1, "R30-02 ({label}): _1 seq preserved");
            assert_eq!(
                segs[0].1, orig_item_id_1,
                "R30-02 ({label}): _1 item_id preserved"
            );
            assert_eq!(
                segs[0].2, "D-confirmed-before-gap",
                "R30-02 ({label}): _1 22-byte text preserved"
            );
            assert!(!segs[0].3, "R30-02 ({label}): _1 streaming=false");
            let tool_seq_now = evs
                .iter()
                .find_map(|e| {
                    (e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_r30_1"))
                    .then_some(e.seq)
                })
                .expect("tool row preserved");
            assert_eq!(
                tool_seq_now, orig_tool_seq,
                "R30-02 ({label}): tool seq preserved"
            );
            let notice_seq_now = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::Notice { message, .. }
                        if e.turn_id.as_deref() == Some(turn_d.as_str())
                            && message.contains("[reattach_frame_gap_detected]") =>
                    {
                        Some(e.seq)
                    }
                    _ => None,
                })
                .expect("R31-04: diagnostic notice row preserved immutably");
            assert_eq!(
                notice_seq_now, notice_seq_2,
                "R31-04 ({label}): append-only diagnostic notice seq MUST remain immutable"
            );
            assert_eq!(
                segs[1].0, partial_seq_2,
                "R30-02 / R31-04 ({label}): _2 updated in place at stable seq after immutable notice"
            );
            assert!(
                segs[0].0 < tool_seq_now
                    && tool_seq_now < notice_seq_now
                    && notice_seq_now < segs[1].0,
                "R31-04 ({label}): relative order (_1 < tool < notice < _2) MUST hold"
            );
            assert!(
                segs[1].1.ends_with("_2"),
                "R30-02 ({label}): rebuilt second segment MUST keep _2 suffix, got {}",
                segs[1].1
            );
            assert_eq!(segs[1].2, expected_513);
            assert!(!segs[1].3, "R30-02 ({label}): _2 streaming=false");
            assert_eq!(
                independent_fts_count(&db_path, aid, "D-confirmed-before-gap"),
                1,
                "R30-02 ({label}): FTS for confirmed _1 MUST stay 1"
            );
            assert_eq!(
                independent_fts_count(&db_path, aid, "part001"),
                1,
                "R30-02 ({label}): FTS for rebuilt _2 MUST be 1"
            );
            assert_eq!(
                independent_fts_count(&db_path, aid, "part513"),
                1,
                "R30-02 ({label}): FTS for rebuilt _2 tail MUST be 1"
            );
        };
        verify_multi_state(&store3, "after_rebuild");

        // Process 4: Cold restart -> confirmed `_1`, tool, immutable notice, rebuilt `_2`, and FTS stay 100% intact!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r30_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_multi_state(&store4, "after_cold_restart");
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch4, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 31 comprehensive end-to-end regressions:
/// - R31-01: Legacy pre-R30 `unrecovered_turn_frame_gaps` migration backfill (parsing
///   `journal_sha256=` / `live_sha256=` from legacy `reason`) + 48-turn ring eviction +
///   strict fail-closed rejection of anonymous legacy conflict rows lacking any digest.
/// - R31-02: Same open streaming segment (`_1`, `streaming=true`, 22B confirmed before `stderr`
///   advances `confirmed_shim_cursor=6`, no tool/boundary) crossing gap `7..=263` -> immutable
///   `ConfirmedOpenSegmentSnapshot` preserves prefix & original `seq`/`_1` ID across rebuild
///   to exact 4,126B (SHA-256 `9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26`),
///   matching a clean no-gap control 100% and surviving cold restart.
/// - R31-03: 3-step dispute (`expected=None, rejected="good,bad"`) -> live-ring adjudication
///   (`expected="good"`, atomically removing `"good"` from `rejected`) -> intact journal
///   recovery cleanly rebuilds 4,104B (`910c534c...`) with 0 gaps and 0 leftover journals.
#[cfg(unix)]
#[tokio::test]
async fn r31_01_02_03_comprehensive_regressions() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use sha2::{Digest, Sha256};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r31_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    let peer_script = home_dir.join("r31_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
d_count = 0

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_for(flag):
    path = os.path.join(ctrl, flag)
    while not os.path.exists(path):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            sys.exit(0)
        time.sleep(0.01)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    mid = msg.get("id")
    if method == "r31/backpressure_pad":
        continue
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "r31_sess_1"}})
    elif method == "session/prompt":
        prompt_text = ""
        for item in msg.get("params", {}).get("prompt", []):
            if isinstance(item, dict) and item.get("type") == "text":
                prompt_text += item.get("text", "")
        if "PROMPT_A" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-ok"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                with open(os.path.join(ctrl, "paused_ready"), "w") as f:
                    f.write("1")
                wait_for("unpause_stdin")
        elif "PROMPT_D_OPEN_GAP" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            # Frame 5: open streaming segment _1 (22 bytes, NO tool/boundary!)
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "D-confirmed-before-gap"}}}})
            # Frame 6: stderr progress advances confirmed_shim_cursor to 6 while _1 remains open!
            sys.stderr.write("STDERR_PROGRESS_FRAME_6\n")
            sys.stderr.flush()
            if os.path.exists(os.path.join(ctrl, "wait_open_tail")):
                wait_for("allow_open_tail")
            # Frames 7..=519: 513 chunks continuing the SAME open segment _1!
            for idx in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}}})
            # Frame 520: END_RPC
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            for idx in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-reply"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_F_" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r31_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"F-reply-{prompt_text}"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r31 peer");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r31_peer".into(),
            name: "R31 Real Shim ACP Peer".into(),
            description: "R31 regression peer".into(),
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
    .expect("register r31 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r31".into(),
        title: "R31 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r31".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r31_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r31".into(),
                "tok_r31".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r31_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r31/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false)
                .await
                .expect("connect pad");
            for _ in 0..10 {
                c_pad
                    .write_stdin_line(filler.clone())
                    .await
                    .expect("write pad");
            }
            drop(c_pad);
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        }
    };
    let spawn_unknown_proxy =
        |front: std::path::PathBuf,
         back: std::path::PathBuf,
         force_unknown: Arc<std::sync::atomic::AtomicBool>| {
            let _ = std::fs::remove_file(&front);
            let listener = UnixListener::bind(&front).expect("bind r31 proxy");
            tokio::spawn(async move {
                while let Ok((client_stream, _)) = listener.accept().await {
                    let back_p = back.clone();
                    let fu = Arc::clone(&force_unknown);
                    tokio::spawn(async move {
                        let Ok(server_stream) = UnixStream::connect(&back_p).await else {
                            return;
                        };
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_in = Arc::clone(&c_write);
                        let fu_in = Arc::clone(&fu);
                        let t1 = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if fu_in.load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let keys: Vec<String> = v
                                        .get("idempotency_keys")
                                        .and_then(|k| k.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str().map(ToOwned::to_owned))
                                                .collect()
                                        })
                                        .unwrap_or_default();
                                    let entries: Vec<serde_json::Value> = keys
                                        .into_iter()
                                        .map(|k| {
                                            serde_json::json!({
                                                "idempotency_key": k,
                                                "status": { "state": "unknown" }
                                            })
                                        })
                                        .collect();
                                    let mut ack = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": entries,
                                        "supported": true,
                                    });
                                    if let Some(q) = qid {
                                        ack["query_id"] = q;
                                    }
                                    let mut out = ack.to_string();
                                    out.push('\n');
                                    let mut guard = c_write_in.lock().await;
                                    let _ = guard.write_all(out.as_bytes()).await;
                                    let _ = guard.flush().await;
                                    continue;
                                }
                                let mut out = line;
                                out.push('\n');
                                if s_write.write_all(out.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = s_write.flush().await;
                            }
                        });
                        let c_write_out = Arc::clone(&c_write);
                        let t2 = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let mut out = line;
                                out.push('\n');
                                let mut guard = c_write_out.lock().await;
                                if guard.write_all(out.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = guard.flush().await;
                            }
                        });
                        let _ = tokio::join!(t1, t2);
                    });
                }
            })
        };

    let independent_fts_count = |db: &std::path::Path, aid: &str, needle: &str| -> usize {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT COUNT(*) FROM timeline_events_fts WHERE agent_id = ? AND timeline_events_fts MATCH ?', (sys.argv[2], f'\"{sys.argv[3]}\"')).fetchone(); print(r[0]); c.close()")
            .arg(db)
            .arg(aid)
            .arg(needle)
            .output()
            .expect("sqlite fts query");
        assert!(
            out.status.success(),
            "fts query failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse::<usize>()
            .expect("parse fts count")
    };

    let run_sqlite_py = |db: &std::path::Path, py_code: &str, extra_args: &[&str]| {
        let mut cmd = std::process::Command::new("python3");
        cmd.arg("-c").arg(py_code).arg(db);
        for a in extra_args {
            cmd.arg(a);
        }
        let out = cmd.output().expect("sqlite python helper");
        assert!(
            out.status.success(),
            "sqlite python helper failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };

    let expected_513: String = (1..=513).map(|i| format!("part{i:03}|")).collect();
    let expected_513_sha = {
        let mut h = Sha256::new();
        h.update(expected_513.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_513_sha,
        "910c534cbec578a086a67b86a5cd7150d33a2247f422922e1e1b20059a82a93f"
    );
    let expected_open_4126 = format!("D-confirmed-before-gap{expected_513}");
    let expected_open_4126_sha = {
        let mut h = Sha256::new();
        h.update(expected_open_4126.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_open_4126_sha,
        "9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26"
    );

    // =========================================================================
    // 1. R31-01 (P0): Pre-R30 legacy schema migration backfill + 48-turn ring
    //    eviction + strict fail-closed rejection of anonymous legacy conflicts!
    // =========================================================================
    {
        let aid = "ag_r31_01_legacy";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        let init_c = init_acp_shim(&back_sock).await;
        let real_inst_id = init_c.shim_instance_id().expect("real inst id").to_string();
        drop(init_c);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r31_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r31_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(518)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        let intact_raw = std::fs::read_to_string(&orig_path).expect("read intact 5..=518");
        let tampered_raw = intact_raw.replacen("part329|", "DIFFBAD|", 1);
        assert_ne!(intact_raw, tampered_raw);

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        std::fs::write(&orig_path, &tampered_raw).expect("write tampered 333");
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        // Process 2: Detect real conflict at 333 + run 48 follow-up turns so 333 exits ring
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p2 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D")
            }) && store2
                .get_agent(aid)
                .expect("get2")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps2 = store2.list_unrecovered_turn_frame_gaps(aid).expect("gaps2");
        assert_eq!(gaps2.len(), 1);
        let turn_d = gaps2[0].turn_id.clone();
        let exp_333_sha = gaps2[0].expected_frame_sha256.clone().expect("exp sha");
        let rej_333_sha = gaps2[0].rejected_frame_sha256.clone().expect("rej sha");
        let legacy_reason = gaps2[0].reason.clone();
        assert!(legacy_reason.contains(&exp_333_sha) && legacy_reason.contains(&rej_333_sha));

        for idx in 1..=48 {
            let ptxt = format!("PROMPT_F_{idx}");
            orch2
                .send_prompt_with_options(
                    aid,
                    ptxt.clone(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_f_{aid}_{idx}")),
                )
                .await
                .expect("send F");
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_f {
                if store2
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        }
        let ring_after_48 = ShimClient::query_reattach_state(&back_sock)
            .await
            .expect("ring 48");
        assert!(
            ring_after_48.earliest_buffered_seq > 333,
            "R31-01: frame 333 MUST have exited live ring, earliest={}",
            ring_after_48.earliest_buffered_seq
        );
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);

        // Rebuild `unrecovered_turn_frame_gaps` in exact pre-R30 legacy schema (NO digest cols!)
        run_sqlite_py(
            &db_path,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript('''
DROP TABLE unrecovered_turn_frame_gaps;
CREATE TABLE unrecovered_turn_frame_gaps (
    agent_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    shim_generation_id TEXT NOT NULL,
    shim_instance_id TEXT NOT NULL DEFAULT '',
    gap_start_seq INTEGER NOT NULL,
    gap_end_seq INTEGER NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    PRIMARY KEY (agent_id, turn_id, gap_start_seq, gap_end_seq)
);
''')
c.execute(
    'INSERT INTO unrecovered_turn_frame_gaps (agent_id, turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq, reason, created_at) VALUES (?, ?, ?, ?, 333, 333, ?, ?)',
    (sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], '2026-11-28T00:00:00Z'),
)
c.commit()
c.close()
"#,
            &[aid, &turn_d, &gen_id, &real_inst_id, &legacy_reason],
        );

        // Process 3: OrbitStore::open MUST backfill BOTH digests AND reject tampered journal!
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let migrated = store3
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("migrated gaps");
        assert_eq!(migrated.len(), 1);
        assert_eq!(
            migrated[0].expected_frame_sha256.as_deref(),
            Some(exp_333_sha.as_str()),
            "R31-01: OrbitStore::open MUST backfill expected_frame_sha256"
        );
        assert_eq!(
            migrated[0].rejected_frame_sha256.as_deref(),
            Some(rej_333_sha.as_str()),
            "R31-01: OrbitStore::open MUST backfill rejected_frame_sha256"
        );
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3 legacy tampered");
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        assert_eq!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .len(),
            1,
            "R31-01: migrated legacy row MUST reject unmodified tampered journal after 48-turn eviction"
        );
        assert_eq!(independent_fts_count(&db_path, aid, "DIFFBAD"), 0);
        assert_eq!(store3.get_agent_shim_cursor(aid), Some(4));
        assert!(
            !orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);

        // Anonymous legacy conflict (NO digests in `reason`, BOTH cols empty) MUST fail closed
        // across repeated attempts even when intact journal is supplied without live ring!
        run_sqlite_py(
            &db_path,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute(
    "UPDATE unrecovered_turn_frame_gaps SET reason = 'conflict at seq 333: legacy unrecorded', expected_frame_sha256 = '', rejected_frame_sha256 = '' WHERE agent_id = ?",
    (sys.argv[2],),
)
c.commit()
c.close()
"#,
            &[aid],
        );
        std::fs::write(&orig_path, &intact_raw).expect("write intact for anon check");
        for attempt in 1..=2 {
            let (st_a, or_a) = build_orch(&db_path, &home_dir).await;
            let ag_a = st_a.get_agent(aid).expect("get a").expect("ag a");
            let ga = or_a.bump_generation(aid).await;
            or_a.spawn_and_wire_driver(
                &ag_a,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                ga,
            )
            .await
            .expect("reattach anon");
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            let ga_rows = st_a.list_unrecovered_turn_frame_gaps(aid).expect("ga");
            assert_eq!(
                ga_rows.len(),
                1,
                "R31-01 (attempt {attempt}): anonymous legacy conflict MUST fail closed without live ring"
            );
            assert!(
                ga_rows[0].expected_frame_sha256.is_none()
                    && ga_rows[0].rejected_frame_sha256.is_none(),
                "R31-01 (attempt {attempt}): anonymous conflict must stay unconstrained"
            );
            assert_eq!(st_a.get_agent_shim_cursor(aid), Some(4));
            detach_daemon_keep_shim(or_a, aid).await;
            drop(st_a);
        }

        // Restore legacy reason with empty digest cols -> OrbitStore::open backfills -> intact
        // original frame 333 recovers 4,104B (`910c534c...`), 0 gaps, 0 journals!
        run_sqlite_py(
            &db_path,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute(
    "UPDATE unrecovered_turn_frame_gaps SET reason = ?, expected_frame_sha256 = '', rejected_frame_sha256 = '' WHERE agent_id = ?",
    (sys.argv[3], sys.argv[2]),
)
c.commit()
c.close()
"#,
            &[aid, &legacy_reason],
        );
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4 repaired");
        let dl_p4 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p4 {
            if store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps4")
                .is_empty()
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                let (evs, _) = store4.fetch_timeline_since(aid, 0, 500).expect("tl4");
                if evs.iter().any(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == &expected_513
                        )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store4
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g4")
                .is_empty()
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );
        assert_eq!(independent_fts_count(&db_path, aid, "DIFFBAD"), 0);

        detach_daemon_keep_shim(orch4, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 2. R31-02 (P0): Same open streaming segment (`_1`, 22B confirmed before
    //    `stderr` advances cursor to 6, NO tool/boundary) crossing gap `7..=264`
    //    -> rebuilds `_1` in place to exact 4,126B (`9614ec21...`), matching
    //    clean no-gap control 100% and surviving cold restart!
    // =========================================================================
    {
        // Clean no-gap control agent
        let ctrl_aid = "ag_r31_02_ctrl";
        let ctrl_dir_c = home_dir.join(format!("ctrl_{ctrl_aid}"));
        let (store_c, orch_c) = build_orch(&db_path, &home_dir).await;
        let sock_c = orch_c.shim_socket_path("a", ctrl_aid).expect("sock c");
        let gen_c = format!("gen_{ctrl_aid}");
        let shim_c = spawn_real_acp_shim(ctrl_aid, &ctrl_dir_c, &sock_c);
        wait_sock(&sock_c).await;
        let init_c = init_acp_shim(&sock_c).await;
        drop(init_c);
        let ag_c = mk_agent(ctrl_aid);
        store_c
            .upsert_agent(&ag_c, Some("r31_sess_1"))
            .expect("upsert c");
        store_c
            .reset_agent_shim_generation(ctrl_aid, &gen_c)
            .expect("gen c");
        store_c
            .set_agent_shim_cursor_for_generation(ctrl_aid, &gen_c, 2)
            .expect("cur c");
        let gc = orch_c.bump_generation(ctrl_aid).await;
        orch_c
            .spawn_and_wire_driver(
                &ag_c,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                gc,
            )
            .await
            .expect("attach c");
        orch_c
            .send_prompt_with_options(
                ctrl_aid,
                "PROMPT_A".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_a_{ctrl_aid}")),
            )
            .await
            .expect("send A c");
        let dl_ac = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_ac {
            if store_c.get_agent_shim_cursor(ctrl_aid) == Some(4)
                && store_c
                    .get_agent(ctrl_aid)
                    .expect("get c")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        orch_c
            .send_prompt_with_options(
                ctrl_aid,
                "PROMPT_D_OPEN_GAP".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_d_{ctrl_aid}")),
            )
            .await
            .expect("send D c");
        let dl_dc = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_dc {
            if store_c.get_agent_shim_cursor(ctrl_aid).unwrap_or(0) >= 520
                && store_c
                    .get_agent(ctrl_aid)
                    .expect("get c")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs_c, _) = store_c
            .fetch_timeline_since(ctrl_aid, 0, 100)
            .expect("tl c");
        let turn_d_c = evs_c
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D_OPEN_GAP" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn d c");
        let ctrl_msgs: Vec<(String, String, bool)> = evs_c
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d_c.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming,
                } => Some((item_id.clone(), text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(ctrl_msgs.len(), 1);
        assert!(ctrl_msgs[0].0.ends_with("_1"));
        assert_eq!(ctrl_msgs[0].1, expected_open_4126);
        assert!(!ctrl_msgs[0].2);
        detach_daemon_keep_shim(orch_c, ctrl_aid).await;
        kill_shim_path(&sock_c, &ctrl_dir_c, shim_c).await;

        // Real cross-watermark open segment gap + recovery agent
        let aid = "ag_r31_02_open_gap";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_g = init_acp_shim(&sock).await;
        let real_inst_id = init_g.shim_instance_id().expect("inst").to_string();
        drop(init_g);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r31_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r31_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if store.get_agent_shim_cursor(aid) == Some(4)
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        std::fs::write(ctrl.join("wait_open_tail"), "1").expect("wait_open_tail");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_D_OPEN_GAP".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_d_{aid}")),
        )
        .await
        .expect("send D_OPEN_GAP");
        let dl_pre = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_pre {
            if store.get_agent_shim_cursor(aid) == Some(6) {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: true,
                            ..
                        } if text == "D-confirmed-before-gap"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(6));
        let (evs_pre, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl pre");
        let turn_d = evs_pre
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D_OPEN_GAP" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn D");
        let (orig_seq_1, orig_item_id_1) = evs_pre
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: true,
                } if e.turn_id.as_deref() == Some(turn_d.as_str())
                    && text == "D-confirmed-before-gap" =>
                {
                    Some((e.seq, item_id.clone()))
                }
                _ => None,
            })
            .expect("confirmed open _1");
        assert!(orig_item_id_1.ends_with("_1"));

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);

        let mut tap = ShimClient::connect_with_cursor(&sock, Some(6), false)
            .await
            .expect("connect tap");
        std::fs::write(ctrl.join("allow_open_tail"), "1").expect("allow_open_tail");
        let mut tail_lines = Vec::new();
        tail_lines.push(
            serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Header(
                orbit_providers::driver::AttributionJournalHeader {
                    version: orbit_providers::driver::ATTRIBUTION_JOURNAL_VERSION,
                    agent_id: aid.to_string(),
                    shim_generation_id: gen_id.clone(),
                    shim_instance_id: Some(real_inst_id.clone()),
                    exit_ledger_path: None,
                },
            ))
            .expect("header"),
        );
        let mut max_tapped = 6u64;
        let dl_tap = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while max_tapped < 520 && tokio::time::Instant::now() < dl_tap {
            if let Ok(Some(frame)) =
                tokio::time::timeout(std::time::Duration::from_secs(2), tap.rx.recv()).await
                && let Some(s) = frame.seq()
                && s > 6
            {
                max_tapped = max_tapped.max(s);
                tail_lines.push(
                    serde_json::to_string(
                        &orbit_providers::driver::AttributionJournalLine::Frame { frame },
                    )
                    .expect("frame json"),
                );
            }
        }
        drop(tap);
        assert_eq!(max_tapped, 520);
        let tail_journal_content = tail_lines.join("\n") + "\n";

        // Process 2 (WITHOUT journal): detects gap 7..=264, captures immutable
        // `ConfirmedOpenSegmentSnapshot` BEFORE post-gap degraded chunks append onto `_1`!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_p2 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
            let has_degraded = evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_d.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            item_id,
                            text,
                            streaming: true,
                        } if item_id == &orig_item_id_1 && text.len() > 2000
                    )
            });
            if has_degraded
                && store2
                    .get_agent(aid)
                    .expect("get2")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps2 = store2.list_unrecovered_turn_frame_gaps(aid).expect("gaps2");
        assert_eq!(gaps2.len(), 1);
        assert_eq!(gaps2[0].reconcile_after_shim_seq, 6);
        let snap = gaps2[0]
            .confirmed_open_segment
            .captured()
            .expect("R31-02: immutable confirmed_open_segment snapshot must be captured");
        assert_eq!(snap.item_id, orig_item_id_1);
        assert_eq!(snap.timeline_seq, orig_seq_1);
        assert_eq!(snap.confirmed_text, "D-confirmed-before-gap");
        assert!(
            (5..=6).contains(&snap.confirmed_shim_seq)
                && snap.confirmed_shim_seq <= gaps2[0].reconcile_after_shim_seq,
            "R31-02: confirmed_shim_seq must be <= watermark 6, got {}",
            snap.confirmed_shim_seq
        );
        assert_eq!(store2.get_agent_shim_cursor(aid), Some(6));
        let (evs2, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl2");
        let degraded_seq_1 = evs2
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    streaming: true,
                    ..
                } if e.turn_id.as_deref() == Some(turn_d.as_str())
                    && item_id == &orig_item_id_1 =>
                {
                    Some(e.seq)
                }
                _ => None,
            })
            .expect("degraded _1 seq");
        assert!(degraded_seq_1 >= orig_seq_1);

        // Process 3: Restore 514-frame journal -> `_1` rebuilds in place to exact 4,126B!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(&restored_path, &tail_journal_content).expect("write tail journal");

        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p3 {
            if store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .is_empty()
                && store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g3")
                .is_empty()
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );
        assert!(store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520);

        let verify_open_state = |st: &OrbitStore, label: &str| {
            let (evs, _) = st.fetch_timeline_since(aid, 0, 100).expect("tl");
            let segs: Vec<(u64, String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                segs.len(),
                1,
                "R31-02 ({label}): MUST have strictly 1 assistant row (_1), got {segs:?}"
            );
            assert_eq!(
                segs[0].0, degraded_seq_1,
                "R31-02 ({label}): _1 updated in place at stable seq across rebuild & restart"
            );
            assert_eq!(
                segs[0].1, orig_item_id_1,
                "R31-02 ({label}): _1 item_id preserved"
            );
            assert!(!segs[0].3, "R31-02 ({label}): _1 streaming=false");
            assert_eq!(segs[0].2.len(), 4126, "R31-02 ({label}): exact 4,126 bytes");
            let mut h = Sha256::new();
            h.update(segs[0].2.as_bytes());
            assert_eq!(
                format!("{:x}", h.finalize()),
                expected_open_4126_sha,
                "R31-02 ({label}): SHA-256 MUST equal no-gap control 9614ec21..."
            );
            assert_eq!(
                segs[0].2, ctrl_msgs[0].1,
                "R31-02 ({label}): rebuilt text MUST match no-gap control verbatim"
            );
            assert_eq!(
                independent_fts_count(&db_path, aid, "D confirmed before"),
                1,
                "R31-02 ({label}): FTS confirmed prefix == 1"
            );
            assert_eq!(
                independent_fts_count(&db_path, aid, "gappart001"),
                1,
                "R31-02 ({label}): FTS seam token gappart001 == 1"
            );
            assert_eq!(independent_fts_count(&db_path, aid, "part002"), 1);
            assert_eq!(independent_fts_count(&db_path, aid, "part513"), 1);
        };
        verify_open_state(&store3, "after_rebuild");

        // Process 4: Cold restart confirms 100% persistence & zero re-dispatch
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_open_state(&store4, "after_cold_restart");
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch4, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 3. R31-03 (P1): 3-step journal-only dispute -> live-ring adjudication
    //    (atomically strips authoritative digest from rejected_frame_sha256)
    //    -> intact journal restoration cleanly recovers 4,104B (zero self-lock)!
    // =========================================================================
    {
        let aid = "ag_r31_03_dispute";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let journal_dir = orch.spill_dir();
        let gen_id = format!("gen_{aid}");
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        let init_c = init_acp_shim(&back_sock).await;
        drop(init_c);

        let force_unknown = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let proxy_task = spawn_unknown_proxy(
            front_sock.clone(),
            back_sock.clone(),
            Arc::clone(&force_unknown),
        );
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r31_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r31_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_a_{aid}")),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
                && store.get_agent_shim_cursor(aid) == Some(4)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        fill_pipe(&back_sock).await;
        let msg_id_d = format!("u_d_{aid}");
        assert!(
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .is_err()
        );
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_j = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_j {
            let inspected =
                orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
            if inspected.iter().any(|j| j.max_seq == Some(518)) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let orig_journals =
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix);
        assert_eq!(orig_journals.len(), 1);
        let orig_path = orig_journals[0].path.clone();
        let intact_raw = std::fs::read_to_string(&orig_path).expect("read intact");
        let tampered_raw = intact_raw.replacen("part329|", "DIFFBAD|", 1);
        // Build single-journal self-contradicting copy with BOTH frame 333 lines!
        let mut both_lines: Vec<String> = Vec::new();
        for line in intact_raw.lines() {
            both_lines.push(line.to_string());
            if line.contains("part329|") {
                both_lines.push(line.replacen("part329|", "DIFFBAD|", 1));
            }
        }
        let both_copies_raw = both_lines.join("\n") + "\n";

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        // Step 1: Single journal with BOTH copies -> expected=None, rejected="good,bad"
        std::fs::write(&orig_path, &both_copies_raw).expect("write both copies");
        let (store_s1, orch_s1) = build_orch(&db_path, &home_dir).await;
        let ag_s1 = store_s1.get_agent(aid).expect("get s1").expect("ag s1");
        let gs1 = orch_s1.bump_generation(aid).await;
        orch_s1
            .spawn_and_wire_driver(
                &ag_s1,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                gs1,
            )
            .await
            .expect("reattach s1");
        orch_s1
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry D s1");
        let dl_s1 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_s1 {
            if !store_s1
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g s1")
                .is_empty()
                && store_s1
                    .get_agent(aid)
                    .expect("get s1")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let gaps_s1 = store_s1
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("g s1");
        assert_eq!(gaps_s1.len(), 1);
        let turn_d = gaps_s1[0].turn_id.clone();
        assert!(
            gaps_s1[0].expected_frame_sha256.is_none(),
            "R31-03 step 1: expected_frame_sha256 must start None"
        );
        let rej_s1: Vec<String> = gaps_s1[0]
            .rejected_digests()
            .into_iter()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            rej_s1.len(),
            2,
            "R31-03 step 1: both disputed digests must be stored, got {rej_s1:?}"
        );
        detach_daemon_keep_shim(orch_s1, aid).await;
        drop(store_s1);

        // Step 2: Keep ONLY `DIFFBAD|` in journal while surviving live ring still holds 333
        // (`part329|`) -> live ring adjudicates `expected=sha(part329|)` and atomically strips
        // `sha(part329|)` from `rejected_frame_sha256`!
        std::fs::write(&orig_path, &tampered_raw).expect("write tampered only");
        let (store_s2, orch_s2) = build_orch(&db_path, &home_dir).await;
        let ag_s2 = store_s2.get_agent(aid).expect("get s2").expect("ag s2");
        let gs2 = orch_s2.bump_generation(aid).await;
        orch_s2
            .spawn_and_wire_driver(
                &ag_s2,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                gs2,
            )
            .await
            .expect("reattach s2");
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        let gaps_s2 = store_s2
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("g s2");
        assert_eq!(gaps_s2.len(), 1);
        let auth_sha = gaps_s2[0]
            .expected_frame_sha256
            .clone()
            .expect("R31-03 step 2: live ring MUST set expected_frame_sha256");
        assert!(
            rej_s1.contains(&auth_sha),
            "R31-03 step 2: authoritative digest was one of step 1's disputed digests"
        );
        let rej_s2 = gaps_s2[0].rejected_digests();
        assert_eq!(
            rej_s2.len(),
            1,
            "R31-03 step 2: authoritative digest MUST be atomically removed from rejected_frame_sha256, got {rej_s2:?}"
        );
        assert!(
            !rej_s2.contains(&auth_sha.as_str()),
            "R31-03 step 2: rejected_frame_sha256 MUST NOT still contain authoritative digest"
        );
        detach_daemon_keep_shim(orch_s2, aid).await;
        drop(store_s2);

        // Step 3: Restore intact original journal -> MUST recover 4,104B cleanly (ZERO self-lock)!
        std::fs::write(&orig_path, &intact_raw).expect("restore intact");
        let (store_s3, orch_s3) = build_orch(&db_path, &home_dir).await;
        let ag_s3 = store_s3.get_agent(aid).expect("get s3").expect("ag s3");
        let gs3 = orch_s3.bump_generation(aid).await;
        orch_s3
            .spawn_and_wire_driver(
                &ag_s3,
                std::path::PathBuf::from("true"),
                Some("r31_sess_1".into()),
                None,
                false,
                None,
                true,
                gs3,
            )
            .await
            .expect("reattach s3");
        let dl_s3 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_s3 {
            if store_s3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g s3")
                .is_empty()
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                let (evs, _) = store_s3.fetch_timeline_since(aid, 0, 200).expect("tl s3");
                if evs.iter().any(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == &expected_513
                        )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store_s3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g s3")
                .is_empty(),
            "R31-03 step 3: restored intact journal MUST clear gap without self-lock"
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty(),
            "R31-03 step 3: journals MUST be cleaned after recovery"
        );
        let (evs_s3, _) = store_s3.fetch_timeline_since(aid, 0, 200).expect("tl s3");
        let d_s3: Vec<(String, bool)> = evs_s3
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => Some((text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(d_s3.len(), 1);
        assert!(!d_s3[0].1);
        assert_eq!(d_s3[0].0, expected_513);
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch_s3, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 32 comprehensive end-to-end regression (`R32-01` P0):
/// - Three-state `confirmed_open_segment_json` (`Captured` JSON vs explicit `"none"`
///   `ConfirmedNone` vs migrated `NULL` `LegacyMissing`).
/// - Upgraded pre-R31 legacy DB (table rebuilt WITHOUT `confirmed_open_segment_json`) with a
///   cross-watermark open streaming segment `_1` (2,070B = 22B confirmed prefix + 2,048B
///   damaged post-gap suffix, `first_source_shim_seq <= 6`, `source_shim_seq = 520`):
///   1. Verified damaged-suffix stripping recovers the exact 22B prefix & original `_1` ID,
///      rebuilding `_1` to exact 4,126B (`SHA-256 = 9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26`),
///      matching the clean no-gap control 100%, FTS prefix/seam/tail == 1, gaps 0, journals 0,
///      and surviving cold restart!
///   2. Explicit ACP `messageId` open segment on a pre-R31 legacy DB likewise preserves exact
///      explicit `item_id`, 4,126B (`9614ec21...`), and FTS 1/1/1/1!
///   3. Insufficient-evidence controls (corrupted open suffix mismatch AND missing
///      `first_source_shim_seq = 0`) strictly FAIL CLOSED: keep existing open `_1` untouched,
///      ZERO `_2` rows, gap preserved, journal preserved, cursor frozen at 6!
///   4. Direct `commit_rebuilt_gap_turn_atomic` transaction guard refuses to delete/replace
///      any straddling/unsequenced open row when `confirmed_open_segment` is `None`, rolling
///      back cleanly!
#[cfg(unix)]
#[tokio::test]
async fn r32_01_legacy_open_segment_upgrade_and_fail_closed() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use sha2::{Digest, Sha256};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r32_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    let peer_script = home_dir.join("r32_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
d_count = 0

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_for(flag):
    path = os.path.join(ctrl, flag)
    while not os.path.exists(path):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            sys.exit(0)
        time.sleep(0.01)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    mid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "r32_sess_1"}})
    elif method == "session/prompt":
        prompt_text = ""
        for item in msg.get("params", {}).get("prompt", []):
            if isinstance(item, dict) and item.get("type") == "text":
                prompt_text += item.get("text", "")
        if "PROMPT_A" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r32_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-ok"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D_EXPLICIT" in prompt_text or "PROMPT_D_OPEN_GAP" in prompt_text:
            explicit = "PROMPT_D_EXPLICIT" in prompt_text
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            upd1 = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "D-confirmed-before-gap"}}
            if explicit:
                upd1["messageId"] = "msg_r32_exp"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r32_sess_1", "update": upd1}})
            sys.stderr.write("STDERR_PROGRESS_FRAME_6\n")
            sys.stderr.flush()
            if os.path.exists(os.path.join(ctrl, "wait_open_tail")):
                wait_for("allow_open_tail")
            for idx in range(1, 514):
                upd = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}
                if explicit:
                    upd["messageId"] = "msg_r32_exp"
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r32_sess_1", "update": upd}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r32 peer");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r32_peer".into(),
            name: "R32 Real Shim ACP Peer".into(),
            description: "R32 regression peer".into(),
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
    .expect("register r32 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r32".into(),
        title: "R32 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r32".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r32_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r32".into(),
                "tok_r32".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r32_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let independent_fts_count = |db: &std::path::Path, aid: &str, needle: &str| -> usize {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT COUNT(*) FROM timeline_events_fts WHERE agent_id = ? AND timeline_events_fts MATCH ?', (sys.argv[2], f'\"{sys.argv[3]}\"')).fetchone(); print(r[0]); c.close()")
            .arg(db)
            .arg(aid)
            .arg(needle)
            .output()
            .expect("sqlite fts query");
        assert!(out.status.success());
        String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse::<usize>()
            .expect("parse fts count")
    };
    let run_sqlite_py = |db: &std::path::Path, py_code: &str, extra_args: &[&str]| {
        let mut cmd = std::process::Command::new("python3");
        cmd.arg("-c").arg(py_code).arg(db);
        for a in extra_args {
            cmd.arg(a);
        }
        let out = cmd.output().expect("sqlite python helper");
        assert!(
            out.status.success(),
            "sqlite python helper failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    // Strip ONLY the `confirmed_open_segment_json` column to simulate an exact pre-R31 DB!
    let strip_snapshot_column_to_pre_r31_schema = |db: &std::path::Path| {
        run_sqlite_py(
            db,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
rows = c.execute('''
    SELECT agent_id, turn_id, shim_generation_id, shim_instance_id,
           gap_start_seq, gap_end_seq, reason,
           expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq, created_at
    FROM unrecovered_turn_frame_gaps
''').fetchall()
c.executescript('''
DROP TABLE unrecovered_turn_frame_gaps;
CREATE TABLE unrecovered_turn_frame_gaps (
    agent_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    shim_generation_id TEXT NOT NULL DEFAULT '',
    shim_instance_id TEXT NOT NULL DEFAULT '',
    gap_start_seq INTEGER NOT NULL,
    gap_end_seq INTEGER NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    expected_frame_sha256 TEXT NOT NULL DEFAULT '',
    rejected_frame_sha256 TEXT NOT NULL DEFAULT '',
    reconcile_after_shim_seq INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    PRIMARY KEY (agent_id, turn_id, gap_start_seq, gap_end_seq)
);
''')
c.executemany('''
    INSERT INTO unrecovered_turn_frame_gaps
    (agent_id, turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq,
     reason, expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''', rows)
c.commit()
c.close()
"#,
            &[],
        );
    };

    let expected_513: String = (1..=513).map(|i| format!("part{i:03}|")).collect();
    let expected_open_4126 = format!("D-confirmed-before-gap{expected_513}");
    let expected_open_4126_sha = {
        let mut h = Sha256::new();
        h.update(expected_open_4126.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_open_4126_sha,
        "9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26"
    );

    // Helper that creates a real cross-watermark open-segment gap state (Process 1 confirms
    // prefix 22B + stderr cursor 6; independent tap captures frames 7..=520; Process 2 without
    // journal writes degraded 2,070B open row + gap 7..=264; then strips `confirmed_open_segment_json`
    // to simulate a pre-R31 legacy database!).
    let setup_pre_r31_open_gap = |aid: String, prompt_cmd: String| {
        let db_p = db_path.clone();
        let home_p = home_dir.clone();
        async move {
            let ctrl = home_p.join(format!("ctrl_{aid}"));
            let (store, orch) = build_orch(&db_p, &home_p).await;
            let sock = orch.shim_socket_path("a", &aid).expect("sock");
            let journal_dir = orch.spill_dir();
            let gen_id = format!("gen_{aid}");
            let j_prefix = pending_attribution_journal_prefix(&aid, &gen_id);
            let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
            wait_sock(&sock).await;
            let init_c = init_acp_shim(&sock).await;
            let real_inst_id = init_c.shim_instance_id().expect("inst").to_string();
            drop(init_c);

            let ag = mk_agent(&aid);
            store.upsert_agent(&ag, Some("r32_sess_1")).expect("upsert");
            store
                .reset_agent_shim_generation(&aid, &gen_id)
                .expect("gen");
            store
                .set_agent_shim_cursor_for_generation(&aid, &gen_id, 2)
                .expect("cur 2");
            let g1 = orch.bump_generation(&aid).await;
            orch.spawn_and_wire_driver(
                &ag,
                std::path::PathBuf::from("true"),
                Some("r32_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("attach");
            orch.send_prompt_with_options(
                &aid,
                "PROMPT_A".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_a_{aid}")),
            )
            .await
            .expect("send A");
            let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl_a {
                if store.get_agent_shim_cursor(&aid) == Some(4)
                    && store
                        .get_agent(&aid)
                        .expect("get")
                        .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert_eq!(store.get_agent_shim_cursor(&aid), Some(4));

            std::fs::write(ctrl.join("wait_open_tail"), "1").expect("wait_open_tail");
            orch.send_prompt_with_options(
                &aid,
                prompt_cmd.clone(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_d_{aid}")),
            )
            .await
            .expect("send D");
            let dl_pre = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
            while tokio::time::Instant::now() < dl_pre {
                if store.get_agent_shim_cursor(&aid) == Some(6) {
                    let (evs, _) = store.fetch_timeline_since(&aid, 0, 100).expect("tl");
                    if evs.iter().any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: true,
                                ..
                            } if text == "D-confirmed-before-gap"
                        )
                    }) {
                        break;
                    }
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert_eq!(store.get_agent_shim_cursor(&aid), Some(6));
            let (evs_pre, _) = store.fetch_timeline_since(&aid, 0, 100).expect("tl pre");
            let turn_d = evs_pre
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == &prompt_cmd => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .expect("turn D");
            let orig_item_id = evs_pre
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    } if e.turn_id.as_deref() == Some(turn_d.as_str())
                        && text == "D-confirmed-before-gap" =>
                    {
                        Some(item_id.clone())
                    }
                    _ => None,
                })
                .expect("confirmed open item_id");

            detach_daemon_keep_shim(orch, &aid).await;
            drop(store);

            let mut tap = ShimClient::connect_with_cursor(&sock, Some(6), false)
                .await
                .expect("tap");
            std::fs::write(ctrl.join("allow_open_tail"), "1").expect("allow_open_tail");
            let mut tail_lines = Vec::new();
            tail_lines.push(
                serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Header(
                    orbit_providers::driver::AttributionJournalHeader {
                        version: orbit_providers::driver::ATTRIBUTION_JOURNAL_VERSION,
                        agent_id: aid.clone(),
                        shim_generation_id: gen_id.clone(),
                        shim_instance_id: Some(real_inst_id.clone()),
                        exit_ledger_path: None,
                    },
                ))
                .expect("header"),
            );
            let mut max_tapped = 6u64;
            let dl_tap = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            while max_tapped < 520 && tokio::time::Instant::now() < dl_tap {
                if let Ok(Some(frame)) =
                    tokio::time::timeout(std::time::Duration::from_secs(2), tap.rx.recv()).await
                    && let Some(s) = frame.seq()
                    && s > 6
                {
                    max_tapped = max_tapped.max(s);
                    tail_lines.push(
                        serde_json::to_string(
                            &orbit_providers::driver::AttributionJournalLine::Frame { frame },
                        )
                        .expect("frame json"),
                    );
                }
            }
            drop(tap);
            assert_eq!(max_tapped, 520);
            let tail_journal_content = tail_lines.join("\n") + "\n";

            // Process 2 (WITHOUT journal): records gap & writes degraded 2,070B open row!
            let (store2, orch2) = build_orch(&db_p, &home_p).await;
            let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
            let g2 = orch2.bump_generation(&aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    std::path::PathBuf::from("true"),
                    Some("r32_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("reattach p2");
            let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
            while tokio::time::Instant::now() < dl_p2 {
                let (evs, _) = store2.fetch_timeline_since(&aid, 0, 100).expect("tl2");
                let has_degraded = evs.iter().any(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                item_id,
                                text,
                                streaming: true,
                            } if item_id == &orig_item_id && text.len() > 2000
                        )
                });
                if has_degraded
                    && store2
                        .get_agent(&aid)
                        .expect("get2")
                        .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let (evs2, _) = store2.fetch_timeline_since(&aid, 0, 100).expect("tl2");
            let (degraded_seq, degraded_text) = evs2
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming: true,
                    } if e.turn_id.as_deref() == Some(turn_d.as_str())
                        && item_id == &orig_item_id =>
                    {
                        Some((e.seq, text.clone()))
                    }
                    _ => None,
                })
                .expect("degraded open row");
            detach_daemon_keep_shim(orch2, &aid).await;
            drop(store2);

            // Strip `confirmed_open_segment_json` column to simulate pre-R31 legacy table!
            strip_snapshot_column_to_pre_r31_schema(&db_p);

            (
                ctrl,
                sock,
                shim_task,
                journal_dir,
                j_prefix,
                gen_id,
                real_inst_id,
                turn_d,
                orig_item_id,
                degraded_seq,
                degraded_text,
                tail_journal_content,
            )
        }
    };

    // =========================================================================
    // 1. Pre-R31 legacy open-segment gap (implicit `_1`) -> verified suffix
    //    strip recovers exact 22B prefix + 4,104B = 4,126B (`9614ec21...`),
    //    preserving `_1`, FTS 1/1/1/1, and surviving cold restart!
    // =========================================================================
    for (aid, prompt_cmd, expect_suffix) in [
        ("ag_r32_01_implicit", "PROMPT_D_OPEN_GAP", "_1"),
        ("ag_r32_01_explicit", "PROMPT_D_EXPLICIT", "_msg_r32_exp"),
    ] {
        let (
            ctrl,
            sock,
            shim_task,
            journal_dir,
            j_prefix,
            _gen_id,
            _real_inst_id,
            turn_d,
            orig_item_id,
            degraded_seq,
            _degraded_text,
            tail_journal_content,
        ) = setup_pre_r31_open_gap(aid.into(), prompt_cmd.into()).await;
        assert!(orig_item_id.ends_with(expect_suffix));

        // Confirm `OrbitStore::open` migrates column to NULL -> `LegacyMissing`!
        let check_store = OrbitStore::open(&db_path).expect("open migrated");
        let migrated_gaps = check_store
            .list_unrecovered_turn_frame_gaps(aid)
            .expect("migrated gaps");
        assert_eq!(migrated_gaps.len(), 1);
        assert!(
            migrated_gaps[0].confirmed_open_segment.is_legacy_missing(),
            "R32-01: upgraded pre-R31 gap MUST decode as LegacyMissing, got {:?}",
            migrated_gaps[0].confirmed_open_segment
        );
        drop(check_store);

        // Restore 514-frame journal -> rebuild MUST verify suffix, recover 22B prefix, and
        // commit exact 4,126B onto original `orig_item_id` (ZERO `_2`!)
        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(&restored_path, &tail_journal_content).expect("write tail journal");

        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r32_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p3 {
            if store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .is_empty()
                && store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g3")
                .is_empty()
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );
        assert!(store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 520);

        let verify_state = |st: &OrbitStore, label: &str| {
            let (evs, _) = st.fetch_timeline_since(aid, 0, 100).expect("tl");
            let segs: Vec<(u64, String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                segs.len(),
                1,
                "R32-01 ({aid}/{label}): MUST preserve single original segment, got {segs:?}"
            );
            assert_eq!(segs[0].0, degraded_seq);
            assert_eq!(segs[0].1, orig_item_id);
            assert!(!segs[0].3);
            assert_eq!(segs[0].2.len(), 4126);
            let mut h = Sha256::new();
            h.update(segs[0].2.as_bytes());
            assert_eq!(format!("{:x}", h.finalize()), expected_open_4126_sha);
            assert_eq!(
                independent_fts_count(&db_path, aid, "D confirmed before"),
                1
            );
            assert_eq!(independent_fts_count(&db_path, aid, "gappart001"), 1);
            assert_eq!(independent_fts_count(&db_path, aid, "part002"), 1);
            assert_eq!(independent_fts_count(&db_path, aid, "part513"), 1);
        };
        verify_state(&store3, "after_rebuild");

        // Cold restart verifies 100% persistence
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r32_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_state(&store4, "after_cold_restart");
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch4, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 2. Insufficient-evidence FAIL-CLOSED controls (corrupted suffix mismatch
    //    AND missing `first_source_shim_seq = 0`) + direct transaction guard!
    // =========================================================================
    for (aid, corrupt_mode) in [
        ("ag_r32_01_fail_corrupt_suffix", "corrupt_suffix"),
        ("ag_r32_01_fail_missing_first", "missing_first_seq"),
    ] {
        let (
            ctrl,
            sock,
            shim_task,
            journal_dir,
            j_prefix,
            gen_id,
            real_inst_id,
            turn_d,
            orig_item_id,
            degraded_seq,
            mut expected_preserved_text,
            tail_journal_content,
        ) = setup_pre_r31_open_gap(aid.into(), "PROMPT_D_OPEN_GAP".into()).await;

        if corrupt_mode == "corrupt_suffix" {
            expected_preserved_text.push_str("CORRUPTED_TAIL");
            run_sqlite_py(
                &db_path,
                r#"import json, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
row = c.execute('SELECT payload_json FROM timeline_events WHERE seq = ?', (int(sys.argv[2]),)).fetchone()
p = json.loads(row[0])
p['text'] = p['text'] + 'CORRUPTED_TAIL'
c.execute('UPDATE timeline_events SET payload_json = ? WHERE seq = ?', (json.dumps(p), int(sys.argv[2])))
c.commit()
c.close()
"#,
                &[&degraded_seq.to_string()],
            );
        } else {
            run_sqlite_py(
                &db_path,
                r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('UPDATE timeline_events SET first_source_shim_seq = 0 WHERE seq = ?', (int(sys.argv[2]),))
c.commit()
c.close()
"#,
                &[&degraded_seq.to_string()],
            );
        }

        // Direct transaction-level guard verification (`commit_rebuilt_gap_turn_atomic` with
        // `confirmed_open_segment = None` MUST refuse & roll back cleanly!)
        {
            let st_tx = OrbitStore::open(&db_path).expect("open tx guard store");
            let gaps_tx = st_tx.list_unrecovered_turn_frame_gaps(aid).expect("g tx");
            assert_eq!(gaps_tx.len(), 1);
            let req_gaps = vec![(gaps_tx[0].gap_start_seq, gaps_tx[0].gap_end_seq)];
            let staged = vec![(
                TimelinePayload::AssistantMessage {
                    item_id: format!("acp_msg_{turn_d}_2"),
                    text: expected_513.clone(),
                    streaming: false,
                },
                520,
            )];
            let tx_err = st_tx.commit_rebuilt_gap_turn_atomic(
                aid,
                &turn_d,
                &gen_id,
                &real_inst_id,
                &req_gaps,
                6,
                &[],
                None,
                &staged,
                Some(520),
            );
            assert!(
                tx_err.is_err(),
                "R32-01 ({corrupt_mode}): commit_rebuilt_gap_turn_atomic MUST refuse unprotected straddling/unsequenced open row"
            );
            assert_eq!(
                st_tx
                    .list_unrecovered_turn_frame_gaps(aid)
                    .expect("g")
                    .len(),
                1
            );
            assert_eq!(st_tx.get_agent_shim_cursor(aid), Some(6));
        }

        // Restore 514-frame journal and cold reattach -> daemon MUST strictly FAIL CLOSED:
        // preserve existing open `_1` text untouched, 0 `_2` rows, gap kept, journal kept,
        // cursor frozen at 6!
        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(&restored_path, &tail_journal_content).expect("write tail journal");

        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r32_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach fail-closed");
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;

        assert_eq!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps fail")
                .len(),
            1,
            "R32-01 ({corrupt_mode}): gap row MUST remain preserved on fail-closed"
        );
        assert!(
            !orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty(),
            "R32-01 ({corrupt_mode}): recovery journal MUST remain preserved on fail-closed"
        );
        assert_eq!(
            store3.get_agent_shim_cursor(aid),
            Some(6),
            "R32-01 ({corrupt_mode}): confirmed cursor MUST stay frozen at 6"
        );
        let (evs3, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl3");
        let segs3: Vec<(u64, String, String, bool)> = evs3
            .iter()
            .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming,
                } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                _ => None,
            })
            .collect();
        assert_eq!(
            segs3.len(),
            1,
            "R32-01 ({corrupt_mode}): MUST NOT delete `_1` or publish `_2`, got {segs3:?}"
        );
        assert_eq!(segs3[0].0, degraded_seq);
        assert_eq!(segs3[0].1, orig_item_id);
        assert!(
            segs3[0].3,
            "R32-01 ({corrupt_mode}): `_1` MUST remain streaming=true"
        );
        assert_eq!(
            segs3[0].2, expected_preserved_text,
            "R32-01 ({corrupt_mode}): existing open text MUST remain 100% untouched"
        );

        detach_daemon_keep_shim(orch3, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 33 comprehensive end-to-end regressions (`R33-01` P0 + `R33-02` P1):
/// - R33-01 (a): Explicit `messageId=stable-d-reply` + 513 × repeated `"part|"` + completed
///   tool call at frame 406 on an upgraded pre-R31 legacy DB (NO `confirmed_open_segment_json`)
///   -> MUST NOT truncate suffix collection at frame 406 or duplicate 114 chunks; rebuilds
///   exact 513 chunks / 2,587 bytes (`SHA-256 = ec2c547fec5fcbde30207b5a217ef4ed4036fd572eaeaa7be92118b9ec83cc38`),
///   matching no-gap control 100%, FTS == 513 chunks, 1 tool call, gaps/journals 0, cold restart stable!
/// - R33-01 (b): Same explicit `messageId=stable-d-reply` + 513 × non-repeating `part001|`..`part513|`
///   + completed tool call at frame 406 on an upgraded pre-R31 legacy DB -> rebuilds exact
///   4,126 bytes (`SHA-256 = 9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26`),
///   1 tool call, FTS 1/1/1/1, gaps/journals 0, cold restart stable!
/// - R33-02 (a) & (b): Pre-R31 legacy DB with gap `7..=263` and open `_1` at `orig_seq`,
///   restored journal missing ONLY frame `232` (both clean tail AND corrupted tail) ->
///   independent SQLite WAL query at `orig_seq` confirms `orig_seq` NEVER moves, preserves
///   byte-identical `payload_json` SHA-256 across reattach, follow-up `PROMPT_E`, and cold
///   restart, while recording new gap `232..=232` and keeping cursor frozen at 6!
#[cfg(unix)]
#[tokio::test]
async fn r33_01_02_explicit_mid_cross_tool_and_partial_journal_seq_immutability() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use sha2::{Digest, Sha256};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r33_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    let peer_script = home_dir.join("r33_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
d_count = 0

def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_for(flag):
    path = os.path.join(ctrl, flag)
    while not os.path.exists(path):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            sys.exit(0)
        time.sleep(0.01)

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    mid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "r33_sess_1"}})
    elif method == "session/prompt":
        prompt_text = ""
        for item in msg.get("params", {}).get("prompt", []):
            if isinstance(item, dict) and item.get("type") == "text":
                prompt_text += item.get("text", "")
        if "PROMPT_A" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-ok"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in prompt_text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-reply"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D_REPEAT_TOOL" in prompt_text or "PROMPT_D_UNIQUE_TOOL" in prompt_text:
            repeat_mode = "PROMPT_D_REPEAT_TOOL" in prompt_text
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            # Confirmed 22B open prefix with explicit messageId=stable-d-reply + stderr cursor=6
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "messageId": "stable-d-reply", "content": {"type": "text", "text": "D-confirmed-before-gap"}}}})
            sys.stderr.write("STDERR_PROGRESS_FRAME_6\n")
            sys.stderr.flush()
            if os.path.exists(os.path.join(ctrl, "wait_open_tail")):
                wait_for("allow_open_tail")
            # 399 chunks (frames 7..=405), then completed tool call at frame 406, then 114 chunks (frames 407..=520) -> 513 chunks total!
            for idx in range(1, 514):
                if idx == 400:
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "tool_call", "toolCallId": "tc_r33_406", "title": "mid-reply-tool", "kind": "execute", "status": "completed", "rawInput": {"command": "echo mid"}}}})
                chunk_txt = "part|" if repeat_mode else f"part{idx:03}|"
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "messageId": "stable-d-reply", "content": {"type": "text", "text": chunk_txt}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D_OPEN_GAP" in prompt_text:
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "D-confirmed-before-gap"}}}})
            sys.stderr.write("STDERR_PROGRESS_FRAME_6\n")
            sys.stderr.flush()
            if os.path.exists(os.path.join(ctrl, "wait_open_tail")):
                wait_for("allow_open_tail")
            for idx in range(1, 514):
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "r33_sess_1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{idx:03}|"}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r33 peer");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r33_peer".into(),
            name: "R33 Real Shim ACP Peer".into(),
            description: "R33 regression peer".into(),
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
    .expect("register r33 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r33".into(),
        title: "R33 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r33".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r33_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r33".into(),
                "tok_r33".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r33_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let independent_fts_count = |db: &std::path::Path, aid: &str, needle: &str| -> usize {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT COUNT(*) FROM timeline_events_fts WHERE agent_id = ? AND timeline_events_fts MATCH ?', (sys.argv[2], f'\"{sys.argv[3]}\"')).fetchone(); print(r[0]); c.close()")
            .arg(db)
            .arg(aid)
            .arg(needle)
            .output()
            .expect("sqlite fts query");
        assert!(out.status.success());
        String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse::<usize>()
            .expect("parse fts count")
    };
    let independent_fts_body = |db: &std::path::Path, aid: &str, seq: u64| -> String {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT body FROM timeline_events_fts WHERE agent_id = ? AND rowid = ?', (sys.argv[2], int(sys.argv[3]))).fetchone(); print(r[0] if r else '', end=''); c.close()")
            .arg(db)
            .arg(aid)
            .arg(seq.to_string())
            .output()
            .expect("fts body");
        assert!(out.status.success());
        String::from_utf8_lossy(&out.stdout).to_string()
    };
    let independent_row_payload_sha = |db: &std::path::Path, seq: u64| -> Option<String> {
        let out = std::process::Command::new("python3")
            .arg("-c")
            .arg("import hashlib, sqlite3, sys; c = sqlite3.connect(sys.argv[1]); r = c.execute('SELECT payload_json FROM timeline_events WHERE seq = ?', (int(sys.argv[2]),)).fetchone(); print(hashlib.sha256(r[0].encode()).hexdigest() if r else 'MISSING', end=''); c.close()")
            .arg(db)
            .arg(seq.to_string())
            .output()
            .expect("row sha");
        assert!(out.status.success());
        let s = String::from_utf8_lossy(&out.stdout).to_string();
        (s != "MISSING").then_some(s)
    };
    let run_sqlite_py = |db: &std::path::Path, py_code: &str, extra_args: &[&str]| {
        let mut cmd = std::process::Command::new("python3");
        cmd.arg("-c").arg(py_code).arg(db);
        for a in extra_args {
            cmd.arg(a);
        }
        let out = cmd.output().expect("sqlite python helper");
        assert!(
            out.status.success(),
            "sqlite python helper failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    let strip_snapshot_column_to_pre_r31_schema = |db: &std::path::Path| {
        run_sqlite_py(
            db,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
rows = c.execute('''
    SELECT agent_id, turn_id, shim_generation_id, shim_instance_id,
           gap_start_seq, gap_end_seq, reason,
           expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq, created_at
    FROM unrecovered_turn_frame_gaps
''').fetchall()
c.executescript('''
DROP TABLE unrecovered_turn_frame_gaps;
CREATE TABLE unrecovered_turn_frame_gaps (
    agent_id TEXT NOT NULL,
    turn_id TEXT NOT NULL,
    shim_generation_id TEXT NOT NULL DEFAULT '',
    shim_instance_id TEXT NOT NULL DEFAULT '',
    gap_start_seq INTEGER NOT NULL,
    gap_end_seq INTEGER NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    expected_frame_sha256 TEXT NOT NULL DEFAULT '',
    rejected_frame_sha256 TEXT NOT NULL DEFAULT '',
    reconcile_after_shim_seq INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    PRIMARY KEY (agent_id, turn_id, gap_start_seq, gap_end_seq)
);
''')
c.executemany('''
    INSERT INTO unrecovered_turn_frame_gaps
    (agent_id, turn_id, shim_generation_id, shim_instance_id, gap_start_seq, gap_end_seq,
     reason, expected_frame_sha256, rejected_frame_sha256, reconcile_after_shim_seq, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''', rows)
c.commit()
c.close()
"#,
            &[],
        );
    };

    let expected_repeat_2587 = format!("D-confirmed-before-gap{}", "part|".repeat(513));
    assert_eq!(expected_repeat_2587.len(), 2587);
    let expected_repeat_sha = {
        let mut h = Sha256::new();
        h.update(expected_repeat_2587.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_repeat_sha,
        "ec2c547fec5fcbde30207b5a217ef4ed4036fd572eaeaa7be92118b9ec83cc38"
    );
    let expected_unique_4126 = format!(
        "D-confirmed-before-gap{}",
        (1..=513)
            .map(|i| format!("part{i:03}|"))
            .collect::<String>()
    );
    assert_eq!(expected_unique_4126.len(), 4126);
    let expected_unique_sha = {
        let mut h = Sha256::new();
        h.update(expected_unique_4126.as_bytes());
        format!("{:x}", h.finalize())
    };
    assert_eq!(
        expected_unique_sha,
        "9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26"
    );

    let setup_pre_r31_gap =
        |aid: String, prompt_cmd: String, target_max_seq: u64, min_degraded_len: usize| {
            let db_p = db_path.clone();
            let home_p = home_dir.clone();
            async move {
                let ctrl = home_p.join(format!("ctrl_{aid}"));
                let (store, orch) = build_orch(&db_p, &home_p).await;
                let sock = orch.shim_socket_path("a", &aid).expect("sock");
                let journal_dir = orch.spill_dir();
                let gen_id = format!("gen_{aid}");
                let j_prefix = pending_attribution_journal_prefix(&aid, &gen_id);
                let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
                wait_sock(&sock).await;
                let init_c = init_acp_shim(&sock).await;
                let real_inst_id = init_c.shim_instance_id().expect("inst").to_string();
                drop(init_c);

                let ag = mk_agent(&aid);
                store.upsert_agent(&ag, Some("r33_sess_1")).expect("upsert");
                store
                    .reset_agent_shim_generation(&aid, &gen_id)
                    .expect("gen");
                store
                    .set_agent_shim_cursor_for_generation(&aid, &gen_id, 2)
                    .expect("cur 2");
                let g1 = orch.bump_generation(&aid).await;
                orch.spawn_and_wire_driver(
                    &ag,
                    std::path::PathBuf::from("true"),
                    Some("r33_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g1,
                )
                .await
                .expect("attach");
                orch.send_prompt_with_options(
                    &aid,
                    "PROMPT_A".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_a_{aid}")),
                )
                .await
                .expect("send A");
                let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
                while tokio::time::Instant::now() < dl_a {
                    if store.get_agent_shim_cursor(&aid) == Some(4)
                        && store
                            .get_agent(&aid)
                            .expect("get")
                            .is_some_and(|a| a.status == AgentStatus::Idle)
                    {
                        break;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
                }
                assert_eq!(store.get_agent_shim_cursor(&aid), Some(4));

                std::fs::write(ctrl.join("wait_open_tail"), "1").expect("wait_open_tail");
                orch.send_prompt_with_options(
                    &aid,
                    prompt_cmd.clone(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(format!("u_d_{aid}")),
                )
                .await
                .expect("send D");
                let dl_pre = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
                while tokio::time::Instant::now() < dl_pre {
                    if store.get_agent_shim_cursor(&aid) == Some(6) {
                        let (evs, _) = store.fetch_timeline_since(&aid, 0, 100).expect("tl");
                        if evs.iter().any(|e| {
                            matches!(
                                &e.payload,
                                TimelinePayload::AssistantMessage {
                                    text,
                                    streaming: true,
                                    ..
                                } if text == "D-confirmed-before-gap"
                            )
                        }) {
                            break;
                        }
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
                }
                assert_eq!(store.get_agent_shim_cursor(&aid), Some(6));
                let (evs_pre, _) = store.fetch_timeline_since(&aid, 0, 100).expect("tl pre");
                let turn_d = evs_pre
                    .iter()
                    .find_map(|e| match &e.payload {
                        TimelinePayload::UserPrompt { text, .. } if text == &prompt_cmd => {
                            e.turn_id.clone()
                        }
                        _ => None,
                    })
                    .expect("turn D");
                let orig_item_id = evs_pre
                    .iter()
                    .find_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            item_id,
                            text,
                            streaming: true,
                        } if e.turn_id.as_deref() == Some(turn_d.as_str())
                            && text == "D-confirmed-before-gap" =>
                        {
                            Some(item_id.clone())
                        }
                        _ => None,
                    })
                    .expect("confirmed open item_id");

                detach_daemon_keep_shim(orch, &aid).await;
                drop(store);

                let mut tap = ShimClient::connect_with_cursor(&sock, Some(6), false)
                    .await
                    .expect("tap");
                std::fs::write(ctrl.join("allow_open_tail"), "1").expect("allow_open_tail");
                let mut tapped_frames: Vec<orbit_shim::ShimFrame> = Vec::new();
                let mut max_tapped = 6u64;
                let dl_tap = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
                while max_tapped < target_max_seq && tokio::time::Instant::now() < dl_tap {
                    if let Ok(Some(frame)) =
                        tokio::time::timeout(std::time::Duration::from_secs(2), tap.rx.recv()).await
                        && let Some(s) = frame.seq()
                        && s > 6
                    {
                        max_tapped = max_tapped.max(s);
                        tapped_frames.push(frame);
                    }
                }
                drop(tap);
                assert_eq!(max_tapped, target_max_seq);

                // Process 2 (WITHOUT journal): records gap & writes degraded open row!
                let (store2, orch2) = build_orch(&db_p, &home_p).await;
                let ag2 = store2.get_agent(&aid).expect("get2").expect("ag2");
                let g2 = orch2.bump_generation(&aid).await;
                orch2
                    .spawn_and_wire_driver(
                        &ag2,
                        std::path::PathBuf::from("true"),
                        Some("r33_sess_1".into()),
                        None,
                        false,
                        None,
                        true,
                        g2,
                    )
                    .await
                    .expect("reattach p2");
                let dl_p2 = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
                while tokio::time::Instant::now() < dl_p2 {
                    let (evs, _) = store2.fetch_timeline_since(&aid, 0, 100).expect("tl2");
                    let has_degraded = evs.iter().any(|e| {
                        e.turn_id.as_deref() == Some(turn_d.as_str())
                            && matches!(
                                &e.payload,
                                TimelinePayload::AssistantMessage {
                                    item_id,
                                    text,
                                    streaming: true,
                                } if item_id == &orig_item_id && text.len() >= min_degraded_len
                            )
                    });
                    if has_degraded
                        && store2
                            .get_agent(&aid)
                            .expect("get2")
                            .is_some_and(|a| a.status == AgentStatus::Idle)
                    {
                        break;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                }
                let (evs2, _) = store2.fetch_timeline_since(&aid, 0, 100).expect("tl2");
                let degraded_seq = evs2
                    .iter()
                    .find_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            item_id,
                            streaming: true,
                            ..
                        } if e.turn_id.as_deref() == Some(turn_d.as_str())
                            && item_id == &orig_item_id =>
                        {
                            Some(e.seq)
                        }
                        _ => None,
                    })
                    .expect("degraded open row seq");
                detach_daemon_keep_shim(orch2, &aid).await;
                drop(store2);

                strip_snapshot_column_to_pre_r31_schema(&db_p);

                (
                    ctrl,
                    sock,
                    shim_task,
                    journal_dir,
                    j_prefix,
                    gen_id,
                    real_inst_id,
                    turn_d,
                    orig_item_id,
                    degraded_seq,
                    tapped_frames,
                )
            }
        };

    let serialize_journal =
        |aid: &str, gen_id: &str, inst_id: &str, frames: &[orbit_shim::ShimFrame]| -> String {
            let mut lines = Vec::with_capacity(frames.len() + 1);
            lines.push(
                serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Header(
                    orbit_providers::driver::AttributionJournalHeader {
                        version: orbit_providers::driver::ATTRIBUTION_JOURNAL_VERSION,
                        agent_id: aid.to_string(),
                        shim_generation_id: gen_id.to_string(),
                        shim_instance_id: Some(inst_id.to_string()),
                        exit_ledger_path: None,
                    },
                ))
                .expect("header"),
            );
            for frame in frames {
                lines.push(
                    serde_json::to_string(
                        &orbit_providers::driver::AttributionJournalLine::Frame {
                            frame: frame.clone(),
                        },
                    )
                    .expect("frame"),
                );
            }
            lines.join("\n") + "\n"
        };

    // =========================================================================
    // 1. R33-01 (a) & (b): Explicit `messageId=stable-d-reply` continuing
    //    across completed tool call at frame 406 (both repeating `part|` and
    //    non-repeating `part001|`..`part513|`) on pre-R31 legacy DB!
    // =========================================================================
    for (aid, prompt_cmd, expected_text, expected_sha, is_repeat) in [
        (
            "ag_r33_01_repeat_tool",
            "PROMPT_D_REPEAT_TOOL",
            expected_repeat_2587.as_str(),
            expected_repeat_sha.as_str(),
            true,
        ),
        (
            "ag_r33_01_unique_tool",
            "PROMPT_D_UNIQUE_TOOL",
            expected_unique_4126.as_str(),
            expected_unique_sha.as_str(),
            false,
        ),
    ] {
        let (
            ctrl,
            sock,
            shim_task,
            journal_dir,
            j_prefix,
            gen_id,
            real_inst_id,
            turn_d,
            orig_item_id,
            degraded_seq,
            tapped_frames,
        ) = setup_pre_r31_gap(aid.into(), prompt_cmd.into(), 521, 1200).await;
        assert!(orig_item_id.ends_with("_stable-d-reply"));

        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(
            &restored_path,
            serialize_journal(aid, &gen_id, &real_inst_id, &tapped_frames),
        )
        .expect("write intact journal");

        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r33_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_p3 {
            if store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("gaps3")
                .is_empty()
                && store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 521
                && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store3
                .list_unrecovered_turn_frame_gaps(aid)
                .expect("g3")
                .is_empty(),
            "R33-01 ({aid}): gap must clear after explicit messageId cross-tool recovery"
        );
        assert!(
            orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix).is_empty()
        );
        assert!(store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 521);

        let verify_r33_01 = |st: &OrbitStore, label: &str| {
            let (evs, _) = st.fetch_timeline_since(aid, 0, 100).expect("tl");
            let segs: Vec<(u64, String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(segs.len(), 1, "R33-01 ({aid}/{label}): single reply row");
            assert_eq!(segs[0].0, degraded_seq);
            assert_eq!(segs[0].1, orig_item_id);
            assert!(!segs[0].3);
            assert_eq!(segs[0].2.len(), expected_text.len());
            let mut h = Sha256::new();
            h.update(segs[0].2.as_bytes());
            assert_eq!(
                format!("{:x}", h.finalize()),
                expected_sha,
                "R33-01 ({aid}/{label}): exact SHA-256 parity with no-gap control"
            );
            let tool_count = evs
                .iter()
                .filter(|e| {
                    e.turn_id.as_deref() == Some(turn_d.as_str())
                        && matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_r33_406")
                })
                .count();
            assert_eq!(tool_count, 1, "R33-01 ({aid}/{label}): exactly 1 tool row");
            if is_repeat {
                let fts_body = independent_fts_body(&db_path, aid, segs[0].0);
                assert_eq!(
                    fts_body.matches("part|").count(),
                    513,
                    "R33-01 ({aid}/{label}): FTS MUST hold exactly 513 part| chunks (never 627)"
                );
            } else {
                assert_eq!(
                    independent_fts_count(&db_path, aid, "D confirmed before"),
                    1
                );
                assert_eq!(independent_fts_count(&db_path, aid, "gappart001"), 1);
                assert_eq!(independent_fts_count(&db_path, aid, "part002"), 1);
                assert_eq!(independent_fts_count(&db_path, aid, "part513"), 1);
            }
        };
        verify_r33_01(&store3, "after_rebuild");

        // Cold restart verifies 100% persistence & zero duplicate dispatch
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r33_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_r33_01(&store4, "after_cold_restart");
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_count"))
                .expect("d_count")
                .trim(),
            "1"
        );

        detach_daemon_keep_shim(orch4, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 2. R33-02 (a) & (b): Restored journal still missing frame 232 (both clean
    //    tail AND corrupted tail) MUST NEVER move published open row `orig_seq`,
    //    preserving exact `orig_seq` and byte-identical `payload_json` SHA-256
    //    while recording new gap `232..=232` and completing follow-up `PROMPT_E`!
    // =========================================================================
    for (aid, corrupt_tail) in [
        ("ag_r33_02_missing_232_clean", false),
        ("ag_r33_02_missing_232_corrupt", true),
    ] {
        let (
            ctrl,
            sock,
            shim_task,
            journal_dir,
            j_prefix,
            gen_id,
            real_inst_id,
            turn_d,
            orig_item_id,
            orig_open_seq,
            tapped_frames,
        ) = setup_pre_r31_gap(aid.into(), "PROMPT_D_OPEN_GAP".into(), 520, 2000).await;

        if corrupt_tail {
            run_sqlite_py(
                &db_path,
                r#"import json, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
row = c.execute('SELECT payload_json FROM timeline_events WHERE seq = ?', (int(sys.argv[2]),)).fetchone()
p = json.loads(row[0])
p['text'] = p['text'] + 'CORRUPTED_TAIL'
c.execute('UPDATE timeline_events SET payload_json = ? WHERE seq = ?', (json.dumps(p), int(sys.argv[2])))
c.commit()
c.close()
"#,
                &[&orig_open_seq.to_string()],
            );
        }
        let pre_payload_sha = independent_row_payload_sha(&db_path, orig_open_seq)
            .expect("R33-02: original open row seq must exist before recovery");

        // Drop ONLY frame 232 from restored journal!
        let frames_without_232: Vec<orbit_shim::ShimFrame> = tapped_frames
            .into_iter()
            .filter(|f| f.seq() != Some(232))
            .collect();
        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(
            &restored_path,
            serialize_journal(aid, &gen_id, &real_inst_id, &frames_without_232),
        )
        .expect("write journal missing 232");

        // Process 3: Cold reattach + unrelated follow-up PROMPT_E
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r33_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3 missing 232");
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        orch3
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store3.fetch_timeline_since(aid, 0, 200).expect("tl e");
            let has_e = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-reply"
                )
            });
            if has_e
                && store3
                    .get_agent(aid)
                    .expect("get3")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        let verify_r33_02 = |st: &OrbitStore, label: &str| {
            // Independent WAL query directly by `orig_open_seq`!
            let sha_now = independent_row_payload_sha(&db_path, orig_open_seq);
            assert_eq!(
                sha_now.as_deref(),
                Some(pre_payload_sha.as_str()),
                "R33-02 ({aid}/{label}): original published open row seq={orig_open_seq} MUST remain at exact same seq with byte-identical payload_json SHA-256!"
            );
            let gaps = st.list_unrecovered_turn_frame_gaps(aid).expect("gaps");
            assert!(
                gaps.iter()
                    .any(|g| g.gap_start_seq == 232 && g.gap_end_seq == 232),
                "R33-02 ({aid}/{label}): exact new gap 232..=232 must be persisted, got {gaps:?}"
            );
            assert_eq!(
                st.get_agent_shim_cursor(aid),
                Some(6),
                "R33-02 ({aid}/{label}): confirmed cursor MUST remain frozen at 6"
            );
            assert!(
                !orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                    .is_empty()
            );
            let (evs, _) = st.fetch_timeline_since(aid, 0, 200).expect("tl");
            let d_segs: Vec<(u64, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id, streaming, ..
                    } => Some((e.seq, item_id.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(d_segs, vec![(orig_open_seq, orig_item_id.clone(), true)]);
            assert!(evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-reply"
                )
            }));
        };
        verify_r33_02(&store3, "after_partial_reattach_and_E");

        // Process 4: Cold restart confirms original `orig_open_seq` still immutable!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        let (store4, orch4) = build_orch(&db_path, &home_dir).await;
        let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
        let g4 = orch4.bump_generation(aid).await;
        orch4
            .spawn_and_wire_driver(
                &ag4,
                std::path::PathBuf::from("true"),
                Some("r33_sess_1".into()),
                None,
                false,
                None,
                true,
                g4,
            )
            .await
            .expect("reattach p4");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_r33_02(&store4, "after_cold_restart");

        detach_daemon_keep_shim(orch4, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 34 comprehensive regression suite (`R34-01`):
/// - (a) Cold reattach with ZERO gap (repeating 513 × `part|` -> 2,587B `ec2c547f...` and
///   non-repeating `part001|`..`part513|` -> 4,126B `9614ec21...`): `set_agent_model` issues a
///   real `session/set_model` control RPC (ID 5) while D (RPC ID 4, explicit `stable-d-reply`)
///   is active; old daemon exits at watermark 405; frame 406 returns `-32602` error for RPC 5;
///   frames 407..520 emit the remaining 114 chunks; frame 521 ends RPC 4 -> verifies full
///   513-chunk body + FTS parity across reattach, follow-up `PROMPT_E`, and cold restart.
/// - (b) Upgraded pre-R31/pre-R34 gap DBs (both repeating and non-repeating, including empty
///   `shim_rpc_bindings` legacy upgrade): same RPC 5 error at frame 406 + gap `7..=264` +
///   restored full journal -> recovers exact 2,587B / 4,126B, FTS, 0 gaps, 0 journals.
/// - (c) Unprovable legacy DB control: empty `shim_rpc_bindings`, NO `/result/stopReason` in
///   Turn D's frames, isolated `{"id":5,"error":...}` -> strictly fail-closed, preserving
///   existing open row `seq`/payload SHA-256, gap, journal, and cursor untouched.
#[cfg(unix)]
#[tokio::test]
async fn r34_01_control_rpc_error_reattach_and_legacy_gap_regressions() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use sha2::{Digest, Sha256};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r34_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    let peer_script = home_dir.join("r34_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, threading, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
pending_model_err_id = None
d_count = 0
emit_lock = threading.Lock()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
        sys.stdout.flush()

def wait_file(name, timeout=30.0):
    p = os.path.join(ctrl, name)
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if os.path.exists(p):
            return True
        time.sleep(0.01)
    return False

def chunk_for(idx, repeating):
    return "part|" if repeating else f"part{idx:03d}|"

def run_prompt_d(rid, repeating, reattach_at_405, omit_stop_reason):
    # Frame 5: confirmed 22-byte pre-gap prefix on explicit messageId=stable-d-reply
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "r34_sess_1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "stable-d-reply",
                "content": {"type": "text", "text": "D-confirmed-before-gap"},
            },
        },
    })
    # Frame 6: stderr progress so confirmed cursor reaches exactly 6
    with emit_lock:
        sys.stderr.write("STDERR_PROGRESS_FRAME_6\n")
        sys.stderr.flush()
    with open(os.path.join(ctrl, "prefix_sent"), "w") as f:
        f.write("1")
    wait_file("go_rest", 30.0)
    # Frames 7..=405: first 399 chunks
    for idx in range(1, 400):
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r34_sess_1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "stable-d-reply",
                    "content": {"type": "text", "text": chunk_for(idx, repeating)},
                },
            },
        })
    if reattach_at_405:
        with open(os.path.join(ctrl, "at_405"), "w") as f:
            f.write("1")
        wait_file("go_after_405", 30.0)
    # Frame 406: JSON-RPC -32602 error for the interleaved session/set_model control RPC
    err_id = pending_model_err_id if pending_model_err_id is not None else 5
    emit({
        "jsonrpc": "2.0",
        "id": err_id,
        "error": {"code": -32602, "message": "model unavailable"},
    })
    # Frames 407..=520: remaining 114 chunks on the exact same explicit messageId
    for idx in range(400, 514):
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r34_sess_1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "stable-d-reply",
                    "content": {"type": "text", "text": chunk_for(idx, repeating)},
                },
            },
        })
    # Frame 521: finish D's prompt RPC (unless unprovable NOSTOP control)
    if not omit_stop_reason:
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}},
        })
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r34_sess_1"}})
    elif method == "session/set_model":
        pending_model_err_id = rid
        with open(os.path.join(ctrl, "set_model_rpc_id"), "w") as f:
            f.write(str(rid))
    elif method == "session/prompt":
        text = "".join(
            b.get("text", "")
            for b in msg.get("params", {}).get("prompt", [])
            if isinstance(b, dict)
        )
        if text == "PROMPT_A":
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r34_sess_1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-ok"},
                    },
                },
            })
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        elif text.startswith("PROMPT_D_"):
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            with open(os.path.join(ctrl, "prompt_d_rpc_id"), "w") as f:
                f.write(str(rid))
            repeating = "REPEAT" in text
            reattach_at_405 = "REATTACH405" in text
            omit_stop_reason = "NOSTOP" in text
            t = threading.Thread(
                target=run_prompt_d,
                args=(rid, repeating, reattach_at_405, omit_stop_reason),
                daemon=True,
            )
            t.start()
        elif text == "PROMPT_E":
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r34_sess_1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "EEE-reply"},
                    },
                },
            })
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r34 peer script");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r34_peer".into(),
            name: "R34 Real Shim ACP Peer".into(),
            description: "R34 control RPC error regression peer".into(),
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
    .expect("register r34 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r34".into(),
        title: "R34 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r34".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r34_peer".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r34".into(),
                "tok_r34".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r34_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let run_sqlite_py = |db: &std::path::Path, script: &str, args: &[&str]| -> String {
        let mut cmd = std::process::Command::new("python3");
        cmd.arg("-c").arg(script).arg(db);
        for a in args {
            cmd.arg(a);
        }
        let out = cmd.output().expect("run sqlite py");
        assert!(
            out.status.success(),
            "sqlite py failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).to_string()
    };
    let independent_fts_body = |db: &std::path::Path, aid: &str, seq: u64| -> String {
        run_sqlite_py(
            db,
            "import sqlite3, sys; c = sqlite3.connect(f'file:{sys.argv[1]}?mode=ro', uri=True); r = c.execute('SELECT body FROM timeline_events_fts WHERE agent_id = ? AND rowid = ?', (sys.argv[2], int(sys.argv[3]))).fetchone(); print(r[0] if r else '', end=''); c.close()",
            &[aid, &seq.to_string()],
        )
    };
    let independent_row_payload_sha = |db: &std::path::Path, seq: u64| -> Option<String> {
        let out = run_sqlite_py(
            db,
            "import hashlib, sqlite3, sys; c = sqlite3.connect(f'file:{sys.argv[1]}?mode=ro', uri=True); r = c.execute('SELECT payload_json FROM timeline_events WHERE seq = ?', (int(sys.argv[2]),)).fetchone(); print(hashlib.sha256(r[0].encode('utf-8')).hexdigest() if r else 'MISSING', end=''); c.close()",
            &[&seq.to_string()],
        );
        if out == "MISSING" { None } else { Some(out) }
    };
    let serialize_journal =
        |aid: &str, gen_id: &str, inst_id: &str, frames: &[orbit_shim::ShimFrame]| -> String {
            let mut lines = Vec::with_capacity(frames.len() + 1);
            lines.push(
                serde_json::to_string(&orbit_providers::driver::AttributionJournalLine::Header(
                    orbit_providers::driver::AttributionJournalHeader {
                        version: orbit_providers::driver::ATTRIBUTION_JOURNAL_VERSION,
                        agent_id: aid.to_string(),
                        shim_generation_id: gen_id.to_string(),
                        shim_instance_id: Some(inst_id.to_string()),
                        exit_ledger_path: None,
                    },
                ))
                .expect("header"),
            );
            for frame in frames {
                lines.push(
                    serde_json::to_string(
                        &orbit_providers::driver::AttributionJournalLine::Frame {
                            frame: frame.clone(),
                        },
                    )
                    .expect("frame"),
                );
            }
            lines.join("\n") + "\n"
        };

    let expected_repeat_body = format!("D-confirmed-before-gap{}", "part|".repeat(513));
    assert_eq!(expected_repeat_body.len(), 2587);
    let expected_repeat_sha = format!("{:x}", Sha256::digest(expected_repeat_body.as_bytes()));
    assert_eq!(
        expected_repeat_sha,
        "ec2c547fec5fcbde30207b5a217ef4ed4036fd572eaeaa7be92118b9ec83cc38"
    );
    let mut expected_unique_body = String::from("D-confirmed-before-gap");
    for idx in 1..=513 {
        expected_unique_body.push_str(&format!("part{idx:03}|"));
    }
    assert_eq!(expected_unique_body.len(), 4126);
    let expected_unique_sha = format!("{:x}", Sha256::digest(expected_unique_body.as_bytes()));
    assert_eq!(
        expected_unique_sha,
        "9614ec218bc48245d3ad1c53f5343aa0968a2784988073736776301eb11d2f26"
    );

    // =========================================================================
    // 1. R34-01 (a): Cold reattach with ZERO gap (repeating & non-repeating)
    // =========================================================================
    for (aid, prompt_d, exp_body, exp_sha, is_repeat) in [
        (
            "ag_r34_01_cold_repeat",
            "PROMPT_D_REPEAT_REATTACH405",
            expected_repeat_body.as_str(),
            expected_repeat_sha.as_str(),
            true,
        ),
        (
            "ag_r34_01_cold_unique",
            "PROMPT_D_UNIQUE_REATTACH405",
            expected_unique_body.as_str(),
            expected_unique_sha.as_str(),
            false,
        ),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store1, orch1) = build_orch(&db_path, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_client = init_acp_shim(&sock).await;
        let real_inst_id = init_client.shim_instance_id().expect("inst").to_string();
        drop(init_client);

        let ag = mk_agent(aid);
        store1
            .upsert_agent(&ag, Some("r34_sess_1"))
            .expect("upsert");
        let gen_id = format!("gen_{aid}");
        store1
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("init gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, &gen_id, 2);
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("boot p1");

        orch1
            .send_prompt_with_options(
                aid,
                "PROMPT_A".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_a_{aid}")),
            )
            .await
            .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 4
                && store1
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store1.get_agent_shim_cursor(aid), Some(4));

        orch1
            .send_prompt_with_options(
                aid,
                prompt_d.into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_d_{aid}")),
            )
            .await
            .expect("send D");
        let dl_pfx = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_pfx {
            if ctrl.join("prefix_sent").exists()
                && store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 6
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store1.get_agent_shim_cursor(aid), Some(6));

        // Call production `set_agent_model` while D is active -> sends session/set_model
        // (peer intentionally delays the -32602 reply until frame 406 after Daemon #2 reattaches,
        // so spawn concurrently while verifying the RPC reaches the peer before Daemon #1 detaches).
        let orch1_sm = Arc::clone(&orch1);
        let aid_sm = aid.to_string();
        let sm_task = tokio::spawn(async move {
            orch1_sm
                .set_agent_model(&aid_sm, Some("unavailable-model".into()))
                .await
        });
        let dl_m = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m && !ctrl.join("set_model_rpc_id").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(
            ctrl.join("set_model_rpc_id").exists(),
            "R34-01a ({aid}): peer must receive session/set_model RPC"
        );

        // Release first 399 chunks and wait until watermark 405 is durably confirmed!
        std::fs::write(ctrl.join("go_rest"), "1").expect("go_rest");
        let dl_405 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_405 {
            if ctrl.join("at_405").exists() && store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 405
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store1.get_agent_shim_cursor(aid),
            Some(405),
            "R34-01a ({aid}): expected confirmed cursor == 405 before cold exit"
        );
        sm_task.abort();

        let (evs_pre, _) = store1.fetch_timeline_since(aid, 0, 200).expect("tl pre");
        let (turn_d, orig_item_id) = evs_pre
            .iter()
            .rev()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    streaming: true,
                    ..
                } if item_id.ends_with("stable-d-reply") => {
                    Some((e.turn_id.clone().unwrap_or_default(), item_id.clone()))
                }
                _ => None,
            })
            .expect("R34-01a: expected open stable-d-reply at watermark 405");

        // Verify both active prompt RPC and in-flight session/set_model control RPC are durably
        // persisted in `shim_rpc_bindings` scoped to `(aid, gen_id, real_inst_id)` BEFORE cold exit!
        let prompt_d_rpc_key = format!(
            "n:{}",
            std::fs::read_to_string(ctrl.join("prompt_d_rpc_id"))
                .expect("prompt_d_rpc_id")
                .trim()
        );
        let set_model_rpc_key = format!(
            "n:{}",
            std::fs::read_to_string(ctrl.join("set_model_rpc_id"))
                .expect("set_model_rpc_id")
                .trim()
        );
        let persisted_pre = store1.list_shim_rpc_bindings(aid, &gen_id, &real_inst_id);
        assert!(
            persisted_pre.iter().any(|b| {
                b.kind == "prompt"
                    && b.turn_id == turn_d
                    && b.rpc_key == prompt_d_rpc_key
                    && b.resolved_at_shim_seq == 0
            }),
            "R34-01a ({aid}): expected unresolved prompt RPC binding for {turn_d} ({prompt_d_rpc_key}), got {persisted_pre:?}"
        );
        assert!(
            persisted_pre.iter().any(|b| {
                b.kind == "control"
                    && b.method == "session/set_model"
                    && b.rpc_key == set_model_rpc_key
                    && b.resolved_at_shim_seq == 0
            }),
            "R34-01a ({aid}): expected unresolved control RPC binding for session/set_model ({set_model_rpc_key}), got {persisted_pre:?}"
        );

        // Exit old daemon keeping shim + peer alive, then release frame 406..521!
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        std::fs::write(ctrl.join("go_after_405"), "1").expect("go_after_405");
        let dl_521 = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_521 {
            if let Ok((latest, _)) = ShimClient::peek_buffered_frames(&sock).await
                && latest >= 521
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Process 2: Cold reattach (ZERO gap) + unrelated follow-up PROMPT_E
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        let dl_d_done = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while tokio::time::Instant::now() < dl_d_done {
            if store2.get_agent_shim_cursor(aid).unwrap_or(0) >= 521
                && store2
                    .get_agent(aid)
                    .expect("get2")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store2.get_agent_shim_cursor(aid), Some(521));

        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_e_{aid}")),
            )
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_e {
            if store2.get_agent_shim_cursor(aid).unwrap_or(0) >= 523
                && store2
                    .get_agent(aid)
                    .expect("get2")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store2.get_agent_shim_cursor(aid), Some(523));
        assert!(
            store2
                .list_shim_rpc_bindings(aid, &gen_id, &real_inst_id)
                .is_empty(),
            "R34-01a ({aid}): resolved RPC bindings must be pruned after confirmed cursor advances with zero gaps"
        );

        let verify_r34_a = |st: &OrbitStore, label: &str| {
            let (evs, _) = st.fetch_timeline_since(aid, 0, 200).expect("tl");
            let d_msgs: Vec<(u64, String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                        ..
                    } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                d_msgs.len(),
                1,
                "R34-01a ({aid}/{label}): expected single D message, got {d_msgs:?}"
            );
            assert_eq!(d_msgs[0].1, orig_item_id);
            assert!(!d_msgs[0].3, "R34-01a ({aid}/{label}): D must be finalized");
            assert_eq!(
                d_msgs[0].2.len(),
                exp_body.len(),
                "R34-01a ({aid}/{label}): body length mismatch (got {}, expected {})",
                d_msgs[0].2.len(),
                exp_body.len()
            );
            let got_sha = format!("{:x}", Sha256::digest(d_msgs[0].2.as_bytes()));
            assert_eq!(
                got_sha, exp_sha,
                "R34-01a ({aid}/{label}): SHA-256 mismatch"
            );
            let fts_body = independent_fts_body(&db_path, aid, d_msgs[0].0);
            if is_repeat {
                assert_eq!(
                    fts_body.matches("part|").count(),
                    513,
                    "R34-01a ({aid}/{label}): FTS must contain exact 513 repeating chunks"
                );
            } else {
                assert_eq!(
                    fts_body, exp_body,
                    "R34-01a ({aid}/{label}): FTS must match exact 4,126B body"
                );
            }
            assert!(
                evs.iter().any(|e| matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-reply"
                )),
                "R34-01a ({aid}/{label}): follow-up E must complete"
            );
            assert!(
                st.list_unrecovered_turn_frame_gaps(aid)
                    .expect("gaps")
                    .is_empty()
            );
            assert_eq!(
                std::fs::read_to_string(ctrl.join("d_count"))
                    .expect("d_count")
                    .trim(),
                "1"
            );
        };
        verify_r34_a(&store2, "after_cold_reattach_and_E");

        // Process 3: Second cold restart verifies durable stability!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_r34_a(&store3, "after_second_cold_restart");

        detach_daemon_keep_shim(orch3, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 2. R34-01 (b) & (c): Upgraded pre-R31/pre-R34 gap DBs with set_model error
    //    at frame 406 (including empty `shim_rpc_bindings` + unprovable control)
    // =========================================================================
    for (aid, prompt_d, exp_body_opt, exp_sha_opt, is_repeat) in [
        (
            "ag_r34_01_gap_repeat_legacy",
            "PROMPT_D_REPEAT_GAP",
            Some(expected_repeat_body.as_str()),
            Some(expected_repeat_sha.as_str()),
            true,
        ),
        (
            "ag_r34_01_gap_unique_legacy",
            "PROMPT_D_UNIQUE_GAP",
            Some(expected_unique_body.as_str()),
            Some(expected_unique_sha.as_str()),
            false,
        ),
        (
            "ag_r34_01_gap_unprovable_nostop",
            "PROMPT_D_UNIQUE_GAP_NOSTOP",
            None,
            None,
            false,
        ),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store1, orch1) = build_orch(&db_path, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_client = init_acp_shim(&sock).await;
        let real_inst_id = init_client.shim_instance_id().expect("inst").to_string();
        drop(init_client);

        let ag = mk_agent(aid);
        store1
            .upsert_agent(&ag, Some("r34_sess_1"))
            .expect("upsert");
        let gen_id = format!("gen_{aid}");
        store1
            .reset_agent_shim_generation(aid, &gen_id)
            .expect("init gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, &gen_id, 2);
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("boot gap p1");

        orch1
            .send_prompt_with_options(
                aid,
                "PROMPT_A".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_a_{aid}")),
            )
            .await
            .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 4
                && store1
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        orch1
            .send_prompt_with_options(
                aid,
                prompt_d.into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_d_{aid}")),
            )
            .await
            .expect("send D");
        let dl_pfx = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_pfx {
            if ctrl.join("prefix_sent").exists()
                && store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 6
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(store1.get_agent_shim_cursor(aid), Some(6));

        let orch1_sm_gap = Arc::clone(&orch1);
        let aid_sm_gap = aid.to_string();
        let sm_gap_task = tokio::spawn(async move {
            orch1_sm_gap
                .set_agent_model(&aid_sm_gap, Some("unavailable-model".into()))
                .await
        });
        let dl_m = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m && !ctrl.join("set_model_rpc_id").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(
            ctrl.join("set_model_rpc_id").exists(),
            "R34-01b/c ({aid}): peer must receive session/set_model RPC"
        );
        sm_gap_task.abort();

        assert_eq!(store1.get_agent_shim_instance_id(aid), real_inst_id);
        let journal_dir = orch1.spill_dir();
        let j_prefix = pending_attribution_journal_prefix(aid, &gen_id);
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        let target_end_seq: u64 = if exp_body_opt.is_some() { 521 } else { 520 };
        let mut tap = ShimClient::connect_with_cursor(&sock, Some(6), false)
            .await
            .expect("tap");
        std::fs::write(ctrl.join("go_rest"), "1").expect("go_rest");
        let mut tapped_frames: Vec<orbit_shim::ShimFrame> = Vec::new();
        let dl_tap = tokio::time::Instant::now() + std::time::Duration::from_secs(12);
        while tokio::time::Instant::now() < dl_tap {
            if let Ok(Some(f)) =
                tokio::time::timeout(std::time::Duration::from_millis(250), tap.rx.recv()).await
            {
                let s = f.seq().unwrap_or(0);
                if s >= 7 {
                    tapped_frames.push(f);
                }
                if s >= target_end_seq {
                    break;
                }
            }
        }
        drop(tap);
        assert!(
            tapped_frames.last().and_then(|f| f.seq()).unwrap_or(0) >= target_end_seq,
            "R34-01b/c ({aid}): expected tapped frames up to {target_end_seq}"
        );

        // Process 2: Degraded cold reattach (gap 7..=264/265)
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("degraded reattach");
        let dl_deg = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_deg {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 200).expect("tl deg");
            let has_full_degraded = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: true,
                        ..
                    } if text.len() >= 1200
                )
            });
            let ready = if exp_body_opt.is_some() {
                has_full_degraded
                    && store2
                        .get_agent(aid)
                        .expect("get2")
                        .is_some_and(|a| a.status == AgentStatus::Idle)
            } else {
                has_full_degraded
            };
            if ready
                && !store2
                    .list_unrecovered_turn_frame_gaps(aid)
                    .expect("gaps")
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        if exp_body_opt.is_none() {
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        }
        let (evs2, _) = store2.fetch_timeline_since(aid, 0, 200).expect("tl2");
        let (turn_d, orig_item_id, orig_open_seq) = evs2
            .iter()
            .rev()
            .find_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: true,
                    ..
                } if text.len() > 22 => Some((
                    e.turn_id.clone().unwrap_or_default(),
                    item_id.clone(),
                    e.seq,
                )),
                _ => None,
            })
            .expect("R34-01b/c: expected degraded open row");
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);

        // Simulate pre-R31/pre-R34 legacy DB (`confirmed_open_segment_json = NULL`, empty `shim_rpc_bindings`)
        run_sqlite_py(
            &db_path,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('UPDATE unrecovered_turn_frame_gaps SET confirmed_open_segment_json = NULL WHERE agent_id = ?', (sys.argv[2],))
c.execute('DELETE FROM shim_rpc_bindings WHERE agent_id = ?', (sys.argv[2],))
c.commit()
c.close()
"#,
            &[aid],
        );
        let pre_open_payload_sha = independent_row_payload_sha(&db_path, orig_open_seq)
            .expect("R34-01b/c: orig_open_seq must exist");

        std::fs::create_dir_all(&journal_dir).expect("jdir");
        let restored_path = journal_dir.join(format!("{j_prefix}_7.jsonl"));
        std::fs::write(
            &restored_path,
            serialize_journal(aid, &gen_id, &real_inst_id, &tapped_frames),
        )
        .expect("write restored journal");

        // Process 3: Upgrade recovery reattach!
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r34_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("recovery reattach p3");

        if let (Some(exp_body), Some(exp_sha)) = (exp_body_opt, exp_sha_opt) {
            let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            while tokio::time::Instant::now() < dl_rec {
                if store3
                    .list_unrecovered_turn_frame_gaps(aid)
                    .expect("gaps")
                    .is_empty()
                    && store3.get_agent_shim_cursor(aid).unwrap_or(0) >= 521
                    && orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                        .is_empty()
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let verify_r34_b = |st: &OrbitStore, label: &str| {
                assert!(
                    st.list_unrecovered_turn_frame_gaps(aid)
                        .expect("gaps")
                        .is_empty(),
                    "R34-01b ({aid}/{label}): gaps must be cleared"
                );
                assert!(
                    orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                        .is_empty(),
                    "R34-01b ({aid}/{label}): journals must be reclaimed"
                );
                let (evs, _) = st.fetch_timeline_since(aid, 0, 200).expect("tl");
                let d_msgs: Vec<(u64, String, String, bool)> = evs
                    .iter()
                    .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                    .filter_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            item_id,
                            text,
                            streaming,
                            ..
                        } => Some((e.seq, item_id.clone(), text.clone(), *streaming)),
                        _ => None,
                    })
                    .collect();
                assert_eq!(d_msgs.len(), 1);
                assert_eq!(d_msgs[0].1, orig_item_id);
                assert!(!d_msgs[0].3);
                assert_eq!(d_msgs[0].2.len(), exp_body.len());
                let got_sha = format!("{:x}", Sha256::digest(d_msgs[0].2.as_bytes()));
                assert_eq!(
                    got_sha, exp_sha,
                    "R34-01b ({aid}/{label}): SHA-256 mismatch"
                );
                let fts_body = independent_fts_body(&db_path, aid, d_msgs[0].0);
                if is_repeat {
                    assert_eq!(fts_body.matches("part|").count(), 513);
                } else {
                    assert_eq!(fts_body, exp_body);
                }
            };
            verify_r34_b(&store3, "after_upgrade_recovery");

            detach_daemon_keep_shim(orch3, aid).await;
            drop(store3);
            let (store4, orch4) = build_orch(&db_path, &home_dir).await;
            let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
            let g4 = orch4.bump_generation(aid).await;
            orch4
                .spawn_and_wire_driver(
                    &ag4,
                    std::path::PathBuf::from("true"),
                    Some("r34_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g4,
                )
                .await
                .expect("reattach p4");
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            verify_r34_b(&store4, "after_cold_restart");
            detach_daemon_keep_shim(orch4, aid).await;
        } else {
            tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            let verify_r34_c = |st: &OrbitStore, label: &str| {
                assert_eq!(
                    independent_row_payload_sha(&db_path, orig_open_seq).as_deref(),
                    Some(pre_open_payload_sha.as_str()),
                    "R34-01c ({aid}/{label}): unprovable legacy open row MUST remain untouched at exact orig seq!"
                );
                assert!(
                    !st.list_unrecovered_turn_frame_gaps(aid)
                        .expect("gaps")
                        .is_empty(),
                    "R34-01c ({aid}/{label}): gap row MUST remain persisted"
                );
                assert!(
                    !orbit_providers::driver::list_attribution_journals(&journal_dir, &j_prefix)
                        .is_empty(),
                    "R34-01c ({aid}/{label}): recovery journal MUST remain preserved"
                );
                assert_eq!(
                    st.get_agent_shim_cursor(aid),
                    Some(6),
                    "R34-01c ({aid}/{label}): cursor MUST remain frozen at 6"
                );
            };
            verify_r34_c(&store3, "after_fail_closed_reattach");

            detach_daemon_keep_shim(orch3, aid).await;
            drop(store3);
            let (store4, orch4) = build_orch(&db_path, &home_dir).await;
            let ag4 = store4.get_agent(aid).expect("get4").expect("ag4");
            let g4 = orch4.bump_generation(aid).await;
            orch4
                .spawn_and_wire_driver(
                    &ag4,
                    std::path::PathBuf::from("true"),
                    Some("r34_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g4,
                )
                .await
                .expect("reattach p4 fail closed");
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            verify_r34_c(&store4, "after_cold_restart");
            detach_daemon_keep_shim(orch4, aid).await;
        }
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// `R35-01` & `R35-02` end-to-end real-shim + real-SQLite WAL regression covering all 4 Codex
/// Round 35 scenarios:
/// - `R35-01` (a): Legacy pre-R35 DB (`shim_rpc_bindings` & `shim_rpc_id_watermarks` dropped)
///   with in-flight prompt D (`id = 100000`) -> cold reattach + production `set_agent_model`
///   allocates disjoint high ID (`>= 2_000_000`, `!= 100000`), peer sends D's `stopReason=end_turn`
///   (`id = 100000`) FIRST then control ack -> D finalizes `"D-workingD-final"` (`streaming=false`,
///   `Idle`), follow-up E gets `control_id + 1` and settles cleanly across cold restart.
/// - `R35-01` (b): Current-format DB after settled `shim_rpc_bindings` are pruned -> two
///   consecutive idle cold reattaches allocate strictly monotonic IDs (`100000 -> 100001`),
///   never wrapping back to `100000`.
/// - `R35-02` (a): Startup `open_acp_session` with initial model -> the instant peer reads
///   `session/set_model`, an independent read-only SQLite WAL connection IMMEDIATELY sees the
///   persisted `shim_rpc_bindings` row (1 row) matching `(agent_id, sgen, sinst, rpc_id, method)`.
/// - `R35-02` (b): SQLite `BEFORE INSERT` trigger rejecting ONLY `NEW.method = 'session/set_model'`
///   -> BOTH startup (`AgentStatus::Error`, 0 physical `session/set_model` received) AND runtime
///   (`orch.set_agent_model` returns `Err`, 0 physical `session/set_model` received, DB model
///   unchanged, subsequent `PROMPT_A` still registers & completes cleanly!).
#[cfg(unix)]
#[tokio::test]
async fn r35_01_02_monotonic_rpc_watermark_legacy_upgrade_and_boot_control_persistence() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};

    let home_dir = std::path::PathBuf::from(format!(
        "/tmp/o_r35_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");

    let peer_script = home_dir.join("r35_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, threading, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
emit_lock = threading.Lock()
log_path = os.path.join(ctrl, "rx_log.jsonl")
pending_model_ids = []
d_count = 0
e_count = 0
set_model_count = 0

def log_rx(kind, rid, extra=None):
    rec = {"kind": kind, "id": rid}
    if extra is not None:
        rec["extra"] = extra
    with emit_lock:
        with open(log_path, "a") as f:
            f.write(json.dumps(rec, separators=(",", ":")) + "\n")
            f.flush()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
        sys.stdout.flush()

def wait_file(name, timeout=30.0):
    p = os.path.join(ctrl, name)
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if os.path.exists(p):
            return True
        time.sleep(0.01)
    return False

def run_prompt_d(rid):
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "r35_sess_1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "r35-d-reply",
                "content": {"type": "text", "text": "D-working"},
            },
        },
    })
    with emit_lock:
        sys.stderr.write("R35_D_WORKING\n")
        sys.stderr.flush()
    with open(os.path.join(ctrl, "d_working"), "w") as f:
        f.write(str(rid))
    wait_file("go_d_finish", 30.0)
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "r35_sess_1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "r35-d-reply",
                "content": {"type": "text", "text": "D-final"},
            },
        },
    })
    # Emit D's prompt stopReason FIRST, then ack deferred control RPCs!
    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
    for mid in list(pending_model_ids):
        emit({"jsonrpc": "2.0", "id": mid, "result": {}})
    pending_model_ids.clear()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        log_rx("initialize", rid)
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}},
        })
    elif method in ("session/new", "session/load"):
        log_rx(method, rid)
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r35_sess_1"}})
    elif method == "session/set_model":
        set_model_count += 1
        model_id = msg.get("params", {}).get("modelId", "")
        log_rx("session/set_model", rid, model_id)
        with open(os.path.join(ctrl, "set_model_count"), "w") as f:
            f.write(str(set_model_count))
        with open(os.path.join(ctrl, "last_set_model_id"), "w") as f:
            f.write(str(rid))
        if os.path.exists(os.path.join(ctrl, "hold_boot_set_model")):
            with open(os.path.join(ctrl, "boot_set_model_seen"), "w") as f:
                f.write(str(rid))
            wait_file("go_boot_set_model", 30.0)
            emit({"jsonrpc": "2.0", "id": rid, "result": {"modelId": model_id}})
        elif os.path.exists(os.path.join(ctrl, "defer_set_model_reply")):
            pending_model_ids.append(rid)
        else:
            emit({"jsonrpc": "2.0", "id": rid, "result": {"modelId": model_id}})
    elif method == "session/prompt":
        text = "".join(
            b.get("text", "")
            for b in msg.get("params", {}).get("prompt", [])
            if isinstance(b, dict)
        )
        log_rx("session/prompt", rid, text)
        if text == "PROMPT_D":
            d_count += 1
            with open(os.path.join(ctrl, "d_count"), "w") as f:
                f.write(str(d_count))
            t = threading.Thread(target=run_prompt_d, args=(rid,), daemon=True)
            t.start()
        elif text == "PROMPT_E":
            e_count += 1
            with open(os.path.join(ctrl, "e_count"), "w") as f:
                f.write(str(e_count))
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r35_sess_1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "EEE-reply"},
                    },
                },
            })
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        else:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r35_sess_1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"OK:{text}"},
                    },
                },
            })
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r35 peer script");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r35_peer".into(),
            name: "R35 Real Shim ACP Peer".into(),
            description: "R35 watermark & boot control RPC peer".into(),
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
    .expect("register r35 acp spec");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r35".into(),
        title: "R35 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_agent = |aid: &str, model: Option<String>| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r35".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r35_peer".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model,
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r35".into(),
                "tok_r35".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r35_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
        };
        let s = sock.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let init_acp_shim = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        let cwd_str = work_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                .await
                .expect("connect acp shim");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}})
                    .to_string(),
            )
            .await
            .expect("init");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("init resp");
            c.write_stdin_line(
                serde_json::json!({"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":cwd_str,"mcpServers":[]}})
                    .to_string(),
            )
            .await
            .expect("session/new");
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                .await
                .expect("session/new resp");
            c
        }
    };
    let kill_shim_path = |sock: &std::path::Path,
                          ctrl: &std::path::Path,
                          handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let c = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(c.join("exit_now"), "1");
            if let Ok(mut cl) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = cl.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };
    let run_sqlite_py = |db: &std::path::Path, script: &str, args: &[&str]| -> String {
        let mut cmd = std::process::Command::new("python3");
        cmd.arg("-c").arg(script).arg(db);
        for a in args {
            cmd.arg(a);
        }
        let out = cmd.output().expect("run sqlite py");
        assert!(
            out.status.success(),
            "sqlite py failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).to_string()
    };

    // =========================================================================
    // 1. R35-01 (a): Upgraded legacy DB (no `shim_rpc_bindings` / no
    //    `shim_rpc_id_watermarks`), in-flight D (`id = 100000`) + concurrent
    //    `set_agent_model` -> disjoint high ID (>= 2_000_000), D completes on
    //    `stopReason=end_turn` (`id = 100000`), follow-up E settles cleanly!
    // =========================================================================
    {
        let aid = "ag_r35_01a_legacy_upgrade";
        let db_a = home_dir.join("orbit_r35_01a.db");
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store1, orch1) = build_orch(&db_a, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_client = init_acp_shim(&sock).await;
        let real_inst_id = init_client.shim_instance_id().expect("inst").to_string();
        drop(init_client);

        let ag = mk_agent(aid, None);
        store1
            .upsert_agent(&ag, Some("r35_sess_1"))
            .expect("upsert");
        let gen_id = format!("gen_{aid}");
        store1
            .reset_agent_shim_generation_with_instance(aid, &gen_id, &real_inst_id)
            .expect("init gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, &gen_id, 2);
        // Seed watermark=3 so reattach #1 allocates baseline `100000` for PROMPT_D!
        store1
            .reserve_shim_rpc_id(aid, &gen_id, &real_inst_id, 1)
            .expect("wm1");
        store1
            .reserve_shim_rpc_id(aid, &gen_id, &real_inst_id, 2)
            .expect("wm2");

        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                std::path::PathBuf::from("true"),
                Some("r35_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("attach p1");
        std::fs::write(ctrl.join("defer_set_model_reply"), "1").expect("defer");
        orch1
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_d_r35_01a".into()),
            )
            .await
            .expect("send D");
        let dl_dw = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_dw {
            if ctrl.join("d_working").exists()
                && store1.get_agent_shim_cursor(aid).unwrap_or(0) >= 4
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl.join("d_working"))
                .expect("d_working")
                .trim(),
            "100000",
            "R35-01a: D must be in-flight on baseline reattach RPC ID 100000"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        // Simulate upgrading a pre-R34/pre-R35 DB: drop both new tables completely!
        run_sqlite_py(
            &db_a,
            "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute('DROP TABLE shim_rpc_bindings'); c.execute('DROP TABLE shim_rpc_id_watermarks'); c.commit(); c.close()",
            &[],
        );

        // Daemon #2: cold-reattach while D (100000) is STILL in flight, then call production `set_agent_model`!
        let (store2, orch2) = build_orch(&db_a, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r35_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach p2");
        let orch2_sm = Arc::clone(&orch2);
        let aid_sm = aid.to_string();
        let sm_task = tokio::spawn(async move {
            orch2_sm
                .set_agent_model(&aid_sm, Some("upgraded-model".into()))
                .await
        });
        let dl_sm = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sm && !ctrl.join("last_set_model_id").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let set_model_id: i64 = std::fs::read_to_string(ctrl.join("last_set_model_id"))
            .expect("last_set_model_id")
            .trim()
            .parse()
            .expect("parse set_model_id");
        assert!(
            set_model_id >= orbit_providers::driver::LEGACY_UPGRADE_REATTACH_RPC_ID_BASE
                && set_model_id != 100_000,
            "R35-01a: legacy upgraded cold-reattach control RPC MUST use disjoint high ID (>= 2_000_000, != 100000), got {set_model_id}"
        );

        // Release D: peer emits D-final + D's stopReason (id=100000) FIRST, then control ack!
        std::fs::write(ctrl.join("go_d_finish"), "1").expect("go_d_finish");
        sm_task
            .await
            .expect("sm_task join")
            .expect("set_agent_model during in-flight legacy D");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_d {
            if store2
                .get_agent(aid)
                .expect("get2")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store2.get_agent(aid).expect("get2").expect("ag2").status,
            AgentStatus::Idle,
            "R35-01a: D (100000) MUST settle to Idle when stopReason arrives!"
        );

        // Follow-up E MUST dispatch cleanly on `set_model_id + 1` and settle!
        orch2
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_e_r35_01a".into()),
            )
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_e {
            let e_replied = store2
                .fetch_timeline_since(aid, 0, 200)
                .expect("tl")
                .0
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "EEE-reply"
                    )
                });
            if ctrl.join("e_count").exists()
                && e_replied
                && store2
                    .get_agent(aid)
                    .expect("get2")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let verify_01a = |st: &OrbitStore| {
            assert_eq!(
                st.get_agent(aid).expect("get").expect("ag").status,
                AgentStatus::Idle
            );
            let (evs, _) = st.fetch_timeline_since(aid, 0, 200).expect("tl");
            assert!(evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "D-workingD-final"
            )));
            assert!(evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-reply"
            )));
            assert_eq!(
                std::fs::read_to_string(ctrl.join("d_count"))
                    .expect("d")
                    .trim(),
                "1"
            );
            assert_eq!(
                std::fs::read_to_string(ctrl.join("e_count"))
                    .expect("e")
                    .trim(),
                "1"
            );
        };
        verify_01a(&store2);
        let rx_log = std::fs::read_to_string(ctrl.join("rx_log.jsonl")).expect("rx_log");
        let e_id: i64 = rx_log
            .lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .find(|v| v["kind"] == "session/prompt" && v["extra"] == "PROMPT_E")
            .and_then(|v| v["id"].as_i64())
            .expect("PROMPT_E rx record");
        assert_eq!(
            e_id,
            set_model_id + 1,
            "R35-01a: follow-up E MUST advance strictly monotonically after control RPC"
        );

        // Daemon #3 cold restart verifies durable state!
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);
        let (store3, orch3) = build_orch(&db_a, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get3").expect("ag3");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r35_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("reattach p3");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        verify_01a(&store3);
        detach_daemon_keep_shim(orch3, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 2. R35-01 (b): Current-format DB idle reattach twice after binding pruning
    //    -> strictly monotonic 100000 -> 100001 (NEVER repeats 100000 -> 100000!)
    // =========================================================================
    {
        let aid = "ag_r35_01b_idle_monotonic";
        let db_b = home_dir.join("orbit_r35_01b.db");
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store1, orch1) = build_orch(&db_b, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let init_client = init_acp_shim(&sock).await;
        let real_inst_id = init_client.shim_instance_id().expect("inst").to_string();
        drop(init_client);

        let ag = mk_agent(aid, None);
        store1
            .upsert_agent(&ag, Some("r35_sess_1"))
            .expect("upsert");
        let gen_id = format!("gen_{aid}");
        store1
            .reset_agent_shim_generation_with_instance(aid, &gen_id, &real_inst_id)
            .expect("gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, &gen_id, 2);
        // Current-format DB has persisted watermark from fresh boot (e.g. after prompt 3 -> watermark=4).
        let _ = store1
            .reserve_shim_rpc_id(aid, &gen_id, &real_inst_id, 3)
            .expect("wm3");
        drop(orch1);
        drop(store1);

        for (round, expected_id, target_cur) in
            [(1usize, 100_000i64, 4u64), (2usize, 100_001i64, 6u64)]
        {
            let (st, orch) = build_orch(&db_b, &home_dir).await;
            let ag_r = st.get_agent(aid).expect("get").expect("ag");
            let g = orch.bump_generation(aid).await;
            orch.spawn_and_wire_driver(
                &ag_r,
                std::path::PathBuf::from("true"),
                Some("r35_sess_1".into()),
                None,
                false,
                None,
                true,
                g,
            )
            .await
            .expect("reattach idle");
            orch.send_prompt_with_options(
                aid,
                format!("IDLE_P_{round}"),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(format!("u_idle_{round}")),
            )
            .await
            .expect("send idle");
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl {
                if st.get_agent_shim_cursor(aid).unwrap_or(0) >= target_cur
                    && st
                        .get_agent(aid)
                        .expect("get")
                        .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert_eq!(st.get_agent_shim_cursor(aid), Some(target_cur));
            // Resolved bindings were pruned, yet watermark strictly advanced!
            assert!(
                st.list_shim_rpc_bindings(aid, &gen_id, &real_inst_id)
                    .is_empty(),
                "R35-01b round {round}: resolved bindings must be pruned"
            );
            assert_eq!(
                st.get_shim_rpc_id_watermark(aid, &gen_id, &real_inst_id),
                Some(expected_id + 1),
                "R35-01b round {round}: watermark must persist past pruning"
            );
            detach_daemon_keep_shim(orch, aid).await;
            drop(st);
        }
        let rx_log = std::fs::read_to_string(ctrl.join("rx_log.jsonl")).expect("rx_log");
        let prompt_ids: Vec<i64> = rx_log
            .lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .filter(|v| v["kind"] == "session/prompt")
            .filter_map(|v| v["id"].as_i64())
            .collect();
        assert_eq!(
            prompt_ids,
            vec![100_000, 100_001],
            "R35-01b: consecutive idle cold reattaches MUST be strictly monotonic (never 100000 -> 100000!)"
        );
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 3. R35-02 (a): Startup `session/set_model` binding is IMMEDIATELY visible
    //    to an independent read-only SQLite WAL connection the instant peer reads it!
    // =========================================================================
    {
        let aid = "ag_r35_02a_boot_wal";
        let db_2a = home_dir.join("orbit_r35_02a.db");
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store1, orch1) = build_orch(&db_2a, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        std::fs::create_dir_all(&ctrl).expect("mkdir ctrl");
        std::fs::write(ctrl.join("hold_boot_set_model"), "1").expect("hold");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let probe = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("probe");
        let real_inst_id = probe.shim_instance_id().expect("inst").to_string();
        drop(probe);

        let ag = mk_agent(aid, Some("boot-init-model".into()));
        store1.upsert_agent(&ag, None).expect("upsert");
        let gen_id = format!("gen_{aid}");
        store1
            .reset_agent_shim_generation_with_instance(aid, &gen_id, &real_inst_id)
            .expect("gen");
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                std::path::PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("boot with initial model");

        let dl_sm = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_sm && !ctrl.join("boot_set_model_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(
            ctrl.join("boot_set_model_seen").exists(),
            "R35-02a: peer must receive startup session/set_model"
        );
        let seen_id: i64 = std::fs::read_to_string(ctrl.join("boot_set_model_seen"))
            .expect("seen_id")
            .trim()
            .parse()
            .expect("parse seen_id");
        // Independent read-only WAL connection check BEFORE peer even replies!
        let wal_count = run_sqlite_py(
            &db_2a,
            "import sqlite3, sys; c = sqlite3.connect(f'file:{sys.argv[1]}?mode=ro', uri=True); r = c.execute(\"SELECT COUNT(*) FROM shim_rpc_bindings WHERE agent_id = ? AND shim_generation_id = ? AND shim_instance_id = ? AND rpc_id_num = ? AND kind = 'control' AND method = 'session/set_model'\", (sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]))).fetchone(); print(r[0], end=''); c.close()",
            &[aid, &gen_id, &real_inst_id, &seen_id.to_string()],
        );
        assert_eq!(
            wal_count, "1",
            "R35-02a: independent WAL reader MUST see exact startup session/set_model binding row BEFORE peer replies!"
        );

        std::fs::write(ctrl.join("go_boot_set_model"), "1").expect("release boot model");
        let dl_ready = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_ready {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r35_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        orch1
            .send_prompt_with_options(
                aid,
                "AFTER_BOOT_MODEL".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_after_boot_model".into()),
            )
            .await
            .expect("send prompt after boot model");
        let dl_done = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_done {
            if store1
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                let (evs, _) = store1.fetch_timeline_since(aid, 0, 100).expect("tl");
                if evs.iter().any(|e| matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "OK:AFTER_BOOT_MODEL"
                )) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let rx_log = std::fs::read_to_string(ctrl.join("rx_log.jsonl")).expect("rx_log");
        let p_id: i64 = rx_log
            .lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .find(|v| v["kind"] == "session/prompt" && v["extra"] == "AFTER_BOOT_MODEL")
            .and_then(|v| v["id"].as_i64())
            .expect("prompt after boot");
        assert_eq!(p_id, seen_id + 1);
        detach_daemon_keep_shim(orch1, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // 4. R35-02 (b): SQLite trigger rejecting ONLY `method = 'session/set_model'`
    //    -> BOTH startup and runtime reject before writing ANY byte to shim
    //    stdin (peer physically receives 0 `session/set_model`), while normal
    //    `session/prompt` still registers and completes cleanly!
    // =========================================================================
    {
        let db_2b = home_dir.join("orbit_r35_02b.db");
        let (store_init, orch_init) = build_orch(&db_2b, &home_dir).await;
        drop(orch_init);
        drop(store_init);
        run_sqlite_py(
            &db_2b,
            r#"import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("""CREATE TRIGGER reject_r35_set_model
BEFORE INSERT ON shim_rpc_bindings
WHEN NEW.method = 'session/set_model'
BEGIN
    SELECT RAISE(ABORT, 'R35-02 blocked session/set_model');
END;""")
c.commit()
c.close()
"#,
            &[],
        );

        // (b1) Startup path with initial model -> AgentStatus::Error & 0 physical set_model!
        let aid_boot = "ag_r35_02b_boot_blocked";
        let ctrl_boot = home_dir.join(format!("ctrl_{aid_boot}"));
        let (store_b1, orch_b1) = build_orch(&db_2b, &home_dir).await;
        let sock_b1 = orch_b1.shim_socket_path("a", aid_boot).expect("sock");
        let shim_b1 = spawn_real_acp_shim(aid_boot, &ctrl_boot, &sock_b1);
        wait_sock(&sock_b1).await;
        let ag_b1 = mk_agent(aid_boot, Some("blocked-boot-model".into()));
        store_b1.upsert_agent(&ag_b1, None).expect("upsert b1");
        let gen_b1 = format!("gen_{aid_boot}");
        store_b1
            .reset_agent_shim_generation(aid_boot, &gen_b1)
            .expect("gen b1");
        let g_b1 = orch_b1.bump_generation(aid_boot).await;
        orch_b1
            .spawn_and_wire_driver(
                &ag_b1,
                std::path::PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g_b1,
            )
            .await
            .expect("spawn b1");
        let dl_err = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        let mut boot_err_msg = None;
        while tokio::time::Instant::now() < dl_err {
            if let Ok(Some(a)) = store_b1.get_agent(aid_boot)
                && let AgentStatus::Error { message, .. } = a.status
            {
                boot_err_msg = Some(message);
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            boot_err_msg.as_deref().is_some_and(|m| {
                m.contains("session/set_model") || m.contains("R35-02 blocked")
            }),
            "R35-02b startup: persistence error MUST propagate to AgentStatus::Error, got {boot_err_msg:?}"
        );
        assert!(
            !ctrl_boot.join("set_model_count").exists(),
            "R35-02b startup: peer MUST receive 0 physical session/set_model requests when registration fails!"
        );
        detach_daemon_keep_shim(orch_b1, aid_boot).await;
        kill_shim_path(&sock_b1, &ctrl_boot, shim_b1).await;

        // (b2) Runtime path on the SAME trigger-equipped DB: `set_agent_model` returns Err,
        //      peer receives 0 `session/set_model`, DB model stays None, and normal prompt succeeds!
        let aid_rt = "ag_r35_02b_runtime_blocked";
        let ctrl_rt = home_dir.join(format!("ctrl_{aid_rt}"));
        let (store_b2, orch_b2) = build_orch(&db_2b, &home_dir).await;
        let sock_b2 = orch_b2.shim_socket_path("a", aid_rt).expect("sock");
        let shim_b2 = spawn_real_acp_shim(aid_rt, &ctrl_rt, &sock_b2);
        wait_sock(&sock_b2).await;
        let init_b2 = init_acp_shim(&sock_b2).await;
        let inst_b2 = init_b2.shim_instance_id().expect("inst").to_string();
        drop(init_b2);
        let ag_b2 = mk_agent(aid_rt, None);
        store_b2
            .upsert_agent(&ag_b2, Some("r35_sess_1"))
            .expect("upsert b2");
        let gen_b2 = format!("gen_{aid_rt}");
        store_b2
            .reset_agent_shim_generation_with_instance(aid_rt, &gen_b2, &inst_b2)
            .expect("gen b2");
        let _ = store_b2.set_agent_shim_cursor_for_generation(aid_rt, &gen_b2, 2);
        let g_b2 = orch_b2.bump_generation(aid_rt).await;
        orch_b2
            .spawn_and_wire_driver(
                &ag_b2,
                std::path::PathBuf::from("true"),
                Some("r35_sess_1".into()),
                None,
                false,
                None,
                true,
                g_b2,
            )
            .await
            .expect("spawn b2");

        let rt_err = orch_b2
            .set_agent_model(aid_rt, Some("blocked-runtime-model".into()))
            .await
            .expect_err("R35-02b runtime: set_agent_model MUST return Err when trigger rejects registration!");
        assert!(
            rt_err.to_string().contains("R35-02 blocked"),
            "R35-02b runtime: unexpected error: {rt_err}"
        );
        assert!(
            !ctrl_rt.join("set_model_count").exists(),
            "R35-02b runtime: peer MUST receive 0 physical session/set_model requests!"
        );
        assert_eq!(
            store_b2.get_agent(aid_rt).expect("get").expect("ag").model,
            None,
            "R35-02b runtime: DB model MUST NOT be overwritten after failed control registration"
        );

        // Normal `session/prompt` STILL registers and completes cleanly on the same trigger DB!
        orch_b2
            .send_prompt_with_options(
                aid_rt,
                "PROMPT_AFTER_REJECTED_MODEL".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_prompt_ok".into()),
            )
            .await
            .expect("prompt must succeed despite set_model trigger");
        let dl_ok = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_ok {
            if store_b2
                .get_agent(aid_rt)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                let (evs, _) = store_b2.fetch_timeline_since(aid_rt, 0, 100).expect("tl");
                if evs.iter().any(|e| matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "OK:PROMPT_AFTER_REJECTED_MODEL"
                )) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let (evs_ok, _) = store_b2.fetch_timeline_since(aid_rt, 0, 100).expect("tl");
        assert!(evs_ok.iter().any(|e| matches!(
            &e.payload,
            TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "OK:PROMPT_AFTER_REJECTED_MODEL"
        )));
        assert!(
            !ctrl_rt.join("set_model_count").exists(),
            "R35-02b runtime: total physical session/set_model count MUST remain 0"
        );
        detach_daemon_keep_shim(orch_b2, aid_rt).await;
        kill_shim_path(&sock_b2, &ctrl_rt, shim_b2).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end regressions for `R36-01`, `R36-02`, `R36-03`, and `R36-04`:
/// - `R36-01`: Control receipt timeout (with atomic `Pending -> Cancelled` gate + `op_id`) and
///   driver-exit channel closure NEVER commit SQLite and NEVER send bytes after cancellation.
/// - `R36-02`: Combined `update_agent` (`mode+model`, `model+effort`) atomically pre-registers
///   all sub-RPCs in ONE SQLite TX before writing byte 1; rejecting any sub-item leaves 0 peer
///   writes, untouched SQLite, and exact SQLite error propagation; clean control sends all 3.
/// - `R36-03`: Codex `turn/interrupt` persists watermark (`1002`) + `control` binding (`1001`)
///   before stdin write; cold reattach assigns `1002` to prompt E; held late `1001` error
///   never marks E as `Error`; E completes cleanly with unique `EEE-final` -> `Idle`.
/// - `R36-04`: SQLite trigger rejecting `shim_rpc_id_watermarks` aborts Codex initial boot and
///   resume-fallback `thread/start` with 0 `thread/start` writes and durable `AgentStatus::Error`.
#[cfg(unix)]
#[tokio::test]
async fn r36_01_02_03_04_control_receipts_atomic_batch_and_codex_watermarks() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};

    let short_id = &Uuid::new_v4().simple().to_string()[..8];
    let home_dir = PathBuf::from(format!("/tmp/o_r36_{}_{short_id}", std::process::id()));
    let shims_dir = home_dir.join("shims");
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");

    let run_sql = |db_path: &PathBuf, sql: &str| {
        let st = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()",
                db_path.to_str().expect("db"),
                sql,
            ])
            .status()
            .expect("run sqlite3 python");
        assert!(st.success(), "sqlite3 script failed: {sql}");
    };

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r36".into(),
        title: "R36 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };
    let mk_acp_agent = |aid: &str, spec_id: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r36".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some(spec_id.into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };
    let mk_codex_agent = |aid: &str| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r36".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Codex,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: Some("gpt-6.2-sol".into()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };

    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db = db.to_path_buf();
        let hd = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r36".into(),
                "tok_r36".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd),
            )
            .await;
            (store, orch)
        }
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while !s.exists() && tokio::time::Instant::now() < dl {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };
    let kill_shim_path =
        |sock: &std::path::Path, ctrl: &std::path::Path, shim_task: tokio::task::JoinHandle<()>| {
            let s = sock.to_path_buf();
            let c = ctrl.to_path_buf();
            async move {
                let _ = std::fs::write(c.join("exit_now"), "1");
                if let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await {
                    let _ = cli.kill().await;
                }
                let _ = tokio::time::timeout(std::time::Duration::from_secs(2), shim_task).await;
                let _ = std::fs::remove_file(&s);
            }
        };

    // -------------------------------------------------------------------------
    // Deterministic Generic ACP peer for R36-01 & R36-02
    // -------------------------------------------------------------------------
    let acp_peer_py = home_dir.join("r36_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, sys, time
ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
log_path = os.path.join(ctrl, "rx.jsonl")

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def log_rx(method, rid, extra=None):
    with open(log_path, "a") as f:
        f.write(json.dumps({"method": method, "id": rid, "extra": extra}) + "\n")

def wait_file(name, timeout=20.0):
    t0 = time.time()
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if time.time() - t0 > timeout:
            return False
        time.sleep(0.01)
    return True

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        log_rx("initialize", rid)
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}},
        })
    elif method in ("session/new", "session/load"):
        log_rx(method, rid)
        with open(os.path.join(ctrl, "session_new_seen"), "w") as f:
            f.write(str(rid))
        if os.path.exists(os.path.join(ctrl, "hold_session_new")):
            wait_file("release_session_new", 25.0)
        if os.path.exists(os.path.join(ctrl, "fail_session_new")):
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "boot-init-failed"}})
            continue
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r36_sess_1",
                "modes": {
                    "currentModeId": "default",
                    "availableModes": [
                        {"id": "default", "name": "Default"},
                        {"id": "plan", "name": "Plan"},
                        {"id": "accept-edits", "name": "Accept Edits"},
                    ],
                },
                "configOptions": [
                    {
                        "id": "reasoning_effort",
                        "name": "Reasoning Effort",
                        "category": "reasoning",
                        "currentValue": "medium",
                        "options": [
                            {"value": "low", "name": "Low"},
                            {"value": "medium", "name": "Medium"},
                            {"value": "high", "name": "High"},
                        ],
                    }
                ],
            },
        })
    elif method in ("session/set_mode", "session/set_model", "session/set_config_option"):
        log_rx(method, rid, msg.get("params"))
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/prompt":
        text = "".join(
            b.get("text", "")
            for b in msg.get("params", {}).get("prompt", [])
            if isinstance(b, dict)
        )
        log_rx("session/prompt", rid, text)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r36_sess_1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"OK:{text}"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp peer");

    let read_rx_methods = |ctrl_dir: &PathBuf| -> Vec<String> {
        let p = ctrl_dir.join("rx.jsonl");
        let Ok(raw) = std::fs::read_to_string(&p) else {
            return Vec::new();
        };
        raw.lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .filter_map(|v| {
                v.get("method")
                    .and_then(|m| m.as_str())
                    .map(ToOwned::to_owned)
            })
            .collect()
    };

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r36_peer".into(),
            name: "R36 Real Shim ACP Peer".into(),
            description: "R36 deterministic ACP peer".into(),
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
    .expect("register custom acp");

    let spawn_real_py_shim =
        |shim_id: &str, script: &PathBuf, ctrl: &std::path::Path, sock: &std::path::Path| {
            std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
            let mut env = HashMap::new();
            env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: shim_id.to_string(),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    ctrl.to_string_lossy().to_string(),
                ],
                cwd: work_dir.clone(),
                env,
                cleanup_paths: Vec::new(),
            };
            let s = sock.to_path_buf();
            tokio::spawn(async move {
                let _ = orbit_shim::run_shim(&s, spec).await;
            })
        };

    // =========================================================================
    // PART 1 (`R36-01`): Timeout + Cancel Gate AND Driver Exit Channel Close
    // =========================================================================
    {
        // (a) Boot holds `session/new` -> set_agent_model times out -> MUST return Err with
        //     `op_id`, keep DB unchanged, cancel queued command before dispatch so peer
        //     receives 0 `session/set_model` even after `session/new` is released!
        let aid_to = "ag_r36_01_timeout";
        let ctrl_to = home_dir.join("ctrl_r36_01_to");
        std::fs::create_dir_all(&ctrl_to).expect("mkdir");
        std::fs::write(ctrl_to.join("hold_session_new"), "1").expect("hold");
        let db_to = home_dir.join("r36_01_to.db");
        let (store_to, orch_to) = build_orch(&db_to, &home_dir).await;
        assert_eq!(
            orch_to.control_ack_timeout().await,
            std::time::Duration::from_secs(10),
            "default production control ack timeout must remain 10s"
        );
        *orch_to.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(350));
        let sock_to = orch_to.shim_socket_path("a", aid_to).expect("sock");
        let shim_to = spawn_real_py_shim("r36_to", &acp_peer_py, &ctrl_to, &sock_to);
        wait_sock(&sock_to).await;
        let ag_to = mk_acp_agent(aid_to, "r36_peer");
        store_to.upsert_agent(&ag_to, None).expect("ag");
        store_to
            .reset_agent_shim_generation(aid_to, "gen_r36_01_to")
            .expect("gen");
        run_sql(
            &db_to,
            "CREATE TRIGGER reject_r36_01_model BEFORE INSERT ON shim_rpc_bindings
                 WHEN NEW.method = 'session/set_model'
                 BEGIN
                     SELECT RAISE(ABORT, 'R36-01 blocked set_model');
                 END;",
        );
        let g_to = orch_to.bump_generation(aid_to).await;
        orch_to
            .spawn_and_wire_driver(
                &ag_to,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g_to,
            )
            .await
            .expect("spawn r36-01 timeout");
        let dl_sn = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_sn && !ctrl_to.join("session_new_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl_to.join("session_new_seen").exists());

        let err_to = orch_to
            .set_agent_model(aid_to, Some("refused-model".into()))
            .await
            .expect_err("R36-01a: timed-out control command MUST return Err!");
        let err_to_s = err_to.to_string();
        assert!(
            err_to_s.contains("ctrl_") && err_to_s.contains("timed out"),
            "R36-01a: timeout error must carry op_id and timeout reason, got: {err_to_s}"
        );
        assert_eq!(
            store_to.get_agent(aid_to).expect("get").expect("ag").model,
            None,
            "R36-01a: timed-out set_agent_model MUST NOT commit model to SQLite!"
        );

        // Release `session/new` -> cancelled command MUST be skipped (0 `session/set_model`),
        // and subsequent normal prompt MUST succeed!
        std::fs::write(ctrl_to.join("release_session_new"), "1").expect("release");
        let dl_idle = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_idle {
            if store_to
                .get_persistence_ref(aid_to)
                .ok()
                .flatten()
                .as_deref()
                == Some("r36_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store_to
                .get_persistence_ref(aid_to)
                .ok()
                .flatten()
                .as_deref(),
            Some("r36_sess_1")
        );
        orch_to
            .send_prompt_with_options(
                aid_to,
                "AFTER_TIMEOUT".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_r36_after_to".into()),
            )
            .await
            .expect("prompt after timeout");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store_to.fetch_timeline_since(aid_to, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "OK:AFTER_TIMEOUT"
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let rx_to = read_rx_methods(&ctrl_to);
        assert_eq!(
            rx_to
                .iter()
                .filter(|m| m.as_str() == "session/set_model")
                .count(),
            0,
            "R36-01a: cancelled timed-out set_model MUST write 0 requests to peer: {rx_to:?}"
        );
        detach_daemon_keep_shim(orch_to, aid_to).await;
        kill_shim_path(&sock_to, &ctrl_to, shim_to).await;

        // (b) Command queued during held boot, then boot fails -> actor exits and drops ack
        //     channel -> MUST return Err and NEVER commit `dropped-model`!
        let aid_drop = "ag_r36_01_drop";
        let ctrl_drop = home_dir.join("ctrl_r36_01_drop");
        std::fs::create_dir_all(&ctrl_drop).expect("mkdir");
        std::fs::write(ctrl_drop.join("hold_session_new"), "1").expect("hold");
        std::fs::write(ctrl_drop.join("fail_session_new"), "1").expect("fail");
        let db_drop = home_dir.join("r36_01_drop.db");
        let (store_drop, orch_drop) = build_orch(&db_drop, &home_dir).await;
        let sock_drop = orch_drop.shim_socket_path("a", aid_drop).expect("sock");
        let shim_drop = spawn_real_py_shim("r36_drop", &acp_peer_py, &ctrl_drop, &sock_drop);
        wait_sock(&sock_drop).await;
        let ag_drop = mk_acp_agent(aid_drop, "r36_peer");
        store_drop.upsert_agent(&ag_drop, None).expect("ag");
        store_drop
            .reset_agent_shim_generation(aid_drop, "gen_r36_01_drop")
            .expect("gen");
        let g_drop = orch_drop.bump_generation(aid_drop).await;
        orch_drop
            .spawn_and_wire_driver(
                &ag_drop,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g_drop,
            )
            .await
            .expect("spawn r36-01 drop");
        let dl_sn2 = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_sn2 && !ctrl_drop.join("session_new_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl_drop.join("session_new_seen").exists());
        let ctrl_drop_rel = ctrl_drop.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            let _ = std::fs::write(ctrl_drop_rel.join("release_session_new"), "1");
        });
        let err_drop = orch_drop
            .set_agent_model(aid_drop, Some("dropped-model".into()))
            .await
            .expect_err("R36-01b: dropped ack channel on actor exit MUST return Err!");
        assert!(
            err_drop
                .to_string()
                .contains("driver exited before acknowledging"),
            "R36-01b: unexpected error: {err_drop}"
        );
        assert_eq!(
            store_drop
                .get_agent(aid_drop)
                .expect("get")
                .expect("ag")
                .model,
            None,
            "R36-01b: DB model MUST NOT become `dropped-model` when actor exits!"
        );
        assert_eq!(
            read_rx_methods(&ctrl_drop)
                .iter()
                .filter(|m| m.as_str() == "session/set_model")
                .count(),
            0
        );
        detach_daemon_keep_shim(orch_drop, aid_drop).await;
        kill_shim_path(&sock_drop, &ctrl_drop, shim_drop).await;
    }

    // =========================================================================
    // PART 2 (`R36-02`): Combined `update_agent` Atomic Single-TX Pre-Registration
    // =========================================================================
    {
        let aid_c = "ag_r36_02_combo";
        let ctrl_c = home_dir.join("ctrl_r36_02_combo");
        std::fs::create_dir_all(&ctrl_c).expect("mkdir");
        let db_c = home_dir.join("r36_02.db");
        let (store_c, orch_c) = build_orch(&db_c, &home_dir).await;
        let sock_c = orch_c.shim_socket_path("a", aid_c).expect("sock");
        let shim_c = spawn_real_py_shim("r36_combo", &acp_peer_py, &ctrl_c, &sock_c);
        wait_sock(&sock_c).await;
        let ag_c = mk_acp_agent(aid_c, "r36_peer");
        store_c.upsert_agent(&ag_c, None).expect("ag");
        store_c
            .reset_agent_shim_generation(aid_c, "gen_r36_02")
            .expect("gen");
        let g_c = orch_c.bump_generation(aid_c).await;
        orch_c
            .spawn_and_wire_driver(
                &ag_c,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g_c,
            )
            .await
            .expect("spawn r36-02");
        let dl_i = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_i {
            if store_c.get_persistence_ref(aid_c).ok().flatten().as_deref() == Some("r36_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store_c.get_persistence_ref(aid_c).ok().flatten().as_deref(),
            Some("r36_sess_1")
        );

        // Trigger 1: reject ONLY `session/set_model`.
        run_sql(
            &db_c,
            "CREATE TRIGGER reject_r36_02_model BEFORE INSERT ON shim_rpc_bindings
                 WHEN NEW.method = 'session/set_model'
                 BEGIN
                     SELECT RAISE(ABORT, 'R36-02 blocked set_model');
                 END;",
        );
        // Case 1: mode=Plan + model="m2" -> 0 set_mode & 0 set_model sent!
        let e1 = orch_c
            .update_agent(
                aid_c,
                None,
                Some("m2".into()),
                None,
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect_err("R36-02 case 1 must fail");
        assert!(e1.to_string().contains("R36-02 blocked set_model"));
        let ag_after_1 = store_c.get_agent(aid_c).expect("get").expect("ag");
        assert_eq!(ag_after_1.mode, SessionMode::Default);
        assert_eq!(ag_after_1.model, None);

        // Case 2: model="m2" + effort=High (reject 1st) -> 0 set_model & 0 set_config_option!
        let e2 = orch_c
            .update_agent(
                aid_c,
                None,
                Some("m2".into()),
                Some(ReasoningEffort::High),
                None,
                None,
                None,
                None,
                None,
            )
            .await
            .expect_err("R36-02 case 2 must fail");
        assert!(e2.to_string().contains("R36-02 blocked set_model"));
        let ag_after_2 = store_c.get_agent(aid_c).expect("get").expect("ag");
        assert_eq!(ag_after_2.model, None);
        assert_eq!(ag_after_2.effort, None);

        // Trigger 2: reject ONLY `session/set_config_option` (reject 2nd!).
        run_sql(
            &db_c,
            "DROP TRIGGER reject_r36_02_model;
                 CREATE TRIGGER reject_r36_02_effort BEFORE INSERT ON shim_rpc_bindings
                 WHEN NEW.method = 'session/set_config_option'
                 BEGIN
                     SELECT RAISE(ABORT, 'R36-02 blocked set_config_option');
                 END;",
        );
        // Case 3: model="m2" + effort=High -> 0 set_model & 0 set_config_option!
        let e3 = orch_c
            .update_agent(
                aid_c,
                None,
                Some("m2".into()),
                Some(ReasoningEffort::High),
                None,
                None,
                None,
                None,
                None,
            )
            .await
            .expect_err("R36-02 case 3 must fail");
        assert!(e3.to_string().contains("R36-02 blocked set_config_option"));
        let ag_after_3 = store_c.get_agent(aid_c).expect("get").expect("ag");
        assert_eq!(ag_after_3.model, None);
        assert_eq!(ag_after_3.effort, None);

        // Assert across ALL THREE rejected cases: ZERO control RPCs ever reached peer!
        let rx_rejected = read_rx_methods(&ctrl_c);
        assert_eq!(
            rx_rejected
                .iter()
                .filter(|m| matches!(
                    m.as_str(),
                    "session/set_mode" | "session/set_model" | "session/set_config_option"
                ))
                .count(),
            0,
            "R36-02: peer MUST receive 0 control RPCs across all 3 rejected batches: {rx_rejected:?}"
        );

        // Case 4 (Control): Drop trigger -> update_agent(Plan, "m2", High) delivers ALL 3 & commits!
        run_sql(&db_c, "DROP TRIGGER reject_r36_02_effort;");
        let updated_ok = orch_c
            .update_agent(
                aid_c,
                None,
                Some("m2".into()),
                Some(ReasoningEffort::High),
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect("R36-02 control update_agent succeeds");
        assert_eq!(updated_ok.mode, SessionMode::Plan);
        assert_eq!(updated_ok.model.as_deref(), Some("m2"));
        assert_eq!(updated_ok.effort, Some(ReasoningEffort::High));
        let dl_ctrl = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        while tokio::time::Instant::now() < dl_ctrl {
            let rxs = read_rx_methods(&ctrl_c);
            if rxs
                .iter()
                .filter(|m| {
                    matches!(
                        m.as_str(),
                        "session/set_mode" | "session/set_model" | "session/set_config_option"
                    )
                })
                .count()
                >= 3
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let rx_ok = read_rx_methods(&ctrl_c);
        assert_eq!(
            rx_ok
                .iter()
                .filter(|m| matches!(
                    m.as_str(),
                    "session/set_mode" | "session/set_model" | "session/set_config_option"
                ))
                .cloned()
                .collect::<Vec<_>>(),
            vec![
                "session/set_mode",
                "session/set_model",
                "session/set_config_option",
            ]
        );
        detach_daemon_keep_shim(orch_c, aid_c).await;
        kill_shim_path(&sock_c, &ctrl_c, shim_c).await;
    }

    // =========================================================================
    // PART 3 (`R36-03` & `R36-04`): Codex Boot Watermark Fail-Closed + Interrupt
    // Watermark & Binding Across Cold Reattach + Late Interrupt Error Isolation
    // =========================================================================
    {
        let codex_peer_py = home_dir.join("r36_codex_peer.py");
        std::fs::write(
            &codex_peer_py,
            r#"import json, os, sys, threading, time
ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
log_path = os.path.join(ctrl, "rx.jsonl")
out_lock = threading.Lock()
pending_interrupt_id = None

def emit(obj):
    with out_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def log_rx(method, rid, extra=None):
    with open(log_path, "a") as f:
        f.write(json.dumps({"method": method, "id": rid, "extra": extra}) + "\n")

def wait_file(name, timeout=20.0):
    t0 = time.time()
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if time.time() - t0 > timeout:
            return False
        time.sleep(0.01)
    return True

def handle_turn_e(rid):
    with open(os.path.join(ctrl, "turn_e_seen"), "w") as f:
        f.write(str(rid))
    wait_file("release_late_interrupt_err", 20.0)
    if pending_interrupt_id is not None:
        emit({
            "id": pending_interrupt_id,
            "error": {"code": -32000, "message": "late-interrupt-error"},
        })
        with open(os.path.join(ctrl, "late_interrupt_err_sent"), "w") as f:
            f.write(str(pending_interrupt_id))
    wait_file("release_turn_e_finish", 20.0)
    emit({"id": rid, "result": {"turn": {"id": "nt_E"}}})
    emit({"method": "turn/started", "params": {"turn": {"id": "nt_E"}}})
    emit({
        "method": "item/agentMessage/delta",
        "params": {"itemId": "msg_E", "delta": "EEE-final"},
    })
    emit({"method": "turn/completed", "params": {"turn": {"id": "nt_E", "status": "completed"}}})

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        log_rx("initialize", rid)
        emit({"id": rid, "result": {"userAgent": "r36-codex-peer"}})
    elif method == "initialized":
        log_rx("initialized", None)
    elif method == "thread/start":
        log_rx("thread/start", rid)
        with open(os.path.join(ctrl, "thread_start_seen"), "w") as f:
            f.write(str(rid))
        emit({"id": rid, "result": {"thread": {"id": "thr_r36_1"}, "model": "gpt-6.2-sol"}})
    elif method in ("thread/resume", "thread/fork"):
        log_rx(method, rid)
        with open(os.path.join(ctrl, "thread_open_alt_seen"), "w") as f:
            f.write(str(rid))
        if os.path.exists(os.path.join(ctrl, "hold_alt_err")):
            wait_file("release_alt_err", 20.0)
        emit({"id": rid, "error": {"code": -32000, "message": "open-alt-not-found"}})
    elif method == "turn/start":
        inputs = msg.get("params", {}).get("input", [])
        text = "".join(i.get("text", "") for i in inputs if isinstance(i, dict))
        log_rx("turn/start", rid, text)
        if text == "PROMPT_D":
            emit({"id": rid, "result": {"turn": {"id": "nt_D"}}})
            emit({"method": "turn/started", "params": {"turn": {"id": "nt_D"}}})
            with open(os.path.join(ctrl, "turn_d_started"), "w") as f:
                f.write(str(rid))
        elif text == "PROMPT_E":
            t = threading.Thread(target=handle_turn_e, args=(rid,), daemon=True)
            t.start()
        else:
            emit({"id": rid, "result": {"turn": {"id": "nt_other"}}})
            emit({"method": "turn/started", "params": {"turn": {"id": "nt_other"}}})
            emit({"method": "turn/completed", "params": {"turn": {"id": "nt_other", "status": "completed"}}})
    elif method == "turn/interrupt":
        pending_interrupt_id = rid
        log_rx("turn/interrupt", rid)
        with open(os.path.join(ctrl, "interrupt_seen"), "w") as f:
            f.write(str(rid))
        wait_file("finish_d_without_interrupt_reply", 20.0)
        emit({"method": "turn/completed", "params": {"turn": {"id": "nt_D", "status": "completed"}}})
"#,
        )
        .expect("write codex peer");

        let init_codex_shim = |sock: &std::path::Path, open_thread: bool| {
            let s = sock.to_path_buf();
            async move {
                let mut c = ShimClient::connect_with_cursor(&s, Some(0), false)
                    .await
                    .expect("connect codex shim");
                let inst = c.shim_instance_id().expect("inst").to_string();
                c.write_stdin_line(
                    serde_json::json!({"id": 1u64, "method": "initialize", "params": {}})
                        .to_string(),
                )
                .await
                .expect("init");
                let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                    .await
                    .expect("init resp");
                c.write_stdin_line(
                    serde_json::json!({"method": "initialized", "params": {}}).to_string(),
                )
                .await
                .expect("initialized");
                let mut seq = 1u64;
                if open_thread {
                    c.write_stdin_line(
                        serde_json::json!({"id": 2u64, "method": "thread/start", "params": {}})
                            .to_string(),
                    )
                    .await
                    .expect("thread/start");
                    let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv())
                        .await
                        .expect("thread/start resp");
                    seq = 2;
                }
                drop(c);
                (inst, seq)
            }
        };

        // (R36-04a) Reject INSERT on `shim_rpc_id_watermarks` -> 0 `thread/start` written!
        let aid_c4a = "ag_r36_04_boot";
        let ctrl_c4a = home_dir.join("ctrl_r36_04_boot");
        let db_c4a = home_dir.join("r36_04a.db");
        let (store_c4a, orch_c4a) = build_orch(&db_c4a, &home_dir).await;
        let sock_c4a = orch_c4a.shim_socket_path("a", aid_c4a).expect("sock");
        let shim_c4a = spawn_real_py_shim("r36_c4a", &codex_peer_py, &ctrl_c4a, &sock_c4a);
        wait_sock(&sock_c4a).await;
        let (inst_c4a, seq_c4a) = init_codex_shim(&sock_c4a, false).await;
        let ag_c4a = mk_codex_agent(aid_c4a);
        store_c4a.upsert_agent(&ag_c4a, None).expect("ag");
        store_c4a
            .reset_agent_shim_generation_with_instance(aid_c4a, "gen_c4a", &inst_c4a)
            .expect("gen");
        let _ = store_c4a.set_agent_shim_cursor_for_generation(aid_c4a, "gen_c4a", seq_c4a);
        run_sql(
            &db_c4a,
            "CREATE TRIGGER reject_r36_04_wm_ins BEFORE INSERT ON shim_rpc_id_watermarks
                 BEGIN
                     SELECT RAISE(ABORT, 'R36-04 blocked watermark insert');
                 END;",
        );
        let g_c4a = orch_c4a.bump_generation(aid_c4a).await;
        orch_c4a
            .spawn_and_wire_driver(
                &ag_c4a,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g_c4a,
            )
            .await
            .expect("spawn codex r36-04a");
        let dl_e4a = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e4a {
            if matches!(
                store_c4a.get_agent(aid_c4a).expect("get").map(|a| a.status),
                Some(AgentStatus::Error { .. })
            ) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        match store_c4a
            .get_agent(aid_c4a)
            .expect("get")
            .expect("ag")
            .status
        {
            AgentStatus::Error { message, .. } => assert!(
                message.contains("R36-04 blocked watermark insert"),
                "R36-04a: unexpected error message: {message}"
            ),
            other => panic!("R36-04a: expected AgentStatus::Error, got {other:?}"),
        }
        assert!(
            !ctrl_c4a.join("thread_start_seen").exists(),
            "R36-04a: peer MUST receive 0 `thread/start` requests when watermark insert fails!"
        );
        detach_daemon_keep_shim(orch_c4a, aid_c4a).await;
        kill_shim_path(&sock_c4a, &ctrl_c4a, shim_c4a).await;

        // (R36-04b) Fork/resume fails -> trigger blocks fallback watermark UPDATE -> 0 `thread/start`!
        let aid_c4b = "ag_r36_04_fb";
        let ctrl_c4b = home_dir.join("ctrl_r36_04_fb");
        std::fs::create_dir_all(&ctrl_c4b).expect("mkdir");
        std::fs::write(ctrl_c4b.join("hold_alt_err"), "1").expect("hold");
        let db_c4b = home_dir.join("r36_04b.db");
        let (store_c4b, orch_c4b) = build_orch(&db_c4b, &home_dir).await;
        let sock_c4b = orch_c4b.shim_socket_path("a", aid_c4b).expect("sock");
        let shim_c4b = spawn_real_py_shim("r36_c4b", &codex_peer_py, &ctrl_c4b, &sock_c4b);
        wait_sock(&sock_c4b).await;
        let (inst_c4b, seq_c4b) = init_codex_shim(&sock_c4b, false).await;
        let ag_c4b = mk_codex_agent(aid_c4b);
        store_c4b.upsert_agent(&ag_c4b, None).expect("ag");
        store_c4b
            .reset_agent_shim_generation_with_instance(aid_c4b, "gen_c4b", &inst_c4b)
            .expect("gen");
        let _ = store_c4b.set_agent_shim_cursor_for_generation(aid_c4b, "gen_c4b", seq_c4b);
        let g_c4b = orch_c4b.bump_generation(aid_c4b).await;
        orch_c4b
            .spawn_and_wire_driver(
                &ag_c4b,
                PathBuf::from("true"),
                None,
                Some("thr_missing".into()),
                false,
                None,
                true,
                g_c4b,
            )
            .await
            .expect("spawn codex r36-04b");
        let dl_res = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_res
            && !ctrl_c4b.join("thread_open_alt_seen").exists()
        {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl_c4b.join("thread_open_alt_seen").exists());
        run_sql(
            &db_c4b,
            "CREATE TRIGGER reject_r36_04_wm_upd BEFORE UPDATE ON shim_rpc_id_watermarks
                 BEGIN
                     SELECT RAISE(ABORT, 'R36-04 blocked fallback watermark update');
                 END;",
        );
        std::fs::write(ctrl_c4b.join("release_alt_err"), "1").expect("release");
        let dl_e4b = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e4b {
            if matches!(
                store_c4b.get_agent(aid_c4b).expect("get").map(|a| a.status),
                Some(AgentStatus::Error { .. })
            ) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        match store_c4b
            .get_agent(aid_c4b)
            .expect("get")
            .expect("ag")
            .status
        {
            AgentStatus::Error { message, .. } => assert!(
                message.contains("R36-04 blocked fallback watermark update"),
                "R36-04b: unexpected fallback error message: {message}"
            ),
            other => panic!("R36-04b: expected AgentStatus::Error, got {other:?}"),
        }
        assert!(
            !ctrl_c4b.join("thread_start_seen").exists(),
            "R36-04b: peer MUST receive 0 fallback `thread/start` requests!"
        );
        detach_daemon_keep_shim(orch_c4b, aid_c4b).await;
        kill_shim_path(&sock_c4b, &ctrl_c4b, shim_c4b).await;

        // (R36-03) Full Codex interrupt watermark + binding + cold reattach + late error isolation
        let aid_c3 = "ag_r36_03_codex";
        let ctrl_c3 = home_dir.join("ctrl_r36_03");
        let db_c3 = home_dir.join("r36_03.db");
        let (store_c3_2, orch_c3_2) = build_orch(&db_c3, &home_dir).await;
        let sock_c3 = orch_c3_2.shim_socket_path("a", aid_c3).expect("sock");
        let shim_c3 = spawn_real_py_shim("r36_c3", &codex_peer_py, &ctrl_c3, &sock_c3);
        wait_sock(&sock_c3).await;
        let (inst_c3, seq_c3) = init_codex_shim(&sock_c3, true).await;
        let gen_c3 = "gen_r36_03".to_string();
        let ag_c3 = mk_codex_agent(aid_c3);
        store_c3_2
            .upsert_agent(&ag_c3, Some("thr_r36_1"))
            .expect("ag");
        store_c3_2
            .reset_agent_shim_generation_with_instance(aid_c3, &gen_c3, &inst_c3)
            .expect("gen");
        let _ = store_c3_2.set_agent_shim_cursor_for_generation(aid_c3, &gen_c3, seq_c3);
        // Seed current-format watermark at 3 (from initial boot thread/start=2) so cold
        // reattach #1 resumes cleanly at Codex's reattach floor 1000!
        store_c3_2
            .reserve_shim_rpc_id(aid_c3, &gen_c3, &inst_c3, 2)
            .expect("seed watermark 3");
        assert_eq!(
            store_c3_2.get_shim_rpc_id_watermark(aid_c3, &gen_c3, &inst_c3),
            Some(3)
        );

        let g_c3_2 = orch_c3_2.bump_generation(aid_c3).await;
        orch_c3_2
            .spawn_and_wire_driver(
                &ag_c3,
                PathBuf::from("true"),
                Some("thr_r36_1".into()),
                None,
                false,
                None,
                true,
                g_c3_2,
            )
            .await
            .expect("reattach #1 codex");

        orch_c3_2
            .send_prompt_with_options(
                aid_c3,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_r36_d".into()),
            )
            .await
            .expect("send D");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_d && !ctrl_c3.join("turn_d_started").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl_c3.join("turn_d_started"))
                .expect("d_started")
                .trim(),
            "1000"
        );

        // Interrupt D -> peer reads `turn/interrupt(1001)` -> verify watermark=1002 & binding row!
        orch_c3_2
            .interrupt_agent(aid_c3)
            .await
            .expect("interrupt D");
        let dl_int = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_int && !ctrl_c3.join("interrupt_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl_c3.join("interrupt_seen"))
                .expect("interrupt_seen")
                .trim(),
            "1001"
        );
        // Independent SQLite check right when peer observed `turn/interrupt(1001)`!
        let ro_store = OrbitStore::open(&db_c3).expect("independent store");
        assert_eq!(
            ro_store.get_shim_rpc_id_watermark(aid_c3, &gen_c3, &inst_c3),
            Some(1002),
            "R36-03: SQLite watermark MUST advance to 1002 before turn/interrupt(1001) hits stdin!"
        );
        let bindings_1001 = ro_store.list_shim_rpc_bindings(aid_c3, &gen_c3, &inst_c3);
        assert!(
            bindings_1001.iter().any(|b| {
                b.rpc_key == "n:1001"
                    && b.rpc_id_num == 1001
                    && b.kind == "control"
                    && b.method == "turn/interrupt"
                    && b.resolved_at_shim_seq == 0
            }),
            "R36-03: SQLite MUST hold unresolved control binding for turn/interrupt(1001): {bindings_1001:?}"
        );
        drop(ro_store);

        // Finish D while HOLDING interrupt(1001)'s response!
        std::fs::write(ctrl_c3.join("finish_d_without_interrupt_reply"), "1").expect("fin D");
        let dl_d_idle = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_d_idle {
            if store_c3_2
                .get_agent(aid_c3)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store_c3_2
                .get_agent(aid_c3)
                .expect("get")
                .expect("ag")
                .status,
            AgentStatus::Idle
        );

        // Detach daemon #2 (keep shim alive), cold-reattach daemon #3!
        detach_daemon_keep_shim(orch_c3_2, aid_c3).await;
        drop(store_c3_2);

        let (store_c3_3, orch_c3_3) = build_orch(&db_c3, &home_dir).await;
        let ag_c3_3 = store_c3_3.get_agent(aid_c3).expect("get").expect("ag");
        let g_c3_3 = orch_c3_3.bump_generation(aid_c3).await;
        orch_c3_3
            .spawn_and_wire_driver(
                &ag_c3_3,
                PathBuf::from("true"),
                Some("thr_r36_1".into()),
                None,
                false,
                None,
                true,
                g_c3_3,
            )
            .await
            .expect("reattach #2 codex");

        // Send E -> MUST allocate id=1002 (NEVER reuse 1001)!
        orch_c3_3
            .send_prompt_with_options(
                aid_c3,
                "PROMPT_E".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_r36_e".into()),
            )
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e && !ctrl_c3.join("turn_e_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl_c3.join("turn_e_seen"))
                .expect("turn_e_seen")
                .trim(),
            "1002",
            "R36-03: prompt E after cold reattach MUST allocate id=1002 (NEVER reuse 1001)!"
        );

        // Release held late error for old interrupt(1001) BEFORE E's real response!
        std::fs::write(ctrl_c3.join("release_late_interrupt_err"), "1").expect("rel err");
        let dl_le = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_le
            && !ctrl_c3.join("late_interrupt_err_sent").exists()
        {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        assert!(
            matches!(
                store_c3_3
                    .get_agent(aid_c3)
                    .expect("get")
                    .expect("ag")
                    .status,
                AgentStatus::Running { .. }
            ),
            "R36-03: late error for old interrupt(1001) MUST NOT mark running prompt E as Error! got: {:?}",
            store_c3_3
                .get_agent(aid_c3)
                .expect("get")
                .expect("ag")
                .status
        );

        // Now release E's real response & final text `EEE-final` -> must settle cleanly to Idle!
        std::fs::write(ctrl_c3.join("release_turn_e_finish"), "1").expect("rel E");
        let dl_e_idle = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e_idle {
            if store_c3_3
                .get_agent(aid_c3)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store_c3_3
                .get_agent(aid_c3)
                .expect("get")
                .expect("ag")
                .status,
            AgentStatus::Idle
        );
        let (evs_e, _) = store_c3_3
            .fetch_timeline_since(aid_c3, 0, 100)
            .expect("tl E");
        let e_finals: Vec<&String> = evs_e
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } if text == "EEE-final" => Some(text),
                _ => None,
            })
            .collect();
        assert_eq!(
            e_finals.len(),
            1,
            "R36-03: prompt E must end with unique `EEE-final`, got: {evs_e:?}"
        );
        detach_daemon_keep_shim(orch_c3_3, aid_c3).await;
        kill_shim_path(&sock_c3, &ctrl_c3, shim_c3).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end Round 37 regression covering ALL 5 findings (`R37-01`, `R37-02`, `R37-03`,
/// `N37-01`, `N37-02`) over real `orbit-shim` + real `AgentOrchestrator` + real SQLite WAL:
/// 1. `R37-01a`: Child closes `stdin` (fd 0) while staying alive -> `set_agent_model("new37")`
///    fails with confirmed pipe-write error (`WriteStdinAck`), DB model stays `None`, peer
///    receives 0 `session/set_model`, and cold reattach keeps DB model `None`.
/// 2. `R37-01b`: Healthy pipe where peer returns JSON-RPC error `-32602 / model unavailable` ->
///    `set_agent_model("bad-model-37")` returns `Err` carrying `-32602`/`model unavailable`, DB
///    model stays `None`, follow-up prompt `E` settles cleanly; 2-step batch (`Plan` + bad
///    model) commits `Plan`, rejects bad model without persisting it, and stays consistent across
///    cold reattach.
/// 3. `R37-02`: Slow SQLite registration TX triggers in-flight timeout carrying `op_id=ctrl_...`
///    while DB model is still `None` -> caller drops receiver -> lock releases & peer confirms
///    `new37` -> driver settles `shim_control_operations` + `agents.model = 'new37'` atomically
///    independent of caller lifetime (verified via `get_control_operation_status(op_id)` + DB +
///    cold reattach); AND cross-restart cold-reattach settlement where Daemon #2 detaches BEFORE
///    peer's `result` arrives and Daemon #3 replays & atomically settles `reattach-model-37`!
/// 4. `R37-03`: Caller task `abort()`ed while its `ControlCommandHandle` is queued (`Pending`)
///    behind a held `session/new` automatically cancels via `Drop` -> 0 `session/set_model` ever
///    reaches the peer and DB model stays `None`.
/// 5. `N37-01`: 80 concurrent `set_agent_model` calls into the 64-slot driver channel while
///    `session/new` is held for 800ms with 400ms timeout -> ALL 80 fail with timeout within ONE
///    unified deadline (~400ms, never waiting `800ms + 400ms`), 0/80 succeed, 0 reach peer.
/// 6. `N37-02`: Fresh Codex startup (`CodexDriver::start`, `reattach_existing_shim = false`)
///    reserves `initialize(id=1)` in `shim_rpc_id_watermarks` (`next_rpc_id == 2` at peer
///    `initialize`, `3` at `thread/start`), and a trigger rejecting watermark insert fails
///    closed with 0 `initialize` and 0 `thread/start` written to peer!
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r37_01_02_03_n37_01_02_control_write_ack_rpc_confirm_reconcile_drop_cancel_and_codex_init()
{
    use std::os::unix::fs::PermissionsExt;

    let home_dir = PathBuf::from(format!(
        "/tmp/o_r37_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_dir_all(&home_dir);
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r37_peer".into(),
            name: "R37 Real Shim ACP Peer".into(),
            description: "R37 deterministic ACP peer".into(),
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
    .expect("register custom acp r37_peer");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r37".into(),
        title: "R37 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };

    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db_p = db.to_path_buf();
        let hd_p = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd_p.clone(),
                "host_r37".into(),
                "tok_r37".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd_p),
            )
            .await;
            (store, orch)
        }
    };

    let run_sql = |db: &std::path::Path, sql: &str| {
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

    let mk_acp_agent = |aid: &str, name: &str| AgentSummary {
        agent_id: aid.to_string(),
        workspace_id: "ws_r37".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.to_string(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some(name.to_string()),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };

    let spawn_real_py_shim = |id_tag: &str,
                              py_script: &std::path::Path,
                              ctrl_dir: &std::path::Path,
                              sock_path: &std::path::Path| {
        std::fs::create_dir_all(ctrl_dir).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            shim_id: format!("r37_{id_tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                py_script.to_string_lossy().to_string(),
                ctrl_dir.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
            sandbox: None,
            egress_proxy_url: None,
        };
        let s = sock_path.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&s, spec).await;
        })
    };

    let wait_sock = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl {
                if s.exists() {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(s.exists(), "shim socket did not appear: {}", s.display());
        }
    };

    let read_rx_methods = |ctrl: &std::path::Path| -> Vec<String> {
        let p = ctrl.join("rx.jsonl");
        let Ok(raw) = std::fs::read_to_string(&p) else {
            return Vec::new();
        };
        raw.lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .filter_map(|v| {
                v.get("method")
                    .and_then(|m| m.as_str())
                    .map(ToOwned::to_owned)
            })
            .collect()
    };

    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(o);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };

    let kill_shim_path =
        |sock: &std::path::Path, ctrl: &std::path::Path, shim_task: tokio::task::JoinHandle<()>| {
            let s = sock.to_path_buf();
            let c = ctrl.to_path_buf();
            async move {
                let _ = std::fs::write(c.join("exit_now"), "1");
                if let Ok(cli) = ShimClient::connect_with_cursor(&s, None, false).await {
                    let _ = cli.kill().await;
                }
                let _ = tokio::time::timeout(std::time::Duration::from_secs(2), shim_task).await;
                let _ = std::fs::remove_file(&s);
            }
        };

    // -------------------------------------------------------------------------
    // Deterministic Generic ACP peer supporting:
    //   - close_stdin (closes fd 0 while child stays alive -> real EPIPE)
    //   - bad-model-37 -> JSON-RPC -32602 / model unavailable
    //   - hold_set_model_reply / release_set_model_reply
    //   - hold_session_new / release_session_new
    // -------------------------------------------------------------------------
    let acp_peer_py = home_dir.join("r37_acp_peer.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
log_path = os.path.join(ctrl, "rx.jsonl")

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def log_rx(method, rid, extra=None):
    with open(log_path, "a") as f:
        f.write(json.dumps({"method": method, "id": rid, "extra": extra}) + "\n")

def wait_file(name, timeout=20.0):
    t0 = time.time()
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if time.time() - t0 > timeout:
            return False
        time.sleep(0.01)
    return True

buf = b""
while True:
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    if os.path.exists(os.path.join(ctrl, "close_stdin")):
        try:
            sys.stdin.close()
        except Exception:
            pass
        try:
            os.close(0)
        except OSError:
            pass
        with open(os.path.join(ctrl, "stdin_closed"), "w") as f:
            f.write("1")
        while not os.path.exists(os.path.join(ctrl, "exit_now")):
            time.sleep(0.05)
        os._exit(0)
    if b"\n" not in buf:
        try:
            ready, _, _ = select.select([0], [], [], 0.02)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            break
        if not ready:
            continue
        try:
            chunk = os.read(0, 4096)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            break
        if not chunk:
            if buf:
                raw_bytes = buf
                buf = b""
            else:
                if os.path.exists(os.path.join(ctrl, "close_stdin")):
                    while not os.path.exists(os.path.join(ctrl, "exit_now")):
                        time.sleep(0.05)
                break
        else:
            buf += chunk
            if b"\n" not in buf:
                continue
            raw_bytes, buf = buf.split(b"\n", 1)
    else:
        raw_bytes, buf = buf.split(b"\n", 1)
    line = raw_bytes.decode("utf-8", errors="replace").strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        log_rx("initialize", rid)
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}},
        })
    elif method in ("session/new", "session/load"):
        log_rx(method, rid)
        with open(os.path.join(ctrl, "session_new_seen"), "w") as f:
            f.write(str(rid))
        if os.path.exists(os.path.join(ctrl, "hold_session_new")):
            wait_file("release_session_new", 25.0)
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r37_sess_1",
                "modes": {
                    "currentModeId": "default",
                    "availableModes": [
                        {"id": "default", "name": "Default"},
                        {"id": "plan", "name": "Plan"},
                        {"id": "accept-edits", "name": "Accept Edits"},
                    ],
                },
            },
        })
    elif method == "session/set_model":
        params = msg.get("params") or {}
        model_id = params.get("modelId", "")
        log_rx("session/set_model", rid, model_id)
        with open(os.path.join(ctrl, "last_set_model"), "w") as f:
            f.write(f"{rid}:{model_id}")
        if os.path.exists(os.path.join(ctrl, "hold_set_model_reply")):
            def delayed_ok(r_id):
                wait_file("release_set_model_reply", 20.0)
                emit({"jsonrpc": "2.0", "id": r_id, "result": {}})
                with open(os.path.join(ctrl, "delayed_set_model_sent"), "w") as f:
                    f.write(str(r_id))
            threading.Thread(target=delayed_ok, args=(rid,), daemon=True).start()
            continue
        if model_id == "bad-model-37":
            emit({
                "jsonrpc": "2.0",
                "id": rid,
                "error": {"code": -32602, "message": "model unavailable"},
            })
        else:
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method in ("session/set_mode", "session/set_config_option"):
        log_rx(method, rid, msg.get("params"))
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/prompt":
        text = "".join(
            b.get("text", "")
            for b in (msg.get("params") or {}).get("prompt", [])
            if isinstance(b, dict)
        )
        log_rx("session/prompt", rid, text)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r37_sess_1",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"ACK:{text}"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r37 acp peer");

    // =========================================================================
    // PART 1 (`R37-01a`): Child closes stdin -> confirmed BrokenPipe error,
    // 0 peer receives, DB unchanged across cold reattach!
    // =========================================================================
    {
        let aid = "ag_r37_01a_epipe";
        let ctrl = home_dir.join("ctrl_r37_01a");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r37_01a.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("01a", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_acp_agent(aid, "r37_peer");
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r37_01a")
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
            .expect("spawn 01a");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r37_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store1.get_persistence_ref(aid).ok().flatten().as_deref(),
            Some("r37_sess_1")
        );

        // Close child stdin (fd 0) while child process stays alive.
        std::fs::write(ctrl.join("close_stdin"), "1").expect("close_stdin");
        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_c && !ctrl.join("stdin_closed").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(
            ctrl.join("stdin_closed").exists(),
            "child did not close stdin"
        );

        let err = orch1
            .set_agent_model(aid, Some("new37".into()))
            .await
            .expect_err("R37-01a: set_agent_model on closed child stdin MUST return Err!");
        assert!(
            err.to_string().contains("failed to send session/set_model"),
            "R37-01a: unexpected error: {err}"
        );
        assert_eq!(
            store1.get_agent(aid).expect("get").expect("ag").model,
            None,
            "R37-01a: DB model MUST stay None on BrokenPipe!"
        );
        assert_eq!(
            read_rx_methods(&ctrl)
                .iter()
                .filter(|m| m.as_str() == "session/set_model")
                .count(),
            0,
            "R37-01a: peer MUST receive 0 session/set_model!"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);

        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r37_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 01a");
        assert_eq!(
            store2.get_agent(aid).expect("get2").expect("ag2").model,
            None,
            "R37-01a: DB model MUST stay None after cold reattach!"
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R37-01b`): Healthy pipe, peer returns JSON-RPC `-32602 / model unavailable`
    // + 2-step batch partial rejection (`Plan` succeeds, bad model rejected)!
    // =========================================================================
    {
        let aid = "ag_r37_01b_rpc_err";
        let ctrl = home_dir.join("ctrl_r37_01b");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r37_01b.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("01b", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_acp_agent(aid, "r37_peer");
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r37_01b")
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
            .expect("spawn 01b");
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r37_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        let err = orch1
            .set_agent_model(aid, Some("bad-model-37".into()))
            .await
            .expect_err("R37-01b: peer -32602 MUST return Err!");
        let err_s = err.to_string();
        assert!(
            err_s.contains("-32602") && err_s.contains("model unavailable"),
            "R37-01b: expected -32602/model unavailable, got: {err_s}"
        );
        assert_eq!(
            store1.get_agent(aid).expect("get").expect("ag").model,
            None,
            "R37-01b: rejected model MUST NOT commit to SQLite!"
        );

        // Follow-up prompt E works cleanly.
        orch1
            .send_prompt_with_options(
                aid,
                "PROMPT_E_01B".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_r37_01b_e".into()),
            )
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut saw_final_reply = false;
        let mut last_status = None;
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store1.fetch_timeline_since(aid, 0, 50).expect("tl");
            saw_final_reply = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "ACK:PROMPT_E_01B"
                )
            });
            last_status = store1.get_agent(aid).expect("get").map(|a| a.status);
            if saw_final_reply && last_status == Some(AgentStatus::Idle) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            saw_final_reply && last_status == Some(AgentStatus::Idle),
            "R37-01b/N43-01: timed out waiting for final reply and Idle (saw_final_reply={saw_final_reply}, last_status={last_status:?})"
        );

        // 2-step batch: mode=Plan (ok) + model="bad-model-37" (-32602) -> partial delivery!
        let batch_err = orch1
            .update_agent(
                aid,
                None,
                Some("bad-model-37".into()),
                None,
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect_err("R37-01b batch: 2nd step -32602 MUST return Err!");
        assert!(
            batch_err.to_string().contains("partially applied")
                && batch_err.to_string().contains("-32602"),
            "R37-01b batch: unexpected err: {batch_err}"
        );
        let ag_after = store1.get_agent(aid).expect("get").expect("ag");
        assert_eq!(ag_after.mode, SessionMode::Plan);
        assert_eq!(ag_after.model, None);

        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        assert_eq!(ag2.mode, SessionMode::Plan);
        assert_eq!(ag2.model, None);
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R37-02`): Durable `op_id` reconciliation across in-flight timeout
    // (slow registration TX) AND across daemon cold reattach!
    // =========================================================================
    {
        let aid = "ag_r37_02_reconcile";
        let ctrl = home_dir.join("ctrl_r37_02");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        let db = home_dir.join("r37_02.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("02", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_acp_agent(aid, "r37_peer");
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r37_02")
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
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r37_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // (3a) Hold exclusive SQLite write lock for 750ms while timeout is 300ms ->
        // command is Dispatched, caller times out returning `op_id=ctrl_...` and drops receiver.
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(300));
        let lock_ready = ctrl.join("sql_lock_held");
        let lock_proc = std::process::Command::new("python3")
            .args([
                "-c",
                "import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute('BEGIN IMMEDIATE')
with open(sys.argv[2], 'w') as f:
    f.write('1')
time.sleep(0.75)
c.execute('COMMIT')
c.close()
",
                db.to_str().expect("db"),
                lock_ready.to_str().expect("ready"),
            ])
            .spawn()
            .expect("spawn sqlite lock holder");
        let dl_lk = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_lk && !lock_ready.exists() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(
            lock_ready.exists(),
            "sqlite lock holder did not acquire lock"
        );

        let err_to = orch1
            .set_agent_model(aid, Some("new37".into()))
            .await
            .expect_err("R37-02a: slow SQLite TX MUST trigger in-flight timeout!");
        let err_to_str = err_to.to_string();
        let op_id = err_to_str
            .split("op_id=")
            .nth(1)
            .map(str::trim)
            .expect("R37-02a: timeout error must carry op_id=ctrl_...")
            .to_string();
        assert!(
            op_id.starts_with("ctrl_"),
            "R37-02a: expected ctrl_* op_id, got {op_id}"
        );
        let mut lock_proc = lock_proc;
        let _ = lock_proc.wait();

        // Independent of dropped caller task, driver completes TX + peer confirms `new37` ->
        // SQLite `shim_control_operations` AND `agents.model` settle automatically!
        let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_s {
            if orch1
                .get_control_operation_status(&op_id)
                .await
                .ok()
                .flatten()
                .is_some_and(|st| st.status == "applied")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_op1 = orch1
            .get_control_operation_status(&op_id)
            .await
            .expect("status query")
            .expect("op_id must exist in SQLite");
        assert_eq!(st_op1.status, "applied");
        assert_eq!(
            store1
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("new37"),
            "R37-02a: agents.model MUST settle to Some(\"new37\") after caller timed out!"
        );

        // Modify another setting (mode=Plan) and verify `new37` persists intact.
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_secs(5));
        orch1
            .set_session_mode(aid, SessionMode::Plan)
            .await
            .expect("set_session_mode Plan");
        let ag_m = store1.get_agent(aid).expect("get").expect("ag");
        assert_eq!(ag_m.mode, SessionMode::Plan);
        assert_eq!(ag_m.model.as_deref(), Some("new37"));

        // (3b) Cross-restart cold-reattach settlement: hold peer reply -> timeout -> detach
        // Daemon #1 -> release peer reply into surviving shim -> Daemon #2 cold-reattaches ->
        // settles `reattach-model-37` atomically!
        std::fs::write(ctrl.join("hold_set_model_reply"), "1").expect("hold reply");
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(300));
        let err_to2 = orch1
            .set_agent_model(aid, Some("reattach-model-37".into()))
            .await
            .expect_err("R37-02b: held peer reply MUST time out in flight!");
        let op_id2 = err_to2
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(str::trim)
            .expect("R37-02b: must carry op_id")
            .to_string();
        let dl_sm2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sm2 {
            if std::fs::read_to_string(ctrl.join("last_set_model"))
                .ok()
                .is_some_and(|s| s.ends_with(":reattach-model-37"))
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let st_pre = orch1
            .get_control_operation_status(&op_id2)
            .await
            .expect("status2")
            .expect("op_id2 must be persisted as dispatched");
        assert_eq!(st_pre.status, "dispatched");
        assert_eq!(
            store1
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("new37"),
            "R37-02b: model must NOT commit before peer confirms!"
        );

        // Detach Daemon #1 (keep shim alive), then release peer's `result: {}` into shim ring.
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        std::fs::write(ctrl.join("release_set_model_reply"), "1").expect("release reply");
        let dl_sent = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sent && !ctrl.join("delayed_set_model_sent").exists()
        {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("delayed_set_model_sent").exists());

        // Cold-reattach Daemon #2 -> replays peer's `result` and settles `reattach-model-37`!
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r37_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 02b");
        let dl_settle2 = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_settle2 {
            if orch2
                .get_control_operation_status(&op_id2)
                .await
                .ok()
                .flatten()
                .is_some_and(|st| st.status == "applied")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_post = orch2
            .get_control_operation_status(&op_id2)
            .await
            .expect("status2 post")
            .expect("op_id2 post");
        assert_eq!(st_post.status, "applied");
        let ag2_post = store2.get_agent(aid).expect("get2").expect("ag2");
        assert_eq!(
            ag2_post.model.as_deref(),
            Some("reattach-model-37"),
            "R37-02b: cold reattach MUST settle `reattach-model-37` onto agents.model!"
        );
        assert_eq!(ag2_post.mode, SessionMode::Plan);
        // Earlier `op_id` also remains queryable across restarts!
        assert_eq!(
            orch2
                .get_control_operation_status(&op_id)
                .await
                .expect("op1")
                .map(|s| s.status),
            Some("applied".to_string())
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 4 (`R37-03`): Caller task `abort()` while queued (`Pending`) cancels
    // automatically via `Drop` -> 0 peer writes, DB model stays None!
    // =========================================================================
    {
        let aid = "ag_r37_03_drop_cancel";
        let ctrl = home_dir.join("ctrl_r37_03");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_session_new"), "1").expect("hold");
        let db = home_dir.join("r37_03.db");
        let (store, orch) = build_orch(&db, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("03", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_acp_agent(aid, "r37_peer");
        store.upsert_agent(&ag, None).expect("ag");
        store
            .reset_agent_shim_generation(aid, "gen_r37_03")
            .expect("gen");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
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
        let dl_sn = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sn && !ctrl.join("session_new_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("session_new_seen").exists());

        // Spawn queued `set_agent_model`, wait for enqueue, then ABORT caller task!
        let orch_c = Arc::clone(&orch);
        let task = tokio::spawn(async move {
            orch_c
                .set_agent_model(aid, Some("aborted-model-37".into()))
                .await
        });
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        task.abort();
        let _ = task.await;

        // Release boot and send a probe prompt to prove `cmd_rx` drained past cancelled cmd.
        std::fs::write(ctrl.join("release_session_new"), "1").expect("release");
        let dl_init = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_init {
            if store.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r37_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store.get_persistence_ref(aid).ok().flatten().as_deref(),
            Some("r37_sess_1"),
            "R37-03: session/new did not initialize persistence_ref"
        );
        orch.send_prompt_with_options(
            aid,
            "PROMPT_PROBE_03".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_r37_03_probe".into()),
        )
        .await
        .expect("probe");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut saw_probe_reply = false;
        let mut last_probe_status = None;
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            saw_probe_reply = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "ACK:PROMPT_PROBE_03"
                )
            });
            last_probe_status = store.get_agent(aid).expect("get").map(|a| a.status);
            if saw_probe_reply && last_probe_status == Some(AgentStatus::Idle) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            saw_probe_reply && last_probe_status == Some(AgentStatus::Idle),
            "R37-03/N44-01: PROMPT_PROBE_03 did not complete cleanly: saw_probe_reply={saw_probe_reply}, last_status={last_probe_status:?}"
        );
        assert_eq!(
            read_rx_methods(&ctrl)
                .iter()
                .filter(|m| m.as_str() == "session/set_model")
                .count(),
            0,
            "R37-03: aborted queued set_agent_model MUST send 0 session/set_model to peer!"
        );
        assert_eq!(store.get_agent(aid).expect("get").expect("ag").model, None);
        detach_daemon_keep_shim(orch, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 5 (`N37-01`): 80 concurrent `set_agent_model` calls into 64-slot
    // channel while `session/new` is held -> ALL 80 fail within ONE unified
    // 400ms deadline, 0/80 succeed, 0 reach peer!
    // =========================================================================
    {
        let aid = "ag_n37_01_flood";
        let ctrl = home_dir.join("ctrl_n37_01");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_session_new"), "1").expect("hold");
        let db = home_dir.join("n37_01.db");
        let (store, orch) = build_orch(&db, &home_dir).await;
        *orch.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(400));
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("n01", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_acp_agent(aid, "r37_peer");
        store.upsert_agent(&ag, None).expect("ag");
        store
            .reset_agent_shim_generation(aid, "gen_n37_01")
            .expect("gen");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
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
        .expect("spawn n01");
        let dl_sn = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sn && !ctrl.join("session_new_seen").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }

        let t0 = tokio::time::Instant::now();
        let mut tasks = Vec::with_capacity(80);
        for i in 0..80 {
            let o = Arc::clone(&orch);
            tasks.push(tokio::spawn(async move {
                o.set_agent_model(aid, Some(format!("flood-{i}"))).await
            }));
        }
        let mut ok_count = 0usize;
        for t in tasks {
            let res = t.await.expect("join flood");
            if res.is_ok() {
                ok_count += 1;
            } else if let Err(e) = res {
                assert!(
                    e.to_string().contains("timed out"),
                    "N37-01: expected timeout error, got: {e}"
                );
            }
        }
        let elapsed = t0.elapsed();
        assert_eq!(ok_count, 0, "N37-01: 0/80 flooded calls may succeed");
        assert!(
            elapsed < std::time::Duration::from_millis(1200),
            "N37-01: all 80 calls must complete under ONE unified 400ms deadline, took {elapsed:?}"
        );

        // Release boot and prove 0 set_model ever reached peer!
        std::fs::write(ctrl.join("release_session_new"), "1").expect("release");
        let dl_init = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_init {
            if store.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r37_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store.get_persistence_ref(aid).ok().flatten().as_deref(),
            Some("r37_sess_1"),
            "N37-01: session/new did not initialize persistence_ref"
        );
        orch.send_prompt_with_options(
            aid,
            "PROMPT_PROBE_N01".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_n37_01_probe".into()),
        )
        .await
        .expect("probe n01");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut saw_probe_reply = false;
        let mut last_probe_status = None;
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            saw_probe_reply = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "ACK:PROMPT_PROBE_N01"
                )
            });
            last_probe_status = store.get_agent(aid).expect("get").map(|a| a.status);
            if saw_probe_reply && last_probe_status == Some(AgentStatus::Idle) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            saw_probe_reply && last_probe_status == Some(AgentStatus::Idle),
            "N37-01/N44-01: PROMPT_PROBE_N01 did not complete cleanly: saw_probe_reply={saw_probe_reply}, last_status={last_probe_status:?}"
        );
        assert_eq!(
            read_rx_methods(&ctrl)
                .iter()
                .filter(|m| m.as_str() == "session/set_model")
                .count(),
            0,
            "N37-01: 0/80 timed-out set_model calls may reach peer!"
        );
        assert_eq!(store.get_agent(aid).expect("get").expect("ag").model, None);
        detach_daemon_keep_shim(orch, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 6 (`N37-02`): Fresh Codex startup (`CodexDriver::start`,
    // `reattach_existing_shim = false`) reserves `initialize(id=1)` in
    // `shim_rpc_id_watermarks` BEFORE writing to shim stdin, and trigger
    // rejection aborts with 0 `initialize` and 0 `thread/start`!
    // =========================================================================
    {
        let fake_orbit_shim = home_dir.join("fake_orbit_codex_shim.py");
        std::fs::write(
            &fake_orbit_shim,
            r#"#!/usr/bin/env python3
import json, os, socket, sqlite3, sys

args = sys.argv[1:]
sock_path = None
for i, a in enumerate(args):
    if a == "--socket" and i + 1 < len(args):
        sock_path = args[i + 1]
spec_raw = sys.stdin.read()
spec = json.loads(spec_raw)
env = spec.get("env") or {}
ctrl = env["N37_CTRL"]
db_path = env["N37_DB"]
os.makedirs(ctrl, exist_ok=True)
rx_log = os.path.join(ctrl, "rx.jsonl")

if os.path.exists(sock_path):
    os.unlink(sock_path)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
os.chmod(sock_path, 0o600)
srv.listen(4)

conn, _ = srv.accept()
rf = conn.makefile("r", encoding="utf-8", buffering=1)
wf = conn.makefile("w", encoding="utf-8", buffering=1)

def send_frame(obj):
    wf.write(json.dumps(obj) + "\n")
    wf.flush()

def query_wm():
    c = sqlite3.connect(db_path, timeout=5.0)
    rows = c.execute("SELECT next_rpc_id FROM shim_rpc_id_watermarks").fetchall()
    c.close()
    return [r[0] for r in rows]

seq = 0
for line in rf:
    line = line.strip()
    if not line:
        continue
    frame = json.loads(line)
    t = frame.get("type")
    if t == "attach":
        send_frame({
            "type": "attach_ack",
            "latest_seq": 0,
            "earliest_buffered_seq": 0,
            "prompt_tracking": True,
            "write_stdin_ack_supported": True,
            "write_idempotency_supported": True,
            "shim_instance_id": "inst_n37_02_fresh",
        })
    elif t == "kill":
        break
    elif t == "write_stdin":
        ack_id = frame.get("write_ack_id")
        if ack_id:
            send_frame({"type": "write_stdin_ack", "write_ack_id": ack_id, "ok": True})
        payload = json.loads(frame["line"])
        method = payload.get("method")
        rid = payload.get("id")
        with open(rx_log, "a") as f:
            f.write(json.dumps({"method": method, "id": rid}) + "\n")
        if method == "initialize":
            with open(os.path.join(ctrl, "wm_at_init"), "w") as f:
                f.write(json.dumps(query_wm()))
            seq += 1
            send_frame({
                "type": "stdout_line",
                "seq": seq,
                "line": json.dumps({"id": rid, "result": {"userAgent": "codex-n37"}}),
            })
        elif method == "thread/start":
            with open(os.path.join(ctrl, "wm_at_thread_start"), "w") as f:
                f.write(json.dumps(query_wm()))
            seq += 1
            send_frame({
                "type": "stdout_line",
                "seq": seq,
                "line": json.dumps({"id": rid, "result": {"thread": {"id": "thr_n37_1"}, "model": "gpt-6.2-sol"}}),
            })
try:
    conn.close()
    srv.close()
    if os.path.exists(sock_path):
        os.unlink(sock_path)
except Exception:
    pass
"#,
        )
        .expect("write fake orbit shim");
        std::fs::set_permissions(&fake_orbit_shim, std::fs::Permissions::from_mode(0o755))
            .expect("chmod fake orbit shim");

        // (6a) Normal fresh Codex boot: watermark == [2] at initialize(1), [3] at thread/start(2)!
        let db_ok = home_dir.join("n37_02_ok.db");
        let ctrl_ok = home_dir.join("ctrl_n37_02_ok");
        std::fs::create_dir_all(&ctrl_ok).expect("mkdir ok");
        let store_ok = Arc::new(OrbitStore::open(&db_ok).expect("open ok"));
        store_ok.upsert_workspace(&mk_ws()).expect("ws ok");
        let aid_ok = "ag_n37_02_ok";
        let mut ag_ok = mk_acp_agent(aid_ok, "codex");
        ag_ok.provider = ProviderKind::Codex;
        ag_ok.acp_agent_id = None;
        store_ok.upsert_agent(&ag_ok, None).expect("upsert ok");
        store_ok
            .reset_agent_shim_generation(aid_ok, "gen_n37_02_ok")
            .expect("gen ok");
        let mut extra_ok = HashMap::new();
        extra_ok.insert("N37_CTRL".into(), ctrl_ok.to_string_lossy().to_string());
        extra_ok.insert("N37_DB".into(), db_ok.to_string_lossy().to_string());
        let sock_ok = home_dir.join("shims").join("n37_02_ok.sock");
        let mut handle_ok =
            orbit_providers::spawn_provider_session(orbit_providers::SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: aid_ok.into(),
                provider: ProviderKind::Codex,
                executable: PathBuf::from("codex"),
                orbit_exe: fake_orbit_shim.clone(),
                shim_socket: sock_ok.clone(),
                runtime_dir: home_dir.clone(),
                cwd: home_dir.clone(),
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
                system_prompt_append: None,
                extra_env: extra_ok,
                reattach_existing_shim: false,
                shim_after_seq: None,
                shim_seq_tracker: Arc::new(AtomicU64::new(0)),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: std::collections::HashSet::new(),
                persisted_reattach_state: orbit_providers::driver::ReattachPersistenceContext {
                    shim_generation_id: "gen_n37_02_ok".into(),
                    rpc_binding_store: Some(orbit_providers::driver::RpcBindingStoreHandle::new(
                        Arc::new(OrbitStoreRpcBindingAdapter {
                            store: Arc::clone(&store_ok),
                            agent_id: aid_ok.into(),
                        }),
                    )),
                    ..Default::default()
                },
                fallback_handoff_context: None,
                persisted_running_bg_tasks: Vec::new(),
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: None,
                acp_spec: None,
            })
            .await
            .expect("N37-02a: normal fresh Codex boot must succeed");

        let dl_ts = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ts && !ctrl_ok.join("wm_at_thread_start").exists() {
            let _ = tokio::time::timeout(
                std::time::Duration::from_millis(30),
                handle_ok.evt_rx.recv(),
            )
            .await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl_ok.join("wm_at_init"))
                .expect("wm_at_init")
                .trim(),
            "[2]",
            "N37-02a: SQLite watermark MUST be 2 at the exact instant peer receives initialize(1)!"
        );
        assert_eq!(
            std::fs::read_to_string(ctrl_ok.join("wm_at_thread_start"))
                .expect("wm_at_thread_start")
                .trim(),
            "[3]",
            "N37-02a: SQLite watermark MUST be 3 at the exact instant peer receives thread/start(2)!"
        );
        let _ = handle_ok.cmd_tx.send(DriverCommand::Shutdown).await;
        drop(handle_ok);

        // (6b) Trigger rejecting `INSERT ON shim_rpc_id_watermarks` -> `CodexDriver::start`
        // fails closed with exact trigger reason AND 0 `initialize` / 0 `thread/start` written!
        let db_rej = home_dir.join("n37_02_rej.db");
        let ctrl_rej = home_dir.join("ctrl_n37_02_rej");
        std::fs::create_dir_all(&ctrl_rej).expect("mkdir rej");
        let store_rej = Arc::new(OrbitStore::open(&db_rej).expect("open rej"));
        store_rej.upsert_workspace(&mk_ws()).expect("ws rej");
        let aid_rej = "ag_n37_02_rej";
        let mut ag_rej = mk_acp_agent(aid_rej, "codex");
        ag_rej.provider = ProviderKind::Codex;
        ag_rej.acp_agent_id = None;
        store_rej.upsert_agent(&ag_rej, None).expect("upsert rej");
        store_rej
            .reset_agent_shim_generation(aid_rej, "gen_n37_02_rej")
            .expect("gen rej");
        run_sql(
            &db_rej,
            "CREATE TRIGGER reject_n37_02_init_wm BEFORE INSERT ON shim_rpc_id_watermarks
                 BEGIN
                     SELECT RAISE(ABORT, 'N37-02 blocked codex init watermark');
                 END;",
        );
        let mut extra_rej = HashMap::new();
        extra_rej.insert("N37_CTRL".into(), ctrl_rej.to_string_lossy().to_string());
        extra_rej.insert("N37_DB".into(), db_rej.to_string_lossy().to_string());
        let sock_rej = home_dir.join("shims").join("n37_02_rej.sock");
        let err_rej =
            match orbit_providers::spawn_provider_session(orbit_providers::SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: aid_rej.into(),
                provider: ProviderKind::Codex,
                executable: PathBuf::from("codex"),
                orbit_exe: fake_orbit_shim.clone(),
                shim_socket: sock_rej.clone(),
                runtime_dir: home_dir.clone(),
                cwd: home_dir.clone(),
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
                system_prompt_append: None,
                extra_env: extra_rej,
                reattach_existing_shim: false,
                shim_after_seq: None,
                shim_seq_tracker: Arc::new(AtomicU64::new(0)),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: std::collections::HashSet::new(),
                persisted_reattach_state: orbit_providers::driver::ReattachPersistenceContext {
                    shim_generation_id: "gen_n37_02_rej".into(),
                    rpc_binding_store: Some(orbit_providers::driver::RpcBindingStoreHandle::new(
                        Arc::new(OrbitStoreRpcBindingAdapter {
                            store: Arc::clone(&store_rej),
                            agent_id: aid_rej.into(),
                        }),
                    )),
                    ..Default::default()
                },
                fallback_handoff_context: None,
                persisted_running_bg_tasks: Vec::new(),
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: None,
                acp_spec: None,
            })
            .await
            {
                Ok(_) => panic!("N37-02b: rejected watermark insert MUST fail CodexDriver::start!"),
                Err(e) => e,
            };
        assert!(
            err_rej.contains("N37-02 blocked codex init watermark"),
            "N37-02b: expected exact SQLite trigger reason, got: {err_rej}"
        );
        let rx_rej = read_rx_methods(&ctrl_rej);
        assert!(
            rx_rej.is_empty(),
            "N37-02b: peer MUST receive 0 initialize and 0 thread/start on rejected watermark, got: {rx_rej:?}"
        );
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end Round 38 regression covering `R38-01` (Claude native control_request/response
/// durability, closed stdin, real errors, legacy fast_mode fallback, cold-reattach settlement),
/// `R38-02` (out-of-order late success never overwrites newer applied value in DB or
/// broadcasts), `R38-03` (combined `update_agent` crash-safe `'reserved' -> 'dispatched'`
/// resumption across daemon restarts, cascade `'cancelled'` on rejection, and `Exited`
/// convergence), and `R38-04` (SQLite settlement failure keeps bindings intact, returns Err,
/// fences `confirmed_shim_cursor < frame_seq` across follow-up prompt E, and cleanly settles
/// on cold-reattach replay with 0 duplicate prompt E messages).
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r38_01_02_03_04_claude_control_out_of_order_batch_resume_and_settle_fault_recovery() {
    use std::os::unix::fs::PermissionsExt;

    let home_dir = PathBuf::from(format!(
        "/tmp/o_r38_{}_{}",
        std::process::id(),
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    let _ = std::fs::remove_dir_all(&home_dir);
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r38_peer".into(),
            name: "R38 Real Shim ACP Peer".into(),
            description: "R38 deterministic ACP peer".into(),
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
    .expect("register custom acp r38_peer");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r38".into(),
        title: "R38 Workspace".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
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
    };

    let build_orch = |db: &std::path::Path, hd: &std::path::Path| {
        let db_p = db.to_path_buf();
        let hd_p = hd.to_path_buf();
        let ws = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db_p).expect("open store"));
            store.upsert_workspace(&ws).expect("upsert ws");
            let orch = AgentOrchestrator::new(
                hd_p.clone(),
                "host_r38".into(),
                "tok_r38".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(hd_p),
            )
            .await;
            (store, orch)
        }
    };

    let run_sql = |db: &std::path::Path, sql: &str| {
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

    let mk_agent = |aid: &str, provider: ProviderKind, acp_id: Option<&str>| AgentSummary {
        agent_id: aid.to_string(),
        workspace_id: "ws_r38".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.to_string(),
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
        last_activity_at: Some(now),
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
        created_at: now,
        updated_at: now,
    };

    let spawn_real_py_shim = |id_tag: &str,
                              py_script: &std::path::Path,
                              ctrl_dir: &std::path::Path,
                              sock_path: &std::path::Path| {
        std::fs::create_dir_all(ctrl_dir).expect("mkdir ctrl");
        let mut env = HashMap::new();
        env.insert("ORBIT_HOME".into(), home_dir.to_string_lossy().to_string());
        let spec = orbit_shim::ShimSpawnSpec {
            shim_id: format!("r38_{id_tag}"),
            mode: orbit_shim::ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                py_script.to_string_lossy().to_string(),
                ctrl_dir.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env,
            cleanup_paths: Vec::new(),
            sandbox: None,
            egress_proxy_url: None,
        };
        let sock_c = sock_path.to_path_buf();
        tokio::spawn(async move {
            let _ = orbit_shim::run_shim(&sock_c, spec).await;
        })
    };

    let wait_sock = |sock: &std::path::Path| {
        let p = sock.to_path_buf();
        async move {
            let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < dl && !p.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            assert!(p.exists(), "shim socket never appeared: {}", p.display());
        }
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

    let kill_shim_path =
        |sock: &std::path::Path, ctrl: &std::path::Path, shim_task: tokio::task::JoinHandle<()>| {
            let s = sock.to_path_buf();
            let c = ctrl.to_path_buf();
            async move {
                let _ = std::fs::write(c.join("exit_now"), "1");
                if let Ok(client) = ShimClient::connect_with_cursor(&s, None, false).await {
                    let _ = client.kill().await;
                }
                let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_task).await;
            }
        };

    let read_rx_lines = |ctrl: &std::path::Path| -> Vec<String> {
        std::fs::read_to_string(ctrl.join("rx.log"))
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect()
    };

    // ---- Fake Claude NDJSON peer script (R38-01) ----
    let claude_peer_py = home_dir.join("claude_peer_r38.py");
    std::fs::write(
        &claude_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
emit_lock = threading.Lock()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def log_rx(line):
    with open(os.path.join(ctrl, "rx.log"), "a") as f:
        f.write(line + "\n")

def wait_file(name, timeout=20.0):
    t0 = time.time()
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if time.time() - t0 > timeout:
            return False
        time.sleep(0.01)
    return True

emit({"type": "system", "subtype": "init", "session_id": "r38_claude_sess_1", "model": "claude-opus-4-6"})

buf = b""
while True:
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    if os.path.exists(os.path.join(ctrl, "close_stdin")):
        try:
            sys.stdin.close()
        except Exception:
            pass
        try:
            os.close(0)
        except OSError:
            pass
        with open(os.path.join(ctrl, "stdin_closed"), "w") as f:
            f.write("1")
        while not os.path.exists(os.path.join(ctrl, "exit_now")):
            time.sleep(0.05)
        os._exit(0)
    if b"\n" not in buf:
        try:
            ready, _, _ = select.select([0], [], [], 0.02)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            break
        if not ready:
            continue
        try:
            chunk = os.read(0, 4096)
        except Exception:
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            break
        if not chunk:
            if buf:
                raw_bytes = buf
                buf = b""
            else:
                if os.path.exists(os.path.join(ctrl, "close_stdin")):
                    while not os.path.exists(os.path.join(ctrl, "exit_now")):
                        time.sleep(0.05)
                break
        else:
            buf += chunk
            if b"\n" not in buf:
                continue
            raw_bytes, buf = buf.split(b"\n", 1)
    else:
        raw_bytes, buf = buf.split(b"\n", 1)
    line = raw_bytes.decode("utf-8", errors="replace").strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    if msg.get("type") == "control_request":
        rid = msg.get("request_id", "")
        req = msg.get("request") or {}
        subtype = req.get("subtype", "")
        log_rx(f"{subtype}:{rid}:{json.dumps(req, sort_keys=True)}")
        if subtype == "set_model":
            model = req.get("model", "")
            with open(os.path.join(ctrl, "last_set_model"), "w") as f:
                f.write(f"{rid}:{model}")
            if model == "bad-claude-38":
                emit({"type": "control_response", "response": {"subtype": "error", "request_id": rid, "error": "model unavailable"}})
            elif os.path.exists(os.path.join(ctrl, "hold_ctrl_reply")):
                def delayed_reply(r=rid):
                    if wait_file("release_ctrl_reply", 20.0):
                        emit({"type": "control_response", "response": {"subtype": "success", "request_id": r}})
                        with open(os.path.join(ctrl, "delayed_ctrl_sent"), "w") as f:
                            f.write(r)
                threading.Thread(target=delayed_reply, daemon=True).start()
            else:
                emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid}})
        elif subtype == "set_permission_mode":
            if os.path.exists(os.path.join(ctrl, "reject_mode")):
                emit({"type": "control_response", "response": {"subtype": "error", "request_id": rid, "error": "permission mode rejected"}})
            else:
                emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid}})
        elif subtype == "apply_flag_settings":
            settings = req.get("settings") or {}
            if "fastMode" in settings:
                if os.path.exists(os.path.join(ctrl, "reject_fast_policy")):
                    emit({"type": "control_response", "response": {"subtype": "error", "request_id": rid, "error": "Fast mode is disabled by organization policy"}})
                elif os.path.exists(os.path.join(ctrl, "reject_fast_unsupported")):
                    emit({"type": "control_response", "response": {"subtype": "error", "request_id": rid, "error": "Unknown control request subtype: apply_flag_settings"}})
                else:
                    emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid}})
            else:
                emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid}})
        else:
            emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid}})
"#,
    )
    .expect("write claude_peer_r38.py");
    std::fs::set_permissions(&claude_peer_py, std::fs::Permissions::from_mode(0o755))
        .expect("chmod");

    // ---- Fake ACP NDJSON peer script (R38-02, R38-03, R38-04) ----
    let acp_peer_py = home_dir.join("acp_peer_r38.py");
    std::fs::write(
        &acp_peer_py,
        r#"import json, os, select, sys, threading, time
ctrl = sys.argv[1]
emit_lock = threading.Lock()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def log_rx(line):
    with open(os.path.join(ctrl, "rx.log"), "a") as f:
        f.write(line + "\n")

def wait_file(name, timeout=20.0):
    t0 = time.time()
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        if time.time() - t0 > timeout:
            return False
        time.sleep(0.01)
    return True

while True:
    raw = sys.stdin.readline()
    if not raw:
        break
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        log_rx(f"initialize:{rid}")
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method in ("session/new", "session/load"):
        log_rx(f"{method}:{rid}")
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "sessionId": "r38_acp_sess_1",
                "modes": {
                    "currentModeId": "default",
                    "availableModes": [
                        {"id": "default", "name": "Default"},
                        {"id": "plan", "name": "Plan"},
                        {"id": "accept-edits", "name": "Accept Edits"},
                    ],
                },
                "configOptions": [
                    {"id": "reasoning_effort", "name": "Effort", "type": "select", "currentValue": "medium",
                     "options": [{"value": "low"}, {"value": "medium"}, {"value": "high"}]},
                ],
            },
        })
    elif method == "session/set_mode":
        mid = params.get("modeId", "")
        log_rx(f"session/set_mode:{rid}:{mid}")
        with open(os.path.join(ctrl, "last_set_mode"), "w") as f:
            f.write(f"{rid}:{mid}")
        if os.path.exists(os.path.join(ctrl, "hold_set_mode_reply")):
            def delayed_mode(r=rid):
                if wait_file("release_set_mode_reply", 20.0):
                    if os.path.exists(os.path.join(ctrl, "reject_held_set_mode")):
                        emit({"jsonrpc": "2.0", "id": r, "error": {"code": -32602, "message": "mode rejected after restart"}})
                    else:
                        emit({"jsonrpc": "2.0", "id": r, "result": {}})
                    with open(os.path.join(ctrl, "delayed_mode_sent"), "w") as f:
                        f.write(str(r))
            threading.Thread(target=delayed_mode, daemon=True).start()
        else:
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_model":
        model = params.get("modelId", "")
        log_rx(f"session/set_model:{rid}:{model}")
        with open(os.path.join(ctrl, "last_set_model"), "w") as f:
            f.write(f"{rid}:{model}")
        if os.path.exists(os.path.join(ctrl, "exit_on_set_model")):
            os._exit(1)
        elif model == "first38" and os.path.exists(os.path.join(ctrl, "hold_first38")):
            def delayed_first(r=rid):
                if wait_file("release_first38", 20.0):
                    emit({"jsonrpc": "2.0", "id": r, "result": {}})
                    with open(os.path.join(ctrl, "first38_replied"), "w") as f:
                        f.write(str(r))
            threading.Thread(target=delayed_first, daemon=True).start()
        else:
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
            if model == "second38":
                with open(os.path.join(ctrl, "second38_replied"), "w") as f:
                    f.write(str(rid))
    elif method == "session/set_config_option":
        val = params.get("value", "")
        log_rx(f"session/set_config_option:{rid}:{val}")
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/prompt":
        prompt_text = ""
        for blk in params.get("prompt") or []:
            if isinstance(blk, dict) and blk.get("type") == "text":
                prompt_text += blk.get("text", "")
        log_rx(f"session/prompt:{rid}:{prompt_text}")
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r38_acp_sess_1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"ACK:{prompt_text}"}},
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write acp_peer_r38.py");
    std::fs::set_permissions(&acp_peer_py, std::fs::Permissions::from_mode(0o755)).expect("chmod");

    // =========================================================================
    // PART 1 (`R38-01`): Claude native `control_request` / `control_response`
    // =========================================================================
    {
        // (1a) Real errors (`model unavailable`, `permission mode rejected`), real vs legacy
        // fast_mode error, and cross-restart cold-reattach settlement on real Claude actor!
        let aid = "ag_r38_01_claude";
        let ctrl = home_dir.join("ctrl_r38_01");
        let db = home_dir.join("r38_01.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("01_claude", &claude_peer_py, &ctrl, &sock);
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
        let mut ag = mk_agent(aid, ProviderKind::ClaudeCode, None);
        ag.model = Some("claude-opus-4-6".into());
        store1
            .upsert_agent(&ag, Some("r38_claude_sess_1"))
            .expect("upsert claude ag");
        store1
            .reset_agent_shim_generation_with_instance(aid, "gen_r38_01", &inst1)
            .expect("gen");
        let _ = store1.set_agent_shim_cursor_for_generation(aid, "gen_r38_01", 1);
        let g1 = orch1.bump_generation(aid).await;
        orch1
            .spawn_and_wire_driver(
                &ag,
                PathBuf::from("true"),
                Some("r38_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g1,
            )
            .await
            .expect("reattach claude");

        // Peer rejects bad-claude-38 -> Err with exact reason, DB model stays claude-opus-4-6!
        let err_m = orch1
            .set_agent_model(aid, Some("bad-claude-38".into()))
            .await
            .expect_err("R38-01: bad Claude model MUST fail!");
        assert!(
            err_m.to_string().contains("model unavailable"),
            "R38-01: expected exact peer error, got: {err_m}"
        );
        assert_eq!(
            store1
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("claude-opus-4-6")
        );

        // Peer rejects set_permission_mode -> Err, DB mode stays Default!
        std::fs::write(ctrl.join("reject_mode"), "1").expect("reject_mode");
        let err_md = orch1
            .set_session_mode(aid, SessionMode::Plan)
            .await
            .expect_err("R38-01: rejected Claude mode MUST fail!");
        assert!(err_md.to_string().contains("permission mode rejected"));
        assert_eq!(
            store1.get_agent(aid).expect("get").expect("ag").mode,
            SessionMode::Default
        );
        let _ = std::fs::remove_file(ctrl.join("reject_mode"));

        // Real fast_mode policy error -> Err, fast_mode stays false!
        std::fs::write(ctrl.join("reject_fast_policy"), "1").expect("reject_fast_policy");
        let err_fm = orch1
            .update_agent(aid, None, None, None, Some(true), None, None, None, None)
            .await
            .expect_err("R38-01: policy-rejected fast_mode MUST fail!");
        assert!(err_fm.to_string().contains("organization policy"));
        assert!(!store1.get_agent(aid).expect("get").expect("ag").fast_mode);
        let _ = std::fs::remove_file(ctrl.join("reject_fast_policy"));

        // Legacy unsupported fast_mode error -> graceful compatibility fallback!
        std::fs::write(ctrl.join("reject_fast_unsupported"), "1").expect("reject_fast_unsupported");
        let upd_fm = orch1
            .update_agent(aid, None, None, None, Some(true), None, None, None, None)
            .await
            .expect("R38-01: legacy unsupported fast_mode falls back gracefully");
        assert!(upd_fm.fast_mode);
        let _ = std::fs::remove_file(ctrl.join("reject_fast_unsupported"));

        // Cross-restart cold-reattach settlement for Claude set_model!
        std::fs::write(ctrl.join("hold_ctrl_reply"), "1").expect("hold_ctrl_reply");
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(300));
        let err_to = orch1
            .set_agent_model(aid, Some("reattach-claude-38".into()))
            .await
            .expect_err("R38-01: held Claude reply must time out");
        let op_id = err_to
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(str::trim)
            .expect("op_id")
            .to_string();
        let dl_m = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m {
            if std::fs::read_to_string(ctrl.join("last_set_model"))
                .ok()
                .is_some_and(|s| s.ends_with(":reattach-claude-38"))
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(
            store1
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("claude-opus-4-6"),
            "R38-01: model MUST NOT commit before control_response confirms!"
        );
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        std::fs::write(ctrl.join("release_ctrl_reply"), "1").expect("release");
        let dl_sent = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sent && !ctrl.join("delayed_ctrl_sent").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("delayed_ctrl_sent").exists());

        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r38_claude_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach claude 2");
        let dl_s = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_s {
            if orch2
                .get_control_operation_status(&op_id)
                .await
                .ok()
                .flatten()
                .is_some_and(|s| s.status == "applied")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("get2")
                .expect("ag2")
                .model
                .as_deref(),
            Some("reattach-claude-38"),
            "R38-01: Claude cold-reattach MUST settle reattach-claude-38!"
        );

        // Closed child stdin while alive -> WriteStdinAck fails, model stays reattach-claude-38!
        std::fs::write(ctrl.join("close_stdin"), "1").expect("close_stdin");
        let dl_cl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_cl && !ctrl.join("stdin_closed").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("stdin_closed").exists());
        let _ = orch2
            .set_agent_model(aid, Some("closed-stdin-claude".into()))
            .await
            .expect_err("R38-01: closed Claude stdin MUST return Err!");
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("get2")
                .expect("ag2")
                .model
                .as_deref(),
            Some("reattach-claude-38")
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 2 (`R38-02`): Out-of-order late success NEVER overwrites newer model
    // =========================================================================
    {
        let aid = "ag_r38_02_ooo";
        let ctrl = home_dir.join("ctrl_r38_02");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_first38"), "1").expect("hold_first38");
        let db = home_dir.join("r38_02.db");
        let (store, orch) = build_orch(&db, &home_dir).await;
        let mut bcast_rx = orch.broadcast_tx.subscribe();
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("02_ooo", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_agent(aid, ProviderKind::Acp, Some("r38_peer"));
        store.upsert_agent(&ag, None).expect("ag");
        store
            .reset_agent_shim_generation(aid, "gen_r38_02")
            .expect("gen");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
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
        let dl_init = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_init {
            if store.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r38_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        // Fire `first38` (held by peer), wait until peer sees it, then fire `second38` (replied immediately).
        let orch_f1 = Arc::clone(&orch);
        let t1 =
            tokio::spawn(async move { orch_f1.set_agent_model(aid, Some("first38".into())).await });
        let dl_f1 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_f1 {
            if std::fs::read_to_string(ctrl.join("last_set_model"))
                .ok()
                .is_some_and(|s| s.ends_with(":first38"))
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        orch.set_agent_model(aid, Some("second38".into()))
            .await
            .expect("R38-02: second38 succeeds first");
        assert_eq!(
            store
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("second38")
        );
        // Drain earlier broadcasts, then release late `first38` reply!
        while bcast_rx.try_recv().is_ok() {}
        std::fs::write(ctrl.join("release_first38"), "1").expect("release_first38");
        t1.await.expect("join t1").expect("t1 ok");

        // DB MUST stay `second38` AND every subsequent AgentUpdated broadcast MUST carry `second38`!
        assert_eq!(
            store
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .model
                .as_deref(),
            Some("second38"),
            "R38-02: late first38 response MUST NEVER overwrite newer second38!"
        );
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        while let Ok(ev) = bcast_rx.try_recv() {
            if let DaemonBroadcast::AgentUpdated(upd) = ev
                && upd.agent_id == aid
            {
                assert_eq!(
                    upd.model.as_deref(),
                    Some("second38"),
                    "R38-02: broadcast after second38 MUST NOT regress to first38!"
                );
            }
        }
        detach_daemon_keep_shim(orch, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================
    // PART 3 (`R38-03`): Combined `update_agent(Plan, "m2", High)` across restart:
    //   (3a) step 0 succeeds -> step 1 & 2 auto-resume once each;
    //   (3b) step 0 rejected -> step 1 & 2 atomically cancelled, 0 sent to peer;
    //   (3c) shim exits in-flight -> pending items converge to terminal state.
    // =========================================================================
    {
        // (3a) Resume remaining steps across daemon restart
        let aid = "ag_r38_03a_resume";
        let ctrl = home_dir.join("ctrl_r38_03a");
        std::fs::create_dir_all(&ctrl).expect("mkdir");
        std::fs::write(ctrl.join("hold_set_mode_reply"), "1").expect("hold");
        let db = home_dir.join("r38_03a.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        *orch1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(300));
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("03a", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_agent(aid, ProviderKind::Acp, Some("r38_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r38_03a")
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
            .expect("spawn 03a");
        let dl_init = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_init {
            if store1.get_persistence_ref(aid).ok().flatten().as_deref() == Some("r38_acp_sess_1") {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let err_to = orch1
            .update_agent(
                aid,
                None,
                Some("m2".into()),
                Some(ReasoningEffort::High),
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect_err("R38-03a: held step 0 times out in flight");
        let op_id = err_to
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(str::trim)
            .expect("op_id")
            .to_string();
        let dl_m0 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_m0 && !ctrl.join("last_set_mode").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let pre_st = orch1
            .get_control_operation_status(&op_id)
            .await
            .expect("st")
            .expect("op exists");
        assert_eq!(pre_st.status, "dispatched");
        assert_eq!(pre_st.items.len(), 3);
        assert_eq!(pre_st.items[0].status, "dispatched");
        assert_eq!(pre_st.items[1].status, "reserved");
        assert_eq!(pre_st.items[2].status, "reserved");
        assert!(!pre_st.items[1].request_payload.is_empty());
        assert!(!pre_st.items[2].request_payload.is_empty());

        // Detach Daemon #1, release step 0 reply, cold-reattach Daemon #2!
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        std::fs::write(ctrl.join("release_set_mode_reply"), "1").expect("release");
        let dl_sent = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sent && !ctrl.join("delayed_mode_sent").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r38_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 03a");
        let dl_done = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_done {
            if orch2
                .get_control_operation_status(&op_id)
                .await
                .ok()
                .flatten()
                .is_some_and(|s| s.status == "applied")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let post_st = orch2
            .get_control_operation_status(&op_id)
            .await
            .expect("post st")
            .expect("op");
        assert_eq!(post_st.status, "applied");
        assert!(post_st.items.iter().all(|i| i.status == "applied"));
        let ag_done = store2.get_agent(aid).expect("get").expect("ag");
        assert_eq!(ag_done.mode, SessionMode::Plan);
        assert_eq!(ag_done.model.as_deref(), Some("m2"));
        assert_eq!(ag_done.effort, Some(ReasoningEffort::High));
        let rx = read_rx_lines(&ctrl);
        assert_eq!(
            rx.iter()
                .filter(|l| l.starts_with("session/set_mode:"))
                .count(),
            1
        );
        assert_eq!(
            rx.iter()
                .filter(|l| l.starts_with("session/set_model:"))
                .count(),
            1
        );
        assert_eq!(
            rx.iter()
                .filter(|l| l.starts_with("session/set_config_option:"))
                .count(),
            1
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;

        // (3b) Step 0 rejected after daemon restart -> steps 1 & 2 atomically cancelled, 0 sent!
        let aid_b = "ag_r38_03b_cancel";
        let ctrl_b = home_dir.join("ctrl_r38_03b");
        std::fs::create_dir_all(&ctrl_b).expect("mkdir");
        std::fs::write(ctrl_b.join("hold_set_mode_reply"), "1").expect("hold");
        std::fs::write(ctrl_b.join("reject_held_set_mode"), "1").expect("reject");
        let db_b = home_dir.join("r38_03b.db");
        let (store_b1, orch_b1) = build_orch(&db_b, &home_dir).await;
        *orch_b1.control_ack_timeout.write().await = Some(std::time::Duration::from_millis(300));
        let sock_b = orch_b1.shim_socket_path("a", aid_b).expect("sock");
        let shim_b = spawn_real_py_shim("03b", &acp_peer_py, &ctrl_b, &sock_b);
        wait_sock(&sock_b).await;
        let ag_b = mk_agent(aid_b, ProviderKind::Acp, Some("r38_peer"));
        store_b1.upsert_agent(&ag_b, None).expect("ag");
        store_b1
            .reset_agent_shim_generation(aid_b, "gen_r38_03b")
            .expect("gen");
        let gb1 = orch_b1.bump_generation(aid_b).await;
        orch_b1
            .spawn_and_wire_driver(
                &ag_b,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                gb1,
            )
            .await
            .expect("spawn 03b");
        let dl_ib = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ib {
            if store_b1
                .get_persistence_ref(aid_b)
                .ok()
                .flatten()
                .as_deref()
                == Some("r38_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let err_b = orch_b1
            .update_agent(
                aid_b,
                None,
                Some("m2-never".into()),
                Some(ReasoningEffort::High),
                None,
                Some(SessionMode::Plan),
                None,
                None,
                None,
            )
            .await
            .expect_err("R38-03b timeout");
        let op_b = err_b
            .to_string()
            .split("op_id=")
            .nth(1)
            .map(str::trim)
            .expect("op_b")
            .to_string();
        let dl_mb = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_mb && !ctrl_b.join("last_set_mode").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        detach_daemon_keep_shim(orch_b1, aid_b).await;
        drop(store_b1);
        std::fs::write(ctrl_b.join("release_set_mode_reply"), "1").expect("release");
        let dl_sb = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_sb && !ctrl_b.join("delayed_mode_sent").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let (store_b2, orch_b2) = build_orch(&db_b, &home_dir).await;
        let ag_b2 = store_b2.get_agent(aid_b).expect("get").expect("ag");
        let gb2 = orch_b2.bump_generation(aid_b).await;
        orch_b2
            .spawn_and_wire_driver(
                &ag_b2,
                PathBuf::from("true"),
                Some("r38_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                gb2,
            )
            .await
            .expect("reattach 03b");
        let dl_rb = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_rb {
            if orch_b2
                .get_control_operation_status(&op_b)
                .await
                .ok()
                .flatten()
                .is_some_and(|s| s.status == "rejected")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_b = orch_b2
            .get_control_operation_status(&op_b)
            .await
            .expect("st_b")
            .expect("op_b");
        assert_eq!(st_b.status, "rejected");
        assert_eq!(st_b.items[0].status, "rejected");
        assert_eq!(st_b.items[1].status, "cancelled");
        assert_eq!(st_b.items[2].status, "cancelled");
        let rx_b = read_rx_lines(&ctrl_b);
        assert_eq!(
            rx_b.iter()
                .filter(|l| l.starts_with("session/set_model:"))
                .count(),
            0
        );
        assert_eq!(
            rx_b.iter()
                .filter(|l| l.starts_with("session/set_config_option:"))
                .count(),
            0
        );
        let ag_b_final = store_b2.get_agent(aid_b).expect("get").expect("ag");
        assert_eq!(ag_b_final.mode, SessionMode::Default);
        assert_eq!(ag_b_final.model, None);
        assert_eq!(ag_b_final.effort, None);
        detach_daemon_keep_shim(orch_b2, aid_b).await;
        kill_shim_path(&sock_b, &ctrl_b, shim_b).await;

        // (3c) Real ShimFrame::Exited while step 0 in-flight -> converges to write_failed + cancelled!
        let aid_c = "ag_r38_03c_exit";
        let ctrl_c = home_dir.join("ctrl_r38_03c");
        std::fs::create_dir_all(&ctrl_c).expect("mkdir");
        std::fs::write(ctrl_c.join("exit_on_set_model"), "1").expect("exit_on");
        let db_c = home_dir.join("r38_03c.db");
        let (store_c, orch_c) = build_orch(&db_c, &home_dir).await;
        let sock_c = orch_c.shim_socket_path("a", aid_c).expect("sock");
        let shim_c = spawn_real_py_shim("03c", &acp_peer_py, &ctrl_c, &sock_c);
        wait_sock(&sock_c).await;
        let ag_c = mk_agent(aid_c, ProviderKind::Acp, Some("r38_peer"));
        store_c.upsert_agent(&ag_c, None).expect("ag");
        store_c
            .reset_agent_shim_generation(aid_c, "gen_r38_03c")
            .expect("gen");
        let gc1 = orch_c.bump_generation(aid_c).await;
        orch_c
            .spawn_and_wire_driver(
                &ag_c,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                gc1,
            )
            .await
            .expect("spawn 03c");
        let dl_ic = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ic {
            if store_c.get_persistence_ref(aid_c).ok().flatten().as_deref()
                == Some("r38_acp_sess_1")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let _ = orch_c
            .update_agent(
                aid_c,
                None,
                Some("crash-model".into()),
                Some(ReasoningEffort::High),
                None,
                None,
                None,
                None,
                None,
            )
            .await
            .expect_err("R38-03c: child exit must fail update_agent");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), shim_c).await;
        // Verify zero pending ('reserved' | 'dispatched') control ops remain!
        let remaining = store_c.list_pending_shim_control_operations(aid_c, "gen_r38_03c", "");
        assert!(
            remaining.is_empty(),
            "R38-03c: exited shim MUST leave 0 pending control ops, got: {remaining:?}"
        );
        detach_daemon_keep_shim(orch_c, aid_c).await;
    }

    // =========================================================================
    // PART 4 (`R38-04`): SQLite settlement failure -> Err + bindings intact +
    //   cursor fenced < frame_seq across prompt E + cold-reattach recovery (0 dupes)!
    // =========================================================================
    {
        let aid = "ag_r38_04_settle_fault";
        let ctrl = home_dir.join("ctrl_r38_04");
        let db = home_dir.join("r38_04.db");
        let (store1, orch1) = build_orch(&db, &home_dir).await;
        let sock = orch1.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_py_shim("04_fault", &acp_peer_py, &ctrl, &sock);
        wait_sock(&sock).await;
        let ag = mk_agent(aid, ProviderKind::Acp, Some("r38_peer"));
        store1.upsert_agent(&ag, None).expect("ag");
        store1
            .reset_agent_shim_generation(aid, "gen_r38_04")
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
            .expect("spawn 04");
        let dl_init = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut init_ref = None;
        let mut init_cur = None;
        while tokio::time::Instant::now() < dl_init {
            init_ref = store1.get_persistence_ref(aid).ok().flatten();
            init_cur = store1.get_agent_shim_cursor(aid);
            if init_ref.as_deref() == Some("r38_acp_sess_1") && init_cur.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            init_ref.as_deref() == Some("r38_acp_sess_1") && init_cur.is_some(),
            "R38-04: timed out waiting for persistence_ref + shim_cursor (ref={init_ref:?}, cur={init_cur:?})"
        );
        let pre_cursor = init_cur.expect("verified Some above");

        // Inject SQLite fault rejecting `UPDATE shim_control_operations SET status = 'applied'`!
        run_sql(
            &db,
            "CREATE TRIGGER reject_r38_04_settle BEFORE UPDATE ON shim_control_operations
                 WHEN NEW.status = 'applied'
                 BEGIN
                     SELECT RAISE(ABORT, 'R38-04 injected settle fault');
                 END;",
        );

        let err_s = orch1
            .set_agent_model(aid, Some("settled-after-fault-38".into()))
            .await
            .expect_err("R38-04: failed SQLite settlement MUST return Err, NEVER Ok!");
        assert!(
            err_s.to_string().contains("R38-04 injected settle fault"),
            "R38-04: expected injected fault reason, got: {err_s}"
        );
        assert_eq!(
            store1.get_agent(aid).expect("get").expect("ag").model,
            None,
            "R38-04: agents.model MUST stay None when settlement failed!"
        );

        // Send follow-up prompt E while trigger is STILL installed!
        orch1
            .send_prompt_with_options(
                aid,
                "PROMPT_E_R38_04".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some("u_r38_04_prompt_e".into()),
            )
            .await
            .expect("prompt E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store1.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                    if text == "ACK:PROMPT_E_R38_04"
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        // Cursor MUST stay fenced at or below pre-control-response seq (<= pre_cursor)!
        let fenced_cursor = store1.get_agent_shim_cursor(aid).expect("fenced cur");
        assert!(
            fenced_cursor <= pre_cursor,
            "R38-04: confirmed_shim_cursor MUST stay fenced <= {pre_cursor} while control settlement failed, got {fenced_cursor}"
        );

        // Detach Daemon #1, drop the fault trigger, cold-reattach Daemon #2!
        detach_daemon_keep_shim(orch1, aid).await;
        drop(store1);
        run_sql(&db, "DROP TRIGGER reject_r38_04_settle;");

        let (store2, orch2) = build_orch(&db, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get2").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                PathBuf::from("true"),
                Some("r38_acp_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach 04");
        let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_rec {
            if store2
                .get_agent(aid)
                .ok()
                .flatten()
                .and_then(|a| a.model)
                .as_deref()
                == Some("settled-after-fault-38")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store2
                .get_agent(aid)
                .expect("get2")
                .expect("ag2")
                .model
                .as_deref(),
            Some("settled-after-fault-38"),
            "R38-04: cold reattach MUST replay unsettled frame and commit agents.model!"
        );
        // Prompt E MUST have ZERO duplicate UserPrompt or AssistantMessage rows after replay!
        let (evs_after, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl after");
        let user_e_count = evs_after
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_E_R38_04"))
            .count();
        let asst_e_count = evs_after
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "ACK:PROMPT_E_R38_04"))
            .count();
        assert_eq!(
            user_e_count, 1,
            "R38-04: prompt E UserPrompt must not duplicate"
        );
        assert_eq!(
            asst_e_count, 1,
            "R38-04: prompt E AssistantMessage must not duplicate"
        );

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}
