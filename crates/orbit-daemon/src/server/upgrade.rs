//! Daemon self-upgrade orchestration, workspace/git path authorization, and host utilities.

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use orbit_store::OrbitStore;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::git::inspect_git_status;
use crate::server::read_live_daemon_addr;
use crate::workspace_files::canonicalize_workspace_root;

pub(crate) fn hash_payload(val: &serde_json::Value) -> String {
    let mut hasher = Sha256::new();
    hasher.update(val.to_string().as_bytes());
    let digest = hasher.finalize();
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn expand_host_path(raw: &str) -> PathBuf {
    if raw.trim().is_empty() || raw == "~" {
        return crate::platform::resolve_user_home_dir().unwrap_or_else(|| PathBuf::from("."));
    }
    if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix(r"~\"))
        && let Some(home) = crate::platform::resolve_user_home_dir()
    {
        return home.join(rest);
    }
    PathBuf::from(raw)
}

pub(crate) fn audit_entry_to_personal_agent_activity(
    row: orbit_store::audit_chain::AuditEntry,
) -> orbit_protocol::PersonalAgentActivityEntry {
    let details: serde_json::Value =
        serde_json::from_str(&row.details_json).unwrap_or(serde_json::Value::Null);
    let str_field = |key: &str| -> Option<String> {
        details
            .get(key)
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
    };
    let agent_title = str_field("agent_title")
        .or_else(|| row.agent_id.clone())
        .unwrap_or_default();
    let summary = str_field("summary").unwrap_or_default();
    let risk_level = str_field("risk_level");
    let reason = str_field("reason").unwrap_or_default();
    let request_id = str_field("request_id");

    orbit_protocol::PersonalAgentActivityEntry {
        seq: row.seq,
        timestamp_ms: row.timestamp_ms,
        actor: row.actor,
        decision: row.action,
        host_id: row.host_id,
        agent_id: row.agent_id,
        agent_title,
        summary,
        risk_level,
        reason,
        request_id,
    }
}

pub(crate) fn non_empty_trimmed(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

#[cfg(unix)]
fn run_hostname_cmd(program: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(program)
        .args(args)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    stdout.lines().find_map(non_empty_trimmed)
}

pub(crate) fn hostname_string() -> String {
    if let Ok(env_host) = std::env::var("HOSTNAME")
        && let Some(clean) = non_empty_trimmed(&env_host)
    {
        return clean;
    }
    if let Ok(file_host) = std::fs::read_to_string("/etc/hostname")
        && let Some(clean) = non_empty_trimmed(&file_host)
    {
        return clean;
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(clean) = run_hostname_cmd("/usr/sbin/scutil", &["--get", "LocalHostName"])
            .or_else(|| run_hostname_cmd("/usr/sbin/scutil", &["--get", "ComputerName"]))
        {
            return clean;
        }
    }
    #[cfg(unix)]
    {
        if let Some(clean) = run_hostname_cmd("/bin/hostname", &["-s"])
            .or_else(|| run_hostname_cmd("hostname", &["-s"]))
            .or_else(|| run_hostname_cmd("hostname", &[]))
        {
            return clean;
        }
    }
    #[cfg(windows)]
    {
        if let Ok(win_host) = std::env::var("COMPUTERNAME")
            && let Some(clean) = non_empty_trimmed(&win_host)
        {
            return clean;
        }
    }
    "orbit-host".to_string()
}

fn shell_single_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\"'\"'"))
}

#[allow(dead_code)]
fn ps_single_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "''"))
}

#[allow(dead_code)]
pub(crate) fn build_windows_self_upgrade_ps_script(
    install_path: &Path,
    custom_home: Option<&Path>,
    port: u16,
    restart_relay: bool,
) -> String {
    let exe_q = ps_single_quote(&install_path.to_string_lossy());
    let home_prefix = match custom_home {
        Some(h) => format!("'--home', {}, ", ps_single_quote(&h.to_string_lossy())),
        None => String::new(),
    };
    let port_suffix = if port > 0 {
        format!(", '--port', '{port}'")
    } else {
        String::new()
    };
    let mut script = format!(
        "Start-Sleep -Milliseconds 400; & {exe_q} @({home_prefix}'daemon', 'up'{port_suffix}) *>$null"
    );
    if restart_relay {
        script.push_str(&format!(
            "; & {exe_q} @({home_prefix}'relay', 'up') *>$null"
        ));
    }
    script
}

pub(crate) fn daemon_release_asset_name() -> anyhow::Result<&'static str> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Ok("orbit-cli-macos-arm64"),
        ("linux", "x86_64") => Ok("orbit-cli-linux-x64"),
        ("linux", "aarch64") => Ok("orbit-cli-linux-arm64"),
        ("windows", "x86_64") => Ok("orbit-windows-x86_64.exe"),
        (os, arch) => anyhow::bail!("Unsupported platform for self-upgrade: {os}/{arch}"),
    }
}

impl DaemonRuntime {
    /// Download the matching Orbit release binary, verify its SHA-256 against `SHA256SUMS.txt`
    /// from the exact same GitHub Release, verify `--version`, atomically install to
    /// `~/.local/bin/orbit` (or `%USERPROFILE%\.local\bin\orbit.exe` on Windows), and trigger a
    /// detached `orbit daemon up` hot-restart so all `orbit shim` agent & PTY sessions stay alive.
    pub async fn self_upgrade_and_restart(
        &self,
        target_version: Option<String>,
    ) -> anyhow::Result<()> {
        let _upgrade_guard = self.upgrade_lock.lock().await;

        let asset = daemon_release_asset_name()?;
        let home = crate::platform::resolve_user_home_dir()
            .ok_or_else(|| anyhow::anyhow!("Unable to resolve user home directory"))?;
        let install_dir = home.join(".local").join("bin");
        std::fs::create_dir_all(&install_dir)?;
        let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
        let install_path = install_dir.join(exe_name);
        let tmp_name = if cfg!(windows) {
            format!(
                "orbit.upgrade.{}.{}.exe",
                std::process::id(),
                Uuid::new_v4().simple()
            )
        } else {
            format!(
                "orbit.upgrade.{}.{}",
                std::process::id(),
                Uuid::new_v4().simple()
            )
        };
        let tmp_path = install_dir.join(tmp_name);

        let repo = orbit_protocol::configured_github_repo();

        let release_tag = match target_version
            .as_deref()
            .map(str::trim)
            .map(|s| s.trim_start_matches(['v', 'V']))
            .filter(|s| !s.is_empty())
        {
            Some(raw_ver) => {
                if !is_valid_release_semver(raw_ver) {
                    anyhow::bail!("Invalid target version format: {raw_ver}");
                }
                format!("v{raw_ver}")
            }
            None => resolve_latest_github_release_tag(&repo).await?,
        };

        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(90))
            .user_agent(format!("orbit-daemon/{}", env!("CARGO_PKG_VERSION")))
            .build()?;

        let release_base_url = format!("https://github.com/{repo}/releases/download/{release_tag}");
        let verified_sha256 =
            download_and_verify_release_binary(&client, &release_base_url, asset, &tmp_path)
                .await?;

        let check = crate::platform::headless_tokio_command(&tmp_path)
            .arg("--version")
            .output()
            .await;
        match check {
            Ok(out) if out.status.success() => {
                let stdout = String::from_utf8_lossy(&out.stdout);
                if !stdout.trim().to_ascii_lowercase().starts_with("orbit ") {
                    let _ = std::fs::remove_file(&tmp_path);
                    anyhow::bail!("Downloaded binary returned unexpected --version output");
                }
            }
            Ok(out) => {
                let _ = std::fs::remove_file(&tmp_path);
                anyhow::bail!("Downloaded binary failed --version check ({})", out.status);
            }
            Err(e) => {
                let _ = std::fs::remove_file(&tmp_path);
                anyhow::bail!("Downloaded binary could not be executed: {e}");
            }
        }

        if let Err(e) = crate::platform::replace_executable_safely(&tmp_path, &install_path) {
            let _ = std::fs::remove_file(&tmp_path);
            anyhow::bail!("Failed to replace {}: {e}", install_path.display());
        }

        let port = *self.listen_port.read().await;
        let live_listen = read_live_daemon_addr(&self.home_dir);
        let default_home = home.join(".orbit");
        let is_default_home = crate::platform::canonicalize_clean(&self.home_dir)
            .unwrap_or_else(|_| self.home_dir.clone())
            == crate::platform::canonicalize_clean(&default_home).unwrap_or(default_home);

        let restart_relay = detect_running_local_relay(&self.home_dir).await;
        let active_relay_url = self.relay_url.read().await.clone();
        let custom_home = (!is_default_home).then_some(self.home_dir.as_path());
        let restart_script = build_self_upgrade_restart_script_with_opts(
            &install_path,
            custom_home,
            live_listen,
            port,
            active_relay_url.as_deref(),
            restart_relay,
        );

        // Persist exact shim frame cursors before launching the hot-restart script so reattached
        // shims resume strictly after the last consumed frame with zero history replay.
        self.orchestrator.flush_all_shim_cursors().await;

        #[cfg(unix)]
        {
            // Double-fork via subshell `&` and wait on the immediate `sh` wrapper so an active
            // daemon waiting to exit never retains a `<defunct>` zombie `sh` child.
            let detached_script = format!("({restart_script}) </dev/null >/dev/null 2>&1 &");
            let mut cmd = std::process::Command::new("sh");
            cmd.args(["-c", &detached_script])
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null());
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
            let mut child = cmd
                .spawn()
                .map_err(|e| anyhow::anyhow!("Failed to spawn daemon hot-restart: {e}"))?;
            let _ = child.wait();
        }
        #[cfg(windows)]
        {
            let _ = restart_script;
            use std::os::windows::process::CommandExt;
            // Delay 400ms in a detached background PowerShell helper so the current RPC ack flushes
            // cleanly over WebSocket/Relay before `orbit.exe daemon up` restarts the daemon (and
            // optionally `orbit.exe relay up`), matching Unix hot-upgrade behavior.
            let ps_script = build_windows_self_upgrade_ps_script(
                &install_path,
                custom_home,
                port,
                restart_relay,
            );
            let mut cmd = std::process::Command::new("powershell.exe");
            cmd.args([
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle",
                "Hidden",
                "-Command",
                &ps_script,
            ])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .creation_flags(
                crate::platform::WIN_CREATE_NEW_PROCESS_GROUP
                    | crate::platform::WIN_CREATE_NO_WINDOW,
            );
            cmd.spawn()
                .map_err(|e| anyhow::anyhow!("Failed to spawn Windows daemon hot-restart: {e}"))?;
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = restart_script;
        }

        tracing::info!(
            install_path = %install_path.display(),
            release_tag = %release_tag,
            sha256 = %verified_sha256,
            port,
            restart_relay,
            "Scheduled self-upgrade hot-restart via `orbit daemon up`"
        );
        Ok(())
    }
}

pub(crate) fn extract_tag_from_github_release_url(url: &str) -> Option<String> {
    let clean = url.split(['?', '#']).next()?.trim().trim_end_matches('/');
    let (_, after_tag) = clean.rsplit_once("/releases/tag/")?;
    let tag = after_tag.split('/').next()?.trim();
    if tag.is_empty() {
        return None;
    }
    Some(tag.to_string())
}

pub(crate) async fn resolve_latest_github_release_tag(repo: &str) -> anyhow::Result<String> {
    let latest_web_url = format!("https://github.com/{repo}/releases/latest");
    let no_redirect = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(format!("orbit-daemon/{}", env!("CARGO_PKG_VERSION")))
        .build()?;

    let mut web_err: Option<String> = None;
    for use_head in [true, false] {
        let req = if use_head {
            no_redirect.head(&latest_web_url)
        } else {
            no_redirect.get(&latest_web_url)
        };
        match req.send().await {
            Ok(resp) => {
                if resp.status().is_redirection()
                    && let Some(loc) = resp
                        .headers()
                        .get(reqwest::header::LOCATION)
                        .and_then(|v| v.to_str().ok())
                    && let Some(tag) = extract_tag_from_github_release_url(loc)
                {
                    return Ok(tag);
                }
                if let Some(tag) = extract_tag_from_github_release_url(resp.url().as_str()) {
                    return Ok(tag);
                }
                if !use_head {
                    web_err = Some(format!(
                        "HTTP {} without release tag redirect",
                        resp.status()
                    ));
                }
            }
            Err(e) if !use_head => {
                web_err = Some(e.to_string());
            }
            Err(_) => {}
        }
    }

    let api_url = format!("https://api.github.com/repos/{repo}/releases/latest");
    let api_client = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .user_agent(format!("orbit-daemon/{}", env!("CARGO_PKG_VERSION")))
        .build()?;
    let resp = api_client
        .get(&api_url)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| {
            anyhow::anyhow!(
                "Failed to resolve latest Orbit release tag (web redirect: {}; API: {e})",
                web_err.as_deref().unwrap_or("unknown")
            )
        })?;
    if !resp.status().is_success() {
        anyhow::bail!(
            "Failed to resolve latest Orbit release tag (web redirect: {}; API HTTP {})",
            web_err.as_deref().unwrap_or("unknown"),
            resp.status()
        );
    }
    let meta: serde_json::Value = resp.json().await?;
    meta.get("tag_name")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Missing tag_name in GitHub release metadata"))
}

/// Fetch `SHA256SUMS.txt` and `asset` from the exact same release base URL, streaming the binary
/// to `tmp_path` while hashing, and verifying SHA-256 BEFORE marking executable or executing.
pub(crate) async fn download_and_verify_release_binary(
    client: &reqwest::Client,
    release_base_url: &str,
    asset: &str,
    tmp_path: &Path,
) -> anyhow::Result<String> {
    use tokio::io::AsyncWriteExt;

    let base = release_base_url.trim_end_matches('/');
    let sums_url = format!("{base}/{}", orbit_crypto::SHA256SUMS_FILENAME);
    let asset_url = format!("{base}/{asset}");

    let sums_resp = client
        .get(&sums_url)
        .send()
        .await
        .map_err(|e| anyhow::anyhow!("Network error downloading checksums {sums_url}: {e}"))?;
    if !sums_resp.status().is_success() {
        anyhow::bail!(
            "Failed to fetch release checksums {sums_url} (HTTP {}); refusing unverified upgrade",
            sums_resp.status()
        );
    }
    let sums_text = sums_resp
        .text()
        .await
        .map_err(|e| anyhow::anyhow!("Failed to read {sums_url}: {e}"))?;
    let expected_sha256 = orbit_crypto::find_expected_sha256(&sums_text, asset).map_err(|e| {
        anyhow::anyhow!("Release checksum manifest {sums_url} rejected `{asset}`: {e}")
    })?;

    let mut resp = client
        .get(&asset_url)
        .send()
        .await
        .map_err(|e| anyhow::anyhow!("Network error downloading {asset_url}: {e}"))?;
    if !resp.status().is_success() {
        anyhow::bail!("HTTP {} downloading {asset_url}", resp.status());
    }

    let mut file = tokio::fs::File::create(tmp_path).await?;
    let mut hasher = orbit_crypto::Sha256Hasher::new();
    let mut stream_err: Option<anyhow::Error> = None;
    loop {
        match resp.chunk().await {
            Ok(Some(bytes)) => {
                hasher.update(&bytes);
                if let Err(e) = file.write_all(&bytes).await {
                    stream_err = Some(e.into());
                    break;
                }
            }
            Ok(None) => break,
            Err(e) => {
                stream_err = Some(e.into());
                break;
            }
        }
    }
    if let Some(err) = stream_err {
        let _ = tokio::fs::remove_file(tmp_path).await;
        return Err(err);
    }
    if let Err(e) = file.flush().await {
        let _ = tokio::fs::remove_file(tmp_path).await;
        return Err(e.into());
    }
    drop(file);

    let actual_sha256 = hasher.finalize_hex();
    if let Err(err) = orbit_crypto::verify_sha256_hex(asset, &expected_sha256, &actual_sha256) {
        let _ = tokio::fs::remove_file(tmp_path).await;
        anyhow::bail!("SHA-256 verification failed for {asset_url}: {err}");
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(e) = std::fs::set_permissions(tmp_path, std::fs::Permissions::from_mode(0o755)) {
            let _ = std::fs::remove_file(tmp_path);
            return Err(e.into());
        }
    }

    Ok(actual_sha256)
}

pub(crate) fn parse_relay_probe_addr_from_json(raw: &str) -> Option<SocketAddr> {
    let val: serde_json::Value = serde_json::from_str(raw).ok()?;
    let addr_str = val.get("listen_addr")?.as_str()?;
    let addr = addr_str.parse::<SocketAddr>().ok()?;
    Some(match addr {
        SocketAddr::V4(v4) if v4.ip().is_unspecified() => {
            SocketAddr::from(([127, 0, 0, 1], v4.port()))
        }
        SocketAddr::V6(v6) if v6.ip().is_unspecified() => {
            SocketAddr::from((std::net::Ipv6Addr::LOCALHOST, v6.port()))
        }
        explicit => explicit,
    })
}

pub(crate) async fn detect_running_local_relay(home_dir: &Path) -> bool {
    let relay_cfg_path = home_dir.join("relay.json");
    let Ok(raw) = std::fs::read_to_string(&relay_cfg_path) else {
        return false;
    };
    let probe_addr = parse_relay_probe_addr_from_json(&raw)
        .unwrap_or_else(|| SocketAddr::from(([127, 0, 0, 1], 7878)));
    let Ok(client) = reqwest::Client::builder()
        .timeout(Duration::from_millis(500))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
    else {
        return false;
    };
    let Ok(resp) = client
        .get(format!("http://{probe_addr}/healthz"))
        .send()
        .await
    else {
        return false;
    };
    if resp.status() != reqwest::StatusCode::OK {
        return false;
    }
    if resp.content_length().is_some_and(|len| len > 64) {
        return false;
    }
    resp.text()
        .await
        .map(|body| body.trim() == "ok")
        .unwrap_or(false)
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) fn build_self_upgrade_restart_script_with_opts(
    install_path: &Path,
    custom_home_dir: Option<&Path>,
    listen_addr: Option<SocketAddr>,
    port: u16,
    relay_url: Option<&str>,
    restart_relay: bool,
) -> String {
    let sq_bin = shell_single_quote(&install_path.to_string_lossy());
    let home_flag = custom_home_dir
        .map(|h| format!(" --home {}", shell_single_quote(&h.to_string_lossy())))
        .unwrap_or_default();
    let listen_flag = if let Some(addr) = listen_addr {
        format!(" --listen {}", shell_single_quote(&addr.to_string()))
    } else if port > 0 {
        format!(" --port {port}")
    } else {
        String::new()
    };
    let relay_flag = relay_url
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|r| format!(" --relay {}", shell_single_quote(r)))
        .unwrap_or_default();
    let relay_suffix = if restart_relay {
        format!(" && ({sq_bin}{home_flag} relay up >/dev/null 2>&1 || true)")
    } else {
        String::new()
    };
    format!("sleep 0.35 && {sq_bin}{home_flag} daemon up{listen_flag}{relay_flag}{relay_suffix}")
}

#[cfg(test)]
pub(crate) fn build_self_upgrade_restart_script(
    install_path: &Path,
    custom_home_dir: Option<&Path>,
    port: u16,
    restart_relay: bool,
) -> String {
    build_self_upgrade_restart_script_with_opts(
        install_path,
        custom_home_dir,
        None,
        port,
        None,
        restart_relay,
    )
}

/// Strictly validate a release semver tag (`X.Y.Z` with optional `-prerelease`) before
/// interpolating it into a GitHub Releases download URL, preventing path traversal (`../`).
pub(crate) fn is_valid_release_semver(ver: &str) -> bool {
    if ver.is_empty() || ver.len() > 64 {
        return false;
    }
    let (core, prerelease) = match ver.split_once('-') {
        Some((c, p)) => (c, Some(p)),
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
        return false;
    }
    if let Some(pre) = prerelease {
        if pre.is_empty() || pre.contains("..") {
            return false;
        }
        return pre
            .bytes()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == b'.' || ch == b'-');
    }
    true
}

pub(crate) fn is_user_home_dir_path(candidate: &Path) -> bool {
    let Some(home) = crate::platform::resolve_user_home_dir() else {
        return false;
    };
    let canon_home = std::fs::canonicalize(&home).unwrap_or(home);
    let canon_candidate =
        std::fs::canonicalize(candidate).unwrap_or_else(|_| candidate.to_path_buf());
    canon_candidate == canon_home
}

pub(crate) async fn authorize_optional_skills_cwd(
    store: &Arc<OrbitStore>,
    cwd: Option<String>,
) -> Result<Option<String>, String> {
    let Some(raw) = cwd else {
        return Ok(None);
    };
    if raw.trim().is_empty() || raw == "~" {
        return Ok(None);
    }
    let expanded = expand_host_path(&raw);
    if is_user_home_dir_path(&expanded) {
        return Ok(None);
    }
    let canonical = authorize_workspace_mutation_cwd(store, &expanded).await?;
    Ok(Some(canonical.to_string_lossy().to_string()))
}

/// Authorize `cwd` for Path Rules RPCs:
/// - Empty, `"~"`, or expanded `$HOME` maps to `Ok(None)` (`UserGlobal`-only `~/.orbit/rules/*.md`).
/// - Any other path MUST pass `authorize_workspace_mutation_cwd` BEFORE any filesystem access.
pub(crate) async fn authorize_path_rules_cwd(
    store: &Arc<OrbitStore>,
    raw_cwd: &str,
) -> Result<Option<PathBuf>, String> {
    if raw_cwd.trim().is_empty() || raw_cwd == "~" {
        return Ok(None);
    }
    let resolved = expand_host_path(raw_cwd);
    if is_user_home_dir_path(&resolved) {
        return Ok(None);
    }
    authorize_workspace_mutation_cwd(store, &resolved)
        .await
        .map(Some)
}

/// Verify that a workspace mutation `cwd` is strictly contained within (equals or is a
/// subdirectory of) a registered workspace, agent `cwd`, synced host project directory, or
/// discovered project root on this host — preventing mutations in arbitrary host directories
/// such as `~/.ssh`, `$HOME`, `/`, or `/etc`.
pub(crate) async fn authorize_workspace_mutation_cwd(
    store: &Arc<OrbitStore>,
    resolved_cwd: &Path,
) -> Result<PathBuf, String> {
    let store_owned = Arc::clone(store);
    let cwd_owned = resolved_cwd.to_path_buf();
    tokio::task::spawn_blocking(move || {
        authorize_workspace_mutation_cwd_sync(&store_owned, &cwd_owned)
    })
    .await
    .map_err(|_| "Workspace authorization task cancelled".to_string())?
}

/// Authorize an optional External MCP workspace `cwd` against registered/discovered host
/// workspaces, rejecting raw `..` segments or arbitrary directories outside registered projects.
pub(crate) async fn authorize_optional_mcp_cwd(
    store: &Arc<OrbitStore>,
    cwd: Option<String>,
) -> Result<Option<PathBuf>, String> {
    let Some(raw) = cwd.as_deref().filter(|s| !s.trim().is_empty()) else {
        return Ok(None);
    };
    let expanded = expand_host_path(raw);
    if expanded
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err("Workspace path must not contain `..` traversal segments".to_string());
    }
    let authorized = authorize_workspace_mutation_cwd(store, &expanded).await?;
    Ok(Some(authorized))
}

/// Strictly resolve the owning MCP server name and persisted workspace `cwd` for a stored
/// artifact revision (`artifact_id`, optional `artifact_version`).
///
/// SECURITY: Never accepts caller-supplied `server_name` or active-agent `cwd`, preventing
/// cross-project server hijacking when identically named servers exist in multiple repos.
pub(crate) async fn resolve_bound_artifact_mcp_owner(
    store: &Arc<OrbitStore>,
    artifact_id: &str,
    artifact_version: Option<u32>,
) -> Result<(String, Option<PathBuf>), (&'static str, String)> {
    let aid_lookup = artifact_id.trim().to_string();
    if aid_lookup.is_empty() {
        return Err((
            "artifact_not_found",
            "Artifact ID must not be empty".to_string(),
        ));
    }
    let store_lookup = Arc::clone(store);
    let lookup_res = tokio::task::spawn_blocking(move || {
        let detail = store_lookup.get_artifact(&aid_lookup, artifact_version)?;
        let ws_cwd = detail
            .as_ref()
            .and_then(|d| {
                store_lookup
                    .get_workspace(&d.summary.workspace_id)
                    .ok()
                    .flatten()
            })
            .map(|w| PathBuf::from(w.cwd));
        Ok::<_, orbit_store::StoreError>((detail, ws_cwd))
    })
    .await;

    let (detail, ws_cwd) = match lookup_res {
        Ok(Ok(pair)) => pair,
        Ok(Err(e)) => return Err(("artifact_lookup_failed", e.to_string())),
        Err(e) => return Err(("artifact_lookup_failed", e.to_string())),
    };

    let Some(detail) = detail else {
        return Err((
            "artifact_not_found",
            format!("Artifact `{artifact_id}` not found"),
        ));
    };

    let Some(owner_server) = detail
        .summary
        .mcp_server_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
    else {
        return Err((
            "artifact_mcp_server_unbound",
            format!(
                "Artifact `{artifact_id}` (v{}) is not bound to an owning external MCP server",
                detail.summary.version
            ),
        ));
    };

    Ok((owner_server, ws_cwd))
}

/// Authorize an optional Lifecycle Hooks workspace `cwd` against registered/discovered host
/// workspaces (`None`, `""`, or `"~"` maps to user-global hooks only).
pub(crate) async fn authorize_optional_hooks_cwd(
    store: &Arc<OrbitStore>,
    cwd: Option<String>,
) -> Result<Option<PathBuf>, String> {
    let Some(raw) = cwd.as_deref().filter(|s| !s.trim().is_empty() && *s != "~") else {
        return Ok(None);
    };
    let expanded = expand_host_path(raw);
    if expanded
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err("Workspace path must not contain `..` traversal segments".to_string());
    }
    let authorized = authorize_workspace_mutation_cwd(store, &expanded).await?;
    Ok(Some(authorized))
}

pub(crate) fn authorize_workspace_mutation_cwd_sync(
    store: &OrbitStore,
    resolved_cwd: &Path,
) -> Result<PathBuf, String> {
    let canon_cwd = canonicalize_workspace_root(resolved_cwd)?;
    let mut candidate_roots: Vec<String> = Vec::new();

    if let Ok(workspaces) = store.list_workspaces() {
        for ws in workspaces {
            candidate_roots.push(ws.cwd);
            if let Some(root) = ws.project_root {
                candidate_roots.push(root);
            }
            if let Some(src) = ws.source_cwd {
                candidate_roots.push(src);
            }
        }
    }
    if let Ok(agents) = store.list_agents(None) {
        for ag in agents {
            candidate_roots.push(ag.cwd);
        }
    }
    if let Ok(sync_state) = store.get_host_sync_state() {
        for proj in sync_state.projects {
            candidate_roots.extend(proj.directories);
        }
    }
    for dp in crate::discovery::discover_host_projects(store) {
        candidate_roots.push(dp.path);
    }

    for raw_root in candidate_roots {
        if raw_root.trim().is_empty() {
            continue;
        }
        let expanded = expand_host_path(&raw_root);
        // `canonicalize_workspace_root` automatically filters out `/`, `$HOME`, `.git`, and missing dirs.
        if let Ok(canon_root) = canonicalize_workspace_root(&expanded)
            && (canon_cwd == canon_root || canon_cwd.starts_with(&canon_root))
        {
            return Ok(canon_cwd);
        }
    }

    Err(format!(
        "Workspace `{}` is not a registered or discovered project directory on this host",
        canon_cwd.display()
    ))
}

/// Authorize a repository-wide Git mutation (`commit`, `push`, `create_pr`):
/// both the requested `cwd` AND the resolved Git repository top-level root must be authorized
/// so a subdirectory workspace cannot commit, push, or open a PR covering sibling directories
/// outside its authorized workspace root.
pub(crate) async fn authorize_git_repo_root_mutation(
    store: &Arc<OrbitStore>,
    resolved_cwd: &Path,
) -> Result<PathBuf, (String, &'static str)> {
    let authorized_cwd = authorize_workspace_mutation_cwd(store, resolved_cwd)
        .await
        .map_err(|e| (e, "git_mutation_denied"))?;
    let repo_root = crate::git_write::resolve_repo_root(&authorized_cwd)
        .await
        .map_err(|e| (e.to_string(), e.code()))?;
    authorize_workspace_mutation_cwd(store, &repo_root)
        .await
        .map_err(|e| {
            (
                format!(
                    "Repository root `{}` is outside authorized workspace scope: {e}",
                    repo_root.display()
                ),
                "git_mutation_denied",
            )
        })?;
    Ok(repo_root)
}

/// Derive a normalized repo-root-relative subdirectory prefix for a requested `cwd` that may have
/// been removed by a repository-level mutation (e.g. stash/rebase removing a branch-only subdir),
/// canonicalizing the nearest existing ancestor so symlinked roots (e.g. `/var` -> `/private/var`)
/// resolve accurately. Returns `None` if a clean non-escaping relative prefix cannot be proved.
pub(crate) async fn derive_relative_subdir_prefix(
    requested_resolved: &Path,
    repo_root: &Path,
) -> Option<String> {
    let canon_root = crate::platform::canonicalize_clean_async(repo_root)
        .await
        .unwrap_or_else(|_| repo_root.to_path_buf());
    let mut missing_tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cursor = requested_resolved.to_path_buf();
    loop {
        if tokio::fs::metadata(&cursor).await.is_ok() {
            let mut rebuilt = crate::platform::canonicalize_clean_async(&cursor)
                .await
                .unwrap_or(cursor);
            for part in missing_tail.into_iter().rev() {
                rebuilt.push(part);
            }
            let rel = rebuilt.strip_prefix(&canon_root).ok()?;
            let mut parts: Vec<String> = Vec::new();
            for comp in rel.components() {
                match comp {
                    std::path::Component::Normal(os) => {
                        parts.push(os.to_string_lossy().into_owned());
                    }
                    std::path::Component::CurDir => {}
                    _ => return None,
                }
            }
            return Some(parts.join("/"));
        }
        let name = cursor.file_name()?.to_os_string();
        missing_tail.push(name);
        if !cursor.pop() {
            return None;
        }
    }
}

/// Inspect Git status consistently with the caller's requested `cwd` (`requested_resolved` /
/// `raw_cwd`) after repository-level mutations (Commit, Push, Create PR, Stash, Rebase) so
/// `status.cwd` and `status.repo_prefix` always align (`R17-P1-1`).
///
/// Inspects `requested_resolved` directly when it still exists as a directory; falls back to
/// `fallback_repo_root` only if the mutation removed `requested_resolved`, while deriving the exact
/// relative `repo_prefix` (or `None` if unmappable — never misreporting `Some("")` for a subdir).
pub(crate) async fn inspect_git_status_for_request_cwd(
    requested_resolved: &Path,
    fallback_repo_root: &Path,
    raw_cwd: &str,
) -> orbit_protocol::GitStatusSnapshot {
    let mut status = if tokio::fs::metadata(requested_resolved)
        .await
        .is_ok_and(|m| m.is_dir())
    {
        inspect_git_status(requested_resolved).await
    } else {
        let mut fallback = inspect_git_status(fallback_repo_root).await;
        fallback.repo_prefix =
            derive_relative_subdir_prefix(requested_resolved, fallback_repo_root).await;
        fallback
    };
    status.cwd = raw_cwd.to_string();
    status
}
