//! Wire frame definitions (`ShimFrame`), spawn specification (`ShimSpawnSpec`), error types,
//! and an O(N) bounded line framing buffer (`LineBuffer`) that eliminates per-line `Vec::drain`
//! memmoves and O(N²) rescanning on streaming pipes and UDS sockets.

use std::collections::HashMap;
use std::io::IsTerminal;
use std::io::Read;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;

use crate::client::ShimClient;
use crate::ledger::{DispatchedPromptRecord, ShimControlResponseRecord, ShimWriteStatusEntry};

/// Hard upper bound (4 MiB) for a serialized [`ShimSpawnSpec`] read from stdin.
pub const MAX_SHIM_SPEC_BYTES: usize = 4 * 1024 * 1024;

/// Maximum buffered bytes for a single newline-delimited line (64 MiB) to prevent OOM on runaway
/// binary output lacking newlines.
pub(crate) const MAX_LINE_BYTES: usize = 64 * 1024 * 1024;

const LINE_BUFFER_SHRINK_THRESHOLD: usize = 64 * 1024;
const LINE_BUFFER_SHRINK_TARGET: usize = 8 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ShimMode {
    Stdio,
    Pty { cols: u16, rows: u16 },
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShimSpawnSpec {
    #[serde(default)]
    pub sandbox: Option<orbit_protocol::SandboxPolicy>,
    #[serde(default)]
    pub egress_proxy_url: Option<String>,
    pub shim_id: String,
    pub mode: ShimMode,
    pub program: String,
    pub args: Vec<String>,
    pub cwd: PathBuf,
    pub env: HashMap<String, String>,
    /// Optional private ephemeral files (such as `0600` Claude MCP configs) owned by this shim
    /// generation and unlinked right after the managed child process actually exits.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cleanup_paths: Vec<PathBuf>,
}

impl std::fmt::Debug for ShimSpawnSpec {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ShimSpawnSpec")
            .field("shim_id", &self.shim_id)
            .field("mode", &self.mode)
            .field("sandbox", &self.sandbox.as_ref().map(|p| p.mode))
            .finish_non_exhaustive()
    }
}

fn path_contains_nul(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        path.as_os_str().as_bytes().contains(&0)
    }
    #[cfg(not(unix))]
    {
        path.to_string_lossy().as_bytes().contains(&0)
    }
}

pub(crate) fn validate_spawn_spec(spec: &ShimSpawnSpec) -> Result<(), ShimError> {
    if spec.program.trim().is_empty() {
        return Err(ShimError::InvalidSpec(
            "shim program must not be empty".into(),
        ));
    }
    if spec.program.as_bytes().contains(&0) {
        return Err(ShimError::InvalidSpec(
            "shim program must not contain NUL bytes".into(),
        ));
    }
    if path_contains_nul(&spec.cwd) {
        return Err(ShimError::InvalidSpec(
            "shim cwd must not contain NUL bytes".into(),
        ));
    }
    for arg in &spec.args {
        if arg.as_bytes().contains(&0) {
            return Err(ShimError::InvalidSpec(
                "shim args must not contain NUL bytes".into(),
            ));
        }
    }
    for (k, v) in &spec.env {
        if k.is_empty() || k.as_bytes().contains(&0) || k.contains('=') {
            return Err(ShimError::InvalidSpec(
                "shim env key must be non-empty and must not contain NUL or '='".into(),
            ));
        }
        if v.as_bytes().contains(&0) {
            return Err(ShimError::InvalidSpec(
                "shim env value must not contain NUL bytes".into(),
            ));
        }
    }
    for path in &spec.cleanup_paths {
        if path_contains_nul(path) {
            return Err(ShimError::InvalidSpec(
                "shim cleanup_paths must not contain NUL bytes".into(),
            ));
        }
    }
    Ok(())
}

/// Read and parse a [`ShimSpawnSpec`] JSON payload from an arbitrary reader (capped at [`MAX_SHIM_SPEC_BYTES`]).
pub fn read_spawn_spec_from_reader<R: Read>(reader: R) -> Result<ShimSpawnSpec, ShimError> {
    let mut buf = Vec::new();
    reader
        .take(MAX_SHIM_SPEC_BYTES as u64 + 1)
        .read_to_end(&mut buf)?;
    if buf.len() > MAX_SHIM_SPEC_BYTES {
        return Err(ShimError::InvalidSpec(format!(
            "shim spawn spec exceeds {MAX_SHIM_SPEC_BYTES} byte limit"
        )));
    }
    serde_json::from_slice::<ShimSpawnSpec>(&buf).map_err(ShimError::Json)
}

/// Read and parse a [`ShimSpawnSpec`] JSON payload piped over `stdin` into `orbit shim`.
pub fn read_spawn_spec_from_stdin() -> Result<ShimSpawnSpec, ShimError> {
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        return Err(ShimError::InvalidSpec(
            "shim spawn spec must be piped via stdin".into(),
        ));
    }
    read_spawn_spec_from_reader(stdin.lock())
}

/// Three-state outcome returned by [`crate::reattach_existing_shim_after`] so callers NEVER kill or
/// replace a surviving shim process that is transiently busy (R18-01).
#[allow(clippy::large_enum_variant)]
pub enum ShimReattachOutcome {
    /// Successfully attached to the surviving shim.
    Attached(ShimClient),
    /// Shim socket or recorded process is still alive but handshake timed out / was transiently
    /// busy; callers MUST preserve the process, PID, and `shim_cursor_generation` and retry later.
    AliveButBusy(String),
    /// Confirmed dead (socket missing/`ConnectionRefused`/`NotFound` and recorded PID gone).
    ConfirmedDead,
}

/// Frame exchanged over the Unix Domain Socket between `orbit daemon` and `orbit shim`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ShimFrame {
    // Daemon -> Shim (Stdio)
    WriteStdin {
        line: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        idempotency_key: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        /// Optional correlation token requesting an explicit `WriteStdinAck` after `orbit-shim`
        /// finishes `child_stdin.write_all` + `flush` (R21-02).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        write_ack_id: Option<String>,
        /// Optional opaque metadata stored alongside `idempotency_key` in the shim write ledger
        /// (e.g. canonical permission decision `"allow"`/`"deny"` for crash recovery; R22-04).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        decision_meta: Option<String>,
        /// Optional stable per-`(shim_instance_id, op_id, sub_index, rpc_key)` idempotency key
        /// for runtime control writes (`R39-02` / `R40-01`). Persisted `0600` for the shim
        /// lifetime after `child_stdin.write_all + flush` succeeds so crash-before-write recovery is
        /// exact-once even beyond the 65,536 in-memory window.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        control_write_id: Option<String>,
        /// Optional stable control RPC key (`n:<id>` / `ctrl_<id>`) paired with `control_write_id`
        /// so `orbit-shim` captures and persists the matching peer stdout control response (`0600`)
        /// until `orbit-daemon` commits SQLite and acknowledges reclamation (`R40-03`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        control_rpc_key: Option<String>,
    },
    // Daemon -> Shim (PTY)
    PtyInput {
        data_b64: String,
    },
    PtyResize {
        cols: u16,
        rows: u16,
    },
    // Daemon -> Shim (Lifecycle)
    Kill,
    // Daemon -> Shim (Cursor-aware Stdio attach handshake)
    Attach {
        #[serde(default)]
        after_seq: Option<u64>,
    },
    // Daemon -> Shim (Persistent confirmation allowing shim to reclaim unacked prompt details; R18-05)
    AckDispatched {
        #[serde(default)]
        message_ids: Vec<String>,
    },
    // Daemon -> Shim (Exact per-key delivery query covering unacked records beyond the 4,096 snapshot; R18-05)
    QueryDispatched {
        #[serde(default)]
        message_ids: Vec<String>,
    },
    // Daemon -> Shim (Non-blocking per-key idempotent write status query; R22-03 / R22-04 / R25-01)
    QueryWriteStatus {
        #[serde(default)]
        idempotency_keys: Vec<String>,
        /// Optional correlation token for in-band queries over an already-attached UDS connection
        /// (R25-01). One-shot queries over a fresh connection omit this field.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
    },
    // Daemon -> Shim (In-band / one-shot query of persisted peer control responses; R40-03)
    QueryControlResponses {
        #[serde(default)]
        rpc_keys: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
    },
    // Daemon -> Shim (Reclaim persisted peer control responses strictly after SQLite commit; R40-03 / R41-04)
    AckControlResponses {
        #[serde(default)]
        rpc_keys: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
    },

    // Shim -> Daemon (Cursor-aware Stdio attach acknowledgement)
    AttachAck {
        latest_seq: u64,
        #[serde(default, skip_serializing_if = "is_zero_u64")]
        earliest_buffered_seq: u64,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        dispatched_prompts: Vec<DispatchedPromptRecord>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        prompt_tracking: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        tracking_truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        evicted_through_seq: Option<u64>,
        /// Negotiated capability: shim emits `WriteStdinAck` after real `child_stdin` write+flush (R22-05).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        write_stdin_ack_supported: bool,
        /// Negotiated capability: shim tracks per-key write ledger (`InFlight`/`Delivered`/`Failed`)
        /// and serves `QueryWriteStatus` (R22-03 / R22-04 / R22-05).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        write_idempotency_supported: bool,
        /// Globally unique physical shim process instance identity (R27-03).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shim_instance_id: Option<String>,
        /// Optional path to this shim's post-exit authoritative ledger snapshot (written strictly
        /// after child exit if unacknowledged prompts remain; R27-03).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        exit_ledger_path: Option<String>,
        /// Authoritative set of stable `control_write_id` keys physically delivered (or in-flight)
        /// to `child_stdin` by this physical shim instance (`R39-02`).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        dispatched_control_ids: Vec<String>,
        /// Negotiated capability: shim deduplicates `control_write_id` writes and reports
        /// authoritative `dispatched_control_ids` in `AttachAck` (`R39-02`).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        control_tracking: bool,
    },
    // Shim -> Daemon (Exact per-key delivery query reply; R18-05)
    QueryDispatchedAck {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        dispatched_prompts: Vec<DispatchedPromptRecord>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        prompt_tracking: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        tracking_truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        evicted_through_seq: Option<u64>,
        /// Globally unique physical shim process instance identity (R27-03).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shim_instance_id: Option<String>,
    },
    // Shim -> Daemon (Idempotent write ledger query reply; R22-03 / R22-04 / R25-01)
    QueryWriteStatusAck {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        entries: Vec<ShimWriteStatusEntry>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        supported: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
        /// Globally unique physical shim process instance identity (R27-03).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shim_instance_id: Option<String>,
    },
    // Shim -> Daemon (Persisted peer control responses query reply; R40-03)
    QueryControlResponsesAck {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        responses: Vec<ShimControlResponseRecord>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        supported: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        ledger_error: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shim_instance_id: Option<String>,
    },
    // Shim -> Daemon (Confirmed reclamation reply for `AckControlResponses`; R41-04)
    AckControlResponsesAck {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        acked_rpc_keys: Vec<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        ledger_error: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shim_instance_id: Option<String>,
    },
    // Shim -> Daemon (Confirmed child_stdin write receipt; R21-02 / R22-01 / R22-03)
    WriteStdinAck {
        write_ack_id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        already_delivered: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        confirmed_failed: bool,
    },
    // Shim -> Daemon (Stdio)
    StdoutLine {
        line: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        seq: Option<u64>,
    },
    StderrLine {
        line: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        seq: Option<u64>,
    },
    // Shim -> Daemon (PTY)
    PtySnapshot {
        data_b64: String,
    },
    PtyOutput {
        data_b64: String,
    },
    // Shim -> Daemon (Lifecycle)
    Exited {
        code: Option<i32>,
    },
}

fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

impl ShimFrame {
    pub fn seq(&self) -> Option<u64> {
        match self {
            ShimFrame::StdoutLine { seq, .. } | ShimFrame::StderrLine { seq, .. } => *seq,
            _ => None,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ShimError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid shim spawn spec: {0}")]
    InvalidSpec(String),
    #[error("pty error: {0}")]
    Pty(String),
    #[error("shim socket did not become ready in time: {0}")]
    ReadyTimeout(PathBuf),
    #[error("shim channel closed")]
    ChannelClosed,
    #[error("shim confirmed child stdin write failed: {0}")]
    ConfirmedWriteFailed(String),
    #[error("timed out awaiting child stdin write confirmation from shim: {0}")]
    WriteAckTimedOut(String),
    #[error("surviving shim does not support confirmed pipe write acks: {0}")]
    WriteAckUnsupported(String),
}

pub(crate) async fn write_shim_frame<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    frame: &ShimFrame,
) -> bool {
    let Ok(mut encoded) = serde_json::to_string(frame) else {
        return true;
    };
    encoded.push('\n');
    writer.write_all(encoded.as_bytes()).await.is_ok()
}

/// Policy applied when a single line exceeds `max_line_bytes` without seeing `b'\n'`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LineOverflowPolicy {
    /// Emit the buffered bytes as a chunked line (for child stdout/stderr text streams).
    SplitChunk,
    /// Discard bytes until the next `b'\n'` (for JSON protocol frames where partial chunks cannot parse).
    DiscardUntilNewline,
}

/// Linear-time (`O(N)`) newline scanner with zero per-line `Vec::drain` memmoves and a hard
/// per-line memory cap (`MAX_LINE_BYTES`).
pub(crate) struct LineBuffer {
    buf: Vec<u8>,
    read_pos: usize,
    scan_pos: usize,
    max_line_bytes: usize,
    overflow_policy: LineOverflowPolicy,
    discarding_oversized: bool,
}

impl LineBuffer {
    pub(crate) fn new(overflow_policy: LineOverflowPolicy) -> Self {
        Self::with_initial_and_cap(Vec::new(), MAX_LINE_BYTES, overflow_policy)
    }

    pub(crate) fn with_initial(initial: Vec<u8>, overflow_policy: LineOverflowPolicy) -> Self {
        Self::with_initial_and_cap(initial, MAX_LINE_BYTES, overflow_policy)
    }

    pub(crate) fn with_initial_and_cap(
        initial: Vec<u8>,
        max_line_bytes: usize,
        overflow_policy: LineOverflowPolicy,
    ) -> Self {
        Self {
            buf: initial,
            read_pos: 0,
            scan_pos: 0,
            max_line_bytes: max_line_bytes.max(1),
            overflow_policy,
            discarding_oversized: false,
        }
    }

    pub(crate) fn push_chunk(&mut self, chunk: &[u8]) {
        self.buf.extend_from_slice(chunk);
    }

    /// Extract all complete `\n`-delimited lines (stripping trailing `\r`), invoking `on_line` for
    /// each line slice without per-line copies or memmoves. Shifts/clears the buffer at most ONCE
    /// per call. Returns `false` if `on_line` returned `false` to stop early.
    pub(crate) fn drain_lines<F>(&mut self, mut on_line: F) -> bool
    where
        F: FnMut(&[u8]) -> bool,
    {
        let mut keep_going = true;
        loop {
            if let Some(rel) = self.buf[self.scan_pos..].iter().position(|&b| b == b'\n') {
                let nl = self.scan_pos + rel;
                let line_start = self.read_pos;
                self.read_pos = nl + 1;
                self.scan_pos = nl + 1;
                if self.discarding_oversized {
                    self.discarding_oversized = false;
                    continue;
                }
                let mut line_end = nl;
                if line_end > line_start && self.buf[line_end - 1] == b'\r' {
                    line_end -= 1;
                }
                if !on_line(&self.buf[line_start..line_end]) {
                    keep_going = false;
                    break;
                }
            } else {
                self.scan_pos = self.buf.len();
                if self.discarding_oversized {
                    self.buf.clear();
                    self.read_pos = 0;
                    self.scan_pos = 0;
                    break;
                }
                let buffered_len = self.buf.len().saturating_sub(self.read_pos);
                if buffered_len >= self.max_line_bytes {
                    match self.overflow_policy {
                        LineOverflowPolicy::SplitChunk => {
                            let line_start = self.read_pos;
                            let line_end = self.buf.len();
                            keep_going = on_line(&self.buf[line_start..line_end]);
                            self.buf.clear();
                            self.read_pos = 0;
                            self.scan_pos = 0;
                        }
                        LineOverflowPolicy::DiscardUntilNewline => {
                            self.discarding_oversized = true;
                            self.buf.clear();
                            self.read_pos = 0;
                            self.scan_pos = 0;
                        }
                    }
                }
                break;
            }
        }
        self.compact();
        keep_going
    }

    /// Flush any non-empty trailing partial line at EOF.
    pub(crate) fn drain_eof_remainder<F>(&mut self, mut on_line: F)
    where
        F: FnMut(&[u8]),
    {
        if !self.discarding_oversized && self.read_pos < self.buf.len() {
            let mut end = self.buf.len();
            if end > self.read_pos && self.buf[end - 1] == b'\r' {
                end -= 1;
            }
            if end > self.read_pos {
                on_line(&self.buf[self.read_pos..end]);
            }
        }
        self.buf.clear();
        self.read_pos = 0;
        self.scan_pos = 0;
        self.discarding_oversized = false;
    }

    fn compact(&mut self) {
        if self.read_pos == 0 {
            if self.buf.is_empty() && self.buf.capacity() > LINE_BUFFER_SHRINK_THRESHOLD {
                self.buf.shrink_to(LINE_BUFFER_SHRINK_TARGET);
            }
            return;
        }
        if self.read_pos >= self.buf.len() {
            self.buf.clear();
            self.read_pos = 0;
            self.scan_pos = 0;
            if self.buf.capacity() > LINE_BUFFER_SHRINK_THRESHOLD {
                self.buf.shrink_to(LINE_BUFFER_SHRINK_TARGET);
            }
        } else {
            let rem = self.buf.len() - self.read_pos;
            self.buf.copy_within(self.read_pos.., 0);
            self.buf.truncate(rem);
            self.scan_pos = self.scan_pos.saturating_sub(self.read_pos);
            self.read_pos = 0;
        }
    }
}
