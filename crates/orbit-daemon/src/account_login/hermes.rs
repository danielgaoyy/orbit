//! Hermes owns its credential pools. A Hermes login target identifies one pool,
//! never a path, an Orbit failover slot, or a client-supplied executable.
use chrono::{DateTime, Duration, Utc};
use orbit_protocol::{
    AccountIsolationKind, AccountSlotAuthState, ProviderAccountSlot, ProviderKind,
};
use std::path::{Path, PathBuf};

const HERMES_AUTH_CMD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(12);

fn resolve_standard_hermes_program(home: &Path) -> anyhow::Result<PathBuf> {
    let spec = orbit_providers::get_acp_agent_spec(home, "hermes")
        .filter(|spec| spec.command == "hermes" && spec.args == ["acp"] && spec.env.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Sign-in requires the standard Hermes ACP installation"))?;
    orbit_providers::resolve_acp_agent_command(&spec.command)
        .ok_or_else(|| anyhow::anyhow!("Hermes is not installed on this host"))
}

pub(super) fn command(
    home: &Path,
    slot: &str,
    isolation: AccountIsolationKind,
) -> anyhow::Result<super::LoginCommand> {
    let args = login_args(slot, isolation)?;
    let program = resolve_standard_hermes_program(home)?;
    Ok((
        program,
        args,
        vec![("PYTHONUNBUFFERED".into(), "1".into())],
        isolation == AccountIsolationKind::ApiKey,
    ))
}

fn is_safe_hermes_token(token: &str, allow_colon: bool) -> bool {
    let bytes = token.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes.iter().all(|b| {
        b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.') || (allow_colon && *b == b':')
    })
}

/// Parses `"hermes:<provider>:<cred_id>"` or `"hermes:<provider>"` strictly so callers
/// cannot pass flags, whitespace, or path traversal segments to `hermes auth`.
fn parse_hermes_slot_target(slot_id: &str) -> anyhow::Result<(String, Option<String>)> {
    let rest = slot_id
        .strip_prefix("hermes:")
        .ok_or_else(|| anyhow::anyhow!("Invalid Hermes credential slot `{slot_id}`"))?;
    if rest.is_empty() {
        anyhow::bail!("Hermes credential target is empty");
    }
    // Named custom pools use `custom:<slug>` so split from the right if a credential id is attached,
    // except a bare `custom:<slug>` (2 segments starting with `custom:`) represents the whole pool.
    let (provider, cred_id) = if let Some(after_custom) = rest.strip_prefix("custom:") {
        match after_custom.split_once(':') {
            Some((slug, id)) if !slug.is_empty() && !id.is_empty() => {
                (format!("custom:{slug}"), Some(id.to_string()))
            }
            _ => (rest.to_string(), None),
        }
    } else if let Some((prov, id)) = rest.split_once(':') {
        (prov.to_string(), Some(id.to_string()))
    } else {
        (rest.to_string(), None)
    };
    if !is_safe_hermes_token(&provider, true) {
        anyhow::bail!("Invalid Hermes provider `{provider}`");
    }
    if let Some(ref cid) = cred_id
        && !is_safe_hermes_token(cid, false)
    {
        anyhow::bail!("Invalid Hermes credential id `{cid}`");
    }
    Ok((provider, cred_id))
}

async fn run_hermes_auth_command(
    home: &Path,
    args: &[&str],
) -> anyhow::Result<std::process::Output> {
    let program = resolve_standard_hermes_program(home)?;
    let mut cmd = crate::platform::headless_tokio_command(&program);
    cmd.args(args)
        .env("NO_COLOR", "1")
        .env("PYTHONUNBUFFERED", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let output = tokio::time::timeout(HERMES_AUTH_CMD_TIMEOUT, cmd.output())
        .await
        .map_err(|_| anyhow::anyhow!("Hermes auth command timed out"))?
        .map_err(|e| anyhow::anyhow!("Failed to run Hermes auth command: {e}"))?;
    Ok(output)
}

/// Parses `hermes auth list` output into Orbit `ProviderAccountSlot` entries (`provider = Acp`,
/// `slot_id = "hermes:<provider>:<cred_id>"`) without ever touching raw secrets or token files.
pub(crate) fn parse_hermes_auth_list(stdout: &str) -> Vec<ProviderAccountSlot> {
    let mut out = Vec::new();
    let mut current_provider: Option<String> = None;

    for raw_line in stdout.lines() {
        let trimmed_end = raw_line.trim_end();
        if trimmed_end.is_empty() {
            continue;
        }
        // Header lines start at column 0, e.g. `openai-codex (2 credentials):`
        if !raw_line.starts_with(char::is_whitespace) {
            current_provider = parse_provider_header(trimmed_end);
            continue;
        }
        let Some(ref provider) = current_provider else {
            continue;
        };
        let trimmed = trimmed_end.trim();
        let Some(after_hash) = trimmed.strip_prefix('#') else {
            continue;
        };
        let digits_len = after_hash
            .bytes()
            .take_while(|b| b.is_ascii_digit())
            .count();
        if digits_len == 0 {
            continue;
        }
        let rest = after_hash[digits_len..].trim_start();
        let Some((before_id, after_id)) = rest.split_once(" id=") else {
            continue;
        };
        let before_id = before_id.trim_end();
        let (label_raw, auth_type_str) = match before_id.rsplit_once(char::is_whitespace) {
            Some((lbl, kind)) => (lbl.trim(), kind.trim()),
            None => ("", before_id.trim()),
        };
        let mut after_tokens = after_id.split_whitespace();
        let Some(cred_id) = after_tokens.next() else {
            continue;
        };
        if !is_safe_hermes_token(cred_id, false) {
            continue;
        }
        let rest_after_id = after_id[cred_id.len()..].trim();
        let priority = rest_after_id
            .split_whitespace()
            .find_map(|tok| tok.strip_prefix("priority=")?.parse::<u32>().ok())
            .unwrap_or(0);
        let is_active = rest_after_id.trim_end().ends_with('←');
        let lower_tail = rest_after_id.to_ascii_lowercase();
        let auth_state = if lower_tail.contains("signed out")
            || lower_tail.contains("re-auth may be required")
            || lower_tail.contains("left rotation")
        {
            AccountSlotAuthState::AuthRequired
        } else if lower_tail.contains("exhausted")
            || lower_tail.contains("rate limited")
            || lower_tail.contains("quota")
        {
            AccountSlotAuthState::Exhausted
        } else if lower_tail.contains("cooling down") {
            AccountSlotAuthState::Cooldown
        } else {
            AccountSlotAuthState::Ready
        };
        let isolation_kind = if auth_type_str.eq_ignore_ascii_case("oauth") {
            AccountIsolationKind::EnvDir
        } else {
            AccountIsolationKind::ApiKey
        };
        let label = if label_raw.is_empty() {
            cred_id.to_string()
        } else {
            label_raw.to_string()
        };
        let slot_id = format!("hermes:{provider}:{cred_id}");
        // Deterministic priority-encoded timestamp avoids spurious snapshot churn while letting UI
        // preserve Hermes's exact priority order within each provider pool.
        let created_at = DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(i64::from(priority));
        out.push(ProviderAccountSlot {
            slot_id: slot_id.clone(),
            provider: ProviderKind::Acp,
            label,
            isolation_kind,
            account_email: None,
            is_system_default: false,
            principal_hash: Some(slot_id),
            is_default: is_active,
            auth_state,
            cooldown_until: None,
            created_at,
            last_used_at: None,
        });
    }

    out
}

fn parse_provider_header(line: &str) -> Option<String> {
    let without_colon = line.strip_suffix(':')?;
    let (prov_part, paren_part) = without_colon.split_once(" (")?;
    if !paren_part.ends_with("credential)") && !paren_part.ends_with("credentials)") {
        return None;
    }
    let provider = prov_part.trim();
    is_safe_hermes_token(provider, true).then(|| provider.to_string())
}

/// Inspect the host's Hermes credential pools via `hermes auth list`. Returns empty when Hermes
/// is not installed or uses a non-standard ACP override.
pub(crate) async fn list_credentials(home: &Path) -> Vec<ProviderAccountSlot> {
    let Ok(output) = run_hermes_auth_command(home, &["auth", "list"]).await else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_hermes_auth_list(&stdout)
}

/// Promote a pooled Hermes credential (`hermes:<provider>:<cred_id>`) to priority `0` (active).
pub(crate) async fn set_active_credential(home: &Path, slot_id: &str) -> anyhow::Result<()> {
    let (provider, cred_id) = parse_hermes_slot_target(slot_id)?;
    let Some(cred_id) = cred_id else {
        anyhow::bail!("Hermes credential id is required to switch active login");
    };
    let output =
        run_hermes_auth_command(home, &["auth", "priority", &provider, &cred_id, "0"]).await?;
    if !output.status.success() {
        anyhow::bail!(
            "Failed to switch active Hermes credential for `{provider}` (exit {})",
            output.status
        );
    }
    Ok(())
}

/// Remove one pooled Hermes credential (`hermes:<provider>:<cred_id>`) or log out a whole pool
/// (`hermes:<provider>`).
pub(crate) async fn remove_credential(home: &Path, slot_id: &str) -> anyhow::Result<()> {
    let (provider, cred_id) = parse_hermes_slot_target(slot_id)?;
    let output = match cred_id.as_deref() {
        Some(cid) => run_hermes_auth_command(home, &["auth", "remove", &provider, cid]).await?,
        None => run_hermes_auth_command(home, &["auth", "logout", &provider]).await?,
    };
    if !output.status.success() {
        anyhow::bail!(
            "Failed to remove Hermes credential for `{provider}` (exit {})",
            output.status
        );
    }
    Ok(())
}

fn login_args(slot: &str, isolation: AccountIsolationKind) -> anyhow::Result<Vec<String>> {
    let pool = slot.strip_prefix("hermes:").unwrap_or_default();
    let kind = match (pool, isolation) {
        ("openai-codex" | "nous", AccountIsolationKind::EnvDir) => "oauth",
        ("openrouter" | "openai-api" | "anthropic" | "deepseek", AccountIsolationKind::ApiKey) => {
            "api-key"
        }
        _ => anyhow::bail!("Unsupported Hermes login method"),
    };
    Ok(["auth", "add", pool, "--type", kind, "--no-browser"]
        .map(String::from)
        .into())
}

/// Parse only the known device instructions. Never forward arbitrary subprocess
/// output (including credential labels or URLs printed in errors) to a client.
pub(super) fn browser_step(slot: &str, line: &str) -> (Option<String>, Option<String>) {
    let line = line
        .trim()
        .trim_start_matches("\x1b[94m")
        .trim_end_matches("\x1b[0m");
    match slot {
        "hermes:openai-codex" => (
            (line == "https://auth.openai.com/codex/device"
                || (line.starts_with("https://auth.openai.com/oauth/authorize?")
                    && !line.contains(char::is_whitespace)))
            .then(|| line.to_string()),
            super::parse_device_code_from_line(line),
        ),
        "hermes:nous" => (
            line.strip_prefix("1. Open: ")
                .filter(|url| {
                    url.starts_with("https://portal.nousresearch.com/")
                        && !url.contains(char::is_whitespace)
                })
                .map(str::to_owned),
            line.strip_prefix("2. If prompted, enter code: ")
                .filter(|code| {
                    (4..=20).contains(&code.len())
                        && code.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
                })
                .map(str::to_owned),
        ),
        _ => (None, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use AccountIsolationKind::{ApiKey, EnvDir};

    #[test]
    fn only_known_pool_and_method_pairs_can_launch() {
        assert_eq!(
            login_args("hermes:openai-codex", EnvDir).expect("oauth"),
            [
                "auth",
                "add",
                "openai-codex",
                "--type",
                "oauth",
                "--no-browser"
            ]
        );
        assert_eq!(
            login_args("hermes:openrouter", ApiKey).expect("key"),
            [
                "auth",
                "add",
                "openrouter",
                "--type",
                "api-key",
                "--no-browser"
            ]
        );
        for slot in [
            "default",
            "hermes:--help",
            "hermes:openrouter",
            "hermes:nous --browser",
        ] {
            assert!(login_args(slot, EnvDir).is_err());
        }
        assert!(login_args("hermes:openai-codex", ApiKey).is_err());
        assert!(login_args("hermes:openai", ApiKey).is_err());
        assert_eq!(
            login_args("hermes:openai-api", ApiKey).expect("OpenAI")[2],
            "openai-api"
        );
    }

    #[test]
    fn device_instructions_are_scoped_and_redacted() {
        assert_eq!(
            browser_step("hermes:openai-codex", "  \x1b[94mV74I-OQZMY\x1b[0m")
                .1
                .as_deref(),
            Some("V74I-OQZMY")
        );
        assert_eq!(
            browser_step("hermes:nous", "  2. If prompted, enter code: PC123456")
                .1
                .as_deref(),
            Some("PC123456")
        );
        assert!(
            browser_step(
                "hermes:nous",
                "1. Open: https://portal.nousresearch.com/device"
            )
            .0
            .is_some()
        );
        assert_eq!(
            browser_step(
                "hermes:nous",
                "1. Open: https://portal.nousresearch.com.evil.org/"
            ),
            (None, None)
        );
        assert_eq!(
            browser_step("hermes:openrouter", "error: https://example.org/secret"),
            (None, None)
        );
    }

    #[test]
    fn parse_hermes_auth_list_parses_pools_active_marker_and_states() {
        let sample = r#"openai-codex (2 credentials):
  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←
  #2  My Work Account      oauth   id=43bd2b priority=1 device_code (exhausted)
openrouter (1 credential):
  #1  primary-key          api_key id=99aa11 priority=0 env ←
anthropic (2 credentials):
  #1  expired-key          api_key id=dead01 priority=0 (signed out; re-auth may be required)
  #2  backup-key           api_key id=beef02 priority=1 (cooling down)
nous: Free tier · nous-hermes-3
"#;
        let slots = parse_hermes_auth_list(sample);
        assert_eq!(slots.len(), 5);

        assert_eq!(slots[0].slot_id, "hermes:openai-codex:01c227");
        assert_eq!(slots[0].provider, ProviderKind::Acp);
        assert_eq!(slots[0].label, "hermes-wechat");
        assert_eq!(slots[0].isolation_kind, EnvDir);
        assert!(slots[0].is_default);
        assert_eq!(slots[0].auth_state, AccountSlotAuthState::Ready);
        assert_eq!(slots[0].created_at, DateTime::<Utc>::UNIX_EPOCH);

        assert_eq!(slots[1].slot_id, "hermes:openai-codex:43bd2b");
        assert_eq!(slots[1].label, "My Work Account");
        assert!(!slots[1].is_default);
        assert_eq!(slots[1].auth_state, AccountSlotAuthState::Exhausted);
        assert_eq!(
            slots[1].created_at,
            DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(1)
        );

        assert_eq!(slots[2].slot_id, "hermes:openrouter:99aa11");
        assert_eq!(slots[2].isolation_kind, ApiKey);
        assert!(slots[2].is_default);
        assert_eq!(slots[2].auth_state, AccountSlotAuthState::Ready);

        assert_eq!(slots[3].slot_id, "hermes:anthropic:dead01");
        assert_eq!(slots[3].auth_state, AccountSlotAuthState::AuthRequired);

        assert_eq!(slots[4].slot_id, "hermes:anthropic:beef02");
        assert_eq!(slots[4].auth_state, AccountSlotAuthState::Cooldown);
    }

    #[test]
    fn parse_hermes_slot_target_validates_pools_and_rejects_unsafe_tokens() {
        assert_eq!(
            parse_hermes_slot_target("hermes:openai-codex:01c227").expect("cred"),
            ("openai-codex".to_string(), Some("01c227".to_string()))
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:openai-codex").expect("pool"),
            ("openai-codex".to_string(), None)
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:custom:lumina:abc123").expect("custom cred"),
            ("custom:lumina".to_string(), Some("abc123".to_string()))
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:custom:lumina").expect("custom pool"),
            ("custom:lumina".to_string(), None)
        );

        for invalid in [
            "default",
            "hermes:",
            "hermes:--help",
            "hermes:openai-codex:--force",
            "hermes:openai-codex:bad id",
            "hermes:../evil:123",
            "hermes:openai-codex:a:b",
        ] {
            assert!(
                parse_hermes_slot_target(invalid).is_err(),
                "must reject `{invalid}`"
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn hermes_credential_pool_list_switch_and_remove() {
        use crate::account_slots::AccountSlotsManager;
        use std::os::unix::fs::PermissionsExt;

        let Some(root) = std::env::var_os("ORBIT_TEST_HERMES_POOL_ROOT") else {
            let root = tempfile::tempdir().expect("isolated home");
            let bin = root.path().join("hermes");
            std::fs::write(
                &bin,
                r#"#!/bin/sh
set -eu
state="$HOME/state"
if [ ! -f "$state" ]; then
    echo "active=01c227,has_43bd2b=1,has_pool=1" > "$state"
fi
case "$*" in
    "auth list")
        read -r cur < "$state"
        case "$cur" in
            *has_pool=0*) exit 0 ;;
        esac
        case "$cur" in
            *has_43bd2b=1*)
                echo "openai-codex (2 credentials):"
                case "$cur" in
                    *active=43bd2b*)
                        echo "  #1  device_code          oauth   id=43bd2b priority=0 device_code ←"
                        echo "  #2  hermes-wechat        oauth   id=01c227 priority=1 device_code"
                        ;;
                    *)
                        echo "  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←"
                        echo "  #2  device_code          oauth   id=43bd2b priority=1 device_code"
                        ;;
                esac
                ;;
            *)
                echo "openai-codex (1 credential):"
                echo "  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←"
                ;;
        esac
        ;;
    "auth priority openai-codex 43bd2b 0")
        echo "active=43bd2b,has_43bd2b=1,has_pool=1" > "$state"
        ;;
    "auth remove openai-codex 43bd2b")
        echo "active=01c227,has_43bd2b=0,has_pool=1" > "$state"
        ;;
    "auth logout openai-codex")
        echo "active=none,has_43bd2b=0,has_pool=0" > "$state"
        ;;
    *) exit 2 ;;
esac
"#,
            )
            .expect("write fake hermes");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).expect("chmod");
            let status = std::process::Command::new(std::env::current_exe().expect("test exe"))
                .args([
                    "--exact",
                    "account_login::hermes::tests::hermes_credential_pool_list_switch_and_remove",
                ])
                .env("ORBIT_TEST_HERMES_POOL_ROOT", root.path())
                .env("HOME", root.path())
                .env("PATH", root.path())
                .status()
                .expect("run child");
            assert!(status.success());
            return;
        };

        let home = Path::new(&root);
        let mgr = AccountSlotsManager::open(home).expect("open slots");
        assert!(mgr.refresh_hermes_credentials().await);

        let initial: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert_eq!(initial.len(), 2);
        assert_eq!(initial[0].slot_id, "hermes:openai-codex:01c227");
        assert!(initial[0].is_default);
        assert_eq!(initial[1].slot_id, "hermes:openai-codex:43bd2b");
        assert!(!initial[1].is_default);

        // Switch active credential to 43bd2b
        mgr.set_default_slot(ProviderKind::Acp, "hermes:openai-codex:43bd2b")
            .await
            .expect("switch active");
        let after_switch: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        let switched = after_switch
            .iter()
            .find(|s| s.slot_id == "hermes:openai-codex:43bd2b")
            .expect("43bd2b");
        let previous = after_switch
            .iter()
            .find(|s| s.slot_id == "hermes:openai-codex:01c227")
            .expect("01c227");
        assert!(switched.is_default);
        assert_eq!(switched.created_at, DateTime::<Utc>::UNIX_EPOCH);
        assert!(!previous.is_default);
        assert_eq!(
            previous.created_at,
            DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(1)
        );

        // Remove single credential 43bd2b
        mgr.delete_slot(ProviderKind::Acp, "hermes:openai-codex:43bd2b")
            .await
            .expect("remove single");
        let after_remove: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert_eq!(after_remove.len(), 1);
        assert_eq!(after_remove[0].slot_id, "hermes:openai-codex:01c227");

        // Logout whole pool
        mgr.delete_slot(ProviderKind::Acp, "hermes:openai-codex")
            .await
            .expect("logout pool");
        let after_logout: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert!(after_logout.is_empty());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn hermes_login_and_cli_update() {
        use crate::account_login::{AccountLoginManager, AccountSlotsManager, DaemonBroadcast};
        use orbit_protocol::{AccountLoginSessionStatus, ProviderKind};
        use std::os::unix::fs::PermissionsExt;
        use tokio::sync::broadcast;

        // Exercise real PATH resolution without changing the parent test process environment.
        let Some(root) = std::env::var_os("ORBIT_TEST_HERMES_ROOT") else {
            let root = tempfile::tempdir().expect("isolated home");
            let bin = root.path().join("hermes");
            std::fs::write(&bin, r#"#!/bin/sh
set -eu
case "$*" in
    "--version")
        if test -f "$HOME/upgraded"; then echo 'Hermes Agent v1.1.0'; else echo 'Hermes Agent v1.0.0'; fi ;;
    "update --yes")
        echo yes >> "$HOME/upgraded" ;;
    "auth add openrouter --type api-key --no-browser")
        read -r key
        test "$key" = "test-only-key"
        echo "error: https://example.org/$key" ;;
    "acp")
        read -r init
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        read -r session
        echo '{"jsonrpc":"2.0","id":2,"result":{"models":{"availableModels":[{"modelId":"openrouter:test"}]}}}' ;;
    *) exit 2 ;;
esac
"#).expect("fixture");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).expect("chmod");
            let status = std::process::Command::new(std::env::current_exe().expect("test binary"))
                .args([
                    "--exact",
                    "account_login::hermes::tests::hermes_login_and_cli_update",
                ])
                .env("ORBIT_TEST_HERMES_ROOT", root.path())
                .env("HOME", root.path())
                .env("PATH", root.path())
                .status()
                .expect("child test");
            assert!(status.success());
            assert_eq!(
                std::fs::read_to_string(root.path().join("upgraded")).expect("one update"),
                "yes\n"
            );
            return;
        };
        let home = Path::new(&root);
        assert_eq!(
            orbit_providers::resolve_acp_agent_command("hermes"),
            Some(home.join("hermes"))
        );
        let list = orbit_providers::inspect_cli_harnesses(home, false).await;
        assert!(
            list.iter()
                .any(|h| h.harness_id == "acp:hermes" && h.can_update)
        );
        let report = orbit_providers::update_cli_harnesses(
            home,
            &["hermes".into(), "acp:hermes".into()],
            false,
        )
        .await;
        assert_eq!(report.upgraded_count, 1);
        assert_eq!(report.results[0].new_version.as_deref(), Some("1.1.0"));

        let manager = AccountLoginManager::new(home);
        let slots = AccountSlotsManager::open(home).expect("open test accounts");
        let (tx, mut rx) = broadcast::channel(8);
        let session = manager
            .start_login(
                slots,
                tx,
                ProviderKind::Acp,
                Some("hermes:openrouter".into()),
                None,
                Some(ApiKey),
                true,
            )
            .await
            .expect("start login");
        assert!(session.needs_code_input);
        assert!(
            manager
                .submit_code(&session.session_id, "bad\nkey")
                .await
                .is_err()
        );
        manager
            .submit_code(&session.session_id, "test-only-key")
            .await
            .expect("submit");
        let mut completed = false;
        loop {
            match tokio::time::timeout(std::time::Duration::from_secs(8), rx.recv())
                .await
                .expect("timeout")
                .expect("event")
            {
                DaemonBroadcast::AccountLoginSessionUpdated(result) => {
                    assert!(
                        !serde_json::to_string(&result)
                            .expect("session")
                            .contains("test-only-key")
                    );
                    assert_eq!(result.status, AccountLoginSessionStatus::Completed);
                    completed = true;
                }
                DaemonBroadcast::AcpAgentsUpdated(agents) => {
                    assert!(completed);
                    let hermes = agents
                        .iter()
                        .find(|a| a.spec.id == "hermes")
                        .expect("Hermes");
                    assert_eq!(hermes.available_models[0].id, "openrouter:test");
                    break;
                }
                _ => {}
            }
        }
    }
}
