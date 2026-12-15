"""Run from the repo root on Linux. Pass a candidate commit and redirect stdout to CSV."""

import csv
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile


BASE = "f313043ffe880dc5a7b3bd6b2189d2b1ff058e31"
PROBE = r'''
use std::time::Instant;
use orbit_store::OrbitStore;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let store = OrbitStore::open(std::env::args().nth(1).expect("database"))?;
    if let Some(size) = std::env::args().nth(2) {
        let n: usize = size.parse()?;
        store.execute_raw_sql_batch(&format!(r#"
            WITH RECURSIVE ids(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM ids WHERE i < {n})
            INSERT INTO schedules (schedule_id, kind, name, cron_expr, prompt, status,
                                   target_json, created_at, updated_at)
            SELECT i, CASE WHEN i = 0 THEN 'heartbeat' ELSE 'schedule' END, 'check',
                   '0 * * * * *', hex(zeroblob(2048)), 'active',
                   '{{"type":"existing_agent","agent_id":"other"}}',
                   '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z' FROM ids"#))?;
        assert_eq!(store.list_schedules(true)?.len(), n + 1);
        return Ok(());
    }
    assert!(store.has_active_heartbeats_for_agent("other")?);
    let start = Instant::now();
    for _ in 0..8 {
        assert!(!store.has_active_heartbeats_for_agent("missing")?);
    }
    let elapsed = start.elapsed().as_nanos();
    let status = std::fs::read_to_string("/proc/self/status")?;
    let peak = status.lines().find(|line| line.starts_with("VmHWM:")).expect("peak RSS");
    println!("{elapsed} {}", peak.split_whitespace().nth(1).expect("KiB"));
    Ok(())
}
'''


def build(root, revision):
    src = root / revision
    src.mkdir()
    with sp.Popen(["git", "archive", revision], stdout=sp.PIPE) as archive:
        sp.run(["tar", "-xm", "-C", src], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("git archive failed")
    examples = src / "crates/orbit-store/examples"
    examples.mkdir(exist_ok=True)
    (examples / "heartbeat_lookup.rs").write_text(PROBE)
    command = ["cargo", "build", "--release", "--locked", "-p", "orbit-store",
               "--example", "heartbeat_lookup", "--message-format=json"]
    artifacts = sp.check_output(command, cwd=src, text=True)
    binary, = [a["executable"] for a in map(json.loads, artifacts.splitlines())
               if a.get("executable") and a["target"]["name"] == "heartbeat_lookup"]
    return shutil.copy(binary, root / (revision + ".bin"))


def main():
    candidate = sp.check_output(["git", "rev-parse", "--verify", sys.argv[1] + "^{commit}"],
                                text=True).strip()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        os.environ.setdefault("CARGO_TARGET_DIR", str(root / "target"))
        os.environ["ORBIT_HOME"] = str(root / "home")
        binaries = [(rev, build(root, rev)) for rev in (BASE, candidate)]
        # Compile on all available CPUs, then pin both probes to the same core.
        os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})
        out = csv.writer(sys.stdout, lineterminator="\n")
        out.writerow(["revision", "schedules", "sample", "eight_misses_ns", "peak_kib"])
        for n in (0, 128, 1024):
            path = root / str(n) / "orbit.db"
            sp.run([binaries[0][1], path, str(n)], check=True)
            for i in range(100):
                for rev, binary in (reversed(binaries) if i % 2 else binaries):
                    ns, peak = sp.check_output([binary, path], text=True).split()
                    out.writerow([rev, n, i, ns, peak])


if __name__ == "__main__":
    main()
