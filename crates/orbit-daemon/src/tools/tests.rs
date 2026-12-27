use std::collections::HashMap;

use chrono::Utc;

use super::dispatch_ops::authorize_browser_session_access;
use super::registry::{pack_tool_definitions, plugin_tool_definition, search_deferred_tools};
use super::*;
use crate::browser::CreateBrowserSessionSpec;

#[test]
fn mcp_tool_catalog_stays_within_compact_token_budget() {
    let core_policy = McpToolPolicy {
        enabled: true,
        disabled_tools: Vec::new(),
        enabled_packs: Some(vec![McpToolPack::Core]),
        disabled_packs: Vec::new(),
    };
    let core_defs = list_tool_definitions(&core_policy);
    assert_eq!(
        core_defs.len(),
        13,
        "Core pack must expose 13 compact tools (12 base + orbit_tool_search)"
    );
    let core_json = serde_json::to_string(
        &core_defs
            .iter()
            .map(|t| {
                json!({
                    "name": t.name,
                    "description": t.description,
                    "inputSchema": t.input_schema
                })
            })
            .collect::<Vec<_>>(),
    )
    .expect("serialize core defs");
    assert!(
        core_json.len() <= 10_500,
        "Core MCP catalog JSON ({} bytes) exceeded 10,500-byte budget",
        core_json.len()
    );

    let full_defs = list_tool_definitions(&McpToolPolicy::default());
    assert_eq!(
        full_defs.len(),
        20,
        "Full MCP catalog must expose 20 composite tools (13 Core + 7 deferred packs)"
    );
    let full_json = serde_json::to_string(
        &full_defs
            .iter()
            .map(|t| {
                json!({
                    "name": t.name,
                    "description": t.description,
                    "inputSchema": t.input_schema
                })
            })
            .collect::<Vec<_>>(),
    )
    .expect("serialize full defs");
    assert!(
        full_json.len() <= 20_000,
        "Full MCP catalog JSON ({} bytes) exceeded 20,000-byte budget",
        full_json.len()
    );

    for name in ["orbit_timer", "orbit_workflow", "orbit_browser"] {
        let def = full_defs
            .iter()
            .find(|d| d.name == name)
            .unwrap_or_else(|| panic!("missing MCP tool definition `{name}`"));
        assert!(
            def.input_schema["properties"].get("host_id").is_some(),
            "MCP tool `{name}` must expose `host_id` for multi-host routing"
        );
    }
    for name in [
        "orbit_control",
        "orbit_agent",
        "create_agent",
        "orbit_workspace",
        "orbit_timer",
        "orbit_workflow",
        "orbit_browser",
    ] {
        let def = full_defs
            .iter()
            .find(|d| d.name == name)
            .unwrap_or_else(|| panic!("missing MCP tool definition `{name}`"));
        assert!(
            def.input_schema["properties"].get("mesh_id").is_some(),
            "MCP tool `{name}` must expose optional `mesh_id` for scoped mesh targeting"
        );
    }
}

#[test]
fn default_startup_packs_stay_minimal_and_tool_search_discovers_deferred_packs() {
    assert_eq!(default_startup_mcp_packs(), vec![McpToolPack::Core]);

    let policy = McpToolPolicy::default();
    // Empty query returns all deferred tools available to a non-subagent host with browser.
    let all = search_deferred_tools(&policy, false, "", 10, Some(true));
    assert_eq!(all["total_available"], 7);
    assert_eq!(all["tools"].as_array().map(Vec::len), Some(7));

    // Subagents cannot discover recursive workflows, and missing browser hides orbit_browser.
    let sub = search_deferred_tools(&policy, true, "", 10, Some(false));
    let sub_names: Vec<&str> = sub["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .filter_map(|v| v["name"].as_str())
        .collect();
    assert!(!sub_names.contains(&"orbit_workflow"));
    assert!(!sub_names.contains(&"orbit_browser"));
    assert!(sub_names.contains(&"orbit_goal"));

    // Exact `select:` query mirrors Claude Code ToolSearch.
    let sel = search_deferred_tools(
        &policy,
        false,
        "select:orbit_goal,orbit_workflow",
        5,
        Some(true),
    );
    let sel_names: Vec<&str> = sel["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .filter_map(|v| v["name"].as_str())
        .collect();
    assert_eq!(sel_names, vec!["orbit_goal", "orbit_workflow"]);

    // `+term` required filter + keyword ranking.
    let plus = search_deferred_tools(&policy, false, "+browser screenshot", 5, Some(true));
    let plus_names: Vec<&str> = plus["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .filter_map(|v| v["name"].as_str())
        .collect();
    assert_eq!(plus_names, vec!["orbit_browser"]);

    // Policy `disabled_packs` & `disabled_tools` are strictly enforced during search.
    let restricted = McpToolPolicy {
        enabled: true,
        disabled_tools: vec!["orbit_lsp".into()],
        enabled_packs: None,
        disabled_packs: vec![McpToolPack::Goals],
    };
    let filtered = search_deferred_tools(&restricted, false, "", 10, Some(true));
    let filtered_names: Vec<&str> = filtered["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .filter_map(|v| v["name"].as_str())
        .collect();
    assert!(!filtered_names.contains(&"orbit_goal"));
    assert!(!filtered_names.contains(&"orbit_lsp"));
}

#[tokio::test]
async fn orbit_tool_search_executes_deferred_tools_and_enforces_policy_and_recursion_guards() {
    let tmp_home = std::env::temp_dir().join(format!("orbit-tool-search-exec-{}", Uuid::new_v4()));
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    // Self-recursion must be rejected cleanly.
    let rec = execute_tool(
        &rt,
        None,
        "orbit_tool_search",
        json!({
            "action": "call",
            "tool": "orbit_tool_search",
            "arguments": "{\"action\":\"search\"}"
        }),
    )
    .await;
    assert!(rec.is_error);
    assert!(rec.text.contains("recursive"));

    // Malformed JSON arguments must fail closed.
    let bad_json = execute_tool(
        &rt,
        None,
        "orbit_tool_search",
        json!({
            "action": "call",
            "tool": "orbit_terminal",
            "arguments": "{not-json"
        }),
    )
    .await;
    assert!(bad_json.is_error);
    assert!(bad_json.text.contains("invalid JSON"));

    // Real deferred tool call (`orbit_terminal` `list`) succeeds with JSON-encoded string args.
    let list_res = execute_tool(
        &rt,
        None,
        "orbit_tool_search",
        json!({
            "action": "call",
            "tool": "orbit_terminal",
            "arguments": "{\"action\":\"list\"}"
        }),
    )
    .await;
    assert!(
        !list_res.is_error,
        "expected deferred orbit_terminal list to succeed, got: {}",
        list_res.text
    );
    assert!(list_res.structured.get("terminals").is_some());

    // `action="search"` returns exact schema for `orbit_goal`.
    let search_res = execute_tool(
        &rt,
        None,
        "orbit_tool_search",
        json!({
            "action": "search",
            "query": "select:orbit_goal"
        }),
    )
    .await;
    assert!(!search_res.is_error, "search failed: {}", search_res.text);
    assert_eq!(search_res.structured["tools"][0]["name"], "orbit_goal");
    assert_eq!(
        search_res.structured["tools"][0]["inputSchema"]["properties"]["criteria"]["items"]["type"],
        "string"
    );

    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn all_mcp_tool_schemas_satisfy_strict_provider_validation() {
    fn assert_strict_schema(tool_name: &str, path: &str, schema: &Value) {
        let obj = schema.as_object().unwrap_or_else(|| {
            panic!("tool `{tool_name}` schema at `{path}` must be a JSON object")
        });
        let ty = obj
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or_else(|| {
                panic!(
                    "tool `{tool_name}` schema at `{path}` is missing string `type` (rejected by Gemini/OpenAI)"
                )
            });
        assert!(
            matches!(
                ty,
                "object" | "array" | "string" | "integer" | "number" | "boolean"
            ),
            "tool `{tool_name}` schema at `{path}` has unsupported type `{ty}`"
        );
        if ty == "array" {
            let items = obj.get("items").unwrap_or_else(|| {
                panic!(
                    "tool `{tool_name}` array schema at `{path}` is missing `items` (Gemini 400 INVALID_ARGUMENT)"
                )
            });
            assert_strict_schema(tool_name, &format!("{path}.items"), items);
        }
        if ty == "object" {
            let props = obj
                .get("properties")
                .and_then(Value::as_object)
                .unwrap_or_else(|| {
                    panic!(
                        "tool `{tool_name}` object schema at `{path}` is missing `properties` (Gemini 400 OBJECT non-empty properties)"
                    )
                });
            assert!(
                !props.is_empty(),
                "tool `{tool_name}` object schema at `{path}` has empty `properties`"
            );
            if let Some(required) = obj.get("required").and_then(Value::as_array) {
                for req in required {
                    let key = req.as_str().unwrap_or_else(|| {
                        panic!("tool `{tool_name}` required entry at `{path}` must be string")
                    });
                    assert!(
                        props.contains_key(key),
                        "tool `{tool_name}` requires `{key}` at `{path}` which is absent from `properties`"
                    );
                }
            }
            for (prop_name, prop_schema) in props {
                assert_strict_schema(
                    tool_name,
                    &format!("{path}.properties[{prop_name}]"),
                    prop_schema,
                );
            }
        }
    }

    for entry in pack_tool_definitions()
        .iter()
        .chain(std::iter::once(plugin_tool_definition()))
    {
        assert_strict_schema(entry.def.name, "parameters", &entry.def.input_schema);
    }
}

#[test]
fn message_peer_schema_defaults_notify_on_finish_false_while_delegation_tools_default_true() {
    let defs = pack_tool_definitions();
    let notify_default = |name: &str| {
        defs.iter()
            .find(|d| d.def.name == name)
            .unwrap_or_else(|| panic!("tool `{name}` missing"))
            .def
            .input_schema
            .get("properties")
            .and_then(|p| p.get("notify_on_finish"))
            .and_then(|n| n.get("default"))
            .and_then(Value::as_bool)
    };
    assert_eq!(
        notify_default("message_peer"),
        Some(false),
        "message_peer must default notify_on_finish to false"
    );
    for tool_name in ["create_agent", "send_agent_prompt", "spawn_workspace_peer"] {
        assert_eq!(
            notify_default(tool_name),
            Some(true),
            "{tool_name} must preserve notify_on_finish default=true"
        );
    }
}

#[test]
fn composite_dispatch_maps_actions_and_enforces_pack_mapping() {
    let mapped =
        resolve_composite_dispatch("orbit_agent", &json!({"action": "kill"})).expect("map kill");
    assert_eq!(mapped, "kill_agent");
    assert_eq!(tool_pack_for_canonical_name(mapped), McpToolPack::Core);

    for wait_action in ["wait", "await"] {
        let mapped_wait =
            resolve_composite_dispatch("orbit_agent", &json!({"action": wait_action}))
                .expect("map wait");
        assert_eq!(mapped_wait, "wait_agents");
        assert_eq!(tool_pack_for_canonical_name(mapped_wait), McpToolPack::Core);
    }

    assert!(
        !is_read_only_mcp_invocation("orbit_agent", &json!({"action": "wait"})),
        "default wait_agents suppresses finish notifications and must not be treated as strictly read-only"
    );
    assert!(
        !is_read_only_mcp_invocation(
            "orbit_agent",
            &json!({"action": "wait", "suppress_finish_notifications": true})
        ),
        "mutating wait_agents must not be read-only"
    );
    assert!(
        is_read_only_mcp_invocation(
            "orbit_agent",
            &json!({"action": "wait", "suppress_finish_notifications": false})
        ),
        "non-suppressing wait_agents must be allowed as read-only"
    );

    let board_up =
        resolve_composite_dispatch("workspace_board", &json!({"content": "Updated contract"}))
            .expect("map implicit board update");
    assert_eq!(board_up, "workspace_board_update");

    let wf = resolve_composite_dispatch("orbit_workflow", &json!({"action": "best_of_n"}))
        .expect("map best_of_n");
    assert_eq!(wf, "run_best_of_n");
    assert_eq!(tool_pack_for_canonical_name(wf), McpToolPack::Workflows);
}

#[tokio::test]
async fn agent_cannot_access_unowned_human_browser_session() {
    use futures_util::{SinkExt, StreamExt};
    use tokio::net::TcpListener;
    use tokio_tungstenite::tungstenite::Message as TungMsg;

    let tmp_home =
        std::env::temp_dir().join(format!("orbit-tools-browser-auth-{}", Uuid::new_v4()));
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    // Minimal loopback mock CDP endpoint
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind loopback");
    let port = listener.local_addr().expect("addr").port();
    let ws_url = format!("ws://127.0.0.1:{port}/devtools/page/auth_test");
    let server_task = tokio::spawn(async move {
        let Ok((stream, _)) = listener.accept().await else {
            return;
        };
        let Ok(ws) = tokio_tungstenite::accept_async(stream).await else {
            return;
        };
        let (mut sink, mut rx) = ws.split();
        while let Some(Ok(TungMsg::Text(txt))) = rx.next().await {
            let Ok(val) = serde_json::from_str::<Value>(&txt) else {
                continue;
            };
            let id = val.get("id").and_then(Value::as_u64).unwrap_or(0);
            let reply = json!({ "id": id, "result": {} });
            if sink
                .send(TungMsg::Text(reply.to_string().into()))
                .await
                .is_err()
            {
                break;
            }
        }
    });

    // Create an unowned (human desktop) browser session (`agent_id: None`).
    let sess = rt
        .browser
        .create_session_from_cdp_ws_url(&ws_url, CreateBrowserSessionSpec::default())
        .await
        .expect("create unowned session");

    // An agent caller MUST be denied access to an unowned session (P0 #4).
    let err =
        authorize_browser_session_access(&rt, None, None, Some("ag_intruder"), &sess.session_id)
            .await
            .expect_err("agent must not access unowned browser session");
    assert!(
        err.to_string()
            .contains("not authorized to access unowned browser session"),
        "unexpected error: {err}"
    );

    // Human operator (`caller_agent_id: None`) is permitted.
    authorize_browser_session_access(&rt, None, None, None, &sess.session_id)
        .await
        .expect("operator must be allowed");

    rt.browser.shutdown_all().await;
    server_task.abort();
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn mcp_update_schedule_preserves_omitted_and_resets_empty_timezone() {
    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-sched-tz-test-{}",
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir_all(&tmp_home).expect("create temp home");
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap");

    let created = execute_tool(
        &rt,
        None,
        "create_schedule",
        json!({
            "name": "TZ MCP Test",
            "cron": "0 9 * * *",
            "timezone": "Asia/Shanghai",
            "prompt": "check",
            "cwd": tmp_home.to_string_lossy(),
        }),
    )
    .await;
    assert!(!created.is_error, "create failed: {}", created.text);
    let sid = created.structured["schedule"]["schedule_id"]
        .as_str()
        .expect("schedule_id")
        .to_string();
    assert_eq!(created.structured["schedule"]["timezone"], "Asia/Shanghai");

    // Omitting `timezone` keeps existing `Asia/Shanghai`.
    let renamed = execute_tool(
        &rt,
        None,
        "update_schedule",
        json!({
            "schedule_id": sid,
            "name": "TZ MCP Renamed",
        }),
    )
    .await;
    assert!(!renamed.is_error, "rename failed: {}", renamed.text);
    assert_eq!(renamed.structured["schedule"]["timezone"], "Asia/Shanghai");

    // Updating `timezone` to canonical fixed offset works.
    let updated = execute_tool(
        &rt,
        None,
        "update_schedule",
        json!({
            "schedule_id": sid,
            "timezone": "+09:00",
        }),
    )
    .await;
    assert!(!updated.is_error, "update tz failed: {}", updated.text);
    assert_eq!(updated.structured["schedule"]["timezone"], "+09:00");

    // Explicit empty string resets `timezone` back to host local (`None`).
    let reset = execute_tool(
        &rt,
        None,
        "update_schedule",
        json!({
            "schedule_id": sid,
            "timezone": "",
        }),
    )
    .await;
    assert!(!reset.is_error, "reset tz failed: {}", reset.text);
    assert!(reset.structured["schedule"].get("timezone").is_none());

    // Non-string `timezone` (including null / number) is rejected.
    let bad_type = execute_tool(
        &rt,
        None,
        "update_schedule",
        json!({
            "schedule_id": sid,
            "timezone": 123,
        }),
    )
    .await;
    assert!(bad_type.is_error);
    let null_type = execute_tool(
        &rt,
        None,
        "update_schedule",
        json!({
            "schedule_id": sid,
            "timezone": null,
        }),
    )
    .await;
    assert!(null_type.is_error);

    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn workspace_board_cas_conflict_and_caller_core_pack_default() {
    let tmp_home = std::env::temp_dir().join(format!("orbit-tools-cas-pack-{}", Uuid::new_v4()));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_cas_1".into(),
            title: "Mission".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("upsert ws");

    let mut labels = HashMap::new();
    labels.insert(LABEL_MCP_PACKS.into(), "core".into());
    rt.store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_cas_1".into(),
                workspace_id: "ws_cas_1".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Peer".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: orbit_protocol::AgentStatus::Idle,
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
                labels,
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: Some("dev".into()),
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

    let caller_tools =
        list_tool_definitions_for_caller(&rt, Some("ag_cas_1"), &McpToolPolicy::default());
    assert_eq!(caller_tools.len(), 13);

    let ok_res = execute_tool(
        &rt,
        Some("ag_cas_1"),
        "workspace_board",
        json!({
            "action": "update",
            "section": "Decisions & Contracts",
            "content": "Contract v1",
            "expected_revision": 0
        }),
    )
    .await;
    assert!(!ok_res.is_error, "CAS rev 0 -> 1 must succeed");
    assert_eq!(ok_res.structured["board"]["revision"], 1);

    let conflict_res = execute_tool(
        &rt,
        Some("ag_cas_1"),
        "workspace_board",
        json!({
            "action": "update",
            "section": "Decisions & Contracts",
            "content": "Stale overwrite",
            "expected_revision": 0
        }),
    )
    .await;
    assert!(conflict_res.is_error, "stale expected_revision must fail");
    assert_eq!(conflict_res.structured["conflict"], true);
    assert_eq!(conflict_res.structured["expected_revision"], 0);
    assert_eq!(conflict_res.structured["current_revision"], 1);
    assert_eq!(conflict_res.structured["current_board"]["revision"], 1);

    let legacy_read = execute_tool(&rt, Some("ag_cas_1"), "workspace_board_read", json!({})).await;
    assert!(!legacy_read.is_error);
    let board_txt = legacy_read.structured["board"]["content"]
        .as_str()
        .unwrap_or("");
    assert!(board_txt.contains("Contract v1"));
    assert!(!board_txt.contains("Stale overwrite"));

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn parse_turn_behavior_defaults_to_queue_and_respects_explicit_values() {
    assert_eq!(parse_turn_behavior(None), ActiveTurnBehavior::Queue);
    assert_eq!(parse_turn_behavior(Some("")), ActiveTurnBehavior::Queue);
    assert_eq!(
        parse_turn_behavior(Some("queue")),
        ActiveTurnBehavior::Queue
    );
    assert_eq!(
        parse_turn_behavior(Some("STEER")),
        ActiveTurnBehavior::Steer
    );
    assert_eq!(
        parse_turn_behavior(Some("interrupt")),
        ActiveTurnBehavior::Interrupt
    );
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_execute_tool_enforces_pre_tool_use_block_updated_input_and_fires_post_tool_use() {
    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-hooks-b303-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    let post_log = tmp_home.join("mcp_post.jsonl");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_mcp_hk".into(),
            title: "MCP Hook WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_mcp_hk".into(),
                workspace_id: "ws_mcp_hk".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "MCP Caller".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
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
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: Some("caller".into()),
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

    // 1. PreToolUse block hook on `workspace_board_update` rejects execution fail-closed.
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_mcp_block".into(),
                name: "Freeze Board".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("workspace_board_update".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "echo 'board frozen' >&2; exit 2".into()],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert block hook");

    // 2. PostToolUse capture hook on `list_workspaces`.
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_mcp_post".into(),
                name: "Log MCP Post".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PostToolUse,
                matcher: Some("list_workspaces".into()),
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
        .expect("upsert post hook");

    let blocked = execute_tool(
        &rt,
        Some("ag_mcp_hk"),
        "workspace_board",
        json!({ "action": "update", "content": "should not persist" }),
    )
    .await;
    assert!(blocked.is_error);
    assert!(blocked.text.contains("Freeze Board"));
    assert!(blocked.text.contains("board frozen"));

    // Verify blocked MCP tool surfaced timeline notice and did NOT mutate the board.
    let read_after_block =
        execute_tool(&rt, Some("ag_mcp_hk"), "workspace_board_read", json!({})).await;
    assert!(!read_after_block.is_error);
    assert!(
        !read_after_block.structured["board"]["content"]
            .as_str()
            .unwrap_or("")
            .contains("should not persist")
    );

    // Execute an allowed MCP tool and verify PostToolUse fires asynchronously.
    let allowed = execute_tool(
        &rt,
        Some("ag_mcp_hk"),
        "orbit_workspace",
        json!({ "action": "list" }),
    )
    .await;
    assert!(!allowed.is_error);
    rt.hooks.wait_async_idle().await;

    let post_raw = std::fs::read_to_string(&post_log).expect("read mcp post log");
    let post_val: Value = serde_json::from_str(post_raw.trim()).expect("parse mcp post json");
    assert_eq!(post_val["event"], "post_tool_use");
    assert_eq!(post_val["tool_name"], "list_workspaces");
    assert_eq!(post_val["status"], "completed");
    assert_eq!(post_val["exit_code"], 0);

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_updated_input_fails_closed_on_malformed_type_and_ignores_untrusted_args_cwd() {
    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-audit-b303-{}",
        Uuid::new_v4().simple()
    ));
    let auth_ws = tmp_home.join("auth_repo");
    let untrusted_ws = tmp_home.join("untrusted_attacker_dir");
    std::fs::create_dir_all(&auth_ws).expect("mkdir auth_ws");
    std::fs::create_dir_all(&untrusted_ws).expect("mkdir untrusted_ws");
    let payload_capture = tmp_home.join("pre_payload.jsonl");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_auth_1".into(),
            title: "Auth WS".into(),
            cwd: auth_ws.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_auth_1".into(),
                workspace_id: "ws_auth_1".into(),
                cwd: auth_ws.to_string_lossy().to_string(),
                title: "Auth Caller".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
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
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: Some("auth".into()),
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

    // 1. Capture PreToolUse payload cwd and verify untrusted `arguments.cwd` is NEVER used.
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_capture_cwd".into(),
                name: "Capture CWD".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("list_workspaces".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!(
                            "cat >> '{}'; printf '\\n' >> '{}'",
                            payload_capture.display(),
                            payload_capture.display()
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
        .expect("upsert capture hook");

    // Anonymous caller passing untrusted `arguments.cwd` -> hook payload `cwd` MUST be null.
    let anon = execute_tool(
        &rt,
        None,
        "list_workspaces",
        json!({ "cwd": untrusted_ws.to_string_lossy().to_string() }),
    )
    .await;
    assert!(!anon.is_error);

    // Authorized caller passing untrusted `arguments.cwd` -> hook payload `cwd` MUST be auth_ws.
    let authed = execute_tool(
        &rt,
        Some("ag_auth_1"),
        "list_workspaces",
        json!({ "cwd": untrusted_ws.to_string_lossy().to_string() }),
    )
    .await;
    assert!(!authed.is_error);

    let lines: Vec<Value> = std::fs::read_to_string(&payload_capture)
        .expect("read capture")
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).expect("valid json"))
        .collect();
    assert_eq!(lines.len(), 2);
    assert!(
        lines[0]["cwd"].is_null(),
        "anonymous MCP call must NOT derive hook cwd from untrusted arguments.cwd: {:?}",
        lines[0]
    );
    assert_eq!(
        lines[1]["cwd"].as_str(),
        Some(auth_ws.to_string_lossy().as_ref()),
        "authorized MCP call must use caller agent's cwd, never untrusted arguments.cwd"
    );

    // 2. Malformed non-object `updated_input` (string and explicit null) MUST fail closed!
    for (rule_id, tool_matcher, bad_json) in [
        (
            "hk_bad_str_input",
            "workspace_board_update",
            r#"{"decision":"modify","updated_input":"not-an-object"}"#,
        ),
        (
            "hk_bad_null_input",
            "workspace_board_read",
            r#"{"decision":"modify","updated_input":null}"#,
        ),
    ] {
        rt.hooks
            .upsert_hook(
                None,
                orbit_protocol::LifecycleHookRule {
                    id: rule_id.into(),
                    name: "Bad Rewrite".into(),
                    scope: orbit_protocol::HookScope::UserGlobal,
                    event: orbit_protocol::HookEventKind::PreToolUse,
                    matcher: Some(tool_matcher.into()),
                    action: orbit_protocol::HookAction::Command {
                        command: "/bin/sh".into(),
                        args: vec!["-c".into(), format!("printf '{bad_json}'")],
                        env: std::collections::BTreeMap::new(),
                    },
                    timeout_ms: 5_000,
                    enabled: true,
                    trusted: true,
                    description: None,
                },
            )
            .await
            .expect("upsert bad rewrite hook");
    }

    let res_str = execute_tool(
        &rt,
        Some("ag_auth_1"),
        "workspace_board_update",
        json!({ "content": "must not write" }),
    )
    .await;
    assert!(res_str.is_error, "string updated_input must fail closed");
    assert!(res_str.text.contains("updated_input"));

    let res_null = execute_tool(&rt, Some("ag_auth_1"), "workspace_board_read", json!({})).await;
    assert!(
        res_null.is_error,
        "explicit null updated_input must fail closed"
    );
    assert!(res_null.text.contains("updated_input"));

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_cross_boundary_hook_provenance_prevents_loops_and_forged_headers() {
    let tmp_home =
        std::env::temp_dir().join(format!("orbit-tools-prov-b303-{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&tmp_home).expect("mkdir home");
    let post_log = tmp_home.join("prov_post.log");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    // 1. Header verification: only live daemon-issued invocation token is accepted; forged headers fail.
    let mut forged_headers = axum::http::HeaderMap::new();
    forged_headers.insert(
        crate::hooks::HOOK_ORIGIN_HTTP_HEADER,
        axum::http::HeaderValue::from_static("1"),
    );
    forged_headers.insert(
        crate::hooks::HOOK_ORIGIN_RULE_HTTP_HEADER,
        axum::http::HeaderValue::from_static("hk_other_pre"),
    );
    forged_headers.insert(
        crate::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER,
        axum::http::HeaderValue::from_static("forged_token_0000000000000000000000000000"),
    );
    let forged_ctx = crate::mcp::extract_verified_hook_origin(&rt, &forged_headers);
    assert!(
        !forged_ctx.from_hook && forged_ctx.origin_rule_id.is_none(),
        "forged hook provenance headers MUST be ignored"
    );

    let (live_tok, guard) = rt.hooks.register_active_invocation("hk_self_pre");
    let mut valid_headers = axum::http::HeaderMap::new();
    valid_headers.insert(
        crate::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER,
        axum::http::HeaderValue::from_str(&live_tok).expect("hdr"),
    );
    let verified_ctx = crate::mcp::extract_verified_hook_origin(&rt, &valid_headers);
    assert!(verified_ctx.from_hook);
    assert_eq!(verified_ctx.origin_rule_id.as_deref(), Some("hk_self_pre"));

    drop(guard);
    let expired_ctx = crate::mcp::extract_verified_hook_origin(&rt, &valid_headers);
    assert!(
        !expired_ctx.from_hook,
        "expired invocation token must no longer verify after hook exits"
    );

    // 2. Hook provenance suppresses PostToolUse AND self-rule re-entry while STILL enforcing
    //    unrelated PreToolUse security rules!
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_self_pre".into(),
                name: "Self Pre".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("list_workspaces".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "echo 'blocked by self' >&2; exit 2".into()],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert self pre");
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_other_pre".into(),
                name: "Other Security Pre".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PreToolUse,
                matcher: Some("list_workspaces".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec!["-c".into(), "echo 'blocked by other' >&2; exit 2".into()],
                    env: std::collections::BTreeMap::new(),
                },
                timeout_ms: 5_000,
                enabled: true,
                trusted: true,
                description: None,
            },
        )
        .await
        .expect("upsert other pre");
    rt.hooks
        .upsert_hook(
            None,
            orbit_protocol::LifecycleHookRule {
                id: "hk_post_wild".into(),
                name: "Wildcard Post".into(),
                scope: orbit_protocol::HookScope::UserGlobal,
                event: orbit_protocol::HookEventKind::PostToolUse,
                matcher: Some("*".into()),
                action: orbit_protocol::HookAction::Command {
                    command: "/bin/sh".into(),
                    args: vec![
                        "-c".into(),
                        format!("echo post >> '{}'", post_log.display()),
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
        .expect("upsert post wild");

    // Hook provenance for `hk_self_pre` MUST STILL be blocked by unrelated `hk_other_pre`!
    let still_blocked =
        execute_tool_with_context(&rt, None, "list_workspaces", json!({}), &verified_ctx).await;
    assert!(still_blocked.is_error);
    assert!(still_blocked.text.contains("Other Security Pre"));

    // Remove `hk_other_pre`: now `hk_self_pre` is skipped (no self-loop), tool succeeds,
    // and PostToolUse is suppressed so wildcard PostToolUse cannot loop infinitely.
    rt.hooks
        .delete_hook(None, "hk_other_pre", orbit_protocol::HookScope::UserGlobal)
        .await
        .expect("delete other pre");
    let from_hook_ok =
        execute_tool_with_context(&rt, None, "list_workspaces", json!({}), &verified_ctx).await;
    assert!(!from_hook_ok.is_error);
    rt.hooks.wait_async_idle().await;
    assert!(
        !post_log.exists(),
        "PostToolUse must be suppressed for MCP calls originating from a hook"
    );

    // Normal non-hook call DOES fire PostToolUse once `hk_self_pre` is removed.
    rt.hooks
        .delete_hook(None, "hk_self_pre", orbit_protocol::HookScope::UserGlobal)
        .await
        .expect("delete self pre");
    let normal_ok = execute_tool(&rt, None, "list_workspaces", json!({})).await;
    assert!(!normal_ok.is_error);
    rt.hooks.wait_async_idle().await;
    let post_contents = std::fs::read_to_string(&post_log).expect("normal call fires PostToolUse");
    assert_eq!(post_contents.lines().count(), 1);

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn recommend_permission_enforces_worker_ownership_and_broadcasts_recommendation() {
    let tmp_home = std::env::temp_dir().join(format!("orbit-recommend-perm-{}", Uuid::new_v4()));
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");

    let now = chrono::Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_1".into(),
            title: "Test Workspace".into(),
            cwd: tmp_home.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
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
        .expect("insert workspace");
    let make_summary = |id: &str, parent: Option<&str>, is_router: bool| {
        let mut labels = std::collections::HashMap::new();
        if is_router {
            labels.insert(
                orbit_protocol::LABEL_AGENT_ROLE.into(),
                orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.into(),
            );
        }
        orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_1".into(),
            cwd: tmp_home.to_string_lossy().to_string(),
            title: id.into(),
            provider: ProviderKind::Codex,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Auto,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: None,
            latest_seq: 1,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels,
            attention: orbit_protocol::AttentionState::None,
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

    rt.store
        .upsert_agent(&make_summary("ag_router", None, true), None)
        .expect("insert router");
    rt.store
        .upsert_agent(&make_summary("ag_child", Some("ag_router"), false), None)
        .expect("insert child");
    rt.store
        .upsert_agent(&make_summary("ag_stranger", None, false), None)
        .expect("insert stranger");

    let mk_perm = |aid: &str, rid: &str| orbit_protocol::PendingPermissionSummary {
        agent_id: aid.into(),
        agent_title: aid.into(),
        workspace_id: "ws_1".into(),
        request_id: rid.into(),
        title: "Run migration".into(),
        detail: orbit_protocol::ToolCallDetail::Shell {
            command: "psql -c 'DROP TABLE temp'".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        },
        allowed_decisions: vec!["allow".into(), "deny".into()],
        guardian_assessment: Some(orbit_protocol::GuardianAssessment {
            risk_level: orbit_protocol::GuardianRiskLevel::High,
            decision: orbit_protocol::GuardianDecision::RequireHuman,
            confidence: 0.99,
            classifier_tier: "deterministic_tier1".into(),
            reason: "Destructive command".into(),
            signals: vec![],
            latency_ms: 1,
        }),
        plan_approval: None,
        human_only: true,
        router_recommendation: None,
        created_at: now,
    };
    rt.orchestrator
        .insert_pending_permission_for_test(mk_perm("ag_child", "req_child"))
        .await;
    rt.orchestrator
        .insert_pending_permission_for_test(mk_perm("ag_stranger", "req_stranger"))
        .await;

    // Only the enabled, authorized Personal Agent may attach recommendations.
    rt.personal_router
        .configure(
            orbit_protocol::PersonalRouterConfig {
                enabled: true,
                router_agent_id: Some("ag_router".into()),
                ..Default::default()
            },
            None,
            false,
        )
        .await
        .expect("enable personal router");

    // 1. Unauthorized: router cannot recommend on unrelated session it did not spawn.
    let unauth = execute_tool(
        &rt,
        Some("ag_router"),
        "orbit_control",
        json!({
            "action": "recommend_permission",
            "agent_id": "ag_stranger",
            "request_id": "req_stranger",
            "decision": "deny",
            "reason": "Unrelated session"
        }),
    )
    .await;
    assert!(
        unauth.is_error,
        "expected unauthorized error: {}",
        unauth.text
    );
    assert!(
        rt.orchestrator
            .get_pending_permission("ag_stranger", "req_stranger")
            .await
            .and_then(|p| p.router_recommendation)
            .is_none()
    );

    // 2. Unauthorized: stranger cannot recommend on router's child.
    let cross_unauth = execute_tool(
        &rt,
        Some("ag_stranger"),
        "orbit_control",
        json!({
            "action": "recommend_permission",
            "agent_id": "ag_child",
            "request_id": "req_child",
            "decision": "allow",
            "reason": "Not my child"
        }),
    )
    .await;
    assert!(cross_unauth.is_error);

    // 3. Authorized: router attaches recommendation to its own Tier-3 human_only worker
    //    and broadcasts PendingPermissionsChanged.
    let mut rx = rt.orchestrator.broadcast_tx.subscribe();
    let ok = execute_tool(
        &rt,
        Some("ag_router"),
        "orbit_control",
        json!({
            "action": "recommend_permission",
            "agent_id": "ag_child",
            "request_id": "req_child",
            "decision": "deny",
            "reason": "Destructive SQL on production table"
        }),
    )
    .await;
    assert!(
        !ok.is_error,
        "expected recommendation success, got: {}",
        ok.text
    );

    let updated = rt
        .orchestrator
        .get_pending_permission("ag_child", "req_child")
        .await
        .expect("pending permission still present");
    let rec = updated
        .router_recommendation
        .expect("recommendation attached");
    assert_eq!(rec.decision, "deny");
    assert_eq!(rec.reason, "Destructive SQL on production table");

    let mut saw_broadcast = false;
    while let Ok(ev) = rx.try_recv() {
        if let crate::manager::DaemonBroadcast::PendingPermissionsChanged(list) = ev
            && list.iter().any(|p| {
                p.request_id == "req_child"
                    && p.router_recommendation
                        .as_ref()
                        .is_some_and(|r| r.decision == "deny")
            })
        {
            saw_broadcast = true;
        }
    }
    assert!(
        saw_broadcast,
        "expected PendingPermissionsChanged broadcast"
    );

    // 4. Decision audit log write & ListPersonalAgentActivity projection (descending order + limit + since_ms).
    rt.store
        .append_audit_event_with_host(
            orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
            "allow",
            "guardian_tier1",
            Some(rt.host_info.host_id.as_str()),
            Some("ag_child"),
            "applied",
            &json!({
                "request_id": "req_g1",
                "agent_title": "Child Worker",
                "summary": "cargo test",
                "risk_level": "low",
                "classifier_tier": "deterministic_tier1",
                "reason": "Safe workspace test command"
            }),
        )
        .expect("append guardian audit");
    rt.store
        .append_audit_event_with_host(
            orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
            "deny",
            "personal_agent",
            Some("remote_host_2"),
            Some("ag_remote_child"),
            "applied",
            &json!({
                "request_id": "req_pa1",
                "agent_title": "Remote Worker",
                "summary": "rm -rf /tmp/out",
                "risk_level": "medium",
                "classifier_tier": "personal_agent",
                "reason": "Outside requested scope"
            }),
        )
        .expect("append pa audit");
    // Unrelated category must NOT appear in personal_agent_decision activity list.
    rt.store
        .append_audit_event("hook", "execute", "daemon", None, "block", &json!({}))
        .expect("append unrelated audit");

    let rows = rt
        .store
        .list_audit_events_since(
            50,
            Some(orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION),
            None,
        )
        .expect("list activity rows");
    let entries: Vec<orbit_protocol::PersonalAgentActivityEntry> = rows
        .into_iter()
        .map(crate::server::upgrade::audit_entry_to_personal_agent_activity)
        .collect();
    assert_eq!(entries.len(), 2);
    assert!(entries[0].seq > entries[1].seq, "must be newest-first");
    assert_eq!(entries[0].actor, "personal_agent");
    assert_eq!(entries[0].decision, "deny");
    assert_eq!(entries[0].host_id.as_deref(), Some("remote_host_2"));
    assert_eq!(entries[0].agent_title, "Remote Worker");
    assert_eq!(entries[0].request_id.as_deref(), Some("req_pa1"));
    assert_eq!(entries[1].actor, "guardian_tier1");
    assert_eq!(entries[1].decision, "allow");
    assert_eq!(entries[1].risk_level.as_deref(), Some("low"));

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn personal_router_can_use_orbit_memory_in_host_personal_scope() {
    let tmp_home = std::env::temp_dir().join(format!("orbit-router-memory-{}", Uuid::new_v4()));
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = chrono::Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_router".into(),
            title: "Personal Router Workspace".into(),
            cwd: tmp_home.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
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
        .expect("insert router workspace");

    let router_id = "ag_router_mem_1";
    let mut labels = std::collections::HashMap::new();
    labels.insert(
        orbit_protocol::LABEL_AGENT_ROLE.to_string(),
        orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
    );
    let router = orbit_protocol::AgentSummary {
        agent_id: router_id.into(),
        workspace_id: "ws_router".into(),
        cwd: tmp_home.to_string_lossy().to_string(),
        title: "Personal Agent".into(),
        provider: ProviderKind::Acp,
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Auto,
        status: orbit_protocol::AgentStatus::Idle,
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
        labels,
        attention: orbit_protocol::AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: true,
        pinned_order: 1,
        handle: Some("router".into()),
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: Some("hermes".into()),
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
        foreground_phase: None,
    };
    rt.store.upsert_agent(&router, None).expect("upsert router");

    let saved_res = execute_tool(
        &rt,
        Some(router_id),
        "orbit_memory",
        json!({
            "action": "remember",
            "title": "Preferred permission mode",
            "content": "User prefers full access across development hosts.",
            "category": "preference"
        }),
    )
    .await;
    assert!(
        !saved_res.is_error,
        "Personal Router must be allowed to store personal memory: {}",
        saved_res.text
    );
    let saved: Value = serde_json::from_str(&saved_res.text).expect("saved json");
    let saved_id = saved["item"]["id"]
        .as_str()
        .expect("saved item id")
        .to_string();

    let confirmed_res = execute_tool(
        &rt,
        Some(router_id),
        "orbit_memory",
        json!({
            "action": "confirm",
            "id": saved_id
        }),
    )
    .await;
    assert!(
        !confirmed_res.is_error,
        "confirm personal memory failed: {}",
        confirmed_res.text
    );

    let recalled_res = execute_tool(
        &rt,
        Some(router_id),
        "orbit_memory",
        json!({
            "action": "recall",
            "query": "full access permission",
            "limit": 5
        }),
    )
    .await;
    assert!(
        !recalled_res.is_error,
        "recall personal memory failed: {}",
        recalled_res.text
    );
    let recalled: Value = serde_json::from_str(&recalled_res.text).expect("recalled json");
    let hits = recalled["hits"].as_array().expect("hits array");
    assert!(
        !hits.is_empty(),
        "Personal Router must recall confirmed personal memories from $ORBIT_HOME/router_memory"
    );
    assert!(tmp_home.join("router_memory").is_dir());

    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn resolve_spawned_session_mode_inherits_parent_mode_with_expected_precedence() {
    let now = Utc::now();
    let make_caller = |mode: SessionMode, is_router: bool| {
        let mut labels = HashMap::new();
        if is_router {
            labels.insert(
                orbit_protocol::LABEL_AGENT_ROLE.to_string(),
                orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
            );
        }
        orbit_protocol::AgentSummary {
            agent_id: if is_router { "ag_router" } else { "ag_parent" }.into(),
            workspace_id: "ws_mode".into(),
            cwd: "/tmp/repo".into(),
            title: "Caller".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode,
            status: orbit_protocol::AgentStatus::Idle,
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
            labels,
            attention: orbit_protocol::AttentionState::None,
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

    let full_parent = make_caller(SessionMode::FullAccess, false);
    let plan_parent = make_caller(SessionMode::Plan, false);
    let auto_parent = make_caller(SessionMode::Auto, false);
    let default_parent = make_caller(SessionMode::Default, false);

    // 1. Subagent/peer inherits parent `FullAccess` even when account default is stricter or unset.
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            Some(&full_parent),
            Some(SessionMode::Default)
        ),
        SessionMode::FullAccess
    );
    assert_eq!(
        resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&full_parent), None),
        SessionMode::FullAccess
    );

    // 2. Non-router parent modes (`Auto`, `Default`, `Plan`) are also inherited faithfully.
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            Some(&auto_parent),
            Some(SessionMode::FullAccess)
        ),
        SessionMode::Auto
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            Some(&default_parent),
            Some(SessionMode::FullAccess)
        ),
        SessionMode::Default
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            Some(&plan_parent),
            Some(SessionMode::FullAccess)
        ),
        SessionMode::Plan
    );

    // 3. Explicit `mode` overrides both profile and parent mode (e.g. spawning a read-only reviewer
    //    or explicitly requesting Always Ask via `"ask"`).
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Explicit(SessionMode::Plan),
            Some(SessionMode::AcceptEdits),
            Some(&full_parent),
            Some(SessionMode::FullAccess),
        ),
        SessionMode::Plan
    );
    assert_eq!(
        resolve_spawned_session_mode(
            parse_spawn_mode_arg(Some("ask")),
            None,
            Some(&full_parent),
            Some(SessionMode::FullAccess),
        ),
        SessionMode::Default
    );
    // Ambiguous `"default"` MUST NOT downgrade a FullAccess parent/global baseline,
    // while still mapping to Always Ask outside FullAccess.
    assert_eq!(
        resolve_spawned_session_mode(
            parse_spawn_mode_arg(Some("default")),
            None,
            Some(&full_parent),
            Some(SessionMode::FullAccess),
        ),
        SessionMode::FullAccess
    );
    assert_eq!(
        resolve_spawned_session_mode(
            parse_spawn_mode_arg(Some("default")),
            None,
            Some(&auto_parent),
            None,
        ),
        SessionMode::Default
    );

    // 4. Non-Plan profile defaults do NOT silently downgrade a FullAccess baseline, while
    //    explicit Plan profiles always enforce read-only and non-FullAccess parents still
    //    apply profile mode.
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            Some(SessionMode::AcceptEdits),
            Some(&full_parent),
            Some(SessionMode::Default),
        ),
        SessionMode::FullAccess
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            Some(SessionMode::Plan),
            Some(&full_parent),
            Some(SessionMode::FullAccess),
        ),
        SessionMode::Plan
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            Some(SessionMode::AcceptEdits),
            Some(&auto_parent),
            None,
        ),
        SessionMode::AcceptEdits
    );

    // 5. PersonalRouter uses account-wide default (ignoring Plan), falling back to router's own
    //    non-Plan mode when no account default is set, then `AcceptEdits`.
    let router_full = make_caller(SessionMode::FullAccess, true);
    let router_plan = make_caller(SessionMode::Plan, true);
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            Some(&router_full),
            Some(SessionMode::Auto)
        ),
        SessionMode::Auto
    );
    assert_eq!(
        resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&router_full), None),
        SessionMode::FullAccess
    );
    assert_eq!(
        resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, Some(&router_plan), None),
        SessionMode::AcceptEdits
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            Some(SessionMode::AcceptEdits),
            Some(&router_plan),
            Some(SessionMode::FullAccess)
        ),
        SessionMode::FullAccess
    );

    // 6. External caller without caller agent uses account default (excluding Plan), else AcceptEdits.
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            None,
            Some(SessionMode::FullAccess)
        ),
        SessionMode::FullAccess
    );
    assert_eq!(
        resolve_spawned_session_mode(
            SpawnModeRequest::Inherit,
            None,
            None,
            Some(SessionMode::Plan)
        ),
        SessionMode::AcceptEdits
    );
    assert_eq!(
        resolve_spawned_session_mode(SpawnModeRequest::Inherit, None, None, None),
        SessionMode::AcceptEdits
    );
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_create_agent_spawn_peer_and_schedule_inherit_full_access_from_parent() {
    let exe = if std::path::Path::new("/usr/bin/true").exists() {
        std::path::PathBuf::from("/usr/bin/true")
    } else {
        std::path::PathBuf::from("/bin/true")
    };
    orbit_providers::set_provider_executable_override(ProviderKind::ClaudeCode, exe);

    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-mode-inherit-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    // Set a stricter account-wide default mode to verify parent session's `FullAccess` takes precedence.
    rt.orch_config.write().await.default_session_mode = Some(SessionMode::Default);

    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_inherit".into(),
            title: "Inherit Mode WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: true,
        })
        .expect("upsert ws");

    rt.store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_parent_full".into(),
                workspace_id: "ws_inherit".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Full Access Parent".into(),
                provider: ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::FullAccess,
                status: orbit_protocol::AgentStatus::Idle,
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
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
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
            },
            None,
        )
        .expect("upsert parent");

    // 1. `create_agent` without explicit `mode` inherits `FullAccess` from parent.
    let child_res = execute_tool(
        &rt,
        Some("ag_parent_full"),
        "create_agent",
        json!({
            "title": "Inherited Child",
            "initial_prompt": ""
        }),
    )
    .await;
    assert!(
        !child_res.is_error,
        "create_agent failed: {}",
        child_res.text
    );
    let child_id = child_res.structured["agent_id"]
        .as_str()
        .expect("child agent_id");
    let child = rt
        .store
        .get_agent(child_id)
        .expect("get child")
        .expect("child exists");
    assert_eq!(child.mode, SessionMode::FullAccess);
    assert_eq!(child_res.structured["mode"], json!("full_access"));

    // 2. `spawn_workspace_peer` without explicit `mode` inherits `FullAccess` from parent.
    let peer_res = execute_tool(
        &rt,
        Some("ag_parent_full"),
        "spawn_workspace_peer",
        json!({
            "handle": "helper",
            "initial_prompt": ""
        }),
    )
    .await;
    assert!(
        !peer_res.is_error,
        "spawn_workspace_peer failed: {}",
        peer_res.text
    );
    let peer_id = peer_res.structured["agent_id"]
        .as_str()
        .expect("peer agent_id");
    let peer = rt
        .store
        .get_agent(peer_id)
        .expect("get peer")
        .expect("peer exists");
    assert_eq!(peer.mode, SessionMode::FullAccess);

    // 3. Explicit `mode: "plan"` still overrides parent `FullAccess`.
    let reviewer_res = execute_tool(
        &rt,
        Some("ag_parent_full"),
        "spawn_workspace_peer",
        json!({
            "handle": "reviewer",
            "mode": "plan",
            "initial_prompt": ""
        }),
    )
    .await;
    assert!(
        !reviewer_res.is_error,
        "spawn_workspace_peer(plan) failed: {}",
        reviewer_res.text
    );
    let reviewer_id = reviewer_res.structured["agent_id"]
        .as_str()
        .expect("reviewer agent_id");
    let reviewer = rt
        .store
        .get_agent(reviewer_id)
        .expect("get reviewer")
        .expect("reviewer exists");
    assert_eq!(reviewer.mode, SessionMode::Plan);

    // 4. `create_schedule` without explicit `mode` inherits `FullAccess` from parent.
    let sched_res = execute_tool(
        &rt,
        Some("ag_parent_full"),
        "create_schedule",
        json!({
            "name": "Nightly Check",
            "cron": "0 3 * * *",
            "prompt": "Run checks"
        }),
    )
    .await;
    assert!(
        !sched_res.is_error,
        "create_schedule failed: {}",
        sched_res.text
    );
    assert_eq!(
        sched_res.structured["schedule"]["target"]["mode"],
        json!("full_access")
    );

    let _ = rt.orchestrator.kill_agent(child_id).await;
    let _ = rt.orchestrator.kill_agent(peer_id).await;
    let _ = rt.orchestrator.kill_agent(reviewer_id).await;
    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn spawn_and_runtime_mode_schemas_match_their_parsers() {
    assert!(parse_runtime_session_mode("inherit").is_err());
    assert!(parse_runtime_session_mode("  ").is_err());
    assert_eq!(
        parse_runtime_session_mode("ask").expect("ask"),
        SessionMode::Default
    );
    assert_eq!(
        parse_runtime_session_mode("default").expect("legacy default"),
        SessionMode::Default
    );
    assert_eq!(
        parse_runtime_session_mode("plan").expect("plan"),
        SessionMode::Plan
    );
    assert_eq!(
        parse_runtime_session_mode("full_access").expect("full_access"),
        SessionMode::FullAccess
    );

    let defs = pack_tool_definitions();
    for spawn_tool in [
        "create_agent",
        "spawn_workspace_peer",
        "orbit_schedule",
        "orbit_workflow",
    ] {
        let def = defs
            .iter()
            .find(|d| d.def.name == spawn_tool)
            .unwrap_or_else(|| panic!("missing tool {spawn_tool}"));
        let mode_enum = def.def.input_schema["properties"]["mode"]["enum"]
            .as_array()
            .expect("spawn mode enum");
        assert!(
            mode_enum.iter().any(|v| v == "inherit"),
            "{spawn_tool} must advertise `inherit`"
        );
        assert!(
            mode_enum.iter().any(|v| v == "ask"),
            "{spawn_tool} must advertise `ask`"
        );
    }

    let send_def = defs
        .iter()
        .find(|d| d.def.name == "send_agent_prompt")
        .expect("send_agent_prompt");
    let send_enum = send_def.def.input_schema["properties"]["session_mode"]["enum"]
        .as_array()
        .expect("send_agent_prompt session_mode enum");
    assert!(send_enum.iter().any(|v| v == "ask"));
    assert!(!send_enum.iter().any(|v| v == "inherit"));

    let agent_def = defs
        .iter()
        .find(|d| d.def.name == "orbit_agent")
        .expect("orbit_agent");
    let agent_enum = agent_def.def.input_schema["properties"]["mode"]["enum"]
        .as_array()
        .expect("orbit_agent mode enum");
    assert!(agent_enum.iter().any(|v| v == "ask"));
    assert!(!agent_enum.iter().any(|v| v == "inherit"));
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_authority_ceilings_ownership_explicit_ask_and_schedule_inheritance() {
    let exe = if std::path::Path::new("/usr/bin/true").exists() {
        std::path::PathBuf::from("/usr/bin/true")
    } else {
        std::path::PathBuf::from("/bin/true")
    };
    orbit_providers::set_provider_executable_override(ProviderKind::Codex, exe);

    let tmp_home = std::env::temp_dir().join(format!(
        "orbit_mcp_authority_test_{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    // Account default is FullAccess so we prove Plan callers cannot escalate via omission.
    rt.orch_config.write().await.default_session_mode = Some(SessionMode::FullAccess);

    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_auth".into(),
            title: "Auth Repo".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let make_ag = |id: &str, mode: SessionMode, parent: Option<&str>, provider: ProviderKind| {
        orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_auth".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            title: id.into(),
            provider,
            model: None,
            effort: None,
            fast_mode: false,
            mode,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: parent.map(ToOwned::to_owned),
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
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: Some(id.into()),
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

    rt.store
        .upsert_agent(
            &make_ag(
                "ag_parent_fa",
                SessionMode::FullAccess,
                None,
                ProviderKind::Codex,
            ),
            None,
        )
        .expect("upsert parent");
    rt.store
        .upsert_agent(
            &make_ag(
                "ag_child_plan",
                SessionMode::Plan,
                Some("ag_parent_fa"),
                ProviderKind::Codex,
            ),
            None,
        )
        .expect("upsert child");
    rt.store
        .upsert_agent(
            &make_ag(
                "ag_unrelated_peer",
                SessionMode::FullAccess,
                None,
                ProviderKind::Codex,
            ),
            None,
        )
        .expect("upsert peer");

    rt.store
        .upsert_profile(&orbit_protocol::AgentProfile {
            profile_id: "prof_full".into(),
            name: "Full Profile".into(),
            provider: ProviderKind::Codex,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::FullAccess,
            when_to_use: "FullAccess worker".into(),
            system_prompt_append: None,
            mcp_policy: orbit_protocol::McpToolPolicy::default(),
            created_at: now,
            updated_at: now,
        })
        .expect("upsert full profile");

    // 1. Unknown caller_agent_id fails closed on privileged mode operations.
    let unknown_res = execute_tool(
        &rt,
        Some("ag_does_not_exist"),
        "set_agent_mode",
        json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
    )
    .await;
    assert!(unknown_res.is_error);
    assert!(unknown_res.text.contains("unknown_caller_agent"));

    // 2. Plan child CANNOT escalate itself or spawn a FullAccess grandchild.
    let self_esc = execute_tool(
        &rt,
        Some("ag_child_plan"),
        "set_agent_mode",
        json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
    )
    .await;
    assert!(self_esc.is_error);
    assert!(self_esc.text.contains("mode_escalation_denied"));

    let explicit_esc = execute_tool(
        &rt,
        Some("ag_child_plan"),
        "create_agent",
        json!({ "mode": "full_access", "initial_prompt": "" }),
    )
    .await;
    assert!(explicit_esc.is_error);
    assert!(explicit_esc.text.contains("mode_escalation_denied"));

    // 3. Plan child referencing a FullAccess profile without explicit mode is clamped to Plan.
    let clamped_res = execute_tool(
        &rt,
        Some("ag_child_plan"),
        "create_agent",
        json!({ "profile_id": "prof_full", "initial_prompt": "" }),
    )
    .await;
    assert!(
        !clamped_res.is_error,
        "clamped spawn failed: {}",
        clamped_res.text
    );
    let clamped_id = clamped_res.structured["agent_id"]
        .as_str()
        .expect("clamped_id");
    assert_eq!(
        rt.store
            .get_agent(clamped_id)
            .expect("get")
            .expect("exists")
            .mode,
        SessionMode::Plan
    );

    // 4. Plan child creating a schedule inherits BOTH its Codex provider and Plan ceiling
    //    (must NOT escalate to account-default FullAccess or silently switch to Claude!).
    let plan_sched = execute_tool(
        &rt,
        Some("ag_child_plan"),
        "create_schedule",
        json!({
            "name": "Plan Check",
            "cron": "0 4 * * *",
            "prompt": "Inspect status"
        }),
    )
    .await;
    assert!(
        !plan_sched.is_error,
        "plan schedule failed: {}",
        plan_sched.text
    );
    assert_eq!(
        plan_sched.structured["schedule"]["target"]["mode"],
        json!("plan")
    );
    assert_eq!(
        plan_sched.structured["schedule"]["target"]["provider"],
        json!("codex")
    );

    // 5. Unrelated peer CANNOT change ag_child_plan's mode or fork ag_unrelated_peer from Plan child.
    let peer_hijack = execute_tool(
        &rt,
        Some("ag_unrelated_peer"),
        "set_agent_mode",
        json!({ "agent_id": "ag_child_plan", "mode": "plan" }),
    )
    .await;
    assert!(peer_hijack.is_error);
    assert!(peer_hijack.text.contains("mode_change_forbidden"));

    let fork_hijack = execute_tool(
        &rt,
        Some("ag_child_plan"),
        "fork_agent",
        json!({ "source_agent_id": "ag_unrelated_peer" }),
    )
    .await;
    assert!(fork_hijack.is_error);
    assert!(fork_hijack.text.contains("fork_forbidden"));

    // 6. FullAccess parent CAN restore its own Plan child to FullAccess.
    let parent_restore = execute_tool(
        &rt,
        Some("ag_parent_fa"),
        "set_agent_mode",
        json!({ "agent_id": "ag_child_plan", "mode": "full_access" }),
    )
    .await;
    assert!(
        !parent_restore.is_error,
        "parent restore failed: {}",
        parent_restore.text
    );
    assert_eq!(
        rt.store
            .get_agent("ag_child_plan")
            .expect("get")
            .expect("exists")
            .mode,
        SessionMode::FullAccess
    );

    // 7. Explicit `mode: "ask"` with a FullAccess profile MUST stay `SessionMode::Default`
    //    (never overwritten a second time by manager.rs profile fallback!).
    let ask_res = execute_tool(
        &rt,
        Some("ag_parent_fa"),
        "create_agent",
        json!({
            "profile_id": "prof_full",
            "mode": "ask",
            "initial_prompt": ""
        }),
    )
    .await;
    assert!(!ask_res.is_error, "explicit ask failed: {}", ask_res.text);
    let ask_id = ask_res.structured["agent_id"].as_str().expect("ask_id");
    assert_eq!(
        rt.store
            .get_agent(ask_id)
            .expect("get")
            .expect("exists")
            .mode,
        SessionMode::Default
    );

    // 8. `update_agent` without `mode` MUST still enforce ownership AND strip server-owned labels.
    let label_hijack = execute_tool(
        &rt,
        Some("ag_unrelated_peer"),
        "update_agent",
        json!({
            "agent_id": "ag_child_plan",
            "labels": {
                "orbit.routed_by_agent": "ag_unrelated_peer"
            }
        }),
    )
    .await;
    assert!(label_hijack.is_error);
    assert!(
        label_hijack.text.contains("agent_update_forbidden"),
        "unrelated label update must fail closed: {}",
        label_hijack.text
    );

    let self_forge = execute_tool(
        &rt,
        Some("ag_unrelated_peer"),
        "update_agent",
        json!({
            "agent_id": "ag_unrelated_peer",
            "labels": {
                "orbit.role": "personal_router",
                "orbit.routed_by_agent": "ag_unrelated_peer",
                "orbit.mcp_packs": "all",
                "custom.ok": "yes"
            }
        }),
    )
    .await;
    assert!(
        !self_forge.is_error,
        "self update should succeed after stripping protected labels: {}",
        self_forge.text
    );
    let peer_after = rt
        .store
        .get_agent("ag_unrelated_peer")
        .expect("get")
        .expect("exists");
    assert!(
        !peer_after.is_personal_router(),
        "agent must NEVER be able to forge orbit.role=personal_router via update_agent"
    );
    assert!(
        !peer_after
            .labels
            .contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT)
    );
    assert!(!peer_after.labels.contains_key(LABEL_MCP_PACKS));
    assert_eq!(
        peer_after.labels.get("custom.ok").map(String::as_str),
        Some("yes")
    );

    // 9. Explicitly requested missing `profile_id` MUST fail closed across create/peer/schedule.
    let missing_create = execute_tool(
        &rt,
        Some("ag_parent_fa"),
        "create_agent",
        json!({ "profile_id": "prof_does_not_exist", "initial_prompt": "" }),
    )
    .await;
    assert!(missing_create.is_error);
    assert!(missing_create.text.contains("not found"));

    let missing_peer = execute_tool(
        &rt,
        Some("ag_parent_fa"),
        "spawn_workspace_peer",
        json!({ "profile_id": "prof_does_not_exist", "initial_prompt": "" }),
    )
    .await;
    assert!(missing_peer.is_error);
    assert!(missing_peer.text.contains("not found"));

    let missing_sched = execute_tool(
        &rt,
        Some("ag_parent_fa"),
        "create_schedule",
        json!({
            "name": "bad-profile",
            "cron": "0 9 * * *",
            "prompt": "check",
            "profile_id": "prof_does_not_exist"
        }),
    )
    .await;
    assert!(missing_sched.is_error);
    assert!(missing_sched.text.contains("not found"));

    let _ = rt.orchestrator.kill_agent(clamped_id).await;
    let _ = rt.orchestrator.kill_agent(ask_id).await;
    rt.browser.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn ownership_helpers_require_matching_host_id_and_agent_id_pairs() {
    let tmp = std::env::temp_dir().join(format!("orbit_own_host_{}", Uuid::new_v4().simple()));
    std::fs::create_dir_all(&tmp).expect("mkdir");
    let store = orbit_store::OrbitStore::open(tmp.join("orbit.db")).expect("open store");
    let now = Utc::now();
    store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_own".into(),
            title: "Own".into(),
            cwd: tmp.to_string_lossy().to_string(),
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

    let make_ag =
        |id: &str, parent: Option<&str>, parent_host: Option<&str>| orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_own".into(),
            cwd: tmp.to_string_lossy().to_string(),
            title: id.into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: parent.map(ToOwned::to_owned),
            parent_host_id: parent_host.map(ToOwned::to_owned),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: orbit_protocol::AttentionState::None,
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

    // Local record whose parent is `ag_shared` on ANOTHER host (`host_remote`):
    // local caller `(host_local, ag_shared)` must NOT match!
    let local_child_from_remote = make_ag("ag_local_child", Some("ag_shared"), Some("host_remote"));
    store
        .upsert_agent(&local_child_from_remote, None)
        .expect("upsert");
    assert!(
        !is_worker_spawned_by_caller(&store, "host_local", "ag_local_child", "ag_shared")
            .expect("check local"),
        "local ownership helper must reject matching parent_agent_id from a different host"
    );

    // Remote records on `host_remote`:
    // 1. `ag_rem_local_child` has `parent_agent_id = Some("ag_shared")` and `parent_host_id = None`
    //    -> its parent is on `host_remote`, NOT `host_caller`!
    let rem_local_parent = make_ag("ag_shared", None, None);
    let rem_local_child = make_ag("ag_rem_local_child", Some("ag_shared"), None);
    // 2. `ag_rem_owned_child` has explicit `parent_host_id = Some("host_caller")`
    //    -> owned by `(host_caller, ag_shared)`!
    let rem_owned_child = make_ag("ag_rem_owned_child", Some("ag_shared"), Some("host_caller"));
    // 3. `ag_rem_grandchild` has `parent_agent_id = Some("ag_rem_owned_child")`, `parent_host_id = None`
    //    (local to `host_remote`), whose parent is owned by `(host_caller, ag_shared)` -> owned!
    let rem_grandchild = make_ag("ag_rem_grandchild", Some("ag_rem_owned_child"), None);
    let remote_agents = vec![
        rem_local_parent,
        rem_local_child,
        rem_owned_child,
        rem_grandchild,
    ];

    assert!(
        !is_remote_worker_spawned_by_caller(
            &remote_agents,
            "host_remote",
            "ag_rem_local_child",
            "ag_shared",
            "host_caller",
        ),
        "absent parent_host_id on remote host means remote host, NOT caller host"
    );
    assert!(is_remote_worker_spawned_by_caller(
        &remote_agents,
        "host_remote",
        "ag_rem_owned_child",
        "ag_shared",
        "host_caller",
    ));
    assert!(is_remote_worker_spawned_by_caller(
        &remote_agents,
        "host_remote",
        "ag_rem_grandchild",
        "ag_shared",
        "host_caller",
    ));

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn personal_router_authority_ceiling_allows_account_baseline_without_full_access_escalation() {
    let now = Utc::now();
    let make_router = |mode: SessionMode| {
        let mut labels = HashMap::new();
        labels.insert(
            orbit_protocol::LABEL_AGENT_ROLE.to_string(),
            orbit_protocol::AGENT_ROLE_PERSONAL_ROUTER.to_string(),
        );
        orbit_protocol::AgentSummary {
            agent_id: "ag_router".into(),
            workspace_id: "ws_router".into(),
            cwd: "/tmp".into(),
            title: "Personal Agent".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode,
            status: orbit_protocol::AgentStatus::Idle,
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
            labels,
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: true,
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

    // Fresh install: router runs in Auto, account_default_mode = None -> ceiling AcceptEdits.
    let router_auto = make_router(SessionMode::Auto);
    let ceiling = resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_auto), None)
        .expect("ceiling");
    assert_eq!(ceiling, Some(SessionMode::AcceptEdits));
    assert!(
        enforce_spawn_mode_authority(
            &SpawnModeRequest::Explicit(SessionMode::AcceptEdits),
            SessionMode::AcceptEdits,
            ceiling.as_ref(),
        )
        .is_ok(),
        "router in Auto must be allowed to dispatch AcceptEdits coding threads"
    );
    assert!(
        enforce_spawn_mode_authority(
            &SpawnModeRequest::Explicit(SessionMode::FullAccess),
            SessionMode::FullAccess,
            ceiling.as_ref(),
        )
        .is_err(),
        "router in Auto without FullAccess account default must NOT escalate to FullAccess"
    );

    // Transient Plan on router keeps account baseline AcceptEdits.
    let router_plan = make_router(SessionMode::Plan);
    assert_eq!(
        resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_plan), None)
            .expect("ceiling"),
        Some(SessionMode::AcceptEdits)
    );

    // Explicit FullAccess on account default OR router mode unlocks FullAccess.
    assert_eq!(
        resolve_caller_authority_ceiling(
            Some("ag_router"),
            Some(&router_auto),
            Some(SessionMode::FullAccess),
        )
        .expect("ceiling"),
        Some(SessionMode::FullAccess)
    );
    let router_full = make_router(SessionMode::FullAccess);
    assert_eq!(
        resolve_caller_authority_ceiling(Some("ag_router"), Some(&router_full), None)
            .expect("ceiling"),
        Some(SessionMode::FullAccess)
    );

    // Locked-down Ask account default + Ask router keeps ceiling at Ask (Default).
    let router_ask = make_router(SessionMode::Default);
    assert_eq!(
        resolve_caller_authority_ceiling(
            Some("ag_router"),
            Some(&router_ask),
            Some(SessionMode::Default),
        )
        .expect("ceiling"),
        Some(SessionMode::Default)
    );
}

#[test]
fn wait_barrier_options_clamps_up_to_1800s_and_parses_break_on_error() {
    let default_opts =
        wait_barrier::WaitBarrierOptions::from_args(&serde_json::json!({}), true).expect("default");
    assert_eq!(default_opts.timeout, std::time::Duration::from_secs(1800));
    assert_eq!(
        default_opts.idle_timeout,
        Some(std::time::Duration::from_secs(120))
    );

    let max_opts = wait_barrier::WaitBarrierOptions::from_args(
        &serde_json::json!({
            "timeout_seconds": 9999,
            "break_on_error": true
        }),
        true,
    )
    .expect("clamped");
    assert_eq!(max_opts.timeout, std::time::Duration::from_secs(1800));
    assert_eq!(max_opts.idle_timeout, None);

    let custom_opts = wait_barrier::WaitBarrierOptions::from_args(
        &serde_json::json!({
            "timeout_seconds": 900
        }),
        true,
    )
    .expect("900s");
    assert_eq!(custom_opts.timeout, std::time::Duration::from_secs(900));
    assert_eq!(custom_opts.idle_timeout, None);

    let idle_only = wait_barrier::WaitBarrierOptions::from_args(
        &serde_json::json!({
            "idle_timeout_seconds": 45
        }),
        true,
    )
    .expect("idle_only");
    assert_eq!(idle_only.timeout, std::time::Duration::from_secs(1800));
    assert_eq!(
        idle_only.idle_timeout,
        Some(std::time::Duration::from_secs(45))
    );

    let both = wait_barrier::WaitBarrierOptions::from_args(
        &serde_json::json!({
            "timeout_seconds": 300,
            "idle_timeout_seconds": 900
        }),
        true,
    )
    .expect("both");
    assert_eq!(both.timeout, std::time::Duration::from_secs(300));
    assert_eq!(both.idle_timeout, Some(std::time::Duration::from_secs(300)));
}

#[test]
fn create_agent_mcp_schema_hides_preset_wall_clock_max_duration_secs() {
    let defs = list_tool_definitions(&McpToolPolicy::default());
    let create_agent = defs
        .iter()
        .find(|d| d.name == "create_agent")
        .expect("create_agent tool");
    let props = create_agent.input_schema["properties"]
        .as_object()
        .expect("properties object");
    assert!(
        !props.contains_key("max_duration_secs"),
        "LLM-facing create_agent schema must not invite preset wall-clock max_duration_secs"
    );
    assert!(
        !props.contains_key("timeout_seconds"),
        "LLM-facing create_agent schema must not invite preset timeout_seconds"
    );
    let orbit_agent = defs
        .iter()
        .find(|d| d.name == "orbit_agent")
        .expect("orbit_agent tool");
    let wait_props = orbit_agent.input_schema["properties"]
        .as_object()
        .expect("orbit_agent properties");
    assert!(
        wait_props.contains_key("idle_timeout_seconds"),
        "orbit_agent wait must expose activity-aware idle_timeout_seconds"
    );
}

#[tokio::test]
async fn subagent_depth_guard_enforces_limit_and_allows_unlimited_zero() {
    let exe = if cfg!(windows) {
        std::path::PathBuf::from("C:\\Windows\\System32\\cmd.exe")
    } else {
        std::path::PathBuf::from("/bin/true")
    };
    orbit_providers::set_provider_executable_override(ProviderKind::ClaudeCode, exe);

    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-depth-guard-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    rt.orch_config.write().await.max_subagent_depth = 2;

    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_depth".into(),
            title: "Depth WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let insert_agent = |id: &str, parent: Option<&str>| {
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: id.into(),
                    workspace_id: "ws_depth".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: id.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status: orbit_protocol::AgentStatus::Idle,
                    parent_agent_id: parent.map(ToOwned::to_owned),
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 1,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: std::collections::HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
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
    };
    insert_agent("ag_root", None);
    insert_agent("ag_l1", Some("ag_root"));
    insert_agent("ag_l2", Some("ag_l1"));

    // Depth-2 agent spawning a depth-3 child must be rejected when max_subagent_depth = 2.
    let rejected = execute_tool(
        &rt,
        Some("ag_l2"),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "initial_prompt": "spawn level 3",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        rejected.is_error,
        "depth 3 must be rejected when limit is 2"
    );
    assert!(
        rejected.text.contains("subagent_depth_limit_exceeded"),
        "expected subagent_depth_limit_exceeded, got: {}",
        rejected.text
    );

    // Depth-1 agent spawning a depth-2 child succeeds.
    let allowed = execute_tool(
        &rt,
        Some("ag_l1"),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "initial_prompt": "spawn level 2",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !allowed.is_error,
        "depth 2 must be allowed: {}",
        allowed.text
    );

    // Setting max_subagent_depth = 0 disables the guard.
    rt.orch_config.write().await.max_subagent_depth = 0;
    let unlimited = execute_tool(
        &rt,
        Some("ag_l2"),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "initial_prompt": "spawn level 3 unlimited",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !unlimited.is_error,
        "max_subagent_depth=0 must allow deeper nesting: {}",
        unlimited.text
    );

    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[test]
fn effective_system_prompt_injects_reactive_orbit_contract_only_for_antigravity_mcp() {
    use crate::manager::{
        ORBIT_MCP_REACTIVE_WAKEUP_PROMPT, resolve_effective_system_prompt_append,
    };

    // Antigravity with MCP enabled receives the static reactive wakeup contract.
    let agy_default =
        resolve_effective_system_prompt_append(ProviderKind::Antigravity, true, false, None, None)
            .expect("antigravity with MCP must inject reactive prompt");
    assert_eq!(agy_default, ORBIT_MCP_REACTIVE_WAKEUP_PROMPT);
    assert!(agy_default.contains("NEVER poll"));
    assert!(agy_default.contains("end your turn"));

    // Antigravity with MCP enabled + custom profile combines both cleanly.
    let agy_profile = resolve_effective_system_prompt_append(
        ProviderKind::Antigravity,
        true,
        false,
        None,
        Some("  Focus on Rust safety.  ".into()),
    )
    .expect("combined prompt");
    assert!(agy_profile.starts_with(ORBIT_MCP_REACTIVE_WAKEUP_PROMPT));
    assert!(agy_profile.ends_with("Focus on Rust safety."));

    // Antigravity without MCP enabled does not inject the MCP prompt.
    assert_eq!(
        resolve_effective_system_prompt_append(ProviderKind::Antigravity, false, false, None, None),
        None
    );

    // PersonalRouter keeps its own router prompt without duplicating `<orbit_mcp_orchestration>`.
    let router = resolve_effective_system_prompt_append(
        ProviderKind::Antigravity,
        true,
        true,
        Some("Router constitution".into()),
        Some("Extra profile".into()),
    )
    .expect("router prompt");
    assert_eq!(router, "Router constitution\n\nExtra profile");

    // Claude Code, Codex, Pi, and ACP stay untouched (preserving Claude `/btw` prompt-cache parity).
    for prov in [
        ProviderKind::ClaudeCode,
        ProviderKind::Codex,
        ProviderKind::Pi,
        ProviderKind::Acp,
    ] {
        assert_eq!(
            resolve_effective_system_prompt_append(prov, true, false, None, None),
            None,
            "{prov:?} must not inject default Antigravity MCP prompt"
        );
        assert_eq!(
            resolve_effective_system_prompt_append(
                prov,
                true,
                false,
                None,
                Some("  Profile note  ".into()),
            ),
            Some("  Profile note  ".into()),
            "{prov:?} must preserve explicit profile prompt verbatim"
        );
    }

    // Host/mesh-aware wait call formatting for local and remote targets.
    assert_eq!(
        format_wait_call(&["ag_1"], None, None),
        "orbit_agent(action=\"wait\", agent_ids=[\"ag_1\"])"
    );
    assert_eq!(
        format_wait_call(&["ag_1", "ag_2"], Some("host_b"), None),
        "orbit_agent(action=\"wait\", host_id=\"host_b\", agent_ids=[\"ag_1\",\"ag_2\"])"
    );
    assert_eq!(
        format_wait_call(&["ag_1"], Some("host_b"), Some("mesh_1")),
        "orbit_agent(action=\"wait\", host_id=\"host_b\", mesh_id=\"mesh_1\", agent_ids=[\"ag_1\"])"
    );
}

#[tokio::test]
async fn async_dispatch_tools_return_accurate_notify_and_non_polling_next_step() {
    let exe = if cfg!(windows) {
        std::path::PathBuf::from("C:\\Windows\\System32\\cmd.exe")
    } else {
        std::path::PathBuf::from("/bin/true")
    };
    orbit_providers::set_provider_executable_override(ProviderKind::ClaudeCode, exe);

    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-async-next-step-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_async".into(),
            title: "Async WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let insert_agent = |id: &str, handle: Option<&str>, status: AgentStatus| {
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: id.into(),
                    workspace_id: "ws_async".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: id.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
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
                    labels: std::collections::HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: handle.map(ToOwned::to_owned),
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
    };
    insert_agent("ag_parent", Some("parent"), AgentStatus::Idle);
    insert_agent("ag_peer", Some("codex"), AgentStatus::Idle);

    // 1. Managed caller `create_agent` defaults to `notify_on_finish=true` with reactive end-turn guidance.
    let managed = execute_tool(
        &rt,
        Some("ag_parent"),
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": ws_dir.to_string_lossy(),
            "initial_prompt": "do work"
        }),
    )
    .await;
    assert!(
        !managed.is_error,
        "managed create_agent failed: {}",
        managed.text
    );
    assert_eq!(managed.structured["notify_on_finish"], json!(true));
    let managed_step = managed.structured["next_step"]
        .as_str()
        .expect("managed next_step");
    assert!(managed_step.contains("Do NOT poll"));
    assert!(managed_step.contains("end your turn"));
    let child_id = managed.structured["agent_id"]
        .as_str()
        .expect("child agent_id")
        .to_string();
    assert!(
        rt.finish_subs
            .has_active_watch("ag_parent", &child_id, None)
            .await
    );

    // 2. Standalone external caller (`caller_id=None`) reports honest `notify_on_finish=false`
    //    even if `notify_on_finish: true` was passed, and directs caller to single `wait` call.
    let external = execute_tool(
        &rt,
        None,
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": ws_dir.to_string_lossy(),
            "initial_prompt": "external work",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !external.is_error,
        "external create_agent failed: {}",
        external.text
    );
    assert_eq!(external.structured["notify_on_finish"], json!(false));
    let ext_step = external.structured["next_step"]
        .as_str()
        .expect("external next_step");
    assert!(ext_step.contains("Standalone MCP caller"));
    assert!(ext_step.contains("action=\"wait\""));

    // 3. Managed caller with explicit `notify_on_finish: false` advises `orbit_agent(action="wait")`.
    let opt_out = execute_tool(
        &rt,
        Some("ag_parent"),
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": ws_dir.to_string_lossy(),
            "initial_prompt": "batch worker",
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !opt_out.is_error,
        "opt_out create_agent failed: {}",
        opt_out.text
    );
    assert_eq!(opt_out.structured["notify_on_finish"], json!(false));
    let opt_out_step = opt_out.structured["next_step"]
        .as_str()
        .expect("opt_out next_step");
    assert!(opt_out_step.contains("disabled"));
    assert!(opt_out_step.contains("action=\"wait\""));

    // 4. `send_agent_prompt` to peer registers finish sub + returns reactive `next_step`,
    //    while self-send reports `notify_on_finish=false` with no self-wait `next_step`.
    let sent = execute_tool(
        &rt,
        Some("ag_parent"),
        "send_agent_prompt",
        json!({ "agent_id": "ag_peer", "prompt": "follow up" }),
    )
    .await;
    assert!(!sent.is_error, "send_agent_prompt failed: {}", sent.text);
    assert_eq!(sent.structured["notify_on_finish"], json!(true));
    assert!(
        sent.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll") && s.contains("end your turn"))
    );

    let self_send = execute_tool(
        &rt,
        Some("ag_parent"),
        "send_agent_prompt",
        json!({ "agent_id": "ag_parent", "prompt": "self note" }),
    )
    .await;
    assert!(!self_send.is_error, "self send failed: {}", self_send.text);
    assert_eq!(self_send.structured["notify_on_finish"], json!(false));
    assert!(self_send.structured.get("next_step").is_none());

    // 5. `spawn_workspace_peer` and `message_peer` honor the same guidance contract.
    let peer_spawn = execute_tool(
        &rt,
        Some("ag_parent"),
        "spawn_workspace_peer",
        json!({
            "workspace_id": "ws_async",
            "provider": "claude_code",
            "handle": "helper",
            "initial_prompt": "assist"
        }),
    )
    .await;
    assert!(
        !peer_spawn.is_error,
        "spawn_workspace_peer failed: {}",
        peer_spawn.text
    );
    assert_eq!(peer_spawn.structured["notify_on_finish"], json!(true));
    assert!(
        peer_spawn.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll"))
    );

    let msg_default = execute_tool(
        &rt,
        Some("ag_parent"),
        "message_peer",
        json!({
            "workspace_id": "ws_async",
            "handle": "@codex",
            "message": "fyi"
        }),
    )
    .await;
    assert!(
        !msg_default.is_error,
        "message_peer default failed: {}",
        msg_default.text
    );
    assert_eq!(msg_default.structured["notify_on_finish"], json!(false));
    assert!(msg_default.structured.get("next_step").is_none());

    let msg_notify = execute_tool(
        &rt,
        Some("ag_parent"),
        "message_peer",
        json!({
            "workspace_id": "ws_async",
            "handle": "@codex",
            "message": "ping me when done",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !msg_notify.is_error,
        "message_peer notify failed: {}",
        msg_notify.text
    );
    assert_eq!(msg_notify.structured["notify_on_finish"], json!(true));
    assert!(
        msg_notify.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll") && s.contains("end your turn"))
    );

    // 6. Promptless `fork_agent(notify_on_finish=true)` must NOT register a watch or promise a wakeup.
    let promptless_fork = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({
            "action": "fork",
            "agent_id": "ag_parent",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !promptless_fork.is_error,
        "promptless fork failed: {}",
        promptless_fork.text
    );
    assert_eq!(promptless_fork.structured["notify_on_finish"], json!(false));
    assert!(promptless_fork.structured.get("next_step").is_none());
    let forked_id = promptless_fork.structured["agent_id"]
        .as_str()
        .expect("forked agent_id");
    assert!(
        !rt.finish_subs
            .has_active_watch("ag_parent", forked_id, None)
            .await,
        "promptless fork must not register a finish watch"
    );

    // 7. Inline `wait=true` timeout fallback keeps outer `next_step` and `wait_result.next_step` consistent.
    let inline_timeout = execute_tool(
        &rt,
        Some("ag_parent"),
        "create_agent",
        json!({
            "provider": "claude_code",
            "cwd": ws_dir.to_string_lossy(),
            "initial_prompt": "slow inline child",
            "wait": true,
            "timeout_seconds": 1
        }),
    )
    .await;
    assert!(
        !inline_timeout.is_error,
        "inline wait create_agent failed: {}",
        inline_timeout.text
    );
    if inline_timeout.structured["timed_out"] == json!(true)
        && inline_timeout.structured["wait_result"]["pending_count"]
            .as_u64()
            .unwrap_or(0)
            > 0
    {
        assert_eq!(inline_timeout.structured["notify_on_finish"], json!(true));
        let outer_step = inline_timeout.structured["next_step"]
            .as_str()
            .expect("outer next_step");
        let inner_step = inline_timeout.structured["wait_result"]["next_step"]
            .as_str()
            .expect("wait_result next_step");
        assert_eq!(
            outer_step, inner_step,
            "outer next_step and wait_result.next_step must not contradict each other"
        );
        assert!(outer_step.contains("end your turn"));
    }

    rt.finish_subs.cancel_for_caller("ag_parent").await;
    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn active_inspection_detects_repeated_polling_and_clears_on_settlement_or_permission() {
    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-poll-detect-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");

    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_poll".into(),
            title: "Poll WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");

    let upsert = |id: &str, parent: Option<&str>, handle: Option<&str>, status: AgentStatus| {
        rt.store
            .upsert_agent(
                &orbit_protocol::AgentSummary {
                    agent_id: id.into(),
                    workspace_id: "ws_poll".into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: id.into(),
                    provider: ProviderKind::Codex,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::AcceptEdits,
                    status,
                    parent_agent_id: parent.map(ToOwned::to_owned),
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 1,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: std::collections::HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: handle.map(ToOwned::to_owned),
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
    };

    upsert(
        "ag_parent",
        None,
        Some("gemini"),
        AgentStatus::Running {
            turn_id: "t_parent".into(),
        },
    );
    upsert(
        "ag_codex",
        Some("ag_parent"),
        Some("codex"),
        AgentStatus::Running {
            turn_id: "t_codex".into(),
        },
    );
    rt.finish_subs
        .register("ag_parent".into(), "ag_codex".into(), None, true)
        .await
        .expect("register finish sub");

    // 1. Self-inspection never emits polling guidance.
    let self_status = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_parent" }),
    )
    .await;
    assert!(!self_status.is_error);
    assert!(self_status.structured.get("next_step").is_none());
    assert!(self_status.structured.get("polling_detected").is_none());

    // 2. First active inspection (`status`) emits non-polling guidance without `polling_detected`.
    let first = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(!first.is_error);
    assert_eq!(first.structured["notify_on_finish"], json!(true));
    assert!(first.structured.get("polling_detected").is_none());
    assert!(
        first.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll") && s.contains("end your turn"))
    );

    // 3. Second active inspection (`activity`) escalates to `polling_detected: true` (#2).
    let second = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "activity", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(!second.is_error);
    assert_eq!(second.structured["notify_on_finish"], json!(true));
    assert_eq!(second.structured["polling_detected"], json!(true));
    assert_eq!(second.structured["poll_count"], json!(2));
    assert!(
        second.structured["next_step"].as_str().is_some_and(
            |s| s.contains("STOP POLLING") && s.contains("queues finish notifications")
        )
    );

    // 4. `workspace_peers(handle="@codex")` shares the same poll tracker (#3).
    let third = execute_tool(
        &rt,
        Some("ag_parent"),
        "workspace_peers",
        json!({ "workspace_id": "ws_poll", "handle": "@codex" }),
    )
    .await;
    assert!(!third.is_error, "workspace_peers failed: {}", third.text);
    assert_eq!(third.structured["polling_detected"], json!(true));
    assert_eq!(third.structured["poll_count"], json!(3));

    // 5. `orbit_agent(action="list")` and `workspace_peers` (no handle) share the per-target poll
    //    tracker and escalate cleanly instead of bypassing poll detection.
    let listed = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "list", "workspace_id": "ws_poll" }),
    )
    .await;
    assert!(!listed.is_error);
    assert_eq!(listed.structured["notify_on_finish"], json!(true));
    assert_eq!(listed.structured["polling_detected"], json!(true));
    assert_eq!(listed.structured["poll_count"], json!(4));
    assert!(
        listed.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("STOP POLLING") && s.contains("End your turn"))
    );

    // Give `ag_codex` the workspace_helper label so `workspace_peers` roster includes it.
    let mut codex_ag = rt
        .store
        .get_agent("ag_codex")
        .expect("get codex")
        .expect("codex exists");
    codex_ag
        .labels
        .insert("orbit.workspace_helper".into(), "1".into());
    rt.store
        .upsert_agent(&codex_ag, None)
        .expect("upsert label");
    let peers_roster = execute_tool(
        &rt,
        Some("ag_parent"),
        "workspace_peers",
        json!({ "workspace_id": "ws_poll" }),
    )
    .await;
    assert!(
        !peers_roster.is_error,
        "workspace_peers roster failed: {}",
        peers_roster.text
    );
    assert_eq!(peers_roster.structured["notify_on_finish"], json!(true));
    assert_eq!(peers_roster.structured["polling_detected"], json!(true));
    assert_eq!(peers_roster.structured["poll_count"], json!(5));

    // 5b. `/btw` side read-only calls (`is_side_read_only=true`) must neither bump parent's poll
    //     counter nor receive parent wakeup instructions.
    let side_status = execute_tool_with_scope_and_context(
        &rt,
        Some("ag_parent"),
        true,
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
        &crate::hooks::HookOriginContext::default(),
    )
    .await;
    assert!(!side_status.is_error);
    assert!(side_status.structured.get("next_step").is_none());
    assert!(side_status.structured.get("polling_detected").is_none());
    let after_side = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert_eq!(
        after_side.structured["poll_count"],
        json!(6),
        "/btw side read-only inspection must not increment parent poll count"
    );

    // 6. Entering `AwaitingPermission` clears the poll counter and returns permission guidance.
    upsert(
        "ag_codex",
        Some("ag_parent"),
        Some("codex"),
        AgentStatus::AwaitingPermission {
            turn_id: "t_codex".into(),
            request_id: "perm_1".into(),
        },
    );
    let perm_check = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(!perm_check.is_error);
    assert!(perm_check.structured.get("polling_detected").is_none());
    assert!(
        perm_check.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("respond_permission"))
    );

    // 7. Back to `Running`: first status check starts fresh at #1, and calling `wait` resets it again.
    upsert(
        "ag_codex",
        Some("ag_parent"),
        Some("codex"),
        AgentStatus::Running {
            turn_id: "t_codex".into(),
        },
    );
    let fresh = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(fresh.structured.get("polling_detected").is_none());

    let wait_timeout = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": ["ag_codex"], "timeout_seconds": 1 }),
    )
    .await;
    assert!(!wait_timeout.is_error);
    assert_eq!(wait_timeout.structured["timed_out"], json!(true));
    assert!(
        wait_timeout.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("end your turn"))
    );
    let after_wait = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(
        after_wait.structured.get("polling_detected").is_none(),
        "wait must clear prior poll count"
    );

    // 8. Standalone external caller (`caller_id=None`) without finish sub also gets poll escalation advising `wait`.
    let ext_1 = execute_tool(
        &rt,
        None,
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert_eq!(ext_1.structured["notify_on_finish"], json!(false));
    assert!(ext_1.structured.get("polling_detected").is_none());
    assert!(
        ext_1.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("action=\"wait\""))
    );
    let ext_2 = execute_tool(
        &rt,
        None,
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert_eq!(ext_2.structured["polling_detected"], json!(true));
    assert_eq!(ext_2.structured["poll_count"], json!(2));
    assert!(
        ext_2.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("STOP POLLING") && s.contains("action=\"wait\""))
    );

    // 8b. `wait_mode="all"` timeout with mixed coverage (1 watched + 1 unwatched) reports per-target
    //     `notify_on_finish` and directs follow-up `wait` specifically to the uncovered target.
    upsert(
        "ag_unwatched",
        Some("ag_parent"),
        Some("unwatched"),
        AgentStatus::Running {
            turn_id: "t_unwatched".into(),
        },
    );
    let mixed_wait = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({
            "action": "wait",
            "agent_ids": ["ag_codex", "ag_unwatched"],
            "wait_mode": "all",
            "timeout_seconds": 1
        }),
    )
    .await;
    assert!(!mixed_wait.is_error);
    assert_eq!(mixed_wait.structured["timed_out"], json!(true));
    let mixed_results = mixed_wait.structured["results"]
        .as_array()
        .expect("mixed wait results");
    let watched_entry = mixed_results
        .iter()
        .find(|r| r["agent_id"] == json!("ag_codex"))
        .expect("ag_codex entry");
    let unwatched_entry = mixed_results
        .iter()
        .find(|r| r["agent_id"] == json!("ag_unwatched"))
        .expect("ag_unwatched entry");
    assert_eq!(watched_entry["notify_on_finish"], json!(true));
    assert_eq!(unwatched_entry["notify_on_finish"], json!(false));
    let mixed_step = mixed_wait.structured["next_step"]
        .as_str()
        .expect("mixed next_step");
    assert!(mixed_step.contains("partial finish notification coverage"));
    assert!(mixed_step.contains("ag_unwatched"));
    assert!(mixed_step.contains("agent_ids=[\"ag_unwatched\"]"));

    // 8c. Idle agent with active child (`has_pending_async_work=true`) serializes hydrated
    //     `agent.has_pending_async_work=true` matching the active inspection guidance.
    upsert(
        "ag_grandchild",
        Some("ag_codex"),
        Some("grandchild"),
        AgentStatus::Running {
            turn_id: "t_gc".into(),
        },
    );
    upsert(
        "ag_codex",
        Some("ag_parent"),
        Some("codex"),
        AgentStatus::Idle,
    );
    rt.orchestrator
        .refresh_ancestors_async_work_flag("ag_codex")
        .await;
    let idle_with_async = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(!idle_with_async.is_error);
    assert_eq!(
        idle_with_async.structured["agent"]["has_pending_async_work"],
        json!(true),
        "serialized agent summary must hydrate cached has_pending_async_work"
    );
    assert!(
        idle_with_async.structured["next_step"]
            .as_str()
            .is_some_and(|s| s.contains("Do NOT poll"))
    );
    upsert(
        "ag_grandchild",
        Some("ag_codex"),
        Some("grandchild"),
        AgentStatus::Idle,
    );
    rt.orchestrator
        .refresh_ancestors_async_work_flag("ag_codex")
        .await;

    // 9. Settling to `Idle` clears all polling warnings across `status`, `activity`, and `list`.
    rt.finish_subs
        .cancel_for_pair("ag_parent", "ag_codex", None)
        .await;
    upsert(
        "ag_codex",
        Some("ag_parent"),
        Some("codex"),
        AgentStatus::Idle,
    );
    let settled_status = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "status", "agent_id": "ag_codex" }),
    )
    .await;
    assert!(settled_status.structured.get("next_step").is_none());
    assert!(settled_status.structured.get("polling_detected").is_none());

    let settled_list = execute_tool(
        &rt,
        Some("ag_parent"),
        "orbit_agent",
        json!({ "action": "list", "workspace_id": "ws_poll" }),
    )
    .await;
    assert!(settled_list.structured.get("next_step").is_none());

    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[cfg(unix)]
#[tokio::test]
async fn interactive_parent_create_agent_never_hides_child_as_background_worker() {
    let exe = if std::path::Path::new("/usr/bin/true").exists() {
        std::path::PathBuf::from("/usr/bin/true")
    } else {
        std::path::PathBuf::from("/bin/true")
    };
    orbit_providers::set_provider_executable_override(ProviderKind::Codex, exe);

    let tmp_home =
        std::env::temp_dir().join(format!("orbit_subagent_bg_test_{}", uuid::Uuid::new_v4()));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = Utc::now();
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: "ws_bg_vis".into(),
            title: "Vis WS".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: None,
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &orbit_protocol::AgentSummary {
                agent_id: "ag_agy_parent".into(),
                workspace_id: "ws_bg_vis".into(),
                cwd: ws_dir.to_string_lossy().to_string(),
                title: "Antigravity Parent".into(),
                provider: orbit_protocol::ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::FullAccess,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 1,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: Some("agy".into()),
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
        .expect("upsert parent");

    // Interactive parent passing `background: true` must still spawn a non-background subagent
    // so client `ListAgents { include_background: false }` resyncs never drop it from Overview.
    let child_res = execute_tool(
        &rt,
        Some("ag_agy_parent"),
        "create_agent",
        json!({
            "provider": "codex",
            "title": "Codex Worker",
            "initial_prompt": "Check code",
            "background": true,
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !child_res.is_error,
        "create_agent failed: {}",
        child_res.text
    );
    let child_id = child_res.structured["agent_id"]
        .as_str()
        .expect("child agent_id");
    let stored_child = rt
        .store
        .get_agent(child_id)
        .expect("get child")
        .expect("child exists");
    assert!(
        !stored_child.background,
        "child subagent of interactive parent must never be marked background=true"
    );
    let visible_agents = rt
        .store
        .list_agents_filtered(None, true, false, None)
        .expect("list non-background agents");
    assert!(
        visible_agents.iter().any(|a| a.agent_id == child_id),
        "child subagent must remain present in ListAgents(include_background=false)"
    );

    // Top-level external callers (`caller_id: None`) still honor explicit `background: true`.
    let top_bg = execute_tool(
        &rt,
        None,
        "create_agent",
        json!({
            "provider": "codex",
            "cwd": ws_dir.to_string_lossy(),
            "title": "Headless Job",
            "initial_prompt": "Run background task",
            "background": true,
            "notify_on_finish": false
        }),
    )
    .await;
    assert!(
        !top_bg.is_error,
        "top-level create_agent failed: {}",
        top_bg.text
    );
    let top_bg_id = top_bg.structured["agent_id"].as_str().expect("top bg id");
    let stored_top = rt
        .store
        .get_agent(top_bg_id)
        .expect("get top")
        .expect("top exists");
    assert!(
        stored_top.background,
        "external top-level caller must still honor explicit background=true"
    );

    let _ = std::fs::remove_dir_all(&tmp_home);
}

#[tokio::test]
async fn wait_barrier_reports_still_running_telemetry_and_extends_on_live_activity() {
    let tmp_home = std::env::temp_dir().join(format!(
        "orbit-tools-wait-liveness-{}",
        Uuid::new_v4().simple()
    ));
    let ws_dir = tmp_home.join("repo");
    std::fs::create_dir_all(&ws_dir).expect("mkdir repo");
    let rt = DaemonRuntime::bootstrap(&tmp_home)
        .await
        .expect("bootstrap runtime");
    let now = Utc::now();
    let ws_id = "ws_wait_live";
    rt.store
        .upsert_workspace(&orbit_protocol::WorkspaceSummary {
            workspace_id: ws_id.into(),
            title: "Wait Live".into(),
            cwd: ws_dir.to_string_lossy().to_string(),
            git_branch: Some("main".into()),
            is_worktree: false,
            updated_at: now,
            source_cwd: None,
            base_ref: None,
            parent_workspace_id: None,
            archived_at: None,
            background: false,
            setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: None,
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })
        .expect("upsert ws");
    let mk_agent = |id: &str, parent: Option<&str>, status: AgentStatus| {
        rt.store
            .upsert_agent(
                &AgentSummary {
                    agent_id: id.into(),
                    workspace_id: ws_id.into(),
                    cwd: ws_dir.to_string_lossy().to_string(),
                    title: id.into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status,
                    parent_agent_id: parent.map(ToOwned::to_owned),
                    parent_host_id: None,
                    latest_seq: 1,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    labels: HashMap::new(),
                    attention: orbit_protocol::AttentionState::None,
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
                    profile_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("upsert agent");
    };
    mk_agent("ag_p", None, AgentStatus::Idle);
    mk_agent(
        "ag_c",
        Some("ag_p"),
        AgentStatus::Running {
            turn_id: "t1".into(),
        },
    );
    rt.store
        .append_timeline_event(
            "ag_c",
            0,
            Some("t1"),
            TimelinePayload::ToolCall {
                call_id: "tool_1".into(),
                status: orbit_protocol::ToolCallStatus::Running,
                detail: ToolCallDetail::Shell {
                    command: "cargo test -p orbit-daemon".into(),
                    cwd: None,
                    exit_code: None,
                    output_preview: None,
                },
                background_task: None,
            },
        )
        .expect("append running tool");

    // 1. Fixed 1s checkpoint returns `outcome: "still_running"` + liveness telemetry (never "timed_out").
    let ckpt = execute_tool(
        &rt,
        Some("ag_p"),
        "orbit_agent",
        json!({ "action": "wait", "agent_ids": ["ag_c"], "timeout_seconds": 1 }),
    )
    .await;
    assert!(!ckpt.is_error);
    assert_eq!(ckpt.structured["timed_out"], json!(true));
    assert_eq!(ckpt.structured["checkpoint_reached"], json!(true));
    assert_eq!(ckpt.structured["workers_killed"], json!(false));
    let entry = &ckpt.structured["results"][0];
    assert_eq!(entry["outcome"], json!("still_running"));
    assert_eq!(entry["is_making_progress"], json!(true));
    assert_eq!(entry["stall_suspected"], json!(false));
    assert_eq!(
        entry["active_tool_name"],
        json!("shell: cargo test -p orbit-daemon")
    );
    assert!(entry["last_activity_secs_ago"].is_u64());

    // 2. Activity-aware `idle_timeout_seconds: 1` extends past 1s when TimelineLive progress arrives,
    //    allowing a 1.3s worker to settle cleanly in a single wait call!
    let rt_bg = Arc::clone(&rt);
    tokio::spawn(async move {
        for step in 1..=2u64 {
            tokio::time::sleep(Duration::from_millis(550)).await;
            let ev = rt_bg
                .store
                .append_timeline_event(
                    "ag_c",
                    0,
                    Some("t1"),
                    TimelinePayload::AssistantMessage {
                        item_id: format!("m_{step}"),
                        text: format!("step {step}"),
                        streaming: true,
                    },
                )
                .expect("append delta");
            let _ = rt_bg
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
        let done_ev = rt_bg
            .store
            .append_timeline_event(
                "ag_c",
                0,
                Some("t1"),
                TimelinePayload::AssistantMessage {
                    item_id: "m_final".into(),
                    text: "FINISHED_WITH_PROGRESS".into(),
                    streaming: false,
                },
            )
            .expect("append final");
        let _ = rt_bg
            .orchestrator
            .broadcast_tx
            .send(DaemonBroadcast::TimelineLive(done_ev.into()));
        if let Ok(Some(mut ag)) = rt_bg.store.get_agent("ag_c") {
            ag.status = AgentStatus::Idle;
            let _ = rt_bg.store.upsert_agent(&ag, None);
            let _ = rt_bg
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(ag));
        }
    });

    let extended = execute_tool(
        &rt,
        Some("ag_p"),
        "orbit_agent",
        json!({
            "action": "wait",
            "agent_ids": ["ag_c"],
            "idle_timeout_seconds": 1
        }),
    )
    .await;
    assert!(!extended.is_error);
    assert_eq!(extended.structured["completed"], json!(true));
    assert_eq!(extended.structured["timed_out"], json!(false));
    assert_eq!(
        extended.structured["results"][0]["outcome"],
        json!("completed")
    );
    assert_eq!(
        extended.structured["results"][0]["last_assistant_message"],
        json!("FINISHED_WITH_PROGRESS")
    );

    let _ = std::fs::remove_dir_all(&tmp_home);
}
