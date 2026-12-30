//! Interactive PTY shim supervisor (`run_pty_shim`) with non-dropping bounded input backpressure,
//! non-starvable `Kill`/`PtyResize` control routing, graceful `SIGTERM` window with offloaded
//! `pitfall_07`-safe process-group cleanup, and leak-free daemon attach.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use portable_pty::{CommandBuilder, NativePtySystem, PtySize, PtySystem};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Notify, broadcast, mpsc};

use crate::frame::{ShimError, ShimFrame, ShimSpawnSpec, write_shim_frame};
use crate::process::{
    AbortOnDrop, ExitFlushTracker, PreSpawnCleanupGuard, SHIM_SESSION_ENV_KEY, SocketCleanupGuard,
    generate_shim_session_marker, spawn_optional_parent_watchdog, unlink_cleanup_paths,
    write_pid_file,
};
#[cfg(unix)]
use crate::process::{collect_descendant_and_marked_pids_async, signal_group_and_targets_async};
use crate::transport::{ShimListener, ShimStream, prepare_socket_path};

pub(crate) const PTY_SNAPSHOT_BYTES: usize = 64 * 1024;
const PTY_BROADCAST_CAPACITY: usize = 4096;
const PTY_WRITE_QUEUE_CAPACITY: usize = 1024;
const PTY_INPUT_CHANNEL_CAPACITY: usize = 512;
const PTY_MAX_PENDING_WRITES: usize = 2048;

enum PtyControlCmd {
    Resize { cols: u16, rows: u16 },
    Kill,
}

/// Compact internal PTY broadcast representation (avoids allocating 4096 oversized `ShimFrame`
/// slots containing `AttachAck` metadata inside every idle PTY shim, and shares immutable
/// base64 `Arc<str>` chunks across attached readers without deep-cloning).
#[derive(Debug, Clone)]
pub(crate) enum PtyBroadcastFrame {
    PtyOutput { data_b64: Arc<str> },
    Exited { code: Option<i32> },
}

#[derive(serde::Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum BorrowedPtyWireFrame<'a> {
    PtyOutput { data_b64: &'a str },
    Exited { code: Option<i32> },
}

impl PtyBroadcastFrame {
    pub(crate) fn write_json_line(&self, buf: &mut Vec<u8>) -> bool {
        let borrowed = match self {
            PtyBroadcastFrame::PtyOutput { data_b64 } => BorrowedPtyWireFrame::PtyOutput {
                data_b64: data_b64.as_ref(),
            },
            PtyBroadcastFrame::Exited { code } => BorrowedPtyWireFrame::Exited { code: *code },
        };
        if serde_json::to_writer(&mut *buf, &borrowed).is_ok() {
            buf.push(b'\n');
            true
        } else {
            false
        }
    }
}

#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const CONPTY_DSR_QUERY: &[u8] = b"\x1b[6n";
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const CONPTY_CPR_RESPONSE: &[u8] = b"\x1b[1;1R";
#[cfg_attr(not(windows), allow(dead_code))]
const CONPTY_STARTUP_SCAN_LIMIT: usize = 512;
#[cfg_attr(not(windows), allow(dead_code))]
const CONPTY_STARTUP_WRITE_GATE_TIMEOUT: Duration = Duration::from_millis(500);

/// Intercepts Windows ConPTY's single startup Cursor Position Report query (`\x1b[6n`) so
/// headless PTY sessions (`orbit terminal create/send-keys/capture`, MCP terminal tools,
/// background scripts) unblock immediately without waiting for an attached `xterm.js` frontend.
/// Strips only that initial startup probe (preventing stale replay into a later-attached xterm)
/// and forwards all subsequent output — including interactive TUI `\x1b[6n` queries — untouched.
#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Default)]
pub(crate) struct InitialConPtyDsrFilter {
    done: bool,
    bytes_scanned: usize,
    pending: Vec<u8>,
}

#[cfg_attr(not(windows), allow(dead_code))]
impl InitialConPtyDsrFilter {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Processes a raw PTY output chunk and returns `(filtered_bytes, should_send_cpr)`.
    ///
    /// The startup scan budget (`CONPTY_STARTUP_SCAN_LIMIT`) applies strictly to the candidate
    /// start offset of `\x1b[6n` in the byte stream so detection is invariant to OS read splits.
    pub(crate) fn feed(&mut self, chunk: &[u8]) -> (Vec<u8>, bool) {
        if self.done {
            return (chunk.to_vec(), false);
        }
        let mut combined = if self.pending.is_empty() {
            Vec::with_capacity(chunk.len())
        } else {
            let mut v = std::mem::take(&mut self.pending);
            v.reserve(chunk.len());
            v
        };
        combined.extend_from_slice(chunk);

        if let Some(pos) = combined
            .windows(CONPTY_DSR_QUERY.len())
            .position(|w| w == CONPTY_DSR_QUERY)
            && self.bytes_scanned.saturating_add(pos) <= CONPTY_STARTUP_SCAN_LIMIT
        {
            self.done = true;
            let mut out = Vec::with_capacity(combined.len().saturating_sub(CONPTY_DSR_QUERY.len()));
            out.extend_from_slice(&combined[..pos]);
            out.extend_from_slice(&combined[pos + CONPTY_DSR_QUERY.len()..]);
            return (out, true);
        }

        // Hold back only the longest trailing proper prefix of `\x1b[6n` (1..=3 bytes) whose
        // stream start offset is still within `0..=CONPTY_STARTUP_SCAN_LIMIT`.
        let max_prefix = (CONPTY_DSR_QUERY.len() - 1).min(combined.len());
        let mut hold = 0;
        for len in (1..=max_prefix).rev() {
            let candidate_start = self.bytes_scanned.saturating_add(combined.len() - len);
            if candidate_start <= CONPTY_STARTUP_SCAN_LIMIT
                && combined.ends_with(&CONPTY_DSR_QUERY[..len])
            {
                hold = len;
                break;
            }
        }
        let emit_len = combined.len() - hold;
        if hold > 0 {
            self.pending.extend_from_slice(&combined[emit_len..]);
            combined.truncate(emit_len);
        }
        self.bytes_scanned = self.bytes_scanned.saturating_add(combined.len());
        if hold == 0 && self.bytes_scanned > CONPTY_STARTUP_SCAN_LIMIT {
            self.done = true;
        }
        (combined, false)
    }

    /// Returns `true` once the startup DSR probe has been answered or the startup scan window has
    /// closed (so early normal writes no longer need to wait for a startup CPR handshake).
    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) fn is_done(&self) -> bool {
        self.done
    }

    /// Flushes any held partial-prefix bytes on PTY EOF.
    pub(crate) fn finish(&mut self) -> Vec<u8> {
        self.done = true;
        std::mem::take(&mut self.pending)
    }
}

struct PtyWriteQueueState {
    priority: VecDeque<Vec<u8>>,
    normal: VecDeque<Vec<u8>>,
    normal_gate_until: Option<Instant>,
    closed: bool,
}

/// Two-lane PTY writer queue: ordinary client input obeys bounded async backpressure
/// (`normal_capacity`), while startup ConPTY CPR replies enqueue onto the priority lane
/// without blocking or failing even if the normal input queue is completely saturated.
/// On Windows, an optional bounded startup gate defers ordinary writes until the startup
/// ConPTY CPR reply is queued (or the startup scan finishes / timeout elapses) so an early
/// large write cannot block `writer.write_all` ahead of the ConPTY DSR handshake.
pub(crate) struct PtyWriteQueue {
    normal_capacity: usize,
    state: Mutex<PtyWriteQueueState>,
    has_data: Condvar,
    normal_space: Notify,
}

impl PtyWriteQueue {
    #[cfg_attr(windows, allow(dead_code))]
    pub(crate) fn new(normal_capacity: usize) -> Arc<Self> {
        Self::new_inner(normal_capacity, None)
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) fn new_with_startup_gate(
        normal_capacity: usize,
        gate_timeout: Duration,
    ) -> Arc<Self> {
        Self::new_inner(normal_capacity, Some(Instant::now() + gate_timeout))
    }

    fn new_inner(normal_capacity: usize, normal_gate_until: Option<Instant>) -> Arc<Self> {
        Arc::new(Self {
            normal_capacity: normal_capacity.max(1),
            state: Mutex::new(PtyWriteQueueState {
                priority: VecDeque::new(),
                normal: VecDeque::new(),
                normal_gate_until,
                closed: false,
            }),
            has_data: Condvar::new(),
            normal_space: Notify::new(),
        })
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) fn push_priority(&self, bytes: Vec<u8>) -> bool {
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        if state.closed {
            return false;
        }
        state.priority.push_back(bytes);
        // Once the startup CPR response is queued ahead of ordinary input, normal writes may
        // drain immediately after it without waiting for the fallback timeout.
        state.normal_gate_until = None;
        self.has_data.notify_one();
        true
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub(crate) fn release_startup_gate(&self) {
        if let Ok(mut state) = self.state.lock()
            && state.normal_gate_until.take().is_some()
        {
            self.has_data.notify_one();
        }
    }

    pub(crate) fn try_push_normal(&self, bytes: Vec<u8>) -> Result<(), Option<Vec<u8>>> {
        let Ok(mut state) = self.state.lock() else {
            return Err(None);
        };
        if state.closed {
            return Err(None);
        }
        if state.normal.len() >= self.normal_capacity {
            return Err(Some(bytes));
        }
        state.normal.push_back(bytes);
        self.has_data.notify_one();
        Ok(())
    }

    pub(crate) async fn wait_normal_space(&self) {
        let notified = self.normal_space.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        {
            let Ok(state) = self.state.lock() else {
                return;
            };
            if state.closed || state.normal.len() < self.normal_capacity {
                return;
            }
        }
        notified.await;
    }

    pub(crate) fn recv_next_blocking(&self) -> Option<Vec<u8>> {
        let mut state = self.state.lock().ok()?;
        loop {
            if let Some(bytes) = state.priority.pop_front() {
                return Some(bytes);
            }
            if state.closed {
                if let Some(bytes) = state.normal.pop_front() {
                    drop(state);
                    self.normal_space.notify_one();
                    return Some(bytes);
                }
                return None;
            }
            if let Some(deadline) = state.normal_gate_until {
                let now = Instant::now();
                if now < deadline {
                    let wait_for = deadline.saturating_duration_since(now);
                    let (next_state, _) = self.has_data.wait_timeout(state, wait_for).ok()?;
                    state = next_state;
                    continue;
                }
                state.normal_gate_until = None;
            }
            if let Some(bytes) = state.normal.pop_front() {
                drop(state);
                self.normal_space.notify_one();
                return Some(bytes);
            }
            state = self.has_data.wait(state).ok()?;
        }
    }

    pub(crate) fn close(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.closed = true;
            state.normal_gate_until = None;
            self.has_data.notify_all();
        }
        self.normal_space.notify_waiters();
    }
}

pub(crate) struct CloseWriteQueueOnDrop(pub(crate) Arc<PtyWriteQueue>);

impl Drop for CloseWriteQueueOnDrop {
    fn drop(&mut self) {
        self.0.close();
    }
}

pub(crate) fn is_zsh_program(program: &str) -> bool {
    let trimmed = program.trim();
    if trimmed.is_empty() {
        return false;
    }
    let file_name = Path::new(trimmed)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(trimmed);
    let basename = file_name.rsplit(['/', '\\']).next().unwrap_or(file_name);
    basename.eq_ignore_ascii_case("zsh")
}

/// Build the environment variables applied to a spawned PTY shell.
/// Defaults (`TERM`, `COLORTERM`, `TERM_PROGRAM`, `ORBIT_SHELL_INTEGRATION`, and `PROMPT_EOL_MARK=""`
/// for `zsh` to prevent the reverse-video `%` partial-line artifact on fresh PTY launch) are injected
/// before `spec_env` so explicit caller overrides always win and user prompts stay untouched.
pub(crate) fn build_pty_env_pairs(
    program: &str,
    spec_env: &HashMap<String, String>,
) -> Vec<(String, String)> {
    let mut env = Vec::with_capacity(spec_env.len() + 5);
    #[cfg(windows)]
    if !spec_env
        .keys()
        .any(|k| k.eq_ignore_ascii_case("PYTHONUTF8"))
    {
        env.push(("PYTHONUTF8".into(), "1".into()));
    }
    if !spec_env.contains_key("TERM") {
        env.push(("TERM".to_string(), "xterm-256color".to_string()));
    }
    if !spec_env.contains_key("COLORTERM") {
        env.push(("COLORTERM".to_string(), "truecolor".to_string()));
    }
    if !spec_env.contains_key("TERM_PROGRAM") {
        env.push(("TERM_PROGRAM".to_string(), "Orbit".to_string()));
    }
    if !spec_env.contains_key("ORBIT_SHELL_INTEGRATION") {
        env.push(("ORBIT_SHELL_INTEGRATION".to_string(), "1".to_string()));
    }
    if is_zsh_program(program) && !spec_env.contains_key("PROMPT_EOL_MARK") {
        env.push(("PROMPT_EOL_MARK".to_string(), String::new()));
    }
    for (k, v) in spec_env {
        env.push((k.clone(), v.clone()));
    }
    env
}

pub(crate) fn scrub_pty_env(cmd: &mut CommandBuilder) {
    // portable-pty also reads the Windows registry.
    let keys: Vec<_> = cmd
        .iter_full_env_as_str()
        .map(|(k, _)| k.to_owned())
        .collect();
    for k in keys {
        if crate::sandbox::session_inheritance_blocked(&k) {
            cmd.env_remove(k);
        }
    }
}

/// Remove any inherited `PSModulePath` when launching Windows PowerShell 5.1 (`powershell.exe`)
/// so a parent PowerShell 7 (`pwsh`) environment cannot poison module auto-loading. Call before
/// applying `spec.env` so explicit caller overrides still take precedence.
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
pub(crate) fn strip_inherited_ps_module_path_if_ps5(cmd: &mut CommandBuilder, program: &str) {
    if !crate::private::is_windows_powershell5_program(program) {
        return;
    }
    // Direct `env_remove("PSModulePath")` handles non-UTF-8 values and Windows case-insensitive
    // keys inside `portable-pty`; also remove any differently cased keys for cross-platform tests.
    cmd.env_remove("PSModulePath");
    let keys: Vec<_> = cmd
        .iter_full_env_as_str()
        .filter(|(k, _)| k.eq_ignore_ascii_case("PSModulePath"))
        .map(|(k, _)| k.to_owned())
        .collect();
    for k in keys {
        cmd.env_remove(k);
    }
}
pub(crate) async fn run_pty_shim(
    socket_path: &Path,
    spec: ShimSpawnSpec,
    cols: u16,
    rows: u16,
) -> Result<(), ShimError> {
    let mut pre_spawn_cleanup = PreSpawnCleanupGuard::new(&spec.cleanup_paths);
    prepare_socket_path(socket_path)?;
    let listener = ShimListener::bind(socket_path).await?;
    let _socket_guard = SocketCleanupGuard::new(socket_path.to_path_buf());
    let pty_session_marker = generate_shim_session_marker();
    write_pid_file(
        socket_path,
        std::process::id(),
        None,
        None,
        Some(&pty_session_marker),
    );

    let pty_system = NativePtySystem::default();
    let pair = pty_system
        .openpty(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .map_err(|e| ShimError::Pty(e.to_string()))?;

    let mut cmd = CommandBuilder::new(&spec.program);
    cmd.args(&spec.args);
    cmd.cwd(&spec.cwd);
    scrub_pty_env(&mut cmd);
    #[cfg(windows)]
    strip_inherited_ps_module_path_if_ps5(&mut cmd, &spec.program);
    for (k, v) in build_pty_env_pairs(&spec.program, &spec.env) {
        cmd.env(k, v);
    }
    cmd.env(SHIM_SESSION_ENV_KEY, &pty_session_marker);

    let mut reader = pair
        .master
        .try_clone_reader()
        .map_err(|e| ShimError::Pty(e.to_string()))?;
    let mut writer = pair
        .master
        .take_writer()
        .map_err(|e| ShimError::Pty(e.to_string()))?;

    #[cfg(windows)]
    let job = crate::process::SessionJob::new(&spec)?;
    let mut child = pair
        .slave
        .spawn_command(cmd)
        .map_err(|e| ShimError::Pty(e.to_string()))?;
    #[cfg(windows)]
    if let Err(error) = job.assign(child.as_raw_handle())
        && child.try_wait()?.is_none()
    {
        let _ = child.kill();
        return Err(error.into());
    }
    pre_spawn_cleanup.disarm();
    let pty_child_pid = child.process_id();
    write_pid_file(
        socket_path,
        std::process::id(),
        pty_child_pid,
        pty_child_pid,
        Some(&pty_session_marker),
    );
    let mut child_killer = child.clone_killer();
    drop(pair.slave);
    let master = Arc::new(Mutex::new(pair.master));

    let scrollback: Arc<Mutex<VecDeque<u8>>> =
        Arc::new(Mutex::new(VecDeque::with_capacity(PTY_SNAPSHOT_BYTES)));
    let pty_exited: Arc<Mutex<Option<Option<i32>>>> = Arc::new(Mutex::new(None));
    let exit_tracker = ExitFlushTracker::new();
    let (out_tx, _) = broadcast::channel::<PtyBroadcastFrame>(PTY_BROADCAST_CAPACITY);
    let (input_tx, mut input_rx) = mpsc::channel::<Vec<u8>>(PTY_INPUT_CHANNEL_CAPACITY);
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<PtyControlCmd>(64);
    let (exit_tx, mut exit_rx) = mpsc::channel::<Option<i32>>(1);

    let wait_for_exit = move || {
        let code = child
            .wait()
            .ok()
            .and_then(|s| i32::try_from(s.exit_code()).ok());
        drop(child);
        let _ = exit_tx.blocking_send(code);
    };
    // Decouple blocking PTY master writes onto an OS thread with generous bounded queuing so
    // large pastes apply clean async backpressure without silently dropping bytes, while `Kill`
    // and `PtyResize` travel over `ctrl_rx` and startup ConPTY CPR replies travel over the
    // priority lane so neither can ever be starved by a saturated input queue.
    #[cfg(windows)]
    let pty_write_queue = PtyWriteQueue::new_with_startup_gate(
        PTY_WRITE_QUEUE_CAPACITY,
        CONPTY_STARTUP_WRITE_GATE_TIMEOUT,
    );
    #[cfg(not(windows))]
    let pty_write_queue = PtyWriteQueue::new(PTY_WRITE_QUEUE_CAPACITY);
    let pty_write_consumer = Arc::clone(&pty_write_queue);
    std::thread::spawn(move || {
        while let Some(bytes) = pty_write_consumer.recv_next_blocking() {
            let _ = writer.write_all(&bytes);
            let _ = writer.flush();
        }
    });

    #[cfg(windows)]
    let (drained_tx, drained_rx) = tokio::sync::oneshot::channel();
    #[cfg(windows)]
    let dsr_write_queue = Arc::clone(&pty_write_queue);
    let out_tx_pty = out_tx.clone();
    let scrollback_reader = Arc::clone(&scrollback);
    std::thread::spawn(move || {
        let publish = |chunk: &[u8]| {
            if chunk.is_empty() {
                return;
            }
            if let Ok(mut sb) = scrollback_reader.lock() {
                for &b in chunk {
                    if sb.len() >= PTY_SNAPSHOT_BYTES {
                        sb.pop_front();
                    }
                    sb.push_back(b);
                }
            }
            let _ = out_tx_pty.send(PtyBroadcastFrame::PtyOutput {
                data_b64: Arc::<str>::from(B64.encode(chunk)),
            });
        };
        #[cfg(windows)]
        let mut dsr_filter = InitialConPtyDsrFilter::new();
        let mut buf = [0u8; 4096];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let chunk = &buf[..n];
                    #[cfg(windows)]
                    {
                        let (filtered, send_cpr) = dsr_filter.feed(chunk);
                        if send_cpr {
                            let _ = dsr_write_queue.push_priority(CONPTY_CPR_RESPONSE.to_vec());
                        } else if dsr_filter.is_done() {
                            dsr_write_queue.release_startup_gate();
                        }
                        publish(&filtered);
                    }
                    #[cfg(not(windows))]
                    publish(chunk);
                }
            }
        }
        #[cfg(windows)]
        {
            dsr_write_queue.release_startup_gate();
            publish(&dsr_filter.finish());
            let _ = drained_tx.send(());
        }
        #[cfg(not(windows))]
        wait_for_exit();
    });
    // ConPTY may keep its output pipe open until ClosePseudoConsole. Waiting
    // for EOF before observing the child exit would deadlock shutdown.
    #[cfg(windows)]
    std::thread::spawn(wait_for_exit);

    let (kill_tx, mut kill_rx) = mpsc::channel::<()>(1);
    #[cfg(windows)]
    job.watch_process_count(kill_tx.clone());
    spawn_optional_parent_watchdog(&spec, kill_tx.clone());
    let master_ctrl = Arc::downgrade(&master);
    let router_write_queue = Arc::clone(&pty_write_queue);
    // Construct the close guard BEFORE spawning so even cancellation before the task's
    // first poll drops the guard and wakes/terminates the blocking PTY writer thread.
    let close_on_drop = CloseWriteQueueOnDrop(Arc::clone(&router_write_queue));
    let _router_guard = AbortOnDrop(tokio::spawn(async move {
        let _close_on_drop = close_on_drop;
        let mut pending_writes: VecDeque<Vec<u8>> = VecDeque::new();
        loop {
            tokio::select! {
                biased;
                Some(ctrl) = ctrl_rx.recv() => {
                    match ctrl {
                        PtyControlCmd::Resize { cols, rows } => {
                            if let Some(master) = master_ctrl.upgrade() && let Ok(m) = master.lock() {
                                let _ = m.resize(PtySize {
                                    rows,
                                    cols,
                                    pixel_width: 0,
                                    pixel_height: 0,
                                });
                            }
                        }
                        PtyControlCmd::Kill => {
                            let _ = kill_tx.send(()).await;
                            break;
                        }
                    }
                }
                () = router_write_queue.wait_normal_space(), if !pending_writes.is_empty() => {
                    while let Some(bytes) = pending_writes.pop_front() {
                        match router_write_queue.try_push_normal(bytes) {
                            Ok(()) => {}
                            Err(Some(b)) => {
                                pending_writes.push_front(b);
                                break;
                            }
                            Err(None) => return,
                        }
                    }
                }
                maybe_bytes = input_rx.recv(), if pending_writes.len() < PTY_MAX_PENDING_WRITES => {
                    let Some(bytes) = maybe_bytes else {
                        break;
                    };
                    if pending_writes.is_empty() {
                        match router_write_queue.try_push_normal(bytes) {
                            Ok(()) => {}
                            Err(Some(b)) => {
                                pending_writes.push_back(b);
                            }
                            Err(None) => break,
                        }
                    } else {
                        pending_writes.push_back(bytes);
                    }
                }
            }
        }
    }));

    // ClosePseudoConsole may block while output is pending. Keep the reader
    // running during close and bound the supervisor's final drain.
    #[cfg(windows)]
    let close_pty = async move {
        drop(_router_guard);
        std::thread::spawn(move || drop(master));
        let _ = tokio::time::timeout(Duration::from_millis(200), drained_rx).await;
    };

    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                if let Ok(stream) = accept_res {
                    let out_rx = out_tx.subscribe();
                    let snap_bytes: Vec<u8> = scrollback
                        .lock()
                        .map(|sb| sb.iter().copied().collect())
                        .unwrap_or_default();
                    let already_exited = pty_exited.lock().ok().and_then(|g| *g);
                    let initial = if snap_bytes.is_empty() {
                        Vec::new()
                    } else {
                        vec![ShimFrame::PtySnapshot { data_b64: B64.encode(&snap_bytes) }]
                    };
                    handle_pty_daemon_attach(
                        stream,
                        initial,
                        already_exited,
                        out_rx,
                        input_tx.clone(),
                        ctrl_tx.clone(),
                        Arc::clone(&scrollback),
                        Arc::clone(&exit_tracker),
                    );
                }
            }
            _ = kill_rx.recv() => {
                #[cfg(unix)]
                let extra_targets = if let Some(pid) = pty_child_pid {
                    collect_descendant_and_marked_pids_async(
                        vec![pid],
                        Some(pty_session_marker.clone()),
                    )
                    .await
                } else {
                    Vec::new()
                };
                #[cfg(unix)]
                if let Some(pid) = pty_child_pid {
                    // Brief graceful SIGTERM window (150ms) offloaded from Tokio workers before
                    // escalating to SIGKILL so shells/TUIs can flush state cleanly.
                    signal_group_and_targets_async(
                        pid,
                        extra_targets.clone(),
                        Some(pty_session_marker.clone()),
                        "-TERM",
                    )
                    .await;
                }
                #[cfg(windows)]
                drop(job);
                let reaped = if matches!(
                    tokio::time::timeout(Duration::from_millis(150), exit_rx.recv()).await,
                    Ok(Some(_))
                ) {
                    #[cfg(unix)]
                    if let Some(pid) = pty_child_pid {
                        signal_group_and_targets_async(
                            pid,
                            extra_targets,
                            Some(pty_session_marker.clone()),
                            "-KILL",
                        )
                        .await;
                    }
                    true
                } else {
                    let _ = child_killer.kill();
                    #[cfg(unix)]
                    if let Some(pid) = pty_child_pid {
                        signal_group_and_targets_async(
                            pid,
                            extra_targets,
                            Some(pty_session_marker.clone()),
                            "-KILL",
                        )
                        .await;
                    }
                    matches!(
                        tokio::time::timeout(Duration::from_secs(1), exit_rx.recv()).await,
                        Ok(Some(_))
                    )
                };
                #[cfg(windows)]
                close_pty.await;
                if reaped {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                if let Ok(mut exited) = pty_exited.lock() {
                    *exited = Some(None);
                }
                let _ = out_tx.send(PtyBroadcastFrame::Exited { code: None });
                exit_tracker.wait_all_flushed(Duration::from_millis(200)).await;
                break;
            }
            maybe_code = exit_rx.recv() => {
                #[cfg(windows)]
                {
                    drop(job);
                    close_pty.await;
                }
                if maybe_code.is_some() {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                let code = maybe_code.flatten();
                if let Ok(mut exited) = pty_exited.lock() {
                    *exited = Some(code);
                }
                let _ = out_tx.send(PtyBroadcastFrame::Exited { code });
                exit_tracker.wait_all_flushed(Duration::from_millis(200)).await;
                break;
            }
        }
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn handle_pty_daemon_attach(
    stream: ShimStream,
    initial_frames: Vec<ShimFrame>,
    already_exited: Option<Option<i32>>,
    mut out_rx: broadcast::Receiver<PtyBroadcastFrame>,
    input_tx: mpsc::Sender<Vec<u8>>,
    ctrl_tx: mpsc::Sender<PtyControlCmd>,
    pty_scrollback: Arc<Mutex<VecDeque<u8>>>,
    exit_tracker: Arc<ExitFlushTracker>,
) {
    let (read_half, mut write_half) = stream.into_split();
    let reader_handle = tokio::spawn(async move {
        let mut lines = BufReader::new(read_half).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(frame) = serde_json::from_str::<ShimFrame>(&line) else {
                continue;
            };
            match frame {
                ShimFrame::PtyInput { data_b64 } => {
                    if let Ok(bytes) = B64.decode(data_b64)
                        && input_tx.send(bytes).await.is_err()
                    {
                        break;
                    }
                }
                ShimFrame::PtyResize { cols, rows } => {
                    if ctrl_tx
                        .send(PtyControlCmd::Resize { cols, rows })
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                ShimFrame::Kill => {
                    let _ = ctrl_tx.send(PtyControlCmd::Kill).await;
                    break;
                }
                _ => {}
            }
        }
    });

    tokio::spawn(async move {
        let _writer_guard = exit_tracker.register_writer();
        let _reader_guard = AbortOnDrop(reader_handle);

        for frame in initial_frames {
            if !write_shim_frame(&mut write_half, &frame).await {
                return;
            }
        }
        if write_half.flush().await.is_err() {
            return;
        }
        if let Some(code) = already_exited {
            let _ = write_shim_frame(&mut write_half, &ShimFrame::Exited { code }).await;
            let _ = write_half.flush().await;
            return;
        }
        let mut write_buf: Vec<u8> = Vec::with_capacity(8 * 1024);
        loop {
            match out_rx.recv().await {
                Ok(PtyBroadcastFrame::Exited { code }) => {
                    let _ = write_shim_frame(&mut write_half, &ShimFrame::Exited { code }).await;
                    let _ = write_half.flush().await;
                    break;
                }
                Ok(frame) => {
                    write_buf.clear();
                    if !frame.write_json_line(&mut write_buf)
                        || write_half.write_all(&write_buf).await.is_err()
                    {
                        break;
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_skipped)) => {
                    let snap_bytes: Vec<u8> = pty_scrollback
                        .lock()
                        .map(|sb| sb.iter().copied().collect())
                        .unwrap_or_default();
                    if !snap_bytes.is_empty() {
                        let snap = ShimFrame::PtySnapshot {
                            data_b64: B64.encode(&snap_bytes),
                        };
                        if !write_shim_frame(&mut write_half, &snap).await {
                            break;
                        }
                    }
                }
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });
}
