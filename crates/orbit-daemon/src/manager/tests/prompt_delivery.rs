use super::super::prompt_delivery::PendingDispatchRecovery;
use super::fast_mode_orchestrator_tests::test_orchestrator;
use orbit_store::StoredPendingPromptDispatch;
use std::time::Duration;

#[tokio::test]
async fn pending_dispatch_classification_allows_queued_live_agent_writer() {
    let (dir, _store, orch) = test_orchestrator("dispatch_lock").await;
    let row = StoredPendingPromptDispatch {
        agent_id: "agent".into(),
        message_id: "message".into(),
        queue_id: None,
        turn_id: "turn".into(),
        visible_text: "hello".into(),
        badges: Vec::new(),
        tree_oid: None,
        state: "prepared".into(),
        shim_generation_id: "old-generation".into(),
        shim_instance_id: "old-instance".into(),
        prepared_at_shim_seq: 0,
        already_existed: true,
    };

    let held = orch.live_agents.write().await;
    let mut classify =
        std::pin::pin!(orch.classify_pending_dispatch("agent", "message", Some(row)));
    let mut writer = std::pin::pin!(async {
        drop(orch.live_agents.write().await);
    });
    // Queue the classifier's read, then a writer. A second read while the first
    // guard is still held waits behind that writer.
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    assert!(classify.as_mut().poll(&mut cx).is_pending());
    assert!(writer.as_mut().poll(&mut cx).is_pending());
    drop(held);

    let (outcome, ()) = tokio::time::timeout(Duration::from_secs(3), async {
        tokio::join!(classify, writer)
    })
    .await
    .expect("classification and the queued writer must both finish");
    assert!(matches!(
        outcome.expect("classification"),
        PendingDispatchRecovery::UncertainAfterRestart { turn_id, state }
            if turn_id == "turn" && state == "prepared"
    ));
    let _ = std::fs::remove_dir_all(dir);
}
