//! Detached process & PTY supervisor (`orbit shim`).
//!
//! Keeps `agy`, `codex`, `claude`, and interactive PTY shells alive across `orbit daemon`
//! restarts or binary hot-upgrades via Unix Domain Sockets on Unix and authenticated
//! loopback TCP endpoints (`127.0.0.1` + per-shim 256-bit token descriptor) on Windows
//! (`$ORBIT_HOME/shims/<id>.sock`).

pub mod sandbox;
pub use sandbox::{SandboxProbeStatus, probe_sandbox_support};
use std::collections::{HashMap, VecDeque};
use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
#[cfg(unix)]
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

static TEST_PARENT_PID_WATCHDOG: AtomicU32 = AtomicU32::new(0);

/// Enable an opt-in test watchdog so detached shims spawned by integration tests automatically
/// self-terminate if the test runner process exits or crashes (never enabled in production daemons).
pub fn set_test_parent_pid_watchdog(pid: Option<u32>) {
    TEST_PARENT_PID_WATCHDOG.store(pid.unwrap_or(0), Ordering::Relaxed);
}

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use portable_pty::{CommandBuilder, NativePtySystem, PtySize, PtySystem};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{broadcast, mpsc, oneshot};

#[cfg(unix)]
pub type ShimStream = tokio::net::UnixStream;
#[cfg(unix)]
pub type ShimReadHalf = tokio::net::unix::OwnedReadHalf;
#[cfg(unix)]
pub type ShimWriteHalf = tokio::net::unix::OwnedWriteHalf;

#[cfg(not(unix))]
pub type ShimStream = tokio::net::TcpStream;
#[cfg(not(unix))]
pub type ShimReadHalf = tokio::net::tcp::OwnedReadHalf;
#[cfg(not(unix))]
pub type ShimWriteHalf = tokio::net::tcp::OwnedWriteHalf;

#[cfg(windows)]
const WIN_CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
#[cfg(windows)]
const WIN_CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Descriptor written to `<id>.sock` on Windows (and tested cross-platform) for loopback IPC.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShimTcpEndpoint {
    pub port: u16,
    pub token: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShimAuthHandshake {
    auth: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShimAuthAck {
    auth_ok: bool,
}

#[allow(dead_code)]
static ENDPOINT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[allow(dead_code)]
const MAX_CONCURRENT_AUTH_HANDSHAKES: usize = 16;

#[allow(dead_code)]
fn generate_shim_auth_token() -> String {
    let mut bytes = [0u8; 32];
    rand::rng().fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

#[allow(dead_code)]
fn encode_shim_auth_line(token: &str) -> String {
    let mut line = serde_json::to_string(&ShimAuthHandshake {
        auth: token.to_string(),
    })
    .unwrap_or_else(|_| String::from("{\"auth\":\"\"}"));
    line.push('\n');
    line
}

#[allow(dead_code)]
fn verify_shim_auth_line(raw_line: &str, expected_token: &str) -> bool {
    let Ok(handshake) = serde_json::from_str::<ShimAuthHandshake>(raw_line.trim()) else {
        return false;
    };
    constant_time_eq(handshake.auth.as_bytes(), expected_token.as_bytes())
}

#[allow(dead_code)]
fn encode_shim_auth_ack_line() -> &'static str {
    "{\"auth_ok\":true}\n"
}

#[allow(dead_code)]
fn verify_shim_auth_ack_line(raw_line: &str) -> bool {
    serde_json::from_str::<ShimAuthAck>(raw_line.trim()).is_ok_and(|ack| ack.auth_ok)
}

#[allow(dead_code)]
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[allow(dead_code)]
fn read_tcp_endpoint(socket_path: &Path) -> std::io::Result<ShimTcpEndpoint> {
    let raw = std::fs::read_to_string(socket_path)?;
    serde_json::from_str::<ShimTcpEndpoint>(raw.trim()).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::ConnectionRefused,
            "stale or invalid shim endpoint descriptor",
        )
    })
}

#[allow(dead_code)]
fn write_tcp_endpoint_atomic(
    socket_path: &Path,
    endpoint: &ShimTcpEndpoint,
) -> std::io::Result<()> {
    let json = serde_json::to_string(endpoint).map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("encode endpoint: {e}"),
        )
    })?;
    let seq = ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = socket_path.with_extension(format!("sock.tmp.{}.{seq}", std::process::id()));
    std::fs::write(&tmp, &json)?;
    if let Err(err) = std::fs::rename(&tmp, socket_path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// Cross-platform Shim IPC listener (Unix Domain Socket on Unix, authenticated loopback TCP on Windows).
pub struct ShimListener {
    #[cfg(unix)]
    inner: tokio::net::UnixListener,
    #[cfg(not(unix))]
    inner: tokio::net::TcpListener,
    #[cfg(not(unix))]
    auth_token: Arc<str>,
    #[cfg(not(unix))]
    handshake_sem: Arc<tokio::sync::Semaphore>,
    #[cfg(not(unix))]
    ready_tx: mpsc::Sender<ShimStream>,
    #[cfg(not(unix))]
    ready_rx: tokio::sync::Mutex<mpsc::Receiver<ShimStream>>,
}

impl ShimListener {
    pub async fn bind(socket_path: &Path) -> std::io::Result<Self> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            validate_unix_socket_path_len(socket_path)?;
            if let Some(parent) = socket_path.parent() {
                ensure_shim_parent_dir(parent)?;
            }
            reject_if_symlink(socket_path)?;
            let inner = tokio::net::UnixListener::bind(socket_path)?;
            std::fs::set_permissions(socket_path, std::fs::Permissions::from_mode(0o600))?;
            Ok(Self { inner })
        }
        #[cfg(not(unix))]
        {
            let inner = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
            let port = inner.local_addr()?.port();
            let auth_token = generate_shim_auth_token();
            write_tcp_endpoint_atomic(
                socket_path,
                &ShimTcpEndpoint {
                    port,
                    token: auth_token.clone(),
                },
            )?;
            let (ready_tx, ready_rx) = mpsc::channel(64);
            Ok(Self {
                inner,
                auth_token: Arc::from(auth_token),
                handshake_sem: Arc::new(tokio::sync::Semaphore::new(
                    MAX_CONCURRENT_AUTH_HANDSHAKES,
                )),
                ready_tx,
                ready_rx: tokio::sync::Mutex::new(ready_rx),
            })
        }
    }

    pub async fn accept(&self) -> std::io::Result<ShimStream> {
        #[cfg(unix)]
        {
            let (stream, _) = self.inner.accept().await?;
            Ok(stream)
        }
        #[cfg(not(unix))]
        {
            use tokio::io::AsyncReadExt;
            let mut rx = self.ready_rx.lock().await;
            loop {
                tokio::select! {
                    biased;
                    maybe_ready = rx.recv() => {
                        if let Some(stream) = maybe_ready {
                            return Ok(stream);
                        }
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::BrokenPipe,
                            "shim listener channel closed",
                        ));
                    }
                    accept_res = self.inner.accept() => {
                        let (mut stream, _) = accept_res?;
                        let _ = stream.set_nodelay(true);
                        let Ok(permit) = self.handshake_sem.clone().try_acquire_owned() else {
                            drop(stream);
                            continue;
                        };
                        let expected_token = Arc::clone(&self.auth_token);
                        let ready_tx = self.ready_tx.clone();
                        tokio::spawn(async move {
                            let _permit = permit;
                            // Read the single auth line byte-by-byte (max 256 bytes) so zero
                            // bytes of the subsequent `ShimFrame` stream are ever over-read.
                            let mut buf = Vec::with_capacity(128);
                            let mut byte = [0u8; 1];
                            let auth_ok = tokio::time::timeout(Duration::from_secs(1), async {
                                while buf.len() < 256 {
                                    match stream.read(&mut byte).await {
                                        Ok(0) | Err(_) => return false,
                                        Ok(_) => {
                                            if byte[0] == b'\n' {
                                                break;
                                            }
                                            buf.push(byte[0]);
                                        }
                                    }
                                }
                                let line = String::from_utf8_lossy(&buf);
                                verify_shim_auth_line(&line, &expected_token)
                            })
                            .await
                            .unwrap_or(false);

                            if !auth_ok {
                                drop(stream);
                                return;
                            }
                            if tokio::time::timeout(Duration::from_millis(500), async {
                                stream.write_all(encode_shim_auth_ack_line().as_bytes()).await?;
                                stream.flush().await
                            })
                            .await
                            .ok()
                            .and_then(Result::ok)
                            .is_some()
                            {
                                let _ = ready_tx.send(stream).await;
                            }
                        });
                    }
                }
            }
        }
    }
}

async fn connect_shim_stream(socket_path: &Path) -> std::io::Result<ShimStream> {
    #[cfg(unix)]
    {
        tokio::net::UnixStream::connect(socket_path).await
    }
    #[cfg(not(unix))]
    {
        use tokio::io::AsyncReadExt;
        let endpoint = read_tcp_endpoint(socket_path)?;
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], endpoint.port));
        let mut stream = tokio::net::TcpStream::connect(addr).await?;
        let _ = stream.set_nodelay(true);
        let auth_line = encode_shim_auth_line(&endpoint.token);
        stream.write_all(auth_line.as_bytes()).await?;
        stream.flush().await?;

        // Wait for the shim's `{"auth_ok":true}\n` ACK line byte-by-byte so:
        // - Zero bytes of subsequent `ShimFrame` payloads are over-read.
        // - A recycled ephemeral port owned by another local service that closes or sends
        //   non-ACK data returns `ConnectionRefused` (allowing stale socket cleanup).
        // - A transiently busy shim still in kernel backlog returns `TimedOut` (never unlinked).
        let mut buf = Vec::with_capacity(64);
        let mut byte = [0u8; 1];
        let ack_res = tokio::time::timeout(Duration::from_millis(1000), async {
            while buf.len() < 128 {
                match stream.read(&mut byte).await {
                    Ok(0) => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::ConnectionRefused,
                            "shim peer closed before auth ack",
                        ));
                    }
                    Err(e) => return Err(e),
                    Ok(_) => {
                        if byte[0] == b'\n' {
                            break;
                        }
                        buf.push(byte[0]);
                    }
                }
            }
            let line = String::from_utf8_lossy(&buf);
            if verify_shim_auth_ack_line(&line) {
                Ok(())
            } else {
                Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionRefused,
                    "unexpected shim auth ack (recycled port or token mismatch)",
                ))
            }
        })
        .await;

        match ack_res {
            Ok(Ok(())) => Ok(stream),
            Ok(Err(err)) => Err(err),
            Err(_) => Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "timed out waiting for shim auth ack",
            )),
        }
    }
}

/// Parse `tasklist /FI "PID eq <pid>" /NH /FO CSV` stdout to verify PID presence (and optional image prefix).
#[allow(dead_code)]
fn parse_windows_tasklist_csv_match(
    stdout: &str,
    pid: u32,
    required_image_prefix: Option<&str>,
) -> bool {
    let pid_str = pid.to_string();
    for line in stdout.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('"') {
            continue;
        }
        let mut cols = trimmed.split("\",\"").map(|c| c.trim_matches('"'));
        let Some(image) = cols.next() else {
            continue;
        };
        let Some(found_pid) = cols.next() else {
            continue;
        };
        if found_pid.trim() == pid_str {
            if let Some(prefix) = required_image_prefix {
                return image
                    .to_ascii_lowercase()
                    .starts_with(&prefix.to_ascii_lowercase());
            }
            return true;
        }
    }
    false
}

const STDIO_RING_CAPACITY: usize = 256;
const PTY_SNAPSHOT_BYTES: usize = 64 * 1024;
const SHIM_SESSION_ENV_KEY: &str = "ORBIT_SHIM_SESSION_ID";

fn generate_shim_session_marker() -> String {
    let mut bytes = [0u8; 16];
    rand::rng().fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(32);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShimPidRecord {
    shim_pid: u32,
    #[serde(default)]
    child_pid: Option<u32>,
    #[serde(default)]
    child_pgid: Option<u32>,
    #[serde(default)]
    session_marker: Option<String>,
}

/// Derive the `.pid` sidecar path corresponding to a shim `.sock` path.
pub fn pid_file_path(socket_path: &Path) -> PathBuf {
    socket_path.with_extension("pid")
}

fn write_pid_file(
    socket_path: &Path,
    shim_pid: u32,
    child_pid: Option<u32>,
    child_pgid: Option<u32>,
    session_marker: Option<&str>,
) {
    let rec = ShimPidRecord {
        shim_pid,
        child_pid,
        child_pgid,
        session_marker: session_marker.map(str::to_string),
    };
    if let Ok(json) = serde_json::to_string(&rec) {
        let path = pid_file_path(socket_path);
        if std::fs::write(&path, json).is_ok() {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
            }
        }
    }
}

fn read_pid_file(socket_path: &Path) -> Option<ShimPidRecord> {
    let raw = std::fs::read_to_string(pid_file_path(socket_path)).ok()?;
    serde_json::from_str::<ShimPidRecord>(&raw).ok()
}

#[cfg(unix)]
const UNIX_KILL_BINS: [&str; 3] = ["/bin/kill", "/usr/bin/kill", "kill"];

#[cfg(unix)]
fn build_kill_pid_args(pid: u32, signal: &str) -> Option<[String; 4]> {
    if pid <= 1 {
        return None;
    }
    let sig = signal.trim().trim_start_matches('-');
    if sig.is_empty() {
        return None;
    }
    Some([
        "-s".to_string(),
        sig.to_string(),
        "--".to_string(),
        pid.to_string(),
    ])
}

#[cfg(unix)]
fn build_kill_pgid_args(pgid: u32, signal: &str) -> Option<[String; 4]> {
    if pgid <= 1 {
        return None;
    }
    let sig = signal.trim().trim_start_matches('-');
    if sig.is_empty() {
        return None;
    }
    Some([
        "-s".to_string(),
        sig.to_string(),
        "--".to_string(),
        format!("-{pgid}"),
    ])
}

#[cfg(unix)]
fn run_unix_kill(args: [String; 4]) {
    for bin in UNIX_KILL_BINS {
        let status = std::process::Command::new(bin)
            .args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        if status.is_ok() {
            break;
        }
    }
}

#[cfg(unix)]
fn signal_pid(pid: u32, signal: &str) {
    if let Some(args) = build_kill_pid_args(pid, signal) {
        run_unix_kill(args);
    }
}

#[cfg(unix)]
fn signal_pid_group(pgid: u32, signal: &str) {
    if let Some(args) = build_kill_pgid_args(pgid, signal) {
        run_unix_kill(args);
    }
}

#[cfg(unix)]
fn is_orbit_shim_process(pid: u32, socket_path: &Path) -> bool {
    if pid <= 1 || pid == std::process::id() {
        return false;
    }
    let expected_sock = socket_path.to_string_lossy();
    if expected_sock.is_empty() {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(raw) = std::fs::read(format!("/proc/{pid}/cmdline")) {
            let args: Vec<String> = raw
                .split(|&b| b == 0)
                .filter(|s| !s.is_empty())
                .map(|s| String::from_utf8_lossy(s).into_owned())
                .collect();
            let has_shim = args.iter().any(|a| a == "shim");
            let has_matching_sock = args
                .windows(2)
                .any(|w| w[0] == "--socket" && w[1] == expected_sock.as_ref());
            return has_shim && has_matching_sock;
        }
    }
    std::process::Command::new("ps")
        .args(["-p", &pid.to_string(), "-o", "command="])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| {
            let cmd = String::from_utf8_lossy(&o.stdout);
            cmd.contains("shim") && cmd.contains("--socket") && cmd.contains(expected_sock.as_ref())
        })
        .unwrap_or(false)
}

#[cfg(windows)]
fn kill_process_tree_sync(pid: u32) {
    if pid == 0 || pid == std::process::id() {
        return;
    }
    use std::os::windows::process::CommandExt;
    let pid_str = pid.to_string();
    let _ = std::process::Command::new("taskkill")
        .args(["/PID", &pid_str, "/T", "/F"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(WIN_CREATE_NO_WINDOW)
        .status();
}

#[cfg(windows)]
async fn kill_process_tree_async(pid: u32) {
    if pid == 0 || pid == std::process::id() {
        return;
    }
    let pid_str = pid.to_string();
    let mut cmd = Command::new("taskkill");
    cmd.args(["/PID", &pid_str, "/T", "/F"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(WIN_CREATE_NO_WINDOW);
    let _ = cmd.status().await;
}

#[cfg(windows)]
fn is_orbit_shim_process(pid: u32, _socket_path: &Path) -> bool {
    if pid == 0 || pid == std::process::id() {
        return false;
    }
    use std::os::windows::process::CommandExt;
    let filter = format!("PID eq {pid}");
    std::process::Command::new("tasklist")
        .args(["/FI", &filter, "/NH", "/FO", "CSV"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(WIN_CREATE_NO_WINDOW)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| {
            let stdout = String::from_utf8_lossy(&o.stdout);
            parse_windows_tasklist_csv_match(&stdout, pid, Some("orbit"))
        })
        .unwrap_or(false)
}

#[cfg(not(any(unix, windows)))]
fn is_orbit_shim_process(_pid: u32, _socket_path: &Path) -> bool {
    false
}

#[cfg(unix)]
fn collect_descendant_and_marked_pids(root_pids: &[u32], marker: Option<&str>) -> Vec<u32> {
    let self_pid = std::process::id();
    let needle = marker
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|m| format!("{SHIM_SESSION_ENV_KEY}={m}"));

    let mut children_by_ppid: HashMap<u32, Vec<u32>> = HashMap::new();
    let mut parent_of: HashMap<u32, u32> = HashMap::new();
    let mut marked_pids: Vec<u32> = Vec::new();

    if let Ok(out) = std::process::Command::new("ps")
        .args(["-eo", "pid=,ppid="])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        && out.status.success()
    {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let mut parts = line.split_whitespace();
            let Some(pid) = parts.next().and_then(|p| p.parse::<u32>().ok()) else {
                continue;
            };
            let Some(ppid) = parts.next().and_then(|p| p.parse::<u32>().ok()) else {
                continue;
            };
            if pid <= 1 || pid == self_pid {
                continue;
            }
            parent_of.insert(pid, ppid);
            children_by_ppid.entry(ppid).or_default().push(pid);
        }
    }

    // Build self ancestor chain so a runaway match never signals our own ancestors.
    let mut ancestors = std::collections::HashSet::new();
    ancestors.insert(self_pid);
    let mut cur = self_pid;
    for _ in 0..64 {
        let Some(&ppid) = parent_of.get(&cur) else {
            break;
        };
        if ppid <= 1 || !ancestors.insert(ppid) {
            break;
        }
        cur = ppid;
    }

    if let Some(ref marker_kv) = needle {
        #[cfg(target_os = "linux")]
        {
            for &pid in parent_of.keys() {
                if ancestors.contains(&pid) {
                    continue;
                }
                if let Ok(raw) = std::fs::read(format!("/proc/{pid}/environ"))
                    && raw
                        .split(|&b| b == 0)
                        .any(|entry| entry == marker_kv.as_bytes())
                {
                    marked_pids.push(pid);
                }
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            if let Ok(out) = std::process::Command::new("ps")
                .args(["-eww", "-o", "pid=,command="])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                && out.status.success()
            {
                for line in String::from_utf8_lossy(&out.stdout).lines() {
                    let trimmed = line.trim_start();
                    let Some((pid_str, rest)) = trimmed.split_once(char::is_whitespace) else {
                        continue;
                    };
                    let Ok(pid) = pid_str.parse::<u32>() else {
                        continue;
                    };
                    if pid <= 1 || ancestors.contains(&pid) {
                        continue;
                    }
                    if rest.split_whitespace().any(|tok| tok == marker_kv.as_str()) {
                        marked_pids.push(pid);
                    }
                }
            }
        }
    }

    let mut targets = std::collections::HashSet::new();
    let mut queue: VecDeque<u32> = VecDeque::new();
    for &root in root_pids {
        if root > 1 && !ancestors.contains(&root) && targets.insert(root) {
            queue.push_back(root);
        }
    }
    for pid in marked_pids {
        if pid > 1 && !ancestors.contains(&pid) && targets.insert(pid) {
            queue.push_back(pid);
        }
    }
    while let Some(pid) = queue.pop_front() {
        if let Some(kids) = children_by_ppid.get(&pid) {
            for &kid in kids {
                if kid > 1 && !ancestors.contains(&kid) && targets.insert(kid) {
                    queue.push_back(kid);
                }
            }
        }
    }
    let mut ordered: Vec<u32> = targets.into_iter().collect();
    ordered.sort_unstable_by(|a, b| b.cmp(a));
    ordered
}

#[cfg(unix)]
fn signal_descendants_and_marked(root_pids: &[u32], marker: Option<&str>, signal: &str) {
    for pid in collect_descendant_and_marked_pids(root_pids, marker) {
        signal_pid(pid, signal);
        signal_pid_group(pid, signal);
    }
}

/// Terminate a child, its process group, and any backgrounded/detached descendants sharing its
/// session marker, returning `(reaped, exit_code)` where `reaped` is `true` only once
/// `child.wait()` has confirmed the child actually exited.
async fn terminate_child_process_group(
    child: &mut tokio::process::Child,
    session_marker: Option<&str>,
) -> (bool, Option<i32>) {
    #[cfg(unix)]
    let child_pid = child.id();
    #[cfg(unix)]
    let extra_targets = child_pid
        .map(|pid| collect_descendant_and_marked_pids(&[pid], session_marker))
        .unwrap_or_default();
    #[cfg(unix)]
    if let Some(pid) = child_pid {
        // Child was spawned with `process_group(0)` so its PGID equals its PID.
        signal_pid_group(pid, "-TERM");
        for &target in &extra_targets {
            signal_pid(target, "-TERM");
            signal_pid_group(target, "-TERM");
        }
        if let Ok(Ok(status)) = tokio::time::timeout(Duration::from_millis(150), child.wait()).await
        {
            signal_pid_group(pid, "-KILL");
            for &target in &extra_targets {
                signal_pid(target, "-KILL");
                signal_pid_group(target, "-KILL");
            }
            if let Some(m) = session_marker {
                signal_descendants_and_marked(&[], Some(m), "-KILL");
            }
            return (true, status.code());
        }
        signal_pid_group(pid, "-KILL");
        for &target in &extra_targets {
            signal_pid(target, "-KILL");
            signal_pid_group(target, "-KILL");
        }
        if let Some(m) = session_marker {
            signal_descendants_and_marked(&[], Some(m), "-KILL");
        }
    }
    #[cfg(windows)]
    {
        let _ = session_marker;
        if let Some(pid) = child.id() {
            kill_process_tree_async(pid).await;
        }
    }
    let _ = child.kill().await;
    match tokio::time::timeout(Duration::from_secs(1), child.wait()).await {
        Ok(Ok(status)) => (true, status.code()),
        _ => (false, None),
    }
}

async fn reap_recorded_shim_pid(rec: &ShimPidRecord, socket_path: &Path) {
    #[cfg(unix)]
    {
        if rec.shim_pid <= 1 || rec.shim_pid == std::process::id() {
            return;
        }
        if !is_pid_alive(rec.shim_pid) || !is_orbit_shim_process(rec.shim_pid, socket_path) {
            if let Some(marker) = rec.session_marker.as_deref() {
                signal_descendants_and_marked(&[], Some(marker), "-KILL");
            }
            return;
        }
        let safe_child_pgid = rec
            .child_pgid
            .filter(|&pgid| pgid > 1 && pgid != std::process::id() && pgid != rec.shim_pid);
        let marker = rec.session_marker.as_deref();
        let snapshot_roots: Vec<u32> = [rec.child_pid, Some(rec.shim_pid)]
            .into_iter()
            .flatten()
            .filter(|&p| p > 1 && p != std::process::id())
            .collect();
        let initial_descendants = collect_descendant_and_marked_pids(&snapshot_roots, marker);
        // Give a recently signalled shim a brief grace window to exit on its own.
        for _ in 0..6 {
            if !is_pid_alive(rec.shim_pid) {
                for pid in &initial_descendants {
                    signal_pid(*pid, "-KILL");
                    signal_pid_group(*pid, "-KILL");
                }
                if let Some(m) = marker {
                    signal_descendants_and_marked(&[], Some(m), "-KILL");
                }
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if let Some(pgid) = safe_child_pgid {
            signal_pid_group(pgid, "-TERM");
        }
        for &pid in &initial_descendants {
            if pid != rec.shim_pid {
                signal_pid(pid, "-TERM");
                signal_pid_group(pid, "-TERM");
            }
        }
        signal_pid(rec.shim_pid, "-TERM");
        for _ in 0..8 {
            if !is_pid_alive(rec.shim_pid) {
                if let Some(pgid) = safe_child_pgid {
                    signal_pid_group(pgid, "-KILL");
                }
                for &pid in &initial_descendants {
                    if pid != rec.shim_pid {
                        signal_pid(pid, "-KILL");
                        signal_pid_group(pid, "-KILL");
                    }
                }
                if let Some(m) = marker {
                    signal_descendants_and_marked(&[], Some(m), "-KILL");
                }
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if let Some(pgid) = safe_child_pgid {
            signal_pid_group(pgid, "-KILL");
        }
        for &pid in &initial_descendants {
            if pid != rec.shim_pid {
                signal_pid(pid, "-KILL");
                signal_pid_group(pid, "-KILL");
            }
        }
        if let Some(m) = marker {
            signal_descendants_and_marked(&[], Some(m), "-KILL");
        }
        signal_pid(rec.shim_pid, "-KILL");
        for _ in 0..4 {
            if !is_pid_alive(rec.shim_pid) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }
    #[cfg(windows)]
    {
        if rec.shim_pid <= 1 || rec.shim_pid == std::process::id() {
            return;
        }
        if !is_pid_alive(rec.shim_pid) || !is_orbit_shim_process(rec.shim_pid, socket_path) {
            return;
        }
        if let Some(child_pid) = rec
            .child_pid
            .filter(|&p| p > 1 && p != std::process::id() && p != rec.shim_pid)
        {
            kill_process_tree_async(child_pid).await;
        }
        kill_process_tree_async(rec.shim_pid).await;
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (rec, socket_path);
    }
}

fn reap_recorded_shim_pid_sync(rec: &ShimPidRecord, socket_path: &Path) {
    #[cfg(unix)]
    {
        if rec.shim_pid <= 1 || rec.shim_pid == std::process::id() {
            return;
        }
        if !is_pid_alive(rec.shim_pid) || !is_orbit_shim_process(rec.shim_pid, socket_path) {
            return;
        }
        let safe_child_pgid = rec
            .child_pgid
            .filter(|&pgid| pgid > 1 && pgid != std::process::id() && pgid != rec.shim_pid);
        if let Some(pgid) = safe_child_pgid {
            signal_pid_group(pgid, "-TERM");
        }
        signal_pid(rec.shim_pid, "-TERM");
        std::thread::sleep(Duration::from_millis(50));
        if is_pid_alive(rec.shim_pid) {
            if let Some(pgid) = safe_child_pgid {
                signal_pid_group(pgid, "-KILL");
            }
            signal_pid(rec.shim_pid, "-KILL");
        }
    }
    #[cfg(windows)]
    {
        if rec.shim_pid <= 1 || rec.shim_pid == std::process::id() {
            return;
        }
        if !is_pid_alive(rec.shim_pid) || !is_orbit_shim_process(rec.shim_pid, socket_path) {
            return;
        }
        if let Some(child_pid) = rec
            .child_pid
            .filter(|&p| p > 1 && p != std::process::id() && p != rec.shim_pid)
        {
            kill_process_tree_sync(child_pid);
        }
        kill_process_tree_sync(rec.shim_pid);
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (rec, socket_path);
    }
}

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

fn validate_spawn_spec(spec: &ShimSpawnSpec) -> Result<(), ShimError> {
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

fn unlink_cleanup_paths(paths: &[PathBuf]) {
    for path in paths {
        let _ = std::fs::remove_file(path);
    }
}

/// RAII guard that unlinks `cleanup_paths` only if shim startup fails BEFORE the managed child
/// process is spawned. Once the child is launched, call [`Self::disarm`] so cleanup is performed
/// strictly after the child actually exits.
struct PreSpawnCleanupGuard<'a> {
    paths: &'a [PathBuf],
    armed: bool,
}

impl<'a> PreSpawnCleanupGuard<'a> {
    fn new(paths: &'a [PathBuf]) -> Self {
        Self { paths, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PreSpawnCleanupGuard<'_> {
    fn drop(&mut self) {
        if self.armed {
            unlink_cleanup_paths(self.paths);
        }
    }
}

/// Hard upper bound (4 MiB) for a serialized [`ShimSpawnSpec`] read from stdin.
pub const MAX_SHIM_SPEC_BYTES: usize = 4 * 1024 * 1024;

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

/// Snapshot returned by [`ShimClient::query_reattach_state`] during cold reattach reconciliation
/// (R16-01 / R16-03 / R17-01 / R17-02 / R17-03).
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

/// Result returned by [`ShimClient::query_control_responses_in_band`] (`R40-03`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimControlResponseQueryResult {
    pub responses: Vec<ShimControlResponseRecord>,
    pub supported: bool,
    pub ledger_error: bool,
    pub shim_instance_id: Option<String>,
}

/// Per-key entry returned in [`ShimFrame::QueryWriteStatusAck`] (R22-03 / R22-04).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ShimWriteStatusEntry {
    pub idempotency_key: String,
    pub status: ShimWriteStatus,
}

/// Result returned by [`ShimClient::query_write_status`] (R22-03 / R22-04 / R22-05 / R27-03).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShimWriteStatusQueryResult {
    pub entries: Vec<ShimWriteStatusEntry>,
    pub supported: bool,
    /// Physical `shim_instance_id` reported by the responding shim process (R27-03).
    pub shim_instance_id: Option<String>,
}

/// Snapshot returned by [`ShimClient::query_dispatched_prompts`] when verifying specific stable
/// `idempotency_key`s against a surviving shim generation (including unacknowledged records whose
/// entries aged out of the 4,096 `AttachAck` snapshot window) (R18-05 / R27-03).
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

fn write_exit_ledger_atomic(path: &Path, snap: &ShimExitLedgerSnapshot) {
    let Some(parent) = path.parent() else {
        return;
    };
    if !parent.is_dir() {
        return;
    }
    #[cfg(unix)]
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
    if file.write_all(&bytes).is_err() || file.sync_all().is_err() {
        drop(file);
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    drop(file);
    if std::fs::rename(&tmp, path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// Reads and verifies a `ShimExitLedgerSnapshot` on disk, strictly checking non-symlink regular
/// file ownership (Unix UID match) and exact physical `shim_instance_id` equality (R27-03).
pub fn read_verified_exit_ledger(
    path: &Path,
    expected_shim_instance_id: &str,
) -> Option<ShimExitLedgerSnapshot> {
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
            let formatted = match code {
                Some(c) => format!("control rejected ({c}): {msg}"),
                None => format!("control rejected: {msg}"),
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

fn sha256_hex_bytes(data: &[u8]) -> String {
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
fn write_self_sealed_control_response_ledger_0600(
    path: &Path,
    records: &[ShimControlResponseRecord],
) -> std::io::Result<()> {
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
    if let Err(err) = file
        .write_all(encoded.as_bytes())
        .and_then(|()| file.sync_all())
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    if let Err(err) = std::fs::rename(&tmp_path, path) {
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

fn parse_control_response_jsonl_bytes(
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
    let mut spills = std::collections::BTreeSet::new();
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
    acked_rpc_keys: &std::collections::HashSet<String>,
) -> std::io::Result<()> {
    prune_control_response_ledger_file_with_validator(path, acked_rpc_keys, |_| Ok(()))
}

/// Like [`prune_control_response_ledger_file`], additionally requiring `validate_records` to pass
/// BEFORE migrating any legacy pair or modifying/deleting `path` (`R44-02` / `R44-04`).
pub fn prune_control_response_ledger_file_with_validator<F>(
    path: &Path,
    acked_rpc_keys: &std::collections::HashSet<String>,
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
enum ControlDiskLookup {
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
struct ControlWriteDiskLedger {
    order: VecDeque<String>,
    keys: std::collections::HashSet<String>,
    max_entries: usize,
    disk_path: Option<PathBuf>,
    evicted: bool,
    disk_healthy: bool,
    committed_records: u64,
    committed_bytes: u64,
    committed_hasher: sha2::Sha256,
}

impl ControlWriteDiskLedger {
    fn new(disk_path: Option<PathBuf>) -> Self {
        use sha2::Digest as _;
        let disk_healthy = disk_path.is_some();
        Self {
            order: VecDeque::new(),
            keys: std::collections::HashSet::new(),
            max_entries: 65_536,
            disk_path,
            evicted: false,
            disk_healthy,
            committed_records: 0,
            committed_bytes: 0,
            committed_hasher: sha2::Sha256::new(),
        }
    }

    fn lookup(&self, key: &str) -> ControlDiskLookup {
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
        #[cfg(unix)]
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

    fn record_delivered(&mut self, key: &str) {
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
            #[cfg(unix)]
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

    fn snapshot(&self) -> Vec<String> {
        self.order.iter().cloned().collect()
    }
}

/// Persistent `0600` single-file self-sealed control-response ledger owned by a physical stdio
/// `orbit-shim` instance (`R40-03` / `R40-05` / `R41-04` / `R41-05` / `R42-03`).
struct ControlResponseDiskLedger {
    shim_instance_id: String,
    disk_dir: Option<PathBuf>,
    tracked_rpc_keys: HashMap<String, String>,
    unacked_responses: HashMap<String, ShimControlResponseRecord>,
}

impl ControlResponseDiskLedger {
    fn new(shim_instance_id: String, disk_dir: Option<PathBuf>) -> Self {
        Self {
            shim_instance_id,
            disk_dir,
            tracked_rpc_keys: HashMap::new(),
            unacked_responses: HashMap::new(),
        }
    }

    fn register_control_rpc(&mut self, rpc_key: &str, control_write_id: &str) {
        let rk = rpc_key.trim();
        let cwid = control_write_id.trim();
        if rk.is_empty() {
            return;
        }
        self.tracked_rpc_keys
            .insert(rk.to_string(), cwid.to_string());
    }

    fn maybe_capture_stdout_line(&mut self, frame_seq: u64, line: &str) {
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

    fn query(&self, rpc_keys: &[String]) -> (Vec<ShimControlResponseRecord>, bool) {
        let mut wanted: std::collections::HashSet<&str> = std::collections::HashSet::new();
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
    fn acknowledge(&mut self, rpc_keys: &[String]) -> bool {
        let acked: std::collections::HashSet<String> = rpc_keys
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

struct ControlLedgerCleanupGuard {
    path: Option<PathBuf>,
}

impl Drop for ControlLedgerCleanupGuard {
    fn drop(&mut self) {
        if let Some(ref path) = self.path {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// Three-state outcome returned by [`reattach_existing_shim_after`] so callers NEVER kill or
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

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct DispatchedPromptSnapshot {
    records: Vec<DispatchedPromptRecord>,
    truncated: bool,
    evicted_through_seq: Option<u64>,
}

/// Outbound prompt deduplication and reattach-reconciliation tracker owned by a surviving stdio
/// `orbit-shim` generation (R16-01 / R17-02 / R18-05):
/// - `unacked_records` retains EVERY outbound prompt record NOT YET persistently acknowledged by
///   `orbit-daemon` (`ShimFrame::AckDispatched`), completely separate from the 4,096 `AttachAck`
///   snapshot window (capped at `max_unacked_entries = 65_536` as a hard OOM guardrail), so a
///   prompt whose Phase B SQLite commit transiently failed can ALWAYS be settled by exact key query
///   (`ShimFrame::QueryDispatched`) even after 4,100+ subsequent writes on the same shim;
/// - `acked_keys` / `acked_order` retain daemon-acknowledged keys in a bounded LRU
///   (`max_acked_dedup_entries = 65_536`) so steady-state dedup memory is strictly bounded instead
///   of growing unboundedly across millions of turns;
/// - `recent_order` / `recent_records` retain ordered `DispatchedPromptRecord` snapshots for
///   `AttachAck` up to `max_snapshot_entries` (4,096 by default), setting `truncated` and
///   `evicted_through_seq` whenever any record leaves the snapshot window so recovery cleanly
///   distinguishes "delivered", "provably unsent", and "out of provable window".
#[derive(Debug)]
struct DispatchedPromptLog {
    unacked_order: VecDeque<String>,
    unacked_records: HashMap<String, DispatchedPromptRecord>,
    unacked_truncated: bool,
    unacked_evicted_through_seq: Option<u64>,
    acked_order: VecDeque<String>,
    acked_keys: std::collections::HashSet<String>,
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

    #[cfg(test)]
    fn with_snapshot_capacity(max_snapshot_entries: usize) -> Self {
        Self::with_capacities(
            max_snapshot_entries,
            Self::DEFAULT_MAX_UNACKED_ENTRIES,
            Self::DEFAULT_MAX_ACKED_DEDUP_ENTRIES,
        )
    }

    fn with_capacities(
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
            acked_keys: std::collections::HashSet::new(),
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

    fn contains(&self, message_id: &str) -> bool {
        self.unacked_records.contains_key(message_id)
            || self.recent_records.contains_key(message_id)
            || self.acked_keys.contains(message_id)
    }

    fn record(&mut self, rec: DispatchedPromptRecord) {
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
    fn acknowledge(&mut self, message_ids: &[String]) {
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

    fn snapshot(&self) -> DispatchedPromptSnapshot {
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
    fn query(&self, message_ids: &[String]) -> DispatchedPromptSnapshot {
        let mut records = Vec::new();
        let mut seen = std::collections::HashSet::new();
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

    fn find_after_seq(&self, message_id: &str) -> Option<u64> {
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
    fn remove_unconfirmed(&mut self, message_id: &str) {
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

    fn has_unacked(&self) -> bool {
        !self.unacked_records.is_empty()
    }

    fn all_known_records(&self) -> Vec<DispatchedPromptRecord> {
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for id in &self.unacked_order {
            if let Some(rec) = self.unacked_records.get(id)
                && seen.insert(rec.message_id.clone())
            {
                out.push(rec.clone());
            }
        }
        for id in &self.recent_order {
            if let Some(rec) = self.recent_records.get(id)
                && seen.insert(rec.message_id.clone())
            {
                out.push(rec.clone());
            }
        }
        out
    }

    #[cfg(test)]
    fn unacked_len(&self) -> usize {
        self.unacked_records.len()
    }

    #[cfg(test)]
    fn acked_dedup_len(&self) -> usize {
        self.acked_keys.len()
    }
}

#[derive(Debug, Clone)]
struct WriteAckOutcome {
    ok: bool,
    already_delivered: bool,
    confirmed_failed: bool,
    error: Option<String>,
}

impl WriteAckOutcome {
    fn delivered(already_delivered: bool) -> Self {
        Self {
            ok: true,
            already_delivered,
            confirmed_failed: false,
            error: None,
        }
    }

    fn failed(error: impl Into<String>, confirmed_failed: bool) -> Self {
        Self {
            ok: false,
            already_delivered: false,
            confirmed_failed,
            error: Some(error.into()),
        }
    }
}

type WriteAckReply = oneshot::Sender<WriteAckOutcome>;
type PendingWriteAckMap = Arc<Mutex<std::collections::HashMap<String, WriteAckReply>>>;
type PendingWriteStatusQueryMap =
    Arc<Mutex<std::collections::HashMap<String, oneshot::Sender<ShimWriteStatusQueryResult>>>>;
type PendingControlResponseQueryMap =
    Arc<Mutex<std::collections::HashMap<String, oneshot::Sender<ShimControlResponseQueryResult>>>>;
type PendingControlResponseAckMap =
    Arc<Mutex<std::collections::HashMap<String, oneshot::Sender<bool>>>>;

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

enum BeginWriteAction {
    StartNew,
    AlreadyDelivered,
    AttachedToInFlight,
}

/// Per-shim bounded idempotent write ledger shared between UDS connection handlers and the serial
/// `child_stdin` writer task (R22-01 / R22-03 / R22-04):
/// - `Delivered` keys are NEVER written to `child_stdin` a second time; retries immediately receive
///   `WriteStdinAck { ok: true, already_delivered: true }` without touching `in_tx`.
/// - `InFlight` keys (e.g. a peer paused reading stdin causing a prior caller's 4s ack wait to
///   time out) NEVER enqueue a duplicate write; retries attach their waiter directly onto the
///   existing `InFlight` entry and receive the single physical write's true outcome.
/// - `Failed` keys (e.g. `BrokenPipe`) return `WriteStdinAck { ok: false, confirmed_failed: true }`
///   and permit clean same-key retries once the failure is resolved.
/// - `QueryWriteStatus` reads this ledger directly without blocking behind `in_tx` or `child_stdin`.
struct WriteIdempotencyLedger {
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
    fn begin_or_attach(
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

    fn is_delivered(&self, key: &str) -> bool {
        matches!(
            self.entries.get(key),
            Some(WriteLedgerSlot::Delivered { .. })
        )
    }

    fn record_failed_without_start(&mut self, key: &str, error: String) {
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

    fn finish_delivered(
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

    fn finish_failed(&mut self, key: &str, error: String, confirmed_failed: bool) {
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
    fn cancel_in_flight_indeterminate(&mut self, key: &str, error: String) {
        if let Some(WriteLedgerSlot::InFlight { waiters, .. }) = self.entries.remove(key) {
            for tx in waiters {
                let _ = tx.send(WriteAckOutcome::failed(error.clone(), false));
            }
        }
    }

    fn fail_all_in_flight(&mut self, error: &str) {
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

    fn query(
        &self,
        keys: &[String],
        dispatched_log: &DispatchedPromptLog,
    ) -> Vec<ShimWriteStatusEntry> {
        self.query_with_control(keys, dispatched_log, None)
    }

    fn query_with_control(
        &self,
        keys: &[String],
        dispatched_log: &DispatchedPromptLog,
        control_ledger: Option<&ControlWriteDiskLedger>,
    ) -> Vec<ShimWriteStatusEntry> {
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for raw in keys {
            let key = raw.trim();
            if key.is_empty() || !seen.insert(key.to_string()) {
                continue;
            }
            let status = match self.entries.get(key) {
                Some(WriteLedgerSlot::InFlight { meta, .. }) => {
                    ShimWriteStatus::InFlight { meta: meta.clone() }
                }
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

    fn snapshot_all(&self, dispatched_log: &DispatchedPromptLog) -> Vec<ShimWriteStatusEntry> {
        let mut keys: Vec<String> = self.order.iter().cloned().collect();
        for rec in dispatched_log.all_known_records() {
            if !self.entries.contains_key(&rec.message_id) {
                keys.push(rec.message_id);
            }
        }
        self.query(&keys, dispatched_log)
    }

    fn control_keys_in_flight_or_delivered(&self) -> Vec<String> {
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

enum StdioShimCommand {
    Frame(ShimFrame),
    WriteStdinWithAck {
        line: String,
        idempotency_key: Option<String>,
        control_write_id: Option<String>,
        control_rpc_key: Option<String>,
        turn_id: Option<String>,
        reply_tx: Option<WriteAckReply>,
    },
    SyncDispatched(oneshot::Sender<DispatchedPromptSnapshot>),
    SyncQueryDispatched {
        message_ids: Vec<String>,
        reply_tx: oneshot::Sender<DispatchedPromptSnapshot>,
    },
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

/// Shared cancel-safe UDS frame reader for [`ShimClient`] (`connect_with_cursor` and
/// `from_stream`). Keeps reading control acknowledgments (`QueryWriteStatusAck` / `WriteStdinAck`
/// / `QueryControlResponsesAck` / `AckControlResponsesAck`) even when the 512-slot `out_tx` data
/// channel is temporarily full during large multi-hundred frame bursts (R26-03 / R40-03 / R41-04),
/// preventing head-of-line deadlocks on in-band ledger queries!
#[allow(clippy::too_many_arguments)]
async fn pump_shim_reader_loop<R: tokio::io::AsyncRead + Unpin>(
    mut read_half: R,
    mut pending_bytes: Vec<u8>,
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

    let mut tmp = [0u8; 8192];
    let mut eof = false;
    loop {
        while let Some(nl) = pending_bytes.iter().position(|&b| b == b'\n') {
            let mut raw: Vec<u8> = pending_bytes.drain(..=nl).collect();
            if raw.last() == Some(&b'\n') {
                raw.pop();
            }
            if raw.last() == Some(&b'\r') {
                raw.pop();
            }
            if let Ok(line) = std::str::from_utf8(&raw)
                && let Ok(frame) = serde_json::from_str::<ShimFrame>(line)
                && !handle_frame(frame, &mut pending_out)
            {
                eof = true;
                pending_out.clear();
                break;
            }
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
                        pending_bytes.extend_from_slice(&tmp[..n]);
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
                            // Modern cursor-aware shim confirmed our cursor; every subsequent
                            // frame is strictly unseen (`seq > after_seq`).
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
                            // Legacy shim dumping its unsequenced ring buffer — discard burst.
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
                Ok(Ok(None)) => break,
                Ok(Err(_)) => break,
                Err(_) => break,
            }
        }

        let (in_tx, mut in_rx) = mpsc::channel::<(ShimFrame, Option<oneshot::Sender<bool>>)>(256);
        let (out_tx, out_rx) = mpsc::channel::<ShimFrame>(512);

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

        let pending_write_acks: PendingWriteAckMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_write_acks_reader = Arc::clone(&pending_write_acks);
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_write_status_reader = Arc::clone(&pending_write_status_queries);
        let pending_control_response_queries: PendingControlResponseQueryMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_control_responses_reader = Arc::clone(&pending_control_response_queries);
        let pending_control_response_acks: PendingControlResponseAckMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_control_acks_reader = Arc::clone(&pending_control_response_acks);
        let control_waiter_notify = Arc::new(tokio::sync::Notify::new());
        let control_waiter_notify_reader = Arc::clone(&control_waiter_notify);

        let buf_reader = lines.into_inner();
        let initial_bytes = buf_reader.buffer().to_vec();
        let raw_read_half = buf_reader.into_inner();
        tokio::spawn(pump_shim_reader_loop(
            raw_read_half,
            initial_bytes,
            preloaded,
            out_tx,
            pending_write_acks_reader,
            pending_write_status_reader,
            pending_control_responses_reader,
            pending_control_acks_reader,
            control_waiter_notify_reader,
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
        let (read_half, mut write_half) = stream.into_split();
        let (in_tx, mut in_rx) = mpsc::channel::<(ShimFrame, Option<oneshot::Sender<bool>>)>(256);
        let (out_tx, out_rx) = mpsc::channel::<ShimFrame>(512);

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

        let pending_write_acks: PendingWriteAckMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_write_acks_reader = Arc::clone(&pending_write_acks);
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_write_status_reader = Arc::clone(&pending_write_status_queries);
        let pending_control_response_queries: PendingControlResponseQueryMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_control_responses_reader = Arc::clone(&pending_control_response_queries);
        let pending_control_response_acks: PendingControlResponseAckMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_control_acks_reader = Arc::clone(&pending_control_response_acks);
        let control_waiter_notify = Arc::new(tokio::sync::Notify::new());
        let control_waiter_notify_reader = Arc::clone(&control_waiter_notify);

        tokio::spawn(pump_shim_reader_loop(
            read_half,
            Vec::new(),
            preloaded,
            out_tx,
            pending_write_acks_reader,
            pending_write_status_reader,
            pending_control_responses_reader,
            pending_control_acks_reader,
            control_waiter_notify_reader,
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
        let pending_write_acks: PendingWriteAckMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
        let pending_write_status_queries: PendingWriteStatusQueryMap =
            Arc::new(Mutex::new(std::collections::HashMap::new()));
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
                pending_control_response_queries: Arc::new(Mutex::new(
                    std::collections::HashMap::new(),
                )),
                control_resp_seq: Arc::new(AtomicU64::new(1)),
                pending_control_response_acks: Arc::new(Mutex::new(
                    std::collections::HashMap::new(),
                )),
                control_ack_seq: Arc::new(AtomicU64::new(1)),
                control_waiter_notify,
            },
            out_tx,
        )
    }

    /// Constructs a read-only offline replay `ShimClient` backed by preserved `ShimFrame`s and an
    /// authoritative [`ShimExitLedgerSnapshot`] (R27-03). Spawns ZERO child processes, opens ZERO
    /// sockets, refuses all outbound `WriteStdin` frames fail-closed, and answers in-band
    /// `QueryWriteStatus` from the verified exit ledger so all 6 providers can replay preserved
    /// frames through their exact production parsers without duplicating delivery!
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
/// `seq > after_seq` (R18-01):
/// - Outer deadline (`1500 ms` Unix / `3000 ms` Windows) strictly exceeds `connect_with_cursor`'s
///   internal `800 ms` handshake deadline, which in turn strictly exceeds the server's unified
///   `150 ms` `SyncDispatched` barrier;
/// - Distinguishes [`ShimReattachOutcome::Attached`], [`ShimReattachOutcome::AliveButBusy`] (socket
///   reachable or recorded PID alive despite transient timeout/backpressure — callers MUST NOT kill
///   or replace the process!), and [`ShimReattachOutcome::ConfirmedDead`] (safe to clean up & spawn
///   a fresh shim).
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
/// When `after_seq` is `None` (e.g. upgrading from a daemon that hadn't persisted cursors yet),
/// sends `Some(u64::MAX)` so a modern shim skips historical ring frames and only delivers new live
/// frames, while legacy unsequenced ring dumps are drained automatically.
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

/// Maximum usable Unix Domain Socket path length in bytes (excluding trailing NUL):
/// Darwin/BSD `sun_path` is 104 bytes (`103` usable); Linux `sun_path` is 108 bytes (`107` usable).
#[cfg(unix)]
pub const MAX_UNIX_SOCKET_PATH_BYTES: usize = if cfg!(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)) {
    103
} else {
    107
};

#[cfg(unix)]
pub fn validate_unix_socket_path_len(socket_path: &Path) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let len = socket_path.as_os_str().as_bytes().len();
    if len > MAX_UNIX_SOCKET_PATH_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!(
                "unix socket path ({len} bytes) exceeds platform sun_path limit ({MAX_UNIX_SOCKET_PATH_BYTES} bytes): {}",
                socket_path.display()
            ),
        ));
    }
    Ok(())
}

#[cfg(unix)]
fn current_unix_uid() -> std::io::Result<u32> {
    use std::os::unix::fs::MetadataExt;
    static CACHED_UID: OnceLock<u32> = OnceLock::new();
    if let Some(&uid) = CACHED_UID.get() {
        return Ok(uid);
    }
    #[cfg(target_os = "linux")]
    if let Ok(meta) = std::fs::metadata("/proc/self") {
        let uid = meta.uid();
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }
    if let Ok(out) = std::process::Command::new("id")
        .arg("-u")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        && out.status.success()
        && let Ok(uid) = String::from_utf8_lossy(&out.stdout).trim().parse::<u32>()
    {
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }
    let probe = std::env::temp_dir().join(format!(
        ".orbit-uid-probe-{}-{}",
        std::process::id(),
        ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)?;
    let meta = file.metadata()?;
    drop(file);
    let _ = std::fs::remove_file(&probe);
    let uid = meta.uid();
    let _ = CACHED_UID.set(uid);
    Ok(uid)
}

#[cfg(unix)]
fn reject_if_symlink(path: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!("refusing to use symlink path: {}", path.display()),
        )),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Create (with mode `0700` on Unix) and verify a private directory: real directory (never a symlink),
/// owned by the current UID, and strictly mode `0700`.
pub fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        let my_uid = current_unix_uid()?;
        match std::fs::symlink_metadata(dir) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        format!(
                            "refusing to use symlinked private directory: {}",
                            dir.display()
                        ),
                    ));
                }
                if !meta.is_dir() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        format!(
                            "private directory path is not a directory: {}",
                            dir.display()
                        ),
                    ));
                }
                if meta.uid() != my_uid {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        format!(
                            "private directory {} is owned by uid {}, expected {}",
                            dir.display(),
                            meta.uid(),
                            my_uid
                        ),
                    ));
                }
                if meta.permissions().mode() & 0o777 != 0o700 {
                    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                let mut builder = std::fs::DirBuilder::new();
                builder.recursive(true).mode(0o700);
                if let Err(create_err) = builder.create(dir)
                    && create_err.kind() != std::io::ErrorKind::AlreadyExists
                {
                    return Err(create_err);
                }
            }
            Err(err) => return Err(err),
        }

        let meta = std::fs::symlink_metadata(dir)?;
        if meta.file_type().is_symlink()
            || !meta.is_dir()
            || meta.uid() != my_uid
            || meta.permissions().mode() & 0o777 != 0o700
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "private directory {} failed security verification (symlink={}, dir={}, uid={}, mode={:o})",
                    dir.display(),
                    meta.file_type().is_symlink(),
                    meta.is_dir(),
                    meta.uid(),
                    meta.permissions().mode() & 0o777
                ),
            ));
        }
        Ok(())
    }
    #[cfg(not(unix))]
    {
        std::fs::create_dir_all(dir)
    }
}

/// Resolve a private shim socket path under `home_dir/shims/<filename>` or, if that exceeds the
/// platform's Unix `sun_path` limit, under a verified per-UID `0700` fallback directory (`os-<uid>`).
pub fn resolve_private_shim_socket_path(
    home_dir: &Path,
    filename: &str,
    home_tag: &str,
) -> std::io::Result<PathBuf> {
    let shims_dir = home_dir.join("shims");
    let primary = shims_dir.join(filename);
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        if primary.as_os_str().as_bytes().len() <= MAX_UNIX_SOCKET_PATH_BYTES {
            ensure_private_dir(&shims_dir)?;
            return Ok(primary);
        }
        let uid = current_unix_uid()?;
        let fallback_name = format!("{home_tag}_{filename}");
        let temp_candidate_dir = std::env::temp_dir().join(format!("os-{uid}"));
        let fallback_dir = if temp_candidate_dir
            .join(&fallback_name)
            .as_os_str()
            .as_bytes()
            .len()
            <= MAX_UNIX_SOCKET_PATH_BYTES
        {
            temp_candidate_dir
        } else {
            PathBuf::from("/tmp").join(format!("os-{uid}"))
        };
        ensure_private_dir(&fallback_dir)?;
        let final_path = fallback_dir.join(&fallback_name);
        validate_unix_socket_path_len(&final_path)?;
        Ok(final_path)
    }
    #[cfg(not(unix))]
    {
        let _ = home_tag;
        std::fs::create_dir_all(&shims_dir)?;
        Ok(primary)
    }
}

fn ensure_shim_parent_dir(parent: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        let is_private_named = parent
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n == "shims" || n.starts_with("os-"));
        if is_private_named {
            return ensure_private_dir(parent);
        }
        match std::fs::metadata(parent) {
            Ok(meta) if meta.is_dir() => Ok(()),
            Ok(_) => Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("shim parent is not a directory: {}", parent.display()),
            )),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => ensure_private_dir(parent),
            Err(err) => Err(err),
        }
    }
    #[cfg(not(unix))]
    {
        std::fs::create_dir_all(parent)
    }
}

fn recorded_provider_targets(socket_path: &Path, shim_pid: u32) -> (Option<u32>, Option<u32>) {
    match read_pid_file(socket_path) {
        Some(rec) if rec.shim_pid == shim_pid => {
            let safe_child_pid = rec
                .child_pid
                .filter(|&p| p > 1 && p != std::process::id() && p != shim_pid);
            let safe_child_pgid = rec
                .child_pgid
                .filter(|&pg| pg > 1 && pg != std::process::id() && pg != shim_pid);
            (safe_child_pid, safe_child_pgid)
        }
        _ => (None, None),
    }
}

struct SpawnedChildGuard {
    child: Option<tokio::process::Child>,
    socket_path: PathBuf,
}

impl SpawnedChildGuard {
    fn new(child: tokio::process::Child, socket_path: PathBuf) -> Self {
        Self {
            child: Some(child),
            socket_path,
        }
    }

    fn take_stdin(&mut self) -> Option<tokio::process::ChildStdin> {
        self.child.as_mut().and_then(|c| c.stdin.take())
    }

    fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>> {
        match self.child.as_mut() {
            Some(c) => c.try_wait(),
            None => Ok(None),
        }
    }

    async fn wait_exit(&mut self) -> std::io::Result<std::process::ExitStatus> {
        match self.child.as_mut() {
            Some(c) => c.wait().await,
            None => Err(std::io::Error::other("missing spawned shim child")),
        }
    }

    fn disarm(&mut self) {
        if let Some(mut child) = self.child.take()
            && let Ok(handle) = tokio::runtime::Handle::try_current()
        {
            // Reap the detached child asynchronously once it exits so terminated shims
            // never accumulate as `<defunct>` zombies under the daemon.
            handle.spawn(async move {
                let _ = child.wait().await;
            });
        }
    }

    async fn kill_and_reap(&mut self) {
        let Some(child) = self.child.as_mut() else {
            return;
        };
        let shim_pid = child.id();
        // If the shim already recorded a spawned provider process group in its `.pid`
        // sidecar, signal the provider group alongside the shim group so startup aborts
        // never leave an orphaned provider process group behind.
        #[cfg(unix)]
        if let Some(pid) = shim_pid {
            let (_, child_pgid) = recorded_provider_targets(&self.socket_path, pid);
            if let Some(pgid) = child_pgid {
                signal_pid_group(pgid, "-TERM");
            }
        }
        #[cfg(windows)]
        if let Some(pid) = shim_pid {
            let (child_pid, _) = recorded_provider_targets(&self.socket_path, pid);
            if let Some(cpid) = child_pid {
                kill_process_tree_async(cpid).await;
            }
        }

        let (reaped, _) = terminate_child_process_group(child, None).await;

        // Re-read the `.pid` sidecar after terminating the shim in case it finished
        // spawning and recording its provider child right before exiting.
        if let Some(pid) = shim_pid {
            #[cfg(unix)]
            {
                let (_, child_pgid) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(pgid) = child_pgid {
                    signal_pid_group(pgid, "-KILL");
                }
            }
            #[cfg(windows)]
            {
                let (child_pid, _) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(cpid) = child_pid {
                    kill_process_tree_async(cpid).await;
                }
            }

            if read_pid_file(&self.socket_path).is_some_and(|rec| rec.shim_pid == pid) {
                let _ = std::fs::remove_file(&self.socket_path);
                let _ = std::fs::remove_file(pid_file_path(&self.socket_path));
            }
        }

        if reaped {
            self.child = None;
        }
    }
}

impl Drop for SpawnedChildGuard {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let shim_pid = child.id();
            #[cfg(unix)]
            if let Some(pid) = shim_pid {
                let (_, child_pgid) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(pgid) = child_pgid {
                    signal_pid_group(pgid, "-KILL");
                }
                signal_pid_group(pid, "-KILL");
                // Re-check in case the shim wrote child_pgid right before SIGKILL landed.
                let (_, post_pgid) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(pgid) = post_pgid
                    && post_pgid != child_pgid
                {
                    signal_pid_group(pgid, "-KILL");
                }
            }
            #[cfg(windows)]
            if let Some(pid) = shim_pid {
                let (child_pid, _) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(cpid) = child_pid {
                    kill_process_tree_sync(cpid);
                }
                kill_process_tree_sync(pid);
                let (post_cpid, _) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(cpid) = post_cpid
                    && post_cpid != child_pid
                {
                    kill_process_tree_sync(cpid);
                }
            }
            let _ = child.start_kill();
            if let Some(pid) = shim_pid
                && read_pid_file(&self.socket_path).is_some_and(|rec| rec.shim_pid == pid)
            {
                let _ = std::fs::remove_file(&self.socket_path);
                let _ = std::fs::remove_file(pid_file_path(&self.socket_path));
            }
        }
    }
}

fn build_detached_shim_command(orbit_exe: &Path, socket_path: &Path) -> std::process::Command {
    let mut std_cmd = std::process::Command::new(orbit_exe);
    std_cmd
        .arg("shim")
        .arg("--socket")
        .arg(socket_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let watchdog_pid = TEST_PARENT_PID_WATCHDOG.load(Ordering::Relaxed);
    if watchdog_pid > 0 {
        std_cmd.env("ORBIT_SHIM_WATCHDOG_PID", watchdog_pid.to_string());
    }

    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        std_cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        std_cmd.creation_flags(WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW);
    }

    std_cmd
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

/// Entrypoint invoked by `orbit shim --socket <path>` (with `ShimSpawnSpec` JSON piped over stdin).
pub async fn run_shim(socket_path: &Path, spec: ShimSpawnSpec) -> Result<(), ShimError> {
    run_shim_with_bridge(socket_path, spec, None, None).await
}

pub async fn run_shim_with_bridge(
    socket_path: &Path,
    mut spec: ShimSpawnSpec,
    bridge_socket: Option<&Path>,
    bridge_exe: Option<&Path>,
) -> Result<(), ShimError> {
    struct EarlyCleanupGuard(Vec<PathBuf>);
    impl Drop for EarlyCleanupGuard {
        fn drop(&mut self) {
            if !self.0.is_empty() {
                unlink_cleanup_paths(&self.0);
            }
        }
    }
    let mut early_cleanup = EarlyCleanupGuard(spec.cleanup_paths.clone());
    validate_spawn_spec(&spec)?;
    let plan = sandbox::SandboxCommand::prepare_with_bridge(
        spec.program.as_ref(),
        spec.args.iter().map(Into::into).collect(),
        &spec.cwd,
        spec.sandbox.as_ref(),
        spec.egress_proxy_url.as_deref(),
        bridge_socket,
        bridge_exe,
    )?;
    spec.program = plan
        .program
        .into_string()
        .map_err(|_| ShimError::InvalidSpec("non-UTF8 program".into()))?;
    spec.args = plan
        .args
        .into_iter()
        .map(|v| {
            v.into_string()
                .map_err(|_| ShimError::InvalidSpec("non-UTF8 argument".into()))
        })
        .collect::<Result<_, _>>()?;
    #[cfg(windows)]
    if spec
        .sandbox
        .as_ref()
        .is_some_and(|p| p.mode != orbit_protocol::SandboxMode::Off)
    {
        spec.env.retain(|k, _| !sandbox::sensitive_env(k));
    }
    spec.env.extend(plan.env);
    if let Some(path) = plan.profile {
        spec.cleanup_paths.push(path.keep().map_err(|e| e.error)?);
    }
    // Ownership of `cleanup_paths` now passes to run_stdio_shim / run_pty_shim.
    early_cleanup.0.clear();
    match spec.mode {
        ShimMode::Stdio => run_stdio_shim(socket_path, spec).await,
        ShimMode::Pty { cols, rows } => run_pty_shim(socket_path, spec, cols, rows).await,
    }
}

/// RAII guard that guarantees the shim Unix socket and `.pid` sidecar are unlinked on exit
/// without accidentally clobbering a newer replacement shim's files.
struct SocketCleanupGuard {
    socket_path: PathBuf,
    owner_pid: u32,
}

impl SocketCleanupGuard {
    fn new(socket_path: PathBuf) -> Self {
        Self {
            socket_path,
            owner_pid: std::process::id(),
        }
    }
}

impl Drop for SocketCleanupGuard {
    fn drop(&mut self) {
        let should_clean = match read_pid_file(&self.socket_path) {
            Some(rec) => rec.shim_pid == self.owner_pid,
            None => false,
        };
        if should_clean {
            let _ = std::fs::remove_file(&self.socket_path);
            let _ = std::fs::remove_file(pid_file_path(&self.socket_path));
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

/// Retry `tokio::process::Command::spawn` on transient `ExecutableFileBusy` (`ETXTBSY`) errors
/// caused on Linux when another thread in a multi-threaded process forks while a freshly written
/// executable or script file descriptor is still closing.
async fn spawn_command_retrying_busy(cmd: &mut Command) -> std::io::Result<tokio::process::Child> {
    const MAX_ATTEMPTS: usize = 10;
    let mut attempt = 0usize;
    loop {
        match cmd.spawn() {
            Ok(child) => return Ok(child),
            Err(err)
                if err.kind() == std::io::ErrorKind::ExecutableFileBusy
                    && attempt + 1 < MAX_ATTEMPTS =>
            {
                attempt += 1;
                tokio::time::sleep(Duration::from_millis(20 * attempt as u64)).await;
            }
            Err(err) => return Err(err),
        }
    }
}

async fn run_stdio_shim(socket_path: &Path, spec: ShimSpawnSpec) -> Result<(), ShimError> {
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
    #[cfg(windows)]
    if spec
        .sandbox
        .as_ref()
        .is_some_and(|p| p.mode != orbit_protocol::SandboxMode::Off)
    {
        for (k, _) in std::env::vars_os() {
            if sandbox::sensitive_env(&k.to_string_lossy()) {
                cmd.env_remove(k);
            }
        }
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
        cmd.creation_flags(WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW);
    }

    let mut child = spawn_command_retrying_busy(&mut cmd).await?;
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
    let child_stdout = child.stdout.take().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing child stdout")
    })?;
    let child_stderr = child.stderr.take().ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "missing child stderr")
    })?;

    let ring: Arc<Mutex<VecDeque<ShimFrame>>> =
        Arc::new(Mutex::new(VecDeque::with_capacity(STDIO_RING_CAPACITY)));
    let dispatched_log: Arc<Mutex<DispatchedPromptLog>> =
        Arc::new(Mutex::new(DispatchedPromptLog::default()));
    let write_ledger: Arc<Mutex<WriteIdempotencyLedger>> =
        Arc::new(Mutex::new(WriteIdempotencyLedger::default()));
    let control_ledger: Arc<Mutex<ControlWriteDiskLedger>> =
        Arc::new(Mutex::new(ControlWriteDiskLedger::new(control_ledger_path)));
    let control_resp_ledger: Arc<Mutex<ControlResponseDiskLedger>> =
        Arc::new(Mutex::new(ControlResponseDiskLedger::new(
            shim_instance_id.clone(),
            socket_path.parent().map(Path::to_path_buf),
        )));
    let child_stdin_broken: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let next_seq = Arc::new(AtomicU64::new(1));
    let (out_tx, _) = broadcast::channel::<ShimFrame>(1024);
    let (in_tx, mut in_rx) = mpsc::channel::<StdioShimCommand>(256);

    let (stdout_barrier_tx, mut stdout_barrier_rx) = mpsc::channel::<oneshot::Sender<u64>>(32);
    let out_tx_stdout = out_tx.clone();
    let ring_stdout = ring.clone();
    let seq_stdout = next_seq.clone();
    let control_resp_stdout = control_resp_ledger.clone();
    let mut child_stdout = child_stdout;
    let stdout_task = tokio::spawn(async move {
        // R25-03 / R40-03: Cancel-safe raw pipe reader + biased sync barrier so two-phase NDJSON
        // writes can drain every already-readable prior-turn stdout line right before writing the
        // final `b'\n'` byte without ever cancelling partial line reads or sleeping, AND any real
        // peer control response is persisted `0600` to `control_resp_stdout` BEFORE broadcast or
        // 256-frame ring eviction.
        let mut pending_bytes: Vec<u8> = Vec::new();
        let mut tmp = [0u8; 8192];
        loop {
            while let Some(nl) = pending_bytes.iter().position(|&b| b == b'\n') {
                let mut raw: Vec<u8> = pending_bytes.drain(..=nl).collect();
                if raw.last() == Some(&b'\n') {
                    raw.pop();
                }
                if raw.last() == Some(&b'\r') {
                    raw.pop();
                }
                let line = String::from_utf8_lossy(&raw).into_owned();
                let seq = seq_stdout.fetch_add(1, Ordering::AcqRel);
                if let Ok(mut resp_ledg) = control_resp_stdout.lock() {
                    resp_ledg.maybe_capture_stdout_line(seq, &line);
                }
                let frame = ShimFrame::StdoutLine {
                    line,
                    seq: Some(seq),
                };
                push_ring(&ring_stdout, frame.clone());
                let _ = out_tx_stdout.send(frame);
            }
            tokio::select! {
                biased;
                res = child_stdout.read(&mut tmp) => {
                    match res {
                        Ok(0) | Err(_) => {
                            if !pending_bytes.is_empty() {
                                let line = String::from_utf8_lossy(&pending_bytes).into_owned();
                                pending_bytes.clear();
                                let seq = seq_stdout.fetch_add(1, Ordering::AcqRel);
                                if let Ok(mut resp_ledg) = control_resp_stdout.lock() {
                                    resp_ledg.maybe_capture_stdout_line(seq, &line);
                                }
                                let frame = ShimFrame::StdoutLine {
                                    line,
                                    seq: Some(seq),
                                };
                                push_ring(&ring_stdout, frame.clone());
                                let _ = out_tx_stdout.send(frame);
                            }
                            break;
                        }
                        Ok(n) => {
                            pending_bytes.extend_from_slice(&tmp[..n]);
                        }
                    }
                }
                Some(reply_tx) = stdout_barrier_rx.recv() => {
                    let _ = reply_tx.send(seq_stdout.load(Ordering::Acquire).saturating_sub(1));
                }
            }
        }
    });

    let out_tx_stderr = out_tx.clone();
    let ring_stderr = ring.clone();
    let seq_stderr = next_seq.clone();
    let stderr_task = tokio::spawn(async move {
        let mut lines = BufReader::new(child_stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let seq = seq_stderr.fetch_add(1, Ordering::Relaxed);
            let frame = ShimFrame::StderrLine {
                line,
                seq: Some(seq),
            };
            push_ring(&ring_stderr, frame.clone());
            let _ = out_tx_stderr.send(frame);
        }
    });

    let (kill_tx, mut kill_rx) = mpsc::channel::<()>(1);
    spawn_optional_parent_watchdog(&spec, kill_tx.clone());
    let dispatched_log_in = dispatched_log.clone();
    let write_ledger_in = write_ledger.clone();
    let child_stdin_broken_in = child_stdin_broken.clone();
    let seq_in = next_seq.clone();
    let stdout_barrier_in = stdout_barrier_tx.clone();
    let control_ledger_in = control_ledger.clone();
    let control_resp_in = control_resp_ledger.clone();
    tokio::spawn(async move {
        /// R25-03: Two-phase NDJSON write + stdout sync barrier:
        /// 1. Write the payload body (`&bytes[..len - 1]`) WITHOUT the trailing `b'\n'` so a peer
        ///    under backpressure (e.g. 128 KiB / 512 KiB prompt) CANNOT parse or reply to the
        ///    prompt while blocked in step 1.
        /// 2. Sync with `child_stdout` via `stdout_barrier` so every prior-turn stdout frame
        ///    emitted while step 1 was blocked is already counted in `after_seq`.
        /// 3. Record `DispatchedPromptRecord { dispatched_after_seq: after_seq }`, then write the
        ///    final `b'\n'` byte + `flush()`.
        /// 4. Sample `completed_after_seq` after `flush()` and return `(after_seq, completed_after_seq)`.
        #[allow(clippy::too_many_arguments)]
        async fn write_ndjson_two_phase(
            child_stdin: &mut tokio::process::ChildStdin,
            line: &str,
            norm_key: Option<&str>,
            turn_id: Option<&str>,
            dispatched_log_in: &Arc<Mutex<DispatchedPromptLog>>,
            seq_in: &Arc<AtomicU64>,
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
                    && let Ok(Ok(synced)) =
                        tokio::time::timeout(Duration::from_millis(50), brx).await
                {
                    synced
                } else {
                    seq_in.load(Ordering::Acquire).saturating_sub(1)
                }
            };
            let is_non_prompt_key = |k: &str| k.starts_with("perm:") || k.starts_with("ctrl:");
            if let Some(key) = norm_key
                && !is_non_prompt_key(key)
            {
                let norm_tid = turn_id
                    .map(str::trim)
                    .filter(|t| !t.is_empty())
                    .map(ToOwned::to_owned);
                if let Ok(mut g) = dispatched_log_in.lock() {
                    g.record(DispatchedPromptRecord {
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
                    && let Ok(mut g) = dispatched_log_in.lock()
                {
                    g.remove_unconfirmed(key);
                }
                return Err(format!("child stdin write failed: {err}"));
            }
            if let Err(err) = child_stdin.flush().await {
                if let Some(key) = norm_key
                    && !is_non_prompt_key(key)
                    && let Ok(mut g) = dispatched_log_in.lock()
                {
                    g.remove_unconfirmed(key);
                }
                return Err(format!("child stdin flush failed: {err}"));
            }
            let completed_after_seq = seq_in.load(Ordering::Acquire).saturating_sub(1);
            Ok((after_seq, completed_after_seq))
        }

        while let Some(cmd) = in_rx.recv().await {
            match cmd {
                StdioShimCommand::SyncDispatched(reply_tx) => {
                    let snapshot = dispatched_log_in
                        .lock()
                        .map(|g| g.snapshot())
                        .unwrap_or_default();
                    let _ = reply_tx.send(snapshot);
                }
                StdioShimCommand::SyncQueryDispatched {
                    message_ids,
                    reply_tx,
                } => {
                    let snapshot = dispatched_log_in
                        .lock()
                        .map(|g| g.query(&message_ids))
                        .unwrap_or_default();
                    let _ = reply_tx.send(snapshot);
                }
                StdioShimCommand::Frame(ShimFrame::AckDispatched { message_ids }) => {
                    if let Ok(mut g) = dispatched_log_in.lock() {
                        g.acknowledge(&message_ids);
                    }
                }
                StdioShimCommand::Frame(ShimFrame::WriteStdin {
                    mut line,
                    idempotency_key,
                    turn_id,
                    control_write_id,
                    control_rpc_key,
                    ..
                }) => {
                    let norm_ctrl = control_write_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(ToOwned::to_owned);
                    let norm_key = norm_ctrl.clone().or_else(|| {
                        idempotency_key
                            .as_deref()
                            .map(str::trim)
                            .filter(|k| !k.is_empty())
                            .map(ToOwned::to_owned)
                    });
                    let is_ctrl_key = norm_ctrl.is_some()
                        || norm_key.as_deref().is_some_and(|k| k.starts_with("ctrl:"));
                    let resolved_ctrl_rpc = control_rpc_key
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(ToOwned::to_owned)
                        .or_else(|| {
                            norm_key
                                .as_deref()
                                .and_then(parse_rpc_key_from_control_write_id)
                        });
                    let broken_opt = child_stdin_broken_in.lock().ok().and_then(|g| g.clone());
                    if let Some(err_msg) = broken_opt {
                        if let Some(ref key) = norm_key
                            && let Ok(mut ledger) = write_ledger_in.lock()
                        {
                            ledger.finish_failed(key, err_msg, true);
                        }
                        continue;
                    }
                    if let Some(ref key) = norm_key {
                        if write_ledger_in.lock().is_ok_and(|l| l.is_delivered(key)) {
                            continue;
                        }
                        if is_ctrl_key {
                            let disk_state = control_ledger_in
                                .lock()
                                .map(|c| c.lookup(key))
                                .unwrap_or(ControlDiskLookup::Indeterminate);
                            if !matches!(disk_state, ControlDiskLookup::NotFoundAuthoritative) {
                                continue;
                            }
                        } else if !key.starts_with("perm:")
                            && dispatched_log_in.lock().is_ok_and(|g| g.contains(key))
                        {
                            continue;
                        }
                    }
                    if is_ctrl_key
                        && let (Some(rk), Some(cwid)) =
                            (resolved_ctrl_rpc.as_deref(), norm_key.as_deref())
                        && let Ok(mut resp_ledg) = control_resp_in.lock()
                    {
                        resp_ledg.register_control_rpc(rk, cwid);
                    }
                    if !line.ends_with('\n') {
                        line.push('\n');
                    }
                    match write_ndjson_two_phase(
                        &mut child_stdin,
                        &line,
                        norm_key.as_deref(),
                        turn_id.as_deref(),
                        &dispatched_log_in,
                        &seq_in,
                        &stdout_barrier_in,
                    )
                    .await
                    {
                        Ok((after_seq, completed_after_seq)) => {
                            if is_ctrl_key
                                && let Some(ref key) = norm_key
                                && let Ok(mut c) = control_ledger_in.lock()
                            {
                                c.record_delivered(key);
                            }
                            if let Some(ref key) = norm_key
                                && let Ok(mut ledger) = write_ledger_in.lock()
                            {
                                ledger.finish_delivered(
                                    key,
                                    Some(after_seq),
                                    Some(completed_after_seq),
                                );
                            }
                        }
                        Err(msg) => {
                            if let Ok(mut b) = child_stdin_broken_in.lock() {
                                *b = Some(msg.clone());
                            }
                            if let Some(ref key) = norm_key
                                && let Ok(mut ledger) = write_ledger_in.lock()
                            {
                                ledger.finish_failed(key, msg, true);
                            }
                        }
                    }
                }
                StdioShimCommand::WriteStdinWithAck {
                    mut line,
                    idempotency_key,
                    control_write_id,
                    control_rpc_key,
                    turn_id,
                    reply_tx,
                } => {
                    let norm_ctrl = control_write_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(ToOwned::to_owned);
                    let norm_key = norm_ctrl.clone().or_else(|| {
                        idempotency_key
                            .as_deref()
                            .map(str::trim)
                            .filter(|k| !k.is_empty())
                            .map(ToOwned::to_owned)
                    });
                    let is_ctrl_key = norm_ctrl.is_some()
                        || norm_key.as_deref().is_some_and(|k| k.starts_with("ctrl:"));
                    let resolved_ctrl_rpc = control_rpc_key
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(ToOwned::to_owned)
                        .or_else(|| {
                            norm_key
                                .as_deref()
                                .and_then(parse_rpc_key_from_control_write_id)
                        });
                    let broken_opt = child_stdin_broken_in.lock().ok().and_then(|g| g.clone());
                    if let Some(err_msg) = broken_opt {
                        if let Some(ref key) = norm_key {
                            let ctrl_state = if is_ctrl_key {
                                control_ledger_in
                                    .lock()
                                    .map(|c| c.lookup(key))
                                    .unwrap_or(ControlDiskLookup::Indeterminate)
                            } else {
                                ControlDiskLookup::NotFoundAuthoritative
                            };
                            let already = write_ledger_in.lock().is_ok_and(|l| l.is_delivered(key))
                                || matches!(ctrl_state, ControlDiskLookup::Found);
                            let indeterminate =
                                !already && matches!(ctrl_state, ControlDiskLookup::Indeterminate);
                            if let Ok(mut ledger) = write_ledger_in.lock() {
                                if already {
                                    ledger.finish_delivered(key, None, None);
                                } else if indeterminate {
                                    ledger.cancel_in_flight_indeterminate(
                                        key,
                                        "control write ledger unreadable/indeterminate; refusing status overwrite"
                                            .to_string(),
                                    );
                                } else {
                                    ledger.finish_failed(key, err_msg.clone(), true);
                                }
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(if already {
                                    WriteAckOutcome::delivered(true)
                                } else if indeterminate {
                                    WriteAckOutcome::failed(
                                        "control write ledger unreadable/indeterminate; refusing potential duplicate write",
                                        false,
                                    )
                                } else {
                                    WriteAckOutcome::failed(err_msg, true)
                                });
                            }
                        } else if let Some(tx) = reply_tx {
                            let _ = tx.send(WriteAckOutcome::failed(err_msg, true));
                        }
                        continue;
                    }
                    if let Some(ref key) = norm_key {
                        let mut skip_delivered =
                            write_ledger_in.lock().is_ok_and(|l| l.is_delivered(key));
                        let mut skip_indeterminate = false;
                        if !skip_delivered && is_ctrl_key {
                            match control_ledger_in
                                .lock()
                                .map(|c| c.lookup(key))
                                .unwrap_or(ControlDiskLookup::Indeterminate)
                            {
                                ControlDiskLookup::Found => skip_delivered = true,
                                ControlDiskLookup::Indeterminate => skip_indeterminate = true,
                                ControlDiskLookup::NotFoundAuthoritative => {}
                            }
                        }
                        if skip_delivered {
                            if let Ok(mut ledger) = write_ledger_in.lock() {
                                ledger.finish_delivered(key, None, None);
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(WriteAckOutcome::delivered(true));
                            }
                            continue;
                        }
                        if skip_indeterminate {
                            let msg = "control write ledger unreadable/indeterminate; refusing potential duplicate write".to_string();
                            if let Ok(mut ledger) = write_ledger_in.lock() {
                                ledger.cancel_in_flight_indeterminate(key, msg.clone());
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(WriteAckOutcome::failed(msg, false));
                            }
                            continue;
                        }
                        if !key.starts_with("perm:")
                            && !is_ctrl_key
                            && let Some(prev_seq) = dispatched_log_in
                                .lock()
                                .ok()
                                .and_then(|g| g.find_after_seq(key))
                        {
                            if let Ok(mut ledger) = write_ledger_in.lock() {
                                ledger.finish_delivered(key, Some(prev_seq), None);
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(WriteAckOutcome::delivered(true));
                            }
                            continue;
                        }
                    }
                    if is_ctrl_key
                        && let (Some(rk), Some(cwid)) =
                            (resolved_ctrl_rpc.as_deref(), norm_key.as_deref())
                        && let Ok(mut resp_ledg) = control_resp_in.lock()
                    {
                        resp_ledg.register_control_rpc(rk, cwid);
                    }
                    if !line.ends_with('\n') {
                        line.push('\n');
                    }
                    match write_ndjson_two_phase(
                        &mut child_stdin,
                        &line,
                        norm_key.as_deref(),
                        turn_id.as_deref(),
                        &dispatched_log_in,
                        &seq_in,
                        &stdout_barrier_in,
                    )
                    .await
                    {
                        Ok((after_seq, completed_after_seq)) => {
                            if is_ctrl_key
                                && let Some(ref key) = norm_key
                                && let Ok(mut c) = control_ledger_in.lock()
                            {
                                c.record_delivered(key);
                            }
                            if let Some(ref key) = norm_key
                                && let Ok(mut ledger) = write_ledger_in.lock()
                            {
                                ledger.finish_delivered(
                                    key,
                                    Some(after_seq),
                                    Some(completed_after_seq),
                                );
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(WriteAckOutcome::delivered(false));
                            }
                        }
                        Err(msg) => {
                            if let Ok(mut b) = child_stdin_broken_in.lock() {
                                *b = Some(msg.clone());
                            }
                            if let Some(ref key) = norm_key
                                && let Ok(mut ledger) = write_ledger_in.lock()
                            {
                                ledger.finish_failed(key, msg.clone(), true);
                            }
                            if let Some(tx) = reply_tx {
                                let _ = tx.send(WriteAckOutcome::failed(msg, true));
                            }
                        }
                    }
                }
                StdioShimCommand::Frame(ShimFrame::Kill) => {
                    if let Ok(mut ledger) = write_ledger_in.lock() {
                        ledger.fail_all_in_flight("shim received kill before write completed");
                    }
                    let _ = kill_tx.send(()).await;
                    break;
                }
                StdioShimCommand::Frame(_) => {}
            }
        }
        if let Ok(mut ledger) = write_ledger_in.lock() {
            ledger.fail_all_in_flight("shim stdin writer closed");
        }
    });

    let mut stdout_task = Some(stdout_task);
    let mut stderr_task = Some(stderr_task);
    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                if let Ok(stream) = accept_res {
                    handle_stdio_daemon_attach(
                        stream,
                        ring.clone(),
                        dispatched_log.clone(),
                        write_ledger.clone(),
                        control_ledger.clone(),
                        control_resp_ledger.clone(),
                        child_stdin_broken.clone(),
                        next_seq.clone(),
                        out_tx.subscribe(),
                        in_tx.clone(),
                        shim_instance_id.clone(),
                        exit_ledger_path_str.clone(),
                    );
                }
            }
            _ = kill_rx.recv() => {
                let (reaped, code) = terminate_child_process_group(&mut child, Some(&session_marker)).await;
                if reaped {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                let _ = out_tx.send(ShimFrame::Exited { code });
                tokio::time::sleep(Duration::from_millis(20)).await;
                break;
            }
            wait_res = child.wait() => {
                #[cfg(unix)]
                signal_descendants_and_marked(&[], Some(&session_marker), "-TERM");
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
                let exit_snap = match (dispatched_log.lock(), write_ledger.lock()) {
                    (Ok(dlog), Ok(wledger)) if dlog.has_unacked() => Some(ShimExitLedgerSnapshot {
                        version: 1,
                        shim_instance_id: shim_instance_id.clone(),
                        exit_code: code,
                        latest_seq: next_seq.load(Ordering::Acquire).saturating_sub(1),
                        dispatched_prompts: dlog.all_known_records(),
                        write_entries: wledger.snapshot_all(&dlog),
                    }),
                    _ => None,
                };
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
                let _ = out_tx.send(ShimFrame::Exited { code });
                tokio::time::sleep(Duration::from_millis(20)).await;
                break;
            }
        }
    }

    Ok(())
}

fn is_zsh_program(program: &str) -> bool {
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
fn build_pty_env_pairs(program: &str, spec_env: &HashMap<String, String>) -> Vec<(String, String)> {
    let mut env = Vec::with_capacity(spec_env.len() + 5);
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

async fn run_pty_shim(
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
    #[cfg(windows)]
    if spec
        .sandbox
        .as_ref()
        .is_some_and(|p| p.mode != orbit_protocol::SandboxMode::Off)
    {
        for (k, _) in std::env::vars_os() {
            if sandbox::sensitive_env(&k.to_string_lossy()) {
                cmd.env_remove(k);
            }
        }
    }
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

    let mut child = pair
        .slave
        .spawn_command(cmd)
        .map_err(|e| ShimError::Pty(e.to_string()))?;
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
    let (out_tx, _) = broadcast::channel::<ShimFrame>(1024);
    let (in_tx, mut in_rx) = mpsc::channel::<ShimFrame>(256);
    let (exit_tx, mut exit_rx) = mpsc::channel::<Option<i32>>(1);

    let out_tx_pty = out_tx.clone();
    let scrollback_reader = scrollback.clone();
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
        let code = child
            .wait()
            .ok()
            .and_then(|s| i32::try_from(s.exit_code()).ok());
        let _ = exit_tx.blocking_send(code);
    });

    let (kill_tx, mut kill_rx) = mpsc::channel::<()>(1);
    spawn_optional_parent_watchdog(&spec, kill_tx.clone());
    // Decouple blocking PTY master writes from the control channel so a stalled PTY write
    // never starves `ShimFrame::Kill` or `PtyResize`.
    let (pty_write_tx, mut pty_write_rx) = mpsc::channel::<Vec<u8>>(256);
    std::thread::spawn(move || {
        while let Some(bytes) = pty_write_rx.blocking_recv() {
            let _ = writer.write_all(&bytes);
            let _ = writer.flush();
        }
    });
    let master_ctrl = master.clone();
    tokio::spawn(async move {
        while let Some(frame) = in_rx.recv().await {
            match frame {
                ShimFrame::PtyInput { data_b64 } => {
                    if let Ok(bytes) = B64.decode(data_b64) {
                        let _ = pty_write_tx.try_send(bytes);
                    }
                }
                ShimFrame::PtyResize { cols, rows } => {
                    if let Ok(m) = master_ctrl.lock() {
                        let _ = m.resize(PtySize {
                            rows,
                            cols,
                            pixel_width: 0,
                            pixel_height: 0,
                        });
                    }
                }
                ShimFrame::Kill => {
                    let _ = kill_tx.send(()).await;
                    break;
                }
                _ => {}
            }
        }
    });

    loop {
        tokio::select! {
            accept_res = listener.accept() => {
                if let Ok(stream) = accept_res {
                    let snap_bytes: Vec<u8> = scrollback
                        .lock()
                        .map(|sb| sb.iter().copied().collect())
                        .unwrap_or_default();
                    let initial = if snap_bytes.is_empty() {
                        Vec::new()
                    } else {
                        vec![ShimFrame::PtySnapshot { data_b64: B64.encode(&snap_bytes) }]
                    };
                    handle_daemon_attach(
                        stream,
                        initial,
                        out_tx.subscribe(),
                        in_tx.clone(),
                        Some(scrollback.clone()),
                    );
                }
            }
            _ = kill_rx.recv() => {
                #[cfg(unix)]
                if let Some(pid) = pty_child_pid {
                    let roots = [pid];
                    signal_descendants_and_marked(&roots, Some(&pty_session_marker), "-TERM");
                    signal_pid_group(pid, "-TERM");
                }
                #[cfg(windows)]
                if let Some(pid) = pty_child_pid {
                    kill_process_tree_async(pid).await;
                }
                let _ = child_killer.kill();
                #[cfg(unix)]
                if let Some(pid) = pty_child_pid {
                    let roots = [pid];
                    signal_pid_group(pid, "-KILL");
                    signal_descendants_and_marked(&roots, Some(&pty_session_marker), "-KILL");
                }
                if matches!(
                    tokio::time::timeout(Duration::from_secs(1), exit_rx.recv()).await,
                    Ok(Some(_))
                ) {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                let _ = out_tx.send(ShimFrame::Exited { code: None });
                tokio::time::sleep(Duration::from_millis(20)).await;
                break;
            }
            maybe_code = exit_rx.recv() => {
                if maybe_code.is_some() {
                    unlink_cleanup_paths(&spec.cleanup_paths);
                }
                let _ = out_tx.send(ShimFrame::Exited { code: maybe_code.flatten() });
                tokio::time::sleep(Duration::from_millis(20)).await;
                break;
            }
        }
    }

    Ok(())
}

fn prepare_socket_path(socket_path: &Path) -> Result<(), std::io::Error> {
    #[cfg(unix)]
    validate_unix_socket_path_len(socket_path)?;
    if let Some(parent) = socket_path.parent() {
        ensure_shim_parent_dir(parent)?;
    }
    #[cfg(unix)]
    reject_if_symlink(socket_path)?;
    if socket_path.exists() {
        let _ = std::fs::remove_file(socket_path);
    }
    Ok(())
}

fn push_ring(ring: &Arc<Mutex<VecDeque<ShimFrame>>>, frame: ShimFrame) {
    if let Ok(mut guard) = ring.lock() {
        if guard.len() >= STDIO_RING_CAPACITY {
            guard.pop_front();
        }
        guard.push_back(frame);
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_stdio_daemon_attach(
    stream: ShimStream,
    ring: Arc<Mutex<VecDeque<ShimFrame>>>,
    dispatched_log: Arc<Mutex<DispatchedPromptLog>>,
    write_ledger: Arc<Mutex<WriteIdempotencyLedger>>,
    control_ledger: Arc<Mutex<ControlWriteDiskLedger>>,
    control_resp_ledger: Arc<Mutex<ControlResponseDiskLedger>>,
    child_stdin_broken: Arc<Mutex<Option<String>>>,
    next_seq: Arc<AtomicU64>,
    mut out_rx: broadcast::Receiver<ShimFrame>,
    in_tx: mpsc::Sender<StdioShimCommand>,
    shim_instance_id: String,
    exit_ledger_path: Option<String>,
) {
    tokio::spawn(async move {
        let (read_half, mut write_half) = stream.into_split();
        let mut lines = BufReader::new(read_half).lines();

        // Briefly inspect the first incoming frame to check for a cursor-aware `Attach` handshake.
        // - If `probe_existing_shim` connects and immediately closes (EOF), return without writing.
        // - If a modern daemon sends `Attach { after_seq }`, synchronize with the serialized
        //   `child_stdin` writer task, acknowledge with `AttachAck` (including
        //   `dispatched_prompts` + `prompt_tracking: true`), and send only frames strictly newer
        //   than `after_seq`.
        // - If a legacy client sends `WriteStdin`/`Kill` or doesn't send `Attach` within 80ms,
        //   fall back to replaying the full ring buffer for backward compatibility.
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
                            // R18-05: Persistent daemon confirmation — reclaim unacked details
                            // cleanly without blocking behind saturated stdin writes or replaying
                            // the output ring.
                            if in_tx
                                .try_send(StdioShimCommand::Frame(ShimFrame::AckDispatched {
                                    message_ids: message_ids.clone(),
                                }))
                                .is_err()
                                && let Ok(mut g) = dispatched_log.lock()
                            {
                                g.acknowledge(&message_ids);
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
                                        let snap = dispatched_log
                                            .lock()
                                            .map(|g| g.query(&message_ids))
                                            .unwrap_or_default();
                                        (
                                            snap.records,
                                            false,
                                            snap.truncated,
                                            snap.evicted_through_seq,
                                        )
                                    }
                                };
                            if let Ok(mut encoded) =
                                serde_json::to_string(&ShimFrame::QueryDispatchedAck {
                                    dispatched_prompts: records,
                                    prompt_tracking,
                                    tracking_truncated,
                                    evicted_through_seq,
                                    shim_instance_id: Some(shim_instance_id.clone()),
                                })
                            {
                                encoded.push('\n');
                                let _ = write_half.write_all(encoded.as_bytes()).await;
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::QueryWriteStatus {
                            idempotency_keys,
                            query_id,
                        } => {
                            // R22-03 / R22-04 / R40-01: Non-blocking direct read of the shared
                            // idempotent write ledger + complete `0600` control write disk ledger
                            // fallback so keys evicted past 65,536 are still detected accurately!
                            let entries = match (
                                write_ledger.lock(),
                                dispatched_log.lock(),
                                control_ledger.lock(),
                            ) {
                                (Ok(ledger), Ok(dlog), Ok(cledg)) => ledger.query_with_control(
                                    &idempotency_keys,
                                    &dlog,
                                    Some(&cledg),
                                ),
                                (Ok(ledger), Err(_), Ok(cledg)) => ledger.query_with_control(
                                    &idempotency_keys,
                                    &DispatchedPromptLog::default(),
                                    Some(&cledg),
                                ),
                                (Ok(ledger), Ok(dlog), Err(_)) => {
                                    ledger.query_with_control(&idempotency_keys, &dlog, None)
                                }
                                _ => Vec::new(),
                            };
                            if let Ok(mut encoded) =
                                serde_json::to_string(&ShimFrame::QueryWriteStatusAck {
                                    entries,
                                    supported: true,
                                    query_id,
                                    shim_instance_id: Some(shim_instance_id.clone()),
                                })
                            {
                                encoded.push('\n');
                                let _ = write_half.write_all(encoded.as_bytes()).await;
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::QueryControlResponses { rpc_keys, query_id } => {
                            let (responses, ledger_error) = match control_resp_ledger.lock() {
                                Ok(rledg) => rledg.query(&rpc_keys),
                                Err(_) => (Vec::new(), true),
                            };
                            if let Ok(mut encoded) =
                                serde_json::to_string(&ShimFrame::QueryControlResponsesAck {
                                    responses,
                                    supported: true,
                                    ledger_error,
                                    query_id,
                                    shim_instance_id: Some(shim_instance_id.clone()),
                                })
                            {
                                encoded.push('\n');
                                let _ = write_half.write_all(encoded.as_bytes()).await;
                                let _ = write_half.flush().await;
                            }
                            return;
                        }
                        ShimFrame::AckControlResponses { rpc_keys, query_id } => {
                            let ledger_error = match control_resp_ledger.lock() {
                                Ok(mut rledg) => rledg.acknowledge(&rpc_keys),
                                Err(_) => true,
                            };
                            if let Ok(mut encoded) =
                                serde_json::to_string(&ShimFrame::AckControlResponsesAck {
                                    acked_rpc_keys: rpc_keys,
                                    ledger_error,
                                    query_id,
                                    shim_instance_id: Some(shim_instance_id.clone()),
                                })
                            {
                                encoded.push('\n');
                                let _ = write_half.write_all(encoded.as_bytes()).await;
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

        // R16-01 / R17-02 / R17-03 / R18-01: Synchronize with the serial `child_stdin` writer via
        // FIFO `SyncDispatched` under ONE unified 150ms deadline covering BOTH channel enqueue AND
        // barrier reply. If either `in_tx` (256-slot command channel) is saturated OR `child_stdin`
        // is blocked on pipe backpressure, immediately return `AttachAck { prompt_tracking: false }`
        // within 150ms so cold reattach NEVER hangs or misclassifies the alive shim as dead!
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
                        let snap = dispatched_log
                            .lock()
                            .map(|g| g.snapshot())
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
            let mut merged = Vec::new();
            let mut seen = std::collections::HashSet::new();
            if let Ok(c) = control_ledger.lock() {
                for key in c.snapshot() {
                    if seen.insert(key.clone()) {
                        merged.push(key);
                    }
                }
            }
            if let Ok(w) = write_ledger.lock() {
                for key in w.control_keys_in_flight_or_delivered() {
                    if seen.insert(key.clone()) {
                        merged.push(key);
                    }
                }
            }
            merged
        } else {
            Vec::new()
        };

        let fallback_latest_seq = next_seq.load(Ordering::Relaxed).saturating_sub(1);
        let (latest_seq, earliest_buffered_seq, initial_frames): (u64, u64, Vec<ShimFrame>) = ring
            .lock()
            .map(|g| {
                let earliest = g.front().and_then(ShimFrame::seq).unwrap_or(0);
                let latest = g
                    .back()
                    .and_then(ShimFrame::seq)
                    .unwrap_or(fallback_latest_seq);
                let frames = g
                    .iter()
                    .filter(|f| match after_seq {
                        Some(cursor) => f.seq().is_none_or(|s| s > cursor),
                        None => true,
                    })
                    .cloned()
                    .collect();
                (latest, earliest, frames)
            })
            .unwrap_or_else(|_| (fallback_latest_seq, 0, Vec::new()));

        let (conn_ctrl_tx, mut conn_ctrl_rx) = mpsc::channel::<ShimFrame>(64);

        // Spawn reader loop for remaining inbound frames from the daemon.
        let in_tx_reader = in_tx.clone();
        let dispatched_log_reader = dispatched_log.clone();
        let write_ledger_reader = write_ledger.clone();
        let control_ledger_reader = control_ledger.clone();
        let control_resp_reader = control_resp_ledger.clone();
        let child_stdin_broken_reader = child_stdin_broken.clone();
        let conn_ctrl_reader = conn_ctrl_tx.clone();
        let shim_instance_id_reader = shim_instance_id.clone();
        tokio::spawn(async move {
            async fn forward_frame(
                frame: ShimFrame,
                in_tx_r: &mpsc::Sender<StdioShimCommand>,
                ctrl_tx: &mpsc::Sender<ShimFrame>,
                write_ledger_r: &Arc<Mutex<WriteIdempotencyLedger>>,
                control_ledger_r: &Arc<Mutex<ControlWriteDiskLedger>>,
                child_stdin_broken_r: &Arc<Mutex<Option<String>>>,
            ) -> bool {
                if let ShimFrame::WriteStdin {
                    line,
                    idempotency_key,
                    turn_id,
                    write_ack_id: Some(ack_id),
                    decision_meta,
                    control_write_id,
                    control_rpc_key,
                } = frame
                {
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
                    let norm_key = norm_ctrl.clone().or_else(|| {
                        idempotency_key
                            .as_deref()
                            .map(str::trim)
                            .filter(|k| !k.is_empty())
                            .map(ToOwned::to_owned)
                    });
                    let is_ctrl_key = norm_ctrl.is_some()
                        || norm_key.as_deref().is_some_and(|k| k.starts_with("ctrl:"));
                    let norm_meta = decision_meta
                        .as_deref()
                        .map(str::trim)
                        .filter(|m| !m.is_empty())
                        .map(ToOwned::to_owned);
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
                                error: Some(
                                    "shim stdin writer dropped before confirming write".into(),
                                ),
                                already_delivered: false,
                                confirmed_failed: false,
                            },
                        };
                        let _ = ctrl_tx_ack.send(ack_frame).await;
                    });

                    let broken_opt = child_stdin_broken_r.lock().ok().and_then(|g| g.clone());
                    if let Some(key) = norm_key {
                        if is_ctrl_key {
                            match control_ledger_r
                                .lock()
                                .map(|c| c.lookup(&key))
                                .unwrap_or(ControlDiskLookup::Indeterminate)
                            {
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
                        if let Some(err_msg) = broken_opt {
                            let already = write_ledger_r
                                .lock()
                                .map(|mut l| {
                                    if l.is_delivered(&key) {
                                        true
                                    } else {
                                        l.record_failed_without_start(&key, err_msg.clone());
                                        false
                                    }
                                })
                                .unwrap_or(false);
                            let _ = reply_tx.send(if already {
                                WriteAckOutcome::delivered(true)
                            } else {
                                WriteAckOutcome::failed(err_msg, true)
                            });
                            return true;
                        }
                        let action = write_ledger_r
                            .lock()
                            .map(|mut l| l.begin_or_attach(&key, norm_meta, Some(reply_tx)))
                            .unwrap_or(BeginWriteAction::AlreadyDelivered);
                        match action {
                            BeginWriteAction::AlreadyDelivered
                            | BeginWriteAction::AttachedToInFlight => return true,
                            BeginWriteAction::StartNew => {
                                if in_tx_r
                                    .send(StdioShimCommand::WriteStdinWithAck {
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
                                    if let Ok(mut l) = write_ledger_r.lock() {
                                        l.finish_failed(
                                            &key,
                                            "shim stdin writer closed".into(),
                                            true,
                                        );
                                    }
                                    return false;
                                }
                                return true;
                            }
                        }
                    }

                    if let Some(err_msg) = broken_opt {
                        let _ = reply_tx.send(WriteAckOutcome::failed(err_msg, true));
                        return true;
                    }
                    if let Err(mpsc::error::SendError(StdioShimCommand::WriteStdinWithAck {
                        reply_tx: Some(tx),
                        ..
                    })) = in_tx_r
                        .send(StdioShimCommand::WriteStdinWithAck {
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
                    return true;
                }
                if let ShimFrame::WriteStdin {
                    ref idempotency_key,
                    ref decision_meta,
                    ref control_write_id,
                    ..
                } = frame
                {
                    if child_stdin_broken_r.lock().is_ok_and(|g| g.is_some()) {
                        return true;
                    }
                    let effective_key = control_write_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .or_else(|| {
                            idempotency_key
                                .as_deref()
                                .map(str::trim)
                                .filter(|k| !k.is_empty())
                        });
                    if let Some(key) = effective_key {
                        if control_write_id.is_some() || key.starts_with("ctrl:") {
                            let disk_state = control_ledger_r
                                .lock()
                                .map(|c| c.lookup(key))
                                .unwrap_or(ControlDiskLookup::Indeterminate);
                            if !matches!(disk_state, ControlDiskLookup::NotFoundAuthoritative) {
                                return true;
                            }
                        }
                        let norm_meta = decision_meta
                            .as_deref()
                            .map(str::trim)
                            .filter(|m| !m.is_empty())
                            .map(ToOwned::to_owned);
                        let action = write_ledger_r
                            .lock()
                            .map(|mut l| l.begin_or_attach(key, norm_meta, None))
                            .unwrap_or(BeginWriteAction::StartNew);
                        if !matches!(action, BeginWriteAction::StartNew) {
                            return true;
                        }
                    }
                }
                in_tx_r.send(StdioShimCommand::Frame(frame)).await.is_ok()
            }
            if let Some(frame) = first_non_attach
                && !forward_frame(
                    frame,
                    &in_tx_reader,
                    &conn_ctrl_reader,
                    &write_ledger_reader,
                    &control_ledger_reader,
                    &child_stdin_broken_reader,
                )
                .await
            {
                return;
            }
            while let Ok(Some(line)) = lines.next_line().await {
                if let Ok(frame) = serde_json::from_str::<ShimFrame>(&line) {
                    if matches!(frame, ShimFrame::Attach { .. }) {
                        continue;
                    }
                    if let ShimFrame::QueryWriteStatus {
                        idempotency_keys,
                        query_id,
                    } = frame
                    {
                        // R25-01 / R40-01: Serve non-blocking in-band write-ledger queries over the
                        // live attached UDS connection with full `0600` control disk fallback!
                        let entries = match (
                            write_ledger_reader.lock(),
                            dispatched_log_reader.lock(),
                            control_ledger_reader.lock(),
                        ) {
                            (Ok(ledger), Ok(dlog), Ok(cledg)) => {
                                ledger.query_with_control(&idempotency_keys, &dlog, Some(&cledg))
                            }
                            (Ok(ledger), Err(_), Ok(cledg)) => ledger.query_with_control(
                                &idempotency_keys,
                                &DispatchedPromptLog::default(),
                                Some(&cledg),
                            ),
                            (Ok(ledger), Ok(dlog), Err(_)) => {
                                ledger.query_with_control(&idempotency_keys, &dlog, None)
                            }
                            _ => Vec::new(),
                        };
                        let _ = conn_ctrl_reader
                            .send(ShimFrame::QueryWriteStatusAck {
                                entries,
                                supported: true,
                                query_id,
                                shim_instance_id: Some(shim_instance_id_reader.clone()),
                            })
                            .await;
                        continue;
                    }
                    if let ShimFrame::QueryControlResponses { rpc_keys, query_id } = frame {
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
                        continue;
                    }
                    if let ShimFrame::AckControlResponses { rpc_keys, query_id } = frame {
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
                        continue;
                    }
                    if let ShimFrame::AckDispatched { message_ids } = frame {
                        if in_tx_reader
                            .try_send(StdioShimCommand::Frame(ShimFrame::AckDispatched {
                                message_ids: message_ids.clone(),
                            }))
                            .is_err()
                            && let Ok(mut g) = dispatched_log_reader.lock()
                        {
                            g.acknowledge(&message_ids);
                        }
                        continue;
                    }
                    if !forward_frame(
                        frame,
                        &in_tx_reader,
                        &conn_ctrl_reader,
                        &write_ledger_reader,
                        &control_ledger_reader,
                        &child_stdin_broken_reader,
                    )
                    .await
                    {
                        break;
                    }
                }
            }
        });

        let mut max_sent_seq = after_seq.unwrap_or(0).min(latest_seq);
        if send_ack
            && let Ok(mut encoded) = serde_json::to_string(&ShimFrame::AttachAck {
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
            })
        {
            encoded.push('\n');
            if write_half.write_all(encoded.as_bytes()).await.is_err() {
                return;
            }
            let _ = write_half.flush().await;
        }
        for frame in initial_frames {
            if let Some(s) = frame.seq() {
                max_sent_seq = max_sent_seq.max(s);
            }
            if let Ok(mut encoded) = serde_json::to_string(&frame) {
                encoded.push('\n');
                if write_half.write_all(encoded.as_bytes()).await.is_err() {
                    return;
                }
            }
        }
        let _ = write_half.flush().await;
        loop {
            tokio::select! {
                biased;
                Some(ctrl_frame) = conn_ctrl_rx.recv() => {
                    if let Ok(mut encoded) = serde_json::to_string(&ctrl_frame) {
                        encoded.push('\n');
                        if write_half.write_all(encoded.as_bytes()).await.is_err() {
                            break;
                        }
                        if write_half.flush().await.is_err() {
                            break;
                        }
                    }
                }
                recv = out_rx.recv() => {
                    match recv {
                        Ok(frame) => {
                            if let Some(s) = frame.seq() {
                                if s <= max_sent_seq {
                                    continue;
                                }
                                max_sent_seq = s;
                            }
                            if let Ok(mut encoded) = serde_json::to_string(&frame) {
                                encoded.push('\n');
                                if write_half.write_all(encoded.as_bytes()).await.is_err() {
                                    break;
                                }
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            eprintln!(
                                "[orbit-shim] stdio daemon attach lagged by {skipped} frame(s); continuing from broadcast channel"
                            );
                            continue;
                        }
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                }
            }
        }
    });
}

fn handle_daemon_attach(
    stream: ShimStream,
    initial_frames: Vec<ShimFrame>,
    mut out_rx: broadcast::Receiver<ShimFrame>,
    in_tx: mpsc::Sender<ShimFrame>,
    pty_scrollback: Option<Arc<Mutex<VecDeque<u8>>>>,
) {
    let (read_half, mut write_half) = stream.into_split();
    tokio::spawn(async move {
        let mut lines = BufReader::new(read_half).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(frame) = serde_json::from_str::<ShimFrame>(&line)
                && in_tx.send(frame).await.is_err()
            {
                break;
            }
        }
    });

    tokio::spawn(async move {
        for frame in initial_frames {
            if let Ok(mut encoded) = serde_json::to_string(&frame) {
                encoded.push('\n');
                if write_half.write_all(encoded.as_bytes()).await.is_err() {
                    return;
                }
            }
        }
        loop {
            match out_rx.recv().await {
                Ok(frame) => {
                    if let Ok(mut encoded) = serde_json::to_string(&frame) {
                        encoded.push('\n');
                        if write_half.write_all(encoded.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    if let Some(ref sb_arc) = pty_scrollback {
                        let snap_bytes: Vec<u8> = sb_arc
                            .lock()
                            .map(|sb| sb.iter().copied().collect())
                            .unwrap_or_default();
                        if !snap_bytes.is_empty() {
                            let snap = ShimFrame::PtySnapshot {
                                data_b64: B64.encode(&snap_bytes),
                            };
                            if let Ok(mut encoded) = serde_json::to_string(&snap) {
                                encoded.push('\n');
                                if write_half.write_all(encoded.as_bytes()).await.is_err() {
                                    break;
                                }
                            }
                        }
                    } else {
                        let _ = skipped;
                        break;
                    }
                }
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });
}

fn is_pid_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        Path::new(&format!("/proc/{pid}")).exists()
    }
    #[cfg(all(unix, not(target_os = "linux")))]
    {
        std::process::Command::new("kill")
            .args(["-0", "--", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let filter = format!("PID eq {pid}");
        std::process::Command::new("tasklist")
            .args(["/FI", &filter, "/NH", "/FO", "CSV"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(WIN_CREATE_NO_WINDOW)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .is_some_and(|o| {
                let stdout = String::from_utf8_lossy(&o.stdout);
                parse_windows_tasklist_csv_match(&stdout, pid, None)
            })
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = pid;
        true
    }
}

fn spawn_optional_parent_watchdog(spec: &ShimSpawnSpec, kill_tx: mpsc::Sender<()>) {
    let pid_opt = spec
        .env
        .get("ORBIT_SHIM_WATCHDOG_PID")
        .cloned()
        .or_else(|| std::env::var("ORBIT_SHIM_WATCHDOG_PID").ok())
        .and_then(|s| s.trim().parse::<u32>().ok())
        .filter(|&p| p > 0);
    let Some(pid) = pid_opt else {
        return;
    };
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(250));
        loop {
            tick.tick().await;
            if !is_pid_alive(pid) {
                let _ = kill_tx.send(()).await;
                break;
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    // Serialize fork-spawning / socket-cleanup tests cleanly across Unix platforms:
    // on macOS `UnixListener::bind` lacks atomic `SOCK_CLOEXEC`, and on Linux a concurrent
    // sibling test's `fork()` holds a transient reference to a newly dropped listener FD until
    // `execve()` closes `SOCK_CLOEXEC` descriptors.
    pub(crate) static SHIM_TEST_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[cfg(unix)]
    #[tokio::test]
    async fn stdio_shim_survives_daemon_disconnect_and_replays_ring() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_test_shim_{}.sock", std::process::id()));
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_cat".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };

        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, spec).await.expect("shim run");
        });

        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        // First Daemon connection writes a line and disconnects (simulating daemon restart)
        {
            let mut client1 = ShimClient::connect(&sock_path).await.expect("connect 1");
            client1
                .write_stdin_line("hello-across-restart")
                .await
                .expect("write");
            let frame = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
                .await
                .expect("timeout")
                .expect("frame");
            match frame {
                ShimFrame::StdoutLine { line, seq } => {
                    assert_eq!(line, "hello-across-restart");
                    assert_eq!(seq, Some(1));
                }
                other => panic!("unexpected frame: {other:?}"),
            }
        } // client1 dropped here!

        // Second Daemon connection attaches to the SAME running shim without a cursor and gets replay + live I/O
        let mut client2 = ShimClient::connect(&sock_path).await.expect("connect 2");
        let replayed = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
            .await
            .expect("timeout")
            .expect("replay");
        match replayed {
            ShimFrame::StdoutLine { line, seq } => {
                assert_eq!(line, "hello-across-restart");
                assert_eq!(seq, Some(1));
            }
            other => panic!("unexpected replay: {other:?}"),
        }

        client2
            .write_stdin_line("second-turn")
            .await
            .expect("write 2");
        let live = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
            .await
            .expect("timeout")
            .expect("live");
        match live {
            ShimFrame::StdoutLine { line, seq } => {
                assert_eq!(line, "second-turn");
                assert_eq!(seq, Some(2));
            }
            other => panic!("unexpected live: {other:?}"),
        }

        client2.kill().await.expect("kill");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn stdio_shim_cursor_attach_skips_consumed_frames_and_delivers_only_new_ones() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_shim_cursor_{}.sock",
            std::process::id()
        ));
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_cat_cursor".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };

        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, spec).await.expect("shim run");
        });

        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        // First daemon consumes seq 1 & 2, then disconnects.
        let last_seq = {
            let mut client1 = ShimClient::connect(&sock_path).await.expect("connect 1");
            client1.write_stdin_line("old-turn-1").await.expect("w1");
            client1.write_stdin_line("old-turn-2").await.expect("w2");
            let f1 = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
                .await
                .expect("t1")
                .expect("f1");
            let f2 = tokio::time::timeout(Duration::from_secs(2), client1.rx.recv())
                .await
                .expect("t2")
                .expect("f2");
            assert_eq!(f1.seq(), Some(1));
            assert_eq!(f2.seq(), Some(2));
            // Also verify probing does not disturb the shim
            assert!(probe_existing_shim(&sock_path).await);
            f2.seq().expect("f2 seq")
        };

        // Reconnect with `after_seq = Some(2)` -> must NOT replay old-turn-1 or old-turn-2!
        let mut client2 = connect_existing_shim_after(&sock_path, Some(last_seq))
            .await
            .expect("reattach with cursor");
        assert!(
            tokio::time::timeout(Duration::from_millis(80), client2.rx.recv())
                .await
                .is_err(),
            "already-consumed frames must NOT be replayed across reattach"
        );

        // Live output after reattach must still arrive cleanly with seq = 3.
        client2.write_stdin_line("new-turn-3").await.expect("w3");
        let f3 = tokio::time::timeout(Duration::from_secs(2), client2.rx.recv())
            .await
            .expect("t3")
            .expect("f3");
        match f3 {
            ShimFrame::StdoutLine { line, seq } => {
                assert_eq!(line, "new-turn-3");
                assert_eq!(seq, Some(3));
            }
            other => panic!("unexpected live frame: {other:?}"),
        }

        // Reconnect with `after_seq = Some(1)` -> must replay ONLY seq 2 & 3 (not seq 1).
        drop(client2);
        let mut client3 = connect_existing_shim_after(&sock_path, Some(1))
            .await
            .expect("reattach gap");
        let r2 = tokio::time::timeout(Duration::from_secs(2), client3.rx.recv())
            .await
            .expect("tr2")
            .expect("r2");
        let r3 = tokio::time::timeout(Duration::from_secs(2), client3.rx.recv())
            .await
            .expect("tr3")
            .expect("r3");
        assert!(
            matches!(r2, ShimFrame::StdoutLine { ref line, seq: Some(2) } if line == "old-turn-2")
        );
        assert!(
            matches!(r3, ShimFrame::StdoutLine { ref line, seq: Some(3) } if line == "new-turn-3")
        );

        client3.kill().await.expect("kill");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    }

    #[tokio::test]
    async fn cursor_attach_drains_legacy_unsequenced_ring_dump() {
        let sock_path = std::env::temp_dir().join(format!(
            "orbit_test_legacy_shim_{}.sock",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind fake legacy shim");

        // Simulate a legacy v0.8.0 shim that ignores `Attach` and dumps unsequenced ring frames.
        let server = tokio::spawn(async move {
            if let Ok(mut stream) = listener.accept().await {
                let legacy_dump = concat!(
                    "{\"type\":\"stdout_line\",\"line\":\"stale-truncated-chunk-1\"}\n",
                    "{\"type\":\"stdout_line\",\"line\":\"stale-truncated-chunk-2\"}\n"
                );
                let _ = stream.write_all(legacy_dump.as_bytes()).await;
                let _ = stream.flush().await;
                tokio::time::sleep(Duration::from_millis(80)).await;
                let live = "{\"type\":\"stdout_line\",\"line\":\"fresh-after-attach\"}\n";
                let _ = stream.write_all(live.as_bytes()).await;
                let _ = stream.flush().await;
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });

        let mut client = connect_existing_shim_after(&sock_path, None)
            .await
            .expect("connect legacy");
        let frame = tokio::time::timeout(Duration::from_secs(2), client.rx.recv())
            .await
            .expect("timeout")
            .expect("frame");
        match frame {
            ShimFrame::StdoutLine { line, seq } => {
                assert_eq!(line, "fresh-after-attach");
                assert_eq!(seq, None);
            }
            other => panic!("unexpected frame: {other:?}"),
        }

        let _ = server.await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[tokio::test]
    async fn cleanup_stale_shim_sockets_removes_dead_and_keeps_live_sockets() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let dir = std::env::temp_dir().join(format!("orbit_stale_sock_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");

        let live_sock = dir.join("live.sock");
        let _live_listener = ShimListener::bind(&live_sock).await.expect("bind live");

        let dead_sock = dir.join("dead.sock");
        {
            let _dead_listener = ShimListener::bind(&dead_sock).await.expect("bind dead");
        } // listener dropped -> stale socket file remains on disk

        let dead_pid_sock = dir.join("dead_fast.sock");
        std::fs::write(&dead_pid_sock, "127.0.0.1:1\ndeadtoken\n").expect("write dead_fast.sock");
        write_pid_file(&dead_pid_sock, 4_194_300, None, None, None);

        assert!(dead_sock.exists());
        assert!(dead_pid_sock.exists());
        assert!(pid_file_path(&dead_pid_sock).exists());
        let removed = cleanup_stale_shim_sockets(&dir).await;
        assert_eq!(removed, 2);
        assert!(!dead_sock.exists(), "dead socket should be unlinked");
        assert!(
            !dead_pid_sock.exists() && !pid_file_path(&dead_pid_sock).exists(),
            "dead pid-backed socket and sidecar should fast-unlink immediately"
        );
        assert!(live_sock.exists(), "live socket must remain untouched");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn parent_watchdog_terminates_shim_when_watched_pid_is_gone() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_watchdog_shim_{}.sock", std::process::id()));
        let mut env = HashMap::new();
        // Guaranteed non-existent PID
        env.insert("ORBIT_SHIM_WATCHDOG_PID".into(), "4194300".into());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_watchdog".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env,
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock_path.clone();
        let res = tokio::time::timeout(Duration::from_secs(3), run_shim(&sock_bg, spec)).await;
        assert!(
            res.is_ok(),
            "shim with dead watchdog PID must self-terminate promptly"
        );
        assert!(!sock_path.exists(), "socket file must be unlinked on exit");
        assert!(
            !pid_file_path(&sock_path).exists(),
            "pid sidecar must be unlinked on exit"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn probe_and_connect_keep_live_socket_and_pid_sidecar_cleans_on_exit() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_pid_sidecar_{}.sock", std::process::id()));
        let pid_path = pid_file_path(&sock_path);
        let _ = std::fs::remove_file(&sock_path);
        let _ = std::fs::remove_file(&pid_path);

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_pid_sidecar".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, spec).await.expect("shim run");
        });
        for _ in 0..50 {
            if sock_path.exists() && pid_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        assert!(pid_path.exists(), "shim must write .pid sidecar");
        let rec = read_pid_file(&sock_path).expect("valid pid record");
        assert_eq!(rec.shim_pid, std::process::id());
        assert!(rec.child_pid.is_some());
        assert!(probe_existing_shim(&sock_path).await);

        let mut client = connect_existing_shim(&sock_path)
            .await
            .expect("connect existing");
        client
            .kill_and_wait(Duration::from_millis(500))
            .await
            .expect("kill_and_wait");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        assert!(!sock_path.exists(), "socket cleaned after kill");
        assert!(!pid_path.exists(), "pid sidecar cleaned after kill");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn stdio_shim_lagged_broadcast_resyncs_without_detaching() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_lag_resync_{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&sock_path);
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_lag".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, spec).await.expect("shim run");
        });
        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let mut client = ShimClient::connect(&sock_path).await.expect("connect");
        // Write > 1100 lines quickly without draining `client.rx` immediately so broadcast lags
        let writer = ShimClient::connect(&sock_path).await.expect("writer");
        for i in 0..1200 {
            writer
                .write_stdin_line(format!("burst-{i}"))
                .await
                .expect("write burst");
        }
        tokio::time::sleep(Duration::from_millis(150)).await;
        writer
            .write_stdin_line("sentinel-after-lag")
            .await
            .expect("write sentinel");

        let mut received_count = 0usize;
        let mut saw_sentinel = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(300), client.rx.recv()).await {
                Ok(Some(ShimFrame::StdoutLine { line, .. })) => {
                    received_count += 1;
                    if line == "sentinel-after-lag" {
                        saw_sentinel = true;
                        break;
                    }
                }
                Ok(Some(_)) => continue,
                Ok(None) => break,
                Err(_) => break,
            }
        }
        assert!(
            saw_sentinel,
            "daemon attach must resync across broadcast lag instead of detaching"
        );
        assert!(
            received_count > STDIO_RING_CAPACITY,
            "lagged attach must preserve frames buffered in 1024-slot broadcast channel (> {STDIO_RING_CAPACITY}), got {received_count}"
        );

        client
            .kill_and_wait(Duration::from_millis(500))
            .await
            .expect("kill");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn stdio_shim_kill_terminates_child_process_group_grandchildren() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_pgid_kill_{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&sock_path);
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "test_pgid".into(),
            mode: ShimMode::Stdio,
            program: "/bin/sh".into(),
            args: vec!["-c".into(), "sleep 30 & echo $!; wait".into()],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, spec).await.expect("shim run");
        });
        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let mut client = ShimClient::connect(&sock_path).await.expect("connect");
        let grandchild_pid: u32 = loop {
            let frame = tokio::time::timeout(Duration::from_secs(2), client.rx.recv())
                .await
                .expect("grandchild pid timeout")
                .expect("frame");
            if let ShimFrame::StdoutLine { line, .. } = frame
                && let Ok(pid) = line.trim().parse::<u32>()
            {
                break pid;
            }
        };
        assert!(
            is_pid_alive(grandchild_pid),
            "grandchild sleep must be alive before kill"
        );

        client
            .kill_and_wait(Duration::from_millis(600))
            .await
            .expect("kill_and_wait");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;

        let mut died = false;
        for _ in 0..20 {
            if !is_pid_alive(grandchild_pid) {
                died = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(
            died,
            "grandchild process {grandchild_pid} must be terminated when shim kills process group"
        );
    }

    #[tokio::test]
    async fn connect_existing_shim_does_not_unlink_on_non_refused_timeout() {
        // Bind a listening socket that never accepts connections, and connect via a cursor handshake
        // that cannot fail with ConnectionRefused. Wait: on macOS UnixStream::connect succeeds into
        // the kernel backlog immediately, so `connect_with_cursor` will time out waiting for AttachAck
        // (returning Ok(client) after 180ms) — verify the socket is NEVER unlinked!
        let sock_path = std::env::temp_dir().join(format!(
            "orbit_no_unlink_timeout_{}.sock",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let _listener = ShimListener::bind(&sock_path).await.expect("bind listener");

        #[cfg(unix)]
        assert!(probe_existing_shim(&sock_path).await);
        #[cfg(not(unix))]
        let _ = probe_existing_shim(&sock_path).await;
        assert!(
            sock_path.exists(),
            "live socket must remain on disk after non-refused timeout"
        );

        let _ = std::fs::remove_file(&sock_path);
    }

    #[test]
    fn windows_tcp_endpoint_descriptor_and_auth_handshake_roundtrip() {
        let dir = std::env::temp_dir().join(format!("orbit_win_ep_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let ep_path = dir.join("agent.sock");

        let token = generate_shim_auth_token();
        assert_eq!(token.len(), 64);
        let ep = ShimTcpEndpoint {
            port: 49152,
            token: token.clone(),
        };
        write_tcp_endpoint_atomic(&ep_path, &ep).expect("write endpoint");
        let loaded = read_tcp_endpoint(&ep_path).expect("read endpoint");
        assert_eq!(loaded, ep);

        let line = encode_shim_auth_line(&token);
        assert!(verify_shim_auth_line(&line, &token));
        assert!(!verify_shim_auth_line(&line, "wrong-token"));
        assert!(!verify_shim_auth_line("{\"type\":\"kill\"}", &token));

        let ack = encode_shim_auth_ack_line();
        assert!(verify_shim_auth_ack_line(ack));
        assert!(!verify_shim_auth_ack_line("{\"auth_ok\":false}\n"));
        assert!(!verify_shim_auth_ack_line("HTTP/1.1 400 Bad Request\r\n"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn windows_tasklist_csv_parser_matches_pid_and_image_prefix() {
        let csv = "\"orbit.exe\",\"4242\",\"Console\",\"1\",\"18,432 K\"\r\n\"notepad.exe\",\"9999\",\"Console\",\"1\",\"4,000 K\"\r\n";
        assert!(parse_windows_tasklist_csv_match(csv, 4242, None));
        assert!(parse_windows_tasklist_csv_match(csv, 4242, Some("orbit")));
        assert!(!parse_windows_tasklist_csv_match(csv, 9999, Some("orbit")));
        assert!(!parse_windows_tasklist_csv_match(csv, 1234, None));
        assert!(!parse_windows_tasklist_csv_match(
            "INFO: No tasks are running which match the specified criteria.\r\n",
            4242,
            None
        ));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn reap_recorded_shim_pid_requires_matching_socket_and_guards_child_pgid() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        // Spawn a harmless sleep process whose cmdline does NOT match `shim --socket <path>`
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn sleep");
        let pid = child.id();
        let sock_path = std::env::temp_dir().join("orbit_expected_match.sock");

        assert!(
            !is_orbit_shim_process(pid, &sock_path),
            "non-shim process must not match is_orbit_shim_process"
        );
        // Even if a stale `.pid` file pointed at this recycled PID, reap MUST leave it untouched!
        let stale_rec = ShimPidRecord {
            shim_pid: pid,
            child_pid: Some(pid),
            child_pgid: Some(pid),
            session_marker: None,
        };
        reap_recorded_shim_pid(&stale_rec, &sock_path).await;
        assert!(
            is_pid_alive(pid),
            "reap_recorded_shim_pid must NEVER kill a process whose cmdline doesn't match socket_path"
        );

        let _ = child.kill();
        let _ = child.wait();
    }

    #[tokio::test]
    async fn pty_shim_echoes_output_over_shim_ipc() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let tmp = std::env::temp_dir().join(format!("orbit_pty_shim_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock_path = tmp.join("pty_echo.sock");

        let (program, args) = if cfg!(windows) {
            (
                "cmd.exe".to_string(),
                vec![
                    "/C".to_string(),
                    "echo ORBIT_SHIM_PTY_OK & ping -n 4 127.0.0.1 >NUL".to_string(),
                ],
            )
        } else {
            (
                "/bin/sh".to_string(),
                vec![
                    "-c".to_string(),
                    "echo ORBIT_SHIM_PTY_OK; sleep 3".to_string(),
                ],
            )
        };
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "pty_echo_test".into(),
            mode: ShimMode::Pty { cols: 80, rows: 24 },
            program,
            args,
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };

        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move { run_shim(&sock_bg, spec).await });

        let mut client = None;
        for _ in 0..250 {
            if sock_path.exists()
                && let Ok(c) = ShimClient::connect(&sock_path).await
            {
                client = Some(c);
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let mut client = client.expect("connect to in-process pty shim");

        let mut collected = String::new();
        let mut answered_dsr = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
        while tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(250), client.rx.recv()).await {
                Ok(Some(ShimFrame::PtyOutput { data_b64 }))
                | Ok(Some(ShimFrame::PtySnapshot { data_b64 })) => {
                    if let Ok(bytes) = B64.decode(data_b64) {
                        let chunk = String::from_utf8_lossy(&bytes);
                        if !answered_dsr && chunk.contains("\x1b[6n") {
                            // Windows ConPTY waits for a CPR response to its initial DSR query.
                            let _ = client.write_pty_input(b"\x1b[1;1R").await;
                            answered_dsr = true;
                        }
                        collected.push_str(&chunk);
                        if collected.contains("ORBIT_SHIM_PTY_OK") {
                            break;
                        }
                    }
                }
                Ok(Some(ShimFrame::Exited { .. })) | Ok(None) => break,
                _ => {}
            }
        }
        let _ = client.kill().await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);

        assert!(
            collected.contains("ORBIT_SHIM_PTY_OK"),
            "expected PTY shim output, got: {:?}",
            collected
        );
    }

    #[test]
    fn stdin_spec_roundtrip_and_bounds_checks() {
        let mut env = HashMap::new();
        env.insert("ANTHROPIC_API_KEY".into(), "sk-ant-secret-12345".into());
        env.insert("ORBIT_MCP_TOKEN".into(), "tok-super-secret-xyz".into());
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "claude_ag_1".into(),
            mode: ShimMode::Stdio,
            program: "/usr/bin/claude".into(),
            args: vec!["--output-format".into(), "stream-json".into()],
            cwd: PathBuf::from("/tmp/repo"),
            env,
            cleanup_paths: Vec::new(),
        };

        let raw = serde_json::to_vec(&spec).expect("serialize spec");
        let parsed = read_spawn_spec_from_reader(raw.as_slice()).expect("parse valid spec");
        assert_eq!(parsed, spec);

        // Empty, whitespace-only, and malformed stdin must fail cleanly via serde_json.
        assert!(matches!(
            read_spawn_spec_from_reader(&[][..]),
            Err(ShimError::Json(_))
        ));
        assert!(matches!(
            read_spawn_spec_from_reader(&b"   \n\t  "[..]),
            Err(ShimError::Json(_))
        ));
        assert!(matches!(
            read_spawn_spec_from_reader(&b"{not valid json"[..]),
            Err(ShimError::Json(_))
        ));

        // Oversized payload (> MAX_SHIM_SPEC_BYTES) must be rejected without reading unbounded memory.
        let oversized = vec![b' '; MAX_SHIM_SPEC_BYTES + 16];
        assert!(matches!(
            read_spawn_spec_from_reader(oversized.as_slice()),
            Err(ShimError::InvalidSpec(_))
        ));
    }

    #[tokio::test]
    async fn spawn_detached_shim_passes_spec_via_stdin_without_argv_secrets() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let sock_path =
            std::env::temp_dir().join(format!("orbit_no_argv_secret_{}.sock", std::process::id()));
        let cmd = build_detached_shim_command(Path::new("/usr/local/bin/orbit"), &sock_path);
        let argv: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            argv,
            vec![
                "shim".to_string(),
                "--socket".to_string(),
                sock_path.to_string_lossy().into_owned()
            ]
        );
        assert!(!argv.iter().any(|a| a.contains("spec-json")));

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let base = std::env::temp_dir().join(format!("os_in_{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&base);
            let shims_dir = base.join("shims");
            std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
            let test_sock = shims_dir.join("s.sock");
            let argv_dump = base.join("argv.txt");
            let stdin_dump = base.join("stdin.json");
            let fake_orbit = base.join("fake-orbit.sh");
            let script = format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"{}\"\ncat > \"{}\"\nexit 7\n",
                argv_dump.display(),
                stdin_dump.display()
            );
            std::fs::write(&fake_orbit, script).expect("write fake orbit");
            std::fs::set_permissions(&fake_orbit, std::fs::Permissions::from_mode(0o755))
                .expect("chmod fake orbit");

            let secret = "super-secret-bearer-token-9f8e7d6c";
            let mut env = HashMap::new();
            env.insert("ORBIT_SECRET".into(), secret.into());
            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "secret_shim".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![format!("--arg={secret}")],
                cwd: base.clone(),
                env,
                cleanup_paths: Vec::new(),
            };

            let res = spawn_detached_shim(&fake_orbit, &test_sock, &spec).await;
            assert!(res.is_err(), "fake orbit exits with status 7");

            let recorded_argv = std::fs::read_to_string(&argv_dump).expect("read argv dump");
            assert!(recorded_argv.contains("shim"));
            assert!(recorded_argv.contains("--socket"));
            assert!(recorded_argv.contains(&test_sock.to_string_lossy().to_string()));
            assert!(
                !recorded_argv.contains("--spec-json"),
                "argv must never include --spec-json: {recorded_argv}"
            );
            assert!(
                !recorded_argv.contains(secret),
                "argv must NEVER leak secrets: {recorded_argv}"
            );

            let recorded_stdin = std::fs::read(&stdin_dump).expect("read stdin dump");
            let decoded =
                read_spawn_spec_from_reader(recorded_stdin.as_slice()).expect("decode piped spec");
            assert_eq!(decoded, spec);

            let _ = std::fs::remove_dir_all(&base);
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn unix_shim_listener_hardens_shims_dir_0700_and_socket_0600() {
        use std::os::unix::fs::PermissionsExt;

        let _guard = SHIM_TEST_LOCK.lock().await;
        let base = std::env::temp_dir().join(format!("os_pm_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let shims_dir = base.join("shims");
        std::fs::create_dir_all(&shims_dir).expect("mkdir shims");
        std::fs::set_permissions(&shims_dir, std::fs::Permissions::from_mode(0o755))
            .expect("set loose shims perm");

        let sock_path = shims_dir.join("p.sock");
        let _listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind hardened listener");

        let dir_mode = std::fs::metadata(&shims_dir)
            .expect("shims dir meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            dir_mode, 0o700,
            "shims directory must be hardened to 0700, got {:o}",
            dir_mode
        );

        let sock_mode = std::fs::metadata(&sock_path)
            .expect("socket meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            sock_mode, 0o600,
            "unix socket must be hardened to 0600, got {:o}",
            sock_mode
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn oversized_spec_rejected_without_killing_existing_live_shim() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let base = std::env::temp_dir().join(format!("os_ov_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let shims_dir = base.join("shims");
        let sock_path = shims_dir.join("live.sock");

        let live_spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "live_keep".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: vec![],
            cwd: std::env::temp_dir(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock_path.clone();
        let shim_task = tokio::spawn(async move {
            run_shim(&sock_bg, live_spec).await.expect("run live shim");
        });
        for _ in 0..50 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(probe_existing_shim(&sock_path).await);

        let mut huge_env = HashMap::new();
        huge_env.insert("HUGE".into(), "x".repeat(MAX_SHIM_SPEC_BYTES + 64));
        let mut nul_env_val = HashMap::new();
        nul_env_val.insert("BAD".into(), "val\0ue".into());
        let mut nul_env_key = HashMap::new();
        nul_env_key.insert("BA\0D".into(), "ok".into());
        let mut empty_env_key = HashMap::new();
        empty_env_key.insert(String::new(), "ok".into());
        let mut eq_env_key = HashMap::new();
        eq_env_key.insert("A=B".into(), "ok".into());
        let bad_specs = [
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "oversized".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: huge_env,
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "empty_program".into(),
                mode: ShimMode::Stdio,
                program: "   ".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "nul_program".into(),
                mode: ShimMode::Stdio,
                program: "/bin/tr\0ue".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "nul_arg".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec!["--bad\0arg".into()],
                cwd: std::env::temp_dir(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "nul_env_val".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: nul_env_val,
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "nul_env_key".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: nul_env_key,
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "empty_env_key".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: empty_env_key,
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "eq_env_key".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: std::env::temp_dir(),
                env: eq_env_key,
                cleanup_paths: Vec::new(),
            },
            ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "nul_cwd".into(),
                mode: ShimMode::Stdio,
                program: "/bin/true".into(),
                args: vec![],
                cwd: PathBuf::from("/tmp/bad\0cwd"),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            },
        ];
        for bad_spec in &bad_specs {
            let err = spawn_detached_shim(Path::new("/bin/true"), &sock_path, bad_spec).await;
            assert!(
                matches!(err, Err(ShimError::InvalidSpec(_))),
                "invalid spec `{}` must return InvalidSpec",
                bad_spec.shim_id
            );
            assert!(
                probe_existing_shim(&sock_path).await,
                "rejecting invalid spec `{}` must NOT kill an existing healthy shim",
                bad_spec.shim_id
            );
        }

        let mut client = ShimClient::connect(&sock_path).await.expect("connect live");
        client
            .kill_and_wait(Duration::from_millis(500))
            .await
            .expect("kill live");
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn private_dir_and_long_home_fallback_reject_symlinks_and_fit_sun_path() {
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::PermissionsExt;

        let base = std::env::temp_dir().join(format!("os_fb_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&base).expect("mkdir base");

        // 1. Symlinked private directory must be rejected.
        let real_target = base.join("real_target");
        std::fs::create_dir_all(&real_target).expect("mkdir target");
        let symlink_dir = base.join("shims");
        std::os::unix::fs::symlink(&real_target, &symlink_dir).expect("create symlink");
        let err = ensure_private_dir(&symlink_dir).expect_err("symlink dir must fail");
        assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);

        // 2. Deeply nested home_dir falls back to per-UID `0700` dir and fits `MAX_UNIX_SOCKET_PATH_BYTES`.
        let deep_home = base
            .join("very_long_segment_1_aaaaaaaaaaaaaaaa")
            .join("very_long_segment_2_bbbbbbbbbbbbbbbb")
            .join("very_long_segment_3_cccccccccccccccc");
        let resolved =
            resolve_private_shim_socket_path(&deep_home, "a_0123456789abcdef.sock", "deadbeef")
                .expect("resolve fallback socket path");
        assert!(
            resolved.as_os_str().as_bytes().len() <= MAX_UNIX_SOCKET_PATH_BYTES,
            "fallback socket path ({} bytes) must fit sun_path limit ({MAX_UNIX_SOCKET_PATH_BYTES})",
            resolved.as_os_str().as_bytes().len()
        );
        let fallback_parent = resolved.parent().expect("fallback parent");
        let parent_name = fallback_parent
            .file_name()
            .and_then(|n| n.to_str())
            .expect("utf8 parent name");
        let uid = current_unix_uid().expect("uid");
        assert_eq!(parent_name, format!("os-{uid}"));
        let meta = std::fs::symlink_metadata(fallback_parent).expect("lstat fallback dir");
        assert!(!meta.file_type().is_symlink());
        assert!(meta.is_dir());
        assert_eq!(meta.permissions().mode() & 0o777, 0o700);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn spawned_child_guard_cancellation_kills_shim_and_recorded_provider_process_groups() {
        let _guard = SHIM_TEST_LOCK.lock().await;
        let base = std::env::temp_dir().join(format!("os_cg_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&base).expect("mkdir base");
        let sock_path = base.join("cancel.sock");
        std::fs::write(&sock_path, b"").expect("touch sock");

        // Spawn a SIGTERM-ignoring "shim" process in its own process group so `kill_and_reap`
        // waits during its SIGTERM grace period, allowing us to cancel the future mid-await.
        let mut shim_cmd = Command::new("/bin/sh");
        shim_cmd
            .args(["-c", "trap '' TERM; sleep 30"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .kill_on_drop(false);
        let shim_child = shim_cmd.spawn().expect("spawn shim");
        let shim_pid = shim_child.id().expect("shim pid");

        // Spawn a separate SIGTERM-ignoring "provider" process in its own distinct process group,
        // mirroring `run_stdio_shim`'s `cmd.process_group(0)` child, and record it in `.pid`.
        let mut provider_cmd = Command::new("/bin/sh");
        provider_cmd
            .args(["-c", "trap '' TERM; sleep 30"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .kill_on_drop(false);
        let mut provider_child = provider_cmd.spawn().expect("spawn provider");
        let provider_pid = provider_child.id().expect("provider pid");
        write_pid_file(
            &sock_path,
            shim_pid,
            Some(provider_pid),
            Some(provider_pid),
            None,
        );

        // Give shells a moment to install their TERM traps.
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(is_pid_alive(shim_pid));
        assert!(is_pid_alive(provider_pid));

        {
            let mut guard = SpawnedChildGuard::new(shim_child, sock_path.clone());
            // Cancel `kill_and_reap` mid-wait; `guard` still owns `self.child` so `Drop` MUST
            // synchronously SIGKILL both shim and provider process groups!
            let timed_out = tokio::time::timeout(Duration::from_millis(30), guard.kill_and_reap())
                .await
                .is_err();
            assert!(
                timed_out,
                "kill_and_reap should still be awaiting SIGTERM grace window before cancellation"
            );
            assert!(
                guard.child.is_some(),
                "SpawnedChildGuard must retain child ownership if kill_and_reap is cancelled mid-await"
            );
        } // Drop runs here

        // Reap our own test-spawned provider_child handle so it doesn't stay a zombie in `kill -0`.
        let _ = tokio::time::timeout(Duration::from_secs(2), provider_child.wait()).await;

        let mut both_dead = false;
        for _ in 0..40 {
            // Note: shim_child is a direct child of this test process, so after SIGKILL it may
            // be a zombie until reaped or `is_pid_alive` may report it only while alive; check
            // provider_pid (already waited) and verify sidecars were cleaned up.
            if !is_pid_alive(provider_pid) {
                both_dead = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(
            both_dead,
            "provider process group {provider_pid} must be killed when SpawnedChildGuard drops after cancellation"
        );
        assert!(
            !sock_path.exists() && !pid_file_path(&sock_path).exists(),
            "SpawnedChildGuard drop must remove socket and pid sidecar owned by cancelled shim"
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn pty_env_injects_empty_prompt_eol_mark_for_zsh_only_and_respects_overrides() {
        let to_map = |pairs: Vec<(String, String)>| -> HashMap<String, String> {
            pairs.into_iter().collect()
        };

        // 1. `/bin/zsh`, `zsh`, and case-insensitive `ZSH` receive `PROMPT_EOL_MARK=""` and `TERM_PROGRAM="Orbit"`
        for prog in ["/bin/zsh", "zsh", "/opt/homebrew/bin/ZSH"] {
            assert!(is_zsh_program(prog), "{prog} must be recognized as zsh");
            let env = to_map(build_pty_env_pairs(prog, &HashMap::new()));
            assert_eq!(env.get("PROMPT_EOL_MARK").map(String::as_str), Some(""));
            assert_eq!(env.get("TERM_PROGRAM").map(String::as_str), Some("Orbit"));
            assert_eq!(env.get("TERM").map(String::as_str), Some("xterm-256color"));
            assert_eq!(env.get("COLORTERM").map(String::as_str), Some("truecolor"));
            assert_eq!(
                env.get("ORBIT_SHELL_INTEGRATION").map(String::as_str),
                Some("1")
            );
        }

        // 2. Non-zsh shells must NOT receive `PROMPT_EOL_MARK`
        for prog in [
            "/bin/bash",
            "bash",
            "/bin/sh",
            "/usr/bin/fish",
            "/bin/zsh-5.9",
        ] {
            assert!(!is_zsh_program(prog), "{prog} must not match zsh");
            let env = to_map(build_pty_env_pairs(prog, &HashMap::new()));
            assert!(
                !env.contains_key("PROMPT_EOL_MARK"),
                "PROMPT_EOL_MARK must not be injected for {prog}"
            );
            assert_eq!(env.get("TERM_PROGRAM").map(String::as_str), Some("Orbit"));
        }

        // 3. Explicit caller overrides in `spec.env` always win
        let mut custom = HashMap::new();
        custom.insert("PROMPT_EOL_MARK".to_string(), "%B%S#%s%b".to_string());
        custom.insert("TERM_PROGRAM".to_string(), "CustomTerm".to_string());
        custom.insert("TERM".to_string(), "screen-256color".to_string());
        let env = to_map(build_pty_env_pairs("/bin/zsh", &custom));
        assert_eq!(
            env.get("PROMPT_EOL_MARK").map(String::as_str),
            Some("%B%S#%s%b")
        );
        assert_eq!(
            env.get("TERM_PROGRAM").map(String::as_str),
            Some("CustomTerm")
        );
        assert_eq!(env.get("TERM").map(String::as_str), Some("screen-256color"));
    }

    #[cfg(unix)]
    #[test]
    fn unix_kill_args_always_include_option_terminator_and_reject_pid_zero_or_one() {
        assert_eq!(build_kill_pid_args(0, "-TERM"), None);
        assert_eq!(build_kill_pid_args(1, "-TERM"), None);
        assert_eq!(build_kill_pgid_args(0, "-TERM"), None);
        assert_eq!(build_kill_pgid_args(1, "-TERM"), None);
        assert_eq!(build_kill_pid_args(1042769, "  "), None);
        assert_eq!(build_kill_pgid_args(1042769, "---"), None);

        assert_eq!(
            build_kill_pid_args(1042769, "-TERM"),
            Some([
                "-s".to_string(),
                "TERM".to_string(),
                "--".to_string(),
                "1042769".to_string(),
            ])
        );
        assert_eq!(
            build_kill_pgid_args(1042769, "-TERM"),
            Some([
                "-s".to_string(),
                "TERM".to_string(),
                "--".to_string(),
                "-1042769".to_string(),
            ])
        );
        assert_eq!(
            build_kill_pgid_args(1042769, "KILL"),
            Some([
                "-s".to_string(),
                "KILL".to_string(),
                "--".to_string(),
                "-1042769".to_string(),
            ])
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn signal_pid_group_kills_only_target_group_and_leaves_unrelated_sibling_alive() {
        let _guard = SHIM_TEST_LOCK.lock().await;

        let mut target = tokio::process::Command::new("sh")
            .args(["-c", "sleep 30 & echo $!; wait"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .expect("spawn target pgid leader");
        let target_pid = target.id().expect("target pid");
        assert!(target_pid > 1);

        let stdout = target.stdout.take().expect("target stdout");
        let mut reader = BufReader::new(stdout);
        let mut line = String::new();
        tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line))
            .await
            .expect("read grandchild pid timed out")
            .expect("read grandchild pid io error");
        let grandchild_pid: u32 = line.trim().parse().expect("parse grandchild pid");
        assert!(grandchild_pid > 1);

        let mut canary = tokio::process::Command::new("sleep")
            .arg("30")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .expect("spawn sibling canary");

        // Regression test: without `--` before `-<pgid>`, procps-ng /bin/kill misparsed `-1...`
        // as `kill(-1, SIGTERM)` and wiped out unrelated processes in the user session.
        signal_pid_group(target_pid, "-TERM");

        let target_wait = tokio::time::timeout(Duration::from_secs(3), target.wait()).await;
        if target_wait.is_err() {
            signal_pid_group(target_pid, "-KILL");
            let _ = tokio::time::timeout(Duration::from_secs(3), target.wait()).await;
        }

        let mut grandchild_dead = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if !is_pid_alive(grandchild_pid) {
                grandchild_dead = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        let canary_status = canary.try_wait();

        // Always clean up before asserting so zero orphan sleep survives on failure.
        let _ = canary.kill().await;
        let _ = canary.wait().await;
        if !grandchild_dead {
            signal_pid_group(grandchild_pid, "-KILL");
        }

        assert!(
            grandchild_dead,
            "target process group's grandchild {grandchild_pid} should be dead"
        );
        assert!(
            matches!(canary_status, Ok(None)),
            "unrelated sibling canary process should still be alive, got {canary_status:?}"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r16_01_stdio_shim_idempotent_stdin_dedup_and_reattach_ack_reconciliation() {
        let _guard = SHIM_TEST_LOCK.lock().await;

        let tmp = std::env::temp_dir().join(format!(
            "o_r16_shim_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock = tmp.join("s.sock");

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r16_shim_dedup".into(),
            mode: ShimMode::Stdio,
            program: "/bin/cat".into(),
            args: Vec::new(),
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_bg, spec).await;
        });

        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(sock.exists(), "shim socket must bind");

        // 1. Attach first client, verify `supports_prompt_tracking() == true` and write with
        //    idempotency key `u_r16_b` TWICE on the same connection -> child `cat` receives ONCE.
        let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("attach c1");
        assert!(
            c1.supports_prompt_tracking(),
            "R16-01: modern stdio shim must advertise prompt_tracking=true"
        );
        assert!(c1.dispatched_prompts().is_empty());

        c1.write_stdin_line_idempotent(
            "payload-B-1",
            Some("u_r16_b".into()),
            Some("turn_b".into()),
        )
        .await
        .expect("write B first");
        c1.write_stdin_line_idempotent(
            "payload-B-dup",
            Some("u_r16_b".into()),
            Some("turn_b".into()),
        )
        .await
        .expect("write B duplicate suppressed");
        // Distinct key must pass through normally.
        c1.write_stdin_line_idempotent(
            "payload-C-1",
            Some("u_r16_c".into()),
            Some("turn_c".into()),
        )
        .await
        .expect("write C first");

        let mut echoed = Vec::new();
        for _ in 0..2 {
            let f = tokio::time::timeout(Duration::from_secs(3), c1.rx.recv())
                .await
                .expect("recv echo timeout")
                .expect("recv echo frame");
            if let ShimFrame::StdoutLine { line, .. } = f {
                echoed.push(line);
            }
        }
        assert_eq!(
            echoed,
            vec!["payload-B-1".to_string(), "payload-C-1".to_string()],
            "R16-01: duplicate idempotency_key must NOT reach child_stdin"
        );
        drop(c1);

        // 2. Non-replaying `query_reattach_state` MUST return `prompt_tracking == true` and both
        //    recorded prompts with monotonic `dispatched_after_seq`.
        let state = ShimClient::query_reattach_state(&sock)
            .await
            .expect("query reattach state");
        assert!(state.prompt_tracking);
        assert_eq!(state.latest_seq, Some(2));
        assert_eq!(state.dispatched_prompts.len(), 2);
        assert_eq!(state.dispatched_prompts[0].message_id, "u_r16_b");
        assert_eq!(
            state.dispatched_prompts[0].turn_id.as_deref(),
            Some("turn_b")
        );
        assert_eq!(state.dispatched_prompts[0].dispatched_after_seq, 0);
        assert_eq!(state.dispatched_prompts[1].message_id, "u_r16_c");
        assert_eq!(
            state.dispatched_prompts[1].turn_id.as_deref(),
            Some("turn_c")
        );

        // 3. Second client cold-reattaches after seq 2 and attempts to replay `u_r16_b` -> still
        //    suppressed across reconnects, while a brand-new `u_r16_d` succeeds!
        let mut c2 = ShimClient::connect_with_cursor(&sock, Some(2), false)
            .await
            .expect("attach c2");
        assert!(c2.supports_prompt_tracking());
        assert_eq!(c2.dispatched_prompts().len(), 2);
        c2.write_stdin_line_idempotent(
            "payload-B-reconnect-dup",
            Some("u_r16_b".into()),
            Some("turn_b".into()),
        )
        .await
        .expect("reconnect dup suppressed");
        c2.write_stdin_line_idempotent(
            "payload-D-1",
            Some("u_r16_d".into()),
            Some("turn_d".into()),
        )
        .await
        .expect("write D");
        let got_d = tokio::time::timeout(Duration::from_secs(3), c2.rx.recv())
            .await
            .expect("recv D timeout")
            .expect("recv D frame");
        assert!(
            matches!(got_d, ShimFrame::StdoutLine { seq: Some(3), ref line } if line == "payload-D-1"),
            "R16-01: only D (seq 3) may be echoed after reconnect, got {got_d:?}"
        );

        let _ = c2.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r17_02_and_r17_03_shim_lifetime_dedup_513_truncation_and_backpressure_handshake() {
        let _guard = SHIM_TEST_LOCK.lock().await;

        // 1. Unit check for `DispatchedPromptLog` 3-state truncation contract: even after bounded
        //    snapshot eviction, `contains(evicted_key)` remains `true` (blocking duplicate writes)
        //    and `snapshot()` reports `truncated == true` + `evicted_through_seq == Some(...)`.
        {
            let mut log = DispatchedPromptLog::with_snapshot_capacity(4);
            for i in 0..6u64 {
                log.record(DispatchedPromptRecord {
                    message_id: format!("k_{i}"),
                    turn_id: Some(format!("t_{i}")),
                    dispatched_after_seq: i * 2,
                });
            }
            assert!(
                log.contains("k_0"),
                "R17-02: evicted key MUST remain deduplicated"
            );
            assert!(log.contains("k_1"));
            let snap = log.snapshot();
            assert!(snap.truncated, "R17-02: eviction MUST set truncated=true");
            assert_eq!(snap.evicted_through_seq, Some(2));
            assert_eq!(snap.records.len(), 4);
        }

        // 2. Real stdio shim R17-02: B + 512 distinct stable keys (513 total) -> reconnect ->
        //    re-write B with original stable key -> child MUST receive B strictly 1 time!
        {
            let tmp = std::env::temp_dir().join(format!(
                "o_r17_02_{}_{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0)
            ));
            std::fs::create_dir_all(&tmp).expect("mkdir tmp");
            let sock = tmp.join("s.sock");
            let log_path = tmp.join("seen.log");
            let script = tmp.join("counter.py");
            std::fs::write(
                &script,
                r#"import os, sys
log_path = sys.argv[1]
with open(log_path, "a", encoding="utf-8") as fh:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        fh.write(line + "\n")
        fh.flush()
        os.fsync(fh.fileno())
        sys.stdout.write("ack:" + line + "\n")
        sys.stdout.flush()
"#,
            )
            .expect("write counter script");

            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "r17_02_513".into(),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    log_path.to_string_lossy().to_string(),
                ],
                cwd: tmp.clone(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let shim_task = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists());

            let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("connect c1");
            c1.write_stdin_line_idempotent("KEY_B", Some("u_r17_b".into()), Some("t_b".into()))
                .await
                .expect("write B");
            for i in 1..=512usize {
                c1.write_stdin_line_idempotent(
                    format!("KEY_{i}"),
                    Some(format!("u_r17_{i}")),
                    Some(format!("t_{i}")),
                )
                .await
                .expect("write extra");
            }
            // Wait until all 513 lines are acknowledged by child stdout.
            let mut acked = 0usize;
            while acked < 513 {
                let f = tokio::time::timeout(Duration::from_secs(10), c1.rx.recv())
                    .await
                    .expect("ack timeout")
                    .expect("ack frame");
                if matches!(f, ShimFrame::StdoutLine { .. }) {
                    acked += 1;
                }
            }
            drop(c1);

            let state = ShimClient::query_reattach_state(&sock)
                .await
                .expect("query state after 513");
            assert!(state.prompt_tracking);
            assert!(!state.tracking_truncated);
            assert_eq!(state.dispatched_prompts.len(), 513);
            assert!(
                state
                    .dispatched_prompts
                    .iter()
                    .any(|r| r.message_id == "u_r17_b"),
                "R17-02: key B must still be present after 512 subsequent prompts"
            );
            assert!(
                state.earliest_buffered_seq > 1,
                "R17-01: earliest_buffered_seq must report ring eviction floor (> 1) after 513 frames, got {}",
                state.earliest_buffered_seq
            );

            // Reconnect and re-send B with its original stable key -> MUST be suppressed!
            let mut c2 = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("connect c2");
            c2.write_stdin_line_idempotent("KEY_B", Some("u_r17_b".into()), Some("t_b".into()))
                .await
                .expect("dup B suppressed");
            c2.write_stdin_line_idempotent(
                "KEY_514",
                Some("u_r17_514".into()),
                Some("t_514".into()),
            )
            .await
            .expect("write 514");
            let f_514 = tokio::time::timeout(Duration::from_secs(3), c2.rx.recv())
                .await
                .expect("recv 514")
                .expect("frame 514");
            assert!(
                matches!(f_514, ShimFrame::StdoutLine { ref line, .. } if line == "ack:KEY_514"),
                "R17-02: only KEY_514 may pass through after dup B, got {f_514:?}"
            );

            let seen_raw = std::fs::read_to_string(&log_path).expect("read seen log");
            let b_count = seen_raw.lines().filter(|l| *l == "KEY_B").count();
            assert_eq!(
                b_count, 1,
                "R17-02: child must receive KEY_B strictly 1 time"
            );

            let _ = c2.kill_and_wait(Duration::from_secs(3)).await;
            let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
            let _ = std::fs::remove_dir_all(&tmp);
        }

        // 3. Real stdio shim R17-03: 512 KB stdin pipe backpressure blocks writer -> AttachAck
        //    MUST report `prompt_tracking == false` (snapshot NOT ready) instead of false `true`;
        //    once pipe drains, `query_reattach_state` returns `prompt_tracking == true` with B!
        {
            let tmp = std::env::temp_dir().join(format!(
                "o_r17_03_{}_{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0)
            ));
            std::fs::create_dir_all(&tmp).expect("mkdir tmp 03");
            let sock = tmp.join("s.sock");
            let gate = tmp.join("go");
            let log_path = tmp.join("seen_bp.log");
            let script = tmp.join("bp_child.py");
            std::fs::write(
                &script,
                r#"import os, pathlib, sys, time
gate = pathlib.Path(sys.argv[1])
log_path = sys.argv[2]
deadline = time.time() + 15.0
while not gate.exists() and time.time() < deadline:
    time.sleep(0.02)
with open(log_path, "a", encoding="utf-8") as fh:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        if len(line) < 64:
            fh.write(line + "\n")
            fh.flush()
            os.fsync(fh.fileno())
            sys.stdout.write("got:" + line + "\n")
            sys.stdout.flush()
"#,
            )
            .expect("write bp script");

            let spec = ShimSpawnSpec {
                sandbox: None,
                egress_proxy_url: None,
                shim_id: "r17_03_bp".into(),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec![
                    "-u".into(),
                    script.to_string_lossy().to_string(),
                    gate.to_string_lossy().to_string(),
                    log_path.to_string_lossy().to_string(),
                ],
                cwd: tmp.clone(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
            };
            let sock_bg = sock.clone();
            let shim_task = tokio::spawn(async move {
                let _ = run_shim(&sock_bg, spec).await;
            });
            for _ in 0..80 {
                if sock.exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            assert!(sock.exists());

            let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("connect bp c1");
            // Fill kernel pipe buffer (512 KB) so serial `child_stdin.write_all` blocks, then
            // enqueue stable key `u_r17_bp_b` right behind it!
            let pad = "X".repeat(512_000);
            c1.write_stdin_line(pad).await.expect("enqueue 512KB pad");
            c1.write_stdin_line_idempotent(
                "PROMPT_BP_B",
                Some("u_r17_bp_b".into()),
                Some("t_bp_b".into()),
            )
            .await
            .expect("enqueue B behind pad");
            tokio::time::sleep(Duration::from_millis(40)).await;

            // Under active pipe backpressure, server barrier MUST time out and return
            // `prompt_tracking == false` (received cleanly within client's 650ms handshake!).
            let blocked_state = ShimClient::query_reattach_state(&sock)
                .await
                .expect("query under backpressure");
            assert!(
                !blocked_state.prompt_tracking,
                "R17-03: blocked stdin writer MUST report prompt_tracking=false, got {blocked_state:?}"
            );
            assert!(
                blocked_state.latest_seq.is_some(),
                "R17-03: client must still receive AttachAck cleanly within coordinated timeout"
            );

            // Release gate so child drains the 512 KB pipe + reads PROMPT_BP_B.
            std::fs::write(&gate, "go").expect("release bp gate");
            let mut drained_state = ShimReattachState::default();
            for _ in 0..60 {
                if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                    && st.prompt_tracking
                    && st
                        .dispatched_prompts
                        .iter()
                        .any(|r| r.message_id == "u_r17_bp_b")
                {
                    drained_state = st;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
            assert!(
                drained_state.prompt_tracking,
                "R17-03: once pipe drains, prompt_tracking must become true"
            );
            assert!(
                drained_state
                    .dispatched_prompts
                    .iter()
                    .any(|r| r.message_id == "u_r17_bp_b"),
                "R17-03: in-flight B must appear in authoritative snapshot after drain"
            );

            // Wait for child to log PROMPT_BP_B and confirm strictly 1 receipt.
            for _ in 0..80 {
                if std::fs::read_to_string(&log_path)
                    .unwrap_or_default()
                    .contains("PROMPT_BP_B")
                {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let bp_count = std::fs::read_to_string(&log_path)
                .unwrap_or_default()
                .lines()
                .filter(|l| *l == "PROMPT_BP_B")
                .count();
            assert_eq!(
                bp_count, 1,
                "R17-03: child must receive PROMPT_BP_B strictly once"
            );

            let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
                .await
                .expect("connect kill");
            let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
            let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
            drop(c1);
            let _ = std::fs::remove_dir_all(&tmp);
        }
    }

    /// Regression test for R18-01 & R18-05:
    /// - R18-01: When BOTH `child_stdin` (512 KB backpressure) AND the 256-slot `in_tx` command
    ///   channel (300 queued short lines) are saturated simultaneously, the server's unified 150ms
    ///   handshake deadline MUST still return `AttachAck { prompt_tracking: false }` promptly and
    ///   `reattach_existing_shim_after` MUST return `ShimReattachOutcome::Attached` (NEVER hanging
    ///   or misclassifying the live shim as `ConfirmedDead`).
    /// - R18-05: `DispatchedPromptLog` retains unacknowledged records separately beyond the 4,096
    ///   `AttachAck` snapshot, `ShimClient::query_dispatched_prompts` resolves an unacked key even
    ///   after 4,100 subsequent keys truncate the snapshot, and `ShimClient::ack_dispatched_prompts`
    ///   reclaims unacked entries cleanly into a bounded dedup LRU.
    #[cfg(unix)]
    #[tokio::test]
    async fn r18_01_and_r18_05_saturated_256_channel_handshake_and_unacked_query_ack_reclaim() {
        // Part 1 (R18-05 unit): Unacked retention separate from snapshot + bounded acked dedup LRU.
        {
            let mut log = DispatchedPromptLog::with_capacities(4, 16, 8);
            log.record(DispatchedPromptRecord {
                message_id: "u_r18_b".into(),
                turn_id: Some("t_b".into()),
                dispatched_after_seq: 3,
            });
            for idx in 1..=10u64 {
                log.record(DispatchedPromptRecord {
                    message_id: format!("u_r18_pad_{idx}"),
                    turn_id: None,
                    dispatched_after_seq: 3 + idx,
                });
            }
            let snap = log.snapshot();
            assert_eq!(snap.records.len(), 4);
            assert!(snap.truncated);
            assert!(!snap.records.iter().any(|r| r.message_id == "u_r18_b"));
            assert_eq!(log.unacked_len(), 11);

            let q = log.query(&["u_r18_b".into()]);
            assert_eq!(q.records.len(), 1);
            assert_eq!(q.records[0].message_id, "u_r18_b");
            assert_eq!(q.records[0].dispatched_after_seq, 3);

            let all_ids: Vec<String> = std::iter::once("u_r18_b".to_string())
                .chain((1..=10).map(|i| format!("u_r18_pad_{i}")))
                .collect();
            log.acknowledge(&all_ids);
            assert_eq!(log.unacked_len(), 0, "ack must reclaim all unacked records");
            assert!(
                log.acked_dedup_len() <= 8,
                "acked dedup LRU must remain strictly bounded at capacity"
            );
        }

        // Part 2 (R18-01 + R18-05 live stdio shim):
        let unique_suffix = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let tmp = std::env::temp_dir().join(format!(
            "o_r18_s_{}_{}",
            std::process::id(),
            unique_suffix % 100_000_000
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock = tmp.join("r18.sock");
        let gate = tmp.join("pause_stdin");
        let log_path = tmp.join("child.log");
        let script = tmp.join("r18_child.py");
        std::fs::write(
            &script,
            r#"import os, pathlib, select, sys, time
gate = pathlib.Path(sys.argv[1])
log_path = pathlib.Path(sys.argv[2])
sys.stdout.write("READY\n")
sys.stdout.flush()
while True:
    while gate.exists():
        time.sleep(0.02)
    r, _, _ = select.select([sys.stdin], [], [], 0.02)
    if not r:
        continue
    if gate.exists():
        continue
    line = sys.stdin.readline()
    if not line:
        break
    s = line.strip()
    if s.startswith("KEEP:"):
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(s + "\n")
            fh.flush()
            os.fsync(fh.fileno())
"#,
        )
        .expect("write script");

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r18_live".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                script.to_string_lossy().to_string(),
                gate.to_string_lossy().to_string(),
                log_path.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_bg, spec).await;
        });
        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(sock.exists());

        // Write stable key `u_r18_live_b` (unacked) and verify child receives it once.
        let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("c1");
        c1.write_stdin_line_idempotent(
            "KEEP:PROMPT_B",
            Some("u_r18_live_b".into()),
            Some("t_live_b".into()),
        )
        .await
        .expect("write B");

        // Now pause child stdin, block `child_stdin.write_all` with 512 KB, AND push 300 short
        // lines from an independent sender task to completely saturate the 256-slot `in_tx` channel!
        std::fs::write(&gate, "1").expect("pause");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let sat_sock = sock.clone();
        let sat_task = tokio::spawn(async move {
            if let Ok(sat_c) =
                ShimClient::connect_with_cursor(&sat_sock, Some(u64::MAX), false).await
            {
                let _ = sat_c.write_stdin_line("P".repeat(512_000)).await;
                for idx in 0..300 {
                    if sat_c
                        .write_stdin_line(format!("SHORT_{idx}"))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        });
        tokio::time::sleep(Duration::from_millis(120)).await;

        // R18-01: Unified 150ms server deadline MUST return `AttachAck { prompt_tracking: false }`
        // well under 700ms and `reattach_existing_shim_after` MUST return `Attached` (NOT dead!).
        let t0 = tokio::time::Instant::now();
        let probe = ShimClient::query_reattach_state(&sock)
            .await
            .expect("probe while 256-slot channel saturated");
        let probe_elapsed = t0.elapsed();
        assert!(
            probe_elapsed < Duration::from_millis(750),
            "R18-01: saturated handshake must bound latency near 150ms, took {probe_elapsed:?}"
        );
        assert!(probe.latest_seq.is_some());
        assert!(!probe.prompt_tracking);

        let reattach = reattach_existing_shim_after(&sock, Some(1)).await;
        assert!(
            matches!(reattach, ShimReattachOutcome::Attached(_)),
            "R18-01: saturated live shim MUST attach cleanly rather than returning ConfirmedDead"
        );
        drop(reattach);

        // Drain pipe and verify `prompt_tracking` recovers to `true`.
        let _ = std::fs::remove_file(&gate);
        sat_task.abort();
        let mut recovered = false;
        for _ in 0..80 {
            if let Ok(st) = ShimClient::query_reattach_state(&sock).await
                && st.prompt_tracking
            {
                recovered = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        assert!(
            recovered,
            "R18-01: shim must recover prompt_tracking=true after drain"
        );

        // R18-05: Write 4,100 distinct keys over production `write_stdin_line_idempotent` while
        // `u_r18_live_b` remains unacked.
        for idx in 1..=4100u32 {
            c1.write_stdin_line_idempotent("NOOP", Some(format!("u_r18_flood_{idx}")), None)
                .await
                .expect("flood key");
        }
        let flooded_state = ShimClient::query_reattach_state(&sock)
            .await
            .expect("flooded state");
        assert!(flooded_state.prompt_tracking);
        assert!(flooded_state.tracking_truncated);
        assert_eq!(flooded_state.dispatched_prompts.len(), 4096);
        assert!(
            !flooded_state
                .dispatched_prompts
                .iter()
                .any(|r| r.message_id == "u_r18_live_b"),
            "R18-05 setup: B must have aged out of the 4096 AttachAck snapshot"
        );

        // Exact query MUST still find unacked `u_r18_live_b`!
        let exact = ShimClient::query_dispatched_prompts(&sock, &["u_r18_live_b".into()])
            .await
            .expect("query unacked B");
        assert!(exact.prompt_tracking);
        assert_eq!(exact.dispatched_prompts.len(), 1);
        assert_eq!(exact.dispatched_prompts[0].message_id, "u_r18_live_b");

        // Ack `u_r18_live_b`, then retry duplicate write -> still strictly 1 child receipt!
        ShimClient::ack_dispatched_prompts(&sock, vec!["u_r18_live_b".into()])
            .await
            .expect("ack B");
        c1.write_stdin_line_idempotent(
            "KEEP:PROMPT_B",
            Some("u_r18_live_b".into()),
            Some("t_live_b".into()),
        )
        .await
        .expect("dup write B");
        let after_dup = ShimClient::query_reattach_state(&sock).await.expect("sync");
        assert!(after_dup.prompt_tracking);
        for _ in 0..50 {
            if std::fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains("KEEP:PROMPT_B")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let b_count = std::fs::read_to_string(&log_path)
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == "KEEP:PROMPT_B")
            .count();
        assert_eq!(
            b_count, 1,
            "R18-05: child must receive PROMPT_B strictly once"
        );

        let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("kill client");
        let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        drop(c1);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r22_01_03_05_broken_pipe_write_ledger_and_legacy_capability_gate() {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::atomic::AtomicUsize;

        let uniq = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let tmp = std::env::temp_dir().join(format!("o_r22_shim_{}_{uniq}", std::process::id()));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        // --- Part 1 (R22-05): Simulated pre-R22 baseline `5333c070` AttachAck omits capability
        // flags -> `write_stdin_line_confirmed_idempotent` MUST fail fast with
        // `WriteAckUnsupported` BEFORE writing a single byte!
        let legacy_sock = tmp.join("legacy.sock");
        let listener = ShimListener::bind(&legacy_sock).await.expect("bind legacy");
        let extra_writes = Arc::new(AtomicUsize::new(0));
        let extra_writes_bg = Arc::clone(&extra_writes);
        let legacy_srv = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            while let Ok(Some(raw)) = lines.next_line().await {
                if raw.contains("\"attach\"") {
                    // Exact pre-R22 baseline AttachAck wire payload (no write_stdin_ack_supported).
                    let ack = r#"{"type":"attach_ack","latest_seq":5,"earliest_buffered_seq":1,"dispatched_prompts":[],"prompt_tracking":true,"tracking_truncated":false}"#;
                    let _ = wh.write_all(format!("{ack}\n").as_bytes()).await;
                    let _ = wh.flush().await;
                } else {
                    extra_writes_bg.fetch_add(1, Ordering::SeqCst);
                }
            }
        });
        let legacy_c = ShimClient::connect_with_cursor(&legacy_sock, Some(0), false)
            .await
            .expect("connect legacy");
        assert!(!legacy_c.supports_write_stdin_ack());
        assert!(!legacy_c.supports_write_idempotency());
        let t0 = tokio::time::Instant::now();
        let legacy_res = legacy_c
            .write_stdin_line_confirmed_idempotent(
                "SHOULD_NEVER_WRITE",
                Some("perm:p_legacy".into()),
                None,
                Some("deny".into()),
                Duration::from_secs(4),
            )
            .await;
        assert!(
            matches!(legacy_res, Err(ShimError::WriteAckUnsupported(_))),
            "R22-05: expected WriteAckUnsupported, got {legacy_res:?}"
        );
        assert!(
            t0.elapsed() < Duration::from_millis(500),
            "R22-05: capability mismatch must fail fast without hanging 4s"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(
            extra_writes.load(Ordering::SeqCst),
            0,
            "R22-05: must send ZERO bytes to pre-R22 shim when WriteStdinAck is unsupported"
        );
        drop(legacy_c);
        let _ = tokio::time::timeout(Duration::from_secs(2), legacy_srv).await;

        // --- Part 2 & 3 (R22-03 + R22-01): Real stdio shim with Python child that pauses stdin,
        // then unblocks to verify `InFlight`/`Delivered` exact-once ledger, then closes stdin to
        // verify `ConfirmedWriteFailed` + `QueryDispatched == 0`.
        let gate_unblock = tmp.join("unblock");
        let gate_close_stdin = tmp.join("close_stdin");
        let stdin_closed_marker = tmp.join("stdin_closed");
        let child_log = tmp.join("child.log");
        let script = tmp.join("peer.py");
        std::fs::write(
            &script,
            format!(
                r#"#!/usr/bin/env python3
import os, sys, time
unblock = {unblock:?}
close_gate = {close_gate:?}
closed_mark = {closed_mark:?}
log_path = {log_path:?}
print("READY", flush=True)
while not os.path.exists(unblock):
    time.sleep(0.02)
for line in sys.stdin:
    s = line.strip()
    if s.startswith("PERM_") or s.startswith("PROMPT_"):
        with open(log_path, "a") as f:
            f.write(s + "\n")
            f.flush()
    if os.path.exists(close_gate):
        break
os.close(0)
with open(closed_mark, "w") as f:
    f.write("closed\n")
    f.flush()
for _ in range(200):
    time.sleep(0.05)
"#,
                unblock = gate_unblock.to_string_lossy(),
                close_gate = gate_close_stdin.to_string_lossy(),
                closed_mark = stdin_closed_marker.to_string_lossy(),
                log_path = child_log.to_string_lossy(),
            ),
        )
        .expect("write peer");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).expect("chmod");

        let sock = tmp.join("real.sock");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r22_shim_unit".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec!["-u".into(), script.to_string_lossy().to_string()],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_bg = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_bg, spec).await;
        });
        for _ in 0..100 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("connect real shim");
        assert!(c.supports_write_stdin_ack());
        assert!(c.supports_write_idempotency());
        // Wait for READY so child is running and paused before reading stdin.
        let _ = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
            .await
            .expect("ready");

        // Fill kernel pipe buffer (> 256 KiB) so the next confirmed write blocks inside
        // `child_stdin.write_all` while child is paused.
        let filler = "X".repeat(32 * 1024);
        for _ in 0..10 {
            c.write_stdin_line(filler.clone()).await.expect("filler");
        }
        tokio::time::sleep(Duration::from_millis(60)).await;

        // First confirmed permission write times out at 250ms -> `WriteAckTimedOut`.
        let r1 = c
            .write_stdin_line_confirmed_idempotent(
                "PERM_REJECT_P1",
                Some("perm:p_r22_03".into()),
                None,
                Some("deny".into()),
                Duration::from_millis(250),
            )
            .await;
        assert!(
            matches!(r1, Err(ShimError::WriteAckTimedOut(_))),
            "R22-03: paused pipe write must time out cleanly, got {r1:?}"
        );

        // Non-blocking QueryWriteStatus while still paused -> `InFlight { meta: Some("deny") }`.
        let st_inflight = ShimClient::query_write_status(&sock, &["perm:p_r22_03".into()])
            .await
            .expect("query inflight");
        assert!(st_inflight.supported);
        assert_eq!(st_inflight.entries.len(), 1);
        assert_eq!(
            st_inflight.entries[0].status,
            ShimWriteStatus::InFlight {
                meta: Some("deny".into())
            }
        );

        // Second call with the same idempotency key attaches to `InFlight` (no duplicate write!),
        // then completes once child unblocks reading stdin.
        let sock_c2 = sock.clone();
        let retry_task = tokio::spawn(async move {
            let c2 = ShimClient::connect_with_cursor(&sock_c2, Some(u64::MAX), false)
                .await
                .expect("c2");
            c2.write_stdin_line_confirmed_idempotent(
                "PERM_REJECT_P1",
                Some("perm:p_r22_03".into()),
                None,
                Some("deny".into()),
                Duration::from_secs(5),
            )
            .await
        });
        tokio::time::sleep(Duration::from_millis(80)).await;
        std::fs::write(&gate_unblock, "go\n").expect("unblock");
        let _r2 = retry_task.await.expect("join").expect("r2 ok");

        // QueryWriteStatus now reports `Delivered { meta: Some("deny") }`.
        let st_del = ShimClient::query_write_status(&sock, &["perm:p_r22_03".into()])
            .await
            .expect("query delivered");
        assert!(st_del.supported);
        assert!(
            matches!(
                &st_del.entries[0].status,
                ShimWriteStatus::Delivered { meta: Some(m), .. } if m == "deny"
            ),
            "expected Delivered(deny), got {:?}",
            st_del.entries[0].status
        );

        // Third call after delivery immediately returns `Ok(true)` without writing again.
        let r3 = c
            .write_stdin_line_confirmed_idempotent(
                "PERM_REJECT_P1",
                Some("perm:p_r22_03".into()),
                None,
                Some("deny".into()),
                Duration::from_secs(2),
            )
            .await
            .expect("r3 ok");
        assert!(r3);

        // Wait until the Python child finishes draining the 320 KiB filler prefix and appends
        // `PERM_REJECT_P1` to `child_log` before signalling `gate_close_stdin`.
        for _ in 0..100 {
            if std::fs::read_to_string(&child_log)
                .unwrap_or_default()
                .lines()
                .any(|l| l == "PERM_REJECT_P1")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        // Now ask child to close stdin (`os.close(0)`) and stay alive.
        std::fs::write(&gate_close_stdin, "close\n").expect("close gate");
        c.write_stdin_line("WAKE_TO_CLOSE").await.expect("wake");
        for _ in 0..100 {
            if stdin_closed_marker.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(stdin_closed_marker.exists(), "child must close stdin");

        // R22-01: Prompt write to alive shim with closed child stdin MUST fail with
        // `ConfirmedWriteFailed`, leave `QueryDispatched == 0`, and fail again on same-ID retry!
        let d1 = c
            .write_stdin_line_confirmed_idempotent(
                "PROMPT_D",
                Some("msg_d_r22_01".into()),
                Some("turn_d".into()),
                None,
                Duration::from_secs(2),
            )
            .await;
        assert!(
            matches!(d1, Err(ShimError::ConfirmedWriteFailed(_))),
            "R22-01: first broken-pipe prompt write must fail closed, got {d1:?}"
        );
        let qd = ShimClient::query_dispatched_prompts(&sock, &["msg_d_r22_01".into()])
            .await
            .expect("query dispatched");
        assert!(
            qd.dispatched_prompts.is_empty(),
            "R22-01: failed prompt write must NOT remain in DispatchedPromptLog, got {:?}",
            qd.dispatched_prompts
        );
        let d2 = c
            .write_stdin_line_confirmed_idempotent(
                "PROMPT_D",
                Some("msg_d_r22_01".into()),
                Some("turn_d".into()),
                None,
                Duration::from_secs(2),
            )
            .await;
        assert!(
            matches!(d2, Err(ShimError::ConfirmedWriteFailed(_))),
            "R22-01: same-ID retry on broken pipe must still return ConfirmedWriteFailed, got {d2:?}"
        );

        let log_txt = std::fs::read_to_string(&child_log).unwrap_or_default();
        assert_eq!(
            log_txt.lines().filter(|l| *l == "PERM_REJECT_P1").count(),
            1,
            "R22-03: child must receive PERM_REJECT_P1 strictly once, log={log_txt:?}"
        );
        assert_eq!(
            log_txt.lines().filter(|l| *l == "PROMPT_D").count(),
            0,
            "R22-01: child must receive PROMPT_D zero times"
        );

        let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("kill");
        let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        drop(c);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// R25-01 & R25-03 regression:
    /// 1. In-band `QueryWriteStatus` over an already-attached `ShimClient` UDS succeeds even when
    ///    the socket path on disk is temporarily renamed/removed (`!sock.exists()`), returning
    ///    authoritative `InFlight` and `Delivered { dispatched_after_seq }`.
    /// 2. Two-phase NDJSON writes (`body` -> biased `child_stdout` barrier -> `b'\n'` + `flush`)
    ///    ensure 512 KiB and 128 KiB prompts blocked mid-write capture mid-backpressure prior-turn
    ///    stdout frames (`dispatched_after_seq == mid_frame_seq`), while small fast-reply prompts
    ///    capture the pre-reply boundary (`dispatched_after_seq < fast_reply_seq`).
    #[cfg(unix)]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn r25_01_and_r25_03_in_band_write_status_and_two_phase_ndjson_large_payload() {
        let uniq = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
            % 100_000_000;
        let tmp = std::env::temp_dir().join(format!("o_r25_shim_{}_{}", std::process::id(), uniq));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let ctrl = tmp.join("ctrl");
        std::fs::create_dir_all(&ctrl).expect("mkdir ctrl");
        let peer = tmp.join("r25_shim_peer.py");
        std::fs::write(
            &peer,
            r#"import os, select, sys, time, json

ctrl = sys.argv[1]
log_path = os.path.join(ctrl, "seen.log")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

send({"ev": "boot"})
buf = b""
while True:
    if os.path.exists(os.path.join(ctrl, "pause")):
        with open(os.path.join(ctrl, "paused"), "w") as f:
            f.write("1")
        while os.path.exists(os.path.join(ctrl, "pause")):
            emit_f = os.path.join(ctrl, "emit_prior")
            if os.path.exists(emit_f):
                tag = open(emit_f).read().strip() or "prior"
                os.remove(emit_f)
                send({"ev": "prior_turn_frame", "tag": tag})
                with open(os.path.join(ctrl, f"emitted_{tag}"), "w") as ef:
                    ef.write("1")
            time.sleep(0.01)
        continue
    if b"\n" not in buf:
        r, _, _ = select.select([0], [], [], 0.01)
        if not r:
            continue
        chunk = os.read(0, 65536)
        if not chunk:
            break
        buf += chunk
        continue
    raw_line, buf = buf.split(b"\n", 1)
    line = raw_line.decode("utf-8").strip()
    if not line:
        continue
    msg = json.loads(line)
    kind = msg.get("kind", "")
    with open(log_path, "a") as lf:
        lf.write(kind + "\n")
    if kind == "fast_small":
        send({"ev": "fast_reply", "kind": kind})
    else:
        send({"ev": "ack", "kind": kind})
"#,
        )
        .expect("write peer");

        let sock = tmp.join("s.sock");
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r25_shim".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                peer.to_string_lossy().to_string(),
                ctrl.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_srv = sock.clone();
        let shim_task = tokio::spawn(async move {
            let _ = run_shim(&sock_srv, spec).await;
        });
        let dl = tokio::time::Instant::now() + Duration::from_secs(5);
        while !sock.exists() && tokio::time::Instant::now() < dl {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(sock.exists());

        let mut c = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("connect");
        assert!(c.supports_write_idempotency());
        // Wait for boot frame (seq 1).
        let boot_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
            .await
            .expect("boot timeout")
            .expect("boot frame");
        assert_eq!(boot_f.seq(), Some(1));

        // 1. R25-03 (512 KiB) + R25-01 (rename socket aside while attached!).
        std::fs::write(ctrl.join("pause"), "1").expect("pause");
        let dl_p = tokio::time::Instant::now() + Duration::from_secs(3);
        while !ctrl.join("paused").exists() && tokio::time::Instant::now() < dl_p {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert!(ctrl.join("paused").exists());

        // Move socket path aside on disk while keeping `c` alive!
        let sock_moved = tmp.join("s.sock.moved");
        std::fs::rename(&sock, &sock_moved).expect("rename sock aside");
        assert!(!sock.exists());

        let big_512 = serde_json::json!({
            "kind": "big_512k",
            "pad": "X".repeat(512 * 1024),
        })
        .to_string();
        let res_512 = c
            .write_stdin_line_confirmed_idempotent(
                big_512,
                Some("k_512".into()),
                Some("t_512".into()),
                None,
                Duration::from_millis(250),
            )
            .await;
        assert!(
            matches!(res_512, Err(ShimError::WriteAckTimedOut(_))),
            "R25-03: 512 KiB write must block on pipe backpressure and time out, got {res_512:?}"
        );

        // In-band query while socket path is missing on disk MUST report `InFlight`!
        let q_inf = c
            .query_write_status_in_band(&["k_512".into()], Duration::from_secs(2))
            .await
            .expect("in-band inflight");
        assert!(q_inf.supported);
        assert!(
            matches!(
                q_inf.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::InFlight { .. })
            ),
            "R25-01: in-band query must return InFlight while socket path moved, got {:?}",
            q_inf.entries
        );

        // Emit prior-turn frame 2 while 512 KiB body is blocked mid-write (peer still has 0 receipts).
        std::fs::write(ctrl.join("emit_prior"), "p512").expect("emit prior");
        let prior_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
            .await
            .expect("prior frame timeout")
            .expect("prior frame");
        assert_eq!(prior_f.seq(), Some(2));
        assert!(
            std::fs::read_to_string(ctrl.join("seen.log"))
                .unwrap_or_default()
                .is_empty(),
            "peer must have 0 receipts while 512 KiB write blocked"
        );

        // Unpause -> 512 KiB finishes, peer emits ack frame 3.
        let _ = std::fs::remove_file(ctrl.join("paused"));
        let _ = std::fs::remove_file(ctrl.join("pause"));
        let ack_512 = tokio::time::timeout(Duration::from_secs(5), c.rx.recv())
            .await
            .expect("ack 512 timeout")
            .expect("ack 512 frame");
        assert_eq!(ack_512.seq(), Some(3));

        // In-band query (still with `!sock.exists()`!) MUST report Delivered with
        // `dispatched_after_seq == Some(2)` (strictly >= prior-turn frame 2 and < reply frame 3)!
        let q_del = c
            .query_write_status_in_band(&["k_512".into()], Duration::from_secs(2))
            .await
            .expect("in-band delivered");
        assert!(q_del.supported);
        assert!(
            matches!(
                q_del.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(2),
                    ..
                })
            ),
            "R25-01/R25-03: 512 KiB write must record dispatched_after_seq == 2 via in-band query, got {:?}",
            q_del.entries
        );

        // 2. R25-03 (128 KiB blocked mid-write).
        std::fs::write(ctrl.join("pause"), "1").expect("pause 128");
        let dl_p2 = tokio::time::Instant::now() + Duration::from_secs(3);
        while !ctrl.join("paused").exists() && tokio::time::Instant::now() < dl_p2 {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        let big_128 = serde_json::json!({
            "kind": "big_128k",
            "pad": "Y".repeat(128 * 1024),
        })
        .to_string();
        let res_128 = c
            .write_stdin_line_confirmed_idempotent(
                big_128,
                Some("k_128".into()),
                Some("t_128".into()),
                None,
                Duration::from_millis(250),
            )
            .await;
        assert!(matches!(res_128, Err(ShimError::WriteAckTimedOut(_))));
        std::fs::write(ctrl.join("emit_prior"), "p128").expect("emit prior 128");
        let prior_128 = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
            .await
            .expect("prior 128 timeout")
            .expect("prior 128 frame");
        assert_eq!(prior_128.seq(), Some(4));
        let _ = std::fs::remove_file(ctrl.join("paused"));
        let _ = std::fs::remove_file(ctrl.join("pause"));
        let ack_128 = tokio::time::timeout(Duration::from_secs(5), c.rx.recv())
            .await
            .expect("ack 128 timeout")
            .expect("ack 128 frame");
        assert_eq!(ack_128.seq(), Some(5));
        let q_128 = c
            .query_write_status_in_band(&["k_128".into()], Duration::from_secs(2))
            .await
            .expect("in-band 128");
        assert!(
            matches!(
                q_128.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(4),
                    ..
                })
            ),
            "R25-03: 128 KiB write must record dispatched_after_seq == 4, got {:?}",
            q_128.entries
        );

        // 3. Fast-reply small-payload control: peer replies immediately on `\n` -> reply seq 6 > after_seq 5!
        let small = serde_json::json!({"kind": "fast_small"}).to_string();
        c.write_stdin_line_confirmed_idempotent(
            small,
            Some("k_fast".into()),
            Some("t_fast".into()),
            None,
            Duration::from_secs(2),
        )
        .await
        .expect("fast write");
        let fast_f = tokio::time::timeout(Duration::from_secs(3), c.rx.recv())
            .await
            .expect("fast reply timeout")
            .expect("fast reply frame");
        assert_eq!(fast_f.seq(), Some(6));
        let q_fast = c
            .query_write_status_in_band(&["k_fast".into()], Duration::from_secs(2))
            .await
            .expect("in-band fast");
        assert!(
            matches!(
                q_fast.entries.first().map(|e| &e.status),
                Some(ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(5),
                    ..
                })
            ),
            "R25-03 fast-reply control: dispatched_after_seq must be 5 (< reply seq 6), got {:?}",
            q_fast.entries
        );

        // Restore socket path and clean up shim.
        std::fs::rename(&sock_moved, &sock).expect("restore sock");
        let mut ck = ShimClient::connect_with_cursor(&sock, Some(u64::MAX), false)
            .await
            .expect("kill");
        let _ = ck.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        drop(c);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r39_02_control_write_id_dedup_0600_ledger_and_attach_ack() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit-shim-r39-02-{}",
            generate_shim_session_marker()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let sock = tmp.join("ctrl.sock");
        let recv_log = tmp.join("recv.log");
        let py = r#"
import sys, json
log_path = sys.argv[1]
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    with open(log_path, "a") as f:
        f.write(raw + "\n")
    obj = json.loads(raw)
    if obj.get("method") == "die":
        sys.exit(0)
    print(json.dumps({"ack": obj.get("id")}), flush=True)
"#;
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r39_02_ctrl".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec![
                "-u".into(),
                "-c".into(),
                py.into(),
                recv_log.to_string_lossy().to_string(),
            ],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_srv = sock.clone();
        let shim_task = tokio::spawn(async move { run_shim(&sock_srv, spec).await });
        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let mut c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("attach 1");
        assert!(c1.supports_control_tracking());
        assert!(c1.dispatched_control_ids().is_empty());
        let inst_id = c1.shim_instance_id().expect("shim_instance_id").to_string();

        let ctrl_key = format!("ctrl:{inst_id}:op1:0:n:4");
        let line = r#"{"jsonrpc":"2.0","id":4,"method":"session/set_model"}"#;
        let dup1 = c1
            .write_control_line_confirmed(&ctrl_key, line, Duration::from_secs(3))
            .await
            .expect("write 1");
        assert!(!dup1, "first physical control write must not be dup");
        let _ = tokio::time::timeout(Duration::from_secs(3), c1.rx.recv())
            .await
            .expect("reply 1");

        // Second write with identical `control_write_id` must deduplicate at shim without touching child_stdin!
        let dup2 = c1
            .write_control_line_confirmed(&ctrl_key, line, Duration::from_secs(3))
            .await
            .expect("write 2");
        assert!(
            dup2,
            "second write with same control_write_id must report already_delivered"
        );

        // Verify 0600 sidecar exists during shim lifetime and contains the control_write_id.
        let sidecar = control_write_ledger_file_path(&tmp, &inst_id);
        let meta = std::fs::metadata(&sidecar).expect("0600 sidecar must exist");
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        let content = std::fs::read_to_string(&sidecar).expect("read sidecar");
        assert!(content.lines().any(|l| l == ctrl_key));

        // Reattach must expose `dispatched_control_ids` with `ctrl_key`, and NOT pollute `dispatched_prompts`!
        let state = ShimClient::query_reattach_state(&sock)
            .await
            .expect("reattach state");
        assert!(state.control_tracking);
        assert!(state.dispatched_prompts.is_empty());
        assert_eq!(state.dispatched_control_ids, vec![ctrl_key.clone()]);

        // Verify child physically received the control request EXACTLY ONCE.
        let received: Vec<String> = std::fs::read_to_string(&recv_log)
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect();
        assert_eq!(
            received.len(),
            1,
            "child must receive control write exactly once"
        );

        // Clean shutdown removes the 0600 sidecar cleanly.
        let _ = c1.kill_and_wait(Duration::from_secs(3)).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        assert!(!sidecar.exists(), "sidecar must be removed when shim exits");
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r40_01_03_disk_ledger_eviction_and_control_response_persistence() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit-shim-r40-01-03-{}",
            generate_shim_session_marker()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        // Part A (`R40-01` unit): Evict beyond 65,536 memory window -> disk fallback still finds
        // evicted key (`Delivered`), proves absent key (`NotDelivered`), and fails closed (`Unknown`)
        // when disk file becomes unreadable (`chmod 000`)!
        {
            let ledger_path = control_write_ledger_file_path(&tmp, "shinst_evict40");
            let mut cledg = ControlWriteDiskLedger::new(Some(ledger_path.clone()));
            cledg.max_entries = 8;
            let k0 = "ctrl:shinst_evict40:op0:0:n:3";
            cledg.record_delivered(k0);
            for i in 1..=12 {
                cledg.record_delivered(&format!("ctrl:shinst_evict40:pad:{i}:n:{}", 100 + i));
            }
            assert!(cledg.evicted, "must have evicted k0 from bounded memory");
            assert!(!cledg.keys.contains(k0), "k0 must be evicted from RAM set");
            assert_eq!(
                cledg.lookup(k0),
                ControlDiskLookup::Found,
                "R40-01: evicted k0 MUST be found in 0600 disk ledger"
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_evict40:never:0:n:999"),
                ControlDiskLookup::NotFoundAuthoritative,
                "R40-01: genuinely unsent key MUST return NotFoundAuthoritative"
            );
            let wledg = WriteIdempotencyLedger::default();
            let dlog = DispatchedPromptLog::default();
            let q = wledg.query_with_control(
                &[k0.to_string(), "ctrl:shinst_evict40:never:0:n:999".into()],
                &dlog,
                Some(&cledg),
            );
            assert!(matches!(q[0].status, ShimWriteStatus::Delivered { .. }));
            assert_eq!(q[1].status, ShimWriteStatus::NotDelivered);

            // chmod 000 on evicted disk ledger -> fail-closed `Unknown` (never `NotDelivered`!).
            std::fs::set_permissions(&ledger_path, std::fs::Permissions::from_mode(0o000))
                .expect("chmod 000");
            assert_eq!(
                cledg.lookup("ctrl:shinst_evict40:never:0:n:999"),
                ControlDiskLookup::Indeterminate
            );
            let q_err = wledg.query_with_control(
                &[k0.to_string(), "ctrl:shinst_evict40:never:0:n:999".into()],
                &dlog,
                Some(&cledg),
            );
            assert_eq!(q_err[0].status, ShimWriteStatus::Unknown);
            assert_eq!(q_err[1].status, ShimWriteStatus::Unknown);
            std::fs::set_permissions(&ledger_path, std::fs::Permissions::from_mode(0o600))
                .expect("restore 600");
        }

        // Part B (`R40-03`): Live shim persists real JSON-RPC control response across 290+ stderr
        // lines evicting it from the 256-frame ring AND survives clean `exit 0` until daemon prunes!
        let sock = tmp.join("resp.sock");
        let py = r#"
import sys, json, os
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    rid = msg.get("id")
    m = msg.get("method", "")
    if m == "session/set_model":
        print(json.dumps({"jsonrpc": "2.0", "id": rid, "result": {}}), flush=True)
        for i in range(290):
            sys.stderr.write(f"noise-stderr-{i}\n")
        sys.stderr.flush()
    elif m == "session/set_mode_fail_and_exit":
        print(json.dumps({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "refused40"}}), flush=True)
        os._exit(0)
"#;
        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "r40_03_resp".into(),
            mode: ShimMode::Stdio,
            program: "python3".into(),
            args: vec!["-u".into(), "-c".into(), py.into()],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let sock_srv = sock.clone();
        let shim_task = tokio::spawn(async move { run_shim(&sock_srv, spec).await });
        for _ in 0..80 {
            if sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let c1 = ShimClient::connect_with_cursor(&sock, Some(0), false)
            .await
            .expect("attach 1");
        let inst_id = c1.shim_instance_id().expect("inst").to_string();
        let cwid3 = format!("ctrl:{inst_id}:op3:0:n:3");
        let dup = c1
            .write_control_line_confirmed_with_rpc_key(
                &cwid3,
                Some("n:3"),
                r#"{"jsonrpc":"2.0","id":3,"method":"session/set_model","params":{"modelId":"m40"}}"#,
                Duration::from_secs(3),
            )
            .await
            .expect("write rpc 3");
        assert!(!dup);
        drop(c1);

        // Wait until ring has evicted frame 1 (290 stderr lines -> earliest_buffered_seq > 1).
        let dl = tokio::time::Instant::now() + Duration::from_secs(5);
        let c2 = loop {
            let cli = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("reattach");
            if cli.earliest_buffered_seq() > 1 {
                break cli;
            }
            drop(cli);
            assert!(
                tokio::time::Instant::now() < dl,
                "ring did not evict frame 1"
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        };
        let q_resp = c2
            .query_control_responses_in_band(&["n:3".into()], Duration::from_secs(2))
            .await
            .expect("query control responses");
        assert!(q_resp.supported && !q_resp.ledger_error);
        assert_eq!(q_resp.responses.len(), 1);
        assert_eq!(q_resp.responses[0].control_rpc_key, "n:3");
        assert_eq!(q_resp.responses[0].frame_seq, 1);
        assert_eq!(
            extract_control_rpc_response_from_stdout_line(&q_resp.responses[0].raw_response_json),
            Some(("n:3".into(), None))
        );
        // Ack n:3 -> live shim reclaims it from disk!
        c2.ack_control_responses(&["n:3".into()])
            .await
            .expect("ack n:3");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let q_after_ack = c2
            .query_control_responses_in_band(&["n:3".into()], Duration::from_secs(2))
            .await
            .expect("query after ack");
        assert!(
            q_after_ack.responses.is_empty(),
            "acked response must be reclaimed"
        );

        // Now send rpc 4 that emits `-32602 / refused40` and immediately exits with code 0!
        let cwid4 = format!("ctrl:{inst_id}:op4:0:n:4");
        let _ = c2
            .write_control_line_confirmed_with_rpc_key(
                &cwid4,
                Some("n:4"),
                r#"{"jsonrpc":"2.0","id":4,"method":"session/set_mode_fail_and_exit"}"#,
                Duration::from_secs(3),
            )
            .await
            .expect("write rpc 4");
        drop(c2);
        let _ = tokio::time::timeout(Duration::from_secs(4), shim_task).await;

        // Even AFTER shim exited cleanly (code 0), 0600 control-response ledger MUST survive on disk!
        let files = list_control_response_ledger_files(&tmp, &inst_id).expect("list resp files");
        assert_eq!(
            files.len(),
            1,
            "R40-03: response ledger must survive child exit 0"
        );
        assert_eq!(
            std::fs::metadata(&files[0])
                .expect("meta")
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        let recs = read_control_response_ledger_file_strict(&files[0]).expect("read strict");
        assert_eq!(recs.len(), 1);
        assert_eq!(recs[0].control_rpc_key, "n:4");
        let parsed = extract_control_rpc_response_from_stdout_line(&recs[0].raw_response_json)
            .expect("parse refused40");
        assert_eq!(parsed.0, "n:4");
        assert!(
            parsed
                .1
                .as_deref()
                .is_some_and(|e| e.contains("-32602") && e.contains("refused40")),
            "expected -32602 / refused40, got {parsed:?}"
        );
        let mut ack_set = std::collections::HashSet::new();
        ack_set.insert("n:4".to_string());
        prune_control_response_ledger_file(&files[0], &ack_set).expect("prune");
        assert!(
            !files[0].exists(),
            "empty response ledger file must be deleted after prune"
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn r41_01_04_05_disk_ledger_witness_sealed_responses_and_ack() {
        use std::os::unix::fs::PermissionsExt as _;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_r41_shim_{}_{}",
            std::process::id(),
            generate_shim_session_marker()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        // (1) R41-01 + R42-01: ControlWriteDiskLedger in-memory witness (count + bytes + SHA-256)
        // gates BOTH positive and negative disk lookups!
        {
            let ledger_path = control_write_ledger_file_path(&tmp, "shinst_r41_01");
            let mut cledg = ControlWriteDiskLedger::new(Some(ledger_path.clone()));
            cledg.max_entries = 4;
            for i in 0..8 {
                cledg.record_delivered(&format!("ctrl:shinst_r41_01:op{i}:0:n:{i}"));
            }
            let orig_bytes = std::fs::read(&ledger_path).expect("read intact ledger");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Found
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
                ControlDiskLookup::NotFoundAuthoritative
            );

            // (a) Truncate to 0 bytes -> MUST return Indeterminate!
            std::fs::write(&ledger_path, b"").expect("truncate 0");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Indeterminate
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
                ControlDiskLookup::Indeterminate
            );

            // (b) Remove 1 complete record (op0) -> MUST return Indeterminate for BOTH op0 and op1!
            let orig_str = String::from_utf8(orig_bytes.clone()).expect("utf8");
            let without_op0: String = orig_str
                .lines()
                .filter(|l| !l.contains(":op0:"))
                .map(|l| format!("{l}\n"))
                .collect();
            std::fs::write(&ledger_path, without_op0.as_bytes()).expect("drop op0");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Indeterminate
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op1:0:n:1"),
                ControlDiskLookup::Indeterminate
            );

            // (c) R42-01: Flip 1 byte in ANOTHER evicted record (op1 -> opZ) -> querying the
            // untouched evicted op0 MUST ALSO return Indeterminate (NEVER Found), AND querying the
            // forged unsent key `opZ` MUST return Indeterminate (NEVER Found)!
            let mut tampered_other = orig_bytes.clone();
            let pos1 = orig_str.find("op1").expect("op1");
            tampered_other[pos1 + 2] = b'Z';
            std::fs::write(&ledger_path, &tampered_other).expect("tamper op1");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Indeterminate,
                "R42-01: 1-byte flip in another record MUST return Indeterminate for untouched op0"
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:opZ:0:n:1"),
                ControlDiskLookup::Indeterminate,
                "R42-01: rewriting an evicted key into an unsent key MUST return Indeterminate (NEVER Found)"
            );

            // (d) R42-01: Truncate trailing newline of final line -> earlier op0 MUST return Indeterminate!
            let mut no_trailing_nl = orig_bytes.clone();
            no_trailing_nl.pop();
            std::fs::write(&ledger_path, &no_trailing_nl).expect("drop final nl");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Indeterminate,
                "R42-01: missing trailing newline on final line MUST return Indeterminate for earlier op0"
            );

            // Restore exact original bytes -> back to Found / NotFoundAuthoritative!
            std::fs::write(&ledger_path, &orig_bytes).expect("restore");
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:op0:0:n:0"),
                ControlDiskLookup::Found
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:opZ:0:n:1"),
                ControlDiskLookup::NotFoundAuthoritative
            );
            assert_eq!(
                cledg.lookup("ctrl:shinst_r41_01:never:0:n:999"),
                ControlDiskLookup::NotFoundAuthoritative
            );
        }

        // (2) R41-05 + R42-03: Single-file atomic self-sealed ControlResponseDiskLedger detects
        // 0-byte truncation, single-record deletion, missing trailing seal, 1-byte tamper, isolates
        // spills, AND leaves original 2-record file 100% intact if partial prune fails!
        {
            let sub = tmp.join("r42_resp_dir");
            std::fs::create_dir_all(&sub).expect("mkdir sub");
            let inst = "shinst_r41_05";
            let mut rledg = ControlResponseDiskLedger::new(inst.into(), Some(sub.clone()));
            rledg.register_control_rpc("n:3", "ctrl:shinst_r41_05:op1:0:n:3");
            rledg.register_control_rpc("n:4", "ctrl:shinst_r41_05:op2:0:n:4");
            rledg.maybe_capture_stdout_line(3, r#"{"jsonrpc":"2.0","id":3,"result":{}}"#);
            rledg.maybe_capture_stdout_line(4, r#"{"jsonrpc":"2.0","id":4,"result":{}}"#);
            let primary = control_response_ledger_file_path(&sub, inst);
            assert!(primary.exists());
            assert_eq!(
                std::fs::metadata(&primary).expect("m").permissions().mode() & 0o777,
                0o600
            );
            let orig = std::fs::read(&primary).expect("read orig");
            let recs = read_control_response_ledger_file_strict(&primary).expect("intact");
            assert_eq!(recs.len(), 2);

            // (a) R42-03: Fail partial prune (2 -> 1) by making parent dir read-only (0500) ->
            // MUST return Err AND leave original 2-record self-sealed file 100% intact!
            std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o500))
                .expect("chmod 500");
            let ack_one: std::collections::HashSet<String> = ["n:3".into()].into_iter().collect();
            assert!(
                prune_control_response_ledger_file(&primary, &ack_one).is_err(),
                "R42-03: partial prune under read-only dir must return Err"
            );
            std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o700))
                .expect("chmod 700");
            assert_eq!(
                std::fs::read(&primary).expect("still intact"),
                orig,
                "R42-03: failed partial prune MUST leave original 2-record self-sealed file byte-for-byte intact!"
            );
            let still_two = read_control_response_ledger_file_strict(&primary).expect("still 2");
            assert_eq!(still_two.len(), 2);

            // (b) Truncate existing primary to 0 bytes -> Err!
            std::fs::write(&primary, b"").expect("trunc 0");
            assert!(
                read_control_response_ledger_file_strict(&primary).is_err(),
                "R41-05: existing 0-byte ledger MUST fail closed"
            );
            // Writing a new response while primary is 0 bytes MUST spill without touching primary!
            rledg.register_control_rpc("n:5", "ctrl:shinst_r41_05:op3:0:n:5");
            rledg.maybe_capture_stdout_line(5, r#"{"jsonrpc":"2.0","id":5,"result":{}}"#);
            assert_eq!(std::fs::read(&primary).expect("still 0").len(), 0);
            let all_files = list_control_response_ledger_files(&sub, inst).expect("list");
            assert_eq!(all_files.len(), 2, "must have primary + 1 spill file");
            let spill_recs =
                read_control_response_ledger_file_strict(&all_files[1]).expect("spill valid");
            assert_eq!(spill_recs.len(), 1);
            assert_eq!(spill_recs[0].control_rpc_key, "n:5");

            // (c) Delete 1 complete record line while keeping seal -> self-seal rejects with Err!
            let orig_lines: Vec<&str> = std::str::from_utf8(&orig).expect("utf8").lines().collect();
            assert_eq!(orig_lines.len(), 3, "2 records + 1 trailing self-seal");
            let dropped_rec = format!("{}\n{}\n", orig_lines[0], orig_lines[2]);
            std::fs::write(&primary, dropped_rec.as_bytes()).expect("drop record 2");
            assert!(
                read_control_response_ledger_file_strict(&primary).is_err(),
                "R41-05/R42-03: deleting 1 complete record line MUST fail closed against self-seal"
            );

            // (d) Delete trailing seal line -> rejects with Err!
            let missing_seal = format!("{}\n{}\n", orig_lines[0], orig_lines[1]);
            std::fs::write(&primary, missing_seal.as_bytes()).expect("drop seal");
            assert!(
                read_control_response_ledger_file_strict(&primary).is_err(),
                "R42-03: missing trailing seal frame MUST fail closed"
            );

            // (e) Restore original bytes -> partial prune (2 -> 1) then final prune (1 -> deleted)!
            std::fs::write(&primary, &orig).expect("restore primary");
            prune_control_response_ledger_file(&primary, &ack_one).expect("partial prune ok");
            let after_one = read_control_response_ledger_file_strict(&primary).expect("1 left");
            assert_eq!(after_one.len(), 1);
            assert_eq!(after_one[0].control_rpc_key, "n:4");
            let ack_two: std::collections::HashSet<String> = ["n:4".into()].into_iter().collect();
            prune_control_response_ledger_file(&primary, &ack_two).expect("final prune primary");
            assert!(!primary.exists());
            let ack_spill: std::collections::HashSet<String> = ["n:5".into()].into_iter().collect();
            prune_control_response_ledger_file(&all_files[1], &ack_spill).expect("prune spill");
            assert!(
                !all_files[1].exists(),
                "R41-04/R42-03: spill file must be deleted after prune"
            );
        }

        // (3) R41-04: Confirmed `ack_control_responses_confirmed` returns Ok(true) and clears disk!
        {
            let py = tmp.join("r41_ack_peer.py");
            std::fs::write(
                &py,
                r#"import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    rid = msg.get("id")
    if rid is not None:
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}) + "\n")
        sys.stdout.flush()
"#,
            )
            .expect("write py");
            let sock = tmp.join("r41_ack.sock");
            let spec = ShimSpawnSpec {
                shim_id: "r41_ack".into(),
                mode: ShimMode::Stdio,
                program: "python3".into(),
                args: vec!["-u".into(), py.to_string_lossy().to_string()],
                cwd: tmp.clone(),
                env: HashMap::new(),
                cleanup_paths: Vec::new(),
                sandbox: None,
                egress_proxy_url: None,
            };
            let sock_c = sock.clone();
            let shim_task = tokio::spawn(async move {
                let _ = run_shim(&sock_c, spec).await;
            });
            let dl = tokio::time::Instant::now() + Duration::from_secs(4);
            while tokio::time::Instant::now() < dl && !sock.exists() {
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
            let c = ShimClient::connect_with_cursor(&sock, Some(0), false)
                .await
                .expect("connect");
            let inst_id = c.shim_instance_id().expect("inst").to_string();
            let cwid = format!("ctrl:{inst_id}:op1:0:n:7");
            c.write_control_line_confirmed_with_rpc_key(
                &cwid,
                Some("n:7"),
                r#"{"jsonrpc":"2.0","id":7,"method":"session/set_model"}"#,
                Duration::from_secs(3),
            )
            .await
            .expect("write");
            let dl_r = tokio::time::Instant::now() + Duration::from_secs(3);
            loop {
                let q = c
                    .query_control_responses_in_band(&[], Duration::from_secs(2))
                    .await
                    .expect("q");
                if q.responses.iter().any(|r| r.control_rpc_key == "n:7") {
                    break;
                }
                assert!(tokio::time::Instant::now() < dl_r);
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let acked = c
                .ack_control_responses_confirmed(&["n:7".into()], Duration::from_secs(2))
                .await
                .expect("ack confirmed");
            assert!(acked, "R41-04: confirmed ack must return Ok(true)");
            let primary = control_response_ledger_file_path(&tmp, &inst_id);
            assert!(
                !primary.exists(),
                "R41-04/R42-03: confirmed ack must delete self-sealed response ledger before replying"
            );
            let _ = c.kill().await;
            let _ = tokio::time::timeout(Duration::from_secs(3), shim_task).await;
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn r43_02_legacy_raw_jsonl_and_seal_upgrade_migration_and_orphan_fail_closed() {
        use std::os::unix::fs::PermissionsExt as _;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_r43_shim_{}_{}",
            std::process::id(),
            generate_shim_session_marker()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        let write_legacy_pair = |dir: &Path, inst: &str, recs: &[ShimControlResponseRecord]| {
            let primary = control_response_ledger_file_path(dir, inst);
            let seal_path = legacy_control_response_seal_path(&primary);
            let mut raw = String::new();
            for r in recs {
                raw.push_str(&serde_json::to_string(r).expect("ser rec"));
                raw.push('\n');
            }
            std::fs::write(&primary, raw.as_bytes()).expect("write raw");
            std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600 data");
            let seal_json = serde_json::json!({
                "version": 1,
                "record_count": recs.len() as u64,
                "byte_len": raw.len() as u64,
                "sha256": sha256_hex_bytes(raw.as_bytes()),
            })
            .to_string();
            std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write seal");
            std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600 seal");
            (primary, seal_path, raw.into_bytes())
        };

        let inst = "shinst_r43_02";
        let recs = vec![
            ShimControlResponseRecord {
                version: 1,
                shim_instance_id: inst.into(),
                control_write_id: format!("ctrl:{inst}:op43_1:0:n:4"),
                control_rpc_key: "n:4".into(),
                frame_seq: 4,
                raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
            },
            ShimControlResponseRecord {
                version: 1,
                shim_instance_id: inst.into(),
                control_write_id: format!("ctrl:{inst}:op43_2:0:n:5"),
                control_rpc_key: "n:5".into(),
                frame_seq: 5,
                raw_response_json: r#"{"jsonrpc":"2.0","id":5,"result":{}}"#.into(),
            },
        ];

        // (a) Orphaned legacy `.seal` (data temporarily moved aside) -> list discovers logical
        // path, strict read returns Err (fail-closed); restoring byte-identical data migrates
        // atomically to single-file self-sealed JSONL and deletes `.seal`!
        let (primary, seal_path, orig_raw) = write_legacy_pair(&tmp, inst, &recs);
        std::fs::remove_file(&primary).expect("move data away");
        let listed = list_control_response_ledger_files(&tmp, inst).expect("list orphan");
        assert_eq!(listed, vec![primary.clone()]);
        assert!(
            read_control_response_ledger_file_strict(&primary).is_err(),
            "R43-02: orphaned legacy .seal MUST fail closed"
        );
        // Restore byte-identical legacy data -> strict read verifies, migrates, removes .seal!
        std::fs::write(&primary, &orig_raw).expect("restore legacy data");
        std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
            .expect("chmod 600");
        let migrated =
            read_control_response_ledger_file_strict(&primary).expect("migrate legacy pair");
        assert_eq!(migrated.len(), 2);
        assert!(
            !seal_path.exists(),
            "R43-02: legacy .seal must be removed after atomic migration"
        );
        assert!(
            primary.exists(),
            "R43-02: migrated single-file self-sealed ledger must exist"
        );
        // Verify migrated file is valid single-file self-sealed JSONL on re-read & full prune!
        let reread = read_control_response_ledger_file_strict(&primary).expect("reread migrated");
        assert_eq!(reread.len(), 2);
        let ack_all: std::collections::HashSet<String> =
            ["n:4".into(), "n:5".into()].into_iter().collect();
        prune_control_response_ledger_file(&primary, &ack_all).expect("prune migrated");
        assert!(!primary.exists() && !seal_path.exists());

        // (b) Tampered legacy data against `.seal` OR mismatched instance binding -> Err fail-closed!
        let (primary2, seal_path2, mut bad_raw) = write_legacy_pair(&tmp, inst, &recs);
        let pos = bad_raw
            .windows(4)
            .position(|w| w == b"id\":4" || w == b"op43")
            .expect("pos");
        bad_raw[pos] ^= 0x01;
        std::fs::write(&primary2, &bad_raw).expect("tamper legacy");
        assert!(
            read_control_response_ledger_file_strict(&primary2).is_err(),
            "R43-02: tampered legacy pair must fail closed"
        );
        assert!(
            seal_path2.exists(),
            "R43-02: failed verification must leave legacy .seal untouched"
        );
        let _ = std::fs::remove_file(&primary2);
        let _ = std::fs::remove_file(&seal_path2);

        // (c) Mismatched physical shim_instance_id inside sealed legacy record -> Err fail-closed!
        let wrong_inst_recs = vec![ShimControlResponseRecord {
            version: 1,
            shim_instance_id: "shinst_OTHER".into(),
            control_write_id: "ctrl:shinst_OTHER:op43_1:0:n:4".into(),
            control_rpc_key: "n:4".into(),
            frame_seq: 4,
            raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
        }];
        let (primary3, seal_path3, _) = write_legacy_pair(&tmp, inst, &wrong_inst_recs);
        assert!(
            read_control_response_ledger_file_strict(&primary3).is_err(),
            "R43-02: mismatched physical instance binding in legacy pair must fail closed"
        );
        assert!(seal_path3.exists());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn r44_02_03_04_binding_prefix_count_and_seal_first_cleanup() {
        use std::os::unix::fs::PermissionsExt as _;

        #[cfg(target_os = "macos")]
        struct UchgGuard(PathBuf);
        #[cfg(target_os = "macos")]
        impl Drop for UchgGuard {
            fn drop(&mut self) {
                let _ = std::process::Command::new("chflags")
                    .args(["nouchg", &self.0.to_string_lossy()])
                    .status();
            }
        }

        let tmp = std::env::temp_dir().join(format!(
            "orbit_r44_shim_{}_{}",
            std::process::id(),
            generate_shim_session_marker()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        // (1) R44-02: `parse_control_write_id` strictly enforces canonical non-negative base-10
        // `sub_index` & non-empty segments, preserving colons inside `rpc_key` (`n:4`).
        assert_eq!(
            parse_control_write_id("ctrl:shinst_1:op1:0:n:4"),
            Some(("shinst_1".into(), "op1".into(), 0, "n:4".into()))
        );
        assert_eq!(
            parse_control_write_id("ctrl:shinst_1:op1:12:s:req:9"),
            Some(("shinst_1".into(), "op1".into(), 12, "s:req:9".into()))
        );
        for bad in [
            "",
            "bad:shinst_1:op1:0:n:4",
            "ctrl::op1:0:n:4",
            "ctrl:shinst_1::0:n:4",
            "ctrl:shinst_1:op1:-1:n:4",
            "ctrl:shinst_1:op1:+0:n:4",
            "ctrl:shinst_1:op1:abc:n:4",
            "ctrl:shinst_1:op1:0:",
        ] {
            assert_eq!(
                parse_control_write_id(bad),
                None,
                "R44-02: malformed control_write_id must be rejected: {bad:?}"
            );
        }

        let write_legacy_pair_with_seal =
            |dir: &Path,
             inst: &str,
             recs: &[ShimControlResponseRecord],
             seal_count: u64,
             seal_prefix_len: Option<usize>| {
                let primary = control_response_ledger_file_path(dir, inst);
                let seal_path = legacy_control_response_seal_path(&primary);
                let mut raw = String::new();
                for r in recs {
                    raw.push_str(&serde_json::to_string(r).expect("ser rec"));
                    raw.push('\n');
                }
                std::fs::write(&primary, raw.as_bytes()).expect("write raw");
                std::fs::set_permissions(&primary, std::fs::Permissions::from_mode(0o600))
                    .expect("chmod 600 data");
                let prefix_len = seal_prefix_len.unwrap_or(raw.len());
                let prefix = &raw.as_bytes()[..prefix_len];
                let seal_json = serde_json::json!({
                    "version": 1,
                    "record_count": seal_count,
                    "byte_len": prefix.len() as u64,
                    "sha256": sha256_hex_bytes(prefix),
                })
                .to_string();
                std::fs::write(&seal_path, format!("{seal_json}\n")).expect("write seal");
                std::fs::set_permissions(&seal_path, std::fs::Permissions::from_mode(0o600))
                    .expect("chmod 600 seal");
                (primary, seal_path, raw.into_bytes())
            };

        // (1b) R44-02: Validator rejection BEFORE legacy migration leaves BOTH raw data & `.seal`
        // untouched on disk!
        let inst_v = "shinst_r44_val";
        let valid_rec = vec![ShimControlResponseRecord {
            version: 1,
            shim_instance_id: inst_v.into(),
            control_write_id: format!("ctrl:{inst_v}:op44_1:0:n:4"),
            control_rpc_key: "n:4".into(),
            frame_seq: 4,
            raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
        }];
        let (p_val, s_val, orig_raw) =
            write_legacy_pair_with_seal(&tmp, inst_v, &valid_rec, 1, None);
        let rejected = read_control_response_ledger_file_strict_with_validator(&p_val, |_| {
            Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "simulated sqlite 6-tuple mismatch",
            ))
        });
        assert!(rejected.is_err());
        assert_eq!(
            std::fs::read(&p_val).expect("still raw"),
            orig_raw,
            "R44-02: failed validator MUST NOT migrate legacy raw file"
        );
        assert!(
            s_val.exists(),
            "R44-02: failed validator MUST leave legacy .seal intact"
        );
        let _ = std::fs::remove_file(&p_val);
        let _ = std::fs::remove_file(&s_val);

        // (2) R44-03: Forward-append legacy pair with 3 records where `.seal` hashes exact first 2
        // records (`prefix_records == 2`) but tampered `record_count = 1` MUST fail closed!
        let inst_fa = "shinst_r44_fa";
        let three_recs = vec![
            ShimControlResponseRecord {
                version: 1,
                shim_instance_id: inst_fa.into(),
                control_write_id: format!("ctrl:{inst_fa}:op44_a:0:n:4"),
                control_rpc_key: "n:4".into(),
                frame_seq: 4,
                raw_response_json: r#"{"jsonrpc":"2.0","id":4,"result":{}}"#.into(),
            },
            ShimControlResponseRecord {
                version: 1,
                shim_instance_id: inst_fa.into(),
                control_write_id: format!("ctrl:{inst_fa}:op44_b:0:n:5"),
                control_rpc_key: "n:5".into(),
                frame_seq: 5,
                raw_response_json: r#"{"jsonrpc":"2.0","id":5,"result":{}}"#.into(),
            },
            ShimControlResponseRecord {
                version: 1,
                shim_instance_id: inst_fa.into(),
                control_write_id: format!("ctrl:{inst_fa}:op44_c:0:n:6"),
                control_rpc_key: "n:6".into(),
                frame_seq: 6,
                raw_response_json: r#"{"jsonrpc":"2.0","id":6,"result":{}}"#.into(),
            },
        ];
        let prefix2_len = format!(
            "{}\n{}\n",
            serde_json::to_string(&three_recs[0]).expect("s0"),
            serde_json::to_string(&three_recs[1]).expect("s1")
        )
        .len();
        let (p_fa, s_fa, raw_fa) =
            write_legacy_pair_with_seal(&tmp, inst_fa, &three_recs, 1, Some(prefix2_len));
        assert!(
            read_control_response_ledger_file_strict(&p_fa).is_err(),
            "R44-03: tampered forward-append seal record_count=1 for 2-record prefix MUST fail closed"
        );
        assert_eq!(std::fs::read(&p_fa).expect("raw intact"), raw_fa);
        assert!(s_fa.exists());
        // Fix record_count=2 (healthy forward-append) -> migrates cleanly & returns all 3 records!
        let (p_fa2, s_fa2, _) =
            write_legacy_pair_with_seal(&tmp, inst_fa, &three_recs, 2, Some(prefix2_len));
        let ok3 = read_control_response_ledger_file_strict(&p_fa2).expect("healthy forward append");
        assert_eq!(ok3.len(), 3);
        assert!(!s_fa2.exists() && p_fa2.exists());
        let ack3: std::collections::HashSet<String> = ["n:4", "n:5", "n:6"]
            .into_iter()
            .map(str::to_string)
            .collect();
        prune_control_response_ledger_file(&p_fa2, &ack3).expect("prune 3");
        assert!(!p_fa2.exists() && !s_fa2.exists());

        // (3) R44-04: Temporary `.seal` unlink failure MUST NEVER delete data file before `.seal`!
        #[cfg(target_os = "macos")]
        {
            let inst_s4 = "shinst_r44_s4";
            let two_recs = &three_recs[..2]
                .iter()
                .map(|r| ShimControlResponseRecord {
                    shim_instance_id: inst_s4.into(),
                    control_write_id: r.control_write_id.replace(inst_fa, inst_s4),
                    ..r.clone()
                })
                .collect::<Vec<_>>();
            let (p_s4, s_s4, _) = write_legacy_pair_with_seal(&tmp, inst_s4, two_recs, 2, None);
            let st_lock = std::process::Command::new("chflags")
                .args(["uchg", &s_s4.to_string_lossy()])
                .status()
                .expect("chflags uchg");
            assert!(st_lock.success(), "chflags uchg failed");
            let guard = UchgGuard(s_s4.clone());

            // First read: migrates data to self-sealed JSONL, hits EPERM unlinking `.seal` -> Err!
            assert!(read_control_response_ledger_file_strict(&p_s4).is_err());
            assert!(p_s4.exists() && s_s4.exists());
            let self_sealed_bytes = std::fs::read(&p_s4).expect("read migrated");
            assert!(
                parse_control_response_jsonl_bytes(&p_s4, &self_sealed_bytes).is_ok(),
                "data file should now be valid self-sealed JSONL"
            );

            // Second read while `.seal` STILL unremovable: branch (1) MUST propagate Err (NEVER
            // swallow EPERM!) and empty cleanup MUST fail WITHOUT deleting `p_s4`!
            assert!(
                read_control_response_ledger_file_strict(&p_s4).is_err(),
                "R44-04: migration tail MUST propagate .seal unlink error"
            );
            assert!(
                write_self_sealed_control_response_ledger_0600(&p_s4, &[]).is_err(),
                "R44-04: empty cleanup MUST fail when legacy .seal cannot be removed"
            );
            assert!(
                p_s4.exists() && s_s4.exists(),
                "R44-04: data file MUST remain intact while legacy .seal cannot be deleted"
            );
            assert_eq!(
                std::fs::read(&p_s4).expect("still intact"),
                self_sealed_bytes
            );

            // Unlock `.seal` -> read succeeds & deletes `.seal`, prune deletes data cleanly!
            drop(guard);
            let recovered =
                read_control_response_ledger_file_strict(&p_s4).expect("recovered after unlock");
            assert_eq!(recovered.len(), 2);
            assert!(!s_s4.exists() && p_s4.exists());
            let ack2: std::collections::HashSet<String> =
                ["n:4".into(), "n:5".into()].into_iter().collect();
            prune_control_response_ledger_file(&p_s4, &ack2).expect("prune clean");
            assert!(!p_s4.exists() && !s_s4.exists());
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
