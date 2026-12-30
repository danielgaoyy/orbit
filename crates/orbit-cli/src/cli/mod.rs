//! Modular Orbit CLI command handlers, connection primitives, and shared value enums.

pub mod agent_cmd;
pub mod connection;
pub mod daemon_cmd;
pub mod doctor_cmd;
pub mod output;
mod quick_tunnel;
pub mod relay_cmd;
pub(crate) mod relay_recovery;

use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use clap::ValueEnum;
use orbit_daemon::DaemonPersistedConfig;
use orbit_protocol::{ProviderKind, SessionMode};

/// Shared invocation context passed from `main.rs` into CLI command handlers.
pub struct CliCtx {
    pub home_dir: PathBuf,
    pub server: String,
    pub explicit_server: Option<String>,
    pub via_relay: bool,
    pub json: bool,
}

impl CliCtx {
    pub async fn connect(&self) -> anyhow::Result<connection::OrbitClient> {
        connection::OrbitClient::connect(&self.home_dir, &self.server, self.via_relay).await
    }
}

#[derive(Clone, Copy, ValueEnum)]
pub enum CliProvider {
    #[value(alias = "agy")]
    Antigravity,
    #[value(alias = "openai")]
    Codex,
    #[value(name = "claude_code", alias = "claude-code", alias = "claude")]
    ClaudeCode,
    #[value(name = "opencode", alias = "open-code", alias = "open_code")]
    OpenCode,
    #[value(name = "gemini_cli", alias = "gemini-cli", alias = "gemini")]
    GeminiCli,
    #[value(name = "cursor_agent", alias = "cursor-agent", alias = "cursor")]
    CursorAgent,
    #[value(name = "copilot", alias = "github-copilot", alias = "github_copilot")]
    Copilot,
    Goose,
    #[value(name = "pi", alias = "pi-coding-agent")]
    Pi,
    #[value(name = "kimi", alias = "kimi-cli", alias = "kimi_cli")]
    Kimi,
    Cline,
    #[value(
        name = "mistral_vibe",
        alias = "mistral-vibe",
        alias = "vibe",
        alias = "vibe-acp"
    )]
    MistralVibe,
    #[value(name = "augment", alias = "auggie", alias = "augment-code")]
    Augment,
    #[value(
        name = "dsh",
        alias = "deepseek",
        alias = "deepseek-harness",
        alias = "deepseek_harness"
    )]
    Dsh,
    Acp,
}

impl From<CliProvider> for ProviderKind {
    fn from(v: CliProvider) -> Self {
        match v {
            CliProvider::Antigravity => ProviderKind::Antigravity,
            CliProvider::Codex => ProviderKind::Codex,
            CliProvider::ClaudeCode => ProviderKind::ClaudeCode,
            CliProvider::OpenCode => ProviderKind::OpenCode,
            CliProvider::GeminiCli => ProviderKind::GeminiCli,
            CliProvider::CursorAgent => ProviderKind::CursorAgent,
            CliProvider::Copilot => ProviderKind::Copilot,
            CliProvider::Goose => ProviderKind::Goose,
            CliProvider::Pi => ProviderKind::Pi,
            CliProvider::Kimi => ProviderKind::Kimi,
            CliProvider::Cline => ProviderKind::Cline,
            CliProvider::MistralVibe => ProviderKind::MistralVibe,
            CliProvider::Augment => ProviderKind::Augment,
            CliProvider::Dsh => ProviderKind::Dsh,
            CliProvider::Acp => ProviderKind::Acp,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum CliMode {
    Default,
    Auto,
    AcceptEdits,
    Plan,
    FullAccess,
}

impl From<CliMode> for SessionMode {
    fn from(v: CliMode) -> Self {
        match v {
            CliMode::Default => SessionMode::Default,
            CliMode::Auto => SessionMode::Auto,
            CliMode::AcceptEdits => SessionMode::AcceptEdits,
            CliMode::Plan => SessionMode::Plan,
            CliMode::FullAccess => SessionMode::FullAccess,
        }
    }
}

pub fn resolve_home(override_home: Option<PathBuf>) -> PathBuf {
    if let Some(h) = override_home {
        return h;
    }
    orbit_client_core::desktop_ops::resolve_user_home()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".orbit")
}

/// Filter `server` when the user explicitly passed `--home` on argv without explicitly passing
/// `--server`: an inherited `ORBIT_SERVER` environment variable must NOT hijack an explicit
/// `--home <dir>` invocation.
pub fn resolve_effective_explicit_server(
    home_from_cli: bool,
    server: Option<String>,
    server_from_cli: bool,
) -> Option<String> {
    if home_from_cli && !server_from_cli {
        return None;
    }
    server.filter(|v| !v.trim().is_empty())
}

/// Output sink + telemetry policy for CLI tracing initialization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CliLogTarget {
    /// Foreground interactive CLI subcommands: write directly to stderr without file rotation or OTLP.
    StderrOnly,
    /// Long-lived foreground daemon (`logs/daemon.log`, rotated 10 MiB × 6, with optional OTLP).
    DaemonRotating,
    /// Long-lived foreground relay (`logs/relay.log`, rotated 10 MiB × 6, never initializes daemon OTLP).
    RelayRotating,
}

impl CliLogTarget {
    pub(crate) fn log_file_name(self) -> Option<&'static str> {
        match self {
            Self::StderrOnly => None,
            Self::DaemonRotating => Some("daemon.log"),
            Self::RelayRotating => Some("relay.log"),
        }
    }

    pub(crate) fn enable_daemon_telemetry(self) -> bool {
        matches!(self, Self::DaemonRotating)
    }
}

pub fn setup_logging(
    home_dir: &Path,
    log_target: CliLogTarget,
) -> anyhow::Result<Option<Arc<orbit_daemon::telemetry::Exporter>>> {
    let mut exporter = None;
    let mut env_filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    // Cap WebSocket dependency crates at INFO so RUST_LOG=trace can never dump signed
    // Feishu/Slack WSS URLs or Discord Gateway IDENTIFY bot tokens into daemon logs.
    for directive in ["tungstenite=info", "tokio_tungstenite=info"] {
        if let Ok(parsed) = directive.parse() {
            env_filter = env_filter.add_directive(parsed);
        }
    }
    use tracing_subscriber::{fmt::writer::BoxMakeWriter, prelude::*};
    let writer = log_target.log_file_name().and_then(|file_name| {
        orbit_client_core::logging::RotatingLogWriter::open(
            home_dir.join("logs").join(file_name),
            orbit_client_core::logging::DEFAULT_LOG_MAX_BYTES,
            orbit_client_core::logging::DEFAULT_LOG_MAX_BACKUPS,
            std::io::stderr().is_terminal(),
        )
        .ok()
    });
    let writer = match writer {
        Some(w) => BoxMakeWriter::new(move || w.clone()),
        None => BoxMakeWriter::new(std::io::stderr),
    };
    let endpoint = log_target
        .enable_daemon_telemetry()
        .then(|| {
            std::env::var("OTEL_EXPORTER_OTLP_ENDPOINT")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    DaemonPersistedConfig::load(home_dir)
                        .telemetry_endpoint
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                })
        })
        .flatten();
    let log_layer = if let Some(endpoint) = endpoint {
        match orbit_daemon::telemetry::start(&endpoint) {
            Ok((layer, handle)) => {
                exporter = Some(handle);
                Some(layer)
            }
            Err(err) => {
                eprintln!("warning: ignoring invalid OTLP telemetry endpoint `{endpoint}`: {err}");
                None
            }
        }
    } else {
        None
    };
    let base = tracing_subscriber::registry()
        .with(env_filter)
        .with(log_layer);
    let fmt = tracing_subscriber::fmt::layer()
        .with_writer(writer)
        .with_ansi(false);
    if std::env::var("ORBIT_LOG_FORMAT").as_deref() == Ok("json") {
        base.with(fmt.json()).init()
    } else {
        base.with(fmt).init()
    }
    Ok(exporter)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_home_on_cli_ignores_inherited_orbit_server_env() {
        assert_eq!(
            resolve_effective_explicit_server(true, Some("ws://127.0.0.1:9999/ws".into()), false),
            None
        );
        assert_eq!(
            resolve_effective_explicit_server(true, Some("ws://127.0.0.1:8888/ws".into()), true),
            Some("ws://127.0.0.1:8888/ws".into())
        );
        assert_eq!(
            resolve_effective_explicit_server(false, Some("ws://127.0.0.1:9999/ws".into()), false),
            Some("ws://127.0.0.1:9999/ws".into())
        );
        assert_eq!(
            resolve_effective_explicit_server(false, Some("   ".into()), false),
            None
        );
    }

    #[test]
    fn cli_log_target_routes_relay_to_rotating_file_without_daemon_telemetry() {
        assert_eq!(CliLogTarget::StderrOnly.log_file_name(), None);
        assert!(!CliLogTarget::StderrOnly.enable_daemon_telemetry());
        assert_eq!(
            CliLogTarget::DaemonRotating.log_file_name(),
            Some("daemon.log")
        );
        assert!(CliLogTarget::DaemonRotating.enable_daemon_telemetry());
        assert_eq!(
            CliLogTarget::RelayRotating.log_file_name(),
            Some("relay.log")
        );
        assert!(!CliLogTarget::RelayRotating.enable_daemon_telemetry());
    }
}
