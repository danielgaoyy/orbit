use crate::OhosCoreFacade;

#[test]
fn routing_and_account_facade_validates_inputs() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    assert!(facade.get_task_routing_policy_json("").is_err());
    assert!(
        facade
            .update_task_routing_policy_json("host_1", "{")
            .is_err()
    );
    assert!(facade.resolve_task_route_json("{").is_err());
    assert!(facade.list_account_slots_json("   ").is_err());
    assert!(facade.create_account_slot_json("{").is_err());
    assert!(
        facade
            .create_account_slot_json(r#"{"host_id":"h1","provider":"not_a_provider","label":"W"}"#)
            .is_err()
    );
    assert!(
        facade
            .delete_account_slot_json("h1", "bad", "slot_1")
            .is_err()
    );
    assert!(
        facade
            .set_default_account_slot_json("h1", "codex", "")
            .is_err()
    );
    assert!(facade.set_account_failover_policy_json("h1", "{").is_err());
    assert!(
        facade
            .switch_conversation_account_json("h1", "", None, false)
            .is_err()
    );
    assert!(
        facade
            .reconcile_conversation_failover_json("h1", "ag_1", "unknown_action")
            .is_err()
    );
    assert!(
        facade
            .refresh_recommended_task_routing_json("", None, false)
            .is_err()
    );
    assert!(facade.list_cli_harnesses_json("", false).is_err());
    assert!(
        facade
            .update_cli_harnesses_json("h1", "{not_array", false, true)
            .is_err()
    );
    assert!(facade.refresh_provider_models_now_json(" ", true).is_err());
}

#[test]
fn wave0_ohos_command_kernel_side_thread_key_and_rewind_restore_paths() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    // 1. suggest_workspace_verify_command handles uncached host gracefully (returns None).
    assert_eq!(
        facade.suggest_workspace_verify_command("unknown_host", "/repo"),
        None
    );

    // 2. Side-question DTOs preserve explicit `thread_key` instead of discarding it.
    let ask_payload: crate::dto::OhosAskSideQuestionPayload = serde_json::from_str(
        r#"{"host_id":"h1","cwd":"/repo","provider":"claude_code","question":"hi","thread_key":"btw-abc123"}"#,
    )
    .expect("deserialize ask side payload");
    assert_eq!(ask_payload.thread_key.as_deref(), Some("btw-abc123"));

    let warm_payload: crate::dto::OhosWarmSideSessionPayload = serde_json::from_str(
        r#"{"host_id":"h1","cwd":"/repo","provider":"claude_code","thread_key":"btw-warm-1"}"#,
    )
    .expect("deserialize warm side payload");
    assert_eq!(warm_payload.thread_key.as_deref(), Some("btw-warm-1"));

    // 3. rewind_agent_request_json accepts `restore_paths` without dropping or failing JSON parse
    //    (returns offline/unknown host error rather than JSON schema error).
    let err = facade
        .rewind_agent_request_json(
            r#"{"host_id":"missing_host","agent_id":"ag_1","to_before_seq":10,"restore_files":true,"restore_paths":["src/lib.rs"]}"#
                .to_string(),
        )
        .expect_err("missing host should fail RPC cleanly");
    assert!(
        !err.contains("JSON"),
        "expected host/connection error, got: {err}"
    );
}

#[test]
fn wave1_ohos_safety_status_shelf_and_accounts_projection_exports() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    assert_eq!(
        facade.assess_shell_command_risk("git push --force"),
        "critical"
    );
    assert!(facade.is_potentially_destructive_shell_snippet("echo hi > /dev/disk0"));
    assert_eq!(
        facade.resolve_notification_actions_mode(Some("req_1"), true, false, Some("low")),
        "open_to_review_only"
    );
    assert_eq!(facade.parse_notification_action_token("deny"), "deny");
    assert_eq!(
        facade.sanitize_notification_text("hi\tthere", 20),
        "hi there"
    );
    assert!(facade.is_hour_in_quiet_window(1, 23, 7));

    let verdict_json = facade
        .assess_permission_safety_json(
            r#"{"request_id":"r1","title":"Run shell","command_or_path":"cargo test","is_shell_tool":true,"allowed_decisions":["allow"]}"#,
        )
        .expect("assess_permission_safety_json");
    let verdict: serde_json::Value = serde_json::from_str(&verdict_json).expect("valid json");
    assert_eq!(verdict["batch_eligible"], serde_json::Value::Bool(false));

    let criteria_json = facade
        .extract_goal_criteria_from_plan_markdown_json("- [ ] Ship wave 1\n- [ ] Verify", 10)
        .expect("criteria json");
    assert!(criteria_json.contains("Ship wave 1"));
    assert_eq!(facade.format_loop_cadence("@every 120s"), "2m");

    let window_json = facade
        .parse_quota_window_label_json("codex", "Codex · Weekly Window")
        .expect("window json");
    assert!(window_json.contains(r#""kind":"weekly""#));
    assert_eq!(
        facade.resolve_quota_error_key(Some("HTTP 401 unauthorized")),
        "usage.quotaErrorAuthExpired"
    );
    let hermes_json = facade
        .parse_hermes_slot_id_json("hermes:anthropic:k1")
        .expect("hermes json")
        .expect("some hermes");
    assert!(hermes_json.contains(r#""pool":"anthropic""#));
}

#[test]
fn wave2_ohos_stage_activity_wave_disambiguation_and_side_question_exports() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    let wave_json = facade
        .summarize_stage_activity_wave_json(
            r#"{"running_subagents_count":1,"awaiting_subagents_count":1,"running_background_tasks":[],"armed_timers_count":0,"has_active_goal":false,"is_foreground_running":true}"#,
        )
        .expect("summarize_stage_activity_wave_json")
        .expect("awaiting subagent surfaces during foreground");
    let wave: serde_json::Value = serde_json::from_str(&wave_json).expect("valid json");
    assert_eq!(wave["tone"], serde_json::Value::String("warning".into()));
    assert_eq!(wave["awaiting_subagent_count"], serde_json::json!(1));
    assert_eq!(wave["running_subagent_count"], serde_json::json!(0));

    let labels_json = facade
        .disambiguate_file_paths_json(r#"["a/mod.rs","b/mod.rs","c/lib.rs"]"#)
        .expect("disambiguate_file_paths_json");
    assert_eq!(labels_json, r#"["a/mod.rs","b/mod.rs","lib.rs"]"#);

    assert_eq!(
        facade.canonical_side_question_scope_key("h1", Some("ag1"), None, Some("t2")),
        "h1::agent:ag1::sq:t2"
    );

    let overview_json = facade
        .collect_overview_side_question_entries_json(
            r#"[{"storage_key":"h1::ag1::default","thread_key":"default","is_streaming":false,"entries":[{"id":"1","question":"Q1","is_streaming":false}]},{"storage_key":"h1::ag1::s2","thread_key":"s2","is_streaming":true,"entries":[{"id":"2","question":"Q2","is_streaming":true}]}]"#,
        )
        .expect("collect_overview_side_question_entries_json");
    let overview: serde_json::Value = serde_json::from_str(&overview_json).expect("valid json");
    assert_eq!(overview["any_streaming"], serde_json::json!(true));
    assert_eq!(
        overview["entries"][0]["thread_key"],
        serde_json::json!("s2")
    );
    assert_eq!(
        overview["entries"][1]["thread_label"],
        serde_json::json!("/btw")
    );
}

#[test]
fn wave3_ohos_links_dispatch_draft_and_context_window_exports() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    assert_eq!(
        facade.classify_external_link("https://docs.rs/tokio"),
        "public_web"
    );
    assert_eq!(
        facade.classify_external_link("http://192.168.1.5:3000"),
        "local_or_private_web"
    );
    assert_eq!(
        facade.classify_external_link("javascript:alert(1)"),
        "unsupported"
    );
    assert!(facade.is_valid_https_reference_url("https://docs.rs/tokio"));
    assert!(!facade.is_valid_https_reference_url("http://docs.rs/tokio"));

    let target_json = facade
        .parse_orbit_link_target_json("src/main.rs#L12-L20")
        .expect("parse target")
        .expect("some target");
    assert!(target_json.contains(r#""kind":"file""#));
    assert!(target_json.contains(r#""start_line":12"#));

    let dir_json = facade
        .extract_inline_artifact_directives_json(
            "<orbit-artifact id=\"art_9\" title=\"A > B\" uri=\"ui://test\" />",
        )
        .expect("extract directives");
    assert!(dir_json.contains(r#""id":"art_9""#));

    let dispatch = facade
        .resolve_composer_prompt_dispatch_json(
            r#"{"has_active_agent":true,"is_foreground_running":true,"is_awaiting_permission":true,"supports_server_queue":true,"wants_steer":true}"#,
        )
        .expect("resolve dispatch");
    assert_eq!(dispatch, "enqueue_server");

    let draft_json = facade
        .sanitize_composer_draft_utf8_json("你好🚀世界", Some(8))
        .expect("sanitize draft");
    let draft: serde_json::Value = serde_json::from_str(&draft_json).expect("valid json");
    assert_eq!(draft["text"], serde_json::json!("你好"));
    assert_eq!(draft["truncated"], serde_json::json!(true));
    let zero_json = facade
        .sanitize_composer_draft_utf8_json("abc", Some(0))
        .expect("sanitize zero");
    assert!(zero_json.contains(r#""text":"""#));

    assert_eq!(
        facade.estimate_context_window_label("claude_code", Some("claude-sonnet-4-6")),
        Some("200K".into())
    );
    assert_eq!(
        facade.estimate_context_window_label("unknown_provider", Some("any")),
        None
    );
}

#[test]
fn wave4_ohos_workbench_and_math_exports() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    let branch_ok = facade
        .validate_git_branch_name_json("feat/wave-4")
        .expect("branch json");
    assert!(branch_ok.contains(r#""valid":true"#));
    let branch_bad = facade
        .validate_git_branch_name_json("HEAD")
        .expect("branch json");
    assert!(branch_bad.contains(r#""valid":false"#));

    let hdr = facade
        .parse_hunk_header_json("@@ -1,2 +1,3 @@ fn f()")
        .expect("parse header")
        .expect("some header");
    assert!(hdr.contains(r#""new_count":3"#));
    assert_eq!(
        facade
            .normalize_and_validate_patch_path("./a//b c.rs")
            .expect("path"),
        "a/b c.rs"
    );
    assert!(
        facade
            .normalize_and_validate_patch_path(".git/HEAD")
            .is_err()
    );

    let diff_json = r#"{"path":"src/x.rs","additions":1,"deletions":0,"lines":[{"kind":"hunk_header","old_line":null,"new_line":null,"content":"@@ -1,1 +1,2 @@"},{"kind":"context","old_line":1,"new_line":1,"content":"a"},{"kind":"added","old_line":null,"new_line":2,"content":"b"}]}"#;
    let hunks_json = facade
        .extract_file_hunks_json(diff_json)
        .expect("extract hunks");
    let hunks: serde_json::Value = serde_json::from_str(&hunks_json).expect("valid json");
    assert_eq!(hunks.as_array().map(Vec::len), Some(1));
    let patch = facade
        .build_single_hunk_patch("src/x.rs", &hunks[0].to_string())
        .expect("build patch");
    assert!(patch.contains("diff --git a/src/x.rs b/src/x.rs\n"));
    assert_eq!(
        facade.derive_default_pr_title(Some("fix/foo-bar"), None),
        "Foo bar"
    );

    let board_json = facade
        .parse_board_markdown_json("## Goal\nShip it\n## Tasks\n- [ ] One\n- [x] Two\n")
        .expect("board");
    let board: serde_json::Value = serde_json::from_str(&board_json).expect("valid json");
    assert_eq!(board["extracted_goal"], serde_json::json!("Ship it"));
    assert_eq!(board["open_task_count"], serde_json::json!(1));
    assert_eq!(board["done_task_count"], serde_json::json!(1));

    let cron_json = facade.validate_cron_expr_json("0 9 * * 1-5").expect("cron");
    assert!(cron_json.contains(r#""valid":true"#));
    assert_eq!(
        facade.describe_cron_expr("@every 30s").as_deref(),
        Some("Runs every 30 seconds")
    );
    assert!(facade.describe_cron_expr("@every 5s").is_none());

    assert!(facade.is_math_code_fence_lang("math", "a + b"));
    assert_eq!(
        facade.preprocess_markdown_math("x = \\[a+b\\]"),
        "x = $$a+b$$"
    );
    assert!(
        facade
            .render_latex_to_mathml("\\frac{1}{2}", true)
            .contains("<mfrac>")
    );
    let unicode_json = facade
        .latex_to_unicode_fallback_json("\\pi")
        .expect("unicode");
    assert!(unicode_json.contains('π'));
}
