//! REAL LIVE 3-CLI End-to-End Collaboration Test (`claude` + `codex` + `agy`).
//!
//! Marked `#[ignore]` so offline CI never invokes external LLM providers.
//! Execute locally against all 3 real installed CLIs with:
//!   `cargo test -p orbit-cli --test e2e_live_all_clis -- --ignored --nocapture`
//!
//! Safety:
//! - Uses a completely isolated temporary `ORBIT_HOME` (never touches `~/.orbit`).
//! - Uses a temporary non-git parent folder containing a real nested Git repository (`rate_limiter/`).
//!
//! Scenario (Hard Multi-Agent Engineering Mission across ALL 3 CLIs):
//! 1. Non-Git parent (`mission_sandbox/`) with nested Git repo (`rate_limiter/`):
//!    - Verifies `InspectGitRepos` detects `is_git_repo = false` on parent and discovers `rate_limiter`.
//! 2. Dual `OrbitAppCore` clients (`device_a` + `device_b`) connected to the live daemon:
//!    - Verifies real-time cross-device read/unread, ManualUnread, pin, and manual project drag reorder sync.
//! 3. **Claude Code (`claude`)** as `@architect` (Local in `rate_limiter/`):
//!    - Diagnoses two real bugs in `limiter.py` (refill clamping + fractional rounding bug) and designs
//!      a new `SlidingWindowLog` rate limiter, writing the spec to `BOARD.md` via `workspace_board_update`.
//! 4. **Codex (`codex`)** as `@impl` (Isolated Git Worktree of nested repo `rate_limiter/` inside the SAME Mission Workspace):
//!    - Reads `BOARD.md` via `workspace_board_read`, implements the bug fixes + `SlidingWindowLog` + tests
//!      inside its isolated worktree, runs `python3 -m unittest discover -v` until all tests pass, and
//!      updates `BOARD.md` via `workspace_board_update`.
//!    - Verifies the nested-repo worktree folds cleanly under `mission_sandbox` in `fleet_sidebar()`!
//! 5. **Antigravity (`agy`)** as `@reviewer` (`plan` mode inside the SAME Mission Workspace):
//!    - Uses `workspace_peers`, `workspace_board_read`, and `read_peer_context(handle="impl")` to inspect
//!      `@impl`'s worktree changes, verifies correctness, and appends a `"Review Verdict"` section to `BOARD.md`.
//! 6. Verifies all 3 real CLIs (`claude`, `codex`, `agy`) coexist inside ONE multi-agent Mission Workspace
//!    with live `<orbit-workspace>` roster awareness, shared `BOARD.md` updates from all 3 CLIs, and passing tests.

mod common;

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use common::{
    app_create_agent_req, assert_wait_sync, drop_core, find_agent_card, init_git_repo_with_files,
    new_temp_dir as temp_dir, open_and_connect_core as open_and_connect, spawn_daemon_with_uri,
    spawn_peer_req, wait_agent_card, wait_until_sync_poll,
};
use orbit_client_core::sidebar::{SidebarProjectSort, SidebarThreadFilter};
use orbit_protocol::{AttentionState, ProviderKind, SessionMode};

const BUGGY_LIMITER_PY: &str = r#""""Rate limiter primitives for Orbit live 3-CLI mission benchmark."""

from dataclasses import dataclass
from typing import Callable, Deque
from collections import deque
import time


class TokenBucket:
    """Classic token bucket rate limiter with injectable monotonic clock."""

    def __init__(
        self,
        capacity: float,
        refill_rate_per_sec: float,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        if capacity <= 0 or refill_rate_per_sec <= 0:
            raise ValueError("capacity and refill_rate_per_sec must be positive")
        self.capacity = float(capacity)
        self.refill_rate = float(refill_rate_per_sec)
        self._clock = clock
        self._tokens = float(capacity)
        self._last_ts = self._clock()

    def _refill(self) -> None:
        now = self._clock()
        elapsed = now - self._last_ts
        # BUG 1: does not guard against backward clock skew and fails to clamp to self.capacity
        self._tokens = self._tokens + elapsed * self.refill_rate
        self._last_ts = now

    def allow(self, cost: float = 1.0) -> bool:
        if cost <= 0:
            raise ValueError("cost must be positive")
        self._refill()
        # BUG 2: uses `>` instead of `>=` so exact remaining tokens are wrongly rejected
        if self._tokens > cost:
            self._tokens -= cost
            return True
        return False

    @property
    def available_tokens(self) -> float:
        self._refill()
        return self._tokens
"#;

const INITIAL_TEST_LIMITER_PY: &str = r#"import unittest
from limiter import TokenBucket


class FakeClock:
    def __init__(self, start: float = 100.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class TestTokenBucket(unittest.TestCase):
    def test_exact_capacity_consumption_allowed(self) -> None:
        clk = FakeClock()
        bucket = TokenBucket(capacity=3, refill_rate_per_sec=1.0, clock=clk)
        self.assertTrue(bucket.allow(1))
        self.assertTrue(bucket.allow(1))
        self.assertTrue(bucket.allow(1))
        self.assertFalse(bucket.allow(1))

    def test_refill_clamped_to_capacity(self) -> None:
        clk = FakeClock()
        bucket = TokenBucket(capacity=5, refill_rate_per_sec=2.0, clock=clk)
        clk.advance(100.0)
        self.assertLessEqual(bucket.available_tokens, 5.0)


if __name__ == "__main__":
    unittest.main()
"#;

fn init_nested_rate_limiter_repo(repo: &Path) {
    init_git_repo_with_files(
        repo,
        "main",
        &[
            ("limiter.py", BUGGY_LIMITER_PY),
            ("test_limiter.py", INITIAL_TEST_LIMITER_PY),
        ],
        "initial buggy rate limiter",
    );
}

async fn wait_for_peer_idle(
    rt: &orbit_daemon::DaemonRuntime,
    handle: &str,
    timeout: Duration,
) -> orbit_protocol::AgentSummary {
    let done = wait_until_sync_poll(timeout, Duration::from_millis(500), || {
        let Ok(agents) = rt.store.list_agents_filtered(None, false, false, None) else {
            return false;
        };
        let Some(ag) = agents.iter().find(|a| a.handle.as_deref() == Some(handle)) else {
            return false;
        };
        let has_reply = rt
            .store
            .last_assistant_message_text(&ag.agent_id)
            .ok()
            .flatten()
            .is_some_and(|t| !t.trim().is_empty());
        let settled = matches!(
            ag.status,
            orbit_protocol::AgentStatus::Idle | orbit_protocol::AgentStatus::Error { .. }
        );
        settled && has_reply
    })
    .await;

    let agents = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("list agents");
    let ag = agents
        .into_iter()
        .find(|a| a.handle.as_deref() == Some(handle))
        .unwrap_or_else(|| panic!("peer @{handle} never created"));
    if !done {
        let last_status = format!("{:?}", ag.status);
        let tail = rt
            .store
            .last_assistant_message_text(&ag.agent_id)
            .ok()
            .flatten()
            .unwrap_or_default();
        panic!(
            "Timed out waiting for peer @{handle} (id={}, provider={:?}) to settle! status={last_status} tail={tail}",
            ag.agent_id, ag.provider
        );
    }
    let reply = rt
        .store
        .last_assistant_message_text(&ag.agent_id)
        .ok()
        .flatten()
        .unwrap_or_default();
    println!(
        "\n[LIVE E2E] Peer @{handle} ({:?}) finished! cwd={} reply_preview={}\n",
        ag.provider,
        ag.cwd,
        reply.chars().take(300).collect::<String>()
    );
    ag
}

#[tokio::test(flavor = "multi_thread", worker_threads = 6)]
#[ignore = "Live 3-CLI integration test (invokes real claude, codex, agy CLIs)"]
async fn live_all_three_clis_mission_workspace_sync_and_nested_worktree() {
    let installed = orbit_providers::discover_installed_providers();
    let kinds: Vec<ProviderKind> = installed.iter().map(|p| p.kind).collect();
    println!("[LIVE E2E] Discovered CLIs: {:?}", kinds);
    assert!(
        kinds.contains(&ProviderKind::ClaudeCode),
        "claude CLI must be installed"
    );
    assert!(
        kinds.contains(&ProviderKind::Codex),
        "codex CLI must be installed"
    );
    assert!(
        kinds.contains(&ProviderKind::Antigravity),
        "agy CLI must be installed"
    );

    orbit_shim::set_test_parent_pid_watchdog(Some(std::process::id()));

    let home = temp_dir("home");
    let sandbox_parent = temp_dir("sandbox");
    let nested_repo = sandbox_parent.join("rate_limiter");
    let extra_project = temp_dir("other_proj");
    init_nested_rate_limiter_repo(&nested_repo);

    // Sanity check: existing tests MUST fail before our agents fix the bugs
    let pre_test = Command::new("python3")
        .args(["-m", "unittest", "discover", "-v"])
        .current_dir(&nested_repo)
        .output()
        .expect("python3 unittest");
    assert!(
        !pre_test.status.success(),
        "Pre-mission unit tests must fail to prove the bugs are real"
    );

    let (_addr, rt, uri) = spawn_daemon_with_uri(&home, None).await;
    let (device_a, host_id) = open_and_connect(home.join("device_a.db"), uri.clone()).await;
    let (device_b, _) = open_and_connect(home.join("device_b.db"), uri).await;

    // Step 1: Non-Git parent inspection discovers nested `rate_limiter` repo
    let parent_str = sandbox_parent.to_string_lossy().to_string();
    let insp = device_a
        .inspect_git_repos_on_host(&host_id, &parent_str, Vec::new())
        .await
        .expect("inspect sandbox parent");
    assert!(
        !insp.is_git_repo,
        "mission_sandbox parent is NOT a git repo"
    );
    assert_eq!(insp.nested_git_repos.len(), 1);
    assert_eq!(insp.nested_git_repos[0].name, "rate_limiter");
    println!(
        "[LIVE E2E] Step 1 PASS: Non-Git parent detected nested repo {} ({:?})",
        insp.nested_git_repos[0].relative_path, insp.nested_git_repos[0].git_branch
    );

    // Save two projects & sync manual drag reorder across Device A -> Device B
    let p_sandbox = device_a
        .upsert_project(None, &host_id, "Mission Sandbox", vec![parent_str.clone()])
        .expect("upsert sandbox");
    let p_other = device_a
        .upsert_project(
            None,
            &host_id,
            "Secondary Folder",
            vec![extra_project.to_string_lossy().to_string()],
        )
        .expect("upsert other");
    device_a
        .reorder_projects(vec![
            p_other.project_id.clone(),
            p_sandbox.project_id.clone(),
        ])
        .expect("reorder");

    assert_wait_sync(
        Duration::from_secs(12),
        || {
            let sb = device_b.fleet_sidebar(
                SidebarProjectSort::Manual,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            let names: Vec<&str> = sb.projects.iter().map(|p| p.name.as_str()).collect();
            matches!(
                (
                    names.iter().position(|n| *n == "Secondary Folder"),
                    names.iter().position(|n| *n == "Mission Sandbox"),
                ),
                (Some(o), Some(s)) if o < s
            )
        },
        "Manual project drag order must sync to Device B",
    )
    .await;
    println!("[LIVE E2E] Step 2 PASS: Manual project reorder synced to Device B");

    // Step 3: CLI #1 — Claude Code (`@architect`, Local in nested repo) writes spec to BOARD.md
    let nested_str = nested_repo.to_string_lossy().to_string();
    let mut arch_req = app_create_agent_req(
        &host_id,
        &nested_str,
        ProviderKind::ClaudeCode,
        SessionMode::FullAccess,
        "You are @architect in this Orbit Mission Workspace. Read `limiter.py` and `test_limiter.py` in the current directory (do NOT edit any Python files yet). Identify the two bugs in `TokenBucket`, design a concise `SlidingWindowLog(max_requests: int, window_seconds: float, clock=time.monotonic)` class with `allow() -> bool` and `remaining() -> int`, and publish your specification to the shared Mission Board by calling the Orbit MCP tool `workspace_board_update` with `section: \"Architecture Spec\"`. Keep your final reply under 6 lines.",
    );
    arch_req.extra_dirs = vec![parent_str.clone()];
    arch_req.handle = Some("architect".into());
    device_a.create_agent_with_profile(arch_req, None);

    let architect = wait_for_peer_idle(&rt, "architect", Duration::from_secs(180)).await;
    let ws_id = architect.workspace_id.clone();

    let board_after_claude = rt
        .orchestrator
        .get_workspace_board(&ws_id)
        .expect("board after claude");
    println!(
        "[LIVE E2E] BOARD.md after Claude (rev={}):\n{}\n",
        board_after_claude.revision, board_after_claude.content
    );
    assert!(
        board_after_claude.revision >= 1 && board_after_claude.content.contains("SlidingWindowLog"),
        "Claude (@architect) must publish Architecture Spec with SlidingWindowLog to BOARD.md"
    );

    // Cross-device read/unread + ManualUnread + Pin verification on real agent!
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            find_agent_card(&device_a, &host_id, &architect.agent_id).is_some_and(|x| x.is_unread)
                && find_agent_card(&device_b, &host_id, &architect.agent_id)
                    .is_some_and(|x| x.is_unread)
        },
        "Real finished Claude turn must be unread on both Device A and Device B",
    )
    .await;

    device_a.mark_agent_seen(&host_id, &architect.agent_id, architect.latest_seq);
    wait_agent_card(
        &device_b,
        &host_id,
        &architect.agent_id,
        Duration::from_secs(10),
        |x| !x.is_unread,
        "Marking read on Device A must clear unread on Device B",
    )
    .await;

    device_b.mark_agent_unread(&host_id, &architect.agent_id);
    wait_agent_card(
        &device_a,
        &host_id,
        &architect.agent_id,
        Duration::from_secs(10),
        |x| x.is_unread && x.attention == AttentionState::ManualUnread,
        "ManualUnread from Device B must sync to Device A",
    )
    .await;
    device_a.mark_agent_seen(&host_id, &architect.agent_id, architect.latest_seq);
    println!(
        "[LIVE E2E] Step 3 PASS: Claude (@architect) updated BOARD.md + cross-device sync verified"
    );

    // Step 4: CLI #2 — Codex (`@impl`, ISOLATED WORKTREE of nested repo inside SAME Mission Workspace!)
    let mut impl_req = spawn_peer_req(
        &host_id,
        &ws_id,
        &nested_repo,
        ProviderKind::Codex,
        SessionMode::FullAccess,
        "You are @impl in this Orbit Mission Workspace, running in an isolated Git worktree. 1) Call the Orbit MCP tool `workspace_board_read` to read @architect's Architecture Spec. 2) Fix the bugs in `limiter.py` and implement `SlidingWindowLog` per the spec. 3) Add thorough unit tests for both `TokenBucket` (including backward clock skew & exact capacity) and `SlidingWindowLog` in `test_limiter.py`. 4) Run `python3 -m unittest discover -v` and make sure every test passes. 5) Call `workspace_board_update` with `section: \"Implementation Summary\"` listing what you changed and the test result.",
        Some("impl"),
        Some("feat/rate-limiter-impl"),
    );
    impl_req.extra_dirs = vec![parent_str.clone()];
    device_a.spawn_workspace_peer(impl_req);

    let impl_peer = wait_for_peer_idle(&rt, "impl", Duration::from_secs(240)).await;
    assert_eq!(
        impl_peer.workspace_id, ws_id,
        "Codex worktree peer must share Mission Workspace"
    );
    assert_ne!(
        PathBuf::from(&impl_peer.cwd),
        nested_repo,
        "Codex peer must run inside an isolated Git worktree, not the source repo"
    );

    // Verify Codex's worktree tests actually pass on disk!
    let wt_test = Command::new("python3")
        .args(["-m", "unittest", "discover", "-v"])
        .current_dir(&impl_peer.cwd)
        .output()
        .expect("run unittest in codex worktree");
    let wt_out = format!(
        "{}\n{}",
        String::from_utf8_lossy(&wt_test.stdout),
        String::from_utf8_lossy(&wt_test.stderr)
    );
    println!("[LIVE E2E] Codex worktree unittest output:\n{wt_out}");
    assert!(
        wt_test.status.success(),
        "Codex (@impl) worktree unit tests MUST pass!"
    );

    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = device_a.fleet_sidebar(
                SidebarProjectSort::Manual,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                Some(parent_str.as_str()),
            );
            sb.projects.iter().any(|p| {
                p.primary_cwd == parent_str
                    && p.workspaces
                        .iter()
                        .any(|w| w.workspace_id == ws_id && w.is_multi_agent && w.peer_count >= 2)
            })
        },
        "Codex nested-repo worktree peer must fold under Mission Sandbox inside the multi-agent workspace card",
    )
    .await;
    let board_after_codex = rt
        .orchestrator
        .get_workspace_board(&ws_id)
        .expect("board after codex");
    println!(
        "[LIVE E2E] BOARD.md after Codex (rev={}):\n{}\n",
        board_after_codex.revision, board_after_codex.content
    );
    assert!(
        board_after_codex.revision > board_after_claude.revision,
        "Codex (@impl) must update BOARD.md via MCP workspace_board_update"
    );
    println!(
        "[LIVE E2E] Step 4 PASS: Codex (@impl) implemented fixes in isolated worktree, tests pass, folded under parent project"
    );

    // Step 5: CLI #3 — Antigravity (`@reviewer`, Plan/Read-Only inside SAME Mission Workspace!)
    let mut rev_req = spawn_peer_req(
        &host_id,
        &ws_id,
        Path::new(&impl_peer.cwd),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "You are @reviewer in this Orbit Mission Workspace. 1) Call `workspace_peers`, `workspace_board_read`, and `read_peer_context` for handle `impl`. 2) Inspect `limiter.py` and `test_limiter.py` in `{}` (the worktree edited by @impl) and verify the fixes and SlidingWindowLog edge cases. 3) Call `workspace_board_update` with `section: \"Review Verdict\"` containing a concise verdict (APPROVE or CHANGES_REQUESTED + 2-3 bullet points). Keep your final reply under 6 lines.",
            impl_peer.cwd
        ),
        Some("reviewer"),
        None,
    );
    rev_req.extra_dirs = vec![parent_str.clone()];
    device_a.spawn_workspace_peer(rev_req);

    let reviewer = wait_for_peer_idle(&rt, "reviewer", Duration::from_secs(240)).await;
    assert_eq!(
        reviewer.workspace_id, ws_id,
        "Antigravity (@reviewer) must belong to the same Mission Workspace"
    );

    let final_board = rt
        .orchestrator
        .get_workspace_board(&ws_id)
        .expect("final board");
    println!(
        "[LIVE E2E] FINAL BOARD.md after Claude + Codex + Antigravity (rev={}):\n{}\n",
        final_board.revision, final_board.content
    );
    assert!(
        final_board.revision > board_after_codex.revision
            && final_board.content.contains("Review Verdict"),
        "Antigravity (@reviewer) must publish Review Verdict to BOARD.md via MCP"
    );

    // Verify all 3 providers coexist inside ONE multi-agent Mission Workspace in client sidebar!
    assert_wait_sync(
        Duration::from_secs(10),
        || {
            let sb = device_b.fleet_sidebar(
                SidebarProjectSort::Manual,
                SidebarThreadFilter::All,
                "",
                Some(host_id.as_str()),
                None,
                None,
            );
            sb.projects.iter().any(|p| {
                p.workspaces.iter().any(|w| {
                    w.workspace_id == ws_id
                        && w.is_multi_agent
                        && w.peer_count == 3
                        && w.conversations
                            .iter()
                            .any(|c| c.agent.provider == ProviderKind::ClaudeCode)
                        && w.conversations
                            .iter()
                            .any(|c| c.agent.provider == ProviderKind::Codex)
                        && w.conversations
                            .iter()
                            .any(|c| c.agent.provider == ProviderKind::Antigravity)
                })
            })
        },
        "Device B sidebar must display all 3 CLIs (Claude + Codex + Antigravity) united inside one multi-agent Mission Workspace",
    )
    .await;

    // Step 6: Live Real-LLM Semantic Summarization, Tab Lock, Manual Workspace CRUD & AI Auto-Triage!
    device_a.create_mission_workspace(
        &host_id,
        &parent_str,
        "缓存优化临时名".into(),
        Some("评估 TTL 缓存与限流协同".into()),
        orbit_protocol::WorkspaceIsolation::Local,
        None,
        None,
    );
    let empty_ws_id = {
        assert_wait_sync(
            Duration::from_secs(10),
            || {
                let sb = device_b.fleet_sidebar(
                    SidebarProjectSort::Manual,
                    SidebarThreadFilter::All,
                    "",
                    Some(host_id.as_str()),
                    None,
                    None,
                );
                sb.projects.iter().any(|p| {
                    p.workspaces
                        .iter()
                        .any(|w| w.title == "缓存优化临时名" && w.is_curated && w.peer_count == 0)
                })
            },
            "Empty manually created Workspace must sync to Device B",
        )
        .await;
        rt.store
            .list_workspaces_filtered(false, false)
            .expect("ws")
            .into_iter()
            .find(|w| w.title == "缓存优化临时名")
            .expect("empty ws")
            .workspace_id
    };
    device_a.rename_workspace(&host_id, &empty_ws_id, "缓存与限流专题");

    let initial_ids = [
        architect.agent_id.clone(),
        impl_peer.agent_id.clone(),
        reviewer.agent_id.clone(),
    ];
    for (prov, prompt) in [
        (
            ProviderKind::ClaudeCode,
            "请用 2 句话说明如何在 TokenBucket 限流器前增加一层内存 TTL 缓存以减少热点 key 竞争（纯问答，不要读写或修改任何文件）。",
        ),
        (
            ProviderKind::Antigravity,
            "请用 2 句话列出为 TokenBucket 前置内存 TTL 缓存编写单元测试时最关键的 3 个边界用例（纯问答，不要读写或修改任何文件）。",
        ),
    ] {
        let mut req =
            app_create_agent_req(&host_id, &nested_str, prov, SessionMode::FullAccess, prompt);
        req.extra_dirs = vec![parent_str.clone()];
        device_a.create_agent_with_profile(req, None);
    }

    let two_unclassified_settled =
        wait_until_sync_poll(Duration::from_secs(180), Duration::from_millis(500), || {
            let Ok(all) = rt.store.list_agents_filtered(None, false, false, None) else {
                return false;
            };
            let newcomers: Vec<_> = all
                .into_iter()
                .filter(|a| !initial_ids.iter().any(|id| id == &a.agent_id))
                .collect();
            newcomers.len() == 2
                && newcomers
                    .iter()
                    .all(|a| matches!(a.status, orbit_protocol::AgentStatus::Idle))
        })
        .await;
    if !two_unclassified_settled {
        let snap = rt
            .store
            .list_agents_filtered(None, false, false, None)
            .unwrap_or_default();
        for a in &snap {
            println!(
                "[LIVE E2E DIAG] agent={} provider={:?} status={:?} ws={} handle={:?}",
                a.agent_id, a.provider, a.status, a.workspace_id, a.handle
            );
        }
    }
    assert!(
        two_unclassified_settled,
        "Both live unclassified conversations (Claude + AGY) must finish Turn 1"
    );

    let newcomers: Vec<_> = rt
        .store
        .list_agents_filtered(None, false, false, None)
        .expect("agents")
        .into_iter()
        .filter(|a| !initial_ids.iter().any(|id| id == &a.agent_id))
        .collect();
    let nc_ids: Vec<String> = newcomers.iter().map(|a| a.agent_id.clone()).collect();

    device_a.organize_project_workspaces(&host_id, &parent_str, nc_ids.clone(), true);
    assert_wait_sync(
        Duration::from_secs(120),
        || {
            device_b
                .host_detail(&host_id)
                .and_then(|d| d.workspace_organize_status.get(&parent_str).cloned())
                .is_some_and(|ev| {
                    ev.request_id.is_some()
                        && ev.phase == orbit_protocol::WorkspaceOrganizePhase::Completed
                })
        },
        "Real LLM organize_project_workspaces must complete cleanly",
    )
    .await;

    for aid in &nc_ids {
        let ag = rt.store.get_agent(aid).expect("get").expect("agent");
        let h = ag.handle.as_deref().unwrap_or("");
        let summary = ag.task_summary.as_deref().unwrap_or("");
        println!(
            "[LIVE E2E] AI Organized Agent {}: handle=`{}` | summary=`{}` | ws={}",
            ag.agent_id, h, summary, ag.workspace_id
        );
        assert!(
            !h.is_empty() && !orbit_daemon::workspace_cluster::is_generic_harness_handle(h),
            "Real LLM must assign a non-generic semantic handle (got `{h}`)"
        );
        assert!(
            !summary.trim().is_empty() && !summary.contains("不要读写或修改任何文件"),
            "Real LLM must generate a genuine semantic `task_summary` instead of raw prompt fallback (got `{summary}`)"
        );
        let ws = rt
            .store
            .get_workspace(&ag.workspace_id)
            .expect("get ws")
            .expect("ws");
        assert!(
            ws.is_curated,
            "Real LLM AI Auto-Triage must move substantive conversations into a curated Mission Workspace"
        );
    }

    // 6C. User-locked tab rename survives real LLM `summarize_agent`
    let first_nc = &nc_ids[0];
    device_a.update_agent_identity(
        &host_id,
        first_nc,
        Some("热点缓存设计".into()),
        None,
        None,
        true,
        false,
    );
    let _ = common::wait_until_sync(Duration::from_secs(10), || {
        rt.store
            .get_agent(first_nc)
            .ok()
            .flatten()
            .is_some_and(|a| a.handle.as_deref() == Some("热点缓存设计"))
    })
    .await;
    let resum = rt
        .orchestrator
        .summarize_agent(first_nc)
        .await
        .expect("live summarize_agent");
    assert_eq!(
        resum.handle.as_deref(),
        Some("热点缓存设计"),
        "User-locked tab handle must survive real LLM summarize_agent"
    );
    println!(
        "[LIVE E2E] Step 6 PASS: Live LLM AI Triage + Semantic Handle + Locked Tab Rename verified!"
    );

    println!(
        "\n======================================================================\n\
         [LIVE E2E] ALL 3 CLIs (Claude + Codex + Antigravity) PASSED FULL MISSION!\n\
         Workspace: {ws_id} | Board rev: {}\n\
         ======================================================================\n",
        final_board.revision
    );

    drop_core(device_a).await;
    drop_core(device_b).await;
    drop(rt);
}
