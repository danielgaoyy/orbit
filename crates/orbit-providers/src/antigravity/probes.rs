//! Antigravity data directory resolution, serialized probe locking (`AgyProbeGuard`),
//! quota/credits CLI probing (`/usage`, `/credits`), and ACP model catalog probing.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use orbit_protocol::{
    ProviderKind, ProviderModelCatalog, ProviderModelSpec, ProviderQuotaSnapshot, QuotaProbeStatus,
    QuotaWindow, ReasoningEffort, ThinkingOptionSpec,
};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

pub(super) static AGY_DATA_DIR_OVERRIDE: std::sync::OnceLock<std::sync::RwLock<Option<PathBuf>>> =
    std::sync::OnceLock::new();

/// Register an in-process override for Antigravity's data directory (for deterministic E2E tests).
pub fn set_agy_data_dir_override(dir: Option<PathBuf>) {
    let lock = AGY_DATA_DIR_OVERRIDE.get_or_init(|| std::sync::RwLock::new(None));
    if let Ok(mut guard) = lock.write() {
        *guard = dir;
    }
}

pub(super) fn resolve_agy_data_dir_with_extra_env(extra_env: &HashMap<String, String>) -> PathBuf {
    if let Some(dir) = extra_env
        .get("ANTIGRAVITY_EXECUTABLE_DATA_DIR")
        .map(String::as_str)
        .filter(|s| !s.trim().is_empty())
    {
        return PathBuf::from(dir);
    }
    resolve_agy_data_dir()
}

pub fn resolve_agy_data_dir() -> PathBuf {
    if let Some(lock) = AGY_DATA_DIR_OVERRIDE.get()
        && let Ok(guard) = lock.read()
        && let Some(ref dir) = *guard
    {
        return dir.clone();
    }
    if let Ok(dir) = std::env::var("ANTIGRAVITY_EXECUTABLE_DATA_DIR")
        && !dir.trim().is_empty()
    {
        return PathBuf::from(dir);
    }
    let rel = std::env::var("ANTIGRAVITY_CONFIG_REL_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "antigravity-cli".into());
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".gemini")
        .join(rel)
}

// --- Quota & Credits Probing (`agy -p /usage --output-format json`) ---

#[derive(Deserialize)]
pub(super) struct AgyUsageEnvelope {
    pub(super) status: Option<String>,
    pub(super) error: Option<String>,
    pub(super) response: Option<String>,
    pub(super) command: Option<AgyUsageCmd>,
}

#[derive(Deserialize)]
pub(super) struct AgyUsageCmd {
    pub(super) data: Option<AgyUsageData>,
}

#[derive(Deserialize)]
pub(super) struct AgyUsageData {
    pub(super) email: Option<String>,
    pub(super) account: Option<String>,
    pub(super) tier: Option<String>,
    pub(super) plan: Option<String>,
    pub(super) remaining_credits: Option<f64>,
    pub(super) groups: Option<Vec<AgyUsageGroup>>,
}

#[derive(Deserialize)]
pub(super) struct AgyUsageGroup {
    pub(super) name: String,
    pub(super) buckets: Option<Vec<AgyUsageBucket>>,
}

#[derive(Deserialize)]
pub(super) struct AgyUsageBucket {
    pub(super) name: String,
    pub(super) remaining_fraction: Option<f32>,
    pub(super) reset_time: Option<String>,
}

pub(super) const AGY_PROBE_LOCK_FILENAME: &str = "agy-probe.lock";
pub(super) const AGY_PROBE_LOCK_WAIT_TIMEOUT: Duration = Duration::from_secs(20);
pub(super) const AGY_LOGIN_STATUS_TIMEOUT: Duration = Duration::from_secs(8);
pub(super) const AGY_USAGE_PROBE_TIMEOUT: Duration = Duration::from_secs(18);
pub(super) const AGY_CREDITS_PROBE_TIMEOUT: Duration = Duration::from_secs(12);

pub(super) fn agy_probe_mutex() -> &'static tokio::sync::Mutex<()> {
    static LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> = std::sync::OnceLock::new();
    LOCK.get_or_init(|| tokio::sync::Mutex::new(()))
}

pub(super) fn default_agy_probe_lock_path() -> Option<PathBuf> {
    crate::shell_snapshot::resolve_orbit_home()
        .map(|h| h.join("runtime").join(AGY_PROBE_LOCK_FILENAME))
}

pub(super) struct AgyFileLockGuard(std::fs::File);

impl Drop for AgyFileLockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

pub(super) struct AgyProbeGuard<'a> {
    pub(super) _mutex_guard: tokio::sync::MutexGuard<'a, ()>,
    pub(super) _file_guard: Option<AgyFileLockGuard>,
}

pub(super) async fn acquire_agy_probe_file_lock(
    lock_path: &Path,
    timeout: Duration,
) -> Result<Option<AgyFileLockGuard>, String> {
    if let Some(parent) = lock_path.parent()
        && !parent.exists()
    {
        if let Err(err) = std::fs::create_dir_all(parent) {
            tracing::debug!(
                path = %lock_path.display(),
                %err,
                "unable to create Antigravity probe lock directory; falling back to in-process mutex"
            );
            return Ok(None);
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }

    let mut lock_opts = std::fs::OpenOptions::new();
    lock_opts.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        lock_opts.mode(0o600);
    }
    let file = match lock_opts.open(lock_path) {
        Ok(f) => f,
        Err(err) => {
            tracing::debug!(
                path = %lock_path.display(),
                %err,
                "unable to open Antigravity probe lock file; falling back to in-process mutex"
            );
            return Ok(None);
        }
    };

    let deadline = Instant::now() + timeout;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(Some(AgyFileLockGuard(file))),
            Err(std::fs::TryLockError::WouldBlock) => {
                if Instant::now() >= deadline {
                    return Err(
                        "another Antigravity probe is already in progress; skipped to protect local auth token"
                            .to_string(),
                    );
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(std::fs::TryLockError::Error(err)) => {
                tracing::debug!(
                    path = %lock_path.display(),
                    %err,
                    "Antigravity probe file lock unsupported; falling back to in-process mutex"
                );
                return Ok(None);
            }
        }
    }
}

pub(super) async fn acquire_agy_probe_guard<'a>(
    mutex: &'a tokio::sync::Mutex<()>,
    lock_path: Option<&Path>,
    wait_timeout: Duration,
) -> Result<AgyProbeGuard<'a>, String> {
    let deadline = Instant::now() + wait_timeout;
    let mutex_guard = tokio::time::timeout(wait_timeout, mutex.lock())
        .await
        .map_err(|_| {
            "another Antigravity probe is already in progress; skipped to protect local auth token"
                .to_string()
        })?;
    let file_guard = if let Some(path) = lock_path {
        let remaining = deadline.saturating_duration_since(Instant::now());
        acquire_agy_probe_file_lock(path, remaining).await?
    } else {
        None
    };
    Ok(AgyProbeGuard {
        _mutex_guard: mutex_guard,
        _file_guard: file_guard,
    })
}

pub(super) async fn run_agy_print_json_cmd(
    executable: &Path,
    slash_cmd: &str,
    timeout: Duration,
) -> std::io::Result<std::process::Output> {
    run_agy_print_json_cmd_with_home(executable, slash_cmd, timeout, None).await
}

pub const AGY_FORCE_FILE_TOKEN_STORAGE_ENV: &str = "AGY_CLI_FORCE_FILE_TOKEN_STORAGE";
const AGY_KEYRING_UNAVAILABLE_MARKER: &str = "antigravity-keyring-unavailable";

/// Refresh the `cache/antigravity-keyring-unavailable` mtime inside an isolated slot home so
/// older `agy` binaries (which expire this marker after 1 hour) never fall back to the host OS
/// keyring, and migrate any legacy `<home>/.gemini/antigravity-unified-session` flag into
/// `<home>/.gemini/antigravity-cli/antigravity-oauth-token-unified-session` for
/// `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`.
pub fn refresh_antigravity_slot_isolation_markers(home: &Path) {
    let gemini_dir = home.join(".gemini");
    let app_dir = gemini_dir.join("antigravity-cli");
    let cache_dir = app_dir.join("cache");
    if std::fs::create_dir_all(&cache_dir).is_ok() {
        let marker = cache_dir.join(AGY_KEYRING_UNAVAILABLE_MARKER);
        let write_marker = |path: &Path| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                if let Ok(file) = std::fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .mode(0o600)
                    .open(path)
                {
                    let _ = file.set_modified(std::time::SystemTime::now());
                }
            }
            #[cfg(not(unix))]
            {
                if let Ok(file) = std::fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .open(path)
                {
                    let _ = file.set_modified(std::time::SystemTime::now());
                }
            }
        };
        write_marker(&marker);

        let legacy_unified_flag =
            gemini_dir.join(crate::auth_fingerprint::AGY_LEGACY_UNIFIED_SESSION_FLAG_FILENAME);
        let forced_unified_flag =
            app_dir.join(crate::auth_fingerprint::AGY_UNIFIED_SESSION_FLAG_FILENAME);
        let unified_token = app_dir.join(crate::auth_fingerprint::AGY_UNIFIED_OAUTH_TOKEN_FILENAME);
        if legacy_unified_flag.is_file()
            && unified_token.is_file()
            && !forced_unified_flag.is_file()
        {
            write_marker(&forced_unified_flag);
        }
    }
}

/// Apply after the shell snapshot, only to short-lived isolated OAuth commands (`agy login`,
/// `agy login --status`, `agy -p /usage`, `agy -p /credits`).
///
/// Sets `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` so `agy` 1.5+ bypasses OS Keyring across Linux,
/// macOS, and Windows without a 1-hour expiry and scopes the unified session flag inside the
/// slot's `antigravity-cli/` directory; also refreshes `antigravity-keyring-unavailable` for
/// older `agy` versions and blocks Linux D-Bus Secret Service as defense-in-depth.
fn cmd_lookup_env(cmd: &tokio::process::Command, key: &str) -> Option<std::ffi::OsString> {
    let key_os = std::ffi::OsStr::new(key);
    for (k, v) in cmd
        .as_std()
        .get_envs()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
    {
        if k == key_os {
            return v
                .map(std::ffi::OsStr::to_os_string)
                .filter(|s| !s.is_empty());
        }
    }
    std::env::var_os(key).filter(|s| !s.is_empty())
}

pub fn configure_isolated_agy_command(cmd: &mut tokio::process::Command, home: &Path) {
    refresh_antigravity_slot_isolation_markers(home);
    // Preserve host package/toolchain caches before overriding `HOME` so isolated account slots
    // never duplicate multi-GB `.cache/uv`, pip, npm, or cargo caches inside `$ORBIT_HOME/account_slots`,
    // respecting any `shell_snapshot` overrides already populated on `cmd`.
    let host_home_key = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    if let Some(real_home) = cmd_lookup_env(cmd, host_home_key).map(PathBuf::from)
        && real_home != home
    {
        for (env_key, rel) in [
            ("XDG_CACHE_HOME", ".cache"),
            ("CARGO_HOME", ".cargo"),
            ("RUSTUP_HOME", ".rustup"),
            ("NPM_CONFIG_CACHE", ".npm"),
        ] {
            if cmd_lookup_env(cmd, env_key).is_none() {
                let candidate = real_home.join(rel);
                if candidate.is_dir() {
                    cmd.env(env_key, candidate);
                }
            }
        }
    }
    cmd.env("HOME", home)
        .env("USERPROFILE", home)
        .env(AGY_FORCE_FILE_TOKEN_STORAGE_ENV, "1")
        .env_remove("AGY_ADC_AUTH")
        .env_remove("GEMINI_API_KEY");
    #[cfg(target_os = "linux")]
    cmd.env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/dev/null");
}

#[cfg(unix)]
struct NoBrowserGuard {
    dir: PathBuf,
    triggered_marker: PathBuf,
}

#[cfg(unix)]
impl Drop for NoBrowserGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// Defense-in-depth for headless `agy -p` probes: prepends a private `0700` directory with
/// non-opening `orbit-no-browser`, `open`, and `xdg-open` shims and points `BROWSER` at it so an
/// unauthenticated or mid-probe-revoked `agy` process can never pop the user's desktop browser.
/// Touching `triggered_marker` also lets the probe abort immediately instead of waiting 18s.
#[cfg(unix)]
fn attach_no_browser_guard(cmd: &mut tokio::process::Command) -> Option<NoBrowserGuard> {
    use std::os::unix::fs::PermissionsExt;

    let base = crate::shell_snapshot::resolve_orbit_home()
        .map(|h| h.join("runtime"))
        .filter(|dir| {
            if std::fs::create_dir_all(dir).is_ok() {
                let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
                true
            } else {
                false
            }
        })
        .unwrap_or_else(std::env::temp_dir);

    let dir = base.join(format!("agy-nobrowser-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).ok()?;
    let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));

    let triggered_marker = dir.join("triggered");
    let escaped_marker = triggered_marker.to_string_lossy().replace('\'', "'\\''");
    let script = format!("#!/bin/sh\n: > '{escaped_marker}'\nexit 1\n");
    for name in ["orbit-no-browser", "open", "xdg-open"] {
        let shim_path = dir.join(name);
        if std::fs::write(&shim_path, &script).is_err() {
            let _ = std::fs::remove_dir_all(&dir);
            return None;
        }
        let _ = std::fs::set_permissions(&shim_path, std::fs::Permissions::from_mode(0o700));
    }

    cmd.env("BROWSER", dir.join("orbit-no-browser"));
    let existing_path: Option<std::ffi::OsString> = cmd
        .as_std()
        .get_envs()
        .filter_map(|(k, v)| (k == std::ffi::OsStr::new("PATH")).then_some(v))
        .last()
        .flatten()
        .map(std::ffi::OsStr::to_os_string)
        .or_else(|| std::env::var_os("PATH"));
    let mut paths = vec![dir.clone()];
    if let Some(ref existing) = existing_path {
        paths.extend(std::env::split_paths(existing));
    }
    if let Ok(joined) = std::env::join_paths(paths) {
        cmd.env("PATH", joined);
    }

    Some(NoBrowserGuard {
        dir,
        triggered_marker,
    })
}

pub(super) async fn run_agy_print_json_cmd_with_home(
    executable: &Path,
    slash_cmd: &str,
    timeout: Duration,
    isolated_home: Option<&Path>,
) -> std::io::Result<std::process::Output> {
    let launch = crate::resolve_executable_for_launch(executable);
    let mut cmd = launch
        .to_checked_tokio_command(&[
            "-p".to_string(),
            slash_cmd.to_string(),
            "--output-format".to_string(),
            "json".to_string(),
        ])
        .map_err(std::io::Error::other)?;
    cmd.env("NO_COLOR", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    if let Some(home) = isolated_home {
        configure_isolated_agy_command(&mut cmd, home);
    }
    #[cfg(unix)]
    let no_browser_guard = attach_no_browser_guard(&mut cmd);

    let mut child = cmd.spawn()?;
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();

    let mut stdout_task = tokio::spawn(async move {
        let mut buf = Vec::new();
        if let Some(mut out) = stdout {
            let _ = out.read_to_end(&mut buf).await;
        }
        buf
    });
    let mut stderr_task = tokio::spawn(async move {
        let mut buf = Vec::new();
        if let Some(mut err) = stderr {
            let _ = err.read_to_end(&mut buf).await;
        }
        buf
    });

    enum WaitOutcome {
        Exited(std::io::Result<std::process::ExitStatus>),
        #[cfg(unix)]
        BrowserSuppressed,
    }

    let wait_res = tokio::time::timeout(timeout, async {
        #[cfg(unix)]
        if let Some(ref guard) = no_browser_guard {
            let mut poll = tokio::time::interval(Duration::from_millis(50));
            poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    res = child.wait() => return WaitOutcome::Exited(res),
                    _ = poll.tick() => {
                        if guard.triggered_marker.exists() {
                            return WaitOutcome::BrowserSuppressed;
                        }
                    }
                }
            }
        }
        WaitOutcome::Exited(child.wait().await)
    })
    .await;

    match wait_res {
        #[cfg(unix)]
        Ok(WaitOutcome::BrowserSuppressed) => {
            stdout_task.abort();
            stderr_task.abort();
            let _ = child.kill().await;
            Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "Antigravity is not signed in (headless probe suppressed interactive browser login)",
            ))
        }
        Ok(WaitOutcome::Exited(Ok(status))) => {
            #[cfg(unix)]
            if no_browser_guard
                .as_ref()
                .is_some_and(|g| g.triggered_marker.exists())
            {
                stdout_task.abort();
                stderr_task.abort();
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "Antigravity is not signed in (headless probe suppressed interactive browser login)",
                ));
            }
            let stdout_bytes =
                match tokio::time::timeout(Duration::from_millis(500), &mut stdout_task).await {
                    Ok(Ok(bytes)) => bytes,
                    Ok(Err(_)) => Vec::new(),
                    Err(_) => {
                        stdout_task.abort();
                        Vec::new()
                    }
                };
            let stderr_bytes =
                match tokio::time::timeout(Duration::from_millis(500), &mut stderr_task).await {
                    Ok(Ok(bytes)) => bytes,
                    Ok(Err(_)) => Vec::new(),
                    Err(_) => {
                        stderr_task.abort();
                        Vec::new()
                    }
                };
            Ok(std::process::Output {
                status,
                stdout: stdout_bytes,
                stderr: stderr_bytes,
            })
        }
        Ok(WaitOutcome::Exited(Err(err))) => {
            stdout_task.abort();
            stderr_task.abort();
            let _ = child.kill().await;
            Err(err)
        }
        Err(_) => {
            stdout_task.abort();
            stderr_task.abort();
            let _ = child.kill().await;
            Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                format!("agy {slash_cmd} timed out"),
            ))
        }
    }
}

pub(super) struct AgyQuotaProbeOptions<'a> {
    pub(super) executable: &'a Path,
    pub(super) mutex: &'a tokio::sync::Mutex<()>,
    pub(super) lock_path: Option<&'a Path>,
    pub(super) usage_timeout: Duration,
    pub(super) credits_timeout: Duration,
    pub(super) lock_wait_timeout: Duration,
    pub(super) agy_data_dir: Option<&'a Path>,
    pub(super) preflight_login_status: bool,
    pub(super) uses_api_key_fallback: bool,
}

#[cfg(all(test, unix))]
pub(super) async fn probe_antigravity_quota_with_config(
    executable: &Path,
    mutex: &tokio::sync::Mutex<()>,
    lock_path: Option<&Path>,
    usage_timeout: Duration,
    credits_timeout: Duration,
    lock_wait_timeout: Duration,
    agy_data_dir: Option<&Path>,
) -> ProviderQuotaSnapshot {
    probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable,
        mutex,
        lock_path,
        usage_timeout,
        credits_timeout,
        lock_wait_timeout,
        agy_data_dir,
        preflight_login_status: false,
        uses_api_key_fallback: false,
    })
    .await
}

pub(super) async fn probe_antigravity_quota_with_options(
    opts: AgyQuotaProbeOptions<'_>,
) -> ProviderQuotaSnapshot {
    let AgyQuotaProbeOptions {
        executable,
        mutex,
        lock_path,
        usage_timeout,
        credits_timeout,
        lock_wait_timeout,
        agy_data_dir,
        preflight_login_status,
        uses_api_key_fallback,
    } = opts;
    let _probe_guard = match acquire_agy_probe_guard(mutex, lock_path, lock_wait_timeout).await {
        Ok(guard) => guard,
        Err(err) => {
            return ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(QuotaProbeStatus::Error),
                account_slot_id: None,
                account_label: None,
                windows: Vec::new(),
                credits_remaining: None,
                error: Some(err),
                updated_at: Utc::now(),
            };
        }
    };

    let mut preflight_email = None;
    if preflight_login_status {
        match run_agy_login_status_preflight(executable, None, AGY_LOGIN_STATUS_TIMEOUT).await {
            AgyLoginStatusOutcome::SignedIn(st) => {
                preflight_email = st.email;
            }
            AgyLoginStatusOutcome::ExplicitlyUnauthenticated(detail) => {
                let (status, error_msg) = if uses_api_key_fallback {
                    (
                        QuotaProbeStatus::UnsupportedAuth,
                        "Antigravity subscription quota is unavailable with API key authentication"
                            .to_string(),
                    )
                } else {
                    (
                        classify_antigravity_quota_status(false, Some(&detail)),
                        detail,
                    )
                };
                return ProviderQuotaSnapshot {
                    provider: ProviderKind::Antigravity,
                    status: Some(status),
                    account_slot_id: None,
                    account_label: None,
                    windows: Vec::new(),
                    credits_remaining: None,
                    error: Some(error_msg),
                    updated_at: Utc::now(),
                };
            }
            AgyLoginStatusOutcome::Indeterminate => {}
        }
    }

    let mut account_label = None;
    let mut windows = Vec::new();
    let mut credits_remaining = None;
    let mut error = None;
    let mut usage_succeeded = false;

    match run_agy_print_json_cmd(executable, "/usage", usage_timeout).await {
        Ok(out) => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            match serde_json::from_str::<AgyUsageEnvelope>(&stdout) {
                Ok(env) if env.status.as_deref() == Some("SUCCESS") => {
                    if let Some(data) = env.command.and_then(|c| c.data) {
                        usage_succeeded = true;
                        let email = data
                            .email
                            .or(data.account)
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty())
                            .or_else(|| {
                                agy_data_dir.and_then(
                                    crate::auth_fingerprint::read_antigravity_oauth_email_in_dir,
                                )
                            })
                            .or(preflight_email);
                        let tier = data
                            .tier
                            .or(data.plan)
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty());
                        account_label = match (email, tier) {
                            (Some(e), Some(t)) => Some(format!("{e} ({t})")),
                            (Some(e), None) => Some(e),
                            (None, Some(t)) => Some(t),
                            (None, None) => None,
                        };
                        credits_remaining = data.remaining_credits.filter(|c| *c > 0.0);
                        for grp in data.groups.unwrap_or_default() {
                            for b in grp.buckets.unwrap_or_default() {
                                let (used_pct, unknown) = match b.remaining_fraction {
                                    Some(raw) if raw.is_finite() => {
                                        let rem = raw.clamp(0.0, 1.0);
                                        (((1.0 - rem) * 1000.0).round() / 10.0, false)
                                    }
                                    _ => (0.0, true),
                                };
                                let resets_at = b
                                    .reset_time
                                    .as_deref()
                                    .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                                    .map(|d| d.with_timezone(&Utc));
                                windows.push(QuotaWindow {
                                    label: format!("{} · {}", grp.name, b.name),
                                    used_percent: used_pct,
                                    resets_at,
                                    unknown,
                                });
                            }
                        }
                    } else {
                        let detail = env
                            .error
                            .or(env.response)
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty());
                        error = Some(detail.unwrap_or_else(|| {
                            "agy /usage returned empty command data".to_string()
                        }));
                    }
                }
                Ok(env) => {
                    let detail = env
                        .error
                        .or(env.response)
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty());
                    let stderr_msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
                    error = Some(if let Some(d) = detail {
                        d
                    } else if !stderr_msg.is_empty() {
                        stderr_msg
                    } else {
                        format!(
                            "agy /usage returned status {}",
                            env.status.as_deref().unwrap_or("unknown")
                        )
                    });
                }
                Err(_) if !out.status.success() => {
                    let stderr_msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
                    error = Some(if stderr_msg.is_empty() {
                        format!("agy /usage exited with {}", out.status)
                    } else {
                        stderr_msg
                    });
                }
                Err(_) => {
                    let stderr_msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
                    let stdout_trim = stdout.trim();
                    error = Some(if !stderr_msg.is_empty() {
                        stderr_msg
                    } else if !stdout_trim.is_empty() {
                        truncate_preview(stdout_trim, 240)
                    } else {
                        "agy /usage returned empty output".to_string()
                    });
                }
            }
        }
        Err(e) => error = Some(e.to_string()),
    }

    // Never spawn `/usage` and `/credits` concurrently: two `agy` processes starting on an expired
    // OAuth token race to refresh and overwrite the shared local keyring/token store.
    if usage_succeeded
        && credits_remaining.is_none()
        && let Ok(out) = run_agy_print_json_cmd(executable, "/credits", credits_timeout).await
        && let Ok(env) = serde_json::from_slice::<AgyUsageEnvelope>(&out.stdout)
        && let Some(c) = env
            .command
            .and_then(|cmd| cmd.data)
            .and_then(|d| d.remaining_credits)
        && c > 0.0
    {
        credits_remaining = Some(c);
    }

    let status = classify_antigravity_quota_status(usage_succeeded, error.as_deref());

    ProviderQuotaSnapshot {
        provider: ProviderKind::Antigravity,
        status: Some(status),
        account_slot_id: None,
        account_label,
        windows,
        credits_remaining,
        error,
        updated_at: Utc::now(),
    }
}

fn classify_antigravity_quota_status(
    usage_succeeded: bool,
    error: Option<&str>,
) -> QuotaProbeStatus {
    if usage_succeeded {
        return QuotaProbeStatus::Ready;
    }
    let Some(err) = error else {
        return QuotaProbeStatus::Error;
    };
    let lower = err.trim().to_ascii_lowercase();
    if lower.contains("api key") || lower.contains("no subscription") || lower.contains("adc") {
        QuotaProbeStatus::UnsupportedAuth
    } else if lower.contains("not signed in")
        || lower.contains("not logged in")
        || lower.contains("not logged into antigravity")
        || lower.contains("expired or revoked")
        || lower.contains("unauthenticated")
        || lower.contains("not found")
        || lower.contains("missing")
        || lower.contains("login required")
        || lower.contains("please sign in")
    {
        QuotaProbeStatus::Unauthenticated
    } else {
        QuotaProbeStatus::Error
    }
}

pub async fn probe_antigravity_quota(executable: &Path) -> ProviderQuotaSnapshot {
    let uses_adc = std::env::var("AGY_ADC_AUTH")
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"));
    let uses_api_key = std::env::var("GEMINI_API_KEY")
        .ok()
        .is_some_and(|v| !v.trim().is_empty());
    let uses_explicit_non_oauth = uses_adc || uses_api_key;
    let agy_data_dir = (!uses_explicit_non_oauth).then(resolve_agy_data_dir);
    probe_antigravity_quota_with_options(AgyQuotaProbeOptions {
        executable,
        mutex: agy_probe_mutex(),
        lock_path: default_agy_probe_lock_path().as_deref(),
        usage_timeout: AGY_USAGE_PROBE_TIMEOUT,
        credits_timeout: AGY_CREDITS_PROBE_TIMEOUT,
        lock_wait_timeout: AGY_PROBE_LOCK_WAIT_TIMEOUT,
        agy_data_dir: agy_data_dir.as_deref(),
        preflight_login_status: true,
        uses_api_key_fallback: uses_api_key && !uses_adc,
    })
    .await
}

/// Read-only per-slot Antigravity quota probe running `agy -p /usage` inside an isolated
/// slot home directory (`<slot_dir>/.gemini/antigravity-cli/antigravity-oauth-token[-unified]`).
pub async fn probe_antigravity_quota_in_dir(
    executable: &Path,
    isolated_home: &Path,
    slot_id: &str,
) -> ProviderQuotaSnapshot {
    let agy_data_dir = isolated_home.join(".gemini").join("antigravity-cli");
    if !crate::auth_fingerprint::has_antigravity_oauth_token_in_dir(&agy_data_dir) {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(QuotaProbeStatus::Unauthenticated),
            account_slot_id: Some(slot_id.to_string()),
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Antigravity account slot is not signed in".to_string()),
            updated_at: Utc::now(),
        };
    }

    let mut account_label =
        crate::auth_fingerprint::read_antigravity_oauth_email_in_dir(&agy_data_dir);
    // Preflight with non-interactive `agy login --status` so expired/revoked slot tokens return
    // `Unauthenticated` immediately instead of letting `agy -p /usage` launch a desktop browser.
    match run_agy_login_status_preflight(executable, Some(isolated_home), AGY_LOGIN_STATUS_TIMEOUT)
        .await
    {
        AgyLoginStatusOutcome::SignedIn(st) => {
            if account_label.is_none() {
                account_label = st.email;
            }
        }
        AgyLoginStatusOutcome::ExplicitlyUnauthenticated(detail) => {
            let status = classify_antigravity_quota_status(false, Some(&detail));
            return ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(status),
                account_slot_id: Some(slot_id.to_string()),
                account_label,
                windows: Vec::new(),
                credits_remaining: None,
                error: Some(detail),
                updated_at: Utc::now(),
            };
        }
        AgyLoginStatusOutcome::Indeterminate => {}
    }

    let mut windows = Vec::new();
    let mut credits_remaining = None;
    let mut error = None;
    let mut usage_succeeded = false;

    match run_agy_print_json_cmd_with_home(
        executable,
        "/usage",
        AGY_USAGE_PROBE_TIMEOUT,
        Some(isolated_home),
    )
    .await
    {
        Ok(out) => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            if let Ok(env) = serde_json::from_str::<AgyUsageEnvelope>(&stdout)
                && env.status.as_deref() == Some("SUCCESS")
                && let Some(data) = env.command.and_then(|c| c.data)
            {
                usage_succeeded = true;
                let email = data
                    .email
                    .or(data.account)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .or_else(|| account_label.clone());
                let tier = data
                    .tier
                    .or(data.plan)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                account_label = match (email, tier) {
                    (Some(e), Some(t)) => Some(format!("{e} ({t})")),
                    (Some(e), None) => Some(e),
                    (None, Some(t)) => Some(t),
                    (None, None) => None,
                };
                credits_remaining = data.remaining_credits.filter(|c| *c > 0.0);
                for grp in data.groups.unwrap_or_default() {
                    for b in grp.buckets.unwrap_or_default() {
                        let (used_pct, unknown) = match b.remaining_fraction {
                            Some(raw) if raw.is_finite() => {
                                let rem = raw.clamp(0.0, 1.0);
                                (((1.0 - rem) * 1000.0).round() / 10.0, false)
                            }
                            _ => (0.0, true),
                        };
                        let resets_at = b
                            .reset_time
                            .as_deref()
                            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                            .map(|d| d.with_timezone(&Utc));
                        windows.push(QuotaWindow {
                            label: format!("{} · {}", grp.name, b.name),
                            used_percent: used_pct,
                            resets_at,
                            unknown,
                        });
                    }
                }
            } else if !out.status.success() {
                let stderr_msg = String::from_utf8_lossy(&out.stderr).trim().to_string();
                let stdout_msg = stdout.trim().to_string();
                error = Some(if !stderr_msg.is_empty() {
                    stderr_msg
                } else if !stdout_msg.is_empty() {
                    stdout_msg
                } else {
                    format!("agy /usage exited with {}", out.status)
                });
            }
        }
        Err(e) => error = Some(e.to_string()),
    }

    if usage_succeeded
        && credits_remaining.is_none()
        && let Ok(out) = run_agy_print_json_cmd_with_home(
            executable,
            "/credits",
            AGY_CREDITS_PROBE_TIMEOUT,
            Some(isolated_home),
        )
        .await
        && let Ok(env) = serde_json::from_slice::<AgyUsageEnvelope>(&out.stdout)
        && let Some(c) = env
            .command
            .and_then(|cmd| cmd.data)
            .and_then(|d| d.remaining_credits)
        && c > 0.0
    {
        credits_remaining = Some(c);
    }

    let status = classify_antigravity_quota_status(usage_succeeded, error.as_deref());

    ProviderQuotaSnapshot {
        provider: ProviderKind::Antigravity,
        status: Some(status),
        account_slot_id: Some(slot_id.to_string()),
        account_label,
        windows,
        credits_remaining,
        error,
        updated_at: Utc::now(),
    }
}

/// Non-secret authentication status parsed from `agy login --status`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AntigravityLoginStatus {
    pub logged_in: bool,
    pub email: Option<String>,
    pub auth_method: Option<String>,
}

/// Parse stdout/stderr of `agy login --status` (e.g. `Signed in as user@gmail.com (Google OAuth).`).
pub fn parse_agy_login_status_output(output: &str) -> AntigravityLoginStatus {
    for line in output.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed
            .strip_prefix("Signed in as ")
            .or_else(|| trimmed.strip_prefix("Logged in as "))
        else {
            continue;
        };
        let rest = rest.trim().trim_end_matches('.');
        if rest.is_empty() {
            continue;
        }
        if let Some(open) = rest.find(" (") {
            let email = rest[..open].trim().to_string();
            let method = rest[open + 2..]
                .trim()
                .trim_end_matches(')')
                .trim()
                .to_string();
            return AntigravityLoginStatus {
                logged_in: true,
                email: (!email.is_empty()).then_some(email),
                auth_method: (!method.is_empty()).then_some(method),
            };
        }
        return AntigravityLoginStatus {
            logged_in: true,
            email: Some(rest.to_string()),
            auth_method: None,
        };
    }
    AntigravityLoginStatus::default()
}

// Confirm a file-backed isolated slot login independently when `agy login --status` fails
// unexpectedly. Requires a successful isolated `/usage` response (with file storage forced so
// host keyring cannot be read) and rejects conflicting identities when the token file records one.
async fn verify_slot_usage(executable: &Path, home: &Path) -> Option<AntigravityLoginStatus> {
    let data_dir = home.join(".gemini").join("antigravity-cli");
    if !crate::auth_fingerprint::has_antigravity_oauth_token_in_dir(&data_dir) {
        return None;
    }
    let file_email = crate::auth_fingerprint::read_antigravity_oauth_email_in_dir(&data_dir);
    let out =
        run_agy_print_json_cmd_with_home(executable, "/usage", AGY_USAGE_PROBE_TIMEOUT, Some(home))
            .await
            .ok()?;
    let usage: AgyUsageEnvelope = serde_json::from_slice(&out.stdout).ok()?;
    if !out.status.success() || usage.status.as_deref() != Some("SUCCESS") || usage.error.is_some()
    {
        return None;
    }
    let data = usage.command?.data?;
    let reported = data
        .email
        .or(data.account)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())?;
    if let Some(ref expected) = file_email
        && !reported.eq_ignore_ascii_case(expected)
    {
        return None;
    }
    Some(AntigravityLoginStatus {
        logged_in: true,
        email: Some(file_email.unwrap_or(reported)),
        auth_method: Some("Google OAuth".into()),
    })
}

fn login_status_explicitly_invalid(output: &str) -> bool {
    let lower = output.to_ascii_lowercase();
    lower.contains("expired or revoked")
        || lower.contains("not signed in")
        || lower.contains("not logged in")
        || lower.contains("not logged into antigravity")
        || lower.contains("unauthenticated")
        || lower.contains("login required")
        || lower.contains("please sign in")
        || (lower.contains("application default credentials")
            && (lower.contains("not configured") || lower.contains("invalid")))
}

fn extract_login_status_error_detail(combined: &str) -> String {
    if let Some(line) = combined
        .lines()
        .map(str::trim)
        .find(|line| line.starts_with("Error:") || line.starts_with("error:"))
    {
        return truncate_preview(line, 240);
    }
    let trimmed = combined.trim();
    if trimmed.is_empty() {
        "Antigravity is not signed in".to_string()
    } else {
        truncate_preview(trimmed, 240)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum AgyLoginStatusOutcome {
    SignedIn(AntigravityLoginStatus),
    ExplicitlyUnauthenticated(String),
    Indeterminate,
}

/// Run non-interactive `agy login --status` without acquiring `AgyProbeGuard`.
///
/// Callers probing the host default keyring (`isolated_home = None`) MUST already hold
/// `AgyProbeGuard` to serialize token reads/refreshes across concurrent probes.
async fn run_agy_login_status_preflight(
    executable: &Path,
    isolated_home: Option<&Path>,
    timeout: Duration,
) -> AgyLoginStatusOutcome {
    let launch = crate::resolve_executable_for_launch(executable);
    let mut cmd = launch.to_tokio_command(&["login".to_string(), "--status".to_string()]);
    cmd.env("NO_COLOR", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    if let Some(home) = isolated_home {
        configure_isolated_agy_command(&mut cmd, home);
    }

    let Ok(mut child) = cmd.spawn() else {
        return AgyLoginStatusOutcome::Indeterminate;
    };
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let mut out_task = tokio::spawn(async move {
        let mut buf = Vec::new();
        if let Some(mut s) = stdout {
            let _ = s.read_to_end(&mut buf).await;
        }
        buf
    });
    let mut err_task = tokio::spawn(async move {
        let mut buf = Vec::new();
        if let Some(mut s) = stderr {
            let _ = s.read_to_end(&mut buf).await;
        }
        buf
    });

    match tokio::time::timeout(timeout, child.wait()).await {
        Ok(Ok(status)) => {
            let out_bytes = tokio::time::timeout(Duration::from_millis(400), &mut out_task)
                .await
                .ok()
                .and_then(|r| r.ok())
                .unwrap_or_default();
            let err_bytes = tokio::time::timeout(Duration::from_millis(400), &mut err_task)
                .await
                .ok()
                .and_then(|r| r.ok())
                .unwrap_or_default();
            let combined = format!(
                "{}\n{}",
                String::from_utf8_lossy(&out_bytes),
                String::from_utf8_lossy(&err_bytes)
            );
            if status.success() {
                let mut parsed = parse_agy_login_status_output(&combined);
                if !parsed.logged_in {
                    parsed.logged_in = true;
                }
                if parsed.email.is_none()
                    && let Some(home) = isolated_home
                {
                    let data_dir = home.join(".gemini").join("antigravity-cli");
                    parsed.email =
                        crate::auth_fingerprint::read_antigravity_oauth_email_in_dir(&data_dir);
                }
                AgyLoginStatusOutcome::SignedIn(parsed)
            } else if login_status_explicitly_invalid(&combined) {
                AgyLoginStatusOutcome::ExplicitlyUnauthenticated(extract_login_status_error_detail(
                    &combined,
                ))
            } else {
                AgyLoginStatusOutcome::Indeterminate
            }
        }
        _ => {
            out_task.abort();
            err_task.abort();
            let _ = child.kill().await;
            AgyLoginStatusOutcome::Indeterminate
        }
    }
}

/// Probe `agy login --status` for either the host default keyring (`isolated_home = None`,
/// serialized through `AgyProbeGuard`) or an isolated OAuth slot home directory.
pub async fn probe_antigravity_login_status(
    executable: &Path,
    isolated_home: Option<&Path>,
) -> AntigravityLoginStatus {
    if let Some(home) = isolated_home {
        let agy_data_dir = home.join(".gemini").join("antigravity-cli");
        if !crate::auth_fingerprint::has_antigravity_oauth_token_in_dir(&agy_data_dir) {
            return AntigravityLoginStatus::default();
        }
    }

    let _guard = if isolated_home.is_none() {
        match acquire_agy_probe_guard(
            agy_probe_mutex(),
            default_agy_probe_lock_path().as_deref(),
            Duration::from_secs(6),
        )
        .await
        {
            Ok(g) => Some(g),
            Err(_) => return AntigravityLoginStatus::default(),
        }
    } else {
        None
    };

    match run_agy_login_status_preflight(executable, isolated_home, AGY_LOGIN_STATUS_TIMEOUT).await
    {
        AgyLoginStatusOutcome::SignedIn(parsed) => parsed,
        AgyLoginStatusOutcome::ExplicitlyUnauthenticated(_) => AntigravityLoginStatus::default(),
        AgyLoginStatusOutcome::Indeterminate => {
            if let Some(home) = isolated_home {
                verify_slot_usage(executable, home)
                    .await
                    .unwrap_or_default()
            } else {
                AntigravityLoginStatus::default()
            }
        }
    }
}

pub(super) fn truncate_preview(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("...");
        out
    }
}

// --- Antigravity ACP Model & Thinking Catalog Probing (`agy acp --stdio` `session/new`) ---

pub(crate) fn parse_agy_config_option_value(val: &Value, config_id: &str) -> Option<String> {
    val.get("configOptions")
        .and_then(|v| v.as_array())?
        .iter()
        .find(|opt| opt.get("id").and_then(|x| x.as_str()) == Some(config_id))
        .and_then(|opt| opt.get("currentValue").or_else(|| opt.get("value")))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub(super) fn is_agy_effortless_model_id(model_id: &str) -> bool {
    let lower = model_id.trim().to_ascii_lowercase();
    lower.contains("orchestrator") || lower == "gpt-oss-120b-medium"
}

pub(super) fn agy_model_has_effort_variants(
    base_id: &str,
    available_ids: &HashSet<String>,
) -> bool {
    ["low", "medium", "high", "xhigh", "max"]
        .iter()
        .any(|suf| available_ids.contains(&format!("{base_id}-{suf}")))
}

/// Returns `true` when `model_id` does not support reasoning effort levels.
///
/// When `available_ids` is populated from `agy acp`, support is strictly protocol-driven via
/// [`agy_model_has_effort_variants`] so upstream Orchestrator effort variants unlock automatically.
/// Falls back to static slug heuristics only when `available_ids` is empty.
pub(super) fn agy_model_lacks_effort(model_id: &str, available_ids: &HashSet<String>) -> bool {
    if !available_ids.is_empty() {
        return !agy_model_has_effort_variants(model_id, available_ids);
    }
    is_agy_effortless_model_id(model_id)
}

pub(super) fn agy_effort_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off | ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max | ReasoningEffort::Ultra => "max",
    }
}

pub(super) fn sync_agy_config_options(
    config_options: &[Value],
    canonical_base_ids: &mut HashSet<String>,
    current_base_model: &mut Option<String>,
    active_effort: &mut Option<ReasoningEffort>,
) {
    let model_opt = config_options
        .iter()
        .find(|opt| opt.get("id").and_then(|x| x.as_str()) == Some("model"));
    if let Some(opts) = model_opt
        .and_then(|opt| opt.get("options"))
        .and_then(|v| v.as_array())
    {
        let parsed: HashSet<String> = opts
            .iter()
            .filter_map(|item| item.get("value").and_then(|s| s.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if !parsed.is_empty() {
            *canonical_base_ids = parsed;
        }
    }
    if let Some(val) = model_opt
        .and_then(|opt| opt.get("currentValue").or_else(|| opt.get("value")))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        *current_base_model = Some(val.to_string());
    }

    let thought_opt = config_options
        .iter()
        .find(|opt| opt.get("id").and_then(|x| x.as_str()) == Some("thought_level"));
    if let Some(thought) = thought_opt {
        if let Some(eff) = thought
            .get("currentValue")
            .or_else(|| thought.get("value"))
            .and_then(|v| v.as_str())
            .and_then(ReasoningEffort::from_slug)
        {
            *active_effort = Some(eff);
        }
    } else if model_opt.is_some() {
        // When switching to Orchestrator models, `agy acp` omits `thought_level` completely.
        *active_effort = None;
    }
}

pub(crate) fn strip_trailing_effort_suffix(model_id: &str) -> (&str, Option<ReasoningEffort>) {
    if model_id.trim().eq_ignore_ascii_case("gpt-oss-120b-medium") {
        return (model_id, None);
    }
    for (suffix, eff) in [
        ("-xhigh", ReasoningEffort::Xhigh),
        ("-ultra", ReasoningEffort::Ultra),
        ("-medium", ReasoningEffort::Medium),
        ("-high", ReasoningEffort::High),
        ("-low", ReasoningEffort::Low),
        ("-max", ReasoningEffort::Max),
    ] {
        if let Some(base) = model_id.strip_suffix(suffix) {
            return (base, Some(eff));
        }
    }
    (model_id, None)
}

pub(crate) fn normalize_agy_base_model_id(
    raw_id: &str,
    canonical_bases: &HashSet<String>,
) -> String {
    if canonical_bases.contains(raw_id) {
        return raw_id.to_string();
    }
    let (stripped, _) = strip_trailing_effort_suffix(raw_id);
    if canonical_bases.is_empty() || canonical_bases.contains(stripped) {
        return stripped.to_string();
    }
    raw_id.to_string()
}

pub(crate) fn resolve_agy_wire_model_id_with_default(
    wanted_model: &str,
    effort: Option<ReasoningEffort>,
    session_default_effort: Option<ReasoningEffort>,
    available_ids: &HashSet<String>,
    canonical_bases: &HashSet<String>,
) -> String {
    if available_ids.is_empty() {
        return wanted_model.to_string();
    }
    let base = normalize_agy_base_model_id(wanted_model, canonical_bases);
    if let Some(eff) = effort {
        let candidate_suffixes: &[&str] = match eff {
            ReasoningEffort::Off | ReasoningEffort::Low => &["low", "medium"],
            ReasoningEffort::Medium => &["medium", "high", "low"],
            ReasoningEffort::High => &["high", "medium"],
            ReasoningEffort::Xhigh | ReasoningEffort::Max | ReasoningEffort::Ultra => {
                &["xhigh", "max", "high", "medium"]
            }
        };
        for suf in candidate_suffixes {
            let candidate = format!("{base}-{suf}");
            if available_ids.contains(&candidate) {
                return candidate;
            }
        }
    }
    if available_ids.contains(wanted_model) {
        return wanted_model.to_string();
    }
    if let Some(def_eff) = session_default_effort {
        let candidate = format!("{base}-{}", agy_effort_slug(def_eff));
        if available_ids.contains(&candidate) {
            return candidate;
        }
    }
    for fallback_suf in ["medium", "high", "low"] {
        let candidate = format!("{base}-{fallback_suf}");
        if available_ids.contains(&candidate) {
            return candidate;
        }
    }
    wanted_model.to_string()
}

pub(super) fn resolve_agy_wire_model_id(
    wanted_model: &str,
    effort: Option<ReasoningEffort>,
    available_ids: &HashSet<String>,
    canonical_bases: &HashSet<String>,
) -> String {
    resolve_agy_wire_model_id_with_default(
        wanted_model,
        effort,
        None,
        available_ids,
        canonical_bases,
    )
}

pub(crate) fn build_agy_model_config_requests(
    session_id: &str,
    base_m: &str,
    active_effort: Option<ReasoningEffort>,
    available_model_ids: &HashSet<String>,
    canonical_base_ids: &HashSet<String>,
    next_rpc_id: &mut i64,
) -> Vec<(i64, Value)> {
    if !available_model_ids.is_empty() {
        let wire_model_id = resolve_agy_wire_model_id(
            base_m,
            active_effort,
            available_model_ids,
            canonical_base_ids,
        );
        let id = *next_rpc_id;
        *next_rpc_id += 1;
        return vec![(
            id,
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "method": "session/set_model",
                "params": {
                    "sessionId": session_id,
                    "modelId": wire_model_id
                }
            }),
        )];
    }

    let mut reqs = Vec::with_capacity(2);
    let model_id_rpc = *next_rpc_id;
    *next_rpc_id += 1;
    reqs.push((
        model_id_rpc,
        json!({
            "jsonrpc": "2.0",
            "id": model_id_rpc,
            "method": "session/set_config_option",
            "params": {
                "sessionId": session_id,
                "configId": "model",
                "value": base_m
            }
        }),
    ));
    if let Some(eff) = active_effort
        && !is_agy_effortless_model_id(base_m)
    {
        let eff_id_rpc = *next_rpc_id;
        *next_rpc_id += 1;
        reqs.push((
            eff_id_rpc,
            json!({
                "jsonrpc": "2.0",
                "id": eff_id_rpc,
                "method": "session/set_config_option",
                "params": {
                    "sessionId": session_id,
                    "configId": "thought_level",
                    "value": agy_effort_slug(eff)
                }
            }),
        ));
    }
    reqs
}

pub(super) struct AgyFallbackRow<'a> {
    pub(super) id: &'static str,
    pub(super) label: &'static str,
    pub(super) desc: &'static str,
    pub(super) is_default: bool,
    pub(super) default_effort: Option<ReasoningEffort>,
    pub(super) efforts: &'a [ReasoningEffort],
}

pub fn antigravity_model_supports_fast_mode(
    model_id: &str,
    opt: Option<&Value>,
    has_fast_config_option: bool,
) -> bool {
    if let Some(obj) = opt
        && let Some(explicit) = obj
            .get("supportsFastMode")
            .or_else(|| obj.get("supports_fast_mode"))
            .and_then(|v| v.as_bool())
    {
        return explicit;
    }
    if !has_fast_config_option {
        // Never fabricate fast-mode support for Antigravity unless `agy acp` explicitly
        // advertises a `fast_mode` config option or per-model flag.
        return false;
    }
    let lower = model_id.trim().to_ascii_lowercase();
    !(lower.contains("orchestrator")
        || lower.contains("flash")
        || lower.contains("haiku")
        || lower.starts_with("gpt-oss"))
}

pub fn fallback_antigravity_models() -> ProviderModelCatalog {
    let std_efforts = [
        ReasoningEffort::Low,
        ReasoningEffort::Medium,
        ReasoningEffort::High,
    ];
    let xhigh_efforts = [
        ReasoningEffort::Low,
        ReasoningEffort::Medium,
        ReasoningEffort::High,
        ReasoningEffort::Xhigh,
    ];

    let rows = [
        AgyFallbackRow {
            id: "gemini-4-neon",
            label: "Gemini 4 Neon",
            desc: "Latest flagship reasoning & multi-file software engineering",
            is_default: true,
            default_effort: Some(ReasoningEffort::High),
            efforts: &xhigh_efforts,
        },
        AgyFallbackRow {
            id: "gemini-4-carbon",
            label: "Gemini 4 Carbon",
            desc: "Flagship reasoning & multi-file software engineering",
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            efforts: &std_efforts,
        },
        AgyFallbackRow {
            id: "gemini-4-argon",
            label: "Gemini 4 Argon",
            desc: "Balanced coding, architecture & tool orchestration",
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            efforts: &std_efforts,
        },
        AgyFallbackRow {
            id: "gemini-4-hydrogen",
            label: "Gemini 4 Hydrogen",
            desc: "Extended deep reasoning with Extra High budget",
            is_default: false,
            default_effort: Some(ReasoningEffort::High),
            efforts: &xhigh_efforts,
        },
        AgyFallbackRow {
            id: "gemini-pro-orchestrator-neon",
            label: "Orchestrator (Neon)",
            desc: "Multi-agent coordinator powered by Neon",
            is_default: false,
            default_effort: None,
            efforts: &[],
        },
        AgyFallbackRow {
            id: "gemini-pro-orchestrator",
            label: "Orchestrator (Carbon)",
            desc: "Multi-agent coordinator powered by Carbon",
            is_default: false,
            default_effort: None,
            efforts: &[],
        },
        AgyFallbackRow {
            id: "gemini-pro-orchestrator-argon",
            label: "Orchestrator (Argon)",
            desc: "Multi-agent coordinator powered by Argon",
            is_default: false,
            default_effort: None,
            efforts: &[],
        },
        AgyFallbackRow {
            id: "gemini-3.8-flash",
            label: "Gemini 3.8 Flash",
            desc: "High-speed interactive coding & rapid iteration",
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            efforts: &std_efforts,
        },
        AgyFallbackRow {
            id: "claude-opus-5-5",
            label: "Claude Opus 5.5",
            desc: "Anthropic flagship model on Antigravity",
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            efforts: &std_efforts,
        },
        AgyFallbackRow {
            id: "claude-sonnet-5-5",
            label: "Claude Sonnet 5.5",
            desc: "Fast everyday coding & refactoring",
            is_default: false,
            default_effort: Some(ReasoningEffort::Medium),
            efforts: &std_efforts,
        },
        AgyFallbackRow {
            id: "gpt-oss-120b-medium",
            label: "GPT-OSS 120B (Medium)",
            desc: "Open-weight reasoning model on Antigravity",
            is_default: false,
            default_effort: None,
            efforts: &[],
        },
    ];

    let models = rows
        .iter()
        .map(|row| ProviderModelSpec {
            id: row.id.to_string(),
            label: row.label.to_string(),
            description: row.desc.to_string(),
            is_default: row.is_default,
            default_effort: row.default_effort,
            thinking_options: row
                .efforts
                .iter()
                .map(|e| ThinkingOptionSpec {
                    effort: *e,
                    label: e.display_label().to_string(),
                    description: None,
                    is_default: Some(*e) == row.default_effort,
                })
                .collect(),
            supports_fast_mode: antigravity_model_supports_fast_mode(row.id, None, false),
        })
        .collect();

    ProviderModelCatalog {
        provider: ProviderKind::Antigravity,
        models,
        configured_default_model: Some("gemini-4-neon".to_string()),
        configured_default_effort: Some(ReasoningEffort::High),
    }
}

pub(super) async fn probe_antigravity_models_in_dir_with_config(
    executable: Option<&Path>,
    isolated_slot_dir: Option<&Path>,
    mutex: &tokio::sync::Mutex<()>,
    lock_path: Option<&Path>,
    lock_wait_timeout: Duration,
) -> ProviderModelCatalog {
    let Some(exe) = executable else {
        return fallback_antigravity_models();
    };

    let Ok(_probe_guard) = acquire_agy_probe_guard(mutex, lock_path, lock_wait_timeout).await
    else {
        return fallback_antigravity_models();
    };

    let probe_cwd = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));

    let mut args = vec!["acp".to_string(), "--stdio".to_string()];
    if let Some(slot_dir) = isolated_slot_dir {
        refresh_antigravity_slot_isolation_markers(slot_dir);
        args.push("--gemini-dir".to_string());
        args.push(slot_dir.join(".gemini").to_string_lossy().to_string());
        args.push("--app-data-dir".to_string());
        args.push("antigravity-cli".to_string());
    }
    let launch = crate::resolve_executable_for_launch(exe);
    let mut cmd = launch.to_tokio_command(&args);
    cmd.env("NO_COLOR", "1")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    if isolated_slot_dir.is_some() {
        cmd.env(AGY_FORCE_FILE_TOKEN_STORAGE_ENV, "1")
            .env_remove("AGY_ADC_AUTH")
            .env_remove("GEMINI_API_KEY");
        #[cfg(target_os = "linux")]
        cmd.env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/dev/null");
    }
    let Ok(mut child) = cmd.spawn() else {
        return fallback_antigravity_models();
    };
    let Some(mut stdin) = child.stdin.take() else {
        let _ = child.kill().await;
        return fallback_antigravity_models();
    };
    let Some(stdout) = child.stdout.take() else {
        drop(stdin);
        let _ = child.kill().await;
        return fallback_antigravity_models();
    };

    let rpc_res = tokio::time::timeout(Duration::from_secs(6), async {
        let mut lines = BufReader::new(stdout).lines();

        let init_req = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {
                    "name": "orbit_model_probe",
                    "version": env!("CARGO_PKG_VERSION")
                }
            }
        });
        stdin
            .write_all(format!("{init_req}\n").as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        stdin.flush().await.map_err(|e| e.to_string())?;

        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("id").and_then(|x| x.as_i64()) == Some(1)
            {
                break;
            }
        }

        let new_req = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": {
                "cwd": probe_cwd.to_string_lossy(),
                "mcpServers": []
            }
        });
        stdin
            .write_all(format!("{new_req}\n").as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        stdin.flush().await.map_err(|e| e.to_string())?;

        let mut sess_result: Option<Value> = None;
        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("id").and_then(|x| x.as_i64()) == Some(2)
            {
                sess_result = v.get("result").cloned();
                break;
            }
        }

        // Best-effort close temporary probe session cleanly and signal EOF before waiting for exit
        // so SIGKILL never interrupts an in-progress keyring write.
        if let Some(sid) = sess_result
            .as_ref()
            .and_then(|r| r.get("sessionId"))
            .and_then(|v| v.as_str())
        {
            let close_req = json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/close",
                "params": { "sessionId": sid }
            });
            let _ = stdin.write_all(format!("{close_req}\n").as_bytes()).await;
            let _ = stdin.flush().await;
        }

        drop(stdin);
        Ok::<Option<Value>, String>(sess_result)
    })
    .await;

    if rpc_res.is_ok() {
        let _ = tokio::time::timeout(Duration::from_millis(800), child.wait()).await;
    }
    if !matches!(child.try_wait(), Ok(Some(_))) {
        let _ = child.kill().await;
    }

    let Ok(Ok(Some(res_val))) = rpc_res else {
        return fallback_antigravity_models();
    };

    let available_ids: Vec<String> = res_val
        .pointer("/models/availableModels")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.get("modelId").and_then(|x| x.as_str()))
                .map(ToOwned::to_owned)
                .collect()
        })
        .unwrap_or_default();

    let config_options = res_val
        .get("configOptions")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let model_opt = config_options
        .iter()
        .find(|o| o.get("id").and_then(|x| x.as_str()) == Some("model"));
    let thought_opt = config_options
        .iter()
        .find(|o| o.get("id").and_then(|x| x.as_str()) == Some("thought_level"));
    let has_fast_config_option = config_options
        .iter()
        .any(|o| o.get("id").and_then(|x| x.as_str()) == Some("fast_mode"));

    let default_model_id = model_opt
        .and_then(|o| o.get("currentValue"))
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);
    let default_effort = thought_opt
        .and_then(|o| o.get("currentValue"))
        .and_then(|v| v.as_str())
        .and_then(ReasoningEffort::from_slug)
        .or(Some(ReasoningEffort::Medium));

    let mut models = Vec::new();
    if let Some(opts) = model_opt
        .and_then(|o| o.get("options"))
        .and_then(|v| v.as_array())
    {
        for opt in opts {
            let Some(base_id) = opt
                .get("value")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            else {
                continue;
            };
            let label = opt
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or(base_id)
                .to_string();
            let description = opt
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();

            // Discover exact supported efforts for this base model from `availableModels`
            let mut supported_efforts = Vec::new();
            for (suf, eff) in [
                ("low", ReasoningEffort::Low),
                ("medium", ReasoningEffort::Medium),
                ("high", ReasoningEffort::High),
                ("xhigh", ReasoningEffort::Xhigh),
                ("max", ReasoningEffort::Max),
            ] {
                let candidate = format!("{base_id}-{suf}");
                if available_ids.iter().any(|aid| aid == &candidate) {
                    supported_efforts.push(eff);
                }
            }

            let model_def_eff = if supported_efforts.is_empty() {
                None
            } else if let Some(de) = default_effort
                && supported_efforts.contains(&de)
            {
                Some(de)
            } else {
                supported_efforts.first().copied()
            };

            let thinking_options = supported_efforts
                .into_iter()
                .map(|eff| ThinkingOptionSpec {
                    effort: eff,
                    label: eff.display_label().to_string(),
                    description: None,
                    is_default: Some(eff) == model_def_eff,
                })
                .collect();

            models.push(ProviderModelSpec {
                id: base_id.to_string(),
                label,
                description,
                is_default: default_model_id.as_deref() == Some(base_id),
                default_effort: model_def_eff,
                thinking_options,
                supports_fast_mode: antigravity_model_supports_fast_mode(
                    base_id,
                    Some(opt),
                    has_fast_config_option,
                ),
            });
        }
    }

    if models.is_empty() {
        return fallback_antigravity_models();
    }
    if !models.iter().any(|m| m.is_default)
        && let Some(first) = models.first_mut()
    {
        first.is_default = true;
    }

    ProviderModelCatalog {
        provider: ProviderKind::Antigravity,
        models,
        configured_default_model: default_model_id,
        configured_default_effort: default_effort,
    }
}

#[cfg(all(test, unix))]
pub(super) async fn probe_antigravity_models_with_config(
    executable: Option<&Path>,
    mutex: &tokio::sync::Mutex<()>,
    lock_path: Option<&Path>,
    lock_wait_timeout: Duration,
) -> ProviderModelCatalog {
    probe_antigravity_models_in_dir_with_config(
        executable,
        None,
        mutex,
        lock_path,
        lock_wait_timeout,
    )
    .await
}

pub async fn probe_antigravity_models_in_dir(
    executable: Option<&Path>,
    isolated_slot_dir: Option<&Path>,
) -> ProviderModelCatalog {
    probe_antigravity_models_in_dir_with_config(
        executable,
        isolated_slot_dir,
        agy_probe_mutex(),
        default_agy_probe_lock_path().as_deref(),
        AGY_PROBE_LOCK_WAIT_TIMEOUT,
    )
    .await
}

pub async fn probe_antigravity_models(executable: Option<&Path>) -> ProviderModelCatalog {
    probe_antigravity_models_in_dir(executable, None).await
}
