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

/// Windows `CREATE_BREAKAWAY_FROM_JOB` flag: lets a detached helper escape the parent's Job
/// Object (Task Scheduler / SCM) when the job permits breakaway.
#[cfg(windows)]
pub const WIN_CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;

/// Pure detection of a non-interactive Windows service account context from `%USERPROFILE%`
/// / `%USERNAME%` (`LocalService`, `NetworkService`, `SYSTEM`, or machine accounts `HOST$`).
pub(crate) fn is_windows_service_profile(
    userprofile: Option<&str>,
    username: Option<&str>,
) -> bool {
    let profile = userprofile
        .unwrap_or_default()
        .replace('/', "\\")
        .to_ascii_lowercase();
    if profile.contains("\\serviceprofiles\\")
        || profile.ends_with("\\system32\\config\\systemprofile")
    {
        return true;
    }
    let user = username.unwrap_or_default().trim().to_ascii_lowercase();
    matches!(
        user.as_str(),
        "local service" | "network service" | "system"
    ) || (user.len() > 1 && user.ends_with('$'))
}

/// `true` when the current process runs as a non-interactive Windows service account (where
/// browsers cannot be opened and `%USERPROFILE%` is a service profile). Always `false` off Windows.
pub fn is_windows_service_context() -> bool {
    cfg!(windows)
        && is_windows_service_profile(
            std::env::var("USERPROFILE").ok().as_deref(),
            std::env::var("USERNAME").ok().as_deref(),
        )
}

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
///
/// On Windows `USERPROFILE` wins over `HOME`: Git Bash / MSYS / Cygwin and some enterprise
/// login scripts export a POSIX-flavoured `HOME` (e.g. `/c/Users/alice` or a network share),
/// which would otherwise split Orbit into two distinct `.orbit` identities depending on which
/// terminal launched the daemon. Unix keeps the conventional `HOME`-first order.
pub fn resolve_user_home_dir() -> Option<PathBuf> {
    resolve_user_home_dir_from(
        std::env::var_os("HOME"),
        std::env::var_os("USERPROFILE"),
        std::env::var_os("HOMEDRIVE"),
        std::env::var_os("HOMEPATH"),
        cfg!(windows),
    )
}

/// Pure, platform-independent home resolution used by [`resolve_user_home_dir`] (unit-testable
/// for both Windows and Unix precedence on any host).
pub(crate) fn resolve_user_home_dir_from(
    home: Option<std::ffi::OsString>,
    userprofile: Option<std::ffi::OsString>,
    homedrive: Option<std::ffi::OsString>,
    homepath: Option<std::ffi::OsString>,
    prefer_userprofile: bool,
) -> Option<PathBuf> {
    let home = home.filter(|v| !v.is_empty());
    let userprofile = userprofile.filter(|v| !v.is_empty());
    let ordered = if prefer_userprofile {
        [userprofile, home]
    } else {
        [home, userprofile]
    };
    if let Some(found) = ordered.into_iter().flatten().next() {
        return Some(PathBuf::from(found));
    }
    if let (Some(drive), Some(path)) = (
        homedrive.filter(|v| !v.is_empty()),
        homepath.filter(|v| !v.is_empty()),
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
        if let Some(ps) = resolve_windows_powershell_existing() {
            return ps.to_string_lossy().to_string();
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

/// Ordered PowerShell candidates on Windows: `pwsh.exe` on `PATH`, the PowerShell 7 MSI
/// default (`%ProgramFiles%\PowerShell\7\pwsh.exe`), `powershell.exe` on `PATH`, then the
/// always-present inbox `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`
/// (covers services / scheduled tasks launched with a minimal `PATH`).
///
/// Pure and platform-independent so the probe order is unit-testable on any host.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn windows_powershell_candidates(
    path_dirs: &[PathBuf],
    program_files: Option<&Path>,
    system_root: Option<&Path>,
) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push = |p: PathBuf| {
        if seen.insert(p.to_string_lossy().to_ascii_lowercase()) {
            out.push(p);
        }
    };
    for dir in path_dirs {
        push(dir.join("pwsh.exe"));
    }
    if let Some(pf) = program_files {
        push(pf.join("PowerShell").join("7").join("pwsh.exe"));
    }
    for dir in path_dirs {
        push(dir.join("powershell.exe"));
    }
    if let Some(root) = system_root {
        push(
            root.join("System32")
                .join("WindowsPowerShell")
                .join("v1.0")
                .join("powershell.exe"),
        );
    }
    out
}

/// Resolve the first existing PowerShell executable on Windows (see
/// [`windows_powershell_candidates`]).
#[cfg(windows)]
pub fn resolve_windows_powershell_existing() -> Option<PathBuf> {
    let path_dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default();
    let program_files = std::env::var_os("ProgramFiles")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    let system_root = windows_system_root();
    windows_powershell_candidates(&path_dirs, program_files.as_deref(), system_root.as_deref())
        .into_iter()
        .find(|cand| cand.is_file())
}

/// Resolve a PowerShell program to launch on Windows, falling back to the absolute inbox
/// `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe` path (or bare
/// `powershell.exe`) when nothing could be probed.
#[cfg(windows)]
pub fn resolve_windows_powershell() -> PathBuf {
    resolve_windows_powershell_existing().unwrap_or_else(|| {
        windows_system_root()
            .map(|root| {
                root.join("System32")
                    .join("WindowsPowerShell")
                    .join("v1.0")
                    .join("powershell.exe")
            })
            .unwrap_or_else(|| PathBuf::from("powershell.exe"))
    })
}

/// `%SystemRoot%` (or `%windir%`) on Windows.
#[cfg(windows)]
pub fn windows_system_root() -> Option<PathBuf> {
    std::env::var_os("SystemRoot")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("windir").filter(|v| !v.is_empty()))
        .map(PathBuf::from)
}

/// Absolute `%SystemRoot%\System32\<tool>` path when it exists (defeats `PATH` hijacking of
/// inbox tools such as `icacls.exe` / `whoami.exe`), else the bare tool name.
#[cfg(windows)]
pub fn windows_system32_tool(tool: &str) -> PathBuf {
    windows_system_root()
        .map(|root| root.join("System32").join(tool))
        .filter(|p| p.is_file())
        .unwrap_or_else(|| PathBuf::from(tool))
}

/// Encode a PowerShell script for `-EncodedCommand` (Base64 of UTF-16LE), which sidesteps every
/// MSVC/`CommandLineToArgvW` quoting rule because the payload is pure `[A-Za-z0-9+/=]`.
pub fn encode_powershell_command(script: &str) -> String {
    use base64::Engine as _;
    let utf16: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    base64::engine::general_purpose::STANDARD.encode(utf16)
}

/// Quote `raw` as a single-quoted PowerShell literal (no variable expansion; `'` doubled).
pub fn powershell_single_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "''"))
}

/// PowerShell preamble switching console input/output + pipeline encodings to UTF-8 (BOM-less)
/// and asking Python children for UTF-8 stdio, so CJK/emoji output renders correctly in ConPTY.
pub const POWERSHELL_UTF8_PREAMBLE: &str = "try { $__orbitUtf8 = New-Object System.Text.UTF8Encoding $false; [Console]::InputEncoding = $__orbitUtf8; [Console]::OutputEncoding = $__orbitUtf8; $OutputEncoding = $__orbitUtf8 } catch {}; if (-not $env:PYTHONUTF8) { $env:PYTHONUTF8 = '1' }; ";

/// Build the PowerShell script used to run a terminal `initial_command` on Windows: UTF-8
/// console init, then the *exact* legacy `cmd.exe /d /s /c "<command>"` semantics (so existing
/// `orbit.json` scripts using `&&`, `%VAR%` or quoted paths keep working) launched through
/// `ProcessStartInfo.Arguments` - a raw command line that is never re-quoted.
pub fn windows_initial_command_script(command: &str) -> String {
    let raw_args = format!("/d /s /c \"{command}\"");
    format!(
        "{POWERSHELL_UTF8_PREAMBLE}$__orbitComspec = if ($env:ComSpec) {{ $env:ComSpec }} else {{ 'cmd.exe' }}; $__orbitPsi = New-Object System.Diagnostics.ProcessStartInfo $__orbitComspec; $__orbitPsi.Arguments = {}; $__orbitPsi.UseShellExecute = $false; $__orbitProc = [System.Diagnostics.Process]::Start($__orbitPsi); $__orbitProc.WaitForExit(); exit $__orbitProc.ExitCode",
        powershell_single_quote(&raw_args)
    )
}

/// Build `(program, args)` running a PowerShell `script` headlessly with zero quoting surface.
pub fn powershell_encoded_invocation(powershell: &str, script: &str) -> (String, Vec<String>) {
    (
        powershell.to_string(),
        vec![
            "-NoLogo".to_string(),
            "-NoProfile".to_string(),
            "-EncodedCommand".to_string(),
            encode_powershell_command(script),
        ],
    )
}

/// Return `(program, args)` launching a terminal `initial_command` on the current platform.
///
/// Unix: identical to [`shell_command_for_platform`] (`/bin/sh -c`/`-lc`).
/// Windows: `powershell -NoLogo -NoProfile -EncodedCommand <utf16le-b64>` running
/// [`windows_initial_command_script`] (UTF-8 code page + uncorrupted `cmd /c` semantics). When
/// no PowerShell exists at all, falls back to `cmd.exe /d /s /c <command>`.
pub fn terminal_initial_command_for_platform(
    command_str: &str,
    login_shell_on_unix: bool,
) -> (String, Vec<String>) {
    #[cfg(windows)]
    {
        let _ = login_shell_on_unix;
        if let Some(ps) = resolve_windows_powershell_existing() {
            return powershell_encoded_invocation(
                &ps.to_string_lossy(),
                &windows_initial_command_script(command_str),
            );
        }
        let comspec = std::env::var("COMSPEC")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "cmd.exe".to_string());
        (
            comspec,
            vec![
                "/d".to_string(),
                "/s".to_string(),
                "/c".to_string(),
                command_str.to_string(),
            ],
        )
    }
    #[cfg(not(windows))]
    {
        shell_command_for_platform(command_str, login_shell_on_unix)
    }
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

// ==================== PRIVATE PATH HARDENING (W-P0-05) ====================

/// Return `true` when `meta` (from `symlink_metadata`) describes a symlink or a Windows
/// name-surrogate reparse point (symbolic link *or* NTFS junction / mount point).
///
/// Rust's `FileType::is_symlink()` on Windows already reports every name-surrogate reparse tag
/// (`IO_REPARSE_TAG_SYMLINK`, `IO_REPARSE_TAG_MOUNT_POINT`), while deliberately *not* flagging
/// data reparse points such as OneDrive cloud placeholders that are safe to read in place.
pub fn metadata_is_link_or_reparse_point(meta: &std::fs::Metadata) -> bool {
    let ft = meta.file_type();
    #[cfg(windows)]
    {
        use std::os::windows::fs::FileTypeExt;
        ft.is_symlink() || ft.is_symlink_dir() || ft.is_symlink_file()
    }
    #[cfg(not(windows))]
    {
        ft.is_symlink()
    }
}

/// Fail closed (`PermissionDenied`) when `path` exists as a symlink / junction / reparse point.
/// Missing paths are accepted (callers create them afterwards).
pub fn reject_link_or_reparse_point(path: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if metadata_is_link_or_reparse_point(&meta) => Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "refusing to use symlink/reparse point as private Orbit path: {}",
                path.display()
            ),
        )),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Restrict an existing private directory to the current user: Unix `0700` + symlink rejection;
/// Windows reparse-point rejection + protected DACL (`icacls /inheritance:r /grant:r`) granting
/// only the current user SID, `SYSTEM` and `BUILTIN\Administrators` (inherited by children).
pub fn harden_private_dir(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    }
    #[cfg(windows)]
    apply_windows_private_acl(path, true)?;
    Ok(())
}

/// Restrict an existing private file to the current user (Unix `0600`; Windows protected DACL).
pub fn harden_private_file(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    #[cfg(windows)]
    apply_windows_private_acl(path, false)?;
    Ok(())
}

/// `create_dir_all` + [`harden_private_dir`], rejecting a pre-planted symlink at `path`.
pub fn ensure_private_dir_hardened(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    std::fs::create_dir_all(path)?;
    harden_private_dir(path)
}

/// Best-effort variant used on non-critical paths: hardening failures are logged, symlink /
/// reparse-point rejections are still propagated (fail closed).
pub fn harden_private_file_logged(path: &Path) -> std::io::Result<()> {
    reject_link_or_reparse_point(path)?;
    if let Err(err) = harden_private_file(path) {
        tracing::warn!(path = %path.display(), error = %err, "failed to harden private file permissions");
    }
    Ok(())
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

/// Never-failing directory hardening. Symlinked / junctioned directories (e.g. a relocated
/// `ORBIT_HOME`) are skipped silently so existing layouts keep working.
pub fn harden_private_dir_best_effort(path: &Path) {
    #[cfg(windows)]
    static HARDENED_DIRS: std::sync::LazyLock<std::sync::Mutex<HashSet<PathBuf>>> =
        std::sync::LazyLock::new(|| std::sync::Mutex::new(HashSet::new()));
    #[cfg(windows)]
    if HARDENED_DIRS.lock().is_ok_and(|set| set.contains(path)) {
        return;
    }
    match std::fs::symlink_metadata(path) {
        Ok(meta) if metadata_is_link_or_reparse_point(&meta) => {}
        Ok(_) => match harden_private_dir(path) {
            Ok(()) =>
            {
                #[cfg(windows)]
                if let Ok(mut set) = HARDENED_DIRS.lock() {
                    set.insert(path.to_path_buf());
                }
            }
            Err(err) => {
                tracing::warn!(path = %path.display(), error = %err, "failed to harden private directory permissions");
            }
        },
        Err(_) => {}
    }
}

/// Well-known Windows SIDs granted on private Orbit paths.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const WINDOWS_SID_LOCAL_SYSTEM: &str = "S-1-5-18";
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const WINDOWS_SID_BUILTIN_ADMINISTRATORS: &str = "S-1-5-32-544";

/// Parse the SID out of `whoami /user /fo csv /nh` output (`"host\alice","S-1-5-21-..."`).
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn parse_whoami_user_sid_csv(raw: &str) -> Option<String> {
    raw.lines().find_map(|line| {
        line.split(',')
            .map(|field| field.trim().trim_matches('"').trim())
            .find(|field| {
                field.len() > 4
                    && field.starts_with("S-1-")
                    && field[4..].chars().all(|c| c.is_ascii_digit() || c == '-')
            })
            .map(str::to_string)
    })
}

/// Build the `icacls.exe` argument vector restricting `path` to `current_user` + `SYSTEM` +
/// `Administrators`. `current_user` is either a SID (`S-1-5-...`, emitted as `*S-1-5-...`) or an
/// account name (`DOMAIN\user`). Directories use `(OI)(CI)` so new children inherit the DACL.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn windows_private_acl_icacls_args(
    path: &Path,
    current_user: &str,
    is_dir: bool,
) -> Vec<std::ffi::OsString> {
    let inherit = if is_dir { "(OI)(CI)" } else { "" };
    let principal = |p: &str| {
        if p.starts_with("S-1-") {
            format!("*{p}")
        } else {
            p.to_string()
        }
    };
    let mut args: Vec<std::ffi::OsString> = vec![
        strip_windows_verbatim_prefix(path).into_os_string(),
        "/inheritance:r".into(),
        "/grant:r".into(),
        format!("{}:{inherit}F", principal(current_user)).into(),
        format!("{}:{inherit}F", principal(WINDOWS_SID_LOCAL_SYSTEM)).into(),
        format!(
            "{}:{inherit}F",
            principal(WINDOWS_SID_BUILTIN_ADMINISTRATORS)
        )
        .into(),
    ];
    args.push("/Q".into());
    args
}

/// Current Windows user principal (SID via `whoami /user`, falling back to
/// `%USERDOMAIN%\%USERNAME%`), cached for the process lifetime.
#[cfg(windows)]
fn windows_current_user_principal() -> Option<String> {
    static CACHE: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    CACHE
        .get_or_init(|| {
            let sid = headless_std_command(windows_system32_tool("whoami.exe"))
                .args(["/user", "/fo", "csv", "/nh"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()
                .filter(|o| o.status.success())
                .and_then(|o| parse_whoami_user_sid_csv(&String::from_utf8_lossy(&o.stdout)));
            sid.or_else(|| {
                let user = std::env::var("USERNAME")
                    .ok()
                    .filter(|u| !u.trim().is_empty())?;
                Some(
                    match std::env::var("USERDOMAIN")
                        .ok()
                        .filter(|d| !d.trim().is_empty())
                    {
                        Some(domain) => format!("{domain}\\{user}"),
                        None => user,
                    },
                )
            })
        })
        .clone()
}

#[cfg(windows)]
fn apply_windows_private_acl(path: &Path, is_dir: bool) -> std::io::Result<()> {
    let Some(principal) = windows_current_user_principal() else {
        return Err(std::io::Error::other(
            "cannot determine current Windows user SID; refusing to rewrite DACL",
        ));
    };
    let args = windows_private_acl_icacls_args(path, &principal, is_dir);
    let out = headless_std_command(windows_system32_tool("icacls.exe"))
        .args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output()?;
    if out.status.success() {
        Ok(())
    } else {
        Err(std::io::Error::other(format!(
            "icacls failed to restrict {}: {}",
            path.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        )))
    }
}

/// Atomically write `bytes` to a private file (`0600` / protected DACL): temp file in the same
/// directory + hardening + [`atomic_replace_file`]. Rejects a symlink / reparse point at `path`.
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
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    let tmp_path = tmp.into_temp_path();
    harden_private_file_logged(&tmp_path)?;
    atomic_replace_file(&tmp_path, path)?;
    // Ownership moved to `path`; disarm the TempPath drop-cleanup.
    let _ = tmp_path.keep();
    Ok(())
}

// ==================== ATOMIC REPLACE & ROBUST REMOVAL (W-P3-08 / W-P1-25) ====================

/// Classify raw OS errors that are *transient* on Windows: `ERROR_ACCESS_DENIED` (5, pending
/// delete / AV scan), `ERROR_SHARING_VIOLATION` (32), `ERROR_LOCK_VIOLATION` (33) and
/// `ERROR_DIR_NOT_EMPTY` (145, indexer still enumerating). Always `false` off Windows.
pub(crate) fn is_transient_windows_fs_error_code(code: Option<i32>, windows: bool) -> bool {
    windows && matches!(code, Some(5 | 32 | 33 | 145))
}

fn is_transient_fs_error(err: &std::io::Error) -> bool {
    is_transient_windows_fs_error_code(err.raw_os_error(), cfg!(windows))
}

/// Retry `op` with short exponential backoff while it fails with a transient Windows sharing
/// violation (antivirus / Search indexer / editor briefly holding the file). Non-Windows
/// platforms run `op` exactly once.
pub fn retry_transient_fs_op<T>(
    total_budget: std::time::Duration,
    mut op: impl FnMut() -> std::io::Result<T>,
) -> std::io::Result<T> {
    let started = std::time::Instant::now();
    let mut delay = std::time::Duration::from_millis(10);
    loop {
        match op() {
            Ok(v) => return Ok(v),
            Err(err) if is_transient_fs_error(&err) && started.elapsed() < total_budget => {
                std::thread::sleep(delay);
                delay = (delay * 2).min(std::time::Duration::from_millis(400));
            }
            Err(err) => return Err(err),
        }
    }
}

/// Atomically publish `tmp` at `dst` (`rename`), retrying Windows `ERROR_SHARING_VIOLATION` /
/// `ERROR_ACCESS_DENIED` for up to ~1s. Identical to `std::fs::rename` on Unix.
pub fn atomic_replace_file(tmp: &Path, dst: &Path) -> std::io::Result<()> {
    retry_transient_fs_op(std::time::Duration::from_millis(1000), || {
        std::fs::rename(tmp, dst)
    })
}

/// Clear the read-only attribute on every file below `root` without following symlinks /
/// junctions (git marks `.git/objects/pack/*` read-only, which makes `remove_dir_all` fail with
/// `ERROR_ACCESS_DENIED` on Windows).
#[cfg(windows)]
#[allow(clippy::permissions_set_readonly_false)] // Windows-only: clears FILE_ATTRIBUTE_READONLY.
pub fn clear_readonly_recursive(root: &Path) {
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if metadata_is_link_or_reparse_point(&meta) {
                continue;
            }
            if meta.permissions().readonly() {
                let mut perms = meta.permissions();
                perms.set_readonly(false);
                let _ = std::fs::set_permissions(&path, perms);
            }
            if meta.is_dir() {
                stack.push(path);
            }
        }
    }
}

/// Bounded exponential backoff schedule (~2.5s total) for Windows directory teardown retries.
pub const WINDOWS_TEARDOWN_BACKOFF_MS: [u64; 6] = [50, 100, 200, 400, 800, 950];

/// `remove_dir_all` that tolerates Windows handle races: on a transient failure it clears
/// read-only bits (`.git/objects/pack/*`) and retries with bounded exponential backoff (~2.5s).
/// A missing directory counts as success. Unix performs a single `remove_dir_all`.
pub fn remove_dir_all_robust(path: &Path) -> std::io::Result<()> {
    let long = windows_long_path(path);
    let mut attempt = 0usize;
    loop {
        match std::fs::remove_dir_all(&long) {
            Ok(()) => return Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(err) => {
                let retryable = is_transient_fs_error(&err)
                    || (cfg!(windows) && err.kind() == std::io::ErrorKind::PermissionDenied);
                let Some(delay) = WINDOWS_TEARDOWN_BACKOFF_MS.get(attempt).copied() else {
                    return Err(err);
                };
                if !retryable {
                    return Err(err);
                }
                #[cfg(windows)]
                clear_readonly_recursive(&long);
                std::thread::sleep(std::time::Duration::from_millis(delay));
                attempt += 1;
            }
        }
    }
}

/// Async wrapper over [`remove_dir_all_robust`] (runs on the blocking pool). On Windows the
/// read-only bits of a nested `.git/objects/pack` (primary checkouts / pool dirs) are cleared
/// proactively before the first attempt.
pub async fn remove_dir_all_robust_async(path: &Path) -> std::io::Result<()> {
    let owned = path.to_path_buf();
    tokio::task::spawn_blocking(move || {
        #[cfg(windows)]
        {
            let pack = owned.join(".git").join("objects").join("pack");
            if pack.is_dir() {
                clear_readonly_recursive(&pack);
            }
        }
        remove_dir_all_robust(&owned)
    })
    .await
    .map_err(std::io::Error::other)?
}

/// Heuristic: does `git worktree remove` stderr describe a transient Windows handle / lock race
/// (watcher, AV, indexer, editor) worth retrying?
pub fn is_transient_git_worktree_remove_error(stderr: &str) -> bool {
    let lower = stderr.to_ascii_lowercase();
    [
        "permission denied",
        "access is denied",
        "being used by another process",
        "directory not empty",
        "device or resource busy",
        "resource temporarily unavailable",
        "invalid argument",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

/// Run `op` until it reports success; on Windows retry with [`WINDOWS_TEARDOWN_BACKOFF_MS`]
/// (bounded ~2.5s) while `op` reports a retryable failure. Unix runs `op` exactly once.
/// `op` returns `Ok(())` on success, `Err(true)` for retryable and `Err(false)` for permanent
/// failures. Returns `true` on success.
pub async fn retry_with_windows_backoff_async<F, Fut>(mut op: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Result<(), bool>>,
{
    let mut attempt = 0usize;
    loop {
        match op().await {
            Ok(()) => return true,
            Err(retryable) => {
                if !cfg!(windows) || !retryable {
                    return false;
                }
                let Some(delay) = WINDOWS_TEARDOWN_BACKOFF_MS.get(attempt).copied() else {
                    return false;
                };
                tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
                attempt += 1;
            }
        }
    }
}

// ==================== WINDOWS LONG PATHS (W-P1-24) ====================

/// Paths longer than this get an internal `\\?\` prefix on Windows during recursive FS work.
pub const WINDOWS_LONG_PATH_THRESHOLD: usize = 240;

/// Pure helper: return the `\\?\`-prefixed form of an absolute Windows path string longer than
/// `threshold` (drive paths -> `\\?\C:\...`, UNC -> `\\?\UNC\server\share\...`), normalizing
/// `/` to `\`. Returns `None` for short, relative, or already-verbatim paths.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn windows_long_path_str(raw: &str, threshold: usize) -> Option<String> {
    if raw.len() <= threshold || raw.starts_with(r"\\?\") || raw.starts_with(r"\\.\") {
        return None;
    }
    let normalized = raw.replace('/', "\\");
    let bytes = normalized.as_bytes();
    if bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'\\' {
        if normalized.split('\\').any(|seg| seg == "." || seg == "..") {
            return None;
        }
        return Some(format!(r"\\?\{normalized}"));
    }
    if let Some(unc) = normalized.strip_prefix(r"\\") {
        if unc.split('\\').any(|seg| seg == "." || seg == "..") {
            return None;
        }
        return Some(format!(r"\\?\UNC\{unc}"));
    }
    None
}

/// On Windows, prefix deep absolute paths (> [`WINDOWS_LONG_PATH_THRESHOLD`]) with `\\?\` for
/// internal recursive FS calls (bypasses `MAX_PATH`). Identity elsewhere. Callers must keep the
/// clean (stripped) path at API / UI / child-process boundaries.
pub fn windows_long_path(path: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(prefixed) =
            windows_long_path_str(&path.to_string_lossy(), WINDOWS_LONG_PATH_THRESHOLD)
        {
            return PathBuf::from(prefixed);
        }
    }
    path.to_path_buf()
}

// ==================== WINDOWS JOB OBJECTS (W-P1-27 / W-P1-30) ====================

/// RAII guard owning a Windows `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` Job Object: dropping it (or
/// the daemon crashing) terminates the entire assigned process tree, including grandchildren
/// that outlived a `cmd.exe` / `npm.cmd` wrapper. A zero-sized no-op on Unix.
pub struct ProcessJobGuard {
    #[cfg(windows)]
    _job: win32job::Job,
}

impl Drop for ProcessJobGuard {
    fn drop(&mut self) {
        // `_job` (`win32job::Job`) drops immediately after this body, closing the Windows Job
        // Object handle and terminating all processes in the job (`KILL_ON_JOB_CLOSE`).
    }
}

impl std::fmt::Debug for ProcessJobGuard {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProcessJobGuard").finish_non_exhaustive()
    }
}

/// Assign a spawned tokio child to a fresh kill-on-close Job Object (Windows). Returns `None`
/// on Unix or when the OS refuses (e.g. nested job without breakaway rights); callers keep their
/// existing `taskkill /T` / process-group fallback in that case.
pub fn assign_child_to_kill_on_close_job(child: &tokio::process::Child) -> Option<ProcessJobGuard> {
    #[cfg(windows)]
    {
        let handle = child.raw_handle()?;
        assign_raw_handle_to_kill_on_close_job(handle as isize)
    }
    #[cfg(not(windows))]
    {
        let _ = child;
        None
    }
}

/// `std::process::Child` variant of [`assign_child_to_kill_on_close_job`].
pub fn assign_std_child_to_kill_on_close_job(
    child: &std::process::Child,
) -> Option<ProcessJobGuard> {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        assign_raw_handle_to_kill_on_close_job(child.as_raw_handle() as isize)
    }
    #[cfg(not(windows))]
    {
        let _ = child;
        None
    }
}

#[cfg(windows)]
fn assign_raw_handle_to_kill_on_close_job(handle: isize) -> Option<ProcessJobGuard> {
    let mut info = win32job::ExtendedLimitInfo::new();
    info.limit_kill_on_job_close();
    let job = match win32job::Job::create_with_limit_info(&info) {
        Ok(job) => job,
        Err(err) => {
            tracing::debug!(error = %err, "failed to create kill-on-close job object");
            return None;
        }
    };
    if let Err(err) = job.assign_process(handle) {
        tracing::debug!(error = %err, "failed to assign child to kill-on-close job object");
        return None;
    }
    Some(ProcessJobGuard { _job: job })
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
    fn resolve_user_home_prefers_userprofile_on_windows_and_home_on_unix() {
        use std::ffi::OsString;
        let home = Some(OsString::from("/c/Users/alice"));
        let profile = Some(OsString::from(r"C:\Users\alice"));
        assert_eq!(
            resolve_user_home_dir_from(home.clone(), profile.clone(), None, None, true),
            Some(PathBuf::from(r"C:\Users\alice"))
        );
        assert_eq!(
            resolve_user_home_dir_from(home.clone(), profile.clone(), None, None, false),
            Some(PathBuf::from("/c/Users/alice"))
        );
        // Empty USERPROFILE falls back to HOME, then HOMEDRIVE+HOMEPATH.
        assert_eq!(
            resolve_user_home_dir_from(home, Some(OsString::new()), None, None, true),
            Some(PathBuf::from("/c/Users/alice"))
        );
        assert_eq!(
            resolve_user_home_dir_from(
                None,
                None,
                Some(OsString::from("D:")),
                Some(OsString::from(r"\Users\bob")),
                true
            ),
            Some(PathBuf::from(r"D:\Users\bob"))
        );
        assert_eq!(
            resolve_user_home_dir_from(None, None, None, None, true),
            None
        );
    }

    #[test]
    fn windows_powershell_candidates_probe_pwsh7_and_system_root_fallbacks() {
        let path_dirs = vec![PathBuf::from(r"C:\tools"), PathBuf::from(r"C:\bin")];
        let cands = windows_powershell_candidates(
            &path_dirs,
            Some(Path::new(r"C:\Program Files")),
            Some(Path::new(r"C:\Windows")),
        );
        let rendered: Vec<String> = cands
            .iter()
            .map(|p| p.to_string_lossy().replace('/', "\\"))
            .collect();
        assert_eq!(rendered.len(), 6);
        assert!(rendered[0].ends_with(r"tools\pwsh.exe"));
        assert!(rendered[1].ends_with(r"bin\pwsh.exe"));
        assert!(rendered[2].ends_with(r"PowerShell\7\pwsh.exe"));
        assert!(rendered[3].ends_with(r"tools\powershell.exe"));
        assert!(rendered[4].ends_with(r"bin\powershell.exe"));
        assert!(rendered[5].ends_with(r"System32\WindowsPowerShell\v1.0\powershell.exe"));
    }

    #[test]
    fn encode_powershell_command_is_utf16le_base64() {
        use base64::Engine as _;
        // Known vector: `dir` -> UTF-16LE `64 00 69 00 72 00`.
        assert_eq!(encode_powershell_command("dir"), "ZABpAHIA");
        let script = windows_initial_command_script(r#"echo "héllo 世界" && npm run dev"#);
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(encode_powershell_command(&script))
            .expect("decode b64");
        let units: Vec<u16> = decoded
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u16::from_le_bytes(*c))
            .collect();
        assert_eq!(String::from_utf16(&units).expect("utf16"), script);
        let (prog, args) = powershell_encoded_invocation("pwsh.exe", &script);
        assert_eq!(prog, "pwsh.exe");
        assert_eq!(&args[..3], &["-NoLogo", "-NoProfile", "-EncodedCommand"]);
        assert!(
            args[3]
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '='))
        );
    }

    #[test]
    fn windows_initial_command_script_preserves_cmd_semantics_and_utf8() {
        let script = windows_initial_command_script(r#"cd "C:\it's here" && echo %PORT%"#);
        assert!(script.starts_with(POWERSHELL_UTF8_PREAMBLE));
        assert!(script.contains("[Console]::OutputEncoding"));
        // Raw cmd line is embedded as a single-quoted literal with `'` doubled, verbatim quotes.
        assert!(script.contains(r#"'/d /s /c "cd "C:\it''s here" && echo %PORT%"'"#));
        assert!(script.contains("exit $__orbitProc.ExitCode"));
    }

    #[test]
    fn parse_whoami_sid_and_build_icacls_args() {
        assert_eq!(
            parse_whoami_user_sid_csv("\"desktop-1\\alice\",\"S-1-5-21-1-2-3-1001\"\r\n"),
            Some("S-1-5-21-1-2-3-1001".to_string())
        );
        assert_eq!(
            parse_whoami_user_sid_csv("\"nt authority\\local service\",\"S-1-5-19\""),
            Some("S-1-5-19".to_string())
        );
        assert_eq!(parse_whoami_user_sid_csv("garbage"), None);

        let dir_args: Vec<String> = windows_private_acl_icacls_args(
            Path::new(r"\\?\C:\Users\alice\.orbit"),
            "S-1-5-21-9",
            true,
        )
        .into_iter()
        .map(|a| a.to_string_lossy().to_string())
        .collect();
        assert_eq!(
            dir_args,
            vec![
                r"C:\Users\alice\.orbit",
                "/inheritance:r",
                "/grant:r",
                "*S-1-5-21-9:(OI)(CI)F",
                "*S-1-5-18:(OI)(CI)F",
                "*S-1-5-32-544:(OI)(CI)F",
                "/Q",
            ]
        );
        let file_args: Vec<String> = windows_private_acl_icacls_args(
            Path::new(r"C:\Users\alice\.orbit\pairing-secret"),
            r"CORP\alice",
            false,
        )
        .into_iter()
        .map(|a| a.to_string_lossy().to_string())
        .collect();
        assert_eq!(file_args[3], r"CORP\alice:F");
        assert_eq!(file_args[4], "*S-1-5-18:F");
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
    fn transient_windows_fs_error_classification_is_windows_only() {
        for code in [5, 32, 33, 145] {
            assert!(is_transient_windows_fs_error_code(Some(code), true));
            assert!(!is_transient_windows_fs_error_code(Some(code), false));
        }
        assert!(!is_transient_windows_fs_error_code(Some(2), true));
        assert!(!is_transient_windows_fs_error_code(None, true));
    }

    #[test]
    fn retry_transient_fs_op_retries_only_transient_errors() {
        let mut calls = 0;
        let res: std::io::Result<u8> =
            retry_transient_fs_op(std::time::Duration::from_millis(200), || {
                calls += 1;
                Err(std::io::Error::from(std::io::ErrorKind::NotFound))
            });
        assert!(res.is_err());
        assert_eq!(calls, 1, "non-transient errors must not be retried");
        let ok =
            retry_transient_fs_op(std::time::Duration::from_millis(200), || Ok(7u8)).expect("ok");
        assert_eq!(ok, 7);
    }

    #[test]
    fn remove_dir_all_robust_handles_missing_and_readonly_trees() {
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
    fn windows_long_path_str_prefixes_only_deep_absolute_paths() {
        let deep = format!(r"C:\work\{}\file.rs", "a".repeat(250));
        let prefixed = windows_long_path_str(&deep, WINDOWS_LONG_PATH_THRESHOLD).expect("prefix");
        assert!(prefixed.starts_with(r"\\?\C:\work\"));
        let deep_fwd = deep.replace('\\', "/");
        assert_eq!(
            windows_long_path_str(&deep_fwd, WINDOWS_LONG_PATH_THRESHOLD).as_deref(),
            Some(prefixed.as_str())
        );
        let unc = format!(r"\\server\share\{}", "b".repeat(250));
        assert!(
            windows_long_path_str(&unc, WINDOWS_LONG_PATH_THRESHOLD)
                .expect("unc")
                .starts_with(r"\\?\UNC\server\share\")
        );
        assert_eq!(windows_long_path_str(r"C:\short", 240), None);
        assert_eq!(windows_long_path_str(&format!(r"\\?\{deep}"), 240), None);
        assert_eq!(windows_long_path_str(&format!("rel\\{deep}"), 240), None);
        assert_eq!(
            windows_long_path_str(&format!(r"C:\x\..\{}", "c".repeat(250)), 240),
            None
        );
        // Identity on non-Windows hosts.
        #[cfg(not(windows))]
        assert_eq!(windows_long_path(Path::new(&deep)), PathBuf::from(&deep));
    }

    #[cfg(not(windows))]
    #[tokio::test]
    async fn job_object_assignment_is_noop_off_windows() {
        let mut child = tokio::process::Command::new("/bin/sh")
            .args(["-c", "exit 0"])
            .spawn()
            .expect("spawn");
        assert!(assign_child_to_kill_on_close_job(&child).is_none());
        let _ = child.wait().await;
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
