//! Fast, non-blocking local provider readiness & authentication status probe.
//!
//! Performs purely local filesystem and environment checks (< 20 ms) without ever spawning
//! interactive CLIs or reading/logging/returning secret credential values.

use std::collections::HashSet;
use std::env;
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};

use orbit_protocol::ProviderKind;
pub use orbit_protocol::{ProviderAuthStatus, ProviderReadinessInfo};
use serde_json::Value;

#[cfg(test)]
use crate::resolve_provider_executable_in;
use crate::{default_executable_search_dirs, find_provider_executable_in};

/// Maximum number of bytes read from any local config/credential file during readiness probing.
const MAX_PROBE_FILE_BYTES: u64 = 64 * 1024;

/// Primary native coding agent providers always surfaced in onboarding & readiness diagnostics.
pub const PRIMARY_READINESS_PROVIDERS: [ProviderKind; 7] = [
    ProviderKind::ClaudeCode,
    ProviderKind::Codex,
    ProviderKind::Antigravity,
    ProviderKind::GeminiCli,
    ProviderKind::CursorAgent,
    ProviderKind::OpenCode,
    ProviderKind::Copilot,
];

/// Fast, non-blocking local readiness probe covering primary native providers plus any
/// additional installed native providers on this machine.
pub fn probe_local_provider_readiness() -> Vec<ProviderReadinessInfo> {
    let search_dirs = default_executable_search_dirs();
    let home = resolve_home_dir();
    let env_lookup = |key: &str| env::var(key).ok();
    let exec_lookup = |kind: ProviderKind| find_provider_executable_in(kind, &search_dirs);
    probe_provider_readiness_with(home.as_deref(), &env_lookup, &exec_lookup)
}

/// Testable core readiness probe accepting injected home directory, environment lookup,
/// and executable resolver so tests remain completely isolated from host state.
pub(crate) fn probe_provider_readiness_with(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
    exec_lookup: &dyn Fn(ProviderKind) -> Option<PathBuf>,
) -> Vec<ProviderReadinessInfo> {
    let mut ordered: Vec<ProviderKind> = PRIMARY_READINESS_PROVIDERS.to_vec();
    let mut seen: HashSet<ProviderKind> = ordered.iter().copied().collect();

    for &kind in ProviderKind::native_all() {
        if !seen.contains(&kind) && exec_lookup(kind).is_some() {
            seen.insert(kind);
            ordered.push(kind);
        }
    }

    let mut results = Vec::with_capacity(ordered.len());
    for kind in ordered {
        let executable = exec_lookup(kind);
        let installed = executable.is_some();
        let auth_status = if installed {
            probe_provider_auth_status(kind, executable.as_deref(), home, env_lookup)
        } else {
            ProviderAuthStatus::Unknown
        };
        let (install_hint, login_hint) = provider_hints(kind);

        results.push(ProviderReadinessInfo {
            kind,
            display_name: kind.display_name().to_string(),
            installed,
            executable_path: executable.map(|p| p.to_string_lossy().to_string()),
            auth_status,
            install_hint: install_hint.to_string(),
            login_hint: login_hint.to_string(),
        });
    }

    results
}

fn resolve_home_dir() -> Option<PathBuf> {
    env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
        .map(PathBuf::from)
}

fn selector_enabled(value: &str) -> bool {
    matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "true" | "1" | "yes" | "on"
    )
}

fn has_non_empty_env(env_lookup: &dyn Fn(&str) -> Option<String>, keys: &[&str]) -> bool {
    keys.iter().any(|key| {
        env_lookup(key).as_deref().is_some_and(|val| match *key {
            "CLAUDE_CODE_USE_VERTEX" | "CLAUDE_CODE_USE_BEDROCK" | "GOOGLE_GENAI_USE_VERTEXAI" => {
                selector_enabled(val)
            }
            _ => !val.trim().is_empty(),
        })
    })
}

fn read_small_file_capped(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() == 0 {
        return None;
    }
    let mut buf = String::new();
    let mut limited = file.take(MAX_PROBE_FILE_BYTES);
    limited.read_to_string(&mut buf).ok()?;
    if buf.trim().is_empty() {
        None
    } else {
        Some(buf)
    }
}

fn read_json_capped(path: &Path) -> Option<Value> {
    let raw = read_small_file_capped(path)?;
    serde_json::from_str::<Value>(&raw).ok()
}

fn file_is_non_empty(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|m| m.is_file() && m.len() > 0)
        .unwrap_or(false)
}

fn json_string_non_empty(value: &Value) -> bool {
    value.as_str().is_some_and(|s| !s.trim().is_empty())
}

fn json_object_non_empty(value: &Value) -> bool {
    value.as_object().is_some_and(|m| !m.is_empty())
}

fn probe_claude_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::ClaudeCode)) {
        return ProviderAuthStatus::Authenticated;
    }

    let cfg_dir = env_lookup("CLAUDE_CONFIG_DIR")
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|h| h.join(".claude")));

    if let Some(dir) = cfg_dir.as_deref() {
        if let Some(creds) = read_json_capped(&dir.join(".credentials.json")) {
            let has_oauth = creds.get("claudeAiOauth").is_some_and(|v| {
                v.get("accessToken").is_some_and(json_string_non_empty) || json_object_non_empty(v)
            });
            let has_direct_token = creds.get("accessToken").is_some_and(json_string_non_empty)
                || creds.get("refreshToken").is_some_and(json_string_non_empty)
                || creds.get("apiKey").is_some_and(json_string_non_empty);
            if has_oauth || has_direct_token {
                return ProviderAuthStatus::Authenticated;
            }
        }

        if let Some(settings) = read_json_capped(&dir.join("settings.json")) {
            let has_helper = settings
                .get("apiKeyHelper")
                .is_some_and(json_string_non_empty);
            let has_env_token =
                settings
                    .get("env")
                    .and_then(Value::as_object)
                    .is_some_and(|env_map| {
                        [
                            "ANTHROPIC_API_KEY",
                            "ANTHROPIC_AUTH_TOKEN",
                            "CLAUDE_CODE_OAUTH_TOKEN",
                        ]
                        .iter()
                        .any(|k| env_map.get(*k).is_some_and(json_string_non_empty))
                    });
            if has_helper || has_env_token {
                return ProviderAuthStatus::Authenticated;
            }
        }

        if claude_state_json_has_account(&dir.join(".claude.json")) {
            return ProviderAuthStatus::Authenticated;
        }
    }

    if let Some(h) = home
        && claude_state_json_has_account(&h.join(".claude.json"))
    {
        return ProviderAuthStatus::Authenticated;
    }

    if has_authenticated_isolated_slot(ProviderKind::ClaudeCode, home, env_lookup) {
        return ProviderAuthStatus::Authenticated;
    }

    // Do NOT invoke `security find-generic-password` here: background readiness probes must
    // never read macOS Keychain secrets, which triggers repeated Keychain ACL prompts after
    // app upgrades or ad-hoc re-signing.
    ProviderAuthStatus::Unauthenticated
}

fn claude_state_json_has_account(path: &Path) -> bool {
    let Some(doc) = read_json_capped(path) else {
        return false;
    };
    let has_oauth_account = doc.get("oauthAccount").is_some_and(json_object_non_empty);
    let has_primary_key = doc.get("primaryApiKey").is_some_and(json_string_non_empty);
    let has_account_uuid = doc.get("accountUuid").is_some_and(json_string_non_empty);
    has_oauth_account || has_primary_key || has_account_uuid
}

fn probe_codex_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Codex)) {
        return ProviderAuthStatus::Authenticated;
    }

    let codex_home = env_lookup("CODEX_HOME")
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|h| h.join(".codex")));

    if let Some(dir) = codex_home.as_deref()
        && let Some(doc) = read_json_capped(&dir.join("auth.json"))
    {
        let has_api_key = doc.get("OPENAI_API_KEY").is_some_and(json_string_non_empty)
            || doc.get("api_key").is_some_and(json_string_non_empty);
        let has_tokens = doc
            .get("tokens")
            .and_then(Value::as_object)
            .is_some_and(|t| {
                t.get("access_token").is_some_and(json_string_non_empty)
                    || t.get("refresh_token").is_some_and(json_string_non_empty)
                    || t.get("id_token").is_some_and(json_string_non_empty)
            });
        if has_api_key || has_tokens {
            return ProviderAuthStatus::Authenticated;
        }
    }

    if has_authenticated_isolated_slot(ProviderKind::Codex, home, env_lookup) {
        return ProviderAuthStatus::Authenticated;
    }

    ProviderAuthStatus::Unauthenticated
}

fn probe_antigravity_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Antigravity)) {
        return ProviderAuthStatus::Authenticated;
    }

    if let Some(h) = home {
        if gemini_oauth_marker_exists(&h.join(".gemini")) {
            return ProviderAuthStatus::Authenticated;
        }
        let agy_dir = h.join(".gemini").join("antigravity-cli");
        if dir_has_non_empty_auth_artifact(&agy_dir) {
            return ProviderAuthStatus::Authenticated;
        }
        let agy_config_dir = h.join(".config").join("antigravity");
        if dir_has_non_empty_auth_artifact(&agy_config_dir) {
            return ProviderAuthStatus::Authenticated;
        }
    }

    if has_authenticated_isolated_slot(ProviderKind::Antigravity, home, env_lookup) {
        return ProviderAuthStatus::Authenticated;
    }

    ProviderAuthStatus::Unauthenticated
}

fn resolve_orbit_home_for_readiness(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> Option<PathBuf> {
    env_lookup("ORBIT_HOME")
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|h| h.join(".orbit")))
}

fn antigravity_isolated_oauth_artifact_exists(slot_dir: &Path) -> bool {
    let gemini = slot_dir.join(".gemini");
    if gemini_oauth_marker_exists(&gemini) {
        return true;
    }
    let app_dir = gemini.join("antigravity-cli");
    [
        crate::auth_fingerprint::AGY_UNIFIED_OAUTH_TOKEN_FILENAME,
        crate::auth_fingerprint::AGY_OAUTH_TOKEN_FILENAME,
        "credentials.json",
        "oauth_creds.json",
        "token.json",
        "google_accounts.json",
    ]
    .iter()
    .any(|name| file_is_non_empty(&app_dir.join(name)))
}

fn isolated_slot_has_credentials(
    provider: ProviderKind,
    dir: &Path,
    isolation_kind: Option<&str>,
) -> bool {
    match provider {
        ProviderKind::Antigravity => match isolation_kind {
            Some("api_key") => file_is_non_empty(&dir.join("gemini_api_key")),
            Some("gcp_adc") => {
                file_is_non_empty(&dir.join("adc.json"))
                    || file_is_non_empty(
                        &dir.join("gcloud")
                            .join("application_default_credentials.json"),
                    )
            }
            _ => {
                antigravity_isolated_oauth_artifact_exists(dir)
                    || file_is_non_empty(&dir.join("gemini_api_key"))
                    || file_is_non_empty(&dir.join("adc.json"))
            }
        },
        ProviderKind::Codex => {
            if let Some(doc) = read_json_capped(&dir.join("auth.json")) {
                let has_api_key = doc.get("OPENAI_API_KEY").is_some_and(json_string_non_empty)
                    || doc.get("api_key").is_some_and(json_string_non_empty);
                let has_tokens = doc
                    .get("tokens")
                    .and_then(Value::as_object)
                    .is_some_and(|t| {
                        t.get("access_token").is_some_and(json_string_non_empty)
                            || t.get("refresh_token").is_some_and(json_string_non_empty)
                            || t.get("id_token").is_some_and(json_string_non_empty)
                    });
                has_api_key || has_tokens
            } else {
                false
            }
        }
        ProviderKind::ClaudeCode => {
            let has_creds = read_json_capped(&dir.join(".credentials.json")).is_some_and(|c| {
                c.get("claudeAiOauth").is_some_and(|v| {
                    v.get("accessToken").is_some_and(json_string_non_empty)
                        || json_object_non_empty(v)
                }) || c.get("accessToken").is_some_and(json_string_non_empty)
                    || c.get("refreshToken").is_some_and(json_string_non_empty)
                    || c.get("apiKey").is_some_and(json_string_non_empty)
            });
            has_creds || claude_state_json_has_account(&dir.join(".claude.json"))
        }
        _ => false,
    }
}

fn has_authenticated_isolated_slot(
    provider: ProviderKind,
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> bool {
    let Some(orbit_home) = resolve_orbit_home_for_readiness(home, env_lookup) else {
        return false;
    };
    let slots_root = orbit_home.join("account_slots").join(provider.slug());

    // When `accounts.json` exists, treat it as authoritative so revoked (`auth_required`) or
    // `unauthenticated` slots never cause false-positive readiness even if stale files linger.
    let accounts_path = orbit_home.join("accounts.json");
    if let Some(doc) = read_json_capped(&accounts_path)
        && let Some(slots) = doc.get("slots").and_then(Value::as_array)
    {
        for slot in slots {
            let slot_provider = slot.get("provider").and_then(Value::as_str);
            if slot_provider != Some(provider.slug()) {
                continue;
            }
            let auth_state = slot
                .get("auth_state")
                .and_then(Value::as_str)
                .unwrap_or("unknown");
            if matches!(auth_state, "auth_required" | "unauthenticated") {
                continue;
            }
            let Some(slot_id) = slot
                .get("slot_id")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
            else {
                continue;
            };
            let isolation = slot.get("isolation_kind").and_then(Value::as_str);
            let dir = slots_root.join(slot_id);
            if dir.is_dir() && isolated_slot_has_credentials(provider, &dir, isolation) {
                return true;
            }
        }
        return false;
    }

    let Ok(entries) = std::fs::read_dir(&slots_root) else {
        return false;
    };
    for entry in entries.flatten() {
        let dir = entry.path();
        if !dir.is_dir() {
            continue;
        }
        if isolated_slot_has_credentials(provider, &dir, None) {
            return true;
        }
    }
    false
}

fn dir_has_non_empty_auth_artifact(dir: &Path) -> bool {
    let raw_token_files = [
        crate::auth_fingerprint::AGY_UNIFIED_OAUTH_TOKEN_FILENAME,
        crate::auth_fingerprint::AGY_OAUTH_TOKEN_FILENAME,
    ];
    for name in raw_token_files {
        if file_is_non_empty(&dir.join(name)) {
            return true;
        }
    }
    let known_files = [
        "credentials.json",
        "oauth_creds.json",
        "auth.json",
        "token.json",
        "session.json",
        "google_accounts.json",
    ];
    for name in known_files {
        let candidate = dir.join(name);
        if let Some(doc) = read_json_capped(&candidate)
            && json_object_non_empty(&doc)
        {
            return true;
        }
    }
    // Antigravity CLI also persists local user state / token caches under `~/.gemini/antigravity-cli`
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|ext| ext.eq_ignore_ascii_case("pb") || ext.eq_ignore_ascii_case("db"))
                && file_is_non_empty(&path)
            {
                return true;
            }
        }
    }
    false
}

fn gemini_oauth_marker_exists(gemini_dir: &Path) -> bool {
    if let Some(doc) = read_json_capped(&gemini_dir.join("oauth_creds.json"))
        && json_object_non_empty(&doc)
    {
        return true;
    }
    if let Some(doc) = read_json_capped(&gemini_dir.join("google_accounts.json"))
        && doc.get("active").is_some_and(json_string_non_empty)
    {
        return true;
    }
    false
}

fn probe_gemini_cli_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::GeminiCli)) {
        return ProviderAuthStatus::Authenticated;
    }

    if let Some(h) = home {
        let gemini_dir = h.join(".gemini");
        if gemini_oauth_marker_exists(&gemini_dir) {
            return ProviderAuthStatus::Authenticated;
        }
        if let Some(settings) = read_json_capped(&gemini_dir.join("settings.json"))
            && settings
                .get("selectedAuthType")
                .is_some_and(json_string_non_empty)
        {
            return ProviderAuthStatus::Authenticated;
        }
    }

    ProviderAuthStatus::Unauthenticated
}

fn probe_cursor_agent_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::CursorAgent)) {
        return ProviderAuthStatus::Authenticated;
    }

    if let Some(h) = home {
        for candidate in [
            h.join(".cursor").join("auth.json"),
            h.join(".cursor").join("cli-config.json"),
            h.join(".config").join("cursor").join("auth.json"),
        ] {
            if let Some(doc) = read_json_capped(&candidate)
                && json_object_non_empty(&doc)
            {
                return ProviderAuthStatus::Authenticated;
            }
        }
    }

    ProviderAuthStatus::Unauthenticated
}

fn probe_opencode_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::OpenCode)) {
        return ProviderAuthStatus::Authenticated;
    }

    let xdg_data = env_lookup("XDG_DATA_HOME")
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|h| h.join(".local").join("share")));
    if let Some(data_dir) = xdg_data.as_deref()
        && let Some(doc) = read_json_capped(&data_dir.join("opencode").join("auth.json"))
        && json_object_non_empty(&doc)
    {
        return ProviderAuthStatus::Authenticated;
    }

    if let Some(h) = home {
        for candidate in [
            h.join(".config").join("opencode").join("auth.json"),
            h.join(".config").join("opencode").join("opencode.json"),
        ] {
            if let Some(doc) = read_json_capped(&candidate)
                && json_object_non_empty(&doc)
            {
                return ProviderAuthStatus::Authenticated;
            }
        }
    }

    ProviderAuthStatus::Unauthenticated
}

fn probe_copilot_auth(
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Copilot)) {
        return ProviderAuthStatus::Authenticated;
    }

    if let Some(h) = home {
        for json_path in [
            h.join(".config").join("github-copilot").join("hosts.json"),
            h.join(".config").join("github-copilot").join("apps.json"),
            h.join(".copilot").join("config.json"),
        ] {
            if let Some(doc) = read_json_capped(&json_path)
                && json_object_non_empty(&doc)
            {
                return ProviderAuthStatus::Authenticated;
            }
        }
        let gh_hosts = h.join(".config").join("gh").join("hosts.yml");
        if let Some(raw) = read_small_file_capped(&gh_hosts)
            && (raw.contains("oauth_token:") || raw.contains("user:"))
        {
            return ProviderAuthStatus::Authenticated;
        }
    }

    ProviderAuthStatus::Unauthenticated
}

fn probe_provider_auth_status(
    kind: ProviderKind,
    executable: Option<&Path>,
    home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> ProviderAuthStatus {
    match kind {
        ProviderKind::ClaudeCode => probe_claude_auth(home, env_lookup),
        ProviderKind::Codex => probe_codex_auth(home, env_lookup),
        ProviderKind::Antigravity => probe_antigravity_auth(home, env_lookup),
        ProviderKind::GeminiCli => probe_gemini_cli_auth(home, env_lookup),
        ProviderKind::CursorAgent => probe_cursor_agent_auth(home, env_lookup),
        ProviderKind::OpenCode => probe_opencode_auth(home, env_lookup),
        ProviderKind::Copilot => probe_copilot_auth(home, env_lookup),
        ProviderKind::Goose => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Goose))
                || home.is_some_and(|h| {
                    file_is_non_empty(&h.join(".config").join("goose").join("config.yaml"))
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unknown
            }
        }
        ProviderKind::Pi => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Pi))
                || env_lookup("PI_CODING_AGENT_DIR")
                    .filter(|s| !s.trim().is_empty())
                    .map(PathBuf::from)
                    .is_some_and(|dir| {
                        read_json_capped(&dir.join("auth.json"))
                            .is_some_and(|d| json_object_non_empty(&d))
                    })
                || home.is_some_and(|h| {
                    read_json_capped(&h.join(".pi").join("agent").join("auth.json"))
                        .is_some_and(|d| json_object_non_empty(&d))
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unauthenticated
            }
        }
        ProviderKind::Kimi => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Kimi))
                || home.is_some_and(|h| {
                    file_is_non_empty(&h.join(".kimi").join("config.toml"))
                        || read_json_capped(&h.join(".kimi").join("credentials.json"))
                            .is_some_and(|d| json_object_non_empty(&d))
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unauthenticated
            }
        }
        ProviderKind::Cline => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Cline))
                || home.is_some_and(|h| {
                    file_is_non_empty(&h.join(".cline").join("data").join("globalState.json"))
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unknown
            }
        }
        ProviderKind::MistralVibe => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::MistralVibe))
                || home.is_some_and(|h| {
                    file_is_non_empty(&h.join(".vibe").join("config.toml"))
                        || file_is_non_empty(
                            &h.join(".config").join("mistral-vibe").join("config.toml"),
                        )
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unauthenticated
            }
        }
        ProviderKind::Augment => {
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Augment))
                || home.is_some_and(|h| {
                    read_json_capped(&h.join(".augment").join("session.json"))
                        .is_some_and(|d| json_object_non_empty(&d))
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unauthenticated
            }
        }
        ProviderKind::Dsh => {
            let (wrapper_dsh_home, wrapper_has_api_key) = executable
                .and_then(detect_dsh_wrapper_env)
                .unwrap_or((None, false));
            let dsh_home = env_lookup("DSH_HOME")
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from)
                .or(wrapper_dsh_home)
                .or_else(|| home.map(|h| h.join(".dsh")));
            if has_non_empty_env(env_lookup, auth_keys(ProviderKind::Dsh))
                || wrapper_has_api_key
                || dsh_home.as_deref().is_some_and(|dir| {
                    file_is_non_empty(&dir.join(".credentials.yaml"))
                        || file_is_non_empty(&dir.join("cordis.patch.yml"))
                        || file_is_non_empty(
                            &dir.join("profiles").join("acp").join("cordis.patch.yml"),
                        )
                        || file_is_non_empty(
                            &dir.join("profiles").join("web").join("cordis.patch.yml"),
                        )
                })
            {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unknown
            }
        }
        ProviderKind::Acp => ProviderAuthStatus::Unknown,
    }
}

/// Target operating system for onboarding install command hints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintTargetOs {
    MacOs,
    Linux,
    Windows,
}

impl HintTargetOs {
    pub const fn current() -> Self {
        #[cfg(target_os = "windows")]
        {
            Self::Windows
        }
        #[cfg(target_os = "macos")]
        {
            Self::MacOs
        }
        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
        {
            Self::Linux
        }
    }
}

/// Return OS-appropriate `(install_hint, login_hint)` onboarding commands for `kind`.
/// Windows never recommends `brew install` or `curl ... | bash`; Linux never recommends
/// macOS-centric `brew install`.
pub fn provider_hints_for_os(kind: ProviderKind, os: HintTargetOs) -> (&'static str, &'static str) {
    match os {
        HintTargetOs::Windows => match kind {
            ProviderKind::ClaudeCode => (
                "irm https://claude.ai/install.ps1 | iex",
                "claude auth login",
            ),
            ProviderKind::Codex => ("npm install -g @openai/codex", "codex login"),
            ProviderKind::Antigravity => (
                "irm https://antigravity.google/cli/install.ps1 | iex",
                "agy login",
            ),
            ProviderKind::GeminiCli => ("npm install -g @google/gemini-cli", "gemini"),
            ProviderKind::CursorAgent => (
                "irm 'https://cursor.com/install?win32=true' | iex",
                "cursor-agent login",
            ),
            ProviderKind::OpenCode => ("npm install -g opencode-ai", "opencode auth login"),
            ProviderKind::Copilot => ("npm install -g @github/copilot", "copilot login"),
            ProviderKind::Goose => (
                "irm https://github.com/aaif-goose/goose/releases/download/stable/download_cli.ps1 | iex",
                "goose configure",
            ),
            ProviderKind::Pi => ("npm install -g @mariozechner/pi-coding-agent", "pi"),
            ProviderKind::Kimi => ("uv tool install kimi-cli", "kimi login"),
            ProviderKind::Cline => ("npm install -g cline", "cline auth"),
            ProviderKind::MistralVibe => ("uv tool install mistral-vibe", "vibe"),
            ProviderKind::Augment => ("npm install -g @augmentcode/auggie", "auggie login"),
            ProviderKind::Dsh => ("npm install -g @deepseek-ai/dsh", "dsh"),
            ProviderKind::Acp => ("", ""),
        },
        HintTargetOs::MacOs => match kind {
            ProviderKind::ClaudeCode => (
                "curl -fsSL https://claude.ai/install.sh | bash",
                "claude auth login",
            ),
            ProviderKind::Codex => ("npm install -g @openai/codex", "codex login"),
            ProviderKind::Antigravity => ("brew install antigravity-cli", "agy login"),
            ProviderKind::GeminiCli => ("npm install -g @google/gemini-cli", "gemini"),
            ProviderKind::CursorAgent => (
                "curl https://cursor.com/install -fsS | bash",
                "cursor-agent login",
            ),
            ProviderKind::OpenCode => ("brew install opencode", "opencode auth login"),
            ProviderKind::Copilot => ("npm install -g @github/copilot", "copilot login"),
            ProviderKind::Goose => ("brew install block-goose-cli", "goose configure"),
            ProviderKind::Pi => ("npm install -g @mariozechner/pi-coding-agent", "pi"),
            ProviderKind::Kimi => ("uv tool install kimi-cli", "kimi login"),
            ProviderKind::Cline => ("npm install -g cline", "cline auth"),
            ProviderKind::MistralVibe => ("uv tool install mistral-vibe", "vibe"),
            ProviderKind::Augment => ("npm install -g @augmentcode/auggie", "auggie login"),
            ProviderKind::Dsh => ("npm install -g @deepseek-ai/dsh", "dsh"),
            ProviderKind::Acp => ("", ""),
        },
        HintTargetOs::Linux => match kind {
            ProviderKind::ClaudeCode => (
                "curl -fsSL https://claude.ai/install.sh | bash",
                "claude auth login",
            ),
            ProviderKind::Codex => ("npm install -g @openai/codex", "codex login"),
            ProviderKind::Antigravity => (
                "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                "agy login",
            ),
            ProviderKind::GeminiCli => ("npm install -g @google/gemini-cli", "gemini"),
            ProviderKind::CursorAgent => (
                "curl https://cursor.com/install -fsS | bash",
                "cursor-agent login",
            ),
            ProviderKind::OpenCode => (
                "curl -fsSL https://opencode.ai/install | bash",
                "opencode auth login",
            ),
            ProviderKind::Copilot => ("npm install -g @github/copilot", "copilot login"),
            ProviderKind::Goose => (
                "curl -fsSL https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh | bash",
                "goose configure",
            ),
            ProviderKind::Pi => ("npm install -g @mariozechner/pi-coding-agent", "pi"),
            ProviderKind::Kimi => ("uv tool install kimi-cli", "kimi login"),
            ProviderKind::Cline => ("npm install -g cline", "cline auth"),
            ProviderKind::MistralVibe => ("uv tool install mistral-vibe", "vibe"),
            ProviderKind::Augment => ("npm install -g @augmentcode/auggie", "auggie login"),
            ProviderKind::Dsh => ("npm install -g @deepseek-ai/dsh", "dsh"),
            ProviderKind::Acp => ("", ""),
        },
    }
}

pub(crate) fn provider_hints(kind: ProviderKind) -> (&'static str, &'static str) {
    provider_hints_for_os(kind, HintTargetOs::current())
}

fn parse_windows_batch_pi_override(text: &str) -> Option<String> {
    for raw_line in text.lines() {
        let trimmed = raw_line.trim().trim_start_matches('@').trim();
        if trimmed.is_empty()
            || trimmed.starts_with("::")
            || (trimmed.len() >= 3
                && trimmed
                    .get(..3)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("rem"))
                && trimmed
                    .get(3..)
                    .is_some_and(|s| s.starts_with(char::is_whitespace)))
        {
            continue;
        }
        // Ignore conditional fallback guards like `if not defined PI_CODING_AGENT_DIR set ...`
        if trimmed.len() >= 3
            && trimmed
                .get(..2)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("if"))
            && trimmed
                .get(2..)
                .is_some_and(|s| s.starts_with(char::is_whitespace))
        {
            continue;
        }
        if trimmed.len() < 4
            || !trimmed
                .get(..3)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("set"))
        {
            continue;
        }
        let after_set = trimmed.get(3..)?;
        if !after_set.starts_with(char::is_whitespace) {
            continue;
        }
        let rest = after_set.trim_start();
        let (quoted, assignment) = if let Some(inner) = rest.strip_prefix('"') {
            (true, inner)
        } else {
            (false, rest)
        };
        let Some((key, raw_val)) = assignment.split_once('=') else {
            continue;
        };
        if !key.trim().eq_ignore_ascii_case("PI_CODING_AGENT_DIR") {
            continue;
        }
        let val_part = if quoted {
            raw_val.split('"').next().unwrap_or(raw_val)
        } else {
            raw_val.split(['&', '|']).next().unwrap_or(raw_val)
        };
        let clean = val_part
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .trim()
            .to_string();
        let upper = clean.to_ascii_uppercase();
        if !clean.is_empty()
            && !upper.contains("%PI_CODING_AGENT_DIR%")
            && !upper.contains("!PI_CODING_AGENT_DIR!")
        {
            return Some(clean);
        }
    }
    None
}

fn parse_powershell_pi_override(text: &str) -> Option<String> {
    for raw_line in text.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        // Ignore conditional fallback guards like `if (-not $env:PI_CODING_AGENT_DIR) { ... }`
        if trimmed.len() >= 3
            && trimmed
                .get(..2)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("if"))
            && trimmed
                .get(2..)
                .is_some_and(|s| s.starts_with(|c: char| c.is_whitespace() || c == '('))
        {
            continue;
        }
        let prefix = "$env:PI_CODING_AGENT_DIR";
        if trimmed.len() <= prefix.len()
            || !trimmed
                .get(..prefix.len())
                .is_some_and(|s| s.eq_ignore_ascii_case(prefix))
        {
            continue;
        }
        let after_var = trimmed.get(prefix.len()..)?.trim_start();
        let Some(raw_rhs) = after_var.strip_prefix('=') else {
            continue;
        };
        let rhs = raw_rhs.trim_start();
        let extracted = if let Some(inner) = rhs.strip_prefix('"') {
            inner.split('"').next().unwrap_or(inner)
        } else if let Some(inner) = rhs.strip_prefix('\'') {
            inner.split('\'').next().unwrap_or(inner)
        } else {
            rhs.split(['#', ';']).next().unwrap_or(rhs)
        };
        let clean = extracted.trim().to_string();
        let lower = clean.to_ascii_lowercase();
        if !clean.is_empty() && !lower.contains("$env:pi_coding_agent_dir") {
            return Some(clean);
        }
    }
    None
}

/// Inspect a `pi` executable path for a shell or Windows wrapper (`.sh` / POSIX `#!`, `.cmd` / `.bat`,
/// or `.ps1`) that unconditionally sets `PI_CODING_AGENT_DIR=...`, overriding per-slot `extra_env`
/// isolation.
///
/// Returns `Some(exported_dir)` when such an override is detected so Orbit refuses to treat
/// the wrapper-pinned install as multi-account capable instead of silently sharing one auth store.
pub fn detect_pi_wrapper_override(executable: &Path) -> Option<String> {
    let file = std::fs::File::open(executable).ok()?;
    let mut buf = Vec::new();
    use std::io::Read;
    file.take(16 * 1024).read_to_end(&mut buf).ok()?;
    let raw_text = std::str::from_utf8(&buf).ok()?;
    let text = raw_text.strip_prefix('\u{feff}').unwrap_or(raw_text);

    let ext_lower = executable
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase);
    match ext_lower.as_deref() {
        Some("cmd" | "bat") => return parse_windows_batch_pi_override(text),
        Some("ps1") => return parse_powershell_pi_override(text),
        _ => {}
    }

    if !text.starts_with("#!") {
        return None;
    }
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("export ") {
            let rest = rest.trim_start();
            if let Some(val) = rest.strip_prefix("PI_CODING_AGENT_DIR=") {
                let clean = val.trim().trim_matches('"').trim_matches('\'').to_string();
                if !clean.is_empty() && !clean.contains("${PI_CODING_AGENT_DIR") {
                    return Some(clean);
                }
            }
        }
    }
    None
}

/// Resolve existing DeepSeek Harness (`dsh`) configuration file paths that affect live model
/// discovery (e.g. `profiles/acp/cordis.patch.yml`, `cordis.patch.yml`, `.credentials.yaml`)
/// so daemon model catalog caching invalidates automatically when local DSH model configs change.
pub fn resolve_dsh_config_fingerprint_paths(executable: Option<&Path>) -> Vec<PathBuf> {
    let env_home = std::env::var("DSH_HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let wrapper_home = executable
        .and_then(detect_dsh_wrapper_env)
        .and_then(|(home, _)| home);
    let default_home = resolve_home_dir().map(|h| h.join(".dsh"));
    let Some(dsh_home) = env_home.or(wrapper_home).or(default_home) else {
        return Vec::new();
    };
    let candidates = [
        dsh_home.join(".credentials.yaml"),
        dsh_home.join("cordis.patch.yml"),
        dsh_home
            .join("profiles")
            .join("acp")
            .join("cordis.patch.yml"),
    ];
    candidates.into_iter().filter(|p| p.is_file()).collect()
}

/// Inspect a `dsh` POSIX shell wrapper (`#!`) for exported `DSH_HOME` or DeepSeek/local API key
/// configuration so readiness probing recognizes wrapper-configured installations without
/// spawning the CLI or leaking credential values.
pub(crate) fn detect_dsh_wrapper_env(executable: &Path) -> Option<(Option<PathBuf>, bool)> {
    let file = std::fs::File::open(executable).ok()?;
    let mut buf = Vec::new();
    file.take(16 * 1024).read_to_end(&mut buf).ok()?;
    let raw_text = std::str::from_utf8(&buf).ok()?;
    let text = raw_text.strip_prefix('\u{feff}').unwrap_or(raw_text);
    if !text.starts_with("#!") {
        return None;
    }
    let mut dsh_home: Option<PathBuf> = None;
    let mut has_api_key = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let assign = trimmed
            .strip_prefix("export ")
            .map(str::trim_start)
            .unwrap_or(trimmed);
        if let Some(raw_val) = assign.strip_prefix("DSH_HOME=") {
            let mut clean = raw_val
                .split('#')
                .next()
                .unwrap_or(raw_val)
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .trim();
            if let Some(inner) = clean
                .strip_prefix("${DSH_HOME:-")
                .and_then(|s| s.strip_suffix('}'))
            {
                clean = inner.trim().trim_matches('"').trim_matches('\'');
            }
            if !clean.is_empty() && !clean.contains('$') {
                let p = PathBuf::from(clean);
                if p.is_absolute() {
                    dsh_home = Some(p);
                }
            }
        } else if let Some(raw_val) = assign
            .strip_prefix("DEEPSEEK_API_KEY=")
            .or_else(|| assign.strip_prefix("DSH_LOCAL_API_KEY="))
        {
            let clean = raw_val
                .split('#')
                .next()
                .unwrap_or(raw_val)
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .trim();
            if !clean.is_empty() {
                has_api_key = true;
            }
        }
    }
    Some((dsh_home, has_api_key))
}

/// Convenience helper for resolving provider executable against an explicit search path in tests.
#[cfg(test)]
fn resolve_exec_in_dirs(kind: ProviderKind, dirs: &[PathBuf]) -> Option<PathBuf> {
    resolve_provider_executable_in(kind, None, dirs)
}

fn auth_keys(kind: ProviderKind) -> &'static [&'static str] {
    match kind {
        ProviderKind::ClaudeCode => &[
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_AUTH_TOKEN",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "CLAUDE_CODE_USE_BEDROCK",
            "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY",
        ],
        ProviderKind::Codex => &["OPENAI_API_KEY", "CODEX_API_KEY"],
        ProviderKind::Antigravity => &[
            "GEMINI_API_KEY",
            "GOOGLE_API_KEY",
            "ANTIGRAVITY_API_KEY",
            "GOOGLE_CLOUD_PROJECT",
        ],
        ProviderKind::GeminiCli => &[
            "GEMINI_API_KEY",
            "GOOGLE_API_KEY",
            "GOOGLE_GENAI_USE_VERTEXAI",
        ],
        ProviderKind::CursorAgent => &["CURSOR_API_KEY"],
        ProviderKind::OpenCode => &[
            "ANTHROPIC_API_KEY",
            "OPENAI_API_KEY",
            "GEMINI_API_KEY",
            "OPENROUTER_API_KEY",
            "OPENCODE_API_KEY",
        ],
        ProviderKind::Copilot => &["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"],
        ProviderKind::Goose => &[
            "ANTHROPIC_API_KEY",
            "OPENAI_API_KEY",
            "GOOGLE_API_KEY",
            "OPENROUTER_API_KEY",
        ],
        ProviderKind::Pi => &["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"],
        ProviderKind::Kimi => &["KIMI_API_KEY", "MOONSHOT_API_KEY"],
        ProviderKind::Cline => &["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY"],
        ProviderKind::MistralVibe => &["MISTRAL_API_KEY"],
        ProviderKind::Augment => &["AUGMENT_API_TOKEN", "AUGMENT_SESSION_AUTH"],
        ProviderKind::Dsh => &["DEEPSEEK_API_KEY", "DSH_LOCAL_API_KEY"],
        ProviderKind::Acp => &[],
    }
}

const GEMINI_VERTEX: &[&str] = &[
    "GOOGLE_GENAI_USE_VERTEXAI",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_CLOUD_PROJECT",
    "GOOGLE_CLOUD_LOCATION",
    "CLOUD_ML_REGION",
];
const CLAUDE_VERTEX: &[&str] = &[
    "CLAUDE_CODE_USE_VERTEX",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "CLOUD_ML_REGION",
    "ANTHROPIC_VERTEX_PROJECT_ID",
];
const CLAUDE_BEDROCK: &[&str] = &[
    "CLAUDE_CODE_USE_BEDROCK",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_PROFILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "AWS_CONFIG_FILE",
    "ANTHROPIC_BEDROCK_BASE_URL",
];

fn model_auth_key(model: &str) -> Option<&'static str> {
    let model = model.trim().to_ascii_lowercase();
    let vendor = model.split(['/', ':']).next()?;
    match vendor {
        "openai" => Some("OPENAI_API_KEY"),
        "anthropic" => Some("ANTHROPIC_API_KEY"),
        "gemini" | "google" => Some("GEMINI_API_KEY"),
        "openrouter" => Some("OPENROUTER_API_KEY"),
        "opencode" => Some("OPENCODE_API_KEY"),
        _ if vendor.starts_with("claude-") => Some("ANTHROPIC_API_KEY"),
        _ if vendor.starts_with("gpt-") => Some("OPENAI_API_KEY"),
        _ if vendor.starts_with("gemini-") => Some("GEMINI_API_KEY"),
        _ => None,
    }
}

/// Isolated slots supply their own overrides. Never fall back to the user's default key.
pub fn authorize_session_env(
    kind: ProviderKind,
    model: Option<&str>,
    isolated: bool,
    target: &mut std::collections::HashMap<String, String>,
    lookup: impl Fn(&str) -> Option<String>,
) {
    if isolated {
        return;
    }
    let read = |key: &str| lookup(key).filter(|s| !s.trim().is_empty());
    let modes: &[&[&str]] = match kind {
        ProviderKind::GeminiCli => &[GEMINI_VERTEX],
        ProviderKind::ClaudeCode => &[CLAUDE_BEDROCK, CLAUDE_VERTEX],
        _ => &[],
    };
    for mode in modes {
        if let Some((&selector, companions)) = mode.split_first()
            && let Some(value) = read(selector)
            && selector_enabled(&value)
        {
            target.insert(selector.into(), value);
            for &key in companions {
                if let Some(value) = read(key) {
                    target.insert(key.into(), value);
                }
            }
            return;
        }
    }
    let keys = auth_keys(kind);
    let multi = matches!(
        kind,
        ProviderKind::OpenCode | ProviderKind::Goose | ProviderKind::Pi | ProviderKind::Cline
    );
    let selected = if multi {
        match model.map(str::trim).filter(|m| {
            !m.is_empty() && !m.eq_ignore_ascii_case("default") && !m.eq_ignore_ascii_case("auto")
        }) {
            Some(m) => match model_auth_key(m) {
                Some("GEMINI_API_KEY") if kind == ProviderKind::Goose => Some("GOOGLE_API_KEY"),
                Some(key) => Some(key),
                None => return,
            },
            None => None,
        }
    } else {
        None
    };
    let mut available = keys
        .iter()
        .copied()
        .filter(|key| !modes.iter().any(|mode| mode.first() == Some(key)))
        .filter(|key| selected.is_none_or(|wanted| wanted == *key))
        .filter_map(|key| read(key).map(|value| (key, value)));
    if let Some((key, value)) = available.next()
        && (!multi || available.next().is_none())
    {
        target.insert(key.into(), value);
    }
}

#[test]
fn auth_mode_scopes_companions_and_multi_vendor_keys() {
    for (kind, mode) in [
        (ProviderKind::GeminiCli, GEMINI_VERTEX),
        (ProviderKind::ClaudeCode, CLAUDE_VERTEX),
        (ProviderKind::ClaudeCode, CLAUDE_BEDROCK),
    ] {
        for isolated in [false, true] {
            let mut env = std::collections::HashMap::new();
            authorize_session_env(kind, None, isolated, &mut env, |key| {
                if key == mode[0] {
                    Some("true".into())
                } else {
                    Some("value".into())
                }
            });
            assert_eq!(env.len(), if isolated { 0 } else { mode.len() });
            assert!(env.keys().all(|k| mode.contains(&k.as_str())));
        }
    }
    for (model, key) in [
        (Some("openai/gpt-5"), Some("OPENAI_API_KEY")),
        (Some("anthropic/claude"), Some("ANTHROPIC_API_KEY")),
        (None, None),
        (Some("other/model"), None),
    ] {
        let mut env = std::collections::HashMap::new();
        authorize_session_env(ProviderKind::Pi, model, false, &mut env, |_| {
            Some("key".into())
        });
        assert_eq!(
            env.keys().map(String::as_str).collect::<Vec<_>>(),
            key.into_iter().collect::<Vec<_>>()
        );
    }
    let mut env = std::collections::HashMap::new();
    authorize_session_env(ProviderKind::GeminiCli, None, false, &mut env, |_| {
        Some("false".into())
    });
    assert_eq!(env.len(), 1);
    assert!(env.contains_key("GEMINI_API_KEY"));
}

#[test]
fn launch_matches_readiness_for_every_provider() {
    for &kind in ProviderKind::all() {
        for &key in auth_keys(kind) {
            let value = if key.contains("_USE_") {
                "true"
            } else {
                "default"
            };
            let lookup = |k: &str| (k == key).then(|| value.to_string());
            assert_eq!(
                probe_provider_auth_status(kind, None, None, &lookup),
                ProviderAuthStatus::Authenticated
            );
            let mut target = std::collections::HashMap::new();
            authorize_session_env(kind, None, false, &mut target, lookup);
            assert_eq!(target.get(key).map(String::as_str), Some(value));
            target.clear();
            authorize_session_env(kind, None, true, &mut target, lookup);
            assert!(target.is_empty());
            target.insert(key.into(), "slot".into());
            authorize_session_env(kind, None, true, &mut target, lookup);
            assert_eq!(target.get(key).map(String::as_str), Some("slot"));
        }
        let mut target = std::collections::HashMap::new();
        authorize_session_env(kind, None, false, &mut target, |_| {
            Some("credential".into())
        });
        let ambiguous = matches!(
            kind,
            ProviderKind::OpenCode | ProviderKind::Goose | ProviderKind::Pi | ProviderKind::Cline
        );
        assert_eq!(
            target.len(),
            usize::from(!ambiguous && !auth_keys(kind).is_empty())
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn make_temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "orbit_readiness_{tag}_{}",
            uuid::Uuid::new_v4()
                .simple()
                .to_string()
                .get(..8)
                .expect("ASCII UUID")
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[cfg(unix)]
    fn make_exec(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(path, "#!/bin/sh\nexit 0\n").expect("write exec");
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }

    #[cfg(not(unix))]
    fn make_exec(path: &Path) {
        let target = if path.extension().is_none() {
            path.with_extension("cmd")
        } else {
            path.to_path_buf()
        };
        std::fs::write(target, "@echo off\r\necho ok\r\n").expect("write exec");
    }

    #[test]
    fn not_installed_primary_providers_report_unknown_and_hints() {
        let tmp = make_temp_dir("empty");
        let empty_bin = tmp.join("bin");
        let empty_home = tmp.join("home");
        std::fs::create_dir_all(&empty_bin).expect("mkdir bin");
        std::fs::create_dir_all(&empty_home).expect("mkdir home");

        let env_map: HashMap<&str, &str> = HashMap::new();
        let search_dirs = vec![empty_bin];
        let results = probe_provider_readiness_with(
            Some(&empty_home),
            &|k| env_map.get(k).map(|v| (*v).to_string()),
            &|kind| resolve_exec_in_dirs(kind, &search_dirs),
        );

        assert_eq!(results.len(), PRIMARY_READINESS_PROVIDERS.len());
        for item in &results {
            assert!(!item.installed, "expected {:?} not installed", item.kind);
            assert!(item.executable_path.is_none());
            assert_eq!(item.auth_status, ProviderAuthStatus::Unknown);
            assert!(!item.install_hint.is_empty());
            assert!(!item.login_hint.is_empty());
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn installed_providers_detect_unauthenticated_and_credential_files() {
        let tmp = make_temp_dir("files");
        let bin_dir = tmp.join("bin");
        let home_dir = tmp.join("home");
        std::fs::create_dir_all(&bin_dir).expect("mkdir bin");
        std::fs::create_dir_all(&home_dir).expect("mkdir home");

        // Install Claude, Codex, Antigravity, Gemini, plus extra native provider Pi
        make_exec(&bin_dir.join(ProviderKind::ClaudeCode.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::Codex.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::Antigravity.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::GeminiCli.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::Pi.default_binary()));

        let search_dirs = vec![bin_dir];
        let env_map: HashMap<&str, &str> = HashMap::new();

        // 1. Before any credentials exist -> installed ones should be Unauthenticated
        let before = probe_provider_readiness_with(
            Some(&home_dir),
            &|k| env_map.get(k).map(|v| (*v).to_string()),
            &|kind| resolve_exec_in_dirs(kind, &search_dirs),
        );
        assert_eq!(before.len(), PRIMARY_READINESS_PROVIDERS.len() + 1);
        for kind in [
            ProviderKind::ClaudeCode,
            ProviderKind::Codex,
            ProviderKind::Antigravity,
            ProviderKind::GeminiCli,
            ProviderKind::Pi,
        ] {
            let entry = before
                .iter()
                .find(|r| r.kind == kind)
                .expect("provider present");
            assert!(entry.installed);
            assert!(entry.executable_path.is_some());
            assert_eq!(
                entry.auth_status,
                ProviderAuthStatus::Unauthenticated,
                "expected {:?} unauthenticated initially",
                kind
            );
        }

        // 2. Empty JSON `{}` should NOT count as authenticated
        std::fs::create_dir_all(home_dir.join(".codex")).expect("mkdir .codex");
        std::fs::write(home_dir.join(".codex").join("auth.json"), "{}").expect("write empty");
        let empty_json_probe = probe_provider_readiness_with(
            Some(&home_dir),
            &|k| env_map.get(k).map(|v| (*v).to_string()),
            &|kind| resolve_exec_in_dirs(kind, &search_dirs),
        );
        let codex_empty = empty_json_probe
            .iter()
            .find(|r| r.kind == ProviderKind::Codex)
            .expect("codex present");
        assert_eq!(codex_empty.auth_status, ProviderAuthStatus::Unauthenticated);

        // 3. Populate valid local credential markers -> Authenticated
        std::fs::write(
            home_dir.join(".claude.json"),
            r#"{"oauthAccount":{"accountUuid":"acct-1"}}"#,
        )
        .expect("write .claude.json");
        std::fs::write(
            home_dir.join(".codex").join("auth.json"),
            r#"{"tokens":{"access_token":"tok-redacted"}}"#,
        )
        .expect("write codex auth.json");
        std::fs::create_dir_all(home_dir.join(".gemini").join("antigravity-cli"))
            .expect("mkdir agy");
        std::fs::write(
            home_dir
                .join(".gemini")
                .join("antigravity-cli")
                .join("credentials.json"),
            r#"{"token":"ok"}"#,
        )
        .expect("write agy creds");
        std::fs::write(
            home_dir.join(".gemini").join("oauth_creds.json"),
            r#"{"access_token":"ok"}"#,
        )
        .expect("write gemini oauth");

        let after = probe_provider_readiness_with(
            Some(&home_dir),
            &|k| env_map.get(k).map(|v| (*v).to_string()),
            &|kind| resolve_exec_in_dirs(kind, &search_dirs),
        );
        for kind in [
            ProviderKind::ClaudeCode,
            ProviderKind::Codex,
            ProviderKind::Antigravity,
            ProviderKind::GeminiCli,
        ] {
            let entry = after
                .iter()
                .find(|r| r.kind == kind)
                .expect("provider present");
            assert_eq!(
                entry.auth_status,
                ProviderAuthStatus::Authenticated,
                "expected {:?} authenticated after credential files",
                kind
            );
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn env_vars_mark_installed_providers_authenticated() {
        let tmp = make_temp_dir("env");
        let bin_dir = tmp.join("bin");
        let home_dir = tmp.join("home");
        std::fs::create_dir_all(&bin_dir).expect("mkdir bin");
        std::fs::create_dir_all(&home_dir).expect("mkdir home");

        make_exec(&bin_dir.join(ProviderKind::ClaudeCode.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::CursorAgent.default_binary()));
        make_exec(&bin_dir.join(ProviderKind::Copilot.default_binary()));

        let mut env_map: HashMap<&str, &str> = HashMap::new();
        env_map.insert("ANTHROPIC_API_KEY", "sk-ant-placeholder");
        env_map.insert("CURSOR_API_KEY", "cur-placeholder");
        env_map.insert("GH_TOKEN", "ghp-placeholder");

        let search_dirs = vec![bin_dir];
        let results = probe_provider_readiness_with(
            Some(&home_dir),
            &|k| env_map.get(k).map(|v| (*v).to_string()),
            &|kind| resolve_exec_in_dirs(kind, &search_dirs),
        );

        for kind in [
            ProviderKind::ClaudeCode,
            ProviderKind::CursorAgent,
            ProviderKind::Copilot,
        ] {
            let entry = results
                .iter()
                .find(|r| r.kind == kind)
                .expect("provider present");
            assert!(entry.installed);
            assert_eq!(entry.auth_status, ProviderAuthStatus::Authenticated);
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn claude_auth_probe_checks_local_files_and_env_only() {
        let tmp = make_temp_dir("claude_local_only");
        let home_dir = tmp.join("home");
        let cfg_dir = home_dir.join(".claude");
        std::fs::create_dir_all(&cfg_dir).expect("mkdir .claude");

        let empty_env = |_k: &str| -> Option<String> { None };

        // No env vars and no local Claude auth files -> must stay Unauthenticated without
        // querying macOS Keychain.
        assert_eq!(
            probe_claude_auth(Some(&home_dir), &empty_env),
            ProviderAuthStatus::Unauthenticated
        );

        // `.credentials.json` with valid OAuth token -> Authenticated
        std::fs::write(
            cfg_dir.join(".credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"tok-local"}}"#,
        )
        .expect("write .credentials.json");
        assert_eq!(
            probe_claude_auth(Some(&home_dir), &empty_env),
            ProviderAuthStatus::Authenticated
        );
        std::fs::remove_file(cfg_dir.join(".credentials.json")).expect("rm .credentials.json");

        // `settings.json` with `apiKeyHelper` -> Authenticated
        std::fs::write(
            cfg_dir.join("settings.json"),
            r#"{"apiKeyHelper":"/usr/local/bin/claude-key"}"#,
        )
        .expect("write settings.json");
        assert_eq!(
            probe_claude_auth(Some(&home_dir), &empty_env),
            ProviderAuthStatus::Authenticated
        );
        std::fs::remove_file(cfg_dir.join("settings.json")).expect("rm settings.json");

        // `~/.claude.json` with `oauthAccount` -> Authenticated
        std::fs::write(
            home_dir.join(".claude.json"),
            r#"{"oauthAccount":{"accountUuid":"acct-123"}}"#,
        )
        .expect("write .claude.json");
        assert_eq!(
            probe_claude_auth(Some(&home_dir), &empty_env),
            ProviderAuthStatus::Authenticated
        );
        std::fs::remove_file(home_dir.join(".claude.json")).expect("rm .claude.json");

        // Back to Unauthenticated once local files are removed
        assert_eq!(
            probe_claude_auth(Some(&home_dir), &empty_env),
            ProviderAuthStatus::Unauthenticated
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn pi_probe_respects_pi_coding_agent_dir_and_detects_wrapper_override() {
        let tmp = make_temp_dir("pi_dir_and_wrapper");
        let home_dir = tmp.join("home");
        let slot_dir = tmp.join("pi-slot-2");
        std::fs::create_dir_all(&home_dir).expect("mkdir home");
        std::fs::create_dir_all(&slot_dir).expect("mkdir slot");

        let empty_env = |_k: &str| -> Option<String> { None };
        assert_eq!(
            probe_provider_auth_status(ProviderKind::Pi, None, Some(&home_dir), &empty_env),
            ProviderAuthStatus::Unauthenticated
        );

        std::fs::write(
            slot_dir.join("auth.json"),
            r#"{"openai":{"apiKey":"sk-test"}}"#,
        )
        .expect("write slot auth");
        let slot_env = |k: &str| -> Option<String> {
            (k == "PI_CODING_AGENT_DIR").then(|| slot_dir.to_string_lossy().to_string())
        };
        assert_eq!(
            probe_provider_auth_status(ProviderKind::Pi, None, Some(&home_dir), &slot_env),
            ProviderAuthStatus::Authenticated
        );

        let wrapper_path = tmp.join("pi-wrapper.sh");
        std::fs::write(
            &wrapper_path,
            "#!/bin/sh\nexport PI_CODING_AGENT_DIR=/pinned/pi/agent\nexec node cli.js \"$@\"\n",
        )
        .expect("write wrapper");
        assert_eq!(
            detect_pi_wrapper_override(&wrapper_path).as_deref(),
            Some("/pinned/pi/agent")
        );

        let clean_wrapper = tmp.join("pi-passthrough.sh");
        std::fs::write(
            &clean_wrapper,
            "#!/bin/sh\nexport PI_CODING_AGENT_DIR=\"${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}\"\nexec node cli.js \"$@\"\n",
        )
        .expect("write passthrough");
        assert_eq!(detect_pi_wrapper_override(&clean_wrapper), None);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn detect_pi_wrapper_override_handles_windows_cmd_bat_and_ps1_wrappers() {
        let tmp = make_temp_dir("pi_win_wrappers");

        let cmd_unquoted = tmp.join("pi-unquoted.cmd");
        std::fs::write(
            &cmd_unquoted,
            "@echo off\r\nset PI_CODING_AGENT_DIR=C:\\custom\\pi-agent\r\nnode cli.js %*\r\n",
        )
        .expect("write cmd");
        assert_eq!(
            detect_pi_wrapper_override(&cmd_unquoted).as_deref(),
            Some(r"C:\custom\pi-agent")
        );

        let bat_quoted = tmp.join("pi-quoted.bat");
        std::fs::write(
            &bat_quoted,
            "\u{feff}@ECHO OFF\r\nREM Custom wrapper\r\n@SET \"PI_CODING_AGENT_DIR=C:\\Users\\Alice Smith\\pi\"\r\nnode cli.js %*\r\n",
        )
        .expect("write bat");
        assert_eq!(
            detect_pi_wrapper_override(&bat_quoted).as_deref(),
            Some(r"C:\Users\Alice Smith\pi")
        );

        // Conditional fallback and self-referencing passthrough must NOT trigger false positives
        let cmd_conditional = tmp.join("pi-conditional.cmd");
        std::fs::write(
            &cmd_conditional,
            "@echo off\r\nif not defined PI_CODING_AGENT_DIR set PI_CODING_AGENT_DIR=C:\\default\\pi\r\nnode cli.js %*\r\n",
        )
        .expect("write conditional cmd");
        assert_eq!(detect_pi_wrapper_override(&cmd_conditional), None);

        let cmd_passthrough = tmp.join("pi-pass.cmd");
        std::fs::write(
            &cmd_passthrough,
            "@echo off\r\nset PI_CODING_AGENT_DIR=%PI_CODING_AGENT_DIR%\r\nnode cli.js %*\r\n",
        )
        .expect("write pass cmd");
        assert_eq!(detect_pi_wrapper_override(&cmd_passthrough), None);

        // PowerShell `.ps1` wrappers
        let ps1_pinned = tmp.join("pi-pinned.ps1");
        std::fs::write(
            &ps1_pinned,
            "# Pin Pi dir\r\n$env:PI_CODING_AGENT_DIR = \"C:\\Users\\Alice Smith\\pi-ps1\"\r\n& node cli.js @args\r\n",
        )
        .expect("write ps1");
        assert_eq!(
            detect_pi_wrapper_override(&ps1_pinned).as_deref(),
            Some(r"C:\Users\Alice Smith\pi-ps1")
        );

        let ps1_single_quoted = tmp.join("pi-single.ps1");
        std::fs::write(
            &ps1_single_quoted,
            "$env:pi_coding_agent_dir='D:\\pi_dir'\r\n",
        )
        .expect("write ps1 single");
        assert_eq!(
            detect_pi_wrapper_override(&ps1_single_quoted).as_deref(),
            Some(r"D:\pi_dir")
        );

        let ps1_conditional = tmp.join("pi-cond.ps1");
        std::fs::write(
            &ps1_conditional,
            "if (-not $env:PI_CODING_AGENT_DIR) { $env:PI_CODING_AGENT_DIR = 'C:\\default' }\r\n",
        )
        .expect("write ps1 cond");
        assert_eq!(detect_pi_wrapper_override(&ps1_conditional), None);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn provider_hints_for_os_never_recommends_brew_or_curl_bash_on_windows() {
        for &kind in ProviderKind::native_all() {
            let (win_install, win_login) = provider_hints_for_os(kind, HintTargetOs::Windows);
            assert!(
                !win_install.is_empty(),
                "Windows install hint missing for {kind:?}"
            );
            assert!(
                !win_login.is_empty(),
                "Windows login hint missing for {kind:?}"
            );
            let lower = win_install.to_ascii_lowercase();
            assert!(
                !lower.contains("brew install"),
                "Windows install hint for {kind:?} must never recommend brew: {win_install}"
            );
            assert!(
                !lower.contains("curl ") && !lower.contains("| bash") && !lower.contains("| sh"),
                "Windows install hint for {kind:?} must never recommend curl | bash: {win_install}"
            );

            let (mac_install, mac_login) = provider_hints_for_os(kind, HintTargetOs::MacOs);
            assert!(
                !mac_install.is_empty(),
                "macOS install hint missing for {kind:?}"
            );
            assert!(
                !mac_login.is_empty(),
                "macOS login hint missing for {kind:?}"
            );
            let (linux_install, linux_login) = provider_hints_for_os(kind, HintTargetOs::Linux);
            assert!(
                !linux_install.is_empty(),
                "Linux install hint missing for {kind:?}"
            );
            assert!(
                !linux_login.is_empty(),
                "Linux login hint missing for {kind:?}"
            );
            assert!(
                !linux_install.to_ascii_lowercase().contains("brew install"),
                "Linux install hint for {kind:?} must never recommend brew: {linux_install}"
            );
        }

        // Spot-check specific Windows vs macOS vs Linux differences and accurate login commands
        assert_eq!(
            provider_hints_for_os(ProviderKind::Antigravity, HintTargetOs::Windows),
            (
                "irm https://antigravity.google/cli/install.ps1 | iex",
                "agy login"
            )
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::Antigravity, HintTargetOs::MacOs),
            ("brew install antigravity-cli", "agy login")
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::Antigravity, HintTargetOs::Linux),
            (
                "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                "agy login"
            )
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::OpenCode, HintTargetOs::Windows).0,
            "npm install -g opencode-ai"
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::OpenCode, HintTargetOs::MacOs).0,
            "brew install opencode"
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::OpenCode, HintTargetOs::Linux).0,
            "curl -fsSL https://opencode.ai/install | bash"
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::CursorAgent, HintTargetOs::Windows).0,
            "irm 'https://cursor.com/install?win32=true' | iex"
        );
        assert_eq!(
            provider_hints_for_os(ProviderKind::CursorAgent, HintTargetOs::MacOs).0,
            "curl https://cursor.com/install -fsS | bash"
        );
    }
}

#[test]
fn unicode_wrapper_prefixes() {
    for c in ["中", "あ", "🔑"] {
        for i in 0..=25 {
            let line = format!("{}{c} abc", "x".repeat(i));
            assert_eq!(parse_windows_batch_pi_override(&line), None);
            assert_eq!(parse_powershell_pi_override(&line), None);
        }
    }
}

#[test]
fn default_models_require_one_unambiguous_nonisolated_key() {
    for kind in [
        ProviderKind::Pi,
        ProviderKind::OpenCode,
        ProviderKind::Goose,
        ProviderKind::Cline,
    ] {
        for model in [
            None,
            Some(""),
            Some("default"),
            Some("DEFAULT"),
            Some(" AuTo "),
        ] {
            for (isolated, multiple) in [(false, false), (false, true), (true, false)] {
                let mut env = std::collections::HashMap::new();
                authorize_session_env(kind, model, isolated, &mut env, |key| {
                    (key == "OPENAI_API_KEY" || (multiple && key == "ANTHROPIC_API_KEY"))
                        .then(|| "test".into())
                });
                if isolated || multiple {
                    assert!(env.is_empty());
                } else {
                    assert_eq!(env.get("OPENAI_API_KEY").map(String::as_str), Some("test"));
                }
            }
        }
    }
}

#[test]
fn isolated_account_slots_satisfy_local_provider_readiness() {
    let home = std::env::temp_dir().join(format!("orbit_readiness_iso_{}", uuid::Uuid::new_v4()));
    let orbit_home = home.join(".orbit");

    // Antigravity isolated slot with unified file token storage only (host ~/.gemini absent).
    let agy_slot = orbit_home.join("account_slots/antigravity/slot_2/.gemini/antigravity-cli");
    std::fs::create_dir_all(&agy_slot).expect("mkdir agy slot");
    std::fs::write(
        agy_slot.join("antigravity-oauth-token-unified"),
        "encrypted-token",
    )
    .expect("write agy token");

    // Codex isolated slot with auth.json only (host ~/.codex absent).
    let codex_slot = orbit_home.join("account_slots/codex/slot_1");
    std::fs::create_dir_all(&codex_slot).expect("mkdir codex slot");
    std::fs::write(
        codex_slot.join("auth.json"),
        r#"{"tokens":{"access_token":"tok_123"}}"#,
    )
    .expect("write codex auth");

    // Claude Code isolated slot with .credentials.json only (host ~/.claude absent).
    let claude_slot = orbit_home.join("account_slots/claude_code/slot_1");
    std::fs::create_dir_all(&claude_slot).expect("mkdir claude slot");
    std::fs::write(
        claude_slot.join(".credentials.json"),
        r#"{"claudeAiOauth":{"accessToken":"cl_tok"}}"#,
    )
    .expect("write claude creds");

    let env_lookup = |_k: &str| None;
    let exec_lookup = |k: ProviderKind| {
        matches!(
            k,
            ProviderKind::Antigravity | ProviderKind::Codex | ProviderKind::ClaudeCode
        )
        .then(|| PathBuf::from("/usr/bin/mock"))
    };
    let infos = probe_provider_readiness_with(Some(&home), &env_lookup, &exec_lookup);
    for kind in [
        ProviderKind::Antigravity,
        ProviderKind::Codex,
        ProviderKind::ClaudeCode,
    ] {
        let info = infos
            .iter()
            .find(|i| i.kind == kind)
            .expect("provider present");
        assert_eq!(
            info.auth_status,
            ProviderAuthStatus::Authenticated,
            "{kind:?} should be Authenticated via isolated account slot"
        );
    }

    // Revoked slot in accounts.json must NOT report Authenticated even when stale token file exists.
    std::fs::write(
        orbit_home.join("accounts.json"),
        r#"{"slots":[{"slot_id":"slot_2","provider":"antigravity","label":"Revoked","isolation_kind":"env_dir","auth_state":"auth_required","created_at":"2026-12-18T00:00:00Z"}]}"#,
    )
    .expect("write accounts.json");
    let after_revoke = probe_provider_readiness_with(Some(&home), &env_lookup, &exec_lookup);
    let agy_revoked = after_revoke
        .iter()
        .find(|i| i.kind == ProviderKind::Antigravity)
        .expect("agy present");
    assert_eq!(
        agy_revoked.auth_status,
        ProviderAuthStatus::Unauthenticated,
        "auth_required slot in accounts.json must not satisfy readiness"
    );

    // Ready ApiKey slot in accounts.json with gemini_api_key file DOES satisfy readiness.
    let agy_api_slot = orbit_home.join("account_slots/antigravity/slot_3");
    std::fs::create_dir_all(&agy_api_slot).expect("mkdir api slot");
    std::fs::write(agy_api_slot.join("gemini_api_key"), "AIzaSyMockKey").expect("write api key");
    std::fs::write(
        orbit_home.join("accounts.json"),
        r#"{"slots":[{"slot_id":"slot_3","provider":"antigravity","label":"API","isolation_kind":"api_key","auth_state":"ready","created_at":"2026-12-18T00:00:00Z"}]}"#,
    )
    .expect("write api accounts.json");
    let after_api = probe_provider_readiness_with(Some(&home), &env_lookup, &exec_lookup);
    let agy_api = after_api
        .iter()
        .find(|i| i.kind == ProviderKind::Antigravity)
        .expect("agy api present");
    assert_eq!(agy_api.auth_status, ProviderAuthStatus::Authenticated);

    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn dsh_readiness_detects_wrapper_env_and_local_config() {
    let tmp = std::env::temp_dir().join(format!("orbit_dsh_readiness_{}", uuid::Uuid::new_v4()));
    let home = tmp.join("home");
    let custom_dsh_home = tmp.join("custom-dsh-home");
    std::fs::create_dir_all(&home).expect("mkdir home");
    std::fs::create_dir_all(custom_dsh_home.join("profiles/acp")).expect("mkdir custom acp");
    std::fs::write(
        custom_dsh_home.join("profiles/acp/cordis.patch.yml"),
        "- name: local-v4\n",
    )
    .expect("write cordis.patch.yml");

    // 1. Shell wrapper setting DSH_HOME + DSH_LOCAL_API_KEY -> Authenticated.
    let wrapper = tmp.join("dsh");
    std::fs::write(
        &wrapper,
        format!(
            "#!/bin/sh\nexport DSH_HOME={}\nexport DSH_LOCAL_API_KEY=\"${{DSH_LOCAL_API_KEY:-local}}\"\nexec node bin.js \"$@\"\n",
            custom_dsh_home.display()
        ),
    )
    .expect("write wrapper");
    let env_none = |_k: &str| None;
    let exec_wrapper = |k: ProviderKind| (k == ProviderKind::Dsh).then(|| wrapper.clone());
    let infos = probe_provider_readiness_with(Some(&home), &env_none, &exec_wrapper);
    let dsh = infos
        .iter()
        .find(|i| i.kind == ProviderKind::Dsh)
        .expect("dsh present");
    assert_eq!(dsh.auth_status, ProviderAuthStatus::Authenticated);

    // 2. Non-wrapper binary without env or ~/.dsh config -> Unknown.
    let plain_bin = tmp.join("dsh-plain");
    std::fs::write(&plain_bin, b"\x7fELF").expect("write plain");
    let exec_plain = |k: ProviderKind| (k == ProviderKind::Dsh).then(|| plain_bin.clone());
    let infos_plain = probe_provider_readiness_with(Some(&home), &env_none, &exec_plain);
    let dsh_plain = infos_plain
        .iter()
        .find(|i| i.kind == ProviderKind::Dsh)
        .expect("dsh plain present");
    assert_eq!(dsh_plain.auth_status, ProviderAuthStatus::Unknown);

    // 3. DEEPSEEK_API_KEY in env -> Authenticated.
    let env_key = |k: &str| (k == "DEEPSEEK_API_KEY").then(|| "sk-test".to_string());
    let infos_env = probe_provider_readiness_with(Some(&home), &env_key, &exec_plain);
    let dsh_env = infos_env
        .iter()
        .find(|i| i.kind == ProviderKind::Dsh)
        .expect("dsh env present");
    assert_eq!(dsh_env.auth_status, ProviderAuthStatus::Authenticated);

    // 4. Default ~/.dsh/profiles/acp/cordis.patch.yml -> Authenticated.
    std::fs::create_dir_all(home.join(".dsh/profiles/acp")).expect("mkdir ~/.dsh");
    std::fs::write(
        home.join(".dsh/profiles/acp/cordis.patch.yml"),
        "- name: local\n",
    )
    .expect("write home cordis.patch.yml");
    let infos_home = probe_provider_readiness_with(Some(&home), &env_none, &exec_plain);
    let dsh_home = infos_home
        .iter()
        .find(|i| i.kind == ProviderKind::Dsh)
        .expect("dsh home present");
    assert_eq!(dsh_home.auth_status, ProviderAuthStatus::Authenticated);

    let cfg_paths = resolve_dsh_config_fingerprint_paths(Some(&wrapper));
    assert!(
        cfg_paths
            .iter()
            .any(|p| p == &custom_dsh_home.join("profiles/acp/cordis.patch.yml")),
        "expected wrapper-resolved cordis.patch.yml in fingerprint paths: {cfg_paths:?}"
    );

    let _ = std::fs::remove_dir_all(&tmp);
}
