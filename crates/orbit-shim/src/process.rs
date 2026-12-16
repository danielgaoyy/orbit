//! Unified `pitfall_07`-safe process group spawn, reaping, signal delivery, and lifecycle helpers.
//!
//! Public helpers in this module enforce Unix process-group termination safety invariants without
//! `unsafe` code: `pid > 1` / `pgid > 1` checks and mandatory `--` option terminators before
//! negative `-<pgid>` arguments in `/bin/kill` (preventing `procps-ng` `kill(-1, ...)` misparsing).

#[cfg(unix)]
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::time::Duration;

use rand::RngCore;
use serde::{Deserialize, Serialize};
use tokio::process::Command;
use tokio::sync::{Notify, mpsc};

use crate::frame::ShimSpawnSpec;

pub(crate) const SHIM_SESSION_ENV_KEY: &str = "ORBIT_SHIM_SESSION_ID";

#[cfg(windows)]
const LAUNCH_ID: &str = "ORBIT_SHIM_LAUNCH_ID";
#[cfg(windows)]
const WIN_CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;
#[cfg(windows)]
pub(crate) const WIN_CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
#[cfg(windows)]
pub(crate) const WIN_CREATE_NO_WINDOW: u32 = 0x0800_0000;

static TEST_PARENT_PID_WATCHDOG: AtomicU32 = AtomicU32::new(0);

/// Enable an opt-in test watchdog so detached shims spawned by integration tests automatically
/// self-terminate if the test runner process exits or crashes (never enabled in production daemons).
pub fn set_test_parent_pid_watchdog(pid: Option<u32>) {
    TEST_PARENT_PID_WATCHDOG.store(pid.unwrap_or(0), Ordering::Relaxed);
}

pub(crate) fn generate_shim_session_marker() -> String {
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
pub(crate) struct ShimPidRecord {
    pub(crate) shim_pid: u32,
    #[cfg(windows)]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    shim_start_time: Option<u64>,
    #[cfg(windows)]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    launch_id: Option<String>,
    #[serde(default)]
    pub(crate) child_pid: Option<u32>,
    #[serde(default)]
    pub(crate) child_pgid: Option<u32>,
    #[serde(default)]
    pub(crate) session_marker: Option<String>,
}

/// Derive the `.pid` sidecar path corresponding to a shim `.sock` path.
pub fn pid_file_path(socket_path: &Path) -> PathBuf {
    socket_path.with_extension("pid")
}

pub(crate) fn write_pid_file(
    socket_path: &Path,
    shim_pid: u32,
    child_pid: Option<u32>,
    child_pgid: Option<u32>,
    session_marker: Option<&str>,
) {
    let rec = ShimPidRecord {
        shim_pid,
        #[cfg(windows)]
        launch_id: std::env::var(LAUNCH_ID).ok(),
        #[cfg(windows)]
        shim_start_time: process_snapshot(shim_pid).as_ref().and_then(|s| {
            s.process(sysinfo::Pid::from_u32(shim_pid))
                .map(sysinfo::Process::start_time)
        }),
        child_pid,
        child_pgid,
        session_marker: session_marker.map(str::to_string),
    };
    if let Ok(json) = serde_json::to_string(&rec) {
        let path = pid_file_path(socket_path);
        let _ = write_private_sidecar(&path, json.as_bytes());
    }
}

fn write_private_sidecar(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    crate::reject_if_symlink(path)?;
    let mut tmp = tempfile::NamedTempFile::new_in(path.parent().unwrap_or(Path::new(".")))?;
    crate::private::harden_new_file(tmp.path())?;
    tmp.write_all(bytes)?;
    let temp = tmp.into_temp_path();
    crate::atomic_replace_file(&temp, path)
}

pub(crate) fn read_pid_file(socket_path: &Path) -> Option<ShimPidRecord> {
    let path = pid_file_path(socket_path);
    crate::reject_if_symlink(&path).ok()?;
    let raw = std::fs::read_to_string(path).ok()?;
    serde_json::from_str::<ShimPidRecord>(&raw).ok()
}

/// Parse `tasklist /FI "PID eq <pid>" /NH /FO CSV` stdout to verify PID presence (and optional image prefix).
#[allow(dead_code)]
pub(crate) fn parse_windows_tasklist_csv_match(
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

#[cfg(unix)]
const UNIX_KILL_BINS: [&str; 3] = ["/bin/kill", "/usr/bin/kill", "kill"];

/// Build `pitfall_07`-safe `/bin/kill` arguments targeting a single PID (`pid > 1`, mandatory `--`).
#[cfg(unix)]
pub fn build_kill_pid_args(pid: u32, signal: &str) -> Option<[String; 4]> {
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

/// Build `pitfall_07`-safe `/bin/kill` arguments targeting a process group (`pgid > 1`, mandatory
/// `--` before `-<pgid>` so `procps-ng` `getopt_long` never misparses `-1xxxxxx` as `kill(-1)`).
#[cfg(unix)]
pub fn build_kill_pgid_args(pgid: u32, signal: &str) -> Option<[String; 4]> {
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

/// Synchronously deliver `signal` to a single Unix PID (`pid > 1`).
#[cfg(unix)]
pub fn signal_pid(pid: u32, signal: &str) {
    if let Some(args) = build_kill_pid_args(pid, signal) {
        run_unix_kill(args);
    }
}

/// Synchronously deliver `signal` to a Unix process group (`pgid > 1`, with `--` option terminator).
#[cfg(unix)]
pub fn signal_pid_group(pgid: u32, signal: &str) {
    if let Some(args) = build_kill_pgid_args(pgid, signal) {
        run_unix_kill(args);
    }
}

/// Async offloaded variant of [`signal_pid_group`] that runs `/bin/kill` on the blocking pool.
#[cfg(unix)]
pub async fn signal_pid_group_async(pgid: u32, signal: &'static str) {
    let _ = tokio::task::spawn_blocking(move || signal_pid_group(pgid, signal)).await;
}

#[cfg(unix)]
pub(crate) fn is_orbit_shim_process(pid: u32, socket_path: &Path) -> bool {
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
pub fn kill_process_tree_sync(pid: u32) {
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
pub async fn kill_process_tree_async(pid: u32) {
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

/// Destructive cleanup requires a successful process enumeration. If the caller
/// itself is missing, treat the result as inconclusive and preserve the profile.
#[cfg(windows)]
pub fn windows_pid_confirmed_absent(pid: u32) -> bool {
    use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System};
    let Ok(mut system) = System::new() else {
        return false;
    };
    let caller = Pid::from_u32(std::process::id());
    let owner = Pid::from_u32(pid);
    system.refresh_processes_specifics(
        ProcessesToUpdate::Some(&[caller, owner]),
        true,
        ProcessRefreshKind::nothing(),
    );
    system.process(caller).is_some() && system.process(owner).is_none()
}

#[cfg(windows)]
pub fn windows_process_start(pid: u32) -> Option<u64> {
    let start = process_snapshot(pid)?
        .process(sysinfo::Pid::from_u32(pid))?
        .start_time();
    (start != 0).then_some(start)
}

#[cfg(windows)]
fn process_snapshot(pid: u32) -> Option<sysinfo::System> {
    use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
    let mut system = System::new().ok()?;
    system.refresh_processes_specifics(
        ProcessesToUpdate::Some(&[Pid::from_u32(pid)]),
        true,
        ProcessRefreshKind::nothing()
            .with_environ(UpdateKind::Always)
            .with_cmd(UpdateKind::Always)
            .with_exe(UpdateKind::Always),
    );
    Some(system)
}

/// Returns `true` when a Windows process image filename (from `QueryFullProcessImageNameW` /
/// `sysinfo::Process::exe()`) matches either `<base_name>.exe` or an exact Orbit rename-aside
/// backup filename created while a running `orbit.exe` is upgraded in place:
/// - `orbit.exe.nsisbackup.<pid>.<ticks>[.bak]` (`hooks.nsh`, including negative signed 32-bit
///   `GetTickCount` values after 24.85 days of uptime)
/// - `orbit.exe.txbackup.<24-hex>` (Desktop `updater.rs`)
/// - `orbit.exe.old` / `orbit.exe.old.<pid>[.<8-hex>]` (`stage_runtime`, `install.ps1`, `platform.rs`)
///
/// Rejects arbitrary suffixes (such as `orbit.exe.evil.exe`), path separators, and non-`orbit`
/// backup names so process identity verification stays strictly bounded.
pub fn matches_windows_executable_name(actual_file_name: &str, base_name: &str) -> bool {
    if base_name.is_empty()
        || actual_file_name.contains(['/', '\\'])
        || base_name.contains(['/', '\\'])
    {
        return false;
    }
    let expected = format!("{base_name}.exe");
    if actual_file_name.eq_ignore_ascii_case(&expected) {
        return true;
    }
    if !base_name.eq_ignore_ascii_case("orbit") {
        return false;
    }
    let Some(prefix) = actual_file_name.get(..expected.len()) else {
        return false;
    };
    if !prefix.eq_ignore_ascii_case(&expected) {
        return false;
    }
    let rest = &actual_file_name[expected.len()..];
    if rest.eq_ignore_ascii_case(".old") {
        return true;
    }
    if let Some(after_old) = rest
        .get(..5)
        .filter(|p| p.eq_ignore_ascii_case(".old."))
        .map(|_| &rest[5..])
    {
        return match after_old.split_once('.') {
            None => !after_old.is_empty() && after_old.bytes().all(|b| b.is_ascii_digit()),
            Some((pid, suffix)) => {
                !pid.is_empty()
                    && pid.bytes().all(|b| b.is_ascii_digit())
                    && suffix.len() == 8
                    && suffix.bytes().all(|b| b.is_ascii_hexdigit())
            }
        };
    }
    if let Some(after_nsis) = rest
        .get(..12)
        .filter(|p| p.eq_ignore_ascii_case(".nsisbackup."))
        .map(|_| &rest[12..])
    {
        let core = after_nsis
            .len()
            .checked_sub(4)
            .filter(|&i| {
                after_nsis.is_char_boundary(i) && after_nsis[i..].eq_ignore_ascii_case(".bak")
            })
            .map(|i| &after_nsis[..i])
            .unwrap_or(after_nsis);
        let Some((pid, ticks)) = core.split_once('.') else {
            return false;
        };
        let is_nsis_int = |s: &str| {
            let digits = s.strip_prefix('-').unwrap_or(s);
            !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
        };
        return is_nsis_int(pid) && is_nsis_int(ticks);
    }
    if let Some(after_tx) = rest
        .get(..10)
        .filter(|p| p.eq_ignore_ascii_case(".txbackup."))
        .map(|_| &rest[10..])
    {
        return after_tx.len() == 24 && after_tx.bytes().all(|b| b.is_ascii_hexdigit());
    }
    false
}

#[cfg(any(windows, test))]
fn matches_shim_command(exe: &Path, cmd: &[std::ffi::OsString], socket: &Path) -> bool {
    let [_, subcommand, flag, value] = cmd else {
        return false;
    };
    exe.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| matches_windows_executable_name(name, "orbit"))
        && subcommand == "shim"
        && flag == "--socket"
        && crate::strip_windows_verbatim_prefix(Path::new(value))
            == crate::strip_windows_verbatim_prefix(socket)
}

#[cfg(windows)]
fn verified_shim(rec: &ShimPidRecord, socket: &Path, terminate: bool) -> bool {
    let pid = rec.shim_pid;
    if pid <= 1 || pid == std::process::id() {
        return false;
    }
    // Hold sysinfo's process handle across verification and termination. Never
    // signal a bare child_pid from disk: closing the shim owns tree teardown.
    let Some(snapshot) = process_snapshot(pid) else {
        return false;
    };
    let Some(process) = snapshot.process(sysinfo::Pid::from_u32(pid)) else {
        return false;
    };
    let Some(exe) = process.exe() else {
        return false;
    };
    if !process
        .name()
        .to_str()
        .is_some_and(|name| matches_windows_executable_name(name, "orbit"))
        || !matches_shim_command(exe, process.cmd(), socket)
    {
        return false;
    }
    // sysinfo reports whole seconds. Match a unique per-spawn value too,
    // including when Windows recycles a PID inside the same second.
    if terminate {
        let Some(id) = rec.launch_id.as_deref().filter(|id| !id.is_empty()) else {
            return false;
        };
        let expected = std::ffi::OsString::from(format!("{LAUNCH_ID}={id}"));
        if !process.environ().contains(&expected) {
            return false;
        }
    }
    // Legacy records can protect a live socket from pruning, never authorize a kill.
    valid_start_time(rec.shim_start_time, process.start_time(), terminate)
        && (!terminate || process.kill())
}

#[cfg(any(windows, test))]
fn valid_start_time(recorded: Option<u64>, actual: u64, terminate: bool) -> bool {
    match recorded {
        Some(t) => t > 0 && t == actual,
        None => !terminate,
    }
}

#[cfg(windows)]
pub(crate) fn is_orbit_shim_process(pid: u32, socket_path: &Path) -> bool {
    read_pid_file(socket_path)
        .is_some_and(|rec| rec.shim_pid == pid && verified_shim(&rec, socket_path, false))
}

/// Prepare limits before spawning so assignment is the first operation on the
/// live child. Only the supervisor owns the job, including on cancellation.
#[cfg(windows)]
pub(crate) struct SessionJob {
    job: Arc<win32job::Job>,
    sandboxed: bool,
}

#[cfg(windows)]
impl SessionJob {
    pub(crate) fn new(spec: &ShimSpawnSpec) -> std::io::Result<Self> {
        use win32job::{ExtendedLimitInfo, Job, PriorityClass};
        let sandboxed = spec
            .sandbox
            .as_ref()
            .is_some_and(|p| p.mode != orbit_protocol::SandboxMode::Off);
        let mut limits = ExtendedLimitInfo::new();
        limits.limit_kill_on_job_close().limit_breakaway_ok();
        if sandboxed {
            limits
                .limit_priority_class(PriorityClass::Normal)
                .limit_scheduling_class(5);
        }
        let job = Job::create_with_limit_info(&limits).map_err(std::io::Error::other)?;
        Ok(Self {
            job: Arc::new(job),
            sandboxed,
        })
    }

    pub(crate) fn assign(
        &self,
        handle: Option<std::os::windows::io::RawHandle>,
    ) -> std::io::Result<()> {
        let handle = handle.ok_or_else(|| std::io::Error::other("missing child process handle"))?;
        self.job
            .assign_process(handle as isize)
            .map_err(std::io::Error::other)
    }

    // win32job exposes accounting but no active-process setter. Route excess
    // fan-out through the normal kill path without holding the job across await.
    pub(crate) fn watch_process_count(&self, kill: mpsc::Sender<()>) {
        if !self.sandboxed {
            return;
        }
        let job = Arc::downgrade(&self.job);
        tokio::spawn(async move {
            const MAX_ACTIVE_PROCESSES: u32 = 256;
            loop {
                tokio::time::sleep(Duration::from_millis(250)).await;
                let Some(current) = job.upgrade() else {
                    break;
                };
                if current
                    .query_basic_and_io_accounting_info()
                    .is_ok_and(|stats| stats.active_processes > MAX_ACTIVE_PROCESSES)
                {
                    let _ = kill.try_send(());
                    break;
                }
            }
        });
    }
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn is_orbit_shim_process(_pid: u32, _socket_path: &Path) -> bool {
    false
}

/// Collect descendant PIDs of `root_pids` plus any processes carrying `ORBIT_SHIM_SESSION_ID=marker`,
/// strictly excluding PID `<= 1`, self, and the current process's ancestor chain.
#[cfg(unix)]
pub fn collect_descendant_and_marked_pids(root_pids: &[u32], marker: Option<&str>) -> Vec<u32> {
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
    let mut ancestors = HashSet::new();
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

    let mut targets = HashSet::new();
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

/// Async offloaded variant of [`collect_descendant_and_marked_pids`].
#[cfg(unix)]
pub async fn collect_descendant_and_marked_pids_async(
    root_pids: Vec<u32>,
    marker: Option<String>,
) -> Vec<u32> {
    tokio::task::spawn_blocking(move || {
        collect_descendant_and_marked_pids(&root_pids, marker.as_deref())
    })
    .await
    .unwrap_or_default()
}

/// Synchronously signal every descendant of `root_pids` and every process matching `marker`.
#[cfg(unix)]
pub fn signal_descendants_and_marked(root_pids: &[u32], marker: Option<&str>, signal: &str) {
    for pid in collect_descendant_and_marked_pids(root_pids, marker) {
        signal_pid(pid, signal);
        signal_pid_group(pid, signal);
    }
}

/// Async offloaded variant of [`signal_descendants_and_marked`] that never blocks a Tokio worker.
#[cfg(unix)]
pub async fn signal_descendants_and_marked_async(
    root_pids: Vec<u32>,
    marker: Option<String>,
    signal: &'static str,
) {
    let _ = tokio::task::spawn_blocking(move || {
        signal_descendants_and_marked(&root_pids, marker.as_deref(), signal);
    })
    .await;
}

#[cfg(unix)]
pub(crate) async fn signal_group_and_targets_async(
    pgid: u32,
    targets: Vec<u32>,
    marker: Option<String>,
    signal: &'static str,
) {
    let _ = tokio::task::spawn_blocking(move || {
        signal_pid_group(pgid, signal);
        for &target in &targets {
            signal_pid(target, signal);
            signal_pid_group(target, signal);
        }
        if let Some(m) = marker.as_deref() {
            signal_descendants_and_marked(&[], Some(m), signal);
        }
    })
    .await;
}

/// Terminate a child, its process group, and any backgrounded/detached descendants sharing its
/// session marker, returning `(reaped, exit_code)` where `reaped` is `true` only once
/// `child.wait()` has confirmed the child actually exited.
pub async fn terminate_child_process_group(
    child: &mut tokio::process::Child,
    session_marker: Option<&str>,
) -> (bool, Option<i32>) {
    #[cfg(unix)]
    let child_pid = child.id();
    #[cfg(unix)]
    let extra_targets = if let Some(pid) = child_pid {
        collect_descendant_and_marked_pids_async(vec![pid], session_marker.map(str::to_string))
            .await
    } else {
        Vec::new()
    };
    #[cfg(unix)]
    if let Some(pid) = child_pid {
        // Child was spawned with `process_group(0)` so its PGID equals its PID.
        let targets_term = extra_targets.clone();
        let _ = tokio::task::spawn_blocking(move || {
            signal_pid_group(pid, "-TERM");
            for &target in &targets_term {
                signal_pid(target, "-TERM");
                signal_pid_group(target, "-TERM");
            }
        })
        .await;
        if let Ok(Ok(status)) = tokio::time::timeout(Duration::from_millis(150), child.wait()).await
        {
            signal_group_and_targets_async(
                pid,
                extra_targets,
                session_marker.map(str::to_string),
                "-KILL",
            )
            .await;
            return (true, status.code());
        }
        signal_group_and_targets_async(
            pid,
            extra_targets,
            session_marker.map(str::to_string),
            "-KILL",
        )
        .await;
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

pub(crate) async fn reap_recorded_shim_pid(rec: &ShimPidRecord, socket_path: &Path) {
    #[cfg(unix)]
    {
        if rec.shim_pid <= 1 || rec.shim_pid == std::process::id() {
            return;
        }
        let shim_pid = rec.shim_pid;
        let sock_owned = socket_path.to_path_buf();
        let is_alive_shim = tokio::task::spawn_blocking(move || {
            is_pid_alive(shim_pid) && is_orbit_shim_process(shim_pid, &sock_owned)
        })
        .await
        .unwrap_or(false);
        if !is_alive_shim {
            if let Some(marker) = rec.session_marker.clone() {
                signal_descendants_and_marked_async(Vec::new(), Some(marker), "-KILL").await;
            }
            return;
        }
        let safe_child_pgid = rec
            .child_pgid
            .filter(|&pgid| pgid > 1 && pgid != std::process::id() && pgid != rec.shim_pid);
        let marker = rec.session_marker.clone();
        let snapshot_roots: Vec<u32> = [rec.child_pid, Some(rec.shim_pid)]
            .into_iter()
            .flatten()
            .filter(|&p| p > 1 && p != std::process::id())
            .collect();
        let initial_descendants =
            collect_descendant_and_marked_pids_async(snapshot_roots, marker.clone()).await;

        // Give a recently signalled shim a brief grace window to exit on its own.
        for _ in 0..6 {
            if !is_pid_alive(rec.shim_pid) {
                let desc = initial_descendants.clone();
                let m = marker.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    for pid in &desc {
                        signal_pid(*pid, "-KILL");
                        signal_pid_group(*pid, "-KILL");
                    }
                    if let Some(m) = m.as_deref() {
                        signal_descendants_and_marked(&[], Some(m), "-KILL");
                    }
                })
                .await;
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        {
            let desc = initial_descendants.clone();
            let _ = tokio::task::spawn_blocking(move || {
                if let Some(pgid) = safe_child_pgid {
                    signal_pid_group(pgid, "-TERM");
                }
                for &pid in &desc {
                    if pid != shim_pid {
                        signal_pid(pid, "-TERM");
                        signal_pid_group(pid, "-TERM");
                    }
                }
                signal_pid(shim_pid, "-TERM");
            })
            .await;
        }
        for _ in 0..8 {
            if !is_pid_alive(rec.shim_pid) {
                let desc = initial_descendants.clone();
                let m = marker.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    if let Some(pgid) = safe_child_pgid {
                        signal_pid_group(pgid, "-KILL");
                    }
                    for &pid in &desc {
                        if pid != shim_pid {
                            signal_pid(pid, "-KILL");
                            signal_pid_group(pid, "-KILL");
                        }
                    }
                    if let Some(m) = m.as_deref() {
                        signal_descendants_and_marked(&[], Some(m), "-KILL");
                    }
                })
                .await;
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        {
            let desc = initial_descendants.clone();
            let m = marker.clone();
            let _ = tokio::task::spawn_blocking(move || {
                if let Some(pgid) = safe_child_pgid {
                    signal_pid_group(pgid, "-KILL");
                }
                for &pid in &desc {
                    if pid != shim_pid {
                        signal_pid(pid, "-KILL");
                        signal_pid_group(pid, "-KILL");
                    }
                }
                if let Some(m) = m.as_deref() {
                    signal_descendants_and_marked(&[], Some(m), "-KILL");
                }
                signal_pid(shim_pid, "-KILL");
            })
            .await;
        }
        for _ in 0..4 {
            if !is_pid_alive(rec.shim_pid) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }
    #[cfg(windows)]
    {
        let rec = rec.clone();
        let socket = socket_path.to_owned();
        let _ =
            tokio::task::spawn_blocking(move || reap_recorded_shim_pid_sync(&rec, &socket)).await;
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (rec, socket_path);
    }
}

pub(crate) fn reap_recorded_shim_pid_sync(rec: &ShimPidRecord, socket_path: &Path) {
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
        verified_shim(rec, socket_path, true);
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (rec, socket_path);
    }
}

pub(crate) fn unlink_cleanup_paths(paths: &[PathBuf]) {
    for path in paths {
        let _ = std::fs::remove_file(path);
    }
}

/// RAII guard that unlinks `cleanup_paths` only if shim startup fails BEFORE the managed child
/// process is spawned. Once the child is launched, call [`Self::disarm`] so cleanup is performed
/// strictly after the child actually exits.
pub(crate) struct PreSpawnCleanupGuard<'a> {
    paths: &'a [PathBuf],
    armed: bool,
}

impl<'a> PreSpawnCleanupGuard<'a> {
    pub(crate) fn new(paths: &'a [PathBuf]) -> Self {
        Self { paths, armed: true }
    }

    pub(crate) fn disarm(&mut self) {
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

/// RAII guard that guarantees the shim Unix socket and `.pid` sidecar are unlinked on exit
/// without accidentally clobbering a newer replacement shim's files.
pub(crate) struct SocketCleanupGuard {
    socket_path: PathBuf,
    owner_pid: u32,
}

impl SocketCleanupGuard {
    pub(crate) fn new(socket_path: PathBuf) -> Self {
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

#[cfg(unix)]
pub(crate) fn recorded_provider_targets(
    socket_path: &Path,
    shim_pid: u32,
) -> (Option<u32>, Option<u32>) {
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

pub(crate) struct SpawnedChildGuard {
    pub(crate) child: Option<tokio::process::Child>,
    socket_path: PathBuf,
}

impl SpawnedChildGuard {
    pub(crate) fn new(child: tokio::process::Child, socket_path: PathBuf) -> Self {
        Self {
            child: Some(child),
            socket_path,
        }
    }

    pub(crate) fn take_stdin(&mut self) -> Option<tokio::process::ChildStdin> {
        self.child.as_mut().and_then(|c| c.stdin.take())
    }

    pub(crate) fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>> {
        match self.child.as_mut() {
            Some(c) => c.try_wait(),
            None => Ok(None),
        }
    }

    pub(crate) async fn wait_exit(&mut self) -> std::io::Result<std::process::ExitStatus> {
        match self.child.as_mut() {
            Some(c) => c.wait().await,
            None => Err(std::io::Error::other("missing spawned shim child")),
        }
    }

    pub(crate) fn disarm(&mut self) {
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

    pub(crate) async fn kill_and_reap(&mut self) {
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
                signal_pid_group_async(pgid, "-TERM").await;
            }
        }
        #[cfg(not(windows))]
        let (reaped, _) = terminate_child_process_group(child, None).await;
        #[cfg(windows)]
        let reaped = child.kill().await.is_ok();

        // Re-read the `.pid` sidecar after terminating the shim in case it finished
        // spawning and recording its provider child right before exiting.
        if let Some(pid) = shim_pid {
            #[cfg(unix)]
            {
                let (_, child_pgid) = recorded_provider_targets(&self.socket_path, pid);
                if let Some(pgid) = child_pgid {
                    signal_pid_group_async(pgid, "-KILL").await;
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

pub(crate) fn build_detached_shim_command(
    orbit_exe: &Path,
    socket_path: &Path,
) -> std::process::Command {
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
        std_cmd.env(LAUNCH_ID, generate_shim_session_marker());
        std_cmd.creation_flags(
            WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW | WIN_CREATE_BREAKAWAY_FROM_JOB,
        );
    }

    std_cmd
}

pub(crate) async fn spawn_detached_process(
    exe: &Path,
    socket: &Path,
) -> std::io::Result<tokio::process::Child> {
    let mut cmd = Command::from(build_detached_shim_command(exe, socket));
    cmd.kill_on_drop(false);
    let first = spawn_command_retrying_busy(&mut cmd).await;
    #[cfg(windows)]
    if first.as_ref().is_err_and(retry_without_breakaway) {
        // Restricted scheduler jobs can deny breakaway. Preserve all other flags and pipes.
        cmd.creation_flags(WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW);
        return spawn_command_retrying_busy(&mut cmd).await;
    }
    first
}

/// Retry `tokio::process::Command::spawn` on transient `ExecutableFileBusy` (`ETXTBSY`) errors
/// caused on Linux when another thread in a multi-threaded process forks while a freshly written
/// executable or script file descriptor is still closing.
pub async fn spawn_command_retrying_busy(
    cmd: &mut Command,
) -> std::io::Result<tokio::process::Child> {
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

/// Check whether `pid` is still alive on this host without requiring `unsafe` libc calls.
pub fn is_pid_alive(pid: u32) -> bool {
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

pub(crate) fn spawn_optional_parent_watchdog(spec: &ShimSpawnSpec, kill_tx: mpsc::Sender<()>) {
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

/// Tracks attached daemon writer tasks so shim exit waits deterministically for every active
/// writer to flush `ShimFrame::Exited` (returning in <1ms when flushed, bounded at `max_wait` if a
/// client stalls) instead of using a blind `tokio::time::sleep(20ms)`.
#[derive(Default)]
pub(crate) struct ExitFlushTracker {
    active_writers: AtomicUsize,
    notify: Notify,
}

impl ExitFlushTracker {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub(crate) fn register_writer(self: &Arc<Self>) -> AttachWriterGuard {
        self.active_writers.fetch_add(1, Ordering::AcqRel);
        AttachWriterGuard {
            tracker: Arc::clone(self),
        }
    }

    pub(crate) async fn wait_all_flushed(&self, max_wait: Duration) {
        let deadline = tokio::time::Instant::now() + max_wait;
        loop {
            let notified = self.notify.notified();
            if self.active_writers.load(Ordering::Acquire) == 0 {
                return;
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return;
            }
            if tokio::time::timeout(remaining, notified).await.is_err() {
                return;
            }
        }
    }
}

pub(crate) struct AttachWriterGuard {
    tracker: Arc<ExitFlushTracker>,
}

impl Drop for AttachWriterGuard {
    fn drop(&mut self) {
        if self.tracker.active_writers.fetch_sub(1, Ordering::AcqRel) == 1 {
            self.tracker.notify.notify_waiters();
        }
    }
}

/// RAII guard that aborts a spawned background task whenever its owning task exits or returns.
pub(crate) struct AbortOnDrop(pub(crate) tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[cfg(any(test, windows))]
fn retry_without_breakaway(err: &std::io::Error) -> bool {
    err.raw_os_error() == Some(5)
}

#[cfg(test)]
mod windows_policy_tests {
    use super::*;
    #[test]
    fn shim_identity_is_exact_and_creation_time_is_required_for_kill() {
        let path = Path::new("a b.sock");
        let exe = Path::new("orbit.exe");
        let args = ["orbit.exe", "shim", "--socket", "a b.sock"].map(std::ffi::OsString::from);
        assert!(matches_shim_command(exe, &args, path));
        assert!(!matches_shim_command(
            Path::new("orbit-helper.exe"),
            &args,
            path
        ));
        assert!(!matches_shim_command(exe, &args, Path::new("b.sock")));
        let daemon = ["orbit.exe", "daemon", "--socket", "a b.sock"].map(std::ffi::OsString::from);
        assert!(!matches_shim_command(exe, &daemon, path));
        assert!(valid_start_time(Some(1), 1, true));
        assert!(!valid_start_time(Some(1), 2, true));
        assert!(!valid_start_time(Some(0), 0, true));
        assert!(!valid_start_time(None, 1, true));
        assert!(valid_start_time(None, 1, false));

        // Surviving shims whose `orbit.exe` image was renamed aside during an upgrade
        // (NSIS / Desktop updater / install.ps1 / stage_runtime) remain verified.
        for retired in [
            "orbit.exe.nsisbackup.7184.210406",
            "orbit.exe.nsisbackup.7184.-123456.bak",
            "ORBIT.EXE.TXBACKUP.0123456789ABCDEF01234567",
            "orbit.exe.old",
            "orbit.exe.old.4242",
            "orbit.exe.old.4242.a1b2c3d4",
        ] {
            assert!(
                matches_windows_executable_name(retired, "orbit"),
                "expected retired image accepted: {retired}"
            );
            assert!(
                matches_shim_command(Path::new(retired), &args, path),
                "expected surviving shim accepted: {retired}"
            );
        }
        for rejected in [
            "",
            "orbit.exe.evil.exe",
            "orbit.exe.bat",
            "orbit.exe.old.",
            "orbit.exe.old.abc",
            "orbit.exe.old.4242.short",
            "orbit.exe.old.4242.a1b2c3d4.extra",
            "orbit.exe.nsisbackup.",
            "orbit.exe.nsisbackup.7184",
            "orbit.exe.nsisbackup.7184.-",
            "orbit.exe.nsisbackup.7184.1.2",
            "orbit.exe.nsisbackup.7184.1.bak.exe",
            "orbit.exe.txbackup.short",
            "orbit.exe.txbackup.0123456789abcdef0123456z",
        ] {
            assert!(
                !matches_windows_executable_name(rejected, "orbit"),
                "expected invalid name rejected: {rejected}"
            );
            assert!(
                !matches_shim_command(Path::new(rejected), &args, path),
                "expected invalid shim rejected: {rejected}"
            );
        }
        // `matches_windows_executable_name` operates strictly on bare filenames, never paths.
        for with_sep in [r"sub\orbit.exe", "sub/orbit.exe"] {
            assert!(
                !matches_windows_executable_name(with_sep, "orbit"),
                "expected path separator rejected: {with_sep}"
            );
        }
        // Non-orbit executables only match exact `<name>.exe` (no backup suffixes).
        assert!(matches_windows_executable_name(
            "cloudflared.exe",
            "cloudflared"
        ));
        assert!(!matches_windows_executable_name(
            "cloudflared.exe.old",
            "cloudflared"
        ));
        assert!(!matches_windows_executable_name(
            "cloudflared.exe.old.123",
            "cloudflared"
        ));
        assert!(!matches_windows_executable_name(
            "cloudflared.exe.nsisbackup.1.2",
            "cloudflared"
        ));
    }

    #[cfg(windows)]
    #[test]
    fn renamed_running_orbit_exe_preserves_process_identity() -> std::io::Result<()> {
        const STAGE_ENV: &str = "ORBIT_TEST_RENAMED_EXE_STAGE";
        const READY_ENV: &str = "ORBIT_TEST_RENAMED_EXE_READY";
        const STOP_ENV: &str = "ORBIT_TEST_RENAMED_EXE_STOP";
        if std::env::var(STAGE_ENV).as_deref() == Ok("sleep") {
            let ready = PathBuf::from(
                std::env::var_os(READY_ENV)
                    .ok_or_else(|| std::io::Error::other("missing ready path"))?,
            );
            let stop = PathBuf::from(
                std::env::var_os(STOP_ENV)
                    .ok_or_else(|| std::io::Error::other("missing stop path"))?,
            );
            std::fs::write(&ready, b"ready")?;
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
            while !stop.exists() && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(25));
            }
            return Ok(());
        }

        struct KillChildGuard(Option<std::process::Child>);
        impl Drop for KillChildGuard {
            fn drop(&mut self) {
                if let Some(mut c) = self.0.take() {
                    let _ = c.kill();
                    let _ = c.wait();
                }
            }
        }

        let dir = tempfile::tempdir()?;
        let active = dir.path().join("orbit.exe");
        let retired = dir.path().join("orbit.exe.nsisbackup.7184.210406");
        let ready = dir.path().join("ready");
        let stop = dir.path().join("stop");
        std::fs::copy(std::env::current_exe()?, &active)?;

        let child = std::process::Command::new(&active)
            .args([
                "--exact",
                "process::windows_policy_tests::renamed_running_orbit_exe_preserves_process_identity",
            ])
            .env(STAGE_ENV, "sleep")
            .env(READY_ENV, &ready)
            .env(STOP_ENV, &stop)
            .spawn()?;
        let pid = child.id();
        let mut guard = KillChildGuard(Some(child));

        let wait_ready = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while !ready.exists() && std::time::Instant::now() < wait_ready {
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(ready.exists(), "copied orbit.exe child failed to start");

        // Rename the running NTFS image in place (matching NSIS_HOOK_PREINSTALL).
        std::fs::rename(&active, &retired)?;

        let snapshot = process_snapshot(pid).expect("process snapshot");
        let proc_info = snapshot
            .process(sysinfo::Pid::from_u32(pid))
            .expect("live renamed process");
        let exe_name = proc_info
            .exe()
            .and_then(Path::file_name)
            .and_then(|n| n.to_str())
            .expect("renamed exe file name");
        let proc_name = proc_info.name().to_str().expect("process name");

        assert!(
            exe_name.eq_ignore_ascii_case("orbit.exe.nsisbackup.7184.210406"),
            "expected QueryFullProcessImageNameW to report renamed image, got: {exe_name}"
        );
        assert!(
            matches_windows_executable_name(exe_name, "orbit"),
            "renamed exe name must remain verified: {exe_name}"
        );
        assert!(
            matches_windows_executable_name(proc_name, "orbit"),
            "process name must remain verified: {proc_name}"
        );

        std::fs::write(&stop, b"stop")?;
        if let Some(mut c) = guard.0.take() {
            let status = c.wait()?;
            assert!(status.success(), "child exit status: {status}");
        }
        Ok(())
    }

    #[test]
    fn restricted_parent_job_fallback_is_access_denied_only() {
        for code in [2, 5, 32, 87] {
            assert_eq!(
                retry_without_breakaway(&std::io::Error::from_raw_os_error(code)),
                code == 5
            );
        }
    }
}
