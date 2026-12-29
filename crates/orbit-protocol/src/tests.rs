use std::collections::{BTreeMap, HashMap};

use chrono::Utc;
use uuid::Uuid;

use super::*;

#[test]
fn project_memory_config_defaults_allow_offline_and_open_ai_compatible()
-> Result<(), serde_json::Error> {
    let offline: MemoryEmbeddingConfig = serde_json::from_str("{}")?;
    assert_eq!(offline.provider, MemoryEmbeddingProvider::BuiltinHash);
    assert_eq!(offline.auto_inject_budget_tokens, 1200);
    let dense: MemoryEmbeddingConfig = serde_json::from_value(serde_json::json!({
        "provider":"open_ai_compatible","endpoint_url":"http://localhost:11434/v1/embeddings","model":"local"
    }))?;
    assert_eq!(dense.provider, MemoryEmbeddingProvider::OpenAiCompatible);
    assert_eq!(dense.auto_inject_budget_tokens, 1200);
    Ok(())
}

#[test]
fn legacy_hello_defaults_to_zstd_and_browser_wire_has_a_distinct_tag() -> Result<(), ProtocolError>
{
    let hello: WireMessage = serde_json::from_str(
        r#"{"op":"hello","client_id":"old","client_name":"old","protocol_version":3}"#,
    )?;
    assert!(matches!(
        hello,
        WireMessage::Hello {
            supports_zstd: true,
            ..
        }
    ));
    let bytes = WireMessage::Ping { ts_ms: 7 }.encode_e2ee(false)?;
    assert_eq!(bytes[0], E2EE_FRAME_WIRE_JSON);
    assert!(matches!(
        WireMessage::decode_e2ee(&bytes)?,
        WireMessage::Ping { ts_ms: 7 }
    ));
    assert!(WireMessage::decode_e2ee(&[E2EE_FRAME_TERMINAL, 0]).is_err());
    assert!(WireMessage::decode_e2ee(&[]).is_err());
    assert!(WireMessage::decode_e2ee(&[E2EE_FRAME_WIRE_JSON, 0xff]).is_err());
    Ok(())
}

#[test]
fn wire_message_non_generic_json_codecs_match_serde_json_byte_for_byte()
-> Result<(), serde_json::Error> {
    let msg = WireMessage::Hello {
        client_id: "cli_1".into(),
        client_name: "Orbit CLI".into(),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: Some("fleet_abc".into()),
        mesh_hosts: Some(vec!["host_1".into()]),
    };
    let via_helper_vec = msg.to_json_vec()?;
    let via_helper_str = msg.to_json_string()?;
    assert_eq!(via_helper_vec, serde_json::to_vec(&msg)?);
    assert_eq!(via_helper_str, serde_json::to_string(&msg)?);

    let decoded_slice = WireMessage::from_json_slice(&via_helper_vec)?;
    let decoded_str = WireMessage::from_json_str(&via_helper_str)?;
    assert_eq!(decoded_slice.to_json_string()?, via_helper_str);
    assert_eq!(decoded_str.to_json_string()?, via_helper_str);
    Ok(())
}

#[test]
fn fim_default_wire_is_opt_in_and_accepts_uncorrelated_clients() -> Result<(), serde_json::Error> {
    let msg = serde_json::from_str::<WireMessage>(r#"{"op":"get_fim_config"}"#)?;
    assert_eq!(
        serde_json::to_value(msg)?,
        serde_json::json!({"op":"get_fim_config"})
    );
    let msg = serde_json::from_str::<WireMessage>(r#"{"op":"update_fim_config","config":{}}"#)?;
    let WireMessage::UpdateFimConfig { request_id, config } = msg else {
        panic!("Unexpected config message");
    };
    assert!(request_id.is_nil());
    assert_eq!(config, FimConfig::default());
    assert_eq!(
        (
            config.mode,
            config.max_tokens,
            config.timeout_ms,
            config.allow_fast_cli_fallback
        ),
        (FimMode::Off, 128, 1800, false)
    );
    Ok(())
}
#[test]
fn timeline_catchup_accepts_legacy_and_omits_empty_outlines() {
    let legacy = serde_json::json!({
        "op": "timeline_catchup", "request_id": Uuid::nil(),
        "agent_id": "agent", "events": [], "has_more": false
    });
    let wire: WireMessage = serde_json::from_value(legacy.clone()).expect("legacy catchup");
    assert!(
        matches!(&wire, WireMessage::TimelineCatchup { outline_prompts, .. } if outline_prompts.is_empty())
    );
    assert!(
        serde_json::to_value(wire)
            .expect("wire JSON")
            .get("outline_prompts")
            .is_none()
    );

    let mut modern = legacy;
    modern["outline_prompts"] = serde_json::json!([{ "seq": 7, "preview": "before the tail" }]);
    let wire: WireMessage = serde_json::from_value(modern.clone()).expect("modern catchup");
    assert_eq!(
        serde_json::to_value(wire).expect("wire JSON")["outline_prompts"],
        modern["outline_prompts"]
    );
}

#[test]
fn outline_previews_unwrap_wire_sections_and_bound_unicode() {
    let body = "界🙂".repeat(100);
    let raw = format!(
        "<orbit-context>hidden</orbit-context><orbit-workspace id=\"w\">hidden</orbit-workspace>\n<WORKFLOW_INSTRUCTION command=\"/plan\">hidden</WORKFLOW_INSTRUCTION><ATTACHED_CONTEXT>hidden</ATTACHED_CONTEXT>\n<USER_REQUEST>  first\n\t{body}  </USER_REQUEST>"
    );
    let prompt = TimelineOutlinePrompt::from_user_prompt(7, &raw, &[]).expect("anchor");
    assert_eq!(prompt.preview, format!("first {}", "界🙂".repeat(52)));
    let badge = PromptBadge {
        kind: "file".into(),
        label: "file name".into(),
        path: None,
    };
    assert_eq!(
        TimelineOutlinePrompt::from_user_prompt(9, "", &[badge])
            .expect("badge")
            .preview,
        "file name"
    );
    for command in [
        "/COMPACT",
        "<orbit-workspace>hidden</orbit-workspace> /compact",
        "<WORKFLOW_INSTRUCTION command=\"/compact\">hidden</WORKFLOW_INSTRUCTION>",
    ] {
        assert!(TimelineOutlinePrompt::from_user_prompt(1, command, &[]).is_none());
    }
    let literal = "/compaction and <orbit-context>literal</orbit-context>";
    assert_eq!(
        TimelineOutlinePrompt::from_user_prompt(1, literal, &[])
            .expect("literal")
            .preview,
        literal
    );

    let wrapped = "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_router\">\n&lt;orbit-fleet-delta rev=&quot;2&quot;&gt;\n- w1\n&lt;/orbit-fleet-delta&gt;\n\nFix &lt;Badge&gt; &amp; tests\n</orbit-system>";
    assert_eq!(
        clean_agent_message_display_body(wrapped).as_deref(),
        Some("Fix <Badge> & tests")
    );
    assert_eq!(
        TimelineOutlinePrompt::from_agent_message(
            12,
            AgentMessageKind::DirectMessage,
            wrapped,
            false,
        )
        .expect("agent message outline")
        .preview,
        "Fix <Badge> & tests"
    );
    for noise in [
        "<orbit-fleet-state rev=\"1\">\n- w1\n</orbit-fleet-state>",
        "<orbit-fleet-delta rev=\"2\">\n- w1\n</orbit-fleet-delta>",
        "<orbit-system version=\"1\" kind=\"agent-notification\" event=\"finished\">\nDone\n</orbit-system>",
        "<orbit-system version=\"1\" kind=\"heartbeat\">\nPing\n</orbit-system>",
    ] {
        assert!(
            clean_agent_message_display_body(noise).is_none(),
            "expected None for protocol noise: {noise}"
        );
        assert!(
            TimelineOutlinePrompt::from_agent_message(
                13,
                AgentMessageKind::DirectMessage,
                noise,
                false,
            )
            .is_none()
        );
    }
    assert!(
        TimelineOutlinePrompt::from_agent_message(
            14,
            AgentMessageKind::FinishNotification,
            "Finished",
            false,
        )
        .is_none()
    );
}

#[test]
fn session_aware_direct_agent_message_visibility_and_outline_rules() {
    // Primary conversation hides peer_message (explicit or envelope) and non-router follow-ups.
    assert!(!should_show_direct_agent_message_in_session(
        AgentMessageSessionKind::PrimaryConversation,
        Some("peer_message"),
        Some("ag_backend"),
        Some("@p2-backend"),
        false,
    ));
    assert!(!should_show_direct_agent_message_in_session(
        AgentMessageSessionKind::PrimaryConversation,
        None,
        Some("ag_worker"),
        Some("@p2-worker"),
        false,
    ));
    assert!(
        TimelineOutlinePrompt::from_agent_message_in_session(
            20,
            AgentMessageKind::DirectMessage,
            "后端对齐：PlatformBridge.V3Repo",
            Some("peer_message"),
            Some("ag_backend"),
            Some("@p2-backend"),
            false,
            AgentMessageSessionKind::PrimaryConversation,
            false,
        )
        .is_none()
    );
    assert!(
        TimelineOutlinePrompt::from_agent_message_in_session(
            21,
            AgentMessageKind::DirectMessage,
            "<orbit-system version=\"1\" kind=\"agent-message\" source-agent-id=\"ag_be\" source-agent-title=\"@p2-backend\" event=\"peer_message\">\nSchema aligned\n</orbit-system>",
            None,
            None,
            None,
            false,
            AgentMessageSessionKind::PrimaryConversation,
            false,
        )
        .is_none()
    );

    // Primary conversation preserves initial_prompt, workspace_broadcast, external triggers,
    // and Personal Router follow-up dispatches.
    for (event, src_id, src_title, src_router) in [
        (
            Some("initial_prompt"),
            Some("ag_router"),
            Some("Personal Router"),
            true,
        ),
        (
            Some("workspace_broadcast"),
            Some("ag_lead"),
            Some("Workspace @all"),
            false,
        ),
        (Some("push"), None, Some("GitHub Trigger: CI"), false),
        (None, Some("ag_router"), Some("Personal Agent"), false),
        (None, Some("ag_router_custom"), Some("Chief of Staff"), true),
    ] {
        assert!(
            should_show_direct_agent_message_in_session(
                AgentMessageSessionKind::PrimaryConversation,
                event,
                src_id,
                src_title,
                src_router,
            ),
            "expected primary conversation to show ({event:?}, {src_id:?}, {src_title:?}, {src_router})"
        );
        assert!(
            TimelineOutlinePrompt::from_agent_message_in_session(
                22,
                AgentMessageKind::DirectMessage,
                "Dispatch directive",
                event,
                src_id,
                src_title,
                false,
                AgentMessageSessionKind::PrimaryConversation,
                src_router,
            )
            .is_some()
        );
    }

    // Delegated child/subagent sessions keep initial_prompt, send_agent_prompt, and peer_message visible.
    for event in [Some("initial_prompt"), None, Some("peer_message")] {
        assert!(should_show_direct_agent_message_in_session(
            AgentMessageSessionKind::DelegatedSession,
            event,
            Some("ag_peer"),
            Some("@p2-worker"),
            false,
        ));
        assert!(
            TimelineOutlinePrompt::from_agent_message_in_session(
                23,
                AgentMessageKind::DirectMessage,
                "Worker prompt",
                event,
                Some("ag_peer"),
                Some("@p2-worker"),
                false,
                AgentMessageSessionKind::DelegatedSession,
                false,
            )
            .is_some()
        );
    }
}

#[test]
fn zstd_wire_roundtrip() {
    let msg = WireMessage::CreateAgent(Box::new(CreateAgentRequest {
        request_id: Uuid::new_v4(),
        cwd: "/workspace/orbit".into(),
        extra_dirs: vec!["/workspace/shared".into()],
        title: Some("Build Orbit".into()),
        provider: ProviderKind::Antigravity,
        model: Some("gemini-pro".into()),
        effort: Some(ReasoningEffort::High),
        mode: SessionMode::AcceptEdits,
        initial_prompt: "Build the Rust agent orchestrator!".repeat(20),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree: false,
        workspace_id: None,
        parent_agent_id: None,
        parent_host_id: None,
        parent_title: None,
        profile_id: None,
        background: false,
        auto_archive: false,
        notify_on_finish: None,
        idempotency_key: None,
        base_ref: None,
        worktree_mode: WorktreeCreateMode::BranchOff,
        branch: None,
        handle: Some("lead".into()),
        auto_cluster: None,
        fast_mode: Some(true),
        acp_agent_id: None,
        labels: HashMap::new(),
        mesh_scope: None,
        max_duration_secs: None,
        command_invocation: None,
    }));
    let raw_json = serde_json::to_vec(&msg).expect("serialize");
    let compressed = msg.encode_zstd(3).expect("compress");
    assert!(compressed.len() < raw_json.len());
    let decoded = WireMessage::decode_zstd(&compressed).expect("decompress");
    match decoded {
        WireMessage::CreateAgent(req) => {
            assert_eq!(req.provider, ProviderKind::Antigravity);
            assert_eq!(req.fast_mode, Some(true));
        }
        _ => panic!("unexpected variant"),
    }
}

#[test]
fn backward_compatible_v2_deserialization() {
    let legacy_create = serde_json::json!({
        "op": "create_agent",
        "request_id": Uuid::new_v4(),
        "cwd": "/tmp/demo",
        "title": null,
        "provider": "claude_code",
        "model": null,
        "mode": "accept_edits",
        "initial_prompt": "hello"
    });
    let msg: WireMessage =
        serde_json::from_value(legacy_create).expect("deserialize legacy v2 CreateAgent");
    match msg {
        WireMessage::CreateAgent(req) => {
            assert!(req.workspace_id.is_none());
            assert!(req.parent_agent_id.is_none());
            assert!(!req.background);
            assert!(!req.auto_archive);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let legacy_send = serde_json::json!({
        "op": "send_prompt",
        "request_id": Uuid::new_v4(),
        "agent_id": "ag_1",
        "prompt": "follow up"
    });
    let msg2: WireMessage =
        serde_json::from_value(legacy_send).expect("deserialize legacy v2 SendPrompt");
    match msg2 {
        WireMessage::SendPrompt(req) => {
            assert_eq!(req.active_turn_behavior, ActiveTurnBehavior::Steer);
            assert!(req.message_id.is_none());
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let legacy_agent = serde_json::json!({
        "agent_id": "ag_legacy",
        "workspace_id": "ws_1",
        "cwd": "/tmp/demo",
        "title": "Legacy",
        "provider": "codex",
        "model": null,
        "mode": "default",
        "status": { "state": "idle" },
        "parent_agent_id": null,
        "latest_seq": 10,
        "created_at": Utc::now(),
        "updated_at": Utc::now()
    });
    let ag: AgentSummary =
        serde_json::from_value(legacy_agent).expect("deserialize legacy v2 AgentSummary");
    assert!(ag.archived_at.is_none());
    assert_eq!(ag.attention, AttentionState::None);
    assert!(ag.labels.is_empty());

    let cfg = OrchestrationConfig::default();
    assert!(cfg.mcp_inject_enabled);
    assert!(cfg.idle_cleanup_enabled);
    assert!(cfg.keep_awake_while_running);
    assert_eq!(cfg.idle_timeout_secs, 3600);

    let legacy_cfg: OrchestrationConfig =
        serde_json::from_str("{}").expect("deserialize legacy empty OrchestrationConfig");
    assert!(legacy_cfg.keep_awake_while_running);
}

#[test]
fn binary_terminal_frame_roundtrip() {
    let frame = TerminalBinaryFrame::Resize {
        slot: 2,
        cols: 120,
        rows: 40,
    };
    let encoded = frame.encode();
    let decoded = TerminalBinaryFrame::decode(&encoded).expect("decode");
    assert_eq!(frame, decoded);
}

#[test]
fn attachment_chunk_and_staged_zstd_roundtrip() {
    let req_id = Uuid::new_v4();
    let chunk = WireMessage::StageAttachmentChunk {
        request_id: req_id,
        upload_id: "up_123".into(),
        filename: "shot.png".into(),
        chunk_index: 0,
        total_chunks: 2,
        data_b64: "iVBORw0KGgo=".into(),
    };
    let z = chunk.encode_zstd(3).expect("compress chunk");
    let dec = WireMessage::decode_zstd(&z).expect("decode chunk");
    match dec {
        WireMessage::StageAttachmentChunk {
            request_id,
            upload_id,
            filename,
            chunk_index,
            total_chunks,
            data_b64,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(upload_id, "up_123");
            assert_eq!(filename, "shot.png");
            assert_eq!(chunk_index, 0);
            assert_eq!(total_chunks, 2);
            assert_eq!(data_b64, "iVBORw0KGgo=");
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let staged = WireMessage::AttachmentStaged {
        request_id: req_id,
        upload_id: "up_123".into(),
        chunk_index: 1,
        completed: true,
        path: Some("/home/user/.orbit/attachments/123_shot.png".into()),
        filename: Some("shot.png".into()),
        size_bytes: Some(2048),
    };
    let z2 = staged.encode_zstd(3).expect("compress staged");
    let dec2 = WireMessage::decode_zstd(&z2).expect("decode staged");
    match dec2 {
        WireMessage::AttachmentStaged {
            completed,
            path,
            size_bytes,
            ..
        } => {
            assert!(completed);
            assert_eq!(
                path.as_deref(),
                Some("/home/user/.orbit/attachments/123_shot.png")
            );
            assert_eq!(size_bytes, Some(2048));
        }
        other => panic!("unexpected variant: {other:?}"),
    }
}

#[test]
fn workspace_file_and_side_question_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let read_req = WireMessage::ReadWorkspaceFile {
        request_id: req_id,
        cwd: "/workspace/orbit".into(),
        path: "README.md".into(),
        max_bytes: Some(1_048_576),
        offset_bytes: Some(4096),
        expected_etag: Some("etag-abc".into()),
    };
    let encoded = read_req.encode_zstd(3).expect("encode read request");
    match WireMessage::decode_zstd(&encoded).expect("decode read request") {
        WireMessage::ReadWorkspaceFile {
            request_id,
            cwd,
            path,
            max_bytes,
            offset_bytes,
            expected_etag,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(cwd, "/workspace/orbit");
            assert_eq!(path, "README.md");
            assert_eq!(max_bytes, Some(1_048_576));
            assert_eq!(offset_bytes, Some(4096));
            assert_eq!(expected_etag.as_deref(), Some("etag-abc"));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Backward-compat: legacy UpdateWorkspaceBoard / WorkspaceBoardSnapshot / CreateTerminal without new fields
    let legacy_board_update: WireMessage = serde_json::from_value(serde_json::json!({
        "op": "update_workspace_board",
        "request_id": req_id,
        "workspace_id": "ws-1",
        "content": "hello"
    }))
    .expect("decode legacy update_workspace_board");
    assert!(matches!(
        legacy_board_update,
        WireMessage::UpdateWorkspaceBoard {
            expected_revision: None,
            ..
        }
    ));
    let cas_zero_update = WireMessage::UpdateWorkspaceBoard {
        request_id: req_id,
        workspace_id: "ws-1".into(),
        content: "first".into(),
        section: None,
        updated_by: Some("user".into()),
        expected_revision: Some(0),
    };
    let cas_zero_encoded = cas_zero_update.encode_zstd(3).expect("encode cas rev 0");
    assert!(matches!(
        WireMessage::decode_zstd(&cas_zero_encoded).expect("decode cas rev 0"),
        WireMessage::UpdateWorkspaceBoard {
            expected_revision: Some(0),
            ..
        }
    ));
    let legacy_create_term: WireMessage = serde_json::from_value(serde_json::json!({
        "op": "create_terminal",
        "request_id": req_id,
        "cwd": "/tmp",
        "title": null,
        "cols": 80,
        "rows": 24
    }))
    .expect("decode legacy create_terminal");
    assert!(matches!(
        legacy_create_term,
        WireMessage::CreateTerminal { slot: None, .. }
    ));

    let side_req = WireMessage::AskSideQuestion(Box::new(AskSideQuestionRequest {
        request_id: req_id,
        agent_id: Some("ag_1".into()),
        cwd: "/workspace/orbit".into(),
        provider: ProviderKind::ClaudeCode,
        acp_agent_id: None,
        model: Some("sonnet".into()),
        effort: None,
        fast_mode: None,
        question: "Why did we use RwLock here?".into(),
        context_summary: "Active turn editing orbit-client-core.".into(),
        attachments: Vec::new(),
        quotes: Vec::new(),
        force_fresh_fork: false,
        entry_id: Some("sqe_1".into()),
        thread_key: Some("sq_1".into()),
        rich_events: true,
    }));
    let encoded2 = side_req.encode_zstd(3).expect("encode side question");
    match WireMessage::decode_zstd(&encoded2).expect("decode side question") {
        WireMessage::AskSideQuestion(req) => {
            assert_eq!(req.request_id, req_id);
            assert_eq!(req.provider, ProviderKind::ClaudeCode);
            assert_eq!(req.question, "Why did we use RwLock here?");
            assert_eq!(req.thread_key.as_deref(), Some("sq_1"));
            assert!(req.rich_events);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Legacy AskSideQuestion JSON without new optional fields must decode cleanly.
    let legacy_side_req: WireMessage = serde_json::from_value(serde_json::json!({
        "op": "ask_side_question",
        "request_id": req_id,
        "cwd": "/workspace/orbit",
        "provider": "claude_code",
        "question": "Legacy question"
    }))
    .expect("decode legacy ask_side_question");
    assert!(matches!(
        legacy_side_req,
        WireMessage::AskSideQuestion(ref req)
            if !req.rich_events && !req.force_fresh_fork && req.thread_key.is_none()
    ));

    let side_ev = WireMessage::SideQuestionEvent {
        request_id: req_id,
        scope_key: "agent:ag_1".into(),
        side_thread_id: "sqt_1".into(),
        entry_id: "sqe_1".into(),
        event: Box::new(SideQuestionEventPayload::WriteBlocked {
            notice: SideQuestionWriteBlockNotice {
                tool_name: "Edit".into(),
                reason: "Read-only /btw session".into(),
            },
        }),
    };
    let encoded_ev = side_ev.encode_zstd(3).expect("encode side event");
    assert!(matches!(
        WireMessage::decode_zstd(&encoded_ev).expect("decode side event"),
        WireMessage::SideQuestionEvent { ref event, .. }
            if matches!(event.as_ref(), SideQuestionEventPayload::WriteBlocked { .. })
    ));
}

#[test]
fn workspace_symbols_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let search_req = WireMessage::SearchWorkspaceSymbols {
        request_id: req_id,
        cwd: "/workspace/orbit".into(),
        query: "searchSym".into(),
        limit: 25,
    };
    let encoded = search_req.encode_zstd(3).expect("encode symbol search");
    match WireMessage::decode_zstd(&encoded).expect("decode symbol search") {
        WireMessage::SearchWorkspaceSymbols {
            request_id,
            cwd,
            query,
            limit,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(cwd, "/workspace/orbit");
            assert_eq!(query, "searchSym");
            assert_eq!(limit, 25);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Backward-compatible default limit when omitted
    let minimal_req = serde_json::json!({
        "op": "search_workspace_symbols",
        "request_id": req_id,
        "cwd": "/workspace/orbit",
        "query": "Foo"
    });
    match serde_json::from_value::<WireMessage>(minimal_req).expect("decode default limit") {
        WireMessage::SearchWorkspaceSymbols { limit, .. } => assert_eq!(limit, 30),
        other => panic!("unexpected variant: {other:?}"),
    }

    let resp = WireMessage::WorkspaceSymbolsResponse {
        request_id: req_id,
        cwd: "/workspace/orbit".into(),
        symbols: vec![WorkspaceSymbolEntry {
            name: "search_workspace_symbols".into(),
            kind: "fn".into(),
            path: "crates/orbit-daemon/src/symbols.rs".into(),
            start_line: 42,
            end_line: 78,
            signature: Some("pub async fn search_workspace_symbols(...)".into()),
            container: Some("WorkspaceSymbolIndex".into()),
            language: "rust".into(),
        }],
        truncated: true,
    };
    let z_resp = resp.encode_zstd(3).expect("encode symbol response");
    match WireMessage::decode_zstd(&z_resp).expect("decode symbol response") {
        WireMessage::WorkspaceSymbolsResponse {
            request_id,
            cwd,
            symbols,
            truncated,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(cwd, "/workspace/orbit");
            assert!(truncated);
            assert_eq!(symbols.len(), 1);
            assert_eq!(symbols[0].name, "search_workspace_symbols");
            assert_eq!(
                symbols[0].container.as_deref(),
                Some("WorkspaceSymbolIndex")
            );
            assert_eq!(symbols[0].start_line, 42);
            assert_eq!(symbols[0].end_line, 78);
        }
        other => panic!("unexpected variant: {other:?}"),
    }
}

#[test]
fn search_messages_rpc_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let scoped_req = WireMessage::SearchMessages {
        request_id: req_id,
        query: "数据库连接 timeout".into(),
        agent_id: Some("ag_42".into()),
        limit: Some(50),
    };
    let encoded = scoped_req.encode_zstd(3).expect("encode search messages");
    match WireMessage::decode_zstd(&encoded).expect("decode search messages") {
        WireMessage::SearchMessages {
            request_id,
            query,
            agent_id,
            limit,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(query, "数据库连接 timeout");
            assert_eq!(agent_id.as_deref(), Some("ag_42"));
            assert_eq!(limit, Some(50));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Minimal request omitting optional agent_id / limit
    let minimal_req = serde_json::json!({
        "op": "search_messages",
        "request_id": req_id,
        "query": "rust fts5"
    });
    match serde_json::from_value::<WireMessage>(minimal_req).expect("decode minimal search") {
        WireMessage::SearchMessages {
            agent_id, limit, ..
        } => {
            assert_eq!(agent_id, None);
            assert_eq!(limit, None);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let resp = WireMessage::SearchMessagesResult {
        request_id: req_id,
        hits: vec![RemoteMessageSearchHit {
            agent_id: "ag_42".into(),
            seq: 17,
            turn_id: Some("turn_3".into()),
            role: "assistant".into(),
            snippet: "Fixed <mark>数据库连接</mark> <mark>timeout</mark>".into(),
            timestamp: Some("2026-11-24T12:00:00Z".into()),
            bm25_score: -4.25,
            agent_title: "DB Pool Hardening".into(),
            cwd: "/workspace/orbit".into(),
        }],
    };
    let z_resp = resp.encode_zstd(3).expect("encode search result");
    match WireMessage::decode_zstd(&z_resp).expect("decode search result") {
        WireMessage::SearchMessagesResult { request_id, hits } => {
            assert_eq!(request_id, req_id);
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].agent_id, "ag_42");
            assert_eq!(hits[0].seq, 17);
            assert_eq!(hits[0].turn_id.as_deref(), Some("turn_3"));
            assert_eq!(hits[0].role, "assistant");
            assert!((hits[0].bm25_score - (-4.25)).abs() < 1e-6);
            assert_eq!(hits[0].agent_title, "DB Pool Hardening");
            assert_eq!(hits[0].cwd, "/workspace/orbit");
        }
        other => panic!("unexpected variant: {other:?}"),
    }
}

#[test]
fn workspace_file_mutations_and_legacy_content_compat_roundtrip() {
    let req_id = Uuid::new_v4();

    // 1. Legacy WorkspaceFileContentResponse JSON without new metadata fields must deserialize cleanly
    let legacy_json = serde_json::json!({
        "op": "workspace_file_content_response",
        "request_id": req_id,
        "cwd": "/workspace/orbit",
        "path": "src/main.rs",
        "resolved_path": "/workspace/orbit/src/main.rs",
        "content_kind": "text",
        "mime_type": "text/plain",
        "content": "fn main() {}\n",
        "size_bytes": 13,
        "truncated": false
    });
    let decoded_legacy: WireMessage =
        serde_json::from_value(legacy_json).expect("decode legacy file content");
    match decoded_legacy {
        WireMessage::WorkspaceFileContentResponse(resp) => {
            assert_eq!(resp.request_id, req_id);
            assert_eq!(resp.etag, None);
            assert_eq!(resp.mtime_unix_ms, None);
            assert!(!resp.writable);
            assert_eq!(resp.line_ending, None);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // 2. Enriched WorkspaceFileContentResponse roundtrip
    let enriched =
        WireMessage::WorkspaceFileContentResponse(Box::new(WorkspaceFileContentResponsePayload {
            request_id: req_id,
            cwd: "/workspace/orbit".into(),
            path: "src/main.rs".into(),
            resolved_path: "/workspace/orbit/src/main.rs".into(),
            content_kind: "text".into(),
            mime_type: Some("text/plain".into()),
            content: "fn main() {}\n".into(),
            size_bytes: 13,
            truncated: false,
            etag: Some("a".repeat(64)),
            mtime_unix_ms: Some(1_730_000_000_000),
            writable: true,
            line_ending: Some("lf".into()),
            offset_bytes: 0,
            next_offset_bytes: 13,
            etag_mismatch: false,
        }));
    let z = enriched.encode_zstd(3).expect("encode enriched");
    match WireMessage::decode_zstd(&z).expect("decode enriched") {
        WireMessage::WorkspaceFileContentResponse(resp) => {
            assert_eq!(resp.etag.as_deref(), Some("a".repeat(64).as_str()));
            assert_eq!(resp.mtime_unix_ms, Some(1_730_000_000_000));
            assert!(resp.writable);
            assert_eq!(resp.line_ending.as_deref(), Some("lf"));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // 3. WriteWorkspaceFile & WorkspaceFileWritten (with conflict)
    let write_req = WireMessage::WriteWorkspaceFile {
        request_id: req_id,
        cwd: "/workspace/orbit".into(),
        path: "src/lib.rs".into(),
        content: "pub fn hi() {}\n".into(),
        expected_etag: Some("deadbeef".into()),
        force: false,
    };
    let z_write = write_req.encode_zstd(3).expect("encode write");
    match WireMessage::decode_zstd(&z_write).expect("decode write") {
        WireMessage::WriteWorkspaceFile {
            request_id,
            path,
            expected_etag,
            force,
            ..
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(path, "src/lib.rs");
            assert_eq!(expected_etag.as_deref(), Some("deadbeef"));
            assert!(!force);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let written_conflict = WireMessage::WorkspaceFileWritten {
        request_id: req_id,
        cwd: "/workspace/orbit".into(),
        path: "src/lib.rs".into(),
        etag: "newetag".into(),
        size_bytes: 20,
        mtime_unix_ms: Some(1_730_000_000_123),
        conflict: Some(Box::new(WorkspaceFileConflict {
            current_etag: "newetag".into(),
            current_content: Some("pub fn disk() {}\n".into()),
            current_size_bytes: 17,
            current_mtime_unix_ms: Some(1_730_000_000_123),
        })),
    };
    let z_written = written_conflict.encode_zstd(3).expect("encode written");
    match WireMessage::decode_zstd(&z_written).expect("decode written") {
        WireMessage::WorkspaceFileWritten {
            conflict: Some(c), ..
        } => {
            assert_eq!(c.current_etag, "newetag");
            assert_eq!(c.current_content.as_deref(), Some("pub fn disk() {}\n"));
            assert_eq!(c.current_size_bytes, 17);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // 4. Create / Rename / Delete / Mutated roundtrip
    for msg in [
        WireMessage::CreateWorkspaceEntry {
            request_id: req_id,
            cwd: "/workspace/orbit".into(),
            path: "src/new.rs".into(),
            is_dir: false,
            initial_content: Some("// hi\n".into()),
        },
        WireMessage::RenameWorkspaceEntry {
            request_id: req_id,
            cwd: "/workspace/orbit".into(),
            old_path: "src/new.rs".into(),
            new_path: "src/renamed.rs".into(),
        },
        WireMessage::DeleteWorkspaceEntry {
            request_id: req_id,
            cwd: "/workspace/orbit".into(),
            path: "src/renamed.rs".into(),
        },
        WireMessage::WorkspaceEntryMutated {
            request_id: req_id,
            cwd: "/workspace/orbit".into(),
            path: "src/new.rs".into(),
            new_path: Some("src/renamed.rs".into()),
            action: "renamed".into(),
        },
    ] {
        let enc = msg.encode_zstd(3).expect("encode mutation msg");
        let _ = WireMessage::decode_zstd(&enc).expect("decode mutation msg");
    }
}

#[test]
fn rewind_agent_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let req = WireMessage::RewindAgent {
        request_id: req_id,
        agent_id: "ag_rewind".into(),
        to_before_seq: 42,
        restore_files: true,
        restore_paths: Some(vec!["src/main.rs".into()]),
    };
    let encoded = req.encode_zstd(3).expect("encode rewind request");
    match WireMessage::decode_zstd(&encoded).expect("decode rewind request") {
        WireMessage::RewindAgent {
            request_id,
            agent_id,
            to_before_seq,
            restore_files,
            restore_paths,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(agent_id, "ag_rewind");
            assert_eq!(to_before_seq, 42);
            assert!(restore_files);
            assert_eq!(restore_paths, Some(vec!["src/main.rs".into()]));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let preview_req = WireMessage::PreviewRewindAgent {
        request_id: req_id,
        agent_id: "ag_rewind".into(),
        to_seq: 42,
    };
    let encoded_preview_req = preview_req.encode_zstd(3).expect("encode preview rewind");
    match WireMessage::decode_zstd(&encoded_preview_req).expect("decode preview rewind") {
        WireMessage::PreviewRewindAgent {
            request_id,
            agent_id,
            to_seq,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(agent_id, "ag_rewind");
            assert_eq!(to_seq, 42);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let preview_res = WireMessage::RewindPreviewResult {
        request_id: req_id,
        agent_id: "ag_rewind".into(),
        to_seq: 42,
        checkpoint_kind: RewindCheckpointKind::GitTree,
        files: vec![RewindPreviewFile {
            path: "src/main.rs".into(),
            action: "modify".into(),
            additions: 2,
            deletions: 1,
            reverse_unified_diff:
                "--- a/src/main.rs\n+++ b/src/main.rs\n@@ -1 +1,2 @@\n-new\n+old\n+extra\n".into(),
            has_external_conflict: false,
        }],
        external_conflicts: vec!["README.md".into()],
        safety_warnings: Some(Box::new(RewindSafetyWarnings {
            shared_cwd_peer_handles: vec!["peer-reviewer".into()],
            shell_command_count: 2,
            active_child_subagent_count: 1,
        })),
    };
    let encoded_preview_res = preview_res.encode_zstd(3).expect("encode preview result");
    match WireMessage::decode_zstd(&encoded_preview_res).expect("decode preview result") {
        WireMessage::RewindPreviewResult {
            request_id,
            agent_id,
            to_seq,
            checkpoint_kind,
            files,
            external_conflicts,
            safety_warnings,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(agent_id, "ag_rewind");
            assert_eq!(to_seq, 42);
            assert_eq!(checkpoint_kind, RewindCheckpointKind::GitTree);
            assert_eq!(files.len(), 1);
            assert_eq!(files[0].path, "src/main.rs");
            assert_eq!(external_conflicts, vec!["README.md"]);
            assert_eq!(
                safety_warnings.as_ref().map(|w| w.shell_command_count),
                Some(2)
            );
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let now = Utc::now();
    let reply = WireMessage::AgentRewound {
        request_id: Some(req_id),
        agent: Box::new(AgentSummary {
            agent_id: "ag_rewind".into(),
            workspace_id: "ws_1".into(),
            cwd: "/workspace/orbit".into(),
            title: "Refactor".into(),
            provider: ProviderKind::ClaudeCode,
            model: Some("sonnet".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 12,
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
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 12,
            is_pinned: false,
            pinned_order: 0,
            handle: Some("lead".into()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }),
        to_before_seq: 42,
        events: Vec::new(),
        restored_files: 3,
        restored_prompt: Some("Update layout".into()),
        notice: None,
    };
    let encoded_reply = reply.encode_zstd(3).expect("encode rewind reply");
    match WireMessage::decode_zstd(&encoded_reply).expect("decode rewind reply") {
        WireMessage::AgentRewound {
            request_id,
            to_before_seq,
            restored_files,
            restored_prompt,
            ..
        } => {
            assert_eq!(request_id, Some(req_id));
            assert_eq!(to_before_seq, 42);
            assert_eq!(restored_files, 3);
            assert_eq!(restored_prompt.as_deref(), Some("Update layout"));
        }
        other => panic!("unexpected variant: {other:?}"),
    }
}

#[test]
fn provider_kind_all_15_metadata_slugs_and_serde_roundtrip() {
    assert_eq!(ProviderKind::native_all().len(), 14);
    assert_eq!(ProviderKind::all().len(), 15);
    let mut seen_slugs = std::collections::HashSet::new();
    let mut seen_env_keys = std::collections::HashSet::new();
    for &kind in ProviderKind::all() {
        assert!(
            seen_slugs.insert(kind.slug()),
            "duplicate slug for {kind:?}"
        );
        assert!(
            seen_env_keys.insert(kind.env_override_key()),
            "duplicate env key for {kind:?}"
        );
        assert!(!kind.default_binary().is_empty());
        assert!(!kind.display_name().is_empty());
        assert!(!kind.short_label().is_empty());
        assert!(!kind.protocol_transport().is_empty());
        assert_eq!(ProviderKind::from_slug(kind.slug()), Some(kind));

        let serialized = serde_json::to_string(&kind).expect("serialize provider");
        assert_eq!(serialized, format!("\"{}\"", kind.slug()));
        let deserialized: ProviderKind =
            serde_json::from_str(&serialized).expect("deserialize provider");
        assert_eq!(deserialized, kind);
    }

    // Alias parsing & serde deserialization
    let aliases = [
        ("agy", ProviderKind::Antigravity),
        ("claude", ProviderKind::ClaudeCode),
        ("open_code", ProviderKind::OpenCode),
        ("opencode", ProviderKind::OpenCode),
        ("gemini", ProviderKind::GeminiCli),
        ("cursor", ProviderKind::CursorAgent),
        ("github_copilot", ProviderKind::Copilot),
        ("kimi_cli", ProviderKind::Kimi),
        ("vibe", ProviderKind::MistralVibe),
        ("vibe_acp", ProviderKind::MistralVibe),
        ("auggie", ProviderKind::Augment),
        ("deepseek", ProviderKind::Dsh),
        ("deepseek-harness", ProviderKind::Dsh),
        ("deepseek_harness", ProviderKind::Dsh),
        ("acp", ProviderKind::Acp),
    ];
    for (alias, expected) in aliases {
        assert_eq!(ProviderKind::from_slug(alias), Some(expected));
        let wire = format!("\"{alias}\"");
        let parsed: ProviderKind = serde_json::from_str(&wire).expect("deserialize provider alias");
        assert_eq!(parsed, expected);
    }
    assert_eq!(ProviderKind::MistralVibe.fallback_binaries(), &["vibe"]);
}

#[test]
fn fork_agent_wire_roundtrip_and_legacy_compat() {
    let req_id = Uuid::new_v4();
    let req = WireMessage::ForkAgent(Box::new(ForkAgentRequest {
        request_id: req_id,
        source_agent_id: "ag_source".into(),
        up_to_seq: Some(15),
        target: ForkTarget::NewWorktree {
            branch: Some("orbit/fork-exp".into()),
            base_ref: Some("main".into()),
        },
        title: Some("Experiment".into()),
        initial_prompt: Some("Try approach B".into()),
        parent_agent_id: None,
        parent_host_id: None,
    }));
    let encoded = req.encode_zstd(3).expect("encode fork request");
    match WireMessage::decode_zstd(&encoded).expect("decode fork request") {
        WireMessage::ForkAgent(req) => {
            assert_eq!(req.request_id, req_id);
            assert_eq!(req.source_agent_id, "ag_source");
            assert_eq!(req.up_to_seq, Some(15));
            assert_eq!(
                req.target,
                ForkTarget::NewWorktree {
                    branch: Some("orbit/fork-exp".into()),
                    base_ref: Some("main".into()),
                }
            );
            assert_eq!(req.title.as_deref(), Some("Experiment"));
            assert_eq!(req.initial_prompt.as_deref(), Some("Try approach B"));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Minimal legacy-style JSON without optional fields defaults to SameDirectory
    let minimal_json = serde_json::json!({
        "op": "fork_agent",
        "request_id": req_id,
        "source_agent_id": "ag_source"
    });
    match serde_json::from_value::<WireMessage>(minimal_json).expect("deserialize minimal fork") {
        WireMessage::ForkAgent(req) => {
            assert!(req.up_to_seq.is_none());
            assert_eq!(req.target, ForkTarget::SameDirectory);
            assert!(req.title.is_none());
            assert!(req.initial_prompt.is_none());
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let now = Utc::now();
    let reply = WireMessage::AgentForked {
        request_id: req_id,
        agent: Box::new(AgentSummary {
            agent_id: "ag_forked".into(),
            workspace_id: "ws_wt".into(),
            cwd: "/tmp/wt".into(),
            title: "Experiment".into(),
            provider: ProviderKind::ClaudeCode,
            model: Some("sonnet".into()),
            effort: Some(ReasoningEffort::High),
            fast_mode: false,
            mode: SessionMode::AcceptEdits,
            status: AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 15,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 15,
            is_pinned: false,
            pinned_order: 0,
            handle: Some("fork".into()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: Some("ag_source".into()),
            forked_at_seq: Some(15),
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        }),
        workspace: Some(Box::new(WorkspaceSummary {
            workspace_id: "ws_wt".into(),
            title: "Experiment".into(),
            cwd: "/tmp/wt".into(),
            git_branch: Some("orbit/fork-exp".into()),
            is_worktree: true,
            updated_at: now,
            source_cwd: Some("/tmp/repo".into()),
            base_ref: Some("main".into()),
            parent_workspace_id: Some("ws_1".into()),
            archived_at: None,
            background: false,
            setup_status: WorkspaceSetupStatus::Idle,
            mission_goal: None,
            project_root: Some("/tmp/repo".into()),
            board_revision: 0,
            title_locked: false,
            auto_clustered: false,
            is_curated: false,
        })),
    };
    let encoded_reply = reply.encode_zstd(3).expect("encode fork reply");
    match WireMessage::decode_zstd(&encoded_reply).expect("decode fork reply") {
        WireMessage::AgentForked {
            request_id,
            agent,
            workspace,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(agent.agent_id, "ag_forked");
            assert_eq!(agent.forked_from_agent_id.as_deref(), Some("ag_source"));
            assert_eq!(agent.forked_at_seq, Some(15));
            assert_eq!(
                workspace.as_ref().map(|w| w.workspace_id.as_str()),
                Some("ws_wt")
            );
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Legacy AgentSummary JSON without fork provenance fields deserializes cleanly
    let legacy_agent = serde_json::json!({
        "agent_id": "ag_old",
        "workspace_id": "ws_1",
        "cwd": "/tmp/demo",
        "title": "Old",
        "provider": "codex",
        "model": null,
        "mode": "default",
        "status": { "state": "idle" },
        "parent_agent_id": null,
        "latest_seq": 3,
        "created_at": now,
        "updated_at": now
    });
    let parsed: AgentSummary = serde_json::from_value(legacy_agent).expect("legacy agent");
    assert!(parsed.forked_from_agent_id.is_none());
    assert!(parsed.forked_at_seq.is_none());
}

#[test]
fn fast_mode_legacy_wire_deserialization_defaults_false() {
    let legacy_agent_json = r#"{
        "agent_id": "ag_legacy",
        "workspace_id": "ws_1",
        "cwd": "/repo",
        "title": "Legacy",
        "provider": "claude_code",
        "model": "claude-opus-4-6",
        "mode": "accept_edits",
        "status": { "state": "idle" },
        "parent_agent_id": null,
        "latest_seq": 1,
        "created_at": "2026-01-01T00:00:00Z",
        "updated_at": "2026-01-01T00:00:00Z"
    }"#;
    let agent: AgentSummary = serde_json::from_str(legacy_agent_json).expect("legacy agent");
    assert!(!agent.fast_mode);

    let legacy_create_json = format!(
        r#"{{
            "op": "create_agent",
            "request_id": "{}",
            "cwd": "/repo",
            "title": null,
            "provider": "codex",
            "model": "gpt-5.4",
            "mode": "accept_edits",
            "initial_prompt": "hello"
        }}"#,
        Uuid::new_v4()
    );
    match serde_json::from_str::<WireMessage>(&legacy_create_json).expect("legacy create") {
        WireMessage::CreateAgent(req) => assert_eq!(req.fast_mode, None),
        other => panic!("unexpected variant: {other:?}"),
    }

    let explicit_false_create_json = format!(
        r#"{{
            "op": "create_agent",
            "request_id": "{}",
            "cwd": "/repo",
            "title": null,
            "provider": "codex",
            "model": "gpt-5.4",
            "mode": "accept_edits",
            "initial_prompt": "hello",
            "fast_mode": false
        }}"#,
        Uuid::new_v4()
    );
    match serde_json::from_str::<WireMessage>(&explicit_false_create_json)
        .expect("explicit false create")
    {
        WireMessage::CreateAgent(req) => assert_eq!(req.fast_mode, Some(false)),
        other => panic!("unexpected variant: {other:?}"),
    }

    let legacy_update_json = format!(
        r#"{{
            "op": "update_agent",
            "request_id": "{}",
            "agent_id": "ag_legacy",
            "title": "Renamed"
        }}"#,
        Uuid::new_v4()
    );
    match serde_json::from_str::<WireMessage>(&legacy_update_json).expect("legacy update") {
        WireMessage::UpdateAgent(req) => assert_eq!(req.fast_mode, None),
        other => panic!("unexpected variant: {other:?}"),
    }

    let update_fast = WireMessage::UpdateAgent(Box::new(UpdateAgentRequest {
        request_id: Uuid::new_v4(),
        agent_id: "ag_legacy".into(),
        title: None,
        model: None,
        effort: None,
        mode: None,
        labels: None,
        handle: None,
        task_summary: None,
        fast_mode: Some(true),
    }));
    let encoded = update_fast.encode_zstd(3).expect("encode update fast");
    match WireMessage::decode_zstd(&encoded).expect("decode update fast") {
        WireMessage::UpdateAgent(req) => assert_eq!(req.fast_mode, Some(true)),
        other => panic!("unexpected variant: {other:?}"),
    }

    let legacy_model_json = r#"{
        "id": "claude-opus-4-6",
        "label": "Opus 4.6"
    }"#;
    let spec: ProviderModelSpec =
        serde_json::from_str(legacy_model_json).expect("legacy model spec");
    assert!(!spec.supports_fast_mode);

    let legacy_profile_json = r#"{
        "profile_id": "p1",
        "name": "Reviewer",
        "provider": "codex",
        "mode": "plan",
        "created_at": "2026-01-01T00:00:00Z",
        "updated_at": "2026-01-01T00:00:00Z"
    }"#;
    let prof: AgentProfile = serde_json::from_str(legacy_profile_json).expect("legacy profile");
    assert!(!prof.fast_mode);
}

#[test]
fn acp_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let spec = AcpAgentSpec {
        id: "opencode".into(),
        name: "OpenCode".into(),
        description: "Open-source terminal coding agent".into(),
        command: "opencode".into(),
        args: vec!["acp".into()],
        env: HashMap::from([("OPENCODE_MODE".into(), "acp".into())]),
        install_hint: Some("brew install opencode".into()),
        homepage: Some("https://opencode.ai".into()),
        version: Some("1.0.0".into()),
        source: AcpAgentSource::Custom,
        enabled: true,
    };
    let messages = vec![
        WireMessage::ListAcpAgents { request_id: req_id },
        WireMessage::AcpAgentsSnapshot {
            request_id: req_id,
            agents: vec![AcpAgentAvailability {
                spec: spec.clone(),
                installed: true,
                resolved_path: Some("/usr/local/bin/opencode".into()),
                available_models: Vec::new(),
            }],
            warning: Some("offline fallback".into()),
        },
        WireMessage::UpsertCustomAcpAgent {
            request_id: req_id,
            spec: Box::new(spec.clone()),
        },
        WireMessage::DeleteCustomAcpAgent {
            request_id: req_id,
            agent_id: "opencode".into(),
        },
        WireMessage::TestAcpAgent {
            request_id: req_id,
            agent_id: "opencode".into(),
            cwd: Some("/workspace/orbit".into()),
        },
        WireMessage::AcpAgentProbeResult {
            request_id: req_id,
            result: Box::new(AcpProbeResult {
                agent_id: "opencode".into(),
                ok: true,
                protocol_version: Some("1".into()),
                server_name: Some("opencode".into()),
                server_version: Some("1.2.3".into()),
                capabilities_summary: vec!["loadSession".into(), "mcp.http".into()],
                auth_methods: vec!["oauth".into()],
                latency_ms: 42,
                error: None,
            }),
        },
        WireMessage::RefreshAcpRegistry {
            request_id: req_id,
            registry_url: Some(
                "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json".into(),
            ),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode acp wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode acp wire msg");
        let orig_json = serde_json::to_value(&msg).expect("orig json");
        let dec_json = serde_json::to_value(&decoded).expect("dec json");
        assert_eq!(orig_json, dec_json);
    }

    // Verify ProviderKind::Acp serde & display
    assert_eq!(
        serde_json::to_string(&ProviderKind::Acp).expect("serialize provider"),
        "\"acp\""
    );
    assert_eq!(ProviderKind::Acp.display_name(), "ACP Agent");
}

#[test]
fn worktree_handoff_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let messages = vec![
        WireMessage::PreviewWorktreeHandoff {
            request_id: req_id,
            workspace_id: "ws_wt".into(),
            source_agent_id: None,
            direction: WorktreeHandoffDirection::WorktreeToLocal,
            target_workspace_id: None,
            include_committed: true,
        },
        WireMessage::WorktreeHandoffPreviewResult {
            request_id: req_id,
            preview: Box::new(WorktreeHandoffPreview {
                direction: WorktreeHandoffDirection::WorktreeToLocal,
                source_cwd: "/tmp/wt".into(),
                target_cwd: "/tmp/local".into(),
                source_branch: Some("feat/handoff".into()),
                target_branch: Some("main".into()),
                commit_count: 2,
                files: vec![HandoffFileChange {
                    path: "src/lib.rs".into(),
                    status: "M".into(),
                    insertions: 12,
                    deletions: 3,
                    is_untracked: false,
                    has_conflict: false,
                }],
                total_insertions: 12,
                total_deletions: 3,
                target_dirty: false,
                conflicts: Vec::new(),
                can_apply_cleanly: true,
                warning: None,
            }),
        },
        WireMessage::ExecuteWorktreeHandoff {
            request_id: req_id,
            workspace_id: "ws_local".into(),
            source_agent_id: None,
            direction: WorktreeHandoffDirection::LocalToWorktree,
            mode: WorktreeHandoffMode::Move,
            target_workspace_id: None,
            include_committed: false,
            branch: Some("orbit/handoff-1".into()),
            allow_three_way_conflicts: false,
        },
        WireMessage::WorktreeHandoffExecuted {
            request_id: req_id,
            outcome: Box::new(WorktreeHandoffOutcome {
                direction: WorktreeHandoffDirection::LocalToWorktree,
                mode: WorktreeHandoffMode::Move,
                applied_files: 3,
                backup_ref: Some("refs/orbit/handoff-backup/123456-abcd1234".into()),
                target_workspace: None,
                target_cwd: "/tmp/wt-new".into(),
                had_conflicts: false,
                conflict_files: Vec::new(),
                summary: "Moved 3 files to worktree `orbit/handoff-1`".into(),
            }),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode handoff wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode handoff wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn external_mcp_servers_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let probe = McpProbeResult {
        ok: true,
        server_name: Some("github-mcp".into()),
        server_version: Some("1.0.0".into()),
        protocol_version: Some("2025-03-26".into()),
        tools: vec![McpToolSummary {
            name: "create_issue".into(),
            description: "Create a GitHub issue".into(),
        }],
        prompts: Vec::new(),
        latency_ms: 42,
        error: None,
        probed_at_ms: 1_760_000_000_000,
    };
    let record = ExternalMcpServerRecord {
        id: "orbit_user:github".into(),
        name: "github".into(),
        scope: McpServerScope::OrbitUser,
        transport: McpTransportKind::StreamableHttp {
            url: "https://mcp.example.com/mcp".into(),
            header_keys: vec!["Authorization".into()],
        },
        env_keys: vec!["GITHUB_TOKEN".into()],
        masked_env: BTreeMap::from([("GITHUB_TOKEN".into(), "••••1234".into())]),
        masked_headers: BTreeMap::from([("Authorization".into(), "••••5678".into())]),
        enabled: true,
        editable: true,
        source_path: "/home/user/.orbit/mcp-servers.json".into(),
        last_probe: Some(probe.clone()),
    };

    let messages = vec![
        WireMessage::ListExternalMcpServers {
            request_id: req_id,
            cwd: Some("/workspace/orbit".into()),
        },
        WireMessage::ExternalMcpServersSnapshot {
            request_id: req_id,
            servers: vec![record],
        },
        WireMessage::UpsertExternalMcpServer {
            request_id: req_id,
            scope: McpWriteScope::User,
            cwd: None,
            name: "github".into(),
            transport: Box::new(McpTransportKind::Stdio {
                command: "npx".into(),
                args: vec!["-y".into(), "@modelcontextprotocol/server-github".into()],
            }),
            env: BTreeMap::from([("LOG_LEVEL".into(), "info".into())]),
            headers: BTreeMap::new(),
            keep_existing_secrets: true,
            enabled: true,
            create_only: false,
        },
        WireMessage::ToggleExternalMcpServer {
            request_id: req_id,
            server_id: "orbit_user:github".into(),
            enabled: false,
            cwd: None,
        },
        WireMessage::DeleteExternalMcpServer {
            request_id: req_id,
            server_id: "orbit_user:github".into(),
            cwd: None,
        },
        WireMessage::ProbeExternalMcpServer {
            request_id: req_id,
            server_id: "orbit_user:github".into(),
            cwd: Some("/workspace/orbit".into()),
        },
        WireMessage::ExternalMcpProbeResponse {
            request_id: req_id,
            server_id: "orbit_user:github".into(),
            result: Box::new(probe),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode external mcp wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode external mcp wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn usage_insights_and_context_occupancy_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let messages = vec![
        WireMessage::GetUsageInsights {
            request_id: req_id,
            days: 30,
        },
        WireMessage::UsageInsightsResponse {
            request_id: req_id,
            snapshot: Box::new(UsageInsightsSnapshot {
                days: 30,
                total_cost_usd: 12.45,
                total_cache_savings_usd: 4.18,
                total_input_tokens: 1_250_000,
                total_output_tokens: 185_000,
                total_cache_read_tokens: 920_000,
                total_cache_write_tokens: 45_000,
                total_turns: 42,
                daily: vec![UsageDailyPoint {
                    date: "2026-11-22".into(),
                    input_tokens: 120_000,
                    output_tokens: 24_000,
                    cache_read_tokens: 80_000,
                    cache_write_tokens: 5_000,
                    cost_usd: 1.42,
                    turns: 5,
                }],
                by_model: vec![UsageModelBreakdown {
                    provider: "claude_code".into(),
                    model: "claude-sonnet-4-5".into(),
                    input_tokens: 800_000,
                    output_tokens: 120_000,
                    cache_read_tokens: 600_000,
                    cache_write_tokens: 30_000,
                    cost_usd: 4.38,
                    turns: 25,
                }],
                by_project: vec![UsageProjectBreakdown {
                    workspace_cwd: "/workspace/orbit".into(),
                    cost_usd: 12.45,
                    total_tokens: 2_355_000,
                    turns: 42,
                }],
                forecasts: vec![QuotaDepletionForecast {
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    window_label: "5h window".into(),
                    remaining_percent: 42.0,
                    burn_rate_pct_per_hour: 12.5,
                    estimated_depletion_secs: Some(12_096),
                    resets_in_secs: Some(14_400),
                    likely_to_exhaust_before_reset: true,
                }],
            }),
        },
        WireMessage::GetContextOccupancy {
            request_id: req_id,
            agent_id: "ag_ctx".into(),
        },
        WireMessage::GetControlOperationStatus {
            request_id: req_id,
            op_id: "ctrl_r38_05".into(),
        },
        WireMessage::ControlOperationStatus {
            request_id: req_id,
            status: ControlOperationStatusView {
                found: true,
                op_id: "ctrl_r38_05".into(),
                agent_id: Some("ag_ctx".into()),
                aggregate_status: "partially_applied".into(),
                error: Some("session/set_model rejected (-32602): model unavailable".into()),
                items: vec![
                    ControlOperationItemView {
                        item_index: 0,
                        method: "session/set_mode".into(),
                        field: "mode".into(),
                        target_value: "\"plan\"".into(),
                        rpc_id: "n:4".into(),
                        rpc_id_num: 4,
                        status: "applied".into(),
                        error: None,
                        resolved_at_shim_seq: 5,
                    },
                    ControlOperationItemView {
                        item_index: 1,
                        method: "session/set_model".into(),
                        field: "model".into(),
                        target_value: "bad-model".into(),
                        rpc_id: "n:5".into(),
                        rpc_id_num: 5,
                        status: "rejected".into(),
                        error: Some(
                            "session/set_model rejected (-32602): model unavailable".into(),
                        ),
                        resolved_at_shim_seq: 6,
                    },
                ],
            },
        },
        WireMessage::ContextOccupancyResponse {
            request_id: req_id,
            breakdown: ContextOccupancyBreakdown {
                agent_id: "ag_ctx".into(),
                model: "claude-opus-4-6".into(),
                context_window_tokens: 200_000,
                total_used_tokens: 68_000,
                occupancy_percent: 34.0,
                level: ContextOccupancyLevel::Normal,
                segments: vec![
                    ContextSegment {
                        category: "instructions".into(),
                        label: "Instructions".into(),
                        tokens: 4_000,
                        percent: 2.0,
                    },
                    ContextSegment {
                        category: "history".into(),
                        label: "History".into(),
                        tokens: 64_000,
                        percent: 32.0,
                    },
                    ContextSegment {
                        category: "free".into(),
                        label: "Free".into(),
                        tokens: 132_000,
                        percent: 66.0,
                    },
                ],
                top_consumers: Vec::new(),
            },
        },
        WireMessage::GetSessionTelemetry {
            request_id: req_id,
            agent_id: "ag_tel".into(),
        },
        WireMessage::SessionTelemetryResponse {
            request_id: req_id,
            telemetry: Box::new(SessionTelemetrySnapshot {
                agent_id: "ag_tel".into(),
                last_turn: Some(TurnTelemetry {
                    output_tps: Some(74.2),
                    ttft_ms: Some(610),
                    active_generation_ms: 3_500,
                    total_duration_ms: 9_800,
                    steps: 5,
                    model_duration_ms: 5_100,
                    tool_duration_ms: 4_700,
                    ttft_sum_ms: 3_050,
                    ttft_samples: 5,
                    input_tokens: 8_400,
                    output_tokens: 260,
                    timed_output_tokens: 260,
                    cache_read_tokens: 6_200,
                    cache_write_tokens: 400,
                    last_call_cache_hit_pct: Some(92),
                    cache_reset_count: 0,
                    estimated_cost_usd: 0.025,
                    cost_is_official: true,
                    is_streaming: false,
                    is_estimated: false,
                    model: Some("claude-opus-4-6".into()),
                    updated_at_ms: 1_760_000_123_000,
                }),
                session_usage: SessionUsage {
                    agent_id: "ag_tel".into(),
                    turns: 4,
                    input_tokens: 24_000,
                    output_tokens: 1_100,
                    cache_read_tokens: 18_000,
                    cache_write_tokens: 900,
                    estimated_cost_usd: 0.11,
                    cache_savings_usd: 0.045,
                },
                session_stats: SessionTelemetryStats {
                    turns: 4,
                    steps: 14,
                    model_duration_ms: 18_000,
                    tool_duration_ms: 24_000,
                    active_generation_ms: 14_000,
                    ttft_sum_ms: 8_400,
                    ttft_samples: 14,
                    output_tps: Some(78.6),
                    input_tokens: 24_000,
                    output_tokens: 1_100,
                    cache_read_tokens: 18_000,
                    cache_write_tokens: 900,
                    cache_hit_pct: Some(42),
                    latest_cache_hit_pct: Some(92),
                    cache_reset_count: 0,
                    cost_usd: 0.11,
                    cache_savings_usd: 0.045,
                    cost_is_official: true,
                },
            }),
        },
        WireMessage::SessionTelemetryUpdated {
            telemetry: Box::new(SessionTelemetrySnapshot {
                agent_id: "ag_tel".into(),
                last_turn: Some(TurnTelemetry {
                    output_tps: Some(81.0),
                    ttft_ms: Some(450),
                    active_generation_ms: 1_200,
                    total_duration_ms: 1_650,
                    steps: 2,
                    model_duration_ms: 1_650,
                    tool_duration_ms: 0,
                    ttft_sum_ms: 900,
                    ttft_samples: 2,
                    input_tokens: 0,
                    output_tokens: 97,
                    timed_output_tokens: 97,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    last_call_cache_hit_pct: None,
                    cache_reset_count: 0,
                    estimated_cost_usd: 0.0,
                    cost_is_official: false,
                    is_streaming: true,
                    is_estimated: true,
                    model: Some("claude-opus-4-6".into()),
                    updated_at_ms: 1_760_000_200_000,
                }),
                session_usage: SessionUsage {
                    agent_id: "ag_tel".into(),
                    ..Default::default()
                },
                session_stats: SessionTelemetryStats {
                    turns: 1,
                    steps: 2,
                    model_duration_ms: 1_650,
                    active_generation_ms: 1_200,
                    ttft_sum_ms: 900,
                    ttft_samples: 2,
                    output_tps: Some(81.0),
                    output_tokens: 97,
                    ..Default::default()
                },
            }),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode usage wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode usage wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn conditional_timers_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let record = ConditionalTimerRecord {
        timer_id: "tmr_abc12345".into(),
        agent_id: "ag_main".into(),
        workspace_id: "ws_1".into(),
        prompt: "Follow up on deployment".into(),
        duration_seconds: 300,
        condition: TimerCondition::FileChanged {
            path: "dist/bundle.js".into(),
        },
        state: ConditionalTimerState::Armed,
        created_at_ms: 1_760_000_000_000,
        fire_at_ms: 1_760_000_300_000,
        resolved_at_ms: None,
        resolved_reason: None,
    };
    let messages = vec![
        WireMessage::CreateConditionalTimer {
            request_id: req_id,
            agent_id: "ag_main".into(),
            duration_seconds: 300,
            prompt: "Follow up on deployment".into(),
            condition: TimerCondition::AnyMessage,
        },
        WireMessage::ConditionalTimerCreated {
            request_id: req_id,
            timer: Box::new(record.clone()),
        },
        WireMessage::ListConditionalTimers {
            request_id: req_id,
            agent_id: Some("ag_main".into()),
            include_resolved: true,
        },
        WireMessage::ConditionalTimersSnapshot {
            request_id: req_id,
            timers: vec![record.clone()],
        },
        WireMessage::CancelConditionalTimer {
            request_id: req_id,
            timer_id: "tmr_abc12345".into(),
        },
        WireMessage::FireConditionalTimerNow {
            request_id: req_id,
            timer_id: "tmr_abc12345".into(),
        },
        WireMessage::ConditionalTimerUpdated {
            request_id: req_id,
            timer: Box::new(record.clone()),
        },
        WireMessage::ConditionalTimerEvent {
            timer: Box::new(record),
        },
    ];
    for msg in messages {
        let encoded = msg
            .encode_zstd(3)
            .expect("encode conditional timer wire msg");
        let decoded =
            WireMessage::decode_zstd(&encoded).expect("decode conditional timer wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn guardian_session_mode_auto_and_wire_roundtrip() {
    let mode_json = serde_json::to_string(&SessionMode::Auto).expect("serialize auto mode");
    assert_eq!(mode_json, "\"auto\"");
    let parsed_mode: SessionMode = serde_json::from_str(&mode_json).expect("deserialize auto mode");
    assert_eq!(parsed_mode, SessionMode::Auto);

    let req_id = Uuid::new_v4();
    let cfg = GuardianPolicyConfig {
        enabled: true,
        auto_approve_max_risk: GuardianRiskLevel::Low,
        use_ai_classifier_for_medium: true,
        classifier_timeout_ms: 4_000,
        allow_read_only_tools: true,
        allow_workspace_tests: true,
        blocked_command_patterns: vec!["rm -rf".into()],
        trusted_command_prefixes: vec!["just test".into()],
        llm_tier2_enabled: true,
        llm_provider: Some(ProviderKind::ClaudeCode),
        llm_model: Some("claude-haiku-4-5".into()),
        llm_timeout_ms: 8_000,
    };
    let audit = GuardianAuditEntry {
        id: "ga_1".into(),
        agent_id: "ag_1".into(),
        request_id: "perm_1".into(),
        tool_name: "shell".into(),
        target_summary: "cargo test".into(),
        assessment: GuardianAssessment {
            risk_level: GuardianRiskLevel::Low,
            decision: GuardianDecision::AutoAllow,
            confidence: 0.99,
            classifier_tier: "deterministic".into(),
            reason: "Safe workspace test command".into(),
            signals: vec!["workspace_test".into()],
            latency_ms: 0,
        },
        decided_at_ms: 1_760_000_000_000,
    };
    let messages = vec![
        WireMessage::GetGuardianConfig { request_id: req_id },
        WireMessage::UpdateGuardianConfig {
            request_id: req_id,
            config: cfg.clone(),
        },
        WireMessage::GuardianConfigSnapshot {
            request_id: req_id,
            config: cfg,
            recent_audits: vec![audit],
        },
    ];
    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode guardian wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode guardian wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn permission_rules_and_batch_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let now = Utc::now();
    let rule_input = UpsertPermissionRuleInput {
        id: None,
        scope_kind: PermissionRuleScopeKind::Project,
        project_cwd: Some("/workspace/orbit".into()),
        provider: None,
        tool_kind: PermissionRuleToolKind::Shell,
        pattern_kind: PermissionRulePatternKind::CommandPrefix,
        pattern: "cargo test".into(),
        decision: PermissionRuleDecision::Allow,
        source: PermissionRuleSource::AlwaysAllowGrant,
        note: Some("Granted via Always allow".into()),
    };
    let rule_record = PermissionRuleRecord {
        id: "pr_1".into(),
        scope_kind: PermissionRuleScopeKind::Project,
        project_cwd: Some("/workspace/orbit".into()),
        provider: None,
        tool_kind: PermissionRuleToolKind::Shell,
        pattern_kind: PermissionRulePatternKind::CommandPrefix,
        pattern: "cargo test".into(),
        decision: PermissionRuleDecision::Allow,
        source: PermissionRuleSource::AlwaysAllowGrant,
        note: Some("Granted via Always allow".into()),
        created_at: now,
        last_matched_at: Some(now),
        match_count: 3,
    };
    let messages = vec![
        WireMessage::ListPermissionRules {
            request_id: req_id,
            project_cwd: Some("/workspace/orbit".into()),
        },
        WireMessage::PermissionRulesSnapshot {
            request_id: req_id,
            rules: vec![rule_record.clone()],
        },
        WireMessage::UpsertPermissionRule {
            request_id: req_id,
            rule: rule_input,
        },
        WireMessage::PermissionRuleUpdated {
            request_id: req_id,
            rule: rule_record,
        },
        WireMessage::DeletePermissionRule {
            request_id: req_id,
            rule_id: "pr_1".into(),
        },
        WireMessage::PermissionRuleDeleted {
            request_id: req_id,
            rule_id: "pr_1".into(),
            deleted: true,
        },
        WireMessage::ResolvePermissionsBatch {
            request_id: req_id,
            items: vec![("ag_1".into(), "perm_1".into())],
            decision: "allow".into(),
        },
        WireMessage::PermissionsBatchResolved {
            request_id: req_id,
            resolved_count: 1,
            skipped_count: 1,
            skipped_reasons: vec![BatchPermissionSkipReason {
                agent_id: "ag_1".into(),
                permission_request_id: "perm_2".into(),
                reason: "high_or_critical_risk".into(),
            }],
        },
    ];
    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode permission rule wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode permission rule wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn goal_and_monitor_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let goal = GoalRunRecord {
        goal_id: "goal_abc".into(),
        agent_id: "ag_1".into(),
        workspace_id: "ws_1".into(),
        objective: "Make tests green".into(),
        criteria: vec![GoalCriterion {
            id: "c1".into(),
            label: "cargo test exits 0".into(),
            passed: false,
        }],
        verify_command: Some("cargo test".into()),
        max_iterations: 10,
        current_iteration: 1,
        max_duration_secs: 3600,
        status: GoalStatus::Running,
        last_verify_exit_code: Some(1),
        last_verify_output: Some("1 failed".into()),
        consecutive_identical_failures: 1,
        pause_reason: None,
        paused_by_user: false,
        active_duration_secs: 42,
        started_at_ms: 1_760_000_000_000,
        updated_at_ms: 1_760_000_005_000,
        finished_at_ms: None,
    };
    let monitor = MonitorWatchRecord {
        monitor_id: "mon_xyz".into(),
        agent_id: "ag_1".into(),
        name: "Health".into(),
        kind: MonitorKind::HttpHealth {
            url: "https://example.com/health".into(),
            expect_status: 200,
            interval_secs: 30,
        },
        status: MonitorStatus::Active,
        match_count: 0,
        last_event_preview: None,
        last_triggered_at_ms: None,
        expires_at_ms: Some(1_760_003_600_000),
        created_at_ms: 1_760_000_000_000,
    };

    let messages = vec![
        WireMessage::StartGoalRun {
            request_id: req_id,
            agent_id: "ag_1".into(),
            objective: "Make tests green".into(),
            criteria: vec!["cargo test exits 0".into()],
            verify_command: Some("cargo test".into()),
            max_iterations: Some(10),
            max_duration_secs: Some(3600),
            replace_existing: true,
            dispatch_initial_prompt: Some(false),
        },
        WireMessage::ListGoalRuns {
            request_id: req_id,
            agent_id: Some("ag_1".into()),
        },
        WireMessage::ControlGoalRun {
            request_id: req_id,
            goal_id: "goal_abc".into(),
            action: GoalControlAction::VerifyNow,
        },
        WireMessage::UpdateGoalRun {
            request_id: req_id,
            goal_id: "goal_abc".into(),
            objective: Some("Updated objective".into()),
            criteria: Some(vec!["cargo test exits 0".into()]),
            verify_command: Some(Some("cargo test".into())),
            max_iterations: Some(25),
            max_duration_secs: Some(0),
        },
        WireMessage::GoalRunUpdated {
            request_id: req_id,
            goal: Box::new(goal.clone()),
        },
        WireMessage::GoalRunsSnapshot {
            request_id: req_id,
            goals: vec![goal.clone()],
        },
        WireMessage::GoalRunEvent {
            goal: Box::new(goal),
        },
        WireMessage::StartMonitorWatch {
            request_id: req_id,
            agent_id: "ag_1".into(),
            name: "Health".into(),
            kind: MonitorKind::LogFileTail {
                path: "logs/app.log".into(),
                pattern: "ERROR".into(),
            },
            expires_in_secs: Some(3600),
        },
        WireMessage::ListMonitorWatches {
            request_id: req_id,
            agent_id: None,
        },
        WireMessage::StopMonitorWatch {
            request_id: req_id,
            monitor_id: "mon_xyz".into(),
        },
        WireMessage::MonitorWatchUpdated {
            request_id: req_id,
            monitor: Box::new(monitor.clone()),
        },
        WireMessage::MonitorWatchesSnapshot {
            request_id: req_id,
            monitors: vec![monitor.clone()],
        },
        WireMessage::MonitorWatchEvent {
            monitor: Box::new(monitor),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode goal/monitor wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode goal/monitor wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn event_triggers_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let poll = GitHubPollConfig {
        repo: "octocat/orbit".into(),
        poll_interval_secs: 120,
        watch_prs: true,
        watch_issues: true,
        watch_ci_failures: false,
        has_token: true,
    };
    let trigger = EventTriggerRecord {
        trigger_id: "trg_abc12345".into(),
        name: "PR Auto-Review".into(),
        source: TriggerSourceKind::GitHub,
        event_filters: vec![
            "pull_request.opened".into(),
            "pull_request.synchronize".into(),
        ],
        prompt_template: "Review {{title}} at {{url}} by {{actor}}".into(),
        target: TriggerDispatchTarget::SpawnWorkspaceAgent {
            cwd: "/workspace/orbit".into(),
            provider: ProviderKind::ClaudeCode,
            model: Some("claude-sonnet-4-5".into()),
            mode: SessionMode::AcceptEdits,
        },
        webhook_path: "/webhooks/trg_abc12345".into(),
        has_secret: true,
        masked_secret: Some("••••".into()),
        github_poll: Some(poll.clone()),
        enabled: true,
        trigger_count: 3,
        last_triggered_at_ms: Some(1_760_000_005_000),
        created_at_ms: 1_760_000_000_000,
        updated_at_ms: 1_760_000_005_000,
    };
    let delivery = EventTriggerDelivery {
        delivery_id: "del_xyz".into(),
        trigger_id: "trg_abc12345".into(),
        source: TriggerSourceKind::GitHub,
        event_type: "pull_request.opened".into(),
        status: "dispatched".into(),
        summary: "Dispatched to agent ag_1".into(),
        dispatched_agent_id: Some("ag_1".into()),
        received_at_ms: 1_760_000_005_000,
    };

    let messages = vec![
        WireMessage::ListEventTriggers { request_id: req_id },
        WireMessage::EventTriggersSnapshot {
            request_id: req_id,
            triggers: vec![trigger],
            recent_deliveries: vec![delivery.clone()],
            base_webhook_url: "http://127.0.0.1:6868".into(),
        },
        WireMessage::UpsertEventTrigger(Box::new(UpsertEventTriggerRequest {
            request_id: req_id,
            trigger_id: Some("trg_abc12345".into()),
            name: "PR Auto-Review".into(),
            source: TriggerSourceKind::GitHub,
            event_filters: vec!["pull_request.opened".into()],
            prompt_template: "Review {{title}}".into(),
            target: TriggerDispatchTarget::ExistingAgent {
                agent_id: "ag_main".into(),
            },
            secret: None,
            keep_existing_secret: true,
            github_poll: Some(poll),
            github_token: None,
            keep_existing_token: true,
            enabled: true,
        })),
        WireMessage::DeleteEventTrigger {
            request_id: req_id,
            trigger_id: "trg_abc12345".into(),
        },
        WireMessage::TestEventTrigger {
            request_id: req_id,
            trigger_id: "trg_abc12345".into(),
            sample_event_type: "pull_request.opened".into(),
            sample_payload: serde_json::json!({ "title": "Fix bug" }),
        },
        WireMessage::EventTriggerTestResponse {
            request_id: req_id,
            delivery: Box::new(delivery),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode event trigger wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode event trigger wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn workflow_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let run = WorkflowRunRecord {
        run_id: "wf_abc".into(),
        name: "Best-of-2".into(),
        kind: WorkflowKind::BestOfN,
        workspace_cwd: "/tmp/repo".into(),
        owner_agent_id: Some("ag_owner".into()),
        status: WorkflowRunStatus::Running,
        max_concurrency: 2,
        verify_command: Some("cargo test".into()),
        winner_step_id: None,
        steps: vec![WorkflowStepRecord {
            run_id: "wf_abc".into(),
            step_id: "cand_1".into(),
            name: "Claude".into(),
            status: WorkflowStepStatus::Succeeded,
            depends_on: Vec::new(),
            agent_id: Some("ag_1".into()),
            worktree_cwd: Some("/tmp/wt-1".into()),
            provider: ProviderKind::ClaudeCode,
            model: Some("claude-opus-4-6".into()),
            output_preview: Some("Done".into()),
            diff_additions: 12,
            diff_deletions: 4,
            diff_files: 2,
            verify_passed: Some(true),
            verify_output: Some("ok".into()),
            error: None,
            is_winner: false,
            started_at_ms: Some(1_760_000_001_000),
            finished_at_ms: Some(1_760_000_010_000),
        }],
        created_at_ms: 1_760_000_000_000,
        updated_at_ms: 1_760_000_010_000,
        finished_at_ms: None,
    };

    let messages = vec![
        WireMessage::StartBatchFanout(Box::new(StartBatchFanoutRequest {
            request_id: req_id,
            name: "Migrate endpoints".into(),
            cwd: "/tmp/repo".into(),
            csv_content: "file,owner\nsrc/a.rs,alice".into(),
            prompt_template: "Migrate {{file}} for {{owner}}".into(),
            provider: ProviderKind::ClaudeCode,
            model: None,
            mode: SessionMode::AcceptEdits,
            max_concurrency: 4,
            isolated_worktree: true,
        })),
        WireMessage::StartDagWorkflow {
            request_id: req_id,
            name: "Build & Verify".into(),
            cwd: "/tmp/repo".into(),
            steps: vec![DagStepSpec {
                step_id: "plan".into(),
                name: "Plan".into(),
                depends_on: Vec::new(),
                prompt_template: "Draft plan".into(),
                provider: Some(ProviderKind::ClaudeCode),
                model: None,
                isolated_worktree: false,
                retry_count: 1,
                timeout_secs: 600,
            }],
            default_provider: ProviderKind::ClaudeCode,
            default_mode: SessionMode::AcceptEdits,
            max_concurrency: 3,
        },
        WireMessage::StartBestOfN(Box::new(StartBestOfNRequest {
            request_id: req_id,
            name: "Arena".into(),
            cwd: "/tmp/repo".into(),
            prompt: "Implement feature".into(),
            candidates: vec![
                BestOfNCandidateSpec {
                    label: "Claude".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: Some("high".into()),
                },
                BestOfNCandidateSpec {
                    label: "Codex".into(),
                    provider: ProviderKind::Codex,
                    model: None,
                    effort: None,
                },
            ],
            mode: SessionMode::AcceptEdits,
            verify_command: Some("cargo test".into()),
        })),
        WireMessage::ListWorkflowRuns {
            request_id: req_id,
            include_completed: true,
        },
        WireMessage::CancelWorkflowRun {
            request_id: req_id,
            run_id: "wf_abc".into(),
        },
        WireMessage::SelectBestOfNWinner {
            request_id: req_id,
            run_id: "wf_abc".into(),
            winner_step_id: "cand_1".into(),
            apply_to_workspace: true,
        },
        WireMessage::WorkflowRunUpdated {
            request_id: req_id,
            run: Box::new(run.clone()),
        },
        WireMessage::WorkflowRunsSnapshot {
            request_id: req_id,
            runs: vec![run.clone()],
        },
        WireMessage::WorkflowRunEvent { run: Box::new(run) },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode workflow wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode workflow wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn im_channels_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let ch = ImChannelRecord {
        channel_id: "im_lark_01".into(),
        name: "Feishu Eng".into(),
        platform: ImPlatform::Lark,
        enabled: true,
        transport_mode: ImTransportMode::LongConnection,
        status: ImConnectionStatus::Connected,
        status_message: Some("Connected (WS)".into()),
        webhook_path: "/im/lark/im_lark_01".into(),
        app_id: Some("cli_12345".into()),
        has_primary_secret: true,
        has_signing_secret: true,
        has_app_token: false,
        masked_primary_secret: Some("••••9999".into()),
        masked_signing_secret: Some("••••8888".into()),
        masked_app_token: None,
        public_key: None,
        allowed_chat_ids: vec!["oc_1".into()],
        allowed_user_ids: vec!["ou_1".into()],
        default_workspace_cwd: "/workspace/orbit".into(),
        default_provider: ProviderKind::ClaudeCode,
        default_mode: SessionMode::Default,
        forward_approvals: true,
        routing_mode: ImRoutingMode::PerThreadAgent,
        router_mirror_policy: RouterImMirrorPolicy::MilestonesAndApprovals,
        message_count: 5,
        last_activity_at_ms: Some(1_760_000_005_000),
        created_at_ms: 1_760_000_000_000,
        updated_at_ms: 1_760_000_005_000,
    };
    let binding = ImThreadBinding {
        channel_id: "im_lark_01".into(),
        external_chat_id: "oc_1".into(),
        external_thread_id: "om_root".into(),
        agent_id: "ag_1".into(),
        updated_at_ms: 1_760_000_005_000,
    };
    let messages = vec![
        WireMessage::ListImChannels { request_id: req_id },
        WireMessage::ImChannelsSnapshot {
            request_id: req_id,
            channels: vec![ch],
            bindings: vec![binding],
            base_webhook_url: "http://127.0.0.1:7788".into(),
        },
        WireMessage::UpsertImChannel(Box::new(UpsertImChannelRequest {
            request_id: req_id,
            channel_id: Some("im_lark_01".into()),
            name: "Feishu Eng".into(),
            platform: ImPlatform::Lark,
            enabled: true,
            transport_mode: ImTransportMode::LongConnection,
            app_id: Some("cli_12345".into()),
            primary_secret: None,
            signing_secret: None,
            app_token: None,
            public_key: None,
            keep_existing_secrets: true,
            allowed_chat_ids: vec!["oc_1".into()],
            allowed_user_ids: vec!["ou_1".into()],
            default_workspace_cwd: "/workspace/orbit".into(),
            default_provider: ProviderKind::ClaudeCode,
            default_mode: SessionMode::Default,
            forward_approvals: true,
            routing_mode: ImRoutingMode::PersonalRouter,
            router_mirror_policy: RouterImMirrorPolicy::MilestonesAndApprovals,
        })),
        WireMessage::DeleteImChannel {
            request_id: req_id,
            channel_id: "im_lark_01".into(),
        },
        WireMessage::TestImChannel {
            request_id: req_id,
            channel_id: "im_lark_01".into(),
            target_chat_id: "oc_1".into(),
            message: "Orbit test".into(),
        },
        WireMessage::ImChannelTestResponse {
            request_id: req_id,
            ok: true,
            detail: "Delivered".into(),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode im_channels wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode im_channels wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn push_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let device = PushDeviceRecord {
        device_id: "ios_1".into(),
        platform: PushPlatform::Apns,
        device_name: "Jess iPhone".into(),
        masked_token: "••••abcdef".into(),
        sandbox: false,
        enabled: true,
        last_delivered_at_ms: Some(1_760_000_005_000),
        last_error: None,
        registered_at_ms: 1_760_000_000_000,
        updated_at_ms: 1_760_000_005_000,
    };
    let prefs = PushPreferences {
        push_gateway_url: Some("https://push.orbit.example/v1/dispatch".into()),
        has_gateway_auth_token: true,
        ..PushPreferences::default()
    };
    let messages = vec![
        WireMessage::RegisterPushDevice {
            request_id: req_id,
            device_id: "ios_1".into(),
            platform: PushPlatform::Apns,
            device_name: "Jess iPhone".into(),
            device_token: "apns_token_123456abcdef".into(),
            live_activity_token: None,
            sandbox: false,
        },
        WireMessage::UnregisterPushDevice {
            request_id: req_id,
            device_id: "ios_1".into(),
        },
        WireMessage::ListPushDevices { request_id: req_id },
        WireMessage::UpdatePushPreferences {
            request_id: req_id,
            preferences: prefs.clone(),
            gateway_auth_token: Some("secret_token".into()),
            keep_existing_gateway_token: false,
        },
        WireMessage::PushDevicesSnapshot {
            request_id: req_id,
            devices: vec![device],
            preferences: prefs,
        },
        WireMessage::TestPushNotification {
            request_id: req_id,
            device_id: Some("ios_1".into()),
        },
        WireMessage::PushTestResponse {
            request_id: req_id,
            attempted: 1,
            delivered: 1,
            detail: "Delivered to 1/1 devices".into(),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode push wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode push wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }
}

#[test]
fn git_write_wire_messages_roundtrip() {
    let req_id = Uuid::new_v4();
    let sample_status = GitStatusSnapshot {
        cwd: "/workspace/repo".into(),
        is_git_repo: true,
        branch: Some("feat/git-write".into()),
        upstream: Some("origin/feat/git-write".into()),
        ahead: 1,
        behind: 0,
        files: vec![GitFileEntry {
            path: "src/lib.rs".into(),
            status: "M".into(),
            staged: true,
            untracked: false,
        }],
        nested_git_repos: Vec::new(),
        repo_prefix: Some(String::new()),
        repo_root: Some("/workspace/repo".into()),
    };
    let commit_res = GitCommitResult {
        commit_sha: "0123456789abcdef0123456789abcdef01234567".into(),
        short_sha: "0123456".into(),
        summary: "feat: add safe git write backend".into(),
        branch: Some("feat/git-write".into()),
    };
    let push_res = GitPushResult {
        remote: "origin".into(),
        branch: "feat/git-write".into(),
        output: "To origin\n * [new branch] feat/git-write -> feat/git-write".into(),
    };
    let pr_res = GitCreatePrResult {
        url: "https://github.com/orbit-ai/orbit/pull/42".into(),
        number: Some(42),
        title: "Safe Git Write Backend".into(),
    };
    let messages = vec![
        WireMessage::GitStageFiles {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            paths: vec!["src/lib.rs".into()],
            all: false,
        },
        WireMessage::GitUnstageFiles {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            paths: Vec::new(),
            all: true,
        },
        WireMessage::GitApplyHunk {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            patch: "--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1,1 +1,2 @@\n fn a() {}\n+fn b() {}\n"
                .into(),
            reverse: false,
            cached: true,
        },
        WireMessage::GitDiscardFiles {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            paths: vec!["src/lib.rs".into(), "scratch.txt".into()],
            include_untracked: true,
        },
        WireMessage::GitCommit {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            message: "feat: safe git commit\n\nWith $special `chars`".into(),
            amend: false,
        },
        WireMessage::GitPush {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            remote: Some("origin".into()),
            branch: Some("feat/git-write".into()),
            set_upstream: true,
        },
        WireMessage::GitCreatePr {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            title: "Safe Git Write Backend".into(),
            body: "## Summary\n- Adds git write RPCs".into(),
            base: Some("main".into()),
            draft: true,
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            result: Box::new(GitMutationOutcome::FilesStaged {
                paths: vec!["src/lib.rs".into()],
                all: false,
            }),
            status: Some(Box::new(sample_status.clone())),
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            result: Box::new(GitMutationOutcome::Committed(commit_res)),
            status: Some(Box::new(sample_status.clone())),
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            result: Box::new(GitMutationOutcome::Pushed(push_res)),
            status: None,
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/workspace/repo".into(),
            result: Box::new(GitMutationOutcome::PrCreated(pr_res)),
            status: Some(Box::new(sample_status)),
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode git write wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode git write wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }

    // Verify internally tagged JSON shape for TypeScript parity
    let committed_json = serde_json::to_value(GitMutationOutcome::Committed(GitCommitResult {
        commit_sha: "abc".into(),
        short_sha: "abc".into(),
        summary: "hi".into(),
        branch: Some("main".into()),
    }))
    .expect("serialize committed outcome");
    assert_eq!(committed_json["kind"], "committed");
    assert_eq!(committed_json["commit_sha"], "abc");
    assert_eq!(committed_json["branch"], "main");
}

#[test]
fn git_collab_wire_messages_roundtrip_and_preserve_json_shapes() {
    let req_id = Uuid::new_v4();
    let stash_list = GitStashListResult {
        entries: vec![GitStashEntry {
            stash_ref: "stash@{0}".into(),
            index: 0,
            branch: Some("feat/git-collab".into()),
            message: "WIP savepoint".into(),
            oid: Some("1234abcdef1234abcdef1234abcdef1234abcdef".into()),
            short_sha: Some("1234abc".into()),
            created_at: Some("2026-11-24T12:00:00Z".into()),
        }],
    };
    let rebase_status = GitRebaseStatus {
        in_progress: true,
        kind: GitRebaseKind::Merge,
        current_step: Some(2),
        total_steps: Some(4),
        head_name: Some("feat/git-collab".into()),
        onto: Some("main".into()),
        stopped_message: Some("feat: add conflict parser".into()),
        conflicted_files: vec!["src/lib.rs".into()],
        merge_in_progress: false,
        cherry_pick_in_progress: false,
    };
    let conflict_list = GitConflictListResult {
        files: vec![GitConflictFile {
            path: "src/lib.rs".into(),
            blocks: vec![GitConflictBlock {
                index: 0,
                start_line: 10,
                end_line: 18,
                ours_label: "HEAD".into(),
                base_label: Some("base".into()),
                theirs_label: "feat/other".into(),
                ours: "let x = 1;".into(),
                base: Some("let x = 0;".into()),
                theirs: "let x = 2;".into(),
                context_before: vec!["fn main() {".into()],
                context_after: vec!["}".into()],
            }],
            is_binary: false,
            unmerged_in_index: true,
            total_blocks: 1,
            content_sha256: Some("a".repeat(64)),
        }],
    };
    let pr_status = GitPrStatus {
        availability: GitPrAvailability::Available,
        reason: None,
        number: Some(99),
        title: Some("Deep Git Collaboration Loop".into()),
        url: Some("https://github.com/danielgaoyy/orbit/pull/99".into()),
        state: Some("OPEN".into()),
        is_draft: false,
        mergeable: Some("MERGEABLE".into()),
        review_decision: Some("CHANGES_REQUESTED".into()),
        head_ref: Some("feat/git-collab".into()),
        base_ref: Some("main".into()),
        checks: vec![GitPrCheckItem {
            name: "cargo test".into(),
            state: GitCiCheckState::Failing,
            workflow: Some("CI".into()),
            raw_status: Some("COMPLETED".into()),
            raw_conclusion: Some("FAILURE".into()),
            details_url: Some("https://github.com/danielgaoyy/orbit/actions/runs/1".into()),
        }],
        passing_checks: 3,
        failing_checks: 1,
        pending_checks: 0,
        review_comments: vec![GitPrReviewComment {
            id: "c1".into(),
            author: "reviewer".into(),
            body: "Please handle CRLF line endings.".into(),
            path: Some("crates/orbit-daemon/src/git_collab.rs".into()),
            line: Some(42),
            start_line: Some(38),
            url: Some("https://github.com/danielgaoyy/orbit/pull/99#discussion_r1".into()),
            created_at: Some("2026-11-24T12:10:00Z".into()),
            is_resolved: false,
            is_outdated: false,
            kind: "review_thread".into(),
        }],
        unresolved_comment_count: 1,
    };
    let commit_msg = GitGeneratedCommitMessage {
        message: "feat(daemon): add git_collab module\n\n- Add git_collab.rs (+120/-0)".into(),
        subject: "feat(daemon): add git_collab module".into(),
        body: Some("- Add git_collab.rs (+120/-0)".into()),
        commit_type: "feat".into(),
        scope: Some("daemon".into()),
        diff_source: "staged".into(),
        files_analyzed: 1,
        generator: "deterministic".into(),
    };

    let messages = vec![
        WireMessage::GitStashList {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitStashPush {
            request_id: req_id,
            cwd: "/repo".into(),
            message: Some("checkpoint".into()),
            include_untracked: true,
        },
        WireMessage::GitStashApply {
            request_id: req_id,
            cwd: "/repo".into(),
            stash_ref: "stash@{0}".into(),
            expected_oid: Some("1234abcdef1234abcdef1234abcdef1234abcdef".into()),
        },
        WireMessage::GitStashPop {
            request_id: req_id,
            cwd: "/repo".into(),
            stash_ref: "stash@{0}".into(),
            expected_oid: Some("1234abcdef1234abcdef1234abcdef1234abcdef".into()),
        },
        WireMessage::GitStashDrop {
            request_id: req_id,
            cwd: "/repo".into(),
            stash_ref: "stash@{0}".into(),
            expected_oid: Some("1234abcdef1234abcdef1234abcdef1234abcdef".into()),
        },
        WireMessage::GitRebaseStatus {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitRebaseStart {
            request_id: req_id,
            cwd: "/repo".into(),
            onto_ref: "origin/main".into(),
        },
        WireMessage::GitRebaseContinue {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitRebaseAbort {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitRebaseSkip {
            request_id: req_id,
            cwd: "/repo".into(),
            expected_step: Some(2),
        },
        WireMessage::GitListConflicts {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitResolveConflict {
            request_id: req_id,
            cwd: "/repo".into(),
            path: "src/lib.rs".into(),
            block_index: Some(0),
            resolution: GitConflictResolution::ManualContent {
                content: "let x = 3;".into(),
            },
            auto_stage: true,
            expected_sha256: Some("a".repeat(64)),
        },
        WireMessage::GitPrStatus {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitGenerateCommitMessage {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitListBranches {
            request_id: req_id,
            cwd: "/repo".into(),
        },
        WireMessage::GitCheckoutBranch {
            request_id: req_id,
            cwd: "/repo".into(),
            branch: "feat/branch-picker".into(),
            create: true,
            start_point: Some("main".into()),
        },
        WireMessage::GitBranchCheckedOut {
            request_id: req_id,
            cwd: "/repo".into(),
            result: Box::new(GitCheckoutBranchResult {
                branch: "feat/branch-picker".into(),
                created: true,
                previous_branch: Some("main".into()),
            }),
            status: None,
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::Branches(GitBranchListResult {
                current_branch: Some("main".into()),
                detached_head: false,
                is_worktree: false,
                branches: vec![GitBranchInfo {
                    name: "main".into(),
                    is_current: true,
                    is_remote: false,
                    upstream: Some("origin/main".into()),
                    commit_sha: Some("abc1234".into()),
                    committer_date: Some("2026-12-11T12:00:00Z".into()),
                    checked_out_worktree_path: None,
                }],
            })),
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::StashList(stash_list)),
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::RebaseStatus(rebase_status.clone())),
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::ConflictList(conflict_list)),
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::PrStatus(pr_status)),
        },
        WireMessage::GitCollabResponse {
            request_id: req_id,
            cwd: "/repo".into(),
            payload: Box::new(GitCollabQueryResult::CommitMessage(commit_msg)),
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/repo".into(),
            result: Box::new(GitMutationOutcome::StashMutated(GitStashMutationResult {
                action: "push".into(),
                stash_ref: Some("stash@{0}".into()),
                summary: "Saved working tree".into(),
                had_conflicts: false,
            })),
            status: None,
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/repo".into(),
            result: Box::new(GitMutationOutcome::RebaseAction(GitRebaseActionResult {
                action: "start".into(),
                status: rebase_status,
                summary: "Paused on conflicts".into(),
            })),
            status: None,
        },
        WireMessage::GitMutationResult {
            request_id: req_id,
            cwd: "/repo".into(),
            result: Box::new(GitMutationOutcome::ConflictResolved(
                GitResolveConflictResult {
                    path: "src/lib.rs".into(),
                    remaining_blocks: 0,
                    staged: true,
                    summary: "Resolved and staged src/lib.rs".into(),
                },
            )),
            status: None,
        },
    ];

    for msg in messages {
        let encoded = msg.encode_zstd(3).expect("encode git collab wire msg");
        let decoded = WireMessage::decode_zstd(&encoded).expect("decode git collab wire msg");
        assert_eq!(
            serde_json::to_value(&msg).expect("orig"),
            serde_json::to_value(&decoded).expect("decoded")
        );
    }

    let res_json = serde_json::to_value(GitConflictResolution::ManualContent {
        content: "merged".into(),
    })
    .expect("serialize resolution");
    assert_eq!(res_json["strategy"], "manual_content");
    assert_eq!(res_json["content"], "merged");
}

#[test]
fn github_repo_validation_accepts_valid_slugs_and_rejects_traversal_or_injection() {
    for valid in [
        DEFAULT_GITHUB_REPO,
        "my-org/orbit",
        "Org_123/orbit.rs",
        "a/b",
        "foo.bar/baz-qux_9",
    ] {
        assert!(
            is_valid_github_repo(valid),
            "expected valid github repo slug `{valid}`"
        );
    }

    let overlong = format!("{}/orbit", "a".repeat(101));
    for invalid in [
        "",
        "orbit",
        "/orbit",
        "owner/",
        "owner/repo/extra",
        "../orbit",
        "owner/..",
        "owner/a..b",
        "a..b/orbit",
        "./orbit",
        "owner/.",
        "owner/repo?foo=bar",
        "owner/repo#frag",
        "owner/repo;id",
        "owner/repo | sh",
        "owner/repo\n",
        " owner/repo",
        "owner/repo ",
        "owner/repo\0",
        "https://github.com/danielgaoyy/orbit",
        "owner/örbit",
        overlong.as_str(),
    ] {
        assert!(
            !is_valid_github_repo(invalid),
            "expected invalid github repo slug `{invalid:?}` to be rejected"
        );
    }
}

#[test]
fn github_repo_resolution_precedence_and_fallback() {
    assert_eq!(
        resolve_github_repo_from(Some("fork-org/orbit"), Some("compile-org/orbit")),
        "fork-org/orbit"
    );
    assert_eq!(
        resolve_github_repo_from(Some("../evil"), Some("compile-org/orbit")),
        "compile-org/orbit"
    );
    assert_eq!(
        resolve_github_repo_from(None, Some("compile-org/orbit.v2")),
        "compile-org/orbit.v2"
    );
    assert_eq!(
        resolve_github_repo_from(Some("bad slug"), Some("also/../bad")),
        DEFAULT_GITHUB_REPO
    );
    assert_eq!(resolve_github_repo_from(None, None), DEFAULT_GITHUB_REPO);

    let effective = configured_github_repo();
    assert!(
        is_valid_github_repo(&effective),
        "configured_github_repo() must always return a valid slug, got `{effective}`"
    );
}

#[test]
fn agent_message_delivery_status_and_interrupt_preserve_queue_roundtrip_and_compat() {
    let legacy_agent_msg = serde_json::json!({
        "type": "agent_message",
        "message_id": "am_legacy",
        "kind": "finish_notification",
        "source_agent_id": "ag_child",
        "text": "Done"
    });
    let decoded_legacy: TimelinePayload =
        serde_json::from_value(legacy_agent_msg).expect("deserialize legacy AgentMessage");
    match decoded_legacy {
        TimelinePayload::AgentMessage {
            delivery_status,
            delivery_turn_id,
            blocking_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } => {
            assert!(delivery_status.is_none());
            assert!(delivery_turn_id.is_none());
            assert!(blocking_turn_id.is_none());
            assert!(queued_at_ms.is_none());
            assert!(dispatched_at_ms.is_none());
            assert!(settled_at_ms.is_none());
        }
        other => panic!("unexpected payload: {other:?}"),
    }

    let updated = TimelinePayload::AgentMessageDeliveryUpdated {
        message_id: "am_1".into(),
        status: AgentMessageDeliveryStatus::Dispatched,
        delivery_turn_id: Some("turn_2".into()),
        blocking_turn_id: None,
        timestamp_ms: 1_732_400_000_000,
    };
    let roundtrip: TimelinePayload =
        serde_json::from_str(&serde_json::to_string(&updated).expect("ser")).expect("de");
    match roundtrip {
        TimelinePayload::AgentMessageDeliveryUpdated {
            message_id,
            status,
            delivery_turn_id,
            blocking_turn_id,
            timestamp_ms,
        } => {
            assert_eq!(message_id, "am_1");
            assert_eq!(status, AgentMessageDeliveryStatus::Dispatched);
            assert_eq!(delivery_turn_id.as_deref(), Some("turn_2"));
            assert!(blocking_turn_id.is_none());
            assert_eq!(timestamp_ms, 1_732_400_000_000);
        }
        other => panic!("unexpected payload: {other:?}"),
    }

    let req_id = Uuid::new_v4();
    let legacy_interrupt = serde_json::json!({
        "op": "interrupt_turn",
        "request_id": req_id,
        "agent_id": "ag_p"
    });
    let parsed_legacy_int: WireMessage =
        serde_json::from_value(legacy_interrupt).expect("deserialize legacy InterruptTurn");
    match parsed_legacy_int {
        WireMessage::InterruptTurn { preserve_queue, .. } => assert!(!preserve_queue),
        other => panic!("unexpected wire: {other:?}"),
    }

    let continue_wire = WireMessage::InterruptTurn {
        request_id: req_id,
        agent_id: "ag_p".into(),
        preserve_queue: true,
    };
    let encoded = serde_json::to_string(&continue_wire).expect("ser interrupt");
    assert!(encoded.contains("\"preserve_queue\":true"));
    let decoded_wire: WireMessage = serde_json::from_str(&encoded).expect("de interrupt");
    match decoded_wire {
        WireMessage::InterruptTurn { preserve_queue, .. } => assert!(preserve_queue),
        other => panic!("unexpected wire: {other:?}"),
    }
}

#[test]
fn merge_tool_call_payload_preserves_rich_detail_on_placeholder_result() {
    let rich = TimelinePayload::ToolCall {
        call_id: "toolu_123".into(),
        status: ToolCallStatus::Running,
        detail: ToolCallDetail::Shell {
            command: "cargo test --lib".into(),
            cwd: Some("/workspace/repo".into()),
            exit_code: None,
            output_preview: None,
        },
        background_task: None,
    };
    let placeholder_result = TimelinePayload::ToolCall {
        call_id: "toolu_123".into(),
        status: ToolCallStatus::Completed,
        detail: ToolCallDetail::Generic {
            tool_name: "tool".into(),
            arguments_json: serde_json::json!({
                "output_preview": "test result: ok. 12 passed"
            })
            .to_string(),
        },
        background_task: None,
    };

    let merged = merge_tool_call_payload(rich, placeholder_result);
    match merged {
        TimelinePayload::ToolCall {
            call_id,
            status,
            detail:
                ToolCallDetail::Shell {
                    command,
                    cwd,
                    exit_code,
                    output_preview,
                },
            ..
        } => {
            assert_eq!(call_id, "toolu_123");
            assert_eq!(status, ToolCallStatus::Completed);
            assert_eq!(command, "cargo test --lib");
            assert_eq!(cwd.as_deref(), Some("/workspace/repo"));
            assert_eq!(exit_code, Some(0));
            assert_eq!(
                output_preview.as_deref(),
                Some("test result: ok. 12 passed")
            );
        }
        other => panic!("expected preserved Shell detail, got {other:?}"),
    }
}

#[test]
fn scoped_mesh_wire_messages_legacy_and_roundtrip() {
    // Legacy Hello without mesh_id/mesh_hosts still deserializes
    let legacy_hello: WireMessage = serde_json::from_str(
        r#"{"op":"hello","client_id":"c1","client_name":"client","protocol_version":4}"#,
    )
    .expect("legacy hello");
    match legacy_hello {
        WireMessage::Hello {
            mesh_id,
            mesh_hosts,
            ..
        } => {
            assert!(mesh_id.is_none());
            assert!(mesh_hosts.is_none());
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    // Legacy ListConnectedHosts / AddConnectedHost / CreateSchedule still deserialize
    let req_id = Uuid::new_v4();
    let legacy_list: WireMessage = serde_json::from_str(&format!(
        r#"{{"op":"list_connected_hosts","request_id":"{req_id}"}}"#
    ))
    .expect("legacy list_connected_hosts");
    assert!(matches!(
        legacy_list,
        WireMessage::ListConnectedHosts { mesh_id: None, .. }
    ));

    let legacy_add: WireMessage = serde_json::from_str(&format!(
        r#"{{"op":"add_connected_host","request_id":"{req_id}","pairing_uri":"orbit://pair/x"}}"#
    ))
    .expect("legacy add_connected_host");
    assert!(matches!(
        legacy_add,
        WireMessage::AddConnectedHost {
            mesh_id: None,
            token_id: None,
            ..
        }
    ));

    // Roundtrip SyncMeshMembers & IssueMeshToken over zstd
    let sync_msg = WireMessage::SyncMeshMembers {
        request_id: req_id,
        mesh_id: "mesh_alice".into(),
        members: vec![MeshMemberSpec {
            host_id: "host_spark".into(),
            label: "Spark".into(),
            daemon_pubkey_b64: "pk".into(),
            direct_endpoints: vec!["ws://10.0.0.2:6868/ws".into()],
            relay_url: Some("wss://relay.example.com".into()),
            auth_secret: "tok_secret".into(),
            token_id: Some("mt_1".into()),
            ssh_alias: None,
            remote_daemon_port: Some(6868),
            hostname: Some("spark".into()),
            available_providers: vec![ProviderKind::ClaudeCode],
            updated_at_ms: 1_760_000_000_000,
        }],
        removed_hosts: HashMap::from([("host_old".into(), 1_759_000_000_000)]),
    };
    let encoded = sync_msg.encode_zstd(3).expect("encode SyncMeshMembers");
    match WireMessage::decode_zstd(&encoded).expect("decode SyncMeshMembers") {
        WireMessage::SyncMeshMembers {
            mesh_id,
            members,
            removed_hosts,
            ..
        } => {
            assert_eq!(mesh_id, "mesh_alice");
            assert_eq!(members.len(), 1);
            assert_eq!(members[0].token_id.as_deref(), Some("mt_1"));
            assert_eq!(removed_hosts.get("host_old"), Some(&1_759_000_000_000));
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let issue_msg = WireMessage::IssueMeshToken {
        request_id: req_id,
        mesh_id: "mesh_alice".into(),
        peer_host_id: "host_devbox".into(),
        label: Some("Devbox peer".into()),
        allowed_host_ids: vec!["host_spark".into()],
        ttl_secs: Some(3600),
    };
    let encoded_issue = issue_msg.encode_zstd(3).expect("encode IssueMeshToken");
    assert!(matches!(
        WireMessage::decode_zstd(&encoded_issue).expect("decode IssueMeshToken"),
        WireMessage::IssueMeshToken { mesh_id, peer_host_id, .. }
        if mesh_id == "mesh_alice" && peer_host_id == "host_devbox"
    ));
}

#[test]
fn wire_message_size_is_bounded_below_160_bytes() {
    let sz = std::mem::size_of::<WireMessage>();
    assert!(
        sz <= 160,
        "WireMessage stack footprint regressed to {sz} bytes (expected <= 160 bytes; box heavy payloads)"
    );
}

#[test]
fn boxed_wire_variants_preserve_exact_flat_json_wire_format() {
    let req_id = Uuid::new_v4();

    // 1. VoiceConfigState uses `#[serde(flatten)] state: Box<VoiceConfigState>`
    let voice_state = WireMessage::VoiceConfigState {
        request_id: req_id,
        state: Box::new(VoiceConfigState {
            config: VoiceConfig::default(),
            models: Vec::new(),
            capabilities: VoiceHostCapabilities {
                local_whisper: false,
                local_sense_voice: false,
                local_kokoro: false,
                system_native_tts: false,
                system_client_fallback: true,
            },
        }),
    };
    let voice_json = serde_json::to_value(&voice_state).expect("serialize VoiceConfigState");
    assert_eq!(voice_json["op"], "voice_config_state");
    assert_eq!(voice_json["request_id"], req_id.to_string());
    assert!(voice_json.get("config").is_some(), "flattened config key");
    assert!(voice_json.get("state").is_none(), "must stay flattened");
    let voice_rt: WireMessage =
        serde_json::from_value(voice_json.clone()).expect("deserialize VoiceConfigState");
    assert_eq!(
        serde_json::to_value(&voice_rt).expect("reserialize VoiceConfigState"),
        voice_json
    );

    // 2. MergeHostClientUiPrefs uses `prefs: Box<ClientUiPrefsState>`
    let mut prefs = ClientUiPrefsState::default();
    prefs.apply_patch(
        ClientUiPreferencesPatch {
            theme_mode: Some("dark".into()),
            ..Default::default()
        },
        1234,
        false,
    );
    let merge_prefs = WireMessage::MergeHostClientUiPrefs {
        request_id: req_id,
        prefs: Box::new(prefs),
    };
    let merge_json = serde_json::to_value(&merge_prefs).expect("serialize MergeHostClientUiPrefs");
    assert_eq!(merge_json["op"], "merge_host_client_ui_prefs");
    assert_eq!(merge_json["prefs"]["theme_mode"]["value"], "dark");
    let merge_rt: WireMessage =
        serde_json::from_value(merge_json.clone()).expect("deserialize MergeHostClientUiPrefs");
    assert_eq!(
        serde_json::to_value(&merge_rt).expect("reserialize MergeHostClientUiPrefs"),
        merge_json
    );

    // 3. All 17 tuple-boxed variants serialize identically to flat internally-tagged struct variants
    let boxed_cases: Vec<(&str, WireMessage)> = vec![
        (
            "create_agent",
            WireMessage::CreateAgent(Box::new(CreateAgentRequest {
                request_id: req_id,
                cwd: "/repo".into(),
                extra_dirs: Vec::new(),
                title: Some("t".into()),
                provider: ProviderKind::Codex,
                model: None,
                effort: None,
                mode: SessionMode::AcceptEdits,
                initial_prompt: "hi".into(),
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree: false,
                workspace_id: None,
                parent_agent_id: None,
                parent_host_id: None,
                parent_title: None,
                profile_id: None,
                background: false,
                auto_archive: false,
                notify_on_finish: None,
                idempotency_key: None,
                base_ref: None,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch: None,
                handle: None,
                auto_cluster: None,
                fast_mode: None,
                acp_agent_id: None,
                labels: HashMap::new(),
                mesh_scope: None,
                max_duration_secs: None,
                command_invocation: None,
            })),
        ),
        (
            "send_prompt",
            WireMessage::SendPrompt(Box::new(SendPromptRequest {
                request_id: req_id,
                agent_id: "ag_1".into(),
                prompt: "hello".into(),
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: ActiveTurnBehavior::Queue,
                message_id: None,
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
                command_invocation: None,
            })),
        ),
        (
            "create_workspace",
            WireMessage::CreateWorkspace(Box::new(CreateWorkspaceRequest {
                request_id: req_id,
                source_cwd: "/repo".into(),
                title: Some("ws".into()),
                worktree_branch: None,
                base_ref: None,
                isolation: WorkspaceIsolation::Local,
                worktree_mode: WorktreeCreateMode::BranchOff,
                pr_number: None,
                parent_workspace_id: None,
                background: false,
                idempotency_key: None,
                is_curated: Some(true),
                mission_goal: None,
                project_root: None,
            })),
        ),
        (
            "create_schedule",
            WireMessage::CreateSchedule(Box::new(CreateScheduleRequest {
                request_id: req_id,
                name: "nightly".into(),
                cron_expr: "0 0 * * *".into(),
                timezone: None,
                prompt: "check".into(),
                target: ScheduleTarget::ExistingAgent {
                    agent_id: "ag_1".into(),
                },
                max_runs: None,
                expires_at: None,
                created_by_agent: None,
                mesh_scope: None,
            })),
        ),
        (
            "update_schedule",
            WireMessage::UpdateSchedule(Box::new(UpdateScheduleRequest {
                request_id: req_id,
                schedule_id: "sch_1".into(),
                name: Some("updated".into()),
                cron_expr: None,
                timezone: None,
                prompt: None,
                max_runs: None,
                expires_at: None,
                archive_on_finish: None,
            })),
        ),
        (
            "upsert_project_memory",
            WireMessage::UpsertProjectMemory(Box::new(UpsertProjectMemoryRequest {
                request_id: req_id,
                cwd: "/repo".into(),
                id: None,
                title: "note".into(),
                content: "body".into(),
                category: MemoryCategory::Architecture,
                status: Some(MemoryStatus::Confirmed),
                file_paths: Vec::new(),
                tags: Vec::new(),
            })),
        ),
        (
            "upsert_managed_skill",
            WireMessage::UpsertManagedSkill(Box::new(UpsertManagedSkillRequest {
                request_id: req_id,
                scope: SkillWriteScope::User,
                cwd: None,
                slug: "demo".into(),
                name: "Demo".into(),
                description: "desc".into(),
                content: "# Demo".into(),
                enabled: true,
                expected_etag: None,
                create_only: false,
            })),
        ),
        (
            "workspace_file_content_response",
            WireMessage::WorkspaceFileContentResponse(Box::new(
                WorkspaceFileContentResponsePayload {
                    request_id: req_id,
                    cwd: "/repo".into(),
                    path: "a.rs".into(),
                    resolved_path: "/repo/a.rs".into(),
                    content_kind: "text".into(),
                    mime_type: None,
                    content: "fn a() {}".into(),
                    size_bytes: 9,
                    truncated: false,
                    etag: None,
                    mtime_unix_ms: None,
                    writable: true,
                    line_ending: None,
                    offset_bytes: 0,
                    next_offset_bytes: 9,
                    etag_mismatch: false,
                },
            )),
        ),
    ];

    for (expected_op, msg) in boxed_cases {
        let json = serde_json::to_value(&msg).expect("serialize boxed variant");
        assert_eq!(json["op"], expected_op);
        assert_eq!(json["request_id"], req_id.to_string());
        let decoded: WireMessage = serde_json::from_value(json.clone()).expect("deserialize");
        assert_eq!(serde_json::to_value(&decoded).expect("reserialize"), json);
        let zstd = msg.encode_zstd(3).expect("zstd encode");
        let zstd_decoded = WireMessage::decode_zstd(&zstd).expect("zstd decode");
        assert_eq!(
            serde_json::to_value(&zstd_decoded).expect("zstd reserialize"),
            json
        );
    }
}

#[test]
fn wire_message_response_request_id_categorizes_responses_requests_and_streams() {
    let req_id = Uuid::new_v4();

    // Terminal responses with required `request_id: Uuid`
    assert_eq!(
        WireMessage::Ack { request_id: req_id }.response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::AgentsSnapshot {
            request_id: req_id,
            agents: Vec::new(),
        }
        .response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::WorkspacesSnapshot {
            request_id: req_id,
            workspaces: Vec::new(),
        }
        .response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::WorkspaceFileContentResponse(Box::new(WorkspaceFileContentResponsePayload {
            request_id: req_id,
            cwd: "/repo".into(),
            path: "a.rs".into(),
            resolved_path: "/repo/a.rs".into(),
            content_kind: "text".into(),
            mime_type: None,
            content: String::new(),
            size_bytes: 0,
            truncated: false,
            etag: None,
            mtime_unix_ms: None,
            writable: true,
            line_ending: None,
            offset_bytes: 0,
            next_offset_bytes: 0,
            etag_mismatch: false,
        }))
        .response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::ControlOperationStatus {
            request_id: req_id,
            status: ControlOperationStatusView {
                found: true,
                op_id: "ctrl_1".into(),
                agent_id: None,
                aggregate_status: "applied".into(),
                error: None,
                items: Vec::new(),
            },
        }
        .response_request_id(),
        Some(req_id)
    );

    // Optional-request_id responses and RpcError
    assert_eq!(
        WireMessage::RpcError {
            request_id: Some(req_id),
            code: "err".into(),
            message: "boom".into(),
        }
        .response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::RpcError {
            request_id: None,
            code: "err".into(),
            message: "unsolicited".into(),
        }
        .response_request_id(),
        None
    );
    assert_eq!(
        WireMessage::QuotaReport {
            request_id: Some(req_id),
            snapshots: Vec::new(),
        }
        .response_request_id(),
        Some(req_id)
    );
    let legacy_unauth: ProviderQuotaSnapshot = serde_json::from_str(
        r#"{
            "provider": "claude_code",
            "account_label": null,
            "windows": [],
            "credits_remaining": null,
            "error": "Claude OAuth credentials not found",
            "updated_at": "2026-12-11T00:00:00Z"
        }"#,
    )
    .expect("deserialize legacy quota snapshot");
    assert_eq!(legacy_unauth.status, None);
    assert_eq!(
        legacy_unauth.effective_status(),
        QuotaProbeStatus::Unauthenticated
    );
    let legacy_json = serde_json::to_string(&legacy_unauth).expect("serialize legacy");
    assert!(!legacy_json.contains("\"status\""));

    let legacy_api_key: ProviderQuotaSnapshot = serde_json::from_str(
        r#"{
            "provider": "codex",
            "account_label": null,
            "windows": [],
            "credits_remaining": null,
            "error": "Codex using API key (no subscription quota)",
            "updated_at": "2026-12-11T00:00:00Z"
        }"#,
    )
    .expect("deserialize legacy api key");
    assert_eq!(
        legacy_api_key.effective_status(),
        QuotaProbeStatus::UnsupportedAuth
    );

    let explicit = ProviderQuotaSnapshot {
        provider: ProviderKind::Antigravity,
        status: Some(QuotaProbeStatus::Error),
        account_slot_id: None,
        account_label: Some("user@example.com".into()),
        windows: Vec::new(),
        credits_remaining: None,
        error: Some("HTTP 429 rate limited".into()),
        updated_at: chrono::Utc::now(),
    };
    let explicit_json = serde_json::to_string(&explicit).expect("serialize explicit");
    assert!(explicit_json.contains(r#""status":"error""#));
    assert_eq!(explicit.effective_status(), QuotaProbeStatus::Error);

    // SideQuestion streaming: intermediate events/deltas return None; terminal Done returns Some
    assert_eq!(
        WireMessage::SideQuestionDelta {
            request_id: req_id,
            text_delta: "chunk".into(),
        }
        .response_request_id(),
        None
    );
    assert_eq!(
        WireMessage::SideQuestionEvent {
            request_id: req_id,
            scope_key: "agent:ag_1".into(),
            side_thread_id: "t1".into(),
            entry_id: "e1".into(),
            event: Box::new(SideQuestionEventPayload::TextDelta {
                text_delta: "chunk".into(),
            }),
        }
        .response_request_id(),
        None
    );
    assert_eq!(
        WireMessage::SideQuestionEvent {
            request_id: req_id,
            scope_key: "agent:ag_1".into(),
            side_thread_id: "t1".into(),
            entry_id: "e1".into(),
            event: Box::new(SideQuestionEventPayload::Done {
                full_text: "answer".into(),
                error: None,
                cancelled: false,
                usage: None,
            }),
        }
        .response_request_id(),
        Some(req_id)
    );
    assert_eq!(
        WireMessage::SideQuestionDone {
            request_id: req_id,
            full_text: "answer".into(),
            error: None,
        }
        .response_request_id(),
        Some(req_id)
    );

    // Client requests & broadcasts must return None
    assert_eq!(
        WireMessage::ListAgents {
            request_id: req_id,
            workspace_id: None,
            include_archived: false,
            include_background: false,
            parent_agent_id: None,
        }
        .response_request_id(),
        None
    );
    assert_eq!(
        WireMessage::AgentDeleted {
            agent_id: "ag_1".into(),
        }
        .response_request_id(),
        None
    );
    assert_eq!(WireMessage::ListComposerDrafts.response_request_id(), None);
}

#[test]
fn task_routing_policy_boxed_wire_variants_preserve_flat_json_and_tier_overrides() {
    let req_id = Uuid::new_v4();
    let mut policy = TaskRoutingPolicy::default_for_10_roles();
    policy.orchestrator_model = Some(ModelRouteOverride {
        provider: ProviderKind::Antigravity,
        model: Some("gemini-4-neon".into()),
        effort: Some(ReasoningEffort::Xhigh),
    });
    policy.executor_model = Some(ModelRouteOverride {
        provider: ProviderKind::Codex,
        model: Some("gpt-6.2-sol".into()),
        effort: Some(ReasoningEffort::Medium),
    });

    for (expected_op, msg) in [
        (
            "update_task_routing_policy",
            WireMessage::UpdateTaskRoutingPolicy {
                request_id: req_id,
                policy: Box::new(policy.clone()),
            },
        ),
        (
            "task_routing_policy_snapshot",
            WireMessage::TaskRoutingPolicySnapshot {
                request_id: req_id,
                policy: Box::new(policy),
                effective_routes: Vec::new(),
                ready_provider_count: 2,
                distinct_family_count: 2,
                recommended_source: None,
            },
        ),
    ] {
        let json = serde_json::to_value(&msg).expect("serialize boxed routing wire msg");
        assert_eq!(json["op"], expected_op);
        assert_eq!(json["request_id"], req_id.to_string());
        assert_eq!(
            json["policy"]["orchestrator_model"]["model"],
            "gemini-4-neon"
        );
        assert_eq!(json["policy"]["executor_model"]["effort"], "medium");
        let decoded: WireMessage = serde_json::from_value(json.clone()).expect("deserialize");
        assert_eq!(serde_json::to_value(&decoded).expect("reserialize"), json);
    }
}

#[test]
fn legacy_wire_messages_and_summaries_deserialize_with_safe_defaults() {
    // Regression guard (PR #130 mixed-version fleet compatibility):
    // Older daemons and older mobile/desktop clients omit newer optional fields.
    // Every added protocol field MUST carry `#[serde(default)]` so mixed-version
    // upgrades never fail JSON deserialization.
    let legacy_hello: WireMessage = serde_json::from_str(
        r#"{"op":"hello","client_id":"legacy-ios","client_name":"iPhone","protocol_version":1}"#,
    )
    .expect("legacy hello");
    assert!(matches!(legacy_hello, WireMessage::Hello { .. }));

    let legacy_send_prompt: WireMessage = serde_json::from_str(
        r#"{"op":"send_prompt","request_id":"00000000-0000-0000-0000-000000000001","agent_id":"ag_1","prompt":"hi"}"#,
    )
    .expect("legacy send_prompt");
    assert!(matches!(legacy_send_prompt, WireMessage::SendPrompt { .. }));

    let legacy_subscribe: WireMessage = serde_json::from_str(
        r#"{"op":"subscribe_timeline","request_id":"00000000-0000-0000-0000-000000000002","agent_id":"ag_1","since_seq":0}"#,
    )
    .expect("legacy subscribe_timeline");
    assert!(matches!(
        legacy_subscribe,
        WireMessage::SubscribeTimeline {
            tail_limit: None,
            ..
        }
    ));

    let legacy_ws: WorkspaceSummary = serde_json::from_str(
        r#"{"workspace_id":"ws_1","cwd":"/tmp/demo","title":"Demo","is_worktree":false,"git_branch":"main","updated_at":"2026-01-01T00:00:00Z"}"#,
    )
    .expect("legacy WorkspaceSummary");
    assert_eq!(legacy_ws.workspace_id, "ws_1");
    assert!(!legacy_ws.background);
    assert!(!legacy_ws.is_curated);

    let legacy_agent: AgentSummary = serde_json::from_str(
        r#"{"agent_id":"ag_1","workspace_id":"ws_1","provider":"codex","cwd":"/tmp/demo","title":"Legacy","model":null,"status":{"state":"idle"},"mode":"default","parent_agent_id":null,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","latest_seq":0}"#,
    )
    .expect("legacy AgentSummary");
    assert_eq!(legacy_agent.agent_id, "ag_1");
    assert!(!legacy_agent.has_pending_async_work);
    assert!(legacy_agent.waiting_on.is_none());
    assert!(legacy_agent.foreground_phase.is_none());
    assert_eq!(legacy_agent.activity_state(), AgentActivityState::Idle);
}

#[test]
fn agent_status_waiting_migrates_legacy_autonomous_wakeup_waiting_sources() {
    let legacy_timer: AgentStatus = serde_json::from_str(
        r#"{"state":"autonomous_wakeup","turn_id":"bgwait_1","source":"waiting:1 timer"}"#,
    )
    .expect("legacy timer waiting");
    assert!(legacy_timer.is_waiting());
    assert!(!legacy_timer.is_foreground_busy());
    assert!(legacy_timer.is_timer_only_waiting());
    assert_eq!(
        legacy_timer.waiting_summary(),
        AgentWaitingSummary {
            timers: 1,
            subagents: 0,
            background_tasks: 0,
            goals: 0,
        }
    );

    let legacy_mixed: AgentStatus = serde_json::from_str(
        r#"{"state":"autonomous_wakeup","turn_id":"bgwait_2","source":"waiting:1 background task, 2 timers, 3 subagents"}"#,
    )
    .expect("legacy mixed waiting");
    assert_eq!(
        legacy_mixed,
        AgentStatus::Waiting {
            turn_id: Some("bgwait_2".into()),
            waiting_on: AgentWaitingSummary {
                timers: 2,
                subagents: 3,
                background_tasks: 1,
                goals: 0,
            },
        }
    );

    let active_wakeup: AgentStatus = serde_json::from_str(
        r#"{"state":"autonomous_wakeup","turn_id":"wakeup_1","source":"background_task"}"#,
    )
    .expect("active wakeup");
    assert!(active_wakeup.is_foreground_busy());
    assert!(!active_wakeup.is_waiting());
    assert_eq!(
        active_wakeup.active_wakeup_source(),
        Some("background_task")
    );

    let native_waiting = AgentStatus::Waiting {
        turn_id: Some("bgwait_3".into()),
        waiting_on: AgentWaitingSummary {
            timers: 1,
            subagents: 2,
            background_tasks: 0,
            goals: 0,
        },
    };
    let encoded = serde_json::to_string(&native_waiting).expect("serialize waiting");
    assert!(encoded.contains(r#""state":"waiting""#));
    let decoded: AgentStatus = serde_json::from_str(&encoded).expect("deserialize waiting");
    assert_eq!(decoded, native_waiting);
}

#[test]
fn resolve_agent_activity_state_enforces_strict_orthogonality() {
    let running = AgentStatus::Running {
        turn_id: "t1".into(),
    };
    assert_eq!(
        resolve_agent_activity_state(&running, Some(ForegroundTurnPhase::Thinking), None, false),
        AgentActivityState::Thinking
    );
    assert_eq!(
        resolve_agent_activity_state(&running, Some(ForegroundTurnPhase::Working), None, false),
        AgentActivityState::Working
    );
    assert_eq!(
        resolve_agent_activity_state(&running, Some(ForegroundTurnPhase::Responding), None, false),
        AgentActivityState::Working
    );
    assert_eq!(
        resolve_agent_activity_state(&running, None, None, false),
        AgentActivityState::Working
    );

    let active_wakeup = AgentStatus::AutonomousWakeup {
        turn_id: "w1".into(),
        source: "background_task".into(),
    };
    assert_eq!(
        resolve_agent_activity_state(
            &active_wakeup,
            Some(ForegroundTurnPhase::Thinking),
            None,
            false
        ),
        AgentActivityState::Thinking
    );
    assert_eq!(
        resolve_agent_activity_state(&active_wakeup, None, None, false),
        AgentActivityState::Working
    );

    let waiting_sub = AgentStatus::Waiting {
        turn_id: Some("bgwait_1".into()),
        waiting_on: AgentWaitingSummary {
            timers: 1,
            subagents: 2,
            background_tasks: 1,
            goals: 0,
        },
    };
    assert_eq!(
        resolve_agent_activity_state(&waiting_sub, None, None, false),
        AgentActivityState::WaitingForSubagent
    );

    let waiting_bg = AgentStatus::Waiting {
        turn_id: Some("bgwait_2".into()),
        waiting_on: AgentWaitingSummary {
            timers: 1,
            subagents: 0,
            background_tasks: 1,
            goals: 0,
        },
    };
    assert_eq!(
        resolve_agent_activity_state(&waiting_bg, None, None, false),
        AgentActivityState::WaitingForBackgroundTask
    );

    let waiting_timer = AgentStatus::Waiting {
        turn_id: Some("bgwait_3".into()),
        waiting_on: AgentWaitingSummary {
            timers: 1,
            subagents: 0,
            background_tasks: 0,
            goals: 0,
        },
    };
    assert_eq!(
        resolve_agent_activity_state(&waiting_timer, None, None, false),
        AgentActivityState::WaitingForTimer
    );

    assert_eq!(
        resolve_agent_activity_state(
            &AgentStatus::Idle,
            None,
            Some(AgentWaitingSummary {
                timers: 0,
                subagents: 0,
                background_tasks: 0,
                goals: 1,
            }),
            false
        ),
        AgentActivityState::WaitingForGoal
    );

    assert_eq!(
        resolve_agent_activity_state(
            &AgentStatus::Closed,
            Some(ForegroundTurnPhase::Thinking),
            Some(AgentWaitingSummary {
                timers: 2,
                subagents: 3,
                background_tasks: 1,
                goals: 1,
            }),
            false
        ),
        AgentActivityState::Closed
    );
}

#[test]
fn media_binary_frame_and_read_media_range_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let msg = WireMessage::ReadMediaRange {
        request_id: req_id,
        cwd: "/repo".into(),
        path: "clips/demo.mp4".into(),
        offset_bytes: 65_536,
        max_bytes: 524_288,
        expected_etag: Some("etag-42".into()),
        stream_id: 7,
    };
    let z = msg.encode_zstd(3).expect("encode ReadMediaRange");
    match WireMessage::decode_zstd(&z).expect("decode ReadMediaRange") {
        WireMessage::ReadMediaRange {
            request_id,
            cwd,
            path,
            offset_bytes,
            max_bytes,
            expected_etag,
            stream_id,
        } => {
            assert_eq!(request_id, req_id);
            assert_eq!(cwd, "/repo");
            assert_eq!(path, "clips/demo.mp4");
            assert_eq!(offset_bytes, 65_536);
            assert_eq!(max_bytes, 524_288);
            assert_eq!(expected_etag.as_deref(), Some("etag-42"));
            assert_eq!(stream_id, 7);
        }
        other => panic!("unexpected variant: {other:?}"),
    }

    let preview_req = WireMessage::ReadMediaPreview(Box::new(ReadMediaPreviewRequest {
        request_id: req_id,
        cwd: "/repo".into(),
        path: "shots/overview_blind.png".into(),
        kind: MediaPreviewKind::ImageThumbnail {
            max_edge: 1280,
            quality: 82,
        },
        offset_bytes: 0,
        max_bytes: FAST_MEDIA_STREAM_CHUNK_BYTES,
        expected_etag: None,
        stream_id: 9,
    }));
    let preview_z = preview_req.encode_zstd(3).expect("encode ReadMediaPreview");
    match WireMessage::decode_zstd(&preview_z).expect("decode ReadMediaPreview") {
        WireMessage::ReadMediaPreview(inner) => {
            assert_eq!(inner.request_id, req_id);
            assert_eq!(inner.path, "shots/overview_blind.png");
            assert_eq!(
                inner.kind,
                MediaPreviewKind::ImageThumbnail {
                    max_edge: 1280,
                    quality: 82
                }
            );
            assert_eq!(inner.stream_id, 9);
        }
        other => panic!("unexpected preview variant: {other:?}"),
    }

    let cancel = WireMessage::CancelMediaStream { stream_id: 9 };
    let cancel_json = cancel.to_json_string().expect("encode CancelMediaStream");
    assert!(matches!(
        WireMessage::from_json_str(&cancel_json).expect("decode CancelMediaStream"),
        WireMessage::CancelMediaStream { stream_id: 9 }
    ));

    let frame = MediaBinaryFrame {
        request_id: req_id,
        total_size_bytes: 1_048_576,
        offset_bytes: 65_536,
        flags: MEDIA_FRAME_FLAG_EOF | MEDIA_FRAME_FLAG_PASSTHROUGH_ORIGINAL,
        mime_type: "video/mp4".into(),
        etag: "etag-42".into(),
        data: vec![0x00, 0x01, 0x02, 0x03, 0xFE, 0xFF],
    };
    let encoded = frame.encode();
    let decoded = MediaBinaryFrame::decode(&encoded).expect("decode MediaBinaryFrame");
    assert_eq!(decoded, frame);
    assert!(decoded.is_eof());
    assert!(!decoded.is_etag_mismatch());
    assert!(decoded.is_passthrough_original());
}

#[cfg(all(feature = "zstd-compression", not(target_arch = "wasm32")))]
#[test]
fn zstd_reusable_codec_preserves_interop_levels_e2ee_and_anti_bomb_limits() {
    let msg = WireMessage::ReadMediaRange {
        request_id: uuid::Uuid::nil(),
        cwd: "/repo/workspace".into(),
        path: format!("clips/{}.mp4", "segment_".repeat(48)),
        offset_bytes: 65_536,
        max_bytes: 524_288,
        expected_etag: Some("etag-zstd-reusable-codec".into()),
        stream_id: 0,
    };

    // 1. Multi-level encode + standard zstd::decode_all interoperability + decode_zstd interop
    for level in [1, 3, 6, 3] {
        let compressed = msg.encode_zstd(level).expect("encode_zstd");
        let raw_json = zstd::decode_all(compressed.as_slice()).expect("zstd::decode_all interop");
        let via_json = WireMessage::from_json_slice(&raw_json).expect("valid json");
        assert_eq!(
            via_json.to_json_vec().expect("json"),
            msg.to_json_vec().expect("json")
        );

        let via_decoder = WireMessage::decode_zstd(&compressed).expect("decode_zstd");
        assert_eq!(
            via_decoder.to_json_vec().expect("json"),
            msg.to_json_vec().expect("json")
        );
    }

    // 2. Streaming zstd::encode_all (no pledged content size) decodes cleanly
    let legacy_stream = zstd::encode_all(msg.to_json_vec().expect("json").as_slice(), 3)
        .expect("legacy encode_all");
    let decoded_legacy = WireMessage::decode_zstd(&legacy_stream).expect("decode legacy stream");
    assert_eq!(
        decoded_legacy.to_json_vec().expect("json"),
        msg.to_json_vec().expect("json")
    );

    // 3. Concatenated multi-frame zstd stream decodes cleanly
    let json_bytes = msg.to_json_vec().expect("json");
    let split = json_bytes.len() / 2;
    let mut multi_frame = zstd::encode_all(&json_bytes[..split], 3).expect("frame 1");
    multi_frame.extend(zstd::encode_all(&json_bytes[split..], 3).expect("frame 2"));
    let decoded_multi = WireMessage::decode_zstd(&multi_frame).expect("decode multi-frame");
    assert_eq!(decoded_multi.to_json_vec().expect("json"), json_bytes);

    // 4. E2EE compressed + uncompressed framing round-trip
    for compressed in [true, false] {
        let frame = msg.encode_e2ee(compressed).expect("encode_e2ee");
        let decoded = WireMessage::decode_e2ee(&frame).expect("decode_e2ee");
        assert_eq!(decoded.to_json_vec().expect("json"), json_bytes);
    }

    // 5. Truncated frame and empty payload must fail cleanly
    let full = msg.encode_zstd(3).expect("encode");
    assert!(matches!(
        WireMessage::decode_zstd(&full[..full.len().saturating_sub(2)]),
        Err(ProtocolError::Compression(_))
    ));
    assert!(WireMessage::decode_zstd(&[]).is_err());

    // 6. Anti-bomb cap strictly rejects > MAX_ZSTD_WIRE_DECODE_BYTES without poisoning thread-local decoder
    let mut bomb = Vec::new();
    {
        let mut enc = zstd::Encoder::new(&mut bomb, 1).expect("bomb encoder");
        let zeros = vec![b' '; 1024 * 1024];
        for _ in 0..((MAX_ZSTD_WIRE_DECODE_BYTES / (1024 * 1024)) + 1) {
            std::io::Write::write_all(&mut enc, &zeros).expect("write bomb");
        }
        enc.finish().expect("finish bomb");
    }
    let err = WireMessage::decode_zstd(&bomb).expect_err("must reject zstd bomb");
    assert!(
        matches!(err, ProtocolError::Compression(_)),
        "expected Compression error, got {err:?}"
    );

    // 7. Subsequent valid frame on the same thread still decodes cleanly after error
    let recovered = WireMessage::decode_zstd(&full).expect("decoder recovers after bomb");
    assert_eq!(recovered.to_json_vec().expect("json"), json_bytes);
}

#[test]
fn cli_harness_update_and_recommended_routing_wire_roundtrip() {
    let req_id = Uuid::new_v4();
    let msgs = [
        WireMessage::ListCliHarnesses {
            request_id: req_id,
            include_acp: true,
        },
        WireMessage::CliHarnessesSnapshot {
            request_id: req_id,
            harnesses: vec![CliHarnessStatus {
                harness_id: "claude_code".into(),
                provider: Some(ProviderKind::ClaudeCode),
                acp_agent_id: None,
                display_name: "Claude Code".into(),
                binary_name: "claude".into(),
                installed: true,
                executable_path: Some("/usr/local/bin/claude".into()),
                installed_version: Some("2.1.296".into()),
                update_method: CliUpdateMethod::SelfUpdate,
                can_update: true,
                update_command_preview: Some("claude update".into()),
                install_hint: Some("npm install -g @anthropic-ai/claude-code".into()),
                auth_status: Some(ProviderAuthStatus::Authenticated),
                can_guided_login: true,
                login_hint: Some("claude auth login".into()),
                can_install: true,
                install_method: CliInstallMethod::NativeBinary,
                install_preview: Some(
                    "Download Claude Code binary (SHA-256 verified) -> ~/.local/share/orbit/tools/bin/claude"
                        .into(),
                ),
                requires_runtime_bootstrap: None,
                managed_by_orbit: false,
                can_uninstall: false,
            }],
        },
        WireMessage::RefreshHostCapabilities {
            request_id: req_id,
            force: true,
        },
        WireMessage::HostCapabilitiesUpdated {
            request_id: Some(req_id),
            available_providers: vec![ProviderKind::ClaudeCode],
            readiness: vec![ProviderReadinessInfo {
                kind: ProviderKind::ClaudeCode,
                display_name: "Claude Code".into(),
                installed: true,
                executable_path: Some("/usr/local/bin/claude".into()),
                auth_status: ProviderAuthStatus::Authenticated,
                install_hint: "curl -fsSL https://claude.ai/install.sh | bash".into(),
                login_hint: "claude auth login".into(),
            }],
            acp_installed_count: 1,
        },
        WireMessage::InstallCliHarness {
            request_id: req_id,
            harness_id: "claude_code".into(),
            expose_in_local_bin: true,
        },
        WireMessage::CliHarnessInstallStarted {
            request_id: req_id,
            job_id: "job_1".into(),
            harness_id: "claude_code".into(),
        },
        WireMessage::CliHarnessInstallUpdated {
            job: Box::new(CliHarnessInstallJob {
                job_id: "job_1".into(),
                harness_id: "claude_code".into(),
                display_name: "Claude Code".into(),
                stage: CliInstallStage::Downloading,
                progress_pct: Some(50),
                bytes_downloaded: 1024,
                bytes_total: Some(2048),
                stage_detail: Some("Downloading binary".into()),
                installed_version: None,
                executable_path: None,
                user_bin_link: None,
                can_guided_login: true,
                error: None,
            }),
        },
        WireMessage::CancelCliHarnessInstall {
            request_id: req_id,
            job_id: "job_1".into(),
        },
        WireMessage::UninstallCliHarness {
            request_id: req_id,
            harness_id: "claude_code".into(),
        },
        WireMessage::CliHarnessUninstalled {
            request_id: req_id,
            harness_id: "claude_code".into(),
            removed: true,
        },
        WireMessage::UpdateCliHarnesses {
            request_id: req_id,
            harness_ids: vec!["claude_code".into()],
            include_acp: false,
            refresh_models: true,
        },
        WireMessage::CliHarnessesUpdated {
            request_id: req_id,
            report: Box::new(CliHarnessUpdateReport {
                results: vec![CliHarnessUpdateItemResult {
                    harness_id: "claude_code".into(),
                    provider: Some(ProviderKind::ClaudeCode),
                    acp_agent_id: None,
                    display_name: "Claude Code".into(),
                    status: CliUpdateOutcomeStatus::Upgraded,
                    previous_version: Some("2.1.295".into()),
                    new_version: Some("2.1.296".into()),
                    command_preview: Some("claude update".into()),
                    summary: Some("Updated to 2.1.296".into()),
                    error: None,
                    duration_ms: 1200,
                }],
                upgraded_count: 1,
                up_to_date_count: 0,
                failed_count: 0,
                skipped_count: 0,
                models_refreshed: true,
            }),
        },
        WireMessage::RefreshRecommendedTaskRouting {
            request_id: req_id,
            source_url: Some(default_recommended_task_routing_url()),
            reset_custom_overrides: false,
        },
    ];
    for msg in msgs {
        let json = serde_json::to_value(&msg).expect("serialize");
        let decoded: WireMessage = serde_json::from_value(json.clone()).expect("deserialize");
        assert_eq!(serde_json::to_value(&decoded).expect("reserialize"), json);
    }

    // Legacy snapshot without `recommended_source` deserializes cleanly
    let legacy_snap: WireMessage = serde_json::from_str(&format!(
        r#"{{"op":"task_routing_policy_snapshot","request_id":"{req_id}","policy":{},"effective_routes":[],"ready_provider_count":1,"distinct_family_count":1}}"#,
        serde_json::to_string(&TaskRoutingPolicy::default()).expect("policy")
    ))
    .expect("legacy snapshot");
    match legacy_snap {
        WireMessage::TaskRoutingPolicySnapshot {
            recommended_source, ..
        } => assert!(recommended_source.is_none()),
        other => panic!("unexpected variant: {other:?}"),
    }
}

#[test]
fn provider_subagent_legacy_pages_round_trip_without_cursor_fields() -> Result<(), serde_json::Error>
{
    let id = Uuid::new_v4();
    for legacy in [
        serde_json::json!({"op":"subscribe_provider_subagent","request_id":id,
            "parent_agent_id":"p","subagent_id":"s","since_seq":12}),
        serde_json::json!({"op":"provider_subagent_timeline_catchup","request_id":id,
            "parent_agent_id":"p","subagent_id":"s","events":[],"has_more":false}),
    ] {
        let message: WireMessage = serde_json::from_value(legacy.clone())?;
        assert_eq!(serde_json::to_value(message)?, legacy);
    }
    Ok(())
}

#[test]
fn provider_subagent_keys_preserve_stored_tags_and_opaque_ids() {
    let id = "step:同";
    let thinking = |item_id: &str| TimelinePayload::AssistantThinking {
        item_id: item_id.into(),
        text: String::new(),
    };
    for (tag, payload) in [
        ("thinking", thinking(id)),
        (
            "msg",
            TimelinePayload::AssistantMessage {
                item_id: id.into(),
                text: String::new(),
                streaming: true,
            },
        ),
        (
            "tool",
            TimelinePayload::ToolCall {
                call_id: id.into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::FileRead {
                    path: "a".into(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        ),
        (
            "user",
            TimelinePayload::UserPrompt {
                message_id: id.into(),
                text: String::new(),
                badges: vec![],
            },
        ),
    ] {
        assert_eq!(payload.provider_subagent_key(), Some((tag, id)));
    }
    assert_eq!(thinking("").provider_subagent_key(), None);
    let notice = TimelinePayload::Notice {
        level: "warning".into(),
        message: id.into(),
    };
    assert_eq!(notice.provider_subagent_key(), None);
}

#[cfg(feature = "zstd-compression")]
#[test]
fn encode_e2ee_fast_paths_small_control_frames_and_compresses_large_frames() {
    let ping = WireMessage::Ping { ts_ms: 123_456_789 };
    let ping_e2ee = ping.encode_e2ee(true).expect("encode small ping");
    assert_eq!(
        ping_e2ee.first().copied(),
        Some(E2EE_FRAME_WIRE_JSON),
        "small <192B control frames must bypass Zstd header inflation via E2EE_FRAME_WIRE_JSON"
    );
    match WireMessage::decode_e2ee(&ping_e2ee).expect("decode small ping") {
        WireMessage::Ping { ts_ms } => assert_eq!(ts_ms, 123_456_789),
        other => panic!("unexpected decoded ping: {other:?}"),
    }

    let large = WireMessage::Hello {
        client_id: "x".repeat(512),
        client_name: "large_payload_check".into(),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: None,
        mesh_hosts: None,
    };
    let large_e2ee = large.encode_e2ee(true).expect("encode large hello");
    assert_eq!(
        large_e2ee.first().copied(),
        Some(E2EE_FRAME_WIRE),
        ">=192B wire frames must compress with Zstd E2EE_FRAME_WIRE"
    );
    match WireMessage::decode_e2ee(&large_e2ee).expect("decode large hello") {
        WireMessage::Hello { client_id, .. } => assert_eq!(client_id.len(), 512),
        other => panic!("unexpected decoded large frame: {other:?}"),
    }
}
