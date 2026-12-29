//! OS portability helpers for `orbit-daemon` (Linux & macOS).
//!
//! Centralizes path canonicalization & normalization, home-directory resolution,
//! executable lookup, default shell selection, private file/directory permission
//! hardening, and zero-`unsafe` process-tree termination.

use std::path::{Component, Path, PathBuf};
use std::process::Stdio;

/// Build a `tokio::process::Command` for background tool invocations (`git`, `gh`, `ssh`, LSP).
pub fn headless_tokio_command<S: AsRef<std::ffi::OsStr>>(program: S) -> tokio::process::Command {
    tokio::process::Command::new(program)
}

/// Build a `std::process::Command` for synchronous background tool invocations.
pub fn headless_std_command<S: AsRef<std::ffi::OsStr>>(program: S) -> std::process::Command {
    std::process::Command::new(program)
}

/// Resolve the current user's home directory from `HOME`.
pub fn resolve_user_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

/// Canonicalize `path` cleanly for downstream tools (`git`, LSP URIs, UI path prefix checks).
pub fn canonicalize_clean(path: &Path) -> std::io::Result<PathBuf> {
    std::fs::canonicalize(path)
}

/// Normalize a checkout / workspace directory path into a comparison key.
pub fn normalize_workspace_cwd_key(raw: &str) -> String {
    let norm = orbit_protocol::normalize_conflict_file_path(raw);
    orbit_protocol::conflict_file_path_key(&norm, false)
}

/// Return `true` when two workspace/agent CWD paths refer to the same checkout directory.
pub fn workspace_cwds_equivalent(a: &str, b: &str) -> bool {
    let ka = normalize_workspace_cwd_key(a);
    let kb = normalize_workspace_cwd_key(b);
    !ka.is_empty() && ka == kb
}

/// Normalize an edited file path relative to `agent_cwd` for Conflict Radar & workspace events.
pub fn normalize_workspace_file_path(raw_path: &str, agent_cwd: &str) -> String {
    let norm_file = orbit_protocol::normalize_conflict_file_path(raw_path);
    if norm_file.is_empty() {
        return String::new();
    }
    let norm_cwd = orbit_protocol::normalize_conflict_file_path(agent_cwd);
    if norm_cwd.is_empty() {
        return norm_file;
    }

    let cwd_trimmed = norm_cwd.trim_end_matches('/');
    let relative_opt = if let Some(rest) = norm_file.strip_prefix(cwd_trimmed) {
        if let Some(after_slash) = rest.strip_prefix('/') {
            Some(after_slash)
        } else if rest.is_empty() {
            Some("")
        } else {
            None
        }
    } else {
        None
    };

    let candidate = relative_opt.unwrap_or(norm_file.as_str());
    orbit_protocol::normalize_conflict_file_path(candidate)
}

/// Async counterpart of [`canonicalize_clean`].
pub async fn canonicalize_clean_async(path: &Path) -> std::io::Result<PathBuf> {
    tokio::fs::canonicalize(path).await
}

/// Returns `true` if `path` represents a filesystem root (`/`).
pub fn is_filesystem_root_path(path: &Path) -> bool {
    if path.parent().is_none() {
        return true;
    }
    let raw = path.to_string_lossy();
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed == "/" {
        return true;
    }
    let has_normal = path.components().any(|c| matches!(c, Component::Normal(_)));
    !has_normal
}

/// Resolve an executable file inside `dir`.
pub fn find_executable_in_dir(
    dir: &Path,
    binary_name: &str,
    is_exec: fn(&Path) -> bool,
) -> Option<PathBuf> {
    let candidate = dir.join(binary_name);
    is_exec(&candidate).then_some(candidate)
}

/// Return the default interactive shell binary for the host OS.
pub fn default_shell_program() -> String {
    #[cfg(unix)]
    {
        std::env::var("SHELL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "/bin/bash".to_string())
    }
    #[cfg(not(unix))]
    {
        "/bin/sh".to_string()
    }
}

/// Return `(program, args)` launching a terminal `initial_command` (`/bin/sh -c`/`-lc`).
pub fn terminal_initial_command_for_platform(
    command_str: &str,
    login_shell_on_unix: bool,
) -> (String, Vec<String>) {
    shell_command_for_platform(command_str, login_shell_on_unix)
}

/// Return `(program, args)` to execute a shell command string cleanly via `/bin/sh`.
pub fn shell_command_for_platform(
    command_str: &str,
    login_shell_on_unix: bool,
) -> (String, Vec<String>) {
    let flag = if login_shell_on_unix { "-lc" } else { "-c" };
    (
        "/bin/sh".to_string(),
        vec![flag.to_string(), command_str.to_string()],
    )
}

/// Build a `tokio::process::Command` executing `command_str` via `/bin/sh -c`/`-lc`.
pub fn build_shell_command(
    command_str: &str,
    login_shell_on_unix: bool,
) -> tokio::process::Command {
    let (program, args) = shell_command_for_platform(command_str, login_shell_on_unix);
    let mut cmd = tokio::process::Command::new(program);
    cmd.args(args);
    cmd
}

/// Replace an executable at `dst` with a staged file `tmp` atomically via `rename`.
pub fn replace_executable_safely(tmp: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::rename(tmp, dst)
}

// ==================== PRIVATE PATH HARDENING ====================

/// Return `true` when `meta` (from `symlink_metadata`) describes a symbolic link.
pub fn metadata_is_link_or_reparse_point(meta: &std::fs::Metadata) -> bool {
    meta.file_type().is_symlink()
}

/// Fail closed (`PermissionDenied`) when `path` exists as a symlink.
/// Missing paths are accepted (callers create them afterwards).
pub fn reject_link_or_reparse_point(path: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if metadata_is_link_or_reparse_point(&meta) => Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "refusing to use symlink as private Orbit path: {}",
                path.display()
            ),
        )),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Restrict an existing private directory to the current user (`0700` + symlink rejection).
pub fn harden_private_dir(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Restrict an existing private file to the current user (`0600` + symlink rejection).
pub fn harden_private_file(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

/// `create_dir_all` + [`harden_private_dir`], rejecting a pre-planted symlink at `path`.
pub fn ensure_private_dir_hardened(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    std::fs::create_dir_all(path)?;
    harden_private_dir(path)
}

/// Propagate protection errors before publication.
pub fn harden_private_file_logged(path: &Path) -> std::io::Result<()> {
    harden_private_file(path)
}

/// Best-effort directory variant of [`harden_private_file_logged`].
pub fn harden_private_dir_logged(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    if let Err(err) = harden_private_dir(path) {
        tracing::warn!(path = %path.display(), error = %err, "failed to harden private directory permissions");
    }
    Ok(())
}

/// Never-failing hardening for *pre-existing* private files read at startup: any failure
/// (including a user-placed symlink) is logged instead of aborting daemon bootstrap.
pub fn harden_private_file_best_effort(path: &Path) {
    if let Err(err) = harden_private_file(path) {
        tracing::warn!(path = %path.display(), error = %err, "failed to harden private file permissions");
    }
}

/// Never-failing directory hardening. Symlinked directories (e.g. a relocated
/// `ORBIT_HOME`) are skipped silently so existing layouts keep working.
pub fn harden_private_dir_best_effort(path: &Path) {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if metadata_is_link_or_reparse_point(&meta) => {}
        Ok(_) => {
            if let Err(err) = harden_private_dir(path) {
                tracing::warn!(path = %path.display(), error = %err, "failed to harden private directory permissions");
            }
        }
        Err(_) => {}
    }
}

/// Atomically write `bytes` to a private file (`0600`): temp file in the same
/// directory + hardening + [`atomic_replace_file`]. Rejects a symlink at `path`.
pub fn write_private_file_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    reject_link_or_reparse_point(path)?;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    let mut tmp = tempfile::Builder::new()
        .prefix(".orbit-private-")
        .tempfile_in(parent)?;
    harden_private_file(tmp.path())?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    let tmp_path = tmp.into_temp_path();

    atomic_replace_file(&tmp_path, path)?;
    // Ownership moved to `path`; disarm the TempPath drop-cleanup.
    let _ = tmp_path.keep();
    Ok(())
}

// ==================== ATOMIC REPLACE & ROBUST REMOVAL ====================

/// Atomically publish `tmp` at `dst` (`rename`).
pub fn atomic_replace_file(tmp: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::rename(tmp, dst)
}

/// `remove_dir_all` where a missing directory counts as success.
pub fn remove_dir_all_robust(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_dir_all(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Async wrapper over [`remove_dir_all_robust`] (runs on the blocking pool).
pub async fn remove_dir_all_robust_async(path: &Path) -> std::io::Result<()> {
    let owned = path.to_path_buf();
    tokio::task::spawn_blocking(move || remove_dir_all_robust(&owned))
        .await
        .map_err(std::io::Error::other)?
}

/// Isolate a child process in its own process group without using `unsafe`.
pub fn configure_isolated_process_group(cmd: &mut tokio::process::Command) {
    #[cfg(unix)]
    {
        cmd.process_group(0);
    }
}

#[cfg(unix)]
const UNIX_KILL_BINS: [&str; 3] = ["/bin/kill", "/usr/bin/kill", "kill"];

#[cfg(unix)]
fn build_unix_kill_pgid_args(pid: u32, signal: &str) -> Option<[String; 4]> {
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
        format!("-{pid}"),
    ])
}

/// Async, zero-`unsafe` process-tree termination (`kill -s KILL -- -<pid>`).
pub async fn terminate_process_tree_async(pid: u32) {
    #[cfg(unix)]
    if let Some(args) = build_unix_kill_pgid_args(pid, "KILL") {
        for bin in UNIX_KILL_BINS {
            let status = tokio::process::Command::new(bin)
                .args(&args)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .await;
            if status.is_ok() {
                break;
            }
        }
    }
}

/// Synchronous zero-`unsafe` process-tree termination for `Drop` guards.
pub fn terminate_process_tree_sync(pid: u32) {
    #[cfg(unix)]
    if let Some(args) = build_unix_kill_pgid_args(pid, "KILL") {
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
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn is_filesystem_root_path_rejects_unix_root() {
        assert!(is_filesystem_root_path(Path::new("/")));
        assert!(!is_filesystem_root_path(Path::new(
            "/Users/jess/Code/orbit"
        )));
    }

    #[test]
    fn shell_command_for_platform_returns_valid_shell_invocation() {
        let (prog, args) = shell_command_for_platform("echo hello", false);
        assert_eq!(prog, "/bin/sh");
        assert_eq!(args, vec!["-c".to_string(), "echo hello".to_string()]);
    }

    #[test]
    fn harden_private_paths_reject_symlinks_and_restrict_modes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let private_dir = dir.path().join("private");
        ensure_private_dir_hardened(&private_dir).expect("harden dir");
        let file = private_dir.join("secret");
        write_private_file_atomic(&file, b"s3cret").expect("write private");
        assert_eq!(std::fs::read(&file).expect("read"), b"s3cret");
        // Overwrite in place atomically.
        write_private_file_atomic(&file, b"rotated").expect("rewrite private");
        assert_eq!(std::fs::read(&file).expect("read"), b"rotated");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dmode = std::fs::metadata(&private_dir)
                .expect("meta")
                .permissions()
                .mode();
            let fmode = std::fs::metadata(&file).expect("meta").permissions().mode();
            assert_eq!(dmode & 0o777, 0o700);
            assert_eq!(fmode & 0o777, 0o600);

            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&file, &link).expect("symlink");
            assert_eq!(
                harden_private_file(&link)
                    .expect_err("symlink rejected")
                    .kind(),
                std::io::ErrorKind::PermissionDenied
            );
            assert!(write_private_file_atomic(&link, b"x").is_err());
            let dir_link = dir.path().join("dirlink");
            std::os::unix::fs::symlink(&private_dir, &dir_link).expect("symlink dir");
            assert!(ensure_private_dir_hardened(&dir_link).is_err());
        }
        // Missing paths are accepted by the reject helper.
        reject_link_or_reparse_point(&dir.path().join("missing")).expect("missing ok");
    }

    #[test]
    fn remove_dir_all_robust_handles_missing_and_readonly_files() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().join("wt");
        let pack = root.join(".git").join("objects").join("pack");
        std::fs::create_dir_all(&pack).expect("mkdir");
        let pack_file = pack.join("pack-1.idx");
        std::fs::write(&pack_file, b"idx").expect("write");
        let mut perms = std::fs::metadata(&pack_file).expect("meta").permissions();
        perms.set_readonly(true);
        std::fs::set_permissions(&pack_file, perms).expect("set ro");
        remove_dir_all_robust(&root).expect("remove tree");
        assert!(!root.exists());
        remove_dir_all_robust(&root).expect("missing dir is success");
    }

    #[test]
    fn replace_executable_safely_replaces_existing_file() {
        let dir = std::env::temp_dir().join(format!(
            "orbit-platform-replace-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let dst = dir.join("orbit.bin");
        let tmp = dir.join("orbit.bin.tmp");
        std::fs::write(&dst, b"old-binary").expect("write old");
        std::fs::write(&tmp, b"new-binary").expect("write new");

        replace_executable_safely(&tmp, &dst).expect("replace executable");
        assert_eq!(std::fs::read(&dst).expect("read replaced"), b"new-binary");
        assert!(!tmp.exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn unix_kill_pgid_args_include_double_dash_and_guard_init() {
        assert_eq!(build_unix_kill_pgid_args(0, "KILL"), None);
        assert_eq!(build_unix_kill_pgid_args(1, "KILL"), None);
        assert_eq!(build_unix_kill_pgid_args(1042769, " "), None);
        assert_eq!(
            build_unix_kill_pgid_args(1042769, "KILL"),
            Some([
                "-s".to_string(),
                "KILL".to_string(),
                "--".to_string(),
                "-1042769".to_string(),
            ])
        );
        assert_eq!(
            build_unix_kill_pgid_args(1042769, "-TERM"),
            Some([
                "-s".to_string(),
                "TERM".to_string(),
                "--".to_string(),
                "-1042769".to_string(),
            ])
        );
    }

    #[cfg(unix)]
    fn test_pid_alive(pid: u32) -> bool {
        if pid <= 1 {
            return false;
        }
        #[cfg(target_os = "linux")]
        {
            Path::new(&format!("/proc/{pid}")).exists()
        }
        #[cfg(not(target_os = "linux"))]
        {
            std::process::Command::new("/bin/kill")
                .args(["-s", "0", "--", &pid.to_string()])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn terminate_process_tree_kills_only_target_pgid_and_preserves_sibling() {
        use tokio::io::{AsyncBufReadExt, BufReader};

        let mut canary_cmd = tokio::process::Command::new("/bin/sh");
        canary_cmd
            .args(["-c", "sleep 30"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .kill_on_drop(false);
        let mut canary = canary_cmd.spawn().expect("spawn canary");
        let canary_pid = canary.id().expect("canary pid");

        let spawn_target = || async {
            let mut cmd = tokio::process::Command::new("/bin/sh");
            cmd.args(["-c", "sleep 30 & echo $!; wait"])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .process_group(0)
                .kill_on_drop(false);
            let mut child = cmd.spawn().expect("spawn target");
            let pid = child.id().expect("target pid");
            let stdout = child.stdout.take().expect("target stdout");
            let mut lines = BufReader::new(stdout).lines();
            let gpid_line =
                tokio::time::timeout(std::time::Duration::from_secs(2), lines.next_line())
                    .await
                    .expect("grandchild pid line timeout")
                    .expect("grandchild line")
                    .expect("grandchild pid");
            let gpid: u32 = gpid_line.trim().parse().expect("parse grandchild pid");
            drop(lines);
            (child, pid, gpid)
        };

        // 1. Verify async PGID termination kills target + grandchild while keeping canary alive.
        let (mut async_child, async_pid, async_gpid) = spawn_target().await;
        assert!(test_pid_alive(async_pid));
        assert!(test_pid_alive(async_gpid));
        assert!(test_pid_alive(canary_pid));

        terminate_process_tree_async(async_pid).await;
        let async_reaped =
            tokio::time::timeout(std::time::Duration::from_secs(2), async_child.wait())
                .await
                .is_ok_and(|res| res.is_ok());

        let mut async_gpid_dead = false;
        for _ in 0..40 {
            if !test_pid_alive(async_gpid) {
                async_gpid_dead = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let canary_alive_after_async =
            test_pid_alive(canary_pid) && matches!(canary.try_wait(), Ok(None));

        // 2. Verify sync PGID termination kills target + grandchild while keeping canary alive.
        let (mut sync_child, sync_pid, sync_gpid) = spawn_target().await;
        assert!(test_pid_alive(sync_pid));
        assert!(test_pid_alive(sync_gpid));

        terminate_process_tree_sync(sync_pid);
        let sync_reaped =
            tokio::time::timeout(std::time::Duration::from_secs(2), sync_child.wait())
                .await
                .is_ok_and(|res| res.is_ok());

        let mut sync_gpid_dead = false;
        for _ in 0..40 {
            if !test_pid_alive(sync_gpid) {
                sync_gpid_dead = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        let canary_alive_after_sync =
            test_pid_alive(canary_pid) && matches!(canary.try_wait(), Ok(None));

        let _ = canary.kill().await;
        let _ = tokio::time::timeout(std::time::Duration::from_secs(2), canary.wait()).await;

        assert!(async_reaped, "async target process group must exit");
        assert!(
            async_gpid_dead,
            "async target grandchild {async_gpid} must be terminated"
        );
        assert!(
            canary_alive_after_async,
            "canary {canary_pid} must survive terminate_process_tree_async"
        );
        assert!(sync_reaped, "sync target process group must exit");
        assert!(
            sync_gpid_dead,
            "sync target grandchild {sync_gpid} must be terminated"
        );
        assert!(
            canary_alive_after_sync,
            "canary {canary_pid} must survive terminate_process_tree_sync"
        );
    }

    #[test]
    fn workspace_path_normalization_and_equivalence() {
        assert_eq!(
            normalize_workspace_cwd_key("/Users/Dev/Orbit/"),
            "/Users/Dev/Orbit"
        );
        assert!(workspace_cwds_equivalent(
            "/Users/Dev/Orbit/",
            "/Users/Dev/Orbit"
        ));
        assert_eq!(
            normalize_workspace_file_path("/Users/Dev/Orbit/src/main.rs", "/Users/Dev/Orbit"),
            "src/main.rs"
        );
        assert_eq!(
            normalize_workspace_file_path("./src/lib.rs", "/Users/Dev/Orbit"),
            "src/lib.rs"
        );
    }
}
