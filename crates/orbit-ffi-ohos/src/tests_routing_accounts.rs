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
