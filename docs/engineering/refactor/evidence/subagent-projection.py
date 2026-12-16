"""Run from the repository root on Linux with a candidate revision. Redirect stdout to CSV."""
import csv
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

BASE = "d5fd60e97e0a23ad680244d1f1d52ec9d79c30c0"
CORE = "crates/orbit-client-core/src/app_core/"
PROBE = r'''
use orbit_protocol::{ProviderSubagentEvent, TimelinePayload};
use std::hint::black_box;
use std::time::Instant;

fn main() {
    let mut args = std::env::args().skip(1);
    let case = args.next().expect("workload");
    let count: usize = args.next().expect("count").parse().expect("size");
    let raw: Vec<_> = (0..count).map(|i| ProviderSubagentEvent {
        seq: i as u64 + 1, parent_agent_id: "parent".into(), subagent_id: "child".into(),
        timestamp: chrono::DateTime::from_timestamp(i as i64, 0).expect("timestamp"),
        payload: if case == "retries" && i % 16 < 2 {
            TimelinePayload::Notice { level: "error".into(),
                message: format!("API error (attempt {}/5): busy", i % 16 + 1) }
        } else {
            TimelinePayload::AssistantMessage { item_id: format!("msg-{i:016}"),
                text: "x".repeat(1024), streaming: false }
        },
    }).collect();
    let start = Instant::now();
    let mut result = Vec::new();
    if case == "lookup" {
        let missing = TimelinePayload::AssistantThinking { item_id: "absent".into(), text: String::new() };
        for _ in 0..32 {
            let key = lookup(black_box(&missing));
            assert!(black_box(&raw).iter().all(|e| lookup(&e.payload) != key));
        }
    } else {
        let snapshot = black_box(&raw).clone();
        result = coalesce_provider_subagent_retry_events(SNAPSHOT);
        black_box(&result);
    }
    let ns = start.elapsed().as_nanos();
    let status = std::fs::read_to_string("/proc/self/status").expect("memory");
    let peak = status.lines().find(|s| s.starts_with("VmHWM:")).expect("RSS");
    println!("{ns} {}", peak.split_whitespace().nth(1).expect("KiB"));
    if std::env::var_os("COMPARE_JSON").is_some() {
        println!("{}", serde_json::to_string(&result).expect("serialize"));
    }
}
'''


def build(folder, revision, old):
    folder.mkdir()
    with sp.Popen(["git", "archive", revision], stdout=sp.PIPE) as archive:
        sp.run(["tar", "-xm", "-C", folder], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("archive failed")
    source = (folder / CORE / ("stage_cache.rs" if old else "provider_subagents/projection.rs")).read_text()
    if old:
        start = source.index("pub(super) fn provider_subagent_logical_key")
        end = source.index("pub(super) fn collect_running_provider_subagent_parents", start)
        body = source[start:end].replace("pub(super) fn", "fn").replace("provider_subagent_logical_key", "lookup")
    else:
        body = source[source.index("fn coalesce_provider_subagent_retry_events"):source.index("impl OrbitAppCore")]
        body += "fn lookup(p: &TimelinePayload) -> Option<(&'static str, &str)> { p.provider_subagent_key() }"
    examples = folder / "crates/orbit-protocol/examples"
    examples.mkdir(exist_ok=True)
    (examples / "snapshot.rs").write_text(PROBE.replace("SNAPSHOT", "&snapshot" if old else "snapshot") + body)
    cmd = ["cargo", "build", "--locked", "--release", "-p", "orbit-protocol",
           "--no-default-features", "--example", "snapshot", "--message-format=json-render-diagnostics"]
    records = sp.check_output(cmd, cwd=folder, text=True)
    exe, = [item["executable"] for item in map(json.loads, records.splitlines()) if item.get("executable")]
    return exe


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    builds = [build(root / "original", BASE, True), build(root / "candidate", sys.argv[1], False)]
    os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["case", "rows", "pair", "version", "ns", "peak_kib"])
    for case in ["messages", "retries", "lookup"]:
        for count in ["128", "4096"]:
            commands = [[exe, case, count] for exe in builds]
            samples = [sp.check_output(c, env=dict(os.environ, COMPARE_JSON="1")).splitlines()[1] for c in commands]
            if samples[0] != samples[1]:
                raise RuntimeError("projected JSON differs")
            for pair in range(100):
                for i in [pair % 2, 1 - pair % 2]:
                    ns, peak = sp.check_output(commands[i], text=True).split()
                    writer.writerow([case, count, pair, ["original", "candidate"][i], ns, peak])
