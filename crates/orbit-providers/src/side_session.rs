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
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use base64::Engine as _;
use orbit_protocol::{
    AcpAgentSpec, ProviderKind, ReasoningEffort, SideQuestionContextStrategy, SideQuestionStepKind,
    SideQuestionStepRecord, SideQuestionStepStatus, SideQuestionUsage,
    SideQuestionWriteBlockNotice,
};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{Mutex, Notify, mpsc, oneshot};
use tracing::{debug, warn};
use uuid::Uuid;

use crate::acp_callbacks::{AcpCallbackHost, AcpCallbackOutcome, JSONRPC_PERMISSION_DENIED};
use crate::acp_providers::acp_spawn_args;
use crate::driver::{
    configure_isolated_process_group, spawn_or_sync_terminate_live_pgid,
    terminate_live_pgid_escalating,
};
use crate::side_question::validate_cli_model_name;

const MAX_STDERR_BYTES: usize = 24 * 1024;
const MAX_INLINE_IMAGE_BYTES: usize = 8 * 1024 * 1024;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);
const INTERRUPT_GRACE_TIMEOUT: Duration = Duration::from_secs(2);
pub const DEFAULT_SIDE_TURN_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
pub const DEFAULT_SIDE_TURN_MAX_TIMEOUT: Duration = Duration::from_secs(600);

/// Activity-aware timeout configuration for a `/btw` side turn.
///
/// Each streaming delta, tool lifecycle event, control request, or keepalive frame
/// resets the `idle` timer, while `max_total` bounds overall turn duration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SideTurnTimeouts {
    pub idle: Duration,
    pub max_total: Duration,
}

impl SideTurnTimeouts {
    pub fn new(idle: Duration, max_total: Duration) -> Self {
        let clamped_idle = idle.max(Duration::from_millis(1));
        let clamped_max = max_total.max(clamped_idle);
        Self {
            idle: clamped_idle,
            max_total: clamped_max,
        }
    }
}

impl Default for SideTurnTimeouts {
    fn default() -> Self {
        Self {
            idle: DEFAULT_SIDE_TURN_IDLE_TIMEOUT,
            max_total: DEFAULT_SIDE_TURN_MAX_TIMEOUT,
        }
    }
}

static AGY_SIDE_STARTUP_LOCK: std::sync::LazyLock<Mutex<()>> =
    std::sync::LazyLock::new(|| Mutex::new(()));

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
        ProviderKind::ClaudeCode => spawn_claude_warm_side_session(cfg).await,
        ProviderKind::Codex => {
            let server = match codex_server {
                Some(existing) if existing.is_alive() => existing,
                _ => Arc::new(SharedCodexSideServer::spawn(&cfg.executable, &cfg.cwd).await?),
            };
            spawn_codex_warm_side_session(cfg, server).await
        }
        ProviderKind::Pi => spawn_pi_warm_side_session(cfg).await,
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
        | ProviderKind::Augment => spawn_acp_warm_side_session(cfg).await,
    }
}

// ---------------------------------------------------------------------------
// Secret env stripping & bounded stderr drain
// (Process-group isolation & `pitfall_07` termination live in `crate::driver` + `orbit_shim::process`)
// ---------------------------------------------------------------------------

fn strip_orbit_secret_env(cmd: &mut Command, keep_mcp_token: bool) {
    for key in [
        "ORBIT_PAIRING_SECRET",
        "ORBIT_RELAY_TOKEN",
        "ORBIT_HOOK_ORIGIN_TOKEN",
    ] {
        cmd.env_remove(key);
    }
    if !keep_mcp_token {
        cmd.env_remove("ORBIT_MCP_TOKEN");
    }
}

fn spawn_bounded_stderr_drain(
    stderr: Option<tokio::process::ChildStderr>,
) -> tokio::task::JoinHandle<String> {
    tokio::spawn(async move {
        let Some(mut pipe) = stderr else {
            return String::new();
        };
        let mut captured = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            match pipe.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let rem = MAX_STDERR_BYTES.saturating_sub(captured.len());
                    if rem > 0 {
                        captured.extend_from_slice(&buf[..n.min(rem)]);
                    }
                }
            }
        }
        String::from_utf8_lossy(&captured).trim().to_string()
    })
}

async fn write_ndjson_line(stdin: &mut ChildStdin, payload: &str) -> Result<(), String> {
    stdin
        .write_all(payload.as_bytes())
        .await
        .map_err(|e| format!("Failed writing side session stdin: {e}"))?;
    stdin
        .write_all(b"\n")
        .await
        .map_err(|e| format!("Failed writing side session newline: {e}"))?;
    stdin
        .flush()
        .await
        .map_err(|e| format!("Failed flushing side session stdin: {e}"))
}

// ---------------------------------------------------------------------------
// Step classification & attachment encoding helpers
// ---------------------------------------------------------------------------

pub fn classify_side_step(
    tool_name: &str,
    input: &Value,
    step_id: String,
    status: SideQuestionStepStatus,
) -> SideQuestionStepRecord {
    let lower = tool_name.trim().to_ascii_lowercase();
    let path = input
        .get("file_path")
        .or_else(|| input.get("path"))
        .or_else(|| input.get("target_file"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let command = input
        .get("command")
        .or_else(|| input.get("cmd"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let pattern = input
        .get("pattern")
        .or_else(|| input.get("query"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);

    let (kind, label) = if matches!(
        lower.as_str(),
        "read" | "read_file" | "file_read" | "view_file"
    ) {
        let short = path
            .as_deref()
            .and_then(|p| Path::new(p).file_name().and_then(|n| n.to_str()))
            .unwrap_or("file");
        (SideQuestionStepKind::Read, format!("Read {short}"))
    } else if matches!(
        lower.as_str(),
        "grep" | "grep_search" | "glob" | "find_by_name" | "ls" | "list_dir"
    ) {
        let label = match pattern.as_deref().filter(|s| !s.trim().is_empty()) {
            Some(q) => format!("Search `{}`", truncate_label(q, 48)),
            None => format!("List {}", path.as_deref().unwrap_or("workspace")),
        };
        (SideQuestionStepKind::Search, label)
    } else if matches!(
        lower.as_str(),
        "bash" | "shell" | "run_command" | "commandexecution" | "command_execution"
    ) {
        let label = match command.as_deref().filter(|s| !s.trim().is_empty()) {
            Some(c) => format!("Run `{}`", truncate_label(c, 52)),
            None => "Run read-only command".to_string(),
        };
        (SideQuestionStepKind::Shell, label)
    } else if matches!(
        lower.as_str(),
        "websearch" | "web_search" | "webfetch" | "web_fetch" | "search_web" | "read_url_content"
    ) {
        let label = match pattern
            .as_deref()
            .or_else(|| input.get("url").and_then(Value::as_str))
            .filter(|s| !s.trim().is_empty())
        {
            Some(q) => format!("Web: {}", truncate_label(q, 52)),
            None => "Web lookup".to_string(),
        };
        (SideQuestionStepKind::Web, label)
    } else if lower.starts_with("mcp__") {
        let short = tool_name
            .strip_prefix("mcp__orbit__")
            .unwrap_or(tool_name)
            .replace('_', " ");
        (SideQuestionStepKind::Mcp, format!("Orbit {short}"))
    } else {
        (SideQuestionStepKind::Tool, tool_name.to_string())
    };

    SideQuestionStepRecord {
        step_id,
        kind,
        label,
        path,
        command,
        detail: pattern,
        status,
    }
}

fn truncate_label(raw: &str, max_chars: usize) -> String {
    let single: String = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if single.chars().count() <= max_chars {
        return single;
    }
    let mut out: String = single.chars().take(max_chars).collect();
    out.push('…');
    out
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

fn build_claude_content_blocks(prompt: &str, attachment_paths: &[PathBuf]) -> Vec<Value> {
    let mut blocks = Vec::new();
    let mut non_image_refs = Vec::new();
    for path in attachment_paths {
        if let Some(mime) = detect_image_mime(path)
            && let Ok(meta) = std::fs::metadata(path)
            && meta.len() as usize <= MAX_INLINE_IMAGE_BYTES
            && let Ok(bytes) = std::fs::read(path)
        {
            let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
            blocks.push(json!({
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": mime,
                    "data": b64
                }
            }));
        } else {
            non_image_refs.push(path.to_string_lossy().to_string());
        }
    }
    let mut text = prompt.to_string();
    if !non_image_refs.is_empty() {
        text.push_str("\n\n<ATTACHED_FILES>\n");
        for p in non_image_refs {
            text.push_str("- ");
            text.push_str(&p);
            text.push('\n');
        }
        text.push_str("</ATTACHED_FILES>");
    }
    blocks.push(json!({
        "type": "text",
        "text": text
    }));
    blocks
}

// ---------------------------------------------------------------------------
// 1. Claude Code Warm Side Worker (Prompt Cache Preserving Native Fork)
// ---------------------------------------------------------------------------

/// Build CLI args for a warm Claude `/btw` side worker.
///
/// Intentionally keeps the parent's tool definitions, `--mcp-config`, `--model`, `--add-dir`,
/// and system prompt untouched (no `--tools ""`, no `--append-system-prompt`) so Anthropic's
/// Prompt Cache prefix `[Tools + System + Messages 1..N]` hits directly on Turn 1.
fn effort_cli_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off | ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

pub fn build_claude_side_worker_args(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
) -> Result<Vec<String>, String> {
    let mut args = vec![
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--input-format".to_string(),
        "stream-json".to_string(),
        "--permission-prompt-tool".to_string(),
        "stdio".to_string(),
        "--include-partial-messages".to_string(),
        "--permission-mode".to_string(),
        "default".to_string(),
        "--no-session-persistence".to_string(),
    ];

    if use_native_fork
        && let Some(ref sid) = cfg
            .fork_from_session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    {
        args.push(format!("--resume={sid}"));
        args.push("--fork-session".to_string());
    }

    if let Some(ref m) = cfg.model
        && !m.trim().is_empty()
    {
        let validated = validate_cli_model_name(m)?;
        args.push("--model".to_string());
        args.push(validated);
    }

    if let Some(effort) = cfg.effort {
        args.push("--effort".to_string());
        args.push(effort_cli_slug(effort).to_string());
    }

    for extra in &cfg.extra_dirs {
        args.push("--add-dir".to_string());
        args.push(extra.to_string_lossy().to_string());
    }

    if let Some(ref mcp_path) = cfg.claude_mcp_config_path {
        args.push("--mcp-config".to_string());
        args.push(mcp_path.to_string_lossy().to_string());
    }

    Ok(args)
}

fn fallback_side_strategy(has_parent_agent: bool) -> SideQuestionContextStrategy {
    if has_parent_agent {
        SideQuestionContextStrategy::ContextSnapshot
    } else {
        SideQuestionContextStrategy::WorkspaceOnly
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SideTurnDeadlineReason {
    CancelGrace,
    Idle,
    MaxTotal,
}

struct SideTurnClock {
    idle_duration: Duration,
    max_duration: Duration,
    idle_deadline: tokio::time::Instant,
    hard_deadline: tokio::time::Instant,
    cancel_deadline: Option<tokio::time::Instant>,
}

impl SideTurnClock {
    fn start(timeouts: SideTurnTimeouts) -> Self {
        Self::start_at(timeouts, tokio::time::Instant::now())
    }

    fn start_at(timeouts: SideTurnTimeouts, now: tokio::time::Instant) -> Self {
        let normalized = SideTurnTimeouts::new(timeouts.idle, timeouts.max_total);
        Self {
            idle_duration: normalized.idle,
            max_duration: normalized.max_total,
            idle_deadline: now + normalized.idle,
            hard_deadline: now + normalized.max_total,
            cancel_deadline: None,
        }
    }

    fn note_activity(&mut self) {
        self.note_activity_at(tokio::time::Instant::now());
    }

    fn note_activity_at(&mut self, now: tokio::time::Instant) {
        if self.cancel_deadline.is_none() {
            self.idle_deadline = now + self.idle_duration;
        }
    }

    fn start_cancel_grace(&mut self, grace: Duration) {
        self.cancel_deadline = Some(tokio::time::Instant::now() + grace);
    }

    fn next_deadline(&self) -> (tokio::time::Instant, SideTurnDeadlineReason) {
        let (turn_dl, turn_reason) = if self.idle_deadline <= self.hard_deadline {
            (self.idle_deadline, SideTurnDeadlineReason::Idle)
        } else {
            (self.hard_deadline, SideTurnDeadlineReason::MaxTotal)
        };
        match self.cancel_deadline {
            Some(cd) if cd <= turn_dl => (cd, SideTurnDeadlineReason::CancelGrace),
            _ => (turn_dl, turn_reason),
        }
    }

    fn format_timeout_error(
        &self,
        provider_prefix: &str,
        reason: SideTurnDeadlineReason,
        steps: usize,
    ) -> String {
        let step_suffix = match steps {
            0 => String::new(),
            1 => " (after 1 step)".to_string(),
            n => format!(" (after {n} steps)"),
        };
        match reason {
            SideTurnDeadlineReason::MaxTotal => format!(
                "{provider_prefix} reached the {}s maximum duration{step_suffix}",
                self.max_duration.as_secs()
            ),
            SideTurnDeadlineReason::Idle | SideTurnDeadlineReason::CancelGrace => format!(
                "{provider_prefix} timed out after {}s without activity{step_suffix}",
                self.idle_duration.as_secs()
            ),
        }
    }
}

/// Build an error `control_response` for non-`can_use_tool` Claude `control_request` subtypes
/// so Claude Code CLI never blocks waiting for an unanswered control RPC.
pub fn build_claude_side_unsupported_control_response(req_id: &str, subtype: &str) -> Value {
    json!({
        "type": "control_response",
        "response": {
            "subtype": "error",
            "request_id": req_id,
            "error": format!("Control request `{subtype}` is not supported in /btw side session")
        }
    })
}

/// Build a JSON-RPC `-32601` error reply for unknown agent->client requests on ACP side workers
/// so the ACP agent never stalls awaiting a reply.
pub fn build_acp_side_unsupported_request_reply(req_id: &Value, method: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {
            "code": -32601,
            "message": format!("Method `{method}` is not supported in /btw side session")
        }
    })
}

enum SideStdoutLineAction {
    Json(Value),
    Skip,
    Finish(Result<SideTurnOutcome, String>),
}

fn parse_side_stdout_next(
    next: std::io::Result<Option<String>>,
    cancelled: bool,
    accumulated: &str,
    usage: Option<SideQuestionUsage>,
    worker_label: &str,
) -> SideStdoutLineAction {
    let line = match next {
        Ok(Some(l)) => l,
        Ok(None) => {
            return SideStdoutLineAction::Finish(if cancelled {
                Ok(SideTurnOutcome {
                    full_text: accumulated.to_string(),
                    cancelled: true,
                    usage,
                })
            } else {
                Err(format!("{worker_label} side worker exited unexpectedly"))
            });
        }
        Err(e) => {
            return SideStdoutLineAction::Finish(Err(format!(
                "{worker_label} side worker stdout error: {e}"
            )));
        }
    };
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return SideStdoutLineAction::Skip;
    }
    match serde_json::from_str::<Value>(trimmed) {
        Ok(v) => SideStdoutLineAction::Json(v),
        Err(_) => SideStdoutLineAction::Skip,
    }
}

fn upsert_side_step(
    active_steps: &mut HashMap<String, SideQuestionStepRecord>,
    step_id: String,
    step: SideQuestionStepRecord,
    force_update: bool,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let existed = active_steps.contains_key(&step_id);
    active_steps.insert(step_id, step.clone());
    let ev = if existed || force_update {
        SideTurnEvent::StepUpdated(step)
    } else {
        SideTurnEvent::StepStarted(step)
    };
    let _ = event_tx.send(ev);
}

struct SpawnedSideChild {
    child: Child,
    stdin: ChildStdin,
    stdout_lines: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    stderr_task: tokio::task::JoinHandle<String>,
    pgid: Option<u32>,
}

impl SpawnedSideChild {
    fn spawn(mut cmd: Command, label: &str) -> Result<Self, String> {
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn warm {label} side worker: {e}"))?;
        let pgid = child.id();
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| format!("{label} side worker stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| format!("{label} side worker stdout unavailable"))?;
        let stderr_task = spawn_bounded_stderr_drain(child.stderr.take());
        Ok(Self {
            child,
            stdin,
            stdout_lines: BufReader::new(stdout).lines(),
            stderr_task,
            pgid,
        })
    }

    async fn teardown(
        mut self,
        alive_bg: &AtomicBool,
        live_pgid_bg: &AtomicU32,
        sandbox_guard: Option<orbit_shim::sandbox::SideSandboxGuard>,
    ) {
        alive_bg.store(false, Ordering::Release);
        let _ = orbit_shim::process::terminate_child_process_group(&mut self.child, None).await;
        live_pgid_bg.store(0, Ordering::Release);
        self.stderr_task.abort();
        drop(sandbox_guard);
    }
}

fn configure_side_command_stdio(cmd: &mut Command, cwd: &Path) {
    cmd.current_dir(cwd)
        .env("NO_COLOR", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    configure_isolated_process_group(cmd);
    crate::shell_snapshot::apply_cached_shell_env(cmd);
    strip_orbit_secret_env(cmd, false);
}

/// Prepare a warm side worker `Command`, optionally wrapped in Orbit's OS-level `/btw` sandbox.
///
/// Always strips `ORBIT_MCP_TOKEN` and other Orbit secrets (scoped `/btw` tokens travel strictly
/// inside the `0600` per-worker MCP config file) and calls `plan.apply_env` AFTER
/// `apply_cached_shell_env` so scrubbed keys can never be re-injected.
fn build_wrapped_side_command(
    executable: &Path,
    args: &[String],
    cwd: &Path,
    extra_env: &HashMap<String, String>,
    side_sandbox: Option<&orbit_shim::sandbox::SideSandboxSpec>,
    forced_tier: Option<orbit_shim::sandbox::SideSandboxTier>,
) -> Result<
    (
        Command,
        orbit_shim::sandbox::SideSandboxTier,
        Option<orbit_shim::sandbox::SideSandboxGuard>,
    ),
    String,
> {
    let launch = crate::resolve_executable_for_launch(executable);
    let final_args = launch.build_checked_args(args)?;
    if let Some(spec) = side_sandbox {
        let os_args: Vec<std::ffi::OsString> = final_args.iter().map(Into::into).collect();
        let plan = match forced_tier {
            Some(tier) => orbit_shim::sandbox::SideSandboxCommand::prepare_with_tier(
                launch.program.as_os_str(),
                os_args,
                spec,
                tier,
            ),
            None => orbit_shim::sandbox::SideSandboxCommand::prepare(
                launch.program.as_os_str(),
                os_args,
                spec,
            ),
        }
        .map_err(|e| format!("Failed to prepare /btw OS sandbox: {e}"))?;
        let tier = plan.tier;
        let mut cmd = crate::headless_tokio_command(Path::new(&plan.program));
        cmd.args(&plan.args);
        configure_side_command_stdio(&mut cmd, cwd);
        if !extra_env.is_empty() {
            cmd.envs(extra_env);
        }
        plan.apply_env(&mut cmd);
        Ok((cmd, tier, Some(plan.into_guard())))
    } else {
        let mut cmd = crate::headless_tokio_command(&launch.program);
        cmd.args(&final_args);
        configure_side_command_stdio(&mut cmd, cwd);
        if !extra_env.is_empty() {
            cmd.envs(extra_env);
        }
        Ok((cmd, orbit_shim::sandbox::SideSandboxTier::None, None))
    }
}

fn build_claude_side_worker_args_with_mcp(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
    mcp_path_override: Option<&Path>,
) -> Result<Vec<String>, String> {
    let mut args = build_claude_side_worker_args(cfg, use_native_fork)?;
    if let Some(override_path) = mcp_path_override
        && let Some(pos) = args.iter().position(|a| a == "--mcp-config")
        && pos + 1 < args.len()
    {
        args[pos + 1] = override_path.to_string_lossy().to_string();
    }
    Ok(args)
}

struct SpawnedClaudeProcess {
    proc: SpawnedSideChild,
    session_id: String,
    model_id: Option<String>,
    sandbox_guard: Option<orbit_shim::sandbox::SideSandboxGuard>,
}

async fn boot_claude_side_process(
    cfg: &WarmSideLaunchConfig,
    use_native_fork: bool,
) -> Result<SpawnedClaudeProcess, String> {
    let target_tier = cfg.side_sandbox.as_ref().map(|_| cfg.side_sandbox_tier);
    let mcp_override: Option<PathBuf> = if cfg!(target_os = "linux")
        && target_tier.is_some_and(|t| t.is_kernel_enforced())
        && let Some(ref host_mcp) = cfg.claude_mcp_config_path
        && let Some(ref spec) = cfg.side_sandbox
    {
        spec.ro_expose_files
            .iter()
            .find(|(h, _)| h == host_mcp)
            .map(|(_, guest)| guest.clone())
    } else {
        None
    };

    let args =
        build_claude_side_worker_args_with_mcp(cfg, use_native_fork, mcp_override.as_deref())?;
    let (cmd, _tier, sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &args,
        &cfg.cwd,
        &cfg.env,
        cfg.side_sandbox.as_ref(),
        target_tier,
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, "Claude")?;

    let init_req = json!({
        "request_id": "side_init_1",
        "type": "control_request",
        "request": { "subtype": "initialize" }
    })
    .to_string();
    write_ndjson_line(&mut proc.stdin, &init_req).await?;

    let mut session_id = String::new();
    let mut model_id = cfg.model.clone();
    let boot_res = tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        while let Some(line) = proc
            .stdout_lines
            .next_line()
            .await
            .map_err(|e| format!("Claude side init read failed: {e}"))?
        {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "system" && v.get("subtype").and_then(Value::as_str) == Some("init") {
                if let Some(sid) = v.get("session_id").and_then(Value::as_str) {
                    session_id = sid.to_string();
                }
                if let Some(m) = v.get("model").and_then(Value::as_str)
                    && !m.trim().is_empty()
                {
                    model_id = Some(m.to_string());
                }
                return Ok::<(), String>(());
            }
            if kind == "control_response"
                && v.pointer("/response/request_id").and_then(Value::as_str) == Some("side_init_1")
            {
                if v.pointer("/response/subtype").and_then(Value::as_str) == Some("error") {
                    let msg = v
                        .pointer("/response/error")
                        .and_then(Value::as_str)
                        .unwrap_or("Claude initialize failed");
                    return Err(msg.to_string());
                }
                if let Some(sid) = v
                    .pointer("/response/response/session_id")
                    .and_then(Value::as_str)
                {
                    session_id = sid.to_string();
                }
                return Ok(());
            }
        }
        Err("Claude side worker exited before init completed".to_string())
    })
    .await;

    match boot_res {
        Ok(Ok(())) => {
            if use_native_fork
                && let Some(ref parent_sid) = cfg.fork_from_session_id
                && (session_id.trim().is_empty() || session_id == *parent_sid)
            {
                let _ =
                    orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
                let reason = if session_id.trim().is_empty() {
                    "Claude --fork-session did not emit a forked session_id; falling back"
                } else {
                    "Claude --fork-session returned parent session_id; aborted to protect parent"
                };
                return Err(reason.to_string());
            }
            Ok(SpawnedClaudeProcess {
                proc,
                session_id,
                model_id,
                sandbox_guard,
            })
        }
        other => {
            let _ = orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
            let err_out = proc.stderr_task.await.unwrap_or_default();
            let base = match other {
                Ok(Err(e)) => e,
                Err(_) => "Claude side worker handshake timed out".to_string(),
                Ok(Ok(())) => unreachable!(),
            };
            if err_out.is_empty() {
                Err(base)
            } else {
                Err(format!("{base}: {err_out}"))
            }
        }
    }
}

async fn spawn_claude_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    let want_fork = cfg
        .fork_from_session_id
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty());

    let forked = if want_fork {
        match boot_claude_side_process(&cfg, true).await {
            Ok(p) => Some(p),
            Err(err) => {
                warn!(
                    error = %err,
                    "Claude native /btw fork unavailable; falling back to warm context snapshot"
                );
                None
            }
        }
    } else {
        None
    };
    let (spawned, strategy, cache_eligible) = match forked {
        Some(p) => (p, SideQuestionContextStrategy::NativeFork, true),
        None => (
            boot_claude_side_process(&cfg, false).await?,
            fallback_side_strategy(cfg.has_parent_agent),
            false,
        ),
    };

    let meta = WarmSideMetadata {
        strategy,
        cache_eligible,
        effective_provider: ProviderKind::ClaudeCode,
        effective_acp_agent_id: None,
        effective_model: spawned.model_id.clone().or_else(|| cfg.model.clone()),
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let live_pgid = Arc::new(AtomicU32::new(
        spawned.proc.pgid.filter(|&p| p > 1).unwrap_or(0),
    ));
    let live_pgid_bg = Arc::clone(&live_pgid);
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let cwd_bg = cfg.cwd.clone();
    let policy_bg = Arc::clone(&cfg.read_only_policy);
    let mut proc = spawned.proc;
    let mut session_id = spawned.session_id;
    let sandbox_guard = spawned.sandbox_guard;

    tokio::spawn(async move {
        let mut ctrl_seq = 1u64;
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    let blocks = build_claude_content_blocks(&req.prompt, &req.attachment_paths);
                    let mut user_obj = serde_json::Map::new();
                    user_obj.insert("type".into(), Value::String("user".into()));
                    if !session_id.is_empty() {
                        user_obj.insert("session_id".into(), Value::String(session_id.clone()));
                    }
                    user_obj.insert("parent_tool_use_id".into(), Value::Null);
                    user_obj.insert("uuid".into(), Value::String(Uuid::new_v4().to_string()));
                    user_obj.insert(
                        "message".into(),
                        json!({ "role": "user", "content": blocks }),
                    );
                    let frame = Value::Object(user_obj).to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_claude_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &mut session_id,
                        &mut ctrl_seq,
                        &cwd_bg,
                        &policy_bg,
                        &cancel_bg,
                        &event_tx,
                        req.timeouts,
                    )
                    .await;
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
        proc.teardown(&alive_bg, &live_pgid_bg, sandbox_guard).await;
    });

    Ok(WarmSideSessionHandle {
        meta,
        cmd_tx,
        cancel_notify,
        alive,
        child_pgid: Some(live_pgid),
        codex_cleanup: None,
        cleanup_paths: cfg.cleanup_paths,
        on_cleanup: cfg.on_cleanup,
    })
}

async fn send_claude_interrupt(stdin: &mut ChildStdin, ctrl_seq: &mut u64) {
    *ctrl_seq = ctrl_seq.saturating_add(1);
    let interrupt_req = json!({
        "request_id": format!("side_int_{ctrl_seq}"),
        "type": "control_request",
        "request": { "subtype": "interrupt", "cancel_queued": false }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &interrupt_req).await;
}

#[allow(clippy::too_many_arguments)]
async fn run_claude_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    session_id: &mut String,
    ctrl_seq: &mut u64,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut streamed_any = false;
    let mut fallback_final: Option<String> = None;
    let mut usage: Option<SideQuestionUsage> = None;
    let mut active_steps: HashMap<String, SideQuestionStepRecord> = HashMap::new();
    let mut cancelled = false;
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !cancelled => {
                cancelled = true;
                send_claude_interrupt(stdin, ctrl_seq).await;
                clock.start_cancel_grace(INTERRUPT_GRACE_TIMEOUT);
            }
            _ = &mut sleep_fut => {
                if cancelled {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage });
                }
                send_claude_interrupt(stdin, ctrl_seq).await;
                return Err(clock.format_timeout_error("Side question", deadline_reason, active_steps.len()));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, cancelled, &accumulated, usage.clone(), "Claude") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };
                if let Some(sid) = v.get("session_id").and_then(Value::as_str)
                    && !sid.trim().is_empty()
                    && session_id.is_empty()
                {
                    *session_id = sid.to_string();
                }

                let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "stream_event" => {
                        if let Some(ev) = v.get("event") {
                            let ev_type = ev.get("type").and_then(Value::as_str).unwrap_or("");
                            if ev_type != "ping" {
                                clock.note_activity();
                            }
                            if ev_type == "content_block_delta"
                                && let Some(delta) = ev.get("delta")
                            {
                                let d_type =
                                    delta.get("type").and_then(Value::as_str).unwrap_or("");
                                if d_type == "text_delta"
                                    && let Some(text) = delta.get("text").and_then(Value::as_str)
                                    && !text.is_empty()
                                {
                                    streamed_any = true;
                                    accumulated.push_str(text);
                                    let _ = event_tx
                                        .send(SideTurnEvent::TextDelta(text.to_string()));
                                } else if d_type == "thinking_delta"
                                    && let Some(thinking) =
                                        delta.get("thinking").and_then(Value::as_str)
                                    && !thinking.is_empty()
                                {
                                    let _ = event_tx
                                        .send(SideTurnEvent::ThinkingDelta(thinking.to_string()));
                                }
                            } else if ev_type == "content_block_start"
                                && let Some(block) = ev.get("content_block")
                                && block.get("type").and_then(Value::as_str) == Some("tool_use")
                            {
                                let step_id = block
                                    .get("id")
                                    .and_then(Value::as_str)
                                    .unwrap_or("tool")
                                    .to_string();
                                let tool_name = block
                                    .get("name")
                                    .and_then(Value::as_str)
                                    .unwrap_or("Tool");
                                let input = block.get("input").unwrap_or(&Value::Null);
                                let step = classify_side_step(
                                    tool_name,
                                    input,
                                    step_id.clone(),
                                    SideQuestionStepStatus::Running,
                                );
                                active_steps.insert(step_id, step.clone());
                                let _ = event_tx.send(SideTurnEvent::StepStarted(step));
                            }
                        }
                    }
                    "assistant" => {
                        clock.note_activity();
                        if let Some(blocks) = v
                            .pointer("/message/content")
                            .and_then(Value::as_array)
                        {
                            let mut combined = String::new();
                            for block in blocks {
                                let btype = block.get("type").and_then(Value::as_str).unwrap_or("");
                                if btype == "text"
                                    && let Some(t) = block.get("text").and_then(Value::as_str)
                                {
                                    combined.push_str(t);
                                } else if btype == "tool_use" {
                                    let step_id = block
                                        .get("id")
                                        .and_then(Value::as_str)
                                        .unwrap_or("tool")
                                        .to_string();
                                    let tool_name = block
                                        .get("name")
                                        .and_then(Value::as_str)
                                        .unwrap_or("Tool");
                                    let input = block.get("input").unwrap_or(&Value::Null);
                                    let step = classify_side_step(
                                        tool_name,
                                        input,
                                        step_id.clone(),
                                        SideQuestionStepStatus::Running,
                                    );
                                    upsert_side_step(&mut active_steps, step_id, step, false, event_tx);
                                }
                            }
                            if !combined.is_empty() {
                                fallback_final = Some(combined);
                            }
                        }
                    }
                    "user" => {
                        clock.note_activity();
                        if let Some(blocks) = v
                            .pointer("/message/content")
                            .and_then(Value::as_array)
                        {
                            for block in blocks {
                                if block.get("type").and_then(Value::as_str) == Some("tool_result")
                                    && let Some(tid) =
                                        block.get("tool_use_id").and_then(Value::as_str)
                                    && let Some(step) = active_steps.get_mut(tid)
                                    && step.status != SideQuestionStepStatus::Blocked
                                {
                                    let is_err = block
                                        .get("is_error")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(false);
                                    step.status = if is_err {
                                        SideQuestionStepStatus::Failed
                                    } else {
                                        SideQuestionStepStatus::Completed
                                    };
                                    let _ = event_tx.send(SideTurnEvent::StepUpdated(step.clone()));
                                }
                            }
                        }
                    }
                    "system" => {
                        let subtype = v.get("subtype").and_then(Value::as_str).unwrap_or("");
                        if matches!(
                            subtype,
                            "task_started"
                                | "task_progress"
                                | "task_notification"
                                | "api_retry"
                                | "compact_boundary"
                                | "status"
                        ) {
                            clock.note_activity();
                        }
                    }
                    "control_request" => {
                        clock.note_activity();
                        let req_id = v.get("request_id").and_then(Value::as_str).unwrap_or("");
                        let subtype = v
                            .pointer("/request/subtype")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if !req_id.is_empty() && subtype == "can_use_tool" {
                            let tool_name = v
                                .pointer("/request/tool_name")
                                .and_then(Value::as_str)
                                .unwrap_or("Tool");
                            let tool_use_id = v
                                .pointer("/request/tool_use_id")
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let input = v
                                .pointer("/request/input")
                                .cloned()
                                .unwrap_or_else(|| json!({}));

                            match policy.check_tool(tool_name, &input, cwd) {
                                Ok(()) => {
                                    let allow = json!({
                                        "type": "control_response",
                                        "response": {
                                            "subtype": "success",
                                            "request_id": req_id,
                                            "response": {
                                                "behavior": "allow",
                                                "updatedInput": input,
                                                "updatedPermissions": json!([]),
                                                "toolUseID": tool_use_id,
                                                "decisionClassification": "user_temporary"
                                            }
                                        }
                                    })
                                    .to_string();
                                    let _ = write_ndjson_line(stdin, &allow).await;
                                }
                                Err(reason) => {
                                    let deny = json!({
                                        "type": "control_response",
                                        "response": {
                                            "subtype": "success",
                                            "request_id": req_id,
                                            "response": {
                                                "behavior": "deny",
                                                "message": reason,
                                                "toolUseID": tool_use_id
                                            }
                                        }
                                    })
                                    .to_string();
                                    let _ = write_ndjson_line(stdin, &deny).await;
                                    let _ = event_tx.send(SideTurnEvent::WriteBlocked(
                                        SideQuestionWriteBlockNotice {
                                            tool_name: tool_name.to_string(),
                                            reason: reason.clone(),
                                        },
                                    ));
                                    if !tool_use_id.is_empty()
                                        && let Some(step) = active_steps.get_mut(tool_use_id)
                                    {
                                        step.status = SideQuestionStepStatus::Blocked;
                                        step.detail = Some(reason);
                                        let _ =
                                            event_tx.send(SideTurnEvent::StepUpdated(step.clone()));
                                    }
                                }
                            }
                        } else if !req_id.is_empty() {
                            let err_resp =
                                build_claude_side_unsupported_control_response(req_id, subtype)
                                    .to_string();
                            let _ = write_ndjson_line(stdin, &err_resp).await;
                        }
                    }
                    "result" => {
                        usage = parse_claude_usage(&v);
                        if v.get("is_error").and_then(Value::as_bool) == Some(true) && !cancelled {
                            let msg = v
                                .get("result")
                                .and_then(Value::as_str)
                                .unwrap_or("Claude side question returned an error")
                                .to_string();
                            return Err(msg);
                        }
                        if !streamed_any {
                            let final_text = v
                                .get("result")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .or(fallback_final);
                            if let Some(txt) = final_text {
                                accumulated = txt.clone();
                                let _ = event_tx.send(SideTurnEvent::TextDelta(txt));
                            }
                        }
                        return Ok(SideTurnOutcome {
                            full_text: accumulated,
                            cancelled,
                            usage,
                        });
                    }
                    _ => {}
                }
            }
        }
    }
}

fn parse_claude_usage(v: &Value) -> Option<SideQuestionUsage> {
    let u = v.get("usage")?;
    let parsed = SideQuestionUsage {
        input_tokens: u.get("input_tokens").and_then(Value::as_u64),
        output_tokens: u.get("output_tokens").and_then(Value::as_u64),
        cache_read_tokens: u.get("cache_read_input_tokens").and_then(Value::as_u64),
        cache_creation_tokens: u.get("cache_creation_input_tokens").and_then(Value::as_u64),
    };
    if parsed.input_tokens.is_some()
        || parsed.output_tokens.is_some()
        || parsed.cache_read_tokens.is_some()
        || parsed.cache_creation_tokens.is_some()
    {
        Some(parsed)
    } else {
        None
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
    steps: HashMap<String, SideQuestionStepRecord>,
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
        Self::spawn_with_env(executable, cwd, &HashMap::new()).await
    }

    pub async fn spawn_with_env(
        executable: &Path,
        cwd: &Path,
        extra_env: &HashMap<String, String>,
    ) -> Result<Self, String> {
        let launch = crate::resolve_executable_for_launch(executable);
        let mut cmd =
            launch.to_checked_tokio_command(&["app-server".to_string(), "--stdio".to_string()])?;
        cmd.current_dir(cwd)
            .env("NO_COLOR", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        configure_isolated_process_group(&mut cmd);
        crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
        strip_orbit_secret_env(&mut cmd, false);
        if !extra_env.is_empty() {
            cmd.envs(extra_env);
        }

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
                    let step = classify_side_step(itype, item, item_id.clone(), status);
                    upsert_side_step(&mut st.steps, item_id, step, is_completed, &st.event_tx);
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
                            steps: HashMap::new(),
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
                    let mut cancel_sent = false;

                    let outcome = loop {
                        let (dl, deadline_reason) = clock.next_deadline();
                        let timer = tokio::time::sleep_until(dl);
                        tokio::pin!(timer);

                        tokio::select! {
                            biased;
                            _ = cancel_bg.notified(), if !cancel_sent => {
                                cancel_sent = true;
                                srv_bg.interrupt_turn(&tid_bg).await;
                                clock.start_cancel_grace(INTERRUPT_GRACE_TIMEOUT);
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
                                if cancel_sent {
                                    break Ok(SideTurnOutcome {
                                        full_text: removed
                                            .map(|s| s.accumulated)
                                            .unwrap_or_default(),
                                        cancelled: true,
                                        usage: None,
                                    });
                                }
                                let turn_id = removed.as_ref().and_then(|s| s.turn_id.clone());
                                let steps = removed.as_ref().map_or(0, |s| s.steps.len());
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

// ---------------------------------------------------------------------------
// 3. Antigravity & Universal ACP Warm Side Worker (Zero argv exposure)
// ---------------------------------------------------------------------------

fn acp_side_spawn_args(cfg: &WarmSideLaunchConfig) -> Vec<String> {
    if cfg.provider == ProviderKind::Antigravity {
        vec!["acp".to_string(), "--stdio".to_string()]
    } else if cfg.provider == ProviderKind::Acp {
        cfg.acp_spec
            .as_ref()
            .map(|s| s.args.clone())
            .unwrap_or_else(|| vec!["acp".to_string()])
    } else {
        acp_spawn_args(cfg.provider, &cfg.executable)
    }
}

fn acp_init_supports_fork(init_val: &Value) -> bool {
    for ptr in [
        "/agentCapabilities/sessionCapabilities/fork",
        "/agentCapabilities/session/fork",
        "/capabilities/session/fork",
    ] {
        if let Some(v) = init_val.pointer(ptr)
            && (v.is_object() || v.as_bool() == Some(true))
        {
            return true;
        }
    }
    false
}

async fn spawn_acp_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    // Serialize Antigravity ACP startup handshakes to avoid OAuth token refresh races.
    let _agy_guard = if cfg.provider == ProviderKind::Antigravity {
        Some(AGY_SIDE_STARTUP_LOCK.lock().await)
    } else {
        None
    };

    let spawn_args = acp_side_spawn_args(&cfg);
    let target_tier = cfg.side_sandbox.as_ref().map(|_| cfg.side_sandbox_tier);
    let (cmd, _acp_tier, acp_sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &spawn_args,
        &cfg.cwd,
        &cfg.env,
        cfg.side_sandbox.as_ref(),
        target_tier,
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, &format!("{} ACP", cfg.provider.display_name()))?;

    let (mut cb_host, mut cb_rx) = AcpCallbackHost::new(cfg.cwd.clone());
    if let Some(ref spec) = cfg.side_sandbox {
        cb_host.set_side_sandbox(spec.clone());
    }
    let mut next_rpc_id = 1i64;

    let init_id = next_rpc_id;
    next_rpc_id += 1;
    let init_req = json!({
        "jsonrpc": "2.0",
        "id": init_id,
        "method": "initialize",
        "params": {
            "protocolVersion": 1,
            "clientCapabilities": {
                "fs": { "readTextFile": true, "writeTextFile": false },
                "terminal": true
            },
            "clientInfo": {
                "name": "orbit-side-session",
                "version": env!("CARGO_PKG_VERSION")
            }
        }
    })
    .to_string();
    write_ndjson_line(&mut proc.stdin, &init_req).await?;

    let init_val = match wait_acp_rpc_response(&mut proc.stdout_lines, init_id).await {
        Ok(v) => v,
        Err(err) => {
            let _ = orbit_shim::process::terminate_child_process_group(&mut proc.child, None).await;
            proc.stderr_task.abort();
            return Err(format!("ACP side initialize failed: {err}"));
        }
    };

    let want_fork = cfg
        .fork_from_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let forked = if let Some(parent_sid) = want_fork
        && acp_init_supports_fork(&init_val)
    {
        let fork_id = next_rpc_id;
        next_rpc_id += 1;
        let fork_req = json!({
            "jsonrpc": "2.0",
            "id": fork_id,
            "method": "session/fork",
            "params": {
                "sessionId": parent_sid,
                "cwd": cfg.cwd.to_string_lossy(),
                "mcpServers": []
            }
        })
        .to_string();
        let _ = write_ndjson_line(&mut proc.stdin, &fork_req).await;
        match wait_acp_rpc_response(&mut proc.stdout_lines, fork_id).await {
            Ok(val)
                if val
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .is_some_and(|sid| !sid.is_empty() && sid != parent_sid) =>
            {
                let sid = val
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                Some((sid, val))
            }
            other => {
                debug!(
                    ?other,
                    "ACP native session/fork unavailable; opening fresh side session"
                );
                None
            }
        }
    } else {
        None
    };

    let (session_id, sess_val, strategy, cache_eligible) = match forked {
        Some((sid, val)) => (sid, val, SideQuestionContextStrategy::NativeFork, true),
        None => {
            let (sid, val) = match open_fresh_acp_side_session(
                &mut proc.stdin,
                &mut proc.stdout_lines,
                &mut next_rpc_id,
                &cfg.cwd,
            )
            .await
            {
                Ok(res) => res,
                Err(err) => {
                    let _ =
                        orbit_shim::process::terminate_child_process_group(&mut proc.child, None)
                            .await;
                    proc.stderr_task.abort();
                    return Err(err);
                }
            };
            (
                sid,
                val,
                fallback_side_strategy(cfg.has_parent_agent),
                false,
            )
        }
    };

    if let Some(modes) = sess_val
        .pointer("/modes/availableModes")
        .and_then(Value::as_array)
        && modes
            .iter()
            .any(|m| m.get("id").and_then(Value::as_str) == Some("plan"))
    {
        let mid = next_rpc_id;
        next_rpc_id += 1;
        let set_mode = json!({
            "jsonrpc": "2.0",
            "id": mid,
            "method": "session/set_mode",
            "params": { "sessionId": session_id, "modeId": "plan" }
        })
        .to_string();
        let _ = write_ndjson_line(&mut proc.stdin, &set_mode).await;
        let _ = wait_acp_rpc_response(&mut proc.stdout_lines, mid).await;
    }

    if let Some(ref model) = cfg.model
        && !model.trim().is_empty()
    {
        let mid = next_rpc_id;
        next_rpc_id += 1;
        let set_model = json!({
            "jsonrpc": "2.0",
            "id": mid,
            "method": "session/set_model",
            "params": { "sessionId": session_id, "modelId": model }
        })
        .to_string();
        let _ = write_ndjson_line(&mut proc.stdin, &set_model).await;
        let _ = wait_acp_rpc_response(&mut proc.stdout_lines, mid).await;
    }

    drop(_agy_guard);

    let effective_model = cfg.model.clone().or_else(|| {
        sess_val
            .pointer("/models/currentModelId")
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
    });

    let meta = WarmSideMetadata {
        strategy,
        cache_eligible,
        effective_provider: cfg.provider,
        effective_acp_agent_id: cfg.acp_agent_id.clone(),
        effective_model,
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let live_pgid = Arc::new(AtomicU32::new(proc.pgid.filter(|&p| p > 1).unwrap_or(0)));
    let live_pgid_bg = Arc::clone(&live_pgid);
    let cwd_bg = cfg.cwd.clone();
    let policy_bg = Arc::clone(&cfg.read_only_policy);

    tokio::spawn(async move {
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    let prompt_id = next_rpc_id;
                    next_rpc_id += 1;
                    let mut prompt_blocks = vec![json!({ "type": "text", "text": req.prompt })];
                    for path in &req.attachment_paths {
                        if let Some(mime) = detect_image_mime(path)
                            && let Ok(meta) = std::fs::metadata(path)
                            && meta.len() as usize <= MAX_INLINE_IMAGE_BYTES
                            && let Ok(bytes) = std::fs::read(path)
                        {
                            let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
                            prompt_blocks.push(json!({
                                "type": "image",
                                "mimeType": mime,
                                "data": b64
                            }));
                        }
                    }
                    let frame = json!({
                        "jsonrpc": "2.0",
                        "id": prompt_id,
                        "method": "session/prompt",
                        "params": { "sessionId": session_id, "prompt": prompt_blocks }
                    })
                    .to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_acp_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &mut cb_host,
                        &mut cb_rx,
                        &session_id,
                        prompt_id,
                        &cwd_bg,
                        &policy_bg,
                        &cancel_bg,
                        &event_tx,
                        req.timeouts,
                    )
                    .await;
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
        proc.teardown(&alive_bg, &live_pgid_bg, acp_sandbox_guard)
            .await;
    });

    Ok(WarmSideSessionHandle {
        meta,
        cmd_tx,
        cancel_notify,
        alive,
        child_pgid: Some(live_pgid),
        codex_cleanup: None,
        cleanup_paths: cfg.cleanup_paths,
        on_cleanup: cfg.on_cleanup,
    })
}

async fn open_fresh_acp_side_session(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next_rpc_id: &mut i64,
    cwd: &Path,
) -> Result<(String, Value), String> {
    let new_id = *next_rpc_id;
    *next_rpc_id += 1;
    let new_req = json!({
        "jsonrpc": "2.0",
        "id": new_id,
        "method": "session/new",
        "params": {
            "cwd": cwd.to_string_lossy(),
            "mcpServers": []
        }
    })
    .to_string();
    write_ndjson_line(stdin, &new_req).await?;
    let val = wait_acp_rpc_response(stdout_lines, new_id).await?;
    let sid = val
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "ACP session/new returned empty sessionId".to_string())?
        .to_string();
    Ok((sid, val))
}

async fn wait_acp_rpc_response(
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    expected_id: i64,
) -> Result<Value, String> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        while let Some(line) = stdout_lines
            .next_line()
            .await
            .map_err(|e| format!("ACP stdout read failed: {e}"))?
        {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            if v.get("id").and_then(Value::as_i64) == Some(expected_id) && v.get("method").is_none()
            {
                if let Some(err) = v.get("error") {
                    let msg = err
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("ACP RPC error");
                    return Err(msg.to_string());
                }
                return Ok(v.get("result").cloned().unwrap_or(Value::Null));
            }
        }
        Err("ACP side worker exited during handshake".to_string())
    })
    .await
    .map_err(|_| "ACP side handshake timed out".to_string())?
}

async fn send_acp_side_permission_denied(
    stdin: &mut ChildStdin,
    req_id: &Value,
    tool_name: &str,
    reason: String,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let err_resp = json!({
        "jsonrpc": "2.0",
        "id": req_id,
        "error": { "code": JSONRPC_PERMISSION_DENIED, "message": reason }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &err_resp).await;
    let _ = event_tx.send(SideTurnEvent::WriteBlocked(SideQuestionWriteBlockNotice {
        tool_name: tool_name.into(),
        reason,
    }));
}

async fn send_acp_cancel(stdin: &mut ChildStdin, session_id: &str) {
    let cancel_notif = json!({
        "jsonrpc": "2.0",
        "method": "session/cancel",
        "params": { "sessionId": session_id }
    })
    .to_string();
    let _ = write_ndjson_line(stdin, &cancel_notif).await;
}

#[allow(clippy::too_many_arguments)]
async fn run_acp_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    cb_host: &mut AcpCallbackHost,
    cb_rx: &mut mpsc::Receiver<String>,
    session_id: &str,
    prompt_rpc_id: i64,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut active_steps: HashMap<String, SideQuestionStepRecord> = HashMap::new();
    let mut cancelled = false;
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !cancelled => {
                cancelled = true;
                send_acp_cancel(stdin, session_id).await;
                clock.start_cancel_grace(INTERRUPT_GRACE_TIMEOUT);
            }
            Some(cb_reply) = cb_rx.recv() => {
                clock.note_activity();
                let _ = write_ndjson_line(stdin, &cb_reply).await;
            }
            _ = &mut sleep_fut => {
                if cancelled {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage: None });
                }
                send_acp_cancel(stdin, session_id).await;
                return Err(clock.format_timeout_error("ACP side question", deadline_reason, active_steps.len()));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, cancelled, &accumulated, None, "ACP") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };

                if v.get("id").and_then(Value::as_i64) == Some(prompt_rpc_id)
                    && v.get("method").is_none()
                {
                    if let Some(err) = v.get("error") && !cancelled {
                        let msg = err
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("ACP side prompt failed")
                            .to_string();
                        return Err(msg);
                    }
                    return Ok(SideTurnOutcome {
                        full_text: accumulated,
                        cancelled,
                        usage: None,
                    });
                }

                if let Some(req_id) = v.get("id")
                    && let Some(method) = v.get("method").and_then(Value::as_str)
                {
                    clock.note_activity();
                    let params = v.get("params").unwrap_or(&Value::Null);
                    match method {
                        "fs/write_text_file" => {
                            send_acp_side_permission_denied(
                                stdin,
                                req_id,
                                "Write",
                                "Workspace files are kept untouched in /btw so your main session isn't modified.".to_string(),
                                event_tx,
                            )
                            .await;
                        }
                        "fs/read_text_file" | "terminal/create" => {
                            let (policy_tool, display_tool) = if method == "fs/read_text_file" {
                                ("Read", "Read")
                            } else {
                                ("terminal/create", "Terminal")
                            };
                            if let Err(reason) = policy.check_tool(policy_tool, params, cwd) {
                                send_acp_side_permission_denied(
                                    stdin,
                                    req_id,
                                    display_tool,
                                    reason,
                                    event_tx,
                                )
                                .await;
                            } else if let AcpCallbackOutcome::Reply(reply) =
                                cb_host.handle_request(req_id, method, params).await
                            {
                                let _ = write_ndjson_line(stdin, &reply).await;
                            }
                        }
                        "session/request_permission" => {
                            handle_acp_side_permission(
                                stdin, req_id, params, cwd, policy, event_tx,
                            )
                            .await;
                        }
                        "terminal/output"
                        | "terminal/wait_for_exit"
                        | "terminal/kill"
                        | "terminal/release" => {
                            if let AcpCallbackOutcome::Reply(reply) =
                                cb_host.handle_request(req_id, method, params).await
                            {
                                let _ = write_ndjson_line(stdin, &reply).await;
                            }
                        }
                        _ => {
                            let err_reply =
                                build_acp_side_unsupported_request_reply(req_id, method)
                                    .to_string();
                            let _ = write_ndjson_line(stdin, &err_reply).await;
                        }
                    }
                    continue;
                }

                if v.get("method").and_then(Value::as_str) == Some("session/update")
                    && let Some(update) = v.pointer("/params/update")
                {
                    let utype = update
                        .get("sessionUpdate")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    match utype {
                        "agent_message_chunk" => {
                            clock.note_activity();
                            if let Some(txt) = update
                                .pointer("/content/text")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                            {
                                accumulated.push_str(txt);
                                let _ = event_tx.send(SideTurnEvent::TextDelta(txt.to_string()));
                            }
                        }
                        "agent_thought_chunk" => {
                            clock.note_activity();
                            if let Some(txt) = update
                                .pointer("/content/text")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty())
                            {
                                let _ =
                                    event_tx.send(SideTurnEvent::ThinkingDelta(txt.to_string()));
                            }
                        }
                        "tool_call" | "tool_call_update" => {
                            clock.note_activity();
                            let step_id = update
                                .get("toolCallId")
                                .and_then(Value::as_str)
                                .unwrap_or("acp_tool")
                                .to_string();
                            let title = update
                                .get("title")
                                .or_else(|| update.get("kind"))
                                .and_then(Value::as_str)
                                .unwrap_or("Tool");
                            let raw_input = update.get("rawInput").unwrap_or(&Value::Null);
                            let status = match update
                                .get("status")
                                .and_then(Value::as_str)
                                .unwrap_or("in_progress")
                            {
                                "completed" => SideQuestionStepStatus::Completed,
                                "failed" => SideQuestionStepStatus::Failed,
                                _ => SideQuestionStepStatus::Running,
                            };
                            let step =
                                classify_side_step(title, raw_input, step_id.clone(), status);
                            upsert_side_step(&mut active_steps, step_id, step, false, event_tx);
                        }
                        "plan" | "current_mode_update" => {
                            clock.note_activity();
                        }
                        _ => {}
                    }
                }
            }
        }
    }
}

/// Normalize ACP `session/request_permission` parameters into a canonical tool name and input
/// object, mapping Antigravity/ACP tool names (`run_command`, `CommandLine`, `read_file`, etc.)
/// and falling back to `/toolCall/title` when `rawInput` omits an explicit command field.
pub fn map_acp_side_permission_tool(params: &Value) -> (String, Value) {
    let kind_raw = params
        .pointer("/toolCall/kind")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let title_raw = params
        .pointer("/toolCall/title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let tool_key = kind_raw.or(title_raw).unwrap_or("tool");
    let mut raw_input = params
        .pointer("/toolCall/rawInput")
        .cloned()
        .unwrap_or_else(|| json!({}));

    let mapped_name = match tool_key.to_ascii_lowercase().as_str() {
        "read" | "read_file" | "file_read" | "view_file" | "view_file_outline"
        | "view_code_item" => "Read".to_string(),
        "search" | "grep" | "grep_search" | "glob" | "find_by_name" | "ls" | "list_dir" => {
            "Grep".to_string()
        }
        "fetch" | "webfetch" | "web_fetch" | "read_url_content" | "search_web" | "web_search" => {
            "WebFetch".to_string()
        }
        "execute" | "shell" | "bash" | "run_command" | "execute_command" | "terminal" => {
            "Bash".to_string()
        }
        "command_status" => "command_status".to_string(),
        "edit"
        | "write"
        | "write_file"
        | "write_to_file"
        | "replace_file_content"
        | "multi_replace_file_content"
        | "delete"
        | "delete_file"
        | "move"
        | "move_file"
        | "apply_patch" => "Edit".to_string(),
        other => {
            // Check if the title itself indicates a known tool when `kind` is generic (e.g. "other").
            if let Some(t) = title_raw {
                let tl = t.to_ascii_lowercase();
                if matches!(
                    tl.as_str(),
                    "run_command" | "execute_command" | "bash" | "shell"
                ) {
                    "Bash".to_string()
                } else if matches!(tl.as_str(), "read_file" | "view_file" | "view_file_outline") {
                    "Read".to_string()
                } else if matches!(tl.as_str(), "grep_search" | "find_by_name" | "list_dir") {
                    "Grep".to_string()
                } else if matches!(tl.as_str(), "write_to_file" | "replace_file_content") {
                    "Edit".to_string()
                } else {
                    other.to_string()
                }
            } else {
                other.to_string()
            }
        }
    };

    if mapped_name == "Bash" {
        let has_cmd = raw_input.as_object().is_some_and(|obj| {
            ["command", "CommandLine", "cmd", "script", "input"]
                .iter()
                .any(|k| obj.get(*k).is_some_and(|v| !v.is_null()))
        });
        if !has_cmd
            && let Some(title) = title_raw
            && !matches!(
                title.to_ascii_lowercase().as_str(),
                "execute" | "shell" | "bash" | "run_command" | "execute_command" | "terminal"
            )
        {
            if let Some(obj) = raw_input.as_object_mut() {
                obj.insert("command".to_string(), Value::String(title.to_string()));
            } else {
                raw_input = json!({ "command": title });
            }
        }
    }

    (mapped_name, raw_input)
}

async fn handle_acp_side_permission(
    stdin: &mut ChildStdin,
    req_id: &Value,
    params: &Value,
    cwd: &Path,
    policy: &Arc<dyn SideReadOnlyPolicy>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
) {
    let (mapped_name, raw_input) = map_acp_side_permission_tool(params);
    let mapped_name = mapped_name.as_str();

    let options = params
        .get("options")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let allow_id = options
        .iter()
        .find(|o| {
            matches!(
                o.get("kind").and_then(Value::as_str),
                Some("allow_once" | "allow_always")
            )
        })
        .and_then(|o| o.get("optionId").and_then(Value::as_str));
    let reject_id = options
        .iter()
        .find(|o| {
            matches!(
                o.get("kind").and_then(Value::as_str),
                Some("reject_once" | "reject_always")
            )
        })
        .and_then(|o| o.get("optionId").and_then(Value::as_str));

    match policy.check_tool(mapped_name, &raw_input, cwd) {
        Ok(()) if allow_id.is_some() => {
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "outcome": {
                        "outcome": "selected",
                        "optionId": allow_id.unwrap_or("allow_once")
                    }
                }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
        }
        Ok(()) => {
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": { "outcome": { "outcome": "cancelled" } }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
        }
        Err(reason) => {
            let outcome = if let Some(rid) = reject_id {
                json!({ "outcome": "selected", "optionId": rid })
            } else {
                json!({ "outcome": "cancelled" })
            };
            let resp = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": { "outcome": outcome }
            })
            .to_string();
            let _ = write_ndjson_line(stdin, &resp).await;
            let _ = event_tx.send(SideTurnEvent::WriteBlocked(SideQuestionWriteBlockNotice {
                tool_name: mapped_name.to_string(),
                reason,
            }));
        }
    }
}

// ---------------------------------------------------------------------------
// 4. Pi Warm Side Worker (`pi --mode rpc --no-session`)
// ---------------------------------------------------------------------------

async fn spawn_pi_warm_side_session(
    cfg: WarmSideLaunchConfig,
) -> Result<WarmSideSessionHandle, String> {
    // Pi RPC only observes tool calls with no pre-execution gate; therefore ONLY enable `bash`
    // when the daemon-verified OS kernel sandbox (`KernelOverlay` / `KernelReadOnly`) is active.
    let effective_tier = if cfg.side_sandbox.is_some() {
        cfg.side_sandbox_tier
    } else {
        orbit_shim::sandbox::SideSandboxTier::None
    };
    let tools_list = if effective_tier.is_kernel_enforced() {
        "read,grep,find,ls,bash"
    } else {
        "read,grep,find,ls"
    };
    let mut pi_args = vec![
        "--mode".to_string(),
        "rpc".to_string(),
        "--no-session".to_string(),
        "--tools".to_string(),
        tools_list.to_string(),
    ];
    if let Some(ref m) = cfg.model
        && !m.trim().is_empty()
    {
        let validated = validate_cli_model_name(m)?;
        pi_args.push("--model".to_string());
        pi_args.push(validated);
    }
    let (cmd, _pi_tier, pi_sandbox_guard) = build_wrapped_side_command(
        &cfg.executable,
        &pi_args,
        &cfg.cwd,
        &cfg.env,
        cfg.side_sandbox.as_ref(),
        Some(effective_tier),
    )?;
    let mut proc = SpawnedSideChild::spawn(cmd, "Pi")?;

    let meta = WarmSideMetadata {
        strategy: fallback_side_strategy(cfg.has_parent_agent),
        cache_eligible: false,
        effective_provider: ProviderKind::Pi,
        effective_acp_agent_id: None,
        effective_model: cfg.model.clone(),
    };

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<WorkerCommand>(4);
    let cancel_notify = Arc::new(Notify::new());
    let alive = Arc::new(AtomicBool::new(true));
    let cancel_bg = Arc::clone(&cancel_notify);
    let alive_bg = Arc::clone(&alive);
    let live_pgid = Arc::new(AtomicU32::new(proc.pgid.filter(|&p| p > 1).unwrap_or(0)));
    let live_pgid_bg = Arc::clone(&live_pgid);

    tokio::spawn(async move {
        let mut req_seq = 1u64;
        while let Some(cmd) = cmd_rx.recv().await {
            match cmd {
                WorkerCommand::Shutdown => break,
                WorkerCommand::RunTurn {
                    req,
                    event_tx,
                    reply_tx,
                } => {
                    req_seq = req_seq.saturating_add(1);
                    let frame = json!({
                        "id": format!("side_pi_{req_seq}"),
                        "type": "prompt",
                        "message": req.prompt
                    })
                    .to_string();
                    if let Err(err) = write_ndjson_line(&mut proc.stdin, &frame).await {
                        alive_bg.store(false, Ordering::Release);
                        let _ = reply_tx.send(Err(err));
                        break;
                    }

                    let outcome = run_pi_single_turn(
                        &mut proc.stdin,
                        &mut proc.stdout_lines,
                        &cancel_bg,
                        &event_tx,
                        req.timeouts,
                    )
                    .await;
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
        proc.teardown(&alive_bg, &live_pgid_bg, pi_sandbox_guard)
            .await;
    });

    Ok(WarmSideSessionHandle {
        meta,
        cmd_tx,
        cancel_notify,
        alive,
        child_pgid: Some(live_pgid),
        codex_cleanup: None,
        cleanup_paths: cfg.cleanup_paths,
        on_cleanup: cfg.on_cleanup,
    })
}

async fn send_pi_abort(stdin: &mut ChildStdin) {
    let abort_frame = json!({ "type": "abort" }).to_string();
    let _ = write_ndjson_line(stdin, &abort_frame).await;
}

async fn run_pi_single_turn(
    stdin: &mut ChildStdin,
    stdout_lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    cancel_notify: &Arc<Notify>,
    event_tx: &mpsc::UnboundedSender<SideTurnEvent>,
    timeouts: SideTurnTimeouts,
) -> Result<SideTurnOutcome, String> {
    let mut accumulated = String::new();
    let mut step_count = 0usize;
    let mut cancelled = false;
    let mut clock = SideTurnClock::start(timeouts);

    loop {
        let (dl, deadline_reason) = clock.next_deadline();
        let sleep_fut = tokio::time::sleep_until(dl);
        tokio::pin!(sleep_fut);

        tokio::select! {
            biased;
            _ = cancel_notify.notified(), if !cancelled => {
                cancelled = true;
                send_pi_abort(stdin).await;
                clock.start_cancel_grace(INTERRUPT_GRACE_TIMEOUT);
            }
            _ = &mut sleep_fut => {
                if cancelled {
                    return Ok(SideTurnOutcome { full_text: accumulated, cancelled: true, usage: None });
                }
                send_pi_abort(stdin).await;
                return Err(clock.format_timeout_error("Pi side question", deadline_reason, step_count));
            }
            next = stdout_lines.next_line() => {
                let v = match parse_side_stdout_next(next, cancelled, &accumulated, None, "Pi") {
                    SideStdoutLineAction::Json(v) => v,
                    SideStdoutLineAction::Skip => continue,
                    SideStdoutLineAction::Finish(res) => return res,
                };
                let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "message_update" => {
                        clock.note_activity();
                        let ev_type = v
                            .pointer("/assistantMessageEvent/type")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if ev_type == "text_delta"
                            && let Some(delta) = v
                                .pointer("/assistantMessageEvent/delta")
                                .and_then(Value::as_str)
                            && !delta.is_empty()
                        {
                            accumulated.push_str(delta);
                            let _ = event_tx.send(SideTurnEvent::TextDelta(delta.to_string()));
                        } else if ev_type == "thinking_delta"
                            && let Some(delta) = v
                                .pointer("/assistantMessageEvent/delta")
                                .and_then(Value::as_str)
                            && !delta.is_empty()
                        {
                            let _ = event_tx.send(SideTurnEvent::ThinkingDelta(delta.to_string()));
                        }
                    }
                    "tool_execution_start" => {
                        clock.note_activity();
                        step_count = step_count.saturating_add(1);
                        let step_id = v
                            .get("toolCallId")
                            .and_then(Value::as_str)
                            .unwrap_or("pi_tool")
                            .to_string();
                        let name = v.get("toolName").and_then(Value::as_str).unwrap_or("Tool");
                        let args = v.get("args").unwrap_or(&Value::Null);
                        let step = classify_side_step(
                            name,
                            args,
                            step_id,
                            SideQuestionStepStatus::Running,
                        );
                        let _ = event_tx.send(SideTurnEvent::StepStarted(step));
                    }
                    "tool_execution_end" => {
                        clock.note_activity();
                        let step_id = v
                            .get("toolCallId")
                            .and_then(Value::as_str)
                            .unwrap_or("pi_tool")
                            .to_string();
                        let name = v.get("toolName").and_then(Value::as_str).unwrap_or("Tool");
                        let is_err = v.get("isError").and_then(Value::as_bool).unwrap_or(false);
                        let status = if is_err {
                            SideQuestionStepStatus::Failed
                        } else {
                            SideQuestionStepStatus::Completed
                        };
                        let step = classify_side_step(name, &Value::Null, step_id, status);
                        let _ = event_tx.send(SideTurnEvent::StepUpdated(step));
                    }
                    "tool_execution_update"
                    | "turn_start"
                    | "turn_end"
                    | "auto_retry_start"
                    | "auto_retry_end" => {
                        clock.note_activity();
                    }
                    "agent_end" => {
                        return Ok(SideTurnOutcome {
                            full_text: accumulated,
                            cancelled,
                            usage: None,
                        });
                    }
                    "response"
                        if !cancelled
                            && v.get("success").and_then(Value::as_bool) == Some(false) =>
                    {
                        let msg = v
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("Pi side request failed")
                            .to_string();
                        return Err(msg);
                    }
                    _ => {}
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_cfg(fork_sid: Option<&str>) -> WarmSideLaunchConfig {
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
    fn claude_side_args_preserve_prompt_cache_prefix_and_no_session_persistence() {
        let cfg = sample_cfg(Some("sess_parent_123"));
        let args = build_claude_side_worker_args(&cfg, true).expect("build args");
        assert!(args.contains(&"--resume=sess_parent_123".to_string()));
        assert!(args.contains(&"--fork-session".to_string()));
        assert!(args.contains(&"--no-session-persistence".to_string()));
        assert!(args.contains(&"--permission-prompt-tool".to_string()));
        assert!(args.contains(&"--mcp-config".to_string()));
        assert!(
            !args.contains(&"--tools".to_string()),
            "Must NOT pass --tools \"\" which invalidates Anthropic Prompt Cache tool prefix"
        );
        assert!(
            !args.contains(&"--append-system-prompt".to_string()),
            "Must NOT mutate system prompt which invalidates Anthropic Prompt Cache prefix"
        );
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

    #[test]
    fn acp_side_permission_maps_run_command_and_title_fallback() {
        let (name, input) = map_acp_side_permission_tool(&json!({
            "toolCall": {
                "kind": "execute",
                "title": "git log -n 5 --oneline",
                "rawInput": {}
            }
        }));
        assert_eq!(name, "Bash");
        assert_eq!(input["command"], "git log -n 5 --oneline");

        let (name2, input2) = map_acp_side_permission_tool(&json!({
            "toolCall": {
                "kind": "other",
                "title": "run_command",
                "rawInput": { "CommandLine": "rg foo src | head -n 10" }
            }
        }));
        assert_eq!(name2, "Bash");
        assert_eq!(input2["CommandLine"], "rg foo src | head -n 10");

        let (name3, _) = map_acp_side_permission_tool(&json!({
            "toolCall": { "kind": "other", "title": "read_file", "rawInput": { "path": "Cargo.toml" } }
        }));
        assert_eq!(name3, "Read");

        let (name4, _) = map_acp_side_permission_tool(&json!({
            "toolCall": { "kind": "write_to_file", "rawInput": { "path": "a.rs" } }
        }));
        assert_eq!(name4, "Edit");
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
    fn side_turn_clock_extends_idle_on_activity_and_enforces_hard_cap() {
        let start = tokio::time::Instant::now();
        let mut clock = SideTurnClock::start_at(
            SideTurnTimeouts::new(Duration::from_secs(120), Duration::from_secs(300)),
            start,
        );

        let (dl0, reason0) = clock.next_deadline();
        assert_eq!(reason0, SideTurnDeadlineReason::Idle);
        assert_eq!(dl0, start + Duration::from_secs(120));

        // Simulate active tool/delta progress at t=80s (pushes idle to t=200s < 300s cap).
        clock.note_activity_at(start + Duration::from_secs(80));
        let (dl1, reason1) = clock.next_deadline();
        assert_eq!(reason1, SideTurnDeadlineReason::Idle);
        assert_eq!(dl1, start + Duration::from_secs(200));

        // Simulate more progress at t=160s (> original 120s window! idle pushes to t=280s <= 300s).
        clock.note_activity_at(start + Duration::from_secs(160));
        let (dl2, reason2) = clock.next_deadline();
        assert_eq!(reason2, SideTurnDeadlineReason::Idle);
        assert_eq!(dl2, start + Duration::from_secs(280));

        // Progress at t=210s would push idle to 330s -> must clamp to hard 300s ceiling!
        clock.note_activity_at(start + Duration::from_secs(210));
        let (dl3, reason3) = clock.next_deadline();
        assert_eq!(reason3, SideTurnDeadlineReason::MaxTotal);
        assert_eq!(dl3, start + Duration::from_secs(300));

        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 0),
            "Side question timed out after 120s without activity"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 1),
            "Side question timed out after 120s without activity (after 1 step)"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 9),
            "Side question timed out after 120s without activity (after 9 steps)"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::MaxTotal, 3),
            "Side question reached the 300s maximum duration (after 3 steps)"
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
    async fn claude_side_unsupported_control_request_and_active_progress_do_not_timeout() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_claude_progress_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("stdin.log");
        let script_path = dir.join("mock_claude_side.sh");
        let script = format!(
            concat!(
                "#!/bin/sh\n",
                "log=\"{}\"\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"side_init_1\"'*)\n",
                "      echo '{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_fork_99\",\"model\":\"claude-opus-4-6\"}}'\n",
                "      break\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"type\":\"user\"'*)\n",
                "      echo '{{\"type\":\"control_request\",\"request_id\":\"hook_req_1\",\"request\":{{\"subtype\":\"hook_callback\",\"callback_id\":\"cb_1\"}}}}'\n",
                "      while IFS= read -r reply; do\n",
                "        printf '%s\\n' \"$reply\" >> \"$log\"\n",
                "        case \"$reply\" in\n",
                "          *'\"hook_req_1\"'*) break ;;\n",
                "        esac\n",
                "      done\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Read\",\"input\":{{\"file_path\":\"src/lib.rs\"}}}}}}}}'\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"is_error\":false}}]}}}}'\n",
                "      sleep 0.12\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"Done after multi-step check\"}}}}}}'\n",
                "      echo '{{\"type\":\"result\",\"is_error\":false,\"result\":\"Done after multi-step check\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}'\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
            ),
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let mut cfg = sample_cfg(Some("sess_parent_1"));
        cfg.executable = script_path;
        cfg.cwd = dir.clone();
        cfg.extra_dirs = Vec::new();
        cfg.claude_mcp_config_path = None;

        let handle = spawn_warm_side_session(cfg, None)
            .await
            .expect("spawn mock claude side");
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel();
        let res = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "check progress".into(),
                    attachment_paths: Vec::new(),
                    model: None,
                    effort: None,
                    timeouts: SideTurnTimeouts::new(
                        Duration::from_millis(240),
                        Duration::from_secs(5),
                    ),
                },
                ev_tx,
            )
            .await
            .expect("active multi-step turn must succeed across idle boundaries");

        assert_eq!(res.full_text, "Done after multi-step check");
        assert!(handle.is_alive());
        let logged = std::fs::read_to_string(&log_path).expect("read log");
        assert!(logged.contains("\"request_id\":\"hook_req_1\""));
        assert!(logged.contains("\"subtype\":\"error\""));

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn claude_side_idle_stall_interrupts_and_marks_handle_dead_before_returning_err() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "orbit_side_claude_stall_{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let log_path = dir.join("stdin.log");
        let script_path = dir.join("mock_claude_stall.sh");
        let script = format!(
            concat!(
                "#!/bin/sh\n",
                "log=\"{}\"\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"side_init_1\"'*)\n",
                "      echo '{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_fork_stall\",\"model\":\"claude-opus-4-6\"}}'\n",
                "      break\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
                "while IFS= read -r line; do\n",
                "  printf '%s\\n' \"$line\" >> \"$log\"\n",
                "  case \"$line\" in\n",
                "    *'\"type\":\"user\"'*)\n",
                "      echo '{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_stall\",\"name\":\"Read\",\"input\":{{\"file_path\":\"src/lib.rs\"}}}}}}}}'\n",
                "      ;;\n",
                "  esac\n",
                "done\n",
            ),
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock");
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod");

        let mut cfg = sample_cfg(Some("sess_parent_2"));
        cfg.executable = script_path;
        cfg.cwd = dir.clone();
        cfg.extra_dirs = Vec::new();
        cfg.claude_mcp_config_path = None;

        let handle = spawn_warm_side_session(cfg, None)
            .await
            .expect("spawn mock claude stall");
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel();
        let err = handle
            .run_turn(
                WarmSideTurnRequest {
                    prompt: "stall".into(),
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
            .expect_err("silent stall must time out");

        assert!(err.contains("without activity"), "err={err}");
        assert!(err.contains("(after 1 step)"), "err={err}");
        assert!(
            !handle.is_alive(),
            "handle must be marked dead synchronously before Err is returned"
        );

        let mut saw_interrupt = false;
        for _ in 0..40 {
            if let Ok(raw) = std::fs::read_to_string(&log_path)
                && raw.contains("\"subtype\":\"interrupt\"")
            {
                saw_interrupt = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            saw_interrupt,
            "expected interrupt control_request on timeout"
        );

        handle.shutdown().await;
        let _ = std::fs::remove_dir_all(&dir);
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
