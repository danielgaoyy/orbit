//! Claude Code account identity, credentials, and quota probing.

use std::path::{Path, PathBuf};
use std::time::Duration;

use chrono::{DateTime, Utc};
use orbit_protocol::{ProviderKind, ProviderQuotaSnapshot, QuotaProbeStatus, QuotaWindow};
use serde::Deserialize;
use serde_json::Value;

// --- Claude Code OAuth Quota Probe (`~/.claude/.credentials.json` + macOS Keychain) ---

#[derive(Deserialize)]
struct ClaudeCredentialsFile {
    #[serde(rename = "claudeAiOauth")]
    claude_ai_oauth: Option<ClaudeOAuthEntry>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeOAuthEntry {
    access_token: Option<String>,
    subscription_type: Option<String>,
    rate_limit_tier: Option<String>,
}

/// Non-secret account identity probed read-only from Claude Code credentials or `claude auth status`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ClaudeAccountIdentity {
    pub logged_in: bool,
    pub email: Option<String>,
    pub subscription_label: Option<String>,
}

/// Strictly read-only inspection of a Claude config directory (and optionally `claude auth status`).
pub async fn detect_claude_account_identity(
    executable: Option<&Path>,
    config_dir: Option<&Path>,
) -> ClaudeAccountIdentity {
    let resolved_dir = config_dir
        .map(PathBuf::from)
        .unwrap_or_else(resolve_default_claude_config_dir);

    let mut out = ClaudeAccountIdentity::default();
    let creds_path = resolved_dir.join(".credentials.json");
    if let Ok(raw) = tokio::fs::read_to_string(&creds_path).await
        && let Ok(parsed) = serde_json::from_str::<ClaudeCredentialsFile>(&raw)
        && let Some(oauth) = parsed.claude_ai_oauth
        && oauth
            .access_token
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
    {
        out.logged_in = true;
        out.subscription_label = oauth.subscription_type.or(oauth.rate_limit_tier);
    }

    if let Some(exe) = executable {
        let launch = crate::resolve_executable_for_launch(exe);
        let mut cmd = launch.to_tokio_command(&["auth".to_string(), "status".to_string()]);
        cmd.env("NO_COLOR", "1")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
        if let Some(dir) = config_dir {
            cmd.env("CLAUDE_CONFIG_DIR", dir);
        }
        if let Ok(Ok(output)) = tokio::time::timeout(Duration::from_secs(5), cmd.output()).await
            && output.status.success()
            && let Ok(val) = serde_json::from_slice::<Value>(&output.stdout)
        {
            if val.get("loggedIn").and_then(Value::as_bool) == Some(true) {
                out.logged_in = true;
            }
            if let Some(email) = val
                .get("email")
                .or_else(|| val.get("accountEmail"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.email = Some(email.to_string());
            }
            if out.subscription_label.is_none()
                && let Some(sub) = val
                    .get("subscriptionType")
                    .or_else(|| val.get("authMethod"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            {
                out.subscription_label = Some(sub.to_string());
            }
        }
    }

    out
}

pub(crate) fn resolve_default_claude_config_dir() -> PathBuf {
    std::env::var("CLAUDE_CONFIG_DIR")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("."))
                .join(".claude")
        })
}

pub async fn probe_claude_quota() -> ProviderQuotaSnapshot {
    let cfg_dir = resolve_default_claude_config_dir();
    let allow_keychain = cfg!(target_os = "macos")
        && claude_keychain_probe_opt_in_from_value(
            std::env::var(CLAUDE_KEYCHAIN_PROBE_OPT_IN_ENV)
                .ok()
                .as_deref(),
        );
    probe_claude_quota_with_options(&cfg_dir, None, allow_keychain).await
}

/// Strictly read-only per-slot Claude quota probe reading credentials inside `config_dir`
/// without accessing the host keychain or calling OAuth refresh tokens.
pub async fn probe_claude_quota_in_dir(
    config_dir: &Path,
    slot_id: Option<&str>,
) -> ProviderQuotaSnapshot {
    probe_claude_quota_with_options(config_dir, slot_id, false).await
}

async fn probe_claude_quota_with_options(
    cfg_dir: &Path,
    slot_id: Option<&str>,
    allow_keychain: bool,
) -> ProviderQuotaSnapshot {
    let slot_opt = slot_id.map(ToOwned::to_owned);
    let raw_creds = load_claude_credentials_json_with(
        cfg_dir,
        allow_keychain,
        claude_keychain_negative_cache(),
        std::time::Instant::now(),
        || async {
            #[cfg(target_os = "macos")]
            {
                if let Ok(out) = tokio::process::Command::new("security")
                    .args([
                        "find-generic-password",
                        "-w",
                        "-s",
                        "Claude Code-credentials",
                    ])
                    .output()
                    .await
                    && out.status.success()
                {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if !s.is_empty() {
                        return Some(s);
                    }
                }
            }
            None
        },
    )
    .await;
    let Some(raw) = raw_creds else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Unauthenticated),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Claude OAuth credentials not found".into()),
            updated_at: Utc::now(),
        };
    };

    let Ok(parsed) = serde_json::from_str::<ClaudeCredentialsFile>(&raw) else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("invalid Claude credentials JSON".into()),
            updated_at: Utc::now(),
        };
    };

    let Some(oauth) = parsed.claude_ai_oauth else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::UnsupportedAuth),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Claude configured via API key (no subscription window)".into()),
            updated_at: Utc::now(),
        };
    };
    let Some(token) = oauth.access_token else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Unauthenticated),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("missing Claude accessToken".into()),
            updated_at: Utc::now(),
        };
    };

    let email = crate::auth_fingerprint::read_claude_oauth_email_in_dir(cfg_dir, slot_id.is_none());
    let account_label = format_claude_account_label(
        email.as_deref(),
        oauth.subscription_type.as_deref(),
        oauth.rate_limit_tier.as_deref(),
    );

    let Ok(client) = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
    else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("http client init failed".into()),
            updated_at: Utc::now(),
        };
    };

    let resp = client
        .get("https://api.anthropic.com/api/oauth/usage")
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept", "application/json")
        .header("anthropic-beta", "oauth-2025-04-20")
        .send()
        .await;

    match resp {
        Ok(r) if r.status().is_success() => {
            if let Ok(val) = r.json::<Value>().await {
                let mut windows = Vec::new();
                for (key, title) in [
                    ("five_hour", "Claude · 5-Hour Window"),
                    ("seven_day", "Claude · Weekly Window"),
                    ("seven_day_opus", "Claude · Weekly Opus"),
                ] {
                    if let Some(w) = val.get(key)
                        && let Some(util) = w.get("utilization").and_then(|v| v.as_f64())
                    {
                        let resets_at = w
                            .get("resets_at")
                            .and_then(|v| v.as_str())
                            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                            .map(|d| d.with_timezone(&Utc));
                        windows.push(QuotaWindow {
                            label: title.to_string(),
                            used_percent: util as f32,
                            resets_at,
                            unknown: false,
                        });
                    }
                }
                ProviderQuotaSnapshot {
                    provider: ProviderKind::ClaudeCode,
                    status: Some(QuotaProbeStatus::Ready),
                    account_slot_id: slot_opt,
                    account_label,
                    windows,
                    credits_remaining: None,
                    error: None,
                    updated_at: Utc::now(),
                }
            } else {
                ProviderQuotaSnapshot {
                    provider: ProviderKind::ClaudeCode,
                    status: Some(QuotaProbeStatus::Error),
                    account_slot_id: slot_opt,
                    account_label,
                    windows: Vec::new(),
                    credits_remaining: None,
                    error: Some("invalid usage JSON from Anthropic".into()),
                    updated_at: Utc::now(),
                }
            }
        }
        Ok(r) => ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(format!("HTTP {}", r.status())),
            updated_at: Utc::now(),
        },
        Err(e) => ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(e.to_string()),
            updated_at: Utc::now(),
        },
    }
}

const CLAUDE_KEYCHAIN_PROBE_OPT_IN_ENV: &str = "ORBIT_ALLOW_CLAUDE_KEYCHAIN_PROBE";
const CLAUDE_KEYCHAIN_FAILURE_BACKOFF: Duration = Duration::from_secs(600);

fn claude_keychain_probe_opt_in_from_value(value: Option<&str>) -> bool {
    value.is_some_and(|raw| {
        matches!(
            raw.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        )
    })
}

fn format_claude_account_label(
    email: Option<&str>,
    sub: Option<&str>,
    tier: Option<&str>,
) -> Option<String> {
    let clean_email = email.map(str::trim).filter(|s| !s.is_empty());
    let plan_label = match (
        sub.map(str::trim).filter(|s| !s.is_empty()),
        tier.map(str::trim).filter(|s| !s.is_empty()),
    ) {
        (Some(s), Some(t)) => {
            let suffix = t.split('_').next_back().unwrap_or("");
            Some(
                format!("Claude {} {}", s.to_uppercase(), suffix)
                    .trim()
                    .to_string(),
            )
        }
        (Some(s), None) => Some(format!("Claude {}", s.to_uppercase())),
        _ => None,
    };
    match (clean_email, plan_label) {
        (Some(e), Some(p)) => Some(format!("{e} ({p})")),
        (Some(e), None) => Some(e.to_string()),
        (None, Some(p)) => Some(p),
        (None, None) => None,
    }
}

/// Clear the process-local Claude Keychain negative backoff cache so a newly signed-in account
/// (e.g. via external SSH login) is probed immediately without waiting 10 minutes.
pub fn invalidate_claude_keychain_negative_cache() {
    let mut guard = match claude_keychain_negative_cache().lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    *guard = None;
}

fn claude_keychain_negative_cache() -> &'static std::sync::Mutex<Option<std::time::Instant>> {
    static CACHE: std::sync::OnceLock<std::sync::Mutex<Option<std::time::Instant>>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(|| std::sync::Mutex::new(None))
}

async fn load_claude_credentials_json_with<F, Fut>(
    cfg_dir: &Path,
    allow_keychain_fallback: bool,
    negative_cache: &std::sync::Mutex<Option<std::time::Instant>>,
    now: std::time::Instant,
    keychain_probe: F,
) -> Option<String>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Option<String>>,
{
    if let Ok(raw) = tokio::fs::read_to_string(cfg_dir.join(".credentials.json")).await {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }

    if !allow_keychain_fallback {
        return None;
    }

    {
        let guard = match negative_cache.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        if let Some(last_failure) = *guard
            && now.saturating_duration_since(last_failure) < CLAUDE_KEYCHAIN_FAILURE_BACKOFF
        {
            return None;
        }
    }

    let result = keychain_probe()
        .await
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut guard = match negative_cache.lock() {
        Ok(g) => g,
        Err(poisoned) => poisoned.into_inner(),
    };
    if result.is_some() {
        *guard = None;
    } else {
        *guard = Some(now);
    }

    result
}

#[cfg(test)]
mod tests;
