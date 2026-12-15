use super::super::tests::{sample_cfg, test_claude_cfg};
use super::*;
#[cfg(unix)]
use std::collections::HashMap;

#[test]
fn build_claude_launch_args_uses_equals_resume_and_fork_session() {
    let cfg = test_claude_cfg(Some("parent-sess-123"), false);
    let args = build_claude_launch_args(
        &cfg,
        ClaudeSessionStartMode::ForkFrom("parent-sess-123"),
        None,
    );
    assert!(args.iter().any(|a| a == "--resume=parent-sess-123"));
    assert!(args.iter().any(|a| a == "--fork-session"));
    assert!(!args.iter().any(|a| a.starts_with("--session-id")));
}

#[test]
fn launch_args_include_settings_only_when_fast_mode_enabled() {
    let off_args = build_claude_launch_args(
        &sample_cfg(false),
        ClaudeSessionStartMode::Fresh("sess-1"),
        None,
    );
    assert!(!off_args.iter().any(|a| a.starts_with("--settings")));

    let on_args = build_claude_launch_args(
        &sample_cfg(true),
        ClaudeSessionStartMode::Fresh("sess-1"),
        None,
    );
    let idx = on_args
        .iter()
        .position(|a| a == "--settings")
        .expect("--settings flag");
    let parsed: Value = serde_json::from_str(&on_args[idx + 1]).expect("valid settings json");
    assert_eq!(parsed, json!({ "fastMode": true }));
}

#[test]
fn apply_claude_settings_merges_existing_json_cleanly() {
    let mut args = vec![
        "--verbose".to_string(),
        "--settings".to_string(),
        r#"{"theme":"dark"}"#.to_string(),
    ];
    apply_claude_settings_json(&mut args, "fastMode", Value::Bool(true));
    let idx = args
        .iter()
        .position(|a| a == "--settings")
        .expect("settings flag");
    let merged: Value = serde_json::from_str(&args[idx + 1]).expect("merged json");
    assert_eq!(merged["theme"], json!("dark"));
    assert_eq!(merged["fastMode"], json!(true));
    assert_eq!(args.iter().filter(|a| *a == "--settings").count(), 1);

    let mut eq_args = vec![r#"--settings={"a":1}"#.to_string()];
    apply_claude_settings_json(&mut eq_args, "fastMode", Value::Bool(true));
    let raw = eq_args[0]
        .strip_prefix("--settings=")
        .expect("inline settings");
    let merged_eq: Value = serde_json::from_str(raw).expect("merged eq");
    assert_eq!(merged_eq["a"], json!(1));
    assert_eq!(merged_eq["fastMode"], json!(true));
}

#[test]
fn apply_claude_settings_preserves_file_path_argument() {
    let mut args = vec![
        "--verbose".to_string(),
        "--settings".to_string(),
        "/path/to/settings.json".to_string(),
    ];
    apply_claude_settings_json(&mut args, "fastMode", Value::Bool(true));
    assert_eq!(args[1], "--settings");
    assert_eq!(args[2], "/path/to/settings.json");
    assert_eq!(args[3], "--settings");
    let parsed: Value = serde_json::from_str(&args[4]).expect("appended settings json");
    assert_eq!(parsed, json!({ "fastMode": true }));

    let mut eq_file_args = vec!["--settings=/etc/claude/settings.json".to_string()];
    apply_claude_settings_json(&mut eq_file_args, "fastMode", Value::Bool(true));
    assert_eq!(eq_file_args[0], "--settings=/etc/claude/settings.json");
    assert_eq!(eq_file_args[1], "--settings");
    let parsed2: Value = serde_json::from_str(&eq_file_args[2]).expect("appended json");
    assert_eq!(parsed2, json!({ "fastMode": true }));
}

#[test]
fn claude_mcp_config_writes_0600_file_passes_absolute_path_not_bearer_token_and_cleans_up() {
    let home_dir = std::env::temp_dir().join(format!(
        "orbit_claude_mcp_cfg_test_{}",
        Uuid::new_v4().simple()
    ));
    let _ = std::fs::remove_dir_all(&home_dir);
    let runtime_dir = home_dir.join("runtime");

    let secret_token = "mcp-secret-bearer-token-9a8b7c6d5e4f";
    let mcp = OrbitMcpLaunchSpec {
        server_name: "orbit".into(),
        http_url: "http://127.0.0.1:6868/mcp/agents?caller_agent_id=ag_test_1".into(),
        bearer_token: secret_token.into(),
        stdio_command: PathBuf::from("/usr/local/bin/orbit"),
        stdio_args: vec!["mcp".into()],
    };

    let guard = write_claude_mcp_config_file(&runtime_dir, "ag_test_1", &mcp)
        .expect("write private mcp config");
    let cfg_path = guard.path().expect("guard path").to_path_buf();
    assert!(cfg_path.is_file(), "mcp config file must exist on disk");
    assert!(
        cfg_path.is_absolute(),
        "mcp config path passed to claude must be absolute: {}",
        cfg_path.display()
    );
    let canonical_runtime = std::fs::canonicalize(&runtime_dir).unwrap_or(runtime_dir.clone());
    assert_eq!(
        cfg_path.parent(),
        Some(canonical_runtime.as_path()),
        "mcp config must be created inside runtime_dir"
    );
    let file_name = cfg_path
        .file_name()
        .and_then(|n| n.to_str())
        .expect("utf8 filename");
    assert!(file_name.starts_with("claude-mcp-ag_test_1-"));
    assert!(file_name.ends_with(".json"));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let runtime_mode = std::fs::metadata(&runtime_dir)
            .expect("runtime meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            runtime_mode, 0o700,
            "runtime dir must be 0700, got {:o}",
            runtime_mode
        );
        let file_mode = std::fs::metadata(&cfg_path)
            .expect("file meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            file_mode, 0o600,
            "claude MCP config file must be 0600, got {:o}",
            file_mode
        );
    }

    let raw = std::fs::read_to_string(&cfg_path).expect("read mcp config");
    let parsed: Value = serde_json::from_str(&raw).expect("valid mcp json");
    assert_eq!(
        parsed.pointer("/mcpServers/orbit/headers/Authorization"),
        Some(&json!(format!("Bearer {secret_token}")))
    );
    assert_eq!(
        parsed.pointer("/mcpServers/orbit/url"),
        Some(&json!(mcp.http_url))
    );

    let mut cfg = sample_cfg(false);
    cfg.mcp_spec = Some(mcp.clone());
    let args = build_claude_launch_args(
        &cfg,
        ClaudeSessionStartMode::Fresh("sess-mcp-1"),
        guard.path(),
    );
    let flag_idx = args
        .iter()
        .position(|a| a == "--mcp-config")
        .expect("--mcp-config flag");
    assert_eq!(args[flag_idx + 1], cfg_path.to_string_lossy());
    assert!(
        !args.iter().any(|a| a.contains(secret_token)),
        "claude argv must NEVER contain the MCP bearer token: {args:?}"
    );
    assert!(
        !args.iter().any(|a| a.contains("Authorization")),
        "claude argv must NEVER contain inline Authorization header: {args:?}"
    );

    drop(guard);
    assert!(
        !cfg_path.exists(),
        "dropping ClaudeMcpConfigGuard must delete the private MCP config file"
    );

    // Verify relative runtime_dir still resolves to an absolute path for --mcp-config.
    let rel_dir = PathBuf::from(format!("target/.tmp-rel-rt-{}", Uuid::new_v4().simple()));
    let rel_guard = write_claude_mcp_config_file(&rel_dir, "ag_rel", &mcp)
        .expect("write relative runtime_dir mcp config");
    assert!(
        rel_guard.path().expect("rel path").is_absolute(),
        "relative runtime_dir must resolve to an absolute --mcp-config path"
    );
    drop(rel_guard);
    let _ = std::fs::remove_dir_all(&rel_dir);
    let _ = std::fs::remove_dir_all(&home_dir);
}

#[cfg(unix)]
#[tokio::test]
async fn shim_owns_mcp_config_cleanup_across_reconnect_and_snapshot_reaper_avoids_races() {
    let short_id: String = Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(8)
        .collect();
    let home_dir = std::env::temp_dir().join(format!("oc_mc_{short_id}"));
    let _ = std::fs::remove_dir_all(&home_dir);
    let shims_dir = home_dir.join("shims");
    let runtime_dir = home_dir.join("runtime");
    std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
    let sock_path = shims_dir.join("e.sock");

    let mcp = OrbitMcpLaunchSpec {
        server_name: "orbit".into(),
        http_url: "http://127.0.0.1:6868/mcp/agents?caller_agent_id=ag-exit-1".into(),
        bearer_token: "exit-cleanup-secret-token".into(),
        stdio_command: PathBuf::from("/usr/local/bin/orbit"),
        stdio_args: vec!["mcp".into()],
    };
    let live_cfg_path = write_claude_mcp_config_file(&runtime_dir, "ag-exit-1", &mcp)
        .expect("write mcp config")
        .into_path()
        .expect("path");
    // Sibling generation file for the same agent_id MUST NOT be deleted by this shim.
    let sibling_gen_path = write_claude_mcp_config_file(&runtime_dir, "ag-exit-1", &mcp)
        .expect("write sibling gen config")
        .into_path()
        .expect("sibling path");
    assert!(live_cfg_path.exists());
    assert!(sibling_gen_path.exists());

    // Run a real in-process `orbit_shim::run_shim` hosting `/bin/cat` with `cleanup_paths`.
    let shim_spec = ShimSpawnSpec {
        sandbox: None,
        egress_proxy_url: None,
        shim_id: "claude_ag-exit-1".into(),
        mode: ShimMode::Stdio,
        program: "/bin/cat".into(),
        args: vec![],
        cwd: home_dir.clone(),
        env: HashMap::new(),
        cleanup_paths: vec![live_cfg_path.clone()],
    };
    let sock_bg = sock_path.clone();
    let shim_task = tokio::spawn(async move {
        orbit_shim::run_shim(&sock_bg, shim_spec)
            .await
            .expect("run shim");
    });
    for _ in 0..50 {
        if sock_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // 1. Connect, disconnect (simulating daemon hot-restart), verify file stays intact.
    {
        let client1 = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect 1");
        drop(client1);
    }
    tokio::time::sleep(Duration::from_millis(30)).await;
    assert!(
        live_cfg_path.exists(),
        "MCP config file must survive daemon disconnect/reattach while shim child is alive"
    );

    // 2. Reattach via `run_claude_actor` (is_reattached = true), send Shutdown -> shim kills
    //    child and unlinks ONLY `live_cfg_path` after the child exits!
    let reattached = orbit_shim::connect_existing_shim_after(&sock_path, Some(0))
        .await
        .expect("reattach");
    let (cmd_tx, cmd_rx) = mpsc::channel(8);
    let (evt_tx, mut evt_rx) = mpsc::channel(16);
    let mut cfg = sample_cfg(false);
    cfg.agent_id = "ag-exit-1".into();
    cfg.shim_socket = sock_path.clone();
    cfg.runtime_dir = runtime_dir.clone();

    let actor = tokio::spawn(run_claude_actor(
        cfg,
        "sess-exit-1".into(),
        reattached,
        true,
        false,
        false,
        None,
        None,
        cmd_rx,
        evt_tx,
    ));
    cmd_tx
        .send(DriverCommand::Shutdown)
        .await
        .expect("shutdown");
    let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    while evt_rx.try_recv().is_ok() {}

    assert!(
        !live_cfg_path.exists(),
        "shim must unlink its exact MCP config file after child exits (even after reattach)"
    );
    assert!(
        sibling_gen_path.exists(),
        "exit of one shim generation must NEVER delete another generation's MCP config file"
    );
    let _ = std::fs::remove_file(&sibling_gen_path);

    // 3. Verify snapshot-based startup reaper:
    //    - Keeps files for surviving/protected agents (including hyphenated UUID IDs)
    //    - Reaps pre-snapshotted stale files
    //    - NEVER deletes fresh files created AFTER the snapshot by newly launching recovery tasks!
    let keep_path =
        write_claude_mcp_config_file(&runtime_dir, "550e8400-e29b-41d4-a716-446655440000", &mcp)
            .expect("write surviving config")
            .into_path()
            .expect("keep path");
    let stale_path = write_claude_mcp_config_file(&runtime_dir, "ag_dead_99", &mcp)
        .expect("write stale")
        .into_path()
        .expect("stale path");

    let candidates = snapshot_claude_mcp_config_files(&runtime_dir);

    // Simulate a recovery task launching a brand-new session for `ag_dead_99` AFTER snapshot!
    let fresh_after_snapshot = write_claude_mcp_config_file(&runtime_dir, "ag_dead_99", &mcp)
        .expect("write fresh post-snapshot config")
        .into_path()
        .expect("fresh path");

    let mut surviving = HashSet::new();
    surviving.insert("550e8400-e29b-41d4-a716-446655440000".to_string());
    let reaped = reap_snapshotted_claude_mcp_configs(&candidates, &surviving);
    assert_eq!(reaped, 1);
    assert!(
        keep_path.exists(),
        "surviving agent MCP config must survive"
    );
    assert!(
        !stale_path.exists(),
        "pre-snapshotted stale MCP config must be reaped"
    );
    assert!(
        fresh_after_snapshot.exists(),
        "fresh config created after startup snapshot must NEVER be deleted by reaper"
    );

    let _ = std::fs::remove_dir_all(&home_dir);
}
