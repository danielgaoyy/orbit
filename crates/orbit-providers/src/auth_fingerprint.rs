//! Stable, secret-free credential identity fingerprinting and watch-target discovery
//! for host-level CLI authentication state (`agy`, `codex`, `claude`).
//!
//! Routine same-account OAuth `access_token` / `expiry` rotations preserve the same
//! fingerprint so quota cache protections stay intact, while account switches or logouts
//! deterministically produce a new fingerprint (or `None`).

use std::path::{Path, PathBuf};

use orbit_protocol::ProviderKind;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const AGY_OAUTH_TOKEN_FILENAME: &str = "antigravity-oauth-token";
pub const AGY_UNIFIED_OAUTH_TOKEN_FILENAME: &str = "antigravity-oauth-token-unified";
pub const AGY_UNIFIED_SESSION_FLAG_FILENAME: &str = "antigravity-oauth-token-unified-session";
pub const AGY_LEGACY_UNIFIED_SESSION_FLAG_FILENAME: &str = "antigravity-unified-session";
pub const CODEX_AUTH_FILENAME: &str = "auth.json";
pub const CLAUDE_CREDENTIALS_FILENAME: &str = ".credentials.json";
pub const CLAUDE_META_FILENAME: &str = ".claude.json";

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ProviderAuthFingerprints {
    pub antigravity: Option<String>,
    pub codex: Option<String>,
    pub claude_code: Option<String>,
}

impl ProviderAuthFingerprints {
    pub fn for_provider(&self, provider: ProviderKind) -> Option<&str> {
        match provider {
            ProviderKind::Antigravity => self.antigravity.as_deref(),
            ProviderKind::Codex => self.codex.as_deref(),
            ProviderKind::ClaudeCode => self.claude_code.as_deref(),
            _ => None,
        }
    }

    pub fn changed_providers(&self, next: &Self) -> Vec<ProviderKind> {
        let mut changed = Vec::new();
        if self.antigravity != next.antigravity {
            changed.push(ProviderKind::Antigravity);
        }
        if self.codex != next.codex {
            changed.push(ProviderKind::Codex);
        }
        if self.claude_code != next.claude_code {
            changed.push(ProviderKind::ClaudeCode);
        }
        changed
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderAuthWatchTarget {
    pub provider: ProviderKind,
    pub dir: PathBuf,
    pub file_name: &'static str,
}

fn sha256_tagged(tag: &str, parts: &[&str]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(tag.as_bytes());
    for part in parts {
        hasher.update([0u8]);
        hasher.update(part.as_bytes());
    }
    let digest = hasher.finalize();
    format!("sha256:{}", encode_hex(&digest))
}

fn sha256_tagged_bytes(tag: &str, bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(tag.as_bytes());
    hasher.update([0u8]);
    hasher.update(bytes);
    let digest = hasher.finalize();
    format!("sha256:{}", encode_hex(&digest))
}

fn encode_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

#[derive(Deserialize)]
struct AgyOAuthFile {
    auth_method: Option<String>,
    id_token_email: Option<String>,
    email: Option<String>,
    token: Option<AgyOAuthTokenEntry>,
}

#[derive(Deserialize)]
struct AgyOAuthTokenEntry {
    refresh_token: Option<String>,
}

/// Resolve the active Antigravity OAuth token file inside `agy_data_dir`, supporting both
/// `agy` 1.5+ unified OAuth (`antigravity-oauth-token-unified`) and legacy OAuth
/// (`antigravity-oauth-token`) layouts.
///
/// Mirrors `agy`'s slotted token storage precedence: when a unified session marker is present
/// (`<agy_data_dir>/antigravity-oauth-token-unified-session` under file-forced storage, or
/// `<agy_data_dir>/../antigravity-unified-session`), prefer `antigravity-oauth-token-unified`;
/// otherwise prefer `antigravity-oauth-token` and fall back to the other file if only one exists.
pub fn resolve_antigravity_oauth_token_path_in_dir(agy_data_dir: &Path) -> Option<PathBuf> {
    let unified_path = agy_data_dir.join(AGY_UNIFIED_OAUTH_TOKEN_FILENAME);
    let legacy_path = agy_data_dir.join(AGY_OAUTH_TOKEN_FILENAME);
    let unified_active = agy_data_dir
        .join(AGY_UNIFIED_SESSION_FLAG_FILENAME)
        .is_file()
        || agy_data_dir
            .parent()
            .is_some_and(|p| p.join(AGY_LEGACY_UNIFIED_SESSION_FLAG_FILENAME).is_file());

    if unified_active {
        if unified_path.is_file() {
            Some(unified_path)
        } else if legacy_path.is_file() {
            Some(legacy_path)
        } else {
            None
        }
    } else if legacy_path.is_file() {
        Some(legacy_path)
    } else if unified_path.is_file() {
        Some(unified_path)
    } else {
        None
    }
}

/// Return `true` when `agy_data_dir` contains either a unified or legacy Antigravity OAuth token file.
pub fn has_antigravity_oauth_token_in_dir(agy_data_dir: &Path) -> bool {
    resolve_antigravity_oauth_token_path_in_dir(agy_data_dir).is_some()
}

/// Extract the signed-in Google OAuth email from the active Antigravity OAuth token file inside
/// `agy_data_dir`, if present.
pub fn read_antigravity_oauth_email_in_dir(agy_data_dir: &Path) -> Option<String> {
    let path = resolve_antigravity_oauth_token_path_in_dir(agy_data_dir)?;
    let bytes = std::fs::read(path).ok()?;
    let parsed: AgyOAuthFile = serde_json::from_slice(&bytes).ok()?;
    parsed
        .id_token_email
        .or(parsed.email)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Compute a secret-free fingerprint for Antigravity OAuth credentials inside `agy_data_dir`.
///
/// Ignores `access_token`, `expiry`, and `expires_in` so routine token refreshes preserve the
/// same identity, while account switches or `agy logout` produce a new fingerprint (or `None`).
pub fn antigravity_auth_fingerprint_in_dir(agy_data_dir: &Path) -> Option<String> {
    let path = resolve_antigravity_oauth_token_path_in_dir(agy_data_dir)?;
    let bytes = std::fs::read(path).ok()?;
    if let Ok(parsed) = serde_json::from_slice::<AgyOAuthFile>(&bytes) {
        let method = parsed.auth_method.as_deref().map(str::trim).unwrap_or("");
        if let Some(email) = parsed
            .id_token_email
            .as_deref()
            .or(parsed.email.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let norm_email = email.to_ascii_lowercase();
            return Some(sha256_tagged("agy:v1:email", &[method, &norm_email]));
        }
        if let Some(rt) = parsed
            .token
            .as_ref()
            .and_then(|t| t.refresh_token.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Some(sha256_tagged("agy:v1:rt", &[method, rt]));
        }
    }
    Some(sha256_tagged_bytes("agy:v1:raw", &bytes))
}

#[derive(Deserialize)]
struct CodexAuthFingerprintFile {
    auth_mode: Option<String>,
    tokens: Option<CodexAuthFingerprintTokens>,
    #[serde(rename = "OPENAI_API_KEY", alias = "openai_api_key")]
    openai_api_key: Option<String>,
}

#[derive(Deserialize)]
struct CodexAuthFingerprintTokens {
    account_id: Option<String>,
    login_owner_id: Option<String>,
    refresh_token: Option<String>,
}

/// Compute a secret-free fingerprint for Codex credentials inside `codex_home`.
pub fn codex_auth_fingerprint_in_dir(codex_home: &Path) -> Option<String> {
    let bytes = std::fs::read(codex_home.join(CODEX_AUTH_FILENAME)).ok()?;
    if let Ok(parsed) = serde_json::from_slice::<CodexAuthFingerprintFile>(&bytes) {
        let mode = parsed
            .auth_mode
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        if matches!(mode.as_str(), "apikey" | "api_key")
            && let Some(api_key) = parsed
                .openai_api_key
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            return Some(sha256_tagged("codex:v1:apikey", &[&mode, api_key]));
        }
        if let Some(ref tokens) = parsed.tokens {
            let account_id = tokens
                .account_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let login_owner_id = tokens
                .login_owner_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if account_id.is_some() || login_owner_id.is_some() {
                return Some(sha256_tagged(
                    "codex:v1:account",
                    &[
                        &mode,
                        account_id.unwrap_or(""),
                        login_owner_id.unwrap_or(""),
                    ],
                ));
            }
            if let Some(rt) = tokens
                .refresh_token
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(sha256_tagged("codex:v1:rt", &[&mode, rt]));
            }
        }
        if let Some(api_key) = parsed
            .openai_api_key
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Some(sha256_tagged("codex:v1:apikey", &[&mode, api_key]));
        }
    }
    Some(sha256_tagged_bytes("codex:v1:raw", &bytes))
}

#[derive(Deserialize)]
struct ClaudeCredentialsFingerprintFile {
    #[serde(rename = "claudeAiOauth")]
    claude_ai_oauth: Option<ClaudeOAuthFingerprintEntry>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeOAuthFingerprintEntry {
    refresh_token: Option<String>,
    subscription_type: Option<String>,
    rate_limit_tier: Option<String>,
    access_token: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeMetaFile {
    oauth_account: Option<ClaudeOAuthAccountMeta>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeOAuthAccountMeta {
    account_uuid: Option<String>,
    email_address: Option<String>,
}

fn resolve_claude_meta_json_path(
    claude_cfg_dir: &Path,
    allow_parent_fallback: bool,
) -> Option<PathBuf> {
    let local = claude_cfg_dir.join(CLAUDE_META_FILENAME);
    if local.is_file() {
        return Some(local);
    }
    if allow_parent_fallback
        && claude_cfg_dir.file_name().and_then(|n| n.to_str()) == Some(".claude")
    {
        let parent = claude_cfg_dir.parent()?.join(CLAUDE_META_FILENAME);
        if parent.is_file() {
            return Some(parent);
        }
    }
    None
}

fn read_claude_oauth_account_meta(
    claude_cfg_dir: &Path,
    allow_parent_fallback: bool,
) -> Option<(String, String)> {
    let path = resolve_claude_meta_json_path(claude_cfg_dir, allow_parent_fallback)?;
    let bytes = std::fs::read(path).ok()?;
    let parsed: ClaudeMetaFile = serde_json::from_slice(&bytes).ok()?;
    let acct = parsed.oauth_account?;
    let uuid = acct
        .account_uuid
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let email = acct
        .email_address
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    if uuid.is_empty() && email.is_empty() {
        None
    } else {
        Some((uuid, email))
    }
}

/// Extract the signed-in Claude OAuth email from `.claude.json` (`oauthAccount.emailAddress`), if present.
pub fn read_claude_oauth_email_in_dir(
    claude_cfg_dir: &Path,
    allow_parent_fallback: bool,
) -> Option<String> {
    let (_, email) = read_claude_oauth_account_meta(claude_cfg_dir, allow_parent_fallback)?;
    (!email.is_empty()).then_some(email)
}

/// Compute a secret-free fingerprint for Claude credentials inside `claude_cfg_dir` without parent `.claude.json` fallback.
pub fn claude_auth_fingerprint_in_dir(claude_cfg_dir: &Path) -> Option<String> {
    claude_auth_fingerprint_in_dir_with_parent_fallback(claude_cfg_dir, false)
}

/// Compute a secret-free fingerprint for Claude credentials, optionally consulting parent `$HOME/.claude.json`
/// (which tracks the active host Keychain account on macOS when `.credentials.json` is absent).
pub fn claude_auth_fingerprint_in_dir_with_parent_fallback(
    claude_cfg_dir: &Path,
    allow_parent_fallback: bool,
) -> Option<String> {
    let meta = read_claude_oauth_account_meta(claude_cfg_dir, allow_parent_fallback);
    let (meta_uuid, meta_email_lower) = match &meta {
        Some((uuid, email)) => (uuid.as_str(), email.to_ascii_lowercase()),
        None => ("", String::new()),
    };
    if let Ok(bytes) = std::fs::read(claude_cfg_dir.join(CLAUDE_CREDENTIALS_FILENAME)) {
        if let Ok(parsed) = serde_json::from_slice::<ClaudeCredentialsFingerprintFile>(&bytes)
            && let Some(oauth) = parsed.claude_ai_oauth
        {
            let sub = oauth
                .subscription_type
                .as_deref()
                .map(str::trim)
                .unwrap_or("");
            let tier = oauth
                .rate_limit_tier
                .as_deref()
                .map(str::trim)
                .unwrap_or("");
            if let Some(rt) = oauth
                .refresh_token
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(sha256_tagged(
                    "claude:v1:rt",
                    &[rt, sub, tier, meta_uuid, &meta_email_lower],
                ));
            }
            if let Some(at) = oauth
                .access_token
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(sha256_tagged(
                    "claude:v1:at",
                    &[at, sub, tier, meta_uuid, &meta_email_lower],
                ));
            }
        }
        return Some(sha256_tagged_bytes("claude:v1:raw", &bytes));
    }
    if !meta_uuid.is_empty() || !meta_email_lower.is_empty() {
        return Some(sha256_tagged(
            "claude:v1:meta",
            &[meta_uuid, &meta_email_lower],
        ));
    }
    None
}

/// Resolve current credential-identity fingerprints across Antigravity, Codex, and Claude Code.
pub fn resolve_default_provider_auth_fingerprints() -> ProviderAuthFingerprints {
    let agy_dir = crate::antigravity::resolve_agy_data_dir();
    let codex_dir = crate::codex::resolve_default_codex_home();
    let claude_dir = crate::claude::resolve_default_claude_config_dir();
    ProviderAuthFingerprints {
        antigravity: antigravity_auth_fingerprint_in_dir(&agy_dir),
        codex: codex_auth_fingerprint_in_dir(&codex_dir),
        claude_code: claude_auth_fingerprint_in_dir_with_parent_fallback(&claude_dir, true),
    }
}

/// Return the host credential directories and filenames to watch via non-recursive OS file watch.
pub fn default_provider_auth_watch_targets() -> Vec<ProviderAuthWatchTarget> {
    let agy_dir = crate::antigravity::resolve_agy_data_dir();
    let claude_dir = crate::claude::resolve_default_claude_config_dir();
    let mut targets = vec![
        ProviderAuthWatchTarget {
            provider: ProviderKind::Antigravity,
            dir: agy_dir.clone(),
            file_name: AGY_OAUTH_TOKEN_FILENAME,
        },
        ProviderAuthWatchTarget {
            provider: ProviderKind::Antigravity,
            dir: agy_dir,
            file_name: AGY_UNIFIED_OAUTH_TOKEN_FILENAME,
        },
        ProviderAuthWatchTarget {
            provider: ProviderKind::Codex,
            dir: crate::codex::resolve_default_codex_home(),
            file_name: CODEX_AUTH_FILENAME,
        },
        ProviderAuthWatchTarget {
            provider: ProviderKind::ClaudeCode,
            dir: claude_dir.clone(),
            file_name: CLAUDE_CREDENTIALS_FILENAME,
        },
        ProviderAuthWatchTarget {
            provider: ProviderKind::ClaudeCode,
            dir: claude_dir.clone(),
            file_name: CLAUDE_META_FILENAME,
        },
    ];
    if claude_dir.file_name().and_then(|n| n.to_str()) == Some(".claude")
        && let Some(parent) = claude_dir.parent()
    {
        targets.push(ProviderAuthWatchTarget {
            provider: ProviderKind::ClaudeCode,
            dir: parent.to_path_buf(),
            file_name: CLAUDE_META_FILENAME,
        });
    }
    targets
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "orbit_auth_fp_{label}_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir temp dir");
        dir
    }

    #[test]
    fn antigravity_fingerprint_ignores_access_token_rotation_and_detects_switch_or_logout() {
        let dir = temp_dir("agy");
        let path = dir.join(AGY_OAUTH_TOKEN_FILENAME);

        std::fs::write(
            &path,
            r#"{
              "auth_method": "google_oauth",
              "id_token_email": "Alice@Example.com",
              "token": {
                "access_token": "ya29.access_1",
                "refresh_token": "1//refresh_1",
                "expires_in": 3599,
                "expiry": "2026-12-11T08:00:00Z"
              }
            }"#,
        )
        .expect("write initial agy token");
        let fp_a1 = antigravity_auth_fingerprint_in_dir(&dir).expect("fp a1");
        assert!(fp_a1.starts_with("sha256:"));
        assert_eq!(fp_a1.len(), 7 + 64);
        assert!(!fp_a1.contains("alice") && !fp_a1.contains("Alice"));
        assert!(!fp_a1.contains("ya29.") && !fp_a1.contains("refresh_1"));
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&dir).as_deref(),
            Some("Alice@Example.com")
        );

        // Same-account access_token / expiry rotation preserves fingerprint identically.
        std::fs::write(
            &path,
            r#"{
              "auth_method": "google_oauth",
              "id_token_email": "alice@example.com",
              "token": {
                "access_token": "ya29.access_rotated_2",
                "refresh_token": "1//refresh_1",
                "expires_in": 3600,
                "expiry": "2026-12-11T09:00:00Z"
              }
            }"#,
        )
        .expect("write rotated agy token");
        let fp_a2 = antigravity_auth_fingerprint_in_dir(&dir).expect("fp a2");
        assert_eq!(fp_a1, fp_a2);

        // Switching account email changes fingerprint immediately.
        std::fs::write(
            &path,
            r#"{
              "auth_method": "google_oauth",
              "id_token_email": "bob@example.com",
              "token": {
                "access_token": "ya29.bob_access",
                "refresh_token": "1//bob_refresh"
              }
            }"#,
        )
        .expect("write bob agy token");
        let fp_b = antigravity_auth_fingerprint_in_dir(&dir).expect("fp b");
        assert_ne!(fp_a1, fp_b);
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&dir).as_deref(),
            Some("bob@example.com")
        );

        let cur = ProviderAuthFingerprints {
            antigravity: Some(fp_a1),
            codex: None,
            claude_code: None,
        };
        let next = ProviderAuthFingerprints {
            antigravity: Some(fp_b),
            codex: None,
            claude_code: None,
        };
        assert_eq!(
            cur.changed_providers(&next),
            vec![ProviderKind::Antigravity]
        );

        // Logout deletes token file -> fingerprint becomes None.
        std::fs::remove_file(&path).expect("remove agy token");
        assert_eq!(antigravity_auth_fingerprint_in_dir(&dir), None);
        assert_eq!(read_antigravity_oauth_email_in_dir(&dir), None);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravity_unified_token_resolution_fingerprint_and_watch_targets() {
        let root = temp_dir("agy_unified");
        let gemini_dir = root.join(".gemini");
        let data_dir = gemini_dir.join("antigravity-cli");
        std::fs::create_dir_all(&data_dir).expect("mkdir antigravity-cli");

        let legacy_path = data_dir.join(AGY_OAUTH_TOKEN_FILENAME);
        let unified_path = data_dir.join(AGY_UNIFIED_OAUTH_TOKEN_FILENAME);
        let forced_flag = data_dir.join(AGY_UNIFIED_SESSION_FLAG_FILENAME);
        let legacy_flag = gemini_dir.join(AGY_LEGACY_UNIFIED_SESSION_FLAG_FILENAME);

        // Unified-only layout (`agy` 1.5+ with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
        std::fs::write(&forced_flag, b"").expect("write forced unified flag");
        std::fs::write(
            &unified_path,
            r#"{
              "auth_method": "consumer",
              "id_token_email": "Second@Example.com",
              "token": {
                "access_token": "ya29.u1",
                "refresh_token": "1//uref_1"
              }
            }"#,
        )
        .expect("write unified token");
        assert!(has_antigravity_oauth_token_in_dir(&data_dir));
        assert_eq!(
            resolve_antigravity_oauth_token_path_in_dir(&data_dir).as_deref(),
            Some(unified_path.as_path())
        );
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&data_dir).as_deref(),
            Some("Second@Example.com")
        );
        let fp_u1 = antigravity_auth_fingerprint_in_dir(&data_dir).expect("fp u1");

        // Rotating access_token in unified token preserves fingerprint.
        std::fs::write(
            &unified_path,
            r#"{
              "auth_method": "consumer",
              "id_token_email": "second@example.com",
              "token": {
                "access_token": "ya29.u2",
                "refresh_token": "1//uref_1"
              }
            }"#,
        )
        .expect("write rotated unified token");
        assert_eq!(
            antigravity_auth_fingerprint_in_dir(&data_dir).as_deref(),
            Some(fp_u1.as_str())
        );

        // When both legacy and unified exist, unified flag selects unified token.
        std::fs::write(
            &legacy_path,
            r#"{"auth_method":"consumer","id_token_email":"old@example.com","token":{"refresh_token":"1//old"}}"#,
        )
        .expect("write legacy token");
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&data_dir).as_deref(),
            Some("second@example.com")
        );

        // Parent `.gemini/antigravity-unified-session` flag also activates unified precedence.
        std::fs::remove_file(&forced_flag).expect("remove forced flag");
        std::fs::write(&legacy_flag, b"").expect("write legacy unified flag");
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&data_dir).as_deref(),
            Some("second@example.com")
        );

        // Removing both unified flags returns precedence to legacy token.
        std::fs::remove_file(&legacy_flag).expect("remove legacy unified flag");
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&data_dir).as_deref(),
            Some("old@example.com")
        );

        // Removing legacy token falls back cleanly to unified token.
        std::fs::remove_file(&legacy_path).expect("remove legacy token");
        assert_eq!(
            read_antigravity_oauth_email_in_dir(&data_dir).as_deref(),
            Some("second@example.com")
        );

        let watch_targets = default_provider_auth_watch_targets();
        assert!(watch_targets.iter().any(|t| {
            t.provider == ProviderKind::Antigravity && t.file_name == AGY_OAUTH_TOKEN_FILENAME
        }));
        assert!(watch_targets.iter().any(|t| {
            t.provider == ProviderKind::Antigravity
                && t.file_name == AGY_UNIFIED_OAUTH_TOKEN_FILENAME
        }));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn codex_and_claude_fingerprints_ignore_access_token_rotation_and_detect_switches() {
        let codex_dir = temp_dir("codex");
        let codex_path = codex_dir.join(CODEX_AUTH_FILENAME);
        std::fs::write(
            &codex_path,
            r#"{"tokens":{"access_token":"tok_1","refresh_token":"rt_1","account_id":"acct_A"},"last_refresh":"2026-12-11T07:00:00Z"}"#,
        )
        .expect("write codex a1");
        let c1 = codex_auth_fingerprint_in_dir(&codex_dir).expect("c1");
        assert!(c1.starts_with("sha256:") && c1.len() == 71);
        assert!(!c1.contains("acct_A") && !c1.contains("tok_1"));

        std::fs::write(
            &codex_path,
            r#"{"tokens":{"access_token":"tok_2","refresh_token":"rt_1","account_id":"acct_A"},"last_refresh":"2026-12-11T08:00:00Z"}"#,
        )
        .expect("write codex a2");
        assert_eq!(Some(c1.clone()), codex_auth_fingerprint_in_dir(&codex_dir));

        std::fs::write(
            &codex_path,
            r#"{"tokens":{"access_token":"tok_3","refresh_token":"rt_2","account_id":"acct_B"}}"#,
        )
        .expect("write codex b");
        let c_b = codex_auth_fingerprint_in_dir(&codex_dir).expect("cb");
        assert_ne!(c1, c_b);

        let claude_dir = temp_dir("claude");
        let claude_path = claude_dir.join(CLAUDE_CREDENTIALS_FILENAME);
        std::fs::write(
            &claude_path,
            r#"{"claudeAiOauth":{"accessToken":"ca_1","refreshToken":"crt_A","expiresAt":1760000,"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#,
        )
        .expect("write claude a1");
        let cl1 = claude_auth_fingerprint_in_dir(&claude_dir).expect("cl1");
        assert!(cl1.starts_with("sha256:") && cl1.len() == 71);

        std::fs::write(
            &claude_path,
            r#"{"claudeAiOauth":{"accessToken":"ca_2","refreshToken":"crt_A","expiresAt":1999999,"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#,
        )
        .expect("write claude a2");
        assert_eq!(
            Some(cl1.clone()),
            claude_auth_fingerprint_in_dir(&claude_dir)
        );

        std::fs::write(
            &claude_path,
            r#"{"claudeAiOauth":{"accessToken":"ca_3","refreshToken":"crt_B","expiresAt":2000000,"subscriptionType":"pro","rateLimitTier":"default_claude_pro"}}"#,
        )
        .expect("write claude b");
        let cl_b = claude_auth_fingerprint_in_dir(&claude_dir).expect("clb");
        assert_ne!(cl1, cl_b);

        let _ = std::fs::remove_dir_all(&codex_dir);
        let _ = std::fs::remove_dir_all(&claude_dir);
    }

    #[test]
    fn codex_login_owner_auth_mode_and_claude_meta_fallback_detect_switches() {
        let codex_dir = temp_dir("codex_owner");
        let codex_path = codex_dir.join(CODEX_AUTH_FILENAME);
        std::fs::write(
            &codex_path,
            r#"{"auth_mode":"chatgpt","tokens":{"access_token":"t1","refresh_token":"r1","account_id":"org_shared","login_owner_id":"user_1"},"OPENAI_API_KEY":"sk-old"}"#,
        )
        .expect("write codex user 1");
        let fp_u1 = codex_auth_fingerprint_in_dir(&codex_dir).expect("u1");

        std::fs::write(
            &codex_path,
            r#"{"auth_mode":"chatgpt","tokens":{"access_token":"t2","refresh_token":"r1","account_id":"org_shared","login_owner_id":"user_1"},"last_refresh":"2026-12-11T09:00:00Z"}"#,
        )
        .expect("write codex user 1 rotated");
        assert_eq!(
            Some(fp_u1.clone()),
            codex_auth_fingerprint_in_dir(&codex_dir)
        );

        // Same workspace account_id, different login_owner_id -> distinct fingerprint!
        std::fs::write(
            &codex_path,
            r#"{"auth_mode":"chatgpt","tokens":{"access_token":"t3","refresh_token":"r2","account_id":"org_shared","login_owner_id":"user_2"}}"#,
        )
        .expect("write codex user 2");
        let fp_u2 = codex_auth_fingerprint_in_dir(&codex_dir).expect("u2");
        assert_ne!(fp_u1, fp_u2);

        // Switching auth_mode from chatgpt -> apikey changes fingerprint!
        std::fs::write(
            &codex_path,
            r#"{"auth_mode":"apikey","tokens":{"account_id":"org_shared","login_owner_id":"user_2"},"OPENAI_API_KEY":"sk-live-key"}"#,
        )
        .expect("write codex apikey");
        let fp_key = codex_auth_fingerprint_in_dir(&codex_dir).expect("key");
        assert_ne!(fp_u2, fp_key);

        // Claude Keychain-backed macOS layout: `.credentials.json` absent, `.claude.json` in parent dir
        let fake_home = temp_dir("claude_home");
        let dot_claude = fake_home.join(".claude");
        std::fs::create_dir_all(&dot_claude).expect("mkdir .claude");
        let meta_path = fake_home.join(CLAUDE_META_FILENAME);
        std::fs::write(
            &meta_path,
            r#"{"seenNotifications":{"a":1},"oauthAccount":{"accountUuid":"acct_1","emailAddress":"ClaudeOne@Example.com"}}"#,
        )
        .expect("write meta 1");
        let m1 = claude_auth_fingerprint_in_dir_with_parent_fallback(&dot_claude, true)
            .expect("meta fp 1");
        assert_eq!(claude_auth_fingerprint_in_dir(&dot_claude), None);
        assert_eq!(
            read_claude_oauth_email_in_dir(&dot_claude, true).as_deref(),
            Some("ClaudeOne@Example.com")
        );

        // Noisy `.claude.json` edits preserve same fingerprint
        std::fs::write(
            &meta_path,
            r#"{"seenNotifications":{"a":2,"b":3},"pluginUsage":{"x":1},"oauthAccount":{"accountUuid":"acct_1","emailAddress":"claudeone@example.com"}}"#,
        )
        .expect("write noisy meta 1");
        assert_eq!(
            Some(m1.clone()),
            claude_auth_fingerprint_in_dir_with_parent_fallback(&dot_claude, true)
        );

        // Account change in `.claude.json` updates fingerprint
        std::fs::write(
            &meta_path,
            r#"{"oauthAccount":{"accountUuid":"acct_2","emailAddress":"claudetwo@example.com"}}"#,
        )
        .expect("write meta 2");
        let m2 = claude_auth_fingerprint_in_dir_with_parent_fallback(&dot_claude, true)
            .expect("meta fp 2");
        assert_ne!(m1, m2);

        // Logout clears `oauthAccount` -> fingerprint becomes None
        std::fs::write(&meta_path, r#"{"seenNotifications":{}}"#).expect("write logout meta");
        assert_eq!(
            claude_auth_fingerprint_in_dir_with_parent_fallback(&dot_claude, true),
            None
        );

        let _ = std::fs::remove_dir_all(&codex_dir);
        let _ = std::fs::remove_dir_all(&fake_home);
    }
}
