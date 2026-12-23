//! Daemon lifecycle (`daemon`, `use-relay`, `pair`, `audit`, `migrate`, `internal-pre-tool-use`).

use std::io::{IsTerminal, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::Subcommand;
use orbit_crypto::{HostIdentityKeypair, PairingOffer};
use orbit_daemon::{
    DAEMON_ADDR_FILENAME, DaemonConfig, DaemonPersistedConfig, DaemonRuntime,
    run_daemon_until_with_maintenance,
};
use orbit_protocol::{AuditChainVerification, WireMessage};
use orbit_relay_transport::{is_ssh_relay_url, redact_relay_url};
use uuid::Uuid;

use crate::cli::connection::{
    OrbitClient, advertised_direct_endpoints, loopback_http_client, read_local_host_identity,
    read_local_host_keypair, resolve_local_hostname,
};
use crate::cli::output::print_out;
use crate::service::{
    PortOwnership, RelayProbeOutcome, ServiceRole, connectable_ip_for_bind, default_daemon_listen,
    find_live_daemon_addr_for_host, install_and_start_service, install_supervised,
    normalize_relay_url, preflight_probe_relay, probe_daemon_addr, resolve_isolated_daemon_listen,
    stop_service,
};
use crate::ssh_config::{discover_ssh_hosts, provision_relay_via_ssh};
use crate::web_assets;

#[derive(clap::Args)]
pub struct DaemonArgs {
    /// Serve static web assets from this directory on the foreground listener.
    #[arg(long, value_name = "DIR")]
    pub serve_web: Option<PathBuf>,
    /// Bind address (`IP:PORT`) for foreground or background daemon.
    #[arg(long)]
    pub listen: Option<SocketAddr>,
    /// E2EE Relay URL to attach to (`ws://...`, `wss://...`, or `ssh+relay://...`).
    #[arg(long, env = "ORBIT_RELAY_URL")]
    pub relay: Option<String>,
    #[command(subcommand)]
    pub action: Option<DaemonAction>,
}

#[derive(clap::Args)]
pub struct UpgradeArgs {
    /// Force reinstall even if already on the latest version.
    #[arg(long)]
    pub force: bool,
    /// Also upgrade all connected remote Orbit hosts in the fleet mesh before upgrading this machine.
    #[arg(long)]
    pub all: bool,
    /// Scope remote peer upgrades to a specific mesh_id (required if the daemon hosts multiple meshes).
    #[arg(long)]
    pub mesh_id: Option<String>,
}

#[derive(Subcommand)]
pub enum DaemonAction {
    #[cfg(windows)]
    #[command(hide = true)]
    WindowsLifecycle {
        #[arg(value_parser=["migrate","uninstall-cleanup","dev-check","status"])]
        action: String,
        #[arg(long)]
        install_dir: Option<PathBuf>,
    },
    /// Install & start (or restart) `orbit daemon` in the background (systemd / launchd / daemon).
    Up {
        /// Run as LocalService for headless hosts. User provider PATH and OAuth are unavailable.
        #[arg(long)]
        #[cfg_attr(not(windows), arg(hide = true))]
        service: bool,
        /// Explicit TCP port to bind the local daemon (fails if occupied by another process).
        #[arg(long)]
        port: Option<u16>,
        /// Explicit socket address (`IP:PORT`) to bind the local daemon (fails if occupied).
        #[arg(long)]
        listen: Option<SocketAddr>,
        /// Attach this daemon to an E2EE Relay URL (`ws://...`, `wss://...`, or `ssh+relay://...`).
        #[arg(long)]
        relay: Option<String>,
    },
    /// Show background `orbit daemon` status, bound port, and attached Relay URL.
    Status,
    /// Restart background `orbit daemon` cleanly (running `orbit shim` sessions survive uninterrupted).
    Restart {
        /// Explicit TCP port to bind after restart (fails if occupied by another process).
        #[arg(long)]
        port: Option<u16>,
    },
    /// Stop and disable background `orbit daemon`.
    Down,
}

#[derive(clap::Args)]
pub struct UseRelayArgs {
    /// SSH config host alias (e.g. `devbox`) OR Relay URL (`203.0.113.10:7878` or `ssh+relay://...`). Omit to pick from `~/.ssh/config`.
    pub relay_url: Option<String>,
    /// Relay TCP port when deploying/connecting via SSH alias (defaults to `7878`).
    #[arg(long, default_value_t = 7878)]
    pub port: u16,
    /// Deploy a public-port WebSocket Relay (`0.0.0.0:<port>`) instead of a Zero-Port SSH-tunneled Relay.
    #[arg(long)]
    pub direct: bool,
    /// Skip automatic SSH relay provisioning when `relay_url` matches an SSH config alias.
    #[arg(long)]
    pub no_provision: bool,
    /// Detach Relay and revert this host to LAN/Tailscale direct-only mode.
    #[arg(long)]
    pub clear: bool,
}

#[derive(clap::Args)]
pub struct PairArgs {
    /// Override advertised direct WebSocket port.
    #[arg(long)]
    pub port: Option<u16>,
    /// Explicit direct WebSocket endpoint(s) to advertise (repeatable).
    #[arg(long = "endpoint")]
    pub endpoints: Vec<String>,
    /// Override advertised E2EE Relay URL.
    #[arg(long)]
    pub relay: Option<String>,
    /// Rotate the host's persisted pairing secret (`$ORBIT_HOME/pairing-secret`) before printing the URI.
    #[arg(long)]
    pub rotate_secret: bool,
    /// Suppress rendering the terminal QR code (still prints the `orbit://pair/...` URI).
    #[arg(long)]
    pub no_qr: bool,
}

#[derive(clap::Args)]
pub struct MigrateArgs {
    /// Optional source coding CLI / IDE identifier to import from.
    #[arg(long)]
    pub from: Option<String>,
    /// Apply the migration changes instead of running a dry-run preview.
    #[arg(long)]
    pub apply: bool,
    /// Optional project directory to scan for project-scoped IDE config.
    #[arg(long)]
    pub cwd: Option<PathBuf>,
    /// Conflict resolution policy (`skip`, `overwrite`, or `rename`).
    #[arg(long, default_value = "skip", value_parser = ["skip", "overwrite", "rename"])]
    pub conflict: String,
}

#[derive(Subcommand)]
pub enum AuditAction {
    /// Verify the cryptographic hash chain and Ed25519 checkpoints of the host security audit log.
    Verify,
    /// Export the host security audit log as newline-delimited JSON (JSONL).
    Export {
        /// Destination file path (written with `0o600` permissions; omit to write to stdout).
        #[arg(long)]
        output: Option<PathBuf>,
    },
}

/// Resolve the daemon bind address: when the caller explicitly passed `--port` or `--listen`,
/// fail fast if occupied by another process instead of silently scanning `6868..=6999`.
pub async fn resolve_daemon_bind_addr(
    preferred: SocketAddr,
    expected_host_id: &str,
    explicit_bind: bool,
) -> anyhow::Result<SocketAddr> {
    if explicit_bind {
        match probe_daemon_addr(preferred, expected_host_id).await {
            PortOwnership::Mine | PortOwnership::Free => Ok(preferred),
            PortOwnership::OccupiedByOther => anyhow::bail!(
                "explicit daemon listen address {preferred} is already occupied by another process"
            ),
        }
    } else {
        resolve_isolated_daemon_listen(preferred, expected_host_id).await
    }
}

fn cleanup_live_addr_files(home_dir: &Path) {
    let _ = std::fs::remove_file(home_dir.join(DAEMON_ADDR_FILENAME));
    let _ = std::fs::remove_file(home_dir.join("daemon-port"));
}

pub async fn cmd_daemon(
    home_dir: PathBuf,
    json_mode: bool,
    args: DaemonArgs,
    exporter: Option<std::sync::Arc<orbit_daemon::telemetry::Exporter>>,
) -> anyhow::Result<()> {
    let DaemonArgs {
        serve_web,
        listen,
        relay,
        action,
    } = args;
    if action.is_some() {
        anyhow::ensure!(
            serve_web.is_none(),
            "--serve-web is only supported when running `orbit daemon` in the foreground"
        );
    }
    match action {
        #[cfg(windows)]
        Some(DaemonAction::WindowsLifecycle {
            action,
            install_dir,
        }) => crate::service::lifecycle(&action, &home_dir, install_dir.as_deref())?,
        None => {
            let persisted = DaemonPersistedConfig::load(&home_dir);
            let effective_listen = listen
                .or(persisted.listen_addr)
                .unwrap_or_else(default_daemon_listen);
            let effective_relay = relay.or(persisted.relay_url);
            let home_for_cleanup = home_dir.clone();
            run_daemon_until_with_maintenance(
                DaemonConfig {
                    home_dir,
                    listen_addr: effective_listen,
                    explicit_listen: listen.is_some(),
                    relay_url: effective_relay,
                },
                exporter,
                serve_web.map(web_assets::router).transpose()?,
                orbit_daemon::wait_daemon_shutdown_signal(),
                super::relay_recovery::maintain,
            )
            .await?;
            cleanup_live_addr_files(&home_for_cleanup);
        }
        Some(DaemonAction::Up {
            service,
            port,
            listen: sub_listen,
            relay: sub_relay,
        }) => {
            let runtime = DaemonRuntime::bootstrap(&home_dir).await?;
            let expected_host_id = runtime.host_info.host_id.clone();
            drop(runtime);

            let mut persisted = DaemonPersistedConfig::load(&home_dir);
            let live_addr = orbit_daemon::read_live_daemon_addr(&home_dir);
            let explicit_bind = sub_listen.is_some() || listen.is_some() || port.is_some();
            let preferred = if let Some(l) = sub_listen.or(listen) {
                l
            } else if let Some(p) = port {
                SocketAddr::new(
                    live_addr
                        .map(|a| a.ip())
                        .or_else(|| persisted.listen_addr.map(|a| a.ip()))
                        .unwrap_or_else(|| default_daemon_listen().ip()),
                    p,
                )
            } else {
                persisted
                    .listen_addr
                    .or(live_addr)
                    .unwrap_or_else(default_daemon_listen)
            };
            let addr =
                resolve_daemon_bind_addr(preferred, &expected_host_id, explicit_bind).await?;
            persisted.listen_addr = Some(addr);
            if let Some(r) = sub_relay.or(relay) {
                persisted.relay_url = Some(normalize_relay_url(&r)?);
            }
            DaemonPersistedConfig::update(&home_dir, |cfg| {
                cfg.relay_url = persisted.relay_url.clone();
                cfg.listen_addr = persisted.listen_addr;
            })?;

            let mgr = install_supervised(
                ServiceRole::Daemon,
                &home_dir,
                addr.port(),
                Some(&expected_host_id),
                service,
            )
            .await?;
            let redacted_relay = persisted.relay_url.as_deref().map(redact_relay_url);
            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "manager": mgr,
                        "listen_addr": addr.to_string(),
                        "relay_url": redacted_relay,
                        "host_id": expected_host_id,
                    }))?
                );
            } else {
                println!("[✓] Orbit Daemon running in background via {mgr}");
                println!("    Listen : {addr}");
                println!(
                    "    Relay  : {}",
                    redacted_relay.unwrap_or_else(|| "(none — LAN/Tailscale direct)".to_string())
                );
                println!("\nRun `orbit pair` to display a pairing URI.");
            }
        }
        Some(DaemonAction::Restart { port }) => {
            let runtime = DaemonRuntime::bootstrap(&home_dir).await?;
            let expected_host_id = runtime.host_info.host_id.clone();
            drop(runtime);

            let mut persisted = DaemonPersistedConfig::load(&home_dir);
            let explicit_bind = port.is_some();
            let preferred = if let Some(p) = port {
                SocketAddr::new(
                    persisted
                        .listen_addr
                        .map(|a| a.ip())
                        .unwrap_or_else(|| default_daemon_listen().ip()),
                    p,
                )
            } else {
                persisted.listen_addr.unwrap_or_else(default_daemon_listen)
            };
            let addr =
                resolve_daemon_bind_addr(preferred, &expected_host_id, explicit_bind).await?;
            persisted.listen_addr = Some(addr);
            DaemonPersistedConfig::update(&home_dir, |cfg| {
                cfg.listen_addr = persisted.listen_addr;
            })?;

            let mgr = install_and_start_service(
                ServiceRole::Daemon,
                &home_dir,
                addr.port(),
                Some(&expected_host_id),
            )
            .await?;
            print_out(
                json_mode,
                &serde_json::json!({
                    "ok": true,
                    "manager": mgr,
                    "listen_addr": addr.to_string(),
                    "host_id": expected_host_id,
                }),
                &format!("[✓] Orbit Daemon restarted via {mgr} (existing agent shims preserved)."),
            )?;
        }
        Some(DaemonAction::Status) => {
            // Strictly read-only: NEVER bootstrap SQLite DB or create keypairs on an empty home.
            let identity = read_local_host_identity(&home_dir);
            let persisted = DaemonPersistedConfig::load(&home_dir);
            let base_addr = persisted.listen_addr.unwrap_or_else(default_daemon_listen);
            let live_addr = orbit_daemon::read_live_daemon_addr(&home_dir);
            let fallback_addr = live_addr.unwrap_or(base_addr);

            let (healthy, effective_addr, host_id) = match identity {
                Some((hid, _)) => {
                    let active_addr = find_live_daemon_addr_for_host(&hid, fallback_addr).await;
                    let live_port = active_addr.port();
                    let is_mine = probe_daemon_addr(active_addr, &hid).await == PortOwnership::Mine;
                    let effective_ip = if is_mine
                        && let Some(la) = live_addr
                        && la.port() == live_port
                    {
                        la.ip()
                    } else if is_mine {
                        active_addr.ip()
                    } else {
                        base_addr.ip()
                    };
                    (is_mine, SocketAddr::new(effective_ip, live_port), Some(hid))
                }
                None => (false, base_addr, None),
            };

            let effective_relay = persisted
                .relay_url
                .or_else(|| orbit_daemon::read_live_daemon_relay(&home_dir));
            let redacted_relay = effective_relay.as_deref().map(redact_relay_url);

            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "running": healthy,
                        "status": if healthy { "running" } else { "stopped" },
                        "initialized": host_id.is_some(),
                        "host_id": host_id,
                        "listen_addr": effective_addr.to_string(),
                        "relay_url": redacted_relay,
                    }))?
                );
            } else {
                println!(
                    "Orbit Daemon : {}",
                    if healthy { "RUNNING" } else { "STOPPED" }
                );
                println!("Listen Addr  : {effective_addr}");
                println!(
                    "Relay URL    : {}",
                    redacted_relay.unwrap_or_else(|| "(not configured)".to_string())
                );
            }
        }
        Some(DaemonAction::Down) => {
            stop_service(ServiceRole::Daemon, &home_dir)?;
            cleanup_live_addr_files(&home_dir);
            print_out(
                json_mode,
                &serde_json::json!({ "ok": true, "stopped": true }),
                "[✓] Orbit Daemon stopped.",
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_use_relay(
    home_dir: &Path,
    args: UseRelayArgs,
    json_mode: bool,
) -> anyhow::Result<()> {
    let UseRelayArgs {
        relay_url,
        port,
        direct,
        no_provision,
        clear,
    } = args;
    let runtime = DaemonRuntime::bootstrap(home_dir).await?;
    let expected_host_id = runtime.host_info.host_id.clone();
    let pubkey = runtime.keypair.public_key_b64.clone();
    drop(runtime);

    let mut persisted = DaemonPersistedConfig::load(home_dir);
    let preferred = persisted.listen_addr.unwrap_or_else(default_daemon_listen);
    let listen = resolve_isolated_daemon_listen(preferred, &expected_host_id).await?;
    persisted.listen_addr = Some(listen);

    if clear {
        persisted.relay_url = None;
        DaemonPersistedConfig::update(home_dir, |cfg| {
            cfg.relay_url = persisted.relay_url.clone();
            cfg.listen_addr = persisted.listen_addr;
        })?;
        let mgr = install_and_start_service(
            ServiceRole::Daemon,
            home_dir,
            listen.port(),
            Some(&expected_host_id),
        )
        .await?;
        if json_mode {
            println!(
                "{}",
                serde_json::to_string_pretty(&serde_json::json!({
                    "ok": true,
                    "cleared": true,
                    "manager": mgr,
                    "listen_addr": listen.to_string(),
                    "relay_url": serde_json::Value::Null,
                }))?
            );
        } else {
            println!("[✓] Detached Relay configuration and restarted daemon via {mgr}.");
            println!("    Run `orbit pair` to display an updated pairing URI.");
        }
        return Ok(());
    }

    let ssh_hosts = discover_ssh_hosts();
    let chosen_input = match relay_url {
        Some(v) => v,
        None => {
            if ssh_hosts.is_empty() {
                anyhow::bail!(
                    "No SSH servers found in ~/.ssh/config. Usage: `orbit use-relay <SSH_ALIAS | HOST:PORT>`"
                );
            }
            if json_mode || !std::io::stdin().is_terminal() {
                anyhow::bail!(
                    "Run `orbit use-relay {}` to 1-click deploy & attach via SSH.",
                    ssh_hosts[0].alias
                );
            }
            println!("Discovered SSH servers in ~/.ssh/config:");
            for (idx, h) in ssh_hosts.iter().enumerate() {
                println!(
                    "  [{}] {:<16} ({} -> ws://{}:{port})",
                    idx + 1,
                    h.alias,
                    h.display_target(),
                    h.host_name
                );
            }
            print!(
                "\nSelect SSH host to auto-deploy & attach Relay [1-{}] (Enter = 1): ",
                ssh_hosts.len()
            );
            std::io::stdout().flush()?;
            let mut line = String::new();
            std::io::stdin().read_line(&mut line)?;
            let trimmed = line.trim();
            let choice: usize = if trimmed.is_empty() {
                1
            } else {
                trimmed
                    .parse()
                    .map_err(|_| anyhow::anyhow!("invalid selection"))?
            };
            let entry = ssh_hosts
                .get(choice.saturating_sub(1))
                .ok_or_else(|| anyhow::anyhow!("selection out of range"))?;
            entry.alias.clone()
        }
    };

    let normalized = if let Some(ssh_entry) =
        ssh_hosts.iter().find(|h| h.alias == chosen_input.trim())
    {
        if no_provision {
            format!("ws://{}:{port}", ssh_entry.host_name)
        } else {
            if !json_mode {
                if direct {
                    println!(
                        "Auto-deploying Orbit E2EE Relay (direct TCP port {port}) onto SSH host `{}` ({})...",
                        ssh_entry.alias,
                        ssh_entry.display_target()
                    );
                } else {
                    println!(
                        "Auto-deploying Zero-Port SSH Relay onto SSH host `{}` ({})...",
                        ssh_entry.alias,
                        ssh_entry.display_target()
                    );
                }
            }
            let deployed_url = provision_relay_via_ssh(
                home_dir,
                ssh_entry,
                port,
                &pubkey,
                &expected_host_id,
                direct,
            )?;
            if !json_mode {
                println!(
                    "[✓] Relay deployed & authorized on `{}` -> {}",
                    ssh_entry.alias,
                    redact_relay_url(&deployed_url)
                );
            }
            normalize_relay_url(&deployed_url)?
        }
    } else {
        normalize_relay_url(&chosen_input)?
    };

    let display_relay = redact_relay_url(&normalized);
    if !json_mode {
        println!("Probing Relay {display_relay} with host pubkey `{pubkey}`...");
    }
    let probe = preflight_probe_relay(&normalized, &pubkey).await;
    let probe_status = match &probe {
        RelayProbeOutcome::Authorized => {
            if !json_mode {
                println!("[✓] Relay reachable & host public key authorized!");
            }
            "authorized"
        }
        RelayProbeOutcome::Forbidden403 => {
            if !json_mode {
                println!(
                    "[!] Relay is reachable, but rejected this host's public key (HTTP 403 Forbidden)."
                );
                println!("    Run this command on your Relay server to authorize this machine:");
                println!("      orbit relay allow {pubkey}");
                println!(
                    "    (Saving Relay config now — local daemon will auto-connect within 2s once authorized.)"
                );
            }
            "forbidden"
        }
        RelayProbeOutcome::Unreachable(reason) => {
            if !json_mode {
                println!("[!] Could not reach {display_relay} right now: {reason}");
                if is_ssh_relay_url(&normalized) {
                    println!(
                        "    Ensure SSH TCP forwarding (`AllowTcpForwarding yes`) is enabled on the SSH server."
                    );
                } else {
                    println!(
                        "    Ensure TCP port {port} is open in your cloud firewall / AWS Security Group."
                    );
                }
                println!(
                    "    (Saving Relay config now — local daemon will auto-connect in background as soon as reachable.)"
                );
            }
            "unreachable"
        }
    };

    persisted.relay_url = Some(normalized.clone());
    DaemonPersistedConfig::update(home_dir, |cfg| {
        cfg.relay_url = persisted.relay_url.clone();
        cfg.listen_addr = persisted.listen_addr;
    })?;

    let mgr = install_and_start_service(
        ServiceRole::Daemon,
        home_dir,
        listen.port(),
        Some(&expected_host_id),
    )
    .await?;

    if json_mode {
        let probe_error = match probe {
            RelayProbeOutcome::Unreachable(reason) => Some(reason),
            _ => None,
        };
        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "ok": true,
                "manager": mgr,
                "listen_addr": listen.to_string(),
                "relay_url": display_relay,
                "host_id": expected_host_id,
                "public_key_b64": pubkey,
                "probe_status": probe_status,
                "probe_error": probe_error,
            }))?
        );
    } else {
        println!("[✓] Orbit Daemon active via {mgr} -> attached to {display_relay}");
        println!("\nRun `orbit pair` to display a pairing URI.");
    }
    Ok(())
}

/// Load or initialize the lightweight host keypair without opening SQLite `orbit.db`.
fn load_or_create_host_keypair_lightweight(home_dir: &Path) -> anyhow::Result<HostIdentityKeypair> {
    if let Some(kp) = read_local_host_keypair(home_dir) {
        return Ok(kp);
    }
    orbit_shim::ensure_private_dir(home_dir)?;
    let keypair_path = home_dir.join("host-keypair.json");
    let generated = HostIdentityKeypair::generate()?;
    let raw = serde_json::to_string_pretty(&generated)?;
    #[cfg(windows)]
    orbit_client_core::windows_acl::write_private(&keypair_path, raw.as_bytes())?;
    #[cfg(not(windows))]
    std::fs::write(&keypair_path, raw)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&keypair_path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(generated)
}

#[cfg(windows)]
fn secure_identity(home: &Path) -> anyhow::Result<()> {
    orbit_client_core::windows_acl::secure_identity(home)?;
    Ok(())
}

pub async fn cmd_status(home_dir: &Path, json_mode: bool) -> anyhow::Result<()> {
    let identity = read_local_host_identity(home_dir);
    let persisted = DaemonPersistedConfig::load(home_dir);
    let base_addr = persisted.listen_addr.unwrap_or_else(default_daemon_listen);
    let live_addr = orbit_daemon::read_live_daemon_addr(home_dir);
    let fallback_addr = live_addr.unwrap_or(base_addr);

    let (daemon_running, effective_addr, host_id) = match identity {
        Some((hid, _)) => {
            let active_addr = find_live_daemon_addr_for_host(&hid, fallback_addr).await;
            let live_port = active_addr.port();
            let is_mine = probe_daemon_addr(active_addr, &hid).await == PortOwnership::Mine;
            let effective_ip = if is_mine
                && let Some(la) = live_addr
                && la.port() == live_port
            {
                la.ip()
            } else if is_mine {
                active_addr.ip()
            } else {
                base_addr.ip()
            };
            (is_mine, SocketAddr::new(effective_ip, live_port), Some(hid))
        }
        None => (false, base_addr, None),
    };

    if home_dir.join("shell_snapshots").is_dir() {
        orbit_providers::set_snapshot_orbit_home(home_dir);
        let _ = orbit_providers::resolve_login_shell_env_cached();
    }
    let providers = orbit_providers::discover_installed_providers();
    let provider_names: Vec<String> = providers
        .iter()
        .map(|p| p.kind.display_name().to_string())
        .collect();
    let effective_relay = persisted
        .relay_url
        .or_else(|| orbit_daemon::read_live_daemon_relay(home_dir));
    let redacted_relay = effective_relay.as_deref().map(redact_relay_url);

    if json_mode {
        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "daemon_running": daemon_running,
                "listen_addr": effective_addr.to_string(),
                "host_id": host_id,
                "relay_url": redacted_relay,
                "installed_providers": provider_names,
            }))?
        );
        return Ok(());
    }

    println!(
        "Orbit Daemon : {} ({})",
        if daemon_running { "RUNNING" } else { "STOPPED" },
        effective_addr
    );
    if providers.is_empty() {
        println!("Coding CLIs  : none installed");
    } else {
        println!("Coding CLIs  : {}", provider_names.join(", "));
    }
    if let Some(relay) = redacted_relay {
        println!("Relay        : {relay}");
    }
    if !daemon_running {
        println!("\nNext: run `orbit daemon up` to start the local Orbit engine.");
    } else if providers.is_empty() {
        println!(
            "\nNext: install a coding agent CLI with `orbit harness install claude_code` (or run `orbit harness list`)."
        );
    } else {
        println!("\nReady! Try `orbit run \"summarize this repo\"` or `orbit pair`.");
    }
    Ok(())
}

/// Render a compact UTF-8 half-block QR code suitable for dark & light terminal emulators.
pub(crate) fn render_terminal_qr(payload: &str) -> Option<String> {
    use qrcode::{Color, QrCode};

    let code = QrCode::new(payload.as_bytes()).ok()?;
    let width = code.width();
    let colors = code.to_colors();
    let at = |x: isize, y: isize| -> bool {
        if x < 0 || y < 0 || x >= width as isize || y >= width as isize {
            false
        } else {
            colors[(y as usize) * width + (x as usize)] == Color::Dark
        }
    };
    let quiet: isize = 2;
    let total = width as isize + quiet * 2;
    let mut out = String::new();
    let mut y = -quiet;
    while y < width as isize + quiet {
        for x in -quiet..(width as isize + quiet) {
            // Invert (light background with dark modules -> inverted block characters work cleanly
            // across dark terminals using white quiet zone).
            let top = !at(x, y);
            let bottom = if y + 1 < width as isize + quiet {
                !at(x, y + 1)
            } else {
                true
            };
            let ch = match (top, bottom) {
                (true, true) => '█',
                (true, false) => '▀',
                (false, true) => '▄',
                (false, false) => ' ',
            };
            out.push(ch);
        }
        let _ = total;
        out.push('\n');
        y += 2;
    }
    Some(out)
}

pub async fn cmd_pair(home_dir: &Path, args: PairArgs, json_mode: bool) -> anyhow::Result<()> {
    #[cfg(windows)]
    secure_identity(home_dir)?;
    let PairArgs {
        port: port_override,
        endpoints: explicit_endpoints,
        relay: explicit_relay,
        rotate_secret,
        no_qr,
    } = args;
    let (host_id, hostname, daemon_pubkey_b64, pairing_secret) = if rotate_secret {
        // Rotating the secret also revokes active mesh tokens and records a signed audit entry.
        let runtime = DaemonRuntime::bootstrap(home_dir).await?;
        let rotated = runtime.rotate_pairing_secret()?;
        if !json_mode {
            eprintln!(
                "[✓] Rotated host pairing secret at {} (active immediately for new connections).",
                home_dir
                    .join(orbit_daemon::PAIRING_SECRET_FILENAME)
                    .display()
            );
        }
        (
            runtime.host_info.host_id.clone(),
            runtime.host_info.hostname.clone(),
            runtime.keypair.public_key_b64.clone(),
            rotated,
        )
    } else {
        // Lightweight path: NEVER bootstraps SQLite `orbit.db` or 3 MiB WAL!
        // When `host-keypair.json` and `pairing-secret` already exist, performs zero writes.
        let keypair = load_or_create_host_keypair_lightweight(home_dir)?;
        let host_id = keypair.host_id()?;
        let pairing_secret = match orbit_daemon::read_pairing_secret(home_dir) {
            Some(sec) => sec,
            None => orbit_daemon::load_or_create_pairing_secret(home_dir)?,
        };
        (
            host_id,
            resolve_local_hostname(),
            keypair.public_key_b64,
            pairing_secret,
        )
    };

    let persisted = DaemonPersistedConfig::load(home_dir);
    #[cfg(windows)]
    secure_identity(home_dir)?;
    let configured_listen = persisted.listen_addr.unwrap_or_else(default_daemon_listen);
    let live_addr = orbit_daemon::read_live_daemon_addr(home_dir);
    let fallback_addr = match port_override {
        Some(p) => SocketAddr::new(
            live_addr
                .map(|a| a.ip())
                .unwrap_or_else(|| configured_listen.ip()),
            p,
        ),
        None => live_addr.unwrap_or(configured_listen),
    };
    let active_addr = if port_override.is_some() {
        fallback_addr
    } else {
        find_live_daemon_addr_for_host(&host_id, fallback_addr).await
    };
    let port = active_addr.port();
    let daemon_running = probe_daemon_addr(active_addr, &host_id).await == PortOwnership::Mine;
    let bind_ip = if let Some(la) = live_addr
        && la.port() == port
        && probe_daemon_addr(la, &host_id).await == PortOwnership::Mine
    {
        la.ip()
    } else {
        active_addr.ip()
    };
    let endpoints: Vec<String> = if explicit_endpoints.is_empty() {
        advertised_direct_endpoints(bind_ip, port)
    } else {
        explicit_endpoints
            .into_iter()
            .map(|ep| orbit_crypto::normalize_ws_endpoint(&ep))
            .filter(|ep| !ep.is_empty())
            .collect()
    };
    let relay = match explicit_relay {
        Some(r) => Some(normalize_relay_url(&r)?),
        None => persisted
            .relay_url
            .or_else(|| orbit_daemon::read_live_daemon_relay(home_dir)),
    };

    let offer = PairingOffer {
        host_id: host_id.clone(),
        hostname: hostname.clone(),
        label: None,
        daemon_pubkey_b64,
        direct_endpoints: endpoints.clone(),
        relay_url: relay.clone(),
        pairing_secret,
    };
    let pairing_uri = offer.to_qr_uri()?;
    if json_mode {
        let payload = serde_json::json!({
            "host_id": host_id,
            "hostname": hostname,
            "daemon_running": daemon_running,
            "daemon_pubkey_b64": offer.daemon_pubkey_b64,
            "direct_endpoints": endpoints,
            "relay_url": relay.as_deref().map(redact_relay_url),
            "pairing_uri": pairing_uri,
            "secret_rotated": rotate_secret,
        });
        println!("{}", serde_json::to_string_pretty(&payload)?);
    } else {
        let is_loopback_only = endpoints.iter().all(|ep| {
            ep.contains("://127.0.0.1:") || ep.contains("://[::1]:") || ep.contains("://localhost:")
        });
        let relay_summary = relay.as_deref().map(redact_relay_url).unwrap_or_else(|| {
            if is_loopback_only {
                "none (local loopback only — run `orbit use-relay <HOST:PORT>` for remote/mobile)"
                    .into()
            } else {
                "none (LAN/Tailscale only — run `orbit use-relay <HOST:PORT>` for remote)".into()
            }
        });
        if !daemon_running {
            eprintln!(
                "[!] Orbit Daemon is currently STOPPED — run `orbit daemon up` before pairing from another device."
            );
        }
        eprintln!(
            "Host `{}` ({}) | Direct: {} | Relay: {}",
            hostname,
            host_id,
            endpoints.join(", "),
            relay_summary
        );
        if !no_qr
            && std::io::stderr().is_terminal()
            && let Some(qr) = render_terminal_qr(&pairing_uri)
        {
            eprintln!("\n{qr}");
        }
        println!("{pairing_uri}");
    }
    Ok(())
}

pub async fn cmd_audit(home_dir: &Path, action: AuditAction) -> anyhow::Result<()> {
    let db_path = home_dir.join("orbit.db");
    match action {
        AuditAction::Verify => {
            // Strictly read-only on uninitialized homes: never create `orbit.db` or keypairs.
            if !db_path.is_file() {
                let empty = AuditChainVerification {
                    verified_entries: 0,
                    broken_seq: None,
                    signed_checkpoints: 0,
                };
                println!("{}", serde_json::to_string_pretty(&empty)?);
                return Ok(());
            }

            // Fast path: if the local daemon is live, ask it to verify with its Ed25519 key
            // without opening SQLite in the CLI process.
            let result = if let Some((hid, _)) = read_local_host_identity(home_dir)
                && let Some(live_addr) = orbit_daemon::read_live_daemon_addr(home_dir)
                && probe_daemon_addr(live_addr, &hid).await == PortOwnership::Mine
                && let Ok(client) = OrbitClient::connect(
                    home_dir,
                    &format!(
                        "ws://{}/ws",
                        SocketAddr::new(connectable_ip_for_bind(live_addr.ip()), live_addr.port())
                    ),
                    false,
                )
                .await
            {
                let req_id = Uuid::new_v4();
                match client
                    .rpc(
                        req_id,
                        WireMessage::GetAuditChainStatus { request_id: req_id },
                        Duration::from_secs(30),
                    )
                    .await
                {
                    Ok(WireMessage::AuditChainStatus { verification, .. }) => verification,
                    _ => {
                        let runtime = DaemonRuntime::bootstrap(home_dir).await?;
                        runtime
                            .store
                            .verify_audit_chain(runtime.store.audit_verifying_key().as_ref())?
                    }
                }
            } else {
                let runtime = DaemonRuntime::bootstrap(home_dir).await?;
                runtime
                    .store
                    .verify_audit_chain(runtime.store.audit_verifying_key().as_ref())?
            };

            println!("{}", serde_json::to_string_pretty(&result)?);
            anyhow::ensure!(result.broken_seq.is_none(), "audit verification failed");
        }
        AuditAction::Export { output } => {
            if !db_path.is_file() {
                if let Some(p) = output {
                    orbit_daemon::diagnostics::write_private(&p, |_f| Ok(()))?;
                }
                return Ok(());
            }
            let store = orbit_store::OrbitStore::open(&db_path)?;
            let dump = |writer: &mut dyn Write| -> anyhow::Result<()> {
                let mut seq = 0;
                loop {
                    let (s, next) = store.export_audit_chain_jsonl(seq)?;
                    writer.write_all(s.as_bytes())?;
                    if let Some(n) = next {
                        seq = n;
                    } else {
                        break;
                    }
                }
                Ok(())
            };
            if let Some(p) = output {
                orbit_daemon::diagnostics::write_private(&p, |f| dump(f))?;
            } else {
                dump(&mut std::io::stdout().lock())?;
            }
        }
    }
    Ok(())
}

pub fn cmd_migrate(home_dir: &Path, args: MigrateArgs) -> anyhow::Result<()> {
    let MigrateArgs {
        from,
        apply,
        cwd,
        conflict,
    } = args;
    let user = orbit_daemon::platform::resolve_user_home_dir()
        .ok_or_else(|| anyhow::anyhow!("user home unavailable"))?;
    let policy = serde_json::from_value(serde_json::Value::String(conflict))?;
    if apply {
        orbit_shim::ensure_private_dir(home_dir)?;
    }
    let cwd = cwd.or_else(|| std::env::current_dir().ok());
    let items = orbit_daemon::ide_migrate::migrate(
        home_dir,
        &user,
        cwd.as_deref(),
        from.as_deref(),
        apply,
        policy,
    )?;
    println!("{}", serde_json::to_string_pretty(&items)?);
    Ok(())
}

pub async fn run_internal_pre_tool_use(home_dir: &Path, agent_id: &str) -> anyhow::Result<()> {
    let mut stdin_buf = String::new();
    let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut stdin_buf);
    let trimmed = stdin_buf.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let Ok(payload) = serde_json::from_str::<serde_json::Value>(trimmed) else {
        return Ok(());
    };
    let sock = if let Some(addr) = orbit_daemon::read_live_daemon_addr(home_dir) {
        SocketAddr::new(connectable_ip_for_bind(addr.ip()), addr.port())
    } else {
        let port = orbit_daemon::read_live_daemon_port(home_dir);
        if port == 0 {
            return Ok(());
        }
        SocketAddr::from(([127, 0, 0, 1], port))
    };
    let token = std::fs::read_to_string(home_dir.join("mcp-token"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let Some(token) = token else {
        return Ok(());
    };
    let Ok(client) = loopback_http_client() else {
        return Ok(());
    };
    let url = format!("http://{sock}/internal/pre-tool-use");
    let body = serde_json::json!({
        "agent_id": agent_id,
        "tool_name": payload.get("tool_name").and_then(|v| v.as_str()).unwrap_or(""),
        "tool_input": payload.get("tool_input").cloned().unwrap_or_else(|| serde_json::json!({})),
        "tool_use_id": payload.get("tool_use_id").and_then(|v| v.as_str()),
    });
    let Ok(resp) = client
        .post(&url)
        .timeout(Duration::from_secs(10))
        .bearer_auth(&token)
        .json(&body)
        .send()
        .await
    else {
        return Ok(());
    };
    if !resp.status().is_success() {
        return Ok(());
    }
    if let Ok(val) = resp.json::<serde_json::Value>().await
        && val.get("decision").and_then(|v| v.as_str()) == Some("deny")
    {
        let reason = val
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or("Blocked by Orbit policy or PreToolUse hook");
        let out = serde_json::json!({
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason
            }
        });
        println!("{out}");
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub async fn run_sandbox_bridge(port: u16, command: Vec<std::ffi::OsString>) -> anyhow::Result<()> {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await?;
    let mut child = tokio::process::Command::new(&command[0])
        .args(&command[1..])
        .kill_on_drop(true)
        .spawn()?;
    let mut clients = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            status = child.wait() => std::process::exit(status?.code().unwrap_or(1)),
            Some(_) = clients.join_next(), if !clients.is_empty() => {}
            item = listener.accept(), if clients.len() < 64 => {
                let (mut src, _) = item?;
                clients.spawn(async move {
                    if let Ok(mut dst) = tokio::net::UnixStream::connect("/tmp/.orbit-egress.sock").await {
                        let _ = tokio::io::copy_bidirectional(&mut src, &mut dst).await;
                    }
                });
            }
        }
    }
}

pub async fn run_shim_command(socket: PathBuf) -> anyhow::Result<()> {
    let err_sidecar = socket.with_extension("err");
    let res: anyhow::Result<()> = match orbit_shim::read_spawn_spec_from_stdin() {
        Ok(spec) => orbit_daemon::run_tool_shim(&socket, spec).await,
        Err(e) => Err(e.into()),
    };
    if let Err(ref e) = res {
        let _ = std::fs::write(&err_sidecar, format!("{e:#}"));
    }
    res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn resolve_daemon_bind_addr_fails_fast_when_explicit_port_is_occupied() {
        let blocker = std::net::TcpListener::bind("127.0.0.1:0").expect("bind blocker");
        let blocked_addr = blocker.local_addr().expect("addr");

        let err = resolve_daemon_bind_addr(blocked_addr, "host-test", true)
            .await
            .expect_err("explicit occupied port must fail fast");
        assert!(
            err.to_string().contains("already occupied"),
            "unexpected error: {err}"
        );

        // Non-explicit bind falls back to scanning 6868..=6999 cleanly
        let auto_addr = resolve_daemon_bind_addr(blocked_addr, "host-test", false)
            .await
            .expect("non-explicit bind should auto-allocate free port");
        assert_ne!(auto_addr.port(), blocked_addr.port());

        drop(blocker);
    }

    #[tokio::test]
    async fn daemon_status_and_audit_verify_do_not_create_db_in_empty_home() {
        let tmp = std::env::temp_dir().join(format!("orbit_ro_test_{}", Uuid::new_v4()));
        // Intentionally do NOT even create `tmp` beforehand to ensure zero side effects.
        cmd_daemon(
            tmp.clone(),
            true,
            DaemonArgs {
                serve_web: None,
                listen: None,
                relay: None,
                action: Some(DaemonAction::Status),
            },
            None,
        )
        .await
        .expect("daemon status on empty home");
        assert!(!tmp.exists(), "daemon status must not create orbit home");

        cmd_audit(&tmp, AuditAction::Verify)
            .await
            .expect("audit verify on empty home");
        assert!(!tmp.exists(), "audit verify must not create orbit.db");
    }
}
