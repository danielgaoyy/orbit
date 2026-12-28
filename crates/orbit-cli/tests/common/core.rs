//! Shared `OrbitAppCore` client helpers, stage/agent inspection & waiting utilities, and request
//! builders.

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use orbit_client_core::HostConnectionState;
use orbit_client_core::app_core::{
    AgentCardView, CreateAgentRequest as AppCreateAgentRequest, OrbitAppCore, TimelineItemView,
};
use orbit_client_core::contract::SpawnWorkspacePeerRequest;
use orbit_client_core::stage::{StageTurnView, TurnLiveSegmentView};
use orbit_daemon::DaemonRuntime;
use orbit_protocol::{ProviderKind, SessionMode};

use super::{assert_wait_sync, spawn_daemon_with_uri, wait_until_sync};

/// Open an `OrbitAppCore` SQLite replica on a blocking thread.
pub async fn open_core(db_path: PathBuf) -> Arc<OrbitAppCore> {
    tokio::task::spawn_blocking(move || OrbitAppCore::open(&db_path, false).expect("open core"))
        .await
        .expect("spawn_blocking open")
}

/// Open an `OrbitAppCore`, pair `pairing_uri`, connect, and wait until `OnlineDirect`.
pub async fn open_and_connect_core(
    db_path: PathBuf,
    pairing_uri: String,
) -> (Arc<OrbitAppCore>, String) {
    let core = open_core(db_path).await;
    let card = core.pair_host(&pairing_uri).expect("pair host");
    let host_id = card.host_id.clone();
    assert_wait_sync(
        Duration::from_secs(12),
        || {
            core.host_detail(&host_id)
                .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
        },
        "OrbitAppCore must connect directly to daemon",
    )
    .await;
    (core, host_id)
}

/// Spawn an embedded daemon in `home` and connect a fresh `OrbitAppCore` stored at `home/<db_name>`.
pub async fn start_daemon_and_core(
    home: &Path,
    db_name: &str,
) -> (SocketAddr, Arc<DaemonRuntime>, Arc<OrbitAppCore>, String) {
    let (addr, rt, uri) = spawn_daemon_with_uri(home, None).await;
    let (core, host_id) = open_and_connect_core(home.join(db_name), uri).await;
    (addr, rt, core, host_id)
}

/// Drop an `OrbitAppCore` off the async executor thread so its SQLite/worker shutdown never blocks.
pub async fn drop_core(core: Arc<OrbitAppCore>) {
    let _ = tokio::task::spawn_blocking(move || drop(core)).await;
}

/// Extract the user prompt text from a `StageTurnView`, if present.
pub fn turn_user_prompt_text(turn: &StageTurnView) -> String {
    match &turn.user_prompt {
        Some(TimelineItemView::UserPrompt { text, .. }) => text.clone(),
        _ => String::new(),
    }
}

/// Collect all deduplicated assistant reply texts emitted in a `StageTurnView`.
pub fn turn_reply_texts(turn: &StageTurnView) -> Vec<String> {
    let mut texts = Vec::new();
    for seg in &turn.live_segments {
        if let TurnLiveSegmentView::AssistantMessage {
            item: TimelineItemView::AssistantMessage { text, .. },
            ..
        } = seg
        {
            texts.push(text.clone());
        }
    }
    if let Some(TimelineItemView::AssistantMessage { text, .. }) = &turn.terminal_reply
        && !texts.iter().any(|t| t == text)
    {
        texts.push(text.clone());
    }
    texts
}

/// Return `true` if any turn in `core.agent_stage(host_id, agent_id)` contains `needle`.
pub fn stage_has_text(core: &OrbitAppCore, host_id: &str, agent_id: &str, needle: &str) -> bool {
    let stage = core.agent_stage(host_id, agent_id);
    stage
        .turns
        .iter()
        .any(|t| turn_reply_texts(t).iter().any(|txt| txt.contains(needle)))
}

/// Return `true` if the agent is neither running nor awaiting permission and its stage contains `needle`.
pub fn stage_settled_with_text(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
    needle: &str,
) -> bool {
    let settled = find_agent_card(core, host_id, agent_id)
        .is_some_and(|a| !a.is_running && !a.is_awaiting_permission);
    settled && stage_has_text(core, host_id, agent_id, needle)
}

/// Look up an `AgentCardView` in `core.host_detail(host_id)`.
pub fn find_agent_card(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
) -> Option<AgentCardView> {
    core.host_detail(host_id)
        .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == agent_id))
}

/// Wait until an agent's stage contains `needle` and assert with `msg`.
pub async fn wait_stage_text(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
    needle: &str,
    timeout: Duration,
    msg: &str,
) {
    assert_wait_sync(
        timeout,
        || stage_has_text(core, host_id, agent_id, needle),
        msg,
    )
    .await;
}

/// Wait until an agent is settled (not running / awaiting permission) and its stage contains `needle`.
pub async fn wait_stage_settled(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
    needle: &str,
    timeout: Duration,
    msg: &str,
) {
    assert_wait_sync(
        timeout,
        || stage_settled_with_text(core, host_id, agent_id, needle),
        msg,
    )
    .await;
}

/// Wait until the first real (non-optimistic) agent on `host_id` finishes idle with `latest_seq > 0`,
/// open its timeline, and return its `agent_id`.
pub async fn wait_first_real_agent_idle(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    timeout: Duration,
    msg: &str,
) -> String {
    assert_wait_sync(
        timeout,
        || {
            core.host_detail(host_id).is_some_and(|d| {
                d.agents
                    .iter()
                    .any(|a| !a.agent_id.starts_with("opt_") && !a.is_running && a.latest_seq > 0)
            })
        },
        msg,
    )
    .await;
    let agent_id = core
        .host_detail(host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("real agent")
        .agent_id;
    core.open_agent_timeline(host_id, &agent_id);
    agent_id
}

/// Wait until a predicate on a specific agent's card holds.
pub async fn wait_agent_card<F>(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
    timeout: Duration,
    mut pred: F,
    msg: &str,
) where
    F: FnMut(&AgentCardView) -> bool,
{
    let ok = wait_until_sync(timeout, || {
        find_agent_card(core, host_id, agent_id).is_some_and(|a| pred(&a))
    })
    .await;
    assert!(ok, "{msg}");
}

/// Construct a default `orbit_client_core::app_core::CreateAgentRequest` with minimal boilerplate.
pub fn app_create_agent_req<'a>(
    host_id: &'a str,
    cwd: &'a str,
    provider: ProviderKind,
    mode: SessionMode,
    initial_prompt: &'a str,
) -> AppCreateAgentRequest<'a> {
    AppCreateAgentRequest {
        host_id,
        cwd,
        extra_dirs: Vec::new(),
        provider,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: None,
        mode,
        initial_prompt,
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: Some(false),
        account_slot_id: None,
        command_invocation: None,
    }
}

/// Construct a default `SpawnWorkspacePeerRequest` with minimal boilerplate.
#[allow(clippy::too_many_arguments)]
pub fn spawn_peer_req(
    host_id: &str,
    workspace_id: &str,
    cwd: &Path,
    provider: ProviderKind,
    mode: SessionMode,
    initial_prompt: &str,
    handle: Option<&str>,
    worktree_branch: Option<&str>,
) -> SpawnWorkspacePeerRequest {
    SpawnWorkspacePeerRequest {
        host_id: host_id.to_string(),
        workspace_id: workspace_id.to_string(),
        cwd: cwd.to_string_lossy().to_string(),
        extra_dirs: Vec::new(),
        provider,
        acp_agent_id: None,
        model: None,
        effort: None,
        fast_mode: None,
        mode,
        initial_prompt: initial_prompt.to_string(),
        worktree_branch: worktree_branch.map(ToOwned::to_owned),
        handle: handle.map(ToOwned::to_owned),
        profile_id: None,
    }
}
