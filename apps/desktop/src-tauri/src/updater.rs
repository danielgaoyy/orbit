//! Built-in 1-click Desktop Self-Updater for macOS (`.dmg`), Windows (`.exe`/`.msi`), and Linux (`.deb`).
//!
//! - Queries GitHub Releases (`<ORBIT_GITHUB_REPO>/releases/latest`, defaulting to [`orbit_protocol::DEFAULT_GITHUB_REPO`])
//! - Streams release artifact with live MB/MB progress to the UI
//! - On macOS: mounts `.dmg` silently, replaces `/Applications/Orbit.app` (or current `.app` bundle)
//!   via `ditto`, runs `xattr -dr com.apple.quarantine` automatically so Gatekeeper never blocks launch, unmounts, and relaunches!
//! - On Windows: downloads the NSIS `.exe` installer and launches it cleanly!
//! - On Linux: extracts/installs `.deb` binary in place (or via `sudo -n dpkg -i`) and relaunches!

use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use futures_util::StreamExt;
use orbit_client_core::desktop_ops::resolve_orbit_home_dir;
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, ipc::Channel};
use tokio::io::AsyncWriteExt;

pub const CURRENT_APP_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const UPDATE_STATE_FILENAME: &str = "desktop-update-state.json";
pub const UPDATE_STAGING_MARKER_FILENAME: &str = ".orbit-update-staging";
pub const TX_BACKUP_PREFIX: &str = "orbit.exe.txbackup.";
const STALE_UPDATE_STAGING_MAX_AGE: Duration = Duration::from_secs(3600);
pub const WINDOWS_INSTALLER_TIMEOUT_SECS: u64 = 600;
const STALE_INSTALLING_GRACE_SECS: u64 = 60;
pub const STALE_INSTALLING_TIMEOUT_MS: u64 =
    (WINDOWS_INSTALLER_TIMEOUT_SECS + STALE_INSTALLING_GRACE_SECS) * 1000;
pub const VERIFYING_GRACE_MS: u64 = 120 * 1000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateTransactionStatus {
    /// "installing" | "verifying" | "completed" | "failed" | "cancelled"
    pub state: String,
    pub from_version: String,
    pub target_version: String,
    /// "nsis" | "msi" | "dmg" | "deb"
    pub package_kind: String,
    pub message: Option<String>,
    pub updated_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub staging_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retired_sidecar_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coordinator_pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migration_warning: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowsInstallKind {
    Nsis,
    Msi,
}

impl WindowsInstallKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Nsis => "nsis",
            Self::Msi => "msi",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReleaseUpdateInfo {
    pub current_version: String,
    pub tag_name: String,
    pub latest_version: String,
    pub html_url: String,
    pub notes: String,
    pub has_newer_version: bool,
    pub macos_dmg_url: Option<String>,
    pub linux_arm64_deb_url: Option<String>,
    pub linux_x64_deb_url: Option<String>,
    #[serde(default)]
    pub windows_nsis_url: Option<String>,
    #[serde(default)]
    pub windows_msi_url: Option<String>,
    #[serde(default)]
    pub windows_arm64_nsis_url: Option<String>,
    #[serde(default)]
    pub windows_arm64_msi_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppUpdateProgress {
    pub progress: f64,
    pub status: String,
    pub done: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalDaemonSyncResult {
    /// "updated" | "restarted" | "skipped_dev"
    pub status: String,
    pub daemon_version: Option<String>,
    /// "bundled" | "github" | "existing" | "dev"
    pub source: String,
}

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
                    let a_num = ai.parse::<u64>().ok();
                    let b_num = bi.parse::<u64>().ok();
                    let ord = match (a_num, b_num) {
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

pub fn is_newer_version(candidate: &str, current: &str) -> bool {
    compare_semver(candidate, current) == Ordering::Greater
}

fn resolve_github_token() -> Option<String> {
    for key in ["ORBIT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn extract_tag_from_release_url(url: &str) -> Option<String> {
    let clean = url.split(['?', '#']).next()?.trim().trim_end_matches('/');
    let (_, after_tag) = clean.rsplit_once("/releases/tag/")?;
    let tag = after_tag.split('/').next()?.trim();
    if tag.is_empty() {
        return None;
    }
    Some(tag.to_string())
}

fn build_release_info_from_tag(tag_name: &str, current_version: &str) -> ReleaseUpdateInfo {
    let repo = orbit_protocol::configured_github_repo();
    let clean_tag = tag_name.trim().to_string();
    let latest_version = clean_tag.trim_start_matches(['v', 'V']).to_string();
    ReleaseUpdateInfo {
        current_version: current_version.to_string(),
        latest_version: latest_version.clone(),
        has_newer_version: compare_semver(&latest_version, current_version) == Ordering::Greater,
        macos_dmg_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-macOS-AppleSilicon.dmg"
        )),
        linux_arm64_deb_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Linux-arm64.deb"
        )),
        linux_x64_deb_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Linux-x64.deb"
        )),
        windows_nsis_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Windows-x64-setup.exe"
        )),
        windows_msi_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Windows-x64.msi"
        )),
        windows_arm64_nsis_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Windows-arm64-setup.exe"
        )),
        windows_arm64_msi_url: Some(format!(
            "https://github.com/{repo}/releases/download/{clean_tag}/Orbit-Windows-arm64.msi"
        )),
        html_url: format!("https://github.com/{repo}/releases/tag/{clean_tag}"),
        tag_name: clean_tag,
        notes: String::new(),
    }
}

async fn resolve_latest_tag_via_web_redirect() -> Result<String, String> {
    let repo = orbit_protocol::configured_github_repo();
    let no_redirect_client = reqwest::Client::builder()
        .timeout(Duration::from_secs(12))
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(format!("Orbit-Desktop/{CURRENT_APP_VERSION}"))
        .build()
        .map_err(|e| format!("Failed to initialize redirect client: {e}"))?;

    let latest_web_url = format!("https://github.com/{repo}/releases/latest");

    // Prefer a lightweight HEAD request (0 body bytes, never consumes api.github.com quota);
    // fall back to GET if a proxy rejects HEAD.
    for use_head in [true, false] {
        let req = if use_head {
            no_redirect_client.head(&latest_web_url)
        } else {
            no_redirect_client.get(&latest_web_url)
        };
        match req.send().await {
            Ok(resp) => {
                if resp.status().is_redirection()
                    && let Some(loc) = resp
                        .headers()
                        .get(reqwest::header::LOCATION)
                        .and_then(|v| v.to_str().ok())
                    && let Some(tag) = extract_tag_from_release_url(loc)
                {
                    return Ok(tag);
                }
                if let Some(tag) = extract_tag_from_release_url(resp.url().as_str()) {
                    return Ok(tag);
                }
                if !use_head {
                    return Err(format!(
                        "GitHub Releases redirect did not include a version tag (HTTP {})",
                        resp.status()
                    ));
                }
            }
            Err(e) if !use_head => {
                return Err(format!("Failed to connect to GitHub Releases: {e}"));
            }
            Err(_) => {}
        }
    }

    Err("Unable to resolve latest release tag from GitHub Releases redirect".to_string())
}

async fn fetch_release_json(
    client: &reqwest::Client,
    api_url: &str,
) -> Result<serde_json::Value, String> {
    let mut req = client
        .get(api_url)
        .header("Accept", "application/vnd.github+json");
    if let Some(token) = resolve_github_token() {
        req = req.bearer_auth(token);
    }
    let resp = req
        .send()
        .await
        .map_err(|e| format!("Failed to connect to GitHub API: {e}"))?;

    if !resp.status().is_success() {
        let status = resp.status();
        if status.as_u16() == 403 {
            return Err("GitHub API rate limit exceeded (HTTP 403)".to_string());
        }
        return Err(format!(
            "GitHub API returned unexpected status: HTTP {status}"
        ));
    }

    resp.json::<serde_json::Value>()
        .await
        .map_err(|e| format!("Failed to parse release metadata: {e}"))
}

pub async fn check_latest_release() -> Result<ReleaseUpdateInfo, String> {
    let repo = orbit_protocol::configured_github_repo();
    // 1. Primary path: resolve latest release tag via `github.com/.../releases/latest` 302 redirect.
    //    This bypasses `api.github.com` completely and never hits the 60 req/hr unauthenticated limit.
    match resolve_latest_tag_via_web_redirect().await {
        Ok(tag) => {
            let mut info = build_release_info_from_tag(&tag, CURRENT_APP_VERSION);
            // Best-effort enrichment (release notes & exact asset URLs); silently ignore API rate limits.
            if let Ok(api_client) = reqwest::Client::builder()
                .timeout(Duration::from_secs(4))
                .user_agent(format!("Orbit-Desktop/{CURRENT_APP_VERSION}"))
                .build()
            {
                let api_url = format!("https://api.github.com/repos/{repo}/releases/tags/{tag}");
                if let Ok(json) = fetch_release_json(&api_client, &api_url).await {
                    let enriched = parse_github_release_json(&json, CURRENT_APP_VERSION);
                    if !enriched.notes.is_empty() {
                        info.notes = enriched.notes;
                    }
                    if enriched.macos_dmg_url.is_some() {
                        info.macos_dmg_url = enriched.macos_dmg_url;
                    }
                    if enriched.linux_arm64_deb_url.is_some() {
                        info.linux_arm64_deb_url = enriched.linux_arm64_deb_url;
                    }
                    if enriched.linux_x64_deb_url.is_some() {
                        info.linux_x64_deb_url = enriched.linux_x64_deb_url;
                    }
                    if enriched.windows_nsis_url.is_some() {
                        info.windows_nsis_url = enriched.windows_nsis_url;
                    }
                    if enriched.windows_msi_url.is_some() {
                        info.windows_msi_url = enriched.windows_msi_url;
                    }
                    if enriched.windows_arm64_nsis_url.is_some() {
                        info.windows_arm64_nsis_url = enriched.windows_arm64_nsis_url;
                    }
                    if enriched.windows_arm64_msi_url.is_some() {
                        info.windows_arm64_msi_url = enriched.windows_arm64_msi_url;
                    }
                }
            }
            Ok(info)
        }
        Err(web_err) => {
            // 2. Fallback path: query GitHub REST API directly in case github.com web is proxied differently.
            let client = reqwest::Client::builder()
                .timeout(Duration::from_secs(12))
                .user_agent(format!("Orbit-Desktop/{CURRENT_APP_VERSION}"))
                .build()
                .map_err(|e| format!("Failed to initialize update client: {e}"))?;
            let api_url = format!("https://api.github.com/repos/{repo}/releases/latest");
            match fetch_release_json(&client, &api_url).await {
                Ok(json) => Ok(parse_github_release_json(&json, CURRENT_APP_VERSION)),
                Err(api_err) => Err(format!("{web_err}; API fallback also failed: {api_err}")),
            }
        }
    }
}

fn parse_github_release_json(json: &serde_json::Value, current_version: &str) -> ReleaseUpdateInfo {
    let repo = orbit_protocol::configured_github_repo();
    let tag_name = json
        .get("tag_name")
        .and_then(|v| v.as_str())
        .unwrap_or("v0.0.0")
        .trim()
        .to_string();
    let latest_version = tag_name.trim_start_matches(['v', 'V']).to_string();
    let html_url = json
        .get("html_url")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| format!("https://github.com/{repo}/releases/latest"));
    let notes = json
        .get("body")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();

    let mut dmg_url = None;
    let mut linux_arm_deb = None;
    let mut linux_x64_deb = None;
    let mut windows_nsis = None;
    let mut windows_msi = None;
    let mut windows_arm64_nsis = None;
    let mut windows_arm64_msi = None;

    if let Some(assets) = json.get("assets").and_then(|v| v.as_array()) {
        for item in assets {
            let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let Some(dl) = item
                .get("browser_download_url")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            if name.ends_with(".dmg") {
                dmg_url = Some(dl.to_string());
            } else if name == "Orbit-Linux-arm64.deb" {
                linux_arm_deb = Some(dl.to_string());
            } else if name == "Orbit-Linux-x64.deb" {
                linux_x64_deb = Some(dl.to_string());
            } else if name == "Orbit-Windows-arm64-setup.exe" {
                windows_arm64_nsis = Some(dl.to_string());
            } else if name == "Orbit-Windows-arm64.msi" {
                windows_arm64_msi = Some(dl.to_string());
            } else if name == "Orbit-Windows-x64-setup.exe"
                || (name.ends_with("-setup.exe")
                    && name.contains("Orbit")
                    && !name.contains("arm64"))
            {
                windows_nsis = Some(dl.to_string());
            } else if name == "Orbit-Windows-x64.msi"
                || (name.ends_with(".msi") && name.contains("Orbit") && !name.contains("arm64"))
            {
                windows_msi = Some(dl.to_string());
            }
        }
    }

    ReleaseUpdateInfo {
        current_version: current_version.to_string(),
        latest_version: latest_version.clone(),
        has_newer_version: compare_semver(&latest_version, current_version) == Ordering::Greater,
        macos_dmg_url: dmg_url.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-macOS-AppleSilicon.dmg"
            ))
        }),
        linux_arm64_deb_url: linux_arm_deb.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Linux-arm64.deb"
            ))
        }),
        linux_x64_deb_url: linux_x64_deb.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Linux-x64.deb"
            ))
        }),
        windows_nsis_url: windows_nsis.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Windows-x64-setup.exe"
            ))
        }),
        windows_msi_url: windows_msi.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Windows-x64.msi"
            ))
        }),
        windows_arm64_nsis_url: windows_arm64_nsis.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Windows-arm64-setup.exe"
            ))
        }),
        windows_arm64_msi_url: windows_arm64_msi.or_else(|| {
            Some(format!(
                "https://github.com/{repo}/releases/download/{tag_name}/Orbit-Windows-arm64.msi"
            ))
        }),
        tag_name,
        html_url,
        notes,
    }
}

/// Strictly validate a GitHub release tag (`vX.Y.Z` with optional `-prerelease` / `.prerelease`,
/// disallowing path traversal or control characters).
fn normalize_and_validate_release_tag(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err(format!("Invalid release tag: {raw}"));
    }
    let normalized = if let Some(rest) = trimmed.strip_prefix(['v', 'V']) {
        format!("v{rest}")
    } else {
        format!("v{trimmed}")
    };
    let ver = &normalized[1..];
    let (core, suffix) = match ver.split_once('-') {
        Some((c, s)) => (c, Some(s)),
        None => (ver, None),
    };
    let mut parts = core.split('.');
    let valid_core = matches!(
        (parts.next(), parts.next(), parts.next(), parts.next()),
        (Some(a), Some(b), Some(c), None)
            if !a.is_empty()
                && !b.is_empty()
                && !c.is_empty()
                && a.bytes().all(|ch| ch.is_ascii_digit())
                && b.bytes().all(|ch| ch.is_ascii_digit())
                && c.bytes().all(|ch| ch.is_ascii_digit())
    );
    if !valid_core {
        return Err(format!("Invalid release tag: {raw}"));
    }
    if let Some(pre) = suffix
        && (pre.is_empty()
            || pre.contains("..")
            || !pre
                .bytes()
                .all(|ch| ch.is_ascii_alphanumeric() || ch == b'.' || ch == b'-'))
    {
        return Err(format!("Invalid release tag: {raw}"));
    }
    Ok(normalized)
}

/// Strict allowlist for HTTPS GitHub release-download hosts (blocks SSRF / arbitrary redirects).
fn is_allowed_github_release_download_url(url: &reqwest::Url) -> bool {
    if url.scheme() != "https" {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    matches!(
        host.to_ascii_lowercase().as_str(),
        "github.com" | "objects.githubusercontent.com" | "release-assets.githubusercontent.com"
    )
}

const RELEASE_DOWNLOAD_READ_TIMEOUT: Duration = Duration::from_secs(45);
const RELEASE_MANIFEST_TIMEOUT: Duration = Duration::from_secs(30);
const CLI_DOWNLOAD_TOTAL_TIMEOUT: Duration = Duration::from_secs(600);
const CLI_DOWNLOAD_MAX_ATTEMPTS: usize = 3;
const MAX_DECOMPRESSED_CLI_BYTES: u64 = 512 * 1024 * 1024;

fn build_github_release_download_client(
    connect_timeout: Duration,
    total_timeout: Option<Duration>,
) -> Result<reqwest::Client, String> {
    let policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many redirects while downloading GitHub release");
        }
        if !is_allowed_github_release_download_url(attempt.url()) {
            let blocked = attempt.url().to_string();
            return attempt.error(format!("blocked redirect to untrusted host: {blocked}"));
        }
        attempt.follow()
    });
    let mut builder = reqwest::Client::builder()
        .connect_timeout(connect_timeout)
        .read_timeout(RELEASE_DOWNLOAD_READ_TIMEOUT)
        .redirect(policy)
        .user_agent(format!("Orbit-Desktop/{CURRENT_APP_VERSION}"));
    if let Some(t) = total_timeout {
        builder = builder.timeout(t);
    }
    builder
        .build()
        .map_err(|e| format!("Failed to create download client: {e}"))
}

/// Create a private `0700` unique staging directory inside `std::env::temp_dir()` using atomic
/// `mkdir` (never follows pre-existing symlinks or reuses predictable PID-named directories),
/// and stamp it with an Orbit-owned `.orbit-update-staging` marker file.
fn create_private_update_staging_dir() -> Result<PathBuf, String> {
    use std::io::Write as _;

    let base = std::env::temp_dir();
    for _ in 0..16 {
        let rand_hex =
            orbit_crypto::sha256_hex_bytes(orbit_crypto::generate_vault_salt_b64().as_bytes());
        let dir_name = format!("orbit-update-{}", &rand_hex[..24]);
        let candidate = base.join(dir_name);
        #[cfg_attr(not(unix), allow(unused_mut))]
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        match builder.create(&candidate) {
            Ok(()) => {
                let marker_path = candidate.join(UPDATE_STAGING_MARKER_FILENAME);
                let mut opts = std::fs::OpenOptions::new();
                opts.write(true).create_new(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    opts.mode(0o600);
                }
                let write_marker = opts
                    .open(&marker_path)
                    .and_then(|mut f| f.write_all(b"orbit-update-staging\n"));
                if let Err(e) = write_marker {
                    let _ = std::fs::remove_dir_all(&candidate);
                    return Err(format!(
                        "Failed to write update staging marker file {}: {e}",
                        marker_path.display()
                    ));
                }
                return Ok(candidate);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(format!(
                    "Failed to create private update staging directory: {e}"
                ));
            }
        }
    }
    Err("Failed to allocate unique private update staging directory".to_string())
}

fn create_private_subdir(parent: &Path, name: &str) -> Result<PathBuf, String> {
    let path = parent.join(name);
    #[cfg_attr(not(unix), allow(unused_mut))]
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&path).map_err(|e| {
        format!(
            "Failed to create temporary subdirectory {}: {e}",
            path.display()
        )
    })?;
    Ok(path)
}

fn fixed_release_download_urls(tag_name: &str, asset_name: &str) -> (String, String) {
    let repo = orbit_protocol::configured_github_repo();
    let base = format!("https://github.com/{repo}/releases/download/{tag_name}");
    (
        format!("{base}/{asset_name}"),
        format!("{base}/{}", orbit_crypto::SHA256SUMS_FILENAME),
    )
}

fn validate_upgrade_target_tag(raw_tag: &str, current_version: &str) -> Result<String, String> {
    let normalized = normalize_and_validate_release_tag(raw_tag)?;
    let target_version = normalized.trim_start_matches(['v', 'V']);
    if !is_newer_version(target_version, current_version) {
        let cur_clean = current_version.trim().trim_start_matches(['v', 'V']);
        return Err(format!(
            "Refusing downgrade or reinstall: target {normalized} is not newer than current v{cur_clean}"
        ));
    }
    Ok(normalized)
}

fn now_epoch_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn default_update_state_path() -> Option<PathBuf> {
    resolve_orbit_home_dir().map(|dir| dir.join(UPDATE_STATE_FILENAME))
}

pub fn load_update_transaction_status(path: &Path) -> Option<UpdateTransactionStatus> {
    let raw = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save_update_transaction_status(
    path: &Path,
    status: &UpdateTransactionStatus,
) -> Result<(), String> {
    use std::io::Write as _;

    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create {}: {e}", parent.display()))?;
    }
    let payload = serde_json::to_vec_pretty(status)
        .map_err(|e| format!("Failed to serialize update status: {e}"))?;
    let tmp_path = path.with_file_name(format!(
        ".desktop-update-state.tmp.{}",
        next_unique_temp_suffix()
    ));
    let write_res = (|| -> Result<(), String> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts
            .open(&tmp_path)
            .map_err(|e| format!("Failed to create temp update status file: {e}"))?;
        f.write_all(&payload)
            .map_err(|e| format!("Failed to write temp update status file: {e}"))?;
        f.sync_all()
            .map_err(|e| format!("Failed to sync temp update status file: {e}"))?;
        drop(f);
        std::fs::rename(&tmp_path, path)
            .map_err(|e| format!("Failed to replace update status file: {e}"))?;
        Ok(())
    })();
    if write_res.is_err() {
        let _ = std::fs::remove_file(&tmp_path);
    }
    write_res
}

/// Returns `true` only for exact `orbit.exe.txbackup.<24 lowercase hex>` filenames
/// reserved exclusively for active updater transactions (never matched by NSIS `orbit.exe.old.*` sweeps).
pub fn is_valid_tx_backup_filename(name: &str) -> bool {
    let Some(hex) = name.strip_prefix(TX_BACKUP_PREFIX) else {
        return false;
    };
    hex.len() == 24 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn generate_tx_backup_filename() -> String {
    let rand_hex =
        orbit_crypto::sha256_hex_bytes(orbit_crypto::generate_vault_salt_b64().as_bytes());
    format!("{TX_BACKUP_PREFIX}{}", &rand_hex[..24])
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RetiredSidecarInspection {
    Valid(PathBuf),
    AlreadyAbsent,
    Invalid(String),
}

/// Validates a persisted `retired_sidecar_path` against the running application's `inst_dir`:
/// - rejects path traversal (`..`),
/// - requires exact `orbit.exe.txbackup.<24 lowercase hex>` filename,
/// - requires parent to canonicalize to `inst_dir`,
/// - rejects symlinks, directories, and Windows reparse points.
pub fn inspect_retired_sidecar_for_inst_dir(
    inst_dir: &Path,
    retired_path: &Path,
) -> RetiredSidecarInspection {
    if retired_path
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return RetiredSidecarInspection::Invalid(
            "retired sidecar path contains parent traversal".to_string(),
        );
    }
    let Some(file_name) = retired_path.file_name().and_then(|n| n.to_str()) else {
        return RetiredSidecarInspection::Invalid(
            "retired sidecar path has no valid UTF-8 filename".to_string(),
        );
    };
    if !is_valid_tx_backup_filename(file_name) {
        return RetiredSidecarInspection::Invalid(format!(
            "retired sidecar filename '{file_name}' does not match orbit.exe.txbackup.<24hex>"
        ));
    }
    let Some(parent) = retired_path.parent() else {
        return RetiredSidecarInspection::Invalid(
            "retired sidecar path has no parent directory".to_string(),
        );
    };
    let Ok(canon_inst) = std::fs::canonicalize(inst_dir) else {
        return RetiredSidecarInspection::Invalid(format!(
            "failed to canonicalize install directory {}",
            inst_dir.display()
        ));
    };
    let Ok(canon_parent) = std::fs::canonicalize(parent) else {
        return RetiredSidecarInspection::Invalid(format!(
            "failed to canonicalize retired sidecar parent {}",
            parent.display()
        ));
    };
    if canon_parent != canon_inst {
        return RetiredSidecarInspection::Invalid(format!(
            "retired sidecar parent {} does not match install directory {}",
            canon_parent.display(),
            canon_inst.display()
        ));
    }
    let verified = canon_inst.join(file_name);
    match std::fs::symlink_metadata(&verified) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || is_reparse_point(&meta) {
                RetiredSidecarInspection::Invalid(format!(
                    "retired sidecar {} is a symlink or reparse point",
                    verified.display()
                ))
            } else if !meta.file_type().is_file() {
                RetiredSidecarInspection::Invalid(format!(
                    "retired sidecar {} is not a regular file",
                    verified.display()
                ))
            } else {
                RetiredSidecarInspection::Valid(verified)
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            RetiredSidecarInspection::AlreadyAbsent
        }
        Err(err) => RetiredSidecarInspection::Invalid(format!(
            "failed to inspect retired sidecar {}: {err}",
            verified.display()
        )),
    }
}

/// Returns the verified canonical path iff `retired_path` is an existing, non-symlink,
/// non-reparse-point `orbit.exe.txbackup.<24hex>` direct child of `inst_dir`.
#[cfg(test)]
pub fn validate_retired_sidecar_for_inst_dir(
    inst_dir: &Path,
    retired_path: &Path,
) -> Option<PathBuf> {
    match inspect_retired_sidecar_for_inst_dir(inst_dir, retired_path) {
        RetiredSidecarInspection::Valid(path) => Some(path),
        RetiredSidecarInspection::AlreadyAbsent | RetiredSidecarInspection::Invalid(_) => None,
    }
}

#[cfg(any(target_os = "windows", test))]
pub fn parse_tasklist_csv_has_pid(csv_output: &str, pid: u32) -> bool {
    let pid_str = pid.to_string();
    for line in csv_output.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix('"') else {
            continue;
        };
        let Some((_, after_name)) = rest.split_once("\",\"") else {
            continue;
        };
        let Some((pid_col, _)) = after_name.split_once('"') else {
            continue;
        };
        if pid_col.trim() == pid_str {
            return true;
        }
    }
    false
}

fn is_coordinator_process_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let filter = format!("PID eq {pid}");
        Command::new("tasklist.exe")
            .args(["/FI", &filter, "/FO", "CSV", "/NH"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            .ok()
            .filter(|out| out.status.success())
            .is_some_and(|out| {
                let text = decode_windows_cli_output(&out.stdout);
                parse_tasklist_csv_has_pid(&text, pid)
            })
    }
    #[cfg(unix)]
    {
        Command::new("/bin/kill")
            .args(["-0", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    }
    #[cfg(not(any(target_os = "windows", unix)))]
    {
        let _ = pid;
        false
    }
}

pub fn reconcile_update_transaction_with_liveness(
    mut status: UpdateTransactionStatus,
    current_version: &str,
    now_ms: u64,
    coordinator_alive: bool,
) -> (UpdateTransactionStatus, bool) {
    if status.state != "installing" && status.state != "verifying" {
        return (status, false);
    }
    if compare_semver(current_version, &status.target_version) != Ordering::Less {
        status.state = "completed".to_string();
        status.message = Some(match status.migration_warning.as_deref() {
            Some(warn) if !warn.trim().is_empty() => {
                format!("Updated Orbit Desktop to v{current_version}. Warning: {warn}")
            }
            _ => format!("Updated Orbit Desktop to v{current_version}."),
        });
        status.updated_at_ms = now_ms;
        status.staging_dir = None;
        status.retired_sidecar_path = None;
        status.coordinator_pid = None;
        return (status, true);
    }
    if status.state == "verifying" {
        if !coordinator_alive || now_ms.saturating_sub(status.updated_at_ms) >= VERIFYING_GRACE_MS {
            status.state = "failed".to_string();
            status.message = Some(format!(
                "Update verification failed: installer completed, but Orbit Desktop relaunched as v{} instead of v{}.",
                current_version, status.target_version
            ));
            status.updated_at_ms = now_ms;
            status.staging_dir = None;
            status.retired_sidecar_path = None;
            status.coordinator_pid = None;
            return (status, true);
        }
        return (status, false);
    }
    // `status.state == "installing"`: never mark failed or roll back while the coordinator is still active.
    if coordinator_alive {
        return (status, false);
    }
    if now_ms.saturating_sub(status.updated_at_ms) >= STALE_INSTALLING_TIMEOUT_MS {
        status.state = "failed".to_string();
        status.message = Some(format!(
            "Update to v{} did not complete (still running v{}).",
            status.target_version, current_version
        ));
        status.updated_at_ms = now_ms;
        status.staging_dir = None;
        status.retired_sidecar_path = None;
        status.coordinator_pid = None;
        return (status, true);
    }
    (status, false)
}

#[cfg(test)]
pub fn reconcile_update_transaction(
    status: UpdateTransactionStatus,
    current_version: &str,
    now_ms: u64,
) -> (UpdateTransactionStatus, bool) {
    reconcile_update_transaction_with_liveness(status, current_version, now_ms, false)
}

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RetiredSidecarReconcileError {
    /// Path failed validation (traversal, filename, directory, symlink/reparse, or non-NSIS);
    /// no filesystem mutation is performed and state is preserved untouched.
    InvalidPath(String),
    /// Valid backup could not be restored over `orbit.exe`; retain `retired_sidecar_path` in state.
    RestoreFailed(String),
}

#[cfg(any(target_os = "windows", test))]
impl std::fmt::Display for RetiredSidecarReconcileError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidPath(msg) | Self::RestoreFailed(msg) => f.write_str(msg),
        }
    }
}

/// Applies validated retired-sidecar recovery or cleanup for a Windows NSIS transaction.
/// Returns `Err(InvalidPath(_))` if `prev_retired` fails validation (no FS mutation performed),
/// or `Err(RestoreFailed(_))` if restoring a validated backup on `"failed"` fails.
#[cfg(any(target_os = "windows", test))]
pub fn apply_windows_retired_sidecar_reconciliation(
    inst_dir: &Path,
    package_kind: &str,
    prev_retired: Option<&str>,
    reconciled_state: &str,
) -> Result<(), RetiredSidecarReconcileError> {
    let Some(retired_str) = prev_retired else {
        return Ok(());
    };
    if package_kind != WindowsInstallKind::Nsis.as_str() {
        return Err(RetiredSidecarReconcileError::InvalidPath(format!(
            "refusing retired sidecar operation for non-NSIS package_kind '{package_kind}'"
        )));
    }
    match inspect_retired_sidecar_for_inst_dir(inst_dir, Path::new(retired_str)) {
        RetiredSidecarInspection::Valid(verified) => {
            if reconciled_state == "failed" {
                restore_retired_sidecar(inst_dir, &verified).map_err(|err| {
                    RetiredSidecarReconcileError::RestoreFailed(format!(
                        "Failed to restore retired orbit.exe backup {}: {err}",
                        verified.display()
                    ))
                })?;
            } else if reconciled_state == "completed" && inst_dir.join("orbit.exe").is_file() {
                let _ = std::fs::remove_file(&verified);
            }
            Ok(())
        }
        RetiredSidecarInspection::AlreadyAbsent => Ok(()),
        RetiredSidecarInspection::Invalid(reason) => {
            Err(RetiredSidecarReconcileError::InvalidPath(reason))
        }
    }
}

fn reconcile_update_transaction_at_path_with(
    path: &Path,
    current_version: &str,
    now_ms: u64,
    is_alive: impl FnOnce(u32) -> bool,
) -> Option<UpdateTransactionStatus> {
    let status = load_update_transaction_status(path)?;
    if status.state != "installing" && status.state != "verifying" {
        return Some(status);
    }
    let coordinator_alive = status.coordinator_pid.is_some_and(is_alive);
    let prev_retired = status.retired_sidecar_path.clone();
    let prev_pkg_kind = status.package_kind.clone();
    #[cfg_attr(not(target_os = "windows"), allow(unused_mut))]
    let (mut reconciled, changed) = reconcile_update_transaction_with_liveness(
        status.clone(),
        current_version,
        now_ms,
        coordinator_alive,
    );
    if !changed {
        return Some(reconciled);
    }
    #[cfg(target_os = "windows")]
    if prev_retired.is_some() {
        let Some(app_inst_dir) = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().map(Path::to_path_buf))
        else {
            tracing::warn!(
                "Unable to resolve running app install dir; preserving desktop update state for diagnostics"
            );
            return Some(status);
        };
        match apply_windows_retired_sidecar_reconciliation(
            &app_inst_dir,
            &prev_pkg_kind,
            prev_retired.as_deref(),
            &reconciled.state,
        ) {
            Ok(()) => {}
            Err(RetiredSidecarReconcileError::InvalidPath(reason)) => {
                tracing::warn!(
                    reason = %reason,
                    retired_sidecar_path = ?prev_retired,
                    package_kind = %prev_pkg_kind,
                    "Rejected invalid retired_sidecar_path during update reconciliation; preserving state without mutating filesystem"
                );
                return Some(status);
            }
            Err(RetiredSidecarReconcileError::RestoreFailed(reason)) => {
                tracing::error!(
                    reason = %reason,
                    retired_sidecar_path = ?prev_retired,
                    "Failed to restore retired orbit.exe backup during reconciliation; retaining retired_sidecar_path in persisted failed state"
                );
                reconciled.retired_sidecar_path = prev_retired;
                let base_msg = reconciled.message.unwrap_or_default();
                reconciled.message = Some(if base_msg.is_empty() {
                    reason
                } else {
                    format!("{base_msg} {reason}")
                });
            }
        }
    }
    #[cfg(not(target_os = "windows"))]
    if prev_retired.is_some() {
        let _ = &prev_pkg_kind;
        tracing::warn!(
            retired_sidecar_path = ?prev_retired,
            "Ignoring retired_sidecar_path on non-Windows startup reconciliation; preserving state for diagnostics"
        );
        return Some(status);
    }
    if let Err(err) = save_update_transaction_status(path, &reconciled) {
        tracing::warn!(error = %err, "Failed to save reconciled desktop update status");
    }
    Some(reconciled)
}

/// Reconciles any in-flight `desktop-update-state.json` on Desktop startup or status read.
pub fn reconcile_update_transaction_on_startup() -> Option<UpdateTransactionStatus> {
    let path = default_update_state_path()?;
    reconcile_update_transaction_at_path_with(
        &path,
        CURRENT_APP_VERSION,
        now_epoch_ms(),
        is_coordinator_process_alive,
    )
}

/// Spawns a lightweight bounded background reconciler when startup reconciliation leaves an
/// active transaction in `"installing"` or `"verifying"` (polling every 5s up to deadline + 30s)
/// so update state never remains stuck pending once the coordinator exits or deadline expires.
pub fn spawn_update_transaction_reconciler_if_pending(initial: Option<&UpdateTransactionStatus>) {
    let Some(status) = initial else {
        return;
    };
    if status.state != "installing" && status.state != "verifying" {
        return;
    }
    let watch_window_ms = if status.state == "verifying" {
        VERIFYING_GRACE_MS
    } else {
        STALE_INSTALLING_TIMEOUT_MS
    };
    let deadline_ms = status
        .updated_at_ms
        .saturating_add(watch_window_ms)
        .saturating_add(30_000);

    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(5)).await;
            let current = tokio::task::spawn_blocking(reconcile_update_transaction_on_startup)
                .await
                .ok()
                .flatten();
            let still_pending = current
                .as_ref()
                .is_some_and(|s| s.state == "installing" || s.state == "verifying");
            if !still_pending {
                break;
            }
            if now_epoch_ms() >= deadline_ms {
                let _ = tokio::task::spawn_blocking(reconcile_update_transaction_on_startup).await;
                break;
            }
        }
    });
}

pub fn get_last_update_status_impl() -> Result<Option<UpdateTransactionStatus>, String> {
    let Some(path) = default_update_state_path() else {
        return Ok(None);
    };
    let Some(status) = load_update_transaction_status(&path) else {
        return Ok(None);
    };
    if status.state == "installing" || status.state == "verifying" {
        return Ok(reconcile_update_transaction_at_path_with(
            &path,
            CURRENT_APP_VERSION,
            now_epoch_ms(),
            is_coordinator_process_alive,
        ));
    }
    Ok(Some(status))
}

/// Returns `true` only for exact `orbit-update-<24 lowercase hex chars>` directory names
/// generated by `create_private_update_staging_dir`.
pub fn is_valid_update_staging_dir_name(name: &str) -> bool {
    let Some(hex) = name.strip_prefix("orbit-update-") else {
        return false;
    };
    hex.len() == 24 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn is_reparse_point(_meta: &std::fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        (_meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0
    }
    #[cfg(not(windows))]
    {
        false
    }
}

fn paths_match_for_staging(a: &Path, b: &Path) -> bool {
    if let (Ok(ca), Ok(cb)) = (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        return ca == cb;
    }
    normalize_win_path_prefix(&a.to_string_lossy())
        == normalize_win_path_prefix(&b.to_string_lossy())
}

/// Sweep stale Orbit-owned `orbit-update-<24hex>` staging directories older than `max_age`
/// inside `base_dir`, requiring an `.orbit-update-staging` regular-file marker, rejecting
/// symlinks / reparse points, and skipping any active transaction staging directory.
pub fn sweep_stale_update_staging_dirs_with_active(
    base_dir: &Path,
    max_age: Duration,
    active_staging_dir: Option<&Path>,
) -> usize {
    let Ok(entries) = std::fs::read_dir(base_dir) else {
        return 0;
    };
    let now = std::time::SystemTime::now();
    let mut removed = 0usize;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if !is_valid_update_staging_dir_name(&name_str) {
            continue;
        }
        let path = entry.path();
        if active_staging_dir.is_some_and(|active| paths_match_for_staging(&path, active)) {
            continue;
        }
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() || is_reparse_point(&meta) {
            continue;
        }
        let marker = path.join(UPDATE_STAGING_MARKER_FILENAME);
        let Ok(marker_meta) = std::fs::symlink_metadata(&marker) else {
            continue;
        };
        if marker_meta.file_type().is_symlink()
            || !marker_meta.file_type().is_file()
            || is_reparse_point(&marker_meta)
        {
            continue;
        }
        let is_stale = meta
            .modified()
            .ok()
            .and_then(|modified| now.duration_since(modified).ok())
            .is_some_and(|age| age >= max_age);
        if is_stale && std::fs::remove_dir_all(&path).is_ok() {
            removed += 1;
        }
    }
    removed
}

/// Sweep stale `%TEMP%\orbit-update-*` staging directories older than 1 hour on startup (`W-P2-03`).
pub fn sweep_stale_update_staging_dirs() {
    let base = std::env::temp_dir();
    let active_staging = default_update_state_path()
        .and_then(|p| load_update_transaction_status(&p))
        .filter(|s| s.state == "installing" || s.state == "verifying")
        .and_then(|s| s.staging_dir)
        .map(PathBuf::from);
    let removed = sweep_stale_update_staging_dirs_with_active(
        &base,
        STALE_UPDATE_STAGING_MAX_AGE,
        active_staging.as_deref(),
    );
    if removed > 0 {
        tracing::info!(
            removed,
            "Cleaned stale Orbit Desktop update staging directories"
        );
    }
}

fn normalize_win_path_prefix(raw: &str) -> String {
    raw.trim()
        .trim_matches('"')
        .replace('/', "\\")
        .trim_end_matches('\\')
        .to_ascii_lowercase()
}

pub fn classify_windows_install_kind(
    exe_path: Option<&Path>,
    local_app_data: Option<&str>,
    program_files: Option<&str>,
    program_files_x86: Option<&str>,
    has_msi_uninstall_entry: bool,
) -> WindowsInstallKind {
    let exe_norm = exe_path.map(|p| normalize_win_path_prefix(&p.to_string_lossy()));
    if let Some(ref exe) = exe_norm {
        for pf_opt in [program_files, program_files_x86] {
            if let Some(pf) = pf_opt
                && !pf.trim().is_empty()
            {
                let pf_norm = normalize_win_path_prefix(pf);
                if exe == &pf_norm || exe.starts_with(&format!("{pf_norm}\\")) {
                    return WindowsInstallKind::Msi;
                }
            }
        }
        if let Some(lad) = local_app_data
            && !lad.trim().is_empty()
        {
            let lad_norm = normalize_win_path_prefix(lad);
            if exe == &lad_norm || exe.starts_with(&format!("{lad_norm}\\")) {
                return WindowsInstallKind::Nsis;
            }
        }
    }
    if has_msi_uninstall_entry {
        WindowsInstallKind::Msi
    } else {
        WindowsInstallKind::Nsis
    }
}

#[cfg(target_os = "windows")]
fn has_orbit_msi_uninstall_registry_entry() -> bool {
    use winreg::RegKey;
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};

    let roots = [
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_CURRENT_USER,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
    ];
    for (hive, subkey_path) in roots {
        let root = RegKey::predef(hive);
        let Ok(uninstall) = root.open_subkey(subkey_path) else {
            continue;
        };
        for name in uninstall.enum_keys().flatten() {
            let Ok(entry) = uninstall.open_subkey(&name) else {
                continue;
            };
            let display_name = entry
                .get_value::<String, _>("DisplayName")
                .unwrap_or_default();
            if !display_name.eq_ignore_ascii_case("Orbit") {
                continue;
            }
            let is_msi = entry.get_value::<u32, _>("WindowsInstaller").unwrap_or(0) == 1;
            if is_msi {
                return true;
            }
        }
    }
    false
}

pub fn detect_windows_install_kind() -> WindowsInstallKind {
    let exe = std::env::current_exe().ok();
    let local_app_data = std::env::var("LOCALAPPDATA").ok();
    let program_files = std::env::var("ProgramFiles").ok();
    let program_files_x86 = std::env::var("ProgramFiles(x86)").ok();
    #[cfg(target_os = "windows")]
    let has_msi = has_orbit_msi_uninstall_registry_entry();
    #[cfg(not(target_os = "windows"))]
    let has_msi = false;
    classify_windows_install_kind(
        exe.as_deref(),
        local_app_data.as_deref(),
        program_files.as_deref(),
        program_files_x86.as_deref(),
        has_msi,
    )
}

pub fn windows_installer_asset_name(arch: &str, kind: WindowsInstallKind) -> &'static str {
    match (arch, kind) {
        ("aarch64", WindowsInstallKind::Nsis) => "Orbit-Windows-arm64-setup.exe",
        ("aarch64", WindowsInstallKind::Msi) => "Orbit-Windows-arm64.msi",
        (_, WindowsInstallKind::Nsis) => "Orbit-Windows-x64-setup.exe",
        (_, WindowsInstallKind::Msi) => "Orbit-Windows-x64.msi",
    }
}

pub async fn perform_one_click_update(
    app: &AppHandle,
    target_tag: Option<String>,
    on_progress: Channel<AppUpdateProgress>,
) -> Result<(), String> {
    let raw_tag = match target_tag
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(raw) => raw.to_string(),
        None => resolve_latest_tag_via_web_redirect().await?,
    };
    let tag_name = validate_upgrade_target_tag(&raw_tag, CURRENT_APP_VERSION)?;

    if cfg!(target_os = "macos") {
        return update_macos_dmg_and_relaunch(app, &tag_name, &on_progress).await;
    }
    if cfg!(target_os = "linux") {
        return update_linux_deb_and_relaunch(app, &tag_name, &on_progress).await;
    }
    if cfg!(target_os = "windows") {
        return update_windows_installer_and_relaunch(app, &tag_name, &on_progress).await;
    }
    let repo = orbit_protocol::configured_github_repo();
    Err(format!(
        "Automatic updates are not supported on this platform. Download from https://github.com/{repo}/releases/tag/{tag_name}"
    ))
}

fn emit_progress(
    ch: &Channel<AppUpdateProgress>,
    progress: f64,
    status: impl Into<String>,
    done: bool,
) {
    let _ = ch.send(AppUpdateProgress {
        progress: progress.clamp(0.0, 1.0),
        status: status.into(),
        done,
    });
}

async fn fetch_expected_release_sha256(
    client: &reqwest::Client,
    sums_url: &str,
    asset_name: &str,
) -> Result<String, String> {
    let resp = client
        .get(sums_url)
        .send()
        .await
        .map_err(|e| format!("Failed to fetch SHA-256 checksum manifest ({sums_url}): {e}"))?;
    if !resp.status().is_success() {
        return Err(format!(
            "Failed to fetch SHA-256 checksum manifest ({sums_url}, HTTP {}); refusing unverified update",
            resp.status()
        ));
    }
    let sums_text = resp
        .text()
        .await
        .map_err(|e| format!("Failed to read SHA-256 checksum manifest: {e}"))?;
    orbit_crypto::find_expected_sha256(&sums_text, asset_name).map_err(|e| {
        format!("SHA-256 checksum manifest does not contain a valid entry for {asset_name}: {e}")
    })
}

async fn download_and_verify_release_file<F>(
    client: &reqwest::Client,
    asset_url: &str,
    sums_url: &str,
    asset_name: &str,
    dest_path: &Path,
    mut on_chunk_progress: F,
) -> Result<String, String>
where
    F: FnMut(u64, u64),
{
    let expected_sha256 = fetch_expected_release_sha256(client, sums_url, asset_name).await?;

    let resp = client
        .get(asset_url)
        .send()
        .await
        .map_err(|e| format!("Download request failed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!(
            "Failed to download installer (HTTP {})",
            resp.status()
        ));
    }

    let total_bytes = resp.content_length().unwrap_or(0);
    let mut received_bytes: u64 = 0;
    let mut file = tokio::fs::File::create(dest_path).await.map_err(|e| {
        format!(
            "Failed to create temporary installer {}: {e}",
            dest_path.display()
        )
    })?;

    let mut hasher = orbit_crypto::Sha256Hasher::new();
    let mut stream = resp.bytes_stream();
    let mut stream_err: Option<String> = None;

    while let Some(chunk_res) = stream.next().await {
        let chunk = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                stream_err = Some(format!("Download stream interrupted: {e}"));
                break;
            }
        };
        hasher.update(&chunk);
        if let Err(e) = file.write_all(&chunk).await {
            stream_err = Some(format!("Failed to write installer: {e}"));
            break;
        }
        received_bytes += chunk.len() as u64;
        on_chunk_progress(received_bytes, total_bytes);
    }

    if let Some(err) = stream_err {
        let _ = tokio::fs::remove_file(dest_path).await;
        return Err(err);
    }

    if let Err(e) = file.flush().await {
        let _ = tokio::fs::remove_file(dest_path).await;
        return Err(format!("Failed to flush temporary installer: {e}"));
    }
    drop(file);

    let actual_sha256 = hasher.finalize_hex();
    if let Err(e) = orbit_crypto::verify_sha256_hex(asset_name, &expected_sha256, &actual_sha256) {
        let _ = tokio::fs::remove_file(dest_path).await;
        return Err(format!(
            "Installer SHA-256 integrity verification failed; update aborted: {e}"
        ));
    }

    Ok(actual_sha256)
}

async fn download_with_progress(
    tag_name: &str,
    asset_name: &str,
    dest_path: &Path,
    on_progress: &Channel<AppUpdateProgress>,
) -> Result<(), String> {
    let (asset_url, sums_url) = fixed_release_download_urls(tag_name, asset_name);

    emit_progress(
        on_progress,
        0.03,
        format!("Fetching SHA-256 checksum manifest for {tag_name}…"),
        false,
    );

    let client = build_github_release_download_client(Duration::from_secs(15), None)?;

    let mut last_emit_bytes: u64 = 0;
    download_and_verify_release_file(
        &client,
        &asset_url,
        &sums_url,
        asset_name,
        dest_path,
        |received_bytes, total_bytes| {
            if received_bytes.saturating_sub(last_emit_bytes) >= 128 * 1024
                || (total_bytes > 0 && received_bytes == total_bytes)
            {
                last_emit_bytes = received_bytes;
                let mb_done = received_bytes as f64 / (1024.0 * 1024.0);
                if total_bytes > 0 {
                    let ratio = (received_bytes as f64 / total_bytes as f64).clamp(0.0, 1.0);
                    let mb_total = total_bytes as f64 / (1024.0 * 1024.0);
                    emit_progress(
                        on_progress,
                        0.05 + ratio * 0.80,
                        format!("Downloading {tag_name} ({mb_done:.1} / {mb_total:.1} MB)…"),
                        false,
                    );
                } else {
                    emit_progress(
                        on_progress,
                        0.50,
                        format!("Downloading {tag_name} ({mb_done:.1} MB)…"),
                        false,
                    );
                }
            }
        },
    )
    .await?;

    emit_progress(
        on_progress,
        0.87,
        format!("Verified SHA-256 checksum for {tag_name}…"),
        false,
    );
    Ok(())
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

fn resolve_target_macos_app_bundle() -> PathBuf {
    if let Ok(exe) = std::env::current_exe() {
        let exe_str = exe.to_string_lossy();
        if let Some(idx) = exe_str.find(".app/") {
            let candidate = &exe_str[..idx + 4];
            if !candidate.starts_with("/Volumes/") {
                return PathBuf::from(candidate);
            }
        }
    }
    PathBuf::from("/Applications/Orbit.app")
}

fn spawn_detached_shell(script: &str) -> Result<u32, String> {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", script])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0);

        cmd.spawn()
            .map(|child| child.id())
            .map_err(|e| format!("Failed to launch background updater: {e}"))
    }
    #[cfg(not(unix))]
    {
        let _ = script;
        Err("POSIX shell updater is not used on this platform".to_string())
    }
}

fn ps_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

/// Encodes a PowerShell script as UTF-8 with BOM (`EF BB BF`) so Windows PowerShell 5.1
/// decodes non-ASCII / Unicode paths cleanly instead of using the legacy system code page.
pub fn encode_utf8_with_bom(text: &str) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(3 + text.len());
    bytes.extend_from_slice(&[0xEF, 0xBB, 0xBF]);
    bytes.extend_from_slice(text.as_bytes());
    bytes
}

/// Proactively retires `$INSTDIR\orbit.exe` aside to `retired_path` before running the
/// Windows installer so mapped running daemon/shim images never block file writes (`W-P0-01`).
pub fn retire_bundled_sidecar_to(inst_dir: &Path, retired_path: &Path) -> Option<PathBuf> {
    let sidecar = inst_dir.join("orbit.exe");
    if !sidecar.is_file() {
        return None;
    }
    match std::fs::rename(&sidecar, retired_path) {
        Ok(()) => Some(retired_path.to_path_buf()),
        Err(err) => {
            tracing::warn!(
                path = %sidecar.display(),
                target = %retired_path.display(),
                error = %err,
                "Could not pre-retire bundled orbit.exe before Windows update; coordinator/NSIS hook will retry"
            );
            None
        }
    }
}

/// Proactively retires `$INSTDIR\orbit.exe` aside (`orbit.exe.txbackup.<24hex>`) before running
/// the Windows NSIS installer so mapped running daemon/shim images never block file writes (`W-P0-01`).
#[cfg(test)]
pub fn retire_bundled_sidecar_before_update(inst_dir: &Path) -> Option<PathBuf> {
    let retired = inst_dir.join(generate_tx_backup_filename());
    retire_bundled_sidecar_to(inst_dir, &retired)
}

/// Restores a previously retired sidecar backup back to `$INSTDIR\orbit.exe` if the
/// installation failed, was cancelled, or failed to spawn its coordinator.
/// Always moves aside any partial/corrupt replacement before restoring, propagates errors,
/// and refuses any backup path that fails `inspect_retired_sidecar_for_inst_dir`.
pub fn restore_retired_sidecar(inst_dir: &Path, retired_path: &Path) -> std::io::Result<()> {
    let verified = match inspect_retired_sidecar_for_inst_dir(inst_dir, retired_path) {
        RetiredSidecarInspection::Valid(path) => path,
        RetiredSidecarInspection::AlreadyAbsent => return Ok(()),
        RetiredSidecarInspection::Invalid(reason) => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                reason,
            ));
        }
    };
    let sidecar = inst_dir.join("orbit.exe");
    if sidecar.exists() || sidecar.symlink_metadata().is_ok() {
        let partial_aside =
            inst_dir.join(format!("orbit.exe.partial.{}", next_unique_temp_suffix()));
        if std::fs::rename(&sidecar, &partial_aside).is_err() {
            std::fs::remove_file(&sidecar)?;
        }
    }
    std::fs::rename(&verified, &sidecar)
}

struct WindowsCoordinatorParams<'a> {
    parent_pid: u32,
    installer_path: &'a Path,
    install_kind: WindowsInstallKind,
    inst_dir: &'a Path,
    launch_exe: &'a Path,
    orbit_home: &'a Path,
    staging_dir: &'a Path,
    state_file: &'a Path,
    retired_sidecar: Option<&'a Path>,
    from_version: &'a str,
    target_version: &'a str,
}

fn build_windows_update_coordinator_script(p: &WindowsCoordinatorParams<'_>) -> String {
    let ps_installer = ps_single_quote(&p.installer_path.to_string_lossy());
    let ps_inst_dir = ps_single_quote(&p.inst_dir.to_string_lossy());
    let ps_launch_exe = ps_single_quote(&p.launch_exe.to_string_lossy());
    let ps_orbit_home = ps_single_quote(&p.orbit_home.to_string_lossy());
    let ps_staging = ps_single_quote(&p.staging_dir.to_string_lossy());
    let ps_state_file = ps_single_quote(&p.state_file.to_string_lossy());
    let is_msi = matches!(p.install_kind, WindowsInstallKind::Msi);
    let retired_sidecar_owned = if is_msi {
        String::new()
    } else {
        p.retired_sidecar
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or_default()
    };
    let ps_retired_sidecar = ps_single_quote(&retired_sidecar_owned);
    let ps_from = ps_single_quote(p.from_version);
    let ps_target = ps_single_quote(p.target_version);
    let ps_kind = ps_single_quote(p.install_kind.as_str());

    let install_invocation = if is_msi {
        r#"$proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList ('/i "' + $InstallerPath + '" /passive /norestart') -PassThru"#
    } else {
        r#"$proc = Start-Process -FilePath $InstallerPath -ArgumentList @('/S') -PassThru"#
    };

    // Per-machine MSI installs live in Program Files where unelevated Rename-Item fails
    // before msiexec.exe can trigger UAC; let elevated Windows Installer own replacement/rollback.
    // Per-user NSIS installs proactively retire orbit.exe to a protected `orbit.exe.txbackup.<24hex>` path.
    let pre_install_retire_block = if is_msi {
        r#"# 2. MSI installation: skip unelevated sidecar retirement in Program Files; elevated msiexec.exe owns replacement and rollback."#
    } else {
        r#"# 2. NSIS installation: if $InstDir\orbit.exe was not already pre-retired, rename it aside to a protected txbackup filename.
$sidecar = Join-Path $InstDir 'orbit.exe'
if (Test-Path -LiteralPath $sidecar) {
  try {
    $txHex = [Guid]::NewGuid().ToString('N').Substring(0, 24).ToLowerInvariant()
    $retiredName = "orbit.exe.txbackup.$txHex"
    Rename-Item -Force -LiteralPath $sidecar -NewName $retiredName
    $script:RetiredSidecar = Join-Path $InstDir $retiredName
    Write-UpdateState 'installing' ("Installing Orbit Desktop v$TargetVer ($PkgKind)...")
  } catch {
    Write-UpdateState 'failed' ("Failed to retire bundled orbit.exe before installation: " + $_.Exception.Message)
    $null = Relaunch-OrbitDesktop
    Cleanup-StagingDir
    exit 1
  }
}"#
    };

    format!(
        r#"$ErrorActionPreference = 'Stop'
$ParentPid = {parent_pid}
$InstallerPath = {ps_installer}
$InstDir = {ps_inst_dir}
$LaunchExe = {ps_launch_exe}
$OrbitHome = {ps_orbit_home}
$StagingDir = {ps_staging}
$StateFile = {ps_state_file}
$script:RetiredSidecar = {ps_retired_sidecar}
$script:KeepRetiredSidecarOnFailure = $false
$script:MigrationWarning = ''
$FromVer = {ps_from}
$TargetVer = {ps_target}
$PkgKind = {ps_kind}
$InstallerTimeoutSec = {installer_timeout_secs}

function Normalize-OrbitPath([string]$RawPath) {{
  if ([string]::IsNullOrWhiteSpace($RawPath)) {{ return '' }}
  $p = $RawPath.Trim().Trim('"').Trim("'")
  if ($p.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {{
    $p = '\\' + $p.Substring(8)
  }} elseif ($p.StartsWith('\\?\')) {{
    $p = $p.Substring(4)
  }}
  $p = $p.Replace('/', '\').TrimEnd('\')
  if ($p.Length -eq 2 -and $p[1] -eq ':') {{ $p = $p + '\' }}
  return $p.ToLowerInvariant()
}}

function Get-OrbitHomeHash([string]$NormalizedHome) {{
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {{
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($NormalizedHome)
    $hash = $sha.ComputeHash($bytes)
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 8; $i++) {{
      [void]$sb.Append($hash[$i].ToString('x2'))
    }}
    return $sb.ToString()
  }} finally {{
    $sha.Dispose()
  }}
}}

$NormalizedOrbitHome = Normalize-OrbitPath $OrbitHome
$OrbitHomeHash = Get-OrbitHomeHash $NormalizedOrbitHome
$DefaultOrbitHomeNorm = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {{
  Normalize-OrbitPath (Join-Path $env:USERPROFILE '.orbit')
}} else {{ '' }}
$CurrentUserSid = try {{ [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }} catch {{ '' }}

function Test-SupervisorTextMatchesHome([string]$ConfigText, [string]$TaskName) {{
  $decoded = if ($null -eq $ConfigText) {{ '' }} else {{
    $ConfigText.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')
  }}
  $homeMatch = [regex]::Match($decoded, '(?i)--home(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|([^\s<]+))')
  if ($homeMatch.Success) {{
    $rawHome = if ($homeMatch.Groups[1].Success) {{ $homeMatch.Groups[1].Value }} elseif ($homeMatch.Groups[2].Success) {{ $homeMatch.Groups[2].Value }} else {{ $homeMatch.Groups[3].Value }}
    return (Normalize-OrbitPath $rawHome) -eq $NormalizedOrbitHome
  }}
  if (-not [string]::IsNullOrWhiteSpace($TaskName) -and $TaskName -match '(?i)^Orbit-Daemon-.+-([0-9a-f]{{16}})$') {{
    return $Matches[1].ToLowerInvariant() -eq $OrbitHomeHash
  }}
  return (-not [string]::IsNullOrWhiteSpace($DefaultOrbitHomeNorm)) -and ($NormalizedOrbitHome -eq $DefaultOrbitHomeNorm)
}}

function Split-OrbitWindowsCommandLine([string]$CommandLine) {{
  $tokens = New-Object System.Collections.Generic.List[string]
  if ([string]::IsNullOrWhiteSpace($CommandLine)) {{ return @() }}
  $len = $CommandLine.Length
  $i = 0
  while ($i -lt $len) {{
    while ($i -lt $len -and [char]::IsWhiteSpace($CommandLine[$i])) {{ $i++ }}
    if ($i -ge $len) {{ break }}
    $sb = New-Object System.Text.StringBuilder
    $inQuotes = $false
    while ($i -lt $len) {{
      $c = $CommandLine[$i]
      if (-not $inQuotes -and [char]::IsWhiteSpace($c)) {{ break }}
      if ($c -eq '\') {{
        $slashes = 0
        while ($i -lt $len -and $CommandLine[$i] -eq '\') {{
          $slashes++
          $i++
        }}
        if ($i -lt $len -and $CommandLine[$i] -eq '"') {{
          $half = [int][Math]::Floor($slashes / 2)
          if ($half -gt 0) {{ [void]$sb.Append([char]'\', $half) }}
          if (($slashes % 2) -eq 1) {{
            [void]$sb.Append('"')
          }} else {{
            $inQuotes = -not $inQuotes
          }}
          $i++
        }} else {{
          [void]$sb.Append([char]'\', $slashes)
        }}
      }} elseif ($c -eq '"') {{
        $inQuotes = -not $inQuotes
        $i++
      }} else {{
        [void]$sb.Append($c)
        $i++
      }}
    }}
    $tokens.Add($sb.ToString())
  }}
  return @($tokens.ToArray())
}}

function Get-OrbitTokenBasenameLower([string]$Token) {{
  if ([string]::IsNullOrWhiteSpace($Token)) {{ return '' }}
  $trimmed = $Token.Trim().Trim('"')
  $idx = $trimmed.LastIndexOfAny([char[]]@('\', '/'))
  if ($idx -ge 0) {{ return $trimmed.Substring($idx + 1).ToLowerInvariant() }}
  return $trimmed.ToLowerInvariant()
}}

function Test-OrbitDaemonExecutionCommand([string]$CommandLine) {{
  $tokens = @(Split-OrbitWindowsCommandLine $CommandLine)
  if ($tokens.Count -eq 0) {{ return $false }}
  $i = 0
  $firstBase = Get-OrbitTokenBasenameLower $tokens[0]
  if ($firstBase -eq 'conhost.exe' -or $firstBase -eq 'conhost') {{
    $i++
    if ($i -ge $tokens.Count -or -not $tokens[$i].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) {{ return $false }}
    $i++
    if ($i -ge $tokens.Count) {{ return $false }}
    $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
    if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') {{ return $false }}
    $i++
  }} elseif ($firstBase -eq 'orbit.exe' -or $firstBase -eq 'orbit') {{
    $i++
    if ($i -lt $tokens.Count -and $tokens[$i].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) {{
      $i++
      if ($i -ge $tokens.Count) {{ return $false }}
      $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
      if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') {{ return $false }}
      $i++
    }}
  }} elseif ($tokens[0].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) {{
    $i++
    if ($i -ge $tokens.Count) {{ return $false }}
    $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
    if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') {{ return $false }}
    $i++
  }}

  $daemon = $false
  $service = $false
  while ($i -lt $tokens.Count) {{
    $flag = $tokens[$i]
    $i++
    if ($flag -ceq '--home' -or $flag -ceq '--server') {{
      if ($i -ge $tokens.Count) {{ return $false }}
      $i++
    }} elseif ($flag -ceq '--json' -or $flag -ceq '--via-relay') {{
      continue
    }} elseif ($flag.StartsWith('--home=') -or $flag.StartsWith('--server=')) {{
      continue
    }} elseif ($flag -ceq 'service-run' -and -not $service -and -not $daemon) {{
      $service = $true
    }} elseif ($flag -ceq 'daemon' -and -not $daemon) {{
      $daemon = $true
    }} elseif ($daemon -and -not $service -and ($flag -ceq '--listen' -or $flag -ceq '--serve-web' -or $flag -ceq '--relay')) {{
      if ($i -ge $tokens.Count) {{ return $false }}
      $i++
    }} elseif ($daemon -and -not $service -and ($flag.StartsWith('--listen=') -or $flag.StartsWith('--serve-web=') -or $flag.StartsWith('--relay='))) {{
      continue
    }} else {{
      return $false
    }}
  }}
  return $daemon
}}

function Test-SupervisorTextMatchesDaemonRole([string]$ConfigText) {{
  if ([string]::IsNullOrWhiteSpace($ConfigText)) {{ return $false }}
  $cmdMatch = [regex]::Match($ConfigText, '(?is)<Command>\s*([^<]*?)\s*</Command>')
  $argsMatch = [regex]::Match($ConfigText, '(?is)<Arguments>\s*([^<]*?)\s*</Arguments>')
  if ($cmdMatch.Success -or $argsMatch.Success) {{
    $cmdText = if ($cmdMatch.Success) {{ $cmdMatch.Groups[1].Value.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&').Replace('&lt;', '<').Replace('&gt;', '>').Trim() }} else {{ '' }}
    $argsText = if ($argsMatch.Success) {{ $argsMatch.Groups[1].Value.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&').Replace('&lt;', '<').Replace('&gt;', '>').Trim() }} else {{ '' }}
    if (-not [string]::IsNullOrWhiteSpace($cmdText)) {{
      $cmdBase = Get-OrbitTokenBasenameLower $cmdText
      if ($cmdBase -eq 'conhost.exe' -or $cmdBase -eq 'conhost') {{
        return Test-OrbitDaemonExecutionCommand $argsText
      }}
      $cleanCmd = $cmdText.Trim('"')
      $combined = '"' + $cleanCmd + '"'
      if (-not [string]::IsNullOrWhiteSpace($argsText)) {{ $combined = $combined + ' ' + $argsText }}
      return Test-OrbitDaemonExecutionCommand $combined
    }}
    return Test-OrbitDaemonExecutionCommand $argsText
  }}
  $binMatch = [regex]::Match($ConfigText, '(?im)^\s*BINARY_PATH_NAME\s*:\s*(.+)$')
  if ($binMatch.Success) {{
    return Test-OrbitDaemonExecutionCommand $binMatch.Groups[1].Value.Trim()
  }}
  $decoded = $ConfigText.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&').Replace('&lt;', '<').Replace('&gt;', '>')
  return Test-OrbitDaemonExecutionCommand $decoded
}}

function Test-TaskXmlMatchesCurrentSid([string]$XmlText, [string]$TaskName) {{
  if ([string]::IsNullOrWhiteSpace($CurrentUserSid)) {{ return $false }}
  $principalBlock = [regex]::Match($XmlText, '(?is)<Principals\b[^>]*>.*?</Principals>')
  if (-not $principalBlock.Success) {{ return $false }}
  $userMatch = [regex]::Match($principalBlock.Value, '(?is)<UserId>\s*([^<]+?)\s*</UserId>')
  if (-not $userMatch.Success) {{ return $false }}
  if (-not $userMatch.Groups[1].Value.Trim().Equals($CurrentUserSid, [StringComparison]::OrdinalIgnoreCase)) {{
    return $false
  }}
  if ($TaskName -match '(?i)^Orbit-Daemon-(S-[0-9-]+)-[0-9a-f]{{16}}$') {{
    if (-not $Matches[1].Equals($CurrentUserSid, [StringComparison]::OrdinalIgnoreCase)) {{
      return $false
    }}
  }}
  return $true
}}

function Test-ScmMatchesCurrentSid([string]$ServiceName) {{
  if ([string]::IsNullOrWhiteSpace($CurrentUserSid)) {{ return $false }}
  try {{
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $props = Get-ItemProperty -LiteralPath $regPath -ErrorAction SilentlyContinue
    if ($null -ne $props -and $props.PSObject.Properties['OrbitOwnerSid']) {{
      $ownerSid = [string]$props.OrbitOwnerSid
      if (-not [string]::IsNullOrWhiteSpace($ownerSid)) {{
        return $ownerSid.Trim().Equals($CurrentUserSid, [StringComparison]::OrdinalIgnoreCase)
      }}
    }}
  }} catch {{}}
  return $false
}}

function Write-UpdateState([string]$State, [string]$Message) {{
  try {{
    $parent = Split-Path -Parent $StateFile
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {{
      New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }}
    $obj = [ordered]@{{
      state = $State
      from_version = $FromVer
      target_version = $TargetVer
      package_kind = $PkgKind
      message = $Message
      updated_at_ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }}
    if (-not [string]::IsNullOrWhiteSpace($script:MigrationWarning)) {{
      $obj['migration_warning'] = $script:MigrationWarning
    }}
    if ($State -eq 'installing' -or $State -eq 'verifying') {{
      $obj['staging_dir'] = $StagingDir
      $obj['coordinator_pid'] = $PID
      if (-not [string]::IsNullOrWhiteSpace($script:RetiredSidecar)) {{
        $obj['retired_sidecar_path'] = $script:RetiredSidecar
      }}
    }} elseif ($State -eq 'failed' -and $script:KeepRetiredSidecarOnFailure -and -not [string]::IsNullOrWhiteSpace($script:RetiredSidecar)) {{
      $obj['retired_sidecar_path'] = $script:RetiredSidecar
    }}
    $json = $obj | ConvertTo-Json -Compress
    $tmp = "$StateFile.tmp.$PID"
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    Move-Item -Force -LiteralPath $tmp -Destination $StateFile
  }} catch {{
    Write-Warning ("Failed to persist update state: " + $_.Exception.Message)
  }}
}}

function Test-InstalledSidecarValid([string]$SidecarPath, [string]$ExpectedVer) {{
  if (-not (Test-Path -LiteralPath $SidecarPath)) {{
    return [pscustomobject]@{{ Valid = $false; Reason = "bundled orbit.exe missing at $SidecarPath" }}
  }}
  try {{
    $item = Get-Item -LiteralPath $SidecarPath -ErrorAction Stop
    if ($item.Length -le 0) {{
      return [pscustomobject]@{{ Valid = $false; Reason = "bundled orbit.exe is empty (0 bytes)" }}
    }}
    $prevEap = $ErrorActionPreference
    try {{
      $ErrorActionPreference = 'Continue'
      $verOut = (& $SidecarPath --version 2>&1 | ForEach-Object {{ "$_" }}) -join "`n"
      $verCode = $LASTEXITCODE
    }} finally {{
      $ErrorActionPreference = $prevEap
    }}
    if ($verCode -ne 0) {{
      return [pscustomobject]@{{ Valid = $false; Reason = "bundled orbit.exe --version exited with code $verCode" }}
    }}
    if (-not ($verOut.Trim() -match ('(?i)^orbit\s+' + [regex]::Escape($ExpectedVer) + '$'))) {{
      return [pscustomobject]@{{ Valid = $false; Reason = ("bundled orbit.exe reported '" + $verOut.Trim() + "' instead of expected v$ExpectedVer") }}
    }}
    return [pscustomobject]@{{ Valid = $true; Reason = '' }}
  }} catch {{
    return [pscustomobject]@{{ Valid = $false; Reason = ("failed to validate bundled orbit.exe: " + $_.Exception.Message) }}
  }}
}}

function Restore-RetiredSidecar {{
  $sidecar = Join-Path $InstDir 'orbit.exe'
  if ([string]::IsNullOrWhiteSpace($script:RetiredSidecar) -or -not (Test-Path -LiteralPath $script:RetiredSidecar)) {{
    return [pscustomobject]@{{ Restored = $true; Error = '' }}
  }}
  try {{
    if (Test-Path -LiteralPath $sidecar) {{
      $partialName = "orbit.exe.partial.$PID." + [Guid]::NewGuid().ToString('N').Substring(0, 8)
      try {{
        Rename-Item -Force -LiteralPath $sidecar -NewName $partialName
      }} catch {{
        Remove-Item -Force -LiteralPath $sidecar
      }}
    }}
    Move-Item -Force -LiteralPath $script:RetiredSidecar -Destination $sidecar
    $script:RetiredSidecar = ''
    $script:KeepRetiredSidecarOnFailure = $false
    return [pscustomobject]@{{ Restored = $true; Error = '' }}
  }} catch {{
    $errMsg = "Failed to restore retired orbit.exe from $($script:RetiredSidecar): " + $_.Exception.Message
    $script:KeepRetiredSidecarOnFailure = $true
    Write-Warning $errMsg
    return [pscustomobject]@{{ Restored = $false; Error = $errMsg }}
  }}
}}

function Get-MatchingDesktopProcesses {{
  $expectedLaunchNorm = Normalize-OrbitPath $LaunchExe
  return @(Get-CimInstance Win32_Process -Filter "Name = 'orbit-desktop.exe'" -ErrorAction SilentlyContinue | Where-Object {{
    ([int]$_.ProcessId -ne $ParentPid) -and
    (-not [string]::IsNullOrWhiteSpace([string]$_.ExecutablePath)) -and
    ((Normalize-OrbitPath ([string]$_.ExecutablePath)) -eq $expectedLaunchNorm)
  }})
}}

function Invoke-WithOriginalPsModulePath {{
  param([scriptblock]$Action)
  $savedCoord = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
  $savedPresent = [Environment]::GetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH_PRESENT', 'Process')
  $savedOrig = [Environment]::GetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH', 'Process')
  $hasMarker = ($savedPresent -eq '1') -or ($savedPresent -eq '0')
  if ($hasMarker) {{
    [Environment]::SetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH_PRESENT', $null, 'Process')
    [Environment]::SetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH', $null, 'Process')
    if ($savedPresent -eq '1') {{
      [Environment]::SetEnvironmentVariable('PSModulePath', $savedOrig, 'Process')
    }} else {{
      [Environment]::SetEnvironmentVariable('PSModulePath', $null, 'Process')
    }}
  }}
  try {{
    return (& $Action)
  }} finally {{
    if ($hasMarker) {{
      [Environment]::SetEnvironmentVariable('PSModulePath', $savedCoord, 'Process')
      [Environment]::SetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH_PRESENT', $savedPresent, 'Process')
      [Environment]::SetEnvironmentVariable('ORBIT_ORIG_PSMODULEPATH', $savedOrig, 'Process')
    }}
  }}
}}

function Relaunch-OrbitDesktop {{
  if (-not (Test-Path -LiteralPath $LaunchExe)) {{
    Write-Warning ("Cannot relaunch Orbit Desktop: executable missing at $LaunchExe")
    return $false
  }}
  if (@(Get-MatchingDesktopProcesses).Count -gt 0) {{
    return $true
  }}
  try {{
    # Ensure Start-Process is resolved under the coordinator's isolated PSModulePath
    # before temporarily restoring the original user PSModulePath for the relaunched app.
    $null = Get-Command Start-Process -ErrorAction SilentlyContinue
    $launched = Invoke-WithOriginalPsModulePath {{ Start-Process -FilePath $LaunchExe -PassThru }}
    if ($null -eq $launched) {{
      Write-Warning ("Failed to relaunch Orbit Desktop: Start-Process returned null for $LaunchExe")
      return $false
    }}
    $null = $launched.Handle
    Start-Sleep -Milliseconds 500
    if ($launched.HasExited) {{
      $launchCode = [int]$launched.ExitCode
      if ($launchCode -ne 0) {{
        Write-Warning ("Orbit Desktop exited immediately after relaunch with code $launchCode")
        return $false
      }}
      $surviving = @(Get-MatchingDesktopProcesses | Where-Object {{ [int]$_.ProcessId -ne [int]$launched.Id }})
      if ($surviving.Count -eq 0) {{
        Write-Warning ("Orbit Desktop exited immediately after relaunch with code 0 and no live matching desktop instance remained at $LaunchExe")
        return $false
      }}
    }}
    return $true
  }} catch {{
    Write-Warning ("Failed to relaunch Orbit Desktop: " + $_.Exception.Message)
    return $false
  }}
}}

function Cleanup-StagingDir {{
  Start-Sleep -Seconds 2
  if (Test-Path -LiteralPath $StagingDir) {{
    try {{ Remove-Item -Recurse -Force -LiteralPath $StagingDir -ErrorAction Stop }} catch {{}}
  }}
}}

function Find-OrbitScheduledTasks {{
  $names = @()
  try {{
    $csv = & schtasks.exe /Query /FO CSV /NH 2>$null
    foreach ($line in $csv) {{
      if ($line -match '^"\\?(Orbit-Daemon-[^"]+|OrbitDaemon)"') {{
        $names += $Matches[1]
      }}
    }}
  }} catch {{}}
  return @($names | Select-Object -Unique)
}}

function Get-WindowsLifecycleStatus([string]$CliPath) {{
  if ([string]::IsNullOrWhiteSpace($CliPath) -or -not (Test-Path -LiteralPath $CliPath)) {{
    return $null
  }}
  try {{
    $prevEap = $ErrorActionPreference
    try {{
      $ErrorActionPreference = 'Continue'
      $statusOut = (& $CliPath --home $OrbitHome daemon windows-lifecycle status --install-dir $InstDir 2>$null) -join "`n"
      $statusCode = $LASTEXITCODE
    }} finally {{
      $ErrorActionPreference = $prevEap
    }}
    if ($statusCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($statusOut)) {{
      $parsed = $statusOut | ConvertFrom-Json
      if ($null -ne $parsed -and
          $parsed.PSObject.Properties['has_supervisor'] -and
          $parsed.PSObject.Properties['has_live_daemon'] -and
          $parsed.PSObject.Properties['is_dev']) {{
        return $parsed
      }}
    }}
  }} catch {{}}
  return $null
}}

function Test-IsWindowsDevDaemon([string]$CliPath, $LifecycleStatus) {{
  if ($null -ne $LifecycleStatus) {{
    return [bool]$LifecycleStatus.is_dev
  }}
  if (-not [string]::IsNullOrWhiteSpace($CliPath) -and (Test-Path -LiteralPath $CliPath)) {{
    try {{
      $prevEap = $ErrorActionPreference
      try {{
        $ErrorActionPreference = 'Continue'
        $devOut = (& $CliPath --home $OrbitHome daemon windows-lifecycle dev-check 2>$null) -join "`n"
        $devCode = $LASTEXITCODE
      }} finally {{
        $ErrorActionPreference = $prevEap
      }}
      if ($devCode -eq 0) {{
        if ($devOut -match '(?i)^\s*(true|dev)\s*$' -or $devOut -match '(?i)"is_dev"\s*:\s*true' -or $devOut -match '(?i)[\\/]target[\\/]debug[\\/]') {{
          return $true
        }}
        if ($devOut -match '(?i)^\s*(false|prod|release)\s*$' -or $devOut -match '(?i)"is_dev"\s*:\s*false') {{
          return $false
        }}
      }}
    }} catch {{}}
  }}
  foreach ($svc in @('orbit-daemon', 'OrbitDaemon')) {{
    try {{
      $qc = (& sc.exe qc $svc 2>$null) -join "`n"
      if ($LASTEXITCODE -eq 0 -and (Test-ScmMatchesCurrentSid $svc) -and (Test-SupervisorTextMatchesHome $qc '') -and (Test-SupervisorTextMatchesDaemonRole $qc) -and $qc -match '(?i)[\\/]target[\\/]debug[\\/]') {{
        return $true
      }}
    }} catch {{}}
  }}
  foreach ($tn in @(Find-OrbitScheduledTasks)) {{
    try {{
      $xml = (& schtasks.exe /Query /TN $tn /XML 2>$null) -join "`n"
      if ($LASTEXITCODE -eq 0 -and (Test-TaskXmlMatchesCurrentSid $xml $tn) -and (Test-SupervisorTextMatchesHome $xml $tn) -and (Test-SupervisorTextMatchesDaemonRole $xml) -and $xml -match '(?i)[\\/]target[\\/]debug[\\/]') {{
        return $true
      }}
    }} catch {{}}
  }}
  return $false
}}

function Test-HasOrbitSupervisorOrDaemon([string]$CliPath, $LifecycleStatus) {{
  if ($null -ne $LifecycleStatus) {{
    return ([bool]$LifecycleStatus.has_supervisor -or [bool]$LifecycleStatus.has_live_daemon)
  }}
  # Older CLI fallback ONLY (never trust a bare daemon.pid file): strictly require
  # current user SID + canonical $OrbitHome + exact daemon execution role.
  foreach ($tn in @(Find-OrbitScheduledTasks)) {{
    try {{
      $xml = (& schtasks.exe /Query /TN $tn /XML 2>$null) -join "`n"
      if ($LASTEXITCODE -eq 0 -and (Test-TaskXmlMatchesCurrentSid $xml $tn) -and (Test-SupervisorTextMatchesHome $xml $tn) -and (Test-SupervisorTextMatchesDaemonRole $xml)) {{
        return $true
      }}
    }} catch {{}}
  }}
  foreach ($svc in @('orbit-daemon', 'OrbitDaemon')) {{
    try {{
      $qc = (& sc.exe qc $svc 2>$null) -join "`n"
      if ($LASTEXITCODE -eq 0 -and (Test-ScmMatchesCurrentSid $svc) -and (Test-SupervisorTextMatchesHome $qc '') -and (Test-SupervisorTextMatchesDaemonRole $qc)) {{
        return $true
      }}
    }} catch {{}}
  }}
  return $false
}}

# Persist active coordinator PID immediately so startup reconciliation never races an active installer.
Write-UpdateState 'installing' ("Installing Orbit Desktop v$TargetVer ($PkgKind)...")

# 1. Wait up to 30s for orbit-desktop.exe parent process to exit cleanly; fail explicitly on timeout.
$parentExited = $false
for ($i = 0; $i -lt 120; $i++) {{
  if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) {{
    $parentExited = $true
    break
  }}
  Start-Sleep -Milliseconds 250
}}
if (-not $parentExited) {{
  $restore = Restore-RetiredSidecar
  $failMsg = "Timed out waiting for Orbit Desktop (PID $ParentPid) to exit before installation."
  if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
  Write-UpdateState 'failed' $failMsg
  Cleanup-StagingDir
  exit 1
}}

{pre_install_retire_block}

# 3. Execute passive/silent installer matching current package provenance ({pkg_kind}) with bounded timeout.
$exitCode = -1
try {{
  {install_invocation}
  if ($null -eq $proc) {{
    throw 'Start-Process returned null process handle.'
  }}
  $null = $proc.Handle
  if (-not $proc.WaitForExit($InstallerTimeoutSec * 1000)) {{
    try {{ Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }} catch {{}}
    $restore = Restore-RetiredSidecar
    $failMsg = "Windows installer timed out after ${{InstallerTimeoutSec}}s."
    if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
    Write-UpdateState 'failed' $failMsg
    $null = Relaunch-OrbitDesktop
    Cleanup-StagingDir
    exit 1
  }}
  $exitCode = [int]$proc.ExitCode
}} catch {{
  $restore = Restore-RetiredSidecar
  $failMsg = "Failed to execute Windows installer: " + $_.Exception.Message
  if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
  Write-UpdateState 'failed' $failMsg
  $null = Relaunch-OrbitDesktop
  Cleanup-StagingDir
  exit 1
}}

if ($exitCode -eq 0 -or $exitCode -eq 3010) {{
  if (-not (Test-Path -LiteralPath $LaunchExe)) {{
    $restore = Restore-RetiredSidecar
    $failMsg = "Windows installer exited with code $exitCode, but $LaunchExe was not found after installation."
    if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
    Write-UpdateState 'failed' $failMsg
    Cleanup-StagingDir
    exit 1
  }}

  $newSidecar = Join-Path $InstDir 'orbit.exe'
  $sidecarCheck = Test-InstalledSidecarValid -SidecarPath $newSidecar -ExpectedVer $TargetVer
  if (-not $sidecarCheck.Valid) {{
    $restore = Restore-RetiredSidecar
    $failMsg = "Windows installer exited with code $exitCode, but sidecar validation failed: " + $sidecarCheck.Reason
    if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
    Write-UpdateState 'failed' $failMsg
    $null = Relaunch-OrbitDesktop
    Cleanup-StagingDir
    exit 1
  }}

  # Leave verification to the relaunched Desktop process (`reconcile_update_transaction_on_startup`)
  # so a no-op or mismatched installation can never falsely report `completed`.
  $verifyMsg = "Installer finished (code $exitCode); verifying Orbit Desktop v$TargetVer on relaunch."
  Write-UpdateState 'verifying' $verifyMsg

  # 4. Sync bundled orbit.exe to %USERPROFILE%\.local\bin\orbit.exe and reconcile local daemon if configured.
  $syncWarnings = @()
  if ((Test-Path -LiteralPath $OrbitHome) -and (Test-Path -LiteralPath $newSidecar)) {{
    $lifecycleStatus = Get-WindowsLifecycleStatus $newSidecar
    if (-not (Test-IsWindowsDevDaemon $newSidecar $lifecycleStatus)) {{
      try {{
        $prevEap = $ErrorActionPreference
        try {{
          $ErrorActionPreference = 'Continue'
          $migrateOut = (& $newSidecar --home $OrbitHome daemon windows-lifecycle migrate --install-dir $InstDir 2>&1 | ForEach-Object {{ "$_" }}) -join '; '
          $migrateCode = $LASTEXITCODE
        }} finally {{
          $ErrorActionPreference = $prevEap
        }}
        if ($migrateCode -ne 0) {{
          if ($migrateCode -eq 5) {{
            $warn = "Administrator privileges are required to migrate the registered Orbit Windows service (orbit-daemon). Run `"$newSidecar`" --home `"$OrbitHome`" daemon windows-lifecycle migrate --install-dir `"$InstDir`" from an elevated Administrator terminal."
          }} else {{
            $warn = "windows-lifecycle migrate exited with code $migrateCode"
            if (-not [string]::IsNullOrWhiteSpace($migrateOut)) {{ $warn = "$warn ($migrateOut)" }}
          }}
          $script:MigrationWarning = $warn
          $syncWarnings += $warn
          Write-Warning ("Post-install supervisor migration warning: " + $warn)
        }}
      }} catch {{
        $warn = "windows-lifecycle migrate threw: " + $_.Exception.Message
        $script:MigrationWarning = $warn
        $syncWarnings += $warn
        Write-Warning ("Post-install supervisor migration warning: " + $warn)
      }}
      try {{
        $binDir = Join-Path $env:USERPROFILE '.local\bin'
        New-Item -ItemType Directory -Force -Path $binDir | Out-Null
        $dst = Join-Path $binDir 'orbit.exe'
        $tmp = Join-Path $binDir ("orbit.new.$PID.exe")
        Copy-Item -Force -LiteralPath $newSidecar -Destination $tmp
        if (Test-Path -LiteralPath $dst) {{
          try {{ Rename-Item -Force -LiteralPath $dst -NewName ("orbit.exe.old.$PID") }} catch {{}}
        }}
        Move-Item -Force -LiteralPath $tmp -Destination $dst
        $postLifecycle = Get-WindowsLifecycleStatus $dst
        if ($null -eq $postLifecycle) {{ $postLifecycle = $lifecycleStatus }}
        if (Test-HasOrbitSupervisorOrDaemon $dst $postLifecycle) {{
          $null = Get-Command ForEach-Object -ErrorAction SilentlyContinue
          $upRes = Invoke-WithOriginalPsModulePath {{
            $prevEap = $ErrorActionPreference
            try {{
              $ErrorActionPreference = 'Continue'
              $upOut = (& $dst --home $OrbitHome daemon up 2>&1 | ForEach-Object {{ "$_" }}) -join '; '
              $upCode = $LASTEXITCODE
            }} finally {{
              $ErrorActionPreference = $prevEap
            }}
            [pscustomobject]@{{ Out = $upOut; Code = $upCode }}
          }}
          $upOut = $upRes.Out
          $upCode = $upRes.Code
          if ($upCode -ne 0) {{
            $warn = "orbit daemon up exited with code $upCode"
            if (-not [string]::IsNullOrWhiteSpace($upOut)) {{ $warn = "$warn ($upOut)" }}
            $syncWarnings += $warn
            Write-Warning ("Post-install daemon restart warning: " + $warn)
          }}
        }}
      }} catch {{
        $warn = "local daemon sync threw: " + $_.Exception.Message
        $syncWarnings += $warn
        Write-Warning ("Post-install local daemon sync encountered an error: " + $_.Exception.Message)
      }}
    }}
  }}

  if ($syncWarnings.Count -gt 0) {{
    $verifyMsg = "$verifyMsg Post-install daemon sync warning(s): " + ($syncWarnings -join ' | ')
    Write-UpdateState 'verifying' $verifyMsg
  }}

  # 5. Relaunch Orbit Desktop exactly once (persist terminal failure if relaunch fails so state never stalls in 'verifying').
  if (-not (Relaunch-OrbitDesktop)) {{
    Write-UpdateState 'failed' ("Windows installer finished (code $exitCode), but Orbit Desktop could not be relaunched from $LaunchExe.")
    Cleanup-StagingDir
    exit 1
  }}
}} elseif ($exitCode -eq 1602 -or $exitCode -eq 1223) {{
  $restore = Restore-RetiredSidecar
  if (-not $restore.Restored) {{
    Write-UpdateState 'failed' ("Windows update was cancelled by user, and sidecar rollback failed: " + $restore.Error)
  }} else {{
    Write-UpdateState 'cancelled' 'Windows update was cancelled by user.'
  }}
  $null = Relaunch-OrbitDesktop
}} else {{
  $restore = Restore-RetiredSidecar
  $failMsg = "Windows installer exited with code $exitCode."
  if (-not $restore.Restored) {{ $failMsg = "$failMsg " + $restore.Error }}
  Write-UpdateState 'failed' $failMsg
  $null = Relaunch-OrbitDesktop
}}

# 6. Clean staging directory best-effort.
Cleanup-StagingDir
"#,
        parent_pid = p.parent_pid,
        pkg_kind = p.install_kind.as_str(),
        installer_timeout_secs = WINDOWS_INSTALLER_TIMEOUT_SECS,
        pre_install_retire_block = pre_install_retire_block,
    )
}

fn prepare_for_updater_exit(app: &AppHandle) {
    crate::shell_prefs::mark_app_quitting();
    crate::window_state::flush_on_exit(app);
    #[cfg(target_os = "windows")]
    tauri_plugin_single_instance::destroy(app);
}

fn record_update_transaction_state(
    state: &str,
    target_version: &str,
    package_kind: &str,
    message: String,
    staging_dir: Option<&Path>,
    retired_sidecar_path: Option<&Path>,
    coordinator_pid: Option<u32>,
) {
    if let Some(path) = default_update_state_path() {
        let status = UpdateTransactionStatus {
            state: state.to_string(),
            from_version: CURRENT_APP_VERSION.to_string(),
            target_version: target_version.to_string(),
            package_kind: package_kind.to_string(),
            message: Some(message),
            updated_at_ms: now_epoch_ms(),
            staging_dir: staging_dir.map(|p| p.to_string_lossy().into_owned()),
            retired_sidecar_path: retired_sidecar_path.map(|p| p.to_string_lossy().into_owned()),
            coordinator_pid,
            migration_warning: None,
        };
        if let Err(err) = save_update_transaction_status(&path, &status) {
            tracing::warn!(error = %err, "Failed to persist desktop update transaction status");
        }
    }
}

fn record_installing_status(
    target_version: &str,
    package_kind: &str,
    staging_dir: Option<&Path>,
    retired_sidecar_path: Option<&Path>,
    coordinator_pid: Option<u32>,
) {
    record_update_transaction_state(
        "installing",
        target_version,
        package_kind,
        format!("Installing Orbit Desktop v{target_version} ({package_kind})…"),
        staging_dir,
        retired_sidecar_path,
        coordinator_pid,
    );
}

/// Preserve the parent process's original `PSModulePath` (including its absent state) in
/// internal marker env vars so the isolated Windows PowerShell 5.1 update coordinator can
/// restore it specifically when launching long-lived Orbit children (`orbit-desktop.exe`,
/// `orbit.exe daemon up`) without letting PowerShell 7 entries break the coordinator itself.
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
fn apply_windows_coordinator_orig_ps_module_path(
    cmd: &mut Command,
    orig_ps_module_path: Option<&std::ffi::OsStr>,
) {
    match orig_ps_module_path {
        Some(orig) => {
            cmd.env("ORBIT_ORIG_PSMODULEPATH_PRESENT", "1")
                .env("ORBIT_ORIG_PSMODULEPATH", orig);
        }
        None => {
            cmd.env("ORBIT_ORIG_PSMODULEPATH_PRESENT", "0")
                .env_remove("ORBIT_ORIG_PSMODULEPATH");
        }
    }
}

async fn update_windows_installer_and_relaunch(
    app: &AppHandle,
    tag_name: &str,
    on_progress: &Channel<AppUpdateProgress>,
) -> Result<(), String> {
    let staging_dir = create_private_update_staging_dir()?;
    let install_kind = detect_windows_install_kind();
    let asset_name = windows_installer_asset_name(std::env::consts::ARCH, install_kind);
    let target_version = tag_name.trim_start_matches(['v', 'V']);

    let installer_filename = match install_kind {
        WindowsInstallKind::Msi => "installer.msi",
        WindowsInstallKind::Nsis => "installer.exe",
    };
    let installer_path = staging_dir.join(installer_filename);
    if let Err(err) =
        download_with_progress(tag_name, asset_name, &installer_path, on_progress).await
    {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(format!(
            "Failed to download matching Windows {} package ({asset_name}): {err}",
            install_kind.as_str().to_uppercase()
        ));
    }

    let cur_exe = std::env::current_exe()
        .map_err(|e| format!("Failed to locate current Orbit executable: {e}"))?;
    let inst_dir = cur_exe
        .parent()
        .ok_or_else(|| "Failed to determine Orbit installation directory".to_string())?
        .to_path_buf();
    let orbit_home = resolve_orbit_home_dir()
        .or_else(|| resolve_user_home_dir().map(|h| h.join(".orbit")))
        .unwrap_or_else(|| staging_dir.join(".orbit"));
    let state_file =
        default_update_state_path().unwrap_or_else(|| staging_dir.join(UPDATE_STATE_FILENAME));

    // Plan the protected txbackup path ONLY for per-user NSIS installs.
    // Per-machine MSI installs live in Program Files where unelevated rename fails with Access Denied
    // before msiexec.exe can trigger UAC; elevated msiexec.exe owns replacement and rollback for MSI.
    let planned_retired_sidecar =
        if install_kind == WindowsInstallKind::Nsis && inst_dir.join("orbit.exe").is_file() {
            Some(inst_dir.join(generate_tx_backup_filename()))
        } else {
            None
        };

    let script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
        parent_pid: std::process::id(),
        installer_path: &installer_path,
        install_kind,
        inst_dir: &inst_dir,
        launch_exe: &cur_exe,
        orbit_home: &orbit_home,
        staging_dir: &staging_dir,
        state_file: &state_file,
        retired_sidecar: planned_retired_sidecar.as_deref(),
        from_version: CURRENT_APP_VERSION,
        target_version,
    });
    let coordinator_path = staging_dir.join("orbit-update-coordinator.ps1");
    let script_bytes = encode_utf8_with_bom(&script);
    if let Err(err) = std::fs::write(&coordinator_path, &script_bytes) {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(format!("Failed to write Windows update coordinator: {err}"));
    }
    if std::fs::metadata(&coordinator_path)
        .map(|m| m.len() as usize != script_bytes.len())
        .unwrap_or(true)
    {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err("Failed to validate written Windows update coordinator script".to_string());
    }

    emit_progress(
        on_progress,
        0.95,
        format!(
            "Installing Orbit {tag_name} ({}) and restarting…",
            install_kind.as_str().to_uppercase()
        ),
        true,
    );

    crate::window_state::flush_on_exit(app);
    let retired_sidecar = if install_kind == WindowsInstallKind::Nsis {
        planned_retired_sidecar
            .as_deref()
            .and_then(|dst| retire_bundled_sidecar_to(&inst_dir, dst))
    } else {
        None
    };
    record_installing_status(
        target_version,
        install_kind.as_str(),
        Some(&staging_dir),
        retired_sidecar.as_deref(),
        None,
    );

    #[cfg(windows)]
    let mut cmd = {
        use std::os::windows::process::CommandExt;
        let mut c = orbit_client_core::windows_acl::powershell5_command();
        apply_windows_coordinator_orig_ps_module_path(
            &mut c,
            std::env::var_os("PSModulePath").as_deref(),
        );
        // CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW
        c.creation_flags(0x0000_0200 | 0x0800_0000);
        c
    };
    #[cfg(not(windows))]
    let mut cmd = Command::new("powershell.exe");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-WindowStyle",
        "Hidden",
        "-File",
        &coordinator_path.to_string_lossy(),
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null());
    match cmd.spawn() {
        Ok(child) => {
            record_installing_status(
                target_version,
                install_kind.as_str(),
                Some(&staging_dir),
                retired_sidecar.as_deref(),
                Some(child.id()),
            );
        }
        Err(e) => {
            let mut fail_msg = format!("Failed to launch Windows update coordinator: {e}");
            let retained_retired = if let Some(ref retired) = retired_sidecar {
                match restore_retired_sidecar(&inst_dir, retired) {
                    Ok(()) => None,
                    Err(restore_err) => {
                        fail_msg.push_str(&format!(
                            " (failed to restore retired orbit.exe backup {}: {restore_err})",
                            retired.display()
                        ));
                        Some(retired.as_path())
                    }
                }
            } else {
                None
            };
            record_update_transaction_state(
                "failed",
                target_version,
                install_kind.as_str(),
                fail_msg.clone(),
                None,
                retained_retired,
                None,
            );
            let _ = std::fs::remove_dir_all(&staging_dir);
            return Err(fail_msg);
        }
    }

    prepare_for_updater_exit(app);
    tokio::time::sleep(Duration::from_millis(280)).await;
    std::process::exit(0);
}

fn parse_numeric_version_tuple(raw: &str) -> Option<(u64, u64, u64)> {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    if trimmed.is_empty() {
        return None;
    }
    let mut parts = trimmed.split('.').map(|seg| {
        let digits: String = seg.chars().take_while(|c| c.is_ascii_digit()).collect();
        if digits.is_empty() {
            None
        } else {
            digits.parse::<u64>().ok()
        }
    });
    let major = parts.next()??;
    let minor = parts.next().flatten().unwrap_or(0);
    let patch = parts.next().flatten().unwrap_or(0);
    Some((major, minor, patch))
}

fn check_macos_bundle_os_compatibility(
    host_os: &str,
    bundle_min_os: Option<&str>,
) -> Result<(), String> {
    let Some(min_raw) = bundle_min_os.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    let host_trimmed = host_os.trim();
    if host_trimmed.is_empty() {
        return Ok(());
    }
    let (Some(host_tuple), Some(min_tuple)) = (
        parse_numeric_version_tuple(host_trimmed),
        parse_numeric_version_tuple(min_raw),
    ) else {
        return Ok(());
    };
    if host_tuple < min_tuple {
        return Err(format!(
            "This Orbit update requires macOS {min_raw} or later (this Mac is running macOS {host_trimmed}). Upgrade macOS before installing this release."
        ));
    }
    Ok(())
}

fn extract_team_identifier_from_codesign_output(output: &str) -> Option<String> {
    for line in output.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("TeamIdentifier=") {
            let candidate = rest.trim();
            if candidate.is_empty() || candidate.eq_ignore_ascii_case("not set") {
                return None;
            }
            if candidate.len() <= 16 && candidate.chars().all(|c| c.is_ascii_alphanumeric()) {
                return Some(candidate.to_string());
            }
            return None;
        }
    }
    None
}

fn verify_macos_team_identifier(
    expected_team_id: Option<&str>,
    candidate_team_id: Option<&str>,
) -> Result<(), String> {
    let Some(expected) = expected_team_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    match candidate_team_id.map(str::trim).filter(|s| !s.is_empty()) {
        Some(actual) if actual == expected => Ok(()),
        other => Err(format!(
            "macOS update rejected: Apple Developer Team ID mismatch (expected {expected}, got {}).",
            other.unwrap_or("none")
        )),
    }
}

fn read_macos_host_product_version() -> Option<String> {
    let out = Command::new("sw_vers")
        .arg("-productVersion")
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if v.is_empty() { None } else { Some(v) }
}

fn read_macos_bundle_min_system_version(bundle: &Path) -> Option<String> {
    let plist = bundle.join("Contents").join("Info.plist");
    let out = Command::new("/usr/libexec/PlistBuddy")
        .args(["-c", "Print :LSMinimumSystemVersion"])
        .arg(&plist)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if v.is_empty() { None } else { Some(v) }
}

fn read_macos_bundle_team_identifier(bundle: &Path) -> Option<String> {
    let out = Command::new("codesign")
        .args(["-dv"])
        .arg(bundle)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let combined = format!(
        "{}\n{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    extract_team_identifier_from_codesign_output(&combined)
}

#[allow(clippy::too_many_arguments)]
fn build_macos_dmg_updater_script_with_policy(
    my_pid: u32,
    target_app: &Path,
    src_app: &Path,
    mount_dir: &Path,
    staging_dir: &Path,
    from_version: &str,
    target_version: &str,
    state_file: &Path,
    require_codesign: bool,
    expected_team_id: Option<&str>,
) -> String {
    let sq_target = shell_single_quote(&target_app.to_string_lossy());
    let sq_src_app = shell_single_quote(&src_app.to_string_lossy());
    let sq_mount = shell_single_quote(&mount_dir.to_string_lossy());
    let sq_staging = shell_single_quote(&staging_dir.to_string_lossy());
    let sq_from_ver = shell_single_quote(from_version);
    let sq_target_ver = shell_single_quote(target_version);
    let sq_state_file = shell_single_quote(&state_file.to_string_lossy());
    let sq_expected_team_id = shell_single_quote(expected_team_id.unwrap_or("").trim());
    let require_codesign_flag = if require_codesign { "1" } else { "0" };

    // Atomic bundle swap with strict pre/post validation, macOS LSMinimumSystemVersion gate
    // (Bridge Tauri release protection for native macOS 14+ GA cutover), optional Apple Team-ID
    // pinning, mandatory release codesign verification, explicit parent-exit enforcement, and
    // deferred CLI sync (M-P1-01 / R1-R3 #13, #14 / Apple Native RFC §5.6).
    // Runs directly in `/bin/sh -c` (already detached via `spawn_detached_shell` `process_group(0)`)
    // without a trailing `&` so `coordinator_pid` tracks the actual running updater process!
    format!(
        "TARGET_APP={sq_target}
FROM_VER={sq_from_ver}
TARGET_VER={sq_target_ver}
STATE_FILE={sq_state_file}
REQUIRE_CODESIGN={require_codesign_flag}
EXPECTED_TEAM_ID={sq_expected_team_id}
ACTIVE_PREV=\"\"
LAST_VALIDATE_ERROR=\"\"
write_failed_state() {{
  MSG=\"$(printf '%s' \"$1\" | tr '\"\\\\\\n\\r' ' ')\"
  NOW_MS=\"$(($(date +%s) * 1000))\"
  mkdir -p \"$(dirname \"$STATE_FILE\")\" 2>/dev/null || true
  TMP_STATE=\"$STATE_FILE.tmp.$$\"
  printf '{{\"state\":\"failed\",\"from_version\":\"%s\",\"target_version\":\"%s\",\"package_kind\":\"dmg\",\"message\":\"%s\",\"updated_at_ms\":%s}}\\n' \"$FROM_VER\" \"$TARGET_VER\" \"$MSG\" \"$NOW_MS\" > \"$TMP_STATE\" && mv -f \"$TMP_STATE\" \"$STATE_FILE\" || rm -f \"$TMP_STATE\"
}}
version_ge() {{
  A_NORM=\"$1.0.0\"
  B_NORM=\"$2.0.0\"
  A_MAJ=\"$(printf '%s' \"$A_NORM\" | cut -d. -f1 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  A_MIN=\"$(printf '%s' \"$A_NORM\" | cut -d. -f2 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  A_PAT=\"$(printf '%s' \"$A_NORM\" | cut -d. -f3 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  B_MAJ=\"$(printf '%s' \"$B_NORM\" | cut -d. -f1 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  B_MIN=\"$(printf '%s' \"$B_NORM\" | cut -d. -f2 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  B_PAT=\"$(printf '%s' \"$B_NORM\" | cut -d. -f3 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')\"
  A_MAJ=\"${{A_MAJ:-0}}\"; A_MIN=\"${{A_MIN:-0}}\"; A_PAT=\"${{A_PAT:-0}}\"
  B_MAJ=\"${{B_MAJ:-0}}\"; B_MIN=\"${{B_MIN:-0}}\"; B_PAT=\"${{B_PAT:-0}}\"
  if [ \"$A_MAJ\" -gt \"$B_MAJ\" ]; then return 0; fi
  if [ \"$A_MAJ\" -lt \"$B_MAJ\" ]; then return 1; fi
  if [ \"$A_MIN\" -gt \"$B_MIN\" ]; then return 0; fi
  if [ \"$A_MIN\" -lt \"$B_MIN\" ]; then return 1; fi
  if [ \"$A_PAT\" -ge \"$B_PAT\" ]; then return 0; fi
  return 1
}}
i=0
while [ \"$i\" -lt 120 ]; do
  kill -0 {my_pid} 2>/dev/null || break
  sleep 0.25
  i=$((i + 1))
done
if kill -0 {my_pid} 2>/dev/null; then
  write_failed_state \"Timed out waiting for Orbit Desktop (PID {my_pid}) to exit before macOS update.\"
  hdiutil detach {sq_mount} -quiet 2>/dev/null || hdiutil detach {sq_mount} -force -quiet 2>/dev/null || true
  rm -rf {sq_staging}
  exit 1
fi
validate_bundle() {{
  BUNDLE=\"$1\"
  EXPECTED_VER=\"${{2:-}}\"
  PLIST=\"$BUNDLE/Contents/Info.plist\"
  if [ ! -d \"$BUNDLE/Contents\" ] || [ ! -f \"$PLIST\" ]; then
    return 1
  fi
  BUNDLE_ID=\"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \"$PLIST\" 2>/dev/null || true)\"
  if [ \"$BUNDLE_ID\" != \"dev.orbit.desktop\" ]; then
    return 1
  fi
  if [ -n \"$EXPECTED_VER\" ]; then
    BUNDLE_VER=\"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \"$PLIST\" 2>/dev/null || true)\"
    BUNDLE_VER=\"${{BUNDLE_VER#v}}\"
    BUNDLE_VER=\"${{BUNDLE_VER#V}}\"
    if [ \"$BUNDLE_VER\" != \"$EXPECTED_VER\" ]; then
      return 1
    fi
    BUNDLE_MIN_OS=\"$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' \"$PLIST\" 2>/dev/null || true)\"
    HOST_OS=\"$(sw_vers -productVersion 2>/dev/null || true)\"
    if [ -n \"$BUNDLE_MIN_OS\" ] && [ -n \"$HOST_OS\" ]; then
      if ! version_ge \"$HOST_OS\" \"$BUNDLE_MIN_OS\"; then
        LAST_VALIDATE_ERROR=\"Orbit v$EXPECTED_VER requires macOS $BUNDLE_MIN_OS or later (this Mac is running macOS $HOST_OS).\"
        return 1
      fi
    fi
  fi
  EXEC_NAME=\"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' \"$PLIST\" 2>/dev/null || true)\"
  case \"$EXEC_NAME\" in
    \"\"|*/*|..|.) return 1 ;;
  esac
  BIN=\"$BUNDLE/Contents/MacOS/$EXEC_NAME\"
  if [ ! -f \"$BIN\" ] || [ ! -x \"$BIN\" ]; then
    return 1
  fi
  if [ \"$REQUIRE_CODESIGN\" = \"1\" ]; then
    if ! codesign --verify --deep --strict \"$BUNDLE\" >/dev/null 2>&1; then
      LAST_VALIDATE_ERROR=\"Code signature verification failed for Orbit bundle.\"
      return 1
    fi
    if [ -n \"$EXPECTED_VER\" ] && [ -n \"$EXPECTED_TEAM_ID\" ]; then
      BUNDLE_TEAM=\"$(codesign -dv \"$BUNDLE\" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1 | tr -d '\\r')\"
      if [ \"$BUNDLE_TEAM\" != \"$EXPECTED_TEAM_ID\" ]; then
        LAST_VALIDATE_ERROR=\"macOS bundle Apple Team ID mismatch (expected $EXPECTED_TEAM_ID, got ${{BUNDLE_TEAM:-none}}).\"
        return 1
      fi
    fi
  elif codesign -dv \"$BUNDLE\" >/dev/null 2>&1; then
    if ! codesign --verify --deep --strict \"$BUNDLE\" >/dev/null 2>&1; then
      return 1
    fi
  fi
  return 0
}}
recover_existing_backup() {{
  TARGET=\"$1\"
  if validate_bundle \"$TARGET\" \"\"; then
    return 0
  fi
  FOUND_VALID_BACKUP=0
  for CAND in \"$TARGET.prev\" \"$TARGET.prev.\"* ; do
    [ -e \"$CAND\" ] || continue
    if validate_bundle \"$CAND\" \"\"; then
      FOUND_VALID_BACKUP=1
      if [ -e \"$TARGET\" ]; then
        if ! rm -rf \"$TARGET\" 2>/dev/null; then
          return 1
        fi
      fi
      if mv \"$CAND\" \"$TARGET\" 2>/dev/null && validate_bundle \"$TARGET\" \"\"; then
        return 0
      fi
      return 1
    fi
  done
  if [ \"$FOUND_VALID_BACKUP\" = \"1\" ]; then
    return 1
  fi
  return 0
}}
install_app_atomically() {{
  TARGET=\"$1\"
  NEW=\"$TARGET.new.$$\"
  PREV=\"$TARGET.prev.$$\"
  ACTIVE_PREV=\"\"
  if ! recover_existing_backup \"$TARGET\"; then
    write_failed_state \"macOS update aborted: failed to recover existing backup at $TARGET.\"
    return 1
  fi
  rm -rf \"$NEW\"
  if ! ditto {sq_src_app} \"$NEW\" 2>/dev/null; then
    rm -rf \"$NEW\"
    return 1
  fi
  if ! validate_bundle \"$NEW\" \"$TARGET_VER\"; then
    rm -rf \"$NEW\"
    return 1
  fi
  if [ -e \"$TARGET\" ]; then
    if ! mv \"$TARGET\" \"$PREV\" 2>/dev/null; then
      rm -rf \"$NEW\"
      return 1
    fi
  fi
  if ! mv \"$NEW\" \"$TARGET\" 2>/dev/null || ! validate_bundle \"$TARGET\" \"$TARGET_VER\"; then
    if [ -e \"$TARGET\" ]; then
      rm -rf \"$TARGET\" 2>/dev/null || true
    fi
    if [ -e \"$PREV\" ]; then
      if ! mv \"$PREV\" \"$TARGET\" 2>/dev/null; then
        write_failed_state \"macOS update promotion failed and rollback could not restore previous bundle.\"
      fi
    fi
    rm -rf \"$NEW\"
    return 1
  fi
  if [ -e \"$PREV\" ]; then
    ACTIVE_PREV=\"$PREV\"
  fi
  return 0
}}
DEST=\"$TARGET_APP\"
INSTALL_OK=0
if install_app_atomically \"$DEST\"; then
  INSTALL_OK=1
else
  mkdir -p \"$HOME/Applications\"
  FALLBACK_DEST=\"$HOME/Applications/Orbit.app\"
  if [ \"$FALLBACK_DEST\" != \"$DEST\" ] && install_app_atomically \"$FALLBACK_DEST\"; then
    DEST=\"$FALLBACK_DEST\"
    INSTALL_OK=1
  fi
fi
if [ \"$INSTALL_OK\" != 1 ]; then
  if [ -n \"$LAST_VALIDATE_ERROR\" ]; then
    write_failed_state \"$LAST_VALIDATE_ERROR\"
  else
    write_failed_state \"macOS update to v$TARGET_VER failed in both primary and fallback destinations.\"
  fi
  hdiutil detach {sq_mount} -quiet 2>/dev/null || hdiutil detach {sq_mount} -force -quiet 2>/dev/null || true
  rm -rf {sq_staging}
  if validate_bundle \"$TARGET_APP\" \"\"; then
    open \"$TARGET_APP\" 2>/dev/null || true
  fi
  exit 1
fi
xattr -dr com.apple.quarantine \"$DEST\" 2>/dev/null || true
if ! validate_bundle \"$DEST\" \"$TARGET_VER\"; then
  if [ -n \"$ACTIVE_PREV\" ] && [ -e \"$ACTIVE_PREV\" ]; then
    if rm -rf \"$DEST\" 2>/dev/null && mv \"$ACTIVE_PREV\" \"$DEST\" 2>/dev/null && validate_bundle \"$DEST\" \"\"; then
      write_failed_state \"macOS bundle failed post-promotion validation; restored previous version.\"
      hdiutil detach {sq_mount} -quiet 2>/dev/null || hdiutil detach {sq_mount} -force -quiet 2>/dev/null || true
      rm -rf {sq_staging}
      open \"$DEST\" 2>/dev/null || true
      exit 1
    fi
  fi
  write_failed_state \"macOS bundle failed post-promotion validation and rollback failed.\"
  hdiutil detach {sq_mount} -quiet 2>/dev/null || hdiutil detach {sq_mount} -force -quiet 2>/dev/null || true
  rm -rf {sq_staging}
  exit 1
fi
hdiutil detach {sq_mount} -quiet 2>/dev/null || hdiutil detach {sq_mount} -force -quiet 2>/dev/null || true
rm -rf {sq_staging}
if ! open \"$DEST\"; then
  if [ -n \"$ACTIVE_PREV\" ] && [ -e \"$ACTIVE_PREV\" ]; then
    if rm -rf \"$DEST\" 2>/dev/null && mv \"$ACTIVE_PREV\" \"$DEST\" 2>/dev/null && validate_bundle \"$DEST\" \"\"; then
      write_failed_state \"Failed to relaunch updated Orbit Desktop v$TARGET_VER; restored previous version.\"
      open \"$DEST\" 2>/dev/null || true
      exit 1
    else
      write_failed_state \"Failed to relaunch updated Orbit Desktop v$TARGET_VER and rollback move failed.\"
      exit 1
    fi
  fi
  write_failed_state \"Failed to relaunch updated Orbit Desktop v$TARGET_VER.\"
  exit 1
fi
# Defer ~/.local/bin/orbit CLI synchronization strictly until AFTER post-promotion
# validation and `open \"$DEST\"` both succeed.
ORBIT_HOME_DIR=\"${{ORBIT_HOME:-$HOME/.orbit}}\"
if [ -f \"$DEST/Contents/MacOS/orbit\" ] && [ -x \"$DEST/Contents/MacOS/orbit\" ] && [ -d \"$ORBIT_HOME_DIR\" ]; then
  PLIST=\"$HOME/Library/LaunchAgents/dev.orbit.daemon.plist\"
  if [ ! -f \"$PLIST\" ] || ! grep -q '/target/debug/' \"$PLIST\" 2>/dev/null; then
    mkdir -p \"$HOME/.local/bin\"
    TMP_ORBIT=\"$HOME/.local/bin/orbit.new.$$\"
    if cp -f \"$DEST/Contents/MacOS/orbit\" \"$TMP_ORBIT\" && chmod 755 \"$TMP_ORBIT\" && mv -f \"$TMP_ORBIT\" \"$HOME/.local/bin/orbit\"; then
      \"$HOME/.local/bin/orbit\" daemon up >/dev/null 2>&1 || true
    else
      rm -f \"$TMP_ORBIT\"
    fi
  fi
fi
if [ -n \"$ACTIVE_PREV\" ] && [ -e \"$ACTIVE_PREV\" ]; then
  rm -rf \"$ACTIVE_PREV\" 2>/dev/null || true
fi"
    )
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
fn build_macos_dmg_updater_script_with_codesign(
    my_pid: u32,
    target_app: &Path,
    src_app: &Path,
    mount_dir: &Path,
    staging_dir: &Path,
    from_version: &str,
    target_version: &str,
    state_file: &Path,
    require_codesign: bool,
) -> String {
    build_macos_dmg_updater_script_with_policy(
        my_pid,
        target_app,
        src_app,
        mount_dir,
        staging_dir,
        from_version,
        target_version,
        state_file,
        require_codesign,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn build_macos_dmg_updater_script(
    my_pid: u32,
    target_app: &Path,
    src_app: &Path,
    mount_dir: &Path,
    staging_dir: &Path,
    from_version: &str,
    target_version: &str,
    state_file: &Path,
    expected_team_id: Option<&str>,
) -> String {
    build_macos_dmg_updater_script_with_policy(
        my_pid,
        target_app,
        src_app,
        mount_dir,
        staging_dir,
        from_version,
        target_version,
        state_file,
        !cfg!(debug_assertions),
        expected_team_id,
    )
}

async fn update_macos_dmg_and_relaunch(
    app: &AppHandle,
    tag_name: &str,
    on_progress: &Channel<AppUpdateProgress>,
) -> Result<(), String> {
    let staging_dir = create_private_update_staging_dir()?;
    let my_pid = std::process::id();
    let dmg_path = staging_dir.join("installer.dmg");

    if let Err(e) = download_with_progress(
        tag_name,
        "Orbit-macOS-AppleSilicon.dmg",
        &dmg_path,
        on_progress,
    )
    .await
    {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(e);
    }

    emit_progress(
        on_progress,
        0.90,
        "Mounting and verifying macOS package…",
        false,
    );
    let mount_dir = match create_private_subdir(&staging_dir, "mount") {
        Ok(dir) => dir,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&staging_dir);
            return Err(e);
        }
    };

    let attach_out = tokio::process::Command::new("hdiutil")
        .args([
            "attach",
            "-nobrowse",
            "-readonly",
            "-mountpoint",
            &mount_dir.to_string_lossy(),
            &dmg_path.to_string_lossy(),
        ])
        .output()
        .await
        .map_err(|e| {
            let _ = std::fs::remove_dir_all(&staging_dir);
            format!("Failed to invoke hdiutil: {e}")
        })?;

    if !attach_out.status.success() {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(format!(
            "Failed to mount DMG: {}",
            String::from_utf8_lossy(&attach_out.stderr).trim()
        ));
    }

    let mut mounted_app: Option<PathBuf> = None;
    let direct_orbit = mount_dir.join("Orbit.app");
    if direct_orbit.is_dir() {
        mounted_app = Some(direct_orbit);
    } else if let Ok(rd) = std::fs::read_dir(&mount_dir) {
        for entry in rd.flatten() {
            let p = entry.path();
            if p.is_dir()
                && p.extension()
                    .and_then(|x| x.to_str())
                    .map(|ext| ext.eq_ignore_ascii_case("app"))
                    .unwrap_or(false)
            {
                mounted_app = Some(p);
                break;
            }
        }
    }

    let Some(src_app) = mounted_app else {
        let _ = Command::new("hdiutil")
            .args(["detach", &mount_dir.to_string_lossy(), "-force", "-quiet"])
            .status();
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err("Orbit.app was not found inside the downloaded package".into());
    };

    let target_app = resolve_target_macos_app_bundle();

    // Bridge Tauri pre-swap gate (Apple Native RFC §5.6):
    // Refuse macOS 14+ native DMGs cleanly on macOS 11–13 BEFORE quitting Tauri,
    // and enforce Apple Developer Team-ID pinning when upgrading from a signed build.
    let bundle_min_os = read_macos_bundle_min_system_version(&src_app);
    if let Some(host_os) = read_macos_host_product_version()
        && let Err(msg) = check_macos_bundle_os_compatibility(&host_os, bundle_min_os.as_deref())
    {
        let _ = Command::new("hdiutil")
            .args(["detach", &mount_dir.to_string_lossy(), "-force", "-quiet"])
            .status();
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(msg);
    }
    let expected_team_id = option_env!("ORBIT_APPLE_TEAM_ID")
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| read_macos_bundle_team_identifier(&target_app));
    if !cfg!(debug_assertions) && expected_team_id.is_some() {
        let candidate_team_id = read_macos_bundle_team_identifier(&src_app);
        if let Err(msg) =
            verify_macos_team_identifier(expected_team_id.as_deref(), candidate_team_id.as_deref())
        {
            let _ = Command::new("hdiutil")
                .args(["detach", &mount_dir.to_string_lossy(), "-force", "-quiet"])
                .status();
            let _ = std::fs::remove_dir_all(&staging_dir);
            return Err(msg);
        }
    }

    emit_progress(
        on_progress,
        0.98,
        format!(
            "Installing to {} and restarting Orbit…",
            target_app.display()
        ),
        true,
    );

    let target_version = tag_name.trim_start_matches(['v', 'V']);
    let state_file =
        default_update_state_path().unwrap_or_else(|| staging_dir.join(UPDATE_STATE_FILENAME));
    record_installing_status(target_version, "dmg", Some(&staging_dir), None, None);
    let updater_script = build_macos_dmg_updater_script(
        my_pid,
        &target_app,
        &src_app,
        &mount_dir,
        &staging_dir,
        CURRENT_APP_VERSION,
        target_version,
        &state_file,
        expected_team_id.as_deref(),
    );

    match spawn_detached_shell(&updater_script) {
        Ok(child_pid) => {
            record_installing_status(
                target_version,
                "dmg",
                Some(&staging_dir),
                None,
                Some(child_pid),
            );
        }
        Err(e) => {
            let _ = Command::new("hdiutil")
                .args(["detach", &mount_dir.to_string_lossy(), "-force", "-quiet"])
                .status();
            let _ = std::fs::remove_dir_all(&staging_dir);
            record_update_transaction_state(
                "failed",
                target_version,
                "dmg",
                format!("Failed to launch macOS updater: {e}"),
                None,
                None,
                None,
            );
            return Err(e);
        }
    }
    prepare_for_updater_exit(app);
    tokio::time::sleep(Duration::from_millis(280)).await;
    std::process::exit(0);
}

async fn update_linux_deb_and_relaunch(
    app: &AppHandle,
    tag_name: &str,
    on_progress: &Channel<AppUpdateProgress>,
) -> Result<(), String> {
    let deb_asset = if std::env::consts::ARCH == "aarch64" {
        "Orbit-Linux-arm64.deb"
    } else {
        "Orbit-Linux-x64.deb"
    };

    let staging_dir = create_private_update_staging_dir()?;
    let my_pid = std::process::id();
    let deb_path = staging_dir.join("installer.deb");

    if let Err(e) = download_with_progress(tag_name, deb_asset, &deb_path, on_progress).await {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(e);
    }

    emit_progress(
        on_progress,
        0.90,
        "Extracting and verifying Linux package…",
        false,
    );
    let stage_dir = match create_private_subdir(&staging_dir, "stage") {
        Ok(dir) => dir,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&staging_dir);
            return Err(e);
        }
    };

    let extract_out = tokio::process::Command::new("dpkg-deb")
        .args([
            "-x",
            &deb_path.to_string_lossy(),
            &stage_dir.to_string_lossy(),
        ])
        .output()
        .await
        .map_err(|e| {
            let _ = std::fs::remove_dir_all(&staging_dir);
            format!("Failed to invoke dpkg-deb: {e}")
        })?;
    if !extract_out.status.success() {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(format!(
            "Failed to extract .deb package: {}",
            String::from_utf8_lossy(&extract_out.stderr).trim()
        ));
    }

    let extracted_bin = stage_dir.join("usr/bin/orbit-desktop");
    if !extracted_bin.is_file() {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err("usr/bin/orbit-desktop was not found inside the downloaded package".into());
    }

    let cur_exe =
        std::env::current_exe().unwrap_or_else(|_| PathBuf::from("/usr/bin/orbit-desktop"));
    emit_progress(
        on_progress,
        0.98,
        "Installing update and restarting Orbit…",
        true,
    );

    let sq_deb = shell_single_quote(&deb_path.to_string_lossy());
    let sq_stage = shell_single_quote(&stage_dir.to_string_lossy());
    let sq_staging = shell_single_quote(&staging_dir.to_string_lossy());
    let sq_extracted = shell_single_quote(&extracted_bin.to_string_lossy());
    let sq_cur_exe = shell_single_quote(&cur_exe.to_string_lossy());

    let updater_script = format!(
        "(
          for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
            kill -0 {my_pid} 2>/dev/null || break
            sleep 0.25
          done
          DEST={sq_cur_exe}
          LAUNCH_TARGET=\"$DEST\"
          IS_USER_LOCAL=0
          case \"$DEST\" in
            \"$HOME\"/*) IS_USER_LOCAL=1 ;;
          esac
          if [ \"$IS_USER_LOCAL\" = 1 ] && ( [ -w \"$DEST\" ] || [ -w \"$(dirname \"$DEST\")\" ] ); then
            TMP_DEST=\"$DEST.new.$$\"
            cp -f {sq_extracted} \"$TMP_DEST\" && chmod 755 \"$TMP_DEST\" && mv -f \"$TMP_DEST\" \"$DEST\"
            WRAPPER=\"$(dirname \"$(dirname \"$DEST\")\")/orbit-desktop\"
            if [ -x \"$WRAPPER\" ] && [ \"$WRAPPER\" != \"$DEST\" ]; then
              LAUNCH_TARGET=\"$WRAPPER\"
            fi
          elif sudo -n dpkg -i {sq_deb} >/dev/null 2>&1; then
            DEST=/usr/bin/orbit-desktop
            LAUNCH_TARGET=\"$DEST\"
          elif [ -w \"$DEST\" ] || [ -w \"$(dirname \"$DEST\")\" ]; then
            TMP_DEST=\"$DEST.new.$$\"
            cp -f {sq_extracted} \"$TMP_DEST\" && chmod 755 \"$TMP_DEST\" && mv -f \"$TMP_DEST\" \"$DEST\"
          else
            mkdir -p \"$HOME/.local/bin\"
            DEST=\"$HOME/.local/bin/orbit-desktop\"
            TMP_DEST=\"$DEST.new.$$\"
            cp -f {sq_extracted} \"$TMP_DEST\" && chmod 755 \"$TMP_DEST\" && mv -f \"$TMP_DEST\" \"$DEST\"
            LAUNCH_TARGET=\"$DEST\"
          fi
          if [ -x {sq_stage}/usr/bin/orbit ] && [ -d \"$HOME/.orbit\" ]; then
            UNIT=\"$HOME/.config/systemd/user/orbit-daemon.service\"
            if [ ! -f \"$UNIT\" ] || ! grep -q '/target/debug/' \"$UNIT\" 2>/dev/null; then
              mkdir -p \"$HOME/.local/bin\"
              TMP_ORBIT=\"$HOME/.local/bin/orbit.new.$$\"
              if cp -f {sq_stage}/usr/bin/orbit \"$TMP_ORBIT\" && chmod 755 \"$TMP_ORBIT\" && mv -f \"$TMP_ORBIT\" \"$HOME/.local/bin/orbit\"; then
                \"$HOME/.local/bin/orbit\" daemon up >/dev/null 2>&1 || true
              else
                rm -f \"$TMP_ORBIT\"
              fi
            fi
          fi
          rm -rf {sq_staging}
          MALLOC_ARENA_MAX=\"${{MALLOC_ARENA_MAX:-2}}\" nohup \"$LAUNCH_TARGET\" >/dev/null 2>&1 &
        ) >/dev/null 2>&1 &"
    );

    let target_version = tag_name.trim_start_matches(['v', 'V']);
    record_installing_status(target_version, "deb", Some(&staging_dir), None, None);
    match spawn_detached_shell(&updater_script) {
        Ok(child_pid) => {
            record_installing_status(
                target_version,
                "deb",
                Some(&staging_dir),
                None,
                Some(child_pid),
            );
        }
        Err(e) => {
            let _ = std::fs::remove_dir_all(&staging_dir);
            record_update_transaction_state(
                "failed",
                target_version,
                "deb",
                format!("Failed to launch Linux updater: {e}"),
                None,
                None,
                None,
            );
            return Err(e);
        }
    }
    prepare_for_updater_exit(app);
    tokio::time::sleep(Duration::from_millis(280)).await;
    std::process::exit(0);
}

fn parse_orbit_cli_version(stdout: &str) -> Option<String> {
    for line in stdout.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("orbit ") {
            let token = rest.split_whitespace().next().unwrap_or("").trim();
            if !token.is_empty() {
                return Some(token.trim_start_matches(['v', 'V']).to_string());
            }
        }
    }
    None
}

async fn probe_orbit_binary_version(bin: &Path) -> Option<String> {
    if !bin.is_file() {
        return None;
    }
    let mut cmd = tokio::process::Command::new(bin);
    cmd.arg("--version");
    #[cfg(windows)]
    cmd.creation_flags(0x0800_0000);
    let out = cmd.output().await.ok()?;
    if !out.status.success() {
        return None;
    }
    parse_orbit_cli_version(&String::from_utf8_lossy(&out.stdout))
}

pub(crate) fn resolve_user_home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        std::env::var_os("USERPROFILE")
            .filter(|v| !v.is_empty())
            .or_else(|| std::env::var_os("HOME").filter(|v| !v.is_empty()))
            .map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
            .map(PathBuf::from)
    }
}

pub fn is_dev_daemon_config_text(content: &str) -> bool {
    let normalized = content.replace('\\', "/").to_ascii_lowercase();
    normalized.contains("/target/debug/")
}

/// Decodes `schtasks.exe` / Windows CLI output that may be UTF-16LE (with or without BOM) or UTF-8.
#[cfg(any(target_os = "windows", test))]
pub fn decode_windows_cli_output(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xFF, 0xFE]) || bytes.contains(&0) {
        let slice = bytes.strip_prefix(&[0xFF, 0xFE]).unwrap_or(bytes);
        let units: Vec<u16> = slice
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u16::from_le_bytes([c[0], c[1]]))
            .collect();
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(bytes).into_owned()
    }
}

/// Extracts all Orbit scheduled task names (`Orbit-Daemon-{sid}-{home_hash}` and legacy `OrbitDaemon`)
/// from `schtasks.exe /Query /FO CSV /NH` output.
#[cfg(any(target_os = "windows", test))]
pub fn extract_orbit_scheduled_task_names(csv_output: &str) -> Vec<String> {
    let mut names = Vec::new();
    for line in csv_output.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix('"') else {
            continue;
        };
        let Some((first_col, _)) = rest.split_once('"') else {
            continue;
        };
        let clean = first_col.trim().trim_start_matches('\\');
        let lower = clean.to_ascii_lowercase();
        let is_orbit_task = lower == "orbitdaemon" || lower.starts_with("orbit-daemon-");
        if is_orbit_task
            && !names
                .iter()
                .any(|existing: &String| existing.eq_ignore_ascii_case(clean))
        {
            names.push(clean.to_string());
        }
    }
    names
}

/// Structured JSON output from `orbit daemon windows-lifecycle status --install-dir <dir>`.
#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowsLifecycleStatus {
    pub has_supervisor: bool,
    pub has_live_daemon: bool,
    pub is_dev: bool,
    #[serde(default)]
    pub scm_matches_install_dir: bool,
    #[serde(default)]
    pub requires_elevation_for_install_dir: bool,
}

/// Parses structured JSON output from `orbit daemon windows-lifecycle status`.
#[cfg(any(target_os = "windows", test))]
pub fn parse_windows_lifecycle_status_json(stdout: &str) -> Option<WindowsLifecycleStatus> {
    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return None;
    }
    serde_json::from_str::<WindowsLifecycleStatus>(trimmed).ok()
}

/// Parses output from `orbit daemon windows-lifecycle dev-check` (legacy fallback).
#[cfg(any(target_os = "windows", test))]
pub fn parse_windows_dev_check_output(stdout: &str) -> Option<bool> {
    if let Some(status) = parse_windows_lifecycle_status_json(stdout) {
        return Some(status.is_dev);
    }
    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return None;
    }
    if is_dev_daemon_config_text(trimmed) {
        return Some(true);
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower == "true"
        || lower == "dev"
        || lower.contains("\"is_dev\":true")
        || lower.contains("\"is_dev\": true")
    {
        return Some(true);
    }
    if lower == "false"
        || lower == "prod"
        || lower == "release"
        || lower.contains("\"is_dev\":false")
        || lower.contains("\"is_dev\": false")
    {
        return Some(false);
    }
    None
}

/// Evaluates whether a Windows relaunch leaves a live matching Desktop process able to
/// run startup transaction verification. Even exit code `0` must fail unless another live
/// matching Desktop instance actually took ownership (preventing stuck `verifying` states).
#[cfg(test)]
pub fn windows_relaunch_has_live_verifier(
    launched_exited: bool,
    exit_code: Option<i32>,
    surviving_matching_processes: usize,
) -> bool {
    if !launched_exited {
        return true;
    }
    exit_code == Some(0) && surviving_matching_processes > 0
}

/// Parses a Windows command line into tokens following Win32 `CommandLineToArgvW` quoting rules.
#[cfg(any(target_os = "windows", test))]
pub fn tokenize_windows_command_line(input: &str) -> Vec<String> {
    let chars: Vec<char> = input.chars().collect();
    let len = chars.len();
    let mut tokens = Vec::new();
    let mut i = 0usize;
    while i < len {
        while i < len && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }
        let mut token = String::new();
        let mut in_quotes = false;
        while i < len {
            let c = chars[i];
            if !in_quotes && c.is_whitespace() {
                break;
            }
            if c == '\\' {
                let mut slashes = 0usize;
                while i < len && chars[i] == '\\' {
                    slashes += 1;
                    i += 1;
                }
                if i < len && chars[i] == '"' {
                    token.extend(std::iter::repeat_n('\\', slashes / 2));
                    if slashes % 2 == 1 {
                        token.push('"');
                    } else {
                        in_quotes = !in_quotes;
                    }
                    i += 1;
                } else {
                    token.extend(std::iter::repeat_n('\\', slashes));
                }
            } else if c == '"' {
                in_quotes = !in_quotes;
                i += 1;
            } else {
                token.push(c);
                i += 1;
            }
        }
        tokens.push(token);
    }
    tokens
}

#[cfg(any(target_os = "windows", test))]
fn windows_token_basename_lower(token: &str) -> String {
    let trimmed = token.trim().trim_matches('"');
    trimmed
        .rsplit(['\\', '/'])
        .next()
        .unwrap_or(trimmed)
        .to_ascii_lowercase()
}

#[cfg(any(target_os = "windows", test))]
fn is_orbit_exe_token(token: &str) -> bool {
    matches!(
        windows_token_basename_lower(token).as_str(),
        "orbit" | "orbit.exe"
    )
}

#[cfg(any(target_os = "windows", test))]
fn is_conhost_exe_token(token: &str) -> bool {
    matches!(
        windows_token_basename_lower(token).as_str(),
        "conhost" | "conhost.exe"
    )
}

/// Token-based CLI grammar matcher matching `crates/orbit-cli/src/service/windows.rs:daemon_execution`.
/// Skips a leading `orbit`/`conhost` executable token and optional `--headless <orbit.exe>` wrapper,
/// consumes recognized global options (`--home`, `--server`, `--json`, `--via-relay`), requires exact `daemon` or `service-run daemon` execution role, allows
/// daemon runtime options (`--listen`, `--serve-web`, `--relay`), and rejects ALL management verbs
/// (`up`, `down`, `status`, `restart`, `windows-lifecycle`, etc.) regardless of intervening flags.
#[cfg(any(target_os = "windows", test))]
pub fn is_daemon_role_command_line(cmdline: &str) -> bool {
    let tokens = tokenize_windows_command_line(cmdline);
    if tokens.is_empty() {
        return false;
    }
    let mut idx = 0usize;
    if is_conhost_exe_token(&tokens[0]) {
        idx += 1;
        if !tokens
            .get(idx)
            .is_some_and(|t| t.eq_ignore_ascii_case("--headless"))
        {
            return false;
        }
        idx += 1;
        if !tokens.get(idx).is_some_and(|t| is_orbit_exe_token(t)) {
            return false;
        }
        idx += 1;
    } else if is_orbit_exe_token(&tokens[0]) {
        idx += 1;
        if tokens
            .get(idx)
            .is_some_and(|t| t.eq_ignore_ascii_case("--headless"))
        {
            idx += 1;
            if !tokens.get(idx).is_some_and(|t| is_orbit_exe_token(t)) {
                return false;
            }
            idx += 1;
        }
    } else if tokens[0].eq_ignore_ascii_case("--headless") {
        idx += 1;
        if !tokens.get(idx).is_some_and(|t| is_orbit_exe_token(t)) {
            return false;
        }
        idx += 1;
    }

    let mut daemon = false;
    let mut service = false;
    let mut iter = tokens[idx..].iter();
    while let Some(arg) = iter.next() {
        let flag = arg.as_str();
        match flag {
            "--home" | "--server" => {
                if iter.next().is_none() {
                    return false;
                }
            }
            "--json" | "--via-relay" => {}
            _ if flag.starts_with("--home=") || flag.starts_with("--server=") => {}
            "service-run" if !service && !daemon => service = true,
            "daemon" if !daemon => daemon = true,
            "--listen" | "--serve-web" | "--relay" if daemon && !service => {
                if iter.next().is_none() {
                    return false;
                }
            }
            _ if daemon
                && !service
                && (flag.starts_with("--listen=")
                    || flag.starts_with("--serve-web=")
                    || flag.starts_with("--relay=")) => {}
            _ => return false,
        }
    }
    daemon
}

#[cfg(any(target_os = "windows", test))]
fn unescape_xml_entities(text: &str) -> String {
    text.replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

#[cfg(any(target_os = "windows", test))]
fn extract_xml_tag_value(xml: &str, tag: &str) -> Option<String> {
    let lower = xml.to_ascii_lowercase();
    let open = format!("<{}>", tag.to_ascii_lowercase());
    let close = format!("</{}>", tag.to_ascii_lowercase());
    let start = lower.find(&open)? + open.len();
    let end_rel = lower[start..].find(&close)?;
    Some(unescape_xml_entities(xml[start..start + end_rel].trim()))
}

/// Verifies `config_text` (`sc.exe qc`, Task Scheduler XML, or a raw CLI command line) runs
/// the exact daemon execution role (NOT management subcommands like `daemon --json status`
/// or `daemon up/down/status/restart/windows-lifecycle`, and NOT `service-run relay`).
#[cfg(any(target_os = "windows", test))]
pub fn windows_supervisor_config_matches_daemon_role(config_text: &str) -> bool {
    let xml_cmd = extract_xml_tag_value(config_text, "Command");
    let xml_args = extract_xml_tag_value(config_text, "Arguments");
    if xml_cmd.is_some() || xml_args.is_some() {
        let cmd_str = xml_cmd.unwrap_or_default();
        let args_str = xml_args.unwrap_or_default();
        if !cmd_str.is_empty() {
            if is_conhost_exe_token(&cmd_str) {
                return is_daemon_role_command_line(&args_str);
            }
            let clean_cmd = cmd_str.trim().trim_matches('"');
            let combined = if args_str.is_empty() {
                format!("\"{clean_cmd}\"")
            } else {
                format!("\"{clean_cmd}\" {args_str}")
            };
            return is_daemon_role_command_line(&combined);
        }
        return is_daemon_role_command_line(&args_str);
    }

    for line in config_text.lines() {
        let trimmed = line.trim();
        if trimmed.to_ascii_uppercase().starts_with("BINARY_PATH_NAME")
            && let Some((_, rest)) = trimmed.split_once(':')
        {
            return is_daemon_role_command_line(rest.trim());
        }
    }

    is_daemon_role_command_line(&unescape_xml_entities(config_text))
}

/// Verifies Task Scheduler XML `<Principals>...<UserId>` matches `expected_sid` (case-insensitive).
#[cfg(any(target_os = "windows", test))]
pub fn windows_task_xml_matches_sid(
    xml: &str,
    task_name: Option<&str>,
    expected_sid: &str,
) -> bool {
    let sid_clean = expected_sid.trim();
    if sid_clean.is_empty() {
        return false;
    }
    if let Some(name) = task_name {
        let lower = name.trim().to_ascii_lowercase();
        if let Some(after_prefix) = lower.strip_prefix("orbit-daemon-")
            && let Some((task_sid, _hash)) = after_prefix.rsplit_once('-')
            && !task_sid.eq_ignore_ascii_case(sid_clean)
        {
            return false;
        }
    }
    let lower = xml.to_ascii_lowercase();
    let Some(p_start) = lower.find("<principals") else {
        return false;
    };
    let Some(p_end_rel) = lower[p_start..].find("</principals>") else {
        return false;
    };
    let principals = &xml[p_start..p_start + p_end_rel];
    let principals_lower = principals.to_ascii_lowercase();
    let Some(u_open) = principals_lower.find("<userid>") else {
        return false;
    };
    let after_open = u_open + "<userid>".len();
    let Some(u_close_rel) = principals_lower[after_open..].find("</userid>") else {
        return false;
    };
    let task_sid = principals[after_open..after_open + u_close_rel].trim();
    task_sid.eq_ignore_ascii_case(sid_clean)
}

/// Normalizes a Windows path for case-insensitive comparison across `/` vs `\` and `\\?\` prefixes.
#[cfg(any(target_os = "windows", test))]
pub fn normalize_windows_home_path(raw: &str) -> String {
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'');
    let without_verbatim = if let Some(unc) = trimmed
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| trimmed.strip_prefix(r"\\?\unc\"))
    {
        format!(r"\\{unc}")
    } else if let Some(rest) = trimmed.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        trimmed.to_string()
    };
    let slashed = without_verbatim.replace('/', "\\");
    let stripped = slashed.trim_end_matches('\\');
    if stripped.len() == 2 && stripped.ends_with(':') {
        format!("{stripped}\\").to_ascii_lowercase()
    } else {
        stripped.to_ascii_lowercase()
    }
}

/// Computes the 16-hex-char Orbit home hash matching `crates/orbit-cli/src/service/windows.rs`.
#[cfg(any(target_os = "windows", test))]
pub fn windows_orbit_home_hash(home_path: &str) -> String {
    let norm = normalize_windows_home_path(home_path);
    let digest = orbit_crypto::sha256_hex_bytes(norm.as_bytes());
    digest[..16].to_string()
}

/// Extracts an explicit `--home` argument value from `sc.exe qc` or Task Scheduler XML text.
#[cfg(any(target_os = "windows", test))]
pub fn extract_home_arg_from_command_text(text: &str) -> Option<String> {
    let unescaped = text
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&");
    let lower = unescaped.to_ascii_lowercase();
    let mut search_start = 0usize;
    while let Some(rel_idx) = lower[search_start..].find("--home") {
        let idx = search_start + rel_idx;
        let before_ok = idx == 0
            || unescaped[..idx]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_whitespace() || c == '>' || c == '"' || c == '\'');
        let after_flag = idx + "--home".len();
        search_start = after_flag;
        if !before_ok {
            continue;
        }
        let rest = &unescaped[after_flag..];
        let val_start = if let Some(after_eq) = rest.strip_prefix('=') {
            after_eq
        } else if rest.chars().next().is_some_and(char::is_whitespace) {
            rest.trim_start()
        } else {
            continue;
        };
        if let Some(quoted) = val_start.strip_prefix('"') {
            if let Some((value, _)) = quoted.split_once('"')
                && !value.is_empty()
            {
                return Some(value.to_string());
            }
        } else if let Some(quoted) = val_start.strip_prefix('\'') {
            if let Some((value, _)) = quoted.split_once('\'')
                && !value.is_empty()
            {
                return Some(value.to_string());
            }
        } else {
            let value: String = val_start
                .chars()
                .take_while(|c| !c.is_whitespace() && *c != '<' && *c != '>')
                .collect();
            if !value.is_empty() {
                return Some(value);
            }
        }
    }
    None
}

/// Returns `true` iff `config_text` (and optional `task_name`) belongs to `target_home`,
/// preventing another Orbit home's dev task or supervisor from affecting this home.
#[cfg(any(target_os = "windows", test))]
pub fn windows_supervisor_config_matches_home(
    config_text: &str,
    task_name: Option<&str>,
    target_home: &str,
    user_profile: Option<&str>,
) -> bool {
    let target_norm = normalize_windows_home_path(target_home);
    if target_norm.is_empty() {
        return false;
    }
    if let Some(explicit_home) = extract_home_arg_from_command_text(config_text) {
        return normalize_windows_home_path(&explicit_home) == target_norm;
    }
    if let Some(name) = task_name {
        let lower = name.trim().to_ascii_lowercase();
        if let Some(after_prefix) = lower.strip_prefix("orbit-daemon-")
            && let Some((_, hash)) = after_prefix.rsplit_once('-')
            && hash.len() == 16
            && hash.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return hash == windows_orbit_home_hash(&target_norm);
        }
    }
    user_profile
        .filter(|p| !p.trim().is_empty())
        .map(|profile| {
            let default_home = format!("{}\\.orbit", profile.trim().trim_end_matches(['\\', '/']));
            normalize_windows_home_path(&default_home)
        })
        .is_some_and(|default_norm| target_norm == default_norm)
}

#[cfg(target_os = "windows")]
fn current_windows_user_sid() -> Option<String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let out = Command::new("whoami.exe")
        .args(["/user", "/fo", "csv", "/nh"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = decode_windows_cli_output(&out.stdout);
    let line = text.lines().find(|l| !l.trim().is_empty())?.trim();
    let (_, after_first) = line.strip_prefix('"')?.split_once("\",\"")?;
    let sid = after_first.trim_end_matches('"').trim();
    (!sid.is_empty()).then(|| sid.to_string())
}

#[cfg(target_os = "windows")]
fn scm_service_matches_owner_sid(svc_name: &str, expected_sid: &str) -> bool {
    use winreg::RegKey;
    use winreg::enums::HKEY_LOCAL_MACHINE;
    let subkey = format!(r"SYSTEM\CurrentControlSet\Services\{svc_name}");
    let Ok(key) = RegKey::predef(HKEY_LOCAL_MACHINE).open_subkey(&subkey) else {
        return false;
    };
    key.get_value::<String, _>("OrbitOwnerSid")
        .is_ok_and(|owner| owner.trim().eq_ignore_ascii_case(expected_sid))
}

#[cfg(target_os = "windows")]
fn is_windows_dev_daemon_configured() -> bool {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    // 1. Prefer structured native CLI `windows-lifecycle status` (honoring ORBIT_HOME & install-dir).
    let mut cli_candidates: Vec<PathBuf> = Vec::new();
    if let Some(sidecar) = bundled_orbit_sidecar_path() {
        cli_candidates.push(sidecar);
    }
    let user_profile = resolve_user_home_dir().map(|p| p.to_string_lossy().into_owned());
    if let Some(home) = resolve_user_home_dir() {
        let standalone = home.join(".local").join("bin").join("orbit.exe");
        if standalone.is_file() {
            cli_candidates.push(standalone);
        }
    }
    let orbit_home =
        resolve_orbit_home_dir().or_else(|| resolve_user_home_dir().map(|h| h.join(".orbit")));
    let inst_dir = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(Path::to_path_buf));

    for cli in &cli_candidates {
        let mut status_cmd = Command::new(cli);
        if let Some(ref home) = orbit_home {
            status_cmd.arg("--home").arg(home);
        }
        status_cmd.args(["daemon", "windows-lifecycle", "status"]);
        if let Some(ref dir) = inst_dir {
            status_cmd.arg("--install-dir").arg(dir);
        }
        if let Ok(out) = status_cmd
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            && out.status.success()
        {
            let stdout = decode_windows_cli_output(&out.stdout);
            if let Some(status) = parse_windows_lifecycle_status_json(&stdout) {
                return status.is_dev;
            }
        }
    }

    // 2. Older-CLI compatibility: try legacy `windows-lifecycle dev-check`.
    for cli in &cli_candidates {
        let mut cmd = Command::new(cli);
        if let Some(ref home) = orbit_home {
            cmd.arg("--home").arg(home);
        }
        if let Ok(out) = cmd
            .args(["daemon", "windows-lifecycle", "dev-check"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            && out.status.success()
        {
            let stdout = decode_windows_cli_output(&out.stdout);
            if let Some(is_dev) = parse_windows_dev_check_output(&stdout) {
                return is_dev;
            }
        }
    }

    let Some(target_home_path) = orbit_home else {
        return false;
    };
    let canonical_target_home = std::fs::canonicalize(&target_home_path)
        .unwrap_or(target_home_path)
        .to_string_lossy()
        .into_owned();
    let Some(current_sid) = current_windows_user_sid() else {
        return false;
    };

    // 3. Fallback when native lifecycle CLI is unavailable: strictly scope by current user SID +
    //    canonical ORBIT_HOME + exact daemon execution role (excluding management subcommands).
    for svc_name in ["orbit-daemon", "OrbitDaemon"] {
        if !scm_service_matches_owner_sid(svc_name, &current_sid) {
            continue;
        }
        if let Ok(out) = Command::new("sc.exe")
            .args(["qc", svc_name])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            && out.status.success()
        {
            let stdout = decode_windows_cli_output(&out.stdout);
            if windows_supervisor_config_matches_home(
                &stdout,
                None,
                &canonical_target_home,
                user_profile.as_deref(),
            ) && windows_supervisor_config_matches_daemon_role(&stdout)
                && is_dev_daemon_config_text(&stdout)
            {
                return true;
            }
        }
    }

    let mut task_names: Vec<String> = Vec::new();
    if let Ok(list_out) = Command::new("schtasks.exe")
        .args(["/Query", "/FO", "CSV", "/NH"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        && list_out.status.success()
    {
        let csv = decode_windows_cli_output(&list_out.stdout);
        task_names = extract_orbit_scheduled_task_names(&csv);
    }
    for task_name in task_names {
        if let Ok(out) = Command::new("schtasks.exe")
            .args(["/Query", "/TN", &task_name, "/XML"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            && out.status.success()
        {
            let xml = decode_windows_cli_output(&out.stdout);
            if windows_task_xml_matches_sid(&xml, Some(&task_name), &current_sid)
                && windows_supervisor_config_matches_home(
                    &xml,
                    Some(&task_name),
                    &canonical_target_home,
                    user_profile.as_deref(),
                )
                && windows_supervisor_config_matches_daemon_role(&xml)
                && is_dev_daemon_config_text(&xml)
            {
                return true;
            }
        }
    }
    false
}

fn is_dev_daemon_configured() -> bool {
    #[cfg(target_os = "windows")]
    if is_windows_dev_daemon_configured() {
        return true;
    }

    let Some(home) = resolve_user_home_dir() else {
        return false;
    };
    let supervisor_files = [
        home.join("Library/LaunchAgents/dev.orbit.daemon.plist"),
        home.join(".config/systemd/user/orbit-daemon.service"),
    ];
    for file in supervisor_files {
        if let Ok(content) = std::fs::read_to_string(&file)
            && is_dev_daemon_config_text(&content)
        {
            return true;
        }
    }
    false
}

fn bundled_orbit_sidecar_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    let candidate = dir.join(exe_name);
    if candidate.is_file() {
        return Some(candidate);
    }
    None
}

fn orbit_cli_release_asset_name_for(os: &str, arch: &str) -> Result<&'static str, String> {
    match (os, arch) {
        ("macos", "aarch64") => Ok("orbit-cli-macos-arm64"),
        ("linux", "x86_64") => Ok("orbit-cli-linux-x64"),
        ("linux", "aarch64") => Ok("orbit-cli-linux-arm64"),
        ("windows", "x86_64") => Ok("orbit-windows-x86_64.exe"),
        ("windows", "aarch64") => Ok("orbit-windows-aarch64.exe"),
        (os, arch) => Err(format!(
            "Unsupported platform for local daemon sync: {os}/{arch}"
        )),
    }
}

fn orbit_cli_release_asset_name() -> Result<&'static str, String> {
    orbit_cli_release_asset_name_for(std::env::consts::OS, std::env::consts::ARCH)
}

static LOCAL_DAEMON_SYNC_LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> =
    std::sync::OnceLock::new();
static LOCAL_DAEMON_TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

fn next_unique_temp_suffix() -> String {
    let seq = LOCAL_DAEMON_TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("{}.{seq}", std::process::id())
}

fn replace_executable_safely(tmp: &Path, dst: &Path) -> std::io::Result<()> {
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

fn atomic_install_executable(src: &Path, dst: &Path) -> Result<(), String> {
    if let Some(parent) = dst.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create {}: {e}", parent.display()))?;
    }
    let tmp = dst.with_extension(format!("new.{}", next_unique_temp_suffix()));
    if let Err(e) = std::fs::copy(src, &tmp) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("Failed to stage {}: {e}", tmp.display()));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(e) = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755)) {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("Failed to chmod {}: {e}", tmp.display()));
        }
    }
    if let Err(e) = replace_executable_safely(&tmp, dst) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("Failed to replace {}: {e}", dst.display()));
    }
    Ok(())
}

/// Install or upgrade the bundled `orbit` CLI sidecar into `~/.local/bin/orbit`, strictly
/// respecting SemVer never-downgrade and dev-daemon guards so an outdated binary is refreshed
/// while a newer manually installed binary or dev LaunchAgent is never overwritten.
pub fn ensure_bundled_sidecar_installed() -> Result<(), String> {
    let Some(home) = resolve_user_home_dir() else {
        return Ok(());
    };
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    let install_path = home.join(".local/bin").join(exe_name);
    let Some(sidecar) = bundled_orbit_sidecar_path() else {
        return Ok(());
    };
    if install_path.is_file() {
        if cfg!(debug_assertions) || orbit_client_core::local_daemon::is_dev_daemon_configured() {
            return Ok(());
        }
        let probe_sync = |path: &Path| -> Option<String> {
            let mut cmd = std::process::Command::new(path);
            cmd.arg("--version");
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                cmd.creation_flags(0x0800_0000);
            }
            let out = cmd.output().ok()?;
            if !out.status.success() {
                return None;
            }
            orbit_client_core::local_daemon::parse_orbit_version_output(&String::from_utf8_lossy(
                &out.stdout,
            ))
        };
        let sidecar_ver = probe_sync(&sidecar);
        let installed_ver = probe_sync(&install_path);
        let should_upgrade = match (sidecar_ver.as_deref(), installed_ver.as_deref()) {
            (Some(sv), cur) => {
                orbit_client_core::local_daemon::should_install_sidecar(sv, cur, false)
            }
            (None, _) => false,
        };
        if !should_upgrade {
            return Ok(());
        }
    }
    atomic_install_executable(&sidecar, &install_path)?;
    Ok(())
}

fn gzip_staging_path(dst_tmp: &Path) -> PathBuf {
    let mut os = dst_tmp.as_os_str().to_os_string();
    os.push(".gz");
    PathBuf::from(os)
}

enum CliStreamDownload {
    Downloaded(String),
    NotFound,
}

async fn stream_cli_asset_with_retries(
    client: &reqwest::Client,
    url: &str,
    dst_path: &Path,
) -> Result<CliStreamDownload, String> {
    let mut last_err = format!("Failed to download {url}");
    for attempt in 1..=CLI_DOWNLOAD_MAX_ATTEMPTS {
        let _ = tokio::fs::remove_file(dst_path).await;
        let attempt_res: Result<CliStreamDownload, String> =
            tokio::time::timeout(CLI_DOWNLOAD_TOTAL_TIMEOUT, async {
                let resp = client
                    .get(url)
                    .send()
                    .await
                    .map_err(|e| format!("Network error fetching {url}: {e}"))?;
                let status = resp.status();
                if status == reqwest::StatusCode::NOT_FOUND {
                    return Ok(CliStreamDownload::NotFound);
                }
                if !status.is_success() {
                    return Err(format!("HTTP {status} fetching {url}"));
                }

                let mut file = tokio::fs::File::create(dst_path)
                    .await
                    .map_err(|e| format!("Failed to create temp binary: {e}"))?;
                let mut hasher = orbit_crypto::Sha256Hasher::new();
                let mut stream = resp.bytes_stream();
                let mut received: u64 = 0;

                loop {
                    let next_chunk = tokio::time::timeout(
                        RELEASE_DOWNLOAD_READ_TIMEOUT,
                        stream.next(),
                    )
                    .await
                    .map_err(|_| {
                        format!(
                            "Download stalled for {}s fetching {url} (received {received} bytes)",
                            RELEASE_DOWNLOAD_READ_TIMEOUT.as_secs()
                        )
                    })?;
                    match next_chunk {
                        Some(Ok(bytes)) => {
                            received = received.saturating_add(bytes.len() as u64);
                            hasher.update(&bytes);
                            file.write_all(&bytes)
                                .await
                                .map_err(|e| format!("Failed to write binary: {e}"))?;
                        }
                        Some(Err(e)) => {
                            return Err(format!("Download interrupted: {e}"));
                        }
                        None => break,
                    }
                }
                file.flush()
                    .await
                    .map_err(|e| format!("Failed to flush binary: {e}"))?;
                drop(file);
                Ok(CliStreamDownload::Downloaded(hasher.finalize_hex()))
            })
            .await
            .map_err(|_| {
                format!(
                    "Download exceeded {}s total timeout fetching {url}",
                    CLI_DOWNLOAD_TOTAL_TIMEOUT.as_secs()
                )
            })?;

        match attempt_res {
            Ok(outcome) => return Ok(outcome),
            Err(err) => {
                let _ = tokio::fs::remove_file(dst_path).await;
                let non_retryable_client_http = err.starts_with("HTTP 4")
                    && !err.starts_with("HTTP 408")
                    && !err.starts_with("HTTP 429");
                if non_retryable_client_http || attempt == CLI_DOWNLOAD_MAX_ATTEMPTS {
                    return Err(err);
                }
                last_err = err;
                tokio::time::sleep(Duration::from_secs(attempt as u64)).await;
            }
        }
    }
    Err(last_err)
}

fn decompress_gzip_cli_and_hash(gz_path: &Path, dst_path: &Path) -> Result<String, String> {
    use std::io::{Read, Write};

    let gz_file = std::fs::File::open(gz_path)
        .map_err(|e| format!("Failed to open gzip CLI archive: {e}"))?;
    let mut decoder = flate2::read::GzDecoder::new(gz_file);
    let mut dst_file = std::fs::File::create(dst_path)
        .map_err(|e| format!("Failed to create decompressed CLI binary: {e}"))?;
    let mut hasher = orbit_crypto::Sha256Hasher::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total_written: u64 = 0;

    loop {
        let n = decoder
            .read(&mut buf)
            .map_err(|e| format!("Failed to decompress gzip CLI binary: {e}"))?;
        if n == 0 {
            break;
        }
        total_written = total_written.saturating_add(n as u64);
        if total_written > MAX_DECOMPRESSED_CLI_BYTES {
            return Err(format!(
                "Decompressed CLI binary exceeded safety limit ({MAX_DECOMPRESSED_CLI_BYTES} bytes)"
            ));
        }
        hasher.update(&buf[..n]);
        dst_file
            .write_all(&buf[..n])
            .map_err(|e| format!("Failed to write decompressed CLI binary: {e}"))?;
    }
    dst_file
        .flush()
        .map_err(|e| format!("Failed to flush decompressed CLI binary: {e}"))?;
    Ok(hasher.finalize_hex())
}

async fn download_cli_from_release_base(
    client: &reqwest::Client,
    release_base_url: &str,
    asset: &str,
    dst_tmp: &Path,
) -> Result<Option<String>, String> {
    let base = release_base_url.trim_end_matches('/');
    let sums_url = format!("{base}/{}", orbit_crypto::SHA256SUMS_FILENAME);
    let asset_url = format!("{base}/{asset}");

    // Probe whether this release tag exists before failing; never ignore SHA-256 errors
    // once a release tag is present.
    let sums_resp = match client
        .get(&sums_url)
        .timeout(RELEASE_MANIFEST_TIMEOUT)
        .send()
        .await
    {
        Ok(resp) if resp.status() == reqwest::StatusCode::NOT_FOUND => {
            return Ok(None);
        }
        Ok(resp) if !resp.status().is_success() => {
            return Err(format!(
                "Failed to fetch release checksums {sums_url} (HTTP {}); refusing unverified daemon sync",
                resp.status()
            ));
        }
        Ok(resp) => resp,
        Err(e) => {
            return Err(format!("Network error fetching {sums_url}: {e}"));
        }
    };

    let sums_text = tokio::time::timeout(RELEASE_MANIFEST_TIMEOUT, sums_resp.text())
        .await
        .map_err(|_| format!("Timed out reading {sums_url}"))?
        .map_err(|e| format!("Failed to read {sums_url}: {e}"))?;
    let expected_sha256 = orbit_crypto::find_expected_sha256(&sums_text, asset)
        .map_err(|e| format!("Release checksum manifest {sums_url} rejected `{asset}`: {e}"))?;

    let gz_asset = format!("{asset}.gz");
    let expected_gz_sha256 = orbit_crypto::find_expected_sha256(&sums_text, &gz_asset).ok();
    let mut verified_raw_sha256: Option<String> = None;

    if let Some(expected_gz) = expected_gz_sha256 {
        let gz_url = format!("{base}/{gz_asset}");
        let gz_tmp = gzip_staging_path(dst_tmp);
        match stream_cli_asset_with_retries(client, &gz_url, &gz_tmp).await {
            Ok(CliStreamDownload::Downloaded(actual_gz_sha256)) => {
                if let Err(e) =
                    orbit_crypto::verify_sha256_hex(&gz_asset, &expected_gz, &actual_gz_sha256)
                {
                    let _ = tokio::fs::remove_file(&gz_tmp).await;
                    return Err(format!("SHA-256 verification failed for {gz_url}: {e}"));
                }
                let gz_src = gz_tmp.clone();
                let dst = dst_tmp.to_path_buf();
                let decomp = tokio::task::spawn_blocking(move || {
                    decompress_gzip_cli_and_hash(&gz_src, &dst)
                })
                .await;
                let _ = tokio::fs::remove_file(&gz_tmp).await;
                let actual_raw_sha256 = match decomp {
                    Ok(Ok(sha)) => sha,
                    Ok(Err(e)) => {
                        let _ = tokio::fs::remove_file(dst_tmp).await;
                        return Err(e);
                    }
                    Err(e) => {
                        let _ = tokio::fs::remove_file(dst_tmp).await;
                        return Err(format!("Gzip decompression task failed: {e}"));
                    }
                };
                if let Err(e) =
                    orbit_crypto::verify_sha256_hex(asset, &expected_sha256, &actual_raw_sha256)
                {
                    let _ = tokio::fs::remove_file(dst_tmp).await;
                    return Err(format!(
                        "Decompressed SHA-256 verification failed for {gz_url} -> {asset}: {e}"
                    ));
                }
                verified_raw_sha256 = Some(actual_raw_sha256);
            }
            Ok(CliStreamDownload::NotFound) => {
                let _ = tokio::fs::remove_file(&gz_tmp).await;
            }
            Err(e) => {
                let _ = tokio::fs::remove_file(&gz_tmp).await;
                return Err(e);
            }
        }
    }

    let actual_sha256 = match verified_raw_sha256 {
        Some(sha) => sha,
        None => match stream_cli_asset_with_retries(client, &asset_url, dst_tmp).await? {
            CliStreamDownload::Downloaded(actual_raw) => {
                if let Err(e) =
                    orbit_crypto::verify_sha256_hex(asset, &expected_sha256, &actual_raw)
                {
                    let _ = tokio::fs::remove_file(dst_tmp).await;
                    return Err(format!("SHA-256 verification failed for {asset_url}: {e}"));
                }
                actual_raw
            }
            CliStreamDownload::NotFound => {
                let _ = tokio::fs::remove_file(dst_tmp).await;
                return Err(format!("HTTP 404 Not Found fetching {asset_url}"));
            }
        },
    };

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(e) = std::fs::set_permissions(dst_tmp, std::fs::Permissions::from_mode(0o755)) {
            let _ = std::fs::remove_file(dst_tmp);
            return Err(format!("Failed to chmod downloaded binary: {e}"));
        }
    }
    Ok(Some(actual_sha256))
}

async fn download_orbit_cli_binary(dst_tmp: &Path) -> Result<(), String> {
    let asset = orbit_cli_release_asset_name()?;
    let client = build_github_release_download_client(Duration::from_secs(15), None)?;

    let mut release_tags = vec![normalize_and_validate_release_tag(CURRENT_APP_VERSION)?];
    if let Ok(latest_tag) = resolve_latest_tag_via_web_redirect().await
        && let Ok(valid_latest) = normalize_and_validate_release_tag(&latest_tag)
        && !release_tags.iter().any(|t| t == &valid_latest)
    {
        release_tags.push(valid_latest);
    }

    let repo = orbit_protocol::configured_github_repo();
    let mut last_err = String::from("Failed to download Orbit daemon binary");
    for tag in release_tags {
        let base = format!("https://github.com/{repo}/releases/download/{tag}");
        match download_cli_from_release_base(&client, &base, asset, dst_tmp).await {
            Ok(Some(_sha)) => return Ok(()),
            Ok(None) => {
                last_err = format!(
                    "Release checksums not found at {base}/{} (HTTP 404)",
                    orbit_crypto::SHA256SUMS_FILENAME
                );
                continue;
            }
            Err(e) if e.starts_with("Network error fetching ") && e.contains("SHA256SUMS.txt") => {
                last_err = e;
                continue;
            }
            Err(e) => return Err(e),
        }
    }
    Err(last_err)
}

/// Silently synchronize & hot-restart the local `orbit daemon` to match Desktop's version.
///
/// - Preserves all running `orbit shim` agent & PTY sessions uninterrupted.
/// - Prefers the bundled `orbit` sidecar inside `Orbit.app/Contents/MacOS/orbit` (0ms network, offline-capable).
/// - Falls back to downloading the matching release binary if no sidecar is bundled.
/// - Skips automatic overwrite in dev builds (`debug_assertions` or `/target/debug/` LaunchAgent) unless `force` is true.
pub async fn sync_local_daemon(force: bool) -> Result<LocalDaemonSyncResult, String> {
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

    let home = resolve_user_home_dir()
        .ok_or_else(|| "Unable to resolve user home directory".to_string())?;
    let install_dir = home.join(".local").join("bin");
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    let install_path = install_dir.join(exe_name);

    let mut source = "existing";
    let mut installed_version = probe_orbit_binary_version(&install_path).await;

    // 1. Prefer bundled sidecar if it matches or is newer than what is currently installed
    // (never silently downgrade a newer CLI binary already present on disk).
    if let Some(sidecar) = bundled_orbit_sidecar_path()
        && let Some(sidecar_ver) = probe_orbit_binary_version(&sidecar).await
    {
        let should_copy = installed_version
            .as_deref()
            .map(|cur| {
                let ord = compare_semver(&sidecar_ver, cur);
                ord == Ordering::Greater || (force && ord == Ordering::Equal)
            })
            .unwrap_or(true);
        if should_copy {
            atomic_install_executable(&sidecar, &install_path)?;
            installed_version = Some(sidecar_ver);
            source = "bundled";
        }
    }

    // 2. Fallback to GitHub Release download if installed CLI is missing or older than Desktop
    let still_outdated = installed_version
        .as_deref()
        .map(|cur| compare_semver(cur, CURRENT_APP_VERSION) == Ordering::Less)
        .unwrap_or(true);
    if still_outdated {
        std::fs::create_dir_all(&install_dir)
            .map_err(|e| format!("Failed to create {}: {e}", install_dir.display()))?;
        let tmp_name = if cfg!(windows) {
            format!("orbit.dl.{}.exe", next_unique_temp_suffix())
        } else {
            format!("orbit.dl.{}", next_unique_temp_suffix())
        };
        let tmp_dl = install_dir.join(tmp_name);
        let dl_res = download_orbit_cli_binary(&tmp_dl).await;
        if let Err(err) = dl_res {
            let _ = std::fs::remove_file(&tmp_dl);
            // If force-restarting an existing binary and offline, still allow restarting existing binary
            if force && installed_version.is_some() {
                tracing::warn!(error = %err, "Offline fallback: restarting existing local orbit binary");
            } else {
                return Err(err);
            }
        } else {
            let verified_ver = probe_orbit_binary_version(&tmp_dl).await;
            if verified_ver.is_none() {
                let _ = std::fs::remove_file(&tmp_dl);
                return Err("Downloaded orbit binary failed self-check (--version)".to_string());
            }
            if let Err(e) = replace_executable_safely(&tmp_dl, &install_path) {
                let _ = std::fs::remove_file(&tmp_dl);
                return Err(format!("Failed to install {}: {e}", install_path.display()));
            }
            installed_version = verified_ver;
            source = "github";
        }
    }

    if !install_path.is_file() {
        return Err("Local orbit binary is not installed".to_string());
    }

    // 3. Hot-restart local daemon cleanly (preserving custom ORBIT_HOME + listen addr if set; all `orbit shim` sessions survive uninterrupted)
    let mut up_cmd = tokio::process::Command::new(&install_path);
    #[cfg(windows)]
    up_cmd.creation_flags(0x0800_0000);
    if let Some(custom_home) = std::env::var_os("ORBIT_HOME")
        .map(std::path::PathBuf::from)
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
    let out = up_cmd
        .output()
        .await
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
    fn parse_orbit_cli_version_extracts_semver() {
        assert_eq!(
            parse_orbit_cli_version("orbit 0.5.5\n").as_deref(),
            Some("0.5.5")
        );
        assert_eq!(
            parse_orbit_cli_version("orbit v0.6.0 (abc123)\n").as_deref(),
            Some("0.6.0")
        );
        assert_eq!(parse_orbit_cli_version("unknown output"), None);
    }

    #[test]
    fn semver_comparison_handles_v_prefix_and_prerelease() {
        assert_eq!(compare_semver("v0.2.4", "0.2.3"), Ordering::Greater);
        assert_eq!(compare_semver("0.2.3", "v0.2.3"), Ordering::Equal);
        assert_eq!(compare_semver("0.2.2", "0.2.3"), Ordering::Less);
        assert_eq!(compare_semver("1.0.0", "0.9.9"), Ordering::Greater);
        assert_eq!(compare_semver("v0.9.1-rc.1", "0.9.1"), Ordering::Less);
        assert_eq!(compare_semver("0.9.1", "0.9.1-rc.1"), Ordering::Greater);
        assert_eq!(
            compare_semver("0.9.1-rc.2", "0.9.1-rc.1"),
            Ordering::Greater
        );
        assert_eq!(
            compare_semver("0.9.1-rc.10", "0.9.1-rc.2"),
            Ordering::Greater
        );
    }

    #[test]
    fn validate_upgrade_target_tag_rejects_older_and_equal_versions() {
        assert_eq!(
            validate_upgrade_target_tag("v0.9.2", "0.9.1").as_deref(),
            Ok("v0.9.2")
        );
        assert_eq!(
            validate_upgrade_target_tag("0.9.2-rc-1", "0.9.1").as_deref(),
            Ok("v0.9.2-rc-1")
        );
        assert_eq!(
            validate_upgrade_target_tag("v0.9.1", "0.9.1-rc.1").as_deref(),
            Ok("v0.9.1")
        );
        for blocked in [
            "v0.9.1",
            "0.9.1",
            "v0.9.0",
            "0.1.0",
            "v0.9.1-rc.1",
            "v0.9.1-alpha-1",
            "../v9.9.9",
        ] {
            assert!(
                validate_upgrade_target_tag(blocked, "0.9.1").is_err(),
                "expected downgrade/equal/invalid tag `{blocked}` to be rejected"
            );
        }
    }

    #[test]
    fn extract_tag_from_release_redirect_handles_absolute_relative_and_invalid_urls() {
        assert_eq!(
            extract_tag_from_release_url(
                "https://github.com/danielgaoyy/orbit/releases/tag/v0.5.4"
            )
            .as_deref(),
            Some("v0.5.4")
        );
        assert_eq!(
            extract_tag_from_release_url("/danielgaoyy/orbit/releases/tag/v0.5.4/?foo=1#top")
                .as_deref(),
            Some("v0.5.4")
        );
        assert_eq!(
            extract_tag_from_release_url("https://github.com/danielgaoyy/orbit/releases/latest"),
            None
        );
        assert_eq!(
            extract_tag_from_release_url("https://github.com/danielgaoyy/orbit/releases/tag/"),
            None
        );
    }

    #[test]
    fn build_release_info_from_tag_populates_platform_urls_without_api() {
        let repo = orbit_protocol::configured_github_repo();
        let info = build_release_info_from_tag("v0.5.4", "0.5.3");
        assert!(info.has_newer_version);
        assert_eq!(info.tag_name, "v0.5.4");
        assert_eq!(info.latest_version, "0.5.4");
        assert_eq!(
            info.macos_dmg_url.as_deref(),
            Some(
                format!(
                    "https://github.com/{repo}/releases/download/v0.5.4/Orbit-macOS-AppleSilicon.dmg"
                )
                .as_str()
            )
        );
        assert_eq!(
            info.linux_arm64_deb_url.as_deref(),
            Some(
                format!("https://github.com/{repo}/releases/download/v0.5.4/Orbit-Linux-arm64.deb")
                    .as_str()
            )
        );
        assert_eq!(
            info.linux_x64_deb_url.as_deref(),
            Some(
                format!("https://github.com/{repo}/releases/download/v0.5.4/Orbit-Linux-x64.deb")
                    .as_str()
            )
        );
        let (asset_url, sums_url) = fixed_release_download_urls("v0.5.4", "Orbit-Linux-x64.deb");
        assert_eq!(
            asset_url,
            format!("https://github.com/{repo}/releases/download/v0.5.4/Orbit-Linux-x64.deb")
        );
        assert_eq!(
            sums_url,
            format!("https://github.com/{repo}/releases/download/v0.5.4/SHA256SUMS.txt")
        );
    }

    #[test]
    fn release_tag_validation_and_github_redirect_allowlist_block_ssrf() {
        assert_eq!(
            normalize_and_validate_release_tag("v0.9.1").as_deref(),
            Ok("v0.9.1")
        );
        assert_eq!(
            normalize_and_validate_release_tag("0.9.2-rc.1").as_deref(),
            Ok("v0.9.2-rc.1")
        );
        for bad in [
            "",
            "../evil",
            "v0.9.1/../../etc/passwd",
            "v0.9.1?foo=bar",
            "https://evil.example/v0.9.1",
            "v0.9.1-a..b",
        ] {
            assert!(
                normalize_and_validate_release_tag(bad).is_err(),
                "expected invalid tag `{bad}` to be rejected"
            );
        }

        for ok_url in [
            "https://github.com/danielgaoyy/orbit/releases/download/v0.9.1/Orbit-macOS-AppleSilicon.dmg",
            "https://objects.githubusercontent.com/github-production-release-asset-123/file",
            "https://release-assets.githubusercontent.com/github-production-release-asset-123/file",
        ] {
            let parsed = reqwest::Url::parse(ok_url).expect("parse ok url");
            assert!(
                is_allowed_github_release_download_url(&parsed),
                "expected `{ok_url}` to be allowed"
            );
        }
        for bad_url in [
            "http://github.com/danielgaoyy/orbit/releases/download/v0.9.1/a.dmg",
            "https://github.com.evil.example/file",
            "https://127.0.0.1:8080/SHA256SUMS.txt",
            "https://169.254.169.254/latest/meta-data/",
            "https://evil.example/Orbit-macOS-AppleSilicon.dmg",
        ] {
            let parsed = reqwest::Url::parse(bad_url).expect("parse bad url");
            assert!(
                !is_allowed_github_release_download_url(&parsed),
                "expected `{bad_url}` to be blocked"
            );
        }
    }

    #[test]
    fn private_update_staging_dir_is_unique_and_mode_0700() {
        let dir1 = create_private_update_staging_dir().expect("create staging dir 1");
        let dir2 = create_private_update_staging_dir().expect("create staging dir 2");
        assert_ne!(dir1, dir2);
        assert!(dir1.is_dir());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&dir1)
                .expect("metadata")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o700, "staging dir must be strictly 0700");
        }
        let _ = std::fs::remove_dir_all(&dir1);
        let _ = std::fs::remove_dir_all(&dir2);
    }

    #[tokio::test]
    async fn desktop_installer_download_enforces_sha256sums() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let genuine: &'static [u8] = b"genuine-orbit-desktop-dmg-payload-bytes";
        let tampered: &'static [u8] = b"tampered-orbit-desktop-dmg-payload-bytes";
        let genuine_sha = orbit_crypto::sha256_hex_bytes(genuine);
        let valid_sums = format!("{genuine_sha}  Orbit-macOS-AppleSilicon.dmg\n");

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");

        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let sums = valid_sums.clone();
                tokio::spawn(async move {
                    let mut buf = [0u8; 2048];
                    let Ok(n) = stream.read(&mut buf).await else {
                        return;
                    };
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let path = req
                        .lines()
                        .next()
                        .and_then(|l| l.split_whitespace().nth(1))
                        .unwrap_or("/");
                    let (status, body): (&str, Vec<u8>) = match path {
                        "/ok/SHA256SUMS.txt" | "/tampered/SHA256SUMS.txt" => {
                            ("200 OK", sums.into_bytes())
                        }
                        "/ok/Orbit-macOS-AppleSilicon.dmg"
                        | "/no-sums/Orbit-macOS-AppleSilicon.dmg" => ("200 OK", genuine.to_vec()),
                        "/tampered/Orbit-macOS-AppleSilicon.dmg" => ("200 OK", tampered.to_vec()),
                        _ => ("404 Not Found", b"not found".to_vec()),
                    };
                    let header = format!(
                        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.write_all(&body).await;
                });
            }
        });

        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(5))
            .build()
            .expect("client");
        let tmp_dir = std::env::temp_dir().join(format!(
            "orbit_desktop_updater_sha256_{}",
            next_unique_temp_suffix()
        ));
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");

        // 1. Valid SHA256 passes
        let ok_dest = tmp_dir.join("ok.dmg");
        let verified = download_and_verify_release_file(
            &client,
            &format!("http://{addr}/ok/Orbit-macOS-AppleSilicon.dmg"),
            &format!("http://{addr}/ok/SHA256SUMS.txt"),
            "Orbit-macOS-AppleSilicon.dmg",
            &ok_dest,
            |_, _| {},
        )
        .await
        .expect("matching sha256 must pass");
        assert_eq!(verified, genuine_sha);
        assert_eq!(std::fs::read(&ok_dest).expect("read ok"), genuine);

        // 2. Tampered DMG fails and deletes staged file before mount/launch
        let bad_dest = tmp_dir.join("tampered.dmg");
        let err = download_and_verify_release_file(
            &client,
            &format!("http://{addr}/tampered/Orbit-macOS-AppleSilicon.dmg"),
            &format!("http://{addr}/tampered/SHA256SUMS.txt"),
            "Orbit-macOS-AppleSilicon.dmg",
            &bad_dest,
            |_, _| {},
        )
        .await
        .expect_err("tampered dmg must fail");
        assert!(err.contains("SHA-256"), "unexpected error: {err}");
        assert!(!bad_dest.exists(), "tampered installer must be removed");

        // 3. Missing SHA256SUMS.txt fails cleanly
        let nosums_dest = tmp_dir.join("nosums.dmg");
        let err = download_and_verify_release_file(
            &client,
            &format!("http://{addr}/no-sums/Orbit-macOS-AppleSilicon.dmg"),
            &format!("http://{addr}/no-sums/SHA256SUMS.txt"),
            "Orbit-macOS-AppleSilicon.dmg",
            &nosums_dest,
            |_, _| {},
        )
        .await
        .expect_err("missing SHA256SUMS.txt must fail");
        assert!(err.contains("404"), "unexpected error: {err}");
        assert!(!nosums_dest.exists());

        server.abort();
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    #[tokio::test]
    async fn download_cli_from_release_base_prefers_gzip_and_falls_back_to_raw() {
        use std::io::Write as _;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let raw_payload = b"genuine-orbit-cli-binary-for-desktop-sidecar-v0.15.11";
        let raw_sha = orbit_crypto::sha256_hex_bytes(raw_payload);
        let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        enc.write_all(raw_payload).expect("gzip write");
        let gz_payload = enc.finish().expect("gzip finish");
        let gz_sha = orbit_crypto::sha256_hex_bytes(&gz_payload);

        let sums_with_gz =
            format!("{raw_sha}  orbit-cli-linux-x64\n{gz_sha}  orbit-cli-linux-x64.gz\n");
        let sums_raw_only = format!("{raw_sha}  orbit-cli-linux-x64\n");

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let sums_with_gz = sums_with_gz.clone();
                let sums_raw_only = sums_raw_only.clone();
                let gz_payload = gz_payload.clone();
                tokio::spawn(async move {
                    let mut req_buf = [0u8; 2048];
                    let n = stream.read(&mut req_buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&req_buf[..n]);
                    let path = req
                        .lines()
                        .next()
                        .and_then(|l| l.split_whitespace().nth(1))
                        .unwrap_or("/");
                    let (status, body): (&str, Vec<u8>) = match path {
                        "/gz/SHA256SUMS.txt" => ("200 OK", sums_with_gz.into_bytes()),
                        "/gz/orbit-cli-linux-x64.gz" => ("200 OK", gz_payload),
                        "/raw/SHA256SUMS.txt" => ("200 OK", sums_raw_only.into_bytes()),
                        "/raw/orbit-cli-linux-x64" => ("200 OK", raw_payload.to_vec()),
                        "/tampered/SHA256SUMS.txt" => ("200 OK", sums_with_gz.into_bytes()),
                        "/tampered/orbit-cli-linux-x64.gz" => ("200 OK", b"tampered-gz".to_vec()),
                        _ => ("404 Not Found", b"not found".to_vec()),
                    };
                    let header = format!(
                        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.write_all(&body).await;
                });
            }
        });

        let client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(5))
            .read_timeout(Duration::from_secs(5))
            .build()
            .expect("client");
        let tmp_dir = std::env::temp_dir().join(format!(
            "orbit_desktop_cli_gz_{}",
            next_unique_temp_suffix()
        ));
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");

        // 1. Gzip path downloads, double-verifies, and cleans staging .gz
        let gz_dest = tmp_dir.join("orbit.gz-ok");
        let sha = download_cli_from_release_base(
            &client,
            &format!("http://{addr}/gz"),
            "orbit-cli-linux-x64",
            &gz_dest,
        )
        .await
        .expect("gz cli download must succeed")
        .expect("release present");
        assert_eq!(sha, raw_sha);
        assert_eq!(std::fs::read(&gz_dest).expect("read"), raw_payload);
        assert!(!tmp_dir.join("orbit.gz-ok.gz").exists());

        // 2. Raw-only release works seamlessly
        let raw_dest = tmp_dir.join("orbit.raw-ok");
        let sha_raw = download_cli_from_release_base(
            &client,
            &format!("http://{addr}/raw"),
            "orbit-cli-linux-x64",
            &raw_dest,
        )
        .await
        .expect("raw cli download must succeed")
        .expect("release present");
        assert_eq!(sha_raw, raw_sha);
        assert_eq!(std::fs::read(&raw_dest).expect("read"), raw_payload);

        // 3. Tampered .gz rejected cleanly
        let bad_dest = tmp_dir.join("orbit.bad-gz");
        let err = download_cli_from_release_base(
            &client,
            &format!("http://{addr}/tampered"),
            "orbit-cli-linux-x64",
            &bad_dest,
        )
        .await
        .expect_err("tampered .gz must fail");
        assert!(err.contains("SHA-256"), "unexpected error: {err}");
        assert!(!bad_dest.exists());

        // 4. Missing release returns Ok(None) so caller tries fallback tag
        let missing_dest = tmp_dir.join("orbit.missing");
        let missing = download_cli_from_release_base(
            &client,
            &format!("http://{addr}/missing"),
            "orbit-cli-linux-x64",
            &missing_dest,
        )
        .await
        .expect("404 manifest returns Ok(None)");
        assert!(missing.is_none());

        server.abort();
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn windows_install_provenance_and_arch_assets_stay_matched() {
        assert_eq!(
            classify_windows_install_kind(
                Some(Path::new(
                    r"C:\Users\Alice\AppData\Local\Orbit\orbit-desktop.exe"
                )),
                Some(r"C:\Users\Alice\AppData\Local"),
                Some(r"C:\Program Files"),
                Some(r"C:\Program Files (x86)"),
                false,
            ),
            WindowsInstallKind::Nsis
        );
        assert_eq!(
            classify_windows_install_kind(
                Some(Path::new(r"C:\Program Files\Orbit\orbit-desktop.exe")),
                Some(r"C:\Users\Alice\AppData\Local"),
                Some(r"C:\Program Files"),
                Some(r"C:\Program Files (x86)"),
                false,
            ),
            WindowsInstallKind::Msi
        );
        assert_eq!(
            classify_windows_install_kind(
                Some(Path::new(r"D:\Custom\Orbit\orbit-desktop.exe")),
                Some(r"C:\Users\Alice\AppData\Local"),
                Some(r"C:\Program Files"),
                Some(r"C:\Program Files (x86)"),
                true,
            ),
            WindowsInstallKind::Msi
        );

        assert_eq!(
            windows_installer_asset_name("x86_64", WindowsInstallKind::Nsis),
            "Orbit-Windows-x64-setup.exe"
        );
        assert_eq!(
            windows_installer_asset_name("x86_64", WindowsInstallKind::Msi),
            "Orbit-Windows-x64.msi"
        );
        assert_eq!(
            windows_installer_asset_name("aarch64", WindowsInstallKind::Nsis),
            "Orbit-Windows-arm64-setup.exe"
        );
        assert_eq!(
            windows_installer_asset_name("aarch64", WindowsInstallKind::Msi),
            "Orbit-Windows-arm64.msi"
        );
        assert_eq!(
            orbit_cli_release_asset_name_for("windows", "aarch64").as_deref(),
            Ok("orbit-windows-aarch64.exe")
        );
    }

    #[test]
    fn update_transaction_status_persists_and_reconciles_on_startup() {
        const {
            assert!(WINDOWS_INSTALLER_TIMEOUT_SECS == 600);
            assert!(STALE_INSTALLING_TIMEOUT_MS == 660_000);
            assert!(STALE_INSTALLING_TIMEOUT_MS > WINDOWS_INSTALLER_TIMEOUT_SECS * 1000);
        }

        let dir = std::env::temp_dir().join(format!(
            "orbit-update-tx-test-{}",
            next_unique_temp_suffix()
        ));
        let path = dir.join(UPDATE_STATE_FILENAME);
        let installing = UpdateTransactionStatus {
            state: "installing".to_string(),
            from_version: "0.15.25".to_string(),
            target_version: "0.15.26".to_string(),
            package_kind: "nsis".to_string(),
            message: Some("Installing…".to_string()),
            updated_at_ms: 1_000,
            staging_dir: Some(r"C:\Temp\orbit-update-0123456789abcdef01234567".to_string()),
            retired_sidecar_path: Some(
                r"C:\Users\Alice\AppData\Local\Orbit\orbit.exe.txbackup.0123456789abcdef01234567"
                    .to_string(),
            ),
            coordinator_pid: Some(7777),
            migration_warning: None,
        };
        save_update_transaction_status(&path, &installing).expect("save status");
        assert_eq!(
            load_update_transaction_status(&path),
            Some(installing.clone())
        );

        // Legacy JSON without `coordinator_pid` deserializes cleanly.
        let legacy_json = r#"{"state":"installing","from_version":"0.15.25","target_version":"0.15.26","package_kind":"nsis","message":null,"updated_at_ms":1000}"#;
        let legacy_parsed: UpdateTransactionStatus =
            serde_json::from_str(legacy_json).expect("parse legacy json");
        assert_eq!(legacy_parsed.coordinator_pid, None);

        // Upgraded version marks transaction completed and clears transient paths + coordinator_pid.
        let (done, changed) = reconcile_update_transaction(installing.clone(), "0.15.26", 5_000);
        assert!(changed);
        assert_eq!(done.state, "completed");
        assert_eq!(done.staging_dir, None);
        assert_eq!(done.retired_sidecar_path, None);
        assert_eq!(done.coordinator_pid, None);

        // Active coordinator defers stale installing timeout (never rolls back mid-install!).
        let (deferred, changed) = reconcile_update_transaction_with_liveness(
            installing.clone(),
            "0.15.25",
            1_000 + STALE_INSTALLING_TIMEOUT_MS + 60_000,
            true,
        );
        assert!(!changed);
        assert_eq!(deferred.state, "installing");
        assert_eq!(deferred.coordinator_pid, Some(7777));

        // Verifying state transitions to completed when relaunched on target version.
        let verifying = UpdateTransactionStatus {
            state: "verifying".to_string(),
            ..installing.clone()
        };
        let (verified_ok, changed) =
            reconcile_update_transaction(verifying.clone(), "0.15.26", 5_000);
        assert!(changed);
        assert_eq!(verified_ok.state, "completed");

        // Verifying state fails immediately when relaunched on old version and coordinator exited.
        let (verified_fail, changed) =
            reconcile_update_transaction_with_liveness(verifying.clone(), "0.15.25", 5_000, false);
        assert!(changed);
        assert_eq!(verified_fail.state, "failed");
        assert!(
            verified_fail
                .message
                .as_deref()
                .unwrap_or("")
                .contains("verification failed")
        );

        // Verifying state while coordinator is still alive within grace defers, then fails once grace expires.
        let (verify_wait, changed) = reconcile_update_transaction_with_liveness(
            verifying.clone(),
            "0.15.25",
            1_000 + VERIFYING_GRACE_MS - 1,
            true,
        );
        assert!(!changed);
        assert_eq!(verify_wait.state, "verifying");

        let (verify_expired, changed) = reconcile_update_transaction_with_liveness(
            verifying,
            "0.15.25",
            1_000 + VERIFYING_GRACE_MS,
            true,
        );
        assert!(changed);
        assert_eq!(verify_expired.state, "failed");

        // Fresh installing state while still on old version stays installing.
        let (still, changed) = reconcile_update_transaction(installing.clone(), "0.15.25", 10_000);
        assert!(!changed);
        assert_eq!(still.state, "installing");

        // Stale installing state past unified timeout when coordinator is dead marks failed.
        let (failed, changed) = reconcile_update_transaction_with_liveness(
            installing,
            "0.15.25",
            1_000 + STALE_INSTALLING_TIMEOUT_MS,
            false,
        );
        assert!(changed);
        assert_eq!(failed.state, "failed");

        // Windows tasklist CSV parser matches exact PID column only.
        let csv = "\"powershell.exe\",\"7777\",\"Console\",\"1\",\"42,000 K\"\r\n\"orbit.exe\",\"17777\",\"Console\",\"1\",\"12,000 K\"\r\n";
        assert!(parse_tasklist_csv_has_pid(csv, 7777));
        assert!(!parse_tasklist_csv_has_pid(csv, 777));
        assert!(!parse_tasklist_csv_has_pid(
            "INFO: No tasks are running which match the specified criteria.\r\n",
            7777
        ));

        // Active reconciliation on persisted state file resolves `verifying` -> `failed`
        // once coordinator exits, and preserves `migration_warning` into terminal states.
        let verifying_with_warn = UpdateTransactionStatus {
            state: "verifying".to_string(),
            from_version: "0.15.25".to_string(),
            target_version: "0.15.26".to_string(),
            package_kind: "nsis".to_string(),
            message: Some("Verifying…".to_string()),
            updated_at_ms: 2_000,
            staging_dir: None,
            retired_sidecar_path: None,
            coordinator_pid: Some(8888),
            migration_warning: Some(
                "Administrator privileges are required to migrate orbit-daemon.".to_string(),
            ),
        };
        let (done_with_warn, changed) = reconcile_update_transaction_with_liveness(
            verifying_with_warn.clone(),
            "0.15.26",
            5_000,
            false,
        );
        assert!(changed);
        assert_eq!(done_with_warn.state, "completed");
        assert_eq!(
            done_with_warn.migration_warning.as_deref(),
            Some("Administrator privileges are required to migrate orbit-daemon.")
        );
        assert!(
            done_with_warn
                .message
                .as_deref()
                .unwrap_or("")
                .contains("Administrator privileges are required")
        );

        save_update_transaction_status(&path, &verifying_with_warn).expect("save verifying");
        let reconciled_on_read =
            reconcile_update_transaction_at_path_with(&path, "0.15.25", 5_000, |_pid| false)
                .expect("reconciled status");
        assert_eq!(reconciled_on_read.state, "failed");
        assert_eq!(
            reconciled_on_read.migration_warning.as_deref(),
            Some("Administrator privileges are required to migrate orbit-daemon.")
        );
        assert_eq!(
            load_update_transaction_status(&path)
                .expect("persisted")
                .state,
            "failed"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn windows_update_coordinator_script_handles_nsis_msi_sidecar_and_daemon_sync() {
        let nsis_script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
            parent_pid: 4242,
            installer_path: Path::new(
                r"C:\Users\Alice 张\AppData\Local\Temp\orbit-update-1\installer.exe",
            ),
            install_kind: WindowsInstallKind::Nsis,
            inst_dir: Path::new(r"C:\Users\Alice 张\AppData\Local\Orbit"),
            launch_exe: Path::new(r"C:\Users\Alice 张\AppData\Local\Orbit\orbit-desktop.exe"),
            orbit_home: Path::new(r"D:\Custom Orbit Home\.orbit"),
            staging_dir: Path::new(r"C:\Users\Alice 张\AppData\Local\Temp\orbit-update-1"),
            state_file: Path::new(r"D:\Custom Orbit Home\.orbit\desktop-update-state.json"),
            retired_sidecar: Some(Path::new(
                r"C:\Users\Alice 张\AppData\Local\Orbit\orbit.exe.txbackup.0123456789abcdef01234567",
            )),
            from_version: "0.15.25",
            target_version: "0.15.26",
        });
        assert!(nsis_script.contains("$ErrorActionPreference = 'Stop'"));
        assert!(!nsis_script.contains("$ErrorActionPreference = 'SilentlyContinue'"));
        assert!(nsis_script.contains("$InstallerTimeoutSec = 600"));
        assert!(nsis_script.contains("$obj['coordinator_pid'] = $PID"));
        assert!(nsis_script.contains("$obj['migration_warning'] = $script:MigrationWarning"));
        assert!(nsis_script.contains("$script:KeepRetiredSidecarOnFailure"));
        assert!(nsis_script.contains("ArgumentList @('/S') -PassThru"));
        assert!(!nsis_script.contains(" -Wait "));
        assert!(nsis_script.contains("WaitForExit($InstallerTimeoutSec * 1000)"));
        assert!(nsis_script.contains("Timed out waiting for Orbit Desktop"));
        assert!(nsis_script.contains("Test-InstalledSidecarValid"));
        assert!(nsis_script.contains("Restore-RetiredSidecar"));
        assert!(nsis_script.contains("Get-MatchingDesktopProcesses"));
        assert!(nsis_script.contains("Relaunch-OrbitDesktop"));
        assert!(
            nsis_script
                .contains("Get-CimInstance Win32_Process -Filter \"Name = 'orbit-desktop.exe'\"")
        );
        assert!(
            nsis_script.contains("no live matching desktop instance remained"),
            "Relaunch-OrbitDesktop must verify a live surviving matching Desktop instance even on immediate exit code 0"
        );
        assert!(!nsis_script.contains("Get-Process -Name 'orbit-desktop'"));
        assert!(nsis_script.contains("Start-Sleep -Milliseconds 500"));
        assert!(nsis_script.contains("orbit.exe.txbackup.$txHex"));
        assert!(
            !nsis_script.contains("orbit.exe.old.$PID.$ts"),
            "NSIS sidecar backup must use protected txbackup naming, never orbit.exe.old.*"
        );
        assert!(nsis_script.contains("Get-WindowsLifecycleStatus"));
        assert!(
            nsis_script.contains(
                "--home $OrbitHome daemon windows-lifecycle status --install-dir $InstDir"
            )
        );
        assert!(
            !nsis_script.contains("Test-Path -LiteralPath (Join-Path $OrbitHome 'daemon.pid')"),
            "updater must never treat bare daemon.pid file existence as an active supervisor"
        );
        assert!(nsis_script.contains("Split-OrbitWindowsCommandLine"));
        assert!(nsis_script.contains("Test-OrbitDaemonExecutionCommand"));
        assert!(nsis_script.contains("Test-SupervisorTextMatchesHome"));
        assert!(nsis_script.contains("Test-SupervisorTextMatchesDaemonRole"));
        assert!(nsis_script.contains("Test-TaskXmlMatchesCurrentSid"));
        assert!(nsis_script.contains("Test-ScmMatchesCurrentSid"));
        assert!(
            !nsis_script.contains("sc.exe query "),
            "supervisor detection must inspect home-scoped sc.exe qc, not unscoped sc.exe query"
        );
        assert!(nsis_script.contains("Orbit-Daemon-"));
        assert!(nsis_script.contains("'orbit-daemon'"));
        assert!(nsis_script.contains("--home $OrbitHome daemon windows-lifecycle dev-check"));
        assert!(
            nsis_script.contains(
                "--home $OrbitHome daemon windows-lifecycle migrate --install-dir $InstDir"
            )
        );
        assert!(nsis_script.contains("if ($migrateCode -eq 5)"));
        assert!(
            nsis_script.contains(
                r#"Run `"$newSidecar`" --home `"$OrbitHome`" daemon windows-lifecycle migrate --install-dir `"$InstDir`" from an elevated Administrator terminal."#
            ),
            "SCM elevation warning must direct recovery through elevated windows-lifecycle migrate with exact --home and --install-dir"
        );
        assert!(
            !nsis_script.contains("orbit daemon up --service")
                && !nsis_script.contains("orbit daemon down"),
            "SCM elevation recovery must never advise ordinary 'orbit daemon up --service' or 'orbit daemon down'"
        );
        let normalized = nsis_script
            .lines()
            .map(str::trim)
            .collect::<Vec<_>>()
            .join("\n");
        for key in ["ver", "status", "dev", "migrate", "up"] {
            assert!(normalized.contains(&format!("$prevEap = $ErrorActionPreference\ntry {{\n$ErrorActionPreference = 'Continue'\n${key}Out = (& ")));
            assert!(normalized.contains(&format!(
                "${key}Code = $LASTEXITCODE\n}} finally {{\n$ErrorActionPreference = $prevEap\n}}"
            )));
        }
        assert!(normalized.contains(r#"$migrateOut = (& $newSidecar --home $OrbitHome daemon windows-lifecycle migrate --install-dir $InstDir 2>&1 | ForEach-Object { "$_" }) -join '; '"#));
        assert!(normalized.contains(
            r"($verOut.Trim() -match ('(?i)^orbit\s+' + [regex]::Escape($ExpectedVer) + '$'))"
        ));
        #[cfg(windows)]
        {
            let matcher = normalized
                .lines()
                .find(|line| line.starts_with("if (-not ($verOut.Trim()"))
                .expect("version check");
            let test = format!(
                r#"$ExpectedVer='0.15.28'
foreach ($verOut in @('orbit 0.15.280','orbit 0.15.28-rc.1','orbit 0.15.28')) {{
  $accepted = $true
  {matcher} $accepted = $false }}
  if ($accepted -ne ($verOut -eq 'orbit 0.15.28')) {{ throw $verOut }}
}}"#
            );
            assert!(
                orbit_client_core::windows_acl::powershell5_command()
                    .args(["-NoProfile", "-NonInteractive", "-Command", &test])
                    .status()
                    .expect("version matcher")
                    .success()
            );
            // Exercise the real migration branch and serializer against native stderr.
            let writer = &normalized[normalized
                .find("function Write-UpdateState")
                .expect("writer")
                ..normalized
                    .find("function Test-InstalledSidecarValid")
                    .expect("end writer")];
            let branch = normalized
                .split_once("if (-not (Test-IsWindowsDevDaemon $newSidecar $lifecycleStatus)) {\n")
                .expect("migration branch")
                .1
                .split_once("try {\n$binDir =")
                .expect("end migration")
                .0;
            let probe = format!(
                r#"$ErrorActionPreference = 'Stop'
{writer}
$syncWarnings = @()
$OrbitHome = 'D:\Custom Orbit Home'
$InstDir = 'C:\Orbit App'
$StateFile = [IO.Path]::GetTempFileName()
$newSidecar = "$StateFile.cmd"
try {{
  [IO.File]::WriteAllText($newSidecar, "@echo ORBIT_ELEVATION_REQUIRED 1>&2`r`n@exit /b 5`r`n")
  {branch}
  Write-UpdateState 'verifying' 'test'
  $saved = [IO.File]::ReadAllText($StateFile) | ConvertFrom-Json
  $expected = 'Run "' + $newSidecar + '" --home "D:\Custom Orbit Home" daemon windows-lifecycle migrate --install-dir "C:\Orbit App" from an elevated Administrator terminal.'
  if (!$saved.migration_warning.Contains($expected) -or $ErrorActionPreference -ne 'Stop') {{ throw 'lost migration warning' }}
}} finally {{
  [IO.File]::Delete($newSidecar)
  [IO.File]::Delete($StateFile)
}}"#
            );
            assert!(
                orbit_client_core::windows_acl::powershell5_command()
                    .args(["-NoProfile", "-NonInteractive", "-Command", &probe])
                    .status()
                    .expect("migration probe")
                    .success()
            );
        }
        assert!(nsis_script.contains("$migrateCode = $LASTEXITCODE"));
        assert!(nsis_script.contains("$upCode = $LASTEXITCODE"));
        assert!(nsis_script.contains("--home $OrbitHome daemon up"));
        assert!(nsis_script.contains(r"$OrbitHome = 'D:\Custom Orbit Home\.orbit'"));
        assert!(nsis_script.contains("Write-UpdateState 'verifying'"));
        assert!(!nsis_script.contains("Write-UpdateState 'completed'"));
        assert!(nsis_script.contains("Write-UpdateState 'cancelled'"));
        assert!(nsis_script.contains("Write-UpdateState 'failed'"));
        assert!(nsis_script.contains("if (-not (Relaunch-OrbitDesktop))"));

        // UTF-8 BOM encoding preserves CJK / Unicode paths cleanly for Windows PowerShell 5.1.
        let bom_bytes = encode_utf8_with_bom(&nsis_script);
        assert_eq!(&bom_bytes[..3], &[0xEF, 0xBB, 0xBF]);
        assert_eq!(
            std::str::from_utf8(&bom_bytes[3..]).expect("utf8"),
            nsis_script
        );

        let msi_script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
            parent_pid: 4242,
            installer_path: Path::new(
                r"C:\Users\Alice Smith\AppData\Local\Temp\orbit-update-2\installer.msi",
            ),
            install_kind: WindowsInstallKind::Msi,
            inst_dir: Path::new(r"C:\Program Files\Orbit"),
            launch_exe: Path::new(r"C:\Program Files\Orbit\orbit-desktop.exe"),
            orbit_home: Path::new(r"C:\Users\Alice Smith\.orbit"),
            staging_dir: Path::new(r"C:\Users\Alice Smith\AppData\Local\Temp\orbit-update-2"),
            state_file: Path::new(r"C:\Users\Alice Smith\.orbit\desktop-update-state.json"),
            retired_sidecar: Some(Path::new(
                r"C:\Program Files\Orbit\orbit.exe.txbackup.0123456789abcdef01234567",
            )),
            from_version: "0.15.25",
            target_version: "0.15.26",
        });
        assert!(msi_script.contains("msiexec.exe"));
        assert!(msi_script.contains(
            r#"ArgumentList ('/i "' + $InstallerPath + '" /passive /norestart') -PassThru"#
        ));
        assert!(
            msi_script.contains("$script:RetiredSidecar = ''"),
            "MSI must not persist or use an unelevated retired sidecar path"
        );
        assert!(
            !msi_script.contains("Rename-Item -Force -LiteralPath $sidecar -NewName $retiredName"),
            "MSI coordinator must skip unelevated sidecar retirement inside Program Files"
        );
        assert!(
            !msi_script.contains("orbit.exe.txbackup."),
            "MSI coordinator must let elevated msiexec.exe own replacement/rollback"
        );
    }

    #[test]
    fn macos_dmg_updater_uses_atomic_swap_with_rollback() {
        let release_script = build_macos_dmg_updater_script_with_codesign(
            999,
            Path::new("/Applications/Orbit.app"),
            Path::new("/tmp/mount/Orbit.app"),
            Path::new("/tmp/mount"),
            Path::new("/tmp/staging"),
            "0.15.25",
            "0.15.26",
            Path::new("/Users/alice/.orbit/desktop-update-state.json"),
            true,
        );
        let debug_script = build_macos_dmg_updater_script_with_codesign(
            999,
            Path::new("/Applications/Orbit.app"),
            Path::new("/tmp/mount/Orbit.app"),
            Path::new("/tmp/mount"),
            Path::new("/tmp/staging"),
            "0.15.25",
            "0.15.26",
            Path::new("/Users/alice/.orbit/desktop-update-state.json"),
            false,
        );
        assert!(release_script.contains("REQUIRE_CODESIGN=1"));
        assert!(debug_script.contains("REQUIRE_CODESIGN=0"));

        // Must NOT background itself with trailing `&` so `coordinator_pid` tracks the real updater shell.
        assert!(
            !release_script.trim_end().ends_with('&'),
            "macOS updater script must run in the already-detached /bin/sh process without trailing &"
        );
        // Must explicitly fail and clean up if parent Desktop PID stays alive after wait loop.
        assert!(release_script.contains("if kill -0 999 2>/dev/null; then"));
        assert!(release_script.contains("Timed out waiting for Orbit Desktop (PID 999) to exit"));

        assert!(release_script.contains("recover_existing_backup"));
        assert!(release_script.contains("validate_bundle()"));
        assert!(release_script.contains("if [ ! -f \"$BIN\" ] || [ ! -x \"$BIN\" ]; then"));
        assert!(release_script.contains("Print :CFBundleIdentifier"));
        assert!(release_script.contains("dev.orbit.desktop"));
        assert!(release_script.contains("Print :CFBundleShortVersionString"));
        assert!(release_script.contains("Print :CFBundleExecutable"));
        assert!(release_script.contains("if [ \"$REQUIRE_CODESIGN\" = \"1\" ]; then"));
        assert!(release_script.contains("if ! codesign --verify --deep --strict \"$BUNDLE\""));
        assert!(release_script.contains("if validate_bundle \"$CAND\" \"\"; then"));
        assert!(release_script.contains("if ! recover_existing_backup \"$TARGET\"; then"));
        assert!(release_script.contains("TARGET_VER='0.15.26'"));
        assert!(
            release_script.contains("STATE_FILE='/Users/alice/.orbit/desktop-update-state.json'")
        );
        assert!(release_script.contains("write_failed_state"));
        assert!(release_script.contains("NEW=\"$TARGET.new.$$\""));
        assert!(release_script.contains("PREV=\"$TARGET.prev.$$\""));
        assert!(release_script.contains("mv \"$TARGET\" \"$PREV\""));
        assert!(release_script.contains("mv \"$NEW\" \"$TARGET\""));
        assert!(release_script.contains("if ! mv \"$PREV\" \"$TARGET\""));
        assert!(
            !release_script.contains("mv \"$PREV\" \"$TARGET\" 2>/dev/null || true"),
            "rollback mv exit code must never be swallowed with || true"
        );
        assert!(release_script.contains("if [ \"$INSTALL_OK\" != 1 ]; then"));
        assert!(release_script.contains("if ! open \"$DEST\"; then"));
        let open_pos = release_script
            .find("if ! open \"$DEST\"; then")
            .expect("open check");
        let cli_sync_pos = release_script
            .find("TMP_ORBIT=\"$HOME/.local/bin/orbit.new.$$\"")
            .expect("CLI sync block");
        let rm_prev_pos = release_script
            .rfind("rm -rf \"$ACTIVE_PREV\"")
            .expect("post-open ACTIVE_PREV cleanup");
        assert!(
            cli_sync_pos > open_pos,
            "~/.local/bin/orbit CLI sync must be deferred until AFTER open succeeds"
        );
        assert!(
            rm_prev_pos > open_pos,
            "previous bundle backup must stay intact until after open succeeds"
        );
        assert!(
            !release_script.contains("rm -rf \"$PREV\""),
            "must not delete $PREV before open succeeds"
        );
        assert!(
            !release_script.contains("rm -rf \"$NEW\" \"$PREV\""),
            "must never unconditionally delete an existing backup before verifying/swapping"
        );
        assert!(
            !release_script.contains("rm -rf \"$DEST\" && ditto"),
            "must never destructively delete existing app bundle before copying"
        );

        // Verify valid POSIX /bin/sh syntax directly on Unix hosts.
        #[cfg(unix)]
        {
            let tmp_script = std::env::temp_dir().join(format!(
                "orbit-macos-updater-syntax-{}.sh",
                next_unique_temp_suffix()
            ));
            std::fs::write(&tmp_script, &release_script).expect("write temp shell script");
            let status = Command::new("/bin/sh")
                .args(["-n", &tmp_script.to_string_lossy()])
                .status()
                .expect("run /bin/sh -n");
            let _ = std::fs::remove_file(&tmp_script);
            assert!(
                status.success(),
                "macOS updater script must pass /bin/sh -n"
            );
        }
    }

    #[test]
    fn macos_bridge_os_version_gate_refuses_pre_sonoma_and_accepts_sonoma_plus() {
        // macOS 13.x must cleanly refuse native macOS 14.0+ bundles
        let err = check_macos_bundle_os_compatibility("13.6.9", Some("14.0"))
            .expect_err("macOS 13.6.9 must refuse macOS 14.0 bundle");
        assert!(err.contains("macOS 14.0"));
        assert!(err.contains("13.6.9"));

        assert!(check_macos_bundle_os_compatibility("13.99.99", Some("14.0")).is_err());
        assert!(check_macos_bundle_os_compatibility("12.7", Some("14.0")).is_err());

        // macOS 14.0+ accepts native bundles cleanly
        assert!(check_macos_bundle_os_compatibility("14.0", Some("14.0")).is_ok());
        assert!(check_macos_bundle_os_compatibility("14.6.1", Some("14.0")).is_ok());
        assert!(check_macos_bundle_os_compatibility("15.2", Some("14.0")).is_ok());
        assert!(check_macos_bundle_os_compatibility("27.2.1", Some("14.0")).is_ok());
        assert!(check_macos_bundle_os_compatibility("13.6.9", None).is_ok());
        assert!(check_macos_bundle_os_compatibility("13.6.9", Some("11.0")).is_ok());
    }

    #[test]
    fn macos_bridge_team_identifier_extraction_and_pinning() {
        let signed = "Executable=/Applications/Orbit.app/Contents/MacOS/OrbitApp\nIdentifier=dev.orbit.desktop\nTeamIdentifier=AB12CD34EF\n";
        assert_eq!(
            extract_team_identifier_from_codesign_output(signed).as_deref(),
            Some("AB12CD34EF")
        );
        let adhoc =
            "Executable=/Applications/Orbit.app/Contents/MacOS/OrbitApp\nTeamIdentifier=not set\n";
        assert_eq!(extract_team_identifier_from_codesign_output(adhoc), None);

        assert!(verify_macos_team_identifier(Some("AB12CD34EF"), Some("AB12CD34EF")).is_ok());
        assert!(verify_macos_team_identifier(None, None).is_ok());
        let mismatch = verify_macos_team_identifier(Some("AB12CD34EF"), Some("ZZZZZ99999"))
            .expect_err("mismatched team ID must be rejected");
        assert!(mismatch.contains("AB12CD34EF"));
        assert!(mismatch.contains("ZZZZZ99999"));
        assert!(verify_macos_team_identifier(Some("AB12CD34EF"), None).is_err());
    }

    #[test]
    fn macos_bridge_updater_script_enforces_min_os_and_team_id_and_passes_sh_syntax() {
        let script = build_macos_dmg_updater_script_with_policy(
            999,
            Path::new("/Applications/Orbit.app"),
            Path::new("/tmp/mount/Orbit.app"),
            Path::new("/tmp/mount"),
            Path::new("/tmp/staging"),
            "0.15.46",
            "0.16.0",
            Path::new("/Users/alice/.orbit/desktop-update-state.json"),
            true,
            Some("AB12CD34EF"),
        );
        assert!(script.contains("EXPECTED_TEAM_ID='AB12CD34EF'"));
        assert!(script.contains("Print :LSMinimumSystemVersion"));
        assert!(script.contains("sw_vers -productVersion"));
        assert!(script.contains("TeamIdentifier="));
        assert!(script.contains("version_ge()"));

        #[cfg(unix)]
        {
            // Verify full script syntax AND execute the embedded `version_ge` helper directly in /bin/sh.
            let tmp_script = std::env::temp_dir().join(format!(
                "orbit-macos-bridge-syntax-{}.sh",
                next_unique_temp_suffix()
            ));
            std::fs::write(&tmp_script, &script).expect("write temp shell script");
            let status = Command::new("/bin/sh")
                .args(["-n", &tmp_script.to_string_lossy()])
                .status()
                .expect("run /bin/sh -n");
            let _ = std::fs::remove_file(&tmp_script);
            assert!(
                status.success(),
                "bridge updater script must pass /bin/sh -n"
            );

            let fn_start = script.find("version_ge() {").expect("version_ge start");
            let fn_end = script[fn_start..].find("\n}\n").expect("version_ge end") + fn_start + 3;
            let version_ge_fn = &script[fn_start..fn_end];
            let probe = format!(
                "{version_ge_fn}\n\
                 version_ge 14.0 14.0 && \
                 version_ge 14.6.1 14.0 && \
                 version_ge 27.2.1 14.0 && \
                 version_ge 14.0.1 14 && \
                 ! version_ge 13.6.9 14.0 && \
                 ! version_ge 13.99.99 14.0 && \
                 ! version_ge 13 14.0"
            );
            let probe_status = Command::new("/bin/sh")
                .args(["-c", &probe])
                .status()
                .expect("execute version_ge probe");
            assert!(
                probe_status.success(),
                "embedded POSIX version_ge must accurately gate macOS 13 vs 14+"
            );
        }
    }

    #[test]
    fn windows_lifecycle_status_json_and_fallback_role_sid_scoping() {
        let full = parse_windows_lifecycle_status_json(
            r#"{"has_supervisor":true,"has_live_daemon":false,"is_dev":true,"scm_matches_install_dir":true,"requires_elevation_for_install_dir":true}"#,
        )
        .expect("parse full lifecycle JSON");
        assert_eq!(
            full,
            WindowsLifecycleStatus {
                has_supervisor: true,
                has_live_daemon: false,
                is_dev: true,
                scm_matches_install_dir: true,
                requires_elevation_for_install_dir: true,
            }
        );
        assert_eq!(
            parse_windows_dev_check_output(
                r#"{"has_supervisor":false,"has_live_daemon":true,"is_dev":false}"#
            ),
            Some(false)
        );
        assert_eq!(parse_windows_lifecycle_status_json(""), None);
        assert_eq!(parse_windows_lifecycle_status_json("{}"), None);
        assert_eq!(
            parse_windows_lifecycle_status_json("{\"status\":\"ok\"}"),
            None
        );

        // Daemon role matcher accepts daemon/service-run daemon and rejects management/relay commands.
        assert!(windows_supervisor_config_matches_daemon_role(
            r#"<Arguments>--headless &quot;C:\Users\Alice\.local\bin\orbit.exe&quot; --home &quot;C:\Users\Alice\.orbit&quot; daemon</Arguments>"#
        ));
        assert!(windows_supervisor_config_matches_daemon_role(
            r#"BINARY_PATH_NAME : "C:\ProgramData\Orbit\bin\orbit.exe" --home "C:\Users\Alice\.orbit" service-run daemon"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            r#"<Arguments>--headless orbit.exe daemon up</Arguments>"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            r#"<Arguments>--headless orbit.exe daemon windows-lifecycle status</Arguments>"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            r#"BINARY_PATH_NAME : "C:\ProgramData\Orbit\bin\orbit.exe" service-run relay"#
        ));

        // Task XML SID scoping rejects foreign principals and foreign task names.
        let xml = r#"<Task><Principals><Principal id="user"><UserId>S-1-5-21-1001</UserId></Principal></Principals></Task>"#;
        assert!(windows_task_xml_matches_sid(
            xml,
            Some("Orbit-Daemon-S-1-5-21-1001-0123456789abcdef"),
            "S-1-5-21-1001"
        ));
        assert!(!windows_task_xml_matches_sid(
            xml,
            Some("Orbit-Daemon-S-1-5-21-1001-0123456789abcdef"),
            "S-1-5-21-9999"
        ));
        assert!(!windows_task_xml_matches_sid(
            xml,
            Some("Orbit-Daemon-S-1-5-21-9999-0123456789abcdef"),
            "S-1-5-21-1001"
        ));
    }

    #[test]
    fn windows_relaunch_verification_requires_live_matching_instance() {
        // Process still alive after 500 ms -> valid verifier.
        assert!(windows_relaunch_has_live_verifier(false, None, 0));
        // Immediate exit code 0 with NO surviving matching Desktop instance -> MUST fail!
        assert!(
            !windows_relaunch_has_live_verifier(true, Some(0), 0),
            "immediate exit 0 with zero surviving matching Desktop processes must fail instead of stalling in verifying"
        );
        // Immediate exit code 0 when another live matching Desktop instance took ownership -> valid.
        assert!(windows_relaunch_has_live_verifier(true, Some(0), 1));
        // Immediate non-zero exit code -> always fails even if another process exists.
        assert!(!windows_relaunch_has_live_verifier(true, Some(1), 0));
        assert!(!windows_relaunch_has_live_verifier(true, Some(1), 1));
        assert!(!windows_relaunch_has_live_verifier(true, None, 1));

        // Verify the generated coordinator script invokes Get-MatchingDesktopProcesses after
        // `$launched.HasExited` (even when `$launchCode -eq 0`) and returns `$false` when none survive.
        let script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
            parent_pid: 4242,
            installer_path: Path::new(r"C:\Temp\setup.exe"),
            install_kind: WindowsInstallKind::Nsis,
            inst_dir: Path::new(r"C:\Users\Alice\AppData\Local\Orbit"),
            launch_exe: Path::new(r"C:\Users\Alice\AppData\Local\Orbit\orbit-desktop.exe"),
            orbit_home: Path::new(r"C:\Users\Alice\.orbit"),
            staging_dir: Path::new(r"C:\Temp\staging"),
            state_file: Path::new(r"C:\Users\Alice\.orbit\desktop-update-state.json"),
            retired_sidecar: None,
            from_version: "0.15.25",
            target_version: "0.15.26",
        });
        let relaunch_pos = script
            .find("function Relaunch-OrbitDesktop")
            .expect("Relaunch-OrbitDesktop definition");
        let relaunch_end = script[relaunch_pos..]
            .find("function Cleanup-StagingDir")
            .expect("end of Relaunch-OrbitDesktop");
        let relaunch_body = &script[relaunch_pos..relaunch_pos + relaunch_end];
        assert!(relaunch_body.contains("if ($launched.HasExited)"));
        assert!(relaunch_body.contains("$surviving = @(Get-MatchingDesktopProcesses"));
        assert!(relaunch_body.contains("if ($surviving.Count -eq 0)"));

        // On Windows runners, execute the actual PowerShell Relaunch-OrbitDesktop logic with a
        // process that exits immediately with code 0 and zero surviving matching desktop instances.
        #[cfg(target_os = "windows")]
        {
            let helper_end = script
                .find("function Cleanup-StagingDir")
                .expect("helper functions boundary");
            let helpers = &script[..helper_end];
            let ps_test = format!(
                r#"{helpers}
$LaunchExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
function Start-Process {{
  param([string]$FilePath, [switch]$PassThru)
  return (Microsoft.PowerShell.Management\Start-Process -FilePath $FilePath -ArgumentList @('/c', 'exit', '0') -WindowStyle Hidden -PassThru)
}}
function Get-MatchingDesktopProcesses {{ return @() }}
$ok = Relaunch-OrbitDesktop
if ($ok) {{ throw 'Expected Relaunch-OrbitDesktop to return $false on immediate exit 0 with no surviving process' }}
"#
            );
            let out = orbit_client_core::windows_acl::powershell5_command()
                .args(["-NoProfile", "-NonInteractive", "-Command", &ps_test])
                .output()
                .expect("run powershell.exe relaunch test");
            assert!(
                out.status.success(),
                "PowerShell Relaunch-OrbitDesktop test failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }

    #[test]
    fn windows_updater_preserves_original_ps_module_path_for_relaunched_children() {
        let env_map = |cmd: &Command| -> std::collections::HashMap<String, Option<String>> {
            cmd.get_envs()
                .map(|(k, v)| {
                    (
                        k.to_string_lossy().into_owned(),
                        v.map(|val| val.to_string_lossy().into_owned()),
                    )
                })
                .collect()
        };

        let mut cmd_present = Command::new("powershell.exe");
        apply_windows_coordinator_orig_ps_module_path(
            &mut cmd_present,
            Some(std::ffi::OsStr::new(r"D:\CustomModules;C:\ExtraModules")),
        );
        let present = env_map(&cmd_present);
        assert_eq!(
            present.get("ORBIT_ORIG_PSMODULEPATH_PRESENT"),
            Some(&Some("1".to_string()))
        );
        assert_eq!(
            present.get("ORBIT_ORIG_PSMODULEPATH"),
            Some(&Some(r"D:\CustomModules;C:\ExtraModules".to_string()))
        );

        let mut cmd_absent = Command::new("powershell.exe");
        apply_windows_coordinator_orig_ps_module_path(&mut cmd_absent, None);
        let absent = env_map(&cmd_absent);
        assert_eq!(
            absent.get("ORBIT_ORIG_PSMODULEPATH_PRESENT"),
            Some(&Some("0".to_string()))
        );
        assert_eq!(absent.get("ORBIT_ORIG_PSMODULEPATH"), Some(&None));

        let script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
            parent_pid: 4242,
            installer_path: Path::new(r"C:\Temp\setup.exe"),
            install_kind: WindowsInstallKind::Nsis,
            inst_dir: Path::new(r"C:\Users\Alice\AppData\Local\Orbit"),
            launch_exe: Path::new(r"C:\Users\Alice\AppData\Local\Orbit\orbit-desktop.exe"),
            orbit_home: Path::new(r"C:\Users\Alice\.orbit"),
            staging_dir: Path::new(r"C:\Temp\staging"),
            state_file: Path::new(r"C:\Users\Alice\.orbit\desktop-update-state.json"),
            retired_sidecar: None,
            from_version: "0.15.30",
            target_version: "0.15.32",
        });
        assert!(script.contains("function Invoke-WithOriginalPsModulePath"));
        assert!(script.contains(
            "Invoke-WithOriginalPsModulePath { Start-Process -FilePath $LaunchExe -PassThru }"
        ));
        assert!(script.contains("$upRes = Invoke-WithOriginalPsModulePath {"));
        assert!(
            script.contains(
                r#"$upOut = (& $dst --home $OrbitHome daemon up 2>&1 | ForEach-Object { "$_" }) -join '; '"#
            )
        );

        #[cfg(target_os = "windows")]
        {
            let helper_end = script
                .find("function Cleanup-StagingDir")
                .expect("helper functions boundary");
            let helpers = &script[..helper_end];
            // Inspect the actual relaunched child's environment for BOTH present and absent
            // original PSModulePath states, and confirm the coordinator's isolated PSModulePath
            // is restored after relaunch while marker env vars never leak to the child.
            let ps_test = format!(
                r#"$ErrorActionPreference = 'Stop'
{helpers}
$LaunchExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
$outFile = [IO.Path]::GetTempFileName()
$script:matchingCalls = 0
function Start-Process {{
  param([string]$FilePath, [switch]$PassThru)
  $arg = '/d /c "(if defined PSModulePath (echo PS=%PSModulePath%) else (echo PS=UNSET))&(if defined ORBIT_ORIG_PSMODULEPATH_PRESENT (echo PRESENT=%ORBIT_ORIG_PSMODULEPATH_PRESENT%) else (echo PRESENT=UNSET))&(if defined ORBIT_ORIG_PSMODULEPATH (echo ORIG=%ORBIT_ORIG_PSMODULEPATH%) else (echo ORIG=UNSET))"'
  $p = Microsoft.PowerShell.Management\Start-Process -FilePath $FilePath -ArgumentList $arg -RedirectStandardOutput $outFile -WindowStyle Hidden -PassThru
  $null = $p.WaitForExit(10000)
  return $p
}}
function Get-MatchingDesktopProcesses {{
  $script:matchingCalls++
  if ($script:matchingCalls -le 1) {{ return @() }}
  return @([pscustomobject]@{{ ProcessId = 999999 }})
}}
try {{
  $coordBefore = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
  $ok = Relaunch-OrbitDesktop
  if (-not $ok) {{ throw 'Relaunch-OrbitDesktop unexpectedly returned $false' }}
  $coordAfter = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
  if ($coordAfter -ne $coordBefore) {{ throw "Coordinator PSModulePath drifted: '$coordAfter' vs '$coordBefore'" }}
  $captured = ((Get-Content -LiteralPath $outFile | ForEach-Object {{ $_.Trim() }}) -join '|')
  if ($captured -ne $env:ORBIT_TEST_EXPECTED_LINE) {{
    throw "Child env mismatch: got '$captured', expected '$($env:ORBIT_TEST_EXPECTED_LINE)'"
  }}
}} finally {{
  if (Test-Path -LiteralPath $outFile) {{ Remove-Item -Force -LiteralPath $outFile }}
}}
"#
            );

            // Case 1: Original PSModulePath was present with custom modules.
            let mut c1 = orbit_client_core::windows_acl::powershell5_command();
            apply_windows_coordinator_orig_ps_module_path(
                &mut c1,
                Some(std::ffi::OsStr::new(r"D:\CustomUserModules;E:\TeamModules")),
            );
            let out1 = c1
                .env(
                    "ORBIT_TEST_EXPECTED_LINE",
                    r"PS=D:\CustomUserModules;E:\TeamModules|PRESENT=UNSET|ORIG=UNSET",
                )
                .args(["-NoProfile", "-NonInteractive", "-Command", &ps_test])
                .output()
                .expect("run relaunch env test (present)");
            assert!(
                out1.status.success(),
                "Relaunch child env test (present) failed: {}",
                String::from_utf8_lossy(&out1.stderr)
            );

            // Case 2: Original PSModulePath was absent.
            let mut c2 = orbit_client_core::windows_acl::powershell5_command();
            apply_windows_coordinator_orig_ps_module_path(&mut c2, None);
            let out2 = c2
                .env(
                    "ORBIT_TEST_EXPECTED_LINE",
                    "PS=UNSET|PRESENT=UNSET|ORIG=UNSET",
                )
                .args(["-NoProfile", "-NonInteractive", "-Command", &ps_test])
                .output()
                .expect("run relaunch env test (absent)");
            assert!(
                out2.status.success(),
                "Relaunch child env test (absent) failed: {}",
                String::from_utf8_lossy(&out2.stderr)
            );
        }
    }

    #[test]
    fn windows_daemon_role_cli_grammar_rejects_intervening_global_flag_management_commands() {
        const CASES: &str = include_str!("../../../../scripts/windows-daemon-roles.txt");
        for case in CASES.lines() {
            let (expected, cmd) = case.split_once(' ').expect("role fixture");
            assert_eq!(is_daemon_role_command_line(cmd), expected == "yes", "{cmd}");
            assert_eq!(
                windows_supervisor_config_matches_daemon_role(cmd),
                expected == "yes",
                "{cmd}"
            );
        }
        // Positive fixtures: exact daemon / service-run daemon execution commands.
        let positive_cmds = [
            "orbit daemon",
            r"orbit daemon --listen 127.0.0.1:6868",
            r"orbit --home C:\x daemon --listen 127.0.0.1:6868",
            r#"orbit --home "C:\Users\Alice\Orbit Home" --json daemon --listen=127.0.0.1:6868 --relay wss://r.example --serve-web "C:\Program Files\Orbit\web""#,
            r#"orbit --headless "C:\bin\orbit.exe" daemon"#,
            r#"conhost.exe --headless "C:\bin\orbit.exe" --home "C:\Users\Alice\.orbit" daemon"#,
            r#"--headless "C:\bin\orbit.exe" --home "C:\Users\Alice\.orbit" daemon"#,
            r#""C:\ProgramData\Orbit\bin\orbit.exe" --home "C:\Users\Alice\.orbit" service-run daemon"#,
            r"orbit service-run daemon",
            r"orbit --home C:\x service-run --json daemon",
            r"orbit --via-relay daemon",
            r"orbit --server=ws://127.0.0.1:6868 daemon --relay=wss://relay.example",
        ];
        for cmd in positive_cmds {
            assert!(
                is_daemon_role_command_line(cmd),
                "expected daemon execution role TRUE for: {cmd}"
            );
            assert!(
                windows_supervisor_config_matches_daemon_role(cmd),
                "expected supervisor config TRUE for: {cmd}"
            );
        }

        // Negative fixtures: management verbs with or without intervening global/daemon flags,
        // bare `service-run`, `service-run relay`, other subcommands, dangling flags, wrong wrappers.
        let negative_cmds = [
            "orbit daemon --json status",
            r"orbit --json daemon --home C:\a status",
            r"orbit daemon --home C:\a --json up",
            r"orbit daemon --listen 127.0.0.1:6868 up",
            "orbit daemon --via-relay down",
            r"orbit daemon --home=C:\a restart",
            r"orbit daemon --json windows-lifecycle status --install-dir C:\Orbit",
            "orbit daemon up",
            "orbit daemon down",
            "orbit daemon status",
            "orbit service-run",
            "orbit service-run relay",
            "orbit service-run --json relay",
            "orbit service-run daemon up",
            "orbit service-run daemon --listen 127.0.0.1:6868",
            r"orbit shim --socket C:\a\shims\p_0123456789abcdef.sock",
            "orbit run daemon",
            "orbit daemon --home",
            "orbit daemon --listen",
            "orbit daemon --unknown-flag",
            r"cmd.exe /c orbit daemon",
            r#"conhost.exe --headless "C:\Windows\System32\cmd.exe" daemon"#,
            r#"--headless "C:\Windows\System32\cmd.exe" daemon"#,
            "",
        ];
        for cmd in negative_cmds {
            assert!(
                !is_daemon_role_command_line(cmd),
                "expected daemon execution role FALSE for: {cmd}"
            );
            assert!(
                !windows_supervisor_config_matches_daemon_role(cmd),
                "expected supervisor config FALSE for: {cmd}"
            );
        }

        // Full Task Scheduler XML & `sc.exe qc` fixtures (positive and negative).
        assert!(windows_supervisor_config_matches_daemon_role(
            r#"<Task><Actions><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>--headless &quot;C:\Users\Alice\.local\bin\orbit.exe&quot; --home &quot;C:\Users\Alice\.orbit&quot; daemon</Arguments></Exec></Actions></Task>"#
        ));
        assert!(windows_supervisor_config_matches_daemon_role(
            r#"<Task><Actions><Exec><Command>C:\Users\Alice\.local\bin\orbit.exe</Command><Arguments>--home &quot;C:\Users\Alice\.orbit&quot; daemon --listen 127.0.0.1:6868</Arguments></Exec></Actions></Task>"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            r#"<Task><Actions><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>--headless &quot;C:\Users\Alice\.local\bin\orbit.exe&quot; daemon --json status</Arguments></Exec></Actions></Task>"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            r#"<Task><Actions><Exec><Command>C:\Users\Alice\.local\bin\orbit.exe</Command><Arguments>--json daemon --home &quot;C:\a&quot; status</Arguments></Exec></Actions></Task>"#
        ));
        assert!(!windows_supervisor_config_matches_daemon_role(
            "SERVICE_NAME: orbit-daemon\n        BINARY_PATH_NAME   : \"C:\\ProgramData\\Orbit\\bin\\orbit.exe\" daemon --json status\n"
        ));
        assert!(windows_supervisor_config_matches_daemon_role(
            "SERVICE_NAME: orbit-daemon\n        BINARY_PATH_NAME   : \"C:\\ProgramData\\Orbit\\bin\\orbit.exe\" --home \"C:\\Users\\Alice\\.orbit\" service-run daemon\n"
        ));

        // On Windows runners, also execute the coordinator's PowerShell role matcher against the same fixtures.
        #[cfg(target_os = "windows")]
        {
            let script = build_windows_update_coordinator_script(&WindowsCoordinatorParams {
                parent_pid: 4242,
                installer_path: Path::new(r"C:\Temp\setup.exe"),
                install_kind: WindowsInstallKind::Nsis,
                inst_dir: Path::new(r"C:\Users\Alice\AppData\Local\Orbit"),
                launch_exe: Path::new(r"C:\Users\Alice\AppData\Local\Orbit\orbit-desktop.exe"),
                orbit_home: Path::new(r"C:\Users\Alice\.orbit"),
                staging_dir: Path::new(r"C:\Temp\staging"),
                state_file: Path::new(r"C:\Users\Alice\.orbit\desktop-update-state.json"),
                retired_sidecar: None,
                from_version: "0.15.25",
                target_version: "0.15.26",
            });
            let helper_end = script
                .find("function Test-TaskXmlMatchesCurrentSid")
                .expect("role matcher helper boundary");
            let helpers = &script[..helper_end];
            let ps_test = format!(
                r#"{helpers}
foreach ($case in @'
{CASES}
'@ -split '\r?\n') {{
  if (!$case) {{ continue }}
  $expected, $cmd = $case -split ' ',2
  if ((Test-SupervisorTextMatchesDaemonRole $cmd) -ne ($expected -eq 'yes')) {{ throw $cmd }}
}}
$positives = @(
  'orbit daemon',
  'orbit daemon --listen 127.0.0.1:6868',
  'orbit --home C:\x daemon --listen 127.0.0.1:6868',
  'orbit --headless "C:\bin\orbit.exe" daemon',
  'orbit service-run daemon',
  '<Task><Actions><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>--headless &quot;C:\bin\orbit.exe&quot; --home &quot;C:\a&quot; daemon</Arguments></Exec></Actions></Task>',
  'BINARY_PATH_NAME : "C:\ProgramData\Orbit\bin\orbit.exe" --home "C:\a" service-run daemon'
)
foreach ($p in $positives) {{
  if (-not (Test-SupervisorTextMatchesDaemonRole $p)) {{ throw "Expected TRUE for: $p" }}
}}
$negatives = @(
  'orbit daemon --json status',
  'orbit --json daemon --home C:\a status',
  'orbit daemon --listen 127.0.0.1:6868 up',
  'orbit service-run',
  'orbit service-run relay',
  'orbit daemon --json windows-lifecycle status',
  '<Task><Actions><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>--headless &quot;C:\bin\orbit.exe&quot; daemon --json status</Arguments></Exec></Actions></Task>'
)
foreach ($n in $negatives) {{
  if (Test-SupervisorTextMatchesDaemonRole $n) {{ throw "Expected FALSE for: $n" }}
}}
"#
            );
            let out = orbit_client_core::windows_acl::powershell5_command()
                .args(["-NoProfile", "-NonInteractive", "-Command", &ps_test])
                .output()
                .expect("run powershell.exe role matcher test");
            assert!(
                out.status.success(),
                "PowerShell role matcher test failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }

    #[test]
    fn restore_retired_sidecar_replaces_partial_corrupt_binary() {
        let root = std::env::temp_dir().join(format!(
            "orbit-partial-restore-test-{}",
            next_unique_temp_suffix()
        ));
        std::fs::create_dir_all(&root).expect("mkdir");
        let sidecar = root.join("orbit.exe");
        let retired = root.join("orbit.exe.txbackup.0123456789abcdef01234567");
        std::fs::write(&retired, b"good-original-sidecar").expect("write backup");
        std::fs::write(&sidecar, b"partial-corrupt").expect("write partial");

        restore_retired_sidecar(&root, &retired).expect("restore over partial replacement");
        assert_eq!(
            std::fs::read(&sidecar).expect("read restored"),
            b"good-original-sidecar"
        );
        assert!(!retired.exists());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn windows_supervisor_home_scoping_isolates_multiple_homes() {
        let user_profile = Some(r"C:\Users\Alice");
        let default_home = r"C:\Users\Alice\.orbit";
        let custom_home = r"D:\Work\OrbitHome";
        let other_home = r"E:\Other\OrbitHome";

        let dev_xml_other = r#"<Task><Actions><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>--headless &quot;C:\repo\target\debug\orbit.exe&quot; --home &quot;E:\Other\OrbitHome&quot; daemon</Arguments></Exec></Actions></Task>"#;
        assert!(windows_supervisor_config_matches_home(
            dev_xml_other,
            None,
            other_home,
            user_profile
        ));
        assert!(!windows_supervisor_config_matches_home(
            dev_xml_other,
            None,
            default_home,
            user_profile
        ));
        assert!(!windows_supervisor_config_matches_home(
            dev_xml_other,
            None,
            custom_home,
            user_profile
        ));

        // Verbatim prefix, forward slashes, and mixed case normalize identically.
        assert!(windows_supervisor_config_matches_home(
            r#"BINARY_PATH_NAME : "C:\repo\target\debug\orbit.exe" --home "\\?\d:/work/orbithome/" service-run daemon"#,
            None,
            custom_home,
            user_profile
        ));

        // Task-name hash matching without explicit `--home` isolates homes cleanly.
        let custom_hash = windows_orbit_home_hash(custom_home);
        let task_for_custom = format!("Orbit-Daemon-S-1-5-21-1001-{custom_hash}");
        let no_home_xml = r"<Task><Actions><Exec><Command>C:\repo\target\debug\orbit.exe</Command></Exec></Actions></Task>";
        assert!(windows_supervisor_config_matches_home(
            no_home_xml,
            Some(&task_for_custom),
            custom_home,
            user_profile
        ));
        assert!(!windows_supervisor_config_matches_home(
            no_home_xml,
            Some(&task_for_custom),
            default_home,
            user_profile
        ));

        // Legacy `OrbitDaemon` without `--home` applies ONLY to the default `%USERPROFILE%\.orbit` home.
        assert!(windows_supervisor_config_matches_home(
            no_home_xml,
            Some("OrbitDaemon"),
            default_home,
            user_profile
        ));
        assert!(!windows_supervisor_config_matches_home(
            no_home_xml,
            Some("OrbitDaemon"),
            custom_home,
            user_profile
        ));
    }

    #[test]
    fn retired_sidecar_validation_blocks_traversal_wrong_name_symlink_wrong_dir_and_non_nsis() {
        let root = std::env::temp_dir().join(format!(
            "orbit-retired-validate-test-{}",
            next_unique_temp_suffix()
        ));
        let inst_dir = root.join("Orbit");
        let other_dir = root.join("Other");
        let sub_dir = inst_dir.join("sub");
        std::fs::create_dir_all(&sub_dir).expect("mkdir sub");
        std::fs::create_dir_all(&other_dir).expect("mkdir other");

        let valid_name = "orbit.exe.txbackup.0123456789abcdef01234567";
        let valid_path = inst_dir.join(valid_name);
        std::fs::write(&valid_path, b"old-sidecar").expect("write valid txbackup");

        // 1. Valid txbackup direct child of inst_dir passes.
        assert_eq!(
            validate_retired_sidecar_for_inst_dir(&inst_dir, &valid_path),
            Some(std::fs::canonicalize(&valid_path).expect("canon"))
        );

        // 2. Traversal attack rejected even if it resolves to a valid file!
        let traversal = sub_dir.join("..").join(valid_name);
        assert_eq!(
            validate_retired_sidecar_for_inst_dir(&inst_dir, &traversal),
            None
        );
        assert!(
            apply_windows_retired_sidecar_reconciliation(
                &inst_dir,
                "nsis",
                Some(&traversal.to_string_lossy()),
                "completed"
            )
            .is_err()
        );
        assert!(
            valid_path.is_file(),
            "traversal rejection must not delete file"
        );

        // 3. Wrong filenames rejected (old scheme, uppercase, wrong length, arbitrary file).
        for bad_name in [
            "orbit.exe.old.1234.1",
            "orbit.exe.txbackup.short",
            "orbit.exe.txbackup.0123456789ABCDEF01234567",
            "important.dll",
        ] {
            let p = inst_dir.join(bad_name);
            std::fs::write(&p, b"keep-me").expect("write bad name");
            assert_eq!(validate_retired_sidecar_for_inst_dir(&inst_dir, &p), None);
            assert!(
                apply_windows_retired_sidecar_reconciliation(
                    &inst_dir,
                    "nsis",
                    Some(&p.to_string_lossy()),
                    "completed"
                )
                .is_err()
            );
            assert!(
                p.is_file(),
                "rejected filename {bad_name} must remain intact"
            );
        }

        // 4. Wrong directory rejected even with valid filename.
        let wrong_dir_file = other_dir.join(valid_name);
        std::fs::write(&wrong_dir_file, b"other-dir-file").expect("write wrong dir");
        assert_eq!(
            validate_retired_sidecar_for_inst_dir(&inst_dir, &wrong_dir_file),
            None
        );
        assert!(
            apply_windows_retired_sidecar_reconciliation(
                &inst_dir,
                "nsis",
                Some(&wrong_dir_file.to_string_lossy()),
                "completed"
            )
            .is_err()
        );
        assert!(wrong_dir_file.is_file());

        // 5. Non-NSIS package kind rejected without touching valid file.
        assert!(
            apply_windows_retired_sidecar_reconciliation(
                &inst_dir,
                "msi",
                Some(&valid_path.to_string_lossy()),
                "failed"
            )
            .is_err()
        );
        assert!(valid_path.is_file());

        // 6. Symlink with valid txbackup name rejected without touching symlink or target.
        #[cfg(unix)]
        {
            let target = other_dir.join("sensitive.txt");
            std::fs::write(&target, b"secret").expect("write target");
            let sym_name = "orbit.exe.txbackup.fedcba9876543210fedcba98";
            let sym_path = inst_dir.join(sym_name);
            std::os::unix::fs::symlink(&target, &sym_path).expect("symlink");
            assert_eq!(
                validate_retired_sidecar_for_inst_dir(&inst_dir, &sym_path),
                None
            );
            assert!(
                apply_windows_retired_sidecar_reconciliation(
                    &inst_dir,
                    "nsis",
                    Some(&sym_path.to_string_lossy()),
                    "completed"
                )
                .is_err()
            );
            assert!(sym_path.symlink_metadata().is_ok());
            assert!(target.is_file());
        }

        // 7. Valid NSIS failed reconciliation restores backup to orbit.exe; completed removes backup once new orbit.exe exists.
        apply_windows_retired_sidecar_reconciliation(
            &inst_dir,
            "nsis",
            Some(&valid_path.to_string_lossy()),
            "failed",
        )
        .expect("restore valid txbackup");
        assert!(inst_dir.join("orbit.exe").is_file());
        assert!(!valid_path.exists());

        std::fs::write(&valid_path, b"old-sidecar-2").expect("rewrite valid txbackup");
        apply_windows_retired_sidecar_reconciliation(
            &inst_dir,
            "nsis",
            Some(&valid_path.to_string_lossy()),
            "completed",
        )
        .expect("cleanup valid txbackup");
        assert!(!valid_path.exists());
        assert!(inst_dir.join("orbit.exe").is_file());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn dev_daemon_detection_covers_windows_task_scheduler_and_scm_paths() {
        assert!(is_dev_daemon_config_text(
            r"<Command>C:\Users\dev\orbit\target\debug\orbit.exe</Command>"
        ));
        assert!(is_dev_daemon_config_text(
            r"BINARY_PATH_NAME : C:\Repo\TARGET\DEBUG\orbit.exe daemon run"
        ));
        assert!(is_dev_daemon_config_text(
            "/Users/dev/orbit/target/debug/orbit"
        ));
        assert!(!is_dev_daemon_config_text(
            r"<Command>C:\Users\dev\.local\bin\orbit.exe</Command>"
        ));

        let csv = "\"\\Orbit-Daemon-S-1-5-21-1001-a1b2c3d4e5f60718\",\"N/A\",\"Ready\"\r\n\"\\Microsoft\\Windows\\Update\",\"N/A\",\"Ready\"\r\n\"\\OrbitDaemon\",\"N/A\",\"Ready\"\r\n";
        assert_eq!(
            extract_orbit_scheduled_task_names(csv),
            vec![
                "Orbit-Daemon-S-1-5-21-1001-a1b2c3d4e5f60718".to_string(),
                "OrbitDaemon".to_string()
            ]
        );

        // UTF-16LE decoding with BOM matches schtasks /XML output.
        let xml = "<Task><Command>C:\\repo\\target\\debug\\orbit.exe</Command></Task>";
        let utf16: Vec<u8> = std::iter::once(0xFEFFu16)
            .chain(xml.encode_utf16())
            .flat_map(u16::to_le_bytes)
            .collect();
        let decoded = decode_windows_cli_output(&utf16);
        assert_eq!(decoded, xml);
        assert!(is_dev_daemon_config_text(&decoded));

        assert_eq!(parse_windows_dev_check_output("true\n"), Some(true));
        assert_eq!(
            parse_windows_dev_check_output("{\"is_dev\": true}"),
            Some(true)
        );
        assert_eq!(parse_windows_dev_check_output("false\n"), Some(false));
        assert_eq!(
            parse_windows_dev_check_output("{\"is_dev\": false}"),
            Some(false)
        );
    }

    #[test]
    fn proactive_sidecar_retirement_and_staging_sweep_work_cleanly() {
        let base = std::env::temp_dir().join(format!(
            "orbit-retire-sweep-test-{}",
            next_unique_temp_suffix()
        ));
        std::fs::create_dir_all(&base).expect("mkdir");

        // Sidecar retirement renames orbit.exe aside cleanly and restores on failure.
        let sidecar = base.join("orbit.exe");
        std::fs::write(&sidecar, b"fake-exe").expect("write sidecar");
        let retired = retire_bundled_sidecar_before_update(&base).expect("retire sidecar");
        assert!(is_valid_tx_backup_filename(
            retired.file_name().and_then(|n| n.to_str()).unwrap_or("")
        ));
        assert!(!sidecar.exists());
        assert!(retired.is_file());
        restore_retired_sidecar(&base, &retired).expect("restore retired sidecar");
        assert!(sidecar.is_file());
        assert!(!retired.exists());

        // Staging sweep cleans ONLY exact 24-hex orbit-update-* dirs with `.orbit-update-staging`
        // marker, never symlinks, never short/non-hex names, and never the active staging dir.
        let valid_stale = base.join("orbit-update-0123456789abcdef01234567");
        let active_dir = base.join("orbit-update-fedcba9876543210fedcba98");
        let no_marker_dir = base.join("orbit-update-aaaaaaaaaaaaaaaaaaaaaaaa");
        let bad_name_dir = base.join("orbit-update-abcdef123456");
        let keep_dir = base.join("unrelated-dir");
        for d in [
            &valid_stale,
            &active_dir,
            &no_marker_dir,
            &bad_name_dir,
            &keep_dir,
        ] {
            std::fs::create_dir_all(d).expect("mkdir");
        }
        std::fs::write(
            valid_stale.join(UPDATE_STAGING_MARKER_FILENAME),
            b"orbit-update-staging\n",
        )
        .expect("write marker");
        std::fs::write(
            active_dir.join(UPDATE_STAGING_MARKER_FILENAME),
            b"orbit-update-staging\n",
        )
        .expect("write active marker");
        std::fs::write(
            bad_name_dir.join(UPDATE_STAGING_MARKER_FILENAME),
            b"orbit-update-staging\n",
        )
        .expect("write bad-name marker");

        #[cfg(unix)]
        {
            let symlink_target = base.join("symlink-target");
            std::fs::create_dir_all(&symlink_target).expect("mkdir symlink target");
            std::fs::write(
                symlink_target.join(UPDATE_STAGING_MARKER_FILENAME),
                b"orbit-update-staging\n",
            )
            .expect("write target marker");
            let symlink_dir = base.join("orbit-update-bbbbbbbbbbbbbbbbbbbbbbbb");
            std::os::unix::fs::symlink(&symlink_target, &symlink_dir).expect("symlink");

            let removed = sweep_stale_update_staging_dirs_with_active(
                &base,
                Duration::ZERO,
                Some(&active_dir),
            );
            assert_eq!(removed, 1);
            assert!(!valid_stale.exists());
            assert!(active_dir.is_dir(), "active staging dir must be preserved");
            assert!(no_marker_dir.is_dir(), "unmarked dir must be preserved");
            assert!(bad_name_dir.is_dir(), "non-24-hex dir must be preserved");
            assert!(
                symlink_dir.symlink_metadata().is_ok(),
                "symlink must not be removed"
            );
            assert!(symlink_target.is_dir(), "symlink target must remain intact");
            assert!(keep_dir.is_dir());
        }

        #[cfg(not(unix))]
        {
            let removed = sweep_stale_update_staging_dirs_with_active(
                &base,
                Duration::ZERO,
                Some(&active_dir),
            );
            assert_eq!(removed, 1);
            assert!(!valid_stale.exists());
            assert!(active_dir.is_dir());
            assert!(no_marker_dir.is_dir());
            assert!(bad_name_dir.is_dir());
            assert!(keep_dir.is_dir());
        }

        let _ = std::fs::remove_dir_all(&base);
    }
}
