//! Cross-platform OS portability helpers for `orbit-daemon`.
//!
//! Centralizes Windows/Unix path normalization (`\\?\` verbatim prefix stripping, drive-root
//! detection), home-directory resolution (`HOME` / `USERPROFILE` / `HOMEDRIVE`+`HOMEPATH`),
//! executable extension lookup (`.exe`/`.cmd`/`.bat`), default shell selection, and zero-`unsafe`
//! process-tree termination.

use std::collections::HashSet;
use std::path::{Component, Path, PathBuf};
use std::process::Stdio;

/// Windows `CREATE_NEW_PROCESS_GROUP` flag (safe `CommandExt::creation_flags`).
#[cfg(windows)]
pub const WIN_CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;

/// Windows `CREATE_NO_WINDOW` flag (prevents console window flashing on Windows desktop).
#[cfg(windows)]
pub const WIN_CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Build a `tokio::process::Command` configured with `CREATE_NO_WINDOW` on Windows so
/// background `git`, `gh`, `ssh`, and LSP invocations never flash `conhost.exe` windows.
pub fn headless_tokio_command<S: AsRef<std::ffi::OsStr>>(program: S) -> tokio::process::Command {
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut cmd = tokio::process::Command::new(program);
    #[cfg(windows)]
    cmd.creation_flags(WIN_CREATE_NO_WINDOW);
    cmd
}

/// Build a `std::process::Command` configured with `CREATE_NO_WINDOW` on Windows.
pub fn headless_std_command<S: AsRef<std::ffi::OsStr>>(program: S) -> std::process::Command {
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut cmd = std::process::Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(WIN_CREATE_NO_WINDOW);
    }
    cmd
}

/// Resolve the current user's home directory portably across Unix (`HOME`) and Windows
/// (`USERPROFILE`, `HOMEDRIVE` + `HOMEPATH`).
pub fn resolve_user_home_dir() -> Option<PathBuf> {
    if let Some(home) = std::env::var_os("HOME").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(home));
    }
    if let Some(profile) = std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(profile));
    }
    if let (Some(drive), Some(path)) = (
        std::env::var_os("HOMEDRIVE").filter(|v| !v.is_empty()),
        std::env::var_os("HOMEPATH").filter(|v| !v.is_empty()),
    ) {
        let mut combined = drive;
        combined.push(path);
        return Some(PathBuf::from(combined));
    }
    None
}

/// Strip Windows extended-length verbatim path prefixes (`\\?\C:\...` -> `C:\...`,
/// `\\?\UNC\server\share` -> `\\server\share`) from any path string.
/// Safe and idempotent on all platforms (Unix paths pass through unchanged).
pub fn strip_windows_verbatim_prefix_str(raw: &str) -> String {
    if let Some(unc_rest) = raw
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| raw.strip_prefix(r"\\?\unc\"))
    {
        return format!(r"\\{unc_rest}");
    }
    if let Some(rest) = raw.strip_prefix(r"\\?\") {
        // Only strip when followed by a drive prefix (`C:\...` or `C:/...` or `C:`)
        let bytes = rest.as_bytes();
        if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            return rest.to_string();
        }
    }
    raw.to_string()
}

/// Strip Windows extended-length verbatim path prefixes (`\\?\C:\...`, `\\?\UNC\...`) from a `Path`.
pub fn strip_windows_verbatim_prefix(path: &Path) -> PathBuf {
    let raw = path.to_string_lossy();
    let stripped = strip_windows_verbatim_prefix_str(&raw);
    if stripped == raw {
        path.to_path_buf()
    } else {
        PathBuf::from(stripped)
    }
}

/// Canonicalize `path` and strip Windows `\\?\` verbatim prefixes so downstream tools
/// (`git`, `cmd.exe`, LSP URIs, UI path prefix checks) receive clean standard paths.
pub fn canonicalize_clean(path: &Path) -> std::io::Result<PathBuf> {
    let canon = std::fs::canonicalize(path)?;
    Ok(strip_windows_verbatim_prefix(&canon))
}

/// Normalize a checkout / workspace directory path into a comparison key that treats
/// Windows `\\?\` verbatim prefixes, `/` vs `\`, trailing slashes, and Windows drive/path
/// case variations as equivalent while preserving POSIX case sensitivity.
pub fn normalize_workspace_cwd_key(raw: &str) -> String {
    let norm = orbit_protocol::normalize_conflict_file_path(raw);
    orbit_protocol::conflict_file_path_key(&norm, cfg!(windows))
}

/// Return `true` when two workspace/agent CWD paths refer to the same checkout directory
/// across POSIX and Windows path representations.
pub fn workspace_cwds_equivalent(a: &str, b: &str) -> bool {
    let ka = normalize_workspace_cwd_key(a);
    let kb = normalize_workspace_cwd_key(b);
    !ka.is_empty() && ka == kb
}

/// Normalize an edited file path relative to `agent_cwd` for Conflict Radar & workspace events.
/// Handles Windows `\\?\` verbatim prefixes, `\` separators, `.\` relative prefixes, UNC paths,
/// and Windows case-insensitive drive/path prefix stripping.
pub fn normalize_workspace_file_path(raw_path: &str, agent_cwd: &str) -> String {
    let norm_file = orbit_protocol::normalize_conflict_file_path(raw_path);
    if norm_file.is_empty() {
        return String::new();
    }
    let norm_cwd = orbit_protocol::normalize_conflict_file_path(agent_cwd);
    if norm_cwd.is_empty() {
        return norm_file;
    }

    let is_windows_path = cfg!(windows)
        || norm_cwd.starts_with("//")
        || (norm_cwd.len() >= 2
            && norm_cwd.as_bytes()[0].is_ascii_alphabetic()
            && norm_cwd.as_bytes()[1] == b':');
    let cwd_trimmed = norm_cwd.trim_end_matches('/');

    let relative_opt = if is_windows_path {
        let file_lower = norm_file.to_ascii_lowercase();
        let cwd_lower = cwd_trimmed.to_ascii_lowercase();
        if file_lower.starts_with(&cwd_lower) {
            let rest = &norm_file[cwd_trimmed.len()..];
            if let Some(after_slash) = rest.strip_prefix('/') {
                Some(after_slash)
            } else if rest.is_empty() {
                Some("")
            } else {
                None
            }
        } else {
            None
        }
    } else if let Some(rest) = norm_file.strip_prefix(cwd_trimmed) {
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
    let canon = tokio::fs::canonicalize(path).await?;
    Ok(strip_windows_verbatim_prefix(&canon))
}

/// Returns `true` if `path` represents a filesystem root on Unix (`/`) or Windows
/// (`\`, `C:\`, `C:/`, `C:`, `\\?\C:\`, `\\server\share\`).
pub fn is_filesystem_root_path(path: &Path) -> bool {
    if path.parent().is_none() {
        return true;
    }
    let raw = strip_windows_verbatim_prefix_str(&path.to_string_lossy());
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed == "/" || trimmed == "\\" {
        return true;
    }
    // Windows drive root: `C:`, `C:\`, `C:/`, `C:\\`
    let bytes = trimmed.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        let rest = &trimmed[2..];
        if rest.is_empty() || rest.chars().all(|c| c == '\\' || c == '/') {
            return true;
        }
    }
    // Windows UNC share root: `\\server\share` or `\\server\share\`
    if let Some(unc) = trimmed
        .strip_prefix(r"\\")
        .or_else(|| trimmed.strip_prefix("//"))
    {
        let parts: Vec<&str> = unc
            .split(['\\', '/'])
            .filter(|seg| !seg.is_empty())
            .collect();
        if parts.len() <= 2 {
            return true;
        }
    }
    // Fallback component check
    let has_normal = path.components().any(|c| matches!(c, Component::Normal(_)));
    !has_normal
}

/// Build ordered Windows executable candidate paths for `binary_name` inside `dir`, consulting
/// `pathext` (e.g. `".COM;.EXE;.BAT;.CMD"`) or default Windows executable extensions.
///
/// Works identically across all OSes so Windows lookup semantics can be unit-tested on Unix too.
pub fn windows_executable_candidates(
    dir: &Path,
    binary_name: &str,
    pathext: Option<&str>,
) -> Vec<PathBuf> {
    let trimmed = binary_name.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    let push_candidate = |out: &mut Vec<PathBuf>, seen: &mut HashSet<String>, p: PathBuf| {
        let key = p.to_string_lossy().to_ascii_lowercase();
        if seen.insert(key) {
            out.push(p);
        }
    };

    let raw_exts: Vec<String> = pathext
        .unwrap_or(".EXE;.CMD;.BAT;.COM")
        .split(';')
        .map(str::trim)
        .filter(|e| !e.is_empty())
        .map(|e| {
            let lower = e.to_ascii_lowercase();
            if lower.starts_with('.') {
                lower
            } else {
                format!(".{lower}")
            }
        })
        .collect();

    let lower_name = trimmed.to_ascii_lowercase();
    let already_has_exec_ext = raw_exts.iter().any(|ext| lower_name.ends_with(ext));

    if already_has_exec_ext {
        push_candidate(&mut out, &mut seen, dir.join(trimmed));
        return out;
    }

    // Prefer explicit Windows executable extensions first (avoid matching extensionless POSIX shims
    // like npm's `foo` shell script before `foo.cmd` / `foo.exe`!).
    for ext in &raw_exts {
        push_candidate(&mut out, &mut seen, dir.join(format!("{trimmed}{ext}")));
    }
    // Keep exact match as a last resort (e.g. explicitly provided custom binary)
    push_candidate(&mut out, &mut seen, dir.join(trimmed));
    out
}

/// Resolve an executable file inside `dir` taking Windows `PATHEXT` extensions into account.
pub fn find_executable_in_dir(
    dir: &Path,
    binary_name: &str,
    is_exec: fn(&Path) -> bool,
) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        let pathext = std::env::var("PATHEXT").ok();
        for candidate in windows_executable_candidates(dir, binary_name, pathext.as_deref()) {
            if is_exec(&candidate) {
                return Some(candidate);
            }
        }
        None
    }
    #[cfg(not(windows))]
    {
        let candidate = dir.join(binary_name);
        is_exec(&candidate).then_some(candidate)
    }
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
    #[cfg(windows)]
    {
        if let Some(pwsh) = find_windows_shell_in_path(&["pwsh.exe", "powershell.exe"]) {
            return pwsh;
        }
        std::env::var("COMSPEC")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "cmd.exe".to_string())
    }
    #[cfg(not(any(unix, windows)))]
    {
        "/bin/sh".to_string()
    }
}

#[cfg(windows)]
fn find_windows_shell_in_path(names: &[&str]) -> Option<String> {
    let path_env = std::env::var_os("PATH")?;
    for name in names {
        for dir in std::env::split_paths(&path_env) {
            let cand = dir.join(name);
            if cand.is_file() {
                return Some(cand.to_string_lossy().to_string());
            }
        }
    }
    None
}

/// Return `(program, args)` to execute a shell command string cleanly on the current platform.
pub fn shell_command_for_platform(
    command_str: &str,
    login_shell_on_unix: bool,
) -> (String, Vec<String>) {
    #[cfg(unix)]
    {
        let flag = if login_shell_on_unix { "-lc" } else { "-c" };
        (
            "/bin/sh".to_string(),
            vec![flag.to_string(), command_str.to_string()],
        )
    }
    #[cfg(windows)]
    {
        let _ = login_shell_on_unix;
        let comspec = std::env::var("COMSPEC")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "cmd.exe".to_string());
        (comspec, vec!["/C".to_string(), command_str.to_string()])
    }
    #[cfg(not(any(unix, windows)))]
    {
        let flag = if login_shell_on_unix { "-lc" } else { "-c" };
        (
            "/bin/sh".to_string(),
            vec![flag.to_string(), command_str.to_string()],
        )
    }
}

/// Build a `tokio::process::Command` executing `command_str` via the platform shell
/// (`/bin/sh -c`/`-lc` on Unix, `cmd.exe /C "<command_str>"` via `raw_arg` on Windows).
pub fn build_shell_command(
    command_str: &str,
    login_shell_on_unix: bool,
) -> tokio::process::Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let _ = login_shell_on_unix;
        let comspec = std::env::var("COMSPEC")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "cmd.exe".to_string());
        let mut std_cmd = std::process::Command::new(comspec);
        // `cmd.exe /C` strips outer quotes when wrapped in `"` and preserves inner quoted paths
        // and `&&`/`||` pipelines verbatim; `raw_arg` bypasses MSVC argv backslash-escaping.
        std_cmd
            .arg("/C")
            .raw_arg(format!("\"{command_str}\""))
            .creation_flags(WIN_CREATE_NO_WINDOW);
        tokio::process::Command::from(std_cmd)
    }
    #[cfg(not(windows))]
    {
        let (program, args) = shell_command_for_platform(command_str, login_shell_on_unix);
        let mut cmd = tokio::process::Command::new(program);
        cmd.args(args);
        cmd
    }
}

/// Replace an executable at `dst` with a staged file `tmp` safely across platforms.
///
/// On Windows, a running `.exe` cannot be overwritten in-place via `fs::rename`
/// (`ERROR_ACCESS_DENIED`), so this renames the active `dst` aside to `<stem>.exe.old.<pid>`
/// before moving `tmp -> dst` (rolling back on failure) and best-effort cleans stale backups.
pub fn replace_executable_safely(tmp: &Path, dst: &Path) -> std::io::Result<()> {
    #[cfg(windows)]
    {
        if let Some(parent) = dst.parent()
            && let Some(stem) = dst.file_stem().and_then(|s| s.to_str())
        {
            let stale_prefix = format!("{stem}.exe.old.");
            if let Ok(entries) = std::fs::read_dir(parent) {
                for entry in entries.flatten() {
                    let name = entry.file_name();
                    if name.to_string_lossy().starts_with(&stale_prefix) {
                        let _ = std::fs::remove_file(entry.path());
                    }
                }
            }
        }
        let backup = if dst.exists() {
            let b = dst.with_extension(format!("exe.old.{}", std::process::id()));
            let _ = std::fs::remove_file(&b);
            std::fs::rename(dst, &b)?;
            Some(b)
        } else {
            None
        };
        if let Err(err) = std::fs::rename(tmp, dst) {
            if let Some(ref b) = backup {
                let _ = std::fs::rename(b, dst);
            }
            return Err(err);
        }
        Ok(())
    }
    #[cfg(not(windows))]
    {
        std::fs::rename(tmp, dst)
    }
}

/// Isolate a child process in its own process group (Unix) or headless process group (Windows)
/// without using `unsafe`.
pub fn configure_isolated_process_group(cmd: &mut tokio::process::Command) {
    #[cfg(unix)]
    {
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        cmd.creation_flags(WIN_CREATE_NEW_PROCESS_GROUP | WIN_CREATE_NO_WINDOW);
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

/// Async, zero-`unsafe` process-tree termination (`kill -s KILL -- -<pid>` on Unix, `taskkill /PID <pid> /T /F` on Windows).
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
    #[cfg(windows)]
    {
        if pid <= 1 {
            return;
        }
        let pid_str = pid.to_string();
        let mut cmd = tokio::process::Command::new("taskkill");
        cmd.args(["/PID", &pid_str, "/T", "/F"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(WIN_CREATE_NO_WINDOW);
        let _ = cmd.status().await;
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
    #[cfg(windows)]
    {
        if pid <= 1 {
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
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_windows_verbatim_prefix_handles_drive_unc_and_unix_paths() {
        assert_eq!(
            strip_windows_verbatim_prefix_str(r"\\?\C:\Users\jess\orbit"),
            r"C:\Users\jess\orbit"
        );
        assert_eq!(strip_windows_verbatim_prefix_str(r"\\?\D:\"), r"D:\");
        assert_eq!(
            strip_windows_verbatim_prefix_str(r"\\?\UNC\fileserver\share\repo"),
            r"\\fileserver\share\repo"
        );
        assert_eq!(
            strip_windows_verbatim_prefix_str(r"\\?\unc\box\proj"),
            r"\\box\proj"
        );
        // Normal Windows and Unix paths remain untouched
        assert_eq!(
            strip_windows_verbatim_prefix_str(r"C:\Users\jess\orbit"),
            r"C:\Users\jess\orbit"
        );
        assert_eq!(
            strip_windows_verbatim_prefix_str("/Users/jess/Code/orbit"),
            "/Users/jess/Code/orbit"
        );
    }

    #[test]
    fn is_filesystem_root_path_rejects_unix_and_windows_drive_roots() {
        assert!(is_filesystem_root_path(Path::new("/")));
        assert!(is_filesystem_root_path(Path::new(r"\")));
        assert!(is_filesystem_root_path(Path::new(r"C:\")));
        assert!(is_filesystem_root_path(Path::new("C:/")));
        assert!(is_filesystem_root_path(Path::new("C:")));
        assert!(is_filesystem_root_path(Path::new(r"\\?\C:\")));
        assert!(is_filesystem_root_path(Path::new(r"\\server\share")));
        assert!(is_filesystem_root_path(Path::new(r"\\server\share\")));

        assert!(!is_filesystem_root_path(Path::new(r"C:\Users\jess\orbit")));
        assert!(!is_filesystem_root_path(Path::new(
            r"\\?\C:\Users\jess\orbit"
        )));
        assert!(!is_filesystem_root_path(Path::new(
            "/Users/jess/Code/orbit"
        )));
        assert!(!is_filesystem_root_path(Path::new(
            r"\\server\share\subdir"
        )));
    }

    #[test]
    fn windows_executable_candidates_respects_pathext_and_existing_extension() {
        let dir = Path::new(r"C:\Tools\bin");
        let cands = windows_executable_candidates(dir, "claude", Some(".EXE;.CMD;.BAT"));
        let names: Vec<String> = cands
            .iter()
            .filter_map(|p| p.file_name().map(|n| n.to_string_lossy().to_string()))
            .collect();
        assert_eq!(
            names,
            vec!["claude.exe", "claude.cmd", "claude.bat", "claude"]
        );

        let exact = windows_executable_candidates(dir, "node.exe", Some(".EXE;.CMD"));
        assert_eq!(exact.len(), 1);
        assert_eq!(
            exact[0]
                .file_name()
                .map(|n| n.to_string_lossy().to_string()),
            Some("node.exe".to_string())
        );

        let cmd_exact = windows_executable_candidates(dir, "codex.CMD", Some(".EXE;.CMD"));
        assert_eq!(cmd_exact.len(), 1);
    }

    #[test]
    fn shell_command_for_platform_returns_valid_shell_invocation() {
        let (prog, args) = shell_command_for_platform("echo hello", false);
        assert!(!prog.is_empty());
        assert_eq!(args.len(), 2);
        assert_eq!(args[1], "echo hello");
        #[cfg(unix)]
        {
            assert_eq!(prog, "/bin/sh");
            assert_eq!(args[0], "-c");
        }
        #[cfg(windows)]
        {
            assert_eq!(args[0], "/C");
        }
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
    fn windows_workspace_path_normalization_and_equivalence() {
        assert_eq!(
            normalize_workspace_cwd_key(r"\\?\C:\Users\Dev\Orbit\"),
            "c:/users/dev/orbit"
        );
        assert_eq!(
            normalize_workspace_cwd_key(r"c:/users/dev/orbit"),
            "c:/users/dev/orbit"
        );
        assert!(workspace_cwds_equivalent(
            r"\\?\C:\Users\Dev\Orbit\",
            r"c:\users\dev\orbit"
        ));
        assert!(workspace_cwds_equivalent(
            r"\\?\UNC\server\share\repo\",
            r"//SERVER/Share/repo"
        ));
        assert_eq!(
            normalize_workspace_file_path(
                r"\\?\C:\Users\Dev\Orbit\src\main.rs",
                r"c:/users/dev/orbit"
            ),
            "src/main.rs"
        );
        assert_eq!(
            normalize_workspace_file_path(r".\src\lib.rs", r"C:\Users\Dev\Orbit"),
            "src/lib.rs"
        );
    }
}
