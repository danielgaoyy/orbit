//! Keep the process-wide Pi executable override isolated from other daemon tests.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::Duration;

use orbit_daemon::hooks::HooksEngine;
use orbit_daemon::keep_awake::KeepAwakeManager;
use orbit_daemon::manager::{AgentOrchestrator, DaemonBroadcast};
use orbit_daemon::side_session::{DaemonAskSideQuestionParams, SideSessionManager};
use orbit_daemon::workspace_runtime::WorkspaceScriptRegistry;
use orbit_protocol::{OrchestrationConfig, ProviderKind, SideQuestionEventPayload};
use orbit_store::OrbitStore;
use tokio::sync::{RwLock, mpsc};
use uuid::Uuid;

#[tokio::test]
async fn dropping_a_streaming_turn_unregisters_it_before_the_worker_is_reused() {
    let dir = tempfile::tempdir().expect("workspace");
    let home = tempfile::tempdir().expect("home");
    let executable = dir.path().join("mock-pi");
    std::fs::write(
        &executable,
        r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"type":"abort"'*) printf '%s\n' '{"type":"agent_end"}' ;;
    *'PRIOR_SIDE_THREAD'*'scope-check'*) printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"draft replayed"}}' '{"type":"agent_end"}' ;;
    *'scope-check'*) printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"clean"}}' '{"type":"agent_end"}' ;;
    *'orbit_side_question_mode'*'follow-up'*) printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"duplicate initial context"}}' '{"type":"agent_end"}' ;;
    *'follow-up'*) printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}' '{"type":"agent_end"}' ;;
    *) printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"partial"}}' ;;
  esac
done
"#,
    )
    .expect("mock Pi");
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
        .expect("executable");
    orbit_providers::set_provider_executable_override(ProviderKind::Pi, executable);

    let store = Arc::new(OrbitStore::open_in_memory().expect("store"));
    let port = Arc::new(RwLock::new(0));
    let config = Arc::new(RwLock::new(OrchestrationConfig::default()));
    let home_path = home.path().to_path_buf();
    let orchestrator = AgentOrchestrator::new(
        home_path.clone(),
        "host-test".into(),
        "test".into(),
        port.clone(),
        config.clone(),
        store.clone(),
        WorkspaceScriptRegistry::new(),
        Arc::new(KeepAwakeManager::new(false)),
        Arc::new(RwLock::new(None)),
        HooksEngine::new(home_path.clone()),
    )
    .await;
    let broadcasts = orchestrator.broadcast_tx.clone();
    let manager = SideSessionManager::new(
        home_path,
        store,
        orchestrator,
        port,
        Default::default(),
        config,
    );
    let params = DaemonAskSideQuestionParams {
        request_id: Uuid::new_v4(),
        agent_id: None,
        cwd: dir.path().to_string_lossy().into_owned(),
        thread_key: Some("thread".into()),
        provider: ProviderKind::Pi,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: None,
        question: "first".into(),
        attachments: Vec::new(),
        quotes: Vec::new(),
        force_fresh_fork: false,
        entry_id: None,
    };
    let mut thread_id = String::new();
    for explicit in [false, true] {
        let params = DaemonAskSideQuestionParams {
            request_id: Uuid::new_v4(),
            ..params.clone()
        };
        let (tx, mut rx) = mpsc::channel(8);
        let mut ask = Box::pin(manager.ask_side_question(params.clone(), tx));
        let id = tokio::select! {
            result = &mut ask => panic!("turn ended before disconnect: {result:?}"),
            _ = tokio::time::sleep(Duration::from_secs(10)) => panic!("no partial response"),
            id = async {
                while let Some((_, id, _, event)) = rx.recv().await {
                    if let SideQuestionEventPayload::TextDelta { text_delta } = event {
                        assert_eq!(text_delta, "partial");
                        return id;
                    }
                }
                panic!("event stream closed");
            } => id,
        };
        if explicit {
            assert_eq!(thread_id, id);
            // Keep the first accepted turn open while the follow-up waits for the worker.
            let next = DaemonAskSideQuestionParams {
                request_id: Uuid::new_v4(),
                question: "follow-up".into(),
                ..params.clone()
            };
            let (tx, mut events) = mpsc::channel(8);
            let mut follow_up = Box::pin(manager.ask_side_question(next, tx));
            tokio::select! {
                result = &mut follow_up => panic!("follow-up interleaved with first turn: {result:?}"),
                _ = tokio::time::sleep(Duration::from_millis(350)) => {}
            }
            assert!(manager.cancel_request(params.request_id).await);
            assert!(!manager.cancel_request(params.request_id).await);
            let cancelled = tokio::time::timeout(Duration::from_secs(10), &mut ask)
                .await
                .expect("cancel completed")
                .expect("cancelled turn");
            assert!(cancelled.cancelled);
            assert_eq!(cancelled.full_text, "partial");
            let outcome = tokio::time::timeout(Duration::from_secs(10), &mut follow_up)
                .await
                .expect("worker accepted next turn")
                .expect("follow-up");
            assert_eq!(outcome.side_thread_id, thread_id);
            assert_eq!(outcome.full_text, "done");
            assert!(!outcome.cancelled);
            assert!(matches!(
                events.recv().await,
                Some((
                    _,
                    _,
                    _,
                    SideQuestionEventPayload::SessionMeta {
                        warm_reused: true,
                        ..
                    }
                ))
            ));
        } else {
            thread_id = id;
        }
        drop(ask);
        assert!(
            !manager.cancel_request(params.request_id).await,
            "dropped turn is still registered"
        );
    }
    let snapshot = || manager.get_thread(None, &params.cwd, params.thread_key.as_deref());
    let warm = snapshot().await.expect("read warm thread").expect("thread");
    assert!(warm.warm);
    broadcasts
        .send(DaemonBroadcast::AccountSlotsUpdated)
        .expect("listener");
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let saved = snapshot()
                .await
                .expect("read after account change")
                .expect("thread");
            if !saved.warm {
                assert_eq!(saved.side_thread_id, thread_id);
                assert_eq!(saved.entries, warm.entries);
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("account change should evict the worker");
    check_missing_parent_history(&manager, params, &thread_id).await;
    manager.shutdown_all().await;
}

// An agent can disappear while a question is in transit. Its scope must stay
// distinct from the draft with the same workspace and thread key.
async fn check_missing_parent_history(
    manager: &SideSessionManager,
    mut params: DaemonAskSideQuestionParams,
    draft_id: &str,
) {
    params.agent_id = Some("unavailable-parent".into());
    params.question = "scope-check".into();
    let (tx, _events) = mpsc::channel(8);
    let response = tokio::time::timeout(
        Duration::from_secs(10),
        manager.ask_side_question(params.clone(), tx),
    )
    .await
    .expect("answer timeout")
    .expect("answer");
    assert_eq!(response.full_text, "clean");
    assert_ne!(response.side_thread_id, draft_id);
    for (parent, expected_id) in [
        (None, draft_id),
        (params.agent_id.as_deref(), response.side_thread_id.as_str()),
    ] {
        let saved = manager
            .get_thread(parent, &params.cwd, params.thread_key.as_deref())
            .await
            .expect("read thread")
            .expect("saved thread");
        assert_eq!(saved.side_thread_id, expected_id);
        assert_eq!(
            saved.entries.iter().any(|e| e.question == "scope-check"),
            parent.is_some()
        );
    }
}
