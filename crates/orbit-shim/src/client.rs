//! Client handle (`ShimClient`), cancel-safe O(N) reader pump, reconnect/probe/kill helpers,
//! stale socket cleanup, and detached shim launcher (`spawn_detached_shim`).

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{mpsc, oneshot};

use crate::frame::{
    LineBuffer, LineOverflowPolicy, MAX_SHIM_SPEC_BYTES, ShimError, ShimFrame, ShimMode,
    ShimReattachOutcome, ShimSpawnSpec, validate_spawn_spec,
};
use crate::ledger::{
    DispatchedPromptRecord, PendingControlResponseAckMap, PendingControlResponseQueryMap,
    PendingWriteAckMap, PendingWriteStatusQueryMap, ShimControlResponseQueryResult,
    ShimDispatchedQueryState, ShimReattachState, ShimWriteStatus, ShimWriteStatusEntry,
    ShimWriteStatusQueryResult, WriteAckOutcome, parse_rpc_key_from_control_write_id,
};
use crate::process::{
    SpawnedChildGuard, build_detached_shim_command, is_orbit_shim_process, is_pid_alive,
    pid_file_path, read_pid_file, reap_recorded_shim_pid, reap_recorded_shim_pid_sync,
    spawn_command_retrying_busy,
};
use crate::stdio::STDIO_RING_CAPACITY;
use crate::transport::{ShimStream, ShimWriteHalf, connect_shim_stream, ensure_shim_parent_dir};
#[cfg(not(unix))]
use crate::transport::{encode_shim_auth_line, read_tcp_endpoint};
#[cfg(unix)]
use crate::transport::{reject_if_symlink, validate_unix_socket_path_len};

/// Client handle held by `orbit daemon` to interact with a running `orbit shim` over UDS.
/// Dropping `ShimClient` only disconnects the UDS socket — the supervised child keeps running!
pub struct ShimClient {
    tx: mpsc::Sender<(ShimFrame, Option<oneshot::Sender<bool>>)>,
    pub rx: mpsc::Receiver<ShimFrame>,
    attach_ack_received: bool,
    attach_ack_seq: Option<u64>,
    earliest_buffered_seq: u64,
    dispatched_prompts: Vec<DispatchedPromptRecord>,
    prompt_tracking: bool,
    tracking_truncated: bool,
    evicted_through_seq: Option<u64>,
    write_stdin_ack_supported: bool,
    write_idempotency_supported: bool,
    shim_instance_id: Option<String>,
    exit_ledger_path: Option<String>,
    dispatched_control_ids: Vec<String>,
    control_tracking: bool,
    pending_write_acks: PendingWriteAckMap,
    write_ack_seq: Arc<AtomicU64>,
    pending_write_status_queries: PendingWriteStatusQueryMap,
    write_status_seq: Arc<AtomicU64>,
    pending_control_response_queries: PendingControlResponseQueryMap,
    control_resp_seq: Arc<AtomicU64>,
    pending_control_response_acks: PendingControlResponseAckMap,
    control_ack_seq: Arc<AtomicU64>,
    control_waiter_notify: Arc<tokio::sync::Notify>,
}

fn spawn_client_writer_task(
    mut write_half: ShimWriteHalf,
    mut in_rx: mpsc::Receiver<(ShimFrame, Option<oneshot::Sender<bool>>)>,
) {
    tokio::spawn(async move {
        while let Some((frame, ack)) = in_rx.recv().await {
            let is_kill = matches!(frame, ShimFrame::Kill);
            let Ok(mut line) = serde_json::to_string(&frame) else {
                if let Some(tx) = ack {
                    let _ = tx.send(false);
                }
                continue;
            };
            line.push('\n');
            if write_half.write_all(line.as_bytes()).await.is_err() {
                if let Some(tx) = ack {
                    let _ = tx.send(false);
                }
                break;
            }
            if (is_kill || ack.is_some()) && write_half.flush().await.is_err() {
                if let Some(tx) = ack {
                    let _ = tx.send(false);
                }
                break;
            }
            if let Some(tx) = ack {
                let _ = tx.send(true);
            }
        }
    });
}

/// Shared cancel-safe O(N) UDS frame reader for [`ShimClient`] (`connect_with_cursor` and
/// `from_stream`). Keeps reading control acknowledgments (`QueryWriteStatusAck` / `WriteStdinAck`
/// / `QueryControlResponsesAck` / `AckControlResponsesAck`) even when the 512-slot `out_tx` data
/// channel is temporarily full during large multi-hundred frame bursts (R26-03 / R40-03 / R41-04),
/// preventing head-of-line deadlocks on in-band ledger queries!
#[allow(clippy::too_many_arguments)]
async fn pump_shim_reader_loop<R: tokio::io::AsyncRead + Unpin>(
    mut read_half: R,
    initial_bytes: Vec<u8>,
    preloaded: Vec<ShimFrame>,
    out_tx: mpsc::Sender<ShimFrame>,
    pending_write_acks: PendingWriteAckMap,
    pending_write_status: PendingWriteStatusQueryMap,
    pending_control_responses: PendingControlResponseQueryMap,
    pending_control_acks: PendingControlResponseAckMap,
    control_waiter_notify: Arc<tokio::sync::Notify>,
) {
    const CONTROL_BYPASS_BURST_CAP: usize = 4096;
    let mut pending_out: VecDeque<ShimFrame> = VecDeque::new();
    let has_control_waiters = || -> bool {
        pending_write_acks
            .lock()
            .map(|g| !g.is_empty())
            .unwrap_or(false)
            || pending_write_status
                .lock()
                .map(|g| !g.is_empty())
                .unwrap_or(false)
            || pending_control_responses
                .lock()
                .map(|g| !g.is_empty())
                .unwrap_or(false)
            || pending_control_acks
                .lock()
                .map(|g| !g.is_empty())
                .unwrap_or(false)
    };
    let handle_frame = |frame: ShimFrame, pending_out: &mut VecDeque<ShimFrame>| -> bool {
        if matches!(frame, ShimFrame::AttachAck { .. }) {
            return true;
        }
        if let ShimFrame::QueryWriteStatusAck {
            entries,
            supported,
            query_id,
            shim_instance_id,
        } = frame
        {
            if let Ok(mut g) = pending_write_status.lock() {
                let waiter = if let Some(qid) = query_id.as_deref() {
                    g.remove(qid)
                } else {
                    let k = g.keys().next().cloned();
                    k.and_then(|k| g.remove(&k))
                };
                if let Some(tx) = waiter {
                    let _ = tx.send(ShimWriteStatusQueryResult {
                        entries,
                        supported,
                        shim_instance_id,
                    });
                }
            }
            return true;
        }
        if let ShimFrame::QueryControlResponsesAck {
            responses,
            supported,
            ledger_error,
            query_id,
            shim_instance_id,
        } = frame
        {
            if let Ok(mut g) = pending_control_responses.lock() {
                let waiter = if let Some(qid) = query_id.as_deref() {
                    g.remove(qid)
                } else {
                    let k = g.keys().next().cloned();
                    k.and_then(|k| g.remove(&k))
                };
                if let Some(tx) = waiter {
                    let _ = tx.send(ShimControlResponseQueryResult {
                        responses,
                        supported,
                        ledger_error,
                        shim_instance_id,
                    });
                }
            }
            return true;
        }
        if let ShimFrame::AckControlResponsesAck {
            ledger_error,
            query_id,
            ..
        } = frame
        {
            if let Ok(mut g) = pending_control_acks.lock() {
                let waiter = if let Some(qid) = query_id.as_deref() {
                    g.remove(qid)
                } else {
                    let k = g.keys().next().cloned();
                    k.and_then(|k| g.remove(&k))
                };
                if let Some(tx) = waiter {
                    let _ = tx.send(!ledger_error);
                }
            }
            return true;
        }
        if let ShimFrame::WriteStdinAck {
            write_ack_id,
            ok,
            error,
            already_delivered,
            confirmed_failed,
        } = frame
        {
            if let Some(tx) = pending_write_acks
                .lock()
                .ok()
                .and_then(|mut g| g.remove(&write_ack_id))
            {
                let _ = tx.send(WriteAckOutcome {
                    ok,
                    already_delivered,
                    confirmed_failed,
                    error: if ok {
                        None
                    } else {
                        Some(error.unwrap_or_else(|| "child stdin write failed".into()))
                    },
                });
            }
            return true;
        }
        if pending_out.is_empty() {
            match out_tx.try_send(frame) {
                Ok(()) => true,
                Err(mpsc::error::TrySendError::Full(f)) => {
                    pending_out.push_back(f);
                    true
                }
                Err(mpsc::error::TrySendError::Closed(_)) => false,
            }
        } else {
            pending_out.push_back(frame);
            true
        }
    };

    for frame in preloaded {
        if !handle_frame(frame, &mut pending_out) {
            return;
        }
    }

    let mut line_buf =
        LineBuffer::with_initial(initial_bytes, LineOverflowPolicy::DiscardUntilNewline);
    let mut tmp = [0u8; 8192];
    let mut eof = false;
    loop {
        let keep_running = line_buf.drain_lines(|raw| {
            if let Ok(line) = std::str::from_utf8(raw)
                && let Ok(frame) = serde_json::from_str::<ShimFrame>(line)
            {
                return handle_frame(frame, &mut pending_out);
            }
            true
        });
        if !keep_running {
            eof = true;
            pending_out.clear();
        }
        if eof && pending_out.is_empty() {
            break;
        }
        let can_read = !eof
            && (pending_out.is_empty()
                || (has_control_waiters() && pending_out.len() < CONTROL_BYPASS_BURST_CAP));
        let wait_notify = !eof && !pending_out.is_empty() && !can_read;
        tokio::select! {
            permit = out_tx.reserve(), if !pending_out.is_empty() => {
                match permit {
                    Ok(p) => {
                        if let Some(frame) = pending_out.pop_front() {
                            p.send(frame);
                        }
                    }
                    Err(_) => break,
                }
            }
            res = read_half.read(&mut tmp), if can_read => {
                match res {
                    Ok(0) | Err(_) => {
                        eof = true;
                    }
                    Ok(n) => {
                        line_buf.push_chunk(&tmp[..n]);
                    }
                }
            }
            _ = control_waiter_notify.notified(), if wait_notify => {}
        }
    }

    if let Ok(mut g) = pending_write_acks.lock() {
        for (_, tx) in g.drain() {
            let _ = tx.send(WriteAckOutcome::failed(
                "shim connection closed before write confirmation",
                false,
            ));
        }
    }
    if let Ok(mut g) = pending_write_status.lock() {
        g.clear();
    }
    if let Ok(mut g) = pending_control_responses.lock() {
        g.clear();
    }
    if let Ok(mut g) = pending_control_acks.lock() {
        g.clear();
    }
}

impl ShimClient {
    pub async fn connect(socket_path: &Path) -> Result<Self, ShimError> {
        let stream = connect_shim_stream(socket_path).await?;
        Ok(Self::from_stream(stream, Vec::new()))
    }

    /// Queries a surviving stdio shim's cursor sequence, replay ring bounds, and already-dispatched
    /// prompt records WITHOUT replaying historical stdout/stderr frames (`after_seq = Some(u64::MAX)`)
    /// (R16-01 / R17-01 / R17-02 / R17-03 / R22-05).
    pub async fn query_reattach_state(socket_path: &Path) -> Result<ShimReattachState, ShimError> {
        let client = Self::connect_with_cursor(socket_path, Some(u64::MAX), false).await?;
        Ok(ShimReattachState {
            latest_seq: client.attach_ack_seq,
            earliest_buffered_seq: client.earliest_buffered_seq,
            dispatched_prompts: client.dispatched_prompts,
            prompt_tracking: client.prompt_tracking,
            tracking_truncated: client.tracking_truncated,
            evicted_through_seq: client.evicted_through_seq,
            write_stdin_ack_supported: client.write_stdin_ack_supported,
            write_idempotency_supported: client.write_idempotency_supported,
            shim_instance_id: client.shim_instance_id,
            exit_ledger_path: client.exit_ledger_path,
            dispatched_control_ids: client.dispatched_control_ids,
            control_tracking: client.control_tracking,
        })
    }

    /// Non-blocking query of per-key write ledger entries (`InFlight` / `Delivered` / `Failed` /
    /// `Unknown`) against a surviving stdio shim (R22-03 / R22-04). Returns `supported: false`
    /// cleanly when talking to a pre-R22 baseline shim that does not implement `QueryWriteStatus`.
    pub async fn query_write_status(
        socket_path: &Path,
        idempotency_keys: &[String],
    ) -> Result<ShimWriteStatusQueryResult, ShimError> {
        let cleaned: Vec<String> = idempotency_keys
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if cleaned.is_empty() {
            return Ok(ShimWriteStatusQueryResult {
                entries: Vec::new(),
                supported: true,
                shim_instance_id: None,
            });
        }
        let stream = connect_shim_stream(socket_path).await?;
        let (read_half, mut write_half) = stream.into_split();
        let mut line = serde_json::to_string(&ShimFrame::QueryWriteStatus {
            idempotency_keys: cleaned,
            query_id: None,
        })?;
        line.push('\n');
        write_half.write_all(line.as_bytes()).await?;
        let _ = write_half.flush().await;

        let mut lines = BufReader::new(read_half).lines();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            match tokio::time::timeout(remaining, lines.next_line()).await {
                Ok(Ok(Some(raw))) => {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        ShimFrame::QueryWriteStatusAck {
                            entries,
                            supported,
                            shim_instance_id,
                            ..
                        } => {
                            return Ok(ShimWriteStatusQueryResult {
                                entries,
                                supported,
                                shim_instance_id,
                            });
                        }
                        // Pre-R22 shim fell back to ring dump or unknown frame: non-authoritative.
                        _ => break,
                    }
                }
                _ => break,
            }
        }
        Ok(ShimWriteStatusQueryResult::default())
    }

    /// Non-blocking in-band query of per-key write ledger entries over the ALREADY-ATTACHED live
    /// UDS connection (R25-01). Succeeds even when the socket path on disk is temporarily renamed
    /// or removed as long as the attached data connection stays alive.
    pub async fn query_write_status_in_band(
        &self,
        idempotency_keys: &[String],
        timeout: Duration,
    ) -> Result<ShimWriteStatusQueryResult, ShimError> {
        let cleaned: Vec<String> = idempotency_keys
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if cleaned.is_empty() {
            return Ok(ShimWriteStatusQueryResult {
                entries: Vec::new(),
                supported: self.write_idempotency_supported,
                shim_instance_id: self.shim_instance_id.clone(),
            });
        }
        if !self.write_idempotency_supported {
            return Ok(ShimWriteStatusQueryResult::default());
        }
        let qid = format!(
            "wqs_{}",
            self.write_status_seq.fetch_add(1, Ordering::Relaxed)
        );
        let (tx, rx) = oneshot::channel();
        if let Ok(mut g) = self.pending_write_status_queries.lock() {
            g.insert(qid.clone(), tx);
        }
        self.control_waiter_notify.notify_one();
        let (send_ack_tx, send_ack_rx) = oneshot::channel();
        let frame = ShimFrame::QueryWriteStatus {
            idempotency_keys: cleaned,
            query_id: Some(qid.clone()),
        };
        if self.tx.send((frame, Some(send_ack_tx))).await.is_err() {
            if let Ok(mut g) = self.pending_write_status_queries.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        if !matches!(
            tokio::time::timeout(timeout, send_ack_rx).await,
            Ok(Ok(true))
        ) {
            if let Ok(mut g) = self.pending_write_status_queries.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => Ok(res),
            _ => {
                if let Ok(mut g) = self.pending_write_status_queries.lock() {
                    g.remove(&qid);
                }
                Ok(ShimWriteStatusQueryResult::default())
            }
        }
    }

    /// Non-blocking in-band query of persisted peer runtime-control responses over the live UDS
    /// connection (`R40-03`). Recovers confirmed control replies even after they have been evicted
    /// from the 256-frame stdout/stderr replay ring by noisy stderr output.
    pub async fn query_control_responses_in_band(
        &self,
        rpc_keys: &[String],
        timeout: Duration,
    ) -> Result<ShimControlResponseQueryResult, ShimError> {
        let cleaned: Vec<String> = rpc_keys
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if !self.control_tracking {
            return Ok(ShimControlResponseQueryResult::default());
        }
        let qid = format!(
            "qcr_{}",
            self.control_resp_seq.fetch_add(1, Ordering::Relaxed)
        );
        let (tx, rx) = oneshot::channel();
        if let Ok(mut g) = self.pending_control_response_queries.lock() {
            g.insert(qid.clone(), tx);
        }
        self.control_waiter_notify.notify_one();
        let (send_ack_tx, send_ack_rx) = oneshot::channel();
        let frame = ShimFrame::QueryControlResponses {
            rpc_keys: cleaned,
            query_id: Some(qid.clone()),
        };
        if self.tx.send((frame, Some(send_ack_tx))).await.is_err() {
            if let Ok(mut g) = self.pending_control_response_queries.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        if !matches!(
            tokio::time::timeout(timeout, send_ack_rx).await,
            Ok(Ok(true))
        ) {
            if let Ok(mut g) = self.pending_control_response_queries.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => Ok(res),
            _ => {
                if let Ok(mut g) = self.pending_control_response_queries.lock() {
                    g.remove(&qid);
                }
                Ok(ShimControlResponseQueryResult::default())
            }
        }
    }

    /// Acknowledges that `orbit-daemon` has durably committed the control responses for `rpc_keys`
    /// into SQLite and awaits explicit `AckControlResponsesAck` confirmation from the live
    /// `orbit-shim` that its `0600` control-response ledger has been pruned/reclaimed (`R40-03` /
    /// `R41-04`). Returns `Ok(true)` ONLY when the shim confirmed reclamation with `ledger_error ==
    /// false`; returns `Ok(false)` on timeout or ledger I/O error so callers keep pending-reclaim
    /// markers durable for retry/reattach.
    pub async fn ack_control_responses_confirmed(
        &self,
        rpc_keys: &[String],
        timeout: Duration,
    ) -> Result<bool, ShimError> {
        let cleaned: Vec<String> = rpc_keys
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if cleaned.is_empty() || !self.control_tracking {
            return Ok(true);
        }
        let qid = format!(
            "acr_{}",
            self.control_ack_seq.fetch_add(1, Ordering::Relaxed)
        );
        let (tx, rx) = oneshot::channel();
        if let Ok(mut g) = self.pending_control_response_acks.lock() {
            g.insert(qid.clone(), tx);
        }
        self.control_waiter_notify.notify_one();
        let (send_ack_tx, send_ack_rx) = oneshot::channel();
        let frame = ShimFrame::AckControlResponses {
            rpc_keys: cleaned,
            query_id: Some(qid.clone()),
        };
        if self.tx.send((frame, Some(send_ack_tx))).await.is_err() {
            if let Ok(mut g) = self.pending_control_response_acks.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        if !matches!(
            tokio::time::timeout(timeout, send_ack_rx).await,
            Ok(Ok(true))
        ) {
            if let Ok(mut g) = self.pending_control_response_acks.lock() {
                g.remove(&qid);
            }
            return Err(ShimError::ChannelClosed);
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(reclaimed_ok)) => Ok(reclaimed_ok),
            _ => {
                if let Ok(mut g) = self.pending_control_response_acks.lock() {
                    g.remove(&qid);
                }
                Ok(false)
            }
        }
    }

    /// Convenience wrapper around [`Self::ack_control_responses_confirmed`] with a 1-second timeout.
    pub async fn ack_control_responses(&self, rpc_keys: &[String]) -> Result<(), ShimError> {
        let _ = self
            .ack_control_responses_confirmed(rpc_keys, Duration::from_secs(1))
            .await?;
        Ok(())
    }

    /// Queries a surviving stdio shim for exact delivery records matching `message_ids` (covering
    /// unacknowledged records retained separately beyond the 4,096 `AttachAck` snapshot window),
    /// synchronized with the serial `child_stdin` writer under the unified server handshake budget
    /// (R18-01 / R18-05).
    pub async fn query_dispatched_prompts(
        socket_path: &Path,
        message_ids: &[String],
    ) -> Result<ShimDispatchedQueryState, ShimError> {
        let cleaned: Vec<String> = message_ids
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if cleaned.is_empty() {
            return Ok(ShimDispatchedQueryState {
                dispatched_prompts: Vec::new(),
                prompt_tracking: true,
                tracking_truncated: false,
                evicted_through_seq: None,
                shim_instance_id: None,
            });
        }
        let stream = connect_shim_stream(socket_path).await?;
        let (read_half, mut write_half) = stream.into_split();
        let mut line = serde_json::to_string(&ShimFrame::QueryDispatched {
            message_ids: cleaned,
        })?;
        line.push('\n');
        write_half.write_all(line.as_bytes()).await?;
        let _ = write_half.flush().await;

        let mut lines = BufReader::new(read_half).lines();
        // Strictly exceeds the server's unified 150ms sync deadline (R18-01).
        let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            match tokio::time::timeout(remaining, lines.next_line()).await {
                Ok(Ok(Some(raw))) => {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        ShimFrame::QueryDispatchedAck {
                            dispatched_prompts,
                            prompt_tracking,
                            tracking_truncated,
                            evicted_through_seq,
                            shim_instance_id,
                        } => {
                            return Ok(ShimDispatchedQueryState {
                                dispatched_prompts,
                                prompt_tracking,
                                tracking_truncated,
                                evicted_through_seq,
                                shim_instance_id,
                            });
                        }
                        // Pre-R18 shim fell back to unsequenced ring dump; return non-authoritative.
                        _ => break,
                    }
                }
                _ => break,
            }
        }
        Ok(ShimDispatchedQueryState::default())
    }

    /// Notifies a surviving stdio shim that `message_ids` have been durably committed/settled in
    /// daemon SQLite so the shim can safely reclaim their unacknowledged tracking records into its
    /// bounded dedup LRU (R18-05).
    pub async fn ack_dispatched_prompts(
        socket_path: &Path,
        message_ids: Vec<String>,
    ) -> Result<(), ShimError> {
        let cleaned: Vec<String> = message_ids
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        if cleaned.is_empty() || !socket_path.exists() {
            return Ok(());
        }
        let stream = match tokio::time::timeout(
            Duration::from_millis(300),
            connect_shim_stream(socket_path),
        )
        .await
        {
            Ok(Ok(s)) => s,
            Ok(Err(e)) => return Err(ShimError::Io(e)),
            Err(_) => return Ok(()),
        };
        let (_read_half, mut write_half) = stream.into_split();
        let mut line = serde_json::to_string(&ShimFrame::AckDispatched {
            message_ids: cleaned,
        })?;
        line.push('\n');
        let _ = tokio::time::timeout(Duration::from_millis(200), async {
            if write_half.write_all(line.as_bytes()).await.is_ok() {
                let _ = write_half.flush().await;
            }
        })
        .await;
        Ok(())
    }

    /// Connect to a Stdio `orbit shim` with an optional replay cursor (`after_seq`).
    ///
    /// - Modern shims immediately reply with `AttachAck` and stream only frames with `seq > after_seq`.
    /// - Legacy pre-cursor shims ignore `Attach` and immediately dump their unsequenced (`seq: None`)
    ///   ring buffer; when `drain_legacy_unsequenced` is true, that synchronous burst is drained so
    ///   hot-upgrading from an older shim never duplicates historical output into the timeline.
    pub async fn connect_with_cursor(
        socket_path: &Path,
        after_seq: Option<u64>,
        drain_legacy_unsequenced: bool,
    ) -> Result<Self, ShimError> {
        let stream = connect_shim_stream(socket_path).await?;
        let (read_half, mut write_half) = stream.into_split();

        let mut attach_line = serde_json::to_string(&ShimFrame::Attach { after_seq })?;
        attach_line.push('\n');
        write_half.write_all(attach_line.as_bytes()).await?;
        let _ = write_half.flush().await;

        let mut lines = BufReader::new(read_half).lines();
        let mut preloaded: Vec<ShimFrame> = Vec::new();
        let mut attach_ack_received = false;
        let mut attach_ack_seq: Option<u64> = None;
        let mut earliest_buffered_seq: u64 = 0;
        let mut dispatched_prompts: Vec<DispatchedPromptRecord> = Vec::new();
        let mut prompt_tracking = false;
        let mut tracking_truncated = false;
        let mut evicted_through_seq: Option<u64> = None;
        let mut write_stdin_ack_supported = false;
        let mut write_idempotency_supported = false;
        let mut shim_instance_id: Option<String> = None;
        let mut exit_ledger_path: Option<String> = None;
        let mut dispatched_control_ids: Vec<String> = Vec::new();
        let mut control_tracking = false;
        // R17-03: Handshake wait MUST strictly exceed the server's 150ms `SyncDispatched` barrier
        // and leave headroom for large `AttachAck` payloads (up to 65,536 control IDs under debug
        // CI load) so modern shims never time out mid-handshake. Legacy unsequenced shims still
        // drop `quiet_window` to 25ms as soon as their first ring frame arrives.
        let handshake_deadline = tokio::time::Instant::now() + Duration::from_millis(3000);
        let mut quiet_window = Duration::from_millis(2500);
        let mut legacy_drained: usize = 0;

        loop {
            let remaining =
                handshake_deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            let wait = remaining.min(quiet_window);
            match tokio::time::timeout(wait, lines.next_line()).await {
                Ok(Ok(Some(raw))) => {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        ShimFrame::AttachAck {
                            latest_seq,
                            earliest_buffered_seq: ack_earliest,
                            dispatched_prompts: ack_dispatched,
                            prompt_tracking: ack_tracking,
                            tracking_truncated: ack_truncated,
                            evicted_through_seq: ack_evicted,
                            write_stdin_ack_supported: ack_ws_ack,
                            write_idempotency_supported: ack_ws_idemp,
                            shim_instance_id: ack_inst_id,
                            exit_ledger_path: ack_exit_ledger,
                            dispatched_control_ids: ack_ctrl_ids,
                            control_tracking: ack_ctrl_tracking,
                        } => {
                            attach_ack_received = true;
                            attach_ack_seq = Some(latest_seq);
                            earliest_buffered_seq = ack_earliest;
                            dispatched_prompts = ack_dispatched;
                            prompt_tracking = ack_tracking;
                            tracking_truncated = ack_truncated;
                            evicted_through_seq = ack_evicted;
                            write_stdin_ack_supported = ack_ws_ack;
                            write_idempotency_supported = ack_ws_idemp;
                            shim_instance_id = ack_inst_id;
                            exit_ledger_path = ack_exit_ledger;
                            dispatched_control_ids = ack_ctrl_ids;
                            control_tracking = ack_ctrl_tracking;
                            break;
                        }
                        ShimFrame::StdoutLine { seq: None, .. }
                        | ShimFrame::StderrLine { seq: None, .. }
                            if drain_legacy_unsequenced =>
                        {
                            legacy_drained += 1;
                            quiet_window = Duration::from_millis(25);
                            if legacy_drained >= STDIO_RING_CAPACITY {
                                break;
                            }
                        }
                        other => {
                            preloaded.push(other);
                            break;
                        }
                    }
                }
                Ok(Ok(None)) | Ok(Err(_)) | Err(_) => break,
            }
        }

        let (in_tx, in_rx) = mpsc::channel::<(ShimFrame, Option<oneshot::Sender<bool>>)>(256);
        let (out_tx, out_rx) = mpsc::channel::<ShimFrame>(512);
        spawn_client_writer_task(write_half, in_rx);

        let pending_write_acks: PendingWriteAckMap = Arc::new(Mutex::new(HashMap::new()));
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_control_response_queries: PendingControlResponseQueryMap =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_control_response_acks: PendingControlResponseAckMap =
            Arc::new(Mutex::new(HashMap::new()));
        let control_waiter_notify = Arc::new(tokio::sync::Notify::new());

        let buf_reader = lines.into_inner();
        let initial_bytes = buf_reader.buffer().to_vec();
        let raw_read_half = buf_reader.into_inner();
        tokio::spawn(pump_shim_reader_loop(
            raw_read_half,
            initial_bytes,
            preloaded,
            out_tx,
            Arc::clone(&pending_write_acks),
            Arc::clone(&pending_write_status_queries),
            Arc::clone(&pending_control_response_queries),
            Arc::clone(&pending_control_response_acks),
            Arc::clone(&control_waiter_notify),
        ));

        Ok(Self {
            tx: in_tx,
            rx: out_rx,
            attach_ack_received,
            attach_ack_seq,
            earliest_buffered_seq,
            dispatched_prompts,
            prompt_tracking,
            tracking_truncated,
            evicted_through_seq,
            write_stdin_ack_supported,
            write_idempotency_supported,
            shim_instance_id,
            exit_ledger_path,
            dispatched_control_ids,
            control_tracking,
            pending_write_acks,
            write_ack_seq: Arc::new(AtomicU64::new(1)),
            pending_write_status_queries,
            write_status_seq: Arc::new(AtomicU64::new(1)),
            pending_control_response_queries,
            control_resp_seq: Arc::new(AtomicU64::new(1)),
            pending_control_response_acks,
            control_ack_seq: Arc::new(AtomicU64::new(1)),
            control_waiter_notify,
        })
    }

    /// Non-intrusively inspects the surviving stdio shim's currently buffered `StdoutLine` frames
    /// (`(seq, line)`) along with `AttachAck.latest_seq` using `Attach { after_seq: Some(0) }`
    /// (R20-05). Closes the temporary peek socket immediately after reading through `latest_seq`
    /// without affecting the live child or any subsequent reattach.
    pub async fn peek_buffered_frames(
        socket_path: &Path,
    ) -> Result<(u64, Vec<(u64, String)>), ShimError> {
        let stream = connect_shim_stream(socket_path).await?;
        let (read_half, mut write_half) = stream.into_split();
        let attach_frame = ShimFrame::Attach { after_seq: Some(0) };
        if let Ok(mut attach_line) = serde_json::to_string(&attach_frame) {
            attach_line.push('\n');
            write_half.write_all(attach_line.as_bytes()).await?;
            write_half.flush().await?;
        }
        let mut lines = BufReader::new(read_half).lines();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(450);
        let mut latest_seq: u64 = 0;
        let mut got_ack = false;
        let mut frames: Vec<(u64, String)> = Vec::new();
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            let wait = remaining.min(Duration::from_millis(60));
            match tokio::time::timeout(wait, lines.next_line()).await {
                Ok(Ok(Some(raw))) => {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        ShimFrame::AttachAck {
                            latest_seq: ack, ..
                        } => {
                            latest_seq = ack;
                            got_ack = true;
                            if latest_seq == 0 {
                                break;
                            }
                        }
                        ShimFrame::StdoutLine {
                            line,
                            seq: Some(seq),
                        } => {
                            frames.push((seq, line));
                            if got_ack && seq >= latest_seq {
                                break;
                            }
                        }
                        ShimFrame::StderrLine { seq: Some(seq), .. } => {
                            if got_ack && seq >= latest_seq {
                                break;
                            }
                        }
                        ShimFrame::Exited { .. } => break,
                        _ => {}
                    }
                }
                _ => break,
            }
        }
        Ok((latest_seq, frames))
    }

    /// Connects briefly to a live shim socket, reads `AttachAck` plus all currently buffered
    /// sequenced `ShimFrame`s (`StdoutLine` & `StderrLine`, at most 256 frames) without mutating
    /// the child or replay ring, and closes the peek connection (`R29-01` / `R29-03`).
    pub async fn peek_buffered_shim_frames(
        socket_path: &Path,
    ) -> Result<(u64, Vec<ShimFrame>), ShimError> {
        let stream = connect_shim_stream(socket_path).await?;
        let (read_half, mut write_half) = stream.into_split();
        let attach_frame = ShimFrame::Attach { after_seq: Some(0) };
        if let Ok(mut attach_line) = serde_json::to_string(&attach_frame) {
            attach_line.push('\n');
            write_half.write_all(attach_line.as_bytes()).await?;
            write_half.flush().await?;
        }
        let mut lines = BufReader::new(read_half).lines();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
        let mut latest_seq: u64 = 0;
        let mut got_ack = false;
        let mut frames: Vec<ShimFrame> = Vec::new();
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            let wait = remaining.min(Duration::from_millis(120));
            match tokio::time::timeout(wait, lines.next_line()).await {
                Ok(Ok(Some(raw))) => {
                    let Ok(frame) = serde_json::from_str::<ShimFrame>(&raw) else {
                        continue;
                    };
                    match frame {
                        ShimFrame::AttachAck {
                            latest_seq: ack, ..
                        } => {
                            latest_seq = ack;
                            got_ack = true;
                            if latest_seq == 0 {
                                break;
                            }
                        }
                        ShimFrame::StdoutLine { seq: Some(seq), .. }
                        | ShimFrame::StderrLine { seq: Some(seq), .. } => {
                            frames.push(frame);
                            if got_ack && seq >= latest_seq {
                                break;
                            }
                        }
                        ShimFrame::Exited { .. } => break,
                        _ => {}
                    }
                }
                _ => break,
            }
        }
        Ok((latest_seq, frames))
    }

    fn from_stream(stream: ShimStream, preloaded: Vec<ShimFrame>) -> Self {
        let (read_half, write_half) = stream.into_split();
        let (in_tx, in_rx) = mpsc::channel::<(ShimFrame, Option<oneshot::Sender<bool>>)>(256);
        let (out_tx, out_rx) = mpsc::channel::<ShimFrame>(512);
        spawn_client_writer_task(write_half, in_rx);

        let pending_write_acks: PendingWriteAckMap = Arc::new(Mutex::new(HashMap::new()));
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_control_response_queries: PendingControlResponseQueryMap =
            Arc::new(Mutex::new(HashMap::new()));
        let pending_control_response_acks: PendingControlResponseAckMap =
            Arc::new(Mutex::new(HashMap::new()));
        let control_waiter_notify = Arc::new(tokio::sync::Notify::new());

        tokio::spawn(pump_shim_reader_loop(
            read_half,
            Vec::new(),
            preloaded,
            out_tx,
            Arc::clone(&pending_write_acks),
            Arc::clone(&pending_write_status_queries),
            Arc::clone(&pending_control_response_queries),
            Arc::clone(&pending_control_response_acks),
            Arc::clone(&control_waiter_notify),
        ));

        Self {
            tx: in_tx,
            rx: out_rx,
            attach_ack_received: false,
            attach_ack_seq: None,
            earliest_buffered_seq: 0,
            dispatched_prompts: Vec::new(),
            prompt_tracking: false,
            tracking_truncated: false,
            evicted_through_seq: None,
            write_stdin_ack_supported: false,
            write_idempotency_supported: false,
            shim_instance_id: None,
            exit_ledger_path: None,
            dispatched_control_ids: Vec::new(),
            control_tracking: false,
            pending_write_acks,
            write_ack_seq: Arc::new(AtomicU64::new(1)),
            pending_write_status_queries,
            write_status_seq: Arc::new(AtomicU64::new(1)),
            pending_control_response_queries,
            control_resp_seq: Arc::new(AtomicU64::new(1)),
            pending_control_response_acks,
            control_ack_seq: Arc::new(AtomicU64::new(1)),
            control_waiter_notify,
        }
    }

    /// Constructs a read-only streaming offline replay `ShimClient` paired with a bounded frame
    /// feeder `mpsc::Sender<ShimFrame>` (capacity 64) for `R28-03` / `N28-01` O(k)-RAM offline
    /// recovery without materializing all preserved frames in memory, spawning zero child
    /// processes, opening zero sockets, refusing all `WriteStdin` writes fail-closed, and serving
    /// in-band `QueryWriteStatus` from the verified exit ledger!
    pub fn from_offline_replay_stream(
        earliest_buffered_seq: u64,
        latest_seq: u64,
        dispatched_prompts: Vec<DispatchedPromptRecord>,
        write_entries: Vec<ShimWriteStatusEntry>,
        shim_instance_id: Option<String>,
    ) -> (Self, mpsc::Sender<ShimFrame>) {
        let (in_tx, mut in_rx) = mpsc::channel::<(ShimFrame, Option<oneshot::Sender<bool>>)>(64);
        let (out_tx, out_rx) = mpsc::channel::<ShimFrame>(64);
        let pending_write_acks: PendingWriteAckMap = Arc::new(Mutex::new(HashMap::new()));
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(HashMap::new()));
        let control_waiter_notify = Arc::new(tokio::sync::Notify::new());

        let pending_acks_bg = Arc::clone(&pending_write_acks);
        let pending_qs_bg = Arc::clone(&pending_write_status_queries);
        let inst_bg = shim_instance_id.clone();
        tokio::spawn(async move {
            while let Some((frame, ack)) = in_rx.recv().await {
                match frame {
                    ShimFrame::QueryWriteStatus {
                        idempotency_keys,
                        query_id,
                    } => {
                        if let Some(tx) = ack {
                            let _ = tx.send(true);
                        }
                        let matched: Vec<ShimWriteStatusEntry> = idempotency_keys
                            .iter()
                            .map(|k| {
                                let status = write_entries
                                    .iter()
                                    .find(|e| e.idempotency_key == *k)
                                    .map(|e| e.status.clone())
                                    .unwrap_or(ShimWriteStatus::Unknown);
                                ShimWriteStatusEntry {
                                    idempotency_key: k.clone(),
                                    status,
                                }
                            })
                            .collect();
                        if let Ok(mut g) = pending_qs_bg.lock() {
                            let waiter =
                                query_id
                                    .as_deref()
                                    .and_then(|qid| g.remove(qid))
                                    .or_else(|| {
                                        let k = g.keys().next().cloned();
                                        k.and_then(|k| g.remove(&k))
                                    });
                            if let Some(wtx) = waiter {
                                let _ = wtx.send(ShimWriteStatusQueryResult {
                                    entries: matched,
                                    supported: true,
                                    shim_instance_id: inst_bg.clone(),
                                });
                            }
                        }
                    }
                    ShimFrame::WriteStdin { write_ack_id, .. } => {
                        if let Some(tx) = ack {
                            let _ = tx.send(true);
                        }
                        if let Some(ack_id) = write_ack_id
                            && let Ok(mut g) = pending_acks_bg.lock()
                            && let Some(wtx) = g.remove(&ack_id)
                        {
                            let _ = wtx.send(WriteAckOutcome::failed(
                                "offline replay shim is read-only",
                                true,
                            ));
                        }
                    }
                    ShimFrame::Kill => {
                        if let Some(tx) = ack {
                            let _ = tx.send(true);
                        }
                        break;
                    }
                    _ => {
                        if let Some(tx) = ack {
                            let _ = tx.send(true);
                        }
                    }
                }
            }
        });

        (
            Self {
                tx: in_tx,
                rx: out_rx,
                attach_ack_received: true,
                attach_ack_seq: Some(latest_seq),
                earliest_buffered_seq,
                dispatched_prompts,
                prompt_tracking: true,
                tracking_truncated: false,
                evicted_through_seq: None,
                write_stdin_ack_supported: true,
                write_idempotency_supported: true,
                shim_instance_id,
                exit_ledger_path: None,
                dispatched_control_ids: Vec::new(),
                control_tracking: false,
                pending_write_acks,
                write_ack_seq: Arc::new(AtomicU64::new(1)),
                pending_write_status_queries,
                write_status_seq: Arc::new(AtomicU64::new(1)),
                pending_control_response_queries: Arc::new(Mutex::new(HashMap::new())),
                control_resp_seq: Arc::new(AtomicU64::new(1)),
                pending_control_response_acks: Arc::new(Mutex::new(HashMap::new())),
                control_ack_seq: Arc::new(AtomicU64::new(1)),
                control_waiter_notify,
            },
            out_tx,
        )
    }

    /// Constructs a read-only offline replay `ShimClient` backed by preserved `ShimFrame`s and an
    /// authoritative [`crate::ShimExitLedgerSnapshot`] (R27-03).
    pub fn from_offline_replay(
        frames: Vec<ShimFrame>,
        dispatched_prompts: Vec<DispatchedPromptRecord>,
        write_entries: Vec<ShimWriteStatusEntry>,
        shim_instance_id: Option<String>,
        exit_code: Option<i32>,
    ) -> Self {
        let earliest_buffered_seq = frames.iter().filter_map(ShimFrame::seq).min().unwrap_or(0);
        let latest_seq = frames.iter().filter_map(ShimFrame::seq).max().unwrap_or(0);
        let (client, out_tx) = Self::from_offline_replay_stream(
            earliest_buffered_seq,
            latest_seq,
            dispatched_prompts,
            write_entries,
            shim_instance_id,
        );
        tokio::spawn(async move {
            let mut saw_exited = false;
            for frame in frames {
                if matches!(frame, ShimFrame::Exited { .. }) {
                    saw_exited = true;
                }
                if out_tx.send(frame).await.is_err() {
                    return;
                }
            }
            if !saw_exited {
                let _ = out_tx.send(ShimFrame::Exited { code: exit_code }).await;
            }
        });
        client
    }

    /// Returns the physical `shim_instance_id` advertised by `AttachAck`, if any (R27-03).
    pub fn shim_instance_id(&self) -> Option<&str> {
        self.shim_instance_id.as_deref()
    }

    /// Returns the post-exit ledger path advertised by `AttachAck`, if any (R27-03).
    pub fn exit_ledger_path(&self) -> Option<&str> {
        self.exit_ledger_path.as_deref()
    }

    /// Returns `true` when this connection completed a cursor-aware `AttachAck` handshake (R22-05).
    pub fn attach_ack_received(&self) -> bool {
        self.attach_ack_received
    }

    /// Returns `true` when the surviving shim advertised `WriteStdinAck` pipe-write confirmation
    /// capability in `AttachAck` (R22-05).
    pub fn supports_write_stdin_ack(&self) -> bool {
        self.write_stdin_ack_supported
    }

    /// Returns `true` when the surviving shim advertised idempotent write ledger + `QueryWriteStatus`
    /// capability in `AttachAck` (R22-03 / R22-04 / R22-05).
    pub fn supports_write_idempotency(&self) -> bool {
        self.write_idempotency_supported
    }

    /// Returns the shim's latest frame sequence reported in `AttachAck` upon cursor-aware attach.
    pub fn attach_ack_seq(&self) -> Option<u64> {
        self.attach_ack_seq
    }

    /// Returns the earliest stdout/stderr sequence still retained in the surviving shim's replay
    /// ring buffer (`0` when empty or unreported) (R17-01).
    pub fn earliest_buffered_seq(&self) -> u64 {
        self.earliest_buffered_seq
    }

    /// Returns outbound prompt records already written to `child_stdin` by this surviving shim
    /// generation as reported in `AttachAck` (R16-01).
    pub fn dispatched_prompts(&self) -> &[DispatchedPromptRecord] {
        &self.dispatched_prompts
    }

    /// Returns `true` when the surviving shim supports authoritative outbound prompt tracking
    /// (`AttachAck { prompt_tracking: true }`) (R16-01 / R16-03 / R17-03).
    pub fn supports_prompt_tracking(&self) -> bool {
        self.prompt_tracking
    }

    /// Returns stable `control_write_id` keys physically written (or actively in-flight) to
    /// `child_stdin` by this physical shim instance as reported in `AttachAck` (`R39-02`).
    pub fn dispatched_control_ids(&self) -> &[String] {
        &self.dispatched_control_ids
    }

    /// Returns `true` when the surviving shim supports `control_write_id` idempotent deduplication
    /// and authoritative `dispatched_control_ids` reporting in `AttachAck` (`R39-02`).
    pub fn supports_control_tracking(&self) -> bool {
        self.control_tracking
    }

    /// Returns `true` when the surviving shim evicted at least one older record from its bounded
    /// `dispatched_prompts` snapshot window (R17-02).
    pub fn is_tracking_truncated(&self) -> bool {
        self.tracking_truncated
    }

    /// Highest `dispatched_after_seq` among evicted `dispatched_prompts` records, if any (R17-02).
    pub fn evicted_through_seq(&self) -> Option<u64> {
        self.evicted_through_seq
    }

    pub async fn send(&self, frame: ShimFrame) -> Result<(), ShimError> {
        self.tx
            .send((frame, None))
            .await
            .map_err(|_| ShimError::ChannelClosed)
    }

    pub async fn write_stdin_line(&self, line: impl Into<String>) -> Result<(), ShimError> {
        self.send(ShimFrame::WriteStdin {
            line: line.into(),
            idempotency_key: None,
            turn_id: None,
            write_ack_id: None,
            decision_meta: None,
            control_write_id: None,
            control_rpc_key: None,
        })
        .await
    }

    /// Writes a stdin line to the supervised child and awaits an explicit `ShimFrame::WriteStdinAck`
    /// from `orbit-shim` confirming that `child_stdin.write_all` AND `child_stdin.flush` actually
    /// succeeded on the child process pipe (R21-02 / R22-05).
    pub async fn write_stdin_line_confirmed(
        &self,
        line: impl Into<String>,
        timeout: Duration,
    ) -> Result<(), ShimError> {
        self.write_stdin_line_confirmed_idempotent(line, None, None, None, timeout)
            .await
            .map(|_| ())
    }

    /// Writes a runtime control line to the supervised child tagged with a stable per-instance
    /// `control_write_id` (`R39-02` / `R40-01` / `R40-03`), deduplicating physical writes across
    /// crash-before-write or ack-timeout retries and returning `Ok(already_delivered)` after real
    /// `child_stdin.write_all + flush` confirmation.
    pub async fn write_control_line_confirmed(
        &self,
        control_write_id: &str,
        line: impl Into<String>,
        timeout: Duration,
    ) -> Result<bool, ShimError> {
        let inferred_rpc = parse_rpc_key_from_control_write_id(control_write_id);
        self.write_control_line_confirmed_with_rpc_key(
            control_write_id,
            inferred_rpc.as_deref(),
            line,
            timeout,
        )
        .await
    }

    /// Writes a runtime control line tagged with BOTH `control_write_id` and explicit
    /// `control_rpc_key` so `orbit-shim` persists matching stdout control responses (`0600`)
    /// across offline exit and replay-ring eviction until `orbit-daemon` confirms SQLite commit
    /// (`R40-01` / `R40-03`).
    pub async fn write_control_line_confirmed_with_rpc_key(
        &self,
        control_write_id: &str,
        control_rpc_key: Option<&str>,
        line: impl Into<String>,
        timeout: Duration,
    ) -> Result<bool, ShimError> {
        let norm_ctrl = control_write_id.trim();
        let ctrl_opt = (!norm_ctrl.is_empty()).then(|| norm_ctrl.to_string());
        let rpc_opt = control_rpc_key
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| parse_rpc_key_from_control_write_id(norm_ctrl));
        self.write_stdin_line_confirmed_inner(
            line,
            ctrl_opt.clone(),
            ctrl_opt,
            rpc_opt,
            None,
            None,
            timeout,
        )
        .await
    }

    /// Writes a stdin line to the supervised child with optional `idempotency_key`, `turn_id`, and
    /// `decision_meta`, strictly checking `write_stdin_ack_supported` BEFORE sending a single byte
    /// (R22-05) and awaiting a real `ShimFrame::WriteStdinAck` confirming `child_stdin.write_all` +
    /// `flush` (R21-02 / R22-01 / R22-03 / R22-04). Returns `Ok(already_delivered)` on success.
    pub async fn write_stdin_line_confirmed_idempotent(
        &self,
        line: impl Into<String>,
        idempotency_key: Option<String>,
        turn_id: Option<String>,
        decision_meta: Option<String>,
        timeout: Duration,
    ) -> Result<bool, ShimError> {
        self.write_stdin_line_confirmed_inner(
            line,
            idempotency_key,
            None,
            None,
            turn_id,
            decision_meta,
            timeout,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn write_stdin_line_confirmed_inner(
        &self,
        line: impl Into<String>,
        idempotency_key: Option<String>,
        control_write_id: Option<String>,
        control_rpc_key: Option<String>,
        turn_id: Option<String>,
        decision_meta: Option<String>,
        timeout: Duration,
    ) -> Result<bool, ShimError> {
        if !self.write_stdin_ack_supported {
            return Err(ShimError::WriteAckUnsupported(
                "surviving shim predates pipe write-ack and idempotency ledger protocol; refusing blind write to protect live process and prevent duplicates".into(),
            ));
        }
        let norm_ctrl = control_write_id
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned);
        let norm_ctrl_rpc = control_rpc_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned);
        let norm_key = idempotency_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| norm_ctrl.clone());
        let norm_tid = turn_id
            .as_deref()
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(ToOwned::to_owned);
        let norm_meta = decision_meta
            .as_deref()
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .map(ToOwned::to_owned);
        let ack_num = self.write_ack_seq.fetch_add(1, Ordering::Relaxed);
        let ack_id = format!("wack_{}_{ack_num}", std::process::id());
        let (ack_tx, ack_rx) = oneshot::channel();
        {
            let mut g = self
                .pending_write_acks
                .lock()
                .map_err(|_| ShimError::Io(std::io::Error::other("write ack map lock poisoned")))?;
            g.insert(ack_id.clone(), ack_tx);
        }
        self.control_waiter_notify.notify_one();
        let (uds_tx, uds_rx) = oneshot::channel();
        if self
            .tx
            .send((
                ShimFrame::WriteStdin {
                    line: line.into(),
                    idempotency_key: norm_key,
                    turn_id: norm_tid,
                    write_ack_id: Some(ack_id.clone()),
                    decision_meta: norm_meta,
                    control_write_id: norm_ctrl,
                    control_rpc_key: norm_ctrl_rpc,
                },
                Some(uds_tx),
            ))
            .await
            .is_err()
        {
            if let Ok(mut g) = self.pending_write_acks.lock() {
                g.remove(&ack_id);
            }
            return Err(ShimError::ChannelClosed);
        }
        let deadline = tokio::time::Instant::now() + timeout;
        match tokio::time::timeout_at(deadline, uds_rx).await {
            Ok(Ok(true)) => {}
            _ => {
                if let Ok(mut g) = self.pending_write_acks.lock() {
                    g.remove(&ack_id);
                }
                return Err(ShimError::ChannelClosed);
            }
        }
        match tokio::time::timeout_at(deadline, ack_rx).await {
            Ok(Ok(outcome)) if outcome.ok => Ok(outcome.already_delivered),
            Ok(Ok(outcome)) => {
                let msg = outcome
                    .error
                    .unwrap_or_else(|| "child stdin write failed".into());
                if outcome.confirmed_failed {
                    Err(ShimError::ConfirmedWriteFailed(msg))
                } else {
                    Err(ShimError::Io(std::io::Error::new(
                        std::io::ErrorKind::BrokenPipe,
                        msg,
                    )))
                }
            }
            Ok(Err(_)) => Err(ShimError::ChannelClosed),
            Err(_) => {
                if let Ok(mut g) = self.pending_write_acks.lock() {
                    g.remove(&ack_id);
                }
                Err(ShimError::WriteAckTimedOut(
                    "timed out awaiting child stdin write acknowledgement from shim".into(),
                ))
            }
        }
    }

    /// Writes a stdin line to the supervised child at most once per live shim generation keyed by
    /// `idempotency_key` (stable `message_id`), flushing the UDS socket before returning so an
    /// immediate daemon exit after return never drops the frame and a reattached daemon can
    /// reconcile against `AttachAck.dispatched_prompts` (R16-01).
    pub async fn write_stdin_line_idempotent(
        &self,
        line: impl Into<String>,
        idempotency_key: Option<String>,
        turn_id: Option<String>,
    ) -> Result<(), ShimError> {
        let norm_key = idempotency_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned);
        let norm_tid = turn_id
            .as_deref()
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(ToOwned::to_owned);
        let (ack_tx, ack_rx) = oneshot::channel();
        self.tx
            .send((
                ShimFrame::WriteStdin {
                    line: line.into(),
                    idempotency_key: norm_key,
                    turn_id: norm_tid,
                    write_ack_id: None,
                    decision_meta: None,
                    control_write_id: None,
                    control_rpc_key: None,
                },
                Some(ack_tx),
            ))
            .await
            .map_err(|_| ShimError::ChannelClosed)?;
        match tokio::time::timeout(Duration::from_secs(2), ack_rx).await {
            Ok(Ok(true)) => Ok(()),
            _ => Err(ShimError::ChannelClosed),
        }
    }

    pub async fn write_pty_input(&self, bytes: &[u8]) -> Result<(), ShimError> {
        self.send(ShimFrame::PtyInput {
            data_b64: B64.encode(bytes),
        })
        .await
    }

    pub async fn resize_pty(&self, cols: u16, rows: u16) -> Result<(), ShimError> {
        self.send(ShimFrame::PtyResize { cols, rows }).await
    }

    /// Send `ShimFrame::Kill` and wait until the writer task flushes it to the kernel socket so
    /// dropping `ShimClient` immediately after `kill()` never drops the frame before delivery.
    pub async fn kill(&self) -> Result<(), ShimError> {
        let (ack_tx, ack_rx) = oneshot::channel();
        self.tx
            .send((ShimFrame::Kill, Some(ack_tx)))
            .await
            .map_err(|_| ShimError::ChannelClosed)?;
        let _ = tokio::time::timeout(Duration::from_millis(200), ack_rx).await;
        Ok(())
    }

    /// Send `ShimFrame::Kill`, flush it cleanly, and wait up to `timeout` for `ShimFrame::Exited`
    /// or socket EOF confirming the shim terminated.
    pub async fn kill_and_wait(&mut self, timeout: Duration) -> Result<(), ShimError> {
        self.kill().await?;
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            match tokio::time::timeout(remaining, self.rx.recv()).await {
                Ok(Some(ShimFrame::Exited { .. })) | Ok(None) => break,
                Ok(Some(_)) => continue,
                Err(_) => break,
            }
        }
        Ok(())
    }
}

/// Probe whether a shim UDS socket is alive without triggering ring-buffer replay.
/// Removes stale socket files ONLY when the listener is definitively gone (`ConnectionRefused`/`NotFound`).
pub async fn shim_socket_reachable(path: &Path) -> bool {
    matches!(
        tokio::time::timeout(Duration::from_secs(2), connect_shim_stream(path)).await,
        Ok(Ok(_))
    )
}

pub async fn probe_existing_shim(socket_path: &Path) -> bool {
    if !socket_path.exists() {
        return false;
    }
    // On Unix give a loaded shim up to 1.5s across two attempts before giving up; on Windows
    // loopback TCP a closed port takes ~1-2s of SYN retries before WSAECONNREFUSED.
    let (timeout, max_attempts) = if cfg!(unix) {
        (Duration::from_millis(750), 2)
    } else {
        (Duration::from_millis(3000), 1)
    };
    for attempt in 0..max_attempts {
        match tokio::time::timeout(timeout, connect_shim_stream(socket_path)).await {
            Ok(Ok(_stream)) => return true,
            Ok(Err(err))
                if matches!(
                    err.kind(),
                    std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound
                ) =>
            {
                if !is_recorded_shim_alive(socket_path) {
                    let _ = std::fs::remove_file(socket_path);
                    let _ = std::fs::remove_file(pid_file_path(socket_path));
                }
                return false;
            }
            _ if attempt + 1 < max_attempts => {
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
            _ => return false,
        }
    }
    false
}

/// Attempt to reconnect to an already-running `orbit shim` UDS socket (e.g. after Daemon hot-restart).
/// Only unlinks stale socket files on `ConnectionRefused` / `NotFound` when the recorded shim PID
/// is confirmed dead — NEVER on timeout, transient error, or while the recorded PID is still alive.
pub async fn connect_existing_shim(socket_path: &Path) -> Option<ShimClient> {
    if !socket_path.exists() {
        return None;
    }
    let timeout = if cfg!(unix) {
        Duration::from_millis(300)
    } else {
        Duration::from_millis(3000)
    };
    match tokio::time::timeout(timeout, ShimClient::connect(socket_path)).await {
        Ok(Ok(client)) => Some(client),
        Ok(Err(ShimError::Io(ref err)))
            if matches!(
                err.kind(),
                std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound
            ) =>
        {
            if !is_recorded_shim_alive(socket_path) {
                let _ = std::fs::remove_file(socket_path);
                let _ = std::fs::remove_file(pid_file_path(socket_path));
            }
            None
        }
        _ => None,
    }
}

/// Returns `true` when the `.pid` sidecar for `socket_path` records a shim process (or an
/// in-process test shim's live child process) that is still alive on this host (R18-01).
pub fn is_recorded_shim_alive(socket_path: &Path) -> bool {
    let Some(rec) = read_pid_file(socket_path) else {
        return false;
    };
    if rec.shim_pid == std::process::id() {
        return rec.child_pid.is_some_and(is_pid_alive);
    }
    #[cfg(unix)]
    {
        rec.shim_pid > 1
            && is_pid_alive(rec.shim_pid)
            && is_orbit_shim_process(rec.shim_pid, socket_path)
    }
    #[cfg(windows)]
    {
        rec.shim_pid > 0 && is_orbit_shim_process(rec.shim_pid, socket_path)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = rec;
        false
    }
}

/// Three-state reconnect to an already-running Stdio `orbit shim`, requesting only frames with
/// `seq > after_seq` (R18-01).
pub async fn reattach_existing_shim_after(
    socket_path: &Path,
    after_seq: Option<u64>,
) -> ShimReattachOutcome {
    if !socket_path.exists() {
        if is_recorded_shim_alive(socket_path) {
            return ShimReattachOutcome::AliveButBusy(
                "recorded shim process is alive while socket path is momentarily absent".into(),
            );
        }
        return ShimReattachOutcome::ConfirmedDead;
    }
    let effective_cursor = Some(after_seq.unwrap_or(u64::MAX));
    // Strictly exceeds `connect_with_cursor`'s 800ms internal handshake deadline (R18-01).
    let timeout = if cfg!(unix) {
        Duration::from_millis(1500)
    } else {
        Duration::from_millis(3000)
    };
    match tokio::time::timeout(
        timeout,
        ShimClient::connect_with_cursor(socket_path, effective_cursor, true),
    )
    .await
    {
        Ok(Ok(client)) => ShimReattachOutcome::Attached(client),
        Ok(Err(ShimError::Io(ref err)))
            if matches!(
                err.kind(),
                std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound
            ) =>
        {
            if is_recorded_shim_alive(socket_path) {
                ShimReattachOutcome::AliveButBusy(format!(
                    "shim socket returned {} while recorded process is still alive",
                    err.kind()
                ))
            } else {
                let _ = std::fs::remove_file(socket_path);
                let _ = std::fs::remove_file(pid_file_path(socket_path));
                ShimReattachOutcome::ConfirmedDead
            }
        }
        Ok(Err(err)) => {
            if probe_existing_shim(socket_path).await || is_recorded_shim_alive(socket_path) {
                ShimReattachOutcome::AliveButBusy(format!(
                    "shim attach failed transiently while surviving process is alive: {err}"
                ))
            } else {
                ShimReattachOutcome::ConfirmedDead
            }
        }
        Err(_) => {
            if probe_existing_shim(socket_path).await || is_recorded_shim_alive(socket_path) {
                ShimReattachOutcome::AliveButBusy(format!(
                    "shim attach timed out after {}ms while surviving process is alive",
                    timeout.as_millis()
                ))
            } else {
                ShimReattachOutcome::ConfirmedDead
            }
        }
    }
}

/// Reconnect to an already-running Stdio `orbit shim`, requesting only frames with `seq > after_seq`.
pub async fn connect_existing_shim_after(
    socket_path: &Path,
    after_seq: Option<u64>,
) -> Option<ShimClient> {
    match reattach_existing_shim_after(socket_path, after_seq).await {
        ShimReattachOutcome::Attached(client) => Some(client),
        ShimReattachOutcome::AliveButBusy(_) | ShimReattachOutcome::ConfirmedDead => None,
    }
}

/// Best-effort kill for a surviving shim socket (and/or socketless `.pid` sidecar) before replacement.
pub async fn kill_existing_shim(socket_path: &Path) {
    let pid_rec = read_pid_file(socket_path);
    if let Some(mut client) = connect_existing_shim(socket_path).await {
        let _ = client.kill_and_wait(Duration::from_millis(400)).await;
    }
    if let Some(rec) = pid_rec {
        reap_recorded_shim_pid(&rec, socket_path).await;
    }
    let _ = std::fs::remove_file(socket_path);
    let _ = std::fs::remove_file(pid_file_path(socket_path));
}

/// Synchronous best-effort kill for a shim socket (safe to call from RAII `Drop` guards in tests).
pub fn kill_existing_shim_sync(socket_path: &Path) {
    let pid_rec = read_pid_file(socket_path);
    #[cfg(unix)]
    {
        use std::os::unix::net::UnixStream;
        if let Ok(mut stream) = UnixStream::connect(socket_path) {
            let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
            let _ = stream.write_all(b"{\"type\":\"kill\"}\n");
            let _ = stream.flush();
            drop(stream);
            std::thread::sleep(Duration::from_millis(30));
        }
    }
    #[cfg(not(unix))]
    {
        if let Ok(endpoint) = read_tcp_endpoint(socket_path) {
            let addr = std::net::SocketAddr::from(([127, 0, 0, 1], endpoint.port));
            if let Ok(mut stream) =
                std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(200))
            {
                let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
                let auth_line = encode_shim_auth_line(&endpoint.token);
                let _ = stream.write_all(auth_line.as_bytes());
                let _ = stream.write_all(b"{\"type\":\"kill\"}\n");
                let _ = stream.flush();
                drop(stream);
                std::thread::sleep(Duration::from_millis(30));
            }
        }
    }
    if let Some(rec) = pid_rec {
        reap_recorded_shim_pid_sync(&rec, socket_path);
    }
    let _ = std::fs::remove_file(socket_path);
    let _ = std::fs::remove_file(pid_file_path(socket_path));
}

/// Synchronously kill every active shim whose `.sock` or `.pid` lives in `shims_dir`.
pub fn kill_all_shims_in_dir_sync(shims_dir: &Path) {
    let Ok(entries) = std::fs::read_dir(shims_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("sock") | Some("pid")
        ) {
            kill_existing_shim_sync(&path.with_extension("sock"));
        } else if path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with(".orbit-shim-exit-") && n.ends_with(".json"))
        {
            let _ = std::fs::remove_file(&path);
        }
    }
}

/// Probe every `*.sock` entry under `shims_dir` and unlink orphaned sockets whose listener has
/// already exited (`ConnectionRefused` / `NotFound`), along with stale `.pid` sidecars.
/// Active shims survive untouched.
pub async fn cleanup_stale_shim_sockets(shims_dir: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(shims_dir) else {
        return 0;
    };
    let mut removed = 0usize;
    let mut to_probe: Vec<PathBuf> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) == Some("sock") {
            if let Some(rec) = read_pid_file(&path)
                && !is_pid_alive(rec.shim_pid)
            {
                if std::fs::remove_file(&path).is_ok() {
                    let _ = std::fs::remove_file(pid_file_path(&path));
                    removed += 1;
                }
                continue;
            }
            to_probe.push(path);
        } else if path.extension().and_then(|e| e.to_str()) == Some("pid") {
            let sock_path = path.with_extension("sock");
            if !sock_path.exists()
                && read_pid_file(&sock_path).is_none_or(|rec| !is_pid_alive(rec.shim_pid))
            {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
    if !to_probe.is_empty() {
        let probe_timeout = if cfg!(unix) {
            Duration::from_millis(150)
        } else {
            // Windows loopback TCP SYN retries take ~1-2s before returning WSAECONNREFUSED.
            Duration::from_millis(3000)
        };
        const MAX_CONCURRENT_PROBES: usize = 32;
        let mut join_set = tokio::task::JoinSet::new();
        for path in to_probe {
            while join_set.len() >= MAX_CONCURRENT_PROBES {
                if let Some(Ok(n)) = join_set.join_next().await {
                    removed += n;
                }
            }
            join_set.spawn(async move {
                if let Ok(Err(err)) =
                    tokio::time::timeout(probe_timeout, connect_shim_stream(&path)).await
                    && matches!(
                        err.kind(),
                        std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound
                    )
                    && std::fs::remove_file(&path).is_ok()
                {
                    let pid_path = pid_file_path(&path);
                    if read_pid_file(&path).is_none_or(|rec| !is_pid_alive(rec.shim_pid)) {
                        let _ = std::fs::remove_file(pid_path);
                    }
                    1usize
                } else {
                    0usize
                }
            });
        }
        while let Some(res) = join_set.join_next().await {
            if let Ok(n) = res {
                removed += n;
            }
        }
    }
    removed
}

/// Spawn a detached `orbit shim` process in its own OS process group and connect to its UDS.
/// Validates spec size & socket path before reaping any surviving shim for `socket_path` so an
/// invalid replacement never destroys a healthy live session.
///
/// Passes `spec` JSON exclusively over the child's stdin pipe (never in `argv`) so secrets in
/// `spec.env` / `spec.args` never appear in `ps aux` or `/proc/<pid>/cmdline`.
pub async fn spawn_detached_shim(
    orbit_exe: &Path,
    socket_path: &Path,
    spec: &ShimSpawnSpec,
) -> Result<ShimClient, ShimError> {
    validate_spawn_spec(spec)?;
    let spec_json = serde_json::to_string(spec)?;
    if spec_json.len() > MAX_SHIM_SPEC_BYTES {
        return Err(ShimError::InvalidSpec(format!(
            "shim spawn spec exceeds {MAX_SHIM_SPEC_BYTES} byte limit"
        )));
    }
    #[cfg(unix)]
    validate_unix_socket_path_len(socket_path)?;
    if let Some(parent) = socket_path.parent() {
        ensure_shim_parent_dir(parent)?;
    }
    let err_sidecar = socket_path.with_extension("err");
    #[cfg(unix)]
    {
        reject_if_symlink(socket_path)?;
        reject_if_symlink(&pid_file_path(socket_path))?;
        reject_if_symlink(&err_sidecar)?;
    }

    if socket_path.exists() || pid_file_path(socket_path).exists() {
        kill_existing_shim(socket_path).await;
    }

    let _ = std::fs::remove_file(&err_sidecar);

    // Windows cold process + ConPTY startup can exceed 3s under AV scanning.
    let startup_timeout = if cfg!(windows) {
        Duration::from_secs(10)
    } else {
        Duration::from_secs(5)
    };
    let deadline = tokio::time::Instant::now() + startup_timeout;

    let mut tokio_cmd = Command::from(build_detached_shim_command(orbit_exe, socket_path));
    tokio_cmd.kill_on_drop(false);
    let mut child_guard = SpawnedChildGuard::new(
        spawn_command_retrying_busy(&mut tokio_cmd).await?,
        socket_path.to_path_buf(),
    );

    let mut child_stdin = child_guard.take_stdin().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing shim stdin pipe")
    })?;
    let write_outcome = tokio::time::timeout_at(deadline, async {
        child_stdin.write_all(spec_json.as_bytes()).await?;
        child_stdin.flush().await?;
        child_stdin.shutdown().await?;
        Ok::<(), std::io::Error>(())
    })
    .await;
    // Close write end immediately so the child sees EOF.
    drop(child_stdin);

    match write_outcome {
        Ok(Ok(())) => {}
        Ok(Err(write_err)) => {
            // Treat any failed spec write (including BrokenPipe) as failed startup while
            // preserving child exit status and `.err` sidecar diagnostics.
            let wait_until = deadline.min(tokio::time::Instant::now() + Duration::from_millis(300));
            let exited_status = tokio::time::timeout_at(wait_until, child_guard.wait_exit())
                .await
                .ok()
                .and_then(Result::ok);
            let detail = std::fs::read_to_string(&err_sidecar).unwrap_or_default();
            let _ = std::fs::remove_file(&err_sidecar);
            let detail = detail.trim();
            if exited_status.is_some() {
                child_guard.disarm();
            } else {
                child_guard.kill_and_reap().await;
            }
            if let Some(status) = exited_status {
                return Err(ShimError::Pty(format!(
                    "shim process ({}) exited early ({status}) during spec delivery before {} became ready{}",
                    orbit_exe.display(),
                    socket_path.display(),
                    if detail.is_empty() {
                        String::new()
                    } else {
                        format!(": {detail}")
                    }
                )));
            }
            if !detail.is_empty() {
                return Err(ShimError::Pty(format!(
                    "shim spec delivery failed ({write_err}): {detail}"
                )));
            }
            return Err(ShimError::Io(write_err));
        }
        Err(_) => {
            child_guard.kill_and_reap().await;
            let _ = std::fs::remove_file(&err_sidecar);
            return Err(ShimError::ReadyTimeout(socket_path.to_path_buf()));
        }
    }

    let mut last_connect_err: Option<String> = None;
    while tokio::time::Instant::now() < deadline {
        if socket_path.exists() {
            let connect_fut = async {
                if matches!(spec.mode, ShimMode::Stdio) {
                    ShimClient::connect_with_cursor(socket_path, Some(0), false).await
                } else {
                    ShimClient::connect(socket_path).await
                }
            };
            match tokio::time::timeout_at(deadline, connect_fut).await {
                Ok(Ok(client)) => {
                    let _ = std::fs::remove_file(&err_sidecar);
                    child_guard.disarm();
                    return Ok(client);
                }
                Ok(Err(err)) => {
                    last_connect_err = Some(err.to_string());
                }
                Err(_) => break,
            }
        }
        if let Ok(Some(status)) = child_guard.try_wait() {
            let detail = std::fs::read_to_string(&err_sidecar).unwrap_or_default();
            let _ = std::fs::remove_file(&err_sidecar);
            child_guard.disarm();
            let detail = detail.trim();
            return Err(ShimError::Pty(format!(
                "shim process ({}) exited early ({status}) before {} became ready{}",
                orbit_exe.display(),
                socket_path.display(),
                if detail.is_empty() {
                    String::new()
                } else {
                    format!(": {detail}")
                }
            )));
        }
        let sleep_until = deadline.min(tokio::time::Instant::now() + Duration::from_millis(20));
        tokio::time::sleep_until(sleep_until).await;
    }

    child_guard.kill_and_reap().await;
    let _ = std::fs::remove_file(&err_sidecar);

    if let Some(err) = last_connect_err {
        return Err(ShimError::Pty(format!(
            "shim socket {} existed (exe={}) but connect failed: {err}",
            socket_path.display(),
            orbit_exe.display()
        )));
    }

    Err(ShimError::ReadyTimeout(socket_path.to_path_buf()))
}
