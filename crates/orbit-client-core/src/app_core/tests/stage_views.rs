use super::*;

#[test]
fn incremental_agent_stage_delta_slices_tail_resolves_gates_and_resets_on_rewind() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h1".into(),
            hostname: "h1".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 7474,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag1".into(),
            AgentSummary {
                agent_id: "ag1".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Stage Delta".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t2".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 5,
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
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
        guard.insert("h1".into(), mem);
    }

    core.handle_inbound_wire(
        "h1",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag1".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag1".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u1".into(),
                        text: "turn 1".into(),
                        badges: vec![],
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag1".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::PermissionRequest {
                        request_id: "perm1".into(),
                        title: "Run test".into(),
                        detail: ToolCallDetail::Shell {
                            command: "cargo test".into(),
                            cwd: Some("/repo".into()),
                            exit_code: None,
                            output_preview: None,
                        },
                        allowed_decisions: vec!["allow_once".into()],
                        guardian_assessment: None,
                        plan_approval: None,
                    },
                },
                TimelineEvent {
                    seq: 3,
                    epoch: 1,
                    agent_id: "ag1".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m1".into(),
                        text: "done 1".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 4,
                    epoch: 1,
                    agent_id: "ag1".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u2".into(),
                        text: "turn 2".into(),
                        badges: vec![],
                    },
                },
                TimelineEvent {
                    seq: 5,
                    epoch: 1,
                    agent_id: "ag1".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "m2".into(),
                        text: "half".into(),
                        streaming: true,
                    },
                },
            ],
        },
    );

    let d0 = core.agent_stage_delta("h1", "ag1", 0);
    assert!(d0.reset);
    assert_eq!(d0.total_turn_count, 2);
    assert_eq!(d0.pending_permissions.len(), 1);
    let rev1 = d0.revision;

    // No-op pull at same revision returns empty delta
    let d_same = core.agent_stage_delta("h1", "ag1", rev1);
    assert!(!d_same.reset);
    assert!(d_same.changed_turns.is_empty());

    // Tail streaming update only replaces turn index 1 (turn 2)
    core.handle_inbound_wire(
        "h1",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 6,
                epoch: 1,
                agent_id: "ag1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m2".into(),
                    text: "half + complete".into(),
                    streaming: false,
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta("h1", "ag1", rev1);
    assert!(!d1.reset);
    assert_eq!(d1.replace_from_turn_index, 1);
    assert_eq!(d1.changed_turns.len(), 1);
    let rev2 = d1.revision;

    // PermissionResolved invalidates original turn 0 where gate lived
    core.handle_inbound_wire(
        "h1",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 7,
                epoch: 1,
                agent_id: "ag1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::PermissionResolved {
                    request_id: "perm1".into(),
                    decision: "allow_once".into(),
                },
            }),
        },
    );
    let d2 = core.agent_stage_delta("h1", "ag1", rev2);
    assert!(!d2.reset);
    assert_eq!(d2.replace_from_turn_index, 0);
    assert!(d2.pending_permissions.is_empty());
    let rev3 = d2.revision;

    // Rewind resets stage revision history and forces full reset
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentRewound {
            request_id: Some(Uuid::new_v4()),
            agent: Box::new(AgentSummary {
                agent_id: "ag1".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Stage Delta".into(),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 3,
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
                timeline_epoch: 2,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }),
            to_before_seq: 4,
            events: vec![TimelineEvent {
                seq: 1,
                epoch: 2,
                agent_id: "ag1".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "turn 1".into(),
                    badges: vec![],
                },
            }],
            restored_files: 0,
            restored_prompt: None,
            notice: None,
        },
    );
    let d_rewind = core.agent_stage_delta("h1", "ag1", rev3);
    assert!(d_rewind.reset);
    assert_eq!(d_rewind.replace_from_turn_index, 0);
    assert_eq!(d_rewind.total_turn_count, 1);
    assert_eq!(
        d_rewind.insights.outline_prompts,
        vec![stage::SessionOutlinePromptView {
            seq: 1,
            preview: "turn 1".into()
        }]
    );
    let mut agent = core.hosts.read().expect("read hosts")["h1"].agents["ag1"].clone();
    agent.timeline_epoch += 1;
    core.handle_inbound_wire(
        "h1",
        WireMessage::AgentUpdated {
            agent: Box::new(agent),
        },
    );
    let new_epoch = core.agent_stage_delta("h1", "ag1", d_rewind.revision);
    assert!(new_epoch.reset);
    assert!(new_epoch.insights.outline_prompts.is_empty());
}

fn stage_request() -> crate::contract::AgentStageDeltaRequest {
    crate::contract::AgentStageDeltaRequest {
        host_id: "h_win".into(),
        agent_id: "ag_win".into(),
        since_revision: 0,
        since_aux_revision: None,
        turn_limit: Some(24),
        since_window_start_turn_index: None,
        ..Default::default()
    }
}

// Start at a known revision, then change every auxiliary projection
// through the same live wire path as a streaming session.
fn core_with_changed_aux() -> (Arc<OrbitAppCore>, crate::contract::AgentStageDeltaRequest) {
    let core = core_with_stage_turns(1);
    let mut req = stage_request();
    let prev = core.agent_stage_delta_by_request(&req);
    req.since_revision = prev.revision;
    req.since_aux_revision = Some(prev.aux_revision);
    req.since_window_start_turn_index = Some(prev.window_start_turn_index);
    let detail = ToolCallDetail::FileEdit {
        path: "/repo/main.rs".into(),
        unified_diff: Some(
            "diff --git a/main.rs b/main.rs\n--- a/main.rs\n+++ b/main.rs\n@@ -1 +1 @@\n-a\n+b"
                .into(),
        ),
    };
    let payloads = [
        TimelinePayload::PermissionRequest {
            request_id: "plan".into(),
            title: "Review".into(),
            detail: detail.clone(),
            allowed_decisions: vec!["allow_once".into()],
            guardian_assessment: None,
            plan_approval: Some(orbit_protocol::PlanApprovalPayload {
                plan_markdown: "# Implement".into(),
                plan_title: None,
                plan_file_path: None,
                summary: None,
                plan_file_backed: false,
                allowed_prompts: vec![],
                source: None,
            }),
        },
        TimelinePayload::QuestionRequest {
            request_id: "question".into(),
            questions: vec![],
        },
        TimelinePayload::ToolCall {
            call_id: "edit".into(),
            status: ToolCallStatus::Completed,
            detail,
            background_task: None,
        },
    ];
    for (seq, payload) in (3..).zip(payloads) {
        core.handle_inbound_wire(
            &req.host_id,
            WireMessage::TimelineLive {
                event: Box::new(TimelineEvent {
                    seq,
                    epoch: 1,
                    agent_id: req.agent_id.clone(),
                    turn_id: None,
                    timestamp: Utc::now(),
                    payload,
                }),
            },
        );
    }
    (core, req)
}

#[test]
fn aux_fields_present_when_aux_changed() {
    let (core, req) = core_with_changed_aux();
    let delta = core.agent_stage_delta_by_request(&req);
    assert!(!delta.reset);
    assert!(!delta.aux_unchanged);
    assert_ne!(Some(delta.aux_revision), req.since_aux_revision);
    assert_eq!(delta.pending_permissions.len(), 1);
    assert_eq!(delta.pending_questions.len(), 1);
    assert_eq!(
        delta.pending_plan_approval.expect("plan").request_id,
        "plan"
    );
    assert_eq!(delta.session_turn_diffs[0].path, "main.rs");
    assert!(!delta.insights.touched_files.is_empty());
}

#[test]
fn aux_fields_empty_when_aux_unchanged() {
    let (core, mut req) = core_with_changed_aux();
    let prev = core.agent_stage_delta_by_request(&req);
    req.since_revision = prev.revision;
    req.since_aux_revision = Some(prev.aux_revision);
    let delta = core.agent_stage_delta_by_request(&req);
    assert!(delta.aux_unchanged);
    assert_eq!(delta.aux_revision, prev.aux_revision);
    assert!(delta.pending_permissions.is_empty());
    assert!(delta.pending_questions.is_empty());
    assert!(delta.pending_plan_approval.is_none());
    assert!(delta.session_turn_diffs.is_empty());
    assert_eq!(delta.insights, crate::stage::SessionInsightsView::default());
}

#[test]
fn slice_and_delta_reconstruct_full_stage() {
    let core = core_with_stage_turns(60);
    let req = stage_request();
    let delta = core.agent_stage_delta_by_request(&req);
    let full = core.agent_stage(&req.host_id, &req.agent_id);
    let mut turns = core.agent_stage_turns_slice(&req.host_id, &req.agent_id, 0, 60);
    assert_eq!(turns.len(), 60);
    turns.truncate((delta.window_start_turn_index + delta.replace_from_turn_index) as usize);
    turns.extend(delta.changed_turns);
    assert_eq!(turns.len(), full.turns.len());
    assert_eq!(turns.len(), delta.total_turn_count as usize);
    assert!(
        turns
            .iter()
            .map(|turn| &turn.key)
            .eq(full.turns.iter().map(|turn| &turn.key))
    );
}

#[test]
fn delta_respects_turn_limit_and_window() {
    for count in [12, 24, 60] {
        let core = core_with_stage_turns(count);
        let delta = core.agent_stage_delta_by_request(&stage_request());
        assert_eq!(delta.changed_turns.len(), count.min(24) as usize);
        assert_eq!(
            delta.window_start_turn_index,
            count.saturating_sub(24) as u32
        );
        assert_eq!(
            delta.changed_turns[0].turn_index,
            delta.window_start_turn_index
        );
        assert_eq!(delta.has_older_turns, count > 24);
    }
}

#[test]
fn agent_stage_delta_tail_window_and_turns_slice_pagination() {
    let core = core_with_stage_turns(12);
    let now = Utc::now();

    // Initial windowed delta with tail_turn_limit = Some(4) returns only turns 8..12
    let d0 = core.agent_stage_delta_with_options("h_win", "ag_win", 0, None, Some(4));
    assert!(d0.reset);
    assert_eq!(d0.total_turn_count, 12);
    assert_eq!(d0.window_start_turn_index, 8);
    assert_eq!(d0.replace_from_turn_index, 8);
    assert_eq!(d0.changed_turns.len(), 4);
    assert_eq!(d0.changed_turns[0].turn_index, 8);
    assert_eq!(d0.changed_turns[3].turn_index, 11);

    // Paginate earlier turns with agent_stage_turns_slice
    let page1 = core.agent_stage_turns_slice("h_win", "ag_win", 4, 4);
    assert_eq!(page1.len(), 4);
    assert_eq!(page1[0].turn_index, 4);
    assert_eq!(page1[3].turn_index, 7);

    let page0 = core.agent_stage_turns_slice("h_win", "ag_win", 0, 4);
    assert_eq!(page0.len(), 4);
    assert_eq!(page0[0].turn_index, 0);
    assert_eq!(page0[3].turn_index, 3);

    // Clamping & out-of-bounds safety
    let clamped = core.agent_stage_turns_slice("h_win", "ag_win", 10, 10);
    assert_eq!(clamped.len(), 2);
    assert_eq!(clamped[0].turn_index, 10);
    assert_eq!(clamped[1].turn_index, 11);
    assert!(
        core.agent_stage_turns_slice("h_win", "ag_win", 99, 5)
            .is_empty()
    );
    assert!(
        core.agent_stage_turns_slice("h_win", "ag_win", 0, 0)
            .is_empty()
    );

    // Incremental delta after windowed reset reports window_start_turn_index = 0 and only changed tail
    core.handle_inbound_wire(
        "h_win",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 25,
                epoch: 1,
                agent_id: "ag_win".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u_12".into(),
                    text: "Prompt #12".into(),
                    badges: Vec::new(),
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta_with_options(
        "h_win",
        "ag_win",
        d0.revision,
        Some(d0.aux_revision),
        Some(4),
    );
    assert!(!d1.reset);
    assert_eq!(d1.window_start_turn_index, 0);
    assert_eq!(d1.total_turn_count, 13);
    assert_eq!(d1.replace_from_turn_index, 11);
    assert!(d1.changed_turns.iter().any(|t| t.turn_index == 12));
}

#[test]
fn windowed_stage_delta_paginates_and_widens_without_spurious_reset() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_win".into(),
            hostname: "h_win".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_win".into(),
            AgentSummary {
                agent_id: "ag_win".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Window".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t12".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 24,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
        guard.insert("h_win".into(), mem);
    }

    let mut events = Vec::new();
    for i in 1..=12u64 {
        events.push(TimelineEvent {
            seq: i * 2 - 1,
            epoch: 1,
            agent_id: "ag_win".into(),
            turn_id: Some(format!("t{i}")),
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: format!("u{i}"),
                text: format!("Prompt {i}"),
                badges: Vec::new(),
            },
        });
        events.push(TimelineEvent {
            seq: i * 2,
            epoch: 1,
            agent_id: "ag_win".into(),
            turn_id: Some(format!("t{i}")),
            timestamp: now,
            payload: TimelinePayload::AssistantMessage {
                item_id: format!("a{i}"),
                text: format!("Reply {i}"),
                streaming: i == 12,
            },
        });
    }

    core.handle_inbound_wire(
        "h_win",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_win".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events,
        },
    );

    let d0 = core.agent_stage_delta_windowed("h_win", "ag_win", 0, None, Some(5), None);
    assert_eq!(d0.total_turn_count, 12);
    assert_eq!(d0.changed_turns.len(), 5);
    assert_eq!(d0.window_start_turn_index, 7);
    assert!(d0.has_older_turns);
    assert_eq!(d0.replace_from_turn_index, 0);

    // Incremental streaming update on tail turn must NOT reset window
    core.handle_inbound_wire(
        "h_win",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 24,
                epoch: 1,
                agent_id: "ag_win".into(),
                turn_id: Some("t12".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a12".into(),
                    text: "Reply 12 updated".into(),
                    streaming: true,
                },
            }),
        },
    );
    let d1 = core.agent_stage_delta_windowed(
        "h_win",
        "ag_win",
        d0.revision,
        Some(d0.aux_revision),
        Some(5),
        Some(d0.window_start_turn_index),
    );
    assert!(!d1.reset);
    assert_eq!(d1.window_start_turn_index, 7);
    assert_eq!(d1.changed_turns.len(), 1);
    assert_eq!(d1.replace_from_turn_index, 4);

    // Widening window exposes earlier turns with reset=true
    let d2 = core.agent_stage_delta_windowed(
        "h_win",
        "ag_win",
        d1.revision,
        Some(d1.aux_revision),
        Some(10),
        Some(d1.window_start_turn_index),
    );
    assert!(d2.reset);
    assert_eq!(d2.window_start_turn_index, 2);
    assert_eq!(d2.changed_turns.len(), 10);
    assert!(d2.has_older_turns);

    // Short session (3 turns < turn_limit=15) must never reset on streaming deltas
    core.handle_inbound_wire(
        "h_win",
        WireMessage::AgentRewound {
            request_id: None,
            to_before_seq: 6,
            agent: Box::new(AgentSummary {
                agent_id: "ag_win".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Window".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t3".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 6,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                timeline_epoch: 2,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            }),
            events: (1..=3u64)
                .flat_map(|i| {
                    [
                        TimelineEvent {
                            seq: i * 2 - 1,
                            epoch: 2,
                            agent_id: "ag_win".into(),
                            turn_id: None,
                            timestamp: now,
                            payload: TimelinePayload::UserPrompt {
                                message_id: format!("su{i}"),
                                text: format!("Short {i}"),
                                badges: Vec::new(),
                            },
                        },
                        TimelineEvent {
                            seq: i * 2,
                            epoch: 2,
                            agent_id: "ag_win".into(),
                            turn_id: None,
                            timestamp: now,
                            payload: TimelinePayload::AssistantMessage {
                                item_id: format!("sa{i}"),
                                text: format!("Short reply {i}"),
                                streaming: i == 3,
                            },
                        },
                    ]
                })
                .collect(),
            restored_files: 0,
            restored_prompt: None,
            notice: None,
        },
    );
    let s0 = core.agent_stage_delta_windowed("h_win", "ag_win", 0, None, Some(15), None);
    assert_eq!(s0.total_turn_count, 3);
    assert_eq!(s0.window_start_turn_index, 0);
    assert!(!s0.has_older_turns);
    core.handle_inbound_wire(
        "h_win",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 6,
                epoch: 2,
                agent_id: "ag_win".into(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "sa3".into(),
                    text: "Short reply 3 longer".into(),
                    streaming: true,
                },
            }),
        },
    );
    let s1 = core.agent_stage_delta_windowed(
        "h_win",
        "ag_win",
        s0.revision,
        Some(s0.aux_revision),
        Some(15),
        Some(s0.window_start_turn_index),
    );
    assert!(!s1.reset);
    assert!(!s1.has_older_turns);
    assert_eq!(s1.window_start_turn_index, 0);
}

#[test]
fn slim_tool_detail_and_session_turn_diffs_dedup() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_diff".into(),
            hostname: "h_diff".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            "ag_diff".into(),
            AgentSummary {
                agent_id: "ag_diff".into(),
                workspace_id: "ws1".into(),
                cwd: "/repo".into(),
                title: "Diff".into(),
                provider: ProviderKind::Codex,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 2,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
            },
        );
        guard.insert("h_diff".into(), mem);
    }

    let big_body = (0..400)
        .map(|i| format!("+added line number {i} padding padding padding\n"))
        .collect::<String>();
    let big_diff = format!("--- /dev/null\n+++ b/src/new.rs\n@@ -0,0 +1,400 @@\n{big_body}");
    core.handle_inbound_wire(
        "h_diff",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_diff".into(),
            has_more: false,
            has_older_history: false,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_diff".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "c1".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileEdit {
                            path: "/repo/src/new.rs".into(),
                            unified_diff: Some(big_diff.clone()),
                        },
                        background_task: None,
                    },
                },
                TimelineEvent {
                    seq: 2,
                    epoch: 1,
                    agent_id: "ag_diff".into(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::ToolCall {
                        call_id: "c2".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileEdit {
                            path: "/repo/src/new.rs".into(),
                            unified_diff: Some(
                                "--- a/src/new.rs\n+++ b/src/new.rs\n@@ -1 +1 @@\n-old\n+new"
                                    .into(),
                            ),
                        },
                        background_task: None,
                    },
                },
            ],
        },
    );

    let delta = core.agent_stage_delta("h_diff", "ag_diff", 0);
    assert_eq!(delta.session_turn_diffs.len(), 1);
    assert_eq!(delta.session_turn_diffs[0].additions, 1);

    let stage_step = delta.changed_turns[0]
        .folded_steps
        .first()
        .expect("first folded step");
    match stage_step {
        TimelineItemView::ToolCall {
            detail: ToolCallDetail::FileEdit { unified_diff, .. },
            diff_files,
            ..
        } => {
            let d = unified_diff.as_deref().expect("slim diff");
            assert!(d.starts_with("--- /dev/null"));
            assert!(d.len() < 9000);
            assert!(diff_files[0].lines.len() <= 81);
        }
        other => panic!("unexpected item: {other:?}"),
    }
    let full_diff = core.get_tool_call_diff("h_diff", "ag_diff", 1);
    assert_eq!(full_diff.len(), 1);
    assert!(full_diff[0].lines.len() > 80);
}

#[test]
fn load_older_agent_timeline_pages_from_local_replica() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        guard.insert(
            "h_rep".into(),
            HostMemoryState::new(SavedHostProfile {
                host_id: "h_rep".into(),
                hostname: "rep".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::Disconnected,
            }),
        );
    }

    let events: Vec<TimelineEvent> = (1..=350u64)
        .map(|seq| TimelineEvent {
            seq,
            epoch: 1,
            agent_id: "ag_rep".into(),
            turn_id: Some(format!("t{}", seq.div_ceil(2))),
            timestamp: now,
            payload: if seq % 2 == 1 {
                TimelinePayload::UserPrompt {
                    message_id: format!("m{seq}"),
                    text: format!("Prompt {seq}"),
                    badges: Vec::new(),
                }
            } else {
                TimelinePayload::AssistantMessage {
                    item_id: format!("a{seq}"),
                    text: format!("Reply {seq}"),
                    streaming: false,
                }
            },
        })
        .collect();
    core.store
        .upsert_replica_timeline_events_batch_for_host("h_rep", &events)
        .expect("seed replica");

    core.open_agent_timeline("h_rep", "ag_rep");
    let d0 = core.agent_stage_delta_windowed("h_rep", "ag_rep", 0, None, Some(200), None);
    assert!(d0.has_older_turns);
    assert_eq!(d0.oldest_loaded_seq, 51);

    assert!(core.load_older_agent_timeline("h_rep", "ag_rep", 100));
    let d1 = core.agent_stage_delta_windowed(
        "h_rep",
        "ag_rep",
        d0.revision,
        None,
        Some(400),
        Some(d0.window_start_turn_index),
    );
    assert_eq!(d1.oldest_loaded_seq, 1);
    assert!(!d1.has_older_turns);
}

#[test]
fn agent_stage_prepend_delta_sends_only_new_head_and_handles_boundary_merge_and_tail() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_pre".into(),
            hostname: "pre-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_pre".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        mem.agents.insert(
            "ag_pre".into(),
            AgentSummary {
                agent_id: "ag_pre".into(),
                workspace_id: "ws_pre".into(),
                cwd: "/tmp/pre".into(),
                title: "Prepend Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: HashMap::new(),
                latest_seq: 40,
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
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
            },
        );
        guard.insert("h_pre".into(), mem);
    }

    // Seed 20 turns (seqs 1..=40); initial catchup loads turns 11..=20 (seqs 21..=40).
    let make_pair = |turn_num: u64| -> Vec<TimelineEvent> {
        vec![
            TimelineEvent {
                seq: turn_num * 2 - 1,
                epoch: 1,
                agent_id: "ag_pre".into(),
                turn_id: Some(format!("t{turn_num}")),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: format!("u{turn_num}"),
                    text: format!("Prompt {turn_num}"),
                    badges: Vec::new(),
                },
            },
            TimelineEvent {
                seq: turn_num * 2,
                epoch: 1,
                agent_id: "ag_pre".into(),
                turn_id: Some(format!("t{turn_num}")),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: format!("a{turn_num}"),
                    text: format!("Reply {turn_num}"),
                    streaming: false,
                },
            },
        ]
    };
    let initial_events: Vec<TimelineEvent> = (11..=20).flat_map(make_pair).collect();
    core.handle_inbound_wire(
        "h_pre",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pre".into(),
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
            events: initial_events,
        },
    );
    let d0 = core.agent_stage_delta_windowed("h_pre", "ag_pre", 0, None, Some(24), None);
    assert_eq!(d0.total_turn_count, 10);
    let first_key = d0.changed_turns[0].key.clone();
    let second_key = d0.changed_turns[1].key.clone();
    let tail_key = d0.changed_turns.last().expect("tail").key.clone();

    // Prepend 4 older turns (turns 7..=10, seqs 13..=20) via TimelineHistoryPage.
    let older_events: Vec<TimelineEvent> = (7..=10).flat_map(make_pair).collect();
    core.handle_inbound_wire(
        "h_pre",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pre".into(),
            events: older_events,
            has_more_older: true,
        },
    );

    let p1 = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_pre".into(),
        agent_id: "ag_pre".into(),
        since_revision: d0.revision,
        since_aux_revision: Some(d0.aux_revision),
        known_first_turn_key: first_key.clone(),
        known_second_turn_key: second_key,
        known_tail_turn_key: tail_key.clone(),
        known_turn_count: 10,
        known_latest_seq: Some(d0.latest_seq),
        omit_session_diffs: true,
    });
    assert!(!p1.fallback_full);
    assert_eq!(p1.total_turn_count, 14);
    assert_eq!(p1.replace_head_count, 1);
    // Only the 4 new older turns + 1 boundary turn (5 turns total), NOT all 14!
    assert_eq!(p1.prepended_turns.len(), 5);
    assert_eq!(p1.prepended_turns[4].key, first_key);
    assert!(p1.tail_changed_turns.is_empty());
    assert_eq!(p1.oldest_loaded_seq, 13);
    assert!(p1.has_older_history);

    // Next, prepend a split boundary: turn 6 reply (seq 12) arrives without its prompt, then
    // turn 6 prompt (seq 11) arrives on the following page and merges into the boundary turn.
    core.handle_inbound_wire(
        "h_pre",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pre".into(),
            events: vec![TimelineEvent {
                seq: 12,
                epoch: 1,
                agent_id: "ag_pre".into(),
                turn_id: Some("t6".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a6".into(),
                    text: "Reply 6".into(),
                    streaming: false,
                },
            }],
            has_more_older: true,
        },
    );
    let p2 = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_pre".into(),
        agent_id: "ag_pre".into(),
        since_revision: p1.revision,
        since_aux_revision: Some(p1.aux_revision),
        known_first_turn_key: p1.prepended_turns[0].key.clone(),
        known_second_turn_key: p1.prepended_turns[1].key.clone(),
        known_tail_turn_key: tail_key.clone(),
        known_turn_count: 14,
        known_latest_seq: Some(p1.latest_seq),
        omit_session_diffs: true,
    });
    assert!(!p2.fallback_full);
    assert_eq!(p2.total_turn_count, 15);
    let split_first_key = p2.prepended_turns[0].key.clone();
    let split_second_key = p2.prepended_turns[1].key.clone();

    // Now deliver turn 6's UserPrompt (seq 11) + a concurrent live tail turn (turn 21).
    core.handle_inbound_wire(
        "h_pre",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pre".into(),
            events: vec![TimelineEvent {
                seq: 11,
                epoch: 1,
                agent_id: "ag_pre".into(),
                turn_id: Some("t6".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u6".into(),
                    text: "Prompt 6".into(),
                    badges: Vec::new(),
                },
            }],
            has_more_older: false,
        },
    );
    core.handle_inbound_wire(
        "h_pre",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 41,
                epoch: 1,
                agent_id: "ag_pre".into(),
                turn_id: Some("t21".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u21".into(),
                    text: "Live tail prompt".into(),
                    badges: Vec::new(),
                },
            }),
        },
    );
    let p3 = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_pre".into(),
        agent_id: "ag_pre".into(),
        since_revision: p2.revision,
        since_aux_revision: Some(p2.aux_revision),
        known_first_turn_key: split_first_key,
        known_second_turn_key: split_second_key,
        known_tail_turn_key: tail_key,
        known_turn_count: 15,
        known_latest_seq: Some(p2.latest_seq),
        omit_session_diffs: true,
    });
    assert!(!p3.fallback_full);
    assert_eq!(p3.total_turn_count, 16);
    assert_eq!(p3.replace_head_count, 1);
    assert_eq!(p3.prepended_turns.len(), 1);
    assert!(p3.prepended_turns[0].user_prompt.is_some());
    assert!(!p3.tail_changed_turns.is_empty());
    assert_eq!(
        p3.tail_changed_turns
            .last()
            .and_then(|t| t.user_prompt.as_ref())
            .map(|p| match p {
                TimelineItemView::UserPrompt { text, .. } => text.as_str(),
                _ => "",
            }),
        Some("Live tail prompt")
    );
    assert!(!p3.has_older_history);

    // Non-matching anchor triggers safe fallback_full.
    let fallback = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_pre".into(),
        agent_id: "ag_pre".into(),
        since_revision: p3.revision,
        since_aux_revision: Some(p3.aux_revision),
        known_first_turn_key: "nonexistent".into(),
        known_second_turn_key: "also-missing".into(),
        known_tail_turn_key: "tail".into(),
        known_turn_count: 16,
        known_latest_seq: Some(p3.latest_seq),
        omit_session_diffs: true,
    });
    assert!(fallback.fallback_full);
}

#[test]
fn agent_stage_prepend_delta_falls_back_on_idx_zero_full_reset_instead_of_dropping_live_progress() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_stall".into(),
            hostname: "stall-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_stall".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        mem.agents.insert(
            "ag_stall".into(),
            AgentSummary {
                agent_id: "ag_stall".into(),
                workspace_id: "ws_stall".into(),
                cwd: "/tmp/stall".into(),
                title: "Stall Agent".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t2".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: HashMap::new(),
                latest_seq: 10,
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
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
            },
        );
        guard.insert("h_stall".into(), mem);
    }

    core.handle_inbound_wire(
        "h_stall",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_stall".into(),
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 5,
                    epoch: 1,
                    agent_id: "ag_stall".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u1".into(),
                        text: "Earlier prompt".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 6,
                    epoch: 1,
                    agent_id: "ag_stall".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a1".into(),
                        text: "Earlier reply".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 7,
                    epoch: 1,
                    agent_id: "ag_stall".into(),
                    turn_id: Some("t2".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u2".into(),
                        text: "Live prompt".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 8,
                    epoch: 1,
                    agent_id: "ag_stall".into(),
                    turn_id: Some("t2".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a2".into(),
                        text: "Chunk 0".into(),
                        streaming: true,
                    },
                },
            ],
        },
    );
    let d0 = core.agent_stage_delta_windowed("h_stall", "ag_stall", 0, None, Some(24), None);
    assert_eq!(d0.total_turn_count, 2);
    let first_key = d0.changed_turns[0].key.clone();
    let second_key = d0.changed_turns[1].key.clone();
    let tail_key = d0.changed_turns[1].key.clone();

    // Trigger a `full_reset` with `idx == 0` (e.g. >64 live streaming deltas evicting
    // `delta_history` while `a2` updates in-place on the SAME seq = 8 and then settles).
    for step in 1..=70u32 {
        core.handle_inbound_wire(
            "h_stall",
            WireMessage::TimelineLive {
                event: Box::new(TimelineEvent {
                    seq: 8,
                    epoch: 1,
                    agent_id: "ag_stall".into(),
                    turn_id: Some("t2".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a2".into(),
                        text: format!("Chunk {step}"),
                        streaming: step < 70,
                    },
                }),
            },
        );
        // Force stage cache rebuild so `delta_history` evicts past 64 entries.
        let _ = core.agent_stage("h_stall", "ag_stall");
    }
    core.handle_inbound_wire(
        "h_stall",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 9,
                epoch: 1,
                agent_id: "ag_stall".into(),
                turn_id: Some("t2".into()),
                timestamp: now,
                payload: TimelinePayload::StatusChanged {
                    status: AgentStatus::Idle,
                },
            }),
        },
    );

    // Previously this returned `fallback_full: false` with `tail_changed_turns: []`,
    // silently swallowing every progress chunk until the user sent a new prompt!
    let prepend = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_stall".into(),
        agent_id: "ag_stall".into(),
        since_revision: d0.revision,
        since_aux_revision: Some(d0.aux_revision),
        known_first_turn_key: first_key,
        known_second_turn_key: second_key,
        known_tail_turn_key: tail_key,
        known_turn_count: 2,
        known_latest_seq: Some(d0.latest_seq),
        omit_session_diffs: false,
    });
    assert!(
        prepend.fallback_full,
        "idx == 0 with full_reset must trigger fallback_full instead of silently dropping live tail progress"
    );
}

#[test]
fn agent_stage_prepend_delta_includes_tail_on_same_seq_streaming_update_and_turn_completion() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_pre_live".into(),
            hostname: "pre-live".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_pre_live".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        mem.agents.insert(
            "ag_pl".into(),
            AgentSummary {
                agent_id: "ag_pl".into(),
                workspace_id: "ws_pl".into(),
                cwd: "/tmp/pl".into(),
                title: "Prepend Live".into(),
                provider: ProviderKind::Antigravity,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t3".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: None,
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: HashMap::new(),
                latest_seq: 20,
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
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
            },
        );
        guard.insert("h_pre_live".into(), mem);
    }

    core.handle_inbound_wire(
        "h_pre_live",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pl".into(),
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 11,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t2".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u2".into(),
                        text: "Turn 2".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 12,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t2".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a2".into(),
                        text: "Reply 2".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 13,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t3".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u3".into(),
                        text: "Turn 3".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 14,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t3".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a3".into(),
                        text: "Working...".into(),
                        streaming: true,
                    },
                },
            ],
        },
    );
    let d0 = core.agent_stage_delta_windowed("h_pre_live", "ag_pl", 0, None, Some(24), None);
    assert_eq!(d0.total_turn_count, 2);

    // Concurrent older history page + same-seq in-place finalization + Idle transition
    // (`active_turn_key` becomes `None`, `latest_seq` stays 14!).
    core.handle_inbound_wire(
        "h_pre_live",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_pl".into(),
            has_more_older: false,
            events: vec![
                TimelineEvent {
                    seq: 9,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u1".into(),
                        text: "Turn 1".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 10,
                    epoch: 1,
                    agent_id: "ag_pl".into(),
                    turn_id: Some("t1".into()),
                    timestamp: now,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a1".into(),
                        text: "Reply 1".into(),
                        streaming: false,
                    },
                },
            ],
        },
    );
    core.handle_inbound_wire(
        "h_pre_live",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 14,
                epoch: 1,
                agent_id: "ag_pl".into(),
                turn_id: Some("t3".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a3".into(),
                    text: "Final settled answer".into(),
                    streaming: false,
                },
            }),
        },
    );
    if let Ok(mut guard) = core.hosts.write()
        && let Some(h) = guard.get_mut("h_pre_live")
        && let Some(ag) = h.agents.get_mut("ag_pl")
    {
        ag.status = AgentStatus::Idle;
    }

    let p = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_pre_live".into(),
        agent_id: "ag_pl".into(),
        since_revision: d0.revision,
        since_aux_revision: Some(d0.aux_revision),
        known_first_turn_key: d0.changed_turns[0].key.clone(),
        known_second_turn_key: d0.changed_turns[1].key.clone(),
        known_tail_turn_key: d0.changed_turns[1].key.clone(),
        known_turn_count: 2,
        known_latest_seq: Some(14),
        omit_session_diffs: true,
    });
    assert!(!p.fallback_full);
    assert_eq!(p.total_turn_count, 3);
    assert_eq!(
        p.tail_changed_turns.len(),
        1,
        "same-seq in-place update + settlement during prepend must still emit tail_changed_turns"
    );
    assert_eq!(
        p.tail_changed_turns[0].footer_reply_text.as_deref(),
        Some("Final settled answer")
    );
}

#[test]
fn foreground_trailing_activity_anchor_consistent_across_all_stage_endpoints() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    let old_ts = now - chrono::Duration::hours(19);
    let fg_ms = now.timestamp_millis() - 5_000;

    let make_fg_agent = |status: AgentStatus, fg: Option<i64>| AgentSummary {
        agent_id: "ag_fg_anchor".into(),
        workspace_id: "ws_fg".into(),
        cwd: "/tmp/fg".into(),
        title: "FG Anchor".into(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::Default,
        status,
        parent_agent_id: None,
        parent_host_id: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        attention: AttentionState::None,
        archived_at: None,
        last_activity_at: None,
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        labels: HashMap::new(),
        latest_seq: 14,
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
        foreground_started_at_ms: fg,
        foreground_phase: None,
        timeline_epoch: 1,
        created_at: now,
        updated_at: now,
    };

    {
        let mut guard = core.hosts.write().expect("lock");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: "h_fg".into(),
            hostname: "fg-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "pk_fg".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::Disconnected,
        });
        mem.agents.insert(
            "ag_fg_anchor".into(),
            make_fg_agent(
                AgentStatus::Running {
                    turn_id: "t3".into(),
                },
                Some(fg_ms),
            ),
        );
        guard.insert("h_fg".into(), mem);
    }

    core.handle_inbound_wire(
        "h_fg",
        WireMessage::TimelineCatchup {
            request_id: Uuid::new_v4(),
            agent_id: "ag_fg_anchor".into(),
            has_more: false,
            has_older_history: true,
            outline_prompts: Vec::new(),
            events: vec![
                TimelineEvent {
                    seq: 11,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t2".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u2".into(),
                        text: "Earlier turn".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 12,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t2".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a2".into(),
                        text: "Earlier reply".into(),
                        streaming: false,
                    },
                },
                TimelineEvent {
                    seq: 13,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t3".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u3".into(),
                        text: "Continue".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 14,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t3".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a3".into(),
                        text: "Thinking...".into(),
                        streaming: true,
                    },
                },
            ],
        },
    );

    // 1. Full stage (`agent_stage`)
    let full = core.agent_stage("h_fg", "ag_fg_anchor");
    assert_eq!(full.turns.len(), 2);
    assert_eq!(
        full.turns[0].trailing_activity_started_at_ms,
        Some(old_ts.timestamp_millis()),
        "earlier settled turn must NOT be overwritten by active foreground_started_at_ms"
    );
    assert_eq!(
        full.turns[1].trailing_activity_started_at_ms,
        Some(fg_ms),
        "agent_stage must anchor active trailing timer to foreground_started_at_ms"
    );

    // 2. Unwindowed delta (`agent_stage_delta_with_options`)
    let delta = core.agent_stage_delta_with_options("h_fg", "ag_fg_anchor", 0, None, None);
    assert_eq!(delta.changed_turns.len(), 2);
    assert_eq!(
        delta.changed_turns[1].trailing_activity_started_at_ms,
        Some(fg_ms),
        "agent_stage_delta_with_options must anchor active trailing timer to foreground_started_at_ms"
    );

    // 3. Windowed delta (`agent_stage_delta_windowed` — primary Desktop/mobile read path)
    let windowed = core.agent_stage_delta_windowed("h_fg", "ag_fg_anchor", 0, None, Some(24), None);
    assert_eq!(windowed.changed_turns.len(), 2);
    assert_eq!(
        windowed.changed_turns[1].trailing_activity_started_at_ms,
        Some(fg_ms),
        "agent_stage_delta_windowed must anchor active trailing timer to foreground_started_at_ms"
    );

    // 4. Prepend delta with concurrent live tail update (`agent_stage_prepend_delta`)
    core.handle_inbound_wire(
        "h_fg",
        WireMessage::TimelineHistoryPage {
            request_id: Uuid::new_v4(),
            agent_id: "ag_fg_anchor".into(),
            has_more_older: false,
            events: vec![
                TimelineEvent {
                    seq: 9,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t1".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::UserPrompt {
                        message_id: "u1".into(),
                        text: "Oldest".into(),
                        badges: Vec::new(),
                    },
                },
                TimelineEvent {
                    seq: 10,
                    epoch: 1,
                    agent_id: "ag_fg_anchor".into(),
                    turn_id: Some("t1".into()),
                    timestamp: old_ts,
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "a1".into(),
                        text: "Done".into(),
                        streaming: false,
                    },
                },
            ],
        },
    );
    core.handle_inbound_wire(
        "h_fg",
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 14,
                epoch: 1,
                agent_id: "ag_fg_anchor".into(),
                turn_id: Some("t3".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a3".into(),
                    text: "Still thinking...".into(),
                    streaming: true,
                },
            }),
        },
    );
    let prepend = core.agent_stage_prepend_delta(&crate::contract::AgentStagePrependRequest {
        host_id: "h_fg".into(),
        agent_id: "ag_fg_anchor".into(),
        since_revision: windowed.revision,
        since_aux_revision: Some(windowed.aux_revision),
        known_first_turn_key: windowed.changed_turns[0].key.clone(),
        known_second_turn_key: windowed.changed_turns[1].key.clone(),
        known_tail_turn_key: windowed.changed_turns[1].key.clone(),
        known_turn_count: 2,
        known_latest_seq: Some(14),
        omit_session_diffs: true,
    });
    assert!(!prepend.fallback_full);
    assert_eq!(prepend.tail_changed_turns.len(), 1);
    assert_eq!(
        prepend.tail_changed_turns[0].trailing_activity_started_at_ms,
        Some(fg_ms),
        "agent_stage_prepend_delta tail must anchor trailing timer to foreground_started_at_ms"
    );

    // Once settled to Idle, active foreground override stops applying (`active_turn_key == None`).
    let idle_ag = make_fg_agent(AgentStatus::Idle, None);
    core.handle_inbound_wire(
        "h_fg",
        WireMessage::AgentUpdated {
            agent: Box::new(idle_ag),
        },
    );
    let idle_win = core.agent_stage_delta_windowed("h_fg", "ag_fg_anchor", 0, None, Some(24), None);
    assert_ne!(
        idle_win
            .changed_turns
            .last()
            .and_then(|t| t.trailing_activity_started_at_ms),
        Some(fg_ms),
        "Idle agent must stop applying foreground_started_at_ms override"
    );
}

#[test]
fn ensure_stage_fresh_and_read_anti_livelock_and_delta_fast_path() {
    let core = OrbitAppCore::open_in_memory().expect("open core");
    let now = Utc::now();
    let host_id = "h_livelock";
    let agent_id = "ag_stream_fast";

    {
        let mut guard = core.hosts.write().expect("hosts");
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.agents.insert(
            agent_id.into(),
            AgentSummary {
                agent_id: agent_id.into(),
                workspace_id: "ws_1".into(),
                cwd: "/repo".into(),
                title: "Streaming".into(),
                provider: ProviderKind::Codex,
                model: Some("gpt-5.4".into()),
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 2,
                timeline_epoch: 1,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: Some(now),
                read_seq: 2,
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
                queued_prompts: Vec::new(),
            },
        );
        guard.insert(host_id.into(), mem);
    }

    // Initial turn build (cold cache)
    core.handle_inbound_wire(
        host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "Stream tokens".into(),
                    badges: Vec::new(),
                },
            }),
        },
    );
    core.handle_inbound_wire(
        host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "Token 1".into(),
                    streaming: true,
                },
            }),
        },
    );
    let stage_v1 = core.agent_stage_delta(host_id, agent_id, 0);
    let base_aux_rev = stage_v1.aux_revision;
    let base_built_epoch = core
        .hosts
        .read()
        .expect("read")
        .get(host_id)
        .and_then(|h| h.stage_cache.get(agent_id).map(|c| c.built_epoch))
        .expect("cached stage");

    // Streaming delta fast path (`!aux_dirty && !meta_dirty`) updates tail without bumping aux_revision
    core.handle_inbound_wire(
        host_id,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: agent_id.into(),
                turn_id: Some("t1".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "Token 1 Token 2".into(),
                    streaming: true,
                },
            }),
        },
    );
    let stage_v2 = core.agent_stage_delta(host_id, agent_id, stage_v1.revision);
    assert_eq!(stage_v2.aux_revision, base_aux_rev);
    assert!(stage_v2.revision > stage_v1.revision);
    let v2_built_epoch = core
        .hosts
        .read()
        .expect("read")
        .get(host_id)
        .and_then(|h| h.stage_cache.get(agent_id).map(|c| c.built_epoch))
        .expect("cached stage");
    assert!(v2_built_epoch > base_built_epoch);

    // Anti-livelock concurrency test: spam streaming token deltas on a background thread
    // while foreground readers repeatedly read `agent_stage_delta`; verify readers ALWAYS
    // observe monotonically advancing `latest_seq` (never stuck at `v2`).
    let stop = Arc::new(AtomicBool::new(false));
    let written_seq = Arc::new(std::sync::atomic::AtomicU64::new(3));
    let writer_stop = Arc::clone(&stop);
    let writer_written = Arc::clone(&written_seq);
    let writer_core = Arc::clone(&core);
    let writer = std::thread::spawn(move || {
        let mut seq = 4u64;
        while (!writer_stop.load(Ordering::Relaxed) || seq < 12) && seq <= 120 {
            writer_core.handle_inbound_wire_for_gen(
                host_id,
                None,
                WireMessage::TimelineLive {
                    event: Box::new(TimelineEvent {
                        seq,
                        epoch: 1,
                        agent_id: agent_id.into(),
                        turn_id: Some("t1".into()),
                        timestamp: now,
                        payload: TimelinePayload::AssistantMessage {
                            item_id: "m1".into(),
                            text: format!("Token stream up to seq {seq}\n\nParagraph {seq}"),
                            streaming: true,
                        },
                    }),
                },
            );
            writer_written.store(seq, Ordering::Release);
            seq += 1;
            std::thread::yield_now();
        }
    });

    // Ensure the writer thread has actually started producing streaming deltas even under
    // heavy CI CPU contention before the reader loop finishes and signals stop.
    let start_wait = std::time::Instant::now();
    while written_seq.load(Ordering::Acquire) < 4
        && start_wait.elapsed() < std::time::Duration::from_secs(5)
    {
        std::thread::sleep(std::time::Duration::from_millis(1));
    }

    let mut max_seen_seq = 3u64;
    for _ in 0..40 {
        let delta = core.agent_stage_delta(host_id, agent_id, 0);
        max_seen_seq = max_seen_seq.max(delta.latest_seq);
        std::thread::yield_now();
    }
    stop.store(true, Ordering::Relaxed);
    writer.join().expect("writer join");
    core.replica_writer.flush_sync();
    let final_stage = core.agent_stage(host_id, agent_id);
    assert!(
        final_stage.latest_seq >= max_seen_seq && final_stage.latest_seq > 3,
        "streaming reader must make forward progress without livelock (max_seen={max_seen_seq}, final={})",
        final_stage.latest_seq
    );
}

#[test]
fn agent_stage_delta_emits_tail_segment_patch_and_reconstructs_full_segments() {
    let core = core_with_stage_turns(1);
    let host = "h_win";
    let agent = "ag_win";
    let now = Utc::now();

    // Build a multi-segment turn: initial assistant message -> completed tool call -> streaming assistant tail.
    let seed_events = [
        (
            3u64,
            TimelinePayload::ToolCall {
                call_id: "c_tail_1".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Generic {
                    tool_name: "read_file".into(),
                    arguments_json: "{\"path\":\"README.md\"}".into(),
                },
                background_task: None,
            },
        ),
        (
            4u64,
            TimelinePayload::AssistantMessage {
                item_id: "m_tail_2".into(),
                text: "Writing part 1".into(),
                streaming: true,
            },
        ),
    ];
    for (seq, payload) in seed_events {
        core.handle_inbound_wire(
            host,
            WireMessage::TimelineLive {
                event: Box::new(TimelineEvent {
                    seq,
                    epoch: 1,
                    agent_id: agent.into(),
                    turn_id: Some("t0".into()),
                    timestamp: now,
                    payload,
                }),
            },
        );
    }

    let d0 = core.agent_stage_delta(host, agent, 0);
    assert_eq!(d0.changed_turns.len(), 1);
    assert!(d0.tail_segment_patch.is_none());
    let base_turn = d0.changed_turns[0].clone();
    assert!(
        base_turn.live_segments.len() >= 3,
        "expected >= 3 live segments, got {}",
        base_turn.live_segments.len()
    );
    let base_turn_rev = base_turn.turn_revision;
    assert!(base_turn_rev > 0);

    // Stream a delta on the final assistant message `m_tail_2`.
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: agent.into(),
                turn_id: Some("t0".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m_tail_2".into(),
                    text: "Writing part 1 and part 2".into(),
                    streaming: true,
                },
            }),
        },
    );

    let patched = core.agent_stage_delta_by_request(&crate::contract::AgentStageDeltaRequest {
        host_id: host.into(),
        agent_id: agent.into(),
        since_revision: d0.revision,
        since_aux_revision: Some(d0.aux_revision),
        turn_limit: Some(24),
        since_window_start_turn_index: Some(d0.window_start_turn_index),
        known_tail_turn_key: Some(base_turn.key.clone()),
        known_tail_live_segment_count: Some(base_turn.live_segments.len() as u32),
        known_tail_display_segment_count: base_turn
            .display_segments
            .as_ref()
            .map(|segs| segs.len() as u32),
    });

    let patch = patched
        .tail_segment_patch
        .as_ref()
        .expect("expected tail_segment_patch when tail hints match");
    assert_eq!(patch.turn_key, base_turn.key);
    assert!(
        patch.keep_live_prefix >= 2,
        "settled prefix segments must be elided from FFI delta"
    );
    let delta_turn = &patched.changed_turns[0];
    assert!(
        delta_turn.turn_revision > base_turn_rev,
        "turn_revision must advance monotonically on tail mutation"
    );
    assert_eq!(
        (patch.keep_live_prefix as usize) + delta_turn.live_segments.len(),
        base_turn.live_segments.len(),
        "keep_live_prefix + suffix must reconstruct full live_segments count"
    );

    // Reconstruct full live_segments and compare against an unhinted full-turn delta.
    let mut reconstructed_live =
        base_turn.live_segments[..patch.keep_live_prefix as usize].to_vec();
    reconstructed_live.extend_from_slice(&delta_turn.live_segments);

    let unhinted = core.agent_stage_delta(host, agent, d0.revision);
    assert!(unhinted.tail_segment_patch.is_none());
    assert_eq!(reconstructed_live, unhinted.changed_turns[0].live_segments);

    // Mismatched known_tail_live_segment_count must safely fall back to full turn segments.
    let mismatched = core.agent_stage_delta_by_request(&crate::contract::AgentStageDeltaRequest {
        host_id: host.into(),
        agent_id: agent.into(),
        since_revision: d0.revision,
        since_aux_revision: Some(d0.aux_revision),
        turn_limit: Some(24),
        since_window_start_turn_index: Some(d0.window_start_turn_index),
        known_tail_turn_key: Some(base_turn.key.clone()),
        known_tail_live_segment_count: Some(999),
        known_tail_display_segment_count: None,
    });
    assert!(mismatched.tail_segment_patch.is_none());
    assert_eq!(
        mismatched.changed_turns[0].live_segments,
        unhinted.changed_turns[0].live_segments
    );

    // Evicting `stage_cache` (`on_memory_pressure`) and mutating the turn MUST assign a strictly
    // higher `turn_revision` (process-global monotonic counter), never colliding with pre-eviction `1`.
    let pre_evict_turn_rev = unhinted.changed_turns[0].turn_revision;
    core.on_memory_pressure(2);
    core.handle_inbound_wire(
        host,
        WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 6,
                epoch: 1,
                agent_id: agent.into(),
                turn_id: Some("t0".into()),
                timestamp: now,
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m_tail_2".into(),
                    text: "Writing part 1, part 2, and post-eviction part 3".into(),
                    streaming: false,
                },
            }),
        },
    );
    let post_evict = core.agent_stage_delta(host, agent, 0);
    assert!(
        post_evict.changed_turns[0].turn_revision > pre_evict_turn_rev,
        "rebuilt turn_revision ({}) after cache eviction must never collide with pre-eviction ({pre_evict_turn_rev})",
        post_evict.changed_turns[0].turn_revision
    );
}
