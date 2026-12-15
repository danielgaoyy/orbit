#!/usr/bin/env bash
# Run from the repository root. Pin both revisions for reproducible runs.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=b449a9d5797b646e320e3df480c87bc5b47c5fd7
candidate_blob=7be227174907b70d8d5754c61fa59fa5ce3cdd85
driver=crates/orbit-providers/src/driver

# Compile the two pure routing implementations against the same value types.
# No serialization or async transport participates in this measurement.
git show "$base:$driver/types.rs" | sed -n '125,143p;180,220p;536,546p' |
    sed '/#\[serde/d;s/, Serialize, Deserialize//g' > "$tmp/types.rs"
git show "$base:$driver/receipts.rs" | sed -n '136,193p' >> "$tmp/types.rs"
git show "$base:crates/orbit-shim/src/ledger.rs" | sed -n '26,33p' |
    sed '/#\[serde/d;s/, Serialize, Deserialize//g' > "$tmp/record.rs"
for version in before after; do
    blob="$base:$driver/reattach.rs"
    if [[ $version == after ]]; then blob=$candidate_blob; fi
    git cat-file blob "$blob" |
        sed -n '/^\/\/\/ Authoritative frame-boundary/,$p' > "$tmp/$version.rs"
done

cat > "$tmp/main.rs" <<'RUST'
#![allow(dead_code)]
use std::collections::{HashMap, HashSet, VecDeque};
use std::{hint::black_box, time::Instant};
mod orbit_shim { include!("record.rs"); }
use orbit_shim::DispatchedPromptRecord as Record;
#[derive(Debug, Clone)]
enum ActiveTurnBehavior { Queue }
mod driver { use super::*; include!("types.rs"); }
use driver::*;
mod before { use super::*; include!("before.rs"); }
mod after { use super::*; include!("after.rs"); }

fn main() {
    // Compare every routed turn, priority queue and deduper entry before timing.
    let mut seed = 721031_u64;
    let mut next = |n| {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        seed.rotate_left(17) % n
    };
    let make_prompt = |i: u64| PersistedDeferredPrompt {
        message_id: format!("m{i}"), turn_id: format!("t{i}"), prompt: format!("body-{i}"),
        priority: [DeferredPromptPriority::HumanSteer, DeferredPromptPriority::Queue,
            DeferredPromptPriority::InterruptReplacement][i as usize % 3],
        message_ids: vec![format!("m{i}")], origin: PromptOrigin::Human,
        behavior: ActiveTurnBehavior::Queue,
    };
    for _ in 0..10000 {
        let mut records = vec![];
        for _ in 0..next(25) {
            let i = next(16);
            let turn_id = match next(9) {
                0 => None, 1 => Some(" ".into()), 2 => Some(format!(" t{i} ")),
                3 => Some("t3".into()), _ => Some(format!("t{i}")),
            };
            records.push(Record { message_id: format!("m{i}"), turn_id, dispatched_after_seq: next(9) });
        }
        let split = next(records.len() as u64 + 1) as usize;
        let persisted: Vec<_> = (0..next(12)).map(|_| make_prompt(next(16))).collect();
        let mut subset = || (0..16).filter(|_| next(4)==0).map(|i| format!("t{i}")).collect::<HashSet<_>>();
        let (done, known, live) = (subset(), subset(), subset());
        let active = (next(2)==0).then(|| format!("t{}", next(16)));
        let (boot, first, latest, idle, max) = (next(9),next(10),next(12),next(2)==0,next(10));
        macro_rules! snapshot {
            ($m:ident) => {{
                let mut seen = PromptMessageIdDeduper::default();
                let mut intr = None;
                let (mut steer, mut queue) = (VecDeque::new(), VecDeque::new());
                let router = $m::hydrate_persisted_deferred_prompts_with_settlement(
                    &persisted, &records[split..], &records[..split], &done, &known, active.as_deref(),
                    boot,first,latest,idle,max,&live,&mut seen,&mut intr,&mut steer,&mut queue);
                let ids: Vec<_> = (0..16).map(|i| seen.contains(Some(&format!("m{i}")))).collect();
                format!("{router:?} {intr:?} {steer:?} {queue:?} {ids:?}")
            }}
        }
        assert_eq!(snapshot!(before), snapshot!(after));
    }
    eprintln!("10000 routing snapshots matched");
    println!("records,persisted,trial,before_ns,after_ns");
    for (n, count, repeat) in [(8,1,256),(128,8,16),(4096,1,1),(4096,4096,1)] {
        let records: Vec<_> = (0..n).map(|i| Record {
            message_id: format!("m{i}"), turn_id: Some(format!("t{i}")), dispatched_after_seq: i,
        }).collect();
        let persisted: Vec<_> = (n-count..n).map(make_prompt).collect();
        let empty = HashSet::new();
        macro_rules! measure {
            ($m:ident) => {{
                let t = Instant::now();
                for _ in 0..repeat {
                    let mut seen = PromptMessageIdDeduper::default();
                    let mut intr = None;
                    let (mut steer, mut queue) = (VecDeque::new(), VecDeque::new());
                    let router = $m::hydrate_persisted_deferred_prompts_with_settlement(
                        black_box(&persisted),black_box(&records),&[],&empty,&empty,None,n,1,n,
                        true,n,&empty,&mut seen,&mut intr,&mut steer,&mut queue);
                    assert!(router.has_pending_turns());
                    black_box((router, intr, steer, queue, seen));
                }
                t.elapsed().as_nanos() / repeat
            }}
        }
        for trial in 0..=100 {
            let (a,b) = if trial%2==0 { (measure!(before), measure!(after)) }
                else { let b=measure!(after); (measure!(before),b) };
            if trial>0 { println!("{n},{count},{trial},{a},{b}"); }
        }
    }
}
RUST
rustc --edition=2024 -C opt-level=s -C lto=thin -C codegen-units=16 -C strip=symbols -C panic=abort "$tmp/main.rs" -o "$tmp/compare"
"$tmp/compare"
