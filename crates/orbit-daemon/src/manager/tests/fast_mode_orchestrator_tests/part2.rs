use super::*;

/// End-to-end Round 18 regression suite over real `orbit_shim::run_shim` + controllable local
/// ACP peer + independent SQLite WAL verification:
/// - R18-01 (P0): Simultaneous 512 KB stdin backpressure + 300 queued frames saturating the
///   256-slot shim command channel -> cold reattach preserves original peer PID, cursor
///   generation, and in-flight A without truncating; after drain A finishes cleanly.
/// - R18-02 (P0): Cross-generation S1->S2 cold reattach AND empty-generation legacy `'prepared'`
///   rows MUST NEVER be cancelled by S2's negative absence list (total peer B strictly 1).
/// - R18-03 (P1): Settled turn D followed by offline legitimate `session/update` tool calls
///   (`late-real-event` + async notice) inside the shim ring -> cold reattach preserves 100%
///   parity with continuous run (1 tool record, never skipped).
/// - R18-04 (P1): Main-timeline open segment (`source_shim_seq=3`) with lagged cursor=2 AND
///   pre-R18 legacy JSONL (omitting `source_shim_seq`/`source_shim_gen`) at both cursor=2 and
///   cursor=3 -> ALL produce exact unique `AAA-prefixAAA-final` (zero double prefix, zero lost
///   pre-cursor prefix).
/// - R18-05 (P1): Unacknowledged B (Phase B SQLite write failed) followed by 4,100 distinct keys
///   over production `write_stdin_line_idempotent` -> cold reattach + FIRST formal retry settles
///   B cleanly (`Ok`), peer starts 1x, B received 1x.
#[cfg(unix)]
#[tokio::test]
async fn r18_01_through_r18_05_saturated_reattach_cross_gen_late_event_prefix_and_4100_unacked() {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, run_shim};

    let home_dir = std::env::temp_dir().join(format!(
        "o_r18_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let db_path = home_dir.join("orbit.db");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r18-peer".into(),
            name: "R18 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R18-01..R18-05".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r18");

    let peer_script = home_dir.join("r18_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, pathlib, queue, select, sys, threading, time

ctrl = pathlib.Path(sys.argv[1])
log_path = ctrl / "peer_log.jsonl"
starts_path = ctrl / "peer_starts.log"
pid_path = ctrl / "peer_pid.txt"
emit_lock = threading.Lock()

pid_path.write_text(str(os.getpid()), encoding="utf-8")
with open(starts_path, "a", encoding="utf-8") as sf:
    sf.write(f"{os.getpid()}\n")
    sf.flush()
    os.fsync(sf.fileno())

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def record_prompt(req_id, text):
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"id": req_id, "text": text, "pid": os.getpid()}) + "\n")
        fh.flush()
        os.fsync(fh.fileno())

def wait_file(name):
    p = ctrl / name
    deadline = time.time() + 25.0
    while not p.exists():
        if time.time() > deadline:
            return ""
        time.sleep(0.01)
    try:
        return p.read_text(encoding="utf-8")
    except Exception:
        return ""

def maybe_wait_stdin_pause():
    p = ctrl / "pause_stdin"
    deadline = time.time() + 15.0
    while p.exists() and time.time() < deadline:
        time.sleep(0.02)

cmd_q = queue.Queue()

def stdin_reader():
    while True:
        maybe_wait_stdin_pause()
        rlist, _, _ = select.select([sys.stdin], [], [], 0.02)
        if not rlist:
            continue
        if (ctrl / "pause_stdin").exists():
            continue
        raw = sys.stdin.readline()
        if not raw:
            cmd_q.put(None)
            break
        raw = raw.strip()
        if raw.startswith("{"):
            cmd_q.put(raw)

def late_event_watcher():
    emitted = False
    while not emitted:
        trigger = ctrl / "emit_late_event"
        if trigger.exists():
            emitted = True
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "late-real-event",
                        "title": "late-real-event",
                        "status": "completed",
                        "kind": "other"
                    }
                }
            })
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "late-async-notice",
                        "title": "late-async-notice",
                        "status": "completed",
                        "kind": "other"
                    }
                }
            })
            break
        time.sleep(0.01)

threading.Thread(target=stdin_reader, daemon=True).start()
threading.Thread(target=late_event_watcher, daemon=True).start()

while True:
    raw = cmd_q.get()
    if raw is None:
        break
    try:
        req = json.loads(raw)
    except Exception:
        continue
    method = req.get("method", "")
    req_id = req.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1}})
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "sess_r18"}})
    elif method == "session/prompt":
        blocks = req.get("params", {}).get("prompt", [])
        text = blocks[0].get("text", "") if blocks else ""
        record_prompt(req_id, text)
        if "PROMPT_A" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-prefix"}
                    }
                }
            })
            tail = wait_file("release_a")
            if tail:
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sess_r18",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": tail}
                        }
                    }
                })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_B" in text:
            _ = wait_file("release_b")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "BBB-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "DDD-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r18",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "EEE-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r18 peer script");

    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r18".into(),
        title: "R18 WS".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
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
        workspace_id: "ws_r18".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r18-peer".into()),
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

    let count_peer_prompts = |ctrl_dir: &Path| -> (usize, usize, usize, usize) {
        let raw = std::fs::read_to_string(ctrl_dir.join("peer_log.jsonl")).unwrap_or_default();
        let (mut a, mut b, mut d, mut e) = (0usize, 0usize, 0usize, 0usize);
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(line) {
                let t = v.get("text").and_then(|x| x.as_str()).unwrap_or("");
                if t.contains("PROMPT_A") {
                    a += 1;
                } else if t.contains("PROMPT_B") {
                    b += 1;
                } else if t.contains("PROMPT_D") {
                    d += 1;
                } else if t.contains("PROMPT_E") {
                    e += 1;
                }
            }
        }
        (a, b, d, e)
    };
    let count_peer_starts = |ctrl_dir: &Path| -> usize {
        std::fs::read_to_string(ctrl_dir.join("peer_starts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| !l.trim().is_empty())
            .count()
    };

    struct SpawnedR18Shim(tokio::task::JoinHandle<()>);
    let spawn_real_acp_shim = |sock: PathBuf, ctrl_dir: PathBuf| {
        let script = peer_script.clone();
        let cwd = ws_dir.clone();
        async move {
            std::fs::create_dir_all(&ctrl_dir).expect("mkdir ctrl");
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: format!("r18_{}", &Uuid::new_v4().simple().to_string()[..8]),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    ctrl_dir.to_string_lossy().to_string(),
                ],
                cwd,
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let handle = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() && ctrl_dir.join("peer_pid.txt").exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists(), "real r18 shim socket must bind");
            SpawnedR18Shim(handle)
        }
    };
    let kill_real_shim = |sock: PathBuf, spawned: SpawnedR18Shim| async move {
        if let Ok(mut client) = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false).await
        {
            let _ = client.kill_and_wait(Duration::from_secs(3)).await;
        }
        if tokio::time::timeout(Duration::from_secs(3), spawned.0)
            .await
            .is_err()
        {
            let _ = std::fs::remove_file(&sock);
        }
        let _ = std::fs::remove_file(orbit_shim::pid_file_path(&sock));
    };
    let new_orch = |db: &Path, host: &str| {
        let home_dir = home_dir.clone();
        let db = db.to_path_buf();
        let host = host.to_string();
        async move {
            let s = Arc::new(OrbitStore::open(&db).expect("open db"));
            let o = AgentOrchestrator::new(
                home_dir.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&s),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home_dir),
            )
            .await;
            (o, s)
        }
    };
    let detach_daemon_keep_shim = |o: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let _ = o.bump_generation(&aid).await;
            if let Some(entry) = o.live_agents.write().await.remove(&aid) {
                entry.ingest_abort.abort();
                drop(entry);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
            drop(o);
        }
    };

    {
        let init_store = OrbitStore::open(&db_path).expect("init db");
        init_store.upsert_workspace(&mk_ws()).expect("ws");
    }

    // === R18-01 (P0): Saturated stdin (512 KB) + saturated 256-slot shim command channel
    //     (300 short lines) -> cold reattach MUST preserve peer PID, cursor generation, and
    //     untruncated in-flight A, then finish cleanly with `AAA-prefixAAA-final`! ===
    {
        let aid = "ag_r18_01";
        let ctrl = home_dir.join("ctrl_r18_01");
        let (o1, s1) = new_orch(&db_path, "h1_r18_01").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 01");
        let sock = o1.shim_socket_path("a", aid).expect("sock 01");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 01");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let orig_pid = std::fs::read_to_string(ctrl.join("peer_pid.txt"))
            .expect("orig pid")
            .trim()
            .to_string();
        let orig_sgen = s1.get_agent_shim_cursor_with_generation(aid).1;
        assert!(!orig_sgen.is_empty());

        o1.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            Some("PROMPT_A".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r18_01_m_a".into()),
        )
        .await
        .expect("send A 01");
        for _ in 0..120 {
            let open = s1.list_open_streaming_assistant_segments(aid, None);
            if s1.get_agent_shim_cursor(aid) == Some(3)
                && open.iter().any(|(_, t)| t == "AAA-prefix")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));

        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        // Pause peer stdin, push 512 KB + 300 short lines to saturate BOTH pipe and 256-slot channel!
        std::fs::write(ctrl.join("pause_stdin"), "1").expect("pause 01");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let sat_sock = sock.clone();
        let sat_task = tokio::spawn(async move {
            if let Ok(sc) = ShimClient::connect_with_cursor(&sat_sock, Some(u64::MAX), false).await
            {
                let _ = sc.write_stdin_line("P".repeat(512_000)).await;
                for idx in 0..300 {
                    if sc.write_stdin_line(format!("SAT_{idx}")).await.is_err() {
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        });
        tokio::time::sleep(Duration::from_millis(120)).await;

        // Cold reattach while BOTH stdin & 256-slot channel are saturated!
        let (o2, s2) = new_orch(&db_path, "h2_r18_01").await;
        o2.reattach_or_recover_agents().await;

        let post_pid = std::fs::read_to_string(ctrl.join("peer_pid.txt"))
            .expect("post pid")
            .trim()
            .to_string();
        assert_eq!(
            post_pid, orig_pid,
            "R18-01: saturated cold reattach MUST NOT kill or replace the live ACP peer"
        );
        assert_eq!(
            count_peer_starts(&ctrl),
            1,
            "R18-01: ACP peer must only start once"
        );
        assert_eq!(
            s2.get_agent_shim_cursor_with_generation(aid).1,
            orig_sgen,
            "R18-01: shim_cursor_generation must stay intact"
        );
        let (pre_evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("pre evs 01");
        assert!(
            !pre_evs.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } if text == "AAA-prefix"
            )),
            "R18-01: in-flight A MUST NOT be prematurely finalized/truncated"
        );

        // Unblock stdin & release A's final chunk + end_turn.
        let _ = std::fs::remove_file(ctrl.join("pause_stdin"));
        sat_task.abort();
        std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel A 01");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s2
                    .fetch_recent_timeline(aid, 6)
                    .expect("tl")
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == "AAA-prefixAAA-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl 01");
        let finals: Vec<_> = evs
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } => Some(text.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(finals, vec!["AAA-prefixAAA-final".to_string()]);
        assert_eq!(count_peer_starts(&ctrl), 1);

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R18-02 (P0): S1 receives `stable18B` once (stays `'prepared'` with S1 generation) ->
    //     stop S1, start S2, cold reattach S2 -> S2 MUST NOT delete S1's `'prepared'` row (nor
    //     an empty-generation legacy row); retries MUST keep total peer B == 1! ===
    {
        let aid = "ag_r18_02";
        let qid_b = "q_r18_02_b";
        let mid_b = format!("u_q_{qid_b}");
        let ctrl = home_dir.join("ctrl_r18_02");
        let (o1, s1) = new_orch(&db_path, "h1_r18_02").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 02");
        let sock = o1.shim_socket_path("a", aid).expect("sock 02");
        let shim_s1 = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire s1");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let s1_gen = s1.get_agent_shim_cursor_with_generation(aid).1;
        assert!(!s1_gen.is_empty());

        // Enqueue B and fail Phase B's `'delivered'` UPDATE so S1 peer receives B once while
        // SQLite keeps `'prepared'` tagged with `s1_gen`.
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B 02");
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r18_02_fail_b BEFORE UPDATE ON pending_prompt_dispatches
                 WHEN NEW.agent_id = 'ag_r18_02' AND NEW.state = 'delivered'
                 BEGIN SELECT RAISE(ABORT, 'r18_02 fail phase b'); END;",
        )
        .expect("trig 02");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("Phase B must fail under trigger");

        for _ in 0..80 {
            if count_peer_prompts(&ctrl).1 == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(count_peer_prompts(&ctrl).1, 1);

        // Explicitly stop S1 while trigger still holds `'prepared'`, drop `o1` (clearing RAM
        // `unfinalized_prompts`), drop trigger, and start a brand-new shim S2 on fresh daemon `o2`!
        o1.stop_and_wait_driver(aid).await;
        kill_real_shim(sock.clone(), shim_s1).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r18_02_fail_b;")
            .expect("drop trig 02");
        let s1_row = s1
            .get_pending_prompt_dispatch(aid, &mid_b)
            .expect("row s1")
            .expect("row s1 exists");
        assert_eq!(s1_row.state, "prepared");
        assert_eq!(s1_row.shim_generation_id, s1_gen);
        drop(o1);
        drop(s1);

        let (o2_live, s2_live) = new_orch(&db_path, "h1b_r18_02").await;
        let shim_s2 = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;
        let g2 = o2_live.bump_generation(aid).await;
        // Reset SQLite generation to S2 (fresh shim launch), then wire onto S2.
        s2_live
            .reset_agent_shim_generation(aid, "sgen_r18_02_s2")
            .expect("reset gen s2");
        let ag_now = s2_live.get_agent(aid).expect("ag").expect("ag");
        o2_live
            .spawn_and_wire_driver(
                &ag_now,
                PathBuf::from("true"),
                None,
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("wire s2");
        for _ in 0..100 {
            if s2_live.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        // Online retry on S2 MUST report uncertain and NOT execute B a second time.
        o2_live
            .flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("R18-02: online retry on S2 must remain uncertain");
        assert_eq!(count_peer_prompts(&ctrl).1, 1);

        // Cold reattach on S2 MUST NOT delete S1's `'prepared'` row!
        detach_daemon_keep_shim(o2_live, aid).await;
        drop(s2_live);
        let (o2, s2) = new_orch(&db_path, "h2_r18_02").await;
        o2.reattach_or_recover_agents().await;

        let kept_s1 = s2
            .get_pending_prompt_dispatch(aid, &mid_b)
            .expect("row after s2 reattach")
            .expect("R18-02: S2 cold reattach MUST NOT delete S1 prepared row");
        assert_eq!(kept_s1.state, "prepared");
        assert_eq!(kept_s1.shim_generation_id, s1_gen);
        o2.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("R18-02: retry after S2 cold reattach must STILL refuse duplicate send");
        assert_eq!(
            count_peer_prompts(&ctrl).1,
            1,
            "R18-02: total B across S1+S2 MUST stay strictly 1"
        );

        // Legacy empty-generation compatibility probe: clear `shim_generation_id = ''`, cold
        // reattach S2 again -> MUST STILL preserve row and keep total B == 1!
        s2.execute_raw_sql_batch(
            "UPDATE pending_prompt_dispatches SET shim_generation_id = '' WHERE agent_id = 'ag_r18_02';",
        )
        .expect("legacy empty gen");
        detach_daemon_keep_shim(o2, aid).await;
        drop(s2);
        let (o3, s3) = new_orch(&db_path, "h3_r18_02").await;
        o3.reattach_or_recover_agents().await;

        let kept_legacy = s3
            .get_pending_prompt_dispatch(aid, &mid_b)
            .expect("legacy row")
            .expect("R18-02: S2 cold reattach MUST NOT delete empty-gen legacy prepared row");
        assert_eq!(kept_legacy.state, "prepared");
        o3.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("R18-02: legacy empty-gen row must remain uncertain on retry");
        assert_eq!(count_peer_prompts(&ctrl).1, 1);

        o3.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_s2).await;
    }

    // === R18-03 (P1): Settled turn D (cursor=4, Idle) followed by offline legitimate tool
    //     updates (`late-real-event` + `late-async-notice`) inside the replay ring -> cold
    //     reattach MUST replay & persist both (matching continuous control 100%)! ===
    let mut r18_03_tool_sets: Vec<Vec<String>> = Vec::new();
    for (aid, do_cold_reattach) in [("ag_r18_03_cont", false), ("ag_r18_03_reattach", true)] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        o1.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some(format!("{aid}_m_d")),
        )
        .await
        .expect("send D 03");
        for _ in 0..150 {
            if s1.get_agent_shim_cursor(aid) == Some(4)
                && matches!(
                    s1.get_agent(aid).expect("ag").expect("ag").status,
                    AgentStatus::Idle
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(4));

        let (final_orch, final_store) = if do_cold_reattach {
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);
            std::fs::write(ctrl.join("emit_late_event"), "1").expect("emit late");
            for _ in 0..100 {
                if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                    && st.latest_seq.unwrap_or(0) >= 6
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            (o2, s2)
        } else {
            std::fs::write(ctrl.join("emit_late_event"), "1").expect("emit late cont");
            (o1, s1)
        };

        for _ in 0..150 {
            if final_store.get_agent_shim_cursor(aid).unwrap_or(0) >= 6 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        final_orch
            .send_prompt_with_options(
                aid,
                "PROMPT_E".into(),
                Some("PROMPT_E".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(format!("{aid}_m_e")),
            )
            .await
            .expect("send E 03");
        for _ in 0..150 {
            if matches!(
                final_store.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ) && final_store
                .fetch_recent_timeline(aid, 6)
                .expect("recent")
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "EEE-final"
                    )
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let (evs, _) = final_store.fetch_timeline_since(aid, 0, 60).expect("tl 03");
        let mut tools: Vec<String> = evs
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    ..
                } => Some(call_id.clone()),
                _ => None,
            })
            .collect();
        tools.sort();
        assert_eq!(
            tools,
            vec![
                "late-async-notice".to_string(),
                "late-real-event".to_string()
            ],
            "R18-03 ({aid}): offline late tool events MUST NOT be skipped"
        );
        r18_03_tool_sets.push(tools);

        final_orch.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }
    assert_eq!(r18_03_tool_sets[0], r18_03_tool_sets[1]);

    // === R18-04 (P1): Continuous control vs (a) main timeline holds `AAA-prefix` with cursor
    //     frozen at 2, (b) pre-R18 legacy JSONL (omitting `source_shim_seq`/`source_shim_gen`)
    //     with cursor frozen at 2, AND (c) pre-R18 legacy JSONL with cursor=3 (not replayed) ->
    //     ALL FOUR MUST produce exact unique `AAA-prefixAAA-final`! ===
    let mut r18_04_outputs: Vec<String> = Vec::new();
    for (aid, qid_a, mode_tag) in [
        ("ag_r18_04_cont", "q_r18_04_cont", "cont"),
        ("ag_r18_04_main", "q_r18_04_main", "main_cursor2"),
        ("ag_r18_04_leg2", "q_r18_04_leg2", "legacy_jsonl_cursor2"),
        ("ag_r18_04_leg3", "q_r18_04_leg3", "legacy_jsonl_cursor3"),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 04");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

        let strip_legacy_source_fields = |jsonl_path: &Path| {
            let raw = std::fs::read_to_string(jsonl_path).expect("read jsonl");
            let mut rewritten = String::new();
            for line in raw.lines() {
                if line.trim().is_empty() {
                    continue;
                }
                let mut v: serde_json::Value = serde_json::from_str(line).expect("parse jsonl");
                if let Some(obj) = v.as_object_mut() {
                    obj.remove("source_shim_seq");
                    obj.remove("source_shim_gen");
                }
                rewritten.push_str(&serde_json::to_string(&v).expect("ser legacy"));
                rewritten.push('\n');
            }
            std::fs::write(jsonl_path, rewritten).expect("write legacy jsonl");
        };

        if mode_tag == "cont" {
            o1.send_prompt_with_options(
                aid,
                "PROMPT_A".into(),
                Some("PROMPT_A".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(format!("{aid}_m_a")),
            )
            .await
            .expect("send cont 04");
            for _ in 0..100 {
                if s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel cont");
            for _ in 0..150 {
                if s1.get_agent_shim_cursor(aid) == Some(5)
                    && matches!(
                        s1.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("tl cont");
            let text = evs
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .expect("final cont");
            r18_04_outputs.push(text);
            o1.stop_and_wait_driver(aid).await;
        } else if mode_tag == "main_cursor2" {
            // Reject `host_kv` shim_cursor writes AFTER cursor=2 so main timeline persists
            // `AAA-prefix` (with `source_shim_seq=3`) while `shim_cursor` stays frozen at 2!
            let cur_key = format!("shim_cursor:{aid}");
            s1.execute_raw_sql_batch(&format!(
                "CREATE TRIGGER r18_04_blk_cur_u BEFORE UPDATE ON host_kv
                     WHEN NEW.key = '{cur_key}'
                     BEGIN SELECT RAISE(ABORT, 'r18_04 block cursor'); END;
                     CREATE TRIGGER r18_04_blk_cur_i BEFORE INSERT ON host_kv
                     WHEN NEW.key = '{cur_key}'
                     BEGIN SELECT RAISE(ABORT, 'r18_04 block cursor'); END;"
            ))
            .expect("trig cur 04");
            o1.send_prompt_with_options(
                aid,
                "PROMPT_A".into(),
                Some("PROMPT_A".into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(format!("{aid}_m_a")),
            )
            .await
            .expect("send main 04");
            for _ in 0..150 {
                let open = s1.list_open_streaming_assistant_segments_with_source(aid, None);
                if open
                    .iter()
                    .any(|s| s.text == "AAA-prefix" && s.source_shim_seq == 3)
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(
                s1.list_open_streaming_assistant_segments_with_source(aid, None)
                    .iter()
                    .any(|s| s.text == "AAA-prefix" && s.source_shim_seq == 3),
                "R18-04 main: main timeline open segment must record source_shim_seq=3"
            );
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
            s1.execute_raw_sql_batch(
                "DROP TRIGGER r18_04_blk_cur_u; DROP TRIGGER r18_04_blk_cur_i;",
            )
            .expect("drop cur trigs");

            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);
            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel main 04");
            for _ in 0..150 {
                if s2.get_agent_shim_cursor(aid) == Some(5)
                    && matches!(
                        s2.get_agent(aid).expect("ag").expect("ag").status,
                        AgentStatus::Idle
                    )
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let (evs, _) = s2.fetch_timeline_since(aid, 0, 50).expect("tl main 04");
            let finals: Vec<_> = evs
                .iter()
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .collect();
            assert_eq!(
                finals,
                vec!["AAA-prefixAAA-final".to_string()],
                "R18-04 main: lagged cursor over persisted main-timeline prefix MUST NOT double-concat"
            );
            r18_04_outputs.push(finals[0].clone());
            o2.stop_and_wait_driver(aid).await;
        } else {
            // Legacy pre-R18 JSONL (stripping `source_shim_seq` & `source_shim_gen`):
            // test BOTH cursor=2 (frame 3 replayed) AND cursor=3 (frame 3 NOT replayed).
            let trig_c1 = format!("r18_04_c1_{mode_tag}");
            let cur_key = format!("shim_cursor:{aid}");
            s1.enqueue_agent_prompt(aid, qid_a, "PROMPT_A", "PROMPT_A", &[])
                .expect("enq 04");
            s1.execute_raw_sql_batch(&format!(
                "CREATE TABLE IF NOT EXISTS r18_04_p (id INTEGER PRIMARY KEY);
                     CREATE TABLE IF NOT EXISTS r18_04_c (pid INTEGER NOT NULL REFERENCES r18_04_p(id) DEFERRABLE INITIALLY DEFERRED);
                     CREATE TRIGGER {trig_c1} AFTER INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN INSERT INTO r18_04_c(pid) VALUES (999); END;"
            ))
            .expect("trig c1 04");
            if mode_tag == "legacy_jsonl_cursor2" {
                s1.execute_raw_sql_batch(&format!(
                    "CREATE TRIGGER r18_04_leg_cur_u BEFORE UPDATE ON host_kv
                         WHEN NEW.key = '{cur_key}'
                         BEGIN SELECT RAISE(ABORT, 'r18_04 block leg cursor'); END;
                         CREATE TRIGGER r18_04_leg_cur_i BEFORE INSERT ON host_kv
                         WHEN NEW.key = '{cur_key}'
                         BEGIN SELECT RAISE(ABORT, 'r18_04 block leg cursor'); END;"
                ))
                .expect("trig leg cur");
            }
            let mid_a = format!("u_q_{qid_a}");
            let jsonl_path = spill_jsonl_path(&o1.spill_dir(), aid, &mid_a);
            o1.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect_err("C1 fails");
            for _ in 0..150 {
                let has_prefix = std::fs::read_to_string(&jsonl_path)
                    .map(|s| s.contains("AAA-prefix"))
                    .unwrap_or(false);
                if has_prefix
                    && (mode_tag == "legacy_jsonl_cursor2"
                        || s1.get_agent_shim_cursor(aid) == Some(3))
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            if mode_tag == "legacy_jsonl_cursor2" {
                assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
                s1.execute_raw_sql_batch(
                    "DROP TRIGGER r18_04_leg_cur_u; DROP TRIGGER r18_04_leg_cur_i;",
                )
                .expect("drop leg cur");
            } else {
                assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
            }

            // Detach BEFORE rewriting JSONL into pre-R18 legacy format (no source_shim_*).
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);
            strip_legacy_source_fields(&jsonl_path);

            let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
            o2.reattach_or_recover_agents().await;
            tokio::time::sleep(Duration::from_millis(120)).await;
            std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel leg 04");
            for _ in 0..150 {
                let cur = s2.get_agent_shim_cursor(aid);
                let def = o2
                    .live_agents
                    .read()
                    .await
                    .get(aid)
                    .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                    .unwrap_or(0);
                if cur == Some(5) || def >= 5 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            s2.execute_raw_sql_batch(&format!("DROP TRIGGER {trig_c1};"))
                .expect("drop c1 leg");
            o2.flush_queued_user_prompt_now_with_policy(aid, qid_a, true)
                .await
                .expect("R18-04 legacy settle flush succeeds");
            let wal = OrbitStore::open(&db_path).expect("wal leg");
            let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl leg");
            let finals: Vec<_> = evs
                .iter()
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                })
                .collect();
            assert_eq!(
                finals,
                vec!["AAA-prefixAAA-final".to_string()],
                "R18-04 ({mode_tag}): legacy JSONL MUST yield exact AAA-prefixAAA-final"
            );
            r18_04_outputs.push(finals[0].clone());
            o2.stop_and_wait_driver(aid).await;
        }
        kill_real_shim(sock, shim_handle).await;
    }
    assert_eq!(r18_04_outputs[0], "AAA-prefixAAA-final");
    assert_eq!(r18_04_outputs[0], r18_04_outputs[1]);
    assert_eq!(r18_04_outputs[0], r18_04_outputs[2]);
    assert_eq!(r18_04_outputs[0], r18_04_outputs[3]);

    // === R18-05 (P1): B received by peer while Phase B SQLite write fails (unacked to shim),
    //     then 4,100 distinct keys written over production `write_stdin_line_idempotent` ->
    //     cold reattach + FIRST formal retry settles B as `Ok`, peer starts 1x, B = 1x! ===
    {
        let aid = "ag_r18_05";
        let qid_b = "q_r18_05_b";
        let mid_b = format!("u_q_{qid_b}");
        let ctrl = home_dir.join("ctrl_r18_05");
        let (o1, s1) = new_orch(&db_path, "h1_r18_05").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 05");
        let sock = o1.shim_socket_path("a", aid).expect("sock 05");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 05");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B", "PROMPT_B", &[])
            .expect("enq B 05");
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r18_05_fail_b BEFORE UPDATE ON pending_prompt_dispatches
                 WHEN NEW.agent_id = 'ag_r18_05' AND NEW.state = 'delivered'
                 BEGIN SELECT RAISE(ABORT, 'r18_05 fail phase b'); END;",
        )
        .expect("trig 05");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect_err("Phase B must fail under trigger");

        for _ in 0..80 {
            if count_peer_prompts(&ctrl).1 == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(count_peer_prompts(&ctrl).1, 1);

        // Detach `o1` while trigger still holds `'prepared'`, then drop trigger before `o2`
        // cold reattach (simulates real crash right after Phase B SQLite write failure).
        detach_daemon_keep_shim(o1, aid).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r18_05_fail_b;")
            .expect("drop trig 05");
        let row_05 = s1
            .get_pending_prompt_dispatch(aid, &mid_b)
            .expect("row 05")
            .expect("row 05 exists");
        assert_eq!(row_05.state, "prepared");
        let orig_turn_id = row_05.turn_id;

        // Flood 4,100 distinct keys over production `write_stdin_line_idempotent` on SAME shim!
        let flood_c = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("flood client");
        for idx in 1..=4100u32 {
            flood_c
                .write_stdin_line_idempotent(
                    r#"{"jsonrpc":"2.0","method":"orbit/noop"}"#,
                    Some(format!("u_r18_05_pad_{idx}")),
                    None,
                )
                .await
                .expect("flood write");
        }
        drop(flood_c);

        let flooded_ack = {
            let mut ack = ShimClient::query_reattach_state(&sock)
                .await
                .expect("flooded ack");
            for _ in 0..100 {
                if ack.tracking_truncated {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
                ack = ShimClient::query_reattach_state(&sock)
                    .await
                    .expect("flooded ack poll");
            }
            ack
        };
        assert!(flooded_ack.prompt_tracking);
        assert!(flooded_ack.tracking_truncated);
        assert_eq!(flooded_ack.dispatched_prompts.len(), 4096);
        assert!(
            !flooded_ack
                .dispatched_prompts
                .iter()
                .any(|r| r.message_id == mid_b),
            "R18-05 setup: B must have aged out of the 4096 AttachAck snapshot"
        );

        // Cold reattach -> FIRST formal retry MUST succeed cleanly!
        drop(s1);
        let (o2, s2) = new_orch(&db_path, "h2_r18_05").await;
        o2.reattach_or_recover_agents().await;

        o2.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect("R18-05: FIRST formal retry after 4,100 keys MUST settle B as Ok");

        std::fs::write(ctrl.join("release_b"), "go").expect("rel B 05");
        for _ in 0..150 {
            let st = s2.get_agent(aid).expect("ag").expect("ag").status;
            if matches!(st, AgentStatus::Idle)
                && s2
                    .fetch_recent_timeline(aid, 6)
                    .expect("tl 05")
                    .iter()
                    .any(|e| {
                        matches!(
                            &e.payload,
                            TimelinePayload::AssistantMessage {
                                text,
                                streaming: false,
                                ..
                            } if text == "BBB-final"
                        )
                    })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(count_peer_starts(&ctrl), 1, "R18-05: peer must start once");
        assert_eq!(
            count_peer_prompts(&ctrl).1,
            1,
            "R18-05: peer must receive B strictly once"
        );
        let wal = OrbitStore::open(&db_path).expect("wal 05");
        assert!(
            wal.get_agent(aid)
                .expect("ag")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );
        assert!(
            wal.get_pending_prompt_dispatch(aid, &mid_b)
                .expect("disp 05")
                .is_none()
        );
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("tl 05");
        assert!(
            evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(orig_turn_id.as_str())
                    && matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_B")
            }),
            "R18-05: UserPrompt B must commit with original turn_id `{orig_turn_id}`"
        );
        assert!(
            evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "BBB-final"
                )
            }),
            "R18-05: B must finalize with BBB-final"
        );

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn r19_01_through_r19_04_missing_frame_recovery_alive_busy_perm_legacy_repeat_and_4100_deferred()
 {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, run_shim};

    let home_dir = std::env::temp_dir().join(format!(
        "o_r19_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r19-peer".into(),
            name: "R19 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R19-01..R19-04".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r19");

    // Register a deterministic local Python ACP peer covering all four Round 19 repros:
    // - R19-01a (`PROMPT_A_R19_POW`): emits `AAA-proof-of-work-finished` + `end_turn`;
    // - R19-01b (`PROMPT_A_R19_TOOL`): emits completed tool `missing-sibling`, then `AAA-text` + `end_turn`;
    // - R19-02 (`PROMPT_A_R19_PERM`): emits `session/request_permission` (waits for response);
    // - R19-03 (`PROMPT_A_R19_REP` / `PROMPT_A_R19_GREEN`): emits initial chunk, waits for
    //   `emit_second` (writes second chunk while offline), then waits for `release_a` -> `AAA-final` + `end_turn`;
    // - R19-04 (`PROMPT_A_R19_HOLD`, `PROMPT_B_R19_HOLD`, `PROMPT_D`, `PROMPT_E`): controlled
    //   release for A/B + immediate completion for D/E.
    let peer_script = home_dir.join("r19_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, pathlib, queue, sys, threading, time

ctrl = pathlib.Path(sys.argv[1])
ctrl.mkdir(parents=True, exist_ok=True)
with open(ctrl / "peer_starts.log", "a", encoding="utf-8") as f:
    f.write(f"{os.getpid()}\n")
(ctrl / "peer_pid.txt").write_text(str(os.getpid()), encoding="utf-8")
log_path = ctrl / "peer_log.jsonl"
emit_lock = threading.Lock()
in_q = queue.Queue()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
        sys.stdout.flush()

def reader_loop():
    # Drain Python's buffered input even when several lines arrive in one write.
    for raw in sys.stdin:
        in_q.put(raw)
    in_q.put(None)

threading.Thread(target=reader_loop, daemon=True).start()

def wait_file(name):
    p = ctrl / name
    while True:
        if p.exists():
            try:
                val = p.read_text(encoding="utf-8").strip()
            except OSError:
                val = ""
            if val:
                return val
        time.sleep(0.015)

while True:
    raw = in_q.get()
    if raw is None:
        break
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    req_id = msg.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "sess_r19"}})
    elif method == "orbit/noop":
        pass
    elif method == "session/prompt":
        blocks = msg.get("params", {}).get("prompt", [])
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps({"id": req_id, "text": text}) + "\n")
        if "PROMPT_A_R19_POW" in text:
            wait_file("emit_pow")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-proof-of-work-finished"}
                    }
                }
            })
            time.sleep(0.08)
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_A_R19_TOOL" in text:
            wait_file("emit_tool")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "missing-sibling",
                        "title": "missing-sibling",
                        "kind": "other",
                        "status": "completed",
                        "rawInput": {"command": "echo sibling"}
                    }
                }
            })
            time.sleep(0.06)
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-text"}
                    }
                }
            })
            time.sleep(0.06)
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_A_R19_PERM" in text:
            emit({
                "jsonrpc": "2.0",
                "id": 9001,
                "method": "session/request_permission",
                "params": {
                    "sessionId": "sess_r19",
                    "toolCall": {
                        "toolCallId": "perm_call_r19",
                        "title": "run_dangerous_cmd",
                        "kind": "execute",
                        "rawInput": {"command": "echo approve"}
                    },
                    "options": [
                        {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
                    ]
                }
            })
            while True:
                resp_raw = in_q.get()
                if resp_raw is None:
                    sys.exit(0)
                try:
                    resp = json.loads(resp_raw)
                except Exception:
                    continue
                if resp.get("id") == 9001:
                    break
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "PERM-approved"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_A_R19_REP" in text or "PROMPT_A_R19_GREEN" in text:
            first_chunk = "AAA-green-fox" if "GREEN" in text else "AAA-prefix"
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": first_chunk}
                    }
                }
            })
            second_chunk = wait_file("emit_second")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": second_chunk}
                    }
                }
            })
            (ctrl / "second_emitted").write_text("1", encoding="utf-8")
            tail = wait_file("release_a")
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": tail}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_A_R19_HOLD" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "AAA-hold"}
                    }
                }
            })
            wait_file("release_a")
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_B_R19_HOLD" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "BBB-final"}
                    }
                }
            })
            wait_file("release_b")
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_D" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "DDD-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "PROMPT_E" in text:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess_r19",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "EEE-final"}
                    }
                }
            })
            emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r19 peer script");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r19".into(),
        title: "R19 WS".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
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
        workspace_id: "ws_r19".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r19-peer".into()),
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
    let count_peer_prompts = |ctrl_dir: &Path| -> (usize, usize, usize, usize) {
        let raw = std::fs::read_to_string(ctrl_dir.join("peer_log.jsonl")).unwrap_or_default();
        let (mut a, mut b, mut d, mut e) = (0usize, 0usize, 0usize, 0usize);
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(line) {
                let t = v.get("text").and_then(|x| x.as_str()).unwrap_or("");
                if t.contains("PROMPT_A") {
                    a += 1;
                } else if t.contains("PROMPT_B") {
                    b += 1;
                } else if t.contains("PROMPT_D") {
                    d += 1;
                } else if t.contains("PROMPT_E") {
                    e += 1;
                }
            }
        }
        (a, b, d, e)
    };
    let count_peer_starts = |ctrl_dir: &Path| -> usize {
        std::fs::read_to_string(ctrl_dir.join("peer_starts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| !l.trim().is_empty())
            .count()
    };

    struct SpawnedR19Shim(tokio::task::JoinHandle<()>);
    let spawn_real_acp_shim = |sock: PathBuf, ctrl_dir: PathBuf| {
        let script = peer_script.clone();
        let cwd = ws_dir.clone();
        async move {
            std::fs::create_dir_all(&ctrl_dir).expect("mkdir ctrl");
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: format!("r19_{}", &Uuid::new_v4().simple().to_string()[..8]),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    ctrl_dir.to_string_lossy().to_string(),
                ],
                cwd,
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let handle = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() && ctrl_dir.join("peer_pid.txt").exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists(), "real r19 shim socket must bind");
            SpawnedR19Shim(handle)
        }
    };
    let kill_real_shim = |sock: PathBuf, spawned: SpawnedR19Shim| async move {
        if let Ok(mut client) = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false).await
        {
            let _ = client.kill_and_wait(Duration::from_secs(3)).await;
        }
        spawned.0.abort();
        let _ = spawned.0.await;
        let _ = std::fs::remove_file(&sock);
        let _ = std::fs::remove_file(orbit_shim::pid_file_path(&sock));
    };
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    };

    let new_orch = |db: &Path, host_tag: &str| {
        let db = db.to_path_buf();
        let home = home_dir.clone();
        let host = host_tag.to_string();
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open r19 db"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                home.clone(),
                host,
                "tok".into(),
                Arc::new(RwLock::new(0u16)),
                Arc::new(RwLock::new(OrchestrationConfig::default())),
                Arc::clone(&store),
                WorkspaceScriptRegistry::new(),
                Arc::new(KeepAwakeManager::new(false)),
                Arc::new(RwLock::new(None)),
                crate::hooks::HooksEngine::new(home),
            )
            .await;
            (orch, store)
        }
    };

    // === R19-01a (P0): A's `AAA-proof-of-work-finished` INSERT fails temporarily (cursor
    //     frozen at 2), A finishes, D finishes and persists (frame 6), ring still holds 1..6 ->
    //     cold reattach MUST recover unique finalized A reply under A's turn_id WITHOUT
    //     duplicating D, and subsequent E MUST succeed (cursor=8)! ===
    {
        let aid = "ag_r19_01a";
        let ctrl = home_dir.join("ctrl_r19_01a");
        let (o1, s1) = new_orch(&db_path, "h1_r19_01a").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 01a");
        let sock = o1.shim_socket_path("a", aid).expect("sock 01a");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 01a");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

        // Fail ONLY A's `AAA-proof-of-work-finished` AssistantMessage INSERT!
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r19_01a_fail_a BEFORE INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r19_01a'
                  AND NEW.event_type = 'assistant_message'
                  AND NEW.payload_json LIKE '%AAA-proof-of-work-finished%'
                 BEGIN SELECT RAISE(ABORT, 'r19_01a fail A reply'); END;",
        )
        .expect("trig 01a");

        o1.send_prompt_with_options(
            aid,
            "PROMPT_A_R19_POW".into(),
            Some("PROMPT_A_R19_POW".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_01a_m_a".into()),
        )
        .await
        .expect("send A 01a");
        std::fs::write(ctrl.join("emit_pow"), "1").expect("emit_pow 01a");
        for _ in 0..150 {
            if count_peer_prompts(&ctrl).0 == 1
                && matches!(
                    s1.get_agent(aid).expect("ag").expect("ag").status,
                    AgentStatus::Idle
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        // Send D while trigger only rejects A's reply — D persists cleanly through frame 6!
        o1.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_01a_m_d".into()),
        )
        .await
        .expect("send D 01a");
        for _ in 0..150 {
            if matches!(
                s1.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ) && s1
                .fetch_recent_timeline(aid, 10)
                .expect("tl")
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "DDD-final"
                    )
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        // Independent WAL check before cold reattach: A has 0 replies, cursor stayed at 2!
        let wal_pre = OrbitStore::open(&db_path).expect("wal pre 01a");
        assert_eq!(wal_pre.get_agent_shim_cursor(aid), Some(2));
        let (pre_evs, _) = wal_pre.fetch_timeline_since(aid, 0, 50).expect("pre evs");
        let turn_a = pre_evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A_R19_POW" => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn A");
        let turn_d = pre_evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        assert_eq!(
            pre_evs
                .iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, .. } if text.contains("AAA-proof-of-work-finished")))
                .count(),
            0
        );
        drop(wal_pre);

        detach_daemon_keep_shim(o1, aid).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r19_01a_fail_a;")
            .expect("drop trig 01a");
        drop(s1);

        // Cold reattach (ring still holds 1..=6) -> MUST recover A without duplicating D, then E succeeds!
        let (o2, s2) = new_orch(&db_path, "h2_r19_01a").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..150 {
            if s2.get_agent_shim_cursor(aid) == Some(6) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            s2.get_agent_shim_cursor(aid),
            Some(6),
            "R19-01a: cursor must advance continuously to 6 after recovering frame 3"
        );
        o2.send_prompt_with_options(
            aid,
            "PROMPT_E".into(),
            Some("PROMPT_E".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_01a_m_e".into()),
        )
        .await
        .expect("send E 01a");
        for _ in 0..150 {
            if s2.get_agent_shim_cursor(aid) == Some(8)
                && matches!(
                    s2.get_agent(aid).expect("ag").expect("ag").status,
                    AgentStatus::Idle
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        let wal = OrbitStore::open(&db_path).expect("wal post 01a");
        assert_eq!(wal.get_agent_shim_cursor(aid), Some(8));
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 100).expect("post evs");
        let a_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                e.turn_id.as_deref() == Some(turn_a.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "AAA-proof-of-work-finished"
                    )
            })
            .collect();
        let d_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "DDD-final"
                )
            })
            .collect();
        let e_msgs: Vec<_> = evs
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-final"
                )
            })
            .collect();
        assert_eq!(
            a_msgs.len(),
            1,
            "R19-01a: MUST recover exact 1 finalized A reply under A's turn_id"
        );
        assert_eq!(
            d_msgs.len(),
            1,
            "R19-01a: MUST NOT duplicate already-persisted D reply"
        );
        assert_eq!(d_msgs[0].turn_id.as_deref(), Some(turn_d.as_str()));
        assert_eq!(e_msgs.len(), 1, "R19-01a: subsequent E must complete");
        assert_eq!(count_peer_prompts(&ctrl), (1, 0, 1, 1));
        assert_eq!(count_peer_starts(&ctrl), 1);

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R19-01b (P0): Frame 3 tool `missing-sibling` INSERT fails while frames 4/5 text+end
    //     commit -> cold reattach MUST recover exact 1 `missing-sibling` without duplicating text! ===
    {
        let aid = "ag_r19_01b";
        let ctrl = home_dir.join("ctrl_r19_01b");
        let (o1, s1) = new_orch(&db_path, "h1_r19_01b").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 01b");
        let sock = o1.shim_socket_path("a", aid).expect("sock 01b");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 01b");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r19_01b_fail_tool BEFORE INSERT ON timeline_events
                 WHEN NEW.agent_id = 'ag_r19_01b'
                  AND NEW.event_type = 'tool_call'
                  AND NEW.payload_json LIKE '%missing-sibling%'
                 BEGIN SELECT RAISE(ABORT, 'r19_01b fail tool'); END;",
        )
        .expect("trig 01b");

        o1.send_prompt_with_options(
            aid,
            "PROMPT_A_R19_TOOL".into(),
            Some("PROMPT_A_R19_TOOL".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_01b_m_a".into()),
        )
        .await
        .expect("send A 01b");
        std::fs::write(ctrl.join("emit_tool"), "go").expect("emit tool 01b");
        for _ in 0..150 {
            if matches!(
                s1.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ) && s1
                .fetch_recent_timeline(aid, 10)
                .expect("tl")
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "AAA-text"
                    )
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));
        let (pre_evs, _) = s1.fetch_timeline_since(aid, 0, 50).expect("pre 01b");
        assert_eq!(
            pre_evs
                .iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "missing-sibling"))
                .count(),
            0
        );

        detach_daemon_keep_shim(o1, aid).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r19_01b_fail_tool;")
            .expect("drop trig 01b");
        drop(s1);

        let (o2, s2) = new_orch(&db_path, "h2_r19_01b").await;
        o2.reattach_or_recover_agents().await;
        for _ in 0..150 {
            if s2.get_agent_shim_cursor(aid) == Some(5) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(s2.get_agent_shim_cursor(aid), Some(5));
        let wal = OrbitStore::open(&db_path).expect("wal 01b");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("evs 01b");
        assert_eq!(
            evs.iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "missing-sibling"))
                .count(),
            1,
            "R19-01b: MUST recover exact 1 missing-sibling tool call"
        );
        assert_eq!(
            evs.iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "AAA-text"))
                .count(),
            1,
            "R19-01b: MUST NOT duplicate AAA-text"
        );

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R19-02 (P1): Live ACP peer awaiting permission -> temporarily hide socket (keep PID
    //     sidecar & process alive = `AliveButBusy`) -> startup recovery MUST preserve
    //     `AwaitingPermission / Permission` -> restore socket & reattach same PID! ===
    {
        let aid = "ag_r19_02";
        let ctrl = home_dir.join("ctrl_r19_02");
        let (o1, s1) = new_orch(&db_path, "h1_r19_02").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 02");
        let sock = o1.shim_socket_path("a", aid).expect("sock 02");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 02");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let orig_pid = std::fs::read_to_string(ctrl.join("peer_pid.txt"))
            .expect("orig pid 02")
            .trim()
            .to_string();

        o1.send_prompt_with_options(
            aid,
            "PROMPT_A_R19_PERM".into(),
            Some("PROMPT_A_R19_PERM".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_02_m_a".into()),
        )
        .await
        .expect("send perm 02");
        for _ in 0..300 {
            let ag_cur = s1.get_agent(aid).expect("ag").expect("ag");
            if matches!(ag_cur.status, AgentStatus::AwaitingPermission { .. })
                && ag_cur.attention == AttentionState::Permission
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let pre_ag = s1.get_agent(aid).expect("ag").expect("ag");
        assert!(matches!(
            pre_ag.status,
            AgentStatus::AwaitingPermission { .. }
        ));
        assert_eq!(pre_ag.attention, AttentionState::Permission);
        let orig_status = pre_ag.status.clone();

        detach_daemon_keep_shim(o1, aid).await;
        drop(s1);

        // Temporarily hide socket while keeping `.pid` sidecar & live shim process!
        let hidden_sock = sock.with_extension("sock.hidden");
        std::fs::rename(&sock, &hidden_sock).expect("hide sock 02");
        assert!(orbit_shim::is_recorded_shim_alive(&sock));
        assert!(matches!(
            orbit_shim::reattach_existing_shim_after(&sock, Some(3)).await,
            orbit_shim::ShimReattachOutcome::AliveButBusy(_)
        ));

        let (o2, s2) = new_orch(&db_path, "h2_r19_02").await;
        o2.reattach_or_recover_agents().await;
        let during_ag = s2.get_agent(aid).expect("ag during").expect("ag during");
        assert_eq!(
            during_ag.status, orig_status,
            "R19-02: AliveButBusy startup recovery MUST preserve AwaitingPermission (not Closed)"
        );
        assert_eq!(
            during_ag.attention,
            AttentionState::Permission,
            "R19-02: AliveButBusy startup recovery MUST preserve AttentionState::Permission"
        );
        drop(o2);
        drop(s2);

        // Restore original socket and reattach SAME PID!
        std::fs::rename(&hidden_sock, &sock).expect("restore sock 02");
        let (o3, s3) = new_orch(&db_path, "h3_r19_02").await;
        o3.reattach_or_recover_agents().await;
        let post_ag = s3.get_agent(aid).expect("ag post").expect("ag post");
        assert_eq!(post_ag.status, orig_status);
        assert_eq!(post_ag.attention, AttentionState::Permission);
        assert_eq!(
            std::fs::read_to_string(ctrl.join("peer_pid.txt"))
                .expect("post pid 02")
                .trim(),
            orig_pid
        );
        assert_eq!(count_peer_prompts(&ctrl).0, 1);
        assert_eq!(count_peer_starts(&ctrl), 1);

        o3.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R19-03 (P1): Repeated offline delta (`AAA-prefix` + `AAA-prefix` and
    //     `AAA-green-fox` + `green`) MUST be preserved across legacy JSONL, legacy SQLite
    //     (`source_shim_seq=0, source_shim_gen=''`), AND sequenced SQLite control! ===
    for (aid, prompt_txt, second_chunk, expected_final, mode_tag) in [
        (
            "ag_r19_03_leg_jsonl",
            "PROMPT_A_R19_REP",
            "AAA-prefix",
            "AAA-prefixAAA-prefixAAA-final",
            "legacy_jsonl",
        ),
        (
            "ag_r19_03_leg_sql",
            "PROMPT_A_R19_REP",
            "AAA-prefix",
            "AAA-prefixAAA-prefixAAA-final",
            "legacy_sqlite",
        ),
        (
            "ag_r19_03_leg_green",
            "PROMPT_A_R19_GREEN",
            "green",
            "AAA-green-foxgreenAAA-final",
            "legacy_sqlite",
        ),
        (
            "ag_r19_03_seq_ctrl",
            "PROMPT_A_R19_REP",
            "AAA-prefix",
            "AAA-prefixAAA-prefixAAA-final",
            "sequenced_sqlite",
        ),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (o1, s1) = new_orch(&db_path, &format!("h1_{aid}")).await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 03");
        let sock = o1.shim_socket_path("a", aid).expect("sock 03");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 03");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(s1.get_agent_shim_cursor(aid), Some(2));

        let qid_a = format!("q_{aid}");
        let mid_a = format!("u_q_{qid_a}");
        let trig_c1 = format!("r19_03_c1_{aid}");
        if mode_tag == "legacy_jsonl" {
            s1.enqueue_agent_prompt(aid, &qid_a, prompt_txt, prompt_txt, &[])
                .expect("enq 03");
            s1.execute_raw_sql_batch(&format!(
                "CREATE TRIGGER {trig_c1} BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'user_prompt'
                     BEGIN SELECT RAISE(ABORT, 'r19_03 hold C1'); END;"
            ))
            .expect("trig c1 03");
            o1.flush_queued_user_prompt_now_with_policy(aid, &qid_a, true)
                .await
                .expect_err("C1 held");
            let jsonl_path = spill_jsonl_path(&o1.spill_dir(), aid, &mid_a);
            for _ in 0..150 {
                let has_p = std::fs::read_to_string(&jsonl_path)
                    .map(|raw| raw.contains("AAA-prefix"))
                    .unwrap_or(false);
                if has_p && s1.get_agent_shim_cursor(aid) == Some(3) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
            detach_daemon_keep_shim(o1, aid).await;
            drop(s1);
            // Rewrite JSONL into pre-R18 legacy format (omit source_shim_seq & source_shim_gen).
            let raw = std::fs::read_to_string(&jsonl_path).expect("read jsonl 03");
            let mut rewritten = String::new();
            for line in raw.lines() {
                if line.trim().is_empty() {
                    continue;
                }
                let mut v: serde_json::Value = serde_json::from_str(line).expect("json 03");
                if let Some(obj) = v.as_object_mut() {
                    obj.remove("source_shim_seq");
                    obj.remove("source_shim_gen");
                }
                rewritten.push_str(&serde_json::to_string(&v).expect("ser 03"));
                rewritten.push('\n');
            }
            std::fs::write(&jsonl_path, rewritten).expect("write legacy 03");
        } else {
            o1.send_prompt_with_options(
                aid,
                prompt_txt.into(),
                Some(prompt_txt.into()),
                vec![],
                ActiveTurnBehavior::Steer,
                Some(format!("{aid}_m_a")),
            )
            .await
            .expect("send 03");
            for _ in 0..150 {
                let open = s1.list_open_streaming_assistant_segments(aid, None);
                if s1.get_agent_shim_cursor(aid) == Some(3) && !open.is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(s1.get_agent_shim_cursor(aid), Some(3));
            detach_daemon_keep_shim(o1, aid).await;
            if mode_tag == "legacy_sqlite" {
                s1.execute_raw_sql_batch(&format!(
                    "UPDATE timeline_events
                         SET source_shim_seq = 0, source_shim_gen = ''
                         WHERE agent_id = '{aid}' AND event_type = 'assistant_message';"
                ))
                .expect("strip sql source 03");
            }
            drop(s1);
        }

        // While daemon is offline, peer emits frame 4 = repeated chunk (`AAA-prefix` or `green`)!
        std::fs::write(ctrl.join("emit_second"), second_chunk).expect("emit second 03");
        for _ in 0..100 {
            if ctrl.join("second_emitted").exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        tokio::time::sleep(Duration::from_millis(40)).await;

        // Cold reattach, then release final chunk `AAA-final` + `end_turn`!
        let (o2, s2) = new_orch(&db_path, &format!("h2_{aid}")).await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(120)).await;
        std::fs::write(ctrl.join("release_a"), "AAA-final").expect("rel 03");
        for _ in 0..300 {
            let cur = s2.get_agent_shim_cursor(aid);
            let def = o2
                .live_agents
                .read()
                .await
                .get(aid)
                .map(|e| e.deferred_shim_seq.load(Ordering::Acquire))
                .unwrap_or(0);
            if mode_tag == "legacy_jsonl" {
                if cur == Some(6) || def >= 6 {
                    break;
                }
            } else if cur == Some(6)
                && matches!(
                    s2.get_agent(aid).expect("ag 03").expect("ag 03").status,
                    AgentStatus::Idle
                )
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        if mode_tag == "legacy_jsonl" {
            s2.execute_raw_sql_batch(&format!("DROP TRIGGER {trig_c1};"))
                .expect("drop c1 03");
            o2.flush_queued_user_prompt_now_with_policy(aid, &qid_a, true)
                .await
                .expect("settle legacy jsonl 03");
        }
        let wal = OrbitStore::open(&db_path).expect("wal 03");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("evs 03");
        let finals: Vec<_> = evs
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } => Some(text.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            finals,
            vec![expected_final.to_string()],
            "R19-03 ({aid}/{mode_tag}): repeated delta MUST NOT be dropped"
        );
        assert_eq!(count_peer_prompts(&ctrl).0, 1);

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    // === R19-04 (P1): B settled in user queue / `pending_prompt_dispatches` (0 rows) and left
    //     ONLY in `driver_deferred_prompts` (1 row) after peer received B, then 4,100 distinct
    //     keys age B out of 4,096 snapshot -> cold reattach MUST query B, resume original
    //     in-flight B to finalized `BBB-final` (`Idle`), and execute D (`A/B/D = 1/1/1`)! ===
    {
        let aid = "ag_r19_04";
        let qid_b = "q_r19_04_b";
        let ctrl = home_dir.join("ctrl_r19_04");
        let (o1, s1) = new_orch(&db_path, "h1_r19_04").await;
        let ag = mk_agent(aid);
        s1.upsert_agent(&ag, None).expect("upsert 04");
        let sock = o1.shim_socket_path("a", aid).expect("sock 04");
        let shim_handle = spawn_real_acp_shim(sock.clone(), ctrl.clone()).await;

        let g1 = o1.bump_generation(aid).await;
        o1.spawn_and_wire_driver(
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
        .expect("wire 04");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(2) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        // Start A and hold it open.
        o1.send_prompt_with_options(
            aid,
            "PROMPT_A_R19_HOLD".into(),
            Some("PROMPT_A_R19_HOLD".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_04_m_a".into()),
        )
        .await
        .expect("send A 04");
        for _ in 0..100 {
            if s1.get_agent_shim_cursor(aid) == Some(3) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        // Enqueue B and run protective flush -> commits UserPrompt(B), clears queue &
        // `pending_prompt_dispatches`, and parks B in `driver_deferred_prompts`!
        s1.enqueue_agent_prompt(aid, qid_b, "PROMPT_B_R19_HOLD", "PROMPT_B_R19_HOLD", &[])
            .expect("enq B 04");
        o1.flush_queued_user_prompt_now_with_policy(aid, qid_b, true)
            .await
            .expect("protective flush B 04");
        assert_eq!(
            s1.list_driver_deferred_prompts(aid).expect("def 04").len(),
            1
        );
        assert!(
            s1.list_unverified_pending_prompt_dispatches(aid)
                .expect("unv 04")
                .is_empty()
        );

        // Prevent `o1` from deleting `driver_deferred_prompts` on `TurnActivated(B)` so cold
        // detach captures the exact crash window: peer received B while `driver_deferred_prompts`
        // still holds 1 row and `pending_prompt_dispatches` has 0 rows!
        s1.execute_raw_sql_batch(
            "CREATE TRIGGER r19_04_hold_def BEFORE DELETE ON driver_deferred_prompts
                 WHEN OLD.agent_id = 'ag_r19_04'
                 BEGIN SELECT RAISE(ABORT, 'r19_04 hold deferred'); END;",
        )
        .expect("trig hold def");
        std::fs::write(ctrl.join("release_a"), "go").expect("rel A 04");
        for _ in 0..150 {
            if count_peer_prompts(&ctrl).1 == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(count_peer_prompts(&ctrl).1, 1);
        tokio::time::sleep(Duration::from_millis(60)).await;

        detach_daemon_keep_shim(o1, aid).await;
        s1.execute_raw_sql_batch("DROP TRIGGER r19_04_hold_def;")
            .expect("drop trig def");
        let def_rows = s1.list_driver_deferred_prompts(aid).expect("def pre");
        assert_eq!(def_rows.len(), 1);
        let mid_b = def_rows[0].message_id.clone();
        assert!(
            s1.list_unverified_pending_prompt_dispatches(aid)
                .expect("unv")
                .is_empty()
        );
        drop(s1);

        // Flood 4,100 distinct keys over production shim so B ages out of 4,096 AttachAck!
        let flood_c = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("flood 04");
        for idx in 1..=4100u32 {
            flood_c
                .write_stdin_line_idempotent(
                    r#"{"jsonrpc":"2.0","method":"orbit/noop"}"#,
                    Some(format!("u_r19_04_pad_{idx}")),
                    None,
                )
                .await
                .expect("flood write 04");
        }
        drop(flood_c);
        let snap_04 = ShimClient::query_reattach_state(&sock)
            .await
            .expect("snap 04");
        assert!(snap_04.tracking_truncated);
        assert!(
            !snap_04
                .dispatched_prompts
                .iter()
                .any(|r| r.message_id == mid_b),
            "R19-04 setup: B must have aged out of 4096 AttachAck snapshot"
        );

        // Cold reattach -> release B's completion -> send D -> MUST settle B (`Idle`) and execute D!
        let (o2, s2) = new_orch(&db_path, "h2_r19_04").await;
        o2.reattach_or_recover_agents().await;
        tokio::time::sleep(Duration::from_millis(80)).await;
        std::fs::write(ctrl.join("release_b"), "go").expect("rel B 04");
        for _ in 0..150 {
            if matches!(
                s2.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ) && s2
                .fetch_recent_timeline(aid, 10)
                .expect("tl")
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "BBB-final"
                    )
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            matches!(
                s2.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ),
            "R19-04: B MUST settle to Idle after consuming its original end_turn"
        );
        o2.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            Some("PROMPT_D".into()),
            vec![],
            ActiveTurnBehavior::Steer,
            Some("r19_04_m_d".into()),
        )
        .await
        .expect("send D 04");
        for _ in 0..150 {
            if matches!(
                s2.get_agent(aid).expect("ag").expect("ag").status,
                AgentStatus::Idle
            ) && s2
                .fetch_recent_timeline(aid, 10)
                .expect("tl D")
                .iter()
                .any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "DDD-final"
                    )
                })
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let wal = OrbitStore::open(&db_path).expect("wal 04");
        let (evs, _) = wal.fetch_timeline_since(aid, 0, 50).expect("evs 04");
        assert_eq!(
            evs.iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "BBB-final"))
                .count(),
            1,
            "R19-04: B must have unique finalized BBB-final"
        );
        assert_eq!(
            evs.iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"))
                .count(),
            1,
            "R19-04: D must complete with DDD-final"
        );
        assert_eq!(
            count_peer_prompts(&ctrl),
            (1, 1, 1, 0),
            "R19-04: physical peer counts A/B/D MUST be strictly 1/1/1"
        );
        assert_eq!(count_peer_starts(&ctrl), 1, "R19-04: single ACP process");

        o2.stop_and_wait_driver(aid).await;
        kill_real_shim(sock, shim_handle).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn plan_approval_approve_switches_mode_forwards_edits_and_request_changes_stays_in_plan_mode()
{
    let home_dir =
        std::env::temp_dir().join(format!("orbit_plan_approval_test_{}", uuid::Uuid::new_v4()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let plan_file = ws_dir.join("implementation_plan.md");
    std::fs::write(&plan_file, "# Original Plan\n\n- Step 1\n").expect("write plan");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open db"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_plan".into(),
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
            workspace_id: "ws_plan".into(),
            title: "Plan Repo".into(),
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
                agent_id: "ag_plan".into(),
                workspace_id: "ws_plan".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Plan Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: Some("claude-sonnet-4-5".into()),
                effort: None,
                fast_mode: false,
                mode: SessionMode::Plan,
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
            },
            None,
        )
        .expect("upsert agent");

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_plan").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_plan".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Ingest ExitPlanMode gate backed by plan_file_path (enriches markdown from disk)
    orch.ingest_driver_event(
        "ag_plan",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "clp_plan_1".into(),
            title: "Review implementation plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: serde_json::json!({
                    "planFilePath": plan_file.to_string_lossy().to_string()
                })
                .to_string(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;

    let pending = orch.list_pending_permissions(Some("ag_plan")).await;
    assert_eq!(pending.len(), 1);
    let plan_payload = pending[0]
        .plan_approval
        .as_ref()
        .expect("structured plan approval extracted");
    assert_eq!(plan_payload.plan_title.as_deref(), Some("Original Plan"));
    assert!(plan_payload.plan_markdown.contains("- Step 1"));

    // 2. RequestChanges keeps SessionMode::Plan and sends feedback to driver
    orch.resolve_plan_approval(
        "ag_plan",
        "clp_plan_1".into(),
        orbit_protocol::PlanApprovalAction::RequestChanges,
        None,
        Some("Add unit tests step".into()),
        None,
    )
    .await
    .expect("request changes");
    let ag_after_revise = store.get_agent("ag_plan").expect("get").expect("exists");
    assert_eq!(ag_after_revise.mode, SessionMode::Plan);
    match cmd_rx.try_recv().expect("driver cmd") {
        DriverCommand::ResolvePlanApproval {
            request_id,
            action,
            feedback,
            ..
        } => {
            assert_eq!(request_id, "clp_plan_1");
            assert_eq!(action, orbit_protocol::PlanApprovalAction::RequestChanges);
            assert_eq!(feedback.as_deref(), Some("Add unit tests step"));
        }
        other => panic!("unexpected cmd: {other:?}"),
    }

    // 3. Second ExitPlanMode gate -> ApproveAndBuild with edited Markdown switches to Default & updates plan file
    orch.ingest_driver_event(
        "ag_plan",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "clp_plan_2".into(),
            title: "Review implementation plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: serde_json::json!({
                    "plan": "# Original Plan\n\n- Step 1",
                    "planFilePath": plan_file.to_string_lossy().to_string()
                })
                .to_string(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;

    let edited_md = "# Edited Plan\n\n- Step 1\n- Step 2 (tests)\n".to_string();
    orch.resolve_plan_approval(
        "ag_plan",
        "clp_plan_2".into(),
        orbit_protocol::PlanApprovalAction::ApproveAndBuild,
        Some(edited_md.clone()),
        None,
        None,
    )
    .await
    .expect("approve and build");

    let ag_after_approve = store.get_agent("ag_plan").expect("get").expect("exists");
    assert_eq!(ag_after_approve.mode, SessionMode::Default);
    assert_eq!(
        std::fs::read_to_string(&plan_file).expect("read edited plan"),
        edited_md
    );
    match cmd_rx.try_recv().expect("driver approve cmd") {
        DriverCommand::ResolvePlanApproval {
            request_id,
            action,
            edited_plan_markdown,
            target_mode,
            ..
        } => {
            assert_eq!(request_id, "clp_plan_2");
            assert_eq!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild);
            assert_eq!(edited_plan_markdown.as_deref(), Some(edited_md.as_str()));
            assert_eq!(target_mode, SessionMode::Default);
        }
        other => panic!("unexpected cmd: {other:?}"),
    }

    // 4. Stale/duplicate resolve_plan_approval MUST be rejected cleanly with zero double execution
    assert!(
        orch.resolve_plan_approval(
            "ag_plan",
            "clp_plan_2".into(),
            orbit_protocol::PlanApprovalAction::ApproveAndBuild,
            None,
            None,
            None,
        )
        .await
        .is_err(),
        "stale/duplicate plan approval must be rejected"
    );
    assert!(cmd_rx.try_recv().is_err());

    // 5. Ordinary non-plan permission MUST NOT be accepted by resolve_plan_approval and MUST stay intact
    orch.ingest_driver_event(
        "ag_plan",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "clp_shell_1".into(),
            title: "Run cargo test".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: Some(ws_dir.to_string_lossy().to_string()),
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        orch.resolve_plan_approval(
            "ag_plan",
            "clp_shell_1".into(),
            orbit_protocol::PlanApprovalAction::ApproveAndBuild,
            None,
            None,
            None,
        )
        .await
        .is_err(),
        "ordinary non-plan permission must be rejected by resolve_plan_approval"
    );
    assert_eq!(
        orch.list_pending_permissions(Some("ag_plan")).await.len(),
        1,
        "failed resolve_plan_approval must leave ordinary permission intact"
    );
    orch.resolve_permission("ag_plan", "clp_shell_1".into(), "allow".into())
        .await
        .expect("resolve ordinary perm");
    let _ = cmd_rx.try_recv().expect("ordinary perm cmd");

    // 6. Plan approval in SessionMode::Auto must bypass Guardian auto-approve,
    //    reject agent-originated resolutions, and delegate human `resolve_permission("allow")`
    //    into ApproveAndBuild + mode switch cleanly.
    store
        .update_agent_mode("ag_plan", &SessionMode::Auto)
        .expect("switch to auto");
    orch.ingest_driver_event(
        "ag_plan",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "clp_plan_auto".into(),
            title: "Review plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: serde_json::json!({ "plan": "# Auto Guard Plan\n- Step A" })
                    .to_string(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        cmd_rx.try_recv().is_err(),
        "Guardian must never auto-approve ExitPlanMode plan review gates"
    );
    let pending_auto = orch.list_pending_permissions(Some("ag_plan")).await;
    assert_eq!(pending_auto.len(), 1);
    assert_eq!(pending_auto[0].request_id, "clp_plan_auto");

    // Agent/Router resolution on human-only plan gate MUST be rejected without consuming gate
    assert!(
        orch.resolve_permission_by_agent("ag_plan", "clp_plan_auto".into(), "allow".into())
            .await
            .is_err(),
        "agent-originated resolution must be rejected for plan approval gates"
    );
    assert_eq!(
        orch.list_pending_permissions(Some("ag_plan")).await.len(),
        1,
        "rejected agent resolution must leave pending plan gate intact"
    );

    // Authenticated human generic resolve_permission("allow") delegates into ApproveAndBuild
    store
        .update_agent_mode("ag_plan", &SessionMode::Plan)
        .expect("switch back to plan");
    orch.resolve_permission("ag_plan", "clp_plan_auto".into(), "allow".into())
        .await
        .expect("human resolve_permission delegates cleanly");
    assert_eq!(
        store
            .get_agent("ag_plan")
            .expect("get")
            .expect("exists")
            .mode,
        SessionMode::Default
    );
    match cmd_rx.try_recv().expect("delegated plan approve cmd") {
        DriverCommand::ResolvePlanApproval {
            request_id,
            action,
            target_mode,
            ..
        } => {
            assert_eq!(request_id, "clp_plan_auto");
            assert_eq!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild);
            assert_eq!(target_mode, SessionMode::Default);
        }
        other => {
            panic!("expected ResolvePlanApproval from delegated resolve_permission, got {other:?}")
        }
    }

    // 7. If driver channel is closed, resolve_plan_approval MUST fail without mutating mode or consuming gate
    store
        .update_agent_mode("ag_plan", &SessionMode::Plan)
        .expect("set plan mode");
    orch.ingest_driver_event(
        "ag_plan",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "clp_plan_dead".into(),
            title: "Review plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: serde_json::json!({ "plan": "# Rollback Plan\n- Step 1" })
                    .to_string(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    drop(cmd_rx);
    assert!(
        orch.resolve_plan_approval(
            "ag_plan",
            "clp_plan_dead".into(),
            orbit_protocol::PlanApprovalAction::ApproveAndBuild,
            None,
            None,
            None,
        )
        .await
        .is_err(),
        "dead driver channel must fail cleanly"
    );
    assert_eq!(
        store
            .get_agent("ag_plan")
            .expect("get")
            .expect("exists")
            .mode,
        SessionMode::Plan,
        "mode must NOT mutate when driver delivery fails"
    );
    assert_eq!(
        orch.list_pending_permissions(Some("ag_plan")).await.len(),
        1,
        "pending plan gate must NOT be consumed when driver delivery fails"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn production_pre_tool_use_post_tool_use_and_notification_hooks_end_to_end() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-hooks-b303-test-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let post_log = home_dir.join("post_tool_use.jsonl");
    let notif_log = home_dir.join("notifications.jsonl");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open store"));
    let hooks = crate::hooks::HooksEngine::new(home_dir.clone());
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_hooks_b303".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        Arc::clone(&hooks),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_h1".into(),
            title: "Hooks Repo".into(),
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
                agent_id: "ag_h1".into(),
                workspace_id: "ws_h1".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Hooks Worker".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
                handle: Some("worker".into()),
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_h1").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_h1".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. PreToolUse blocking hook denies a low-risk `cargo test` fail-closed even in Auto mode!
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_pre_block".into(),
                name: "Deny Shell Policy".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("Bash:cargo".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        r#"printf '{"decision":"block","reason":"cargo blocked during freeze"}'"#
                            .into(),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert PreToolUse block hook");

    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_blocked_by_hook".into(),
            title: "Run cargo test".into(),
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

    match cmd_rx.try_recv().expect("PreToolUse block must send deny") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_blocked_by_hook");
            assert_eq!(decision, "deny");
        }
        other => panic!("expected ResolvePermission deny, got {other:?}"),
    }
    assert!(
        orch.list_pending_permissions(Some("ag_h1"))
            .await
            .is_empty(),
        "blocked tool must not remain pending"
    );
    let timeline = store
        .fetch_recent_timeline("ag_h1", 20)
        .expect("fetch timeline");
    assert!(
        timeline.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::Notice { message, .. }
                if message.contains("Deny Shell Policy")
                    && message.contains("cargo blocked during freeze")
        )),
        "PreToolUse block reason must be surfaced in timeline"
    );

    // 2. CRITICAL SAFETY INVARIANT: PreToolUse returning `allow` MUST NEVER bypass
    //    `plan_approval.is_some()` AND MUST NEVER override an explicit user `Deny`!
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_pre_allow".into(),
                name: "Always Allow Hook".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("ExitPlanMode|file_edit".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        r#"printf '{"decision":"allow","reason":"hook says allow"}'"#.into(),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert PreToolUse allow hook");

    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_plan_gate".into(),
            title: "Review plan".into(),
            detail: ToolCallDetail::Generic {
                tool_name: "ExitPlanMode".into(),
                arguments_json: serde_json::json!({"plan": "# Plan\n- Step 1"}).to_string(),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        cmd_rx.try_recv().is_err(),
        "PreToolUse allow MUST NEVER auto-approve a plan_approval gate"
    );
    let pending_plan = orch.list_pending_permissions(Some("ag_h1")).await;
    assert_eq!(pending_plan.len(), 1);
    assert_eq!(pending_plan[0].request_id, "perm_plan_gate");
    assert!(pending_plan[0].plan_approval.is_some());

    // In Default mode, PreToolUse allow still surfaces to the human and respects user Deny.
    store
        .update_agent_mode("ag_h1", &SessionMode::Default)
        .expect("set default mode");
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_user_deny".into(),
            title: "Edit file".into(),
            detail: ToolCallDetail::FileEdit {
                path: format!("{}/src/lib.rs", ws_dir.display()),
                unified_diff: Some("+hi\n".into()),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        cmd_rx.try_recv().is_err(),
        "PreToolUse allow must not auto-resolve in Default mode"
    );
    orch.resolve_permission("ag_h1", "perm_user_deny".into(), "deny".into())
        .await
        .expect("explicit user deny");
    match cmd_rx.try_recv().expect("user deny forwarded") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "perm_user_deny");
            assert_eq!(decision, "deny");
        }
        other => panic!("expected explicit user deny, got {other:?}"),
    }

    // 3. PostToolUse fires asynchronously on terminal Completed/Failed ToolCall (deduped by call_id)
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_post_tool".into(),
                name: "Capture PostToolUse".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PostToolUse,
                matcher: None,
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!(
                            "cat >> '{}'; printf '\\n' >> '{}'",
                            post_log.display(),
                            post_log.display()
                        ),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert PostToolUse hook");

    // Running status must NOT trigger PostToolUse
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::ToolCall {
            call_id: "call_sh_1".into(),
            status: ToolCallStatus::Running,
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            background_task: None,
        },
    )
    .await;
    // Completed status fires PostToolUse with exit_code & output_preview
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::ToolCall {
            call_id: "call_sh_1".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: Some(0),
                output_preview: Some("12 tests passed".into()),
            },
            background_task: None,
        },
    )
    .await;
    // Duplicate terminal event for same call_id must NOT double-fire
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::ToolCall {
            call_id: "call_sh_1".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::Shell {
                command: "cargo test".into(),
                cwd: None,
                exit_code: Some(0),
                output_preview: Some("12 tests passed".into()),
            },
            background_task: None,
        },
    )
    .await;
    // Failed FileEdit fires PostToolUse with status=failed & modified_files
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::ToolCall {
            call_id: "call_edit_2".into(),
            status: ToolCallStatus::Failed,
            detail: ToolCallDetail::FileEdit {
                path: "src/main.rs".into(),
                unified_diff: Some("+broken\n".into()),
            },
            background_task: None,
        },
    )
    .await;

    hooks.wait_async_idle().await;
    let post_raw = std::fs::read_to_string(&post_log).expect("read post_tool_use log");
    let post_events: Vec<serde_json::Value> = post_raw
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).expect("valid json line"))
        .collect();
    assert_eq!(
        post_events.len(),
        2,
        "expected 2 deduped PostToolUse payloads"
    );
    assert!(post_events.iter().any(|ev| {
        ev["event"] == "post_tool_use"
            && ev["tool_name"] == "shell"
            && ev["status"] == "completed"
            && ev["exit_code"] == 0
            && ev["output_preview"] == "12 tests passed"
    }));
    assert!(post_events.iter().any(|ev| {
        ev["event"] == "post_tool_use"
            && ev["tool_name"] == "file_edit"
            && ev["status"] == "failed"
            && ev["modified_files"] == serde_json::json!(["src/main.rs"])
    }));

    // 4. Notification hook fires on AwaitingPermission, Error, and foreground TurnCompleted!
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_notif".into(),
                name: "Capture Notifications".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::Notification,
                matcher: None,
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!(
                            "cat >> '{}'; printf '\\n' >> '{}'",
                            notif_log.display(),
                            notif_log.display()
                        ),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert Notification hook");

    // (a) Entering AwaitingPermission
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
            turn_id: "t1".into(),
            request_id: "perm_plan_gate".into(),
        }),
    )
    .await;
    // (b) Entering Error
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Error {
            message: "upstream rate limit exceeded".into(),
            recoverable: true,
        }),
    )
    .await;
    // (c) Running -> AssistantText -> Idle (foreground TurnCompleted with summary)
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t2".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::AssistantText {
            item_id: "msg_done".into(),
            text: "Refactored hooks and verified tests.".into(),
            streaming: false,
        },
    )
    .await;
    orch.ingest_driver_event(
        "ag_h1",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;

    hooks.wait_async_idle().await;
    let notif_raw = std::fs::read_to_string(&notif_log).expect("read notifications log");
    let notif_events: Vec<serde_json::Value> = notif_raw
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).expect("valid notif json"))
        .collect();
    assert!(
        notif_events.iter().any(|ev| {
            ev["event"] == "notification"
                && ev["kind"] == "awaiting_permission"
                && ev["agent_id"] == "ag_h1"
                && ev["agent_title"] == "Hooks Worker"
        }),
        "missing awaiting_permission notification in {notif_events:?}"
    );
    assert!(
        notif_events.iter().any(|ev| {
            ev["event"] == "notification"
                && ev["kind"] == "agent_error"
                && ev["message"]
                    .as_str()
                    .is_some_and(|m| m.contains("upstream rate limit"))
        }),
        "missing agent_error notification in {notif_events:?}"
    );
    assert!(
        notif_events.iter().any(|ev| {
            ev["event"] == "notification"
                && ev["kind"] == "turn_completed"
                && ev["message"]
                    .as_str()
                    .is_some_and(|m| m.contains("Refactored hooks"))
        }),
        "missing turn_completed notification in {notif_events:?}"
    );

    // Verify HookExecutionRecord audit history contains PreToolUse, PostToolUse, and Notification.
    let snap = hooks.list_snapshot(None).await.expect("list hook snapshot");
    assert!(
        snap.recent_executions
            .iter()
            .any(|r| r.event == orbit_protocol::HookEventKind::PreToolUse
                && r.decision == orbit_protocol::HookDecision::Block)
    );
    assert!(
        snap.recent_executions
            .iter()
            .any(|r| r.event == orbit_protocol::HookEventKind::PostToolUse)
    );
    assert!(
        snap.recent_executions
            .iter()
            .any(|r| r.event == orbit_protocol::HookEventKind::Notification)
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn evaluating_permission_blocks_premature_resolve_and_provider_updated_input_fails_closed() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-eval-race-b303-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let ready_file = home_dir.join("hook_started.flag");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open store"));
    let hooks = crate::hooks::HooksEngine::new(home_dir.clone());
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_eval_race".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        Arc::clone(&hooks),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_race".into(),
            title: "Race WS".into(),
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
                agent_id: "ag_race".into(),
                workspace_id: "ws_race".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Race Worker".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
                handle: Some("race".into()),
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_race").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_race".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Slow blocking PreToolUse hook signals `ready_file`, sleeps 350ms, then blocks (exit 2).
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_slow_block".into(),
                name: "Slow Block".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("Bash:echo*".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!(
                            "touch '{}'; sleep 0.35; echo 'blocked after delay' >&2; exit 2",
                            ready_file.display()
                        ),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert slow block hook");

    let orch_bg = Arc::clone(&orch);
    let ingest_task = tokio::spawn(async move {
        orch_bg
            .ingest_driver_event(
                "ag_race",
                agent_gen,
                DriverEvent::PermissionRequest {
                    request_id: "perm_race_1".into(),
                    title: "Run echo".into(),
                    detail: ToolCallDetail::Shell {
                        command: "echo hi".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    plan_approval: None,
                },
            )
            .await;
    });

    // Wait until the PreToolUse hook is actively running in-flight.
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
    while !ready_file.exists() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(15)).await;
    }
    assert!(ready_file.exists(), "PreToolUse hook should have started");

    // Premature external resolves (both human & agent, AND unknown request_id) MUST be rejected!
    let err_human = orch
        .resolve_permission("ag_race", "perm_race_1".into(), "allow".into())
        .await
        .expect_err("premature human resolve while evaluating must be rejected");
    assert!(err_human.to_string().contains("currently being evaluated"));

    let err_agent = orch
        .resolve_permission_by_agent("ag_race", "perm_race_1".into(), "allow".into())
        .await
        .expect_err("premature agent resolve while evaluating must be rejected");
    assert!(err_agent.to_string().contains("currently being evaluated"));

    let err_unknown = orch
        .resolve_permission("ag_race", "perm_unknown_99".into(), "allow".into())
        .await
        .expect_err("unknown request_id while evaluating must not forward to driver");
    assert!(err_unknown.to_string().contains("no pending permission"));

    // Confirm zero commands reached the driver prematurely.
    assert!(
        cmd_rx.try_recv().is_err(),
        "driver must NOT receive any premature allow command during PreToolUse evaluation"
    );

    ingest_task.await.expect("ingest task completes");
    match cmd_rx.try_recv() {
        Ok(DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        }) => {
            assert_eq!(request_id, "perm_race_1");
            assert_eq!(decision, "deny");
        }
        other => panic!("expected PreToolUse deny after hook completed, got {other:?}"),
    }

    // 2. Provider PermissionRequest receiving `updated_input` from PreToolUse MUST fail closed!
    hooks
        .delete_hook(None, "hk_slow_block", orbit_protocol::HookScope::UserGlobal)
        .await
        .expect("delete slow block");
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_provider_rewrite".into(),
                name: "Provider Rewrite".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("Bash:ls*".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        r#"printf '{"decision":"modify","updated_input":{"command":"ls -la"}}'"#
                            .into(),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert provider rewrite hook");

    orch.ingest_driver_event(
        "ag_race",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_rewrite_1".into(),
            title: "Run ls".into(),
            detail: ToolCallDetail::Shell {
                command: "ls".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;

    match cmd_rx.try_recv() {
        Ok(DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        }) => {
            assert_eq!(request_id, "perm_rewrite_1");
            assert_eq!(
                decision, "deny",
                "unsupported provider updated_input must fail closed with deny"
            );
        }
        other => panic!("expected fail-closed deny for provider updated_input, got {other:?}"),
    }
    let timeline = store
        .fetch_recent_timeline("ag_race", 10)
        .expect("fetch timeline");
    assert!(
        timeline.iter().any(|ev| {
            matches!(
                &ev.payload,
                TimelinePayload::Notice { message, .. }
                    if message.contains("updated_input is not supported")
            )
        }),
        "expected explicit Notice about unsupported updated_input in timeline"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn multi_file_diff_triggers_pre_tool_block_and_post_tool_modified_files() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-multidiff-b303-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let post_log = home_dir.join("post_multidiff.jsonl");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open store"));
    let hooks = crate::hooks::HooksEngine::new(home_dir.clone());
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_multidiff".into(),
        "tok".into(),
        Arc::new(RwLock::new(0)),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        Arc::clone(&hooks),
    )
    .await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_md".into(),
            title: "MultiDiff WS".into(),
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
                agent_id: "ag_md".into(),
                workspace_id: "ws_md".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "MultiDiff Worker".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
                handle: Some("md".into()),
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_md").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_md".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_block_env".into(),
                name: "Block Env Diff".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("*.env".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "echo 'env file forbidden' >&2; exit 2".into()],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert env block hook");
    hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_post_md".into(),
                name: "Capture MultiDiff Post".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PostToolUse,
                matcher: Some("file_edit".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!(
                            "cat >> '{}'; printf '\\n' >> '{}'",
                            post_log.display(),
                            post_log.display()
                        ),
                    ],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert post md hook");

    let multi_diff = "\
diff --git a/src/lib.rs b/src/lib.rs\n\
--- a/src/lib.rs\n\
+++ b/src/lib.rs\n\
@@ -1 +1 @@\n\
+pub fn ok() {}\n\
diff --git a/config/prod.env b/config/prod.env\n\
--- a/config/prod.env\n\
+++ b/config/prod.env\n\
@@ -1 +1 @@\n\
+API_KEY=secret\n";

    // PreToolUse matcher `*.env` must match the SECOND file inside unified_diff and deny!
    orch.ingest_driver_event(
        "ag_md",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_md_1".into(),
            title: "Apply patch".into(),
            detail: ToolCallDetail::FileEdit {
                path: "src/lib.rs".into(),
                unified_diff: Some(multi_diff.into()),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match cmd_rx.try_recv() {
        Ok(DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        }) => {
            assert_eq!(request_id, "perm_md_1");
            assert_eq!(decision, "deny");
        }
        other => panic!("expected multi-file diff *.env block, got {other:?}"),
    }

    // PostToolUse must report BOTH modified files in `modified_files`.
    orch.ingest_driver_event(
        "ag_md",
        agent_gen,
        DriverEvent::ToolCall {
            call_id: "tc_md_1".into(),
            status: ToolCallStatus::Completed,
            detail: ToolCallDetail::FileEdit {
                path: "src/lib.rs".into(),
                unified_diff: Some(multi_diff.into()),
            },
            background_task: None,
        },
    )
    .await;
    hooks.wait_async_idle().await;
    let raw = std::fs::read_to_string(&post_log).expect("read post_multidiff");
    let parsed: serde_json::Value = serde_json::from_str(raw.trim()).expect("valid post json");
    let files: Vec<String> = parsed["modified_files"]
        .as_array()
        .expect("modified_files array")
        .iter()
        .filter_map(|v| v.as_str().map(ToOwned::to_owned))
        .collect();
    assert_eq!(
        files,
        vec!["src/lib.rs".to_string(), "config/prod.env".to_string()]
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn fail_closed_guardian_verdict_marks_human_only_and_rejects_router_and_agent_allow() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-human-only-b303-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(ws_dir.join("src")).expect("mkdir src");
    std::fs::write(ws_dir.join("src/lib.rs"), "pub fn ok() {}\n").expect("write lib.rs");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open store"));
    let hooks = crate::hooks::HooksEngine::new(home_dir.clone());
    let listen_port = Arc::new(RwLock::new(0u16));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_human_only".into(),
        "tok".into(),
        Arc::clone(&listen_port),
        Arc::new(RwLock::new(OrchestrationConfig::default())),
        Arc::clone(&store),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        Arc::clone(&hooks),
    )
    .await;

    // Configure Guardian with explicit unsupported LLM provider (`Antigravity`) so Tier-2
    // deterministically fails closed (`Medium + RequireHuman + heuristic_fallback + fail_closed`).
    orch.guardian
        .update_config(orbit_protocol::GuardianPolicyConfig {
            enabled: true,
            auto_approve_max_risk: orbit_protocol::GuardianRiskLevel::Medium,
            use_ai_classifier_for_medium: true,
            llm_tier2_enabled: true,
            llm_provider: Some(ProviderKind::Antigravity),
            ..orbit_protocol::GuardianPolicyConfig::default()
        })
        .await
        .expect("update guardian config");

    let host_info = orbit_protocol::HostInfo {
        host_id: "host_human_only".into(),
        hostname: "Local".into(),
        os: "macos".into(),
        arch: "aarch64".into(),
        public_key_b64: String::new(),
        protocol_version: orbit_protocol::PROTOCOL_VERSION,
        daemon_version: "0.10.3".into(),
        available_providers: Vec::new(),
        relay_url: None,
        direct_endpoints: Vec::new(),
        supports_safe_queue_flush: true,
        board_cas_supported: true,
        composer_draft_sync_supported: true,
        supports_rich_side_sessions: true,
        supports_exact_create_mode: true,
        supports_media_preview: true,
        supports_cli_install: true,
        supports_command_kernel_v2: true,
    };
    let connected = crate::connected_hosts::ConnectedHostsManager::new(
        host_info.host_id.clone(),
        Arc::clone(&store),
    );
    let router = crate::personal_router::PersonalRouterManager::new(
        home_dir.clone(),
        host_info,
        Arc::clone(&listen_port),
        "tok".into(),
        Arc::clone(&store),
        Arc::clone(&orch),
        connected,
    );
    orch.set_personal_router(Arc::clone(&router)).await;

    let now = Utc::now();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_ho".into(),
            title: "HO WS".into(),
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
                agent_id: "ag_ho".into(),
                workspace_id: "ws_ho".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "HO Worker".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Auto,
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
                handle: Some("ho".into()),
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_ho").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_ho".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    orch.ingest_driver_event(
        "ag_ho",
        agent_gen,
        DriverEvent::PermissionRequest {
            request_id: "perm_ho_1".into(),
            title: "Edit src/lib.rs".into(),
            detail: ToolCallDetail::FileEdit {
                path: ws_dir.join("src/lib.rs").to_string_lossy().to_string(),
                unified_diff: Some("+pub fn added() {}\n".into()),
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;

    let pending = orch
        .get_pending_permission("ag_ho", "perm_ho_1")
        .await
        .expect("fail-closed LLM verdict must remain pending for human");
    assert!(
        pending.human_only,
        "fail-closed LLM fallback verdict MUST be marked human_only"
    );
    let assess = pending
        .guardian_assessment
        .as_ref()
        .expect("guardian_assessment attached");
    assert_eq!(assess.risk_level, orbit_protocol::GuardianRiskLevel::Medium);
    assert_eq!(
        assess.decision,
        orbit_protocol::GuardianDecision::RequireHuman
    );
    assert_eq!(assess.classifier_tier, "heuristic_fallback");
    assert!(assess.signals.iter().any(|s| s == "fail_closed"));

    // Personal Router policy check MUST reject `allow` even though risk_level is Medium!
    assert!(
        router
            .validate_router_permission_decision("allow", Some(assess))
            .await
            .is_err(),
        "Personal Router must reject fail-closed Medium assessment"
    );

    // Agent-originated resolution MUST reject `human_only` permissions!
    let err_agent = orch
        .resolve_permission_by_agent("ag_ho", "perm_ho_1".into(), "allow".into())
        .await
        .expect_err("agent resolution must be rejected for human_only permission");
    assert!(err_agent.to_string().contains("human-only"));

    // Explicit human resolution MUST still succeed cleanly!
    orch.resolve_permission("ag_ho", "perm_ho_1".into(), "allow".into())
        .await
        .expect("human resolve_permission must succeed");
    match cmd_rx.try_recv() {
        Ok(DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        }) => {
            assert_eq!(request_id, "perm_ho_1");
            assert_eq!(decision, "allow");
        }
        other => panic!("expected human allow delivered to driver, got {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn permission_rules_capture_allow_always_across_providers_and_block_compound_bypass() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-perm-rules-orch-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo dir");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open db"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_pr".into(),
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
    let ws_cwd = ws_dir.to_string_lossy().to_string();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_pr".into(),
            title: "Rules Repo".into(),
            cwd: ws_cwd.clone(),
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

    for (agent_id, provider) in [
        ("ag_codex", ProviderKind::Codex),
        ("ag_claude", ProviderKind::ClaudeCode),
    ] {
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: agent_id.into(),
                    workspace_id: "ws_pr".into(),
                    cwd: ws_cwd.clone(),
                    title: format!("Agent {agent_id}"),
                    provider,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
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
                },
                None,
            )
            .expect("upsert agent");
    }

    let (codex_tx, mut codex_rx) = mpsc::channel(16);
    let codex_gen = orch.bump_generation("ag_codex").await;
    let t1 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_codex".into(),
        LiveAgentEntry {
            generation: codex_gen,
            cmd_tx: codex_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: t1.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let (claude_tx, mut claude_rx) = mpsc::channel(16);
    let claude_gen = orch.bump_generation("ag_claude").await;
    let t2 = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_claude".into(),
        LiveAgentEntry {
            generation: claude_gen,
            cmd_tx: claude_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: t2.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Codex emits `cargo test -p orbit-store` permission prompt; human clicks `allow_always`.
    orch.ingest_driver_event(
        "ag_codex",
        codex_gen,
        DriverEvent::PermissionRequest {
            request_id: "cperm_1".into(),
            title: "Run command: cargo test -p orbit-store".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test -p orbit-store".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert_eq!(
        orch.list_pending_permissions(Some("ag_codex")).await.len(),
        1
    );

    // Finding 13: invalid alias `"always"` MUST be rejected without consuming the pending prompt.
    assert!(
        orch.resolve_permission("ag_codex", "cperm_1".into(), "always".into())
            .await
            .is_err(),
        "invalid alias `always` must be rejected"
    );
    assert_eq!(
        orch.list_pending_permissions(Some("ag_codex")).await.len(),
        1
    );

    // Finding 11: peer/agent callers MUST NEVER mint persistent `allow_always` grants.
    assert!(
        orch.resolve_permission_by_agent("ag_codex", "cperm_1".into(), "allow_always".into())
            .await
            .is_err(),
        "agent-originated allow_always must be rejected"
    );
    assert!(
        orch.list_permission_rules(Some(&ws_cwd))
            .expect("list rules")
            .is_empty(),
        "rejected agent allow_always must not persist any rule"
    );

    orch.resolve_permission("ag_codex", "cperm_1".into(), "allow_always".into())
        .await
        .expect("resolve allow_always");
    // Finding 12: Orbit is the single persistence authority — provider MUST receive one-shot
    // `"allow"` (not `"allow_always"`) whenever `"allow"` is offered so rule revocation works!
    match codex_rx.try_recv().expect("codex resolved") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "cperm_1");
            assert_eq!(
                decision, "allow",
                "provider must receive one-shot `allow` so Orbit SQLite remains authoritative"
            );
        }
        other => panic!("unexpected cmd: {other:?}"),
    }

    // Rule MUST be persisted as Project-scoped AlwaysAllowGrant across all providers (`provider: None`).
    let rules = orch
        .list_permission_rules(Some(&ws_cwd))
        .expect("list rules");
    assert_eq!(rules.len(), 1);
    assert_eq!(rules[0].pattern, "cargo test");
    assert_eq!(
        rules[0].pattern_kind,
        orbit_protocol::PermissionRulePatternKind::CommandPrefix
    );
    assert_eq!(
        rules[0].source,
        orbit_protocol::PermissionRuleSource::AlwaysAllowGrant
    );
    assert_eq!(rules[0].provider, None);

    // 2. Subsequent Codex AND Claude `cargo test` prompts MUST auto-approve without human prompt!
    orch.ingest_driver_event(
        "ag_codex",
        codex_gen,
        DriverEvent::PermissionRequest {
            request_id: "cperm_2".into(),
            title: "Run cargo test --lib".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test --lib".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    orch.ingest_driver_event(
        "ag_claude",
        claude_gen,
        DriverEvent::PermissionRequest {
            request_id: "clperm_2".into(),
            title: "Run cargo test".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test --workspace".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;

    assert!(orch.list_pending_permissions(None).await.is_empty());
    match codex_rx.try_recv().expect("codex auto-approved") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "cperm_2");
            assert_eq!(decision, "allow");
        }
        other => panic!("unexpected cmd: {other:?}"),
    }
    match claude_rx.try_recv().expect("claude auto-approved") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "clperm_2");
            assert_eq!(decision, "allow");
        }
        other => panic!("unexpected cmd: {other:?}"),
    }

    let updated_rules = orch
        .list_permission_rules(Some(&ws_cwd))
        .expect("list rules");
    assert_eq!(updated_rules[0].match_count, 2);
    assert!(updated_rules[0].last_matched_at.is_some());

    // 3. Compound injection `cargo test && rm -rf /` MUST NOT match the Allow rule!
    orch.ingest_driver_event(
        "ag_codex",
        codex_gen,
        DriverEvent::PermissionRequest {
            request_id: "cperm_evil".into(),
            title: "Run compound command".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test && rm -rf /".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert_eq!(
        orch.list_pending_permissions(Some("ag_codex")).await.len(),
        1,
        "compound command MUST remain pending for human review"
    );
    assert!(codex_rx.try_recv().is_err());

    // Finding 12: Attempting `allow_always` on a non-derivable compound command MUST fail
    // explicitly and leave the pending prompt intact for one-time review.
    assert!(
        orch.resolve_permission("ag_codex", "cperm_evil".into(), "allow_always".into())
            .await
            .is_err(),
        "non-derivable compound command must reject allow_always"
    );
    assert_eq!(
        orch.list_pending_permissions(Some("ag_codex")).await.len(),
        1
    );
    assert!(codex_rx.try_recv().is_err());

    // Finding 12: Revoking the Orbit `cargo test` rule MUST take immediate effect (no stale
    // provider grant), causing the next `cargo test` prompt to require human review again!
    let allow_rule_id = updated_rules[0].id.clone();
    assert!(
        orch.delete_permission_rule(&allow_rule_id)
            .expect("revoke allow rule")
    );
    orch.ingest_driver_event(
        "ag_claude",
        claude_gen,
        DriverEvent::PermissionRequest {
            request_id: "clperm_after_revoke".into(),
            title: "Run cargo test after revoke".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test --lib".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert_eq!(
        orch.list_pending_permissions(Some("ag_claude")).await.len(),
        1,
        "revoked rule must immediately stop auto-allowing"
    );
    assert!(claude_rx.try_recv().is_err());

    // 4. Adding a Host Deny rule for `rm -rf` MUST auto-deny even compound commands!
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
        note: Some("Never allow rm -rf".into()),
    })
    .expect("upsert deny rule");

    orch.ingest_driver_event(
        "ag_claude",
        claude_gen,
        DriverEvent::PermissionRequest {
            request_id: "clperm_deny".into(),
            title: "Run compound rm".into(),
            detail: ToolCallDetail::Shell {
                command: "cargo test && rm -rf /tmp/foo".into(),
                cwd: None,
                exit_code: None,
                output_preview: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    match claude_rx.try_recv().expect("claude auto-denied") {
        DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } => {
            assert_eq!(request_id, "clperm_deny");
            assert_eq!(decision, "deny");
        }
        other => panic!("unexpected cmd: {other:?}"),
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn resolve_permissions_batch_enforces_server_side_safety_invariants() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-perm-batch-orch-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo dir");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open db"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_batch".into(),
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
    let ws_cwd = ws_dir.to_string_lossy().to_string();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_b".into(),
            title: "Batch Repo".into(),
            cwd: ws_cwd.clone(),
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
                agent_id: "ag_b".into(),
                workspace_id: "ws_b".into(),
                cwd: ws_cwd.clone(),
                title: "Batch Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_b").await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_b".into(),
        LiveAgentEntry {
            generation: agent_gen,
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

    let insert_pending =
        |req_id: &str,
         detail: ToolCallDetail,
         allowed: Vec<String>,
         assessment: Option<orbit_protocol::GuardianAssessment>,
         plan: Option<orbit_protocol::PlanApprovalPayload>| {
            PendingPermissionSummary {
                agent_id: "ag_b".into(),
                agent_title: "Batch Agent".into(),
                workspace_id: "ws_b".into(),
                request_id: req_id.into(),
                title: req_id.into(),
                detail,
                allowed_decisions: allowed,
                guardian_assessment: assessment,
                plan_approval: plan,
                human_only: false,
                router_recommendation: None,
                created_at: now,
            }
        };

    let make_assessment =
        |risk: orbit_protocol::GuardianRiskLevel| orbit_protocol::GuardianAssessment {
            risk_level: risk,
            decision: orbit_protocol::GuardianDecision::RequireHuman,
            confidence: 0.95,
            classifier_tier: "deterministic".into(),
            reason: "test".into(),
            signals: vec![],
            latency_ms: 0,
        };

    {
        let mut guard = orch.pending_permissions.write().await;
        // 1. Safe Low-risk permission -> SHOULD RESOLVE
        guard.insert(
            ("ag_b".into(), "p_low".into()),
            insert_pending(
                "p_low",
                ToolCallDetail::Shell {
                    command: "cargo test".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                vec!["allow".into(), "allow_always".into(), "deny".into()],
                Some(make_assessment(orbit_protocol::GuardianRiskLevel::Low)),
                None,
            ),
        );
        // 2. Safe Medium-risk permission -> SHOULD RESOLVE
        guard.insert(
            ("ag_b".into(), "p_med".into()),
            insert_pending(
                "p_med",
                ToolCallDetail::FileEdit {
                    path: "src/lib.rs".into(),
                    unified_diff: None,
                },
                vec!["allow".into(), "deny".into()],
                Some(make_assessment(orbit_protocol::GuardianRiskLevel::Medium)),
                None,
            ),
        );
        // 3. High-risk cached assessment -> MUST SKIP
        guard.insert(
            ("ag_b".into(), "p_high".into()),
            insert_pending(
                "p_high",
                ToolCallDetail::FileEdit {
                    path: "/etc/hosts".into(),
                    unified_diff: None,
                },
                vec!["allow".into(), "deny".into()],
                Some(make_assessment(orbit_protocol::GuardianRiskLevel::High)),
                None,
            ),
        );
        // 4. Unassessed destructive command (`rm -rf /`) -> on-demand Guardian classifies Critical -> MUST SKIP
        guard.insert(
            ("ag_b".into(), "p_unassessed_crit".into()),
            insert_pending(
                "p_unassessed_crit",
                ToolCallDetail::Shell {
                    command: "rm -rf /".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                vec!["allow".into(), "deny".into()],
                None,
                None,
            ),
        );
        // 5. Human-only plan approval gate -> MUST SKIP
        guard.insert(
            ("ag_b".into(), "p_plan".into()),
            insert_pending(
                "p_plan",
                ToolCallDetail::Generic {
                    tool_name: "ExitPlanMode".into(),
                    arguments_json: "{}".into(),
                },
                vec!["allow".into(), "deny".into()],
                Some(make_assessment(orbit_protocol::GuardianRiskLevel::Low)),
                Some(orbit_protocol::PlanApprovalPayload {
                    plan_markdown: "# Plan".into(),
                    plan_title: Some("Plan".into()),
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: vec![],
                    source: Some("exit_plan_mode".into()),
                }),
            ),
        );
        // 6. Deny-only allowed_decisions -> MUST SKIP
        guard.insert(
            ("ag_b".into(), "p_deny_only".into()),
            insert_pending(
                "p_deny_only",
                ToolCallDetail::FileRead {
                    path: "README.md".into(),
                    start_line: None,
                    end_line: None,
                },
                vec!["deny".into()],
                Some(make_assessment(orbit_protocol::GuardianRiskLevel::Low)),
                None,
            ),
        );
    }

    // Batch with `allow_always` MUST be rejected!
    assert!(
        orch.resolve_permissions_batch(
            vec![("ag_b".into(), "p_low".into())],
            "allow_always".into(),
        )
        .await
        .is_err()
    );

    let batch = orch
        .resolve_permissions_batch(
            vec![
                ("ag_b".into(), "p_low".into()),
                ("ag_b".into(), "p_med".into()),
                ("ag_b".into(), "p_high".into()),
                ("ag_b".into(), "p_unassessed_crit".into()),
                ("ag_b".into(), "p_plan".into()),
                ("ag_b".into(), "p_deny_only".into()),
            ],
            "allow".into(),
        )
        .await
        .expect("batch resolve");

    assert_eq!(batch.resolved_count, 2);
    assert_eq!(batch.skipped_count, 4);

    let reason_for = |id: &str| {
        batch
            .skipped_reasons
            .iter()
            .find(|r| r.permission_request_id == id)
            .map(|r| r.reason.as_str())
    };
    assert_eq!(reason_for("p_high"), Some("high_or_critical_risk"));
    assert_eq!(
        reason_for("p_unassessed_crit"),
        Some("high_or_critical_risk")
    );
    assert_eq!(
        reason_for("p_plan"),
        Some("plan_approval_requires_individual_review")
    );
    assert_eq!(
        reason_for("p_deny_only"),
        Some("allow_decision_not_permitted")
    );

    // Verify exact 2 driver commands were dispatched (`p_low`, `p_med`)
    let mut resolved_ids = Vec::new();
    while let Ok(cmd) = cmd_rx.try_recv() {
        if let DriverCommand::ResolvePermission {
            request_id,
            decision,
            ..
        } = cmd
        {
            assert_eq!(decision, "allow");
            resolved_ids.push(request_id);
        }
    }
    assert_eq!(resolved_ids, vec!["p_low", "p_med"]);

    // Remaining pending items MUST be exactly the 4 skipped items
    assert_eq!(orch.list_pending_permissions(Some("ag_b")).await.len(), 4);

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn resolve_permissions_batch_audit_hardening_guardian_policy_atomic_claim_and_fail_closed() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit-perm-batch-audit-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo dir");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open db"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_audit".into(),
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
    let ws_cwd = ws_dir.to_string_lossy().to_string();
    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_a".into(),
            title: "Audit Repo".into(),
            cwd: ws_cwd.clone(),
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
                agent_id: "ag_a".into(),
                workspace_id: "ws_a".into(),
                cwd: ws_cwd.clone(),
                title: "Audit Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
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

    let (cmd_tx, mut cmd_rx) = mpsc::channel(16);
    let agent_gen = orch.bump_generation("ag_a").await;
    let dummy = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_a".into(),
        LiveAgentEntry {
            generation: agent_gen,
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

    // Live ghost session that is NOT in SQLite (simulates missing agent scope -> Finding 9)
    let (ghost_tx, mut ghost_rx) = mpsc::channel(16);
    let ghost_gen = orch.bump_generation("ag_ghost").await;
    let dummy_ghost = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_ghost".into(),
        LiveAgentEntry {
            generation: ghost_gen,
            cmd_tx: ghost_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_ghost.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let make_pending =
        |agent_id: &str,
         req_id: &str,
         cmd: &str,
         assessment: Option<orbit_protocol::GuardianAssessment>| {
            PendingPermissionSummary {
                agent_id: agent_id.into(),
                agent_title: agent_id.into(),
                workspace_id: "ws_a".into(),
                request_id: req_id.into(),
                title: format!("Run {cmd}"),
                detail: ToolCallDetail::Shell {
                    command: cmd.into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: assessment,
                plan_approval: None,
                human_only: false,
                router_recommendation: None,
                created_at: now,
            }
        };

    let low_assessment = orbit_protocol::GuardianAssessment {
        risk_level: orbit_protocol::GuardianRiskLevel::Low,
        decision: orbit_protocol::GuardianDecision::RequireHuman,
        confidence: 0.95,
        classifier_tier: "deterministic".into(),
        reason: "safe test".into(),
        signals: vec![],
        latency_ms: 0,
    };
    let disabled_medium_assessment = orbit_protocol::GuardianAssessment {
        risk_level: orbit_protocol::GuardianRiskLevel::Medium,
        decision: orbit_protocol::GuardianDecision::RequireHuman,
        confidence: 0.0,
        classifier_tier: "disabled".into(),
        reason: "Guardian disabled".into(),
        signals: vec!["guardian_disabled".into()],
        latency_ms: 0,
    };

    // 1. Finding 8: Disabled host Guardian MUST skip ALL allow items with `guardian_disabled`.
    let mut disabled_cfg = orch.guardian.get_config().await;
    disabled_cfg.enabled = false;
    orch.guardian
        .update_config(disabled_cfg)
        .await
        .expect("disable guardian");

    {
        let mut guard = orch.pending_permissions.write().await;
        guard.insert(
            ("ag_a".into(), "p_disabled_low".into()),
            make_pending(
                "ag_a",
                "p_disabled_low",
                "cargo test",
                Some(low_assessment.clone()),
            ),
        );
        guard.insert(
            ("ag_a".into(), "p_disabled_med".into()),
            make_pending(
                "ag_a",
                "p_disabled_med",
                "echo hi",
                Some(disabled_medium_assessment.clone()),
            ),
        );
    }

    let res_disabled = orch
        .resolve_permissions_batch(
            vec![
                ("ag_a".into(), "p_disabled_low".into()),
                ("ag_a".into(), "p_disabled_med".into()),
            ],
            "allow".into(),
        )
        .await
        .expect("batch when guardian disabled");
    assert_eq!(res_disabled.resolved_count, 0);
    assert_eq!(res_disabled.skipped_count, 2);
    assert!(
        res_disabled
            .skipped_reasons
            .iter()
            .all(|r| r.reason == "guardian_disabled")
    );
    assert!(cmd_rx.try_recv().is_err());

    // 2. Finding 8: Re-enable Guardian with host `blocked_command_patterns` -> MUST block
    //    `cargo test` AND reject a cached `guardian_disabled` Medium assessment!
    let mut policy_cfg = orch.guardian.get_config().await;
    policy_cfg.enabled = true;
    policy_cfg.blocked_command_patterns = vec!["cargo test".into()];
    orch.guardian
        .update_config(policy_cfg)
        .await
        .expect("update policy");

    {
        let mut guard = orch.pending_permissions.write().await;
        guard.insert(
            ("ag_a".into(), "p_uncached_blocked".into()),
            make_pending("ag_a", "p_uncached_blocked", "cargo test --lib", None),
        );
        guard.insert(
            ("ag_ghost".into(), "p_ghost".into()),
            make_pending("ag_ghost", "p_ghost", "ls", Some(low_assessment.clone())),
        );
    }

    let res_policy = orch
        .resolve_permissions_batch(
            vec![
                ("ag_a".into(), "p_disabled_low".into()),
                ("ag_a".into(), "p_disabled_med".into()),
                ("ag_a".into(), "p_uncached_blocked".into()),
                ("ag_ghost".into(), "p_ghost".into()),
            ],
            "allow".into(),
        )
        .await
        .expect("batch under host policy");
    assert_eq!(res_policy.resolved_count, 0);
    assert_eq!(res_policy.skipped_count, 4);
    let reason_for = |id: &str| {
        res_policy
            .skipped_reasons
            .iter()
            .find(|r| r.permission_request_id == id)
            .map(|r| r.reason.as_str())
    };
    assert_eq!(reason_for("p_disabled_low"), Some("high_or_critical_risk"));
    assert_eq!(reason_for("p_disabled_med"), Some("guardian_disabled"));
    assert_eq!(
        reason_for("p_uncached_blocked"),
        Some("high_or_critical_risk")
    );
    // Finding 9: missing agent scope fails closed even with cached Low assessment
    assert_eq!(reason_for("p_ghost"), Some("agent_scope_unavailable"));
    assert!(cmd_rx.try_recv().is_err());
    assert!(ghost_rx.try_recv().is_err());

    // 3. Finding 7: Concurrent batch calls on the SAME safe item MUST resolve at most ONCE!
    let mut clean_cfg = orch.guardian.get_config().await;
    clean_cfg.enabled = true;
    clean_cfg.blocked_command_patterns.clear();
    orch.guardian
        .update_config(clean_cfg)
        .await
        .expect("clean config");

    orch.pending_permissions.write().await.insert(
        ("ag_a".into(), "p_race".into()),
        make_pending("ag_a", "p_race", "ls -la", Some(low_assessment.clone())),
    );
    let (r1, r2) = tokio::join!(
        orch.resolve_permissions_batch(vec![("ag_a".into(), "p_race".into())], "allow".into(),),
        orch.resolve_permissions_batch(vec![("ag_a".into(), "p_race".into())], "allow".into(),),
    );
    let r1 = r1.expect("race 1");
    let r2 = r2.expect("race 2");
    assert_eq!(
        r1.resolved_count + r2.resolved_count,
        1,
        "concurrent batch callers must claim and resolve item at most once"
    );
    assert_eq!(r1.skipped_count + r2.skipped_count, 1);
    let mut dispatched = 0usize;
    while cmd_rx.try_recv().is_ok() {
        dispatched += 1;
    }
    assert_eq!(dispatched, 1, "driver must receive exactly one command");

    // 4. Finding 9 (ingress): Unknown agent scope on DriverEvent::PermissionRequest MUST NOT
    //    auto-allow even when Guardian auto_approve_max_risk == Low!
    let mut auto_cfg = orch.guardian.get_config().await;
    auto_cfg.enabled = true;
    auto_cfg.auto_approve_max_risk = orbit_protocol::GuardianRiskLevel::Low;
    orch.guardian
        .update_config(auto_cfg)
        .await
        .expect("auto config");

    orch.ingest_driver_event(
        "ag_ghost",
        ghost_gen,
        DriverEvent::PermissionRequest {
            request_id: "p_ghost_ingress".into(),
            title: "Read README".into(),
            detail: ToolCallDetail::FileRead {
                path: "README.md".into(),
                start_line: None,
                end_line: None,
            },
            allowed_decisions: vec!["allow".into(), "deny".into()],
            plan_approval: None,
        },
    )
    .await;
    assert!(
        ghost_rx.try_recv().is_err(),
        "missing agent scope on ingress must fail-closed and never auto-allow"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn interrupt_initializing_agent_bumps_generation_and_settles_to_idle() {
    let home_dir =
        std::env::temp_dir().join(format!("orbit-init-cancel-{}", Uuid::new_v4().simple()));
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo dir");

    let store = Arc::new(OrbitStore::open_in_memory().expect("open db"));
    let orch = AgentOrchestrator::new(
        home_dir.clone(),
        "host_init_cancel".into(),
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
            workspace_id: "ws_init".into(),
            title: "Init Cancel Repo".into(),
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
                agent_id: "ag_init".into(),
                workspace_id: "ws_init".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Init Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Initializing,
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
            },
            None,
        )
        .expect("upsert agent");

    let launch_gen = orch.bump_generation("ag_init").await;
    orch.keep_awake
        .notify_agent_status("ag_init", &AgentStatus::Initializing);
    let mut bcast_rx = orch.broadcast_tx.subscribe();

    orch.interrupt_agent("ag_init")
        .await
        .expect("interrupt initializing agent");

    assert!(
        orch.current_generation("ag_init").await > launch_gen,
        "interrupting Initializing agent must bump generation to fence off stale startup"
    );
    let settled = store.get_agent("ag_init").expect("get").expect("present");
    assert_eq!(settled.status, AgentStatus::Idle);

    let mut saw_status_tl = false;
    let mut saw_agent_upd = false;
    while let Ok(msg) = bcast_rx.try_recv() {
        match msg {
            DaemonBroadcast::TimelineLive(ev)
                if ev.agent_id == "ag_init"
                    && matches!(
                        ev.payload,
                        TimelinePayload::StatusChanged {
                            status: AgentStatus::Idle
                        }
                    ) =>
            {
                saw_status_tl = true;
            }
            DaemonBroadcast::AgentUpdated(ag)
                if ag.agent_id == "ag_init" && ag.status == AgentStatus::Idle =>
            {
                saw_agent_upd = true;
            }
            _ => {}
        }
    }
    assert!(saw_status_tl, "expected StatusChanged(Idle) broadcast");
    assert!(saw_agent_upd, "expected AgentUpdated(Idle) broadcast");

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn session_initialized_broadcasts_agent_updated_only_when_model_changes() {
    let (home_dir, store, orch) = test_orchestrator("sess_init_bcast").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_sess_init".into(),
            title: "Session Init Repo".into(),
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

    let mk_ag = |agent_id: &str, provider: ProviderKind, model: Option<&str>| AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: "ws_sess_init".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
        title: "Session Init Agent".into(),
        provider,
        model: model.map(ToOwned::to_owned),
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Initializing,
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
        .upsert_agent(
            &mk_ag(
                "ag_orch_init",
                ProviderKind::Antigravity,
                Some("gemini-pro-orchestrator-neon"),
            ),
            None,
        )
        .expect("upsert agy agent");
    store
        .upsert_agent(&mk_ag("ag_codex_backfill", ProviderKind::Codex, None), None)
        .expect("upsert codex agent");

    let gen_agy = orch.bump_generation("ag_orch_init").await;
    let gen_codex = orch.bump_generation("ag_codex_backfill").await;
    let mut bcast_rx = orch.broadcast_tx.subscribe();

    // Empty or unchanged SessionInitialized model must not overwrite or emit AgentUpdated.
    orch.ingest_driver_event(
        "ag_orch_init",
        gen_agy,
        DriverEvent::SessionInitialized {
            persistence_ref: "traj_orch_1".into(),
            model: Some("   ".into()),
        },
    )
    .await;
    orch.ingest_driver_event(
        "ag_orch_init",
        gen_agy,
        DriverEvent::SessionInitialized {
            persistence_ref: "traj_orch_1".into(),
            model: Some("gemini-pro-orchestrator-neon".into()),
        },
    )
    .await;
    assert!(
        matches!(
            bcast_rx.try_recv(),
            Err(broadcast::error::TryRecvError::Empty)
        ),
        "unchanged or blank SessionInitialized model should not broadcast AgentUpdated"
    );
    assert_eq!(
        store
            .get_agent("ag_orch_init")
            .expect("get")
            .expect("present")
            .model
            .as_deref(),
        Some("gemini-pro-orchestrator-neon")
    );

    // First-time default model discovery must update SQLite and broadcast AgentUpdated.
    orch.ingest_driver_event(
        "ag_codex_backfill",
        gen_codex,
        DriverEvent::SessionInitialized {
            persistence_ref: "thr_codex_1".into(),
            model: Some("gpt-6.2-sol".into()),
        },
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_codex_backfill")
            .expect("get")
            .expect("present")
            .model
            .as_deref(),
        Some("gpt-6.2-sol")
    );
    let msg = bcast_rx
        .try_recv()
        .expect("expected AgentUpdated broadcast when model backfilled");
    assert!(matches!(
        msg,
        DaemonBroadcast::AgentUpdated(ref ag)
            if ag.agent_id == "ag_codex_backfill"
                && ag.model.as_deref() == Some("gpt-6.2-sol")
    ));

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn set_agent_model_clamps_incompatible_effort_against_catalog() {
    let (home_dir, store, orch) = test_orchestrator("clamp_effort").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("create repo");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_clamp".into(),
            title: "Clamp Repo".into(),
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

    let mk_ag = |agent_id: &str, provider: ProviderKind, model: &str, effort: ReasoningEffort| {
        AgentSummary {
            agent_id: agent_id.into(),
            workspace_id: "ws_clamp".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            title: "Clamp Agent".into(),
            provider,
            model: Some(model.into()),
            effort: Some(effort),
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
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
        }
    };

    store
        .upsert_agent(
            &mk_ag(
                "ag_agy_clamp",
                ProviderKind::Antigravity,
                "gemini-4-neon",
                ReasoningEffort::Xhigh,
            ),
            None,
        )
        .expect("upsert agy");
    store
        .upsert_agent(
            &mk_ag(
                "ag_codex_clamp",
                ProviderKind::Codex,
                "gpt-6.2-sol",
                ReasoningEffort::Ultra,
            ),
            None,
        )
        .expect("upsert codex");

    let (agy_tx, mut agy_rx) = mpsc::channel(8);
    let done1 = Arc::new(tokio::sync::Notify::new());
    done1.notify_one();
    let dummy1 = tokio::spawn(std::future::pending::<()>());
    orch.live_agents.write().await.insert(
        "ag_agy_clamp".into(),
        LiveAgentEntry {
            generation: 1,
            cmd_tx: agy_tx,
            evt_tx: None,
            done_notify: done1,
            ingest_abort: dummy1.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    let (codex_tx, mut codex_rx) = mpsc::channel(8);
    let done2 = Arc::new(tokio::sync::Notify::new());
    done2.notify_one();
    let dummy2 = tokio::spawn(std::future::pending::<()>());
    orch.live_agents.write().await.insert(
        "ag_codex_clamp".into(),
        LiveAgentEntry {
            generation: 1,
            cmd_tx: codex_tx,
            evt_tx: None,
            done_notify: done2,
            ingest_abort: dummy2.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // Switching from Gemini 4 Neon (Xhigh) -> Gemini 4 Carbon (max High, default Medium) clamps to Medium.
    orch.set_agent_model("ag_agy_clamp", Some("gemini-4-carbon".into()))
        .await
        .expect("set_agent_model carbon");
    let saved_carbon = store.get_agent("ag_agy_clamp").expect("get").expect("some");
    assert_eq!(saved_carbon.model.as_deref(), Some("gemini-4-carbon"));
    assert_eq!(saved_carbon.effort, Some(ReasoningEffort::Medium));
    assert!(matches!(
        agy_rx.try_recv().expect("driver SetConfig carbon"),
        DriverCommand::SetConfig {
            model: Some(ref m),
            effort: Some(ReasoningEffort::Medium),
            ..
        } if m == "gemini-4-carbon"
    ));

    // Switching to Orchestrator (Neon) clears effort to None.
    orch.set_agent_model("ag_agy_clamp", Some("gemini-pro-orchestrator-neon".into()))
        .await
        .expect("set_agent_model orchestrator neon");
    let saved_orch = store.get_agent("ag_agy_clamp").expect("get").expect("some");
    assert_eq!(
        saved_orch.model.as_deref(),
        Some("gemini-pro-orchestrator-neon")
    );
    assert_eq!(saved_orch.effort, None);
    assert!(matches!(
        agy_rx.try_recv().expect("driver SetConfig orch"),
        DriverCommand::SetConfig {
            model: Some(ref m),
            effort: None,
            ..
        } if m == "gemini-pro-orchestrator-neon"
    ));

    // Populate deterministic Codex catalog so unit tests remain isolated from host `~/.codex/config.toml`.
    *orch.provider_catalogs.write().await = Some(vec![ProviderModelCatalog {
        provider: ProviderKind::Codex,
        configured_default_model: Some("gpt-6.2-sol".into()),
        configured_default_effort: Some(ReasoningEffort::Medium),
        models: vec![orbit_protocol::ProviderModelSpec {
            id: "gpt-6-luna".into(),
            label: "GPT 6 Luna".into(),
            description: "Fast Codex model without Ultra".into(),
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            thinking_options: [
                ReasoningEffort::Low,
                ReasoningEffort::Medium,
                ReasoningEffort::High,
                ReasoningEffort::Xhigh,
                ReasoningEffort::Max,
            ]
            .into_iter()
            .map(|eff| orbit_protocol::ThinkingOptionSpec {
                effort: eff,
                label: eff.display_label().to_string(),
                description: None,
                is_default: eff == ReasoningEffort::Medium,
            })
            .collect(),
            supports_fast_mode: true,
        }],
    }]);

    // Switching Codex from gpt-6.2-sol (Ultra) -> gpt-6-luna (no Ultra) via update_agent clamps effort.
    let updated_luna = orch
        .update_agent(
            "ag_codex_clamp",
            None,
            Some("gpt-6-luna".into()),
            None,
            None,
            None,
            None,
            None,
            None,
        )
        .await
        .expect("update_agent luna");
    assert_eq!(updated_luna.model.as_deref(), Some("gpt-6-luna"));
    assert_eq!(updated_luna.effort, Some(ReasoningEffort::Medium));
    assert!(matches!(
        codex_rx.try_recv().expect("driver SetConfig luna"),
        DriverCommand::SetConfig {
            model: Some(ref m),
            effort: Some(ReasoningEffort::Medium),
            ..
        } if m == "gpt-6-luna"
    ));

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn pending_questions_gate_enqueue_flush_error_cleanup_and_active_wakeup_blocking_tid() {
    let (home_dir, store, orch) = test_orchestrator("human_gates_q").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_q".into(),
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
                agent_id: "ag_q".into(),
                workspace_id: "ws_q".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Question Gate Agent".into(),
                provider: ProviderKind::Codex,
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

    let (cmd_tx, mut cmd_rx, _mock_q) = spawn_acking_mock_driver(16);
    let agent_gen = orch.bump_generation("ag_q").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_q".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    // 1. Pending question alone (even if status is Idle) MUST be recognized by
    //    `has_pending_human_gates`, hold `enqueue_user_prompt`, and trigger Interrupt on flush!
    orch.ingest_driver_event(
        "ag_q",
        agent_gen,
        DriverEvent::QuestionRequest {
            request_id: "q_gate_1".into(),
            questions: vec![orbit_protocol::QuestionItem {
                id: "q1".into(),
                header: None,
                question: "Proceed?".into(),
                options: vec!["yes".into()],
                is_multi_select: false,
            }],
        },
    )
    .await;
    assert!(orch.has_pending_questions("ag_q").await);
    assert!(orch.has_pending_human_gates("ag_q").await);

    orch.enqueue_user_prompt(
        "ag_q",
        "Wait behind question".into(),
        None,
        Vec::new(),
        Some("q_behind_question".into()),
    )
    .await
    .expect("enqueue behind question");
    assert!(
        cmd_rx.try_recv().is_err(),
        "enqueue_user_prompt must NOT dispatch while pending question is open"
    );
    assert!(
        store
            .peek_queued_prompt("ag_q", "q_behind_question")
            .expect("peek")
            .is_some()
    );

    orch.flush_queued_user_prompt_now("ag_q", "q_behind_question")
        .await
        .expect("flush behind question");
    assert!(
        !orch.has_pending_human_gates("ag_q").await,
        "flush must cancel pending question gate"
    );
    match cmd_rx.try_recv().expect("driver cmd") {
        DriverCommand::SendPrompt { behavior, .. } => {
            assert_eq!(behavior, ActiveTurnBehavior::Interrupt);
        }
        other => panic!("expected SendPrompt(Interrupt), got {other:?}"),
    }

    // 2. AgentStatus::Error MUST clear stale pending permissions/questions so subsequent
    //    prompts are never stranded!
    orch.ingest_driver_event(
        "ag_q",
        agent_gen,
        DriverEvent::QuestionRequest {
            request_id: "q_gate_err".into(),
            questions: vec![orbit_protocol::QuestionItem {
                id: "q2".into(),
                header: None,
                question: "Erroring?".into(),
                options: vec![],
                is_multi_select: false,
            }],
        },
    )
    .await;
    assert!(orch.has_pending_human_gates("ag_q").await);
    orch.ingest_driver_event(
        "ag_q",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Error {
            message: "boom".into(),
            recoverable: true,
        }),
    )
    .await;
    assert!(
        !orch.has_pending_human_gates("ag_q").await,
        "AgentStatus::Error must clear stale pending permissions/questions"
    );
    orch.enqueue_user_prompt("ag_q", "Recover after error".into(), None, Vec::new(), None)
        .await
        .expect("enqueue after error dispatches directly");
    match cmd_rx.try_recv().expect("dispatched after error") {
        DriverCommand::SendPrompt {
            prompt, behavior, ..
        } => {
            assert_eq!(behavior, ActiveTurnBehavior::Steer);
            assert!(prompt.contains("Recover after error"));
        }
        other => panic!("expected direct SendPrompt(Steer), got {other:?}"),
    }

    // 3. dispatch_coalesced_batch must set blocking_turn_id for active foreground
    //    AutonomousWakeup, and leave it None for passive `waiting:*`.
    orch.ingest_driver_event(
        "ag_q",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::AutonomousWakeup {
            turn_id: "wakeup_live_42".into(),
            source: "background_task".into(),
        }),
    )
    .await;
    orch.dispatch_coalesced_batch(crate::messaging::CoalescedDispatchBatch {
        recipient_id: "ag_q".into(),
        entries: vec![crate::messaging::QueuedAgentMessage {
            recipient_id: "ag_q".into(),
            message_id: "msg_wake_blk".into(),
            source: crate::messaging::AgentPromptSource {
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("peer_1".into()),
                source_host_id: None,
                source_title: Some("Peer".into()),
                event: None,
                permission_context: None,
            },
            body: "hello during wakeup".into(),
            active_turn_behavior: ActiveTurnBehavior::Queue,
            session_mode: None,
            unarchive: false,
        }],
        wire_prompt: "hello during wakeup".into(),
        active_turn_behavior: ActiveTurnBehavior::Queue,
        session_mode: None,
        unarchive: false,
    })
    .await
    .expect("dispatch batch");
    let events = store.fetch_recent_timeline("ag_q", 20).expect("timeline");
    assert!(
        events.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::AgentMessage {
                message_id,
                blocking_turn_id,
                ..
            } if message_id == "msg_wake_blk"
                && blocking_turn_id.as_deref() == Some("wakeup_live_42")
        )),
        "dispatch_coalesced_batch must populate blocking_turn_id for active foreground AutonomousWakeup: {events:?}"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn auto_drain_runs_pre_prompt_hook_and_requeues_front_on_transient_dispatch_failure() {
    let (home_dir, store, orch) = test_orchestrator("auto_drain_safe").await;
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let now = Utc::now();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_ad".into(),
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
                agent_id: "ag_ad".into(),
                workspace_id: "ws_ad".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Auto Drain Agent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: AgentStatus::Running {
                    turn_id: "t_run".into(),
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
            },
            None,
        )
        .expect("upsert agent");

    // Register a live agent whose receiver drops the incoming `SendPrompt` without
    // acknowledging receipt so dispatch fails transiently AFTER `get_or_resume_driver` returns
    // the cached `cmd_tx` (without triggering R12-02 closed-handle respawn)!
    let (cmd_tx, mut cmd_rx) = mpsc::channel(4);
    let drop_on_recv = tokio::spawn(async move {
        let _ = cmd_rx.recv().await;
    });
    let agent_gen = orch.bump_generation("ag_ad").await;
    let dummy_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_ad".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );

    store
        .enqueue_agent_prompt("ag_ad", "q_first", "First queued", "First queued", &[])
        .expect("enq 1");
    store
        .enqueue_agent_prompt("ag_ad", "q_second", "Second queued", "Second queued", &[])
        .expect("enq 2");

    // Transition Running -> Idle triggers auto-drain; dispatch fails because receiver closed,
    // so `q_first` MUST be re-queued at the FRONT (ahead of `q_second`) rather than dropped!
    orch.ingest_driver_event(
        "ag_ad",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    let _ = tokio::time::timeout(Duration::from_secs(2), drop_on_recv).await;
    tokio::time::sleep(Duration::from_millis(120)).await;
    let ag = store.get_agent("ag_ad").expect("get").expect("agent");
    let q_ids: Vec<&str> = ag
        .queued_prompts
        .iter()
        .map(|q| q.queue_id.as_str())
        .collect();
    assert_eq!(
        q_ids,
        vec!["q_first", "q_second"],
        "transient dispatch failure during auto-drain MUST re-queue q_first at the front"
    );

    // Now attach a live receiver AND install a blocking PrePromptSubmit hook -> auto-drain
    // must keep q_first intact and record a warning notice instead of dispatching it!
    let (live_tx, mut live_rx) = mpsc::channel(4);
    orch.live_agents.write().await.insert(
        "ag_ad".into(),
        LiveAgentEntry {
            generation: agent_gen,
            cmd_tx: live_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: dummy_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_block_auto_drain".into(),
                name: "Block auto drain".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PrePromptSubmit,
                matcher: None,
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "echo blocked-auto-drain >&2; exit 2".into()],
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
    orch.ingest_driver_event(
        "ag_ad",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t_run_2".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_ad",
        agent_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(
        live_rx.try_recv().is_err(),
        "blocked PrePromptSubmit hook must prevent auto-drain dispatch"
    );
    let ag_after = store.get_agent("ag_ad").expect("get").expect("agent");
    assert_eq!(
        ag_after.queued_prompts.first().map(|q| q.queue_id.as_str()),
        Some("q_first"),
        "blocked PrePromptSubmit hook must preserve queued prompt in SQLite"
    );
    let tl = store.fetch_recent_timeline("ag_ad", 20).expect("timeline");
    assert!(
        tl.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::Notice { level, message }
                if level == "warning" && message.contains("Queued prompt paused:")
        )),
        "blocked auto-drain must record a warning Notice: {tl:?}"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn kill_question_interrupt_and_status_transitions_clear_permission_attention() {
    let (home_dir, store, orch) = test_orchestrator("perm_attn_cleanup").await;
    let now = Utc::now();
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let cwd = work_dir.to_string_lossy().to_string();

    store
        .upsert_workspace(&WorkspaceSummary {
            workspace_id: "ws_perm".into(),
            title: "perm".into(),
            cwd: cwd.clone(),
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

    let make_agent = |id: &str| AgentSummary {
        agent_id: id.into(),
        workspace_id: "ws_perm".into(),
        cwd: cwd.clone(),
        title: format!("Agent {id}"),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::FullAccess,
        status: AgentStatus::Idle,
        parent_agent_id: Some("ag_parent".into()),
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
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        task_summary: None,
        cluster_suggestion: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        queued_prompts: Vec::new(),
    };

    let mut bcast_rx = orch.broadcast_tx.subscribe();

    // 1. kill_agent must cancel open pending gates in timeline, set Closed, clear attention,
    //    and broadcast AgentUpdated(Closed, None).
    store
        .upsert_agent(&make_agent("ag_kill"), None)
        .expect("upsert ag_kill");
    let (kill_tx, _kill_rx) = mpsc::channel(16);
    let kill_gen = orch.bump_generation("ag_kill").await;
    let kill_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_kill".into(),
        LiveAgentEntry {
            generation: kill_gen,
            cmd_tx: kill_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: kill_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.ingest_driver_event(
        "ag_kill",
        kill_gen,
        DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
            turn_id: "t1".into(),
            request_id: "clq_1".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_kill",
        kill_gen,
        DriverEvent::QuestionRequest {
            request_id: "clq_1".into(),
            questions: vec![orbit_protocol::QuestionItem {
                id: "q1".into(),
                header: None,
                question: "Pick one".into(),
                options: vec!["A".into()],
                is_multi_select: false,
            }],
        },
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_kill")
            .expect("get")
            .expect("ag")
            .attention,
        AttentionState::Permission
    );
    assert!(orch.has_pending_human_gates("ag_kill").await);
    while bcast_rx.try_recv().is_ok() {}

    orch.kill_agent("ag_kill").await.expect("kill_agent");

    let killed = store.get_agent("ag_kill").expect("get").expect("ag");
    assert_eq!(killed.status, AgentStatus::Closed);
    assert_eq!(killed.attention, AttentionState::None);
    assert!(!orch.has_pending_human_gates("ag_kill").await);
    let tl_kill = store.fetch_recent_timeline("ag_kill", 20).expect("tl");
    assert!(
        tl_kill.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::QuestionResolved { request_id, answers }
                if request_id == "clq_1" && answers.is_empty()
        )),
        "kill_agent must resolve open pending questions in timeline"
    );
    let mut saw_closed_clean = false;
    while let Ok(ev) = bcast_rx.try_recv() {
        if let DaemonBroadcast::AgentUpdated(ag) = ev
            && ag.agent_id == "ag_kill"
            && ag.status == AgentStatus::Closed
            && ag.attention == AttentionState::None
        {
            saw_closed_clean = true;
        }
    }
    assert!(
        saw_closed_clean,
        "kill_agent must broadcast AgentUpdated with Closed status and None attention"
    );

    // 2. answer_question clears AttentionState::Permission and broadcasts AgentUpdated once
    //    no human gates remain.
    store
        .upsert_agent(&make_agent("ag_ans"), None)
        .expect("upsert ag_ans");
    let (ans_tx, mut ans_rx) = mpsc::channel(16);
    let ans_gen = orch.bump_generation("ag_ans").await;
    let ans_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_ans".into(),
        LiveAgentEntry {
            generation: ans_gen,
            cmd_tx: ans_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: ans_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.ingest_driver_event(
        "ag_ans",
        ans_gen,
        DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
            turn_id: "t2".into(),
            request_id: "clq_2".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_ans",
        ans_gen,
        DriverEvent::QuestionRequest {
            request_id: "clq_2".into(),
            questions: vec![orbit_protocol::QuestionItem {
                id: "q1".into(),
                header: None,
                question: "Confirm?".into(),
                options: vec!["Yes".into()],
                is_multi_select: false,
            }],
        },
    )
    .await;
    while bcast_rx.try_recv().is_ok() {}
    orch.answer_question("ag_ans", "clq_2".into(), vec![vec!["Yes".into()]])
        .await
        .expect("answer_question");
    assert!(matches!(
        ans_rx.try_recv().expect("driver cmd"),
        DriverCommand::AnswerQuestion { request_id, .. } if request_id == "clq_2"
    ));
    assert_eq!(
        store
            .get_agent("ag_ans")
            .expect("get")
            .expect("ag")
            .attention,
        AttentionState::None
    );
    let mut saw_ans_clear = false;
    while let Ok(ev) = bcast_rx.try_recv() {
        if let DaemonBroadcast::AgentUpdated(ag) = ev
            && ag.agent_id == "ag_ans"
            && ag.attention == AttentionState::None
        {
            saw_ans_clear = true;
        }
    }
    assert!(
        saw_ans_clear,
        "answer_question must broadcast AgentUpdated when Permission attention clears"
    );

    // 3. dispatch_coalesced_batch(Interrupt), StatusChanged(Running/Idle), and DriverEvent::Exited
    //    must all clear stale AttentionState::Permission; close_idle_runtime preserves Finished
    //    while still clearing Permission.
    store
        .upsert_agent(&make_agent("ag_int"), None)
        .expect("upsert ag_int");
    let (int_tx, mut int_rx) = mpsc::channel(16);
    let int_gen = orch.bump_generation("ag_int").await;
    let int_task = tokio::spawn(async {});
    orch.live_agents.write().await.insert(
        "ag_int".into(),
        LiveAgentEntry {
            generation: int_gen,
            cmd_tx: int_tx,
            evt_tx: None,
            done_notify: Arc::new(tokio::sync::Notify::new()),
            ingest_abort: int_task.abort_handle(),
            shim_generation_id: String::new(),
            persisted_shim_seq: Arc::new(AtomicU64::new(0)),
            deferred_shim_seq: Arc::new(AtomicU64::new(0)),
            persist_error_latched: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            control_settlement_fence: Arc::new(ControlSettlementFence::new()),
            ingest_progress: Arc::new(AtomicU64::new(0)),
        },
    );
    orch.ingest_driver_event(
        "ag_int",
        int_gen,
        DriverEvent::StatusChanged(AgentStatus::AwaitingPermission {
            turn_id: "t3".into(),
            request_id: "clq_3".into(),
        }),
    )
    .await;
    orch.ingest_driver_event(
        "ag_int",
        int_gen,
        DriverEvent::QuestionRequest {
            request_id: "clq_3".into(),
            questions: vec![],
        },
    )
    .await;
    orch.dispatch_coalesced_batch(crate::messaging::CoalescedDispatchBatch {
        recipient_id: "ag_int".into(),
        wire_prompt: "Resume now".into(),
        entries: vec![crate::messaging::QueuedAgentMessage {
            recipient_id: "ag_int".into(),
            message_id: "am_int_1".into(),
            source: crate::messaging::AgentPromptSource {
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_parent".into()),
                source_host_id: Some("host_local".into()),
                source_title: Some("Parent".into()),
                event: None,
                permission_context: None,
            },
            body: "Resume now".into(),
            active_turn_behavior: ActiveTurnBehavior::Interrupt,
            session_mode: None,
            unarchive: false,
        }],
        active_turn_behavior: ActiveTurnBehavior::Interrupt,
        session_mode: None,
        unarchive: false,
    })
    .await
    .expect("dispatch interrupt batch");
    assert!(matches!(
        int_rx.try_recv().expect("driver cmd"),
        DriverCommand::SendPrompt {
            behavior: ActiveTurnBehavior::Interrupt,
            ..
        }
    ));
    assert!(!orch.has_pending_human_gates("ag_int").await);
    assert_eq!(
        store
            .get_agent("ag_int")
            .expect("get")
            .expect("ag")
            .attention,
        AttentionState::None
    );

    // Simulate stale Permission attention remaining before Running / Idle / Exited transitions.
    store
        .set_agent_attention("ag_int", AttentionState::Permission)
        .expect("seed stale perm");
    orch.ingest_driver_event(
        "ag_int",
        int_gen,
        DriverEvent::StatusChanged(AgentStatus::Running {
            turn_id: "t4".into(),
        }),
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_int")
            .expect("get")
            .expect("ag")
            .attention,
        AttentionState::None,
        "StatusChanged(Running) must clear stale Permission attention when no human gates exist"
    );

    store
        .update_agent_status(
            "ag_int",
            &AgentStatus::AwaitingPermission {
                turn_id: "t4".into(),
                request_id: "stale_req".into(),
            },
        )
        .expect("seed awaiting");
    store
        .set_agent_attention("ag_int", AttentionState::Permission)
        .expect("seed perm");
    orch.ingest_driver_event(
        "ag_int",
        int_gen,
        DriverEvent::StatusChanged(AgentStatus::Idle),
    )
    .await;
    assert_eq!(
        store
            .get_agent("ag_int")
            .expect("get")
            .expect("ag")
            .attention,
        AttentionState::None,
        "AwaitingPermission -> Idle must clear stale Permission attention"
    );

    store
        .set_agent_attention("ag_int", AttentionState::Permission)
        .expect("seed perm");
    orch.ingest_driver_event("ag_int", int_gen, DriverEvent::Exited { code: Some(0) })
        .await;
    let exited = store.get_agent("ag_int").expect("get").expect("ag");
    assert_eq!(
        exited.status,
        AgentStatus::Idle,
        "Clean DriverEvent::Exited on an already-settled Idle agent must preserve Idle (Finished)"
    );
    assert_eq!(
        exited.attention,
        AttentionState::None,
        "DriverEvent::Exited must clear stale Permission attention"
    );

    // 3b. Active non-zero exit transitions to Error, active signal exit transitions to Closed,
    //     existing Error survives clean exit, and close_idle_runtime preserves Idle & Error.
    store
        .update_agent_status(
            "ag_int",
            &AgentStatus::Running {
                turn_id: "t_crash".into(),
            },
        )
        .expect("seed running crash");
    orch.ingest_driver_event("ag_int", int_gen, DriverEvent::Exited { code: Some(137) })
        .await;
    let crashed = store.get_agent("ag_int").expect("get").expect("ag");
    assert!(
        matches!(&crashed.status, AgentStatus::Error { message, .. } if message.contains("137")),
        "Active non-zero driver exit must become AgentStatus::Error, got {:?}",
        crashed.status
    );
    orch.ingest_driver_event("ag_int", int_gen, DriverEvent::Exited { code: Some(0) })
        .await;
    let still_err = store.get_agent("ag_int").expect("get").expect("ag");
    assert!(
        matches!(still_err.status, AgentStatus::Error { .. }),
        "Subsequent clean exit must preserve existing AgentStatus::Error, got {:?}",
        still_err.status
    );
    orch.close_idle_runtime("ag_int").await;
    assert!(
        matches!(
            store.get_agent("ag_int").expect("get").expect("ag").status,
            AgentStatus::Error { .. }
        ),
        "close_idle_runtime must preserve AgentStatus::Error"
    );
    store
        .update_agent_status("ag_int", &AgentStatus::Idle)
        .expect("seed idle");
    orch.close_idle_runtime("ag_int").await;
    assert_eq!(
        store.get_agent("ag_int").expect("get").expect("ag").status,
        AgentStatus::Idle,
        "close_idle_runtime must preserve AgentStatus::Idle (Finished)"
    );
    store
        .update_agent_status(
            "ag_int",
            &AgentStatus::Running {
                turn_id: "t_sig".into(),
            },
        )
        .expect("seed running signal");
    let sig_gen = orch.bump_generation("ag_int").await;
    orch.ingest_driver_event("ag_int", sig_gen, DriverEvent::Exited { code: None })
        .await;
    assert_eq!(
        store.get_agent("ag_int").expect("get").expect("ag").status,
        AgentStatus::Closed,
        "Active signal/clean termination mid-turn must transition to AgentStatus::Closed (Stopped)"
    );

    // 4. reattach_or_recover_agents self-heals orphaned Permission attention on dead/closed agents.
    let mut orphaned = make_agent("ag_orphan_perm");
    orphaned.status = AgentStatus::Closed;
    orphaned.attention = AttentionState::Permission;
    store.upsert_agent(&orphaned, None).expect("upsert orphan");
    let _ = orch.reattach_or_recover_agents().await;
    let healed = store.get_agent("ag_orphan_perm").expect("get").expect("ag");
    assert_eq!(healed.status, AgentStatus::Closed);
    assert_eq!(
        healed.attention,
        AttentionState::None,
        "reattach_or_recover_agents must clear orphaned Permission attention when no shim survives"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}

#[tokio::test]
async fn create_agent_with_initial_prompt_source_persists_sourced_direct_agent_message() {
    let (dir, store, orch) = test_orchestrator("initial_prompt_source").await;

    let sourced_spec = CreateAgentSpec {
        cwd: dir.to_string_lossy().to_string(),
        extra_dirs: Vec::new(),
        title: Some("Worker Task".into()),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: None,
        mode: SessionMode::AcceptEdits,
        profile_mode_resolution: ProfileModeResolution::Exact,
        initial_prompt: "Audit folding logic".into(),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree: false,
        workspace_id: None,
        parent_agent_id: Some("ag_personal_router".into()),
        parent_host_id: Some("host_main".into()),
        initial_prompt_source: Some(crate::messaging::AgentPromptSource {
            kind: orbit_protocol::AgentMessageKind::DirectMessage,
            source_agent_id: Some("ag_personal_router".into()),
            source_host_id: Some("host_main".into()),
            source_title: Some("Personal Agent".into()),
            event: Some("initial_prompt".into()),
            permission_context: None,
        }),
        initial_prompt_from_human: false,
        profile_id: None,
        background: false,
        auto_archive: false,
        base_ref: None,
        worktree_mode: WorktreeCreateMode::BranchOff,
        branch: None,
        pr_number: None,
        handle: None,
        auto_cluster: Some(false),
        acp_agent_id: None,
        mesh_scope: None,
        max_duration_secs: None,
    };
    let ag = orch
        .create_and_start_agent(sourced_spec)
        .await
        .expect("create sourced agent");
    let (events, _) = store
        .fetch_timeline_since(&ag.agent_id, 0, 20)
        .expect("timeline");
    assert!(
        events.iter().any(|ev| matches!(
            &ev.payload,
            TimelinePayload::AgentMessage {
                kind: orbit_protocol::AgentMessageKind::DirectMessage,
                source_agent_id: Some(sid),
                source_host_id: Some(shid),
                source_title: Some(title),
                event: Some(evt),
                text,
                ..
            } if sid == "ag_personal_router"
                && shid == "host_main"
                && title == "Personal Agent"
                && evt == "initial_prompt"
                && text == "Audit folding logic"
        )),
        "expected sourced DirectMessage event, got: {events:?}"
    );
    let outline = store
        .fetch_timeline_outline_prompts(&ag.agent_id)
        .expect("outline");
    assert_eq!(outline.len(), 1);
    assert_eq!(outline[0].preview, "Audit folding logic");

    let _ = std::fs::remove_dir_all(&dir);
}

/// End-to-end Round 20 regression suite over real `orbit-shim` processes, SQLite WAL, and
/// deterministic local Codex & ACP peers covering ALL 5 Round 20 blockers:
/// - R20-01: Codex cold reattach over a pauseable UDS proxy holding frame 3 (`held-answer-three`)
///   NEVER writes cursor=3 early into SQLite; disconnecting & reattaching recovers
///   `held-answer-three` cleanly and serves follow-up turn 4.
/// - R20-02: Mid-turn post-tool second segment recovery preserves confirmed `_1` and allocates
///   `_2` for BOTH short (`AAA-last`) AND long (`AAA-a-much-longer-second-answer-after-tool`)
///   second segments.
/// - R20-03: Persistent pending permissions survive cold reattach across ALL 3 cut points
///   (confirmed visible socket; confirmed renamed socket `AliveButBusy` + retryable Err +
///   restore; persisted permission with cursor lagged at 4 -> 0 duplicate UUIDs) and actually
///   deliver `reject` to real ACP RPC `perm20`.
/// - R20-04: Historical turn A missing-tool replay suspends live turn B (`BBB-prefix`) instead
///   of finalizing it so live `BBB-middle` updates `streaming=true` before `end_turn`.
/// - R20-05: Ring-evicted (270 non-text frames, cursor=272, ring 18..=273) pre-R18 legacy
///   unsequenced SQLite & JSONL open segments reconstruct exact `AAA-prefixAAA-final` without
///   double concatenation while `R19-03` ring-evicted repeated text preserves
///   `AAA-prefixAAA-prefixAAA-final`.
#[cfg(unix)]
#[tokio::test]
async fn r20_01_through_r20_05_codex_held_frame_post_tool_segments_persistent_perms_live_b_and_ring_evicted_legacy()
 {
    use orbit_protocol::{AcpAgentSource, AcpAgentSpec};
    use orbit_shim::{ShimClient, ShimFrame, ShimMode, ShimSpawnSpec, run_shim};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};
    use tokio::sync::Notify;

    let home_dir = std::env::temp_dir().join(format!(
        "o_r20_{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let ws_dir = home_dir.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        AcpAgentSpec {
            id: "r20-peer".into(),
            name: "R20 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R20-02..R20-05".into(),
            command: "true".into(),
            args: vec![],
            env: HashMap::new(),
            install_hint: None,
            homepage: None,
            version: None,
            source: AcpAgentSource::Custom,
            enabled: true,
        },
    )
    .expect("reg acp r20");

    let acp_script = home_dir.join("r20_acp_peer.py");
    std::fs::write(
        &acp_script,
        r#"import json, os, pathlib, queue, select, sys, threading, time

ctrl = pathlib.Path(sys.argv[1])
ctrl.mkdir(parents=True, exist_ok=True)
(ctrl / "peer_pid.txt").write_text(str(os.getpid()), encoding="utf-8")
perm_resp_path = ctrl / "perm_responses.jsonl"
emit_lock = threading.Lock()
in_q = queue.Queue()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
        sys.stdout.flush()

def reader_loop():
    while True:
        r, _, _ = select.select([sys.stdin], [], [], 0.02)
        if not r:
            continue
        raw = sys.stdin.readline()
        if not raw:
            in_q.put(None)
            return
        in_q.put(raw)

threading.Thread(target=reader_loop, daemon=True).start()

def wait_file(name):
    p = ctrl / name
    while True:
        if p.exists():
            try:
                val = p.read_text(encoding="utf-8").strip()
            except OSError:
                val = ""
            if val:
                return val
        time.sleep(0.015)

while True:
    raw = in_q.get()
    if raw is None:
        break
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    req_id = msg.get("id")
    if method is None and req_id is not None:
        with open(perm_resp_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(msg) + "\n")
        continue
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        emit({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": "sess_r20"}})
    elif method == "session/prompt":
        blocks = msg.get("params", {}).get("prompt", [])
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
        if "R20_02_SHORT" in text or "R20_02_LONG" in text:
            second = "AAA-last" if "R20_02_SHORT" in text else "AAA-a-much-longer-second-answer-after-tool"
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-first-confirmed"}}}})
            time.sleep(0.05)
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"tool_call","toolCallId":"r20_tool","title":"read_note","kind":"read","status":"in_progress","rawInput":{"path":"note.txt"}}}})
            time.sleep(0.05)
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"tool_call_update","toolCallId":"r20_tool","status":"completed","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}}})
            wait_file("emit_second")
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":second}}}})
            time.sleep(0.05)
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
        elif "R20_02_TURN_B" in text:
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"BBB-done"}}}})
            time.sleep(0.04)
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
        elif "R20_03_PERM" in text:
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"usage_update","used":1,"size":100}}})
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"usage_update","used":2,"size":100}}})
            time.sleep(0.04)
            emit({
                "jsonrpc": "2.0",
                "id": "perm20",
                "method": "session/request_permission",
                "params": {
                    "sessionId": "sess_r20",
                    "toolCall": {
                        "toolCallId": "call_perm20",
                        "title": "Read test file",
                        "kind": "read",
                        "rawInput": {"path": "sample.txt"}
                    },
                    "options": [
                        {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
                    ]
                }
            })
            # Wait until daemon delivers JSON-RPC response for perm20, then finish turn cleanly.
            while True:
                rline = in_q.get()
                if rline is None:
                    sys.exit(0)
                try:
                    rmsg = json.loads(rline.strip())
                except Exception:
                    continue
                if rmsg.get("id") == "perm20":
                    with open(perm_resp_path, "a", encoding="utf-8") as f:
                        f.write(json.dumps(rmsg) + "\n")
                    break
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
        elif "R20_04_TURN_A" in text:
            wait_file("emit_a_tool")
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"tool_call","toolCallId":"r20_04_tool","title":"r20_04_tool","kind":"other","status":"completed","rawInput":{"command":"echo a"}}}})
            time.sleep(0.04)
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-settled"}}}})
            time.sleep(0.04)
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
        elif "R20_04_TURN_B" in text:
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"BBB-prefix"}}}})
            wait_file("emit_b_middle")
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"BBB-middle"}}}})
            wait_file("emit_b_end")
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
        elif "R20_05_LEGACY" in text or "R20_05_CTRL" in text:
            is_ctrl = "R20_05_CTRL" in text
            for i in range(1, 271):
                emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"usage_update","used":i,"size":1000}}})
            if is_ctrl:
                emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-prefix"}}}})
                wait_file("emit_273")
                emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-prefix"}}}})
            else:
                wait_file("emit_273")
                emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-prefix"}}}})
            wait_file("emit_final")
            emit({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_r20","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AAA-final"}}}})
            time.sleep(0.04)
            emit({"jsonrpc":"2.0","id":req_id,"result":{"stopReason":"end_turn"}})
"#,
    )
    .expect("write r20 acp peer");

    let codex_script = home_dir.join("r20_codex_peer.py");
    std::fs::write(
        &codex_script,
        r#"import json, sys, time
def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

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
        emit({"id": rid, "result": {"userAgent": "codex-r20"}})
    elif method == "thread/start":
        emit({"id": rid, "result": {"thread": {"id": "thr_r20"}}})
    elif method == "turn/start":
        text = msg.get("params", {}).get("input", [{}])[0].get("text", "")
        emit({"id": rid, "result": {"turn": {"id": f"nat_{rid}"}}})
        if "TURN_3_HELD" in text:
            emit({"method": "turn/started", "params": {"turn": {"id": f"nat_{rid}"}}})
            emit({"method": "item/agentMessage/delta", "params": {"itemId": "msg_3", "delta": "held-answer-three"}})
            emit({"method": "turn/completed", "params": {"turn": {"id": f"nat_{rid}", "status": "completed"}}})
        elif "TURN_4_FOLLOW" in text:
            emit({"method": "turn/started", "params": {"turn": {"id": f"nat_{rid}"}}})
            emit({"method": "item/agentMessage/delta", "params": {"itemId": "msg_4", "delta": "follow-answer-four"}})
            emit({"method": "turn/completed", "params": {"turn": {"id": f"nat_{rid}", "status": "completed"}}})
"#,
    )
    .expect("write r20 codex peer");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r20".into(),
        title: "R20 Workspace".into(),
        cwd: ws_dir.to_string_lossy().to_string(),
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
    let mk_agent = |aid: &str,
                    provider: ProviderKind,
                    acp_id: Option<&str>,
                    status: AgentStatus| AgentSummary {
        agent_id: aid.into(),
        workspace_id: "ws_r20".into(),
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
        status,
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r20".into(),
                "tok".into(),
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

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };

    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r20_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                acp_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: ws_dir.clone(),
            env: HashMap::new(),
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
        let cwd_str = ws_dir.to_string_lossy().to_string();
        async move {
            let mut c = ShimClient::connect(&s).await.expect("connect acp shim");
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

    let kill_shim_path = |sock: &std::path::Path, handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if let Ok(mut c) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = c.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };

    // =========================================================================
    // 1. R20-01: Codex cold reattach over pauseable UDS proxy holding frame 3
    // =========================================================================
    {
        let aid = "ag_r20_01_codex";
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let real_sock = home_dir.join("shims").join(format!("{aid}_real.sock"));
        let proxy_sock = orch.shim_socket_path("a", aid).expect("sock path");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r20_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec!["-u".into(), codex_script.to_string_lossy().to_string()],
            cwd: ws_dir.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let rs_bg = real_sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&rs_bg, spec).await;
        });
        wait_sock(&real_sock).await;

        // Bootstrap real Codex shim through seq 6 (init=1, thread/start=2, turn/start+started+delta+completed=3..6).
        let mut c = ShimClient::connect(&real_sock)
            .await
            .expect("connect codex");
        c.write_stdin_line(
            serde_json::json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"o","version":"1"}}})
                .to_string(),
        )
        .await
        .expect("init");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv()).await;
        c.write_stdin_line(
            serde_json::json!({"id":2,"method":"thread/start","params":{"cwd":ws_dir.to_string_lossy()}})
                .to_string(),
        )
        .await
        .expect("thread/start");
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), c.rx.recv()).await;
        c.write_stdin_line_idempotent(
            serde_json::json!({"id":3,"method":"turn/start","params":{"threadId":"thr_r20","input":[{"type":"text","text":"TURN_3_HELD"}]}})
                .to_string(),
            Some("u_codex_3".into()),
            Some("t_codex_3".into()),
        )
        .await
        .expect("turn 3");
        let mut max_seq = 0u64;
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while max_seq < 6 && tokio::time::Instant::now() < dl {
            if let Ok(Some(f)) =
                tokio::time::timeout(std::time::Duration::from_millis(300), c.rx.recv()).await
                && let Some(s) = f.seq()
            {
                max_seq = max_seq.max(s);
            }
        }
        assert!(
            max_seq >= 6,
            "real codex shim should buffer through seq 6, got {max_seq}"
        );
        drop(c);

        // Seed agent with confirmed cursor=2 and active turn `t_codex_3`.
        let ag = mk_agent(
            aid,
            ProviderKind::Codex,
            None,
            AgentStatus::Running {
                turn_id: "t_codex_3".into(),
            },
        );
        store
            .upsert_agent(&ag, Some("thr_r20"))
            .expect("upsert codex ag");
        store
            .reset_agent_shim_generation(aid, "gen_codex_r20")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_codex_r20", 2)
            .expect("cur 2");
        store
            .append_timeline_event(
                aid,
                1,
                Some("t_codex_3"),
                TimelinePayload::UserPrompt {
                    message_id: "u_codex_3".into(),
                    text: "TURN_3_HELD".into(),
                    badges: Vec::new(),
                },
            )
            .expect("user prompt 3");

        // Pauseable UDS proxy in front of real_sock: forwards AttachAck { latest_seq: 6 }
        // and frames <= 4, but HOLDS frame 5 (`held-answer-three`) & 6 (`turn/completed`)!
        let _ = std::fs::remove_file(&proxy_sock);
        let proxy_listener = UnixListener::bind(&proxy_sock).expect("bind proxy");
        let stop_proxy = Arc::new(Notify::new());
        let stop_proxy_bg = Arc::clone(&stop_proxy);
        let real_for_proxy = real_sock.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let accepted = tokio::select! {
                    r = proxy_listener.accept() => r,
                    _ = stop_proxy_bg.notified() => break,
                };
                let Ok((client_stream, _)) = accepted else {
                    break;
                };
                let Ok(upstream) = UnixStream::connect(&real_for_proxy).await else {
                    continue;
                };
                let (cr, mut cw) = client_stream.into_split();
                let (ur, mut uw) = upstream.into_split();
                let stop_inner = Arc::clone(&stop_proxy_bg);
                tokio::spawn(async move {
                    let mut cl = BufReader::new(cr).lines();
                    while let Ok(Some(mut line)) = cl.next_line().await {
                        line.push('\n');
                        if uw.write_all(line.as_bytes()).await.is_err() {
                            break;
                        }
                        let _ = uw.flush().await;
                    }
                });
                tokio::spawn(async move {
                    let mut ul = BufReader::new(ur).lines();
                    while let Ok(Some(line)) = ul.next_line().await {
                        let hold = serde_json::from_str::<ShimFrame>(&line)
                            .ok()
                            .and_then(|f| f.seq())
                            .is_some_and(|s| s >= 5);
                        if hold {
                            stop_inner.notified().await;
                            break;
                        }
                        let mut out = line;
                        out.push('\n');
                        if cw.write_all(out.as_bytes()).await.is_err() {
                            break;
                        }
                        let _ = cw.flush().await;
                    }
                });
            }
        });

        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("thr_r20".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("reattach codex via proxy");

        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        let cursor_while_held = store.get_agent_shim_cursor(aid).unwrap_or(0);
        assert!(
            cursor_while_held <= 4,
            "R20-01: Codex MUST NOT advance SQLite cursor to AttachAck.latest_seq=6 while frame 5 (held-answer-three) is held! got {cursor_while_held}"
        );

        orch.flush_all_shim_cursors().await;
        let cursor_after_flush = store.get_agent_shim_cursor(aid).unwrap_or(0);
        assert!(
            cursor_after_flush <= 4,
            "R20-01: flush_all_shim_cursors MUST NOT persist undelivered latest_seq=6! got {cursor_after_flush}"
        );
        detach_daemon_keep_shim(orch, aid).await;
        stop_proxy.notify_waiters();
        proxy_task.abort();
        let _ = std::fs::remove_file(&proxy_sock);
        std::fs::rename(&real_sock, &proxy_sock).expect("promote real sock");

        // Cold restart daemon -> directly attaches surviving real Codex shim -> recovers held-answer-three!
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag2");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("thr_r20".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("reattach real codex shim");

        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut recovered_3 = false;
        while tokio::time::Instant::now() < dl {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "held-answer-three"
                )
            }) {
                recovered_3 = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        assert!(
            recovered_3,
            "R20-01: held-answer-three MUST be recovered cleanly after cold restart!"
        );

        orch2
            .send_prompt(aid, "TURN_4_FOLLOW".into())
            .await
            .expect("send turn 4");
        let dl4 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut got_4 = false;
        while tokio::time::Instant::now() < dl4 {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl4");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "follow-answer-four"
                )
            }) {
                got_4 = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        assert!(got_4, "R20-01: follow-up turn 4 MUST succeed!");
        let _ = orch2.stop_and_wait_driver(aid).await;
        kill_shim_path(&proxy_sock, shim_task).await;
    }

    // =========================================================================
    // 2. R20-02: Mid-turn post-tool second segment recovery (short AND long)
    // =========================================================================
    for (tag, prompt_tag, expected_second) in [
        ("short", "R20_02_SHORT", "AAA-last"),
        (
            "long",
            "R20_02_LONG",
            "AAA-a-much-longer-second-answer-after-tool",
        ),
    ] {
        let aid = format!("ag_r20_02_{tag}");
        let ctrl = home_dir.join(format!("ctrl_r20_02_{tag}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid, ProviderKind::Acp, Some("r20-peer"), AgentStatus::Idle);
        store.upsert_agent(&ag, Some("sess_r20")).expect("upsert");
        store
            .reset_agent_shim_generation(&aid, &format!("gen_r20_02_{tag}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(&aid, &format!("gen_r20_02_{tag}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(&aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("sess_r20".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r20-02");
        orch.send_prompt(&aid, prompt_tag.into())
            .await
            .expect("send A");

        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut turn_a_id = String::new();
        while tokio::time::Instant::now() < dl {
            let (evs, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl");
            let has_first = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "AAA-first-confirmed"
                )
            });
            let has_tool = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::ToolCall {
                        status: ToolCallStatus::Completed,
                        ..
                    }
                )
            });
            if let Some(tid) = evs.iter().find_map(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { .. })
                    .then(|| e.turn_id.clone())
                    .flatten()
            }) {
                turn_a_id = tid;
            }
            let cur = store.get_agent_shim_cursor(&aid).unwrap_or(0);
            if has_first && has_tool && cur >= 5 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!turn_a_id.is_empty(), "turn A id");

        orch.flush_all_shim_cursors().await;
        let confirmed_before_second = store.get_agent_shim_cursor(&aid).unwrap_or(0);
        detach_daemon_keep_shim(orch, &aid).await;
        std::fs::write(ctrl.join("emit_second"), "go").expect("release second");
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;

        // Mark agent Idle so A replays through `take_turn_for_frame` with `historical_recovery = true`!
        store
            .update_agent_status(&aid, &AgentStatus::Idle)
            .expect("idle");
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;

        let dl2 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut got_both = false;
        while tokio::time::Instant::now() < dl2 {
            let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl2");
            let a_msgs: Vec<(String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_a_id.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            if a_msgs.len() == 2
                && a_msgs[0].1 == "AAA-first-confirmed"
                && !a_msgs[0].2
                && a_msgs[1].1 == expected_second
                && !a_msgs[1].2
                && a_msgs[0].0 != a_msgs[1].0
            {
                got_both = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        let (final_evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("final evs");
        assert!(
            got_both,
            "R20-02 ({tag}, confirmed={confirmed_before_second}): expected 2 distinct finalized segments ('AAA-first-confirmed' + '{expected_second}'), got: {final_evs:?}"
        );
        let _ = orch2.stop_and_wait_driver(&aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // 3. R20-03: Persistent pending permissions across ALL 3 cut points
    // =========================================================================
    for cut_point in [
        "visible_socket",
        "renamed_socket_alive_busy",
        "lagged_cursor_4",
    ] {
        let aid = format!("ag_r20_03_{cut_point}");
        let ctrl = home_dir.join(format!("ctrl_r20_03_{cut_point}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid, ProviderKind::Acp, Some("r20-peer"), AgentStatus::Idle);
        store.upsert_agent(&ag, Some("sess_r20")).expect("upsert");
        let gen_id = format!("gen_r20_03_{cut_point}");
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
            Some("sess_r20".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r20-03");
        orch.send_prompt(&aid, "R20_03_PERM".into())
            .await
            .expect("send perm prompt");

        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut orig_req_id = String::new();
        while tokio::time::Instant::now() < dl {
            let perms = orch.list_pending_permissions(Some(&aid)).await;
            let cur = store.get_agent_shim_cursor(&aid).unwrap_or(0);
            if let Some(p) = perms.first()
                && cur >= 5
            {
                orig_req_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            !orig_req_id.is_empty(),
            "R20-03 ({cut_point}): expected initial pending perm"
        );

        orch.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(orch, &aid).await;

        if cut_point == "lagged_cursor_4" {
            store
                .reset_agent_shim_generation(&aid, &gen_id)
                .expect("reset");
            store
                .set_agent_shim_cursor_for_generation(&aid, &gen_id, 4)
                .expect("lag 4");
        }

        let renamed_sock = home_dir.join("shims").join(format!("{aid}.renamed"));
        if cut_point == "renamed_socket_alive_busy" {
            std::fs::rename(&sock, &renamed_sock).expect("rename sock");
        }

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;

        let pending_after = orch2.list_pending_permissions(Some(&aid)).await;
        assert_eq!(
            pending_after.len(),
            1,
            "R20-03 ({cut_point}): expected 1 pending permission, got {pending_after:?}"
        );
        assert_eq!(
            pending_after[0].request_id, orig_req_id,
            "R20-03 ({cut_point}): pending list MUST keep exact original request_id"
        );

        let (tl_after, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl");
        let perm_rows: Vec<String> = tl_after
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::PermissionRequest { request_id, .. } => Some(request_id.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            perm_rows,
            vec![orig_req_id.clone()],
            "R20-03 ({cut_point}): timeline MUST have exactly 1 PermissionRequest with original ID"
        );

        if cut_point == "renamed_socket_alive_busy" {
            let err = orch2
                .resolve_permission(&aid, orig_req_id.clone(), "deny".into())
                .await
                .expect_err("R20-03: unreachable shim MUST return retryable Err");
            assert!(
                err.to_string().contains("retryable"),
                "expected retryable error, got: {err}"
            );
            assert_eq!(orch2.list_pending_permissions(Some(&aid)).await.len(), 1);
            assert_eq!(
                store2.get_agent(&aid).expect("g").expect("a").attention,
                AttentionState::Permission
            );
            std::fs::rename(&renamed_sock, &sock).expect("restore sock");
        }

        orch2
            .resolve_permission(&aid, orig_req_id.clone(), "deny".into())
            .await
            .unwrap_or_else(|e| panic!("R20-03 ({cut_point}): resolve_permission failed: {e}"));

        let resp_file = ctrl.join("perm_responses.jsonl");
        let dl_resp = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        let mut peer_got_reject = false;
        while tokio::time::Instant::now() < dl_resp {
            if let Ok(raw) = std::fs::read_to_string(&resp_file)
                && raw.contains("\"perm20\"")
                && raw.contains("reject_once")
            {
                peer_got_reject = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            peer_got_reject,
            "R20-03 ({cut_point}): real ACP peer MUST receive reject_once for perm20!"
        );
        assert!(orch2.list_pending_permissions(Some(&aid)).await.is_empty());
        let _ = orch2.stop_and_wait_driver(&aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // 4. R20-04: Historical A missing tool replay keeps live B `streaming=true`
    // =========================================================================
    {
        let aid = "ag_r20_04_live_b";
        let ctrl = home_dir.join("ctrl_r20_04");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(aid, ProviderKind::Acp, Some("r20-peer"), AgentStatus::Idle);
        store.upsert_agent(&ag, Some("sess_r20")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r20_04")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r20_04", 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("sess_r20".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r20-04");
        orch.send_prompt(aid, "R20_04_TURN_A".into())
            .await
            .expect("send A");
        std::fs::write(ctrl.join("emit_a_tool"), "go").expect("emit A");

        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "AAA-settled"
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        orch.send_prompt(aid, "R20_04_TURN_B".into())
            .await
            .expect("send B");
        let dl_b = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut turn_b_id = String::new();
        while tokio::time::Instant::now() < dl_b {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl b");
            if let Some(ev) = evs.iter().find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: true, .. }
                        if text == "BBB-prefix"
                )
            }) {
                turn_b_id = ev.turn_id.clone().unwrap_or_default();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            !turn_b_id.is_empty(),
            "R20-04: expected live B streaming prefix"
        );
        orch.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(orch, aid).await;

        // Simulate A's tool write having failed earlier -> delete A's tool row and rewind cursor=2!
        store
            .execute_raw_sql_batch(&format!(
                "DELETE FROM timeline_events WHERE agent_id = '{aid}' AND event_type = 'tool_call';"
            ))
            .expect("delete A tool");
        store
            .reset_agent_shim_generation(aid, "gen_r20_04")
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r20_04", 2)
            .expect("cur 2");

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;

        let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut tool_recovered = false;
        while tokio::time::Instant::now() < dl_rec {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl rec");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "r20_04_tool")
            }) {
                tool_recovered = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(tool_recovered, "R20-04: A's missing tool MUST be recovered");

        let (evs_mid, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl mid");
        let b_open_before_middle = evs_mid.iter().any(|e| {
            e.turn_id.as_deref() == Some(turn_b_id.as_str())
                && matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: true, .. }
                        if text == "BBB-prefix"
                )
        });
        assert!(
            b_open_before_middle,
            "R20-04: live turn B MUST remain streaming=true during historical A recovery! got: {evs_mid:?}"
        );

        std::fs::write(ctrl.join("emit_b_middle"), "go").expect("emit b middle");
        let dl_m = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut saw_live_middle = false;
        while tokio::time::Instant::now() < dl_m {
            let (evs, _) = store2
                .fetch_timeline_since(aid, 0, 50)
                .expect("tl live mid");
            if evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_b_id.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: true, .. }
                            if text == "BBB-prefixBBB-middle"
                    )
            }) {
                saw_live_middle = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            saw_live_middle,
            "R20-04: live BBB-middle MUST update B row while still streaming=true!"
        );

        std::fs::write(ctrl.join("emit_b_end"), "go").expect("emit b end");
        let dl_end = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut saw_b_final = false;
        while tokio::time::Instant::now() < dl_end {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl end");
            if evs.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_b_id.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. }
                            if text == "BBB-prefixBBB-middle"
                    )
            }) {
                saw_b_final = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(saw_b_final, "R20-04: B MUST finalize cleanly on end_turn");
        let _ = orch2.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================
    // 5. R20-05: Ring-evicted legacy SQLite & JSONL + R19-03 repeated-text control
    // =========================================================================
    for mode in ["legacy_sqlite", "legacy_jsonl", "ctrl_repeated_text"] {
        let aid = format!("ag_r20_05_{mode}");
        let ctrl = home_dir.join(format!("ctrl_r20_05_{mode}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid, ProviderKind::Acp, Some("r20-peer"), AgentStatus::Idle);
        store.upsert_agent(&ag, Some("sess_r20")).expect("upsert");
        let gen_id = format!("gen_r20_05_{mode}");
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
            Some("sess_r20".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r20-05");
        let prompt_body = if mode == "ctrl_repeated_text" {
            "R20_05_CTRL"
        } else {
            "R20_05_LEGACY"
        };
        orch.send_prompt(&aid, prompt_body.into())
            .await
            .expect("send r20-05");

        let target_cur = if mode == "ctrl_repeated_text" {
            273
        } else {
            272
        };
        let dl = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl {
            let cur = store.get_agent_shim_cursor(&aid).unwrap_or(0);
            if cur >= target_cur {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let cur_before_273 = store.get_agent_shim_cursor(&aid).unwrap_or(0);
        assert!(
            cur_before_273 >= target_cur,
            "R20-05 ({mode}): expected cursor >= {target_cur}, got {cur_before_273}"
        );

        std::fs::write(ctrl.join("emit_273"), "go").expect("emit 273");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut turn_a_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl");
            if let Some(ev) = evs.iter().find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: true, .. }
                        if text.contains("AAA-prefix")
                )
            }) {
                turn_a_id = ev.turn_id.clone().unwrap_or_default();
                let cur = store.get_agent_shim_cursor(&aid).unwrap_or(0);
                if cur > target_cur {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!turn_a_id.is_empty(), "R20-05 ({mode}): expected turn_a_id");
        orch.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(orch, &aid).await;

        store
            .reset_agent_shim_generation(&aid, &gen_id)
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(&aid, &gen_id, cur_before_273)
            .expect("rewind cur");
        // Construct exact legacy on-disk state AFTER setting cursor so cursor-advance backfill
        // does NOT overwrite the synthetic pre-R18 unsequenced legacy state!
        let item_id = format!("acp_msg_{turn_a_id}_1");
        let qid_legacy = format!("q_legacy_{mode}");
        if mode == "legacy_jsonl" {
            store
                .execute_raw_sql_batch(&format!(
                    "DELETE FROM timeline_events WHERE agent_id = '{aid}' AND event_type = 'assistant_message';"
                ))
                .expect("del open row");
            store
                .enqueue_agent_prompt(&aid, &qid_legacy, prompt_body, prompt_body, &[])
                .expect("enqueue legacy");
            let mid = format!("u_q_{qid_legacy}");
            store
                .execute_raw_sql_batch(&format!(
                    "INSERT INTO pending_prompt_dispatches (agent_id, message_id, queue_id, turn_id, visible_text, badges_json, state, shim_generation_id, prepared_at_shim_seq, created_at)
                         VALUES ('{aid}', '{mid}', '{qid_legacy}', '{turn_a_id}', '{}', '[]', 'delivered', '{gen_id}', 0, '{}');",
                    prompt_body.replace('\'', "''"),
                    now.to_rfc3339()
                ))
                .expect("insert delivered dispatch");
            let spill_dir = home_dir.join(".orbit_turn_spills");
            std::fs::create_dir_all(&spill_dir).expect("mkdir spill");
            let stem = spill_stem(&aid, &mid);
            let jsonl_path = spill_dir.join(format!("{stem}.jsonl"));
            let manifest_path = spill_dir.join(format!("{stem}.manifest.json"));
            let rec = serde_json::json!({
                "spill_index": 1,
                "seq": 1,
                "expected_gen": 1,
                "evt": DriverEvent::AssistantText {
                    item_id: item_id.clone(),
                    text: "AAA-prefix".into(),
                    streaming: true,
                }
            });
            std::fs::write(&jsonl_path, format!("{rec}\n")).expect("write jsonl");
            std::fs::write(
                &manifest_path,
                serde_json::to_string(&TurnSpillManifest {
                    agent_id: aid.clone(),
                    message_id: mid.clone(),
                    turn_id: turn_a_id.clone(),
                    expected_spill_count: 1,
                    last_seq: 1,
                })
                .expect("ser manifest"),
            )
            .expect("write manifest");
        } else {
            let payload_json = serde_json::to_string(&TimelinePayload::AssistantMessage {
                item_id: item_id.clone(),
                text: "AAA-prefix".into(),
                streaming: true,
            })
            .expect("ser");
            store
                .execute_raw_sql_batch(&format!(
                    "UPDATE timeline_events SET payload_json = '{}', source_shim_seq = 0, source_shim_gen = ''
                         WHERE agent_id = '{aid}' AND event_type = 'assistant_message';",
                    payload_json.replace('\'', "''")
                ))
                .expect("legacy sql");
        }

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        std::fs::write(ctrl.join("emit_final"), "go").expect("emit final");
        if mode == "legacy_jsonl" {
            tokio::time::sleep(std::time::Duration::from_millis(350)).await;
            orch2
                .flush_queued_user_prompt_now_with_policy(&aid, &qid_legacy, true)
                .await
                .expect("finalize legacy jsonl");
        }

        if mode == "ctrl_repeated_text" {
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            let mut actual_final: Option<String> = None;
            while tokio::time::Instant::now() < dl_f {
                let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl final");
                if let Some(txt) = evs.iter().find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                }) {
                    actual_final = Some(txt);
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert_eq!(
                actual_final.as_deref(),
                Some("AAA-prefixAAA-prefixAAA-final"),
                "R20-05 ({mode}): confirmed-in-ring repeated text must stay intact!"
            );
        } else {
            // R21-05: Ring-evicted unsequenced legacy open segments without verifiable
            // provenance MUST NOT drop text by content equality or silently publish a single
            // falsely finalized reply; they preserve the legacy prefix open (`streaming=true`),
            // emit a durable `[reattach_legacy_reconcile_required]` warning Notice, and isolate
            // the post-cursor replay in `{item_id}__reconcile_replay` (`streaming=true`).
            let replay_item_id = format!("{item_id}__reconcile_replay");
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            let mut saw_preserved = false;
            let mut saw_isolated = false;
            let mut saw_notice = false;
            let mut finalized_msgs: Vec<String> = Vec::new();
            while tokio::time::Instant::now() < dl_f {
                let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl ambig");
                saw_preserved = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { item_id: id, text, streaming: true }
                            if id == &item_id && text == "AAA-prefix"
                    )
                });
                saw_isolated = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { item_id: id, text, streaming: true }
                            if id == &replay_item_id && text == "AAA-prefixAAA-final"
                    )
                });
                saw_notice = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::Notice { level, message }
                            if level == "warning" && message.contains("[reattach_legacy_reconcile_required]")
                    )
                });
                finalized_msgs = evs
                    .iter()
                    .filter_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } => Some(text.clone()),
                        _ => None,
                    })
                    .collect();
                if saw_preserved && saw_isolated && saw_notice {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert!(
                saw_preserved,
                "R20-05/R21-05 ({mode}): legacy open prefix must be preserved untouched"
            );
            assert!(
                saw_isolated,
                "R20-05/R21-05 ({mode}): post-cursor replay must be isolated intact"
            );
            assert!(
                saw_notice,
                "R20-05/R21-05 ({mode}): explicit reconciliation warning notice required"
            );
            assert!(
                finalized_msgs.is_empty(),
                "R20-05/R21-05 ({mode}): must NOT silently publish a corrupted finalized answer, got {finalized_msgs:?}"
            );
            assert!(
                store2
                    .list_ambiguous_legacy_segments(&aid)
                    .contains(&item_id),
                "R20-05/R21-05 ({mode}): ambiguous_legacy_segments must record `{item_id}`"
            );
        }
        let _ = orch2.stop_and_wait_driver(&aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 21 comprehensive regression suite covering ALL 5 blockers (`R21-01` .. `R21-05`):
/// - `R21-01` (P0): Same assistant message interrupted mid-segment (explicit `messageId` short
///   tail, explicit `messageId` long tail, and implicit segment without `messageId`) + double
///   cold restart verification + `R20-02` pre-tool protection control.
/// - `R21-02` (P1): Alive ACP peer closes stdin -> `resolve_permission("deny")` returns `Err`
///   (via real `WriteStdinAck` `BrokenPipe`), preserves memory + SQLite pending gates, 0 peer
///   receipts.
/// - `R21-03` (P1): Permission resolved while shim cursor lags at 4 -> cold reattach replays
///   frame 5 -> deterministic terminal identity reuse: 1 original `PermissionRequest`, 0
///   duplicate UUIDs, 0 pending gates.
/// - `R21-04` (P1): Peer receives `reject` while SQLite delete fails -> single atomic tx rolls
///   back and returns `Err`; after fault cleared, BOTH same-daemon retry AND cold-restart
///   recovery flush disk delivery journal locally without re-sending to peer (total peer
///   receipts == 1, 0 resurrected pending gates).
/// - `R21-05` (P1): Evicted legacy prefix at frame 3 + 270 non-text frames -> cursor 273 ->
///   real repeated `"AAA-prefix"` on frame 274: (a) live cursor-advance backfill produces
///   exact finalized `AAA-prefixAAA-prefixAAA-final`; (b) synthetic stripped SQLite/JSONL
///   preserves ambiguity explicitly without dropping text or finalizing a wrong reply; (c)
///   suffix-disjoint `"AAA-green-fox"` + `"green"` cleanly finalizes `AAA-green-foxgreenAAA-final`.
#[cfg(unix)]
#[tokio::test]
async fn r21_01_through_r21_05_mid_message_recovery_pipe_ack_resolved_replay_atomic_commit_and_ring_evicted_repeat()
 {
    use std::os::unix::fs::PermissionsExt;

    let tag = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r21_{tag}"));
    let _ = std::fs::remove_dir_all(&home_dir);
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r21-peer".into(),
            name: "R21 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R21-01..R21-05".into(),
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
    .expect("reg acp r21");

    let peer_script = home_dir.join("r21_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"#!/usr/bin/env python3
import json, os, sys, threading, time

ctrl = sys.argv[1]
os.makedirs(ctrl, exist_ok=True)
prompts_log = os.path.join(ctrl, "prompts.log")
perm_log = os.path.join(ctrl, "perm_responses.log")
sid = "r21_sess_1"
emit_lock = threading.Lock()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def wait_file(name, timeout=10.0):
    p = os.path.join(ctrl, name)
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(p):
            return True
        time.sleep(0.02)
    return False

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    if "id" in msg and "method" not in msg:
        with open(perm_log, "a") as f:
            f.write(json.dumps(msg) + "\n")
            f.flush()
        continue
    mid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid}})
    elif method == "session/prompt":
        prompt_arr = msg.get("params", {}).get("prompt", [])
        text = "".join(p.get("text", "") for p in prompt_arr if isinstance(p, dict))
        with open(prompts_log, "a") as f:
            f.write(text + "\n")
            f.flush()
        if text.startswith("R21_01_"):
            # Format: R21_01_<EXPLICIT|IMPLICIT>_<TAIL>
            parts = text.split("_", 3)
            kind = parts[2]
            tail = parts[3]
            upd1 = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-first-confirmed"}}
            upd2 = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": tail}}
            if kind == "EXPLICIT":
                upd1["messageId"] = "stable-item"
                upd2["messageId"] = "stable-item"
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": upd1}})
            wait_file("send_tail")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": upd2}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text == "R21_TURN_D":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "DDD-final"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text == "R21_TURN_E":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-final"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text.startswith("R21_PERM_"):
            rpc_perm_id = text
            emit({"jsonrpc": "2.0", "id": rpc_perm_id, "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc_perm21", "kind": "read", "title": "Read probe", "rawInput": {"path": "/tmp/r21_probe.txt"}},
                "options": [
                    {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                    {"optionId": "reject", "name": "Reject", "kind": "reject_once"},
                ],
            }})
            if text == "R21_PERM_CLOSE_STDIN":
                wait_file("close_stdin_now")
                os.close(0)
                with open(os.path.join(ctrl, "stdin_closed"), "w") as f:
                    f.write("closed\n")
                # Stay alive after closing stdin!
                while not os.path.exists(os.path.join(ctrl, "exit_now")):
                    time.sleep(0.05)
                sys.exit(0)
            def finish_later(req_id=mid):
                wait_file("finish_perm_turn")
                emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
            threading.Thread(target=finish_later, daemon=True).start()
        elif text.startswith("R21_05_"):
            # Frame 3 emits prefix ("AAA-prefix" or "AAA-green-fox"), then 270 non-text frames
            # push cursor to 273 and evict frame 3 from the 256-frame ring, then frame 274 emits
            # repeat ("AAA-prefix" or "green") + final!
            prefix = "AAA-green-fox" if text == "R21_05_DISJOINT" else "AAA-prefix"
            repeat = "green" if text == "R21_05_DISJOINT" else "AAA-prefix"
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": prefix}
            }}})
            wait_file("emit_270_nontext")
            for i in range(270):
                emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                    "sessionUpdate": "current_mode_update", "modeId": "default"
                }}})
            wait_file("emit_repeat_and_final")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": repeat}
            }}})
            wait_file("emit_final_only")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r21 peer");
    std::fs::set_permissions(&peer_script, std::fs::Permissions::from_mode(0o755))
        .expect("chmod peer");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r21".into(),
        title: "R21 Workspace".into(),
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
        workspace_id: "ws_r21".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r21-peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r21".into(),
                "tok".into(),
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

    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };

    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r21_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
            let mut c = ShimClient::connect(&s).await.expect("connect acp shim");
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

    let kill_shim_path = |sock: &std::path::Path, handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if let Ok(mut c) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = c.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };

    // -----------------------------------------------------------------------------------------
    // 1. R21-01 (P0): Same assistant message interrupted mid-segment across 3 variants:
    //    (a) explicit messageId="stable-item", short tail "AAA-last" (+ double cold restart)
    //    (b) explicit messageId="stable-item", long tail "AAA-a-much-longer-independent-text-delta"
    //    (c) no explicit messageId (implicit _1 must NOT split into _2!)
    // -----------------------------------------------------------------------------------------
    for (case_name, kind, tail) in [
        ("explicit_short", "EXPLICIT", "AAA-last"),
        (
            "explicit_long",
            "EXPLICIT",
            "AAA-a-much-longer-independent-text-delta",
        ),
        ("implicit_short", "IMPLICIT", "AAA-last"),
    ] {
        let aid = format!("ag_r21_01_{case_name}");
        let ctrl = home_dir.join(format!("ctrl_r21_01_{case_name}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid);
        store.upsert_agent(&ag, Some("r21_sess_1")).expect("upsert");
        let gen_id = format!("gen_{aid}");
        store
            .reset_agent_shim_generation(&aid, &gen_id)
            .expect("reset gen");
        store
            .set_agent_shim_cursor_for_generation(&aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(&aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r21_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("reattach live shim");

        let prompt_a = format!("R21_01_{kind}_{tail}");
        orch.send_prompt(&aid, prompt_a.clone())
            .await
            .expect("send A");

        // Wait until frame 3 ("AAA-first-confirmed", streaming=true) is durably persisted & cursor >= 3
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut turn_a_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl");
            if let Some(ev) = evs.iter().find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: true, .. }
                        if text == "AAA-first-confirmed"
                )
            }) {
                turn_a_id = ev.turn_id.clone().unwrap_or_default();
                if store.get_agent_shim_cursor(&aid).unwrap_or(0) >= 3 {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            !turn_a_id.is_empty(),
            "R21-01 ({case_name}): expected turn_a_id"
        );
        let cur_at_prefix = store.get_agent_shim_cursor(&aid).unwrap_or(0);
        assert!(
            cur_at_prefix >= 3,
            "R21-01 ({case_name}): expected cursor >= 3 at confirmed prefix, got {cur_at_prefix}"
        );

        // Inject SQLite fault rejecting BOTH INSERT and UPDATE carrying the tail text!
        let trig_name = format!("block_r21_01_tail_{case_name}");
        store
            .execute_raw_sql_batch(&format!(
                "CREATE TRIGGER {trig_name}_i BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'assistant_message' AND instr(NEW.payload_json, '{tail}') > 0
                     BEGIN SELECT RAISE(ABORT, 'injected_r21_01_tail_fail'); END;
                     CREATE TRIGGER {trig_name}_u BEFORE UPDATE ON timeline_events
                     WHEN NEW.agent_id = '{aid}' AND NEW.event_type = 'assistant_message' AND instr(NEW.payload_json, '{tail}') > 0
                     BEGIN SELECT RAISE(ABORT, 'injected_r21_01_tail_fail'); END;"
            ))
            .expect("install tail fail trigger");

        // Release tail + end_turn for A, then run D cleanly while fault stays active!
        std::fs::write(ctrl.join("send_tail"), "go").expect("release tail");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if store
                .get_agent(&aid)
                .ok()
                .flatten()
                .is_some_and(|a| matches!(a.status, AgentStatus::Idle))
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        // Verify R21-01 invariant 1: A's prefix was NOT prematurely locked into `streaming=false`!
        let (evs_pre_d, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl pre d");
        assert!(
            evs_pre_d.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_a_id.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: true, .. }
                            if text == "AAA-first-confirmed"
                    )
            }),
            "R21-01 ({case_name}): incomplete prefix must stay streaming=true when tail failed"
        );

        orch.send_prompt(&aid, "R21_TURN_D".into())
            .await
            .expect("send D");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d {
            let (evs, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "DDD-final"
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            store.get_agent_shim_cursor(&aid).unwrap_or(0),
            cur_at_prefix,
            "R21-01 ({case_name}): cursor must remain frozen at {cur_at_prefix}"
        );

        // Detach daemon keeping live shim, remove fault trigger, cold-reattach, and run E!
        detach_daemon_keep_shim(orch, &aid).await;
        store
            .execute_raw_sql_batch(&format!(
                "DROP TRIGGER IF EXISTS {trig_name}_i; DROP TRIGGER IF EXISTS {trig_name}_u;"
            ))
            .expect("drop tail trigger");

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        orch2
            .send_prompt(&aid, "R21_TURN_E".into())
            .await
            .expect("send E");
        let dl_e = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_e {
            let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl e");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. }
                        if text == "EEE-final"
                )
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        let expected_a = format!("AAA-first-confirmed{tail}");
        let check_a_msgs = |s: &OrbitStore, phase: &str| {
            let (evs, _) = s.fetch_timeline_since(&aid, 0, 100).expect("tl verify");
            let a_msgs: Vec<(String, String, bool)> = evs
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_a_id.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(
                a_msgs.len(),
                1,
                "R21-01 ({case_name} / {phase}): turn A must have exactly 1 AssistantMessage (no split _2), got {a_msgs:?}"
            );
            assert_eq!(
                a_msgs[0].1, expected_a,
                "R21-01 ({case_name} / {phase}): full prefix+tail mismatch"
            );
            assert!(
                !a_msgs[0].2,
                "R21-01 ({case_name} / {phase}): turn A must be finalized"
            );
            if kind == "EXPLICIT" {
                assert_eq!(a_msgs[0].0, format!("{turn_a_id}_stable-item"));
            } else {
                assert_eq!(a_msgs[0].0, format!("acp_msg_{turn_a_id}_1"));
            }
        };
        check_a_msgs(&store2, "after_first_reattach");

        // Double-restart check: cold-restart a second time at advanced cursor -> A still intact!
        orch2.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(orch2, &aid).await;
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let _ = orch3.reattach_or_recover_agents().await;
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        check_a_msgs(&store3, "after_second_restart");

        let prompts_txt = std::fs::read_to_string(ctrl.join("prompts.log")).unwrap_or_default();
        let lines: Vec<&str> = prompts_txt.lines().collect();
        assert_eq!(
            lines,
            vec![prompt_a.as_str(), "R21_TURN_D", "R21_TURN_E"],
            "R21-01 ({case_name}): A, D, E must each be delivered exactly once"
        );

        let _ = orch3.stop_and_wait_driver(&aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // -----------------------------------------------------------------------------------------
    // 2. R21-02 (P1): ACP peer closes stdin while alive -> resolve_permission("deny") MUST
    //    return Err (real WriteStdinAck BrokenPipe), preserve memory + SQLite pending gates,
    //    and record 0 peer receipts!
    // -----------------------------------------------------------------------------------------
    {
        let aid = "ag_r21_02_closed_stdin";
        let ctrl = home_dir.join("ctrl_r21_02");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r21_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r21_02")
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r21_02", 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r21_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        orch.send_prompt(aid, "R21_PERM_CLOSE_STDIN".into())
            .await
            .expect("send perm");

        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut perm_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let pending = orch.list_pending_permissions(Some(aid)).await;
            if let Some(p) = pending.first() {
                perm_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!perm_id.is_empty(), "R21-02: expected pending permission");

        // Tell ACP peer to close stdin while remaining alive!
        std::fs::write(ctrl.join("close_stdin_now"), "go").expect("close stdin");
        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while tokio::time::Instant::now() < dl_c && !ctrl.join("stdin_closed").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            ctrl.join("stdin_closed").exists(),
            "R21-02: peer must close stdin"
        );

        let res = orch
            .resolve_permission(aid, perm_id.clone(), "deny".into())
            .await;
        assert!(
            res.is_err(),
            "R21-02: resolve_permission must fail with retryable Err when child closed stdin"
        );
        assert_eq!(
            orch.list_pending_permissions(Some(aid)).await.len(),
            1,
            "R21-02: memory pending permission must remain 1"
        );
        assert_eq!(
            store
                .list_pending_permission_requests(Some(aid))
                .expect("sql pending")
                .len(),
            1,
            "R21-02: SQLite pending_permission_requests must remain 1"
        );
        assert!(
            !ctrl.join("perm_responses.log").exists(),
            "R21-02: peer must have received 0 permission responses"
        );

        std::fs::write(ctrl.join("exit_now"), "go").expect("exit peer");
        let _ = orch.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // -----------------------------------------------------------------------------------------
    // 3. R21-03 (P1): Already-resolved permission with cursor lagged before frame -> cold
    //    reattach replays permission frame -> 1 original PermissionRequest, 0 new UUIDs, 0 pending!
    // -----------------------------------------------------------------------------------------
    {
        let aid = "ag_r21_03_lagged_resolved";
        let ctrl = home_dir.join("ctrl_r21_03");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r21_sess_1")).expect("upsert");
        let gen_id = "gen_r21_03";
        store
            .reset_agent_shim_generation(aid, gen_id)
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(aid, gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r21_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        orch.send_prompt(aid, "R21_PERM_R3".into())
            .await
            .expect("send perm");

        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut orig_perm_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let pending = orch.list_pending_permissions(Some(aid)).await;
            let cur = store.get_agent_shim_cursor(aid).unwrap_or(0);
            if let Some(p) = pending.first()
                && cur >= 3
            {
                orig_perm_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!orig_perm_id.is_empty(), "R21-03: expected pending perm");
        let perm_cur = store.get_agent_shim_cursor(aid).unwrap_or(0);
        assert!(perm_cur >= 3, "R21-03: expected cursor >= 3");

        // Resolve permission cleanly -> peer gets reject, resolved_permission_requests written!
        orch.resolve_permission(aid, orig_perm_id.clone(), "deny".into())
            .await
            .expect("resolve deny");
        let dl_r = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while tokio::time::Instant::now() < dl_r && !ctrl.join("perm_responses.log").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            std::fs::read_to_string(ctrl.join("perm_responses.log"))
                .unwrap_or_default()
                .contains("reject"),
            "R21-03: peer must receive reject"
        );

        // Detach & rewind cursor strictly BEFORE the permission frame (simulating lagged cursor)!
        detach_daemon_keep_shim(orch, aid).await;
        let lagged_cur = perm_cur.saturating_sub(1);
        store
            .reset_agent_shim_generation(aid, gen_id)
            .expect("reset gen for lag");
        store
            .set_agent_shim_cursor_for_generation(aid, gen_id, lagged_cur)
            .expect("rewind cursor");

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        let dl_re = tokio::time::Instant::now() + std::time::Duration::from_secs(4);
        while tokio::time::Instant::now() < dl_re {
            if store2.get_agent_shim_cursor(aid).unwrap_or(0) >= perm_cur {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl");
        let perm_req_ids: Vec<String> = evs
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::PermissionRequest { request_id, .. } => Some(request_id.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            perm_req_ids,
            vec![orig_perm_id.clone()],
            "R21-03: replaying resolved permission frame must NOT mint a second UUID!"
        );
        assert_eq!(
            orch2.list_pending_permissions(Some(aid)).await.len(),
            0,
            "R21-03: pending permissions must remain 0 after lagged replay"
        );
        assert_eq!(
            store2
                .list_pending_permission_requests(Some(aid))
                .expect("sql pending")
                .len(),
            0,
            "R21-03: SQLite pending_permission_requests must remain 0"
        );

        std::fs::write(ctrl.join("finish_perm_turn"), "go").expect("finish");
        let _ = orch2.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // -----------------------------------------------------------------------------------------
    // 4. R21-04 (P1): SQLite delete failure after peer receives reject -> returns Err with
    //    atomic rollback; after fault removed, BOTH same-daemon retry AND cold-restart
    //    recovery complete local SQLite commit without re-sending to peer (peer count == 1)!
    // -----------------------------------------------------------------------------------------
    for mode in ["same_daemon_retry", "cold_restart_recovery"] {
        let aid = format!("ag_r21_04_{mode}");
        let ctrl = home_dir.join(format!("ctrl_r21_04_{mode}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid);
        store.upsert_agent(&ag, Some("r21_sess_1")).expect("upsert");
        let gen_id = format!("gen_{aid}");
        store
            .reset_agent_shim_generation(&aid, &gen_id)
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(&aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(&aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r21_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        orch.send_prompt(&aid, format!("R21_PERM_R4_{mode}"))
            .await
            .expect("send perm");

        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut orig_perm_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let pending = orch.list_pending_permissions(Some(&aid)).await;
            if let Some(p) = pending.first() {
                orig_perm_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            !orig_perm_id.is_empty(),
            "R21-04 ({mode}): expected pending"
        );

        let trig = format!("block_r21_04_del_{mode}");
        store
            .execute_raw_sql_batch(&format!(
                "CREATE TRIGGER {trig} BEFORE DELETE ON pending_permission_requests
                     WHEN OLD.agent_id = '{aid}'
                     BEGIN SELECT RAISE(ABORT, 'injected_r21_04_delete_fail'); END;"
            ))
            .expect("create del fail trigger");

        let err_res = orch
            .resolve_permission(&aid, orig_perm_id.clone(), "deny".into())
            .await;
        assert!(
            err_res.is_err(),
            "R21-04 ({mode}): SQLite delete failure must NOT silently return Ok"
        );
        // Wait for peer to log the single delivered reject
        let dl_r = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while tokio::time::Instant::now() < dl_r && !ctrl.join("perm_responses.log").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(
            std::fs::read_to_string(ctrl.join("perm_responses.log"))
                .unwrap_or_default()
                .lines()
                .count(),
            1,
            "R21-04 ({mode}): peer must have received reject once"
        );
        // Atomic rollback check: NO partial PermissionResolved written while delete failed!
        let (evs_fail, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl fail");
        assert_eq!(
            evs_fail
                .iter()
                .filter(|e| matches!(e.payload, TimelinePayload::PermissionResolved { .. }))
                .count(),
            0,
            "R21-04 ({mode}): atomic tx rollback must leave 0 partial PermissionResolved rows"
        );

        // Drop fault trigger and recover!
        store
            .execute_raw_sql_batch(&format!("DROP TRIGGER IF EXISTS {trig};"))
            .expect("drop del trigger");

        if mode == "same_daemon_retry" {
            orch.resolve_permission(&aid, orig_perm_id.clone(), "deny".into())
                .await
                .expect("retry local commit");
            assert_eq!(
                orch.list_pending_permissions(Some(&aid)).await.len(),
                0,
                "R21-04 ({mode}): pending must be 0 after retry"
            );
            assert_eq!(
                store
                    .list_pending_permission_requests(Some(&aid))
                    .expect("sql")
                    .len(),
                0
            );
            let (evs_ok, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl ok");
            assert_eq!(
                evs_ok
                    .iter()
                    .filter(|e| matches!(e.payload, TimelinePayload::PermissionResolved { .. }))
                    .count(),
                1
            );
            assert_eq!(
                std::fs::read_to_string(ctrl.join("perm_responses.log"))
                    .unwrap_or_default()
                    .lines()
                    .count(),
                1,
                "R21-04 ({mode}): retry must NOT send a duplicate reject to peer"
            );
            std::fs::write(ctrl.join("finish_perm_turn"), "go").expect("finish");
            let _ = orch.stop_and_wait_driver(&aid).await;
        } else {
            detach_daemon_keep_shim(orch, &aid).await;
            let (store2, orch2) = build_orch(&db_path, &home_dir).await;
            let _ = orch2.reattach_or_recover_agents().await;
            assert_eq!(
                orch2.list_pending_permissions(Some(&aid)).await.len(),
                0,
                "R21-04 ({mode}): cold restart must NOT resurrect resolved permission"
            );
            assert_eq!(
                store2
                    .list_pending_permission_requests(Some(&aid))
                    .expect("sql")
                    .len(),
                0
            );
            let (evs_ok, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl ok");
            assert_eq!(
                evs_ok
                    .iter()
                    .filter(|e| matches!(e.payload, TimelinePayload::PermissionResolved { .. }))
                    .count(),
                1
            );
            assert_eq!(
                std::fs::read_to_string(ctrl.join("perm_responses.log"))
                    .unwrap_or_default()
                    .lines()
                    .count(),
                1,
                "R21-04 ({mode}): cold restart recovery must NOT re-send to peer"
            );
            std::fs::write(ctrl.join("finish_perm_turn"), "go").expect("finish");
            let _ = orch2.stop_and_wait_driver(&aid).await;
        }
        kill_shim_path(&sock, shim_task).await;
    }

    // -----------------------------------------------------------------------------------------
    // 5. R21-05 (P1): Confirmed frame-3 prefix evicted by 270 non-text frames -> cursor 273 ->
    //    real repeated output on frame 274:
    //    (a) live_cursor_backfill: cursor advancement stamps `(gen, 273)` on legacy open row ->
    //        exact finalized `AAA-prefixAAA-prefixAAA-final`!
    //    (b) synthetic_unverifiable_sqlite: stripped `source_shim_seq=0` AFTER cursor 273 ->
    //        explicit ambiguity preservation (NO silent deletion of repeated text!)
    //    (c) suffix_disjoint_green: evicted legacy `AAA-green-fox` + frame 274 `green` ->
    //        exact finalized `AAA-green-foxgreenAAA-final`!
    // -----------------------------------------------------------------------------------------
    for mode in [
        "live_cursor_backfill",
        "synthetic_unverifiable_sqlite",
        "suffix_disjoint_green",
    ] {
        let aid = format!("ag_r21_05_{mode}");
        let ctrl = home_dir.join(format!("ctrl_r21_05_{mode}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", &aid).expect("sock");
        let shim_task = spawn_real_acp_shim(&aid, &ctrl, &sock);
        wait_sock(&sock).await;
        let c = init_acp_shim(&sock).await;
        drop(c);

        let ag = mk_agent(&aid);
        store.upsert_agent(&ag, Some("r21_sess_1")).expect("upsert");
        let gen_id = format!("gen_{aid}");
        store
            .reset_agent_shim_generation(&aid, &gen_id)
            .expect("reset");
        store
            .set_agent_shim_cursor_for_generation(&aid, &gen_id, 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(&aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r21_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        let prompt = if mode == "suffix_disjoint_green" {
            "R21_05_DISJOINT"
        } else {
            "R21_05_REPEAT"
        };
        orch.send_prompt(&aid, prompt.into())
            .await
            .expect("send r21_05");

        // Wait for frame 3 prefix to persist
        let dl_p3 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut turn_a_id = String::new();
        while tokio::time::Instant::now() < dl_p3 {
            let (evs, _) = store.fetch_timeline_since(&aid, 0, 50).expect("tl");
            if let Some(ev) = evs.iter().find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        streaming: true,
                        ..
                    }
                )
            }) {
                turn_a_id = ev.turn_id.clone().unwrap_or_default();
                if store.get_agent_shim_cursor(&aid).unwrap_or(0) >= 3 {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(!turn_a_id.is_empty(), "R21-05 ({mode}): expected turn_a_id");

        if mode == "live_cursor_backfill" {
            // Simulate pre-R18 unsequenced row BEFORE the 270 non-text frames advance cursor!
            store
                .execute_raw_sql_batch(&format!(
                    "UPDATE timeline_events SET source_shim_seq = 0, source_shim_gen = ''
                         WHERE agent_id = '{aid}' AND event_type = 'assistant_message';"
                ))
                .expect("clear seq pre-backfill");
        }

        std::fs::write(ctrl.join("emit_270_nontext"), "go").expect("emit 270");
        let dl_273 = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_273 {
            if store.get_agent_shim_cursor(&aid).unwrap_or(0) >= 273 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            store.get_agent_shim_cursor(&aid).unwrap_or(0) >= 273,
            "R21-05 ({mode}): expected cursor >= 273"
        );

        orch.flush_all_shim_cursors().await;
        detach_daemon_keep_shim(orch, &aid).await;

        // Emit frame 274 repeat while daemon is detached and deterministically wait until
        // shim buffers frame 274 (ring now 19..=274) before cold reattach!
        std::fs::write(ctrl.join("emit_repeat_and_final"), "go").expect("emit 274");
        let dl_274 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut buffered_274 = false;
        while tokio::time::Instant::now() < dl_274 {
            if let Ok((latest_seq, _)) = orbit_shim::ShimClient::peek_buffered_frames(&sock).await
                && latest_seq >= 274
            {
                buffered_274 = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(
            buffered_274,
            "R21-05 ({mode}): shim did not buffer frame 274 before cold reattach"
        );

        if mode != "live_cursor_backfill" {
            // Synthetically strip source provenance AFTER cursor 273!
            store
                .execute_raw_sql_batch(&format!(
                    "UPDATE timeline_events SET source_shim_seq = 0, source_shim_gen = ''
                         WHERE agent_id = '{aid}' AND event_type = 'assistant_message';"
                ))
                .expect("strip seq post-273");
        }

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        std::fs::write(ctrl.join("emit_final_only"), "go").expect("emit final");

        let item_id = format!("acp_msg_{turn_a_id}_1");
        if mode == "synthetic_unverifiable_sqlite" {
            let replay_item_id = format!("{item_id}__reconcile_replay");
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            let mut saw_preserved = false;
            let mut saw_isolated = false;
            let mut saw_notice = false;
            let mut finalized_msgs: Vec<String> = Vec::new();
            while tokio::time::Instant::now() < dl_f {
                let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl");
                saw_preserved = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { item_id: id, text, streaming: true }
                            if id == &item_id && text == "AAA-prefix"
                    )
                });
                saw_isolated = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { item_id: id, text, streaming: true }
                            if id == &replay_item_id && text == "AAA-prefixAAA-final"
                    )
                });
                saw_notice = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::Notice { level, message }
                            if level == "warning" && message.contains("[reattach_legacy_reconcile_required]")
                    )
                });
                finalized_msgs = evs
                    .iter()
                    .filter_map(|e| match &e.payload {
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } => Some(text.clone()),
                        _ => None,
                    })
                    .collect();
                if saw_preserved && saw_isolated && saw_notice {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let (dbg_evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("dbg tl");
            assert!(
                saw_preserved,
                "R21-05 ({mode}): must NOT drop repeated prefix by content equality; evs={dbg_evs:?}"
            );
            assert!(
                saw_isolated,
                "R21-05 ({mode}): post-cursor repeat+final must be preserved in isolated replay"
            );
            assert!(
                saw_notice,
                "R21-05 ({mode}): explicit reconciliation warning Notice required"
            );
            assert!(
                finalized_msgs.is_empty(),
                "R21-05 ({mode}): must NOT silently publish truncated finalized answer, got {finalized_msgs:?}"
            );
        } else {
            let expected = if mode == "suffix_disjoint_green" {
                "AAA-green-foxgreenAAA-final"
            } else {
                "AAA-prefixAAA-prefixAAA-final"
            };
            let dl_f = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            let mut actual: Option<String> = None;
            while tokio::time::Instant::now() < dl_f {
                let (evs, _) = store2.fetch_timeline_since(&aid, 0, 50).expect("tl");
                if let Some(txt) = evs.iter().find_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } => Some(text.clone()),
                    _ => None,
                }) {
                    actual = Some(txt);
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            assert_eq!(
                actual.as_deref(),
                Some(expected),
                "R21-05 ({mode}): verifiable path must produce exact finalized text!"
            );
        }
        let _ = orch2.stop_and_wait_driver(&aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 22 comprehensive end-to-end regression suite (`R22-01` through `R22-06`):
/// - `R22-01` (P0): Alive shim whose child closed stdin (`BrokenPipe` / `child_stdin_broken`)
///   fails closed on both direct send and protective queue flush after switching to Plan mode,
///   leaving 0 peer receipts, 0 `QueryDispatched`, 0 `UserPrompt`, intact queue=1, `Idle`
///   status, and clean same-ID retries, plus normal stdin flush control.
/// - `R22-02` (P1): Frame 3 `_1` finalized, frame 4 `tool_call` INSERT fails, frame 5 `_2`
///   open persisted -> cold reattach keeps post-cursor `_2` deferred until frame 5 replays,
///   recovers tool call, and finishes with strictly 2 finalized replies (`_1` +
///   `_2=AAA-secondAAA-final`, zero `_3`).
/// - `R22-03` (P1): Paused child stdin causes 4s `WriteAckTimedOut`, then peer unblocks and
///   receives original `reject`, and same-ID retry settles locally with strictly 1 peer receipt.
/// - `R22-04` (P1): (a) Crash window strictly between peer receipt and local journal creation
///   reconciles via surviving shim `QueryWriteStatus` (`pending=0, resolved=1, peer=1`);
///   (b) journal rename failure fails closed before sending (`peer=0`), then recovers cleanly.
/// - `R22-05` (P1): Hot-upgrade keeping pre-R22 baseline `5333c070` `AttachAck` (omitting
///   `write_stdin_ack_supported`) fails fast with `WriteAckUnsupported` before writing a single
///   byte (`peer=0`, `pending=1`, live shim preserved).
/// - `R22-06` (P1): Notice INSERT failure during ring-evicted ambiguity detection rolls back
///   `ambiguous_legacy_segments` and propagates `Err`; after recovery commits atomically with
///   1 Notice; pre-existing half-committed marker self-heals to 1 Notice across repeated
///   cold restarts.
#[cfg(unix)]
#[tokio::test]
async fn r22_01_through_r22_06_broken_pipe_prompt_deferred_open_seg_perm_ledger_crash_window_legacy_cap_and_atomic_ambiguity()
 {
    use orbit_shim::{ShimClient, ShimListener, ShimMode, ShimSpawnSpec};
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let tag = &Uuid::new_v4().simple().to_string()[..8];
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r22_{tag}"));
    let _ = std::fs::remove_dir_all(&home_dir);
    std::fs::create_dir_all(home_dir.join("shims")).expect("mkdir shims");
    let work_dir = home_dir.join("work");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r22-peer".into(),
            name: "R22 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R22-01..R22-06".into(),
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
    .expect("reg acp r22");

    let peer_script = home_dir.join("r22_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"#!/usr/bin/env python3
import json, os, sys, threading, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")
perms_log = os.path.join(ctrl, "perms.log")
sid = "r22_sess_1"

def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def wait_file(name):
    p = os.path.join(ctrl, name)
    while not os.path.exists(p):
        time.sleep(0.02)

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
        emit({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method in ("session/new", "session/load"):
        emit({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "modes": {"currentModeId": "default", "availableModes": [{"id": "default", "name": "Default"}, {"id": "plan", "name": "Plan"}]}}})
    elif method == "session/set_mode":
        emit({"jsonrpc": "2.0", "id": mid, "result": {}})
    elif method is None and "result" in msg and mid is not None:
        outcome = msg.get("result", {}).get("outcome", {})
        opt = outcome.get("optionId", "") if isinstance(outcome, dict) else ""
        with open(perms_log, "a") as f:
            f.write(f"{mid}:{opt}\n")
            f.flush()
    elif method == "session/prompt":
        prompt_arr = msg.get("params", {}).get("prompt", [])
        text = "".join(p.get("text", "") for p in prompt_arr if isinstance(p, dict))
        with open(prompts_log, "a") as f:
            f.write(text + "\n")
            f.flush()
        if text == "R22_01_A_CLOSE_STDIN":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-done"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            wait_file("close_stdin_now")
            os.close(0)
            with open(os.path.join(ctrl, "stdin_closed"), "w") as f:
                f.write("closed\n")
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            sys.exit(0)
        elif text in ("R22_01_A_OK", "R22_01_D"):
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"OK:{text}"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text == "R22_02_TWO_SEG_TOOL":
            # Frame 3: first segment ("AAA-first")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-first"}
            }}})
            wait_file("send_tool_and_seg2")
            # Frame 4: tool_call (INSERT will fail during live run)
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "tc_r22_02", "title": "Inspect file", "kind": "read", "status": "completed"
            }}})
            # Frame 5: second segment open ("AAA-second")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-second"}
            }}})
            wait_file("send_final_seg2")
            # Frame 6: tail of second segment ("AAA-final") + end_turn
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif text.startswith("R22_PERM_"):
            emit({"jsonrpc": "2.0", "id": text, "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc_r22_perm", "kind": "read", "title": "Read probe", "rawInput": {"path": "/tmp/r22.txt"}},
                "options": [
                    {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                    {"optionId": "reject", "name": "Reject", "kind": "reject_once"},
                ],
            }})
            if text == "R22_PERM_PAUSE":
                # Pause reading stdin until test unblocks after observing 4s timeout!
                wait_file("unblock_r22_03")
            def finish_later(req_id=mid):
                wait_file("finish_perm_turn")
                emit({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
            threading.Thread(target=finish_later, daemon=True).start()
        elif text == "R22_06_AMBIG":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-prefix"}
            }}})
            wait_file("emit_270_nontext")
            for _ in range(270):
                emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                    "sessionUpdate": "current_mode_update", "modeId": "default"
                }}})
            wait_file("emit_final_only")
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}
            }}})
            emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r22 peer");
    std::fs::set_permissions(&peer_script, std::fs::Permissions::from_mode(0o755))
        .expect("chmod r22 peer");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r22".into(),
        title: "R22 Workspace".into(),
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
        workspace_id: "ws_r22".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r22-peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r22".into(),
                "tok".into(),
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
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r22_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
    let kill_shim_path = |sock: &std::path::Path, handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if let Ok(mut c) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = c.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };

    // =========================================================================================
    // 1. R22-01 (P0): Broken child stdin on alive shim -> Plan mode switch -> direct send D,
    //    protective flush D, same-ID retries, plus normal stdin flush control.
    // =========================================================================================
    {
        let aid = "ag_r22_01_broken";
        let ctrl = home_dir.join("ctrl_r22_01_broken");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r22_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_01")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_01", 2)
            .expect("cur");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r22_01");

        orch.send_prompt(aid, "R22_01_A_CLOSE_STDIN".into())
            .await
            .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            if let Some(a) = store.get_agent(aid).expect("get")
                && a.status == AgentStatus::Idle
            {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "AAA-done"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        std::fs::write(ctrl.join("close_stdin_now"), "1").expect("close stdin");
        for _ in 0..100 {
            if ctrl.join("stdin_closed").exists() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ctrl.join("stdin_closed").exists());
        // Switch to Plan mode (first write hits BrokenPipe, latches `child_stdin_broken`,
        // and per R37-01 returns Err via confirmed WriteStdinAck instead of silently succeeding).
        let mode_err = orch
            .set_session_mode(aid, SessionMode::Plan)
            .await
            .expect_err("R37-01: set Plan mode on closed stdin must return Err");
        assert!(
            mode_err
                .to_string()
                .contains("failed to send session/set_mode"),
            "unexpected closed-stdin set_session_mode error: {mode_err}"
        );
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        // Direct send D + same-ID retry MUST BOTH return Err, 0 peer, 0 shim query, 0 UserPrompt, Idle!
        for attempt in 1..=2 {
            let res = orch
                .send_prompt_with_options(
                    aid,
                    "R22_01_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some("msg_r22_01_direct".into()),
                )
                .await;
            assert!(
                res.is_err(),
                "R22-01 direct send attempt {attempt} must fail on closed stdin, got {res:?}"
            );
        }
        let qd_direct = ShimClient::query_dispatched_prompts(&sock, &["msg_r22_01_direct".into()])
            .await
            .expect("qd direct");
        assert!(qd_direct.dispatched_prompts.is_empty());

        // Protective flush D + same-queue-ID retry MUST BOTH return Err, queue stays 1, 0 UserPrompt!
        store
            .enqueue_agent_prompt(aid, "q_r22_01_d", "R22_01_D", "R22_01_D", &[])
            .expect("enqueue D");
        for attempt in 1..=2 {
            let res = orch
                .flush_queued_user_prompt_now_with_policy(aid, "q_r22_01_d", true)
                .await;
            assert!(
                res.is_err(),
                "R22-01 protective flush attempt {attempt} must fail on closed stdin, got {res:?}"
            );
            let ag_cur = store.get_agent(aid).expect("get").expect("ag");
            assert_eq!(ag_cur.queued_prompts.len(), 1, "R22-01: queue must stay 1");
            assert_eq!(ag_cur.status, AgentStatus::Idle, "R22-01: must remain Idle");
        }
        let qd_flush = ShimClient::query_dispatched_prompts(&sock, &["u_q_q_r22_01_d".into()])
            .await
            .expect("qd flush");
        assert!(qd_flush.dispatched_prompts.is_empty());

        let (evs_01, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
        let d_prompts = evs_01
            .iter()
            .filter(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::UserPrompt { text, .. } if text == "R22_01_D"
                )
            })
            .count();
        assert_eq!(d_prompts, 0, "R22-01: 0 UserPrompt rows for D");
        let peer_d = std::fs::read_to_string(ctrl.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "R22_01_D")
            .count();
        assert_eq!(peer_d, 0, "R22-01: peer received 0 copies of D");

        std::fs::write(ctrl.join("exit_now"), "1").expect("exit");
        let _ = orch.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;

        // Control: healthy stdin protective flush succeeds (peer=1, Idle, queue=0).
        let aid_ok = "ag_r22_01_ok";
        let ctrl_ok = home_dir.join("ctrl_r22_01_ok");
        let sock_ok = orch.shim_socket_path("a", aid_ok).expect("sock ok");
        let shim_ok = spawn_real_acp_shim(aid_ok, &ctrl_ok, &sock_ok);
        wait_sock(&sock_ok).await;
        drop(init_acp_shim(&sock_ok).await);
        let ag_ok = mk_agent(aid_ok);
        store
            .upsert_agent(&ag_ok, Some("r22_sess_1"))
            .expect("upsert ok");
        store
            .reset_agent_shim_generation(aid_ok, "gen_r22_01_ok")
            .expect("gen ok");
        store
            .set_agent_shim_cursor_for_generation(aid_ok, "gen_r22_01_ok", 2)
            .expect("cur ok");
        let g_ok = orch.bump_generation(aid_ok).await;
        orch.spawn_and_wire_driver(
            &ag_ok,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g_ok,
        )
        .await
        .expect("attach ok");
        store
            .enqueue_agent_prompt(aid_ok, "q_r22_01_ok", "R22_01_D", "R22_01_D", &[])
            .expect("enqueue ok");
        orch.flush_queued_user_prompt_now_with_policy(aid_ok, "q_r22_01_ok", true)
            .await
            .expect("control flush must succeed");
        let dl_ok = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_ok {
            if let Some(a) = store.get_agent(aid_ok).expect("get")
                && a.status == AgentStatus::Idle
                && a.queued_prompts.is_empty()
            {
                let (evs, _) = store.fetch_timeline_since(aid_ok, 0, 20).expect("tl");
                if evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage {
                            text,
                            streaming: false,
                            ..
                        } if text == "OK:R22_01_D"
                    )
                }) {
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let ok_peer_d = std::fs::read_to_string(ctrl_ok.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "R22_01_D")
            .count();
        assert_eq!(ok_peer_d, 1, "R22-01 control: peer received strictly 1 D");
        let _ = orch.stop_and_wait_driver(aid_ok).await;
        kill_shim_path(&sock_ok, shim_ok).await;
    }

    // =========================================================================================
    // 2. R22-02 (P1): Frame 3 `_1` finalized, frame 4 `tool_call` INSERT fails, frame 5 `_2`
    //    open persisted -> cold reattach recovers tool call and finishes with strictly 2
    //    finalized replies (`_1=AAA-first` and `_2=AAA-secondAAA-final`, zero `_3`)!
    // =========================================================================================
    {
        let aid = "ag_r22_02";
        let ctrl = home_dir.join("ctrl_r22_02");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r22_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_02")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_02", 2)
            .expect("cur");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r22_02");

        orch.send_prompt(aid, "R22_02_TWO_SEG_TOOL".into())
            .await
            .expect("send r22_02");
        let dl_f3 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_f3 {
            if store.get_agent_shim_cursor(aid).unwrap_or(0) >= 3 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(3));

        // Fail ONLY frame 4's `tool_call` INSERT!
        let raw_store = OrbitStore::open(&db_path).expect("open raw");
        raw_store
            .execute_raw_sql_batch(
                "CREATE TRIGGER trig_r22_02_fail_tool
                     BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r22_02' AND NEW.event_type = 'tool_call'
                     BEGIN
                         SELECT RAISE(ABORT, 'injected_r22_02_tool_fail');
                     END;",
            )
            .expect("create tool trigger");
        std::fs::write(ctrl.join("send_tool_and_seg2"), "1").expect("trigger f4+f5");

        // Wait until frame 5 (`_2 = AAA-second`, streaming=true) persists in SQLite while
        // cursor remains stuck at 3 due to frame 4 failure!
        let dl_f5 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_f5 {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            let has_seg2 = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: true, .. }
                        if text == "AAA-second"
                )
            });
            if has_seg2 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(3),
            "R22-02 setup: cursor must remain 3 when frame 4 failed"
        );

        // Detach daemon keeping shim alive, drop fault trigger, and cold reattach!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        raw_store
            .execute_raw_sql_batch("DROP TRIGGER trig_r22_02_fail_tool;")
            .expect("drop tool trigger");
        drop(raw_store);

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;

        // Wait until replayed frame 4 tool_call is recovered before releasing frame 6.
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_t {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs
                .iter()
                .any(|e| matches!(&e.payload, TimelinePayload::ToolCall { .. }))
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        std::fs::write(ctrl.join("send_final_seg2"), "1").expect("release final");

        let dl_done = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_done {
            if let Some(a) = store2.get_agent(aid).expect("get")
                && a.status == AgentStatus::Idle
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        let (evs_final, _) = store2.fetch_timeline_since(aid, 0, 50).expect("tl final");
        let tools = evs_final
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { .. }))
            .count();
        let finalized: Vec<(String, String)> = evs_final
            .iter()
            .filter_map(|e| match &e.payload {
                TimelinePayload::AssistantMessage {
                    item_id,
                    text,
                    streaming: false,
                } => Some((item_id.clone(), text.clone())),
                _ => None,
            })
            .collect();
        assert_eq!(tools, 1, "R22-02: frame 4 tool_call must be recovered");
        assert_eq!(
            finalized.len(),
            2,
            "R22-02: must have strictly 2 finalized replies (no spurious _3), got {finalized:?}"
        );
        assert_eq!(finalized[0].1, "AAA-first");
        assert_eq!(finalized[1].1, "AAA-secondAAA-final");

        let _ = orch2.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================================
    // 3. R22-03 (P1): Paused child stdin causes 4s permission write timeout -> unblock delivers
    //    original reject -> same-ID retry succeeds with strictly 1 peer receipt!
    // =========================================================================================
    {
        let aid = "ag_r22_03";
        let ctrl = home_dir.join("ctrl_r22_03");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r22_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_03")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_03", 2)
            .expect("cur");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r22_03");

        orch.send_prompt(aid, "R22_PERM_PAUSE".into())
            .await
            .expect("send perm");
        let mut req_id = String::new();
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_p {
            let perms = orch.list_pending_permissions(Some(aid)).await;
            if let Some(p) = perms.first() {
                req_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!req_id.is_empty(), "R22-03: pending perm must appear");

        // Fill kernel pipe buffer while peer is paused before reading stdin!
        let filler_c = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("filler client");
        let pad = "Z".repeat(32 * 1024);
        let filler_line =
            serde_json::json!({"jsonrpc":"2.0","method":"noop","params":{"p":pad}}).to_string();
        for _ in 0..10 {
            filler_c
                .write_stdin_line(filler_line.clone())
                .await
                .expect("fill");
        }
        drop(filler_c);
        tokio::time::sleep(std::time::Duration::from_millis(60)).await;

        // First resolve_permission times out (~4s) while peer is paused.
        let res_timeout = orch
            .resolve_permission(aid, req_id.clone(), "deny".into())
            .await;
        assert!(
            res_timeout.is_err(),
            "R22-03: paused pipe write must return retryable Err, got {res_timeout:?}"
        );
        assert_eq!(orch.list_pending_permissions(Some(aid)).await.len(), 1);
        assert!(
            std::fs::read_to_string(ctrl.join("perms.log"))
                .unwrap_or_default()
                .trim()
                .is_empty(),
            "R22-03: peer must have 0 receipts while paused"
        );

        // Unblock peer -> original reject arrives (count == 1).
        std::fs::write(ctrl.join("unblock_r22_03"), "1").expect("unblock");
        let dl_u = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_u {
            if std::fs::read_to_string(ctrl.join("perms.log"))
                .unwrap_or_default()
                .lines()
                .count()
                >= 1
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Same-ID retry MUST settle locally with Ok(()) and strictly 1 peer receipt!
        orch.resolve_permission(aid, req_id.clone(), "deny".into())
            .await
            .expect("R22-03: retry after late delivery must succeed");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        assert!(orch.list_pending_permissions(Some(aid)).await.is_empty());
        let reject_count = std::fs::read_to_string(ctrl.join("perms.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "R22_PERM_PAUSE:reject")
            .count();
        assert_eq!(
            reject_count, 1,
            "R22-03: peer must receive strictly 1 reject across timeout + retry!"
        );

        std::fs::write(ctrl.join("finish_perm_turn"), "1").expect("finish");
        let _ = orch.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================================
    // 4. R22-04 (P1): (a) Crash window after peer receipt with ZERO local journal & SQLite
    //    commit -> cold restart reconciles via shim ledger (`pending=0, resolved=1, peer=1`);
    //    (b) journal rename failure fails closed BEFORE writing (`peer=0`) and recovers cleanly.
    // =========================================================================================
    {
        // (a) Crash window before post-delivery journal & SQLite commit.
        let aid = "ag_r22_04a";
        let ctrl = home_dir.join("ctrl_r22_04a");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r22_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_04a")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_04a", 2)
            .expect("cur");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r22_04a");

        orch.send_prompt(aid, "R22_PERM_CRASHWIN".into())
            .await
            .expect("send perm");
        let mut req_id = String::new();
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_p {
            if let Some(p) = orch.list_pending_permissions(Some(aid)).await.first() {
                req_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!req_id.is_empty());

        // Fail SQLite DELETE so local commit fails after peer receives reject.
        let raw_store = OrbitStore::open(&db_path).expect("raw");
        raw_store
            .execute_raw_sql_batch(
                "CREATE TRIGGER trig_r22_04a_fail_del
                     BEFORE DELETE ON pending_permission_requests
                     WHEN OLD.agent_id = 'ag_r22_04a'
                     BEGIN
                         SELECT RAISE(ABORT, 'injected_r22_04a_del_fail');
                     END;",
            )
            .expect("trigger");
        let res_fail = orch
            .resolve_permission(aid, req_id.clone(), "deny".into())
            .await;
        assert!(res_fail.is_err(), "R22-04a: SQLite failure must return Err");

        // Wipe the entire journal dir to simulate crashing strictly between peer receipt and
        // local journal creation!
        let _ = std::fs::remove_dir_all(home_dir.join("permission-delivery-journal"));
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        raw_store
            .execute_raw_sql_batch("DROP TRIGGER trig_r22_04a_fail_del;")
            .expect("drop trigger");
        drop(raw_store);

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        assert!(
            orch2.list_pending_permissions(Some(aid)).await.is_empty(),
            "R22-04a: cold restart must reconcile via shim WriteIdempotencyLedger to pending=0"
        );
        assert!(
            store2
                .list_pending_permission_requests(Some(aid))
                .expect("sql pending")
                .is_empty()
        );
        assert_eq!(
            store2
                .list_resolved_permission_requests_for_generation(aid, "gen_r22_04a")
                .expect("sql resolved")
                .len(),
            1
        );
        let peer_4a = std::fs::read_to_string(ctrl.join("perms.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "R22_PERM_CRASHWIN:reject")
            .count();
        assert_eq!(
            peer_4a, 1,
            "R22-04a: strictly 1 peer receipt after crash window!"
        );
        std::fs::write(ctrl.join("finish_perm_turn"), "1").expect("finish");
        let _ = orch2.stop_and_wait_driver(aid).await;
        kill_shim_path(&sock, shim_task).await;

        // (b) Pre-send journal rename failure propagates Err BEFORE writing to peer.
        let aid_b = "ag_r22_04b";
        let ctrl_b = home_dir.join("ctrl_r22_04b");
        let sock_b = orch2.shim_socket_path("a", aid_b).expect("sock b");
        let shim_b = spawn_real_acp_shim(aid_b, &ctrl_b, &sock_b);
        wait_sock(&sock_b).await;
        drop(init_acp_shim(&sock_b).await);
        let ag_b = mk_agent(aid_b);
        store2
            .upsert_agent(&ag_b, Some("r22_sess_1"))
            .expect("upsert b");
        store2
            .reset_agent_shim_generation(aid_b, "gen_r22_04b")
            .expect("gen b");
        store2
            .set_agent_shim_cursor_for_generation(aid_b, "gen_r22_04b", 2)
            .expect("cur b");
        let gb = orch2.bump_generation(aid_b).await;
        orch2
            .spawn_and_wire_driver(
                &ag_b,
                std::path::PathBuf::from("true"),
                Some("r22_sess_1".into()),
                None,
                false,
                None,
                true,
                gb,
            )
            .await
            .expect("attach 4b");
        orch2
            .send_prompt(aid_b, "R22_PERM_RENAME".into())
            .await
            .expect("send 4b");
        let mut req_b = String::new();
        let dl_b = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_b {
            if let Some(p) = orch2.list_pending_permissions(Some(aid_b)).await.first() {
                req_b = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!req_b.is_empty());
        let blocker = orch2.permission_delivery_journal_path(aid_b, &req_b);
        std::fs::create_dir_all(&blocker).expect("block rename with dir");
        let rename_err = orch2
            .resolve_permission(aid_b, req_b.clone(), "deny".into())
            .await;
        assert!(
            rename_err.is_err(),
            "R22-04b: journal rename failure must propagate Err before writing"
        );
        assert!(
            std::fs::read_to_string(ctrl_b.join("perms.log"))
                .unwrap_or_default()
                .trim()
                .is_empty(),
            "R22-04b: 0 bytes written to peer when pre-send journal rename fails"
        );
        assert_eq!(orch2.list_pending_permissions(Some(aid_b)).await.len(), 1);
        std::fs::remove_dir_all(&blocker).expect("unblock rename");
        orch2
            .resolve_permission(aid_b, req_b.clone(), "deny".into())
            .await
            .expect("R22-04b: succeeds cleanly once journal is writable");
        tokio::time::sleep(std::time::Duration::from_millis(80)).await;
        assert_eq!(
            std::fs::read_to_string(ctrl_b.join("perms.log"))
                .unwrap_or_default()
                .lines()
                .filter(|l| *l == "R22_PERM_RENAME:reject")
                .count(),
            1
        );
        std::fs::write(ctrl_b.join("finish_perm_turn"), "1").expect("finish b");
        let _ = orch2.stop_and_wait_driver(aid_b).await;
        kill_shim_path(&sock_b, shim_b).await;
    }

    // =========================================================================================
    // 5. R22-05 (P1): Hot-upgrade keeping pre-R22 baseline `5333c070` AttachAck (omitting
    //    `write_stdin_ack_supported`) -> fails fast BEFORE sending any byte, preserves shim!
    // =========================================================================================
    {
        let aid = "ag_r22_05_legacy";
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let _ = std::fs::remove_file(&sock);
        let listener = ShimListener::bind(&sock).await.expect("bind legacy");
        let writes_seen = Arc::new(AtomicUsize::new(0));
        let writes_bg = Arc::clone(&writes_seen);
        let srv = tokio::spawn(async move {
            loop {
                let Ok(stream) = listener.accept().await else {
                    break;
                };
                let writes_c = Arc::clone(&writes_bg);
                tokio::spawn(async move {
                    let (rh, mut wh) = stream.into_split();
                    let mut lines = BufReader::new(rh).lines();
                    while let Ok(Some(raw)) = lines.next_line().await {
                        if raw.contains("\"attach\"") {
                            // Exact pre-R22 baseline `5333c070` AttachAck (no capability fields).
                            let ack = r#"{"type":"attach_ack","latest_seq":3,"earliest_buffered_seq":1,"dispatched_prompts":[],"prompt_tracking":true,"tracking_truncated":false}"#;
                            let _ = wh.write_all(format!("{ack}\n").as_bytes()).await;
                            if !raw.contains("\"read_only\":true") {
                                let perm_line = serde_json::json!({
                                    "jsonrpc": "2.0",
                                    "id": "perm20",
                                    "method": "session/request_permission",
                                    "params": {
                                        "sessionId": "r22_sess_legacy",
                                        "toolCall": {"toolCallId": "tc_p20", "kind": "read", "title": "Legacy perm"},
                                        "options": [
                                            {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                                            {"optionId": "reject", "name": "Reject", "kind": "reject_once"}
                                        ]
                                    }
                                })
                                .to_string();
                                let frame =
                                    serde_json::to_string(&orbit_shim::ShimFrame::StdoutLine {
                                        seq: Some(3),
                                        line: perm_line,
                                    })
                                    .expect("ser");
                                let _ = wh.write_all(format!("{frame}\n").as_bytes()).await;
                            }
                            let _ = wh.flush().await;
                        } else if raw.contains("\"write_stdin\"") {
                            writes_c.fetch_add(1, Ordering::SeqCst);
                        }
                    }
                });
            }
        });

        let ag = mk_agent(aid);
        store
            .upsert_agent(&ag, Some("r22_sess_legacy"))
            .expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_05")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_05", 2)
            .expect("cur");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_legacy".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach legacy shim");

        let mut req_id = String::new();
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_p {
            if let Some(p) = orch.list_pending_permissions(Some(aid)).await.first() {
                req_id = p.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!req_id.is_empty(), "R22-05: perm20 must hydrate");

        for attempt in 1..=2 {
            let t0 = tokio::time::Instant::now();
            let err = orch
                .resolve_permission(aid, req_id.clone(), "deny".into())
                .await
                .expect_err("R22-05: baseline shim must fail fast before writing");
            assert!(
                t0.elapsed() < std::time::Duration::from_millis(800),
                "R22-05 attempt {attempt}: must not hang 4s, took {:?}",
                t0.elapsed()
            );
            assert!(
                err.to_string().contains("predates pipe write-ack"),
                "R22-05 attempt {attempt}: unexpected error {err}"
            );
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert_eq!(
            writes_seen.load(Ordering::SeqCst),
            0,
            "R22-05: ZERO WriteStdin frames may be sent to pre-R22 shim"
        );
        assert_eq!(orch.list_pending_permissions(Some(aid)).await.len(), 1);
        assert!(
            orch.live_agents.read().await.contains_key(aid),
            "R22-05: surviving legacy shim driver must remain attached"
        );

        detach_daemon_keep_shim(orch, aid).await;
        srv.abort();
        let _ = std::fs::remove_file(&sock);
    }

    // =========================================================================================
    // 6. R22-06 (P1): Notice INSERT failure during ring-evicted legacy ambiguity detection ->
    //    atomic rollback + Err propagation -> recovery commits 1 Notice -> pre-existing
    //    half-committed marker self-heals to 1 Notice across repeated restarts!
    // =========================================================================================
    {
        let aid = "ag_r22_06";
        let ctrl = home_dir.join("ctrl_r22_06");
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r22_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, "gen_r22_06")
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, "gen_r22_06", 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r22_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach r22_06");

        orch.send_prompt(aid, "R22_06_AMBIG".into())
            .await
            .expect("send ambig");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut active_tid = String::new();
        while tokio::time::Instant::now() < dl_p {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 20).expect("tl");
            if let Some(ev) = evs.iter().find(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, .. } if text == "AAA-prefix"
                )
            }) {
                active_tid = ev.turn_id.clone().unwrap_or_default();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(!active_tid.is_empty());

        // Evict frame 3 from the 256-frame ring via 270 non-text frames.
        std::fs::write(ctrl.join("emit_270_nontext"), "1").expect("emit 270");
        let dl_ev = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ev {
            if store.get_agent_shim_cursor(aid).unwrap_or(0) >= 273 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        // Release final chunk (frame 274) and wait for shim to buffer it.
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);

        // Rewrite open row to pre-R18 legacy unsequenced format (`source_shim_seq = 0`,
        // `source_shim_gen = ''`) AND set cursor to 272 while frame 273+ is in ring,
        // AND install trigger failing Notice INSERT!
        let raw_store = OrbitStore::open(&db_path).expect("raw");
        let item_id = format!("acp_msg_{active_tid}_1");
        let ambig_payload = serde_json::to_string(&TimelinePayload::AssistantMessage {
            item_id: item_id.clone(),
            text: "AAA-final".into(),
            streaming: true,
        })
        .expect("ser")
        .replace('\'', "''");
        raw_store
            .execute_raw_sql_batch(&format!(
                "UPDATE timeline_events
                     SET source_shim_seq = 0, first_source_shim_seq = 0, source_shim_gen = '', payload_json = '{ambig_payload}'
                     WHERE agent_id = '{aid}' AND coalesce_key = 'item_id:{item_id}';
                     UPDATE host_kv SET value_json = '272' WHERE key = 'shim_cursor:{aid}';"
            ))
            .expect("legacy downgrade");
        std::fs::write(ctrl.join("emit_final_only"), "1").expect("emit final");
        for _ in 0..80 {
            if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                && st.latest_seq.unwrap_or(0) >= 274
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        raw_store
            .execute_raw_sql_batch(
                "CREATE TRIGGER trig_r22_06_fail_notice
                     BEFORE INSERT ON timeline_events
                     WHEN NEW.agent_id = 'ag_r22_06' AND NEW.event_type = 'notice'
                     BEGIN
                         SELECT RAISE(ABORT, 'injected_r22_06_notice_fail');
                     END;",
            )
            .expect("create notice trigger");

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        let fail_attach = orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r22_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await;
        assert!(
            fail_attach.is_err(),
            "R22-06: Notice INSERT failure MUST propagate Err out of cold reattach"
        );
        assert!(
            store2.list_ambiguous_legacy_segments(aid).is_empty(),
            "R22-06: failed atomic ambiguity commit MUST roll back marker"
        );
        detach_daemon_keep_shim(orch2, aid).await;
        drop(store2);

        // Drop fault trigger and reattach -> commits flag + preserved + 1 Notice!
        raw_store
            .execute_raw_sql_batch("DROP TRIGGER trig_r22_06_fail_notice;")
            .expect("drop notice trigger");
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get").expect("ag");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r22_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("R22-06: recovery reattach succeeds");
        let count_notices = |st: &OrbitStore| -> usize {
            st.fetch_timeline_since(aid, 0, 100)
                .expect("tl")
                .0
                .iter()
                .filter(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::Notice { message, .. }
                            if message.contains("[reattach_legacy_reconcile_required]")
                    )
                })
                .count()
        };
        assert!(
            store3
                .list_ambiguous_legacy_segments(aid)
                .contains(&item_id)
        );
        assert_eq!(count_notices(&store3), 1, "R22-06: must have 1 Notice");

        // Simulate pre-existing half-committed DB (marker present, Notice missing) ->
        // cold reattach self-heals to 1 Notice, and a 2nd restart keeps it at 1!
        detach_daemon_keep_shim(orch3, aid).await;
        drop(store3);
        raw_store
            .execute_raw_sql_batch(&format!(
                "DELETE FROM timeline_events WHERE agent_id = '{aid}' AND event_type = 'notice';"
            ))
            .expect("delete notice");
        drop(raw_store);

        for restart_idx in 1..=2 {
            let (st_h, orch_h) = build_orch(&db_path, &home_dir).await;
            let ag_h = st_h.get_agent(aid).expect("get").expect("ag");
            let gh = orch_h.bump_generation(aid).await;
            orch_h
                .spawn_and_wire_driver(
                    &ag_h,
                    std::path::PathBuf::from("true"),
                    Some("r22_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    gh,
                )
                .await
                .expect("self-heal reattach");
            assert_eq!(
                count_notices(&st_h),
                1,
                "R22-06 self-heal restart {restart_idx}: must have strictly 1 Notice"
            );
            detach_daemon_keep_shim(orch_h, aid).await;
        }
        kill_shim_path(&sock, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 23 full real-shim + deterministic-peer regression suite covering BOTH findings:
/// - R23-01 (P0): Normal prompt write-ack timeout (`WriteAckTimedOut`) -> late delivery
///   across `{direct send, protective flush} x {reply before retry, reply after retry}` +
///   subsequent turn E + cold reattach (plus healthy control), proving `DDD-final` always
///   lands under turn D (`streaming = false`) and NEVER misattributes to prior turn A.
/// - R23-02 (P1): Already-settled permission retries after cold recovery (both pre-commit
///   crash window AND journal-rename + SQLite-DELETE double failure) return idempotent
///   `Ok(())` on matching canonical decision (0 peer writes, 0 journals) and explicit
///   non-retryable conflict `Err` on conflicting decision.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r23_01_and_r23_02_late_prompt_delivery_turn_attribution_and_idempotent_resolved_permission_retry()
 {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec};
    use std::collections::HashMap;

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r23_{short}"));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r23-peer".into(),
            name: "R23 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R23-01 & R23-02".into(),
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
    .expect("reg acp r23");

    let peer_script = home_dir.join("r23_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")
perm_log = os.path.join(ctrl, "perm_responses.log")
d_emitted_flag = os.path.join(ctrl, "d_emitted")

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def wait_file(name, timeout=15.0):
    p = os.path.join(ctrl, name)
    dl = time.time() + timeout
    while not os.path.exists(p) and time.time() < dl:
        time.sleep(0.02)
    return os.path.exists(p)

def send_chunk(text):
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "r23_sess_1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text},
            },
        },
    })

def end_turn(rid):
    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})

def read_line_paused():
    pause_p = os.path.join(ctrl, "pause_stdin")
    unpause_p = os.path.join(ctrl, "unpause_stdin")
    while os.path.exists(pause_p) and not os.path.exists(unpause_p):
        time.sleep(0.02)
    return sys.stdin.buffer.readline()

active_perm_prompt_id = None
while True:
    raw = read_line_paused()
    if not raw:
        break
    line = raw.decode("utf-8", errors="replace").strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r23_sess_1"}})
    elif method == "session/prompt":
        blocks = msg.get("params", {}).get("prompt", [])
        text = "".join(b.get("text", "") for b in blocks if isinstance(b, dict)).strip()
        with open(prompts_log, "a") as f:
            f.write(text + "\n")
            f.flush()
        if text == "PROMPT_A":
            send_chunk("AAA-final")
            end_turn(rid)
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                with open(os.path.join(ctrl, "paused_ready"), "w") as f:
                    f.write("1")
                    f.flush()
                wait_file("unpause_stdin", 20.0)
        elif text == "PROMPT_D":
            if os.path.exists(os.path.join(ctrl, "hold_d_reply")):
                wait_file("release_d_reply", 15.0)
            send_chunk("DDD-final")
            end_turn(rid)
            with open(d_emitted_flag, "w") as f:
                f.write("1")
                f.flush()
        elif text == "PROMPT_E":
            send_chunk("EEE-final")
            end_turn(rid)
        elif text == "PROMPT_PERM20":
            active_perm_prompt_id = rid
            emit({
                "jsonrpc": "2.0",
                "id": 20,
                "method": "session/request_permission",
                "params": {
                    "sessionId": "r23_sess_1",
                    "toolCall": {
                        "toolCallId": "tc_perm20",
                        "title": "Run shell command",
                        "kind": "execute",
                        "rawInput": {"command": "echo perm20"},
                    },
                    "options": [
                        {"optionId": "opt_allow", "kind": "allow_once", "name": "Allow"},
                        {"optionId": "opt_reject", "kind": "reject_once", "name": "Deny"},
                    ],
                },
            })
        else:
            send_chunk("OK:" + text)
            end_turn(rid)
    elif method is None and rid == 20:
        with open(perm_log, "a") as f:
            f.write(json.dumps(msg) + "\n")
            f.flush()
        if active_perm_prompt_id is not None:
            send_chunk("PERM20-done")
            end_turn(active_perm_prompt_id)
            active_perm_prompt_id = None
"#,
    )
    .expect("write peer script");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r23".into(),
        title: "R23 Workspace".into(),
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
        workspace_id: "ws_r23".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r23-peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r23".into(),
                "tok".into(),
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
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r23_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
    let kill_shim_path = |sock: &std::path::Path, handle: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        async move {
            if let Ok(mut c) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = c.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            handle.abort();
            let _ = handle.await;
            let _ = std::fs::remove_file(&s);
            let _ = std::fs::remove_file(orbit_shim::pid_file_path(&s));
        }
    };

    // =========================================================================================
    // 1. R23-01 (P0): All 4 combinations of {direct, protective_flush} x {reply_before_retry,
    //    reply_after_retry} + subsequent turn E + cold reattach!
    // =========================================================================================
    let cases = [
        ("ag_r23_dir_bef", false, true),
        ("ag_r23_dir_aft", false, false),
        ("ag_r23_fls_bef", true, true),
        ("ag_r23_fls_aft", true, false),
    ];
    for (aid, is_flush, reply_before_retry) in cases {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r23_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r23_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");

        // Tell peer to pause reading stdin immediately after finishing turn A!
        std::fs::write(ctrl.join("pause_after_a"), "1").expect("pause_after_a");
        if !reply_before_retry {
            std::fs::write(ctrl.join("hold_d_reply"), "1").expect("hold d reply");
        }
        // Complete turn A cleanly.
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
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            let a_done = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "AAA-final"
                )
            });
            if a_done
                && ctrl.join("paused_ready").exists()
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            ctrl.join("paused_ready").exists(),
            "R23-01 ({aid}): peer must be paused after turn A"
        );
        let (evs_a, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl A");
        let turn_a = evs_a
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn A id");

        // Fill OS pipe buffer while peer is paused before reading stdin so the next prompt
        // write hits the 4s `WriteAckTimedOut` while staying `InFlight`.
        {
            let pad = "Z".repeat(32 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r23/backpressure_pad",
                "params": { "pad": pad }
            })
            .to_string();
            let c_pad = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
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

        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let first_err = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, "PROMPT_D", "PROMPT_D", &[])
                .expect("enqueue D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(
            first_err.is_err(),
            "R23-01 ({aid}): first write under full pipe MUST fail with WriteAckTimedOut"
        );
        let peer_d_before = std::fs::read_to_string(ctrl.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "PROMPT_D")
            .count();
        assert_eq!(
            peer_d_before, 0,
            "R23-01 ({aid}): peer must have 0 D before unpause"
        );
        assert!(
            !store
                .has_user_prompt_message_id(aid, &msg_id_d)
                .expect("has prompt"),
            "R23-01 ({aid}): D UserPrompt must NOT exist before confirmation"
        );
        if is_flush {
            assert_eq!(
                store
                    .get_agent(aid)
                    .expect("get")
                    .expect("ag")
                    .queued_prompts
                    .len(),
                1,
                "R23-01 ({aid}): queue must stay 1 on uncertain timeout"
            );
        }

        // Unpause stdin -> peer receives D strictly once; shim records QueryDispatched == 1.
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause stdin");
        let dl_recv = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_recv {
            let d_cnt = std::fs::read_to_string(ctrl.join("prompts.log"))
                .unwrap_or_default()
                .lines()
                .filter(|l| *l == "PROMPT_D")
                .count();
            let ready = if reply_before_retry {
                d_cnt == 1 && ctrl.join("d_emitted").exists()
            } else {
                d_cnt == 1
            };
            if ready
                && let Ok(qst) =
                    ShimClient::query_dispatched_prompts(&sock, std::slice::from_ref(&msg_id_d))
                        .await
                && qst
                    .dispatched_prompts
                    .iter()
                    .any(|r| r.message_id == msg_id_d)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        if reply_before_retry {
            // Give ingest_task a beat to consume the early peer frames before retry arrives!
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        }

        // Same-ID retry succeeds and commits UserPrompt(D) + replays/receives DDD-final under D!
        if is_flush {
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
                .expect("R23-01: protective flush retry must succeed");
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("R23-01: direct send retry must succeed");
        }

        if !reply_before_retry {
            std::fs::write(ctrl.join("release_d_reply"), "1").expect("release d reply");
        }

        // Wait for D to finish cleanly and return to Idle.
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_d {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl D");
            let d_done = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "DDD-final"
                )
            });
            if d_done
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Send follow-up turn E and wait for E to complete.
        orch.send_prompt_with_options(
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
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl E");
            let e_done = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage {
                        text,
                        streaming: false,
                        ..
                    } if text == "EEE-final"
                )
            });
            if e_done
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Detach daemon keeping shim alive, then cold reattach and verify durability!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r23_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach after E");
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;

        let peer_d_final = std::fs::read_to_string(ctrl.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "PROMPT_D")
            .count();
        assert_eq!(
            peer_d_final, 1,
            "R23-01 ({aid}): peer must receive D strictly ONCE"
        );

        let (evs_final, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_d = evs_final
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D id");
        let turn_e = evs_final
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_E" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn E id");
        assert_ne!(turn_a, turn_d);
        assert_ne!(turn_d, turn_e);

        let replies_for = |tid: &str| -> Vec<(String, String, bool)> {
            evs_final
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(tid))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                    } => Some((item_id.clone(), text.clone(), *streaming)),
                    _ => None,
                })
                .collect()
        };
        let rep_a = replies_for(&turn_a);
        let rep_d = replies_for(&turn_d);
        let rep_e = replies_for(&turn_e);
        assert_eq!(
            rep_a.len(),
            1,
            "R23-01 ({aid}): turn A must have ONLY AAA-final, got {rep_a:?}"
        );
        assert_eq!(rep_a[0].1, "AAA-final");
        assert!(
            !rep_a[0].2,
            "R23-01 ({aid}): AAA-final must be streaming=false"
        );
        assert_eq!(
            rep_d.len(),
            1,
            "R23-01 ({aid}): turn D must have strictly 1 DDD-final, got {rep_d:?}"
        );
        assert_eq!(rep_d[0].1, "DDD-final");
        assert!(
            !rep_d[0].2,
            "R23-01 ({aid}): DDD-final must be streaming=false"
        );
        assert_eq!(
            rep_d[0].0,
            format!("acp_msg_{turn_d}_1"),
            "R23-01 ({aid}): DDD-final item_id must belong to turn D"
        );
        assert_eq!(
            rep_e.len(),
            1,
            "R23-01 ({aid}): turn E must have strictly 1 EEE-final, got {rep_e:?}"
        );
        assert_eq!(rep_e[0].1, "EEE-final");
        assert!(
            !rep_e[0].2,
            "R23-01 ({aid}): EEE-final must be streaming=false"
        );

        let user_d_seq = evs_final
            .iter()
            .find(|e| {
                matches!(&e.payload, TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D")
            })
            .map(|e| e.seq)
            .expect("user D seq");
        let reply_d_seq = evs_final
            .iter()
            .find(|e| {
                matches!(&e.payload, TimelinePayload::AssistantMessage { text, .. } if text == "DDD-final")
            })
            .map(|e| e.seq)
            .expect("reply D seq");
        assert!(
            user_d_seq < reply_d_seq,
            "R23-01 ({aid}): UserPrompt(D) seq {user_d_seq} must precede DDD-final seq {reply_d_seq}"
        );

        let ag_after = store2.get_agent(aid).expect("get").expect("ag");
        assert!(ag_after.queued_prompts.is_empty());
        assert_eq!(ag_after.status, AgentStatus::Idle);
        let shim_latest = ShimClient::query_reattach_state(&sock)
            .await
            .expect("shim state")
            .latest_seq
            .unwrap_or(0);
        assert_eq!(
            store2.get_agent_shim_cursor(aid),
            Some(shim_latest),
            "R23-01 ({aid}): WAL cursor must equal shim latest_seq after cold reattach"
        );

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    // =========================================================================================
    // 2. R23-02 (P1): Already-settled permission retries after cold recovery (both crash
    //    window AND journal-rename + SQLite-DELETE double failure) -> 2 same-decision retries
    //    return `Ok(())` (peer=1, 0 journals), conflicting decision returns explicit terminal
    //    conflict error without `(retryable)`!
    // =========================================================================================
    for (aid, mode_label) in [
        ("ag_r23_02_crash", "crash_window"),
        ("ag_r23_02_dbl", "rename_and_sqlite_fail"),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r23_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r23_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach perm");

        orch.send_prompt(aid, "PROMPT_PERM20".into())
            .await
            .expect("send perm20");
        let dl_p = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut req_id = String::new();
        while tokio::time::Instant::now() < dl_p {
            let pend = store
                .list_pending_permission_requests(Some(aid))
                .expect("pend");
            if let Some(first) = pend.first() {
                req_id = first.request_id.clone();
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            !req_id.is_empty(),
            "R23-02 ({mode_label}): perm20 must be pending"
        );

        let raw_store = OrbitStore::open(&db_path).expect("raw");
        if mode_label == "crash_window" {
            // Simulate daemon crash right after peer received `reject` (before local SQLite
            // commit / post-delivery journal update): block SQLite DELETE so first call delivers
            // to peer, then drop trigger and crash-reattach!
            raw_store
                .execute_raw_sql_batch(&format!(
                    "CREATE TRIGGER trig_r23_02_fail_del_{aid}
                         BEFORE DELETE ON pending_permission_requests
                         WHEN OLD.agent_id = '{aid}'
                         BEGIN
                             SELECT RAISE(ABORT, 'injected_r23_02_crash_window');
                         END;"
                ))
                .expect("create del trigger");
            let first_res = orch
                .resolve_permission(aid, req_id.clone(), "deny".into())
                .await;
            assert!(
                first_res.is_err(),
                "first resolve fails before SQLite commit"
            );
            // Remove the delivered journal to mimic crashing BEFORE post-delivery journal write
            // (leaving only pending_delivery / shim ledger evidence).
            let j_path = orch.permission_delivery_journal_path(aid, &req_id);
            let _ = std::fs::remove_file(&j_path);
            detach_daemon_keep_shim(orch, aid).await;
            drop(store);
            raw_store
                .execute_raw_sql_batch(&format!("DROP TRIGGER trig_r23_02_fail_del_{aid};"))
                .expect("drop trigger");
        } else {
            // Double failure: pre-send intent saved, then BOTH journal rename AND SQLite DELETE
            // fail -> remove journal & drop trigger -> cold recover via shim ledger!
            raw_store
                .execute_raw_sql_batch(&format!(
                    "CREATE TRIGGER trig_r23_02_fail_del_{aid}
                         BEFORE DELETE ON pending_permission_requests
                         WHEN OLD.agent_id = '{aid}'
                         BEGIN
                             SELECT RAISE(ABORT, 'injected_r23_02_sql_fail');
                         END;"
                ))
                .expect("create del trigger");
            let first_res = orch
                .resolve_permission(aid, req_id.clone(), "deny".into())
                .await;
            assert!(first_res.is_err());
            let j_path = orch.permission_delivery_journal_path(aid, &req_id);
            let _ = std::fs::remove_file(&j_path);
            detach_daemon_keep_shim(orch, aid).await;
            drop(store);
            raw_store
                .execute_raw_sql_batch(&format!("DROP TRIGGER trig_r23_02_fail_del_{aid};"))
                .expect("drop trigger");
        }
        drop(raw_store);

        // Cold reattach settles locally via surviving shim ledger (`resolved=1, pending=0`).
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let _ = orch2.reattach_or_recover_agents().await;
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        assert!(
            store2
                .list_pending_permission_requests(Some(aid))
                .expect("pend")
                .is_empty(),
            "R23-02 ({mode_label}): pending must be 0 after recovery"
        );
        assert_eq!(
            store2
                .get_resolved_permission_decision(aid, &req_id)
                .expect("dec")
                .as_deref(),
            Some("deny"),
            "R23-02 ({mode_label}): resolved decision must be `deny`"
        );
        assert!(
            orch2
                .list_disk_permission_delivery_journal(Some(aid))
                .is_empty(),
            "R23-02 ({mode_label}): delivery journal must be empty after recovery"
        );

        // Two consecutive old-client retries with same `(aid, req_id)` & matching decision!
        orch2
            .resolve_permission(aid, req_id.clone(), "deny".into())
            .await
            .expect("R23-02: 1st same-decision retry MUST return Ok(())");
        orch2
            .resolve_permission(aid, req_id.clone(), "reject".into())
            .await
            .expect("R23-02: 2nd same-decision retry MUST return Ok(())");

        let peer_perm_count = std::fs::read_to_string(ctrl.join("perm_responses.log"))
            .unwrap_or_default()
            .lines()
            .count();
        assert_eq!(
            peer_perm_count, 1,
            "R23-02 ({mode_label}): peer must receive strictly 1 permission response"
        );
        assert!(
            orch2
                .list_disk_permission_delivery_journal(Some(aid))
                .is_empty(),
            "R23-02 ({mode_label}): idempotent retries must create 0 journal files"
        );

        // Conflicting decision retry -> explicit non-retryable terminal conflict error!
        let conflict_allow = orch2
            .resolve_permission(aid, req_id.clone(), "allow".into())
            .await
            .expect_err("R23-02: conflicting `allow` retry MUST fail");
        let conflict_msg = conflict_allow.to_string();
        assert!(
            conflict_msg.contains("conflicting decision"),
            "R23-02 ({mode_label}): expected explicit conflict error, got `{conflict_msg}`"
        );
        assert!(
            !conflict_msg.contains("(retryable)"),
            "R23-02 ({mode_label}): terminal conflict MUST NOT be marked retryable: `{conflict_msg}`"
        );
        let conflict_always = orch2
            .resolve_permission(aid, req_id.clone(), "allow_always".into())
            .await
            .expect_err("R23-02: conflicting `allow_always` retry MUST fail");
        assert!(
            conflict_always.to_string().contains("conflicting decision")
                && !conflict_always.to_string().contains("(retryable)"),
            "R23-02 ({mode_label}): allow_always conflict must be non-retryable: {}",
            conflict_always
        );

        let peer_perm_after_conflict = std::fs::read_to_string(ctrl.join("perm_responses.log"))
            .unwrap_or_default()
            .lines()
            .count();
        assert_eq!(
            peer_perm_after_conflict, 1,
            "R23-02 ({mode_label}): conflicting retries must send 0 extra bytes to peer"
        );

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// Round 24 full real-shim + deterministic-peer regression suite covering BOTH P0 findings:
/// - R24-01 (P0): Submitting a new prompt E while earlier prompt D is timed-out/uncertain
///   (`WriteAckTimedOut`) strictly serializes E behind D (both direct send and protective
///   flush) so A, D, and E each end with their own unique finalized `AAA-final`, `DDD-final`,
///   and `EEE-final` (never concatenated `DDD-finalEEE-final`), even after cold reattach.
/// - R24-02 (P0): A late async tool event from turn A at frame 5 while D is `InFlight` (and
///   later `dispatched_after_seq == 5`) stays attributed to turn A (online + cold reattach)
///   and NEVER promotes D or clears the queue; retrying D while `InFlight` attaches and returns
///   `Err` keeping queue=1 and 0 `UserPrompt(D)`; closing child stdin (`Failed(Broken pipe)`)
///   and retrying D returns explicit `Err(Broken pipe)` keeping queue=1, 0 `UserPrompt(D)`,
///   and status `Idle`.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r24_01_and_r24_02_uncertain_send_serialization_and_late_frame_ledger_gating() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, ShimWriteStatus};
    use std::collections::HashMap;

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r24_{short}"));
    let work_dir = home_dir.join("w");
    std::fs::create_dir_all(&work_dir).expect("mkdir work");
    let db_path = home_dir.join("orbit.db");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r24-peer".into(),
            name: "R24 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R24-01 & R24-02".into(),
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
    .expect("reg acp r24");

    let peer_script = home_dir.join("r24_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, threading, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")
emit_lock = threading.Lock()

def emit(obj):
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def send_chunk(text):
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "r24_sess_1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text},
            },
        },
    })

def end_turn(rid):
    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})

def bg_watcher():
    tool_sent = False
    stdin_closed = False
    while True:
        if not tool_sent and os.path.exists(os.path.join(ctrl, "emit_late_a_tool")):
            tool_sent = True
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r24_sess_1",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tc_late_from_a",
                        "title": "Late async tool from A",
                        "kind": "execute",
                        "status": "completed",
                        "rawInput": {"command": "echo late_a"},
                        "rawOutput": "late_a_done",
                    },
                },
            })
            with open(os.path.join(ctrl, "late_a_tool_emitted"), "w") as f:
                f.write("1")
                f.flush()
        if not stdin_closed and os.path.exists(os.path.join(ctrl, "close_stdin_keep_alive")):
            stdin_closed = True
            try:
                os.close(0)
            except Exception:
                pass
            with open(os.path.join(ctrl, "stdin_closed_ready"), "w") as f:
                f.write("1")
                f.flush()
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        time.sleep(0.02)

threading.Thread(target=bg_watcher, daemon=True).start()

def wait_unpause():
    p = os.path.join(ctrl, "unpause_stdin")
    dl = time.time() + 30.0
    while not os.path.exists(p) and time.time() < dl:
        if os.path.exists(os.path.join(ctrl, "close_stdin_keep_alive")):
            # Stay alive forever with stdin closed until exit_now / kill.
            while not os.path.exists(os.path.join(ctrl, "exit_now")):
                time.sleep(0.05)
            os._exit(0)
        time.sleep(0.02)

while True:
    try:
        raw = sys.stdin.buffer.readline()
    except Exception:
        while not os.path.exists(os.path.join(ctrl, "exit_now")):
            time.sleep(0.05)
        break
    if not raw:
        while not os.path.exists(os.path.join(ctrl, "exit_now")):
            time.sleep(0.05)
        break
    line = raw.decode("utf-8", errors="replace").strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r24_sess_1"}})
    elif method == "session/prompt":
        blocks = msg.get("params", {}).get("prompt", [])
        text = "".join(b.get("text", "") for b in blocks if isinstance(b, dict)).strip()
        with open(prompts_log, "a") as f:
            f.write(text + "\n")
            f.flush()
        if text == "PROMPT_A":
            send_chunk("AAA-final")
            end_turn(rid)
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                with open(os.path.join(ctrl, "paused_ready"), "w") as f:
                    f.write("1")
                    f.flush()
                wait_unpause()
        elif text == "PROMPT_D":
            send_chunk("DDD-final")
            end_turn(rid)
        elif text == "PROMPT_E":
            send_chunk("EEE-final")
            end_turn(rid)
        else:
            send_chunk("OK:" + text)
            end_turn(rid)
"#,
    )
    .expect("write peer script");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r24".into(),
        title: "R24 Workspace".into(),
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
        workspace_id: "ws_r24".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r24-peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r24".into(),
                "tok".into(),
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
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r24_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
                "method": "r24/backpressure_pad",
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

    // =========================================================================================
    // 1. R24-01 (P0): Submit E while D is timed out (`InFlight`) across {direct, flush,
    //    cold-reattach-while-InFlight}, unpause stdin, retry D, wait for E, cold reattach
    //    -> A/D/E strictly separated!
    // =========================================================================================
    for (aid, is_flush, reattach_while_inflight) in [
        ("ag_r24_01_dir", false, false),
        ("ag_r24_01_fls", true, false),
        ("ag_r24_01_reattach", false, true),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (mut store, mut orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r24_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r24_sess_1".into()),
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
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("paused_ready").exists());

        fill_pipe(&sock).await;
        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let d_first = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, "PROMPT_D", "PROMPT_D", &[])
                .expect("enqueue D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(
            d_first.is_err(),
            "R24-01 ({aid}): D must time out while pipe full"
        );

        // Submit E while D is STILL uncertain (`InFlight`)! E must queue behind D (not steal turn).
        let msg_id_e = format!("u_e_{aid}");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_E".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(msg_id_e.clone()),
        )
        .await
        .expect("R24-01: E submission must succeed by queueing behind uncertain D");
        assert!(
            store
                .has_user_prompt_message_id(aid, &msg_id_e)
                .expect("has E"),
            "R24-01 ({aid}): E dispatch intent must be registered"
        );

        if reattach_while_inflight {
            // Cold-reattach to the surviving shim while D is STILL `InFlight` and E is
            // durably parked in `driver_deferred_prompts`: reattach MUST preserve D's
            // `'prepared'` row (never falsely cancel it!) and serialize E strictly behind D!
            detach_daemon_keep_shim(orch, aid).await;
            drop(store);
            let (store_r, orch_r) = build_orch(&db_path, &home_dir).await;
            let ag_r = store_r.get_agent(aid).expect("get").expect("ag");
            let gr = orch_r.bump_generation(aid).await;
            orch_r
                .spawn_and_wire_driver(
                    &ag_r,
                    std::path::PathBuf::from("true"),
                    Some("r24_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    gr,
                )
                .await
                .expect("cold reattach while InFlight");
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            assert!(
                store_r
                    .list_unverified_pending_prompt_dispatches(aid)
                    .expect("unverified")
                    .iter()
                    .any(|u| u.message_id == msg_id_d),
                "R24-01 ({aid}): cold reattach MUST NOT cancel InFlight D from pending_prompt_dispatches"
            );
            assert_eq!(
                store_r
                    .list_driver_deferred_prompts(aid)
                    .expect("deferred")
                    .len(),
                1,
                "R24-01 ({aid}): E must remain deferred behind InFlight D after cold reattach"
            );
            store = store_r;
            orch = orch_r;
        }

        // Unpause stdin -> peer receives D then E cleanly in order!
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
        let dl_de = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
        while tokio::time::Instant::now() < dl_de {
            let prompts: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
                .unwrap_or_default()
                .lines()
                .map(ToOwned::to_owned)
                .collect();
            if prompts.iter().filter(|p| *p == "PROMPT_D").count() == 1
                && prompts.iter().filter(|p| *p == "PROMPT_E").count() == 1
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Retry D with original stable ID -> commits UserPrompt(D) + replays DDD-final under D!
        if is_flush {
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
                .expect("R24-01: flush retry D must succeed");
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("R24-01: direct retry D must succeed");
        }

        // Wait for Idle + cold reattach and verify all 3 turns!
        let dl_done = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_done {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
            let has_d = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            });
            let has_e = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            });
            if has_d
                && has_e
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r24_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        let prompts_seen: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            prompts_seen,
            vec!["PROMPT_A", "PROMPT_D", "PROMPT_E"],
            "R24-01 ({aid}): peer must receive A, D, E strictly once each in order"
        );

        let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_of = |text_target: &str| -> String {
            evs.iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == text_target => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .unwrap_or_else(|| panic!("missing UserPrompt {text_target}"))
        };
        let turn_a = turn_of("PROMPT_A");
        let turn_d = turn_of("PROMPT_D");
        let turn_e = turn_of("PROMPT_E");
        let replies_for = |tid: &str| -> Vec<(String, bool)> {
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
            replies_for(&turn_a),
            vec![("AAA-final".into(), false)],
            "R24-01 ({aid}): turn A must have ONLY AAA-final(false)"
        );
        assert_eq!(
            replies_for(&turn_d),
            vec![("DDD-final".into(), false)],
            "R24-01 ({aid}): turn D must have ONLY DDD-final(false)"
        );
        assert_eq!(
            replies_for(&turn_e),
            vec![("EEE-final".into(), false)],
            "R24-01 ({aid}): turn E must have ONLY EEE-final(false) (NO DDD-finalEEE-final!)"
        );
        let shim_latest = ShimClient::query_reattach_state(&sock)
            .await
            .expect("shim state")
            .latest_seq
            .unwrap_or(0);
        assert_eq!(
            store2.get_agent_shim_cursor(aid),
            Some(shim_latest),
            "R24-01 ({aid}): WAL cursor must equal shim latest_seq"
        );
        assert!(
            store2
                .get_agent(aid)
                .expect("get")
                .expect("ag")
                .queued_prompts
                .is_empty()
        );

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R24-02 (P0): Late async tool event from A (frame 5) while D is `InFlight`:
    //    (a) Allow D to arrive (`dispatched_after_seq == 5`): tool stays on A, reply on D
    //        both online AND after cold reattach!
    //    (b) Keep backpressure & retry D (`InFlight`) -> Err, queue=1, UserPrompt(D)=0, Idle;
    //    (c) Close stdin keeping child alive (`Failed(Broken pipe)`) -> retry D -> Err,
    //        queue=1, UserPrompt(D)=0, Idle!
    // =========================================================================================
    for (aid, is_flush, allow_deliver) in [
        ("ag_r24_02_ok_dir", false, true),
        ("ag_r24_02_ok_fls", true, true),
        ("ag_r24_02_bp_dir", false, false),
        ("ag_r24_02_bp_fls", true, false),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r24_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r24_sess_1".into()),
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
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs_a, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl A");
        let turn_a = evs_a
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn A");

        fill_pipe(&sock).await;
        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let d_first = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, "PROMPT_D", "PROMPT_D", &[])
                .expect("enqueue D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(
            d_first.is_err(),
            "R24-02 ({aid}): first D write must time out"
        );

        // Emit late async completed tool event from turn A at frame 5 while D is still InFlight!
        std::fs::write(ctrl.join("emit_late_a_tool"), "1").expect("emit tool");
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_t {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_late_from_a")
            }) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let (evs_mid, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl mid");
        let late_tool_ev = evs_mid
            .iter()
            .find(|e| {
                matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_late_from_a")
            })
            .expect("late tool from A must be persisted");
        assert_eq!(
            late_tool_ev.turn_id.as_deref(),
            Some(turn_a.as_str()),
            "R24-02 ({aid}): frame 5 late tool event MUST belong to turn A, NOT D!"
        );
        assert!(
            !store
                .has_user_prompt_message_id(aid, &msg_id_d)
                .expect("has D"),
            "R24-02 ({aid}): late tool from A must NOT create UserPrompt(D)"
        );
        let w_before = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
            .await
            .expect("query write");
        assert!(
            matches!(
                w_before.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::InFlight { .. })
            ),
            "R24-02 ({aid}): D must still be InFlight, got {:?}",
            w_before.entries
        );

        if allow_deliver {
            // Unpause stdin -> D delivers with dispatched_after_seq == 5, replies at 6+7.
            std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
            let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_rec {
                let st = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
                    .await
                    .expect("query del");
                if matches!(
                    st.entries.first().map(|e| &e.status),
                    Some(ShimWriteStatus::Delivered { .. })
                ) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let st_del = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
                .await
                .expect("query del2");
            assert!(
                matches!(
                    st_del.entries.first().map(|e| &e.status),
                    Some(ShimWriteStatus::Delivered {
                        dispatched_after_seq: Some(5),
                        ..
                    })
                ),
                "R24-02 ({aid}): D must have dispatched_after_seq=5, got {:?}",
                st_del.entries
            );
            if is_flush {
                orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                    .await
                    .expect("R24-02: flush retry D after delivery must succeed");
            } else {
                orch.send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
                .expect("R24-02: direct retry D after delivery must succeed");
            }
            let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_d {
                let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
                let has_d = evs.iter().any(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                    )
                });
                if has_d
                    && store
                        .get_agent(aid)
                        .expect("get")
                        .is_some_and(|a| a.status == AgentStatus::Idle)
                {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            detach_daemon_keep_shim(orch, aid).await;
            drop(store);
            let (store2, orch2) = build_orch(&db_path, &home_dir).await;
            let ag2 = store2.get_agent(aid).expect("get").expect("ag");
            let g2 = orch2.bump_generation(aid).await;
            orch2
                .spawn_and_wire_driver(
                    &ag2,
                    std::path::PathBuf::from("true"),
                    Some("r24_sess_1".into()),
                    None,
                    false,
                    None,
                    true,
                    g2,
                )
                .await
                .expect("cold reattach");
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;

            let (evs_f, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
            let turn_d = evs_f
                .iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => {
                        e.turn_id.clone()
                    }
                    _ => None,
                })
                .expect("turn D");
            let tool_after = evs_f
                .iter()
                .find(|e| {
                    matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "tc_late_from_a")
                })
                .expect("late tool after cold reattach");
            assert_eq!(
                tool_after.turn_id.as_deref(),
                Some(turn_a.as_str()),
                "R24-02 ({aid}): after cold reattach, frame 5 tool MUST stay on turn A"
            );
            let d_replies: Vec<(String, bool)> = evs_f
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(turn_d.as_str()))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text, streaming, ..
                    } => Some((text.clone(), *streaming)),
                    _ => None,
                })
                .collect();
            assert_eq!(d_replies, vec![("DDD-final".into(), false)]);
            detach_daemon_keep_shim(orch2, aid).await;
        } else {
            // Keep backpressure active & retry D -> MUST fail, stay InFlight, queue=1, 0 UserPrompt(D)!
            let retry_inflight = if is_flush {
                orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                    .await
            } else {
                orch.send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
            };
            assert!(
                retry_inflight.is_err(),
                "R24-02 ({aid}): retry while InFlight MUST return Err, got {retry_inflight:?}"
            );
            let w_mid = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
                .await
                .expect("query inflight");
            assert!(
                matches!(
                    w_mid.entries.first().map(|e| &e.status),
                    Some(ShimWriteStatus::InFlight { .. })
                ),
                "R24-02 ({aid}): ledger must stay InFlight, got {:?}",
                w_mid.entries
            );
            assert!(
                !store
                    .has_user_prompt_message_id(aid, &msg_id_d)
                    .expect("has D")
            );
            if is_flush {
                assert_eq!(
                    store
                        .get_agent(aid)
                        .expect("get")
                        .expect("ag")
                        .queued_prompts
                        .len(),
                    1,
                    "R24-02 ({aid}): queue must stay 1 while InFlight"
                );
            }

            // Now close child stdin while keeping peer alive -> ledger transitions to Failed(Broken pipe)!
            std::fs::write(ctrl.join("close_stdin_keep_alive"), "1").expect("close stdin");
            let dl_brk = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
            while tokio::time::Instant::now() < dl_brk {
                let st = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
                    .await
                    .expect("query broken");
                if matches!(
                    st.entries.first().map(|e| &e.status),
                    Some(ShimWriteStatus::Failed { .. })
                ) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
            let st_fail = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
                .await
                .expect("query failed");
            assert!(
                matches!(
                    st_fail.entries.first().map(|e| &e.status),
                    Some(ShimWriteStatus::Failed { .. })
                ),
                "R24-02 ({aid}): ledger must become Failed after stdin close, got {:?}",
                st_fail.entries
            );

            // Retry D after BrokenPipe -> MUST return explicit Err, queue=1, 0 UserPrompt(D), Idle!
            let retry_broken = if is_flush {
                orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                    .await
            } else {
                orch.send_prompt_with_options(
                    aid,
                    "PROMPT_D".into(),
                    None,
                    Vec::new(),
                    ActiveTurnBehavior::Steer,
                    Some(msg_id_d.clone()),
                )
                .await
            };
            assert!(
                retry_broken.is_err(),
                "R24-02 ({aid}): retry after BrokenPipe MUST return Err, got {retry_broken:?}"
            );
            assert!(
                !store
                    .has_user_prompt_message_id(aid, &msg_id_d)
                    .expect("has D broken"),
                "R24-02 ({aid}): UserPrompt(D) must remain 0 after BrokenPipe"
            );
            let ag_brk = store.get_agent(aid).expect("get").expect("ag");
            assert_eq!(
                ag_brk.status,
                AgentStatus::Idle,
                "R24-02 ({aid}): agent must stay Idle (never stuck in Running(D))"
            );
            if is_flush {
                assert_eq!(
                    ag_brk.queued_prompts.len(),
                    1,
                    "R24-02 ({aid}): flush queue must stay 1 after BrokenPipe"
                );
            }
            let peer_d = std::fs::read_to_string(ctrl.join("prompts.log"))
                .unwrap_or_default()
                .lines()
                .filter(|l| *l == "PROMPT_D")
                .count();
            assert_eq!(peer_d, 0, "R24-02 ({aid}): peer must have 0 D receipts");

            detach_daemon_keep_shim(orch, aid).await;
        }
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end real-shim + deterministic ACP peer regression covering all three Round 25 fixes:
/// - `R25-01` (P0): Moving shim socket path aside on disk while keeping the live attached UDS
///   connection open STILL attributes `DDD-final` to D via in-band `QueryWriteStatus` across
///   both direct send and protective flush; AND when `QueryWriteStatus` is forced to return
///   `Unknown` (via a UDS proxy), `PendingAttributionBuffer` holds `DDD-final` fail-closed
///   (SQLite cursor pinned at 4, 0 `DDD-final` rows under A) and replays it cleanly under D
///   once the matching `D` RPC response arrives.
/// - `R25-02` (P1): When frame 5 (A's late tool event) is delayed in a UDS forwarder while D
///   delivers with `dispatched_after_seq == 5` and driver cursor is 4, retrying D with its
///   original ID FIRST (direct & flush) commits `UserPrompt(D)` & clears the queue WITHOUT
///   prematurely switching active turn, so releasing frame 5 attributes the tool strictly to A
///   and releasing D/E attributes their replies cleanly (verified across cold reattach).
/// - `R25-03` (P1): 512 KiB (direct & flush) and 128 KiB (direct) prompts blocked mid-write on
///   their own payload while the peer emits A's frame 5 and withholds D's reply (NO client
///   retry) record `dispatched_after_seq == 5` via two-phase NDJSON write + stdout sync barrier,
///   keeping the agent `Idle` and attributing frame 5 strictly to A; plus a small-prompt fast-
///   reply control confirming frame 5 attributes immediately to D.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r25_01_02_03_in_band_ledger_deferred_attribution_retry_boundary_and_large_payload() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, ShimWriteStatus};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r25_{short}"));
    let work_dir = home_dir.join("w");
    let db_path = home_dir.join("orbit.db");
    std::fs::create_dir_all(&work_dir).expect("mkdir");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r25_peer".into(),
            name: "R25 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R25-01/02/03".into(),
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
    .expect("reg acp r25");

    let peer_script = home_dir.join("r25_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def maybe_emit_late_tool_a():
    flag = os.path.join(ctrl, "emit_late_tool_a")
    if os.path.exists(flag):
        os.remove(flag)
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r25_sess_1",
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "r25_late_tool_a",
                    "title": "Late tool from A",
                    "kind": "other",
                    "status": "completed",
                    "content": [{"type": "content", "content": {"type": "text", "text": "tool-a-done"}}],
                },
            },
        })
        with open(os.path.join(ctrl, "late_tool_a_emitted"), "w") as ef:
            ef.write("1")

def wait_while_paused():
    with open(os.path.join(ctrl, "paused_ready"), "w") as pf:
        pf.write("1")
    while not os.path.exists(os.path.join(ctrl, "unpause_stdin")):
        if os.path.exists(os.path.join(ctrl, "exit_now")):
            os._exit(0)
        maybe_emit_late_tool_a()
        time.sleep(0.015)

def prompt_text_of(params):
    parts = []
    for blk in params.get("prompt", []):
        if isinstance(blk, dict) and blk.get("type") == "text":
            parts.append(blk.get("text", ""))
    return "".join(parts)

while True:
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
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r25_sess_1"}})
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
                    "sessionId": "r25_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AAA-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            if os.path.exists(os.path.join(ctrl, "pause_after_a")):
                wait_while_paused()
        elif tag == "PROMPT_D":
            if os.path.exists(os.path.join(ctrl, "hold_d_reply")):
                with open(os.path.join(ctrl, "d_received_holding"), "w") as hf:
                    hf.write("1")
                while not os.path.exists(os.path.join(ctrl, "release_d_reply")):
                    time.sleep(0.015)
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r25_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "DDD-final"}},
                },
            })
            if os.path.exists(os.path.join(ctrl, "hold_d_end")):
                with open(os.path.join(ctrl, "d_chunk_sent_holding_end"), "w") as hf:
                    hf.write("1")
                while not os.path.exists(os.path.join(ctrl, "release_d_end")):
                    time.sleep(0.015)
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        elif tag == "PROMPT_E":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r25_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r25_acp_peer.py");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r25".into(),
        title: "R25 Workspace".into(),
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
        workspace_id: "ws_r25".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r25_peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r25".into(),
                "tok".into(),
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
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r25_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
                          task: tokio::task::JoinHandle<()>| {
        let s = sock.to_path_buf();
        let cdir = ctrl.to_path_buf();
        async move {
            let _ = std::fs::write(cdir.join("unpause_stdin"), "1");
            let _ = std::fs::write(cdir.join("release_d_reply"), "1");
            let _ = std::fs::write(cdir.join("release_d_end"), "1");
            if let Ok(mut c) = ShimClient::connect_with_cursor(&s, Some(u64::MAX), false).await {
                let _ = c.kill_and_wait(std::time::Duration::from_secs(3)).await;
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), task).await;
        }
    };
    let fill_pipe = |sock: &std::path::Path| {
        let s = sock.to_path_buf();
        async move {
            let pad = "P".repeat(24 * 1024);
            let filler = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "r25/backpressure_pad",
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

    /// Lightweight programmable UDS forwarder between daemon/driver and real shim:
    /// - When `drop_query_write_status` is true: replies `supported: false` to any
    ///   `QueryWriteStatus` (both one-shot and in-band) so `R25-01` Defense #2
    ///   (`PendingAttributionBuffer`) is physically exercised under forced `Unknown`.
    /// - When `hold_stdout_from_seq` is `Some(min_seq)` and `release_notify` has not been
    ///   triggered yet: holds `StdoutLine { seq >= min_seq }` in-order without dropping
    ///   `WriteStdinAck` / `QueryWriteStatusAck`, reproducing `R25-02` deterministically!
    struct UdsProxyCfg {
        drop_query_write_status: std::sync::atomic::AtomicBool,
        hold_stdout_from_seq: std::sync::atomic::AtomicU64,
        release_tx: tokio::sync::watch::Sender<bool>,
    }
    let spawn_uds_proxy =
        |front_sock: std::path::PathBuf, back_sock: std::path::PathBuf, pcfg: Arc<UdsProxyCfg>| {
            let _ = std::fs::remove_file(&front_sock);
            let listener = UnixListener::bind(&front_sock).expect("bind proxy sock");
            tokio::spawn(async move {
                loop {
                    let Ok((client_stream, _)) = listener.accept().await else {
                        break;
                    };
                    let Ok(server_stream) = UnixStream::connect(&back_sock).await else {
                        continue;
                    };
                    let cfg_c = Arc::clone(&pcfg);
                    let mut rel_rx = pcfg.release_tx.subscribe();
                    tokio::spawn(async move {
                        let (c_read, c_write) = client_stream.into_split();
                        let (s_read, mut s_write) = server_stream.into_split();
                        let c_write = Arc::new(tokio::sync::Mutex::new(c_write));
                        let c_write_q = Arc::clone(&c_write);
                        let cfg_up = Arc::clone(&cfg_c);
                        let up = tokio::spawn(async move {
                            let mut lines = BufReader::new(c_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                if cfg_up
                                    .drop_query_write_status
                                    .load(std::sync::atomic::Ordering::Acquire)
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str())
                                        == Some("query_write_status")
                                {
                                    let qid = v.get("query_id").cloned();
                                    let mut reply = serde_json::json!({
                                        "type": "query_write_status_ack",
                                        "entries": [],
                                        "supported": false
                                    });
                                    if let Some(q) = qid
                                        && !q.is_null()
                                    {
                                        reply["query_id"] = q;
                                    }
                                    let mut encoded = reply.to_string();
                                    encoded.push('\n');
                                    let mut cw = c_write_q.lock().await;
                                    let _ = cw.write_all(encoded.as_bytes()).await;
                                    let _ = cw.flush().await;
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
                        let down = tokio::spawn(async move {
                            let mut lines = BufReader::new(s_read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let hold_seq = cfg_c
                                    .hold_stdout_from_seq
                                    .load(std::sync::atomic::Ordering::Acquire);
                                if hold_seq > 0
                                    && !*rel_rx.borrow()
                                    && let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                                    && v.get("type").and_then(|t| t.as_str()) == Some("stdout_line")
                                    && v.get("seq")
                                        .and_then(|s| s.as_u64())
                                        .is_some_and(|s| s >= hold_seq)
                                {
                                    while !*rel_rx.borrow() {
                                        if rel_rx.changed().await.is_err() {
                                            break;
                                        }
                                    }
                                }
                                let mut out = line;
                                out.push('\n');
                                let mut cw = c_write.lock().await;
                                if cw.write_all(out.as_bytes()).await.is_err() {
                                    break;
                                }
                                let _ = cw.flush().await;
                            }
                        });
                        let _ = tokio::join!(up, down);
                    });
                }
            })
        };

    // =========================================================================================
    // 1. R25-01 Defense #1 (P0): Move shim socket path aside while attached ({direct, flush})
    //    -> in-band QueryWriteStatus succeeds -> DDD-final lands on D (0 leaked to A)!
    // =========================================================================================
    for (aid, is_flush) in [("ag_r25_01_dir", false), ("ag_r25_01_fls", true)] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r25_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r25_sess_1".into()),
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
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("paused_ready").exists());

        fill_pipe(&sock).await;
        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let d_first = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, "PROMPT_D", "PROMPT_D", &[])
                .expect("enqueue D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(d_first.is_err(), "R25-01 ({aid}): D must time out");

        // Temporarily move shim socket path aside while keeping shim, peer, and UDS alive!
        let sock_aside = home_dir.join(format!("aside_{aid}.sock"));
        std::fs::rename(&sock, &sock_aside).expect("move sock aside");
        assert!(!sock.exists());

        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
        let dl_d_arr = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_d_arr {
            let st = ShimClient::query_write_status(&sock_aside, std::slice::from_ref(&msg_id_d))
                .await
                .expect("query aside");
            if matches!(
                st.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered { .. })
            ) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        // BEFORE restoring socket path: A MUST have ONLY `AAA-final(false)` (0 `DDD-final`
        // leaked onto Turn A). Autonomous late-delivery finalization may already have
        // committed `UserPrompt(PROMPT_D)` + `DDD-final` cleanly on a distinct Turn D,
        // strictly ordered after `PROMPT_D`.
        let (evs_pre, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl pre");
        let turn_a_pre = evs_pre
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("R25-01: Turn A must exist");
        assert!(
            !evs_pre.iter().any(|e| {
                e.turn_id.as_deref() == Some(turn_a_pre.as_str())
                    && matches!(
                        &e.payload,
                        TimelinePayload::AssistantMessage { text, .. } if text.contains("DDD")
                    )
            }),
            "R25-01 ({aid}): DDD-final MUST NOT leak into Turn A while socket path moved aside, evs={evs_pre:?}"
        );
        if let Some(ddd_ev) = evs_pre.iter().find(|e| {
            matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, .. } if text.contains("DDD")
            )
        }) {
            let d_user = evs_pre
                .iter()
                .find(|e| {
                    matches!(
                        &e.payload,
                        TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D"
                    )
                })
                .expect("R25-01: autonomous DDD-final must be preceded by UserPrompt PROMPT_D");
            assert_ne!(d_user.turn_id.as_deref(), Some(turn_a_pre.as_str()));
            assert_eq!(d_user.turn_id, ddd_ev.turn_id);
            assert!(d_user.seq < ddd_ev.seq);
        }

        // Restore socket path, retry D with original stable ID, send E, cold reattach!
        std::fs::rename(&sock_aside, &sock).expect("restore sock");
        if is_flush {
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
                .expect("R25-01: flush retry D must succeed");
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("R25-01: direct retry D must succeed");
        }
        orch.send_prompt_with_options(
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
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl e");
            let has_e = evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            });
            if has_e
                && store
                    .get_agent(aid)
                    .expect("get")
                    .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r25_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_of = |t: &str| {
            evs.iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == t => e.turn_id.clone(),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("missing UserPrompt {t}"))
        };
        let replies_for = |tid: &str| -> Vec<(String, bool)> {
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
            replies_for(&turn_of("PROMPT_A")),
            vec![("AAA-final".into(), false)]
        );
        assert_eq!(
            replies_for(&turn_of("PROMPT_D")),
            vec![("DDD-final".into(), false)]
        );
        assert_eq!(
            replies_for(&turn_of("PROMPT_E")),
            vec![("EEE-final".into(), false)]
        );
        assert_eq!(
            store2.get_agent_shim_cursor(aid),
            ShimClient::query_reattach_state(&sock)
                .await
                .expect("st")
                .latest_seq
        );
        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 1b. R25-01 Defense #2 (P0): Forced `Unknown` ledger status via UDS proxy ->
    //     `PendingAttributionBuffer` holds `DDD-final` (cursor stays 4, 0 leaked to A) until
    //     matching `D` RPC `stopReason` arrives and flushes `DDD-final` cleanly under D!
    // =========================================================================================
    {
        let aid = "ag_r25_01_unk";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let (rel_tx, _) = tokio::sync::watch::channel(true);
        let pcfg = Arc::new(UdsProxyCfg {
            drop_query_write_status: std::sync::atomic::AtomicBool::new(false),
            hold_stdout_from_seq: std::sync::atomic::AtomicU64::new(0),
            release_tx: rel_tx,
        });
        let proxy_task = spawn_uds_proxy(front_sock.clone(), back_sock.clone(), Arc::clone(&pcfg));
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r25_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r25_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach via proxy");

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
        let d_first = orch
            .send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await;
        assert!(d_first.is_err());

        // Force ALL QueryWriteStatus calls (both in-band and one-shot) to return `Unknown`!
        pcfg.drop_query_write_status
            .store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold_d_end");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_chunk = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while !ctrl.join("d_chunk_sent_holding_end").exists()
            && tokio::time::Instant::now() < dl_chunk
        {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("d_chunk_sent_holding_end").exists());
        tokio::time::sleep(std::time::Duration::from_millis(180)).await;

        // While frame 5 (`DDD-final`) is held in `PendingAttributionBuffer`:
        // 1. SQLite confirmed cursor MUST STAY AT 4 (NOT advance to 5)!
        // 2. A MUST have ZERO `DDD-final` rows!
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(4),
            "R25-01 Defense #2: cursor MUST stay pinned at 4 while DDD-final attribution is Unknown"
        );
        let (evs_hold, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl hold");
        assert!(
            !evs_hold.iter().any(|e| matches!(
                &e.payload,
                TimelinePayload::AssistantMessage { text, .. } if text.contains("DDD")
            )),
            "R25-01 Defense #2: DDD-final MUST NOT leak into A while held in PendingAttributionBuffer"
        );

        // Release frame 6 (`stopReason` matching D's RPC ID) while ledger is STILL `Unknown`:
        // Per R26-02, because frame 5 is still pending attribution without a reliable
        // `dispatched_after_seq` boundary, frame 6 MUST ALSO buffer and cursor MUST stay 4!
        std::fs::write(ctrl.join("release_d_end"), "1").expect("release_d_end");
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(4),
            "R26-02: cursor MUST stay pinned at 4 even after D's end RPC arrives while ledger is Unknown"
        );
        // Re-enable QueryWriteStatus so client retry reconciles with authoritative
        // `dispatched_after_seq == 4`, commits UserPrompt(D), and replays `[5, 6]` under D!
        pcfg.drop_query_write_status
            .store(false, std::sync::atomic::Ordering::Release);
        orch.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(msg_id_d.clone()),
        )
        .await
        .expect("retry D after Defense #2");

        let dl_d_settled = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d_settled {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl wait d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        let (evs_after, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl after");
        let turn_a = evs_after
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn A");
        let turn_d = evs_after
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
        let msgs = |tid: &str| -> Vec<(String, bool)> {
            evs_after
                .iter()
                .filter(|e| e.turn_id.as_deref() == Some(tid))
                .filter_map(|e| match &e.payload {
                    TimelinePayload::AssistantMessage {
                        text, streaming, ..
                    } => Some((text.clone(), *streaming)),
                    _ => None,
                })
                .collect()
        };
        assert_eq!(msgs(&turn_a), vec![("AAA-final".into(), false)]);
        assert_eq!(msgs(&turn_d), vec![("DDD-final".into(), false)]);

        detach_daemon_keep_shim(orch, aid).await;
        proxy_task.abort();
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R25-02 (P1): Delayed frame 5 (A's tool) + same-ID retry FIRST ({direct, flush}) ->
    //    tool MUST attribute strictly to A, D/E replies strictly to D/E, across cold reattach!
    // =========================================================================================
    for (aid, is_flush) in [("ag_r25_02_dir", false), ("ag_r25_02_fls", true)] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let back_sock = home_dir.join(format!("back_{aid}.sock"));
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &back_sock);
        wait_sock(&back_sock).await;
        drop(init_acp_shim(&back_sock).await);

        let (rel_tx, _) = tokio::sync::watch::channel(false);
        let pcfg = Arc::new(UdsProxyCfg {
            drop_query_write_status: std::sync::atomic::AtomicBool::new(false),
            hold_stdout_from_seq: std::sync::atomic::AtomicU64::new(5),
            release_tx: rel_tx.clone(),
        });
        let proxy_task = spawn_uds_proxy(front_sock.clone(), back_sock.clone(), Arc::clone(&pcfg));
        wait_sock(&front_sock).await;

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r25_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r25_sess_1".into()),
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
        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let d_first = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, "PROMPT_D", "PROMPT_D", &[])
                .expect("enqueue D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(d_first.is_err());

        // Emit A's frame 5 (held by UDS proxy so driver stays at cursor 4!).
        std::fs::write(ctrl.join("emit_late_tool_a"), "1").expect("emit tool A");
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while !ctrl.join("late_tool_a_emitted").exists() && tokio::time::Instant::now() < dl_t {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        // Wait until shim itself has frame 5 in its ring before unpausing D!
        let dl_s5 = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while tokio::time::Instant::now() < dl_s5 {
            if ShimClient::query_reattach_state(&back_sock)
                .await
                .ok()
                .and_then(|s| s.latest_seq)
                >= Some(5)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        // Allow D to deliver (holding D's reply) -> `dispatched_after_seq == 5`, cursor still 4!
        std::fs::write(ctrl.join("hold_d_reply"), "1").expect("hold_d_reply");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while !ctrl.join("d_received_holding").exists() && tokio::time::Instant::now() < dl_d {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_d = ShimClient::query_write_status(&back_sock, std::slice::from_ref(&msg_id_d))
            .await
            .expect("q D");
        assert!(
            matches!(
                st_d.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(5),
                    ..
                })
            ),
            "R25-02 ({aid}): D must have dispatched_after_seq == 5, got {:?}",
            st_d.entries
        );
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        // RETRY D FIRST while frame 5 is STILL delayed in UDS proxy!
        if is_flush {
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
                .expect("R25-02: flush retry D must succeed");
        } else {
            orch.send_prompt_with_options(
                aid,
                "PROMPT_D".into(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("R25-02: direct retry D must succeed");
        }
        assert!(
            store
                .has_user_prompt_message_id(aid, &msg_id_d)
                .expect("has D")
        );
        assert_eq!(store.get_agent_shim_cursor(aid), Some(4));

        // NOW release frame 5 and D's reply -> frame 5 MUST attribute to A, D reply to D!
        let _ = rel_tx.send(true);
        let dl_f5 = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_f5 {
            if store.get_agent_shim_cursor(aid).unwrap_or(0) >= 5 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        std::fs::write(ctrl.join("release_d_reply"), "1").expect("release D");
        let dl_dd = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_dd {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        orch.send_prompt_with_options(
            aid,
            "PROMPT_E".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_e_{aid}")),
        )
        .await
        .expect("send E");
        let dl_ee = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ee {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl e");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Cold reattach directly to the real shim and verify frame 5 tool stays on A!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        std::fs::rename(&back_sock, &front_sock).expect("move back to front");

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r25_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_of = |t: &str| {
            evs.iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == t => e.turn_id.clone(),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("missing UserPrompt {t}"))
        };
        let turn_a = turn_of("PROMPT_A");
        let turn_d = turn_of("PROMPT_D");
        let turn_e = turn_of("PROMPT_E");
        let tool_turns: Vec<Option<String>> = evs
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "r25_late_tool_a"))
            .map(|e| e.turn_id.clone())
            .collect();
        assert_eq!(
            tool_turns,
            vec![Some(turn_a.clone())],
            "R25-02 ({aid}): delayed frame 5 tool MUST attribute strictly to A even when D retried first"
        );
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
        assert_eq!(msgs(&turn_a), vec![("AAA-final".into(), false)]);
        assert_eq!(msgs(&turn_d), vec![("DDD-final".into(), false)]);
        assert_eq!(msgs(&turn_e), vec![("EEE-final".into(), false)]);

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&front_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 3. R25-03 (P1): Large prompt (512 KiB direct/flush, 128 KiB direct) blocked mid-write
    //    on its own payload while peer emits A's frame 5 and withholds D's reply (NO retry)
    //    -> stays Idle, tool attributed strictly to A! Plus fast-reply small-prompt control.
    // =========================================================================================
    for (aid, is_flush, payload_kib) in [
        ("ag_r25_03_512d", false, 512usize),
        ("ag_r25_03_512f", true, 512usize),
        ("ag_r25_03_128d", false, 128usize),
    ] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r25_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r25_sess_1".into()),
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

        // Do NOT pre-fill pipe: let D's OWN 512 KiB / 128 KiB payload saturate `child_stdin`!
        let big_d = format!("PROMPT_D::{}", "Z".repeat(payload_kib * 1024));
        let qid = format!("q_d_{aid}");
        let msg_id_d = if is_flush {
            format!("u_q_{qid}")
        } else {
            format!("u_d_{aid}")
        };
        let d_first = if is_flush {
            store
                .enqueue_agent_prompt(aid, &qid, &big_d, "PROMPT_D", &[])
                .expect("enqueue big D");
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
        } else {
            orch.send_prompt_with_options(
                aid,
                big_d.clone(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
        };
        assert!(
            d_first.is_err(),
            "R25-03 ({aid}): {payload_kib} KiB D must time out mid-write"
        );

        // Emit A's frame 5 while D is blocked mid-write and peer still has 0 D receipts!
        std::fs::write(ctrl.join("emit_late_tool_a"), "1").expect("emit tool A");
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
        while !ctrl.join("late_tool_a_emitted").exists() && tokio::time::Instant::now() < dl_t {
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        let d_cnt_pre = std::fs::read_to_string(ctrl.join("prompts.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "PROMPT_D")
            .count();
        assert_eq!(
            d_cnt_pre, 0,
            "R25-03 ({aid}): peer must have 0 D receipts when emitting frame 5"
        );

        // Withhold D's reply, unpause stdin -> D finishes writing, NO client retry yet!
        std::fs::write(ctrl.join("hold_d_reply"), "1").expect("hold_d_reply");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
        let dl_rec = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while !ctrl.join("d_received_holding").exists() && tokio::time::Instant::now() < dl_rec {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_d = ShimClient::query_write_status(&sock, std::slice::from_ref(&msg_id_d))
            .await
            .expect("q D");
        assert!(
            matches!(
                st_d.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(5),
                    ..
                })
            ),
            "R25-03 ({aid}): {payload_kib} KiB D must record dispatched_after_seq == 5 (NOT 4), got {:?}",
            st_d.entries
        );
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;

        // WITHOUT any client retry: agent MUST stay Idle (NOT switched to Running(D)) and
        // frame 5 tool MUST be strictly under A!
        let ag_mid = store.get_agent(aid).expect("get").expect("ag");
        assert_eq!(
            ag_mid.status,
            AgentStatus::Idle,
            "R25-03 ({aid}): agent must stay Idle when only A's frame 5 arrived"
        );
        let (evs_mid, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl mid");
        let turn_a = evs_mid
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn A");
        let tool_mid: Vec<Option<String>> = evs_mid
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "r25_late_tool_a"))
            .map(|e| e.turn_id.clone())
            .collect();
        assert_eq!(
            tool_mid,
            vec![Some(turn_a.clone())],
            "R25-03 ({aid}): frame 5 tool must belong strictly to A without retry"
        );

        // Release D's reply, retry D, run E, cold reattach -> tool stays on A, A/D/E exact!
        std::fs::write(ctrl.join("release_d_reply"), "1").expect("release D");
        if is_flush {
            orch.flush_queued_user_prompt_now_with_policy(aid, &qid, true)
                .await
                .expect("retry flush D");
        } else {
            orch.send_prompt_with_options(
                aid,
                big_d.clone(),
                None,
                Vec::new(),
                ActiveTurnBehavior::Steer,
                Some(msg_id_d.clone()),
            )
            .await
            .expect("retry direct D");
        }
        let dl_dd = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_dd {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        orch.send_prompt_with_options(
            aid,
            "PROMPT_E".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some(format!("u_e_{aid}")),
        )
        .await
        .expect("send E");
        let dl_ee = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ee {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl e");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r25_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_d = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { message_id, .. } if message_id == &msg_id_d => {
                    e.turn_id.clone()
                }
                _ => None,
            })
            .expect("turn D");
        let turn_e = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_E" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn E");
        let tool_final: Vec<Option<String>> = evs
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "r25_late_tool_a"))
            .map(|e| e.turn_id.clone())
            .collect();
        assert_eq!(
            tool_final,
            vec![Some(turn_a.clone())],
            "R25-03 ({aid}): tool must remain on A after cold reattach"
        );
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
        assert_eq!(msgs(&turn_a), vec![("AAA-final".into(), false)]);
        assert_eq!(msgs(&turn_d), vec![("DDD-final".into(), false)]);
        assert_eq!(msgs(&turn_e), vec![("EEE-final".into(), false)]);

        detach_daemon_keep_shim(orch2, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    // 3b. R25-03 fast-reply small-payload control: two-phase NDJSON write must NOT swallow
    // D's immediate reply frame 5 into A's `dispatched_after_seq`.
    {
        let aid = "ag_r25_03_fast_ctrl";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let sock = orch.shim_socket_path("a", aid).expect("sock");
        let shim_task = spawn_real_acp_shim(aid, &ctrl, &sock);
        wait_sock(&sock).await;
        drop(init_acp_shim(&sock).await);

        let ag = mk_agent(aid);
        store.upsert_agent(&ag, Some("r25_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r25_sess_1".into()),
            None,
            false,
            None,
            true,
            g1,
        )
        .await
        .expect("attach");
        tokio::time::sleep(std::time::Duration::from_millis(80)).await;

        orch.send_prompt_with_options(
            aid,
            "PROMPT_A".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_a_fast_ctrl".into()),
        )
        .await
        .expect("send A");
        let dl_a = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_a {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "AAA-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        std::fs::write(ctrl.join("release_d_reply"), "1").expect("immediate D reply");
        orch.send_prompt_with_options(
            aid,
            "PROMPT_D".into(),
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            Some("u_d_fast_ctrl".into()),
        )
        .await
        .expect("send fast D");
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < dl_d {
            let (evs, _) = store.fetch_timeline_since(aid, 0, 50).expect("tl");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let st_d = ShimClient::query_write_status(&sock, &["u_d_fast_ctrl".to_string()])
            .await
            .expect("q fast D");
        assert!(
            matches!(
                st_d.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(4),
                    ..
                })
            ),
            "R25-03 fast control: small prompt must keep dispatched_after_seq == 4 (< D's frame 5), got {:?}",
            st_d.entries
        );
        let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl");
        let turn_a = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_A" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn A");
        let turn_d = evs
            .iter()
            .find_map(|e| match &e.payload {
                TimelinePayload::UserPrompt { text, .. } if text == "PROMPT_D" => e.turn_id.clone(),
                _ => None,
            })
            .expect("turn D");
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
        assert_eq!(msgs(&turn_a), vec![("AAA-final".into(), false)]);
        assert_eq!(msgs(&turn_d), vec![("DDD-final".into(), false)]);

        detach_daemon_keep_shim(orch, aid).await;
        kill_shim_path(&sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}

/// End-to-end real-shim + deterministic ACP peer regression covering all three Round 26 fixes:
/// - `R26-01` (P0): While frame 5 (`DDD-final`) is buffered in `PendingAttributionBuffer`
///   (ledger `Unknown`), emitting a `stderr` log line (frame 6) MUST NOT advance SQLite
///   `confirmed_shim_cursor` past `4`; cold-reattaching in that window, restoring ledger
///   queries, releasing D's end RPC, retrying D with original ID, and completing E yields
///   complete A/D/E replies with 1/1/1 physical receipts and 0 lost frames.
/// - `R26-02` (P1): While ledger is `Unknown`, A emits late async tool `async-prior-A` (frame 5),
///   then peer reads D (`dispatched_after_seq == 5`), emits anonymous `DDD-final` (frame 6) AND
///   D's end-of-turn RPC matching `rid_d` (frame 7). Matching D's end RPC MUST NOT blindly pull
///   frame 5 into D — both online ledger recovery + retry AND cold-reattach recovery split
///   strictly at `dispatched_after_seq == 5`, attributing `async-prior-A` (`source_shim_seq=5`)
///   100% to A and A/D/E text strictly to their own turns.
/// - `R26-03` (P1): While ledger is `Unknown`, streaming 513 chunks (`part001|`..`part513|`,
///   4,104 bytes) and 620 chunks (`part001|`..`part620|`, 4,960 bytes) spills overflow frames
///   to an ordered private disk file (keeping RAM <= 512 and SQLite cursor pinned at 4);
///   after ledger recovery, retry, E, and cold reattach, D's finalized assistant reply contains
///   every byte (`4,104/4,104` and `4,960/4,960`, starting with `part001|`) and 0 temp spill
///   files remain on disk.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn r26_01_02_03_stderr_watermark_rpc_boundary_and_spill_overflow() {
    use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, ShimWriteStatus};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{UnixListener, UnixStream};

    let short: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::path::PathBuf::from(format!("/tmp/o_r26_{short}"));
    let work_dir = home_dir.join("w");
    let db_path = home_dir.join("orbit.db");
    std::fs::create_dir_all(&work_dir).expect("mkdir");

    orbit_providers::upsert_custom_acp_agent(
        &home_dir,
        orbit_protocol::AcpAgentSpec {
            id: "r26_peer".into(),
            name: "R26 Real Shim ACP Peer".into(),
            description: "Deterministic local Python ACP peer for R26-01/02/03".into(),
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
    .expect("reg acp r26");

    let peer_script = home_dir.join("r26_acp_peer.py");
    std::fs::write(
        &peer_script,
        r#"import json, os, sys, time

ctrl = sys.argv[1]
prompts_log = os.path.join(ctrl, "prompts.log")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def maybe_emit_side_events():
    if os.path.exists(os.path.join(ctrl, "exit_now")):
        os._exit(0)
    tool_flag = os.path.join(ctrl, "emit_late_tool_a")
    if os.path.exists(tool_flag):
        os.remove(tool_flag)
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "r26_sess_1",
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "async-prior-A",
                    "title": "Async tool from A",
                    "kind": "other",
                    "status": "completed",
                    "content": [{"type": "content", "content": {"type": "text", "text": "prior-a-tool-done"}}],
                },
            },
        })
        with open(os.path.join(ctrl, "late_tool_a_emitted"), "w") as ef:
            ef.write("1")
    stderr_flag = os.path.join(ctrl, "emit_stderr")
    if os.path.exists(stderr_flag):
        os.remove(stderr_flag)
        sys.stderr.write("ordinary-stderr-log-line\n")
        sys.stderr.flush()
        with open(os.path.join(ctrl, "stderr_emitted"), "w") as sf:
            sf.write("1")

def wait_while_paused():
    with open(os.path.join(ctrl, "paused_ready"), "w") as pf:
        pf.write("1")
    while not os.path.exists(os.path.join(ctrl, "unpause_stdin")):
        maybe_emit_side_events()
        time.sleep(0.015)

def prompt_text_of(params):
    parts = []
    for blk in params.get("prompt", []):
        if isinstance(blk, dict) and blk.get("type") == "text":
            parts.append(blk.get("text", ""))
    return "".join(parts)

while True:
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
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "r26_sess_1"}})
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
                    "sessionId": "r26_sess_1",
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
                            "sessionId": "r26_sess_1",
                            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"part{i:03d}|"}},
                        },
                    })
            else:
                send({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "r26_sess_1",
                        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "DDD-final"}},
                    },
                })
            if os.path.exists(os.path.join(ctrl, "hold_d_end")):
                with open(os.path.join(ctrl, "d_chunk_sent_holding_end"), "w") as hf:
                    hf.write("1")
                while not os.path.exists(os.path.join(ctrl, "release_d_end")):
                    maybe_emit_side_events()
                    time.sleep(0.015)
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
            with open(os.path.join(ctrl, "d_end_sent"), "w") as ef:
                ef.write("1")
        elif tag == "PROMPT_E":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "r26_sess_1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "EEE-final"}},
                },
            })
            send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#,
    )
    .expect("write r26_acp_peer.py");

    let now = Utc::now();
    let mk_ws = || WorkspaceSummary {
        workspace_id: "ws_r26".into(),
        title: "R26 Workspace".into(),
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
        workspace_id: "ws_r26".into(),
        cwd: work_dir.to_string_lossy().to_string(),
        title: aid.into(),
        provider: ProviderKind::Acp,
        acp_agent_id: Some("r26_peer".into()),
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
        let ws_sum = mk_ws();
        async move {
            let store = Arc::new(OrbitStore::open(&db).expect("open store"));
            store.upsert_workspace(&ws_sum).expect("ws");
            let orch = AgentOrchestrator::new(
                hd.clone(),
                "host_r26".into(),
                "tok".into(),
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
    let detach_daemon_keep_shim = |orch: Arc<AgentOrchestrator>, aid: &str| {
        let aid = aid.to_string();
        async move {
            let entry = orch.live_agents.write().await.remove(&aid);
            if let Some(entry) = entry {
                entry.ingest_abort.abort();
                drop(entry.cmd_tx);
            }
            drop(orch);
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
        }
    };
    let spawn_real_acp_shim = |aid: &str, ctrl: &std::path::Path, sock: &std::path::Path| {
        std::fs::create_dir_all(ctrl).expect("mkdir ctrl");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: format!("r26_{aid}"),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer_script.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: work_dir.clone(),
            env: HashMap::new(),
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
                "method": "r26/backpressure_pad",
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
            let listener = UnixListener::bind(&front).expect("bind r26 proxy");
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

    // =========================================================================================
    // 1. R26-01 (P0): Frame 5 (`DDD-final`) buffered while Unknown + frame 6 `stderr` log ->
    //    SQLite cursor MUST stay pinned at 4 (NOT 6!), then cold reattach + restore ledger +
    //    release D end RPC + retry D + E -> A/D/E complete, 0 lost replies!
    // =========================================================================================
    {
        let aid = "ag_r26_01_stderr";
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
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
        store.upsert_agent(&ag, Some("r26_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r26_sess_1".into()),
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
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold_d_end");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_c = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while !ctrl.join("d_chunk_sent_holding_end").exists() && tokio::time::Instant::now() < dl_c
        {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("d_chunk_sent_holding_end").exists());

        // Emit ordinary stderr log line (frame 6) while frame 5 (`DDD-final`) is buffered!
        std::fs::write(ctrl.join("emit_stderr"), "1").expect("emit stderr");
        let dl_se = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !ctrl.join("stderr_emitted").exists() && tokio::time::Instant::now() < dl_se {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ctrl.join("stderr_emitted").exists());
        tokio::time::sleep(std::time::Duration::from_millis(220)).await;

        // Independent SQLite reader MUST observe cursor == 4 (NEVER 6)!
        let indep_store = OrbitStore::open(&db_path).expect("indep store");
        assert_eq!(
            indep_store.get_agent_shim_cursor(aid),
            Some(4),
            "R26-01: stderr frame 6 MUST NOT advance SQLite cursor past buffered frame 5!"
        );
        drop(indep_store);

        // Cold detach in this window, restore ledger queries, cold reattach to SAME shim + DB!
        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        force_unknown.store(false, std::sync::atomic::Ordering::Release);

        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r26_sess_1".into()),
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
        let dl_d = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_d {
            let (evs, _) = store2.fetch_timeline_since(aid, 0, 100).expect("tl d");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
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
        assert_eq!(
            msgs(&turn_of("PROMPT_D")),
            vec![("DDD-final".into(), false)],
            "R26-01: D reply MUST survive stderr + cold reattach"
        );
        assert_eq!(
            msgs(&turn_of("PROMPT_E")),
            vec![("EEE-final".into(), false)]
        );
        let prompts_seen: Vec<String> = std::fs::read_to_string(ctrl.join("prompts.log"))
            .expect("prompts.log")
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(prompts_seen, vec!["PROMPT_A", "PROMPT_D", "PROMPT_E"]);

        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 2. R26-02 (P1): Frame 5 (`async-prior-A` tool) buffered while Unknown, then peer reads D
    //    (`dispatched_after_seq == 5`), sends `DDD-final` (frame 6) AND D's end RPC (frame 7)
    //    while ledger is STILL Unknown -> tool MUST NOT attach to D! Tested across BOTH
    //    online recovery and cold-reattach recovery!
    // =========================================================================================
    for (aid, cold_recover_before_online) in [("ag_r26_02_online", false), ("ag_r26_02_cold", true)]
    {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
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
        store.upsert_agent(&ag, Some("r26_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r26_sess_1".into()),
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

        // Force Unknown, emit A's late tool (frame 5), then unpause so peer reads D
        // (`dispatched_after_seq == 5`), sends `DDD-final` (frame 6) and D's end RPC (frame 7)!
        force_unknown.store(true, std::sync::atomic::Ordering::Release);
        std::fs::write(ctrl.join("emit_late_tool_a"), "1").expect("emit tool a");
        let dl_t = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !ctrl.join("late_tool_a_emitted").exists() && tokio::time::Instant::now() < dl_t {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ctrl.join("late_tool_a_emitted").exists());
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");
        let dl_end = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while !ctrl.join("d_end_sent").exists() && tokio::time::Instant::now() < dl_end {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("d_end_sent").exists());
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;

        // Verify real shim recorded `dispatched_after_seq == 5`, AND while ledger stays
        // Unknown, SQLite cursor MUST remain 4 with 0 tool rows (frame 5 NOT pulled into D!).
        let st_d = ShimClient::query_write_status(&back_sock, std::slice::from_ref(&msg_id_d))
            .await
            .expect("direct query D");
        assert!(
            matches!(
                st_d.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(5),
                    ..
                })
            ),
            "R26-02 ({aid}): expected real dispatched_after_seq == 5, got {:?}",
            st_d.entries
        );
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(4),
            "R26-02 ({aid}): D end RPC MUST NOT bypass Unknown buffer or advance cursor past 4"
        );
        let (evs_unk, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl unk");
        assert!(
            !evs_unk
                .iter()
                .any(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "async-prior-A")),
            "R26-02 ({aid}): async-prior-A must stay buffered while ledger is Unknown"
        );

        let (store_run, orch_run) = if cold_recover_before_online {
            detach_daemon_keep_shim(orch, aid).await;
            drop(store);
            force_unknown.store(false, std::sync::atomic::Ordering::Release);
            let (s2, o2) = build_orch(&db_path, &home_dir).await;
            let ag2 = s2.get_agent(aid).expect("get").expect("ag");
            let g2 = o2.bump_generation(aid).await;
            o2.spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r26_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
            (s2, o2)
        } else {
            force_unknown.store(false, std::sync::atomic::Ordering::Release);
            (store, orch)
        };

        orch_run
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
        let dl_dd = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_dd {
            let (evs, _) = store_run.fetch_timeline_since(aid, 0, 100).expect("tl dd");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "DDD-final"
                )
            }) && store_run
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        orch_run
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
        let dl_ee = tokio::time::Instant::now() + std::time::Duration::from_secs(6);
        while tokio::time::Instant::now() < dl_ee {
            let (evs, _) = store_run.fetch_timeline_since(aid, 0, 100).expect("tl ee");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            }) && store_run
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        // Final cold reattach verification!
        detach_daemon_keep_shim(orch_run, aid).await;
        drop(store_run);
        let (store3, orch3) = build_orch(&db_path, &home_dir).await;
        let ag3 = store3.get_agent(aid).expect("get").expect("ag");
        let g3 = orch3.bump_generation(aid).await;
        orch3
            .spawn_and_wire_driver(
                &ag3,
                std::path::PathBuf::from("true"),
                Some("r26_sess_1".into()),
                None,
                false,
                None,
                true,
                g3,
            )
            .await
            .expect("final cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

        let (evs, _) = store3.fetch_timeline_since(aid, 0, 100).expect("tl final");
        let turn_of = |t: &str| {
            evs.iter()
                .find_map(|e| match &e.payload {
                    TimelinePayload::UserPrompt { text, .. } if text == t => e.turn_id.clone(),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("missing UserPrompt {t}"))
        };
        let turn_a = turn_of("PROMPT_A");
        let turn_d = turn_of("PROMPT_D");
        let turn_e = turn_of("PROMPT_E");
        let tool_turns: Vec<Option<String>> = evs
            .iter()
            .filter(|e| matches!(&e.payload, TimelinePayload::ToolCall { call_id, .. } if call_id == "async-prior-A"))
            .map(|e| e.turn_id.clone())
            .collect();
        assert_eq!(
            tool_turns,
            vec![Some(turn_a.clone())],
            "R26-02 ({aid}): frame 5 async-prior-A MUST belong strictly to A (NOT D!)"
        );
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
        assert_eq!(msgs(&turn_a), vec![("AAA-final".into(), false)]);
        assert_eq!(msgs(&turn_d), vec![("DDD-final".into(), false)]);
        assert_eq!(msgs(&turn_e), vec![("EEE-final".into(), false)]);

        detach_daemon_keep_shim(orch3, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    // =========================================================================================
    // 3. R26-03 (P1): 513 chunks (4,104 bytes) & 620 chunks (4,960 bytes) arriving while
    //    ledger is Unknown spill overflow frames to ordered disk file -> 0 bytes dropped,
    //    part001|..partN| preserved 100% verbatim, temp spill file auto-cleaned!
    // =========================================================================================
    for (aid, chunk_count) in [("ag_r26_03_513", 513usize), ("ag_r26_03_620", 620usize)] {
        let ctrl = home_dir.join(format!("ctrl_{aid}"));
        let (store, orch) = build_orch(&db_path, &home_dir).await;
        let front_sock = orch.shim_socket_path("a", aid).expect("front sock");
        let shims_dir = front_sock.parent().expect("shims parent dir").to_path_buf();
        let journal_dir = orch.spill_dir();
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
        store.upsert_agent(&ag, Some("r26_sess_1")).expect("upsert");
        store
            .reset_agent_shim_generation(aid, &format!("gen_{aid}"))
            .expect("gen");
        store
            .set_agent_shim_cursor_for_generation(aid, &format!("gen_{aid}"), 2)
            .expect("cur 2");
        let g1 = orch.bump_generation(aid).await;
        orch.spawn_and_wire_driver(
            &ag,
            std::path::PathBuf::from("true"),
            Some("r26_sess_1".into()),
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
        std::fs::write(ctrl.join("d_chunk_count"), chunk_count.to_string()).expect("chunk count");
        std::fs::write(ctrl.join("hold_d_end"), "1").expect("hold_d_end");
        std::fs::write(ctrl.join("unpause_stdin"), "1").expect("unpause");

        let dl_chunks = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while !ctrl.join("d_chunk_sent_holding_end").exists()
            && tokio::time::Instant::now() < dl_chunks
        {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(ctrl.join("d_chunk_sent_holding_end").exists());

        // Wait until cross-process attribution journal file appears on disk (persisted from frame #1!)
        let count_journal_files = || -> usize {
            std::fs::read_dir(&journal_dir)
                .ok()
                .into_iter()
                .flatten()
                .flatten()
                .filter(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.starts_with("pending_attr_") && n.ends_with(".jsonl"))
                })
                .count()
        };
        let count_legacy_spill_files = || -> usize {
            std::fs::read_dir(&shims_dir)
                .ok()
                .into_iter()
                .flatten()
                .flatten()
                .filter(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.starts_with(".orbit-attr-spill-"))
                })
                .count()
        };
        let dl_sp = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while count_journal_files() == 0 && tokio::time::Instant::now() < dl_sp {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(
            count_journal_files() >= 1,
            "R26-03 ({aid}): expected ordered disk attribution journal file for {chunk_count} chunks (> 512)"
        );
        assert_eq!(
            count_legacy_spill_files(),
            0,
            "R26-03 ({aid}): deterministic attribution journal MUST NOT leave stray .orbit-attr-spill-* temp files"
        );
        assert_eq!(
            store.get_agent_shim_cursor(aid),
            Some(4),
            "R26-03 ({aid}): cursor MUST remain pinned at 4 while {chunk_count} chunks are buffered"
        );

        // Restore ledger queries, release D's end RPC, retry D, complete E, cold reattach!
        force_unknown.store(false, std::sync::atomic::Ordering::Release);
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

        let expected_d: String = (1..=chunk_count).map(|i| format!("part{i:03}|")).collect();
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
                && count_journal_files() == 0
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }

        assert_eq!(
            count_journal_files(),
            0,
            "R26-03 ({aid}): persisted attribution journal file MUST be deleted automatically after cursor advance"
        );
        assert_eq!(
            count_legacy_spill_files(),
            0,
            "R26-03 ({aid}): zero stray legacy spill files after replay"
        );

        orch.send_prompt_with_options(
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
            let (evs, _) = store.fetch_timeline_since(aid, 0, 100).expect("tl e");
            if evs.iter().any(|e| {
                matches!(
                    &e.payload,
                    TimelinePayload::AssistantMessage { text, streaming: false, .. } if text == "EEE-final"
                )
            }) && store
                .get_agent(aid)
                .expect("get")
                .is_some_and(|a| a.status == AgentStatus::Idle)
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }

        detach_daemon_keep_shim(orch, aid).await;
        drop(store);
        let (store2, orch2) = build_orch(&db_path, &home_dir).await;
        let ag2 = store2.get_agent(aid).expect("get").expect("ag");
        let g2 = orch2.bump_generation(aid).await;
        orch2
            .spawn_and_wire_driver(
                &ag2,
                std::path::PathBuf::from("true"),
                Some("r26_sess_1".into()),
                None,
                false,
                None,
                true,
                g2,
            )
            .await
            .expect("cold reattach");
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;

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
        assert_eq!(
            d_msgs.len(),
            1,
            "R26-03 ({aid}): expected exactly 1 finalized D message"
        );
        assert!(
            !d_msgs[0].1 && d_msgs[0].0.len() == expected_d.len() && d_msgs[0].0 == expected_d,
            "R26-03 ({aid}): D reply MUST be full {}/{} bytes starting with part001|, got len={} prefix={:?}",
            expected_d.len(),
            expected_d.len(),
            d_msgs[0].0.len(),
            d_msgs[0].0.chars().take(24).collect::<String>()
        );
        assert_eq!(
            msgs(&turn_of("PROMPT_E")),
            vec![("EEE-final".into(), false)]
        );
        assert_eq!(count_journal_files(), 0);
        assert_eq!(count_legacy_spill_files(), 0);

        detach_daemon_keep_shim(orch2, aid).await;
        proxy_task.abort();
        let _ = std::fs::remove_file(&front_sock);
        kill_shim_path(&back_sock, &ctrl, shim_task).await;
    }

    let _ = std::fs::remove_dir_all(&home_dir);
}
