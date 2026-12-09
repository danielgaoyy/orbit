#![allow(dead_code, unused_imports)]
//! Shared E2E integration test harness for `crates/orbit-cli/tests/e2e_*.rs`.
//!
//! Cargo treats `tests/common/mod.rs` (and its submodules) as a helper module rather than a
//! standalone integration test binary. Each `e2e_*.rs` imports `mod common;` and reuses a subset
//! of these utilities.

pub mod core;
pub mod daemon;
#[cfg(unix)]
pub mod mocks;
pub mod rpc;

use std::future::Future;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Once;
use std::time::Duration;

use uuid::Uuid;

pub use core::*;
pub use daemon::*;
#[cfg(unix)]
pub use mocks::*;
pub use rpc::*;

static ORBIT_EXE_INIT: Once = Once::new();

/// Prefer `/tmp` on Unix so Unix domain socket paths (`shims/*.sock`) stay well under `SUN_LEN`.
pub fn base_tmp_dir() -> PathBuf {
    if Path::new("/tmp").is_dir() {
        PathBuf::from("/tmp")
    } else {
        std::env::temp_dir()
    }
}

/// Configure `CARGO_BIN_EXE_orbit` for embedded daemon shim spawns and arm the test parent-PID
/// watchdog so no child shims survive test exit.
pub fn init_orbit_exe_override() {
    ORBIT_EXE_INIT.call_once(|| {
        orbit_daemon::manager::set_orbit_exe_override(PathBuf::from(env!("CARGO_BIN_EXE_orbit")));
        orbit_shim::set_test_parent_pid_watchdog(Some(std::process::id()));
    });
}

/// RAII temporary directory that kills any detached shims in `<dir>/shims` and removes the tree on
/// drop (even when a test panics).
pub struct TempTestDir(pub PathBuf);

impl TempTestDir {
    pub fn as_path(&self) -> &Path {
        &self.0
    }
}

impl std::ops::Deref for TempTestDir {
    type Target = Path;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl AsRef<Path> for TempTestDir {
    fn as_ref(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        orbit_shim::kill_all_shims_in_dir_sync(&self.0.join("shims"));
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Create a short-named isolated temporary directory under `base_tmp_dir()`.
pub fn new_temp_dir(prefix: &str) -> TempTestDir {
    let short_uid = &Uuid::new_v4().simple().to_string()[..8];
    let short_pfx = prefix.strip_prefix("orbit_e2e_").unwrap_or(prefix);
    let dir = base_tmp_dir().join(format!("oe_{short_pfx}_{short_uid}"));
    std::fs::create_dir_all(&dir).expect("mkdir temp");
    TempTestDir(dir)
}

/// Allocate an available loopback `SocketAddr` by briefly binding `127.0.0.1:0`.
pub async fn free_addr() -> SocketAddr {
    let probe = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind free port probe");
    let addr = probe.local_addr().expect("probe local_addr");
    drop(probe);
    addr
}

/// Allocate an available loopback port.
pub async fn free_port() -> u16 {
    free_addr().await.port()
}

/// Allocate a loopback `SocketAddr` outside the OS ephemeral outbound port range (49152..65535) so
/// concurrent outbound HTTP/WS connections cannot steal it during subprocess spawn or hot-restart.
pub fn pick_free_non_ephemeral_addr() -> SocketAddr {
    let seed = (Uuid::new_v4().as_u128() % 18_000) as u16 + 24_000;
    for offset in 0..2_000u16 {
        let port = 24_000 + ((seed - 24_000 + offset) % 20_000);
        if let Ok(listener) = std::net::TcpListener::bind(("127.0.0.1", port)) {
            return listener.local_addr().expect("local_addr");
        }
    }
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind ephemeral port");
    listener.local_addr().expect("local_addr")
}

/// Write a script file and mark it executable (`0o755`) on Unix.
pub fn write_executable_script(path: &Path, contents: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("create script parent dir");
    }
    std::fs::write(path, contents).expect("write executable script");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod executable script");
    }
}

/// Run a `git` command in `dir` and assert it exits successfully.
pub fn git_cmd(dir: &Path, args: &[&str]) {
    let out = Command::new("git")
        .args(args)
        .current_dir(dir)
        .output()
        .expect("run git");
    assert!(
        out.status.success(),
        "git {:?} failed in {}: {}",
        args,
        dir.display(),
        String::from_utf8_lossy(&out.stderr)
    );
}

/// Initialize a fresh Git repository on branch `main` with an initial `README.md` commit.
pub fn init_git_repo(dir: &Path) {
    init_git_repo_on_branch(dir, "main");
}

/// Initialize a fresh Git repository on `branch` with an initial `README.md` commit.
pub fn init_git_repo_on_branch(dir: &Path, branch: &str) {
    init_git_repo_with_files(
        dir,
        branch,
        &[("README.md", "# Orbit E2E Repo\n")],
        "initial commit",
    );
}

/// Initialize a fresh Git repository on `branch` populated with `files` and committed.
pub fn init_git_repo_with_files(
    dir: &Path,
    branch: &str,
    files: &[(&str, &str)],
    commit_msg: &str,
) {
    std::fs::create_dir_all(dir).expect("mkdir repo");
    for (rel, content) in files {
        let target = dir.join(rel);
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent).expect("mkdir parent");
        }
        std::fs::write(&target, content).expect("write initial repo file");
    }
    git_cmd(dir, &["init", "-b", branch]);
    git_cmd(dir, &["config", "core.autocrlf", "false"]);
    git_cmd(dir, &["config", "user.email", "test@orbit.local"]);
    git_cmd(dir, &["config", "user.name", "Orbit Test"]);
    git_cmd(dir, &["add", "-A"]);
    git_cmd(dir, &["commit", "-m", commit_msg]);
}

/// Poll an async predicate every 60ms until it returns `true` or `timeout` elapses.
pub async fn wait_until<F, Fut>(timeout: Duration, pred: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = bool>,
{
    wait_until_poll(timeout, Duration::from_millis(60), pred).await
}

/// Poll an async predicate every `poll` interval until it returns `true` or `timeout` elapses.
pub async fn wait_until_poll<F, Fut>(timeout: Duration, poll: Duration, mut pred: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = bool>,
{
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        if pred().await {
            return true;
        }
        tokio::time::sleep(poll).await;
    }
    false
}

/// Poll a synchronous predicate every 60ms without requiring `Arc::clone` / `async move` wrappers.
pub async fn wait_until_sync<F>(timeout: Duration, pred: F) -> bool
where
    F: FnMut() -> bool,
{
    wait_until_sync_poll(timeout, Duration::from_millis(60), pred).await
}

/// Poll a synchronous predicate every `poll` interval until it returns `true` or `timeout` elapses.
pub async fn wait_until_sync_poll<F>(timeout: Duration, poll: Duration, mut pred: F) -> bool
where
    F: FnMut() -> bool,
{
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        if pred() {
            return true;
        }
        tokio::time::sleep(poll).await;
    }
    false
}

/// Assert that an async predicate becomes `true` before `timeout`.
pub async fn assert_wait<F, Fut>(timeout: Duration, pred: F, msg: &str)
where
    F: FnMut() -> Fut,
    Fut: Future<Output = bool>,
{
    assert!(wait_until(timeout, pred).await, "{msg}");
}

/// Assert that a synchronous predicate becomes `true` before `timeout`.
pub async fn assert_wait_sync<F>(timeout: Duration, pred: F, msg: &str)
where
    F: FnMut() -> bool,
{
    assert!(wait_until_sync(timeout, pred).await, "{msg}");
}
