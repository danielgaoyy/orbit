//! Safe OS system-proxy discovery and loopback `NO_PROXY` hygiene for provider & ACP child processes.
//!
//! When `orbit daemon` runs as a GUI/launchd/systemd/Windows service, it often lacks terminal
//! `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` environment variables even though the user has an
//! OS-level system proxy active (e.g., Clash / Mihomo / Surge / corporate proxy). Without those
//! variables, child runtimes such as `hermes acp` fail OAuth token refreshes and fall into
//! credential cooldowns. Conversely, injecting a proxy without loopback exclusions (`127.0.0.1`,
//! `localhost`, `::1`, `*.localhost`) breaks local Orbit MCP discovery (`127.0.0.1:<port>/mcp/agents`).
//!
//! This module:
//! - Never overrides explicit proxy variables already present in the child map or parent process.
//! - Uses bounded, zero-`unsafe` OS probes with a short in-process TTL cache (`15s`).
//! - Prefers HTTP(S) proxies over SOCKS when both are enabled (so Python `httpx` clients without
//!   `socksio` do not crash on `ALL_PROXY=socks5://...`).
//! - Always merges loopback bypass entries into `NO_PROXY` and `no_proxy` whenever any proxy is active.

use std::collections::{HashMap, HashSet};
use std::ffi::{OsStr, OsString};
use std::sync::{OnceLock, RwLock};
use std::time::{Duration, Instant};

/// Required loopback exclusions merged into `NO_PROXY` / `no_proxy` whenever a proxy is active.
pub const LOOPBACK_NO_PROXY_ENTRIES: &[&str] = &["127.0.0.1", "localhost", "::1", "*.localhost"];

const PROXY_ENV_KEYS: &[&str] = &[
    "HTTP_PROXY",
    "http_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "ALL_PROXY",
    "all_proxy",
];

const SYSTEM_PROXY_CACHE_TTL: Duration = Duration::from_secs(15);
#[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
const SYSTEM_PROXY_PROBE_TIMEOUT: Duration = Duration::from_millis(500);

/// Normalized outbound proxy URLs detected from the host operating system's network settings.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DetectedSystemProxy {
    pub http_proxy: Option<String>,
    pub https_proxy: Option<String>,
    pub all_proxy: Option<String>,
    pub no_proxy: Option<String>,
}

impl DetectedSystemProxy {
    pub fn is_empty(&self) -> bool {
        self.http_proxy.is_none() && self.https_proxy.is_none() && self.all_proxy.is_none()
    }
}

struct CachedProxyEntry {
    fetched_at: Instant,
    proxy: Option<DetectedSystemProxy>,
}

static SYSTEM_PROXY_CACHE: OnceLock<RwLock<Option<CachedProxyEntry>>> = OnceLock::new();

fn is_system_proxy_probe_disabled() -> bool {
    std::env::var("ORBIT_DISABLE_SYSTEM_PROXY_PROBE").is_ok_and(|v| {
        matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}

fn sanitize_proxy_host(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'');
    if trimmed.is_empty()
        || trimmed
            .chars()
            .any(|c| c.is_ascii_whitespace() || c.is_control() || matches!(c, '/' | '@' | '\\'))
    {
        return None;
    }
    Some(trimmed.to_string())
}

fn format_proxy_url(scheme: &str, host: &str, port: u16) -> Option<String> {
    if port == 0 {
        return None;
    }
    let clean_host = sanitize_proxy_host(host)?;
    if clean_host.contains(':') && !clean_host.starts_with('[') {
        Some(format!("{scheme}://[{clean_host}]:{port}"))
    } else {
        Some(format!("{scheme}://{clean_host}:{port}"))
    }
}

fn normalize_proxy_endpoint(default_scheme: &str, raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'');
    if trimmed.is_empty()
        || trimmed
            .chars()
            .any(|c| c.is_ascii_whitespace() || c.is_control())
    {
        return None;
    }
    if trimmed.contains("://") {
        // Reject embedded credentials so we never scrape proxy secrets from OS settings.
        if let Some((_, rest)) = trimmed.split_once("://") {
            let authority = rest.split('/').next().unwrap_or(rest);
            if authority.contains('@') {
                return None;
            }
        }
        return Some(trimmed.to_string());
    }
    if trimmed.contains('@') {
        return None;
    }
    Some(format!("{default_scheme}://{trimmed}"))
}

/// Merge mandatory loopback entries (`127.0.0.1`, `localhost`, `::1`, `*.localhost`) into an
/// existing comma-separated `NO_PROXY` string without duplicating existing tokens.
pub fn merge_loopback_no_proxy(existing: Option<&str>) -> String {
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<String> = Vec::new();
    if let Some(raw) = existing {
        for part in raw.split([',', ';']) {
            let trimmed = part.trim();
            if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("<local>") {
                continue;
            }
            let key = trimmed.to_ascii_lowercase();
            if seen.insert(key) {
                out.push(trimmed.to_string());
            }
        }
    }
    for entry in LOOPBACK_NO_PROXY_ENTRIES {
        let key = entry.to_ascii_lowercase();
        if seen.insert(key) {
            out.push((*entry).to_string());
        }
    }
    out.join(",")
}

/// Parse `/usr/sbin/scutil --proxy` output on macOS into a [`DetectedSystemProxy`].
pub fn parse_macos_scutil_proxy(raw: &str) -> DetectedSystemProxy {
    let mut http_enabled = false;
    let mut http_host: Option<String> = None;
    let mut http_port: Option<u16> = None;

    let mut https_enabled = false;
    let mut https_host: Option<String> = None;
    let mut https_port: Option<u16> = None;

    let mut socks_enabled = false;
    let mut socks_host: Option<String> = None;
    let mut socks_port: Option<u16> = None;

    let mut in_exceptions = false;
    let mut exceptions: Vec<String> = Vec::new();

    for line in raw.lines() {
        let trimmed = line.trim();
        if in_exceptions {
            if trimmed == "}" {
                in_exceptions = false;
                continue;
            }
            if let Some((_, val)) = trimmed.split_once(':') {
                let entry = val.trim();
                if !entry.is_empty() {
                    exceptions.push(entry.to_string());
                }
            }
            continue;
        }
        if trimmed.starts_with("ExceptionsList") && trimmed.contains('{') {
            in_exceptions = true;
            continue;
        }
        let Some((k, v)) = trimmed.split_once(':') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "HTTPEnable" => http_enabled = val == "1",
            "HTTPProxy" => http_host = sanitize_proxy_host(val),
            "HTTPPort" => http_port = val.parse::<u16>().ok().filter(|&p| p > 0),
            "HTTPSEnable" => https_enabled = val == "1",
            "HTTPSProxy" => https_host = sanitize_proxy_host(val),
            "HTTPSPort" => https_port = val.parse::<u16>().ok().filter(|&p| p > 0),
            "SOCKSEnable" => socks_enabled = val == "1",
            "SOCKSProxy" => socks_host = sanitize_proxy_host(val),
            "SOCKSPort" => socks_port = val.parse::<u16>().ok().filter(|&p| p > 0),
            _ => {}
        }
    }

    let http_proxy = if http_enabled {
        http_host
            .as_deref()
            .zip(http_port)
            .and_then(|(h, p)| format_proxy_url("http", h, p))
    } else {
        None
    };
    let https_proxy = if https_enabled {
        https_host
            .as_deref()
            .zip(https_port)
            .and_then(|(h, p)| format_proxy_url("http", h, p))
    } else {
        None
    };
    // Only emit `ALL_PROXY=socks5://...` when neither HTTP nor HTTPS proxy is configured.
    // Mixed-port tools (Clash/Mihomo/Surge) enable both HTTP and SOCKS, and setting `ALL_PROXY`
    // to SOCKS causes Python `httpx` clients without `socksio` to fail before using `HTTPS_PROXY`.
    let all_proxy = if http_proxy.is_none() && https_proxy.is_none() && socks_enabled {
        socks_host
            .as_deref()
            .zip(socks_port)
            .and_then(|(h, p)| format_proxy_url("socks5", h, p))
    } else {
        None
    };
    let no_proxy = if exceptions.is_empty() {
        None
    } else {
        Some(exceptions.join(","))
    };

    DetectedSystemProxy {
        http_proxy,
        https_proxy,
        all_proxy,
        no_proxy,
    }
}

/// Parse Windows `HKCU\...\Internet Settings` `ProxyEnable`, `ProxyServer`, and `ProxyOverride`.
pub fn parse_windows_internet_settings(
    proxy_enable: bool,
    proxy_server: &str,
    proxy_override: Option<&str>,
) -> DetectedSystemProxy {
    if !proxy_enable {
        return DetectedSystemProxy::default();
    }
    let trimmed = proxy_server.trim();
    if trimmed.is_empty() {
        return DetectedSystemProxy::default();
    }

    let mut http_proxy: Option<String> = None;
    let mut https_proxy: Option<String> = None;
    let mut socks_proxy: Option<String> = None;

    if trimmed.contains('=') {
        for segment in trimmed.split(';') {
            let Some((proto, addr)) = segment.trim().split_once('=') else {
                continue;
            };
            match proto.trim().to_ascii_lowercase().as_str() {
                "http" => http_proxy = normalize_proxy_endpoint("http", addr),
                "https" => https_proxy = normalize_proxy_endpoint("http", addr),
                "socks" | "socks5" => socks_proxy = normalize_proxy_endpoint("socks5", addr),
                _ => {}
            }
        }
    } else if let Some(url) = normalize_proxy_endpoint("http", trimmed) {
        http_proxy = Some(url.clone());
        https_proxy = Some(url);
    }

    let all_proxy = if http_proxy.is_none() && https_proxy.is_none() {
        socks_proxy
    } else {
        None
    };
    let no_proxy = proxy_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|raw| {
            raw.split(';')
                .map(str::trim)
                .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("<local>"))
                .collect::<Vec<_>>()
                .join(",")
        })
        .filter(|s| !s.is_empty());

    DetectedSystemProxy {
        http_proxy,
        https_proxy,
        all_proxy,
        no_proxy,
    }
}

/// Parse `reg query` output for Windows `Internet Settings`.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn parse_windows_reg_query_output(raw: &str) -> DetectedSystemProxy {
    let mut enabled = false;
    let mut server = String::new();
    let mut override_val: Option<String> = None;

    for line in raw.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 3 {
            continue;
        }
        let name = parts[0];
        let value = parts[2..].join(" ");
        if name.eq_ignore_ascii_case("ProxyEnable") {
            let v = value.trim().to_ascii_lowercase();
            enabled = v == "0x1" || v == "1";
        } else if name.eq_ignore_ascii_case("ProxyServer") {
            server = value;
        } else if name.eq_ignore_ascii_case("ProxyOverride") {
            override_val = Some(value);
        }
    }

    parse_windows_internet_settings(enabled, &server, override_val.as_deref())
}

fn map_has_proxy_env(env: &HashMap<String, String>) -> bool {
    PROXY_ENV_KEYS
        .iter()
        .any(|k| env.get(*k).is_some_and(|v| !v.trim().is_empty()))
}

fn process_has_proxy_env() -> bool {
    PROXY_ENV_KEYS.iter().any(|k| {
        std::env::var_os(k)
            .and_then(|v| v.into_string().ok())
            .is_some_and(|v| !v.trim().is_empty())
    })
}

fn existing_no_proxy_from_map_or_env(env: &HashMap<String, String>) -> Option<String> {
    env.get("NO_PROXY")
        .or_else(|| env.get("no_proxy"))
        .filter(|v| !v.trim().is_empty())
        .cloned()
        .or_else(|| {
            std::env::var("NO_PROXY")
                .ok()
                .filter(|v| !v.trim().is_empty())
        })
        .or_else(|| {
            std::env::var("no_proxy")
                .ok()
                .filter(|v| !v.trim().is_empty())
        })
}

/// Apply optional detected OS system proxy and mandatory loopback `NO_PROXY` hygiene into an env map.
///
/// `parent_has_proxy` allows unit tests to control inherited process proxy presence deterministically.
pub fn apply_proxy_and_loopback_hygiene_to_map_with_parent(
    env: &mut HashMap<String, String>,
    detected: Option<&DetectedSystemProxy>,
    parent_has_proxy: bool,
    parent_no_proxy: Option<&str>,
) {
    let mut proxy_active = map_has_proxy_env(env) || parent_has_proxy;
    let mut detected_no_proxy: Option<&str> = None;

    if !proxy_active && let Some(sys) = detected.filter(|d| !d.is_empty()) {
        if let Some(ref http) = sys.http_proxy {
            env.insert("HTTP_PROXY".to_string(), http.clone());
            env.insert("http_proxy".to_string(), http.clone());
            proxy_active = true;
        }
        if let Some(ref https) = sys.https_proxy {
            env.insert("HTTPS_PROXY".to_string(), https.clone());
            env.insert("https_proxy".to_string(), https.clone());
            proxy_active = true;
        } else if let Some(ref http) = sys.http_proxy {
            env.insert("HTTPS_PROXY".to_string(), http.clone());
            env.insert("https_proxy".to_string(), http.clone());
        }
        if let Some(ref all) = sys.all_proxy {
            env.insert("ALL_PROXY".to_string(), all.clone());
            env.insert("all_proxy".to_string(), all.clone());
            proxy_active = true;
        }
        detected_no_proxy = sys.no_proxy.as_deref();
    }

    if proxy_active {
        let base_no_proxy = env
            .get("NO_PROXY")
            .or_else(|| env.get("no_proxy"))
            .map(String::as_str)
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parent_no_proxy.filter(|s| !s.trim().is_empty()))
            .or(detected_no_proxy);
        let merged = merge_loopback_no_proxy(base_no_proxy);
        env.insert("NO_PROXY".to_string(), merged.clone());
        env.insert("no_proxy".to_string(), merged);
    }
}

/// Apply OS system proxy (if no explicit proxy is configured) and loopback `NO_PROXY` hygiene into
/// a spawn env map (e.g., `ShimSpawnSpec::env`).
pub async fn apply_system_proxy_to_map(env: &mut HashMap<String, String>) {
    let parent_has = process_has_proxy_env();
    let detected = if !map_has_proxy_env(env) && !parent_has {
        resolve_system_proxy().await
    } else {
        None
    };
    let parent_no = existing_no_proxy_from_map_or_env(env);
    apply_proxy_and_loopback_hygiene_to_map_with_parent(
        env,
        detected.as_ref(),
        parent_has,
        parent_no.as_deref(),
    );
}

/// Apply OS system proxy (if no explicit proxy is configured) and loopback `NO_PROXY` hygiene onto
/// a `tokio::process::Command` (e.g., `probe_acp_agent` / `probe_acp_agent_models`).
pub async fn apply_system_proxy_to_command(cmd: &mut tokio::process::Command) {
    let explicit: HashMap<OsString, Option<OsString>> = cmd
        .as_std()
        .get_envs()
        .map(|(k, v)| (k.to_os_string(), v.map(OsStr::to_os_string)))
        .collect();

    let cmd_has_proxy = PROXY_ENV_KEYS.iter().any(|k| {
        explicit
            .get(OsStr::new(k))
            .and_then(|v| v.as_ref())
            .and_then(|v| v.to_str())
            .is_some_and(|s| !s.trim().is_empty())
    });
    let parent_has_proxy = PROXY_ENV_KEYS.iter().any(|k| {
        if explicit.contains_key(OsStr::new(k)) {
            return false;
        }
        std::env::var_os(k)
            .and_then(|v| v.into_string().ok())
            .is_some_and(|s| !s.trim().is_empty())
    });

    let mut proxy_active = cmd_has_proxy || parent_has_proxy;
    let mut detected_no_proxy: Option<String> = None;

    if !proxy_active
        && let Some(sys) = resolve_system_proxy().await
        && !sys.is_empty()
    {
        if let Some(ref http) = sys.http_proxy {
            cmd.env("HTTP_PROXY", http);
            cmd.env("http_proxy", http);
            proxy_active = true;
        }
        if let Some(ref https) = sys.https_proxy {
            cmd.env("HTTPS_PROXY", https);
            cmd.env("https_proxy", https);
            proxy_active = true;
        } else if let Some(ref http) = sys.http_proxy {
            cmd.env("HTTPS_PROXY", http);
            cmd.env("https_proxy", http);
        }
        if let Some(ref all) = sys.all_proxy {
            cmd.env("ALL_PROXY", all);
            cmd.env("all_proxy", all);
            proxy_active = true;
        }
        detected_no_proxy = sys.no_proxy;
    }

    if proxy_active {
        let base_no_proxy = explicit
            .get(OsStr::new("NO_PROXY"))
            .or_else(|| explicit.get(OsStr::new("no_proxy")))
            .and_then(|v| v.as_ref())
            .and_then(|v| v.to_str())
            .filter(|s| !s.trim().is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                std::env::var("NO_PROXY")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
            })
            .or_else(|| {
                std::env::var("no_proxy")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
            })
            .or(detected_no_proxy);
        let merged = merge_loopback_no_proxy(base_no_proxy.as_deref());
        cmd.env("NO_PROXY", &merged);
        cmd.env("no_proxy", &merged);
    }
}

/// Detect the host OS's active system proxy with a short in-process TTL cache (`15s`).
pub async fn resolve_system_proxy() -> Option<DetectedSystemProxy> {
    if is_system_proxy_probe_disabled() {
        return None;
    }
    let cache = SYSTEM_PROXY_CACHE.get_or_init(|| RwLock::new(None));
    if let Ok(guard) = cache.read()
        && let Some(ref entry) = *guard
        && entry.fetched_at.elapsed() < SYSTEM_PROXY_CACHE_TTL
    {
        return entry.proxy.clone();
    }

    let probed = probe_os_system_proxy().await.filter(|p| !p.is_empty());
    if let Ok(mut guard) = cache.write() {
        *guard = Some(CachedProxyEntry {
            fetched_at: Instant::now(),
            proxy: probed.clone(),
        });
    }
    probed
}

#[cfg(target_os = "macos")]
async fn probe_os_system_proxy() -> Option<DetectedSystemProxy> {
    let mut cmd = crate::headless_tokio_command("/usr/sbin/scutil");
    cmd.arg("--proxy")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(SYSTEM_PROXY_PROBE_TIMEOUT, cmd.output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    Some(parse_macos_scutil_proxy(&text))
}

#[cfg(target_os = "windows")]
async fn probe_os_system_proxy() -> Option<DetectedSystemProxy> {
    let mut cmd = crate::headless_tokio_command("reg");
    cmd.args([
        "query",
        r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
    ])
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::null())
    .kill_on_drop(true);
    let output = tokio::time::timeout(SYSTEM_PROXY_PROBE_TIMEOUT, cmd.output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    Some(parse_windows_reg_query_output(&text))
}

#[cfg(target_os = "linux")]
async fn probe_os_system_proxy() -> Option<DetectedSystemProxy> {
    // Only attempt GNOME `gsettings` when a desktop session bus is present; skip fast on headless servers.
    if std::env::var_os("DBUS_SESSION_BUS_ADDRESS").is_none()
        && std::env::var_os("DISPLAY").is_none()
        && std::env::var_os("WAYLAND_DISPLAY").is_none()
    {
        return None;
    }
    async fn gsettings_get(schema: &str, key: &str) -> Option<String> {
        let mut cmd = crate::headless_tokio_command("gsettings");
        cmd.args(["get", schema, key])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        let output = tokio::time::timeout(SYSTEM_PROXY_PROBE_TIMEOUT, cmd.output())
            .await
            .ok()?
            .ok()?;
        if !output.status.success() {
            return None;
        }
        Some(
            String::from_utf8_lossy(&output.stdout)
                .trim()
                .trim_matches('\'')
                .to_string(),
        )
    }

    if gsettings_get("org.gnome.system.proxy", "mode")
        .await
        .as_deref()
        != Some("manual")
    {
        return None;
    }
    let http_host = gsettings_get("org.gnome.system.proxy.http", "host").await;
    let http_port = gsettings_get("org.gnome.system.proxy.http", "port")
        .await
        .and_then(|p| p.parse::<u16>().ok())
        .filter(|&p| p > 0);
    let https_host = gsettings_get("org.gnome.system.proxy.https", "host").await;
    let https_port = gsettings_get("org.gnome.system.proxy.https", "port")
        .await
        .and_then(|p| p.parse::<u16>().ok())
        .filter(|&p| p > 0);
    let socks_host = gsettings_get("org.gnome.system.proxy.socks", "host").await;
    let socks_port = gsettings_get("org.gnome.system.proxy.socks", "port")
        .await
        .and_then(|p| p.parse::<u16>().ok())
        .filter(|&p| p > 0);

    let http_proxy = http_host
        .as_deref()
        .zip(http_port)
        .and_then(|(h, p)| format_proxy_url("http", h, p));
    let https_proxy = https_host
        .as_deref()
        .zip(https_port)
        .and_then(|(h, p)| format_proxy_url("http", h, p));
    let all_proxy = if http_proxy.is_none() && https_proxy.is_none() {
        socks_host
            .as_deref()
            .zip(socks_port)
            .and_then(|(h, p)| format_proxy_url("socks5", h, p))
    } else {
        None
    };

    Some(DetectedSystemProxy {
        http_proxy,
        https_proxy,
        all_proxy,
        no_proxy: None,
    })
}

#[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
async fn probe_os_system_proxy() -> Option<DetectedSystemProxy> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macos_scutil_mixed_http_https_and_socks_preferring_http() {
        let sample = r#"
<dictionary> {
  ExceptionsList : <array> {
    0 : *.local
    1 : 169.254/16
  }
  HTTPEnable : 1
  HTTPPort : 7890
  HTTPProxy : 127.0.0.1
  HTTPSEnable : 1
  HTTPSPort : 7890
  HTTPSProxy : 127.0.0.1
  SOCKSEnable : 1
  SOCKSPort : 7891
  SOCKSProxy : 127.0.0.1
}
"#;
        let parsed = parse_macos_scutil_proxy(sample);
        assert_eq!(parsed.http_proxy.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(parsed.https_proxy.as_deref(), Some("http://127.0.0.1:7890"));
        assert_eq!(
            parsed.all_proxy, None,
            "SOCKS ALL_PROXY must be omitted when HTTP/HTTPS proxies are active"
        );
        assert_eq!(parsed.no_proxy.as_deref(), Some("*.local,169.254/16"));
    }

    #[test]
    fn parses_macos_scutil_socks_only_fallback() {
        let sample = r#"
<dictionary> {
  HTTPEnable : 0
  HTTPSEnable : 0
  SOCKSEnable : 1
  SOCKSPort : 1080
  SOCKSProxy : 127.0.0.1
}
"#;
        let parsed = parse_macos_scutil_proxy(sample);
        assert_eq!(parsed.http_proxy, None);
        assert_eq!(parsed.https_proxy, None);
        assert_eq!(parsed.all_proxy.as_deref(), Some("socks5://127.0.0.1:1080"));
    }

    #[test]
    fn parses_windows_internet_settings_plain_and_per_scheme() {
        let plain = parse_windows_internet_settings(
            true,
            "127.0.0.1:7897",
            Some("localhost;127.*;*.corp.internal;<local>"),
        );
        assert_eq!(plain.http_proxy.as_deref(), Some("http://127.0.0.1:7897"));
        assert_eq!(plain.https_proxy.as_deref(), Some("http://127.0.0.1:7897"));
        assert_eq!(plain.all_proxy, None);
        assert_eq!(
            plain.no_proxy.as_deref(),
            Some("localhost,127.*,*.corp.internal")
        );

        let reg_out = r#"
HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Internet Settings
    ProxyEnable    REG_DWORD    0x1
    ProxyServer    REG_SZ    http=127.0.0.1:8080;https=127.0.0.1:8443;socks=127.0.0.1:1080
    ProxyOverride    REG_SZ    *.lan;<local>
"#;
        let reg_parsed = parse_windows_reg_query_output(reg_out);
        assert_eq!(
            reg_parsed.http_proxy.as_deref(),
            Some("http://127.0.0.1:8080")
        );
        assert_eq!(
            reg_parsed.https_proxy.as_deref(),
            Some("http://127.0.0.1:8443")
        );
        assert_eq!(reg_parsed.all_proxy, None);
        assert_eq!(reg_parsed.no_proxy.as_deref(), Some("*.lan"));

        let disabled = parse_windows_internet_settings(false, "127.0.0.1:7890", None);
        assert!(disabled.is_empty());
    }

    #[test]
    fn merge_loopback_no_proxy_is_idempotent_and_preserves_custom_entries() {
        let merged = merge_loopback_no_proxy(Some("*.internal, localhost, 10.0.0.0/8"));
        assert_eq!(
            merged,
            "*.internal,localhost,10.0.0.0/8,127.0.0.1,::1,*.localhost"
        );
        let merged_again = merge_loopback_no_proxy(Some(&merged));
        assert_eq!(merged_again, merged);
    }

    #[test]
    fn apply_proxy_respects_explicit_env_and_always_enforces_loopback_no_proxy() {
        let detected = DetectedSystemProxy {
            http_proxy: Some("http://127.0.0.1:7890".into()),
            https_proxy: Some("http://127.0.0.1:7890".into()),
            all_proxy: None,
            no_proxy: Some("*.local".into()),
        };

        // 1. Explicit proxy already in child env -> never overwritten, loopback NO_PROXY added
        let mut explicit_env = HashMap::new();
        explicit_env.insert("HTTPS_PROXY".into(), "http://127.0.0.1:9999".into());
        apply_proxy_and_loopback_hygiene_to_map_with_parent(
            &mut explicit_env,
            Some(&detected),
            false,
            None,
        );
        assert_eq!(
            explicit_env.get("HTTPS_PROXY").map(String::as_str),
            Some("http://127.0.0.1:9999")
        );
        assert_eq!(explicit_env.get("HTTP_PROXY"), None);
        assert_eq!(
            explicit_env.get("NO_PROXY").map(String::as_str),
            Some("127.0.0.1,localhost,::1,*.localhost")
        );

        // 2. No explicit proxy -> injects OS system proxy + loopback NO_PROXY
        let mut empty_env = HashMap::new();
        apply_proxy_and_loopback_hygiene_to_map_with_parent(
            &mut empty_env,
            Some(&detected),
            false,
            None,
        );
        assert_eq!(
            empty_env.get("HTTP_PROXY").map(String::as_str),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            empty_env.get("HTTPS_PROXY").map(String::as_str),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            empty_env.get("NO_PROXY").map(String::as_str),
            Some("*.local,127.0.0.1,localhost,::1,*.localhost")
        );
        assert_eq!(empty_env.get("no_proxy"), empty_env.get("NO_PROXY"));

        // 3. No proxy anywhere -> leaves NO_PROXY untouched
        let mut clean_env = HashMap::new();
        apply_proxy_and_loopback_hygiene_to_map_with_parent(&mut clean_env, None, false, None);
        assert!(clean_env.is_empty());
    }
}
