//! Host-shared Codex app-server for warm side sessions.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use orbit_protocol::{
    ProviderKind, SideQuestionContextStrategy, SideQuestionStepStatus, SideQuestionUsage,
    SideQuestionWriteBlockNotice,
};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::ChildStdin;
use tokio::sync::{Mutex, Notify, mpsc, oneshot};
use tracing::debug;

use super::clock::SideTurnClock;
use super::process::{configure_side_command_stdio, spawn_bounded_stderr_drain, write_ndjson_line};
use super::steps::upsert_side_step;
use super::{
    HANDSHAKE_TIMEOUT, SideTurnEvent, SideTurnOutcome, WarmSideLaunchConfig, WarmSideMetadata,
    WarmSideSessionHandle, WorkerCommand, classify_side_step, detect_image_mime, effort_cli_slug,
    fallback_side_strategy,
};
use crate::driver::spawn_or_sync_terminate_live_pgid;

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
        configure_side_command_stdio(&mut cmd, cwd);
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

pub(super) async fn spawn_codex_warm_side_session(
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
    #[cfg(unix)]
    use {
        super::super::{
            SideTurnTimeouts, WarmSideTurnRequest, spawn_warm_side_session, tests::sample_cfg,
        },
        uuid::Uuid,
    };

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
