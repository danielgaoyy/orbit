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

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use orbit_protocol::{
    AcpAgentSpec, ProviderKind, ReasoningEffort, SideQuestionContextStrategy,
    SideQuestionStepRecord, SideQuestionStepStatus, SideQuestionUsage,
    SideQuestionWriteBlockNotice,
};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::ChildStdin;
use tokio::sync::{Mutex, Notify, mpsc, oneshot};
use tracing::debug;
#[cfg(all(test, unix))]
use uuid::Uuid;

use crate::driver::{spawn_or_sync_terminate_live_pgid, terminate_live_pgid_escalating};

mod acp;
mod claude;
mod clock;
mod pi;
mod process;
mod steps;

pub use acp::{build_acp_side_unsupported_request_reply, map_acp_side_permission_tool};
pub use claude::{build_claude_side_unsupported_control_response, build_claude_side_worker_args};
use clock::SideTurnClock;
pub use clock::{DEFAULT_SIDE_TURN_IDLE_TIMEOUT, DEFAULT_SIDE_TURN_MAX_TIMEOUT, SideTurnTimeouts};
use process::{configure_side_command_stdio, spawn_bounded_stderr_drain, write_ndjson_line};
pub use steps::classify_side_step;
use steps::upsert_side_step;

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
                _ => Arc::new(SharedCodexSideServer::spawn(&cfg.executable, &cfg.cwd).await?),
            };
            spawn_codex_warm_side_session(cfg, server).await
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
        | ProviderKind::Augment => acp::spawn_acp_warm_side_session(cfg).await,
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

// ---------------------------------------------------------------------------
// 2. Host-Shared Warm Codex App-Server (Ephemeral `thread/fork` Multiplexer)
// ---------------------------------------------------------------------------

struct ActiveCodexTurnState {
    event_tx: mpsc::UnboundedSender<SideTurnEvent>,
    activity_notify: Arc<Notify>,
    done_tx: Option<oneshot::Sender<Result<SideTurnOutcome, String>>>,
    turn_id: Option<String>,
    accumulated: String,
    streamed_any: bool,
    usage: Option<SideQuestionUsage>,
    seen_step_ids: HashSet<String>,
    cancelled: bool,
}

type PendingRpcMap = Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value, String>>>>>;

/// One lightweight resident `codex app-server --stdio` shared across all Codex `/btw` threads on
/// the same host. Completely isolated from main-agent `orbit-shim` instances.
pub struct SharedCodexSideServer {
    stdin: Arc<Mutex<ChildStdin>>,
    next_id: AtomicU64,
    pending_rpcs: PendingRpcMap,
    active_turns: Arc<Mutex<HashMap<String, ActiveCodexTurnState>>>,
    alive: Arc<AtomicBool>,
    pgid: Arc<AtomicU32>,
    last_used: Mutex<Instant>,
    _reader_task: tokio::task::AbortHandle,
    _stderr_task: tokio::task::AbortHandle,
}

/// Build the exact JSON-RPC reply for a server->client request on a Codex `/btw` side server.
///
/// With `approvalPolicy: "never"`, Codex only sends an approval request when attempting to
/// escalate outside its native `readOnly` sandbox, so approval requests are ALWAYS declined using
/// the schema-specific decision string (`"decline"` for v2 methods, `"denied"` for legacy
/// methods). Unknown server->client methods (such as elicitation or user-input requests) receive
/// JSON-RPC `-32601` so the turn never hangs waiting on a malformed reply.
pub fn build_codex_side_server_request_reply(req_id: &Value, method: &str) -> (Value, bool) {
    match method {
        "item/commandExecution/requestApproval" | "item/fileChange/requestApproval" => (
            json!({
                "id": req_id,
                "result": { "decision": "decline" }
            }),
            true,
        ),
        "execCommandApproval" | "applyPatchApproval" => (
            json!({
                "id": req_id,
                "result": { "decision": "denied" }
            }),
            true,
        ),
        _ => (
            json!({
                "id": req_id,
                "error": {
                    "code": -32601,
                    "message": format!("Method `{method}` is not supported in /btw side session")
                }
            }),
            false,
        ),
    }
}

fn apply_codex_ephemeral_common_fields(params: &mut Value, model: Option<&str>, fast_mode: bool) {
    if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
        params["model"] = Value::String(m.to_string());
    }
    if fast_mode {
        params["serviceTier"] = Value::String("fast".to_string());
    }
}

/// Build the JSON-RPC `thread/fork` params used for Codex `/btw` ephemeral forks.
pub fn build_codex_ephemeral_fork_params(
    parent_thread_id: &str,
    cwd: &Path,
    model: Option<&str>,
    fast_mode: bool,
) -> Value {
    let mut params = json!({
        "threadId": parent_thread_id,
        "cwd": cwd.to_string_lossy(),
        "ephemeral": true,
        "excludeTurns": true,
        "sandbox": "read-only",
        "approvalPolicy": "never",
        "approvalsReviewer": "user"
    });
    apply_codex_ephemeral_common_fields(&mut params, model, fast_mode);
    params
}

/// Build the JSON-RPC `thread/start` params used when Codex `/btw` runs without a forkable parent.
pub fn build_codex_ephemeral_start_params(
    cwd: &Path,
    model: Option<&str>,
    fast_mode: bool,
) -> Value {
    let mut params = json!({
        "cwd": cwd.to_string_lossy(),
        "ephemeral": true,
        "sandbox": "read-only",
        "approvalPolicy": "never",
        "approvalsReviewer": "user"
    });
    apply_codex_ephemeral_common_fields(&mut params, model, fast_mode);
    params
}

impl SharedCodexSideServer {
    pub async fn spawn(executable: &Path, cwd: &Path) -> Result<Self, String> {
        let mut cmd = crate::headless_tokio_command(executable);
        cmd.args(["app-server", "--stdio"]);
        configure_side_command_stdio(&mut cmd, cwd);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn shared Codex side app-server: {e}"))?;
        let pgid = Arc::new(AtomicU32::new(child.id().filter(|&p| p > 1).unwrap_or(0)));
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "Codex side app-server stdin unavailable".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "Codex side app-server stdout unavailable".to_string())?;
        let stderr_handle = spawn_bounded_stderr_drain(child.stderr.take());

        let stdin = Arc::new(Mutex::new(stdin));
        let pending_rpcs: PendingRpcMap = Arc::new(Mutex::new(HashMap::new()));
        let active_turns: Arc<Mutex<HashMap<String, ActiveCodexTurnState>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let alive = Arc::new(AtomicBool::new(true));

        let stdin_bg = Arc::clone(&stdin);
        let pending_bg = Arc::clone(&pending_rpcs);
        let turns_bg = Arc::clone(&active_turns);
        let alive_bg = Arc::clone(&alive);
        let pgid_bg = Arc::clone(&pgid);

        let reader = tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
                    continue;
                };

                // JSON-RPC response to one of our client->server requests
                if let Some(id) = v.get("id").and_then(Value::as_u64)
                    && v.get("method").is_none()
                {
                    if let Some(tx) = pending_bg.lock().await.remove(&id) {
                        if let Some(err) = v.get("error") {
                            let msg = err
                                .get("message")
                                .and_then(Value::as_str)
                                .unwrap_or("Codex app-server RPC error")
                                .to_string();
                            let _ = tx.send(Err(msg));
                        } else {
                            let _ = tx.send(Ok(v.get("result").cloned().unwrap_or(Value::Null)));
                        }
                    }
                    continue;
                }

                // Server->client request (with approvalPolicy="never", any approval is an
                // escalation outside Codex's native readOnly sandbox -> always decline using
                // method-specific schema; unknown methods receive JSON-RPC -32601).
                if let Some(req_id) = v.get("id")
                    && let Some(method) = v.get("method").and_then(Value::as_str)
                {
                    let tid = v
                        .pointer("/params/threadId")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let (reply, emit_write_blocked) =
                        build_codex_side_server_request_reply(req_id, method);
                    let reply_line = reply.to_string();
                    let _ = write_ndjson_line(&mut *stdin_bg.lock().await, &reply_line).await;
                    if !tid.is_empty()
                        && let Some(turn) = turns_bg.lock().await.get(tid)
                    {
                        turn.activity_notify.notify_one();
                        if emit_write_blocked {
                            let _ = turn.event_tx.send(SideTurnEvent::WriteBlocked(
                                SideQuestionWriteBlockNotice {
                                    tool_name: method.to_string(),
                                    reason:
                                        "Workspace files are kept untouched in /btw so your main session isn't modified."
                                            .to_string(),
                                },
                            ));
                        }
                    }
                    continue;
                }

                // Server notification routed by `params.threadId`
                let Some(method) = v.get("method").and_then(Value::as_str) else {
                    continue;
                };
                let params = v.get("params").unwrap_or(&Value::Null);
                let tid = params
                    .get("threadId")
                    .or_else(|| params.pointer("/thread/id"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if tid.is_empty() {
                    continue;
                }
                dispatch_codex_side_notification(method, params, tid, &turns_bg).await;
            }

            alive_bg.store(false, Ordering::Release);
            let _ = orbit_shim::process::terminate_child_process_group(&mut child, None).await;
            pgid_bg.store(0, Ordering::Release);
            for (_, tx) in pending_bg.lock().await.drain() {
                let _ = tx.send(Err("Codex side app-server disconnected".to_string()));
            }
            for (_, mut st) in turns_bg.lock().await.drain() {
                if let Some(done_tx) = st.done_tx.take() {
                    let _ = done_tx.send(Err("Codex side app-server disconnected".to_string()));
                }
            }
        });

        let server = Self {
            stdin,
            next_id: AtomicU64::new(1),
            pending_rpcs,
            active_turns,
            alive,
            pgid,
            last_used: Mutex::new(Instant::now()),
            _reader_task: reader.abort_handle(),
            _stderr_task: stderr_handle.abort_handle(),
        };

        // Handshake: initialize + initialized notification
        let init_res = server
            .rpc_call(
                "initialize",
                json!({
                    "clientInfo": {
                        "name": "orbit-side-session",
                        "version": env!("CARGO_PKG_VERSION")
                    },
                    "capabilities": {
                        "experimentalApi": true
                    }
                }),
            )
            .await;
        if let Err(err) = init_res {
            server.shutdown_now();
            return Err(format!("Codex side app-server initialize failed: {err}"));
        }
        let _ = server
            .send_notification("initialized", Value::Object(serde_json::Map::new()))
            .await;
        Ok(server)
    }

    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire)
    }

    pub async fn last_used_elapsed(&self) -> Duration {
        self.last_used.lock().await.elapsed()
    }

    pub async fn touch(&self) {
        *self.last_used.lock().await = Instant::now();
    }

    pub fn shutdown_now(&self) {
        self.alive.store(false, Ordering::Release);
        self._reader_task.abort();
        self._stderr_task.abort();
        spawn_or_sync_terminate_live_pgid(Arc::clone(&self.pgid), Duration::from_millis(150));
    }

    async fn rpc_call(&self, method: &str, params: Value) -> Result<Value, String> {
        self.touch().await;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending_rpcs.lock().await.insert(id, tx);
        let frame = json!({
            "id": id,
            "method": method,
            "params": params
        })
        .to_string();
        if let Err(e) = write_ndjson_line(&mut *self.stdin.lock().await, &frame).await {
            self.pending_rpcs.lock().await.remove(&id);
            return Err(e);
        }
        match tokio::time::timeout(HANDSHAKE_TIMEOUT, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err(format!("Codex side RPC `{method}` channel closed")),
            Err(_) => {
                self.pending_rpcs.lock().await.remove(&id);
                Err(format!("Codex side RPC `{method}` timed out"))
            }
        }
    }

    async fn send_notification(&self, method: &str, params: Value) -> Result<(), String> {
        let frame = json!({
            "method": method,
            "params": params
        })
        .to_string();
        write_ndjson_line(&mut *self.stdin.lock().await, &frame).await
    }

    pub async fn unsubscribe_thread(&self, thread_id: &str) {
        if !self.is_alive() || thread_id.is_empty() {
            return;
        }
        let _ = self
            .rpc_call("thread/unsubscribe", json!({ "threadId": thread_id }))
            .await;
    }

    async fn interrupt_turn(&self, thread_id: &str) {
        self.interrupt_turn_with_id(thread_id, None).await;
    }

    async fn interrupt_turn_with_id(&self, thread_id: &str, explicit_turn_id: Option<String>) {
        if !self.is_alive() {
            return;
        }
        let tracked_turn_id = {
            let mut guard = self.active_turns.lock().await;
            guard.get_mut(thread_id).and_then(|st| {
                st.cancelled = true;
                st.turn_id.clone()
            })
        };
        let mut params = json!({ "threadId": thread_id });
        if let Some(tid) = explicit_turn_id.or(tracked_turn_id) {
            params["turnId"] = Value::String(tid);
        }
        let _ = self.rpc_call("turn/interrupt", params).await;
    }
}

impl Drop for SharedCodexSideServer {
    fn drop(&mut self) {
        self.shutdown_now();
    }
}

async fn dispatch_codex_side_notification(
    method: &str,
    params: &Value,
    thread_id: &str,
    turns: &Arc<Mutex<HashMap<String, ActiveCodexTurnState>>>,
) {
    let mut guard = turns.lock().await;
    let Some(st) = guard.get_mut(thread_id) else {
        return;
    };

    match method {
        "turn/started" => {
            st.activity_notify.notify_one();
            if let Some(tid) = params.pointer("/turn/id").and_then(Value::as_str) {
                st.turn_id = Some(tid.to_string());
            }
        }
        "item/agentMessage/delta" => {
            st.activity_notify.notify_one();
            if let Some(delta) = params.get("delta").and_then(Value::as_str)
                && !delta.is_empty()
            {
                st.streamed_any = true;
                st.accumulated.push_str(delta);
                let _ = st
                    .event_tx
                    .send(SideTurnEvent::TextDelta(delta.to_string()));
            }
        }
        "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
            st.activity_notify.notify_one();
            if let Some(delta) = params.get("delta").and_then(Value::as_str)
                && !delta.is_empty()
            {
                let _ = st
                    .event_tx
                    .send(SideTurnEvent::ThinkingDelta(delta.to_string()));
            }
        }
        "item/started" | "item/completed" => {
            st.activity_notify.notify_one();
            if let Some(item) = params.get("item") {
                let itype = item.get("type").and_then(Value::as_str).unwrap_or("");
                let item_id = item
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("step")
                    .to_string();
                let is_completed = method == "item/completed";
                if matches!(itype, "agentMessage" | "agent_message") {
                    if is_completed
                        && !st.streamed_any
                        && let Some(txt) = item.get("text").and_then(Value::as_str)
                        && !txt.is_empty()
                    {
                        st.accumulated = txt.to_string();
                        let _ = st.event_tx.send(SideTurnEvent::TextDelta(txt.to_string()));
                    }
                } else if matches!(
                    itype,
                    "commandExecution" | "mcpToolCall" | "webSearch" | "fileRead"
                ) {
                    let status = if is_completed {
                        let failed = item
                            .get("status")
                            .and_then(Value::as_str)
                            .is_some_and(|s| s.eq_ignore_ascii_case("failed"));
                        if failed {
                            SideQuestionStepStatus::Failed
                        } else {
                            SideQuestionStepStatus::Completed
                        }
                    } else {
                        SideQuestionStepStatus::Running
                    };
                    let step = classify_side_step(itype, item, item_id, status);
                    upsert_side_step(&mut st.seen_step_ids, step, is_completed, &st.event_tx);
                }
            }
        }
        "thread/tokenUsage/updated" => {
            st.activity_notify.notify_one();
            if let Some(last) = params.pointer("/tokenUsage/last") {
                st.usage = Some(SideQuestionUsage {
                    input_tokens: last.get("inputTokens").and_then(Value::as_u64),
                    output_tokens: last.get("outputTokens").and_then(Value::as_u64),
                    cache_read_tokens: last.get("cachedInputTokens").and_then(Value::as_u64),
                    cache_creation_tokens: None,
                });
            }
        }
        "turn/completed" => {
            let status_str = params
                .pointer("/turn/status")
                .and_then(Value::as_str)
                .unwrap_or("completed");
            let err_msg = params
                .pointer("/turn/error/message")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned);
            let done_tx = st.done_tx.take();
            let outcome = if status_str == "failed" && !st.cancelled {
                Err(err_msg.unwrap_or_else(|| "Codex side turn failed".to_string()))
            } else {
                Ok(SideTurnOutcome {
                    full_text: st.accumulated.clone(),
                    cancelled: st.cancelled || status_str == "interrupted",
                    usage: st.usage.clone(),
                })
            };
            guard.remove(thread_id);
            if let Some(tx) = done_tx {
                let _ = tx.send(outcome);
            }
        }
        "error" => {
            let msg = params
                .pointer("/error/message")
                .or_else(|| params.get("message"))
                .and_then(Value::as_str)
                .unwrap_or("Codex side error")
                .to_string();
            let will_retry = params
                .get("willRetry")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if will_retry {
                st.activity_notify.notify_one();
            } else {
                let done_tx = st.done_tx.take();
                guard.remove(thread_id);
                if let Some(tx) = done_tx {
                    let _ = tx.send(Err(msg));
                }
            }
        }
        _ => {}
    }
}

async fn spawn_codex_warm_side_session(
    cfg: WarmSideLaunchConfig,
    server: Arc<SharedCodexSideServer>,
) -> Result<WarmSideSessionHandle, String> {
    let want_fork = cfg
        .fork_from_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let forked = if let Some(parent_tid) = want_fork {
        let fork_params = build_codex_ephemeral_fork_params(
            parent_tid,
            &cfg.cwd,
            cfg.model.as_deref(),
            cfg.fast_mode,
        );
        match server.rpc_call("thread/fork", fork_params).await {
            Ok(res)
                if res
                    .pointer("/thread/id")
                    .and_then(Value::as_str)
                    .is_some_and(|tid| !tid.is_empty() && tid != parent_tid) =>
            {
                let tid = res
                    .pointer("/thread/id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let m = res
                    .get("model")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned)
                    .or_else(|| cfg.model.clone());
                Some((tid, m))
            }
            other => {
                debug!(
                    ?other,
                    "Codex ephemeral thread/fork unavailable; falling back to ephemeral thread/start"
                );
                None
            }
        }
    } else {
        None
    };
    let (thread_id, resolved_model, strategy, cache_eligible) = match forked {
        Some((tid, m)) => (tid, m, SideQuestionContextStrategy::NativeFork, true),
        None => {
            let start_params =
                build_codex_ephemeral_start_params(&cfg.cwd, cfg.model.as_deref(), cfg.fast_mode);
            let res = server.rpc_call("thread/start", start_params).await?;
            let tid = res
                .pointer("/thread/id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Codex thread/start returned empty thread.id".to_string())?
                .to_string();
            let m = res
                .get("model")
                .and_then(Value::as_str)
                .map(ToOwned::to_owned)
                .or_else(|| cfg.model.clone());
            (tid, m, fallback_side_strategy(cfg.has_parent_agent), false)
        }
    };

    let meta = WarmSideMetadata {
        strategy,
        cache_eligible,
        effective_provider: ProviderKind::Codex,
        effective_acp_agent_id: None,
        effective_model: resolved_model,
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));

    let srv_bg = Arc::clone(&server);
    let tid_bg = thread_id.clone();
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let default_effort = cfg.effort;

    tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    if !srv_bg.is_alive() {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err("Codex side app-server is not alive".into()));
                        break;
                    }
                    let (done_tx, mut done_rx) = oneshot::channel();
                    let activity_notify = Arc::new(Notify::new());
                    srv_bg.active_turns.lock().await.insert(
                        tid_bg.clone(),
                        ActiveCodexTurnState {
                            event_tx,
                            activity_notify: Arc::clone(&activity_notify),
                            done_tx: Some(done_tx),
                            turn_id: None,
                            accumulated: String::new(),
                            streamed_any: false,
                            usage: None,
                            seen_step_ids: HashSet::new(),
                            cancelled: false,
                        },
                    );

                    let mut inputs = vec![json!({ "type": "text", "text": req.prompt })];
                    for path in &req.attachment_paths {
                        if detect_image_mime(path).is_some() {
                            inputs.push(json!({
                                "type": "localImage",
                                "path": path.to_string_lossy()
                            }));
                        }
                    }
                    let mut start_params = json!({
                        "threadId": tid_bg,
                        "input": inputs,
                        "approvalPolicy": "never",
                        "sandboxPolicy": {
                            "type": "readOnly",
                            "networkAccess": false
                        }
                    });
                    if let Some(ref m) = req.model {
                        start_params["model"] = Value::String(m.clone());
                    }
                    if let Some(eff) = req.effort.or(default_effort) {
                        start_params["effort"] = Value::String(effort_cli_slug(eff).to_string());
                    }

                    match srv_bg.rpc_call("turn/start", start_params).await {
                        Ok(res) => {
                            if let Some(turn_id) = res.pointer("/turn/id").and_then(Value::as_str)
                                && let Some(st) = srv_bg.active_turns.lock().await.get_mut(&tid_bg)
                            {
                                st.turn_id = Some(turn_id.to_string());
                            }
                        }
                        Err(err) => {
                            srv_bg.active_turns.lock().await.remove(&tid_bg);
                            alive_bg.store(false, Ordering::Release);
                            let _ = reply_tx.send(Err(err));
                            break;
                        }
                    }

                    let mut clock = SideTurnClock::start(req.timeouts);

                    let outcome = loop {
                        let (dl, deadline_reason) = clock.next_deadline();
                        let timer = tokio::time::sleep_until(dl);
                        tokio::pin!(timer);

                        tokio::select! {
                            biased;
                            _ = cancel_bg.notified(), if !clock.cancel_requested() => {
                                srv_bg.interrupt_turn(&tid_bg).await;
                                clock.start_cancel_grace();
                            }
                            _ = activity_notify.notified() => {
                                clock.note_activity();
                            }
                            res = &mut done_rx => {
                                break match res {
                                    Ok(o) => o,
                                    Err(_) => Err("Codex side turn channel closed".into()),
                                };
                            }
                            _ = &mut timer => {
                                let removed = srv_bg.active_turns.lock().await.remove(&tid_bg);
                                if clock.cancel_requested() {
                                    break Ok(SideTurnOutcome {
                                        full_text: removed
                                            .map(|s| s.accumulated)
                                            .unwrap_or_default(),
                                        cancelled: true,
                                        usage: None,
                                    });
                                }
                                let turn_id = removed.as_ref().and_then(|s| s.turn_id.clone());
                                let steps = removed.as_ref().map_or(0, |s| s.seen_step_ids.len());
                                srv_bg.interrupt_turn_with_id(&tid_bg, turn_id).await;
                                break Err(clock.format_timeout_error(
                                    "Codex side question",
                                    deadline_reason,
                                    steps,
                                ));
                            }
                        }
                    };
                    let fatal = outcome.is_err();
                    if fatal {
                        alive_bg.store(false, Ordering::Release);
                    }
                    let _ = reply_tx.send(outcome);
                    if fatal {
                        break;
                    }
                }
            }
        }
        alive_bg.store(false, Ordering::Release);
    });

    Ok(WarmSideSessionHandle {
        meta,
        cmd_tx,
        cancel_notify,
        alive,
        child_pgid: None,
        codex_cleanup: Some((server, thread_id)),
        cleanup_paths: Vec::new(),
        on_cleanup: cfg.on_cleanup,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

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
            read_only_policy: Arc::new(DefaultSideReadOnlyPolicy),
        }
    }

    #[test]
    fn codex_ephemeral_fork_params_enforce_read_only_and_ephemeral() {
        let params = build_codex_ephemeral_fork_params(
            "thr_parent_99",
            Path::new("/tmp/repo"),
            Some("gpt-5.4"),
            true,
        );
        assert_eq!(params["threadId"], "thr_parent_99");
        assert_eq!(params["ephemeral"], true);
        assert_eq!(params["excludeTurns"], true);
        assert_eq!(params["sandbox"], "read-only");
        assert_eq!(params["approvalPolicy"], "never");
        assert_eq!(params["serviceTier"], "fast");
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

    #[test]
    fn codex_server_request_replies_match_schema_per_method() {
        let (v2_cmd, blocked) = build_codex_side_server_request_reply(
            &json!(11),
            "item/commandExecution/requestApproval",
        );
        assert!(blocked);
        assert_eq!(v2_cmd["id"], 11);
        assert_eq!(v2_cmd["result"]["decision"], "decline");

        let (v2_file, blocked) =
            build_codex_side_server_request_reply(&json!(12), "item/fileChange/requestApproval");
        assert!(blocked);
        assert_eq!(v2_file["result"]["decision"], "decline");

        let (legacy_exec, blocked) =
            build_codex_side_server_request_reply(&json!(13), "execCommandApproval");
        assert!(blocked);
        assert_eq!(legacy_exec["result"]["decision"], "denied");

        let (legacy_patch, blocked) =
            build_codex_side_server_request_reply(&json!(14), "applyPatchApproval");
        assert!(blocked);
        assert_eq!(legacy_patch["result"]["decision"], "denied");

        let (unknown, blocked) =
            build_codex_side_server_request_reply(&json!(15), "elicitation/requestInput");
        assert!(!blocked);
        assert_eq!(unknown["error"]["code"], -32601);
        assert!(unknown.get("result").is_none());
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

    #[cfg(unix)]
    #[tokio::test]
    async fn warm_side_session_handle_drop_unsubscribes_codex_thread() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_drop_codex_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("rpc.log");
        let script_path = dir.join("mock_codex_side.sh");
        let script = format!(
            "#!/bin/sh\nwhile IFS= read -r line; do\n  printf '%s\\n' \"$line\" >> \"{}\"\n  case \"$line\" in\n    *'\"method\":\"initialize\"'*)\n      echo '{{\"id\":1,\"result\":{{}}}}'\n      ;;\n    *'\"method\":\"thread/unsubscribe\"'*)\n      echo '{{\"id\":2,\"result\":{{}}}}'\n      ;;\n  esac\ndone\n",
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let server = Arc::new(
            SharedCodexSideServer::spawn(&script_path, &dir)
                .await
                .expect("spawn mock codex side server"),
        );

        let (cmd_tx, _cmd_rx) = mpsc::channel(4);
        let handle = WarmSideSessionHandle {
            meta: WarmSideMetadata {
                strategy: SideQuestionContextStrategy::NativeFork,
                cache_eligible: true,
                effective_provider: ProviderKind::Codex,
                effective_acp_agent_id: None,
                effective_model: None,
            },
            cmd_tx,
            cancel_notify: Arc::new(Notify::new()),
            alive: Arc::new(AtomicBool::new(true)),
            child_pgid: None,
            codex_cleanup: Some((Arc::clone(&server), "thr_drop_leak_check".to_string())),
            cleanup_paths: Vec::new(),
            on_cleanup: None,
        };

        // Drop WITHOUT calling `.shutdown().await` — MUST still send `thread/unsubscribe`!
        drop(handle);

        let mut saw_unsubscribe = false;
        for _ in 0..40 {
            if let Ok(raw) = std::fs::read_to_string(&log_path)
                && raw.contains("\"method\":\"thread/unsubscribe\"")
                && raw.contains("\"threadId\":\"thr_drop_leak_check\"")
            {
                saw_unsubscribe = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }

        server.shutdown_now();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            saw_unsubscribe,
            "Drop for WarmSideSessionHandle must invoke codex_cleanup thread/unsubscribe"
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

    #[cfg(unix)]
    #[tokio::test]
    async fn codex_side_timeout_sends_turn_interrupt_with_turn_id_and_retires_handle() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_codex_timeout_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("rpc.log");
        let script_path = dir.join("mock_codex_timeout.sh");
        let script = format!(
            concat!(
                "#!/bin/sh\n",
                "log=\"{}\"\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  rid=$(printf '%s' \"$line\" | sed -n 's/.*\"id\":\\([0-9][0-9]*\\).*/\\1/p')\n",
                "  case \"$line\" in\n",
                "    *'\"method\":\"initialize\"'*)\n",
                "      echo \"{{\\\"id\\\":$rid,\\\"result\\\":{{}}}}\"\n",
                "      ;;\n",
                "    *'\"method\":\"thread/start\"'*)\n",
                "      echo \"{{\\\"id\\\":$rid,\\\"result\\\":{{\\\"thread\\\":{{\\\"id\\\":\\\"thr_mock_timeout\\\"}}}}}}\"\n",
                "      ;;\n",
                "    *'\"method\":\"turn/start\"'*)\n",
                "      echo \"{{\\\"id\\\":$rid,\\\"result\\\":{{\\\"turn\\\":{{\\\"id\\\":\\\"turn_abc\\\"}}}}}}\"\n",
                "      echo '{{\"method\":\"turn/started\",\"params\":{{\"threadId\":\"thr_mock_timeout\",\"turn\":{{\"id\":\"turn_abc\"}}}}}}'\n",
                "      ;;\n",
                "    *'\"method\":\"turn/interrupt\"'* | *'\"method\":\"thread/unsubscribe\"'*)\n",
                "      echo \"{{\\\"id\\\":$rid,\\\"result\\\":{{}}}}\"\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
            ),
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let server = Arc::new(
            SharedCodexSideServer::spawn(&script_path, &dir)
                .await
                .expect("spawn mock codex server"),
        );
        let mut cfg = sample_cfg(None);
        cfg.provider = ProviderKind::Codex;
        cfg.executable = script_path;
        cfg.cwd = dir.clone();
        cfg.extra_dirs = Vec::new();
        cfg.claude_mcp_config_path = None;
        cfg.model = None;

        let handle = spawn_warm_side_session(cfg, Some(Arc::clone(&server)))
            .await
            .expect("spawn codex side worker");
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel();
        let err = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "timeout codex".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_millis(120),
                        Duration::from_secs(5),
                    ),
                },
                ev_tx,
            )
            .await
            .expect_err("silent codex turn must time out");

        assert!(err.contains("without activity"), "err={err}");
        assert!(
            !handle.is_alive(),
            "timed-out codex handle must retire synchronously"
        );
        assert!(
            server.is_alive(),
            "shared codex server multiplexer must remain alive for other scopes"
        );

        let mut saw_interrupt = false;
        for _ in 0..40 {
            if let Ok(raw) = std::fs::read_to_string(&log_path)
                && raw.contains("\"method\":\"turn/interrupt\"")
                && raw.contains("\"turnId\":\"turn_abc\"")
                && raw.contains("\"threadId\":\"thr_mock_timeout\"")
            {
                saw_interrupt = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            saw_interrupt,
            "expected turn/interrupt with threadId + turnId"
        );

        handle.shutdown().await;
        server.shutdown_now();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
