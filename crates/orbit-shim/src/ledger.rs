//! Outbound prompt tracking, idempotent write ledgers, `0600` control-write & self-sealed
//! control-response disk ledgers, post-exit ledger snapshots, and unified [`ShimLedgerState`].
//!
//! Unifying `DispatchedPromptLog`, `WriteIdempotencyLedger`, `ControlWriteDiskLedger`, and
//! `child_stdin_broken` behind a single [`ShimLedgerState`] mutex structurally eliminates any
//! possibility of AB-BA mutex deadlocks between child exit, `Attach`, `WriteStdin`, and
//! `QueryWriteStatus` (both out-of-band and in-band).

use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use tokio::sync::oneshot;

use crate::process::generate_shim_session_marker;
use crate::transport::ENDPOINT_TMP_SEQ;
#[cfg(unix)]
use crate::transport::current_unix_uid;
use crate::{atomic_replace_file, reject_if_symlink};

/// Outbound prompt write recorded by a surviving stdio `orbit-shim` process so repeated writes
/// for the same stable `message_id` never duplicate `child_stdin` delivery and cold-reattaching
/// daemons can reconcile already-written prompts before rehydrating deferred queues (R16-01).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DispatchedPromptRecord {
    pub message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default)]
    pub dispatched_after_seq: u64,
}

/// Snapshot returned by [`crate::ShimClient::query_reattach_state`] during cold reattach
/// reconciliation (R16-01 / R16-03 / R17-01 / R17-02 / R17-03).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimReattachState {
    pub latest_seq: Option<u64>,
    /// Earliest stdout/stderr frame sequence still retained in the surviving shim's replay ring
    /// buffer (`0` when the ring buffer is empty or reported by a pre-R17 shim) (R17-01).
    pub earliest_buffered_seq: u64,
    pub dispatched_prompts: Vec<DispatchedPromptRecord>,
    /// True ONLY when the surviving shim's serial stdin writer completed a FIFO sync barrier and
    /// produced an authoritative snapshot of all accepted outbound prompts (R16-01 / R17-03).
    pub prompt_tracking: bool,
    /// True when the surviving shim evicted at least one older record from its bounded
    /// `dispatched_prompts` snapshot window; absence from `dispatched_prompts` MUST NOT be treated
    /// as authoritative "never dispatched" proof when `tracking_truncated == true` (R17-02).
    pub tracking_truncated: bool,
    /// Highest `dispatched_after_seq` among any evicted `dispatched_prompts` snapshot entries
    /// (R17-02).
    pub evicted_through_seq: Option<u64>,
    /// True when the surviving shim supports confirmed `WriteStdinAck` child-pipe receipts (R22-05).
    pub write_stdin_ack_supported: bool,
    /// True when the surviving shim supports idempotent write deduplication and `QueryWriteStatus`
    /// ledger queries (R22-03 / R22-04 / R22-05).
    pub write_idempotency_supported: bool,
    /// Globally unique physical shim process instance identity generated at `run_stdio_shim`
    /// startup so a freshly spawned shim process can NEVER inherit an older generation's identity
    /// or use its empty ledger as negative proof to cancel an older shim's intent (R27-03).
    pub shim_instance_id: Option<String>,
    /// Optional path to the `0600` authoritative exit-ledger snapshot written by this physical
    /// shim strictly AFTER its supervised child exits with unacknowledged prompts (R27-03).
    pub exit_ledger_path: Option<String>,
    /// Authoritative set of stable `control_write_id` keys physically written (or actively
    /// in-flight) to `child_stdin` by this physical shim instance (`R39-02`).
    pub dispatched_control_ids: Vec<String>,
    /// True when the surviving shim supports `control_write_id` idempotent deduplication and
    /// authoritative `dispatched_control_ids` reporting in `AttachAck` (`R39-02`).
    pub control_tracking: bool,
}

/// Authoritative write status reported by a surviving stdio `orbit-shim` generation for a stable
/// `idempotency_key` (e.g. `perm:{request_id}` or `u_...` / `u_q_...`) (R22-03 / R22-04).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum ShimWriteStatus {
    /// Status could not be authoritatively proved (legacy shim, disk ledger I/O error, or
    /// non-control key absent from bounded memory). Callers MUST fail closed and NEVER duplicate.
    Unknown,
    /// Authoritatively proved absent from BOTH the live in-memory window AND the complete intact
    /// physical-instance `0600` control write ledger (`R40-01`). Only this variant (or `Failed`)
    /// authorizes crash-before-write control resend.
    NotDelivered,
    InFlight {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        meta: Option<String>,
        /// Set when the writer is about to release the NDJSON terminator. A reply can
        /// arrive during this interval, before the pipe write receipt is recorded.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        terminator_started: bool,
    },
    Delivered {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        meta: Option<String>,
        /// Highest stdout/stderr shim frame sequence emitted BEFORE this write's NDJSON
        /// terminator `b'\n'` was delivered to `child_stdin` (after the body write completed and
        /// synchronized with `child_stdout`, R24-02 / R25-03). Frames with
        /// `frame_seq <= dispatched_after_seq` causally preceded this prompt and MUST NOT be
        /// attributed to it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dispatched_after_seq: Option<u64>,
        /// Highest stdout/stderr shim frame sequence observed right AFTER the NDJSON terminator
        /// `b'\n'` and `flush()` completed (R25-03).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dispatched_completed_after_seq: Option<u64>,
    },
    Failed {
        error: String,
    },
}

/// Persisted `0600` peer runtime-control response captured directly by `orbit-shim` on stdout so
/// neither offline child exit (`exit 0`) nor 256-frame replay-ring eviction can lose a confirmed
/// control response before `orbit-daemon` commits it to SQLite (`R40-03`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ShimControlResponseRecord {
    pub version: u32,
    pub shim_instance_id: String,
    pub control_write_id: String,
    pub control_rpc_key: String,
    pub frame_seq: u64,
    pub raw_response_json: String,
}

/// Result returned by [`crate::ShimClient::query_control_responses_in_band`] (`R40-03`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimControlResponseQueryResult {
    pub responses: Vec<ShimControlResponseRecord>,
    pub supported: bool,
    pub ledger_error: bool,
    pub shim_instance_id: Option<String>,
}

/// Per-key entry returned in [`crate::ShimFrame::QueryWriteStatusAck`] (R22-03 / R22-04).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ShimWriteStatusEntry {
    pub idempotency_key: String,
    pub status: ShimWriteStatus,
}

/// Result returned by [`crate::ShimClient::query_write_status`] (R22-03 / R22-04 / R22-05 / R27-03).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimWriteStatusQueryResult {
    pub entries: Vec<ShimWriteStatusEntry>,
    pub supported: bool,
    /// Physical `shim_instance_id` reported by the responding shim process (R27-03).
    pub shim_instance_id: Option<String>,
}

/// Snapshot returned by [`crate::ShimClient::query_dispatched_prompts`] when verifying specific
/// stable `idempotency_key`s against a surviving shim generation (including unacknowledged records
/// whose entries aged out of the 4,096 `AttachAck` snapshot window) (R18-05 / R27-03).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimDispatchedQueryState {
    pub dispatched_prompts: Vec<DispatchedPromptRecord>,
    /// True ONLY when the surviving shim's serial stdin writer completed the unified FIFO sync
    /// barrier within deadline (R18-01 / R18-05).
    pub prompt_tracking: bool,
    pub tracking_truncated: bool,
    pub evicted_through_seq: Option<u64>,
    /// Physical `shim_instance_id` reported by the responding shim process (R27-03).
    pub shim_instance_id: Option<String>,
}

/// Authoritative final write-ledger snapshot persisted atomically (`0600`) by `run_stdio_shim`
/// strictly AFTER its managed child process exits with at least one unacknowledged outbound prompt
/// (R27-03). Never exists while the shim is alive, and verified by physical `shim_instance_id` +
/// UID/symlink checks before offline recovery consumes and unlinks it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ShimExitLedgerSnapshot {
    pub version: u32,
    pub shim_instance_id: String,
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub latest_seq: u64,
    #[serde(default)]
    pub dispatched_prompts: Vec<DispatchedPromptRecord>,
    #[serde(default)]
    pub write_entries: Vec<ShimWriteStatusEntry>,
}

/// Deterministic filename for a physical shim's exit-ledger snapshot inside `dir` (R27-03).
pub fn exit_ledger_file_path(dir: &Path, shim_instance_id: &str) -> PathBuf {
    let clean: String = shim_instance_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
        .collect();
    dir.join(format!(".orbit-shim-exit-{clean}.json"))
}

pub(crate) fn write_exit_ledger_atomic(path: &Path, snap: &ShimExitLedgerSnapshot) {
    let Some(parent) = path.parent() else {
        return;
    };
    if !parent.is_dir() {
        return;
    }
    if reject_if_symlink(path).is_err() {
        return;
    }
    let Ok(bytes) = serde_json::to_vec(snap) else {
        return;
    };
    let tmp = parent.join(format!(
        ".orbit-shim-exit-tmp-{}-{}.json",
        std::process::id(),
        ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let mut opts = std::fs::OpenOptions::new();
    opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let Ok(mut file) = opts.open(&tmp) else {
        return;
    };
    if crate::private::harden_new_file(&tmp).is_err()
        || file.write_all(&bytes).is_err()
        || file.sync_all().is_err()
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    drop(file);
    if atomic_replace_file(&tmp, path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// Reads and verifies a `ShimExitLedgerSnapshot` on disk, strictly checking non-symlink regular
/// file ownership (Unix UID match) and exact physical `shim_instance_id` equality (R27-03).
pub fn read_verified_exit_ledger(
    path: &Path,
    expected_shim_instance_id: &str,
) -> Option<ShimExitLedgerSnapshot> {
    reject_if_symlink(path).ok()?;
    let expected = expected_shim_instance_id.trim();
    if expected.is_empty() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::symlink_metadata(path).ok()?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return None;
        }
        let my_uid = current_unix_uid().ok()?;
        if meta.uid() != my_uid {
            return None;
        }
    }
    #[cfg(not(unix))]
    {
        let meta = std::fs::symlink_metadata(path).ok()?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return None;
        }
    }
    let raw = std::fs::read_to_string(path).ok()?;
    let snap = serde_json::from_str::<ShimExitLedgerSnapshot>(&raw).ok()?;
    if snap.shim_instance_id.trim() != expected {
        return None;
    }
    Some(snap)
}

/// Best-effort removal of a consumed or stale shim exit-ledger snapshot file (R27-03).
pub fn remove_exit_ledger(path: &Path) {
    let _ = std::fs::remove_file(path);
}

/// Deterministic filename for a live physical shim's `0600` control-write ledger (`R39-02` / `R40-01`).
pub fn control_write_ledger_file_path(dir: &Path, shim_instance_id: &str) -> PathBuf {
    let clean: String = shim_instance_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
        .collect();
    dir.join(format!(".orbit-shim-ctrl-{clean}.log"))
}

/// Deterministic filename for a physical shim's persistent `0600` control-response ledger (`R40-03`).
/// Unlike `control_write_ledger_file_path`, this file is NEVER deleted on child exit while
/// unacknowledged control responses remain; `orbit-daemon` reclaims it strictly AFTER SQLite commit.
pub fn control_response_ledger_file_path(dir: &Path, shim_instance_id: &str) -> PathBuf {
    let clean: String = shim_instance_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
        .collect();
    dir.join(format!(".orbit-shim-ctrl-resp-{clean}.jsonl"))
}

/// Extracts the stable `rpc_key` embedded in a 5-segment `control_write_id`
/// (`ctrl:<shim_instance_id>:<op_id>:<sub_index>:<rpc_key>`).
pub fn parse_rpc_key_from_control_write_id(control_write_id: &str) -> Option<String> {
    let mut parts = control_write_id.trim().splitn(5, ':');
    let prefix = parts.next()?;
    let _inst = parts.next()?;
    let _op_id = parts.next()?;
    let _sub_idx = parts.next()?;
    let rpc_key = parts.next()?.trim();
    if prefix == "ctrl" && !rpc_key.is_empty() {
        Some(rpc_key.to_string())
    } else {
        None
    }
}

/// Parses a single child stdout JSON line for a real peer runtime-control response across:
/// - Claude native (`control_response` with `response.request_id`),
/// - Pi RPC (`response` with `id = "pi_cmd_<num>"`), and
/// - JSON-RPC 2.0 ACP / Antigravity (`id` integer + `result`/`error` without `result.stopReason`).
///
/// Returns `Some((rpc_key, response_error))` where `response_error == None` indicates success.
pub fn extract_control_rpc_response_from_stdout_line(
    line: &str,
) -> Option<(String, Option<String>)> {
    let trimmed = line.trim();
    if !trimmed.starts_with('{') {
        return None;
    }
    let val: serde_json::Value = serde_json::from_str(trimmed).ok()?;
    let msg_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    if msg_type == "control_response" {
        let resp = val.get("response")?;
        let req_id = resp
            .get("request_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())?;
        let subtype = resp
            .get("subtype")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let err = if subtype == "success" {
            None
        } else {
            let msg = resp
                .get("error")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("claude control_response error (subtype={subtype})"));
            Some(msg)
        };
        return Some((req_id.to_string(), err));
    }
    if msg_type == "response"
        && let Some(id_str) = val.get("id").and_then(|v| v.as_str())
        && let Some(rest) = id_str.strip_prefix("pi_cmd_")
        && let Ok(num) = rest.parse::<i64>()
    {
        let ok = val
            .get("success")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let err = if ok {
            None
        } else {
            let msg = val
                .get("error")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| "pi control RPC rejected".into());
            Some(msg)
        };
        return Some((format!("n:{num}"), err));
    }
    if let Some(id_val) = val.get("id")
        && let Some(id_num) = id_val.as_i64()
        && val.pointer("/result/stopReason").is_none()
    {
        if let Some(err_val) = val.get("error") {
            let code = err_val.get("code").and_then(|v| v.as_i64());
            let msg = err_val
                .get("message")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| err_val.to_string());
            let detail = err_val
                .get("data")
                .filter(|v| !v.is_null())
                .and_then(|data| match data {
                    serde_json::Value::String(s) => {
                        let t = s.trim();
                        (!t.is_empty()).then(|| t.to_string())
                    }
                    serde_json::Value::Object(map) => {
                        ["details", "detail", "reason", "error", "message"]
                            .iter()
                            .find_map(|k| {
                                map.get(*k)
                                    .and_then(|v| v.as_str())
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                    .map(ToOwned::to_owned)
                            })
                    }
                    _ => None,
                })
                .map(|d| {
                    if d.chars().count() <= 240 {
                        d
                    } else {
                        let mut out: String = d.chars().take(240).collect();
                        out.push('…');
                        out
                    }
                });
            let combined = match detail {
                Some(d) if !msg.to_ascii_lowercase().contains(&d.to_ascii_lowercase()) => {
                    format!("{msg}: {d}")
                }
                _ => msg,
            };
            let formatted = match code {
                Some(c) => format!("control rejected ({c}): {combined}"),
                None => format!("control rejected: {combined}"),
            };
            return Some((format!("n:{id_num}"), Some(formatted)));
        }
        if val.get("result").is_some() {
            return Some((format!("n:{id_num}"), None));
        }
    }
    None
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum ControlResponseLedgerFrame {
    Record {
        record: ShimControlResponseRecord,
    },
    Seal {
        version: u32,
        record_count: u64,
        payload_bytes: u64,
        payload_sha256: String,
    },
}

fn sha256_hex_digest(digest: [u8; 32]) -> String {
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

pub(crate) fn sha256_hex_bytes(data: &[u8]) -> String {
    use sha2::Digest as _;
    sha256_hex_digest(sha2::Sha256::digest(data).into())
}

fn merge_control_response_record(
    records: &mut Vec<ShimControlResponseRecord>,
    rec: ShimControlResponseRecord,
) {
    if let Some(existing) = records
        .iter_mut()
        .find(|r| r.control_rpc_key.trim() == rec.control_rpc_key.trim())
    {
        if rec.frame_seq >= existing.frame_seq {
            *existing = rec;
        }
    } else {
        records.push(rec);
    }
}

/// Serializes `records` plus a mandatory trailing self-seal frame into a single atomic JSONL
/// payload (`R42-03`). Every record line is covered verbatim by `(record_count, payload_bytes,
/// payload_sha256)`.
fn encode_self_sealed_control_response_jsonl(
    records: &[ShimControlResponseRecord],
) -> std::io::Result<String> {
    if records.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "cannot encode empty self-sealed control-response ledger",
        ));
    }
    let mut payload = String::new();
    for rec in records {
        let line = serde_json::to_string(&ControlResponseLedgerFrame::Record {
            record: rec.clone(),
        })
        .map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("serialize control-response record failed: {e}"),
            )
        })?;
        payload.push_str(&line);
        payload.push('\n');
    }
    let payload_bytes = payload.len() as u64;
    let payload_sha256 = sha256_hex_bytes(payload.as_bytes());
    let seal_line = serde_json::to_string(&ControlResponseLedgerFrame::Seal {
        version: 1,
        record_count: records.len() as u64,
        payload_bytes,
        payload_sha256,
    })
    .map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("serialize control-response self-seal failed: {e}"),
        )
    })?;
    payload.push_str(&seal_line);
    payload.push('\n');
    Ok(payload)
}

/// Atomically writes a single-file `0600` self-sealed control-response JSONL ledger via
/// `create_new(.tmp) + write_all + sync_all + rename + dir sync_all`, or removes `path` when
/// `records` is empty (`R42-03`). Eliminates the two-file `.seal` split-brain commit window.
pub(crate) fn write_self_sealed_control_response_ledger_0600(
    path: &Path,
    records: &[ShimControlResponseRecord],
) -> std::io::Result<()> {
    #[cfg(windows)]
    reject_if_symlink(path)?;
    if let Ok(meta) = std::fs::symlink_metadata(path)
        && (meta.file_type().is_symlink() || !meta.is_file())
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "refusing symlink or non-file control-response ledger path",
        ));
    }
    if records.is_empty() {
        // R44-04: ALWAYS unlink & durably sync any legacy `.seal` BEFORE deleting `path` so a
        // transient `.seal` removal error can NEVER create a self-inflicted orphaned `.seal`.
        let legacy_seal = legacy_control_response_seal_path(path);
        match std::fs::remove_file(&legacy_seal) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        #[cfg(unix)]
        if let Some(parent) = legacy_seal.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        match std::fs::remove_file(path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        #[cfg(unix)]
        if let Some(parent) = path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        return Ok(());
    }
    let encoded = encode_self_sealed_control_response_jsonl(records)?;
    let mut tmp_os = path.as_os_str().to_os_string();
    tmp_os.push(format!(
        ".tmp.{}.{}",
        std::process::id(),
        generate_shim_session_marker()
    ));
    let tmp_path = PathBuf::from(tmp_os);
    let mut opts = std::fs::OpenOptions::new();
    opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp_path)?;
    if let Err(err) = crate::private::harden_new_file(&tmp_path)
        .and_then(|()| file.write_all(encoded.as_bytes()))
        .and_then(|()| file.sync_all())
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    if let Err(err) = atomic_replace_file(&tmp_path, path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    #[cfg(unix)]
    if let Some(parent) = path.parent()
        && let Ok(dir) = std::fs::File::open(parent)
    {
        let _ = dir.sync_all();
    }
    Ok(())
}

/// Parses a canonical `control_write_id` (`"ctrl:<shim_instance_id>:<op_id>:<sub_index>:<rpc_key>"`)
/// into `(shim_instance_id, op_id, sub_index, rpc_key)`, requiring non-empty segments and a
/// canonical non-negative base-10 `sub_index` (`R44-02`).
pub fn parse_control_write_id(cwid: &str) -> Option<(String, String, i64, String)> {
    let trimmed = cwid.trim();
    let rest = trimmed.strip_prefix("ctrl:")?;
    let mut parts = rest.splitn(4, ':');
    let inst = parts.next()?.trim();
    let op_id = parts.next()?.trim();
    let sub_str = parts.next()?.trim();
    let rpc_key = parts.next()?.trim();
    if inst.is_empty() || op_id.is_empty() || sub_str.is_empty() || rpc_key.is_empty() {
        return None;
    }
    if !sub_str.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let sub_index: i64 = sub_str.parse().ok()?;
    if sub_index < 0 {
        return None;
    }
    Some((
        inst.to_string(),
        op_id.to_string(),
        sub_index,
        rpc_key.to_string(),
    ))
}

fn validate_control_response_record_binding(
    path: Option<&Path>,
    rec: &ShimControlResponseRecord,
) -> std::io::Result<()> {
    let rk = rec.control_rpc_key.trim();
    let rec_inst = rec.shim_instance_id.trim();
    if rec.version != 1 || rec_inst.is_empty() || rk.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "invalid control-response ledger record fields",
        ));
    }
    if let Some(p) = path
        && let Some(exp_clean) = expected_clean_instance_from_response_ledger_path(p)
    {
        let rec_clean: String = rec_inst
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
            .collect();
        if rec_clean != exp_clean {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-response record shim_instance_id mismatch with file path",
            ));
        }
    }
    let parsed_rk =
        extract_control_rpc_response_from_stdout_line(&rec.raw_response_json).map(|(k, _)| k);
    if parsed_rk.as_deref() != Some(rk) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response record raw_response_json rpc_key mismatch",
        ));
    }
    let Some((cwid_inst, _cwid_op, _cwid_sub, cwid_rk)) =
        parse_control_write_id(&rec.control_write_id)
    else {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response record missing or malformed control_write_id",
        ));
    };
    if cwid_inst != rec_inst || cwid_rk != rk {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response record control_write_id operation/instance binding mismatch",
        ));
    }
    Ok(())
}

pub(crate) fn parse_control_response_jsonl_bytes(
    path: &Path,
    bytes: &[u8],
) -> std::io::Result<Vec<ShimControlResponseRecord>> {
    use sha2::Digest as _;
    if bytes.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "existing control-response ledger file is 0 bytes (truncated)",
        ));
    }
    if !bytes.ends_with(b"\n") {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response ledger missing trailing newline (truncated)",
        ));
    }
    let lines: Vec<&[u8]> = bytes.split_inclusive(|&b| b == b'\n').collect();
    if lines.len() < 2 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response ledger missing trailing seal frame or records",
        ));
    }
    let last_idx = lines.len() - 1;
    let mut out = Vec::with_capacity(last_idx);
    let mut actual_payload_bytes: u64 = 0;
    let mut payload_hasher = sha2::Sha256::new();
    for (idx, line_bytes) in lines.iter().enumerate() {
        let line_str = std::str::from_utf8(line_bytes).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("invalid utf8 in control-response ledger: {e}"),
            )
        })?;
        let Some(body) = line_str.strip_suffix('\n') else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "control-response ledger line missing newline",
            ));
        };
        if body.trim().is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "unexpected empty line in control-response ledger",
            ));
        }
        let frame: ControlResponseLedgerFrame = serde_json::from_str(body).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("corrupt control-response ledger frame: {e}"),
            )
        })?;
        if idx < last_idx {
            match frame {
                ControlResponseLedgerFrame::Record { record } => {
                    validate_control_response_record_binding(Some(path), &record)?;
                    actual_payload_bytes =
                        actual_payload_bytes.saturating_add(line_bytes.len() as u64);
                    payload_hasher.update(line_bytes);
                    out.push(record);
                }
                ControlResponseLedgerFrame::Seal { .. } => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "unexpected mid-file seal frame in control-response ledger",
                    ));
                }
            }
        } else {
            match frame {
                ControlResponseLedgerFrame::Seal {
                    version,
                    record_count,
                    payload_bytes,
                    payload_sha256,
                } => {
                    let actual_sha = sha256_hex_digest(payload_hasher.clone().finalize().into());
                    if version != 1
                        || record_count == 0
                        || record_count != out.len() as u64
                        || payload_bytes == 0
                        || payload_bytes != actual_payload_bytes
                        || payload_sha256.len() != 64
                        || payload_sha256 != actual_sha
                    {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "control-response ledger self-seal mismatch (truncated or modified)",
                        ));
                    }
                }
                ControlResponseLedgerFrame::Record { .. } => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "control-response ledger missing trailing seal frame",
                    ));
                }
            }
        }
    }
    if out.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "existing control-response ledger contains 0 valid records (truncated)",
        ));
    }
    Ok(out)
}

/// Legacy (pre-R42) companion `0600` integrity seal path (`<ledger_path>.seal`), retained solely
/// for strict upgrade verification, atomic migration, and orphaned-seal fail-closed protection
/// (`R43-02`). New writes NEVER create `.seal` files.
pub fn legacy_control_response_seal_path(ledger_path: &Path) -> PathBuf {
    let mut os = ledger_path.as_os_str().to_os_string();
    os.push(".seal");
    PathBuf::from(os)
}

fn read_legacy_control_response_seal_strict(
    seal_path: &Path,
) -> std::io::Result<(u64, u64, String)> {
    #[derive(Deserialize)]
    struct LegacySealOwned {
        version: u32,
        record_count: u64,
        byte_len: u64,
        sha256: String,
    }
    let meta = std::fs::symlink_metadata(seal_path)?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy control-response seal path is symlink or non-file",
        ));
    }
    let raw = std::fs::read_to_string(seal_path)?;
    let seal: LegacySealOwned = serde_json::from_str(raw.trim()).map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("corrupt legacy control-response seal: {e}"),
        )
    })?;
    if seal.version != 1
        || seal.record_count == 0
        || seal.byte_len == 0
        || seal.sha256.len() != 64
        || !seal.sha256.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "invalid legacy control-response seal fields",
        ));
    }
    Ok((seal.record_count, seal.byte_len, seal.sha256))
}

fn expected_clean_instance_from_response_ledger_path(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    let rest = name.strip_prefix(".orbit-shim-ctrl-resp-")?;
    let stem = rest.strip_suffix(".jsonl")?;
    let inst = stem.split(".spill-").next().unwrap_or(stem);
    (!inst.is_empty()).then(|| inst.to_string())
}

fn parse_legacy_raw_control_response_jsonl_bytes(
    path: &Path,
    bytes: &[u8],
) -> std::io::Result<Vec<ShimControlResponseRecord>> {
    if bytes.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "existing legacy control-response ledger file is 0 bytes (truncated)",
        ));
    }
    if !bytes.ends_with(b"\n") {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy control-response ledger missing trailing newline (truncated)",
        ));
    }
    let raw = std::str::from_utf8(bytes).map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("invalid utf8 in legacy control-response ledger: {e}"),
        )
    })?;
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "unexpected empty line in legacy control-response ledger",
            ));
        }
        let rec: ShimControlResponseRecord = serde_json::from_str(trimmed).map_err(|e| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("corrupt legacy control-response ledger record: {e}"),
            )
        })?;
        validate_control_response_record_binding(Some(path), &rec)?;
        out.push(rec);
    }
    if out.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "existing legacy control-response ledger contains 0 valid records (truncated)",
        ));
    }
    Ok(out)
}

/// Lists the primary and any overflow `.spill-*.jsonl` control-response ledger files belonging to
/// `shim_instance_id` inside `dir`, ALSO discovering any legacy orphaned `.jsonl.seal` files whose
/// data file is temporarily missing (`R40-03` / `R40-05` / `R41-05` / `R42-03` / `R43-02`).
/// Ignores `.tmp.` staging files. Distinguishes `NotFound` (empty) from real directory I/O errors.
pub fn list_control_response_ledger_files(
    dir: &Path,
    shim_instance_id: &str,
) -> std::io::Result<Vec<PathBuf>> {
    let clean: String = shim_instance_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
        .collect();
    if clean.is_empty() {
        return Ok(Vec::new());
    }
    let primary_name = format!(".orbit-shim-ctrl-resp-{clean}.jsonl");
    let spill_prefix = format!(".orbit-shim-ctrl-resp-{clean}.spill-");
    let entries = match std::fs::read_dir(dir) {
        Ok(it) => it,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let mut primary_found = None;
    let mut spills = BTreeSet::new();
    for entry_res in entries {
        let entry = entry_res?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.contains(".tmp.") {
            continue;
        }
        let logical_name = name_str.strip_suffix(".seal").unwrap_or(name_str);
        if logical_name == primary_name {
            primary_found = Some(dir.join(logical_name));
        } else if logical_name.starts_with(&spill_prefix) && logical_name.ends_with(".jsonl") {
            spills.insert(dir.join(logical_name));
        }
    }
    let mut out = Vec::new();
    if let Some(p) = primary_found {
        out.push(p);
    }
    out.extend(spills);
    Ok(out)
}

/// Strictly reads and verifies a single `0600` control-response ledger file (`R40-03` / `R40-05` /
/// `R41-05` / `R42-03` / `R43-02` / `R44-02` / `R44-03` / `R44-04`). Supports BOTH current
/// single-file self-sealed JSONL and legacy Round 42 `(raw JSONL + 0600 .seal)` upgrade pairs.
pub fn read_control_response_ledger_file_strict(
    path: &Path,
) -> std::io::Result<Vec<ShimControlResponseRecord>> {
    read_control_response_ledger_file_strict_with_validator(path, |_| Ok(()))
}

/// Strictly reads and verifies a single `0600` control-response ledger file, invoking
/// `validate_records(&records)?` BEFORE migrating any legacy `(raw + .seal)` pair, BEFORE removing
/// any `.seal`, and BEFORE returning `Ok(records)` (`R44-02` / `R44-03` / `R44-04`).
pub fn read_control_response_ledger_file_strict_with_validator<F>(
    path: &Path,
    mut validate_records: F,
) -> std::io::Result<Vec<ShimControlResponseRecord>>
where
    F: FnMut(&[ShimControlResponseRecord]) -> std::io::Result<()>,
{
    let seal_path = legacy_control_response_seal_path(path);
    #[cfg(windows)]
    {
        reject_if_symlink(path)?;
        reject_if_symlink(&seal_path)?;
    }
    let seal_exists = match std::fs::symlink_metadata(&seal_path) {
        Ok(_) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => return Err(e),
    };
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if seal_exists {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "legacy sealed control-response ledger file is missing (orphaned .seal)",
                ));
            }
            return Ok(Vec::new());
        }
        Err(e) => return Err(e),
    };
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control-response ledger path is symlink or non-file",
        ));
    }
    let bytes = std::fs::read(path)?;
    if !seal_exists {
        let records = parse_control_response_jsonl_bytes(path, &bytes)?;
        validate_records(&records)?;
        return Ok(records);
    }
    // (1) Interrupted migration tail: data is already valid single-file self-sealed JSONL ->
    // validate caller bindings AND propagate any non-`NotFound` `.seal` deletion failure
    // (`R44-02` / `R44-04`) so the self-sealed data file is NEVER deleted ahead of an
    // unremovable `.seal`!
    if let Ok(records) = parse_control_response_jsonl_bytes(path, &bytes) {
        validate_records(&records)?;
        match std::fs::remove_file(&seal_path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        #[cfg(unix)]
        if let Some(parent) = seal_path.parent()
            && let Ok(dir) = std::fs::File::open(parent)
        {
            let _ = dir.sync_all();
        }
        return Ok(records);
    }
    // (2) Authentic legacy Round 42 `(raw JSONL + 0600 .seal)` pair: verify `.seal`, raw records,
    // instance/op/RPC bindings, SHA-256/count/len (or legal forward-append prefix WITH exact
    // prefix record count `R44-03`), AND caller SQLite 6-tuple validation (`R44-02`) BEFORE
    // atomically migrating to single-file self-sealed JSONL!
    let (seal_count, seal_len, seal_sha) = read_legacy_control_response_seal_strict(&seal_path)?;
    let records = parse_legacy_raw_control_response_jsonl_bytes(path, &bytes)?;
    let actual_len = bytes.len() as u64;
    let actual_count = records.len() as u64;
    let actual_sha = sha256_hex_bytes(&bytes);
    let exact_match = actual_len == seal_len
        && actual_count == seal_count
        && actual_sha.eq_ignore_ascii_case(&seal_sha);
    let forward_append_match = !exact_match
        && actual_len > seal_len
        && actual_count > seal_count
        && usize::try_from(seal_len).ok().is_some_and(|prefix_len| {
            bytes.get(..prefix_len).is_some_and(|prefix| {
                prefix.ends_with(b"\n")
                    && sha256_hex_bytes(prefix).eq_ignore_ascii_case(&seal_sha)
                    && parse_legacy_raw_control_response_jsonl_bytes(path, prefix)
                        .is_ok_and(|prefix_recs| prefix_recs.len() as u64 == seal_count)
            })
        });
    if !exact_match && !forward_append_match {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy control-response ledger seal mismatch (truncated or modified)",
        ));
    }
    validate_records(&records)?;
    write_self_sealed_control_response_ledger_0600(path, &records)?;
    match std::fs::remove_file(&seal_path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    #[cfg(unix)]
    if let Some(parent) = seal_path.parent()
        && let Ok(dir) = std::fs::File::open(parent)
    {
        let _ = dir.sync_all();
    }
    Ok(records)
}

/// Atomically prunes acknowledged `rpc_keys` from a single self-sealed control-response ledger file
/// via ONE POSIX `rename` (or `remove_file` when empty so 0 bytes remain on disk). Strictly
/// refuses to modify or delete any unreadable, truncated, or seal-mismatched file, and leaves the
/// original self-sealed file 100% intact if `.seal` removal or atomic replacement fails (`R40-03` /
/// `R41-05` / `R42-03` / `R44-04`).
pub fn prune_control_response_ledger_file(
    path: &Path,
    acked_rpc_keys: &HashSet<String>,
) -> std::io::Result<()> {
    prune_control_response_ledger_file_with_validator(path, acked_rpc_keys, |_| Ok(()))
}

/// Like [`prune_control_response_ledger_file`], additionally requiring `validate_records` to pass
/// BEFORE migrating any legacy pair or modifying/deleting `path` (`R44-02` / `R44-04`).
pub fn prune_control_response_ledger_file_with_validator<F>(
    path: &Path,
    acked_rpc_keys: &HashSet<String>,
    validate_records: F,
) -> std::io::Result<()>
where
    F: FnMut(&[ShimControlResponseRecord]) -> std::io::Result<()>,
{
    if acked_rpc_keys.is_empty() {
        return Ok(());
    }
    let records = read_control_response_ledger_file_strict_with_validator(path, validate_records)?;
    if records.is_empty() {
        return Ok(());
    }
    let remaining: Vec<ShimControlResponseRecord> = records
        .into_iter()
        .filter(|r| !acked_rpc_keys.contains(r.control_rpc_key.trim()))
        .collect();
    write_self_sealed_control_response_ledger_0600(path, &remaining)
}

/// Three-state result of looking up a `control_write_id` across the live in-memory window and the
/// integrity-verified `0600` disk ledger (`R40-01` / `R41-01` / `R42-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ControlDiskLookup {
    /// Confirmed physically delivered to `child_stdin` (in memory OR in an integrity-verified disk
    /// ledger whose exact record count, byte length, and SHA-256 match the live shim's witness).
    Found,
    /// Authoritatively confirmed NOT delivered (no eviction occurred, OR complete disk ledger was
    /// scanned to EOF with exact record count, byte length, and SHA-256 matching the live shim's
    /// in-memory integrity witness and did not contain the key).
    NotFoundAuthoritative,
    /// Cannot prove presence or absence (eviction occurred and disk ledger is missing, symlinked,
    /// unhealthy, unreadable, truncated to 0 bytes, missing records, or hash-mismatched). Callers
    /// MUST fail closed and NEVER duplicate or fabricate a positive/negative verdict.
    Indeterminate,
}

/// Persisted `0600` set of stable `control_write_id` keys physically delivered to `child_stdin`
/// during this shim process's lifetime (`R39-02` / `R40-01` / `R41-01` / `R42-01`).
/// Maintains live in-memory integrity witnesses (`committed_records`, `committed_bytes`, and
/// running `sha2::Sha256`) so ANY 0-byte truncation, deleted line, or single-byte modification of
/// the disk file returns [`ControlDiskLookup::Indeterminate`] (`ShimWriteStatus::Unknown`) for
/// BOTH positive and negative lookups instead of a false `Delivered` or `NotDelivered`.
pub(crate) struct ControlWriteDiskLedger {
    order: VecDeque<String>,
    pub(crate) keys: HashSet<String>,
    pub(crate) max_entries: usize,
    disk_path: Option<PathBuf>,
    pub(crate) evicted: bool,
    disk_healthy: bool,
    committed_records: u64,
    committed_bytes: u64,
    committed_hasher: sha2::Sha256,
}

impl ControlWriteDiskLedger {
    pub(crate) fn new(disk_path: Option<PathBuf>) -> Self {
        use sha2::Digest as _;
        let disk_healthy = disk_path.is_some();
        Self {
            order: VecDeque::new(),
            keys: HashSet::new(),
            max_entries: 65_536,
            disk_path,
            evicted: false,
            disk_healthy,
            committed_records: 0,
            committed_bytes: 0,
            committed_hasher: sha2::Sha256::new(),
        }
    }

    pub(crate) fn lookup(&self, key: &str) -> ControlDiskLookup {
        use sha2::Digest as _;
        let norm = key.trim();
        if norm.is_empty() {
            return ControlDiskLookup::NotFoundAuthoritative;
        }
        if self.keys.contains(norm) {
            return ControlDiskLookup::Found;
        }
        if !self.evicted {
            return ControlDiskLookup::NotFoundAuthoritative;
        }
        if !self.disk_healthy || self.committed_records == 0 {
            return ControlDiskLookup::Indeterminate;
        }
        let Some(ref path) = self.disk_path else {
            return ControlDiskLookup::Indeterminate;
        };
        if reject_if_symlink(path).is_err() {
            return ControlDiskLookup::Indeterminate;
        }
        let Ok(file) = std::fs::File::open(path) else {
            return ControlDiskLookup::Indeterminate;
        };
        use std::io::BufRead as _;
        let mut reader = std::io::BufReader::new(file);
        let mut buf: Vec<u8> = Vec::with_capacity(128);
        let mut actual_records: u64 = 0;
        let mut actual_bytes: u64 = 0;
        let mut actual_hasher = sha2::Sha256::new();
        let mut found = false;
        loop {
            buf.clear();
            match reader.read_until(b'\n', &mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    actual_bytes = actual_bytes.saturating_add(n as u64);
                    actual_hasher.update(&buf[..n]);
                    if !buf.ends_with(b"\n") {
                        // R42-01: Any truncated / non-newline-terminated line fails closed as
                        // Indeterminate for BOTH positive and negative lookups.
                        return ControlDiskLookup::Indeterminate;
                    }
                    if let Ok(line_str) = std::str::from_utf8(&buf[..n])
                        && line_str.trim() == norm
                    {
                        found = true;
                    }
                    actual_records = actual_records.saturating_add(1);
                }
                Err(_) => {
                    // R42-01: Any mid-file read error fails closed as Indeterminate for BOTH
                    // positive and negative lookups.
                    return ControlDiskLookup::Indeterminate;
                }
            }
        }
        // R42-01: Unified integrity gate — verify record count, byte length, AND SHA-256 against
        // the live shim's in-memory witness BEFORE returning either Found or NotFoundAuthoritative!
        let expected_digest: [u8; 32] = self.committed_hasher.clone().finalize().into();
        let actual_digest: [u8; 32] = actual_hasher.finalize().into();
        if actual_records != self.committed_records
            || actual_bytes != self.committed_bytes
            || actual_digest != expected_digest
        {
            return ControlDiskLookup::Indeterminate;
        }
        if found {
            ControlDiskLookup::Found
        } else {
            ControlDiskLookup::NotFoundAuthoritative
        }
    }

    pub(crate) fn record_delivered(&mut self, key: &str) {
        use sha2::Digest as _;
        let norm = key.trim();
        if norm.is_empty() || self.keys.contains(norm) {
            return;
        }
        while self.keys.len() >= self.max_entries {
            if let Some(oldest) = self.order.pop_front() {
                self.keys.remove(&oldest);
                self.evicted = true;
            } else {
                break;
            }
        }
        self.order.push_back(norm.to_string());
        self.keys.insert(norm.to_string());
        if let Some(ref path) = self.disk_path {
            if !self.disk_healthy {
                return;
            }
            if reject_if_symlink(path).is_err() {
                self.disk_healthy = false;
                return;
            }
            let mut opts = std::fs::OpenOptions::new();
            opts.create(true).append(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            match opts.open(path) {
                Ok(mut file) => {
                    #[cfg(windows)]
                    if self.committed_records == 0 && crate::harden_private_file(path).is_err() {
                        self.disk_healthy = false;
                        return;
                    }
                    let mut line = String::with_capacity(norm.len() + 1);
                    line.push_str(norm);
                    line.push('\n');
                    let bytes = line.as_bytes();
                    if file.write_all(bytes).is_err() || file.flush().is_err() {
                        self.disk_healthy = false;
                    } else {
                        self.committed_records = self.committed_records.saturating_add(1);
                        self.committed_bytes =
                            self.committed_bytes.saturating_add(bytes.len() as u64);
                        self.committed_hasher.update(bytes);
                    }
                }
                Err(_) => {
                    self.disk_healthy = false;
                }
            }
        }
    }

    pub(crate) fn snapshot(&self) -> Vec<String> {
        self.order.iter().cloned().collect()
    }
}

/// Persistent `0600` single-file self-sealed control-response ledger owned by a physical stdio
/// `orbit-shim` instance (`R40-03` / `R40-05` / `R41-04` / `R41-05` / `R42-03`).
pub(crate) struct ControlResponseDiskLedger {
    shim_instance_id: String,
    disk_dir: Option<PathBuf>,
    tracked_rpc_keys: HashMap<String, String>,
    unacked_responses: HashMap<String, ShimControlResponseRecord>,
}

impl ControlResponseDiskLedger {
    pub(crate) fn new(shim_instance_id: String, disk_dir: Option<PathBuf>) -> Self {
        Self {
            shim_instance_id,
            disk_dir,
            tracked_rpc_keys: HashMap::new(),
            unacked_responses: HashMap::new(),
        }
    }

    pub(crate) fn register_control_rpc(&mut self, rpc_key: &str, control_write_id: &str) {
        let rk = rpc_key.trim();
        let cwid = control_write_id.trim();
        if rk.is_empty() {
            return;
        }
        self.tracked_rpc_keys
            .insert(rk.to_string(), cwid.to_string());
    }

    pub(crate) fn maybe_capture_stdout_line(&mut self, frame_seq: u64, line: &str) {
        // Fast path: skip JSON DOM parsing completely when no runtime control RPC is tracked.
        if self.tracked_rpc_keys.is_empty() {
            return;
        }
        let Some((rpc_key, _)) = extract_control_rpc_response_from_stdout_line(line) else {
            return;
        };
        let Some(control_write_id) = self.tracked_rpc_keys.get(&rpc_key).cloned() else {
            return;
        };
        let rec = ShimControlResponseRecord {
            version: 1,
            shim_instance_id: self.shim_instance_id.clone(),
            control_write_id,
            control_rpc_key: rpc_key.clone(),
            frame_seq,
            raw_response_json: line.to_string(),
        };
        self.unacked_responses.insert(rpc_key, rec.clone());
        let Some(ref dir) = self.disk_dir else {
            return;
        };
        let primary = control_response_ledger_file_path(dir, &self.shim_instance_id);
        let primary_ok = match read_control_response_ledger_file_strict(&primary) {
            Ok(mut existing) => {
                merge_control_response_record(&mut existing, rec.clone());
                write_self_sealed_control_response_ledger_0600(&primary, &existing).is_ok()
            }
            Err(_) => false,
        };
        if !primary_ok {
            // Primary is unreadable, 0-byte truncated, corrupt, or failed atomic replace:
            // NEVER overwrite or unlink primary! Update an existing healthy spill atomically or
            // create an isolated `0600` self-sealed spill file.
            if let Ok(files) = list_control_response_ledger_files(dir, &self.shim_instance_id) {
                let mut last_healthy_spill: Option<(PathBuf, Vec<ShimControlResponseRecord>)> =
                    None;
                for spill_path in files {
                    if spill_path == primary {
                        continue;
                    }
                    if let Ok(existing) = read_control_response_ledger_file_strict(&spill_path) {
                        if existing.iter().any(|e| {
                            e.control_rpc_key.trim() == rec.control_rpc_key.trim()
                                && e.frame_seq >= rec.frame_seq
                        }) {
                            return;
                        }
                        last_healthy_spill = Some((spill_path, existing));
                    }
                }
                if let Some((spill_path, mut existing)) = last_healthy_spill {
                    merge_control_response_record(&mut existing, rec.clone());
                    if write_self_sealed_control_response_ledger_0600(&spill_path, &existing)
                        .is_ok()
                    {
                        return;
                    }
                }
            }
            let clean: String = self
                .shim_instance_id
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
                .collect();
            let spill = dir.join(format!(
                ".orbit-shim-ctrl-resp-{clean}.spill-{}.jsonl",
                generate_shim_session_marker()
            ));
            let _ =
                write_self_sealed_control_response_ledger_0600(&spill, std::slice::from_ref(&rec));
        }
    }

    pub(crate) fn query(&self, rpc_keys: &[String]) -> (Vec<ShimControlResponseRecord>, bool) {
        let mut wanted: HashSet<&str> = HashSet::new();
        for k in rpc_keys {
            let trimmed = k.trim();
            if !trimmed.is_empty() {
                wanted.insert(trimmed);
            }
        }
        let mut matched: HashMap<String, ShimControlResponseRecord> = HashMap::new();
        if wanted.is_empty() {
            for (k, v) in &self.unacked_responses {
                matched.insert(k.clone(), v.clone());
            }
        } else {
            for k in &wanted {
                if let Some(v) = self.unacked_responses.get(*k) {
                    matched.insert((*k).to_string(), v.clone());
                }
            }
        }
        let mut ledger_error = false;
        if let Some(ref dir) = self.disk_dir {
            match list_control_response_ledger_files(dir, &self.shim_instance_id) {
                Ok(files) => {
                    for file in files {
                        match read_control_response_ledger_file_strict(&file) {
                            Ok(recs) => {
                                for rec in recs {
                                    let rk = rec.control_rpc_key.trim();
                                    if wanted.is_empty() || wanted.contains(rk) {
                                        matched.entry(rk.to_string()).or_insert(rec);
                                    }
                                }
                            }
                            Err(_) => {
                                ledger_error = true;
                            }
                        }
                    }
                }
                Err(_) => {
                    ledger_error = true;
                }
            }
        }
        let mut out: Vec<ShimControlResponseRecord> = matched.into_values().collect();
        out.sort_by_key(|r| r.frame_seq);
        (out, ledger_error)
    }

    /// Reclaims `rpc_keys` from memory and all readable intact `0600` self-sealed ledger files
    /// (atomically replacing via single POSIX `rename` on partial prune, or removing when empty).
    /// Returns `true` if any ledger file encountered an I/O or self-seal error.
    pub(crate) fn acknowledge(&mut self, rpc_keys: &[String]) -> bool {
        let acked: HashSet<String> = rpc_keys
            .iter()
            .map(|k| k.trim())
            .filter(|k| !k.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if acked.is_empty() {
            return false;
        }
        let mut ledger_error = false;
        if let Some(ref dir) = self.disk_dir {
            match list_control_response_ledger_files(dir, &self.shim_instance_id) {
                Ok(files) => {
                    for file in files {
                        if prune_control_response_ledger_file(&file, &acked).is_err() {
                            ledger_error = true;
                        }
                    }
                }
                Err(_) => {
                    ledger_error = true;
                }
            }
        }
        if !ledger_error {
            for k in &acked {
                self.tracked_rpc_keys.remove(k);
                self.unacked_responses.remove(k);
            }
        }
        ledger_error
    }
}

pub(crate) struct ControlLedgerCleanupGuard {
    pub(crate) path: Option<PathBuf>,
}

impl Drop for ControlLedgerCleanupGuard {
    fn drop(&mut self) {
        if let Some(ref path) = self.path {
            let _ = std::fs::remove_file(path);
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct DispatchedPromptSnapshot {
    pub(crate) records: Vec<DispatchedPromptRecord>,
    pub(crate) truncated: bool,
    pub(crate) evicted_through_seq: Option<u64>,
}

/// Outbound prompt deduplication and reattach-reconciliation tracker owned by a surviving stdio
/// `orbit-shim` generation (R16-01 / R17-02 / R18-05).
#[derive(Debug)]
pub(crate) struct DispatchedPromptLog {
    unacked_order: VecDeque<String>,
    unacked_records: HashMap<String, DispatchedPromptRecord>,
    unacked_truncated: bool,
    unacked_evicted_through_seq: Option<u64>,
    acked_order: VecDeque<String>,
    acked_keys: HashSet<String>,
    acked_truncated: bool,
    recent_order: VecDeque<String>,
    recent_records: HashMap<String, DispatchedPromptRecord>,
    max_snapshot_entries: usize,
    max_unacked_entries: usize,
    max_acked_dedup_entries: usize,
    truncated: bool,
    evicted_through_seq: Option<u64>,
}

impl Default for DispatchedPromptLog {
    fn default() -> Self {
        Self::with_capacities(
            Self::DEFAULT_MAX_SNAPSHOT_ENTRIES,
            Self::DEFAULT_MAX_UNACKED_ENTRIES,
            Self::DEFAULT_MAX_ACKED_DEDUP_ENTRIES,
        )
    }
}

impl DispatchedPromptLog {
    const DEFAULT_MAX_SNAPSHOT_ENTRIES: usize = 4096;
    const DEFAULT_MAX_UNACKED_ENTRIES: usize = 65_536;
    const DEFAULT_MAX_ACKED_DEDUP_ENTRIES: usize = 65_536;

    #[cfg(all(test, unix))]
    pub(crate) fn with_snapshot_capacity(max_snapshot_entries: usize) -> Self {
        Self::with_capacities(
            max_snapshot_entries,
            Self::DEFAULT_MAX_UNACKED_ENTRIES,
            Self::DEFAULT_MAX_ACKED_DEDUP_ENTRIES,
        )
    }

    pub(crate) fn with_capacities(
        max_snapshot_entries: usize,
        max_unacked_entries: usize,
        max_acked_dedup_entries: usize,
    ) -> Self {
        Self {
            unacked_order: VecDeque::new(),
            unacked_records: HashMap::new(),
            unacked_truncated: false,
            unacked_evicted_through_seq: None,
            acked_order: VecDeque::new(),
            acked_keys: HashSet::new(),
            acked_truncated: false,
            recent_order: VecDeque::new(),
            recent_records: HashMap::new(),
            max_snapshot_entries: max_snapshot_entries.max(1),
            max_unacked_entries: max_unacked_entries.max(1),
            max_acked_dedup_entries: max_acked_dedup_entries.max(1),
            truncated: false,
            evicted_through_seq: None,
        }
    }

    pub(crate) fn contains(&self, message_id: &str) -> bool {
        self.unacked_records.contains_key(message_id)
            || self.recent_records.contains_key(message_id)
            || self.acked_keys.contains(message_id)
    }

    pub(crate) fn record(&mut self, rec: DispatchedPromptRecord) {
        if self.contains(&rec.message_id) {
            return;
        }
        // 1. Retain in the unacknowledged map until daemon explicitly confirms durable persistence
        //    via `ShimFrame::AckDispatched` (bounded by `max_unacked_entries` to prevent OOM).
        self.compact_unacked_order_if_needed();
        while self.unacked_records.len() >= self.max_unacked_entries {
            if let Some(oldest) = self.unacked_order.pop_front() {
                if let Some(evicted) = self.unacked_records.remove(&oldest) {
                    self.unacked_truncated = true;
                    self.unacked_evicted_through_seq = Some(
                        self.unacked_evicted_through_seq
                            .map_or(evicted.dispatched_after_seq, |cur| {
                                cur.max(evicted.dispatched_after_seq)
                            }),
                    );
                }
            } else {
                break;
            }
        }
        self.unacked_order.push_back(rec.message_id.clone());
        self.unacked_records
            .insert(rec.message_id.clone(), rec.clone());

        // 2. Retain in the bounded `AttachAck` snapshot ring (`max_snapshot_entries`, default 4096).
        while self.recent_order.len() >= self.max_snapshot_entries {
            if let Some(oldest) = self.recent_order.pop_front()
                && let Some(evicted) = self.recent_records.remove(&oldest)
            {
                self.truncated = true;
                self.evicted_through_seq = Some(
                    self.evicted_through_seq
                        .map_or(evicted.dispatched_after_seq, |cur| {
                            cur.max(evicted.dispatched_after_seq)
                        }),
                );
            } else {
                break;
            }
        }
        self.recent_order.push_back(rec.message_id.clone());
        self.recent_records.insert(rec.message_id.clone(), rec);
    }

    fn compact_unacked_order_if_needed(&mut self) {
        while self
            .unacked_order
            .front()
            .is_some_and(|k| !self.unacked_records.contains_key(k))
        {
            self.unacked_order.pop_front();
        }
        if self.unacked_order.len() > self.unacked_records.len().saturating_mul(2) + 64 {
            self.unacked_order
                .retain(|k| self.unacked_records.contains_key(k));
        }
    }

    /// Marks `message_ids` as durably confirmed by `orbit-daemon`, reclaiming them from
    /// `unacked_records` into the bounded `acked_keys` dedup LRU (R18-05).
    pub(crate) fn acknowledge(&mut self, message_ids: &[String]) {
        for raw_id in message_ids {
            let id = raw_id.trim();
            if id.is_empty() {
                continue;
            }
            let was_unacked = self.unacked_records.remove(id).is_some();
            let was_recent = self.recent_records.contains_key(id);
            if (was_unacked || was_recent) && !self.acked_keys.contains(id) {
                while self.acked_keys.len() >= self.max_acked_dedup_entries {
                    if let Some(oldest) = self.acked_order.pop_front() {
                        self.acked_keys.remove(&oldest);
                        self.acked_truncated = true;
                    } else {
                        break;
                    }
                }
                let owned = id.to_string();
                self.acked_order.push_back(owned.clone());
                self.acked_keys.insert(owned);
            }
        }
        self.compact_unacked_order_if_needed();
    }

    pub(crate) fn snapshot(&self) -> DispatchedPromptSnapshot {
        DispatchedPromptSnapshot {
            records: self
                .recent_order
                .iter()
                .filter_map(|id| self.recent_records.get(id).cloned())
                .collect(),
            truncated: self.truncated,
            evicted_through_seq: self.evicted_through_seq,
        }
    }

    /// Exact lookup for specific `message_ids` across BOTH `unacked_records` (retained beyond the
    /// 4,096 `AttachAck` snapshot until daemon acks) AND `recent_records` (R18-05).
    pub(crate) fn query(&self, message_ids: &[String]) -> DispatchedPromptSnapshot {
        let mut records = Vec::new();
        let mut seen = HashSet::new();
        for raw_id in message_ids {
            let id = raw_id.trim();
            if id.is_empty() || !seen.insert(id.to_string()) {
                continue;
            }
            if let Some(rec) = self
                .unacked_records
                .get(id)
                .or_else(|| self.recent_records.get(id))
            {
                records.push(rec.clone());
            }
        }
        let evicted = match (self.evicted_through_seq, self.unacked_evicted_through_seq) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };
        DispatchedPromptSnapshot {
            records,
            truncated: self.truncated || self.unacked_truncated || self.acked_truncated,
            evicted_through_seq: evicted,
        }
    }

    pub(crate) fn find_after_seq(&self, message_id: &str) -> Option<u64> {
        let id = message_id.trim();
        if id.is_empty() {
            return None;
        }
        self.unacked_records
            .get(id)
            .or_else(|| self.recent_records.get(id))
            .map(|r| r.dispatched_after_seq)
    }

    /// Removes an unconfirmed prompt record if `child_stdin.write_all` / `flush` failed (e.g.
    /// `BrokenPipe`) before the child could receive it so `QueryDispatched` accurately reports 0
    /// deliveries and same-ID retries are not falsely deduplicated (R22-01).
    pub(crate) fn remove_unconfirmed(&mut self, message_id: &str) {
        let id = message_id.trim();
        if id.is_empty() {
            return;
        }
        if self.unacked_records.remove(id).is_some() {
            self.unacked_order.retain(|k| k != id);
        }
        if self.recent_records.remove(id).is_some() {
            self.recent_order.retain(|k| k != id);
        }
    }

    pub(crate) fn has_unacked(&self) -> bool {
        !self.unacked_records.is_empty()
    }

    pub(crate) fn all_known_records(&self) -> Vec<DispatchedPromptRecord> {
        let mut out = Vec::with_capacity(self.unacked_order.len() + self.recent_order.len());
        let mut seen: HashSet<&str> =
            HashSet::with_capacity(self.unacked_order.len() + self.recent_order.len());
        for id in &self.unacked_order {
            if let Some(rec) = self.unacked_records.get(id)
                && seen.insert(rec.message_id.as_str())
            {
                out.push(rec.clone());
            }
        }
        for id in &self.recent_order {
            if let Some(rec) = self.recent_records.get(id)
                && seen.insert(rec.message_id.as_str())
            {
                out.push(rec.clone());
            }
        }
        out
    }

    #[cfg(all(test, unix))]
    pub(crate) fn unacked_len(&self) -> usize {
        self.unacked_records.len()
    }

    #[cfg(all(test, unix))]
    pub(crate) fn acked_dedup_len(&self) -> usize {
        self.acked_keys.len()
    }
}

#[derive(Debug, Clone)]
pub(crate) struct WriteAckOutcome {
    pub(crate) ok: bool,
    pub(crate) already_delivered: bool,
    pub(crate) confirmed_failed: bool,
    pub(crate) error: Option<String>,
}

impl WriteAckOutcome {
    pub(crate) fn delivered(already_delivered: bool) -> Self {
        Self {
            ok: true,
            already_delivered,
            confirmed_failed: false,
            error: None,
        }
    }

    pub(crate) fn failed(error: impl Into<String>, confirmed_failed: bool) -> Self {
        Self {
            ok: false,
            already_delivered: false,
            confirmed_failed,
            error: Some(error.into()),
        }
    }
}

pub(crate) type WriteAckReply = oneshot::Sender<WriteAckOutcome>;
pub(crate) type PendingWriteAckMap = Arc<Mutex<HashMap<String, WriteAckReply>>>;
pub(crate) type PendingWriteStatusQueryMap =
    Arc<Mutex<HashMap<String, oneshot::Sender<ShimWriteStatusQueryResult>>>>;
pub(crate) type PendingControlResponseQueryMap =
    Arc<Mutex<HashMap<String, oneshot::Sender<ShimControlResponseQueryResult>>>>;
pub(crate) type PendingControlResponseAckMap = Arc<Mutex<HashMap<String, oneshot::Sender<bool>>>>;

enum WriteLedgerSlot {
    InFlight {
        meta: Option<String>,
        waiters: Vec<WriteAckReply>,
    },
    Delivered {
        meta: Option<String>,
        dispatched_after_seq: Option<u64>,
        dispatched_completed_after_seq: Option<u64>,
    },
    Failed {
        error: String,
    },
}

pub(crate) enum BeginWriteAction {
    StartNew,
    AlreadyDelivered,
    AttachedToInFlight,
}

/// Per-shim bounded idempotent write ledger shared between UDS connection handlers and the serial
/// `child_stdin` writer task (R22-01 / R22-03 / R22-04).
pub(crate) struct WriteIdempotencyLedger {
    order: VecDeque<String>,
    entries: HashMap<String, WriteLedgerSlot>,
    max_entries: usize,
}

impl Default for WriteIdempotencyLedger {
    fn default() -> Self {
        Self {
            order: VecDeque::new(),
            entries: HashMap::new(),
            max_entries: 65_536,
        }
    }
}

impl WriteIdempotencyLedger {
    pub(crate) fn begin_or_attach(
        &mut self,
        key: &str,
        meta: Option<String>,
        reply_tx: Option<WriteAckReply>,
    ) -> BeginWriteAction {
        match self.entries.get_mut(key) {
            Some(WriteLedgerSlot::Delivered { .. }) => {
                if let Some(tx) = reply_tx {
                    let _ = tx.send(WriteAckOutcome::delivered(true));
                }
                BeginWriteAction::AlreadyDelivered
            }
            Some(WriteLedgerSlot::InFlight { waiters, .. }) => {
                if let Some(tx) = reply_tx {
                    waiters.push(tx);
                }
                BeginWriteAction::AttachedToInFlight
            }
            Some(WriteLedgerSlot::Failed { .. }) | None => {
                self.evict_if_needed();
                let is_new = !self.entries.contains_key(key);
                let mut waiters = Vec::new();
                if let Some(tx) = reply_tx {
                    waiters.push(tx);
                }
                self.entries
                    .insert(key.to_string(), WriteLedgerSlot::InFlight { meta, waiters });
                if is_new {
                    self.order.push_back(key.to_string());
                }
                BeginWriteAction::StartNew
            }
        }
    }

    pub(crate) fn is_delivered(&self, key: &str) -> bool {
        matches!(
            self.entries.get(key),
            Some(WriteLedgerSlot::Delivered { .. })
        )
    }

    pub(crate) fn record_failed_without_start(&mut self, key: &str, error: String) {
        if self.is_delivered(key) {
            return;
        }
        self.evict_if_needed();
        let is_new = !self.entries.contains_key(key);
        if let Some(WriteLedgerSlot::InFlight { waiters, .. }) = self.entries.insert(
            key.to_string(),
            WriteLedgerSlot::Failed {
                error: error.clone(),
            },
        ) {
            for tx in waiters {
                let _ = tx.send(WriteAckOutcome::failed(error.clone(), true));
            }
        }
        if is_new {
            self.order.push_back(key.to_string());
        }
    }

    pub(crate) fn finish_delivered(
        &mut self,
        key: &str,
        dispatched_after_seq: Option<u64>,
        dispatched_completed_after_seq: Option<u64>,
    ) {
        if let Some(slot) = self.entries.get_mut(key) {
            let (meta, prev_after_seq, prev_completed_seq) = match slot {
                WriteLedgerSlot::InFlight { meta, .. } => (meta.clone(), None, None),
                WriteLedgerSlot::Delivered {
                    meta,
                    dispatched_after_seq: existing_seq,
                    dispatched_completed_after_seq: existing_completed,
                } => (meta.clone(), *existing_seq, *existing_completed),
                WriteLedgerSlot::Failed { .. } => (None, None, None),
            };
            let prev = std::mem::replace(
                slot,
                WriteLedgerSlot::Delivered {
                    meta,
                    dispatched_after_seq: prev_after_seq.or(dispatched_after_seq),
                    dispatched_completed_after_seq: prev_completed_seq
                        .or(dispatched_completed_after_seq),
                },
            );
            if let WriteLedgerSlot::InFlight { waiters, .. } = prev {
                for tx in waiters {
                    let _ = tx.send(WriteAckOutcome::delivered(false));
                }
            }
        }
    }

    pub(crate) fn finish_failed(&mut self, key: &str, error: String, confirmed_failed: bool) {
        if let Some(slot) = self.entries.get_mut(key) {
            let prev = std::mem::replace(
                slot,
                WriteLedgerSlot::Failed {
                    error: error.clone(),
                },
            );
            if let WriteLedgerSlot::InFlight { waiters, .. } = prev {
                for tx in waiters {
                    let _ = tx.send(WriteAckOutcome::failed(error.clone(), confirmed_failed));
                }
            }
        }
    }

    /// Cancels an in-flight write whose control disk ledger is indeterminate WITHOUT recording a
    /// synthetic `Failed` entry (so subsequent `QueryWriteStatus` keeps returning `Unknown`; `R41-01`).
    pub(crate) fn cancel_in_flight_indeterminate(&mut self, key: &str, error: String) {
        if let Some(WriteLedgerSlot::InFlight { waiters, .. }) = self.entries.remove(key) {
            for tx in waiters {
                let _ = tx.send(WriteAckOutcome::failed(error.clone(), false));
            }
        }
    }

    pub(crate) fn fail_all_in_flight(&mut self, error: &str) {
        let keys: Vec<String> = self
            .entries
            .iter()
            .filter(|(_, v)| matches!(v, WriteLedgerSlot::InFlight { .. }))
            .map(|(k, _)| k.clone())
            .collect();
        for key in keys {
            self.finish_failed(&key, error.to_string(), true);
        }
    }

    fn evict_if_needed(&mut self) {
        if self.entries.len() < self.max_entries {
            return;
        }
        let mut scanned = 0usize;
        let max_scan = self.order.len();
        while self.entries.len() >= self.max_entries && scanned < max_scan {
            scanned += 1;
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if matches!(
                self.entries.get(&oldest),
                Some(WriteLedgerSlot::InFlight { .. })
            ) {
                self.order.push_back(oldest);
            } else {
                self.entries.remove(&oldest);
            }
        }
    }

    pub(crate) fn query(
        &self,
        keys: &[String],
        dispatched_log: &DispatchedPromptLog,
    ) -> Vec<ShimWriteStatusEntry> {
        self.query_with_control(keys, dispatched_log, None)
    }

    pub(crate) fn query_with_control(
        &self,
        keys: &[String],
        dispatched_log: &DispatchedPromptLog,
        control_ledger: Option<&ControlWriteDiskLedger>,
    ) -> Vec<ShimWriteStatusEntry> {
        let mut out = Vec::with_capacity(keys.len());
        let mut seen: HashSet<&str> = HashSet::with_capacity(keys.len());
        for raw in keys {
            let key = raw.trim();
            if key.is_empty() || !seen.insert(key) {
                continue;
            }
            let status = match self.entries.get(key) {
                Some(WriteLedgerSlot::InFlight { meta, .. }) => ShimWriteStatus::InFlight {
                    meta: meta.clone(),
                    terminator_started: false,
                },
                Some(WriteLedgerSlot::Delivered {
                    meta,
                    dispatched_after_seq,
                    dispatched_completed_after_seq,
                }) => ShimWriteStatus::Delivered {
                    meta: meta.clone(),
                    dispatched_after_seq: (*dispatched_after_seq)
                        .or_else(|| dispatched_log.find_after_seq(key)),
                    dispatched_completed_after_seq: *dispatched_completed_after_seq,
                },
                Some(WriteLedgerSlot::Failed { error }) => ShimWriteStatus::Failed {
                    error: error.clone(),
                },
                None => {
                    if key.starts_with("ctrl:") {
                        match control_ledger.map(|c| c.lookup(key)) {
                            Some(ControlDiskLookup::Found) => ShimWriteStatus::Delivered {
                                meta: None,
                                dispatched_after_seq: None,
                                dispatched_completed_after_seq: None,
                            },
                            Some(ControlDiskLookup::NotFoundAuthoritative) => {
                                ShimWriteStatus::NotDelivered
                            }
                            Some(ControlDiskLookup::Indeterminate) | None => {
                                ShimWriteStatus::Unknown
                            }
                        }
                    } else if dispatched_log.contains(key) {
                        ShimWriteStatus::Delivered {
                            meta: None,
                            dispatched_after_seq: dispatched_log.find_after_seq(key),
                            dispatched_completed_after_seq: None,
                        }
                    } else {
                        ShimWriteStatus::Unknown
                    }
                }
            };
            out.push(ShimWriteStatusEntry {
                idempotency_key: key.to_string(),
                status,
            });
        }
        out
    }

    pub(crate) fn snapshot_all_with_records(
        &self,
        dispatched_log: &DispatchedPromptLog,
        known_records: &[DispatchedPromptRecord],
    ) -> Vec<ShimWriteStatusEntry> {
        let mut keys: Vec<String> = Vec::with_capacity(self.order.len() + known_records.len());
        keys.extend(self.order.iter().cloned());
        for rec in known_records {
            if !self.entries.contains_key(&rec.message_id) {
                keys.push(rec.message_id.clone());
            }
        }
        self.query(&keys, dispatched_log)
    }

    pub(crate) fn control_keys_in_flight_or_delivered(&self) -> Vec<String> {
        let mut out = Vec::new();
        for key in &self.order {
            if !key.starts_with("ctrl:") {
                continue;
            }
            if matches!(
                self.entries.get(key),
                Some(WriteLedgerSlot::InFlight { .. } | WriteLedgerSlot::Delivered { .. })
            ) {
                out.push(key.clone());
            }
        }
        out
    }
}

/// Unified per-shim ledger state guarded by a SINGLE `Mutex<ShimLedgerState>`.
///
/// Consolidating `dispatched_log`, `write_ledger`, `control_ledger`, and `child_stdin_broken`
/// eliminates the P0 AB-BA mutex deadlock between child exit (`dispatched_log -> write_ledger`)
/// and `QueryWriteStatus` (`write_ledger -> dispatched_log -> control_ledger`).
pub(crate) struct ShimLedgerState {
    pub(crate) dispatched_log: DispatchedPromptLog,
    pub(crate) write_ledger: WriteIdempotencyLedger,
    pub(crate) control_ledger: ControlWriteDiskLedger,
    pub(crate) child_stdin_broken: Option<String>,
}

impl ShimLedgerState {
    pub(crate) fn new(control_ledger_path: Option<PathBuf>) -> Self {
        Self {
            dispatched_log: DispatchedPromptLog::default(),
            write_ledger: WriteIdempotencyLedger::default(),
            control_ledger: ControlWriteDiskLedger::new(control_ledger_path),
            child_stdin_broken: None,
        }
    }

    pub(crate) fn query_write_status(
        &self,
        idempotency_keys: &[String],
    ) -> Vec<ShimWriteStatusEntry> {
        let mut entries = self.write_ledger.query_with_control(
            idempotency_keys,
            &self.dispatched_log,
            Some(&self.control_ledger),
        );
        for entry in &mut entries {
            if let ShimWriteStatus::InFlight {
                terminator_started, ..
            } = &mut entry.status
            {
                *terminator_started = self
                    .dispatched_log
                    .find_after_seq(&entry.idempotency_key)
                    .is_some();
            }
        }
        entries
    }

    pub(crate) fn build_exit_snapshot(
        &self,
        shim_instance_id: &str,
        exit_code: Option<i32>,
        latest_seq: u64,
    ) -> Option<ShimExitLedgerSnapshot> {
        if !self.dispatched_log.has_unacked() {
            return None;
        }
        let dispatched_prompts = self.dispatched_log.all_known_records();
        let write_entries = self
            .write_ledger
            .snapshot_all_with_records(&self.dispatched_log, &dispatched_prompts);
        Some(ShimExitLedgerSnapshot {
            version: 1,
            shim_instance_id: shim_instance_id.to_string(),
            exit_code,
            latest_seq,
            dispatched_prompts,
            write_entries,
        })
    }

    pub(crate) fn snapshot_dispatched_control_ids(&self) -> Vec<String> {
        let mut merged = self.control_ledger.snapshot();
        for key in self.write_ledger.control_keys_in_flight_or_delivered() {
            if !self.control_ledger.keys.contains(&key) {
                merged.push(key);
            }
        }
        merged
    }
}
