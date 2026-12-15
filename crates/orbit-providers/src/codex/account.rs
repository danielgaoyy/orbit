//! Read-only Codex account identity and subscription quota probes.

use std::path::{Path, PathBuf};
use std::time::Duration;

use chrono::{TimeZone, Utc};
use orbit_protocol::{ProviderKind, ProviderQuotaSnapshot, QuotaProbeStatus, QuotaWindow};
use serde::Deserialize;
use serde_json::Value;

use super::launch::resolve_default_codex_home;

#[derive(Deserialize)]
struct CodexAuthFile {
    tokens: Option<CodexAuthTokens>,
}

#[derive(Deserialize)]
struct CodexAuthTokens {
    access_token: Option<String>,
    id_token: Option<String>,
    account_id: Option<String>,
}

/// Non-secret account identity extracted strictly read-only from `$CODEX_HOME/auth.json`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CodexAccountIdentity {
    pub logged_in: bool,
    pub email: Option<String>,
    pub account_id: Option<String>,
}

/// Read-only inspection of `$CODEX_HOME/auth.json` returning login status, non-secret JWT email,
/// and opaque ChatGPT account_id without ever triggering token refreshes.
pub fn detect_codex_account_identity(codex_home: &Path) -> CodexAccountIdentity {
    let auth_path = codex_home.join("auth.json");
    let Ok(raw) = std::fs::read_to_string(&auth_path) else {
        return CodexAccountIdentity::default();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return CodexAccountIdentity::default();
    };
    let has_api_key = val
        .get("OPENAI_API_KEY")
        .or_else(|| val.get("api_key"))
        .and_then(Value::as_str)
        .is_some_and(|s| !s.trim().is_empty());
    let parsed_tokens = serde_json::from_value::<CodexAuthFile>(val)
        .ok()
        .and_then(|f| f.tokens);
    let Some(tokens) = parsed_tokens else {
        return CodexAccountIdentity {
            logged_in: has_api_key,
            email: None,
            account_id: None,
        };
    };
    let has_any_token = tokens
        .access_token
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty())
        || tokens
            .id_token
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
    if !has_any_token && !has_api_key {
        return CodexAccountIdentity::default();
    }
    let email = tokens
        .id_token
        .as_deref()
        .and_then(extract_email_from_jwt_payload);
    CodexAccountIdentity {
        logged_in: true,
        email,
        account_id: tokens.account_id.filter(|s| !s.trim().is_empty()),
    }
}

fn extract_email_from_jwt_payload(jwt: &str) -> Option<String> {
    use base64::Engine as _;
    let payload_b64 = jwt.split('.').nth(1)?;
    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload_b64)
        .ok()?;
    let json: Value = serde_json::from_slice(&decoded).ok()?;
    json.get("email")
        .and_then(Value::as_str)
        .or_else(|| {
            json.get("https://api.openai.com/profile")
                .and_then(|p| p.get("email"))
                .and_then(Value::as_str)
        })
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub fn resolve_default_codex_home_dir() -> PathBuf {
    resolve_default_codex_home()
}

pub async fn probe_codex_quota() -> ProviderQuotaSnapshot {
    let codex_home = resolve_default_codex_home();
    probe_codex_quota_in_dir(&codex_home, None).await
}

/// Strictly read-only per-slot Codex quota probe reading `$CODEX_HOME/auth.json` without ever
/// triggering OAuth token refreshes or modifying on-disk credentials.
pub async fn probe_codex_quota_in_dir(
    codex_home: &Path,
    slot_id: Option<&str>,
) -> ProviderQuotaSnapshot {
    let slot_opt = slot_id.map(ToOwned::to_owned);
    let auth_path: &Path = &codex_home.join("auth.json");
    let Ok(raw) = tokio::fs::read_to_string(auth_path).await else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Unauthenticated),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("~/.codex/auth.json not found".into()),
            updated_at: Utc::now(),
        };
    };

    let Ok(parsed) = serde_json::from_str::<CodexAuthFile>(&raw) else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("invalid ~/.codex/auth.json".into()),
            updated_at: Utc::now(),
        };
    };

    let Some(tokens) = parsed.tokens else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::UnsupportedAuth),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("Codex using API key (no subscription quota)".into()),
            updated_at: Utc::now(),
        };
    };
    let Some(access_token) = tokens.access_token else {
        return ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Unauthenticated),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some("missing access_token in ~/.codex/auth.json".into()),
            updated_at: Utc::now(),
        };
    };

    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                status: Some(QuotaProbeStatus::Error),
                account_slot_id: slot_opt,
                account_label: None,
                windows: Vec::new(),
                credits_remaining: None,
                error: Some(e.to_string()),
                updated_at: Utc::now(),
            };
        }
    };

    let mut req = client
        .get("https://chatgpt.com/backend-api/wham/usage")
        .header("Authorization", format!("Bearer {access_token}"))
        .header("Accept", "application/json")
        .header(
            "User-Agent",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        );
    if let Some(ref acc_id) = tokens.account_id {
        req = req.header("ChatGPT-Account-Id", acc_id);
    }

    match req.send().await {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(val) = resp.json::<Value>().await {
                let plan = val
                    .get("plan_type")
                    .and_then(|v| v.as_str())
                    .map(|s| s.to_uppercase());
                let email = val.get("email").and_then(|v| v.as_str());
                let account_label = match (email, plan.as_deref()) {
                    (Some(e), Some(p)) => Some(format!("{e} ({p})")),
                    (Some(e), None) => Some(e.to_string()),
                    (None, Some(p)) => Some(p.to_string()),
                    _ => None,
                };

                let mut windows = Vec::new();
                for ptr in ["/rate_limit/primary_window", "/rate_limit/secondary_window"] {
                    if let Some(w) = val.pointer(ptr)
                        && let Some(used) = coerce_f64(w.get("used_percent"))
                    {
                        let secs = coerce_f64(w.get("limit_window_seconds")).unwrap_or(0.0);
                        let label = if (secs - 18_000.0).abs() < 1.0 {
                            "Codex · 5-Hour Window".to_string()
                        } else if (secs - 604_800.0).abs() < 1.0 {
                            "Codex · Weekly Window".to_string()
                        } else {
                            "Codex · Rate Window".to_string()
                        };
                        let resets_at = coerce_f64(w.get("reset_at"))
                            .and_then(|ts| Utc.timestamp_opt(ts as i64, 0).single());
                        windows.push(QuotaWindow {
                            label,
                            used_percent: used as f32,
                            resets_at,
                            unknown: false,
                        });
                    }
                }
                let credits_remaining =
                    coerce_f64(val.pointer("/credits/balance")).filter(|c| *c > 0.0);
                ProviderQuotaSnapshot {
                    provider: ProviderKind::Codex,
                    status: Some(QuotaProbeStatus::Ready),
                    account_slot_id: slot_opt,
                    account_label,
                    windows,
                    credits_remaining,
                    error: None,
                    updated_at: Utc::now(),
                }
            } else {
                ProviderQuotaSnapshot {
                    provider: ProviderKind::Codex,
                    status: Some(QuotaProbeStatus::Error),
                    account_slot_id: slot_opt,
                    account_label: None,
                    windows: Vec::new(),
                    credits_remaining: None,
                    error: Some("failed to parse Codex usage JSON".into()),
                    updated_at: Utc::now(),
                }
            }
        }
        Ok(resp) => ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(format!("HTTP {}", resp.status())),
            updated_at: Utc::now(),
        },
        Err(e) => ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Error),
            account_slot_id: slot_opt,
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: Some(e.to_string()),
            updated_at: Utc::now(),
        },
    }
}

fn coerce_f64(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    v.as_f64()
        .or_else(|| v.as_str().and_then(|s| s.parse::<f64>().ok()))
}
