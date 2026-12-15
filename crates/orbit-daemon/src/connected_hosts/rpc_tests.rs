use std::time::Duration;

use super::*;

pub(super) async fn online_peer() -> (
    tempfile::TempDir,
    Arc<ConnectedHostsManager>,
    mpsc::Receiver<WireMessage>,
) {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
    let manager = ConnectedHostsManager::new("local".into(), store);
    let (tx, rx) = mpsc::channel(1);
    manager.links.write().await.insert(
        "registration".into(),
        LiveHostLink {
            mesh_id: "mesh".into(),
            host_id: Some("peer".into()),
            status: ConnectedHostStatus::Online,
            last_error: None,
            remote_info: None,
            tx: Some(tx),
            pending_rpcs: Default::default(),
            abort_handle: None,
        },
    );
    (dir, manager, rx)
}

async fn list_models(
    manager: &ConnectedHostsManager,
    request_id: Uuid,
    timeout: Duration,
) -> anyhow::Result<WireMessage> {
    manager
        .send_rpc_in_mesh(
            "mesh",
            "peer",
            request_id,
            WireMessage::ListModels { request_id },
            timeout,
        )
        .await
}

#[tokio::test]
async fn dropping_a_sent_rpc_unregisters_its_waiter_immediately() {
    let (_dir, manager, mut rx) = online_peer().await;
    let id = Uuid::new_v4();
    let mut rpc = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    assert!(futures_util::poll!(&mut rpc).is_pending());
    assert!(
        matches!(rx.try_recv(), Ok(WireMessage::ListModels { request_id }) if request_id == id)
    );
    let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
    assert_eq!(pending.len(), 1);
    drop(rpc);
    assert_eq!(pending.len(), 0);
}

#[tokio::test]
async fn a_duplicate_request_cannot_replace_the_original_waiter() {
    let (_dir, manager, mut rx) = online_peer().await;
    let id = Uuid::new_v4();
    let mut first = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    assert!(futures_util::poll!(&mut first).is_pending());
    assert!(rx.try_recv().is_ok());
    let mut duplicate = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    assert!(matches!(
        futures_util::poll!(&mut duplicate),
        std::task::Poll::Ready(Err(_))
    ));
    assert!(rx.try_recv().is_err());
    let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
    let waiter = pending.take(id).expect("first waiter");
    waiter.send(WireMessage::Pong { ts_ms: 12 }).expect("reply");
    assert!(matches!(first.await, Ok(WireMessage::Pong { ts_ms: 12 })));
}

#[tokio::test]
async fn finishing_an_old_rpc_keeps_a_new_waiter_with_the_same_id() {
    let pending = Arc::new(PendingRpcs::default());
    let id = Uuid::new_v4();
    let old = pending.register(id).expect("first registration");
    let sender = pending.take(id).expect("first waiter");
    let mut next = pending.register(id).expect("reuse after reply");
    drop(old);
    assert!(sender.send(WireMessage::Pong { ts_ms: 1 }).is_err());
    pending
        .take(id)
        .expect("new waiter")
        .send(WireMessage::Pong { ts_ms: 2 })
        .expect("second reply");
    assert!(matches!(
        next.reply.try_recv(),
        Ok(WireMessage::Pong { ts_ms: 2 })
    ));
}

#[tokio::test]
async fn a_full_outbound_queue_respects_the_rpc_deadline() {
    let (_dir, manager, mut rx) = online_peer().await;
    let id = Uuid::new_v4();
    let mut first = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    assert!(futures_util::poll!(&mut first).is_pending());
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        list_models(&manager, Uuid::new_v4(), Duration::from_millis(20)),
    )
    .await
    .expect("enqueue must be bounded by the RPC timeout");
    assert!(
        result
            .expect_err("queue full")
            .to_string()
            .contains("timed out")
    );
    assert!(
        matches!(rx.try_recv(), Ok(WireMessage::ListModels { request_id }) if request_id == id)
    );
    assert!(rx.try_recv().is_err());
    let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
    assert_eq!(pending.len(), 1);
    pending
        .take(id)
        .expect("first waiter")
        .send(WireMessage::Pong { ts_ms: 3 })
        .expect("first reply");
    assert!(matches!(first.await, Ok(WireMessage::Pong { ts_ms: 3 })));
}

#[tokio::test]
async fn closing_the_writer_or_timing_out_a_reply_releases_the_waiter() {
    let (_dir, manager, rx) = online_peer().await;
    let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
    let id = Uuid::new_v4();
    let err = list_models(&manager, id, Duration::from_millis(20))
        .await
        .expect_err("no reply");
    assert!(err.to_string().contains("timed out"));
    assert_eq!(pending.len(), 0);

    drop(rx);
    let err = list_models(&manager, id, Duration::from_secs(1))
        .await
        .expect_err("writer gone");
    assert!(err.to_string().contains("link closed"));
    assert_eq!(pending.len(), 0);
}

pub(super) fn saved_peer() -> StoredConnectedHost {
    let now = Utc::now();
    StoredConnectedHost {
        registration_id: "registration".into(),
        mesh_id: "mesh".into(),
        host_id: Some("peer".into()),
        label: "Peer".into(),
        daemon_pubkey_b64: "pk_peer".into(),
        direct_endpoints: Vec::new(),
        relay_url: None,
        pairing_secret: String::new(),
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        cached_hostname: None,
        cached_providers: Vec::new(),
        updated_at_ms: 100,
        enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[tokio::test]
async fn reconnect_backoff_releases_the_manager_after_shutdown() {
    let (_dir, manager, _rx) = online_peer().await;
    manager
        .store
        .upsert_connected_host(&saved_peer())
        .expect("persist");
    let mut statuses = manager.status_updates_tx.subscribe();
    manager.start_all().await;
    // The test peer has no endpoints. Wait for the first failed attempt.
    tokio::time::timeout(Duration::from_secs(2), async {
        while let Ok((_, peer)) = statuses.recv().await {
            if peer.status == ConnectedHostStatus::Error {
                return;
            }
        }
        panic!("no status update");
    })
    .await
    .expect("enter backoff");
    let owner = Arc::downgrade(&manager);
    drop(manager);
    assert!(owner.upgrade().is_none(), "retry task retained the manager");
}

#[tokio::test]
async fn disabling_a_link_fails_sent_and_queued_calls_without_waiting_for_timeout() {
    let (_dir, manager, mut rx) = online_peer().await;
    manager
        .store
        .upsert_connected_host(&saved_peer())
        .expect("persist peer");
    let id = Uuid::new_v4();
    let mut sent = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    let mut queued = Box::pin(list_models(
        &manager,
        Uuid::new_v4(),
        Duration::from_secs(30),
    ));
    assert!(futures_util::poll!(&mut sent).is_pending());
    assert!(futures_util::poll!(&mut queued).is_pending());

    let disabled = manager
        .update_registration("registration", None, Some(false))
        .await
        .expect("disable");
    assert_eq!(disabled.status, ConnectedHostStatus::Disabled);
    for mut rpc in [sent, queued] {
        assert!(matches!(
            futures_util::poll!(&mut rpc),
            std::task::Poll::Ready(Err(_))
        ));
    }
    assert!(
        matches!(rx.try_recv(), Ok(WireMessage::ListModels { request_id }) if request_id == id)
    );
    assert!(rx.try_recv().is_err());
}

#[tokio::test]
async fn connecting_rpc_only_wakes_for_its_mesh_and_host() {
    let (_dir, manager, mut rx) = online_peer().await;
    manager
        .links
        .write()
        .await
        .get_mut("registration")
        .expect("link")
        .status = ConnectedHostStatus::Connecting;
    let id = Uuid::new_v4();
    let mut rpc = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
    assert!(futures_util::poll!(&mut rpc).is_pending());
    assert!(rx.try_recv().is_err());

    // Make the link ready before publishing. Any spurious wakeup would now send the RPC.
    let (summary, pending) = {
        let mut links = manager.links.write().await;
        let link = links.get_mut("registration").expect("link");
        link.status = ConnectedHostStatus::Online;
        (
            build_summary(&saved_peer(), Some(link)),
            Arc::clone(&link.pending_rpcs),
        )
    };
    let mut other = summary.clone();
    other.host_id = Some("other".into());
    for event in [
        ("elsewhere".into(), summary.clone()),
        ("mesh".into(), other),
    ] {
        manager.status_updates_tx.send(event).expect("subscriber");
        assert!(futures_util::poll!(&mut rpc).is_pending());
        assert!(rx.try_recv().is_err());
        assert_eq!(pending.len(), 0);
    }
    manager
        .status_updates_tx
        .send(("mesh".into(), summary))
        .expect("subscriber");
    assert!(futures_util::poll!(&mut rpc).is_pending());
    assert!(
        matches!(rx.try_recv(), Ok(WireMessage::ListModels { request_id }) if request_id == id)
    );
    pending
        .take(id)
        .expect("waiter")
        .send(WireMessage::Pong { ts_ms: 21 })
        .expect("reply");
    assert!(matches!(rpc.await, Ok(WireMessage::Pong { ts_ms: 21 })));
}
