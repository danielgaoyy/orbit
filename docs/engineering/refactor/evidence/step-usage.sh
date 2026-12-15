#!/usr/bin/env bash
# Run from the repository root, optionally pinned to one CPU with taskset.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=d5fd60e97e0a23ad680244d1f1d52ec9d79c30c0
candidate=92e9d30bae2e5d1364b94726b9c8f26d6888a3e6
src=crates/orbit-providers/src

git show "$base:$src/claude.rs" | sed -n '3922,4046p' > "$tmp/original.rs"
git show "$candidate:$src/claude/step_usage.rs" > "$tmp/step_usage.rs"
git show "$candidate:$src/claude.rs" | sed -n '3913,3986p' | diff -u <(tail -n 74 "$tmp/original.rs") -
git show "$candidate:Cargo.lock" > "$tmp/Cargo.lock"
cat > "$tmp/Cargo.toml" <<'TOML'
[package]
name = "orbit-usage-compare"
version = "0.1.0"
edition = "2024"

[[bin]]
name = "orbit-usage-compare"
path = "main.rs"

[dependencies]
serde_json = "=1.0.154"
TOML
git show "$candidate:Cargo.toml" | sed -n '/^\[profile.release\]$/,/^$/p' >> "$tmp/Cargo.toml"
cat > "$tmp/main.rs" <<'RUST'
use serde_json::{Value, json};
use std::{collections::HashMap, hint::black_box, time::Instant};
include!("original.rs");
mod step_usage;
type Quad = (u64, u64, u64, u64);

fn measure(frames: &[Value], optimized: bool, repeat: usize) -> (u128, Vec<Option<Quad>>) {
    let mut results = Vec::with_capacity(frames.len());
    let n = frames.len() as u64 / 3;
    let expected_tokens = n * (n + 1) / 2 + n * (11 + 6 + 9);
    let start = Instant::now();
    for _ in 0..repeat {
        results.clear();
        if optimized {
            let mut usage = step_usage::ClaudeStepUsage::default();
            for frame in frames {
                results.push(
                    usage
                        .record(black_box(frame))
                        .map(|q| (q.input, q.output, q.cache_read, q.cache_write)),
                );
            }
            let final_usage = usage.reset();
            assert_eq!(final_usage.total_tokens(), expected_tokens);
        } else {
            let mut usage = HashMap::new();
            let mut anonymous = 0;
            for frame in frames {
                results.push(record_claude_step_usage(
                    &mut usage,
                    &mut anonymous,
                    black_box(frame),
                ));
            }
            let final_usage = sum_claude_step_usages(&usage);
            assert_eq!(final_usage.total_tokens(), expected_tokens);
            usage.clear();
        }
        black_box(&results);
    }
    (start.elapsed().as_nanos() / repeat as u128, results)
}
fn main() {
    println!("n,trial,d5fd60e9_ns,92e9d30b_ns");
    for (n, repeat) in [(8, 256), (128, 16), (1024, 2), (4096, 1)] {
        let frames = (0..n).flat_map(|i| [1u64, 11, 11].into_iter().map(move |output| json!({
            "message":{"id":format!("frame-{i}"),"usage":{"input_tokens":i+1,"output_tokens":output,"cache_read_input_tokens":6,"cache_creation_input_tokens":9}}
        }))).collect::<Vec<_>>();
        for trial in 0..=100 {
            let first = trial % 2 == 0;
            let a = measure(&frames, first, repeat);
            let b = measure(&frames, !first, repeat);
            assert_eq!(a.1, b.1);
            if trial > 0 {
                let (old, new) = if first { (b.0, a.0) } else { (a.0, b.0) };
                println!("{n},{trial},{old},{new}");
            }
        }
    }
}
RUST
CARGO_TARGET_DIR="$tmp/target" cargo run --release --quiet --manifest-path "$tmp/Cargo.toml"
