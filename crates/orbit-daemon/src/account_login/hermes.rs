//! Hermes owns its credential pools. A Hermes login target identifies one pool,
//! never a path, an Orbit failover slot, or a client-supplied executable.
use orbit_protocol::AccountIsolationKind;
use std::path::Path;

pub(super) fn command(
    home: &Path,
    slot: &str,
    isolation: AccountIsolationKind,
) -> anyhow::Result<super::LoginCommand> {
    let args = login_args(slot, isolation)?;
    let spec = orbit_providers::get_acp_agent_spec(home, "hermes")
        .filter(|spec| spec.command == "hermes" && spec.args == ["acp"] && spec.env.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Sign-in requires the standard Hermes ACP installation"))?;
    let program = orbit_providers::resolve_acp_agent_command(&spec.command)
        .ok_or_else(|| anyhow::anyhow!("Hermes is not installed on this host"))?;
    Ok((
        program,
        args,
        vec![("PYTHONUNBUFFERED".into(), "1".into())],
        isolation == AccountIsolationKind::ApiKey,
    ))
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
