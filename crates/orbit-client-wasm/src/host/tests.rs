//! Tests for the per-host WASM replica.
use super::*;
use serde_json::json;

fn test_host() -> WasmHost {
    let mut detail = HostDetailView::default();
    detail.host.host_id = "host_1".into();
    detail.host.display_name = "dev".into();
    detail.host.hostname = "dev".into();
    WasmHost {
        detail,
        timelines: HashMap::new(),
        timeline_epochs: HashMap::new(),
        git_statuses: HashMap::new(),
        git_diffs: HashMap::new(),
        synced_composer_drafts: HashMap::new(),
        stage_cache: RefCell::new(HashMap::new()),
        projection_count: Cell::new(0),
    }
}

fn send(host: &mut WasmHost, value: serde_json::Value) -> Option<String> {
    let raw = serde_json::to_string(&value).expect("serialize wire json");
    host.receive_wire(&raw).expect("receive wire message")
}

#[test]
fn acp_catalog_broadcast_updates_only_its_host() {
    let mut host = test_host();
    let mut other = test_host();
    other.detail.host.host_id = "host_2".into();
    let mut snapshot = json!({
        "op": "acp_agents_snapshot",
        "request_id": "00000000-0000-0000-0000-000000000000",
        "agents": [{
            "spec": {"id": "hermes", "name": "Hermes", "command": "hermes", "args": ["acp"]},
            "installed": true,
            "available_models": [{"id": "openrouter:org/model:free", "label": "Model"}]
        }]
    });
    send(&mut host, snapshot.clone());
    send(&mut host, snapshot.clone());
    assert_eq!(
        host.detail.host.available_providers,
        [orbit_protocol::ProviderKind::Acp]
    );
    assert_eq!(
        host.detail.acp_agents[0].available_models[0].id,
        "openrouter:org/model:free"
    );
    assert!(other.detail.acp_agents.is_empty());
    snapshot["agents"] = json!([]);
    send(&mut host, snapshot);
    assert!(host.detail.acp_agents.is_empty());
    assert!(host.detail.host.available_providers.is_empty());
}

fn user_prompt_event(agent_id: &str, seq: u64, epoch: u32, text: &str) -> serde_json::Value {
    json!({
        "seq": seq,
        "epoch": epoch,
        "agent_id": agent_id,
        "timestamp": "2026-12-09T09:00:00Z",
        "payload": {
            "type": "user_prompt",
            "message_id": format!("msg_{seq}"),
            "text": text
        }
    })
}

#[test]
fn agent_deleted_cleans_all_per_agent_maps_and_pending_approval_count() {
    let mut host = test_host();

    send(
        &mut host,
        json!({
            "op": "pending_permissions_snapshot",
            "request_id": "00000000-0000-0000-0000-000000000001",
            "permissions": [
                {
                    "agent_id": "ag_del",
                    "agent_title": "To Delete",
                    "workspace_id": "ws_1",
                    "request_id": "perm_1",
                    "title": "Run shell",
                    "detail": { "kind": "shell", "command": "ls", "cwd": null, "exit_code": null, "output_preview": null },
                    "allowed_decisions": ["allow", "deny"],
                    "created_at": "2026-12-09T09:00:00Z"
                },
                {
                    "agent_id": "ag_keep",
                    "agent_title": "To Keep",
                    "workspace_id": "ws_1",
                    "request_id": "perm_2",
                    "title": "Run tests",
                    "detail": { "kind": "shell", "command": "cargo test", "cwd": null, "exit_code": null, "output_preview": null },
                    "allowed_decisions": ["allow", "deny"],
                    "created_at": "2026-12-09T09:00:00Z"
                }
            ]
        }),
    );
    send(
        &mut host,
        json!({
            "op": "goal_runs_snapshot",
            "request_id": "00000000-0000-0000-0000-000000000002",
            "goals": [
                {
                    "goal_id": "goal_del",
                    "agent_id": "ag_del",
                    "workspace_id": "ws_1",
                    "objective": "Ship",
                    "criteria": [],
                    "verify_command": null,
                    "max_iterations": 3,
                    "current_iteration": 0,
                    "max_duration_secs": 300,
                    "status": "running",
                    "last_verify_exit_code": null,
                    "last_verify_output": null,
                    "consecutive_identical_failures": 0,
                    "pause_reason": null,
                    "paused_by_user": false,
                    "active_duration_secs": 0,
                    "started_at_ms": 1,
                    "updated_at_ms": 1,
                    "finished_at_ms": null
                },
                {
                    "goal_id": "goal_keep",
                    "agent_id": "ag_keep",
                    "workspace_id": "ws_1",
                    "objective": "Verify",
                    "criteria": [],
                    "verify_command": null,
                    "max_iterations": 3,
                    "current_iteration": 0,
                    "max_duration_secs": 300,
                    "status": "running",
                    "last_verify_exit_code": null,
                    "last_verify_output": null,
                    "consecutive_identical_failures": 0,
                    "pause_reason": null,
                    "paused_by_user": false,
                    "active_duration_secs": 0,
                    "started_at_ms": 1,
                    "updated_at_ms": 1,
                    "finished_at_ms": null
                }
            ]
        }),
    );
    send(
        &mut host,
        json!({
            "op": "conversation_failover_updated",
            "state": {
                "agent_id": "ag_del",
                "provider": "claude_code",
                "status": "switching",
                "updated_at": "2026-12-09T09:00:00Z"
            }
        }),
    );
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000004",
            "agent_id": "ag_del",
            "events": [user_prompt_event("ag_del", 1, 0, "hello")],
            "has_more": false,
            "has_older_history": false
        }),
    );
    // Populate stage cache before deletion.
    let _ = host.compute_stage_delta("ag_del", 0.0, None);
    assert!(host.stage_cache.borrow().contains_key("ag_del"));
    assert_eq!(host.detail.host.pending_approval_count, 2);

    send(
        &mut host,
        json!({
            "op": "agent_deleted",
            "agent_id": "ag_del"
        }),
    );

    assert_eq!(host.detail.pending_permissions.len(), 1);
    assert_eq!(host.detail.pending_permissions[0].agent_id, "ag_keep");
    assert_eq!(host.detail.host.pending_approval_count, 1);
    assert_eq!(host.detail.goal_runs.len(), 1);
    assert_eq!(host.detail.goal_runs[0].agent_id, "ag_keep");
    assert!(host.detail.active_failovers.is_empty());
    assert!(!host.timelines.contains_key("ag_del"));
    assert!(!host.stage_cache.borrow().contains_key("ag_del"));
}

#[test]
fn timeline_catchup_transitions_older_accurately() {
    let mut host = test_host();

    // Tail catchup sets `older = true`.
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000010",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 10, 0, "tail")],
            "has_more": false,
            "has_older_history": true
        }),
    );
    assert_eq!(host.oldest("ag_1"), 10.0);

    // Pure forward incremental catchup (newer seq > 10) preserves `older = true`.
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000011",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 11, 0, "incremental")],
            "has_more": false,
            "has_older_history": false
        }),
    );
    assert_eq!(host.oldest("ag_1"), 10.0);

    // Full / prepend catchup covering <= earliest loaded seq transitions `older` back to false.
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000012",
            "agent_id": "ag_1",
            "events": [
                user_prompt_event("ag_1", 1, 0, "first"),
                user_prompt_event("ag_1", 10, 0, "tail")
            ],
            "has_more": false,
            "has_older_history": false
        }),
    );
    assert_eq!(host.oldest("ag_1"), 0.0);

    // Re-latch `older = true`, then verify epoch bump with `has_older_history = false` clears it.
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000013",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 20, 0, "tail2")],
            "has_more": false,
            "has_older_history": true
        }),
    );
    assert!(host.oldest("ag_1") > 0.0);
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000014",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 5, 1, "new epoch")],
            "has_more": false,
            "has_older_history": false
        }),
    );
    assert_eq!(host.oldest("ag_1"), 0.0);
}

#[test]
fn snapshot_after_missed_rewind_drops_pre_rewind_turns_even_if_newer_events_exist() {
    let mut host = test_host();
    let snapshot = |timeline_epoch, latest_seq| {
        json!({
            "op": "agents_snapshot",
            "request_id": "00000000-0000-0000-0000-000000000010",
            "agents": [{
                "agent_id": "ag_1", "workspace_id": "ws_1", "cwd": "/tmp/demo",
                "title": "Demo", "provider": "codex", "mode": "default",
                "status": { "state": "idle" }, "latest_seq": latest_seq,
                "timeline_epoch": timeline_epoch,
                "created_at": "2026-12-09T09:00:00Z", "updated_at": "2026-12-09T09:00:00Z"
            }]
        })
    };
    send(&mut host, snapshot(1, 10));
    send(
        &mut host,
        json!({
            "op": "timeline_live", "event": user_prompt_event("ag_1", 10, 0, "old")
        }),
    );
    send(&mut host, snapshot(1, 10));
    assert_eq!(host.cursor("ag_1"), 10.0);
    host.ensure_cached_stage("ag_1");
    send(&mut host, snapshot(2, 12));
    assert_eq!(host.cursor("ag_1"), 0.0);
    assert!(host.event_list("ag_1").is_empty());
    assert!(!host.stage_cache.borrow().contains_key("ag_1"));
}

#[test]
fn stale_timeline_messages_leave_current_epoch_and_stage_unchanged() {
    let mut host = test_host();
    send(
        &mut host,
        json!({
            "op": "agent_updated",
            "agent": {
                "agent_id": "ag_1", "workspace_id": "ws_1", "cwd": "/tmp/demo",
                "title": "Demo", "provider": "codex", "mode": "default",
                "status": { "state": "idle" }, "latest_seq": 10, "timeline_epoch": 1,
                "created_at": "2026-12-09T09:00:00Z", "updated_at": "2026-12-09T09:00:00Z"
            }
        }),
    );
    let catchup = |epoch, text| {
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000010",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 10, epoch, text)],
            "outline_prompts": [{"seq": 10, "preview": text}],
            "has_more": false,
            "has_older_history": true
        })
    };
    send(&mut host, catchup(1, "current branch"));
    let revision = host.detail.revision;
    let stage = host.compute_stage_delta("ag_1", 0.0, None);
    assert!(stage.has_older_history);

    let stale_live = json!({
        "op": "timeline_live",
        "event": {
            "seq": 11,
            "epoch": 0,
            "agent_id": "ag_1",
            "timestamp": "2026-12-09T09:00:00Z",
            "payload": {
                "type": "status_changed",
                "status": { "state": "running", "turn_id": "old_turn" }
            }
        }
    });
    let live_change = send(&mut host, stale_live);

    let catchup_change = send(&mut host, catchup(0, "discarded branch"));

    let history_page = |epoch| {
        json!({
            "op": "timeline_history_page",
            "request_id": "00000000-0000-0000-0000-000000000011",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 1, epoch, "first prompt")],
            "has_more_older": false
        })
    };
    let history_change = send(&mut host, history_page(0));
    assert_eq!(
        (
            &host.detail.agents[0].status,
            host.timelines["ag_1"].outline[0].preview.as_str(),
            host.oldest("ag_1"),
        ),
        (&AgentStatus::Idle, "current branch", 10.0)
    );
    assert_eq!(
        (live_change, catchup_change, history_change),
        (None, None, None)
    );
    assert_eq!(host.cursor("ag_1"), 10.0);
    assert_eq!(host.detail.revision, revision);
    assert_eq!(host.projection_count.get(), 1);

    assert_eq!(send(&mut host, history_page(1)).as_deref(), Some("ag_1"));
    assert_eq!(host.oldest("ag_1"), 0.0);
    assert_eq!(host.event_list("ag_1").len(), 2);
}

#[test]
fn stage_delta_fast_path_skips_reprojection_when_revision_unchanged() {
    let mut host = test_host();
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000020",
            "agent_id": "ag_1",
            "events": [user_prompt_event("ag_1", 1, 0, "First prompt")],
            "has_more": false,
            "has_older_history": false
        }),
    );
    let rev1 = host.detail.revision;
    assert_eq!(host.projection_count.get(), 0);

    // Initial pull projects once and caches.
    let initial = host.compute_stage_delta("ag_1", 0.0, None);
    assert_eq!(host.projection_count.get(), 1);
    assert!(initial.reset);
    assert!(!initial.aux_unchanged);
    assert_eq!(initial.total_turn_count, 1);
    assert_eq!(initial.changed_turns.len(), 1);

    // Repeated pulls at the same revision hit the fast path with zero reprojection.
    let noop = host.compute_stage_delta("ag_1", rev1 as f64, None);
    assert_eq!(host.projection_count.get(), 1);
    assert!(!noop.reset);
    assert!(noop.aux_unchanged);
    assert!(noop.changed_turns.is_empty());
    assert_eq!(noop.total_turn_count, 1);
    assert_eq!(noop.replace_from_turn_index, 1);
    assert_eq!(noop.window_start_turn_index, 1);

    // Even an explicit full pull at the same revision reuses the cached projection.
    let cached_reset = host.compute_stage_delta("ag_1", 0.0, None);
    assert_eq!(host.projection_count.get(), 1);
    assert_eq!(cached_reset.changed_turns.len(), 1);

    // Advancing revision invalidates cache and recomputes once.
    send(
        &mut host,
        json!({
            "op": "timeline_live",
            "event": user_prompt_event("ag_1", 2, 0, "Second prompt")
        }),
    );
    let rev2 = host.detail.revision;
    assert!(rev2 > rev1);
    let updated = host.compute_stage_delta("ag_1", rev1 as f64, None);
    assert_eq!(host.projection_count.get(), 2);
    assert!(updated.reset);
    assert!(!updated.aux_unchanged);
    assert_eq!(updated.total_turn_count, 2);

    let noop2 = host.compute_stage_delta("ag_1", rev2 as f64, None);
    assert_eq!(host.projection_count.get(), 2);
    assert!(!noop2.reset);
    assert!(noop2.aux_unchanged);
    assert!(noop2.changed_turns.is_empty());
    assert_eq!(noop2.total_turn_count, 2);
}

#[test]
fn wasm_stage_hides_peer_messages_on_primary_conversation_and_prunes_stale_outline() {
    let mut host = test_host();
    send(
        &mut host,
        json!({
            "op": "timeline_catchup",
            "request_id": "00000000-0000-0000-0000-000000000021",
            "agent_id": "ag_main",
            "events": [
                user_prompt_event("ag_main", 1, 0, "Build Foundry V3"),
                {
                    "seq": 2,
                    "epoch": 0,
                    "agent_id": "ag_main",
                    "timestamp": "2026-12-09T09:00:02Z",
                    "payload": {
                        "type": "agent_message",
                        "message_id": "pm_1",
                        "kind": "direct_message",
                        "source_agent_id": "ag_backend",
                        "source_title": "@p2-backend",
                        "event": "peer_message",
                        "text": "PlatformBridge.V3Repo aligned"
                    }
                }
            ],
            "has_more": false,
            "has_older_history": false,
            "outline_prompts": [
                { "seq": 1, "preview": "Build Foundry V3" },
                { "seq": 2, "preview": "PlatformBridge.V3Repo aligned" }
            ]
        }),
    );

    let stage = host.project_stage("ag_main");
    assert_eq!(stage.turns.len(), 1);
    let display = stage.turns[0]
        .display_segments
        .as_deref()
        .expect("display_segments strips hidden peer_message");
    assert!(display.is_empty());
    assert_eq!(
        stage
            .insights
            .outline_prompts
            .iter()
            .map(|p| p.seq)
            .collect::<Vec<_>>(),
        vec![1]
    );
}
