mod acp_cli;
mod cli;
mod cloud_sync_cli;
mod harness_cli;
mod mcp_bridge;
mod orchestration_cli;
mod plugin_cli;
mod service;
mod ssh_config;
#[cfg(unix)]
mod term_relay_cmd;
mod voice_cli;
mod web_assets;

use std::path::PathBuf;

use clap::{CommandFactory, FromArgMatches, Parser, Subcommand, parser::ValueSource};

use crate::acp_cli::{AcpAction, cmd_acp};
use crate::cli::agent_cmd::{
    ForkArgs, LsArgs, RunOptions, SendArgs, SimpleAgentOp, cmd_logs, cmd_ls, cmd_run, cmd_send,
    cmd_simple_agent_op,
};
use crate::cli::connection::resolve_server_url;
use crate::cli::daemon_cmd::{
    AuditAction, DaemonArgs, MigrateArgs, PairArgs, UpgradeArgs, UseRelayArgs, cmd_audit,
    cmd_daemon, cmd_migrate, cmd_pair, cmd_status, cmd_use_relay, run_internal_pre_tool_use,
    run_shim_command,
};
use crate::cli::doctor_cmd::{ReviewPrArgs, cmd_doctor, cmd_quotas, cmd_review_pr};
use crate::cli::relay_cmd::{RelayArgs, cmd_relay};
use crate::cli::{
    CliCtx, CliLogTarget, CliMode, resolve_effective_explicit_server, resolve_home, setup_logging,
};
use crate::cloud_sync_cli::{LoginArgs, LoginOptions, SyncArgs, SyncOptions};
use crate::harness_cli::{HarnessAction, RoutingAction, cmd_harness, cmd_routing};
use crate::orchestration_cli::{
    AgentAction, ConfigAction, HeartbeatAction, HostAction, PermitAction, ProfileAction,
    ScheduleAction, ScriptAction, SkillAction, TerminalAction, WaitArgs, WorkspaceAction,
    cmd_agent, cmd_config, cmd_fork_args, cmd_heartbeat, cmd_host, cmd_inspect, cmd_permit,
    cmd_profile, cmd_schedule, cmd_script, cmd_skill, cmd_terminal, cmd_wait, cmd_workspace,
};
use crate::service::self_upgrade_cli;

#[cfg(windows)]
const HELP_EXAMPLES: &str = "Examples (PowerShell)
  orbit status
  orbit daemon up
  orbit harness install claude_code
  orbit run \"explain this repo\"
  orbit completions powershell | Out-String | Invoke-Expression";
#[cfg(not(windows))]
const HELP_EXAMPLES: &str = "Examples
  orbit status
  orbit daemon up
  orbit harness install claude_code
  orbit run \"explain this repo\"
  orbit pair";

#[derive(Parser)]
#[command(
    name = "orbit",
    version,
    arg_required_else_help = true,
    after_help = HELP_EXAMPLES,
    about = "Ultra-fast Multi-Host AI Coding Agent Orchestrator (14 Native Coding Agents)"
)]
struct Cli {
    /// Override Orbit state directory (defaults to `~/.orbit`).
    #[arg(long, env = "ORBIT_HOME", global = true)]
    home: Option<PathBuf>,
    /// Emit machine-readable JSON to stdout.
    #[arg(long, global = true)]
    json: bool,
    /// Target Orbit Daemon WebSocket URL or `orbit://pair/...` URI (auto-discovers local daemon if omitted).
    #[arg(long, env = "ORBIT_SERVER", global = true)]
    server: Option<String>,
    /// Force connecting via E2EE Relay when `--server` is an `orbit://pair/...` URI.
    #[arg(long, global = true)]
    via_relay: bool,
    #[command(subcommand)]
    command: Commands,
}

#[derive(clap::Args)]
struct AgentIdArg {
    /// Target agent ID.
    agent_id: String,
}

#[derive(Subcommand)]
enum Commands {
    /// Generate shell completions on stdout.
    Completions {
        #[arg(value_enum)]
        shell: clap_complete::Shell,
    },
    #[cfg(windows)]
    #[command(hide = true)]
    ServiceRun {
        #[arg(value_parser=["daemon","relay"])]
        role: String,
    },
    #[cfg(target_os = "linux")]
    #[command(hide = true)]
    SandboxBridge {
        port: u16,
        #[arg(last = true, required = true)]
        command: Vec<std::ffi::OsString>,
    },
    /// Inspect host voice settings, manage offline models and transcribe a WAV file.
    Voice {
        #[command(subcommand)]
        action: voice_cli::VoiceAction,
    },
    /// Review a pull request or a local three-dot commit range with Orbit Patrol.
    ReviewPr(ReviewPrArgs),
    /// Show a quick overview of the local Orbit daemon, installed coding CLIs, and next steps.
    Status,
    /// Inspect current host environment, identity keypair, Relay attachment, and installed AI CLIs.
    Doctor {
        /// Export a redacted diagnostic JSON bundle to this path (`0o600`).
        #[arg(long)]
        bundle: Option<PathBuf>,
    },
    /// Preview or apply a migration from a coding CLI or IDE.
    Migrate(MigrateArgs),
    /// Verify or export the signed host security history.
    Audit {
        #[command(subcommand)]
        action: AuditAction,
    },
    /// Fetch live 5-hour / weekly usage quotas & remaining credits across Antigravity, Codex, and Claude Code.
    Quotas,
    /// One-click self-upgrade `orbit` binary to the latest GitHub Release (and hot-restart active daemon/relay).
    Upgrade(UpgradeArgs),
    /// Auto-discover `~/.ssh/config` or attach to an E2EE Relay, auto-deploy via SSH if given an SSH alias, and print Pairing Code.
    UseRelay(UseRelayArgs),
    /// Print a Multi-Host QR pairing URI (auto-detects LAN/Tailscale IPs & persisted Relay URL).
    Pair(PairArgs),
    /// Sign in with GitHub (zero-server E2EE Secret Gist) to sync hosts, projects & settings across all devices.
    Login(Box<LoginArgs>),
    /// Sync this machine's Daemon & multi-device fleet config with your encrypted GitHub Vault.
    Sync(SyncArgs),
    /// Sign out of GitHub Cloud Sync on this machine (keeps your remote encrypted GitHub Gist intact).
    Logout {
        /// Also clear saved client hosts from local desktop replica SQLite.
        #[arg(long)]
        clear_local_hosts: bool,
    },
    /// Run or manage the host-local Orbit Daemon (`orbit daemon up | status | restart | down`).
    Daemon(DaemonArgs),
    /// Run or manage the `< 6MB` zero-knowledge E2EE Relay (`orbit relay up | allow | status | down`).
    Relay(RelayArgs),
    /// List managed agents on an Orbit Daemon.
    Ls(LsArgs),
    /// Create and stream (or asynchronously launch with `--no-wait`) a coding agent session.
    Run(Box<RunOptions>),
    /// Send a follow-up prompt to an existing (or persisted) agent.
    Send(SendArgs),
    /// Block until an agent reaches Idle / AwaitingPermission / Error / Closed and print its final reply.
    Wait(WaitArgs),
    /// Interrupt an agent's currently running turn.
    Stop(AgentIdArg),
    /// Inspect an agent's metadata, pending permissions, provider subagents, and recent timeline.
    Inspect(AgentIdArg),
    /// Soft-archive an agent (and its managed same-workspace subagents).
    Archive(AgentIdArg),
    /// Restore a soft-archived agent.
    Unarchive(AgentIdArg),
    /// Detach a subagent from its parent so it becomes a top-level standalone session.
    Detach(AgentIdArg),
    /// Permanently delete an agent and its timeline history.
    Delete(AgentIdArg),
    /// Change an agent's active session mode.
    Mode {
        /// Target agent ID.
        agent_id: String,
        /// Target permission mode.
        #[arg(value_enum)]
        mode: CliMode,
    },
    /// Read timeline history of an agent from an Orbit Daemon.
    Logs(AgentIdArg),
    /// Fork/branch an existing agent conversation in the same directory or into a new git worktree.
    Fork(ForkArgs),
    /// Agent conversation & lifecycle utilities (`orbit agent export|fork ...`).
    Agent {
        #[command(subcommand)]
        action: AgentAction,
    },
    /// Manage workspaces and isolated git worktrees.
    Workspace {
        #[command(subcommand)]
        action: WorkspaceAction,
    },
    /// Manage workspace scripts & reverse-proxied dev services (`orbit.json` / `paseo.json`).
    Script {
        #[command(subcommand)]
        action: ScriptAction,
    },
    /// Manage detached PTY terminals (list, create, capture text, send-keys, kill).
    Terminal {
        #[command(subcommand)]
        action: TerminalAction,
    },
    /// Manage Cron Schedules (`orbit schedule create | ls | pause | resume | run-once | logs | delete`).
    Schedule {
        #[command(subcommand)]
        action: ScheduleAction,
    },
    /// Manage periodic agent Heartbeats (`orbit heartbeat create | ls | delete`).
    Heartbeat {
        #[command(subcommand)]
        action: HeartbeatAction,
    },
    /// Manage Agent Profiles (`orbit profile ls | create | delete`).
    Profile {
        #[command(subcommand)]
        action: ProfileAction,
    },
    /// Manage Daemon-to-Daemon Connected Hosts for cross-host orchestration.
    Host {
        #[command(subcommand)]
        action: HostAction,
    },
    /// Inspect and resolve pending tool permissions across agents.
    Permit {
        #[command(subcommand)]
        action: PermitAction,
    },
    /// View or update host Orchestration runtime configuration.
    Config {
        #[command(subcommand)]
        action: ConfigAction,
    },
    /// Manage WASM plugins on the selected daemon.
    Plugin {
        #[command(subcommand)]
        action: plugin_cli::PluginAction,
    },
    /// Inspect or install bundled Orbit Orchestration skills (`orbit`, `orbit-handoff`, `orbit-committee`, `orbit-advisor`).
    Skill {
        #[command(subcommand)]
        action: SkillAction,
    },
    /// Manage curated & custom Universal ACP coding agents (`orbit acp list | add | remove | test | refresh`).
    Acp {
        #[command(subcommand)]
        action: AcpAction,
    },
    /// Inspect, one-click install/update coding agent CLI harnesses, and refresh live model catalogs (`orbit harness list | install | update | uninstall | refresh-models`).
    Harness {
        #[command(subcommand)]
        action: HarnessAction,
    },
    /// Inspect or one-click pull the latest recommended 10-role sub-agent routing configuration (`orbit routing show | pull-recommended`).
    Routing {
        #[command(subcommand)]
        action: RoutingAction,
    },
    /// Stdio-to-HTTP MCP 2025-03-26 JSON-RPC bridge connecting external MCP clients to the local Orbit Daemon.
    Mcp(mcp_bridge::McpArgs),
    /// Internal detached process supervisor invoked by `orbit daemon` (reads `ShimSpawnSpec` JSON from stdin).
    #[command(hide = true)]
    Shim {
        #[arg(long)]
        socket: PathBuf,
    },
    /// Internal Claude Code `PreToolUse` hook evaluator forwarding tool calls to the local Daemon.
    #[command(hide = true)]
    InternalPreToolUse {
        #[arg(long)]
        agent_id: String,
    },
    /// Internal Unix-socket PTY relay invoked by native `libghostty` surfaces (configured strictly via env).
    #[cfg(unix)]
    #[command(hide = true)]
    TermRelay,
}

fn main() -> anyhow::Result<()> {
    if std::env::var_os("ORBIT_INTERNAL_BROWSER_INTERCEPT").as_deref()
        == Some(std::ffi::OsStr::new("1"))
    {
        let url = std::env::args_os()
            .nth(1)
            .and_then(|v| v.into_string().ok())
            .ok_or_else(|| anyhow::anyhow!("missing browser URL"))?;
        anyhow::ensure!(std::env::args_os().nth(2).is_none(), "expected one URL");
        return emit_auth_url(&url, std::io::stderr().lock());
    }
    #[cfg(windows)]
    {
        let handle = std::thread::Builder::new()
            .name("orbit-main".into())
            .stack_size(8 * 1024 * 1024)
            .spawn(main_impl)?;
        match handle.join() {
            Ok(Err(err)) if err.is::<service::ElevationRequiredError>() => {
                eprintln!("{err:#}");
                std::process::exit(5)
            }
            Ok(res) => res,
            Err(payload) => std::panic::resume_unwind(payload),
        }
    }
    #[cfg(not(windows))]
    {
        main_impl()
    }
}

fn main_impl() -> anyhow::Result<()> {
    let matches = Cli::command().get_matches();
    let home_from_cli = matches.value_source("home") == Some(ValueSource::CommandLine);
    let server_from_cli = matches.value_source("server") == Some(ValueSource::CommandLine);
    let cli = Cli::from_arg_matches(&matches)?;

    // Only spawn the multi-threaded server runtime for foreground `orbit daemon` / `orbit relay`.
    // Keep 8 MiB on Windows where recursive Win32 ACL / provider spawn call frames run deeper;
    // on Unix, 2 MiB per Tokio worker saves 60 MiB of thread stack VmSize across 10 workers.
    let daemon_stack_bytes = if cfg!(windows) {
        8 * 1024 * 1024
    } else {
        2 * 1024 * 1024
    };
    let server_stack_bytes = match &cli.command {
        Commands::Daemon(DaemonArgs { action: None, .. }) => Some(daemon_stack_bytes),
        Commands::Relay(RelayArgs { action: None, .. }) => Some(2 * 1024 * 1024),
        _ => None,
    };
    let rt = if let Some(stack_bytes) = server_stack_bytes {
        let workers = std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 4))
            .unwrap_or(4);
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .thread_stack_size(stack_bytes)
            .enable_all()
            .build()?
    } else {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?
    };
    rt.block_on(Box::pin(run_cli(cli, home_from_cli, server_from_cli)))
}

async fn run_cli(cli: Cli, home_from_cli: bool, server_from_cli: bool) -> anyhow::Result<()> {
    let home_dir = resolve_home(cli.home);
    #[cfg(windows)]
    if let Commands::Daemon(DaemonArgs {
        action:
            Some(cli::daemon_cmd::DaemonAction::WindowsLifecycle {
                action,
                install_dir,
            }),
        ..
    }) = &cli.command
        && action == "status"
    {
        return service::lifecycle(action, &home_dir, install_dir.as_deref());
    }
    let explicit_server =
        resolve_effective_explicit_server(home_from_cli, cli.server, server_from_cli);
    let server = resolve_server_url(&home_dir, explicit_server.clone());
    let ctx = CliCtx {
        home_dir,
        server,
        explicit_server,
        via_relay: cli.via_relay,
        json: cli.json,
    };

    let init_log = !matches!(
        cli.command,
        Commands::Completions { .. } | Commands::Mcp(_) | Commands::InternalPreToolUse { .. }
    );
    #[cfg(target_os = "linux")]
    let init_log = init_log && !matches!(cli.command, Commands::SandboxBridge { .. });
    #[cfg(windows)]
    let init_log = init_log && !matches!(cli.command, Commands::ServiceRun { .. });
    let log_target = match &cli.command {
        Commands::Daemon(DaemonArgs { action: None, .. }) => CliLogTarget::DaemonRotating,
        Commands::Relay(RelayArgs { action: None, .. }) => CliLogTarget::RelayRotating,
        _ => CliLogTarget::StderrOnly,
    };
    let exporter = if init_log {
        setup_logging(&ctx.home_dir, log_target)?
    } else {
        None
    };

    let (h, s, r, j) = (&ctx.home_dir, ctx.server.as_str(), ctx.via_relay, ctx.json);
    match cli.command {
        Commands::Completions { shell } => {
            use std::io::Write as _;
            let mut buf = Vec::new();
            clap_complete::generate(shell, &mut Cli::command(), "orbit", &mut buf);
            if let Err(err) = std::io::stdout().write_all(&buf)
                && err.kind() != std::io::ErrorKind::BrokenPipe
            {
                return Err(err.into());
            }
        }
        #[cfg(windows)]
        Commands::ServiceRun { role } => service::dispatch(
            if role == "relay" {
                service::ServiceRole::Relay
            } else {
                service::ServiceRole::Daemon
            },
            ctx.home_dir,
        )?,
        #[cfg(target_os = "linux")]
        Commands::SandboxBridge { port, command } => {
            cli::daemon_cmd::run_sandbox_bridge(port, command).await?
        }
        Commands::Migrate(a) => cmd_migrate(h, a)?,
        Commands::Audit { action } => cmd_audit(h, action).await?,
        Commands::Voice { action } => voice_cli::run(&ctx.connect().await?, action, j).await?,
        Commands::ReviewPr(a) => cmd_review_pr(&ctx, a).await?,
        Commands::Status => cmd_status(h, j).await?,
        Commands::Doctor { bundle } => cmd_doctor(h, bundle, j).await?,
        Commands::Upgrade(a) => self_upgrade_cli(h, a.force, a.all, a.mesh_id.as_deref()).await?,
        Commands::Quotas => cmd_quotas(h, j).await?,
        Commands::UseRelay(a) => cmd_use_relay(h, a, j).await?,
        Commands::Pair(a) => cmd_pair(h, a, j).await?,
        Commands::Login(a) => cloud_sync_cli::cmd_login(h, LoginOptions::from_args(*a, j)).await?,
        Commands::Sync(a) => cloud_sync_cli::cmd_sync(h, SyncOptions::from_args(a, j)).await?,
        Commands::Logout { clear_local_hosts } => {
            cloud_sync_cli::cmd_logout(h, clear_local_hosts, j).await?
        }
        Commands::Daemon(a) => cmd_daemon(ctx.home_dir, j, a, exporter).await?,
        Commands::Relay(a) => cmd_relay(ctx.home_dir, j, a).await?,
        Commands::Ls(a) => cmd_ls(h, s, r, j, a).await?,
        Commands::Run(opts) => cmd_run(h, s, r, j, *opts).await?,
        Commands::Send(a) => cmd_send(&ctx, a).await?,
        Commands::Wait(a) => cmd_wait(h, s, r, j, &a.agent_id, a.timeout).await?,
        Commands::Inspect(a) => cmd_inspect(h, s, r, j, &a.agent_id).await?,
        Commands::Stop(a) => cmd_simple_agent_op(&ctx, SimpleAgentOp::Stop(a.agent_id)).await?,
        Commands::Archive(a) => {
            cmd_simple_agent_op(&ctx, SimpleAgentOp::Archive(a.agent_id)).await?
        }
        Commands::Unarchive(a) => {
            cmd_simple_agent_op(&ctx, SimpleAgentOp::Unarchive(a.agent_id)).await?
        }
        Commands::Detach(a) => cmd_simple_agent_op(&ctx, SimpleAgentOp::Detach(a.agent_id)).await?,
        Commands::Delete(a) => cmd_simple_agent_op(&ctx, SimpleAgentOp::Delete(a.agent_id)).await?,
        Commands::Mode { agent_id, mode } => {
            cmd_simple_agent_op(&ctx, SimpleAgentOp::Mode(agent_id, mode)).await?
        }
        Commands::Logs(a) => cmd_logs(h, s, r, j, a.agent_id).await?,
        Commands::Fork(a) => cmd_fork_args(&ctx, a).await?,
        Commands::Agent { action } => cmd_agent(h, s, r, j, action).await?,
        Commands::Workspace { action } => cmd_workspace(h, s, r, j, action).await?,
        Commands::Script { action } => cmd_script(h, s, r, j, action).await?,
        Commands::Terminal { action } => cmd_terminal(h, s, r, j, action).await?,
        Commands::Schedule { action } => cmd_schedule(h, s, r, j, action).await?,
        Commands::Heartbeat { action } => cmd_heartbeat(h, s, r, j, action).await?,
        Commands::Profile { action } => cmd_profile(h, s, r, j, action).await?,
        Commands::Host { action } => cmd_host(h, s, r, j, action).await?,
        Commands::Permit { action } => cmd_permit(h, s, r, j, action).await?,
        Commands::Config { action } => cmd_config(h, s, r, j, action).await?,
        Commands::Plugin { action } => plugin_cli::run(&ctx.connect().await?, action, j).await?,
        Commands::Skill { action } => cmd_skill(h, s, r, j, action).await?,
        Commands::Acp { action } => {
            cmd_acp(h, ctx.explicit_server.as_deref(), s, r, j, action).await?
        }
        Commands::Harness { action } => {
            cmd_harness(h, ctx.explicit_server.as_deref(), s, r, j, action).await?
        }
        Commands::Routing { action } => {
            cmd_routing(h, ctx.explicit_server.as_deref(), s, r, j, action).await?
        }
        Commands::Mcp(a) => mcp_bridge::run_mcp_stdio_bridge(h, a.caller_agent_id, a.url).await?,
        Commands::Shim { socket } => run_shim_command(socket).await?,
        Commands::InternalPreToolUse { agent_id } => {
            run_internal_pre_tool_use(h, &agent_id).await?
        }
        #[cfg(unix)]
        Commands::TermRelay => term_relay_cmd::cmd_term_relay().await?,
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completions_cover_desktop_shells() {
        for name in ["powershell", "bash", "zsh", "fish"] {
            let cli = Cli::try_parse_from(["orbit", "completions", name]).expect("valid shell");
            let Commands::Completions { shell } = cli.command else {
                panic!("wrong command")
            };
            let mut bytes = Vec::new();
            clap_complete::generate(shell, &mut Cli::command(), "orbit", &mut bytes);
            assert!(String::from_utf8_lossy(&bytes).contains("daemon"));
        }
    }

    #[test]
    fn cli_parses_run_send_pair_and_shim_flags() {
        let run_default = Cli::try_parse_from(["orbit", "run", "hello"]).expect("run default");
        assert!(
            matches!(run_default.command, Commands::Run(ref o) if !o.auto_approve && o.mode.is_none())
        );
        let run_mode =
            Cli::try_parse_from(["orbit", "run", "--mode", "full-access", "-y", "hello"])
                .expect("run mode");
        assert!(
            matches!(run_mode.command, Commands::Run(ref o) if o.auto_approve && o.mode == Some(CliMode::FullAccess))
        );
        let run_parent = Cli::try_parse_from(["orbit", "run", "--parent", "ag_p1", "hello"])
            .expect("run --parent");
        assert!(
            matches!(run_parent.command, Commands::Run(ref o) if o.parent.as_deref() == Some("ag_p1") && !o.conversation)
        );
        let run_conv = Cli::try_parse_from(["orbit", "run", "--conversation", "hello"])
            .expect("run --conversation");
        assert!(matches!(run_conv.command, Commands::Run(ref o) if o.conversation));
        assert!(
            Cli::try_parse_from(["orbit", "run", "--conversation", "--background", "hello"])
                .is_err()
        );
        assert!(
            Cli::try_parse_from([
                "orbit",
                "run",
                "--conversation",
                "--parent",
                "ag_p1",
                "hello"
            ])
            .is_err()
        );
        let fork_parent = Cli::try_parse_from(["orbit", "fork", "ag_src", "--parent", "ag_p1"])
            .expect("fork --parent");
        assert!(
            matches!(fork_parent.command, Commands::Fork(ref f) if f.parent.as_deref() == Some("ag_p1"))
        );
        assert!(
            Cli::try_parse_from([
                "orbit",
                "fork",
                "ag_src",
                "--conversation",
                "--parent",
                "ag_p1"
            ])
            .is_err()
        );
        let send_short =
            Cli::try_parse_from(["orbit", "send", "-y", "ag_1", "go"]).expect("send short");
        assert!(matches!(send_short.command, Commands::Send(ref s) if s.auto_approve));
        let pair_rot =
            Cli::try_parse_from(["orbit", "pair", "--rotate-secret", "--no-qr"]).expect("pair rot");
        assert!(matches!(pair_rot.command, Commands::Pair(ref p) if p.rotate_secret && p.no_qr));
        assert!(matches!(
            Cli::try_parse_from(["orbit", "status"])
                .expect("status")
                .command,
            Commands::Status
        ));
        assert!(matches!(
            Cli::try_parse_from(["orbit", "harness", "install", "claude_code"])
                .expect("harness install")
                .command,
            Commands::Harness {
                action: HarnessAction::Install {
                    no_local_bin: false,
                    ..
                }
            }
        ));
        assert!(matches!(
            Cli::try_parse_from(["orbit", "harness", "uninstall", "claude_code"])
                .expect("harness uninstall")
                .command,
            Commands::Harness {
                action: HarnessAction::Uninstall { .. }
            }
        ));
        let help = Cli::command().render_help().to_string();
        assert!(
            !help.contains("sandbox-bridge"),
            "internal subcommand leaked"
        );
        assert!(
            !help.contains("internal-pre-tool-use"),
            "internal subcommand leaked"
        );
        assert!(!help.contains("term-relay"), "internal subcommand leaked");
        assert!(
            crate::cli::daemon_cmd::render_terminal_qr("orbit://pair/test").is_some(),
            "terminal QR renderer must produce half-block glyphs"
        );
        assert!(Cli::try_parse_from(["orbit", "shim", "--socket", "/tmp/test.sock"]).is_ok());
        assert!(
            Cli::try_parse_from([
                "orbit",
                "shim",
                "--socket",
                "/tmp/test.sock",
                "--spec-json",
                "{}"
            ])
            .is_err()
        );
        #[cfg(unix)]
        {
            assert!(Cli::try_parse_from(["orbit", "term-relay"]).is_ok());
            // Secret tokens must never be accepted via argv (Invariant #4).
            assert!(Cli::try_parse_from(["orbit", "term-relay", "--token", "secret"]).is_err());
        }
    }
}

fn emit_auth_url(url: &str, mut out: impl std::io::Write) -> anyhow::Result<()> {
    anyhow::ensure!(
        !url.chars().any(char::is_control)
            && (url.starts_with("http://") || url.starts_with("https://"))
            && reqwest::Url::parse(url).is_ok_and(|u| u.has_host()),
        "invalid browser URL"
    );
    writeln!(out, "ORBIT_AUTH_URL={url}")?;
    Ok(())
}

#[test]
fn oauth_url_is_data() -> anyhow::Result<()> {
    let url = "https://example.org/login?client_id=x&state=abc!^ xy&scope=read%20write&redirect_uri=http://127.0.0.1:8080/cb";
    let mut bytes = Vec::new();
    emit_auth_url(url, &mut bytes)?;
    assert_eq!(String::from_utf8(bytes)?, format!("ORBIT_AUTH_URL={url}\n"));
    for invalid in ["file:///etc/passwd", "https://a/\r\nx", "http://"] {
        assert!(emit_auth_url(invalid, std::io::sink()).is_err());
    }
    Ok(())
}
