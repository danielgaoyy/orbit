use super::*;

#[test]
fn mobile_outbox_reopens_and_waits_for_the_transport_receipt() {
    let path = std::env::temp_dir().join(format!("orbit-mobile-replay-{}.db", Uuid::new_v4()));
    {
        let store = OrbitStore::open(&path).expect("store");
        store
            .upsert_client_host(&StoredHostProfile {
                host_id: "mobile-host".into(),
                display_name: "Mobile".into(),
                daemon_pubkey_b64: "test-key".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: "paired".into(),
                mesh_participate: true,
                meta: Default::default(),
            })
            .expect("host");
    }
    let id = Uuid::new_v4();
    {
        let core = OrbitAppCore::open_with_master_key(&path, Some([4; 32])).expect("core");
        core.dispatch_wire_or_queue(
            "mobile-host",
            WireMessage::MarkAgentUnread {
                request_id: id,
                agent_id: "a".into(),
            },
        );
        core.dispatch_wire_or_queue("mobile-host", WireMessage::Ping { ts_ms: 10 });
        core.resize_terminal("mobile-host", 80, 24);
    }
    let core = OrbitAppCore::open_with_master_key(&path, Some([4; 32])).expect("reopen");
    let rows = core.store.list_pending_outbox("mobile-host").expect("read");
    assert_eq!(rows.len(), 1);
    let attach = |handle| {
        core.hosts
            .write()
            .expect("hosts")
            .get_mut("mobile-host")
            .expect("host")
            .session = Some(handle);
    };
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    attach(handle);
    core.flush_host_outbox("mobile-host");
    let frame = core.runtime.block_on(rx.recv()).expect("wire");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread { request_id, .. },
        receipt,
    ) = frame
    else {
        panic!("expected durable unread command")
    };
    assert_eq!(request_id, id);
    assert!(
        core.store
            .has_pending_outbox("mobile-host")
            .expect("pending")
    );
    drop(receipt);
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            while core.store.list_pending_outbox("mobile-host").expect("rows")[0].attempts == 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("failed attempt recorded");
    });
    let (handle, mut rx) = crate::HostSessionHandle::new_test_channel();
    attach(handle);
    core.flush_host_outbox("mobile-host");
    let frame = core.runtime.block_on(rx.recv()).expect("retry");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread { request_id, .. },
        receipt,
    ) = frame
    else {
        panic!("expected retry")
    };
    assert_eq!(request_id, id);
    receipt.send(Ok(())).expect("acknowledge write");
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            while core
                .store
                .has_pending_outbox("mobile-host")
                .expect("pending")
            {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("row retired");
    });

    // P0-1: Corrupt head-of-line outbox row is evicted rather than blocking subsequent frames.
    core.store
        .enqueue_pending_outbox("mobile-host", "{not-valid-json")
        .expect("enqueue corrupt");
    let valid_id = Uuid::new_v4();
    core.store
        .enqueue_pending_outbox(
            "mobile-host",
            &serde_json::to_string(&WireMessage::MarkAgentUnread {
                request_id: valid_id,
                agent_id: "a1".into(),
            })
            .expect("json"),
        )
        .expect("enqueue valid");
    core.flush_host_outbox("mobile-host");
    let next = core.runtime.block_on(rx.recv()).expect("valid delivered");
    let crate::OutboundPayload::ConfirmedWire(
        WireMessage::MarkAgentUnread {
            request_id: got_id, ..
        },
        receipt2,
    ) = next
    else {
        panic!("expected valid frame after corrupt row eviction");
    };
    assert_eq!(got_id, valid_id);
    receipt2.send(Ok(())).expect("ack valid");

    // P0-2: run_mobile_rpc safely runs even when invoked re-entrantly inside a Tokio worker.
    let val = core
        .runtime
        .block_on(async { core.run_mobile_rpc(async { 42u32 }) });
    assert_eq!(val, 42);
    drop(core);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn rejected_outbox_prompt_is_removed_before_the_next_delivery() {
    let (core, host, mut rx) = setup_connected_git_test_core();
    core.send_prompt(&host, "agent", "first");
    core.send_prompt(&host, "agent", "second");
    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            for (text, result) in [
                ("first", Err(crate::OutboxSendError::EncodeFailed)),
                ("second", Ok(())),
            ] {
                let Some(crate::OutboundPayload::ConfirmedWire(
                    WireMessage::SendPrompt(req),
                    receipt,
                )) = rx.recv().await
                else {
                    panic!("expected a queued prompt")
                };
                assert_eq!(req.prompt, text);
                if text == "second" {
                    let hosts = core.hosts.read().expect("hosts");
                    let state = &hosts[&host];
                    let pending = &state.pending_optimistic_prompt_by_req_id;
                    assert_eq!(pending.len(), 1);
                    assert!(pending.contains_key(&req.request_id));
                    let timeline = &state.timelines["agent"];
                    assert_eq!(timeline.len(), 2);
                    assert!(timeline.iter().any(|e| matches!(
                        &e.payload, TimelinePayload::Notice { level, message }
                            if level == "error" && message.contains("[send_prompt_failed]")
                    )));
                    assert!(timeline.iter().any(|e| matches!(
                        &e.payload, TimelinePayload::UserPrompt { text, .. } if text == "second"
                    )));
                }
                receipt.send(result).expect("receipt");
            }
            while core.store.has_pending_outbox(&host).expect("outbox") {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("queued prompts settled");
    });
}

#[test]
fn zyh_outbox_eviction_rolls_back_optimistic_prompt_immediately() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let hid = "h_zyh_evict".to_string();
    let aid = "ag_zyh_evict".to_string();
    let now = Utc::now();
    {
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: hid.clone(),
            hostname: "ZYH Evict Host".into(),
            daemon_pubkey_b64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "sec".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            state: HostConnectionState::OnlineDirect,
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
        });
        mem.session_gen = 1;
        core.hosts.write().expect("write").insert(hid.clone(), mem);
    }

    // Seed one committed prompt via TimelineCatchup, then one optimistic prompt via send_prompt
    core.handle_inbound_wire_for_gen(
        &hid,
        Some(1),
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: aid.clone(),
            events: vec![TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: aid.clone(),
                turn_id: Some("t_1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_1".into(),
                    text: "earlier prompt".into(),
                    badges: vec![],
                },
            }],
            outline_prompts: vec![],
            has_more: false,
            has_older_history: false,
        },
    );
    core.send_prompt_with_behavior_and_id(
        &hid,
        &aid,
        "doomed optimistic prompt",
        Some("doomed optimistic prompt".into()),
        vec![],
        ActiveTurnBehavior::Steer,
        Some("u_evicted".into()),
    );

    let (mutated_timeline, _) = {
        let mut hosts = core.hosts.write().expect("write");
        hosts
            .get_mut(&hid)
            .expect("host")
            .rollback_optimistic_prompt_by_message_id(&aid, "u_evicted")
    };
    assert!(mutated_timeline);

    let delta = core.agent_stage_delta_with_options(&hid, &aid, 0, None, None);
    let prompts: Vec<(u64, String)> = delta
        .changed_turns
        .iter()
        .filter_map(|t| match &t.user_prompt {
            Some(crate::viewmodel::TimelineItemView::UserPrompt { seq, text, .. }) => {
                Some((*seq, text.clone()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(prompts, vec![(1, "earlier prompt".to_string())]);
}

#[test]
fn full_outbox_rejects_the_new_prompt_without_losing_queued_messages() {
    let (core, host, _rx) = setup_connected_git_test_core();
    let mut agent = timeline_gap_agent(Utc::now());
    agent.status = AgentStatus::Idle;
    let id = agent.agent_id.clone();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let state = hosts.get_mut(&host).expect("host");
        state.session = None;
        state.connecting_in_flight = true;
        state.agents.insert(id.clone(), agent);
    }
    core.send_prompt(&host, "other", "queued");
    for _ in 1..100 {
        core.dispatch_wire_or_queue(
            &host,
            WireMessage::MarkAgentUnread {
                request_id: Uuid::new_v4(),
                agent_id: "other".into(),
            },
        );
    }
    let pending_ids = || {
        core.store
            .list_pending_outbox(&host)
            .expect("rows")
            .into_iter()
            .map(|row| row.id)
            .collect::<Vec<_>>()
    };
    let before = pending_ids();
    assert_eq!(before.len(), 100);
    core.send_prompt(&host, &id, "rejected");
    assert_eq!(pending_ids(), before);
    let hosts = core.hosts.read().expect("hosts");
    let state = &hosts[&host];
    assert!(
        state
            .last_error
            .as_deref()
            .is_some_and(|e| e.contains("outbox is full"))
    );
    assert_eq!(state.agents[&id].status, AgentStatus::Idle);
    assert_eq!(state.agent_req_by_req_id.len(), 1);
    assert_eq!(state.pending_optimistic_prompt_by_req_id.len(), 1);
    assert_eq!(state.timelines[&id].len(), 1);
    assert!(matches!(
        &state.timelines[&id][0].payload,
        TimelinePayload::Notice { level, message }
            if level == "error" && message.contains("[send_prompt_failed]")
    ));
    assert!(matches!(
        &state.timelines["other"][0].payload,
        TimelinePayload::UserPrompt { text, .. } if text == "queued"
    ));
}

#[test]
fn mobile_refresh_replays_the_outbox_only_on_foreground() {
    let (core, host, mut rx) = setup_connected_git_test_core();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let state = hosts.get_mut(&host).expect("host");
        state.is_local = true;
        state.composer_draft_sync_supported = true;
        state.active_timeline_agent_id = Some("active".into());
        state.caught_up_agents.insert("active".into());
    }
    let queued = WireMessage::MarkAgentUnread {
        request_id: Uuid::new_v4(),
        agent_id: "active".into(),
    };
    core.store
        .enqueue_pending_outbox(&host, &queued.to_json_string().expect("json"))
        .expect("queue");

    core.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(3), async {
            for foreground in [false, true] {
                if foreground {
                    core.on_app_foreground();
                } else {
                    core.on_network_changed();
                }
                let mut received = Vec::new();
                // The outbox worker and refresh task may run in either order.
                while received.len() < if foreground { 7 } else { 3 } {
                    received.push(match rx.recv().await.expect("refresh frame") {
                        crate::OutboundPayload::Wire(msg) => match msg {
                            WireMessage::Ping { .. } => "ping",
                            WireMessage::GetHostSyncState { .. } => "sync",
                            WireMessage::ListWorkspaces { .. } => "workspaces",
                            WireMessage::ListAgents { .. } => "agents",
                            WireMessage::ListComposerDrafts => "drafts",
                            WireMessage::SubscribeTimeline {
                                agent_id,
                                since_seq: 0,
                                tail_limit: Some(300),
                                ..
                            } if agent_id == "active" => "timeline",
                            _ => panic!("unexpected mobile refresh message"),
                        },
                        crate::OutboundPayload::ConfirmedWire(
                            WireMessage::MarkAgentUnread { .. },
                            receipt,
                        ) => {
                            receipt.send(Ok(())).expect("confirm replay");
                            "replay"
                        }
                        _ => panic!("unexpected refresh payload"),
                    });
                }
                if foreground {
                    received.retain(|kind| *kind != "replay");
                    assert_eq!(
                        received,
                        ["ping", "sync", "workspaces", "agents", "drafts", "timeline"]
                    );
                } else {
                    assert_eq!(received, ["ping", "agents", "timeline"]);
                    assert!(core.store.has_pending_outbox(&host).expect("pending"));
                }
                let hosts = core.hosts.read().expect("hosts");
                assert!(hosts[&host].pending_tail_catchups.contains("active"));
                assert!(!hosts[&host].caught_up_agents.contains("active"));
            }
        })
        .await
        .expect("mobile refresh");
    });
}
