#!/usr/bin/env bash
# From the repository root, pass the candidate revision as the first argument.
# Compare the actual send_rpc_in_mesh implementations with the same in-process peer.
# Leave CARGO_TARGET_DIR unset or point it at a private, idle build directory.
set -euo pipefail
base=87a2cdbc36b39e63bfbae851428511f4e4d52610
candidate=$(git rev-parse --verify "${1:-HEAD}^{commit}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$tmp/target}"
export ORBIT_HOME="$tmp/home"
src=crates/orbit-daemon/src/connected_hosts
git archive "$base" | tar -xm -C "$tmp"
printf 'revision,cancelled,retained_waiters\n'
for rev in "$base" "$candidate"; do
    count='pending.lock().await.len()'
    if [[ $rev == "$candidate" ]]; then
        # Archive timestamps predate the first build. Reset them so Cargo rebuilds the
        # candidate's store as well as the daemon when both use the same target directory.
        git archive "$candidate" "$src.rs" "$src" crates/orbit-store/src | tar -xm -C "$tmp"
        count='pending.len()'
    fi
    {
        printf '\n#[cfg(test)]\nmod retention_probe {\n'
        git show "$candidate:$src/rpc_tests.rs" | sed '/^#\[tokio::test\]/,$d'
        cat <<'RUST'
#[tokio::test]
async fn count_cancelled_calls() {
    let (_dir, manager, mut rx) = online_peer().await;
    let pending = Arc::clone(&manager.links.read().await["registration"].pending_rpcs);
    for n in 1..=1024u128 {
        let id = Uuid::from_u128(n);
        let mut call = Box::pin(list_models(&manager, id, Duration::from_secs(30)));
        tokio::select! {
            result = &mut call => panic!("unexpected response {result:?}"),
            msg = rx.recv() => assert!(matches!(msg, Some(WireMessage::ListModels {request_id}) if request_id == id)),
        }
        drop(call);
        if matches!(n, 1 | 16 | 128 | 1024) {
RUST
        printf '            println!("%s,{n},{}", %s);\n' "$rev" "$count"
        printf '        }\n    }\n}\n}\n'
    } >> "$tmp/$src.rs"
    (cd "$tmp" && cargo test --locked -p orbit-daemon --lib \
        connected_hosts::retention_probe::count_cancelled_calls -- --exact --nocapture) |
        grep "^$rev,"
done
