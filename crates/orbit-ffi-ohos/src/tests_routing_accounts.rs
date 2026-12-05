use crate::OhosCoreFacade;

#[test]
fn routing_and_account_facade_validates_inputs_and_slash_verify() {
    let facade = OhosCoreFacade::open_in_memory().expect("open facade");

    let verify_cmds = facade
        .slash_commands_json(Some("harmony"), Some("verify"))
        .expect("slash commands json");
    assert!(
        verify_cmds.contains("\"/verify\""),
        "expected /verify in HarmonyOS slash catalog: {verify_cmds}"
    );

    assert!(facade.get_task_routing_policy_json("").is_err());
    assert!(
        facade
            .update_task_routing_policy_json("host_1", "{")
            .is_err()
    );
    assert!(facade.resolve_task_route_json("{").is_err());
    assert!(facade.run_qa_verification_json("{").is_err());
    assert!(facade.get_qa_verification_json("", "ag_1").is_err());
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
}
