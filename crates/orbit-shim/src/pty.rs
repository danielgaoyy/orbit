//! Interactive PTY shim supervisor (`run_pty_shim`) with non-dropping bounded input backpressure,
//! non-starvable `Kill`/`PtyResize` control routing, graceful `SIGTERM` window with offloaded
//! `pitfall_07`-safe process-group cleanup, and leak-free daemon attach.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use portable_pty::{CommandBuilder, NativePtySystem, PtySize, PtySystem};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{broadcast, mpsc};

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
    let (out_tx, _) = broadcast::channel::<ShimFrame>(PTY_BROADCAST_CAPACITY);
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
    #[cfg(windows)]
    let (drained_tx, drained_rx) = tokio::sync::oneshot::channel();
    let out_tx_pty = out_tx.clone();
    let scrollback_reader = Arc::clone(&scrollback);
    std::thread::spawn(move || {
        let mut buf = [0u8; 4096];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let chunk = &buf[..n];
                    if let Ok(mut sb) = scrollback_reader.lock() {
                        for &b in chunk {
                            if sb.len() >= PTY_SNAPSHOT_BYTES {
                                sb.pop_front();
                            }
                            sb.push_back(b);
                        }
                    }
                    let _ = out_tx_pty.send(ShimFrame::PtyOutput {
                        data_b64: B64.encode(chunk),
                    });
                }
            }
        }
        #[cfg(windows)]
        let _ = drained_tx.send(());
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
    // Decouple blocking PTY master writes onto an OS thread with generous bounded queuing so
    // large pastes apply clean async backpressure without silently dropping bytes, while `Kill`
    // and `PtyResize` travel over `ctrl_rx` and can NEVER be starved by a stalled PTY master.
    let (pty_write_tx, mut pty_write_rx) = mpsc::channel::<Vec<u8>>(PTY_WRITE_QUEUE_CAPACITY);
    std::thread::spawn(move || {
        while let Some(bytes) = pty_write_rx.blocking_recv() {
            let _ = writer.write_all(&bytes);
            let _ = writer.flush();
        }
    });
    let master_ctrl = Arc::downgrade(&master);
    let _router_guard = AbortOnDrop(tokio::spawn(async move {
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
                Ok(permit) = pty_write_tx.reserve(), if !pending_writes.is_empty() => {
                    if let Some(bytes) = pending_writes.pop_front() {
                        permit.send(bytes);
                    }
                }
                maybe_bytes = input_rx.recv(), if pending_writes.len() < PTY_MAX_PENDING_WRITES => {
                    let Some(bytes) = maybe_bytes else {
                        break;
                    };
                    if pending_writes.is_empty() {
                        match pty_write_tx.try_send(bytes) {
                            Ok(()) => {}
                            Err(mpsc::error::TrySendError::Full(b)) => {
                                pending_writes.push_back(b);
                            }
                            Err(mpsc::error::TrySendError::Closed(_)) => break,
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
                let _ = out_tx.send(ShimFrame::Exited { code: None });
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
                let _ = out_tx.send(ShimFrame::Exited { code });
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
    mut out_rx: broadcast::Receiver<ShimFrame>,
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
        loop {
            match out_rx.recv().await {
                Ok(ShimFrame::Exited { code }) => {
                    let _ = write_shim_frame(&mut write_half, &ShimFrame::Exited { code }).await;
                    let _ = write_half.flush().await;
                    break;
                }
                Ok(frame) => {
                    if !write_shim_frame(&mut write_half, &frame).await {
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
