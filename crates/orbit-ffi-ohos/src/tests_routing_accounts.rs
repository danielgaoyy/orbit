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
