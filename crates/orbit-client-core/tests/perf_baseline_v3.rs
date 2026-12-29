//! Phase 0 Authoritative Local Pipeline Performance Baseline (RFC §5.3).
//!
//! Run explicitly in release mode:
//!   `TMPDIR=/tmp cargo test --release -p orbit-client-core --test perf_baseline_v3 -- --ignored --nocapture`
//!
//! Avoids synthetic cache-hit bias by generating unique Rust source code per event (0% `syntect`
//! `CodeHighlightLruCache` hit rate), drops SQLite handles cleanly before directory cleanup,
//! samples 9 iterations to report real p50/p95 latencies, and writes the machine-verifiable JSON
//! baseline artifact to `docs/engineering/refactor/perf-baseline-v2.json`.

#![cfg(feature = "native")]

use std::path::PathBuf;
use std::time::Instant;

use chrono::Utc;
use orbit_client_core::render::parse_markdown_blocks;
use orbit_protocol::{TimelineEvent, TimelinePayload, WireMessage};
use orbit_store::OrbitStore;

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
    assert!(!sorted.is_empty());
    let idx = ((sorted.len() - 1) as f64 * pct).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

#[test]
#[ignore = "Release-mode multi-iteration benchmark; run with --release -- --ignored --nocapture"]
fn capture_v2_local_loopback_and_projection_baseline() {
    // Warm lazy static Grammar/Theme tables once before sampling.
    let _ = parse_markdown_blocks("```rust\nfn warm() {}\n```", false);

    const SAMPLES: usize = 9;
    const EVENTS_PER_SAMPLE: usize = 1_000;

    let mut wire_ms_samples = Vec::with_capacity(SAMPLES);
    let mut daemon_write_ms_samples = Vec::with_capacity(SAMPLES);
    let mut replica_write_ms_samples = Vec::with_capacity(SAMPLES);
    let mut ast_syntect_ms_samples = Vec::with_capacity(SAMPLES);
    let mut total_ms_samples = Vec::with_capacity(SAMPLES);
    let mut last_wire_bytes = 0usize;

    for iter in 0..SAMPLES {
        let events = unique_sample_events(EVENTS_PER_SAMPLE, iter);

        // 1. Loopback WireMessage JSON + Zstd framing
        let t0 = Instant::now();
        let mut wire_bytes = 0usize;
        for ev in &events {
            let msg = WireMessage::TimelineLive {
                event: Box::new(ev.clone()),
            };
            let frame = msg.encode_zstd(1).expect("encode zstd");
            wire_bytes += frame.len();
            let decoded = WireMessage::decode_zstd(&frame).expect("decode zstd");
            assert!(matches!(decoded, WireMessage::TimelineLive { .. }));
        }
        let wire_ms = t0.elapsed().as_secs_f64() * 1000.0;
        last_wire_bytes = wire_bytes;

        // 2. Daemon authoritative DB write vs Client Replica SQLite double-write
        let tmp_dir =
            std::env::temp_dir().join(format!("orbit_v3_bench_{}_{}", iter, uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");
        let daemon_ms;
        let replica_ms;
        {
            let daemon_store = OrbitStore::open(tmp_dir.join("orbit.db")).expect("open daemon db");
            let t_d = Instant::now();
            for chunk in events.chunks(64) {
                daemon_store
                    .upsert_replica_timeline_events_batch_for_host("local_daemon", chunk)
                    .expect("daemon batch write");
            }
            daemon_ms = t_d.elapsed().as_secs_f64() * 1000.0;

            let replica_store =
                OrbitStore::open(tmp_dir.join("client-replica.sqlite")).expect("open replica db");
            let t_r = Instant::now();
            for chunk in events.chunks(64) {
                replica_store
                    .upsert_replica_timeline_events_batch_for_host("host_local", chunk)
                    .expect("replica batch write");
            }
            replica_ms = t_r.elapsed().as_secs_f64() * 1000.0;
            drop(replica_store);
            drop(daemon_store);
        }
        let _ = std::fs::remove_dir_all(&tmp_dir);

        // 3. Uncached Rust Markdown AST + Syntect highlighting (`Vec<RichBlockView>`)
        let t2 = Instant::now();
        let mut block_count = 0usize;
        for ev in &events {
            if let TimelinePayload::AssistantMessage {
                text, streaming, ..
            } = &ev.payload
            {
                block_count += parse_markdown_blocks(text, *streaming).len();
            }
        }
        let ast_ms = t2.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(block_count, EVENTS_PER_SAMPLE * 3);

        wire_ms_samples.push(wire_ms);
        daemon_write_ms_samples.push(daemon_ms);
        replica_write_ms_samples.push(replica_ms);
        ast_syntect_ms_samples.push(ast_ms);
        // Client-side avoidable local overhead = wire_json_zstd + client_replica_write + rust_ast_syntect
        total_ms_samples.push(wire_ms + replica_ms + ast_ms);
    }

    for s in [
        &mut wire_ms_samples,
        &mut daemon_write_ms_samples,
        &mut replica_write_ms_samples,
        &mut ast_syntect_ms_samples,
        &mut total_ms_samples,
    ] {
        s.sort_by(|a, b| a.total_cmp(b));
    }

    let report = serde_json::json!({
        "benchmark": "v2_local_pipeline_1000_unique_code_events",
        "samples": SAMPLES,
        "events_per_sample": EVENTS_PER_SAMPLE,
        "wire_compressed_bytes_per_1000": last_wire_bytes,
        "wire_json_zstd_ms": {
            "p50": (percentile_ms(&wire_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&wire_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "daemon_sqlite_write_ms": {
            "p50": (percentile_ms(&daemon_write_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&daemon_write_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "client_replica_double_write_ms": {
            "p50": (percentile_ms(&replica_write_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&replica_write_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "rust_uncached_markdown_syntect_ast_ms": {
            "p50": (percentile_ms(&ast_syntect_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&ast_syntect_ms_samples, 0.95) * 100.0).round() / 100.0
        },
        "client_avoidable_local_overhead_ms": {
            "p50": (percentile_ms(&total_ms_samples, 0.50) * 100.0).round() / 100.0,
            "p95": (percentile_ms(&total_ms_samples, 0.95) * 100.0).round() / 100.0
        }
    });

    let out_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../docs/engineering/refactor/perf-baseline-v2.json");
    let pretty = serde_json::to_string_pretty(&report).expect("serialize report");
    if std::env::var("ORBIT_WRITE_BASELINE").ok().as_deref() == Some("1") {
        std::fs::write(&out_path, format!("{pretty}\n")).expect("write perf-baseline-v2.json");
    }
    println!("[PHASE0_TRUE_BASELINE] {pretty}");
}
