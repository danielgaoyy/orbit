use std::collections::HashMap;

use super::{DriverCommand, PromptDeliveryReceipt, PromptMessageIdDeduper, PromptOrigin};
use orbit_protocol::{ProviderKind, QuotaSignalKind};

#[test]
fn prompt_message_id_deduper_is_idempotent_and_bounded() {
    let mut deduper = PromptMessageIdDeduper::default();
    assert!(!deduper.is_duplicate_and_record(None));
    assert!(!deduper.is_duplicate_and_record(Some("   ")));
    assert!(!deduper.is_duplicate_and_record(Some("u_q_1")));
    assert!(deduper.is_duplicate_and_record(Some("u_q_1")));
    assert!(deduper.is_duplicate_and_record(Some(" u_q_1 ")));
    for i in 0..PromptMessageIdDeduper::MAX_ENTRIES {
        assert!(!deduper.is_duplicate_and_record(Some(&format!("u_fill_{i}"))));
    }
    // Oldest entry ("u_q_1") was evicted once the bounded FIFO window filled.
    assert!(!deduper.is_duplicate_and_record(Some("u_q_1")));
}

#[tokio::test]
async fn prompt_delivery_receipt_acknowledges_once_and_errors_when_dropped_unacked() {
    let (receipt, rx) = PromptDeliveryReceipt::pair();
    let acked_flag = receipt.acked_flag();
    assert!(!receipt.is_acknowledged());
    assert!(!acked_flag.load(std::sync::atomic::Ordering::Acquire));
    let cmd = DriverCommand::SendPrompt {
        turn_id: "t1".into(),
        prompt: "hi".into(),
        behavior: orbit_protocol::ActiveTurnBehavior::Steer,
        origin: PromptOrigin::Human,
        message_ids: Vec::new(),
        message_id: Some("u_q_1".into()),
        delivery_receipt: Some(receipt),
    };
    cmd.acknowledge_delivery();
    assert!(acked_flag.load(std::sync::atomic::Ordering::Acquire));
    cmd.acknowledge_delivery(); // idempotent
    assert_eq!(rx.await.expect("acked"), Some("u_q_1".to_string()));

    let (receipt2, rx2) = PromptDeliveryReceipt::pair();
    let acked_flag2 = receipt2.acked_flag();
    drop(receipt2);
    assert!(
        rx2.await.is_err(),
        "dropping receipt without acknowledge must fail receiver immediately even while acked_flag is retained"
    );
    assert!(!acked_flag2.load(std::sync::atomic::Ordering::Acquire));

    // R11-01: event-stream bound receipt enqueues TurnActivated STRICTLY AFTER any queued
    // prior-turn event on the same evt_tx FIFO channel (both sync and async paths).
    let (evt_tx, mut evt_rx) = tokio::sync::mpsc::channel::<super::DriverEvent>(8);
    evt_tx
        .send(super::DriverEvent::AssistantText {
            item_id: "a_final".into(),
            text: "turn A".into(),
            streaming: false,
        })
        .await
        .expect("send A");
    let (receipt3, rx3) = PromptDeliveryReceipt::pair_with_event_stream(
        "t_b".into(),
        Some("u_b".into()),
        evt_tx.downgrade(),
    );
    let cmd3 = DriverCommand::SendPrompt {
        turn_id: "t_b".into(),
        prompt: "B".into(),
        behavior: orbit_protocol::ActiveTurnBehavior::Steer,
        origin: PromptOrigin::Human,
        message_ids: Vec::new(),
        message_id: Some("u_b".into()),
        delivery_receipt: Some(receipt3),
    };
    cmd3.acknowledge_delivery();
    cmd3.acknowledge_delivery(); // idempotent: TurnActivated emitted strictly once
    assert_eq!(rx3.await.expect("acked 3"), Some("u_b".to_string()));
    assert!(matches!(
        evt_rx.try_recv().expect("ev1"),
        super::DriverEvent::AssistantText { item_id, .. } if item_id == "a_final"
    ));
    assert!(matches!(
        evt_rx.try_recv().expect("ev2"),
        super::DriverEvent::TurnActivated { turn_id, message_id }
            if turn_id == "t_b" && message_id.as_deref() == Some("u_b")
    ));
    assert!(evt_rx.try_recv().is_err());

    // Async acknowledge_delivery_on also enforces FIFO ordering strictly once.
    evt_tx
        .send(super::DriverEvent::Notice {
            level: "info".into(),
            message: "tail B".into(),
        })
        .await
        .expect("send B");
    let (receipt4, rx4) = PromptDeliveryReceipt::pair_with_event_stream(
        "t_c".into(),
        Some("u_c".into()),
        evt_tx.downgrade(),
    );
    let cmd4 = DriverCommand::SendPrompt {
        turn_id: "t_c".into(),
        prompt: "C".into(),
        behavior: orbit_protocol::ActiveTurnBehavior::Steer,
        origin: PromptOrigin::Human,
        message_ids: Vec::new(),
        message_id: Some("u_c".into()),
        delivery_receipt: Some(receipt4),
    };
    cmd4.acknowledge_delivery_on(&evt_tx).await;
    assert_eq!(rx4.await.expect("acked 4"), Some("u_c".to_string()));
    assert!(matches!(
        evt_rx.try_recv().expect("ev3"),
        super::DriverEvent::Notice { message, .. } if message == "tail B"
    ));
    assert!(matches!(
        evt_rx.try_recv().expect("ev4"),
        super::DriverEvent::TurnActivated { turn_id, message_id }
            if turn_id == "t_c" && message_id.as_deref() == Some("u_c")
    ));
    assert!(evt_rx.try_recv().is_err());

    // R12-02: WeakSender held by PromptDeliveryReceipt NEVER prevents evt_rx EOF once the
    // provider actor drops the sole strong `evt_tx`.
    let weak_handle = evt_tx.downgrade();
    let (_receipt5, _rx5) = PromptDeliveryReceipt::pair_with_event_stream(
        "t_d".into(),
        Some("u_d".into()),
        weak_handle.clone(),
    );
    drop(evt_tx);
    assert!(
        evt_rx.recv().await.is_none(),
        "evt_rx MUST reach EOF immediately when provider drops strong evt_tx"
    );
    assert!(weak_handle.upgrade().is_none());
}

/// R20-01: Verifies ALL 6 production provider drivers (`acp_generic`, `acp_providers`, `pi`,
/// `claude`, `codex`, `antigravity`) NEVER treat `AttachAck.latest_seq` as an already-consumed
/// cursor when `shim_after_seq == Some(0)` and `latest_seq == 2`:
/// - Initial `ShimFrameBoundary` emitted is `0` (not `2`) and `shim_seq_tracker` stays `<= 1`;
/// - Inbound `DriverCommand::SendPrompt` waits in `cmd_rx` with 0 `StdinLine` writes and an
///   unacknowledged `PromptDeliveryReceipt` until frame 2 is actually released;
/// - Once frame 2 arrives, replay finishes, `ShimFrameBoundary(2)` is emitted, and the queued
///   `SendPrompt` is dispatched cleanly.
#[cfg(unix)]
#[tokio::test]
async fn r20_01_all_six_providers_hold_inbound_send_prompt_until_replay_reaches_attach_ack_latest_seq()
 {
    use orbit_protocol::{
        AcpAgentSource, AcpAgentSpec, ActiveTurnBehavior, ProviderKind, SessionMode,
    };
    use orbit_shim::ShimFrame;
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::UnixListener;
    use tokio::sync::Notify;

    #[derive(Clone, Copy, Debug)]
    enum SixProvider {
        AcpGeneric,
        AcpProviders,
        Pi,
        Claude,
        Codex,
        Antigravity,
    }

    let cases = [
        (
            SixProvider::AcpGeneric,
            ProviderKind::Acp,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
        ),
        (
            SixProvider::AcpProviders,
            ProviderKind::OpenCode,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
        ),
        (
            SixProvider::Pi,
            ProviderKind::Pi,
            r#"{"type":"notice","level":"info","message":"frame1"}"#,
            r#"{"type":"notice","level":"info","message":"frame2"}"#,
        ),
        (
            SixProvider::Claude,
            ProviderKind::ClaudeCode,
            r#"{"type":"system","subtype":"status","status":"frame1"}"#,
            r#"{"type":"system","subtype":"status","status":"frame2"}"#,
        ),
        (
            SixProvider::Codex,
            ProviderKind::Codex,
            r#"{"method":"codex/event/heartbeat","params":{"step":1}}"#,
            r#"{"method":"codex/event/heartbeat","params":{"step":2}}"#,
        ),
        (
            SixProvider::Antigravity,
            ProviderKind::Antigravity,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":1,"size":100}}}"#,
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2,"size":100}}}"#,
        ),
    ];

    let root = std::env::temp_dir().join(format!(
        "o_r20_6prov_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    std::fs::create_dir_all(&root).expect("mkdir root");

    for (case, provider, frame1_json, frame2_json) in cases {
        let sock = root.join(format!("{case:?}.sock"));
        let listener = UnixListener::bind(&sock).expect("bind mock shim");
        let release_f2 = Arc::new(Notify::new());
        let release_f2_srv = Arc::clone(&release_f2);
        let stdin_writes = Arc::new(AtomicUsize::new(0));
        let stdin_writes_srv = Arc::clone(&stdin_writes);
        let f1 = frame1_json.to_string();
        let f2 = frame2_json.to_string();

        let srv = tokio::spawn(async move {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            let (read_half, mut write_half) = stream.into_split();
            let mut reader = BufReader::new(read_half).lines();
            let mut attached = false;
            while let Ok(Some(raw)) = reader.next_line().await {
                let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                    continue;
                };
                if let ShimFrame::Attach { .. } = frame {
                    attached = true;
                    break;
                }
            }
            if !attached {
                return;
            }
            let ack = ShimFrame::AttachAck {
                latest_seq: 2,
                earliest_buffered_seq: 0,
                dispatched_prompts: Vec::new(),
                prompt_tracking: true,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: false,
                write_idempotency_supported: false,
                shim_instance_id: None,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
            };
            let mut ack_line = serde_json::to_string(&ack).expect("ser ack");
            ack_line.push('\n');
            let _ = write_half.write_all(ack_line.as_bytes()).await;
            let frame1 = ShimFrame::StdoutLine {
                line: f1,
                seq: Some(1),
            };
            let mut f1_line = serde_json::to_string(&frame1).expect("ser f1");
            f1_line.push('\n');
            let _ = write_half.write_all(f1_line.as_bytes()).await;
            let _ = write_half.flush().await;

            let reader_task = tokio::spawn(async move {
                while let Ok(Some(raw)) = reader.next_line().await {
                    if let Ok(ShimFrame::WriteStdin { .. }) =
                        serde_json::from_str::<ShimFrame>(&raw)
                    {
                        stdin_writes_srv.fetch_add(1, Ordering::SeqCst);
                    }
                }
            });

            release_f2_srv.notified().await;
            let frame2 = ShimFrame::StdoutLine {
                line: f2,
                seq: Some(2),
            };
            let mut f2_line = serde_json::to_string(&frame2).expect("ser f2");
            f2_line.push('\n');
            let _ = write_half.write_all(f2_line.as_bytes()).await;
            let _ = write_half.flush().await;

            tokio::time::sleep(std::time::Duration::from_millis(600)).await;
            reader_task.abort();
        });

        let tracker = Arc::new(AtomicU64::new(0));
        let acp_spec = if matches!(case, SixProvider::AcpGeneric) {
            Some(AcpAgentSpec {
                id: "mock-acp".into(),
                name: "Mock ACP".into(),
                description: "R20-01 mock".into(),
                command: "true".into(),
                args: Vec::new(),
                env: HashMap::new(),
                install_hint: None,
                homepage: None,
                version: None,
                source: AcpAgentSource::Custom,
                enabled: true,
            })
        } else {
            None
        };
        let cfg = super::SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: format!("ag_r20_{case:?}"),
            provider,
            executable: std::path::PathBuf::from("true"),
            orbit_exe: std::path::PathBuf::from("true"),
            shim_socket: sock.clone(),
            runtime_dir: root.clone(),
            cwd: root.clone(),
            extra_dirs: Vec::new(),
            attachments_dir: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: Some("s1".into()),
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: None,
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: true,
            shim_after_seq: Some(0),
            shim_seq_tracker: Arc::clone(&tracker),
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: Vec::new(),
            persisted_deferred_prompts: Vec::new(),
            persisted_settled_turn_ids: std::collections::HashSet::new(),
            persisted_reattach_state: super::ReattachPersistenceContext::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: Vec::new(),
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: acp_spec.as_ref().map(|s| s.id.clone()),
            acp_spec,
        };

        let mut handle = crate::spawn_provider_session(cfg)
            .await
            .unwrap_or_else(|e| panic!("spawn {case:?} failed: {e}"));

        // Drain initial events up through frame 1 boundary and verify NO boundary >= 2 is
        // emitted while frame 2 is held (`boot_seq == 0` emits nothing, frame 1 emits 1).
        let mut saw_boundary_1 = false;
        let init_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while !saw_boundary_1 && tokio::time::Instant::now() < init_deadline {
            match tokio::time::timeout(std::time::Duration::from_millis(200), handle.evt_rx.recv())
                .await
            {
                Ok(Some(super::DriverEvent::ShimFrameBoundary { seq })) => {
                    assert!(
                        seq <= 1,
                        "{case:?}: MUST NOT emit ShimFrameBoundary({seq}) > 1 while frame 2 is held!"
                    );
                    if seq == 1 {
                        saw_boundary_1 = true;
                    }
                }
                Ok(Some(_)) => {}
                _ => break,
            }
        }
        assert!(
            saw_boundary_1,
            "{case:?}: expected initial boundary 1 before frame 2 release"
        );
        assert!(
            tracker.load(Ordering::Relaxed) <= 1,
            "{case:?}: shim_seq_tracker MUST NOT advance to AttachAck.latest_seq=2 before frame 2 arrives"
        );

        // Send inbound SendPrompt while frame 2 is held -> MUST stay gated!
        let (receipt, mut receipt_rx) = PromptDeliveryReceipt::pair();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_gated".into(),
                prompt: "HELD_CHECK".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: Some("u_r20_gate".into()),
                delivery_receipt: Some(receipt),
            })
            .await
            .expect("enqueue gated prompt");

        tokio::time::sleep(std::time::Duration::from_millis(180)).await;
        assert!(
            receipt_rx.try_recv().is_err(),
            "{case:?}: SendPrompt receipt MUST remain unacknowledged while replay frame 2 is held!"
        );
        assert_eq!(
            stdin_writes.load(Ordering::SeqCst),
            0,
            "{case:?}: MUST write 0 stdin lines while replay frame 2 is held!"
        );

        // Release frame 2 -> replay completes, boundary 2 emits, and SendPrompt dispatches!
        release_f2.notify_one();
        let acked = tokio::time::timeout(std::time::Duration::from_secs(2), receipt_rx)
            .await
            .unwrap_or_else(|_| panic!("{case:?}: SendPrompt was not unblocked after frame 2"))
            .expect("receipt channel");
        assert_eq!(acked.as_deref(), Some("u_r20_gate"));

        let mut saw_boundary_2 = false;
        let done_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while !saw_boundary_2 && tokio::time::Instant::now() < done_deadline {
            match tokio::time::timeout(std::time::Duration::from_millis(200), handle.evt_rx.recv())
                .await
            {
                Ok(Some(super::DriverEvent::ShimFrameBoundary { seq: 2 })) => {
                    saw_boundary_2 = true;
                }
                Ok(Some(_)) => {}
                _ => break,
            }
        }
        assert!(saw_boundary_2, "{case:?}: expected ShimFrameBoundary(2)");
        let write_dl = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while stdin_writes.load(Ordering::SeqCst) == 0 && tokio::time::Instant::now() < write_dl {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(
            stdin_writes.load(Ordering::SeqCst) >= 1,
            "{case:?}: expected SendPrompt stdin write after frame 2 released"
        );

        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(std::time::Duration::from_secs(2), srv).await;
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// R26-01 & R26-03 unit regression:
/// - `PendingAttributionBuffer` keeps at most 512 frames resident in RAM, spills frames
///   513..N (including interleaved `StderrLine` frames) into a private temporary NDJSON file
///   without EVER dropping `part001|`, freezes `oldest_seq` at the earliest unattributed seq,
///   replays all frames in strict FIFO order with `ReplaySpillQueue::mem_len() <= 512`, and
///   auto-deletes the spill file on EOF and on `Drop`.
/// - Exceeding the spill byte cap or hitting an unwritable spill dir returns `Err(...)`
///   fail-closed without silently discarding earlier frames.
#[test]
fn r26_03_pending_attribution_buffer_disk_spill_and_fail_closed() {
    use super::{PendingAttributionBuffer, ReplaySpillQueue};
    let uniq = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        % 100_000_000;
    let dir = std::env::temp_dir().join(format!("o_r26_buf_{}_{}", std::process::id(), uniq));
    std::fs::create_dir_all(&dir).expect("mkdir");

    // 1. 640 frames (512 RAM + 128 disk spill) including an interleaved StderrLine at seq 10.
    let mut buf = PendingAttributionBuffer::with_limits(
        dir.clone(),
        PendingAttributionBuffer::MAX_MEM_FRAMES,
        PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
    );
    for i in 1..=640usize {
        let seq = (i as u64) + 4; // 5..=644
        if i == 6 {
            buf.push_frame(orbit_shim::ShimFrame::StderrLine {
                line: "stderr-log-line".into(),
                seq: Some(seq),
            })
            .expect("push stderr");
        } else {
            buf.push_stdout(Some(seq), format!("part{i:03}|"))
                .expect("push stdout");
        }
    }
    assert_eq!(buf.mem_len(), 512, "RAM residency must stay capped at 512");
    assert_eq!(buf.spilled_len(), 128, "overflow frames must spill to disk");
    assert_eq!(buf.total_len(), 640);
    assert_eq!(buf.oldest_seq(), Some(5));
    let spill_path = buf.spill_path().expect("spill path").to_path_buf();
    assert!(spill_path.exists(), "spill file must exist during overflow");

    let mut replay = ReplaySpillQueue::default();
    buf.drain_into_replay(
        &mut replay,
        Some(orbit_shim::ShimFrame::StdoutLine {
            line: "trailing-end-rpc".into(),
            seq: Some(645),
        }),
    )
    .expect("drain into replay");
    assert!(buf.is_empty());
    assert_eq!(buf.oldest_seq(), None);
    assert!(
        replay.mem_len() <= 512,
        "replay queue must strictly honor <= 512 RAM cap even with trailing frame (got {})",
        replay.mem_len()
    );

    let mut drained = Vec::new();
    while let Some(frame) = replay.pop_front().expect("pop") {
        drained.push(frame);
    }
    assert_eq!(drained.len(), 641);
    assert!(
        !spill_path.exists(),
        "spill file must be unlinked automatically once EOF is reached"
    );
    assert!(matches!(
        &drained[0],
        orbit_shim::ShimFrame::StdoutLine { line, seq: Some(5) } if line == "part001|"
    ));
    assert!(matches!(
        &drained[5],
        orbit_shim::ShimFrame::StderrLine { line, seq: Some(10) } if line == "stderr-log-line"
    ));
    assert!(matches!(
        &drained[512],
        orbit_shim::ShimFrame::StdoutLine { line, seq: Some(517) } if line == "part513|"
    ));
    assert!(matches!(
        &drained[640],
        orbit_shim::ShimFrame::StdoutLine { line, seq: Some(645) } if line == "trailing-end-rpc"
    ));

    // 2. Fail-closed on spill byte cap & automatic Drop cleanup.
    let mut capped = PendingAttributionBuffer::with_limits(dir.clone(), 2, 128);
    capped.push_stdout(Some(5), "m1".into()).expect("m1");
    capped.push_stdout(Some(6), "m2".into()).expect("m2");
    capped.push_stdout(Some(7), "s1".into()).expect("s1");
    let capped_spill = capped.spill_path().expect("capped spill").to_path_buf();
    assert!(capped_spill.exists());
    let err = capped.push_stdout(Some(8), "X".repeat(256));
    assert!(err.is_err(), "exceeding spill cap must fail closed");
    // Leading frame must still be intact (never evicted).
    assert_eq!(capped.mem_len(), 2);
    assert_eq!(capped.oldest_seq(), Some(5));
    drop(capped);
    assert!(
        !capped_spill.exists(),
        "Drop must delete temporary spill file"
    );

    // 3. Fail-closed on unwritable/missing spill directory.
    let missing_dir = dir.join("does_not_exist_dir");
    let mut bad = PendingAttributionBuffer::with_limits(missing_dir, 1, 1024);
    bad.push_stdout(Some(5), "m1".into()).expect("m1");
    assert!(
        bad.push_stdout(Some(6), "m2".into()).is_err(),
        "spill creation failure must return Err fail-closed"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

/// R27-01 / R27-02 / R27-03 / R27-04 unit regression:
/// - R27-04: `drain_into_replay(..., Some(trailing))` strictly keeps `replay.mem_len() <= 512`
///   for BOTH 512-frame and 513-frame buffers (never 513).
/// - R27-02: `ReplaySpillQueue::pop_next()` drops exhausted spill segments on the final frame
///   and explicitly returns `ReplayPopOutcome::Exhausted` on EOF instead of mimicking a UDS
///   disconnect.
/// - R27-01 / R27-03: Persistent attribution journal writes every frame from Frame #1 to disk,
///   survives simulated process crash (without `Drop`) and `preserve_on_exit`, reloads in
///   O(1)-RAM (`mem_len == 0`) FIFO order skipping `<= confirmed_cursor`, and cleans up to 0
///   files once `confirmed_cursor >= max_seq`.
#[test]
fn r27_01_02_03_04_attribution_journal_ram_cap_and_replay_eof() {
    use super::{
        AttributionJournalConfig, PendingAttributionBuffer, ReplayPopOutcome, ReplaySpillQueue,
        UncertainPromptDispatch, UncertainPromptTracker, cleanup_confirmed_attribution_journals,
        inspect_attribution_journal, list_attribution_journals,
    };
    let uniq = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        % 100_000_000;
    let dir = std::env::temp_dir().join(format!("o_r27_buf_{}_{}", std::process::id(), uniq));
    std::fs::create_dir_all(&dir).expect("mkdir");

    // 1. R27-04: Both 512 + tail and 513 + tail strictly keep ReplaySpillQueue::mem_len() <= 512.
    for count in [512usize, 513usize] {
        let mut buf = PendingAttributionBuffer::with_limits(
            dir.clone(),
            PendingAttributionBuffer::MAX_MEM_FRAMES,
            PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
        );
        for i in 1..=count {
            buf.push_stdout(Some((i as u64) + 4), format!("part{i:03}|"))
                .expect("push");
        }
        assert_eq!(buf.mem_len(), 512);
        let mut replay = ReplaySpillQueue::default();
        buf.drain_into_replay(
            &mut replay,
            Some(orbit_shim::ShimFrame::StdoutLine {
                line: "tail-frame".into(),
                seq: Some((count as u64) + 5),
            }),
        )
        .expect("drain");
        assert!(
            replay.mem_len() <= 512,
            "R27-04 ({count} + tail): replay.mem_len()={} exceeded 512",
            replay.mem_len()
        );
        // R27-02: exact frame count + immediate empty on final frame + Exhausted outcome.
        let mut popped = 0usize;
        while let ReplayPopOutcome::Frame(_) = replay.pop_next().expect("pop_next") {
            popped += 1;
        }
        assert_eq!(popped, count + 1);
        assert!(replay.is_empty());
        assert!(matches!(
            replay.pop_next().expect("eof"),
            ReplayPopOutcome::Exhausted
        ));
    }

    // 2. R27-01 & R27-03: Persistent journal persists from Frame #1, survives crash/exit,
    //    reloads in O(1) RAM FIFO order, and cleans up cleanly after cursor commit.
    let jcfg = AttributionJournalConfig {
        dir: dir.clone(),
        prefix: "pending_attr_r27test".into(),
        agent_id: "ag_r27".into(),
        shim_generation_id: "sgen_r27".into(),
        shim_instance_id: Some("shinst_r27".into()),
        exit_ledger_path: Some(
            dir.join(".orbit-shim-exit-shinst_r27.json")
                .to_string_lossy()
                .to_string(),
        ),
    };
    let mut jbuf = PendingAttributionBuffer::with_persistent_journal(
        jcfg.clone(),
        PendingAttributionBuffer::MAX_MEM_FRAMES,
        PendingAttributionBuffer::DEFAULT_MAX_SPILL_BYTES,
    );
    for i in 1..=513usize {
        jbuf.push_stdout(Some((i as u64) + 4), format!("part{i:03}|"))
            .expect("push journal");
    }
    assert_eq!(jbuf.mem_len(), 512);
    assert_eq!(jbuf.spilled_len(), 1);
    let jpath = jbuf.spill_path().expect("journal path").to_path_buf();
    assert!(jpath.exists());

    let mut tracker = UncertainPromptTracker::default();
    tracker.record(UncertainPromptDispatch {
        turn_id: "turn_d".into(),
        message_id: Some("mid_d".into()),
        prompt: "PROMPT_D".into(),
        message_ids: Vec::new(),
        rpc_key: Some("n:100000".into()),
        rpc_u64: Some(100000),
        is_mid_turn_inject: false,
        codex_next_had_plan_collab: false,
    });
    jbuf.preserve_on_exit(&tracker, Some(0));
    drop(jbuf);
    assert!(
        jpath.exists(),
        "R27-03: preserve_on_exit must retain journal file across Drop"
    );

    let inspected = inspect_attribution_journal(&jpath).expect("inspect");
    assert_eq!(inspected.header.shim_generation_id, "sgen_r27");
    assert_eq!(
        inspected.header.shim_instance_id.as_deref(),
        Some("shinst_r27")
    );
    assert_eq!(inspected.min_seq, Some(5));
    assert_eq!(inspected.max_seq, Some(517));
    assert_eq!(inspected.frame_count, 513);
    assert!(inspected.contiguous_from_min);
    assert_eq!(
        inspected
            .exit_preserved
            .as_ref()
            .and_then(|e| e.uncertain_prompts.first())
            .and_then(|u| u.rpc_key.as_deref()),
        Some("n:100000")
    );

    let mut reloaded =
        ReplaySpillQueue::from_persisted_journals(std::slice::from_ref(&jpath), 4).expect("reload");
    assert_eq!(
        reloaded.mem_len(),
        0,
        "cold-reattach journal reload must stream with 0 RAM preload"
    );
    let mut loaded_lines = Vec::new();
    while let ReplayPopOutcome::Frame(f) = reloaded.pop_next().expect("stream") {
        if let orbit_shim::ShimFrame::StdoutLine { line, seq } = f {
            loaded_lines.push((seq, line));
        }
    }
    assert_eq!(loaded_lines.len(), 513);
    assert_eq!(loaded_lines[0], (Some(5), "part001|".to_string()));
    assert_eq!(loaded_lines[512], (Some(517), "part513|".to_string()));

    assert_eq!(
        cleanup_confirmed_attribution_journals(&dir, "pending_attr_r27test", 4),
        0,
        "must NOT remove unconfirmed journal while cursor < max_seq"
    );
    assert_eq!(
        cleanup_confirmed_attribution_journals(&dir, "pending_attr_r27test", 517),
        1,
        "must remove journal immediately once cursor >= max_seq"
    );
    assert!(list_attribution_journals(&dir, "pending_attr_r27test").is_empty());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn r28_01_03_04_kway_merge_dedup_conflict_version_and_full_range() {
    use super::*;
    use std::collections::VecDeque;
    let dir = std::env::temp_dir().join(format!("orbit_r28_drv_{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("mkdir");

    let write_journal = |name: &str, version: u32, inst: Option<&str>, frames: &[(u64, &str)]| {
        let p = dir.join(name);
        let mut out =
            serde_json::to_string(&AttributionJournalLine::Header(AttributionJournalHeader {
                version,
                agent_id: "ag_r28".into(),
                shim_generation_id: "sgen_r28".into(),
                shim_instance_id: inst.map(ToOwned::to_owned),
                exit_ledger_path: None,
            }))
            .expect("hdr");
        out.push('\n');
        for (seq, text) in frames {
            let line = serde_json::to_string(&AttributionJournalLine::Frame {
                frame: orbit_shim::ShimFrame::StdoutLine {
                    line: (*text).to_string(),
                    seq: Some(*seq),
                },
            })
            .expect("frame");
            out.push_str(&line);
            out.push('\n');
        }
        std::fs::write(&p, out).expect("write journal");
        p
    };

    // 1. R28-01: Disjoint journals (5..=261, 300..=517) merged with live ring (262..=517 + 518)
    let part_texts: Vec<String> = (1..=513usize).map(|i| format!("part{i:03}|")).collect();
    let seg1_frames: Vec<(u64, &str)> = (5..=261u64)
        .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
        .collect();
    let seg2_frames: Vec<(u64, &str)> = (300..=517u64)
        .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
        .collect();
    let j_seg1 = write_journal("seg1.jsonl", 1, Some("shinst_r28"), &seg1_frames);
    let j_seg2 = write_journal("seg2.jsonl", 1, Some("shinst_r28"), &seg2_frames);

    let mut merger = ReattachJournalRingMerger::from_reattach_state(
        true,
        &[j_seg1.clone(), j_seg2.clone()],
        4,
        262,
        517,
    )
    .expect("merger");
    let mut ring: VecDeque<orbit_shim::ShimFrame> = (262..=517u64)
        .map(|s| orbit_shim::ShimFrame::StdoutLine {
            line: part_texts[(s - 5) as usize].clone(),
            seq: Some(s),
        })
        .collect();
    ring.push_back(orbit_shim::ShimFrame::StdoutLine {
        line: "END_RPC".into(),
        seq: Some(518),
    });

    let mut merged_out: Vec<(u64, String)> = Vec::new();
    loop {
        if merger.should_pop_before_rx().expect("should pop") {
            match merger.pop_ready_before_rx().expect("pop local") {
                Some(RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine {
                    line,
                    seq: Some(s),
                })) => merged_out.push((s, line)),
                Some(RingFrameAction::SkipDuplicate) | None => {}
                other => panic!("unexpected local frame: {other:?}"),
            }
        } else if let Some(rf) = ring.pop_front() {
            match merger.accept_ring_frame(rf).expect("accept ring") {
                RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine { line, seq: Some(s) }) => {
                    merged_out.push((s, line))
                }
                RingFrameAction::SkipDuplicate => {}
                other => panic!("unexpected ring frame: {other:?}"),
            }
        } else {
            break;
        }
    }
    assert_eq!(merged_out.len(), 514);
    for i in 0..513usize {
        assert_eq!(merged_out[i].0, (i as u64) + 5);
        assert_eq!(merged_out[i].1, part_texts[i]);
    }
    assert_eq!(merged_out[513], (518, "END_RPC".to_string()));

    // 2. R28-01: Overlapping journals (5..=280, 240..=517) + single-file duplicate frame 6
    let ov1_frames: Vec<(u64, &str)> = (5..=280u64)
        .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
        .collect();
    let ov2_frames: Vec<(u64, &str)> = (240..=517u64)
        .map(|s| (s, part_texts[(s - 5) as usize].as_str()))
        .collect();
    let j_ov1 = write_journal("ov1.jsonl", 1, Some("shinst_r28"), &ov1_frames);
    let j_ov2 = write_journal("ov2.jsonl", 1, Some("shinst_r28"), &ov2_frames);
    let val = validate_attribution_journals_streaming(&[j_ov1.clone(), j_ov2.clone()], 4)
        .expect("validate overlapping");
    assert_eq!(val.unique_frame_count, 513);
    assert_eq!(val.covered_intervals, vec![(5, 517)]);

    let mut dup_single = vec![(5u64, "part001|"), (6u64, "part002|"), (6u64, "part002|")];
    for s in 7..=517u64 {
        dup_single.push((s, part_texts[(s - 5) as usize].as_str()));
    }
    let j_dup = write_journal("dup_single.jsonl", 1, Some("shinst_r28"), &dup_single);
    let val_dup = validate_attribution_journals_streaming(std::slice::from_ref(&j_dup), 4)
        .expect("validate identical dup");
    assert_eq!(val_dup.unique_frame_count, 513);

    // 3. R28-01: Conflicting duplicate frames (single-file, cross-file, AND journal vs ring)
    let j_conf_single = write_journal(
        "conf_single.jsonl",
        1,
        Some("shinst_r28"),
        &[(5, "A"), (6, "B"), (6, "B_MUTATED"), (7, "C")],
    );
    assert!(
        validate_attribution_journals_streaming(std::slice::from_ref(&j_conf_single), 4).is_err(),
        "single-file same-seq conflict MUST fail closed"
    );
    let j_conf_a = write_journal("conf_a.jsonl", 1, Some("shinst_r28"), &[(5, "A"), (6, "B")]);
    let j_conf_b = write_journal(
        "conf_b.jsonl",
        1,
        Some("shinst_r28"),
        &[(6, "B_DIFF"), (7, "C")],
    );
    assert!(
        validate_attribution_journals_streaming(&[j_conf_a, j_conf_b], 4).is_err(),
        "cross-file same-seq conflict MUST fail closed"
    );
    let j_ring_conf = write_journal(
        "ring_conf.jsonl",
        1,
        Some("shinst_r28"),
        &[(5, "A"), (6, "B"), (7, "END_RPC")],
    );
    let mut ring_merger = ReattachJournalRingMerger::from_reattach_state(
        true,
        std::slice::from_ref(&j_ring_conf),
        4,
        6,
        7,
    )
    .expect("ring merger");
    // R29-01: Pure pre-ring frame 5 pops before rx; overlapping frame 6 MUST wait for lock-step
    // verification against `shim.rx` BEFORE emitting frame 6 or trailing frame 7 (END_RPC)!
    assert!(
        ring_merger.should_pop_before_rx().expect("pre-ring 5"),
        "seq 5 < ring_earliest 6 pops directly"
    );
    let popped5 = ring_merger.pop_ready_before_rx().expect("pop 5");
    assert!(matches!(
        popped5,
        Some(RingFrameAction::Emit(orbit_shim::ShimFrame::StdoutLine {
            seq: Some(5),
            ..
        }))
    ));
    assert!(
        !ring_merger
            .should_pop_before_rx()
            .expect("overlap 6 must wait"),
        "R29-01: overlapping seq 6 >= ring_earliest 6 MUST NOT emit ahead of shim.rx"
    );
    let conf_err = ring_merger
        .accept_ring_frame(orbit_shim::ShimFrame::StdoutLine {
            line: "B_TAMPERED".into(),
            seq: Some(6),
        })
        .expect_err("R29-01/R29-03: lock-step conflict MUST fail closed BEFORE emitting 6 or 7");
    assert_eq!(conf_err.seq(), Some(6));
    assert!(conf_err.is_conflict());
    assert!(conf_err.journal_sha256().is_some_and(|h| h.len() == 64));
    assert!(conf_err.live_sha256().is_some_and(|h| h.len() == 64));

    // R29-01: Full 5..=518 lock-step conflict at frame 333 MUST block BEFORE emitting 333 or 518!
    let mut conf_518_frames: Vec<(u64, String)> = (5..=517u64)
        .map(|s| {
            if s == 333 {
                (s, "DIFFBAD|".to_string())
            } else {
                (s, part_texts[(s - 5) as usize].clone())
            }
        })
        .collect();
    conf_518_frames.push((518, "END_RPC".to_string()));
    let conf_518_refs: Vec<(u64, &str)> = conf_518_frames
        .iter()
        .map(|(s, t)| (*s, t.as_str()))
        .collect();
    let j_conf_333 = write_journal("conf_333.jsonl", 1, Some("shinst_r28"), &conf_518_refs);
    let mut lockstep_333 = ReattachJournalRingMerger::from_reattach_state(
        true,
        std::slice::from_ref(&j_conf_333),
        4,
        262,
        518,
    )
    .expect("lockstep 333");
    let mut ring_333: VecDeque<orbit_shim::ShimFrame> = (262..=517u64)
        .map(|s| orbit_shim::ShimFrame::StdoutLine {
            line: part_texts[(s - 5) as usize].clone(),
            seq: Some(s),
        })
        .collect();
    ring_333.push_back(orbit_shim::ShimFrame::StdoutLine {
        line: "END_RPC".into(),
        seq: Some(518),
    });
    let mut emitted_before_333: Vec<u64> = Vec::new();
    let mut detected_err: Option<ReattachMergeError> = None;
    loop {
        if lockstep_333.should_pop_before_rx().expect("should pop") {
            match lockstep_333.pop_ready_before_rx() {
                Ok(Some(RingFrameAction::Emit(f))) => {
                    if let Some(s) = f.seq() {
                        emitted_before_333.push(s);
                    }
                }
                Ok(_) => {}
                Err(e) => {
                    detected_err = Some(e);
                    break;
                }
            }
        } else if let Some(rf) = ring_333.pop_front() {
            match lockstep_333.accept_ring_frame(rf) {
                Ok(RingFrameAction::Emit(f)) => {
                    if let Some(s) = f.seq() {
                        emitted_before_333.push(s);
                    }
                }
                Ok(RingFrameAction::SkipDuplicate) => {}
                Err(e) => {
                    detected_err = Some(e);
                    break;
                }
            }
        } else {
            break;
        }
    }
    let err333 = detected_err.expect("must detect conflict at 333");
    assert_eq!(err333.seq(), Some(333));
    assert!(err333.is_conflict());
    assert_eq!(
        emitted_before_333.last().copied(),
        Some(332),
        "R29-01: MUST stop at 332 and NEVER emit 333 (DIFFBAD|) or 518 (END_RPC)!"
    );

    // 4. R28-03 / N28-01 / R29-05: O(k)-RAM full-range contiguity rejects internal hole (frame 6)
    //    AND strictly rejects out-of-bounds frames past authoritative exit watermark (9 / 10 > 8)!
    let j_hole = write_journal(
        "hole.jsonl",
        1,
        Some("shinst_r28"),
        &[(5, "DDD-head|"), (7, "DDD-final"), (8, "END_RPC")],
    );
    let hole_err = verify_attribution_journals_full_range(std::slice::from_ref(&j_hole), 5, 8)
        .expect_err("missing internal frame 6 MUST fail closed");
    assert!(hole_err.contains("6..=6"), "unexpected error: {hole_err}");
    let j_full = write_journal(
        "full.jsonl",
        1,
        Some("shinst_r28"),
        &[
            (5, "DDD-head|"),
            (6, "DDD-middle|"),
            (7, "DDD-final"),
            (8, "END_RPC"),
        ],
    );
    assert_eq!(
        verify_attribution_journals_full_range(std::slice::from_ref(&j_full), 5, 8)
            .expect("intact range"),
        4
    );
    let j_oob_9 = write_journal(
        "oob9.jsonl",
        1,
        Some("shinst_r28"),
        &[
            (5, "DDD-head|"),
            (6, "DDD-middle|"),
            (7, "DDD-final"),
            (8, "END_RPC"),
            (9, "after-authoritative-exit"),
        ],
    );
    let oob9_err = verify_attribution_journals_full_range(std::slice::from_ref(&j_oob_9), 5, 8)
        .expect_err("R29-05: frame 9 > exit watermark 8 MUST fail closed");
    assert!(
        oob9_err.contains("out-of-bounds") && oob9_err.contains("9"),
        "unexpected oob9 error: {oob9_err}"
    );
    let mut bounded_pass2 =
        AttributionJournalKWayStream::open_bounded(std::slice::from_ref(&j_oob_9), 4, Some(8))
            .expect("open bounded");
    for expected in 5..=8u64 {
        match bounded_pass2.next_frame().expect("in-bounds frame") {
            ReplayPopOutcome::Frame(f) => assert_eq!(f.seq(), Some(expected)),
            ReplayPopOutcome::Exhausted => panic!("expected frame {expected}"),
        }
    }
    assert!(
        bounded_pass2.next_frame().is_err(),
        "R29-05: Pass-2 bounded stream MUST ALSO reject frame 9 > 8!"
    );

    // 5. R28-04: Unsupported journal version (987) MUST be rejected everywhere!
    let j_v987 = write_journal("v987.jsonl", 987, Some("shinst_r28"), &[(5, "FOREIGN|")]);
    assert!(
        inspect_attribution_journal(&j_v987).is_none(),
        "R28-04: version 987 MUST be rejected by inspect_attribution_journal"
    );
    assert!(
        AttributionJournalKWayStream::open(std::slice::from_ref(&j_v987), 4).is_err(),
        "R28-04: version 987 MUST be rejected by AttributionJournalKWayStream"
    );

    // 6. R30-01: Pass-2 `RequiredFrameDigestCheck` rejects unmodified tampered journal even
    //    when the conflicting frame (333) is no longer in the live ring, AND rejects journal-
    //    only disputed digests without live-ring authority while accepting authoritative live-
    //    ring frames or clean non-disputed replacements!
    let good_333 = orbit_shim::ShimFrame::StdoutLine {
        line: part_texts[328].clone(),
        seq: Some(333),
    };
    let bad_333 = orbit_shim::ShimFrame::StdoutLine {
        line: "DIFFBAD|".into(),
        seq: Some(333),
    };
    let exp_333_hex = sha256_hex(&shim_frame_sha256(&good_333));
    let bad_333_hex = sha256_hex(&shim_frame_sha256(&bad_333));
    let mut req_auth = HashMap::new();
    req_auth.insert(
        333,
        RequiredFrameDigestCheck {
            expected_sha256: Some(exp_333_hex.clone()),
            rejected_sha256s: vec![bad_333_hex.clone()],
            require_live_ring_if_unconstrained: false,
        },
    );
    // Live ring moved to 359..=614 (frame 333 naturally evicted from live ring!)
    let mut evicted_merger = ReattachJournalRingMerger::from_reattach_state(
        true,
        std::slice::from_ref(&j_conf_333),
        4,
        359,
        614,
    )
    .expect("evicted merger")
    .with_required_frame_digests(req_auth);
    let mut evicted_err = None;
    while evicted_merger.should_pop_before_rx().expect("pop check") {
        match evicted_merger.pop_ready_before_rx() {
            Ok(_) => {}
            Err(e) => {
                evicted_err = Some(e);
                break;
            }
        }
    }
    let evicted_err = evicted_err.expect("R30-01: evicted frame 333 with DIFFBAD| MUST fail");
    assert_eq!(evicted_err.seq(), Some(333));
    assert!(evicted_err.is_conflict());
    assert!(evicted_err.live_is_authoritative());

    // Journal-only disputed digest (`expected_sha256 = None`, `rejected_sha256s = [bad_333_hex]`)
    // MUST fail when delivered solely from journal without live-ring authority, and MUST pass
    // when delivered from the authoritative live ring!
    let mut req_disputed = HashMap::new();
    req_disputed.insert(
        333,
        RequiredFrameDigestCheck {
            expected_sha256: None,
            rejected_sha256s: vec![bad_333_hex.clone()],
            require_live_ring_if_unconstrained: false,
        },
    );
    let mut disp_journal_merger = ReattachJournalRingMerger::from_reattach_state(
        true,
        std::slice::from_ref(&j_conf_333),
        4,
        359,
        614,
    )
    .expect("disp journal merger")
    .with_required_frame_digests(req_disputed.clone());
    let mut disp_err = None;
    while disp_journal_merger
        .should_pop_before_rx()
        .expect("disp pop")
    {
        if let Err(e) = disp_journal_merger.pop_ready_before_rx() {
            disp_err = Some(e);
            break;
        }
    }
    let disp_err = disp_err.expect("R30-01: disputed journal-only digest MUST NOT self-resolve");
    assert_eq!(disp_err.seq(), Some(333));
    assert!(!disp_err.live_is_authoritative());
    let mut disp_live_merger =
        ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
            .expect("disp live merger")
            .with_required_frame_digests(req_disputed);
    assert!(
        disp_live_merger.accept_ring_frame(bad_333.clone()).is_ok(),
        "R30-01: authoritative same-instance live ring MUST resolve journal-only dispute"
    );

    // 7. R31-01 & R31-03: Unconstrained legacy conflict fails closed unless delivered by live
    //    ring, AND authoritative `expected_sha256` never self-locks against stale `rejected_sha256s`!
    let mut req_unconstrained = HashMap::new();
    req_unconstrained.insert(
        333,
        RequiredFrameDigestCheck {
            expected_sha256: None,
            rejected_sha256s: Vec::new(),
            require_live_ring_if_unconstrained: true,
        },
    );
    let mut unc_journal_merger = ReattachJournalRingMerger::from_reattach_state(
        true,
        std::slice::from_ref(&j_conf_333),
        4,
        359,
        614,
    )
    .expect("unc journal merger")
    .with_required_frame_digests(req_unconstrained.clone());
    let mut unc_err = None;
    while unc_journal_merger.should_pop_before_rx().expect("unc pop") {
        if let Err(e) = unc_journal_merger.pop_ready_before_rx() {
            unc_err = Some(e);
            break;
        }
    }
    assert!(
        unc_err.is_some_and(|e| e.seq() == Some(333) && !e.live_is_authoritative()),
        "R31-01: unconstrained legacy conflict MUST fail closed for journal-only frame"
    );
    let mut unc_live_merger =
        ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
            .expect("unc live merger")
            .with_required_frame_digests(req_unconstrained);
    assert!(
        unc_live_merger.accept_ring_frame(good_333.clone()).is_ok(),
        "R31-01: unconstrained legacy conflict MAY resolve when live ring delivers frame"
    );
    let mut req_self_lock_guard = HashMap::new();
    req_self_lock_guard.insert(
        333,
        RequiredFrameDigestCheck {
            expected_sha256: Some(exp_333_hex.clone()),
            rejected_sha256s: vec![exp_333_hex, bad_333_hex],
            require_live_ring_if_unconstrained: false,
        },
    );
    let mut sl_merger = ReattachJournalRingMerger::from_reattach_state(true, &[], 4, 300, 400)
        .expect("sl merger")
        .with_required_frame_digests(req_self_lock_guard);
    assert!(
        sl_merger.accept_ring_frame(good_333).is_ok(),
        "R31-03: authoritative expected_sha256 MUST NOT self-lock on stale rejected_sha256s"
    );
    assert!(
        sl_merger.accept_ring_frame(bad_333).is_err(),
        "R31-03: mismatched frame MUST still fail authoritative expected_sha256"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn quota_signal_separates_burst_429_entitlement_exhausted_and_auth() {
    let burst = super::classify_provider_quota_signal(
        ProviderKind::Codex,
        Some(429),
        "HTTP 429 Too Many Requests: rate limit exceeded, please retry in 15s",
        Some(15),
        None,
    );
    assert_eq!(burst.kind, QuotaSignalKind::BurstBackoff);

    let exhausted = super::classify_provider_quota_signal(
        ProviderKind::Codex,
        Some(429),
        "usage_limit_reached: You've hit your 5-hour limit",
        None,
        Some(chrono::Utc::now() + chrono::Duration::hours(2)),
    );
    assert_eq!(exhausted.kind, QuotaSignalKind::EntitlementExhausted);

    let auth = super::classify_provider_quota_signal(
        ProviderKind::ClaudeCode,
        Some(401),
        "HTTP 401 Unauthorized: expired token",
        None,
        None,
    );
    assert_eq!(auth.kind, QuotaSignalKind::AuthRequired);

    // Antigravity ACP emits `⚠ Individual quota reached... Resets in 41h5m50s.` as assistant text.
    let agy_msg = "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 41h5m50s.\n";
    assert_eq!(
        super::parse_human_reset_duration_secs(agy_msg),
        Some(41 * 3600 + 5 * 60 + 50)
    );
    let agy_sig = super::is_assistant_quota_exhaustion_message(ProviderKind::Antigravity, agy_msg)
        .expect("must detect standalone Antigravity quota banner");
    assert_eq!(agy_sig.kind, QuotaSignalKind::EntitlementExhausted);
    assert!(agy_sig.resets_at.is_some());

    // Ordinary engineering discussion mentioning the phrase must NEVER false-trigger failover.
    let prose = format!(
        "I inspected the codebase and found why the banner says Individual quota reached. {}",
        "Details about the architecture and tests. ".repeat(20)
    );
    assert!(
        super::is_assistant_quota_exhaustion_message(ProviderKind::Antigravity, &prose).is_none()
    );

    let parsed_login = crate::parse_agy_login_status_output(
        "Signed in as daniel.gaoyy@gmail.com (Google OAuth).\n",
    );
    assert!(parsed_login.logged_in);
    assert_eq!(
        parsed_login.email.as_deref(),
        Some("daniel.gaoyy@gmail.com")
    );
    assert_eq!(parsed_login.auth_method.as_deref(), Some("Google OAuth"));
}

#[test]
fn reattach_hydration_never_resurrects_pre_settlement_or_idle_shim_only_turns() {
    // Reproduce exact production bug: 19 historical shim-only DispatchedPromptRecords with
    // `dispatched_after_seq < 4117`, Idle agent (`persisted_status_settled_at_boot = true`),
    // `max_settled_shim_seq = 4117`, `boot_seq = 4117`, `reattach_latest_seq = 4117`.
    // Even if `settled_turn_ids` missed ALL 19 turns, Defense-in-Depth barriers 2 & 3 MUST
    // prune them and refuse boot activation!
    let shim_dispatched: Vec<orbit_shim::DispatchedPromptRecord> = (1..=19u64)
        .map(|i| orbit_shim::DispatchedPromptRecord {
            message_id: format!("m_hist_{i}"),
            turn_id: Some(format!("turn_hist_{i}")),
            dispatched_after_seq: 3000 + i * 50,
        })
        .collect();
    let empty_set = std::collections::HashSet::new();
    let mut seen = super::PromptMessageIdDeduper::default();
    let mut intr = None;
    let mut steers = std::collections::VecDeque::new();
    let mut queued = std::collections::VecDeque::new();

    let mut router = super::hydrate_persisted_deferred_prompts_with_settlement(
        &[],
        &shim_dispatched,
        &[],
        &empty_set,
        &empty_set,
        None,
        4117,
        3900,
        4117,
        true,
        4117,
        &empty_set,
        &mut seen,
        &mut intr,
        &mut steers,
        &mut queued,
    );
    assert!(
        router.pop_ready_at_boot(4117).is_none(),
        "settled agent with zero new frames MUST NEVER resurrect historical shim-only turn"
    );
    assert!(
        !router.has_pending_turns(),
        "dead pre-settlement shim-only turns MUST be pruned so they cannot block pending_turns.front()"
    );

    // Legacy DB (`max_settled_shim_seq == 0`) with `persisted_status_settled_at_boot == true`
    // and `reattach_latest_seq == boot_seq`: STILL MUST NOT resurrect!
    let mut seen_legacy = super::PromptMessageIdDeduper::default();
    let mut router_legacy = super::hydrate_persisted_deferred_prompts_with_settlement(
        &[],
        &shim_dispatched,
        &[],
        &empty_set,
        &empty_set,
        None,
        4117,
        3900,
        4117,
        true,
        0,
        &empty_set,
        &mut seen_legacy,
        &mut intr,
        &mut steers,
        &mut queued,
    );
    assert!(router_legacy.pop_ready_at_boot(4117).is_none());
    assert!(!router_legacy.has_pending_turns());
}

#[test]
fn reattach_hydration_preserves_live_pending_dispatch_deferred_and_unconfirmed_replay() {
    let empty_set = std::collections::HashSet::new();
    let mut intr = None;
    let mut steers = std::collections::VecDeque::new();
    let mut queued = std::collections::VecDeque::new();

    // 1. Crash right after Phase A + stdin write (`dispatched_after_seq == 4117 == max_settled`)
    //    before `StatusChanged(Running)` was saved: `active_pending_dispatch_turn_ids` provides
    //    positive dispatch proof so the brand-new turn DOES resume cleanly at boot!
    let mut active_pending = std::collections::HashSet::new();
    active_pending.insert("turn_brand_new".to_string());
    let shim_dispatched = vec![
        orbit_shim::DispatchedPromptRecord {
            message_id: "m_old".into(),
            turn_id: Some("turn_old".into()),
            dispatched_after_seq: 3500,
        },
        orbit_shim::DispatchedPromptRecord {
            message_id: "m_new".into(),
            turn_id: Some("turn_brand_new".into()),
            dispatched_after_seq: 4117,
        },
    ];
    let mut seen = super::PromptMessageIdDeduper::default();
    let mut router = super::hydrate_persisted_deferred_prompts_with_settlement(
        &[],
        &shim_dispatched,
        &[],
        &empty_set,
        &empty_set,
        None,
        4117,
        3400,
        4117,
        true,
        4117,
        &active_pending,
        &mut seen,
        &mut intr,
        &mut steers,
        &mut queued,
    );
    let popped = router
            .pop_ready_at_boot(4117)
            .expect("genuine pending dispatch at boot_seq MUST resume cleanly (not blocked by pruned turn_old!)");
    assert_eq!(popped.turn_id, "turn_brand_new");

    // 2. Unconfirmed frames still in shim ring (`reattach_latest_seq = 4125 > boot_seq = 4117`)
    //    for a pre-settlement turn: MUST NOT pop at boot, MUST route on frame arrival with
    //    `historical_recovery = true`!
    let mut seen2 = super::PromptMessageIdDeduper::default();
    let mut router2 = super::hydrate_persisted_deferred_prompts_with_settlement(
        &[],
        &[orbit_shim::DispatchedPromptRecord {
            message_id: "m_pre".into(),
            turn_id: Some("turn_pre".into()),
            dispatched_after_seq: 4100,
        }],
        &[],
        &empty_set,
        &empty_set,
        None,
        4117,
        4050,
        4125,
        true,
        4117,
        &empty_set,
        &mut seen2,
        &mut intr,
        &mut steers,
        &mut queued,
    );
    assert!(router2.pop_ready_at_boot(4117).is_none());
    let sw = router2
        .take_turn_for_frame(Some(4120), None)
        .expect("unconfirmed replay frame must still route to turn_pre");
    assert_eq!(sw.prompt.turn_id, "turn_pre");
    assert!(sw.historical_recovery);

    // 3. Settled (`Idle`) agent at `boot_seq = 100` with shim-only `dispatched_after_seq = 100`
    //    (not in settled set, no pending dispatch) and an unrelated notification at seq 101
    //    (`reattach_latest_seq = 101`): MUST route strictly as `historical_recovery = true`
    //    so drivers NEVER synthesize `StatusChanged(Running { old_turn })`!
    let mut seen3 = super::PromptMessageIdDeduper::default();
    let mut router3 = super::hydrate_persisted_deferred_prompts_with_settlement(
        &[],
        &[orbit_shim::DispatchedPromptRecord {
            message_id: "m_idle_100".into(),
            turn_id: Some("turn_idle_100".into()),
            dispatched_after_seq: 100,
        }],
        &[],
        &empty_set,
        &empty_set,
        None,
        100,
        90,
        101,
        true,
        0,
        &empty_set,
        &mut seen3,
        &mut intr,
        &mut steers,
        &mut queued,
    );
    assert!(router3.pop_ready_at_boot(100).is_none());
    let sw3 = router3
        .take_turn_for_frame(Some(101), None)
        .expect("frame 101 routes for attribution");
    assert_eq!(sw3.prompt.turn_id, "turn_idle_100");
    assert!(
        sw3.historical_recovery,
        "unrelated notification on Idle agent without pending dispatch MUST NOT trigger live Running"
    );
}

#[tokio::test]
async fn actor_deadline_fires_on_schedule_under_continuous_higher_priority_traffic() {
    use std::time::Duration;

    let (tx, mut rx) = tokio::sync::mpsc::channel::<u32>(32);
    let producer = tokio::spawn(async move {
        for i in 0..40_u32 {
            if tx.send(i).await.is_err() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(12)).await;
        }
    });

    let mut deadline = super::ActorDeadline::new(Duration::from_millis(80));
    let start = tokio::time::Instant::now();
    let mut events_before_fire = 0usize;
    let mut fired_at = None;

    loop {
        let wake_at = deadline.sync(true);
        tokio::select! {
            biased;
            _ = super::wait_deadline(wake_at), if wake_at.is_some() => {
                deadline.clear();
                fired_at = Some(start.elapsed());
                break;
            }
            Some(_) = rx.recv() => {
                events_before_fire += 1;
            }
            else => break,
        }
    }
    producer.abort();

    let elapsed =
        fired_at.expect("ActorDeadline must fire even under continuous 12ms event stream");
    assert!(
        events_before_fire >= 3,
        "expected continuous traffic before timer fired, saw {events_before_fire}"
    );
    assert!(
        elapsed < Duration::from_millis(300),
        "ActorDeadline should fire promptly near 80ms, not starve (elapsed={elapsed:?})"
    );
}

#[test]
fn tool_call_cache_evicts_on_completion_and_bounds_capacity() {
    let mut cache = super::ToolCallCache::<String>::new(3);
    cache.insert("c1".into(), "one".into());
    cache.insert("c2".into(), "two".into());
    cache.insert("c3".into(), "three".into());
    assert_eq!(cache.len(), 3);

    // Updating c1 refreshes its recency so c2 becomes the oldest.
    cache.insert("c1".into(), "one_v2".into());
    assert_eq!(cache.get("c1").map(String::as_str), Some("one_v2"));
    assert_eq!(cache.len(), 3);

    // Inserting c4 evicts oldest (c2), retaining c3, c1, c4.
    cache.insert("c4".into(), "four".into());
    assert_eq!(cache.len(), 3);
    assert!(cache.get("c2").is_none());
    assert_eq!(cache.get("c1").map(String::as_str), Some("one_v2"));
    assert_eq!(cache.get("c3").map(String::as_str), Some("three"));
    assert_eq!(cache.get("c4").map(String::as_str), Some("four"));

    // Explicit completion removes the entry immediately.
    assert_eq!(cache.complete("c3").as_deref(), Some("three"));
    assert_eq!(cache.len(), 2);
    assert!(!cache.contains_key("c3"));
}

#[tokio::test]
async fn control_item_meta_is_cleaned_up_on_consume_rollback_and_local_remove() {
    let mut reg = super::SessionRpcRegistry::default();
    let mut next_rpc = 1_i64;
    let allocated = reg
        .allocate_and_persist_control_op_batch_with_payloads(
            &mut next_rpc,
            Some("op_cleanup"),
            super::ControlOpWireKind::JsonRpc,
            &[
                (
                    "session/set_mode",
                    "mode",
                    "\"plan\"",
                    r#"{"jsonrpc":"2.0"}"#,
                ),
                (
                    "session/set_model",
                    "model",
                    "gpt-5",
                    r#"{"jsonrpc":"2.0"}"#,
                ),
                (
                    "session/set_config_option",
                    "effort",
                    "\"high\"",
                    r#"{"jsonrpc":"2.0"}"#,
                ),
            ],
        )
        .await
        .expect("allocate batch");
    assert_eq!(allocated.len(), 3);
    let k0 = allocated[0].1.clone();
    let k1 = allocated[1].1.clone();
    let k2 = allocated[2].1.clone();
    assert!(reg.control_item_meta(&k0).is_some());
    assert!(reg.control_item_meta(&k1).is_some());
    assert!(reg.control_item_meta(&k2).is_some());

    assert!(reg.consume_control_rpc(&k0, Some(10)).await);
    assert!(
        reg.control_item_meta(&k0).is_none(),
        "consume_control_rpc must remove control_item_meta"
    );

    reg.rollback_control_rpc(&k1).await;
    assert!(
        reg.control_item_meta(&k1).is_none(),
        "rollback_control_rpc must remove control_item_meta"
    );

    assert!(reg.remove_control_rpc_local(&k2));
    assert!(
        reg.control_item_meta(&k2).is_none(),
        "remove_control_rpc_local must remove control_item_meta"
    );
}

#[tokio::test]
async fn resume_persisted_control_op_item_propagates_needs_retry_on_claim_error_and_reconcile() {
    use std::sync::Arc;

    struct ClaimFailingStore {
        resumable: super::PersistedControlOpItem,
    }

    impl super::RpcBindingStore for ClaimFailingStore {
        fn reserve_rpc_id(&self, _: &str, _: &str, min_id: i64) -> Result<i64, String> {
            Ok(min_id)
        }
        fn reserve_and_persist_rpc_binding(
            &self,
            _: &str,
            _: &str,
            min_id: i64,
            _: super::RpcBindingKind,
            _: &str,
            _: &str,
        ) -> Result<i64, String> {
            Ok(min_id)
        }
        fn reserve_and_persist_rpc_bindings_batch(
            &self,
            _: &str,
            _: &str,
            min_id: i64,
            items: &[(super::RpcBindingKind, &str, &str)],
        ) -> Result<Vec<i64>, String> {
            Ok((0..items.len()).map(|i| min_id + i as i64).collect())
        }
        fn persist_exact_rpc_binding(
            &self,
            _: &str,
            _: &str,
            _: &super::PersistedRpcBinding,
        ) -> Result<(), String> {
            Ok(())
        }
        fn delete_rpc_binding(&self, _: &str, _: &str, _: &str) {}
        fn mark_rpc_binding_resolved(&self, _: &str, _: &str, _: &str, _: u64) {}
        fn claim_control_op_item_for_dispatch(
            &self,
            _: &str,
            _: i64,
            _: bool,
        ) -> Result<super::ControlOpDispatchClaim, String> {
            Err("SQLITE_BUSY: database is locked".to_string())
        }
        fn reconcile_and_list_pending_control_ops(
            &self,
            _: &str,
            _: &str,
        ) -> Result<
            (
                Vec<super::PersistedControlOpItem>,
                Vec<super::PersistedControlOpItem>,
            ),
            String,
        > {
            Ok((Vec::new(), vec![self.resumable.clone()]))
        }
    }

    let item = super::PersistedControlOpItem {
        op_id: "op_retry".into(),
        sub_index: 0,
        rpc_key: "n:42".into(),
        rpc_id_num: 42,
        method: "session/set_model".into(),
        target_field: "model".into(),
        target_value: "claude-opus".into(),
        request_payload: r#"{"jsonrpc":"2.0","id":42,"method":"session/set_model"}"#.into(),
        status: "reserved".into(),
        error_message: String::new(),
        resolved_at_shim_seq: 0,
    };

    let store = super::RpcBindingStoreHandle::new(Arc::new(ClaimFailingStore {
        resumable: item.clone(),
    }));
    let (shim, _frame_tx) = orbit_shim::ShimClient::from_offline_replay_stream(
        0,
        0,
        Vec::new(),
        Vec::new(),
        Some("inst_1".into()),
    );

    let mut cfg = super::SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_retry".into(),
        provider: ProviderKind::Acp,
        executable: std::path::PathBuf::from("true"),
        orbit_exe: std::path::PathBuf::from("true"),
        shim_socket: std::env::temp_dir().join("unused_ctrl_retry.sock"),
        runtime_dir: std::env::temp_dir(),
        cwd: std::env::temp_dir(),
        extra_dirs: Vec::new(),
        attachments_dir: None,
        model: None,
        effort: None,
        fast_mode: false,
        mode: orbit_protocol::SessionMode::Default,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: true,
        shim_after_seq: Some(0),
        shim_seq_tracker: Arc::new(std::sync::atomic::AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: Vec::new(),
        persisted_deferred_prompts: Vec::new(),
        persisted_settled_turn_ids: std::collections::HashSet::new(),
        persisted_reattach_state: super::ReattachPersistenceContext {
            shim_generation_id: "gen_1".into(),
            rpc_binding_store: Some(store),
            ..Default::default()
        },
        fallback_handoff_context: None,
        persisted_running_bg_tasks: Vec::new(),
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    };
    cfg.persisted_reattach_state.persisted_pending_control_ops = vec![item.clone()];

    let mut reg = super::SessionRpcRegistry::from_session_config(&cfg, &shim, true);
    let (evt_tx, _evt_rx) = tokio::sync::mpsc::channel(16);

    let step_outcome = reg
        .resume_persisted_control_op_item(&shim, &evt_tx, &item, false, Some(5))
        .await;
    assert_eq!(
        step_outcome,
        super::ControlResumeStepOutcome::NeedsRetry,
        "transient claim error MUST return NeedsRetry instead of silently completing"
    );

    let mut failed = Vec::new();
    let reconcile_outcome = super::reconcile_reattach_control_ops(
        &shim,
        &evt_tx,
        &mut reg,
        &mut failed,
        Some(5),
        |_, _| None,
    )
    .await;
    assert_eq!(
        reconcile_outcome,
        super::ControlReconcileOutcome::NeedsRetry,
        "reconcile_reattach_control_ops MUST propagate NeedsRetry when resuming fails transiently"
    );
}

#[test]
fn pending_attribution_preserve_on_exit_retains_state_on_write_failure() {
    let dir = std::env::temp_dir().join(format!(
        "orbit_preserve_exit_err_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).expect("mkdir");
    let mut buf = super::PendingAttributionBuffer::with_persistent_journal(
        super::AttributionJournalConfig {
            dir: dir.clone(),
            prefix: "pending_attr_err".into(),
            agent_id: "ag_err".into(),
            shim_generation_id: "gen_err".into(),
            shim_instance_id: Some("inst_err".into()),
            exit_ledger_path: None,
        },
        4,
        1024 * 1024,
    );
    buf.push_stdout(Some(10), r#"{"a":1}"#.into())
        .expect("push frame 10");
    buf.simulate_closed_spill_writer_for_test();

    let tracker = super::UncertainPromptTracker::default();
    let err = buf
        .try_preserve_on_exit(&tracker, Some(1))
        .expect_err("closed writer must fail try_preserve_on_exit");
    assert!(err.contains("writer is not open"));
    assert!(
        !buf.is_empty(),
        "frames and spill MUST be retained when exit preservation write fails"
    );
    assert_eq!(buf.mem_len(), 1);
    assert!(buf.spill_path().is_some());

    // `preserve_on_exit` logs warning and likewise retains state on failure.
    buf.preserve_on_exit(&tracker, Some(1));
    assert!(!buf.is_empty());
    assert_eq!(buf.mem_len(), 1);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn reattach_prefers_exact_dispatch_and_keeps_persisted_order_on_ties() {
    let deferred = |id: &str| super::PersistedDeferredPrompt {
        message_id: id.into(),
        turn_id: format!("turn-{id}"),
        priority: super::DeferredPromptPriority::Queue,
        prompt: format!("body-{id}"),
        origin: PromptOrigin::Human,
        behavior: orbit_protocol::ActiveTurnBehavior::Queue,
        message_ids: vec![format!("source-{id}")],
    };
    let record = |id: &str, seq| orbit_shim::DispatchedPromptRecord {
        message_id: id.into(),
        turn_id: Some(format!("turn-{id}")),
        dispatched_after_seq: seq,
    };
    let empty = std::collections::HashSet::new();
    let mut seen = PromptMessageIdDeduper::default();
    let mut queue = std::collections::VecDeque::new();
    let mut router = super::hydrate_persisted_deferred_prompts(
        &[deferred("b"), deferred("a")],
        &[record("c", 5), record("a", 5), record("b", 8)],
        &[record("b", 5)],
        &empty,
        &empty,
        None,
        5,
        1,
        9,
        &mut seen,
        &mut None,
        &mut Default::default(),
        &mut queue,
    );
    assert!(queue.is_empty());
    let first = router.pop_ready_at_boot(5).expect("exact dispatch");
    assert_eq!(first.turn_id, "turn-b");
    assert_eq!(first.prompt, "body-b");
    assert_eq!(first.message_ids, ["source-b"]);
    assert_eq!(router.pop_ready_at_boot(5).expect("a").turn_id, "turn-a");
    assert_eq!(router.pop_ready_at_boot(5).expect("c").turn_id, "turn-c");
    assert!(!router.has_pending_turns());
    assert!(seen.contains(Some("c")));
}

#[tokio::test]
async fn jsonrpc_control_error_includes_data_details_and_receipt_tracks_live_waiter() {
    use super::control_ops::format_jsonrpc_control_error;
    use super::receipts::{ControlCommandOutcome, ControlCommandReceipt};

    let with_details = serde_json::json!({
        "code": -32603,
        "message": "Internal error",
        "data": { "details": "No module named 'hermes_old'" }
    });
    assert_eq!(
        format_jsonrpc_control_error("session/set_model", &with_details),
        "session/set_model rejected (-32603): Internal error: No module named 'hermes_old'"
    );

    let plain = serde_json::json!({
        "code": -32603,
        "message": "Internal error"
    });
    assert_eq!(
        format_jsonrpc_control_error("session/set_model", &plain),
        "session/set_model rejected (-32603): Internal error"
    );

    let with_str_data = serde_json::json!({
        "code": -32000,
        "message": "Failed",
        "data": "model_resolution_failed"
    });
    assert_eq!(
        format_jsonrpc_control_error("session/set_model", &with_str_data),
        "session/set_model rejected (-32000): Failed: model_resolution_failed"
    );

    // Live waiter is tracked accurately until consumed or dropped.
    let (receipt, mut handle) = ControlCommandReceipt::new();
    assert!(receipt.has_live_waiter());
    receipt.send(ControlCommandOutcome::Applied {
        persisted: Default::default(),
    });
    assert!(!receipt.has_live_waiter());
    assert!((&mut handle.rx).await.is_ok());

    let (receipt_dropped, handle_dropped) = ControlCommandReceipt::new();
    assert!(receipt_dropped.has_live_waiter());
    drop(handle_dropped);
    assert!(!receipt_dropped.has_live_waiter());
}

#[test]
fn step_cache_tracker_distinguishes_healthy_prefix_reuse_from_resets() {
    let mut tracker = super::StepCacheTracker::default();

    // Step 1: cold start (17.9k uncached, 0 cached) -> None hit %, 0 resets
    tracker.record_step(17_907, 0, 0);
    assert_eq!(tracker.peek_turn_cache(), (None, 0));

    // Step 2: huge new tool reads (25k uncached) while 100% of prior 17.9k prefix cached -> 0 resets!
    tracker.record_step(25_097, 17_908, 0);
    assert_eq!(tracker.peek_turn_cache(), (Some(42), 0));

    // Step 3: Gemini ~2,048-token cache block alignment tail (prev=43,005, cr=40,956) -> 0 resets!
    tracker.record_step(4_500, 40_956, 0);
    assert_eq!(tracker.peek_turn_cache(), (Some(90), 0));

    // Step 4: steady-state step -> 97% hit, 0 resets
    tracker.record_step(1_400, 45_456, 0);
    assert_eq!(tracker.take_turn_cache(), (Some(97), 0));

    // Cross-turn compaction -> counts exactly 1 reset and avoids double-counting first post-compaction step
    tracker.record_compaction();
    tracker.record_step(28_000, 0, 0);
    assert_eq!(tracker.take_turn_cache(), (None, 1));

    // Cross-turn model switch / server cache eviction (prev=28,000 -> cr=0) -> 1 reset, 0% hit
    tracker.record_step(32_000, 0, 0);
    assert_eq!(tracker.take_turn_cache(), (Some(0), 1));
}
