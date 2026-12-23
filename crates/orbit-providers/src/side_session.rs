//! Warm, resident, read-only `/btw` Side Session runtime across all Orbit provider families.
//!
//! Architecture invariants:
//! - **Zero main-thread interference**: Side sessions NEVER share the parent agent's `orbit-shim`
//!   socket or turn locks, preserving every `R14–R43` shim replay & reattach invariant.
//! - **Maximum KV Prompt Cache reuse**:
//!   - **Claude Code**: `--resume=<parent_sid> --fork-session --no-session-persistence` over
//!     bidirectional `stream-json`, preserving the parent's tool definitions, `--mcp-config`,
//!     `--model`, and system prompt prefix verbatim (no `--tools ""`, no `--append-system-prompt`)
//!     while enforcing read-only safety deterministically in the `stdio` `can_use_tool` gate.
//!   - **Codex**: One host-shared warm `codex app-server --stdio` multiplexing concurrent
//!     `ephemeral: true` threads via `thread/fork` (`excludeTurns: true`, `sandbox: "read-only"`,
//!     `approvalPolicy: "never"`) with ~20–50ms fork latency and zero disk rollout files.
//!   - **Antigravity & 34+ ACP providers**: Warm ACP stdio workers (zero `argv` prompt truncation
//!     or credential exposure), probing native `session/fork` when advertised, coordinating
//!     Antigravity startup auth via a process-wide mutex, and enforcing read-only boundaries via
//!     `AcpCallbackHost` + `session/request_permission`.
//!   - **Pi**: Warm `pi --mode rpc --no-session` resident worker with `abort` cancellation.
//! - **Real end-to-end cancellation** (`interrupt` / `turn/interrupt` / `session/cancel` / `abort`)
//!   and isolated process groups with `-- -<pgid>` safe Unix termination (`pitfall_07`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::Duration;

use orbit_protocol::{
    AcpAgentSpec, ProviderKind, ReasoningEffort, SideQuestionContextStrategy,
    SideQuestionStepRecord, SideQuestionUsage, SideQuestionWriteBlockNotice,
};
use serde_json::Value;
use tokio::sync::{Notify, mpsc, oneshot};

use crate::driver::{spawn_or_sync_terminate_live_pgid, terminate_live_pgid_escalating};

mod acp;
mod claude;
mod clock;
mod codex;
mod pi;
mod process;
mod steps;

pub use acp::{build_acp_side_unsupported_request_reply, map_acp_side_permission_tool};
pub use claude::{build_claude_side_unsupported_control_response, build_claude_side_worker_args};
pub use clock::{DEFAULT_SIDE_TURN_IDLE_TIMEOUT, DEFAULT_SIDE_TURN_MAX_TIMEOUT, SideTurnTimeouts};
pub use codex::{
    SharedCodexSideServer, build_codex_ephemeral_fork_params, build_codex_ephemeral_start_params,
    build_codex_side_server_request_reply,
};
pub use steps::classify_side_step;

const MAX_INLINE_IMAGE_BYTES: usize = 8 * 1024 * 1024;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);

/// Policy gate evaluated on every tool / permission callback inside a `/btw` side session.
pub trait SideReadOnlyPolicy: Send + Sync {
    /// Returns `Ok(())` when the tool call is strictly read-only and safe to auto-allow with zero
    /// user approval prompts, or `Err(reason)` when it must be deterministically blocked.
    fn check_tool(&self, tool_name: &str, input: &Value, cwd: &Path) -> Result<(), String>;
}

/// Conservative standalone read-only policy used when no Guardian evaluator is injected.
#[derive(Debug, Default)]
pub struct DefaultSideReadOnlyPolicy;

impl SideReadOnlyPolicy for DefaultSideReadOnlyPolicy {
    fn check_tool(&self, tool_name: &str, input: &Value, _cwd: &Path) -> Result<(), String> {
        let lower = tool_name.trim().to_ascii_lowercase();
        if matches!(
            lower.as_str(),
            "read"
                | "read_file"
                | "file_read"
                | "view_file"
                | "grep"
                | "grep_search"
                | "glob"
                | "find_by_name"
                | "ls"
                | "list_dir"
                | "websearch"
                | "web_search"
                | "webfetch"
                | "web_fetch"
                | "search_web"
                | "read_url_content"
                | "mcp__orbit__workspace_peers"
        ) {
            if contains_sensitive_path_hint(input) {
                return Err(format!(
                    "Read-only /btw blocked sensitive path access in `{tool_name}`"
                ));
            }
            return Ok(());
        }
        if lower == "mcp__orbit__workspace_board"
            && input
                .get("action")
                .and_then(Value::as_str)
                .is_none_or(|a| a.eq_ignore_ascii_case("read"))
        {
            return Ok(());
        }
        if lower == "mcp__orbit__orbit_memory"
            && input
                .get("action")
                .and_then(Value::as_str)
                .is_some_and(|a| a.eq_ignore_ascii_case("recall"))
        {
            return Ok(());
        }
        if lower == "mcp__orbit__orbit_tool_search"
            && input
                .get("action")
                .and_then(Value::as_str)
                .is_some_and(|a| a.eq_ignore_ascii_case("search"))
        {
            return Ok(());
        }
        Err(format!(
            "This action (`{tool_name}`) is disabled in /btw so your main session isn't modified."
        ))
    }
}

fn contains_sensitive_path_hint(input: &Value) -> bool {
    for key in ["file_path", "path", "target_file", "directory", "cwd"] {
        if let Some(raw) = input.get(key).and_then(Value::as_str) {
            let lower = raw.to_ascii_lowercase();
            if lower.contains("/.ssh/")
                || lower.ends_with("/.ssh")
                || lower.contains("/.aws/")
                || lower.contains("/.gnupg/")
                || lower.ends_with("/.env")
                || lower == ".env"
                || lower.contains("/.env.")
                || lower.contains("id_rsa")
                || lower.contains("id_ed25519")
            {
                return true;
            }
        }
    }
    false
}

/// Launch configuration for provisioning a warm resident `/btw` side session.
#[derive(Clone)]
pub struct WarmSideLaunchConfig {
    pub provider: ProviderKind,
    pub acp_agent_id: Option<String>,
    pub acp_spec: Option<AcpAgentSpec>,
    pub executable: PathBuf,
    pub cwd: PathBuf,
    pub extra_dirs: Vec<PathBuf>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: bool,
    /// Optional parent upstream session ID for native fork (`--resume --fork-session`,
    /// `thread/fork`, or ACP `session/fork`).
    pub fork_from_session_id: Option<String>,
    /// Optional Claude MCP config file mirroring the parent session's MCP tool definitions
    /// so Anthropic's `[Tools + System + Messages]` Prompt Cache prefix matches byte-for-byte.
    pub claude_mcp_config_path: Option<PathBuf>,
    /// Ephemeral temp files (such as per-worker `0600` MCP config) removed automatically on drop.
    pub cleanup_paths: Vec<PathBuf>,
    /// Optional OS-level `/btw` sandbox spec (Linux `bwrap` CoW/RO or macOS deny-default Seatbelt).
    /// `None` for Codex (which enforces its own native `readOnly` sandbox) and standalone tests.
    pub side_sandbox: Option<orbit_shim::sandbox::SideSandboxSpec>,
    /// Authoritative OS sandbox tier probed once by the daemon when preparing the worker key,
    /// avoiding TTL-boundary drift across providers (such as Pi conditional `bash` or Claude MCP
    /// guest path remapping).
    pub side_sandbox_tier: orbit_shim::sandbox::SideSandboxTier,
    /// Optional cleanup hook invoked once on worker shutdown/drop (e.g. revoking per-worker side
    /// MCP capability tokens).
    pub on_cleanup: Option<Arc<dyn Fn() + Send + Sync>>,
    /// Whether this side session belongs to an existing conversation vs a draft new session.
    pub has_parent_agent: bool,
    /// Extra provider account-slot environment variables (e.g. `CODEX_HOME`, `CLAUDE_CONFIG_DIR`,
    /// `PI_CODING_AGENT_DIR`, `HOME`/`USERPROFILE`, `AGY_CLI_FORCE_FILE_TOKEN_STORAGE`) inherited
    /// from the parent conversation's active account slot (`W-P1-29`).
    pub env: HashMap<String, String>,
    /// Deterministic read-only gate evaluated for every tool / permission callback.
    pub read_only_policy: Arc<dyn SideReadOnlyPolicy>,
}

/// Per-turn request sent into a warm resident `/btw` side session.
#[derive(Debug, Clone)]
pub struct WarmSideTurnRequest {
    pub prompt: String,
    pub attachment_paths: Vec<PathBuf>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub timeouts: SideTurnTimeouts,
}

/// Structured live event emitted during a `/btw` side turn.
#[derive(Debug, Clone)]
pub enum SideTurnEvent {
    ThinkingDelta(String),
    StepStarted(SideQuestionStepRecord),
    StepUpdated(SideQuestionStepRecord),
    TextDelta(String),
    WriteBlocked(SideQuestionWriteBlockNotice),
}

/// Terminal result of a single `/btw` turn.
#[derive(Debug, Clone)]
pub struct SideTurnOutcome {
    pub full_text: String,
    pub cancelled: bool,
    pub usage: Option<SideQuestionUsage>,
}

/// Metadata describing a live resident `/btw` side worker.
#[derive(Debug, Clone)]
pub struct WarmSideMetadata {
    pub strategy: SideQuestionContextStrategy,
    pub cache_eligible: bool,
    pub effective_provider: ProviderKind,
    pub effective_acp_agent_id: Option<String>,
    pub effective_model: Option<String>,
}

enum WorkerCommand {
    RunTurn {
        req: WarmSideTurnRequest,
        event_tx: mpsc::UnboundedSender<SideTurnEvent>,
        reply_tx: oneshot::Sender<Result<SideTurnOutcome, String>>,
    },
    Shutdown,
}

/// Handle to a warm resident `/btw` side session (Claude, Codex ephemeral thread, ACP, or Pi).
pub struct WarmSideSessionHandle {
    pub meta: WarmSideMetadata,
    cmd_tx: mpsc::Sender<WorkerCommand>,
    cancel_notify: Arc<Notify>,
    alive: Arc<AtomicBool>,
    child_pgid: Option<Arc<AtomicU32>>,
    codex_cleanup: Option<(Arc<SharedCodexSideServer>, String)>,
    cleanup_paths: Vec<PathBuf>,
    on_cleanup: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl WarmSideSessionHandle {
    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire) && !self.cmd_tx.is_closed()
    }

    /// Trigger non-blocking real cancellation of any currently running turn.
    pub fn cancel_active(&self) {
        self.cancel_notify.notify_one();
    }

    /// Execute one turn on this warm resident side session and stream structured events.
    pub async fn run_turn(
        &self,
        req: WarmSideTurnRequest,
        event_tx: mpsc::UnboundedSender<SideTurnEvent>,
    ) -> Result<SideTurnOutcome, String> {
        let (reply_tx, reply_rx) = oneshot::channel();
        self.cmd_tx
            .send(WorkerCommand::RunTurn {
                req,
                event_tx,
                reply_tx,
            })
            .await
            .map_err(|_| "Warm side session closed before accepting turn".to_string())?;
        reply_rx
            .await
            .map_err(|_| "Warm side session terminated unexpectedly during turn".to_string())?
    }

    fn run_cleanup_hooks(&mut self) {
        for path in self.cleanup_paths.drain(..) {
            let _ = std::fs::remove_file(path);
        }
        if let Some(cb) = self.on_cleanup.take() {
            cb();
        }
    }

    /// Gracefully shut down the resident worker and reap its process group / ephemeral thread.
    pub async fn shutdown(mut self) {
        self.alive.store(false, Ordering::Release);
        let _ = self.cmd_tx.try_send(WorkerCommand::Shutdown);
        if let Some((srv, tid)) = self.codex_cleanup.take() {
            srv.unsubscribe_thread(&tid).await;
        }
        if let Some(pgid_cell) = self.child_pgid.take() {
            terminate_live_pgid_escalating(&pgid_cell, Duration::from_millis(150)).await;
        }
        self.run_cleanup_hooks();
    }
}

impl Drop for WarmSideSessionHandle {
    fn drop(&mut self) {
        self.alive.store(false, Ordering::Release);
        let _ = self.cmd_tx.try_send(WorkerCommand::Shutdown);
        if let Some((srv, tid)) = self.codex_cleanup.take()
            && let Ok(handle) = tokio::runtime::Handle::try_current()
        {
            handle.spawn(async move {
                srv.unsubscribe_thread(&tid).await;
            });
        }
        if let Some(pgid_cell) = self.child_pgid.take() {
            spawn_or_sync_terminate_live_pgid(pgid_cell, Duration::from_millis(150));
        }
        self.run_cleanup_hooks();
    }
}

/// Spawn a warm resident `/btw` side session for the requested provider.
///
/// For `ProviderKind::Codex`, pass `codex_pool` so all Codex side threads multiplex cleanly onto
/// one shared resident `codex app-server --stdio` per host (zero extra process spawns).
pub async fn spawn_warm_side_session(
    cfg: WarmSideLaunchConfig,
    codex_server: Option<Arc<SharedCodexSideServer>>,
) -> Result<WarmSideSessionHandle, String> {
    match cfg.provider {
        ProviderKind::ClaudeCode => claude::spawn_claude_warm_side_session(cfg).await,
        ProviderKind::Codex => {
            let server = match codex_server {
                Some(existing) if existing.is_alive() => existing,
                _ => Arc::new(
                    SharedCodexSideServer::spawn_with_env(&cfg.executable, &cfg.cwd, &cfg.env)
                        .await?,
                ),
            };
            codex::spawn_codex_warm_side_session(cfg, server).await
        }
        ProviderKind::Pi => pi::spawn_pi_warm_side_session(cfg).await,
        ProviderKind::Antigravity
        | ProviderKind::Acp
        | ProviderKind::OpenCode
        | ProviderKind::GeminiCli
        | ProviderKind::CursorAgent
        | ProviderKind::Copilot
        | ProviderKind::Goose
        | ProviderKind::Kimi
        | ProviderKind::Cline
        | ProviderKind::MistralVibe
        | ProviderKind::Augment
        | ProviderKind::Dsh => acp::spawn_acp_warm_side_session(cfg).await,
    }
}

fn detect_image_mime(path: &Path) -> Option<&'static str> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())?;
    match ext.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        _ => None,
    }
}

fn effort_cli_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off | ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

fn fallback_side_strategy(has_parent_agent: bool) -> SideQuestionContextStrategy {
    if has_parent_agent {
        SideQuestionContextStrategy::ContextSnapshot
    } else {
        SideQuestionContextStrategy::WorkspaceOnly
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    pub(super) fn sample_cfg(fork_sid: Option<&str>) -> WarmSideLaunchConfig {
        WarmSideLaunchConfig {
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            acp_spec: None,
            executable: PathBuf::from("/usr/local/bin/claude"),
            cwd: PathBuf::from("/tmp/repo"),
            extra_dirs: vec![PathBuf::from("/tmp/shared")],
            model: Some("claude-sonnet-4-6".into()),
            effort: Some(ReasoningEffort::Medium),
            fast_mode: true,
            fork_from_session_id: fork_sid.map(ToOwned::to_owned),
            claude_mcp_config_path: Some(PathBuf::from("/tmp/claude-mcp.json")),
            cleanup_paths: Vec::new(),
            side_sandbox: None,
            side_sandbox_tier: orbit_shim::sandbox::SideSandboxTier::None,
            on_cleanup: None,
            has_parent_agent: true,
            env: HashMap::new(),
            read_only_policy: Arc::new(DefaultSideReadOnlyPolicy),
        }
    }

    #[test]
    fn default_read_only_policy_allows_reads_and_blocks_writes_and_secrets() {
        let policy = DefaultSideReadOnlyPolicy;
        let cwd = Path::new("/tmp/repo");
        assert!(
            policy
                .check_tool("Read", &json!({ "file_path": "src/main.rs" }), cwd)
                .is_ok()
        );
        assert!(
            policy
                .check_tool("Grep", &json!({ "pattern": "ask_side_question" }), cwd)
                .is_ok()
        );
        assert!(
            policy
                .check_tool(
                    "mcp__orbit__workspace_board",
                    &json!({ "action": "read" }),
                    cwd
                )
                .is_ok()
        );
        assert!(
            policy
                .check_tool(
                    "mcp__orbit__workspace_board",
                    &json!({ "action": "update", "content": "x" }),
                    cwd
                )
                .is_err()
        );
        assert!(
            policy
                .check_tool("Read", &json!({ "file_path": "/home/user/.env" }), cwd)
                .is_err()
        );
        assert!(
            policy
                .check_tool("Edit", &json!({ "file_path": "src/main.rs" }), cwd)
                .is_err()
        );
        assert!(
            policy
                .check_tool("Bash", &json!({ "command": "rm -rf ." }), cwd)
                .is_err()
        );
    }

    #[cfg(unix)]
    #[test]
    fn unix_kill_pgid_args_always_include_option_terminator() {
        assert_eq!(orbit_shim::process::build_kill_pgid_args(0, "TERM"), None);
        assert_eq!(orbit_shim::process::build_kill_pgid_args(1, "TERM"), None);
        assert_eq!(
            orbit_shim::process::build_kill_pgid_args(123456, "TERM"),
            Some([
                "-s".to_string(),
                "TERM".to_string(),
                "--".to_string(),
                "-123456".to_string()
            ])
        );
    }

    #[test]
    fn unsupported_protocol_reply_helpers_return_valid_error_frames() {
        let claude = build_claude_side_unsupported_control_response("req_9", "hook_callback");
        assert_eq!(claude["type"], "control_response");
        assert_eq!(claude["response"]["subtype"], "error");
        assert_eq!(claude["response"]["request_id"], "req_9");
        assert!(
            claude["response"]["error"]
                .as_str()
                .unwrap_or("")
                .contains("hook_callback")
        );

        let acp = build_acp_side_unsupported_request_reply(&json!(42), "workspace/applyEdit");
        assert_eq!(acp["jsonrpc"], "2.0");
        assert_eq!(acp["id"], 42);
        assert_eq!(acp["error"]["code"], -32601);
        assert!(
            acp["error"]["message"]
                .as_str()
                .unwrap_or("")
                .contains("workspace/applyEdit")
        );
    }
}
