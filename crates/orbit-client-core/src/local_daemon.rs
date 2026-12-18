//! Native desktop local-daemon sidecar synchronization & CLI installation (`orbit-client-core`).
//!
//! Extracted from `apps/desktop/src-tauri/src/updater.rs` with zero Tauri dependencies so
//! `apps/macos` (via `orbit-ffi-uniffi`) and future native desktop shells share the exact same:
//! - Dev-build & `/target/debug/` LaunchAgent guard
//! - Bundled sidecar discovery (`Orbit.app/Contents/MacOS/orbit`)
//! - Strict never-downgrade SemVer comparison
//! - Atomic executable installation to `~/.local/bin/orbit` (without silently mutating shell RC)
//! - Zero-downtime `orbit daemon up` hot-restart preserving custom `ORBIT_HOME` & `daemon.addr`
//!
//! Under Sparkle 2 on macOS, the bundled signed sidecar is the sole binary source — no external
//! GitHub `SHA256SUMS.txt` download fallback is performed.

use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::desktop_ops::resolve_user_home;

static LOCAL_DAEMON_SYNC_LOCK: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalDaemonSyncResult {
    /// `"updated"` | `"restarted"` | `"skipped_dev"`
    pub status: String,
    pub daemon_version: Option<String>,
    /// `"bundled"` | `"existing"` | `"dev"`
    pub source: String,
}

/// SemVer comparator (`X.Y.Z[-prerelease][+build]`), ignoring optional leading `v`/`V`.
pub fn compare_semver(a: &str, b: &str) -> Ordering {
    fn split_semver(v: &str) -> ([u32; 3], Option<&str>) {
        let without_build = v
            .trim()
            .trim_start_matches(['v', 'V'])
            .split('+')
            .next()
            .unwrap_or("0.0.0");
        let (core, pre) = match without_build.split_once('-') {
            Some((c, p)) if !p.is_empty() => (c, Some(p)),
            Some((c, _)) => (c, None),
            None => (without_build, None),
        };
        let mut it = core.split('.');
        let parts = [
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
        ];
        (parts, pre)
    }

    fn cmp_prerelease(a: &str, b: &str) -> Ordering {
        let mut a_ids = a.split('.');
        let mut b_ids = b.split('.');
        loop {
            match (a_ids.next(), b_ids.next()) {
                (Some(ai), Some(bi)) => {
                    let ord = match (ai.parse::<u64>().ok(), bi.parse::<u64>().ok()) {
                        (Some(an), Some(bn)) => an.cmp(&bn),
                        (Some(_), None) => Ordering::Less,
                        (None, Some(_)) => Ordering::Greater,
                        (None, None) => ai.cmp(bi),
                    };
                    if ord != Ordering::Equal {
                        return ord;
                    }
                }
                (Some(_), None) => return Ordering::Greater,
                (None, Some(_)) => return Ordering::Less,
                (None, None) => return Ordering::Equal,
            }
        }
    }

    let (a_parts, a_pre) = split_semver(a);
    let (b_parts, b_pre) = split_semver(b);
    match a_parts.cmp(&b_parts) {
        Ordering::Equal => match (a_pre, b_pre) {
            (None, None) => Ordering::Equal,
            (None, Some(_)) => Ordering::Greater,
            (Some(_), None) => Ordering::Less,
            (Some(ap), Some(bp)) => cmp_prerelease(ap, bp),
        },
        ord => ord,
    }
}

/// Returns `true` when `sidecar_ver` should replace `installed_ver` without ever downgrading.
pub fn should_install_sidecar(sidecar_ver: &str, installed_ver: Option<&str>, force: bool) -> bool {
    installed_ver
        .map(|cur| {
            let ord = compare_semver(sidecar_ver, cur);
            ord == Ordering::Greater || (force && ord == Ordering::Equal)
        })
        .unwrap_or(true)
}

/// Returns `true` when a macOS/Linux user service points at a local `/target/debug/` build.
pub fn is_dev_daemon_configured() -> bool {
    let Some(home) = resolve_user_home() else {
        return false;
    };
    is_dev_daemon_configured_in(&home)
}

pub fn is_dev_daemon_configured_in(home: &Path) -> bool {
    let candidates = [
        home.join("Library/LaunchAgents/dev.orbit.daemon.plist"),
        home.join(".config/systemd/user/orbit-daemon.service"),
    ];
    for path in candidates {
        if let Ok(content) = std::fs::read_to_string(&path) {
            let normalized = content.replace('\\', "/").to_ascii_lowercase();
            if normalized.contains("/target/debug/") {
                return true;
            }
        }
    }
    false
}

/// Returns `true` when `a` and `b` resolve to the exact same underlying file (using device/inode
/// identity on Unix to avoid false negatives on case-insensitive APFS such as `Orbit` vs `orbit`).
fn refers_to_same_file(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if let (Ok(ma), Ok(mb)) = (std::fs::metadata(a), std::fs::metadata(b)) {
            return ma.dev() == mb.dev() && ma.ino() == mb.ino();
        }
    }
    if let (Ok(ca), Ok(cb)) = (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        return ca
            .to_string_lossy()
            .eq_ignore_ascii_case(&cb.to_string_lossy());
    }
    false
}

/// Locate the bundled `orbit` CLI sidecar adjacent to the running app executable
/// (`Orbit.app/Contents/MacOS/orbit`, with the GUI executable named distinctly e.g. `OrbitApp`
/// so case-insensitive APFS volumes can hold both binaries side by side).
pub fn bundled_orbit_sidecar_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let names: &[&str] = if cfg!(windows) {
        &["orbit.exe", "orbit-x86_64-pc-windows-msvc.exe"]
    } else if cfg!(target_os = "macos") {
        &["orbit", "orbit-aarch64-apple-darwin"]
    } else {
        &[
            "orbit",
            "orbit-aarch64-unknown-linux-gnu",
            "orbit-x86_64-unknown-linux-gnu",
        ]
    };
    for name in names {
        let candidate = dir.join(name);
        if candidate.is_file() && !refers_to_same_file(&candidate, &exe) {
            return Some(candidate);
        }
    }
    None
}

/// Probe `<binary> --version` with a short timeout and return the extracted SemVer token.
pub async fn probe_orbit_binary_version(path: &Path) -> Option<String> {
    if !path.is_file() {
        return None;
    }
    let mut cmd = tokio::process::Command::new(path);
    cmd.arg("--version").kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(0x0800_0000);
    let out = tokio::time::timeout(Duration::from_secs(5), cmd.output())
        .await
        .ok()?
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    parse_orbit_version_output(&stdout)
}

pub fn parse_orbit_version_output(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // Typical output: `orbit 0.15.37` or `0.15.37`
    let token = trimmed.split_whitespace().last()?.trim_start_matches('v');
    let first = token.chars().next()?;
    if first.is_ascii_digit() {
        Some(token.to_string())
    } else {
        None
    }
}

/// Atomically copy `src` into `dst` (via a private sibling temp file + `0o755` + `rename`).
/// Rejects symlinked destinations to avoid overwriting unexpected targets.
pub fn atomic_install_executable(src: &Path, dst: &Path) -> Result<(), String> {
    if let Ok(meta) = std::fs::symlink_metadata(dst)
        && meta.file_type().is_symlink()
    {
        return Err(format!(
            "refusing to overwrite symlinked executable destination: {}",
            dst.display()
        ));
    }
    if let Some(parent) = dst.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {e}", parent.display()))?;
    }
    let tmp_name = format!(
        ".{}.tmp.{}.{}",
        dst.file_name().and_then(|n| n.to_str()).unwrap_or("orbit"),
        std::process::id(),
        Uuid::new_v4()
    );
    let tmp = dst
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(tmp_name);
    if let Err(e) = std::fs::copy(src, &tmp) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("failed to stage executable {}: {e}", tmp.display()));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(e) = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755)) {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("failed to chmod {}: {e}", tmp.display()));
        }
    }
    if let Err(e) = std::fs::rename(&tmp, dst) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!(
            "failed to atomically install {}: {e}",
            dst.display()
        ));
    }
    Ok(())
}

/// Explicitly install the bundled `orbit` CLI sidecar into `~/.local/bin/orbit` without mutating
/// shell RC profiles. Returns the installed path string.
pub fn install_bundled_cli_to_local_bin() -> Result<String, String> {
    let sidecar = bundled_orbit_sidecar_path().ok_or_else(|| {
        "Bundled `orbit` CLI sidecar was not found inside this application bundle.".to_string()
    })?;
    let home =
        resolve_user_home().ok_or_else(|| "Unable to resolve user home directory".to_string())?;
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    let dst = home.join(".local").join("bin").join(exe_name);
    atomic_install_executable(&sidecar, &dst)?;
    Ok(dst.to_string_lossy().into_owned())
}

/// Synchronize `~/.local/bin/orbit` strictly from the bundled signed sidecar (never downgrading,
/// never downloading unsigned/checksum-only binaries from GitHub) and hot-restart `orbit daemon up`
/// while preserving running `orbit shim` processes and custom `ORBIT_HOME`/`daemon.addr`.
pub async fn sync_local_daemon_from_sidecar(force: bool) -> Result<LocalDaemonSyncResult, String> {
    if !force && (cfg!(debug_assertions) || is_dev_daemon_configured()) {
        return Ok(LocalDaemonSyncResult {
            status: "skipped_dev".to_string(),
            daemon_version: None,
            source: "dev".to_string(),
        });
    }

    let _sync_guard = LOCAL_DAEMON_SYNC_LOCK
        .get_or_init(|| tokio::sync::Mutex::new(()))
        .lock()
        .await;

    let home =
        resolve_user_home().ok_or_else(|| "Unable to resolve user home directory".to_string())?;
    let install_dir = home.join(".local").join("bin");
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    let install_path = install_dir.join(exe_name);

    let mut source = "existing";
    let mut installed_version = probe_orbit_binary_version(&install_path).await;

    if let Some(sidecar) = bundled_orbit_sidecar_path()
        && let Some(sidecar_ver) = probe_orbit_binary_version(&sidecar).await
        && should_install_sidecar(&sidecar_ver, installed_version.as_deref(), force)
    {
        atomic_install_executable(&sidecar, &install_path)?;
        installed_version = Some(sidecar_ver);
        source = "bundled";
    }

    if !install_path.is_file() {
        return Err(
            "Local `orbit` binary is not installed and no bundled sidecar is present.".to_string(),
        );
    }

    let mut up_cmd = tokio::process::Command::new(&install_path);
    up_cmd.kill_on_drop(true);
    #[cfg(windows)]
    up_cmd.creation_flags(0x0800_0000);
    // Note: custom `daemon.addr` is honored when `ORBIT_HOME` is explicitly set (matching Tauri).
    if let Some(custom_home) = std::env::var_os("ORBIT_HOME")
        .map(PathBuf::from)
        .filter(|p| !p.as_os_str().is_empty())
    {
        up_cmd.arg("--home").arg(&custom_home);
        if let Ok(raw_addr) = std::fs::read_to_string(custom_home.join("daemon.addr"))
            && let Ok(addr) = raw_addr.trim().parse::<std::net::SocketAddr>()
            && addr.port() > 0
        {
            up_cmd
                .arg("daemon")
                .arg("up")
                .arg("--listen")
                .arg(addr.to_string());
        } else {
            up_cmd.args(["daemon", "up"]);
        }
    } else {
        up_cmd.args(["daemon", "up"]);
    }

    let out = tokio::time::timeout(Duration::from_secs(30), up_cmd.output())
        .await
        .map_err(|_| "`orbit daemon up` timed out after 30s".to_string())?
        .map_err(|e| format!("Failed to run `orbit daemon up`: {e}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        return Err(if detail.is_empty() {
            format!("`orbit daemon up` exited with {}", out.status)
        } else {
            detail
        });
    }

    Ok(LocalDaemonSyncResult {
        status: if source == "existing" {
            "restarted".to_string()
        } else {
            "updated".to_string()
        },
        daemon_version: installed_version,
        source: source.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_ordering_and_never_downgrade_gate() {
        assert_eq!(compare_semver("0.15.37", "0.15.36"), Ordering::Greater);
        assert_eq!(compare_semver("v0.16.0", "0.15.99"), Ordering::Greater);
        assert_eq!(compare_semver("0.15.37", "0.15.37-rc.1"), Ordering::Greater);
        assert_eq!(
            compare_semver("0.15.37-beta.2", "0.15.37-beta.10"),
            Ordering::Less
        );

        assert!(should_install_sidecar("0.16.0", Some("0.15.37"), false));
        assert!(!should_install_sidecar("0.15.37", Some("0.15.37"), false));
        assert!(should_install_sidecar("0.15.37", Some("0.15.37"), true));
        assert!(!should_install_sidecar("0.15.36", Some("0.15.37"), true));
        assert!(should_install_sidecar("0.15.37", None, false));
    }

    #[test]
    fn detects_dev_daemon_launch_agent_and_parses_version() {
        let dir = std::env::temp_dir().join(format!("orbit-dev-plist-{}", Uuid::new_v4()));
        let la_dir = dir.join("Library/LaunchAgents");
        std::fs::create_dir_all(&la_dir).expect("mkdir");
        assert!(!is_dev_daemon_configured_in(&dir));

        std::fs::write(
            la_dir.join("dev.orbit.daemon.plist"),
            "<string>/Users/dev/orbit/target/debug/orbit</string>",
        )
        .expect("write plist");
        assert!(is_dev_daemon_configured_in(&dir));

        assert_eq!(
            parse_orbit_version_output("orbit 0.15.37\n"),
            Some("0.15.37".to_string())
        );
        assert_eq!(
            parse_orbit_version_output("v1.2.3-beta.1"),
            Some("1.2.3-beta.1".to_string())
        );
        assert_eq!(parse_orbit_version_output("error: unknown"), None);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn atomic_install_executable_replaces_target_cleanly() {
        let dir = std::env::temp_dir().join(format!("orbit-atomic-bin-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let src = dir.join("orbit-new");
        let dst = dir.join("bin/orbit");
        std::fs::write(&src, b"#!/bin/sh\necho orbit 0.16.0\n").expect("write src");

        atomic_install_executable(&src, &dst).expect("install");
        assert_eq!(
            std::fs::read(&dst).expect("read dst"),
            b"#!/bin/sh\necho orbit 0.16.0\n"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&dst).expect("meta").permissions().mode();
            assert_eq!(mode & 0o777, 0o755);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
