//! Orbit Daemon — lightweight persistent agent control-plane server.
//!
//! Responsibilities:
//! - Manages long-lived local AI CLI sessions (`claude`, `codex`, `agy`, `pi`, ACP) via detached `orbit shim`
//! - Exposes local Axum WebSocket (`/ws`, `/ws/e2ee`) + HTTP (`/healthz`, `/metrics`, `/mcp/agents`, webhooks)
//! - Connects outbound to `orbit relay` and executes `Noise_NKpsk0` E2EE tunnels
//! - Orchestrates schedules, timers, goals, monitors, triggers, workflows, LSP, browser, and mesh fleet

pub mod account_login;
pub mod account_slots;
pub mod artifacts;
pub mod attachments;
pub mod browser;
pub mod connected_hosts;
pub mod cron;
pub mod diagnostics;
pub mod discovery;
mod egress_proxy;
pub mod fast_copy;
mod fim;
pub mod finish_subscriptions;
pub mod git;
pub mod git_collab;
pub mod git_write;
pub mod goals;
pub mod guardian;
pub mod guardian_llm;
pub mod harness_installer;
pub mod hooks;
pub mod ide_migrate;
pub mod idle_cleanup;
pub mod im_channels;
pub mod im_longconn;
pub mod instructions;
pub mod keep_awake;
pub mod lsp;
pub mod manager;
pub mod mcp;
pub mod mcp_servers;
pub(crate) mod media_preview;
mod memory;
pub mod messaging;
pub mod permission_rules;
pub mod personal_router;
pub mod plan_approval;
pub mod platform;
pub mod plugins;
pub mod pr_patrol;
pub mod push;
pub mod rules;
pub mod sandbox;
pub mod scheduler;
pub mod side_context;
pub mod side_session;
pub mod skills;
pub mod skills_manager;
pub mod symbols;
pub mod task_router;
pub mod telemetry;
pub mod timers;
pub mod tools;
pub mod triggers;
pub mod usage;
pub mod voice;
pub mod workflows;
pub mod workspace_board;
pub mod workspace_cluster;
pub mod workspace_files;
pub mod workspace_organizer;
pub mod workspace_runtime;
pub mod workspace_watcher;
pub mod worktree_handoff;
pub mod worktree_pool;

mod server;

// ==================== PUBLIC RE-EXPORTS (100% API COMPATIBILITY) ====================

#[cfg(test)]
pub(crate) use server::auth::SessionAuth;
pub use server::auth::{
    PAIRING_SECRET_FILENAME, load_or_create_pairing_secret, read_pairing_secret,
    rotate_pairing_secret,
};
pub(crate) use server::auth::{
    ensure_private_dir, extract_bearer_token, validate_request_origin, verify_bearer_token,
};
pub(crate) use server::runtime::resolve_user_home;
pub use server::runtime::{
    DaemonConfig, DaemonPersistedConfig, DaemonRuntime, advertised_direct_endpoints_for_listen,
    discover_lan_ws_endpoints, run_tool_shim,
};
#[cfg(test)]
pub(crate) use server::runtime::{
    get_or_probe_provider_quotas_with, parse_linux_ip_addr_ipv4s, parse_macos_ifconfig_ipv4s,
};
#[cfg(test)]
pub(crate) use server::session::SessionFrame;
pub(crate) use server::session::rpc_err;
pub use server::upgrade::{
    RELEASE_DOWNLOAD_CONNECT_TIMEOUT, RELEASE_DOWNLOAD_READ_TIMEOUT,
    RELEASE_DOWNLOAD_TOTAL_TIMEOUT, RELEASE_MANIFEST_TIMEOUT, build_release_download_client,
    download_and_verify_release_binary,
};
pub(crate) use server::upgrade::{
    authorize_optional_mcp_cwd, authorize_workspace_mutation_cwd, expand_host_path,
};
pub use server::{
    DAEMON_ADDR_FILENAME, DAEMON_LOCK_FILENAME, DAEMON_PID_FILENAME, DAEMON_RELAY_FILENAME,
    read_live_daemon_addr, read_live_daemon_port, read_live_daemon_relay, run_daemon,
    run_daemon_until, run_daemon_until_with_maintenance, run_daemon_until_with_web,
    run_daemon_with_web, spawn_embedded_daemon, wait_daemon_shutdown_signal,
};

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc(
    runtime: &std::sync::Arc<DaemonRuntime>,
    session_id: uuid::Uuid,
    auth: &server::auth::SessionAuth,
    session_scope: &mut Option<orbit_protocol::MeshScope>,
    req: orbit_protocol::WireMessage,
    use_zstd: &mut bool,
    subscribed_agents: &std::sync::Arc<std::sync::Mutex<std::collections::HashSet<String>>>,
    subscribed_provider_subagents: &mut std::collections::HashSet<(String, String)>,
    slot_to_terminal: &mut std::collections::HashMap<u8, (String, tokio::task::AbortHandle)>,
    _active_session_tasks: &mut Vec<tokio::task::AbortHandle>,
    out_tx: &tokio::sync::mpsc::Sender<server::session::SessionFrame>,
) -> Option<orbit_protocol::WireMessage> {
    let session = server::session::SessionContext::new(server::session::SessionTaskTracker::new());
    server::session::handle_wire_rpc(
        runtime,
        session_id,
        &session,
        auth,
        session_scope,
        req,
        use_zstd,
        subscribed_agents,
        subscribed_provider_subagents,
        slot_to_terminal,
        out_tx,
    )
    .await
}
