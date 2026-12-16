use super::*;

fn subagent_host(host_id: &str, hostname: &str, port: u16) -> HostMemoryState {
    HostMemoryState::new(SavedHostProfile {
        host_id: host_id.into(),
        hostname: hostname.into(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::Auto,
        remote_daemon_port: port,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: "pk".into(),
        direct_endpoints: vec![],
        relay_url: None,
        pairing_secret: String::new(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::OnlineDirect,
    })
}

#[test]
fn provider_subagent_turns_projects_native_events_into_stage_turns() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = subagent_host("h_sub_turns", "sub-box", 7474);
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_reviewer".into()),
            vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantThinking {
                        item_id: "th_1".into(),
                        text: "Checking diff for privacy issues.".into(),
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "tc_1".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileRead {
                            path: "/repo/src/main.rs".into(),
                            start_line: Some(1),
                            end_line: Some(40),
                        },
                        background_task: None,
                    },
                },
                ProviderSubagentEvent {
                    seq: 3,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_reviewer".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_1".into(),
                        text: "## Review Summary\n\nNo privacy leaks found.".into(),
                        streaming: false,
                    },
                },
            ],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_turns".into(), mem);
    }

    let turns = core.provider_subagent_turns(
        "h_sub_turns",
        "ag_parent",
        "ps_reviewer",
        Some("Audit the recent diff for privacy issues."),
    );
    assert_eq!(turns.len(), 1);
    assert!(turns[0].user_prompt.is_some());
    assert_eq!(turns[0].work_counts.thought_count, 1);
    assert_eq!(turns[0].work_counts.read_file_count, 1);
    assert!(turns[0].terminal_reply.is_some());
    assert!(!turns[0].live_segments.is_empty());
}

#[test]
fn provider_subagent_turns_settles_active_items_when_subagent_completed() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = subagent_host("h_sub_settled", "sub-box", 7474);
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_done".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Finished Worker".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_done".into()),
            vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_done".into(),
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "tc_open".into(),
                        status: ToolCallStatus::Running,
                        detail: ToolCallDetail::FileRead {
                            path: "/repo/src/lib.rs".into(),
                            start_line: None,
                            end_line: None,
                        },
                        background_task: None,
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: "ps_done".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_streaming".into(),
                        text: "Final summary text.".into(),
                        streaming: true,
                    },
                },
            ],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_settled".into(), mem);
    }

    let turns = core.provider_subagent_turns(
        "h_sub_settled",
        "ag_parent",
        "ps_done",
        Some("Check lib.rs"),
    );
    assert_eq!(turns.len(), 1);
    assert!(
        !turns[0].has_active_item,
        "completed provider subagent must settle leftover active items"
    );
    assert!(turns[0].terminal_reply.is_some());
    for seg in &turns[0].live_segments {
        if let stage::TurnLiveSegmentView::StepGroup {
            has_running_step, ..
        } = seg
        {
            assert!(!has_running_step);
        }
    }
}

#[test]
fn provider_subagent_timelines_evicts_oldest_finished_while_pinning_running() {
    let now = Utc::now();
    let mut mem = subagent_host("h_sub_lru", "lru-box", 7474);

    let mut descriptors = Vec::new();
    for idx in 0..12 {
        let sub_id = format!("ps_{idx}");
        let status = if idx == 0 || idx == 1 {
            orbit_protocol::ProviderSubagentStatus::Running
        } else {
            orbit_protocol::ProviderSubagentStatus::Completed
        };
        descriptors.push(orbit_protocol::ProviderSubagentDescriptor {
            subagent_id: sub_id.clone(),
            parent_agent_id: "ag_parent".into(),
            parent_subagent_id: None,
            title: format!("Worker {idx}"),
            subtitle: None,
            model: None,
            status,
            created_at: now,
            updated_at: now,
        });
        let key = ("ag_parent".to_string(), sub_id.clone());
        mem.provider_subagent_timelines.insert(
            key.clone(),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: sub_id,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: format!("msg_{idx}"),
                    text: format!("Output {idx}"),
                    streaming: false,
                },
            }],
        );
        mem.touch_provider_subagent_lru(&key);
    }
    mem.provider_subagents
        .insert("ag_parent".into(), descriptors);

    // Touch finished `ps_2` so it becomes most recently accessed and must survive eviction.
    let touched = ("ag_parent".to_string(), "ps_2".to_string());
    mem.touch_provider_subagent_lru(&touched);
    mem.enforce_provider_subagent_timeline_bounds(Some(&touched));

    assert_eq!(mem.provider_subagent_timelines.len(), 8);
    // Running subagents `ps_0` and `ps_1` stay pinned despite being oldest.
    assert!(
        mem.provider_subagent_timelines
            .contains_key(&("ag_parent".into(), "ps_0".into()))
    );
    assert!(
        mem.provider_subagent_timelines
            .contains_key(&("ag_parent".into(), "ps_1".into()))
    );
    // Recently touched finished `ps_2` stays cached.
    assert!(mem.provider_subagent_timelines.contains_key(&touched));
    // Oldest untouched finished entries (`ps_3`..=`ps_6`) were evicted.
    for evicted_idx in 3..=6 {
        assert!(
            !mem.provider_subagent_timelines
                .contains_key(&("ag_parent".into(), format!("ps_{evicted_idx}"))),
            "expected ps_{evicted_idx} to be evicted"
        );
    }
}

#[test]
fn provider_subagent_active_open_tab_is_pinned_against_lru_eviction() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let open_key = ("ag_parent".to_string(), "ps_open".to_string());
    {
        let mut mem = subagent_host("h_sub_pin", "pin-box", 7474);
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_open".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Inspected Finished Subagent".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            open_key.clone(),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: "ps_open".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_open".into(),
                    text: "Pinned transcript".into(),
                    streaming: false,
                },
            }],
        );
        mem.touch_provider_subagent_lru(&open_key);
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_pin".into(), mem);
    }

    // Mark `ps_open` as the actively open subagent tab via `open_provider_subagent_timeline`.
    core.open_provider_subagent_timeline("h_sub_pin", "ag_parent", "ps_open");

    // Stream 10 other finished subagents while `ps_open` stays open in the side panel.
    {
        let mut hosts = core.hosts.write().expect("hosts write lock");
        let mem = hosts.get_mut("h_sub_pin").expect("host exists");
        for idx in 0..10 {
            let sub_id = format!("ps_other_{idx}");
            mem.provider_subagents
                .entry("ag_parent".into())
                .or_default()
                .push(orbit_protocol::ProviderSubagentDescriptor {
                    subagent_id: sub_id.clone(),
                    parent_agent_id: "ag_parent".into(),
                    parent_subagent_id: None,
                    title: format!("Other {idx}"),
                    subtitle: None,
                    model: None,
                    status: orbit_protocol::ProviderSubagentStatus::Completed,
                    created_at: now,
                    updated_at: now,
                });
            let key = ("ag_parent".to_string(), sub_id.clone());
            mem.provider_subagent_timelines.insert(
                key.clone(),
                vec![ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_parent".into(),
                    subagent_id: sub_id,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: format!("msg_other_{idx}"),
                        text: format!("Other output {idx}"),
                        streaming: false,
                    },
                }],
            );
            mem.touch_provider_subagent_lru(&key);
            mem.enforce_provider_subagent_timeline_bounds(Some(&key));
        }

        assert_eq!(mem.provider_subagent_timelines.len(), 8);
        assert!(
            mem.provider_subagent_timelines.contains_key(&open_key),
            "actively open finished subagent must remain pinned against LRU eviction"
        );
    }
}

#[test]
fn provider_subagent_turns_settles_failed_subagent_running_tool_as_failed() {
    let now = Utc::now();
    let core = OrbitAppCore::open_in_memory().expect("open core");
    {
        let mut mem = subagent_host("h_sub_failed", "fail-box", 7474);
        mem.provider_subagents.insert(
            "ag_parent".into(),
            vec![orbit_protocol::ProviderSubagentDescriptor {
                subagent_id: "ps_fail".into(),
                parent_agent_id: "ag_parent".into(),
                parent_subagent_id: None,
                title: "Failing Worker".into(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Failed,
                created_at: now,
                updated_at: now,
            }],
        );
        mem.provider_subagent_timelines.insert(
            ("ag_parent".into(), "ps_fail".into()),
            vec![ProviderSubagentEvent {
                seq: 1,
                parent_agent_id: "ag_parent".into(),
                subagent_id: "ps_fail".into(),
                timestamp: now,
                payload: TimelinePayload::ToolCall {
                    call_id: "tc_stuck".into(),
                    status: ToolCallStatus::Running,
                    detail: ToolCallDetail::Shell {
                        command: "cargo test".into(),
                        cwd: None,
                        exit_code: None,
                        output_preview: None,
                    },
                    background_task: None,
                },
            }],
        );
        core.hosts
            .write()
            .expect("hosts write lock")
            .insert("h_sub_failed".into(), mem);
    }

    let turns =
        core.provider_subagent_turns("h_sub_failed", "ag_parent", "ps_fail", Some("Run tests"));
    assert_eq!(turns.len(), 1);
    assert!(!turns[0].has_active_item);
    assert!(turns[0].has_error);
    assert_eq!(turns[0].work_counts.failed_count, 1);
}

#[test]
fn provider_subagent_catchup_paginates_resubscribes_and_cleans_on_agent_deleted() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let now = Utc::now();
    let host_id = "h_sub_page";
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let mut mem = subagent_host(host_id, "local", 6868);
        mem.agents.insert(
            "ag_p1".into(),
            AgentSummary {
                agent_id: "ag_p1".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp".into(),
                title: "Parent".into(),
                provider: ProviderKind::Antigravity,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::AcceptEdits,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                latest_seq: 1,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: Vec::new(),
            },
        );
        mem.caught_up_agents.insert("ag_p1".into());
        mem.rewound_agents.insert("ag_p1".into());
        hosts.insert(host_id.into(), mem);
    }

    // An unrelated parent can disappear before the child's descriptor list arrives.
    let parent = {
        let mut hosts = core.hosts.write().expect("hosts");
        let host = hosts.get_mut(host_id).expect("host");
        host.provider_subagents.insert("removed".into(), Vec::new());
        host.subscribed_provider_subagents
            .insert(("ag_p1".into(), "sub_a".into()), Some(1));
        host.subscribed_provider_subagents
            .insert(("removed".into(), "sub_a".into()), None);
        host.agents["ag_p1"].clone()
    };
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentsSnapshot {
            request_id: Uuid::new_v4(),
            agents: vec![parent],
        },
    );
    {
        let mut hosts = core.hosts.write().expect("hosts");
        assert_eq!(
            collect_provider_subagent_resubscriptions(hosts.get_mut(host_id).expect("host")),
            vec![("ag_p1".into(), "sub_a".into(), 1)]
        );
    }

    // 1. Open provider subagent timeline -> tracks subscription and queues SubscribeProviderSubagent
    core.open_provider_subagent_timeline(host_id, "ag_p1", "sub_a");
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(
            h.subscribed_provider_subagents
                .contains_key(&("ag_p1".to_string(), "sub_a".to_string()))
        );
        // Clear initial outbox so we can observe follow-up pagination messages cleanly
        h.transient_requests.clear();
    }

    // 2. Catchup page 1 with `has_more = true` must enqueue follow-up `since_seq = 2`
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: vec![
                ProviderSubagentEvent {
                    seq: 1,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m1".into(),
                        text: "page1-a".into(),
                        streaming: false,
                    },
                },
                ProviderSubagentEvent {
                    seq: 2,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m2".into(),
                        text: "page1-b".into(),
                        streaming: false,
                    },
                },
            ],
            has_more: true,
        },
    );
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(
            h.transient_requests.iter().any(|m| matches!(
                m,
                WireMessage::SubscribeProviderSubagent {
                    parent_agent_id,
                    subagent_id,
                    since_seq: 2,
                    ..
                } if parent_agent_id == "ag_p1" && subagent_id == "sub_a"
            )),
            "has_more=true must trigger follow-up SubscribeProviderSubagent with since_seq=2"
        );
        h.transient_requests.clear();

        // 3. Reconnect helper must resubscribe active provider subagent at latest seq = 2
        let resubs = collect_provider_subagent_resubscriptions(h);
        assert_eq!(resubs, vec![("ag_p1".into(), "sub_a".into(), 2)]);
    }

    // A reconnect may return only in-place changes below the cached maximum.
    // The next page must retain the original filter, even when no event was inserted.
    let replay = |page| WireMessage::ProviderSubagentTimelineCatchup {
        request_id: Uuid::new_v4(),
        parent_agent_id: "ag_p1".into(),
        subagent_id: "sub_a".into(),
        events: vec![ProviderSubagentEvent {
            seq: 1,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "edited".into(),
                streaming: false,
            },
        }],
        has_more: true,
        page,
    };
    let mut page = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 2,
        after_seq: 0,
    };
    core.handle_inbound_wire(host_id, replay(Some(page)));
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        assert!(h.transient_requests.iter().any(|m| matches!(
            m,
            WireMessage::SubscribeProviderSubagent {
                since_seq: 2,
                after_seq: Some(1),
                ..
            }
        )));
        h.transient_requests.clear();
    }
    // Neither a nonadvancing cursor nor a repeated legacy page should loop.
    page.after_seq = 1;
    core.handle_inbound_wire(host_id, replay(Some(page)));
    core.handle_inbound_wire(host_id, replay(None));
    assert!(
        core.hosts
            .read()
            .expect("hosts")
            .get(host_id)
            .expect("host")
            .transient_requests
            .is_empty()
    );

    // 4. Empty catchup with `has_more = true` must NOT infinite-loop
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: Vec::new(),
            has_more: true,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(
            h.transient_requests.is_empty(),
            "empty catchup must not loop even if has_more=true"
        );
    }

    // 5. Logical item replacement on live/catchup (mutated seq replaces older superseded seq)
    //    and page-boundary live event ahead of catchup still triggers follow-up pagination!
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(ProviderSubagentEvent {
                seq: 10,
                parent_agent_id: "ag_p1".into(),
                subagent_id: "sub_a".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "wake_th_1".into(),
                    text: "v1".into(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(ProviderSubagentEvent {
                seq: 12,
                parent_agent_id: "ag_p1".into(),
                subagent_id: "sub_a".into(),
                timestamp: now,
                payload: TimelinePayload::AssistantThinking {
                    item_id: "wake_th_1".into(),
                    text: "v2-expanded".into(),
                },
            }),
        },
    );
    {
        let timeline = core.provider_subagent_timeline(host_id, "ag_p1", "sub_a");
        let th_events: Vec<_> = timeline
                .iter()
                .filter(|e| matches!(&e.payload, TimelinePayload::AssistantThinking { item_id, .. } if item_id == "wake_th_1"))
                .collect();
        assert_eq!(
            th_events.len(),
            1,
            "superseded seq 10 must be replaced in memory by seq 12"
        );
        assert_eq!(th_events[0].seq, 12);
    }

    // Now catchup delivers older page [seq 3, seq 4] with has_more=true while live seq 12 is already cached!
    {
        let mut hosts = core.hosts.write().expect("hosts");
        hosts
            .get_mut(host_id)
            .expect("host")
            .transient_requests
            .clear();
    }
    core.handle_inbound_wire(
        host_id,
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            page: None,
            parent_agent_id: "ag_p1".into(),
            subagent_id: "sub_a".into(),
            events: vec![
                ProviderSubagentEvent {
                    seq: 3,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m3".into(),
                        text: "page2-a".into(),
                        streaming: false,
                    },
                },
                ProviderSubagentEvent {
                    seq: 4,
                    parent_agent_id: "ag_p1".into(),
                    subagent_id: "sub_a".into(),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m4".into(),
                        text: "page2-b".into(),
                        streaming: false,
                    },
                },
            ],
            has_more: true,
        },
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(
            h.transient_requests.iter().any(|m| matches!(
                m,
                WireMessage::SubscribeProviderSubagent {
                    parent_agent_id,
                    subagent_id,
                    since_seq: 4,
                    ..
                } if parent_agent_id == "ag_p1" && subagent_id == "sub_a"
            )),
            "catchup inserting new seqs below live seq 12 must still paginate with since_seq=4"
        );
    }

    // 6. Evicting finished timelines removes them from `subscribed_provider_subagents` (prevents reconnect thrash)
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let h = hosts.get_mut(host_id).expect("host");
        let mut descs = Vec::new();
        for i in 0..10 {
            let sid = format!("sub_evict_{i}");
            descs.push(ProviderSubagentDescriptor {
                subagent_id: sid.clone(),
                parent_agent_id: "ag_p1".into(),
                parent_subagent_id: None,
                title: sid.clone(),
                subtitle: None,
                model: None,
                status: orbit_protocol::ProviderSubagentStatus::Completed,
                created_at: now,
                updated_at: now,
            });
            let k = ("ag_p1".to_string(), sid);
            h.subscribed_provider_subagents.insert(k.clone(), None);
            h.provider_subagent_timelines.insert(k.clone(), Vec::new());
            h.touch_provider_subagent_lru(&k);
        }
        h.provider_subagents.insert("ag_p1".into(), descs);
        h.enforce_provider_subagent_timeline_bounds(None);
        assert!(
            !h.subscribed_provider_subagents
                .contains_key(&("ag_p1".to_string(), "sub_evict_0".to_string())),
            "evicted finished subagent must also be removed from subscribed_provider_subagents"
        );
    }

    // The daemon can still stream events for tabs evicted from this client.
    let late = |subagent_id: &str| WireMessage::ProviderSubagentTimelineLive {
        event: Box::new(ProviderSubagentEvent {
            seq: 14,
            parent_agent_id: "ag_p1".into(),
            subagent_id: subagent_id.into(),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: "late".into(),
                text: "late frame".into(),
                streaming: false,
            },
        }),
    };
    core.handle_inbound_wire(host_id, late("sub_evict_0"));
    assert!(
        core.provider_subagent_timeline(host_id, "ag_p1", "sub_evict_0")
            .is_empty()
    );

    // 7. AgentDeleted must prune subagent timelines, active subagent, subscriptions, caches, and sets
    core.handle_inbound_wire(
        host_id,
        WireMessage::AgentDeleted {
            agent_id: "ag_p1".into(),
        },
    );
    core.handle_inbound_wire(host_id, late("sub_a"));
    core.handle_inbound_wire(
        host_id,
        replay(Some(orbit_protocol::ProviderSubagentPageCursor {
            since_seq: 0,
            after_seq: 0,
        })),
    );
    {
        let hosts = core.hosts.read().expect("hosts");
        let h = hosts.get(host_id).expect("host");
        assert!(h.provider_subagent_timelines.is_empty());
        assert!(!h.transient_requests.iter().any(|request| matches!(request,
            WireMessage::SubscribeProviderSubagent { parent_agent_id, .. } if parent_agent_id == "ag_p1"
        )));
        assert!(h.provider_subagent_access_order.is_empty());
        assert!(h.active_provider_subagent.is_none());
        assert!(h.subscribed_provider_subagents.is_empty());
        assert!(!h.stage_cache.contains_key("ag_p1"));
        assert!(!h.caught_up_agents.contains("ag_p1"));
        assert!(!h.rewound_agents.contains("ag_p1"));
    }
}

#[test]
fn provider_subagent_reconnect_does_not_skip_unfinished_history_after_live_event() {
    let core = core_with_stage_turns(0);
    let event = |seq| ProviderSubagentEvent {
        seq,
        parent_agent_id: "ag_win".into(),
        subagent_id: "child".into(),
        timestamp: Utc::now(),
        payload: TimelinePayload::AssistantMessage {
            item_id: format!("m{seq}"),
            text: format!("message {seq}"),
            streaming: false,
        },
    };
    let catchup = |events, page: Option<orbit_protocol::ProviderSubagentPageCursor>| {
        WireMessage::ProviderSubagentTimelineCatchup {
            request_id: Uuid::new_v4(),
            parent_agent_id: "ag_win".into(),
            subagent_id: "child".into(),
            events,
            has_more: page.is_some(),
            page,
        }
    };
    let resubscribe = || {
        let mut hosts = core.hosts.write().expect("hosts");
        collect_provider_subagent_resubscriptions(hosts.get_mut("h_win").expect("host"))
    };
    core.open_provider_subagent_timeline("h_win", "ag_win", "child");
    // The socket can close even before the first page arrives.
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(3)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
    let first = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 0,
        after_seq: 0,
    };
    core.handle_inbound_wire("h_win", catchup(vec![event(1)], Some(first)));
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(3)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
    core.open_provider_subagent_timeline("h_win", "ag_win", "child");
    assert!(matches!(
        core.hosts.read().expect("hosts")["h_win"]
            .transient_requests
            .last(),
        Some(WireMessage::SubscribeProviderSubagent {
            since_seq: 0,
            after_seq: None,
            ..
        })
    ));
    let old_gen = core.hosts.read().expect("hosts")["h_win"]
        .session_gen
        .wrapping_sub(1);
    core.handle_inbound_wire_for_gen("h_win", Some(old_gen), catchup(vec![], None));
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
    core.handle_inbound_wire("h_win", catchup(vec![event(1), event(2)], None));
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 3)]);
    let events = core.provider_subagent_timeline("h_win", "ag_win", "child");
    assert_eq!(
        events.iter().map(|e| e.seq).collect::<Vec<_>>(),
        vec![1, 2, 3]
    );

    // Reconnect must pin a nonzero cursor before receiving any page as well.
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(5)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 3)]);
    let edits = orbit_protocol::ProviderSubagentPageCursor {
        since_seq: 3,
        after_seq: 0,
    };
    core.handle_inbound_wire("h_win", catchup(vec![event(1)], Some(edits)));
    core.handle_inbound_wire(
        "h_win",
        WireMessage::ProviderSubagentTimelineLive {
            event: Box::new(event(5)),
        },
    );
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 3)]);
    core.hosts
        .write()
        .expect("hosts")
        .get_mut("h_win")
        .expect("host")
        .trim_for_memory_pressure(true);
    assert_eq!(resubscribe(), vec![("ag_win".into(), "child".into(), 0)]);
}

#[test]
fn provider_subagent_render_releases_hosts_while_waiting_for_markdown() {
    let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
    let mut host = subagent_host("render", "local", 6868);
    let caches = Arc::clone(&host.markdown_caches);
    let key = ("parent".to_owned(), "child".to_owned());
    host.provider_subagent_timelines.insert(
        key.clone(),
        vec![ProviderSubagentEvent {
            seq: 1,
            parent_agent_id: key.0.clone(),
            subagent_id: key.1.clone(),
            timestamp: Utc::now(),
            payload: TimelinePayload::AssistantMessage {
                item_id: "id".into(),
                text: "Response".into(),
                streaming: false,
            },
        }],
    );
    core.hosts
        .write()
        .expect("hosts")
        .insert("render".into(), host);

    // Hold the renderer until the LRU update proves the worker has read its snapshot.
    let paused = caches.lock().expect("markdown cache");
    let reader = Arc::clone(&core);
    let worker = std::thread::spawn(move || {
        reader.provider_subagent_turns("render", "parent", "child", Some("Inspect"))
    });
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut available = false;
    while Instant::now() < deadline {
        if let Ok(hosts) = core.hosts.try_write()
            && hosts["render"].provider_subagent_access_order.back() == Some(&key)
        {
            available = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    drop(paused);
    let turns = worker.join().expect("render");
    assert!(
        available,
        "render blocked all host updates on the markdown cache"
    );
    assert_eq!(turns.len(), 1);
    assert!(turns[0].terminal_reply.is_some());
}

#[test]
fn provider_subagent_retry_projection_preserves_boundaries_and_raw_history() {
    let core = core_with_stage_turns(0);
    let notice = |level: &str, message: &str| TimelinePayload::Notice {
        level: level.into(),
        message: message.into(),
    };
    let payloads = [
        notice("error", "API error (attempt 1/5): busy"),
        notice("info", "Retrying (attempt 2): timeout"),
        notice("info", "ordinary notice"),
        TimelinePayload::AssistantMessage {
            item_id: "answer".into(),
            text: "ready".into(),
            streaming: false,
        },
        notice("error", "API error (attempt 1/4): offline"),
        TimelinePayload::UserPrompt {
            message_id: "new".into(),
            text: "again".into(),
            badges: vec![],
        },
        notice("warning", "Retrying (attempt 1): wait"),
        notice("error", "stopped"),
    ];
    let now = Utc::now();
    let key = ("ag_win".to_owned(), "child".to_owned());
    let events = payloads
        .into_iter()
        .enumerate()
        .map(|(index, payload)| ProviderSubagentEvent {
            seq: index as u64 + 1,
            parent_agent_id: key.0.clone(),
            subagent_id: key.1.clone(),
            timestamp: now + chrono::Duration::seconds(index as i64),
            payload,
        })
        .collect();
    core.hosts
        .write()
        .expect("hosts")
        .get_mut("h_win")
        .expect("host")
        .provider_subagent_timelines
        .insert(key.clone(), events);

    let projected = core.provider_subagent_timeline("h_win", &key.0, &key.1);
    assert_eq!(
        projected.iter().map(|e| e.seq).collect::<Vec<_>>(),
        [1, 3, 4, 5, 6, 7, 8]
    );
    assert_eq!(projected[0].timestamp, now + chrono::Duration::seconds(1));
    for (index, expected_level, expected_message) in [
        (
            0,
            "warning",
            "API error (recovered after 2 retries): timeout",
        ),
        (1, "info", "ordinary notice"),
        (3, "error", "API error (attempt 1/4): offline"),
        (5, "warning", "API error (attempt 1): wait"),
        (6, "error", "stopped"),
    ] {
        assert!(
            matches!(&projected[index].payload, TimelinePayload::Notice { level, message }
            if level == expected_level && message == expected_message),
            "{:?}",
            projected[index]
        );
    }
    let hosts = core.hosts.read().expect("hosts");
    let raw = &hosts["h_win"].provider_subagent_timelines[&key];
    assert_eq!(raw.len(), 8);
    assert_eq!(raw[0].timestamp, now);
}

#[test]
fn provider_subagent_reconnect_rebuilds_subscriptions_and_preserves_other_requests() {
    let core = core_with_stage_turns(0);
    core.open_provider_subagent_timeline("h_win", "ag_win", "child");
    let list_request = Uuid::new_v4();
    core.dispatch_wire_or_queue(
        "h_win",
        WireMessage::ListProviderSubagents {
            request_id: list_request,
            parent_agent_id: "ag_win".into(),
        },
    );
    core.dispatch_wire_or_queue(
        "h_win",
        WireMessage::SubscribeProviderSubagent {
            request_id: Uuid::new_v4(),
            parent_agent_id: "ag_win".into(),
            subagent_id: "child".into(),
            since_seq: 0,
            after_seq: Some(8),
        },
    );
    let mut hosts = core.hosts.write().expect("hosts");
    let host = hosts.get_mut("h_win").expect("host");
    assert_eq!(host.transient_requests.len(), 3);
    let outbox = take_reconnect_requests(host);
    assert!(
        matches!(
            outbox.as_slice(),
            [WireMessage::ListProviderSubagents { request_id, .. }] if *request_id == list_request
        ),
        "reconnect must discard old subagent page requests: {outbox:?}"
    );
    assert_eq!(
        collect_provider_subagent_resubscriptions(host),
        vec![("ag_win".into(), "child".into(), 0)]
    );
}

#[test]
fn provider_subagent_lag_restarts_only_the_current_host_generation() {
    let core = core_with_stage_turns(0);
    let (handle, mut out) = crate::HostSessionHandle::new_test_channel();
    {
        let mut hosts = core.hosts.write().expect("hosts");
        let host = hosts.get_mut("h_win").expect("host");
        host.session_gen = 2;
        host.session = Some(handle.clone());
        host.subscribed_timelines.insert("ag_win".into());
        host.caught_up_agents.insert("ag_win".into());
        host.subscribed_provider_subagents
            .insert(("ag_win".into(), "child".into()), Some(7));
    }
    core.runtime
        .block_on(core.resync_after_lag("h_win", 1, &handle));
    assert!(
        core.hosts.read().expect("hosts")["h_win"]
            .caught_up_agents
            .contains("ag_win")
    );
    assert!(out.try_recv().is_err());

    core.runtime
        .block_on(core.resync_after_lag("h_win", 2, &handle));
    let mut children = Vec::new();
    let mut main = false;
    while let Ok(frame) = out.try_recv() {
        match frame {
            crate::OutboundPayload::Wire(WireMessage::SubscribeTimeline { agent_id, .. })
                if agent_id == "ag_win" =>
            {
                main = true
            }
            crate::OutboundPayload::Wire(WireMessage::SubscribeProviderSubagent {
                parent_agent_id,
                subagent_id,
                since_seq,
                after_seq,
                ..
            }) => {
                children.push((parent_agent_id, subagent_id, since_seq, after_seq));
            }
            _ => {}
        }
    }
    assert!(main);
    assert_eq!(children, vec![("ag_win".into(), "child".into(), 7, None)]);
}
