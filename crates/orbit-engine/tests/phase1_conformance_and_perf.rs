//! Phase 1 Golden Conformance Verification & Native v3 1,000-Event Local Pipeline Benchmark.

#![cfg(feature = "native")]

use std::path::PathBuf;
use std::time::Instant;

use chrono::Utc;
use orbit_client_core::diagram::DiagramKind;
use orbit_engine::conformance::write_or_check_conformance_suites;
use orbit_engine::{
    FleetSlotInterner, build_turn_step_index, render_diagram_to_display_list,
    render_math_to_display_list,
};
use orbit_ffi_c::{
    OrbitDualPriorityChannel, OrbitStreamKind, read_page_header_le, read_record_header_le,
    slice_page_span,
};
use orbit_protocol::{
    AgentMessageSessionKind, TimelineBinaryFrame, TimelineEvent, TimelinePayload,
};
use orbit_syntax::{
    OrbitLineLexState, OrbitMarkdownSpanC, OrbitMarkdownSpanKind, OrbitSyntaxLang,
    OrbitSyntaxTokenC, extract_fenced_code_body_range, highlight_code_into, scan_markdown_spans,
};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repo root")
}

#[test]
fn conformance_golden_vectors_stay_in_sync_and_cover_120_plus_cases() {
    let out_dir = repo_root().join("tests/conformance");
    let check_only = std::env::var("ORBIT_EXPORT_CONFORMANCE").ok().as_deref() != Some("1");
    if !check_only || !out_dir.join("turn-and-steer-grouping.json").exists() {
        let count = write_or_check_conformance_suites(&out_dir, false).expect("export conformance");
        assert!(count >= 120, "expected >= 120 golden vectors, got {count}");
    }
    let verified = write_or_check_conformance_suites(&out_dir, true).expect("verify conformance");
    assert!(verified >= 120);
}

#[test]
fn mermaid_and_latex_math_compile_to_native_vector_display_lists_without_webview() {
    let mmd = "flowchart LR\n  A[Orbit Daemon] --> B[orbit-os-ipc]\n  B --> C[OrbitBatchPage]";
    let dl = render_diagram_to_display_list(DiagramKind::Mermaid, mmd, true)
        .expect("compile real Mermaid diagram");
    assert!(dl.width_pt > 50.0 && dl.height_pt > 20.0);
    assert!(!dl.commands.is_empty());

    let math = render_math_to_display_list(
        r"\int_{0}^{\infty} e^{-x^2} dx = \frac{\sqrt{\pi}}{2}",
        true,
        16.0,
        true,
    )
    .expect("compile 2D LaTeX math");
    assert!(math.width_pt > 40.0 && math.height_pt > 20.0);
    assert!(!math.commands.is_empty());
}

fn unique_sample_events(count: usize, iter_seed: usize) -> Vec<TimelineEvent> {
    (1..=count)
        .map(|i| {
            let text = format!(
                "Turn #{i} (iter {iter_seed}) — verifying zero-copy batch ring alignment:\n\n\
                 ```rust\n\
                 #[repr(C)]\n\
                 pub struct RecordSlot_{iter_seed}_{i} {{\n\
                     pub seq: u64,\n\
                     pub epoch: u32,\n\
                     pub checksum_{i}: u32,\n\
                 }}\n\
                 pub fn compute_slot_{iter_seed}_{i}(v: u64) -> u64 {{ v.wrapping_mul({}) ^ {} }}\n\
                 ```\n\n\
                 - Verified `_Static_assert(sizeof(OrbitRecordHeaderC) == 64)` for batch `{i}`.\n",
                (i * 131) + 7,
                (iter_seed * 977) + i
            );
            TimelineEvent {
                seq: i as u64,
                epoch: 1,
                agent_id: "ag_bench_local_1".to_string(),
                turn_id: Some(format!("turn_{}", (i - 1) / 4)),
                timestamp: Utc::now(),
                payload: TimelinePayload::AssistantMessage {
                    item_id: format!("msg_{iter_seed}_{i}"),
                    text,
                    streaming: false,
                },
            }
        })
        .collect()
}

fn percentile_ms(sorted: &[f64], pct: f64) -> f64 {
    let idx = ((sorted.len() - 1) as f64 * pct).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

#[test]
#[ignore = "Release-mode Phase 1 v3 vs v2 benchmark; run with --release -- --ignored --nocapture"]
fn benchmark_v3_local_pipeline_achieves_over_50pct_cpu_reduction_vs_v2_baseline() {
    const SAMPLES: usize = 9;
    const EVENTS_PER_SAMPLE: usize = 1_000;

    let baseline_path = repo_root().join("docs/engineering/refactor/perf-baseline-v2.json");
    let baseline_raw = std::fs::read_to_string(&baseline_path).expect("read perf-baseline-v2.json");
    let baseline_json: serde_json::Value =
        serde_json::from_str(&baseline_raw).expect("parse perf-baseline-v2.json");
    let v2_p50_ms = baseline_json["client_avoidable_local_overhead_ms"]["p50"]
        .as_f64()
        .expect("v2 p50");

    let mut ipc_tlv_ms_samples = Vec::with_capacity(SAMPLES);
    let mut batch_and_syntax_ms_samples = Vec::with_capacity(SAMPLES);
    let mut total_v3_ms_samples = Vec::with_capacity(SAMPLES);
    let mut last_ipc_bytes = 0usize;

    let channel = OrbitDualPriorityChannel::default();
    let mut interner = FleetSlotInterner::new();
    let mut md_buf = [OrbitMarkdownSpanC::default(); 64];
    let mut tok_buf = [OrbitSyntaxTokenC::default(); 256];

    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("tokio rt");
    let ipc_tmp = tempfile::tempdir().expect("ipc tempdir");
    let secret = orbit_crypto::generate_pairing_secret();
    let (mut srv_writer, mut cli_reader) = rt.block_on(async {
        let listener = orbit_os_ipc::OsIpcListener::bind(ipc_tmp.path()).expect("bind local ipc");
        let sec_srv = secret.clone();
        let srv_fut = async move {
            orbit_os_ipc::accept_authenticated(&listener, &sec_srv)
                .await
                .expect("server auth")
        };
        let cli_fut = async {
            orbit_os_ipc::connect_authenticated(ipc_tmp.path(), &secret)
                .await
                .expect("client auth")
        };
        let ((_srv_rd, srv_wr), (cli_rd, _cli_wr)) = tokio::join!(srv_fut, cli_fut);
        (srv_wr, cli_rd)
    });

    for iter in 0..SAMPLES {
        let events = unique_sample_events(EVENTS_PER_SAMPLE, iter);

        // 1. Live kernel `orbit-os-ipc` socket (`UnixStream` / Named Pipe) + Binary TLV encode & decode
        //    (real OS syscalls, Tokio async I/O, 0 JSON, 0 Zstd, 0 WS mask)
        let req_id = uuid::Uuid::new_v4();
        let t0 = Instant::now();
        let bin = TimelineBinaryFrame::encode_timeline_catchup_ref(
            req_id,
            "ag_bench",
            &events,
            false,
            false,
            &[],
        );
        let ipc_bytes = bin.len();
        let decoded_events = rt.block_on(async {
            let send_fut = srv_writer.write_raw_tagged(orbit_os_ipc::IPC_TAG_TIMELINE_BINARY, &bin);
            let recv_fut = cli_reader.read_frame();
            let (send_res, recv_res) = tokio::join!(send_fut, recv_fut);
            send_res.expect("ipc socket write");
            match recv_res.expect("ipc socket read").expect("frame") {
                orbit_os_ipc::IpcFrame::TimelineBinary(tb) => match *tb {
                    TimelineBinaryFrame::TimelineCatchup { events, .. } => events,
                    other => panic!("unexpected frame: {other:?}"),
                },
                other => panic!("unexpected ipc frame: {other:?}"),
            }
        });
        let ipc_ms = t0.elapsed().as_secs_f64() * 1000.0;
        last_ipc_bytes = ipc_bytes;

        // 2. Client Replica double-write = 0.00 ms (`is_local == true` skips `ReplicaWriter`)!

        // 3. `TurnStepIndex` + `OrbitDualPriorityChannel` 64B `OrbitBatchPage` drain + `orbit-syntax`
        //    Markdown & Rust lexer with dual UTF-8/UTF-16 offsets!
        let t1 = Instant::now();
        let turn_idx = build_turn_step_index(
            &decoded_events,
            AgentMessageSessionKind::PrimaryConversation,
        );
        assert_eq!(turn_idx.turns.len(), EVENTS_PER_SAMPLE / 4);

        for ev in &decoded_events {
            let target = interner.resolve_target(
                "host_local",
                &ev.agent_id,
                ev.turn_id.as_deref(),
                OrbitStreamKind::MainTimeline,
            );
            channel.push_timeline_event(target, ev);
        }

        let mut drained_records = 0usize;
        let mut highlighted_tokens = 0usize;
        channel.drain_scoped(128, |page| {
            let raw = page.as_bytes();
            let hdr = read_page_header_le(raw).expect("page hdr");
            for idx in 0..(hdr.record_count as usize) {
                let rec = read_record_header_le(raw, &hdr, idx).expect("rec hdr");
                let text = std::str::from_utf8(
                    slice_page_span(raw, rec.primary_span).expect("primary span"),
                )
                .expect("utf8");
                let md_stats = scan_markdown_spans(text, false, &mut md_buf);
                for sp in &md_buf[..md_stats.written_spans] {
                    if sp.kind == OrbitMarkdownSpanKind::CodeBlock as u16 {
                        let (b_u8_s, b_u8_e, b_u16_s, _b_u16_e) =
                            extract_fenced_code_body_range(text, sp);
                        let code_slice = &text[b_u8_s as usize..b_u8_e as usize];
                        let h_stats = highlight_code_into(
                            OrbitSyntaxLang::Rust,
                            code_slice,
                            OrbitLineLexState::NORMAL,
                            b_u8_s,
                            b_u16_s,
                            &mut tok_buf,
                        );
                        highlighted_tokens += h_stats.written_tokens;
                    }
                }
                drained_records += 1;
            }
        });
        let syntax_ms = t1.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(drained_records, EVENTS_PER_SAMPLE);
        assert!(
            highlighted_tokens >= EVENTS_PER_SAMPLE * 20,
            "unexpected highlighted_tokens={highlighted_tokens}"
        );

        ipc_tlv_ms_samples.push(ipc_ms);
        batch_and_syntax_ms_samples.push(syntax_ms);
        total_v3_ms_samples.push(ipc_ms + syntax_ms);
    }

    for s in [
        &mut ipc_tlv_ms_samples,
        &mut batch_and_syntax_ms_samples,
        &mut total_v3_ms_samples,
    ] {
        s.sort_by(|a, b| a.total_cmp(b));
    }

    let v3_p50_ms = percentile_ms(&total_v3_ms_samples, 0.50);
    let v3_p95_ms = percentile_ms(&total_v3_ms_samples, 0.95);
    let cpu_reduction_pct = ((v2_p50_ms - v3_p50_ms) / v2_p50_ms) * 100.0;

    let report = serde_json::json!({
        "benchmark": "v3_local_pipeline_1000_unique_code_events",
        "samples": SAMPLES,
        "events_per_sample": EVENTS_PER_SAMPLE,
        "ipc_binary_tlv_bytes_per_1000": last_ipc_bytes,
        "ipc_binary_tlv_ms": {
            "p50": (percentile_ms(&ipc_tlv_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&ipc_tlv_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "client_replica_double_write_ms": {
            "p50": 0.0,
            "p95": 0.0
        },
        "batch_slab_and_orbit_syntax_utf16_ms": {
            "p50": (percentile_ms(&batch_and_syntax_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&batch_and_syntax_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "v3_total_client_pipeline_ms": {
            "p50": (v3_p50_ms * 100.0).round() / 100.0,
            "p95": (v3_p95_ms * 100.0).round() / 100.0
        },
        "v2_baseline_p50_ms": v2_p50_ms,
        "cpu_reduction_pct": (cpu_reduction_pct * 100.0).round() / 100.0
    });

    let out_path = repo_root().join("docs/engineering/refactor/perf-phase1-v3.json");
    std::fs::write(
        &out_path,
        format!("{}\n", serde_json::to_string_pretty(&report).expect("json")),
    )
    .expect("write perf-phase1-v3.json");
    println!(
        "[PHASE1_V3_BENCHMARK] {}",
        serde_json::to_string_pretty(&report).expect("json")
    );

    assert!(
        cpu_reduction_pct >= 50.0,
        "Phase 1 Exit Gate requires >= 50% CPU reduction vs v2 baseline ({v2_p50_ms} ms); got {v3_p50_ms} ms ({cpu_reduction_pct:.2}%)"
    );
}
