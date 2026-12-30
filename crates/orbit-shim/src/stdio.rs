//! Stdio shim supervisor (`run_stdio_shim`), strictly serialized output sequencer
//! (`StdioOutputState`), unified idempotent `WriteStdin` handler, and cursor-aware daemon attach.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{broadcast, mpsc, oneshot};

use crate::frame::{
    LineBuffer, LineOverflowPolicy, ShimError, ShimFrame, ShimSpawnSpec, write_shim_frame,
};
use crate::ledger::{
    BeginWriteAction, ControlDiskLookup, ControlLedgerCleanupGuard, ControlResponseDiskLedger,
    DispatchedPromptRecord, DispatchedPromptSnapshot, ShimLedgerState, WriteAckOutcome,
    WriteAckReply, control_write_ledger_file_path, exit_ledger_file_path,
    parse_rpc_key_from_control_write_id, write_exit_ledger_atomic,
};
#[cfg(unix)]
use crate::process::signal_descendants_and_marked_async;
#[cfg(not(windows))]
use crate::process::terminate_child_process_group;
use crate::process::{
    AbortOnDrop, ExitFlushTracker, PreSpawnCleanupGuard, SHIM_SESSION_ENV_KEY, SocketCleanupGuard,
    generate_shim_session_marker, spawn_command_retrying_busy, spawn_optional_parent_watchdog,
    unlink_cleanup_paths, write_pid_file,
};
#[cfg(windows)]
use crate::process::{WIN_CREATE_NEW_PROCESS_GROUP, WIN_CREATE_NO_WINDOW};
use crate::transport::{ShimListener, ShimStream, prepare_socket_path};

/// Replay ring capacity preserved at 256 frames for compatibility with ring-eviction contracts and
/// tests (`R17-01`, `R40-03`).
pub(crate) const STDIO_RING_CAPACITY: usize = 256;

/// Soft byte ceiling for the stdio replay ring (`16 MiB`). Keeps up to `STDIO_RING_CAPACITY`
/// frames for ordinary lines while preventing bursts of multi-MiB lines (up to `MAX_LINE_BYTES`)
/// from permanently pinning hundreds of MiB inside idle `orbit-shim` processes. Always retains at
/// least the single latest frame so `[earliest_buffered_seq ..= latest_seq]` stays contiguous.
pub(crate) const STDIO_RING_MAX_BYTES: usize = 16 * 1024 * 1024;

/// Live broadcast channel capacity for attached daemon readers. Sized generously (`4096`) to
/// absorb multi-thousand-line bursts without lagging; if an attached client still lags beyond what
/// the ring can contiguously recover, the attach stream closes cleanly instead of forwarding a gap.
pub(crate) const STDIO_BROADCAST_CAPACITY: usize = 4096;

/// Compact internal broadcast/ring representation (avoids storing oversized `AttachAck` variants
/// in the 4096-slot broadcast buffer and shares immutable `Arc<str>` payloads across ring,
/// broadcast slots, and attached daemon writers without deep-cloning multi-MiB lines).
#[derive(Debug, Clone)]
pub(crate) enum StdioBroadcastFrame {
    StdoutLine { line: Arc<str>, seq: u64 },
    StderrLine { line: Arc<str>, seq: u64 },
    Exited { code: Option<i32> },
}

#[derive(serde::Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum BorrowedStdioWireFrame<'a> {
    StdoutLine {
        line: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        seq: Option<u64>,
    },
    StderrLine {
        line: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        seq: Option<u64>,
    },
    Exited {
        code: Option<i32>,
    },
}

impl StdioBroadcastFrame {
    pub(crate) fn seq(&self) -> Option<u64> {
        match self {
            StdioBroadcastFrame::StdoutLine { seq, .. }
            | StdioBroadcastFrame::StderrLine { seq, .. } => Some(*seq),
            StdioBroadcastFrame::Exited { .. } => None,
        }
    }

    pub(crate) fn byte_len(&self) -> usize {
        match self {
            StdioBroadcastFrame::StdoutLine { line, .. }
            | StdioBroadcastFrame::StderrLine { line, .. } => line.len(),
            StdioBroadcastFrame::Exited { .. } => 0,
        }
    }

    #[cfg(test)]
    pub(crate) fn to_shim_frame(&self) -> ShimFrame {
        match self {
            StdioBroadcastFrame::StdoutLine { line, seq } => ShimFrame::StdoutLine {
                line: line.to_string(),
                seq: Some(*seq),
            },
            StdioBroadcastFrame::StderrLine { line, seq } => ShimFrame::StderrLine {
                line: line.to_string(),
                seq: Some(*seq),
            },
            StdioBroadcastFrame::Exited { code } => ShimFrame::Exited { code: *code },
        }
    }

    /// Serialize directly into `buf` as a wire-identical `ShimFrame` JSON line without copying
    /// the inner `Arc<str>` into an intermediate owned `String`.
    pub(crate) fn write_json_line(&self, buf: &mut Vec<u8>) -> bool {
        let borrowed = match self {
            StdioBroadcastFrame::StdoutLine { line, seq } => BorrowedStdioWireFrame::StdoutLine {
                line: line.as_ref(),
                seq: Some(*seq),
            },
            StdioBroadcastFrame::StderrLine { line, seq } => BorrowedStdioWireFrame::StderrLine {
                line: line.as_ref(),
                seq: Some(*seq),
            },
            StdioBroadcastFrame::Exited { code } => BorrowedStdioWireFrame::Exited { code: *code },
        };
        if serde_json::to_writer(&mut *buf, &borrowed).is_ok() {
            buf.push(b'\n');
            true
        } else {
            false
        }
    }
}

pub(crate) struct AttachSnapshot {
    pub(crate) latest_seq: u64,
    pub(crate) earliest_buffered_seq: u64,
    pub(crate) initial_frames: Vec<StdioBroadcastFrame>,
    pub(crate) out_rx: broadcast::Receiver<StdioBroadcastFrame>,
    pub(crate) already_exited: Option<Option<i32>>,
}

#[cfg(test)]
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RingRecovery {
    /// Every frame strictly after `max_sent_seq` is still contiguous in the ring (or none were
    /// produced after `max_sent_seq`).
    Recovered {
        frames: Vec<ShimFrame>,
        exited: Option<Option<i32>>,
    },
    /// One or more frames `[max_sent_seq + 1 .. earliest_buffered_seq - 1]` were genuinely evicted
    /// from the replay ring; caller MUST close the attach stream so the daemon detects the gap via
    /// cursor-aware reattach instead of silently advancing past dropped frames.
    EvictedGap { earliest_buffered_seq: u64 },
}

pub(crate) enum RingRecoveryBroadcast {
    Recovered {
        frames: Vec<StdioBroadcastFrame>,
        exited: Option<Option<i32>>,
    },
    EvictedGap {
        earliest_buffered_seq: u64,
    },
}

/// Single serialized output sequencer owning `next_seq`, the bounded `STDIO_RING_CAPACITY` replay
/// ring, `broadcast::Sender`, and `exited` state under ONE mutex.
///
/// Serializing `(seq allocation, control-response capture, ring push, broadcast send)` guarantees
/// 100% strict monotonic `seq` ordering in BOTH the ring buffer and every broadcast receiver,
/// eliminating the P0 concurrent stdout/stderr reorder drop race.
pub(crate) struct StdioOutputState {
    next_seq: u64,
    ring: VecDeque<StdioBroadcastFrame>,
    ring_capacity: usize,
    ring_max_bytes: usize,
    ring_bytes: usize,
    out_tx: broadcast::Sender<StdioBroadcastFrame>,
    exited: Option<Option<i32>>,
}

impl StdioOutputState {
    pub(crate) fn new(ring_capacity: usize, broadcast_capacity: usize) -> Self {
        Self::new_with_max_bytes(ring_capacity, STDIO_RING_MAX_BYTES, broadcast_capacity)
    }

    pub(crate) fn new_with_max_bytes(
        ring_capacity: usize,
        ring_max_bytes: usize,
        broadcast_capacity: usize,
    ) -> Self {
        let cap = ring_capacity.max(1);
        let (out_tx, _) = broadcast::channel(broadcast_capacity.max(1));
        Self {
            next_seq: 1,
            ring: VecDeque::with_capacity(cap),
            ring_capacity: cap,
            ring_max_bytes: ring_max_bytes.max(1),
            ring_bytes: 0,
            out_tx,
            exited: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn ring_bytes(&self) -> usize {
        self.ring_bytes
    }

    #[cfg(test)]
    pub(crate) fn ring_len(&self) -> usize {
        self.ring.len()
    }

    pub(crate) fn latest_seq(&self) -> u64 {
        self.next_seq.saturating_sub(1)
    }

    pub(crate) fn publish_stdout(
        &mut self,
        line: String,
        control_resp_ledger: &Arc<Mutex<ControlResponseDiskLedger>>,
    ) -> u64 {
        let seq = self.next_seq;
        self.next_seq = self.next_seq.saturating_add(1);
        // R40-03: Persist matching control responses (`0600`) BEFORE pushing to the ring or
        // broadcasting so neither ring eviction nor immediate exit can lose a response.
        // Fast path: returns immediately without JSON parsing when `tracked_rpc_keys` is empty.
        if let Ok(mut resp_ledg) = control_resp_ledger.lock() {
            resp_ledg.maybe_capture_stdout_line(seq, &line);
        }
        let frame = StdioBroadcastFrame::StdoutLine {
            line: Arc::<str>::from(line),
            seq,
        };
        self.push_and_broadcast(frame);
        seq
    }

    pub(crate) fn publish_stderr(&mut self, line: String) -> u64 {
        let seq = self.next_seq;
        self.next_seq = self.next_seq.saturating_add(1);
        let frame = StdioBroadcastFrame::StderrLine {
            line: Arc::<str>::from(line),
            seq,
        };
        self.push_and_broadcast(frame);
        seq
    }

    pub(crate) fn publish_exited(&mut self, code: Option<i32>) {
        self.exited = Some(code);
        let _ = self.out_tx.send(StdioBroadcastFrame::Exited { code });
    }

    fn push_and_broadcast(&mut self, frame: StdioBroadcastFrame) {
        self.ring_bytes = self.ring_bytes.saturating_add(frame.byte_len());
        self.ring.push_back(frame.clone());
        while self.ring.len() > self.ring_capacity
            || (self.ring.len() > 1 && self.ring_bytes > self.ring_max_bytes)
        {
            if let Some(evicted) = self.ring.pop_front() {
                self.ring_bytes = self.ring_bytes.saturating_sub(evicted.byte_len());
            } else {
                break;
            }
        }
        let _ = self.out_tx.send(frame);
    }

    /// Atomically snapshot `ring` frames strictly newer than `after_seq` AND subscribe to `out_tx`
    /// under the same mutex so zero frames can slip between replay and live delivery.
    pub(crate) fn attach_snapshot(&self, after_seq: Option<u64>) -> AttachSnapshot {
        let latest_seq = self.latest_seq();
        let earliest_buffered_seq = self
            .ring
            .front()
            .and_then(StdioBroadcastFrame::seq)
            .unwrap_or(0);
        let initial_frames = self
            .ring
            .iter()
            .filter(|f| match after_seq {
                Some(cursor) => f.seq().is_none_or(|s| s > cursor),
                None => true,
            })
            .cloned()
            .collect();
        let out_rx = self.out_tx.subscribe();
        AttachSnapshot {
            latest_seq,
            earliest_buffered_seq,
            initial_frames,
            out_rx,
            already_exited: self.exited,
        }
    }

    /// Attempt lossless ring recovery after a broadcast receiver reports `RecvError::Lagged`
    /// (zero-copy internal representation used by the live attach writer loop).
    pub(crate) fn recover_after_broadcast(&self, max_sent_seq: u64) -> RingRecoveryBroadcast {
        let latest = self.latest_seq();
        if latest <= max_sent_seq {
            return RingRecoveryBroadcast::Recovered {
                frames: Vec::new(),
                exited: self.exited,
            };
        }
        let Some(earliest) = self.ring.front().and_then(StdioBroadcastFrame::seq) else {
            return RingRecoveryBroadcast::EvictedGap {
                earliest_buffered_seq: latest.saturating_add(1),
            };
        };
        if earliest > max_sent_seq.saturating_add(1) {
            return RingRecoveryBroadcast::EvictedGap {
                earliest_buffered_seq: earliest,
            };
        }
        let frames = self
            .ring
            .iter()
            .filter(|f| f.seq().is_none_or(|s| s > max_sent_seq))
            .cloned()
            .collect();
        RingRecoveryBroadcast::Recovered {
            frames,
            exited: self.exited,
        }
    }

    /// Attempt lossless ring recovery after a broadcast receiver reports `RecvError::Lagged`.
    #[cfg(test)]
    pub(crate) fn recover_after(&self, max_sent_seq: u64) -> RingRecovery {
        match self.recover_after_broadcast(max_sent_seq) {
            RingRecoveryBroadcast::Recovered { frames, exited } => RingRecovery::Recovered {
                frames: frames
                    .iter()
                    .map(StdioBroadcastFrame::to_shim_frame)
                    .collect(),
                exited,
            },
            RingRecoveryBroadcast::EvictedGap {
                earliest_buffered_seq,
            } => RingRecovery::EvictedGap {
                earliest_buffered_seq,
            },
        }
    }
}

enum StdioShimCommand {
    WriteStdin {
        line: String,
        idempotency_key: Option<String>,
        control_write_id: Option<String>,
        control_rpc_key: Option<String>,
        turn_id: Option<String>,
        reply_tx: Option<WriteAckReply>,
    },
    AckDispatched {
        message_ids: Vec<String>,
    },
    Kill,
    SyncDispatched(oneshot::Sender<DispatchedPromptSnapshot>),
    SyncQueryDispatched {
        message_ids: Vec<String>,
        reply_tx: oneshot::Sender<DispatchedPromptSnapshot>,
    },
}

fn normalize_non_empty(opt: Option<&str>) -> Option<String> {
    opt.map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// R25-03: Two-phase NDJSON write + stdout sync barrier:
/// 1. Write the payload body (`&bytes[..len - 1]`) WITHOUT the trailing `b'\n'` so a peer under
///    backpressure (e.g. 128 KiB / 512 KiB prompt) CANNOT parse or reply while blocked in step 1.
/// 2. Sync with `child_stdout` via `stdout_barrier` so every prior-turn stdout frame emitted while
///    step 1 was blocked is already counted in `after_seq`.
/// 3. Record `DispatchedPromptRecord { dispatched_after_seq: after_seq }`, then write the final
///    `b'\n'` byte + `flush()`.
/// 4. Sample `completed_after_seq` after `flush()` and return `(after_seq, completed_after_seq)`.
async fn write_ndjson_two_phase(
    child_stdin: &mut tokio::process::ChildStdin,
    line: &str,
    norm_key: Option<&str>,
    turn_id: Option<&str>,
    ledger_state: &Arc<Mutex<ShimLedgerState>>,
    output_state: &Arc<Mutex<StdioOutputState>>,
    stdout_barrier: &mpsc::Sender<oneshot::Sender<u64>>,
) -> Result<(u64, u64), String> {
    let bytes = line.as_bytes();
    let split_two_phase = bytes.len() >= 2 && bytes.last() == Some(&b'\n');
    if split_two_phase {
        child_stdin
            .write_all(&bytes[..bytes.len() - 1])
            .await
            .map_err(|err| format!("child stdin write failed: {err}"))?;
    }
    let after_seq = {
        let (btx, brx) = oneshot::channel();
        if stdout_barrier.send(btx).await.is_ok()
            && let Ok(Ok(synced)) = tokio::time::timeout(Duration::from_millis(50), brx).await
        {
            synced
        } else {
            output_state.lock().map(|o| o.latest_seq()).unwrap_or(0)
        }
    };
    let is_non_prompt_key = |k: &str| k.starts_with("perm:") || k.starts_with("ctrl:");
    if let Some(key) = norm_key
        && !is_non_prompt_key(key)
    {
        let norm_tid = normalize_non_empty(turn_id);
        if let Ok(mut state) = ledger_state.lock() {
            state.dispatched_log.record(DispatchedPromptRecord {
                message_id: key.to_string(),
                turn_id: norm_tid,
                dispatched_after_seq: after_seq,
            });
        }
    }
    let tail = if split_two_phase {
        b"\n".as_slice()
    } else {
        bytes
    };
    if let Err(err) = child_stdin.write_all(tail).await {
        if let Some(key) = norm_key
            && !is_non_prompt_key(key)
            && let Ok(mut state) = ledger_state.lock()
        {
            state.dispatched_log.remove_unconfirmed(key);
        }
        return Err(format!("child stdin write failed: {err}"));
    }
    if let Err(err) = child_stdin.flush().await {
        if let Some(key) = norm_key
            && !is_non_prompt_key(key)
            && let Ok(mut state) = ledger_state.lock()
        {
            state.dispatched_log.remove_unconfirmed(key);
        }
        return Err(format!("child stdin flush failed: {err}"));
    }
    let completed_after_seq = output_state.lock().map(|o| o.latest_seq()).unwrap_or(0);
    Ok((after_seq, completed_after_seq))
}

/// Unified stdin write executor handling both fire-and-forget `WriteStdin` and confirmed
/// `WriteStdinWithAck` through a single deduplicated code path.
#[allow(clippy::too_many_arguments)]
async fn handle_write_stdin_command(
    child_stdin: &mut tokio::process::ChildStdin,
    mut line: String,
    idempotency_key: Option<String>,
    control_write_id: Option<String>,
    control_rpc_key: Option<String>,
    turn_id: Option<String>,
    reply_tx: Option<WriteAckReply>,
    ledger_state: &Arc<Mutex<ShimLedgerState>>,
    control_resp_ledger: &Arc<Mutex<ControlResponseDiskLedger>>,
    output_state: &Arc<Mutex<StdioOutputState>>,
    stdout_barrier: &mpsc::Sender<oneshot::Sender<u64>>,
) {
    let norm_ctrl = normalize_non_empty(control_write_id.as_deref());
    let norm_key = norm_ctrl
        .clone()
        .or_else(|| normalize_non_empty(idempotency_key.as_deref()));
    let is_ctrl_key =
        norm_ctrl.is_some() || norm_key.as_deref().is_some_and(|k| k.starts_with("ctrl:"));
    let resolved_ctrl_rpc = normalize_non_empty(control_rpc_key.as_deref()).or_else(|| {
        norm_key
            .as_deref()
            .and_then(parse_rpc_key_from_control_write_id)
    });

    // Single atomic lock check for broken stdin + idempotency deduplication.
    let early_outcome: Option<WriteAckOutcome> = if let Ok(mut state) = ledger_state.lock() {
        if let Some(err_msg) = state.child_stdin_broken.clone() {
            if let Some(ref key) = norm_key {
                let ctrl_state = if is_ctrl_key {
                    state.control_ledger.lookup(key)
                } else {
                    ControlDiskLookup::NotFoundAuthoritative
                };
                let already = state.write_ledger.is_delivered(key)
                    || matches!(ctrl_state, ControlDiskLookup::Found);
                let indeterminate =
                    !already && matches!(ctrl_state, ControlDiskLookup::Indeterminate);
                if already {
                    state.write_ledger.finish_delivered(key, None, None);
                    Some(WriteAckOutcome::delivered(true))
                } else if indeterminate {
                    state.write_ledger.cancel_in_flight_indeterminate(
                        key,
                        "control write ledger unreadable/indeterminate; refusing status overwrite"
                            .to_string(),
                    );
                    Some(WriteAckOutcome::failed(
                        "control write ledger unreadable/indeterminate; refusing potential duplicate write",
                        false,
                    ))
                } else {
                    state.write_ledger.finish_failed(key, err_msg.clone(), true);
                    Some(WriteAckOutcome::failed(err_msg, true))
                }
            } else {
                Some(WriteAckOutcome::failed(err_msg, true))
            }
        } else if let Some(ref key) = norm_key {
            let mut skip_delivered = state.write_ledger.is_delivered(key);
            let mut skip_indeterminate = false;
            if !skip_delivered && is_ctrl_key {
                match state.control_ledger.lookup(key) {
                    ControlDiskLookup::Found => skip_delivered = true,
                    ControlDiskLookup::Indeterminate => skip_indeterminate = true,
                    ControlDiskLookup::NotFoundAuthoritative => {}
                }
            }
            if skip_delivered {
                state.write_ledger.finish_delivered(key, None, None);
                Some(WriteAckOutcome::delivered(true))
            } else if skip_indeterminate {
                let msg = "control write ledger unreadable/indeterminate; refusing potential duplicate write".to_string();
                state
                    .write_ledger
                    .cancel_in_flight_indeterminate(key, msg.clone());
                Some(WriteAckOutcome::failed(msg, false))
            } else if !key.starts_with("perm:")
                && !is_ctrl_key
                && state.dispatched_log.contains(key)
            {
                let prev_seq = state.dispatched_log.find_after_seq(key);
                state.write_ledger.finish_delivered(key, prev_seq, None);
                Some(WriteAckOutcome::delivered(true))
            } else {
                None
            }
        } else {
            None
        }
    } else {
        Some(WriteAckOutcome::failed("shim ledger lock poisoned", false))
    };

    if let Some(outcome) = early_outcome {
        if let Some(tx) = reply_tx {
            let _ = tx.send(outcome);
        }
        return;
    }

    if is_ctrl_key
        && let (Some(rk), Some(cwid)) = (resolved_ctrl_rpc.as_deref(), norm_key.as_deref())
        && let Ok(mut resp_ledg) = control_resp_ledger.lock()
    {
        resp_ledg.register_control_rpc(rk, cwid);
    }
    if !line.ends_with('\n') {
        line.push('\n');
    }

    match write_ndjson_two_phase(
        child_stdin,
        &line,
        norm_key.as_deref(),
        turn_id.as_deref(),
        ledger_state,
        output_state,
        stdout_barrier,
    )
    .await
    {
        Ok((after_seq, completed_after_seq)) => {
            if let Ok(mut state) = ledger_state.lock() {
                if is_ctrl_key && let Some(ref key) = norm_key {
                    state.control_ledger.record_delivered(key);
                }
                if let Some(ref key) = norm_key {
                    state.write_ledger.finish_delivered(
                        key,
                        Some(after_seq),
                        Some(completed_after_seq),
                    );
                }
            }
            if let Some(tx) = reply_tx {
                let _ = tx.send(WriteAckOutcome::delivered(false));
            }
        }
        Err(msg) => {
            if let Ok(mut state) = ledger_state.lock() {
                state.child_stdin_broken = Some(msg.clone());
                if let Some(ref key) = norm_key {
                    state.write_ledger.finish_failed(key, msg.clone(), true);
                }
            }
            if let Some(tx) = reply_tx {
                let _ = tx.send(WriteAckOutcome::failed(msg, true));
            }
        }
    }
}

pub(crate) async fn run_stdio_shim(
    socket_path: &Path,
    spec: ShimSpawnSpec,
) -> Result<(), ShimError> {
    let mut pre_spawn_cleanup = PreSpawnCleanupGuard::new(&spec.cleanup_paths);
    prepare_socket_path(socket_path)?;
    let listener = ShimListener::bind(socket_path).await?;
    let _socket_guard = SocketCleanupGuard::new(socket_path.to_path_buf());
    let session_marker = generate_shim_session_marker();
    let shim_instance_id = format!("shinst_{}", generate_shim_session_marker());
    let exit_ledger_path = socket_path
        .parent()
        .map(|p| exit_ledger_file_path(p, &shim_instance_id));
    let exit_ledger_path_str = exit_ledger_path
        .as_ref()
        .map(|p| p.to_string_lossy().to_string());
    let control_ledger_path = socket_path
        .parent()
        .map(|p| control_write_ledger_file_path(p, &shim_instance_id));
    let _control_ledger_guard = ControlLedgerCleanupGuard {
        path: control_ledger_path.clone(),
    };
    write_pid_file(
        socket_path,
        std::process::id(),
        None,
        None,
        Some(&session_marker),
    );

    let mut cmd = Command::new(&spec.program);
    crate::sandbox::scrub_session_env(&mut cmd);
    #[cfg(windows)]
    if crate::private::is_windows_powershell5_program(&spec.program) {
        cmd.env_remove("PSModulePath");
    }
    cmd.args(&spec.args)
        .current_dir(&spec.cwd)
        .envs(&spec.env)
        .env(SHIM_SESSION_ENV_KEY, &session_marker)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    #[cfg(unix)]
    {
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        cmd.creation_flags(WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW)
            .kill_on_drop(true);
    }

    #[cfg(windows)]
    let job = crate::process::SessionJob::new(&spec)?;
    let mut child = spawn_command_retrying_busy(&mut cmd).await?;
    #[cfg(windows)]
    if let Err(error) = job.assign(child.raw_handle())
        && child.try_wait()?.is_none()
    {
        let _ = child.kill().await;
        return Err(error.into());
    }
    pre_spawn_cleanup.disarm();
    let child_pid = child.id();
    #[cfg(unix)]
    let child_pgid = child_pid;
    #[cfg(not(unix))]
    let child_pgid = None;
    write_pid_file(
        socket_path,
        std::process::id(),
        child_pid,
        child_pgid,
        Some(&session_marker),
    );
    let mut child_stdin = child.stdin.take().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing child stdin")
    })?;
    let mut child_stdout = child.stdout.take().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing child stdout")
    })?;
    let mut child_stderr = child.stderr.take().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing child stderr")
    })?;

    let output_state = Arc::new(Mutex::new(StdioOutputState::new(
        STDIO_RING_CAPACITY,
        STDIO_BROADCAST_CAPACITY,
    )));
    let ledger_state = Arc::new(Mutex::new(ShimLedgerState::new(control_ledger_path)));
    let control_resp_ledger: Arc<Mutex<ControlResponseDiskLedger>> =
        Arc::new(Mutex::new(ControlResponseDiskLedger::new(
            shim_instance_id.clone(),
            socket_path.parent().map(Path::to_path_buf),
        )));
    let exit_tracker = ExitFlushTracker::new();
    let (in_tx, mut in_rx) = mpsc::channel::<StdioShimCommand>(256);

    let (stdout_barrier_tx, mut stdout_barrier_rx) = mpsc::channel::<oneshot::Sender<u64>>(32);
    let output_stdout = Arc::clone(&output_state);
    let control_resp_stdout = Arc::clone(&control_resp_ledger);
    let stdout_task = tokio::spawn(async move {
        // R25-03 / R40-03: Cancel-safe O(N) raw pipe reader + biased sync barrier so two-phase
        // NDJSON writes drain every already-readable prior-turn stdout line right before writing
        // the final `b'\n'` byte without cancelling partial line reads or sleeping, while every
        // stdout frame is strictly sequenced through `StdioOutputState`.
        let mut line_buf = LineBuffer::new(LineOverflowPolicy::SplitChunk);
        let mut tmp = [0u8; 8192];
        loop {
            line_buf.drain_lines(|raw| {
                let line = String::from_utf8_lossy(raw).into_owned();
                if let Ok(mut out) = output_stdout.lock() {
                    out.publish_stdout(line, &control_resp_stdout);
                }
                true
            });
            tokio::select! {
                biased;
                res = child_stdout.read(&mut tmp) => {
                    match res {
                        Ok(0) | Err(_) => {
                            line_buf.drain_eof_remainder(|raw| {
                                let line = String::from_utf8_lossy(raw).into_owned();
                                if let Ok(mut out) = output_stdout.lock() {
                                    out.publish_stdout(line, &control_resp_stdout);
                                }
                            });
                            break;
                        }
                        Ok(n) => {
                            line_buf.push_chunk(&tmp[..n]);
                        }
                    }
                }
                Some(reply_tx) = stdout_barrier_rx.recv() => {
                    let latest = output_stdout.lock().map(|o| o.latest_seq()).unwrap_or(0);
                    let _ = reply_tx.send(latest);
                }
            }
        }
    });

    let output_stderr = Arc::clone(&output_state);
    let stderr_task = tokio::spawn(async move {
        let mut line_buf = LineBuffer::new(LineOverflowPolicy::SplitChunk);
        let mut tmp = [0u8; 8192];
        loop {
            match child_stderr.read(&mut tmp).await {
                Ok(0) | Err(_) => {
                    line_buf.drain_eof_remainder(|raw| {
                        let line = String::from_utf8_lossy(raw).into_owned();
                        if let Ok(mut out) = output_stderr.lock() {
                            out.publish_stderr(line);
                        }
                    });
                    break;
                }
                Ok(n) => {
                    line_buf.push_chunk(&tmp[..n]);
                    line_buf.drain_lines(|raw| {
                        let line = String::from_utf8_lossy(raw).into_owned();
                        if let Ok(mut out) = output_stderr.lock() {
                            out.publish_stderr(line);
                        }
                        true
                    });
                }
            }
        }
    });

    let (kill_tx, mut kill_rx) = mpsc::channel::<()>(1);
    #[cfg(windows)]
    job.watch_process_count(kill_tx.clone());
    spawn_optional_parent_watchdog(&spec, kill_tx.clone());
    let ledger_in = Arc::clone(&ledger_state);
    let output_in = Arc::clone(&output_state);
    let control_resp_in = Arc::clone(&control_resp_ledger);
    let stdout_barrier_in = stdout_barrier_tx.clone();
    let _stdin_writer_guard = AbortOnDrop(tokio::spawn(async move {
        while let Some(cmd) = in_rx.recv().await {
            match cmd {
                StdioShimCommand::SyncDispatched(reply_tx) => {
                    let snapshot = ledger_in
                        .lock()
                        .map(|s| s.dispatched_log.snapshot())
                        .unwrap_or_default();
                    let _ = reply_tx.send(snapshot);
                }
                StdioShimCommand::SyncQueryDispatched {
                    message_ids,
                    reply_tx,
                } => {
                    let snapshot = ledger_in
                        .lock()
                        .map(|s| s.dispatched_log.query(&message_ids))
                        .unwrap_or_default();
                    let _ = reply_tx.send(snapshot);
                }
                StdioShimCommand::AckDispatched { message_ids } => {
                    if let Ok(mut s) = ledger_in.lock() {
                        s.dispatched_log.acknowledge(&message_ids);
                    }
                }
                StdioShimCommand::WriteStdin {
                    line,
                    idempotency_key,
                    control_write_id,
                    control_rpc_key,
                    turn_id,
                    reply_tx,
                } => {
                    handle_write_stdin_command(
                        &mut child_stdin,
                        line,
                        idempotency_key,
                        control_write_id,
                        control_rpc_key,
                        turn_id,
                        reply_tx,
                        &ledger_in,
                        &control_resp_in,
                        &output_in,
                        &stdout_barrier_in,
                    )
                    .await;
                }
                StdioShimCommand::Kill => {
                    if let Ok(mut s) = ledger_in.lock() {
                        s.write_ledger
                            .fail_all_in_flight("shim received kill before write completed");
                    }
                    let _ = kill_tx.send(()).await;
                    break;
                }
            }
        }
        if let Ok(mut s) = ledger_in.lock() {
            s.write_ledger
                .fail_all_in_flight("shim stdin writer closed");
        }
    }));

    let mut stdout_task = Some(stdout_task);
    let mut stderr_task = Some(stderr_task);
    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                if let Ok(stream) = accept_res {
                    handle_stdio_daemon_attach(
                        stream,
                        Arc::clone(&output_state),
                        Arc::clone(&ledger_state),
                        Arc::clone(&control_resp_ledger),
                        Arc::clone(&exit_tracker),
                        in_tx.clone(),
                        shim_instance_id.clone(),
                        exit_ledger_path_str.clone(),
                    );
                }
            }
            _ = kill_rx.recv() => {
                #[cfg(windows)]
                let (reaped, code) = {
                    drop(job);
                    match tokio::time::timeout(Duration::from_secs(1), child.wait()).await {
                        Ok(Ok(status)) => (true, status.code()),
                        _ => (false, None),
                    }
                };
                #[cfg(not(windows))]
                let (reaped, code) = terminate_child_process_group(&mut child, Some(&session_marker)).await;
                if reaped {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                if let Some(t) = stdout_task.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(50), t).await;
                }
                if let Some(t) = stderr_task.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(50), t).await;
                }
                if let Ok(mut out) = output_state.lock() {
                    out.publish_exited(code);
                }
                exit_tracker.wait_all_flushed(Duration::from_millis(200)).await;
                break;
            }
            wait_res = child.wait() => {
                #[cfg(windows)]
                drop(job);
                #[cfg(unix)]
                signal_descendants_and_marked_async(Vec::new(), Some(session_marker.clone()), "-TERM").await;
                let code = match wait_res {
                    Ok(status) => {
                        unlink_cleanup_paths(&spec.cleanup_paths);
                        status.code()
                    }
                    Err(_) => None,
                };
                // R27-03: Drain final stdout/stderr frames emitted right before child exit so they
                // are strictly sequenced and broadcast BEFORE `ShimFrame::Exited`, and persist an
                // authoritative `0600` exit-ledger snapshot ONLY if unacknowledged outbound writes
                // remain (so offline recovery after clean exit can settle with zero duplicate sends).
                if let Some(t) = stdout_task.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(200), t).await;
                }
                if let Some(t) = stderr_task.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(200), t).await;
                }
                let latest_seq = output_state.lock().map(|o| o.latest_seq()).unwrap_or(0);
                let exit_snap = ledger_state
                    .lock()
                    .ok()
                    .and_then(|s| s.build_exit_snapshot(&shim_instance_id, code, latest_seq));
                if let Some(snap) = exit_snap {
                    if let Some(ref p) = exit_ledger_path {
                        write_exit_ledger_atomic(p, &snap);
                    }
                    if let Some(orbit_home) = spec.env.get("ORBIT_HOME") {
                        let shims_dir = PathBuf::from(orbit_home).join("shims");
                        let home_path = exit_ledger_file_path(&shims_dir, &shim_instance_id);
                        if exit_ledger_path.as_ref() != Some(&home_path) {
                            write_exit_ledger_atomic(&home_path, &snap);
                        }
                    }
                }
                if let Ok(mut out) = output_state.lock() {
                    out.publish_exited(code);
                }
                exit_tracker.wait_all_flushed(Duration::from_millis(200)).await;
                break;
            }
        }
    }

    if let Some(t) = stdout_task.take() {
        t.abort();
    }
    if let Some(t) = stderr_task.take() {
        t.abort();
    }

    Ok(())
}

async fn forward_stdio_inbound_frame(
    frame: ShimFrame,
    in_tx: &mpsc::Sender<StdioShimCommand>,
    ctrl_tx: &mpsc::Sender<ShimFrame>,
    ledger_state: &Arc<Mutex<ShimLedgerState>>,
) -> bool {
    match frame {
        ShimFrame::WriteStdin {
            line,
            idempotency_key,
            turn_id,
            write_ack_id,
            decision_meta,
            control_write_id,
            control_rpc_key,
        } => {
            let norm_ctrl = normalize_non_empty(control_write_id.as_deref());
            let norm_ctrl_rpc = normalize_non_empty(control_rpc_key.as_deref());
            let norm_key = norm_ctrl
                .clone()
                .or_else(|| normalize_non_empty(idempotency_key.as_deref()));
            let is_ctrl_key =
                norm_ctrl.is_some() || norm_key.as_deref().is_some_and(|k| k.starts_with("ctrl:"));
            let norm_meta = normalize_non_empty(decision_meta.as_deref());

            if let Some(ack_id) = write_ack_id {
                let (reply_tx, reply_rx) = oneshot::channel::<WriteAckOutcome>();
                let ctrl_tx_ack = ctrl_tx.clone();
                tokio::spawn(async move {
                    let ack_frame = match reply_rx.await {
                        Ok(outcome) => ShimFrame::WriteStdinAck {
                            write_ack_id: ack_id,
                            ok: outcome.ok,
                            error: outcome.error,
                            already_delivered: outcome.already_delivered,
                            confirmed_failed: outcome.confirmed_failed,
                        },
                        Err(_) => ShimFrame::WriteStdinAck {
                            write_ack_id: ack_id,
                            ok: false,
                            error: Some("shim stdin writer dropped before confirming write".into()),
                            already_delivered: false,
                            confirmed_failed: false,
                        },
                    };
                    let _ = ctrl_tx_ack.send(ack_frame).await;
                });

                if let Some(key) = norm_key {
                    let start_new = if let Ok(mut state) = ledger_state.lock() {
                        if is_ctrl_key {
                            match state.control_ledger.lookup(&key) {
                                ControlDiskLookup::Found => {
                                    let _ = reply_tx.send(WriteAckOutcome::delivered(true));
                                    return true;
                                }
                                ControlDiskLookup::Indeterminate => {
                                    let _ = reply_tx.send(WriteAckOutcome::failed(
                                        "control write ledger unreadable/indeterminate; refusing potential duplicate write",
                                        false,
                                    ));
                                    return true;
                                }
                                ControlDiskLookup::NotFoundAuthoritative => {}
                            }
                        }
                        if let Some(err_msg) = state.child_stdin_broken.clone() {
                            let already = if state.write_ledger.is_delivered(&key) {
                                true
                            } else {
                                state
                                    .write_ledger
                                    .record_failed_without_start(&key, err_msg.clone());
                                false
                            };
                            let _ = reply_tx.send(if already {
                                WriteAckOutcome::delivered(true)
                            } else {
                                WriteAckOutcome::failed(err_msg, true)
                            });
                            return true;
                        }
                        matches!(
                            state
                                .write_ledger
                                .begin_or_attach(&key, norm_meta, Some(reply_tx)),
                            BeginWriteAction::StartNew
                        )
                    } else {
                        let _ = reply_tx
                            .send(WriteAckOutcome::failed("shim ledger lock poisoned", false));
                        return true;
                    };
                    if !start_new {
                        return true;
                    }
                    if in_tx
                        .send(StdioShimCommand::WriteStdin {
                            line,
                            idempotency_key: Some(key.clone()),
                            control_write_id: norm_ctrl,
                            control_rpc_key: norm_ctrl_rpc,
                            turn_id,
                            reply_tx: None,
                        })
                        .await
                        .is_err()
                    {
                        if let Ok(mut state) = ledger_state.lock() {
                            state.write_ledger.finish_failed(
                                &key,
                                "shim stdin writer closed".into(),
                                true,
                            );
                        }
                        return false;
                    }
                    return true;
                }

                let broken_opt = ledger_state
                    .lock()
                    .ok()
                    .and_then(|s| s.child_stdin_broken.clone());
                if let Some(err_msg) = broken_opt {
                    let _ = reply_tx.send(WriteAckOutcome::failed(err_msg, true));
                    return true;
                }
                if let Err(mpsc::error::SendError(StdioShimCommand::WriteStdin {
                    reply_tx: Some(tx),
                    ..
                })) = in_tx
                    .send(StdioShimCommand::WriteStdin {
                        line,
                        idempotency_key: None,
                        control_write_id: None,
                        control_rpc_key: None,
                        turn_id,
                        reply_tx: Some(reply_tx),
                    })
                    .await
                {
                    let _ = tx.send(WriteAckOutcome::failed("shim stdin writer closed", true));
                    return false;
                }
                true
            } else {
                // Unacked fire-and-forget `WriteStdin`.
                if let Ok(mut state) = ledger_state.lock() {
                    if state.child_stdin_broken.is_some() {
                        return true;
                    }
                    if let Some(ref key) = norm_key {
                        if is_ctrl_key
                            && !matches!(
                                state.control_ledger.lookup(key),
                                ControlDiskLookup::NotFoundAuthoritative
                            )
                        {
                            return true;
                        }
                        let action = state.write_ledger.begin_or_attach(key, norm_meta, None);
                        if !matches!(action, BeginWriteAction::StartNew) {
                            return true;
                        }
                    }
                }
                let key_for_fail = norm_key.clone();
                if in_tx
                    .send(StdioShimCommand::WriteStdin {
                        line,
                        idempotency_key: norm_key,
                        control_write_id: norm_ctrl,
                        control_rpc_key: norm_ctrl_rpc,
                        turn_id,
                        reply_tx: None,
                    })
                    .await
                    .is_err()
                {
                    if let Some(key) = key_for_fail
                        && let Ok(mut state) = ledger_state.lock()
                    {
                        state.write_ledger.finish_failed(
                            &key,
                            "shim stdin writer closed".into(),
                            true,
                        );
                    }
                    return false;
                }
                true
            }
        }
        ShimFrame::Kill => in_tx.send(StdioShimCommand::Kill).await.is_ok(),
        ShimFrame::AckDispatched { message_ids } => {
            if in_tx
                .try_send(StdioShimCommand::AckDispatched {
                    message_ids: message_ids.clone(),
                })
                .is_err()
                && let Ok(mut state) = ledger_state.lock()
            {
                state.dispatched_log.acknowledge(&message_ids);
            }
            true
        }
        _ => true,
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_stdio_daemon_attach(
    stream: ShimStream,
    output_state: Arc<Mutex<StdioOutputState>>,
    ledger_state: Arc<Mutex<ShimLedgerState>>,
    control_resp_ledger: Arc<Mutex<ControlResponseDiskLedger>>,
    exit_tracker: Arc<ExitFlushTracker>,
    in_tx: mpsc::Sender<StdioShimCommand>,
    shim_instance_id: String,
    exit_ledger_path: Option<String>,
) {
    tokio::spawn(async move {
        let (read_half, mut write_half) = stream.into_split();
        let mut lines = BufReader::new(read_half).lines();

        // Briefly inspect the first incoming frame to check for a cursor-aware `Attach` handshake
        // or a one-shot query/ack control frame.
        let mut send_ack = false;
        let mut after_seq: Option<u64> = None;
        let mut first_non_attach: Option<ShimFrame> = None;

        match tokio::time::timeout(Duration::from_millis(80), lines.next_line()).await {
            Ok(Ok(None)) => return,
            Ok(Ok(Some(raw))) => {
                if let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) {
                    match frame {
                        ShimFrame::Attach { after_seq: cursor } => {
                            send_ack = true;
                            after_seq = cursor;
                        }
                        ShimFrame::AckDispatched { message_ids } => {
                            if in_tx
                                .try_send(StdioShimCommand::AckDispatched {
                                    message_ids: message_ids.clone(),
                                })
                                .is_err()
                                && let Ok(mut state) = ledger_state.lock()
                            {
                                state.dispatched_log.acknowledge(&message_ids);
                            }
                            return;
                        }
                        ShimFrame::QueryDispatched { message_ids } => {
                            // R18-01 / R18-05: Unified 150ms deadline covering BOTH barrier
                            // enqueue AND reply so saturated 256-slot `in_tx` never hangs!
                            let sync_deadline =
                                tokio::time::Instant::now() + Duration::from_millis(150);
                            let (sync_tx, sync_rx) = oneshot::channel();
                            let query_ids = message_ids.clone();
                            let sync_res = tokio::time::timeout_at(sync_deadline, async {
                                in_tx
                                    .send(StdioShimCommand::SyncQueryDispatched {
                                        message_ids: query_ids,
                                        reply_tx: sync_tx,
                                    })
                                    .await
                                    .ok()?;
                                sync_rx.await.ok()
                            })
                            .await;
                            let (records, prompt_tracking, tracking_truncated, evicted_through_seq) =
                                match sync_res {
                                    Ok(Some(snap)) => (
                                        snap.records,
                                        true,
                                        snap.truncated,
                                        snap.evicted_through_seq,
                                    ),
                                    _ => {
                                        let snap = ledger_state
                                            .lock()
                                            .map(|s| s.dispatched_log.query(&message_ids))
                                            .unwrap_or_default();
                                        (
                                            snap.records,
                                            false,
                                            snap.truncated,
                                            snap.evicted_through_seq,
                                        )
                                    }
                                };
                            let reply = ShimFrame::QueryDispatchedAck {
                                dispatched_prompts: records,
                                prompt_tracking,
                                tracking_truncated,
                                evicted_through_seq,
                                shim_instance_id: Some(shim_instance_id.clone()),
                            };
                            if write_shim_frame(&mut write_half, &reply).await {
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::QueryWriteStatus {
                            idempotency_keys,
                            query_id,
                        } => {
                            let entries = ledger_state
                                .lock()
                                .map(|s| s.query_write_status(&idempotency_keys))
                                .unwrap_or_default();
                            let reply = ShimFrame::QueryWriteStatusAck {
                                entries,
                                supported: true,
                                query_id,
                                shim_instance_id: Some(shim_instance_id.clone()),
                            };
                            if write_shim_frame(&mut write_half, &reply).await {
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::QueryControlResponses { rpc_keys, query_id } => {
                            let (responses, ledger_error) = match control_resp_ledger.lock() {
                                Ok(rledg) => rledg.query(&rpc_keys),
                                Err(_) => (Vec::new(), true),
                            };
                            let reply = ShimFrame::QueryControlResponsesAck {
                                responses,
                                supported: true,
                                ledger_error,
                                query_id,
                                shim_instance_id: Some(shim_instance_id.clone()),
                            };
                            if write_shim_frame(&mut write_half, &reply).await {
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::AckControlResponses { rpc_keys, query_id } => {
                            let ledger_error = match control_resp_ledger.lock() {
                                Ok(mut rledg) => rledg.acknowledge(&rpc_keys),
                                Err(_) => true,
                            };
                            let reply = ShimFrame::AckControlResponsesAck {
                                acked_rpc_keys: rpc_keys,
                                ledger_error,
                                query_id,
                                shim_instance_id: Some(shim_instance_id.clone()),
                            };
                            if write_shim_frame(&mut write_half, &reply).await {
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        other => {
                            first_non_attach = Some(other);
                        }
                    }
                }
            }
            Ok(Err(_)) => return,
            Err(_) => {}
        }

        // Register this connection as an active attached writer so shim shutdown waits cleanly
        // until `ShimFrame::Exited` is flushed to this socket (bounded at 200ms).
        let _writer_guard = exit_tracker.register_writer();

        // R16-01 / R17-02 / R17-03 / R18-01: Synchronize with the serial `child_stdin` writer via
        // FIFO `SyncDispatched` under ONE unified 150ms deadline covering BOTH channel enqueue AND
        // barrier reply.
        let (dispatched_prompts, prompt_tracking, tracking_truncated, evicted_through_seq) =
            if send_ack {
                let sync_deadline = tokio::time::Instant::now() + Duration::from_millis(150);
                let (sync_tx, sync_rx) = oneshot::channel();
                let sync_res = tokio::time::timeout_at(sync_deadline, async {
                    in_tx
                        .send(StdioShimCommand::SyncDispatched(sync_tx))
                        .await
                        .ok()?;
                    sync_rx.await.ok()
                })
                .await;
                match sync_res {
                    Ok(Some(snap)) => {
                        (snap.records, true, snap.truncated, snap.evicted_through_seq)
                    }
                    _ => {
                        let snap = ledger_state
                            .lock()
                            .map(|s| s.dispatched_log.snapshot())
                            .unwrap_or_default();
                        (
                            snap.records,
                            false,
                            snap.truncated,
                            snap.evicted_through_seq,
                        )
                    }
                }
            } else {
                (Vec::new(), false, false, None)
            };

        let dispatched_control_ids: Vec<String> = if send_ack {
            ledger_state
                .lock()
                .map(|s| s.snapshot_dispatched_control_ids())
                .unwrap_or_default()
        } else {
            Vec::new()
        };

        let Ok(AttachSnapshot {
            latest_seq,
            earliest_buffered_seq,
            initial_frames,
            mut out_rx,
            already_exited,
        }) = output_state.lock().map(|o| o.attach_snapshot(after_seq))
        else {
            return;
        };

        let (conn_ctrl_tx, mut conn_ctrl_rx) = mpsc::channel::<ShimFrame>(64);

        // Spawn reader loop for remaining inbound frames from the daemon; aborted automatically
        // via `AbortOnDrop` whenever the writer loop exits so no socket reader task ever leaks.
        let in_tx_reader = in_tx.clone();
        let ledger_reader = Arc::clone(&ledger_state);
        let control_resp_reader = Arc::clone(&control_resp_ledger);
        let conn_ctrl_reader = conn_ctrl_tx.clone();
        let shim_instance_id_reader = shim_instance_id.clone();
        let _reader_guard = AbortOnDrop(tokio::spawn(async move {
            if let Some(frame) = first_non_attach
                && !forward_stdio_inbound_frame(
                    frame,
                    &in_tx_reader,
                    &conn_ctrl_reader,
                    &ledger_reader,
                )
                .await
            {
                return;
            }
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(frame) = serde_json::from_str::<ShimFrame>(&line) else {
                    continue;
                };
                match frame {
                    ShimFrame::Attach { .. } => continue,
                    ShimFrame::QueryWriteStatus {
                        idempotency_keys,
                        query_id,
                    } => {
                        let entries = ledger_reader
                            .lock()
                            .map(|s| s.query_write_status(&idempotency_keys))
                            .unwrap_or_default();
                        let _ = conn_ctrl_reader
                            .send(ShimFrame::QueryWriteStatusAck {
                                entries,
                                supported: true,
                                query_id,
                                shim_instance_id: Some(shim_instance_id_reader.clone()),
                            })
                            .await;
                    }
                    ShimFrame::QueryControlResponses { rpc_keys, query_id } => {
                        let (responses, ledger_error) = match control_resp_reader.lock() {
                            Ok(rledg) => rledg.query(&rpc_keys),
                            Err(_) => (Vec::new(), true),
                        };
                        let _ = conn_ctrl_reader
                            .send(ShimFrame::QueryControlResponsesAck {
                                responses,
                                supported: true,
                                ledger_error,
                                query_id,
                                shim_instance_id: Some(shim_instance_id_reader.clone()),
                            })
                            .await;
                    }
                    ShimFrame::AckControlResponses { rpc_keys, query_id } => {
                        let ledger_error = match control_resp_reader.lock() {
                            Ok(mut rledg) => rledg.acknowledge(&rpc_keys),
                            Err(_) => true,
                        };
                        let _ = conn_ctrl_reader
                            .send(ShimFrame::AckControlResponsesAck {
                                acked_rpc_keys: rpc_keys,
                                ledger_error,
                                query_id,
                                shim_instance_id: Some(shim_instance_id_reader.clone()),
                            })
                            .await;
                    }
                    other => {
                        if !forward_stdio_inbound_frame(
                            other,
                            &in_tx_reader,
                            &conn_ctrl_reader,
                            &ledger_reader,
                        )
                        .await
                        {
                            break;
                        }
                    }
                }
            }
        }));

        let mut max_sent_seq = after_seq.unwrap_or(0).min(latest_seq);
        let mut write_buf: Vec<u8> = Vec::with_capacity(16 * 1024);
        const WRITE_BATCH_LIMIT: usize = 64 * 1024;
        if send_ack {
            let ack_frame = ShimFrame::AttachAck {
                latest_seq,
                earliest_buffered_seq,
                dispatched_prompts,
                prompt_tracking,
                tracking_truncated,
                evicted_through_seq,
                write_stdin_ack_supported: true,
                write_idempotency_supported: true,
                shim_instance_id: Some(shim_instance_id.clone()),
                exit_ledger_path: exit_ledger_path.clone(),
                dispatched_control_ids,
                control_tracking: true,
            };
            if !write_shim_frame(&mut write_half, &ack_frame).await
                || write_half.flush().await.is_err()
            {
                return;
            }
        }
        write_buf.clear();
        for frame in initial_frames {
            if let Some(s) = frame.seq() {
                max_sent_seq = max_sent_seq.max(s);
            }
            let _ = frame.write_json_line(&mut write_buf);
        }
        if !write_buf.is_empty() && write_half.write_all(&write_buf).await.is_err() {
            return;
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
            tokio::select! {
                biased;
                Some(ctrl_frame) = conn_ctrl_rx.recv() => {
                    if !write_shim_frame(&mut write_half, &ctrl_frame).await
                        || write_half.flush().await.is_err()
                    {
                        break;
                    }
                }
                recv = out_rx.recv() => {
                    write_buf.clear();
                    let mut pending_exited: Option<Option<i32>> = None;
                    let mut lagged_skipped: Option<u64> = None;
                    let mut bcast_closed = false;

                    match recv {
                        Ok(StdioBroadcastFrame::Exited { code }) => {
                            pending_exited = Some(code);
                        }
                        Ok(bcast_frame) => {
                            if let Some(s) = bcast_frame.seq() {
                                if s > max_sent_seq {
                                    max_sent_seq = s;
                                    let _ = bcast_frame.write_json_line(&mut write_buf);
                                }
                            } else {
                                let _ = bcast_frame.write_json_line(&mut write_buf);
                            }
                            // Batch any already-buffered broadcast frames into one socket write
                            // (up to 64 KiB) while yielding immediately if a control ack is ready.
                            while write_buf.len() < WRITE_BATCH_LIMIT && conn_ctrl_rx.is_empty() {
                                match out_rx.try_recv() {
                                    Ok(StdioBroadcastFrame::Exited { code }) => {
                                        pending_exited = Some(code);
                                        break;
                                    }
                                    Ok(next_frame) => {
                                        if let Some(s) = next_frame.seq() {
                                            if s <= max_sent_seq {
                                                continue;
                                            }
                                            max_sent_seq = s;
                                        }
                                        let _ = next_frame.write_json_line(&mut write_buf);
                                    }
                                    Err(broadcast::error::TryRecvError::Empty) => break,
                                    Err(broadcast::error::TryRecvError::Lagged(skipped)) => {
                                        lagged_skipped = Some(skipped);
                                        break;
                                    }
                                    Err(broadcast::error::TryRecvError::Closed) => {
                                        bcast_closed = true;
                                        break;
                                    }
                                }
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            lagged_skipped = Some(skipped);
                        }
                        Err(broadcast::error::RecvError::Closed) => {
                            bcast_closed = true;
                        }
                    }

                    if !write_buf.is_empty() && write_half.write_all(&write_buf).await.is_err() {
                        break;
                    }

                    if let Some(skipped) = lagged_skipped {
                        let recovery = output_state
                            .lock()
                            .ok()
                            .map(|o| o.recover_after_broadcast(max_sent_seq));
                        match recovery {
                            Some(RingRecoveryBroadcast::Recovered { frames, exited }) => {
                                write_buf.clear();
                                for frame in frames {
                                    if let Some(s) = frame.seq() {
                                        if s <= max_sent_seq {
                                            continue;
                                        }
                                        max_sent_seq = s;
                                    }
                                    let _ = frame.write_json_line(&mut write_buf);
                                }
                                if !write_buf.is_empty()
                                    && write_half.write_all(&write_buf).await.is_err()
                                {
                                    break;
                                }
                                if write_half.flush().await.is_err() {
                                    break;
                                }
                                if let Some(code) = exited {
                                    pending_exited = Some(code);
                                }
                            }
                            Some(RingRecoveryBroadcast::EvictedGap { earliest_buffered_seq }) => {
                                eprintln!(
                                    "[orbit-shim] stdio daemon attach lagged by {skipped} frame(s) and missed seq {}..={} (earliest buffered={earliest_buffered_seq}); closing attach stream for clean gap detection",
                                    max_sent_seq.saturating_add(1),
                                    earliest_buffered_seq.saturating_sub(1),
                                );
                                break;
                            }
                            None => break,
                        }
                    }

                    if let Some(code) = pending_exited {
                        // Flush any already-queued control acks before the terminal Exited frame.
                        while let Ok(ctrl_frame) = conn_ctrl_rx.try_recv() {
                            if !write_shim_frame(&mut write_half, &ctrl_frame).await {
                                return;
                            }
                        }
                        let _ = write_shim_frame(&mut write_half, &ShimFrame::Exited { code }).await;
                        let _ = write_half.flush().await;
                        break;
                    }
                    if bcast_closed {
                        break;
                    }
                }
            }
        }
    });
}
