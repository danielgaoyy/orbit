//! Zero-knowledge E2EE Relay commands (`relay`, `relay up|allow|status|tunnel|down`).

use std::collections::HashSet;
use std::io::Read;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use clap::Subcommand;
use orbit_daemon::DaemonPersistedConfig;
use orbit_protocol::WireMessage;
use orbit_relay::{RelayConfig, RelayPersistedConfig, run_relay_with_options};
use uuid::Uuid;

use super::{quick_tunnel, relay_recovery};
use crate::cli::connection::{OrbitClient, http_client, read_local_host_identity};
use crate::cli::output::print_out;
use crate::service::{
    PortOwnership, ServiceRole, check_local_health_addr, default_daemon_listen, detect_public_ipv4,
    find_live_daemon_port_for_host, install_and_start_service, is_default_orbit_home,
    normalize_relay_url, probe_daemon_port, reload_relay_live_sighup, stop_pid_file_process,
    stop_service, write_pid,
};
use crate::web_assets;

#[derive(clap::Args)]
pub struct RelayArgs {
    /// Serve static web assets from this directory on the foreground listener.
    #[arg(long, value_name = "DIR")]
    pub serve_web: Option<PathBuf>,
    /// Bind address (`IP:PORT`) for foreground or background Relay.
    #[arg(long)]
    pub listen: Option<SocketAddr>,
    /// Restrict relay access strictly to your own Daemon public key(s). Repeatable.
    #[arg(long = "allow-pubkey")]
    pub allow_pubkeys: Vec<String>,
    #[command(subcommand)]
    pub action: Option<RelayAction>,
}

#[derive(Subcommand)]
pub enum RelayAction {
    /// Install & start (or restart) the `< 6MB` zero-knowledge E2EE Relay in the background.
    Up {
        /// Public TCP port to listen on (`0.0.0.0:<port>`, defaults to `7878`).
        #[arg(long)]
        port: Option<u16>,
        /// Explicit listen address (`IP:PORT`) for the Relay server.
        #[arg(long)]
        listen: Option<SocketAddr>,
        /// Authorize one or more host public keys (merged into `~/.orbit/relay.json`).
        #[arg(long = "allow-pubkey")]
        allow_pubkeys: Vec<String>,
        /// Replace the existing allowlist instead of merging.
        #[arg(long)]
        replace_allowlist: bool,
        /// Optional public URL override for printed onboarding instructions.
        #[arg(long)]
        public_url: Option<String>,
        /// Read a shared fleet admission token from stdin (`0o600` persisted in `~/.orbit/relay.json`).
        #[arg(long)]
        fleet_token_stdin: bool,
    },
    /// Expose a zero-inbound-port local Relay (`127.0.0.1:<port>`) over Cloudflare Tunnel (ideal for firewalled / intranet machines).
    Tunnel {
        /// Local loopback TCP port bound by Orbit Relay behind Cloudflare Tunnel.
        #[arg(long, default_value_t = 7878)]
        port: u16,
        /// Authorize one or more host public keys (merged into `~/.orbit/relay.json`).
        #[arg(long = "allow-pubkey")]
        allow_pubkeys: Vec<String>,
        /// Optional custom hostname for a Cloudflare Named Tunnel (paired with `--tunnel-token-stdin`).
        #[arg(long)]
        hostname: Option<String>,
        /// Read a Cloudflare Named Tunnel token from stdin (`0o600` EnvironmentFile, never stored in argv).
        #[arg(long)]
        tunnel_token_stdin: bool,
        /// Read an existing Quick Tunnel fleet admission token from stdin (SSH provisioning).
        #[arg(long, conflicts_with = "tunnel_token_stdin")]
        fleet_token_stdin: bool,
        /// Do not auto-configure the local Orbit Daemon to attach to the provisioned tunnel URL.
        #[arg(long)]
        no_attach_daemon: bool,
    },
    #[command(hide = true)]
    WatchQuickTunnel {
        #[arg(long)]
        cloudflared: PathBuf,
        #[arg(long)]
        port: u16,
        #[arg(long)]
        no_attach_daemon: bool,
    },
    /// Add host public key(s) to the Relay allowlist (`~/.orbit/relay.json`) and live-reload Relay if running.
    Allow {
        /// Base64-encoded 32-byte host public key(s) to authorize.
        #[arg(required = true)]
        pubkeys: Vec<String>,
    },
    /// Show Relay health, bound port, and authorized public keys.
    Status,
    /// Stop and disable background `orbit relay`.
    Down,
}

/// Strictly validate a host public key using `orbit_crypto::decode_key_32` before persisting
/// to `relay.json`. Rejects empty strings, whitespace-containing values, or malformed base64/lengths.
pub fn validate_relay_pubkey(raw: &str) -> anyhow::Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        anyhow::bail!("host public key cannot be empty");
    }
    orbit_crypto::decode_key_32(trimmed).map_err(|err| {
        anyhow::anyhow!(
            "invalid host public key `{trimmed}`: {err} (expected a 32-byte base64 public key from `orbit doctor` or `orbit pair`)"
        )
    })?;
    Ok(trimmed.to_string())
}

pub fn validate_relay_pubkeys(
    keys: impl IntoIterator<Item = String>,
) -> anyhow::Result<Vec<String>> {
    let mut validated = Vec::new();
    for k in keys {
        let clean = validate_relay_pubkey(&k)?;
        if !validated.contains(&clean) {
            validated.push(clean);
        }
    }
    Ok(validated)
}

pub async fn cmd_relay(home_dir: PathBuf, json_mode: bool, args: RelayArgs) -> anyhow::Result<()> {
    let RelayArgs {
        serve_web,
        listen,
        allow_pubkeys,
        action,
    } = args;
    if action.is_some() {
        anyhow::ensure!(
            serve_web.is_none(),
            "--serve-web is only supported when running `orbit relay` in the foreground"
        );
    }

    match action {
        None => {
            let persisted = RelayPersistedConfig::load_strict(&home_dir)?.unwrap_or_default();
            let effective_listen = listen.unwrap_or(persisted.listen_addr);
            let allowed: HashSet<String> = if allow_pubkeys.is_empty() {
                persisted
                    .allowed_pubkeys
                    .into_iter()
                    .filter(|k| !k.trim().is_empty())
                    .collect()
            } else {
                validate_relay_pubkeys(allow_pubkeys)?.into_iter().collect()
            };
            run_relay_with_options(
                RelayConfig {
                    listen_addr: effective_listen,
                    allowed_pubkeys: Arc::new(allowed),
                    fleet_token: persisted.fleet_token.clone(),
                },
                serve_web.map(web_assets::router).transpose()?,
                Some(home_dir),
                orbit_daemon::wait_daemon_shutdown_signal(),
            )
            .await?;
        }
        Some(RelayAction::Up {
            port,
            listen: sub_listen,
            allow_pubkeys: sub_keys,
            replace_allowlist,
            public_url,
            fleet_token_stdin,
        }) => {
            let validated_keys = validate_relay_pubkeys(allow_pubkeys.into_iter().chain(sub_keys))?;
            let mut persisted = RelayPersistedConfig::load_strict(&home_dir)?.unwrap_or_default();
            if fleet_token_stdin {
                let mut raw = String::new();
                std::io::stdin().read_to_string(&mut raw)?;
                let tok = raw
                    .lines()
                    .next()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| {
                        anyhow::anyhow!("--fleet-token-stdin expected non-empty token on stdin")
                    })?
                    .to_string();
                persisted.fleet_token = Some(tok);
            }
            if let Some(l) = sub_listen.or(listen) {
                persisted.listen_addr = l;
            } else if let Some(p) = port {
                persisted.listen_addr = SocketAddr::from(([0, 0, 0, 0], p));
            }
            if replace_allowlist {
                persisted.allowed_pubkeys.clear();
            }
            for k in validated_keys {
                if !persisted.allowed_pubkeys.contains(&k) {
                    persisted.allowed_pubkeys.push(k);
                }
            }
            persisted.save(&home_dir)?;

            let bound_port = persisted.listen_addr.port();
            let mgr =
                install_and_start_service(ServiceRole::Relay, &home_dir, bound_port, None).await?;

            let advertised_url = match public_url {
                Some(u) => normalize_relay_url(&u)?,
                None => {
                    let host_part = detect_public_ipv4()
                        .await
                        .unwrap_or_else(|| "<YOUR_SERVER_IP>".to_string());
                    format!("ws://{host_part}:{bound_port}")
                }
            };

            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "manager": mgr,
                        "listen_addr": persisted.listen_addr.to_string(),
                        "relay_url": advertised_url,
                        "allowed_pubkeys_count": persisted.allowed_pubkeys.len(),
                        "fleet_token_configured": persisted.fleet_token.is_some(),
                    }))?
                );
            } else {
                println!("[✓] Orbit Zero-Knowledge E2EE Relay running in background via {mgr}!");
                println!("    Listen      : {}", persisted.listen_addr);
                if persisted.allowed_pubkeys.is_empty() {
                    println!(
                        "    Allowlist   : (open — run `orbit relay allow <PUBKEY>` to lock strictly to your hosts)"
                    );
                } else {
                    println!(
                        "    Allowlist   : {} authorized host pubkey(s) (HTTP 403 to everyone else)",
                        persisted.allowed_pubkeys.len()
                    );
                }
                println!("    Relay URL   : {advertised_url}");
                println!(
                    "\nNext step — run this on each machine (workstation / Mac mini) to attach:"
                );
                println!("  orbit use-relay {advertised_url}");
                println!(
                    "\n(Tip: Make sure inbound TCP port {bound_port} is open in your cloud firewall / AWS Security Group)"
                );
            }
        }
        Some(RelayAction::Allow { pubkeys }) => {
            // Validate ALL pubkeys strictly BEFORE loading/mutating `relay.json`.
            let validated_keys = validate_relay_pubkeys(pubkeys)?;
            let mut persisted = RelayPersistedConfig::load_strict(&home_dir)?.unwrap_or_default();
            let mut added = 0usize;
            for k in validated_keys {
                if !persisted.allowed_pubkeys.contains(&k) {
                    persisted.allowed_pubkeys.push(k);
                    added += 1;
                }
            }
            persisted.save(&home_dir)?;

            // NEVER start a stopped relay on `orbit relay allow`!
            // If the relay IS running, live-reload via SIGHUP (zero dropped E2EE sessions).
            let running = check_local_health_addr(persisted.listen_addr).await;
            let (reloaded, reload_method): (bool, Option<String>) = if running {
                if let Some(method) = reload_relay_live_sighup(&home_dir) {
                    (true, Some(method))
                } else {
                    #[cfg(windows)]
                    {
                        let mgr = install_and_start_service(
                            ServiceRole::Relay,
                            &home_dir,
                            persisted.listen_addr.port(),
                            None,
                        )
                        .await?;
                        (true, Some(mgr))
                    }
                    #[cfg(not(windows))]
                    {
                        (false, None)
                    }
                }
            } else {
                (false, None)
            };

            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "added": added,
                        "total": persisted.allowed_pubkeys.len(),
                        "relay_running": running,
                        "reloaded": reloaded,
                        "reload_method": reload_method,
                    }))?
                );
            } else if !running {
                println!(
                    "[✓] Authorized {added} new key(s) ({} total in allowlist). Relay is currently stopped — run `orbit relay up` to start it.",
                    persisted.allowed_pubkeys.len()
                );
            } else if let Some(method) = reload_method {
                println!(
                    "[✓] Authorized {added} new key(s) ({} total in allowlist) and live-reloaded Relay via {method} (zero dropped sessions).",
                    persisted.allowed_pubkeys.len()
                );
            } else {
                println!(
                    "[✓] Authorized {added} new key(s) ({} total in allowlist). Active Relay detected on {} (send SIGHUP to reload if managed externally).",
                    persisted.allowed_pubkeys.len(),
                    persisted.listen_addr
                );
            }
        }
        Some(RelayAction::Status) => {
            let persisted = RelayPersistedConfig::load_strict(&home_dir)?.unwrap_or_default();
            let healthy = check_local_health_addr(persisted.listen_addr).await;
            let quick_status = quick_tunnel::public_status(&home_dir, persisted.listen_addr).await;
            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "quick_tunnel_public_healthy": quick_status,
                        "running": healthy,
                        "status": if healthy { "running" } else { "stopped" },
                        "listen_addr": persisted.listen_addr.to_string(),
                        "fleet_token_configured": persisted.fleet_token.is_some(),
                        "allowed_pubkeys": persisted.allowed_pubkeys,
                    }))?
                );
            } else {
                println!(
                    "Orbit Relay  : {}",
                    if healthy { "RUNNING" } else { "STOPPED" }
                );
                println!("Listen Addr  : {}", persisted.listen_addr);
                if let Some(public) = quick_status {
                    println!(
                        "Quick Tunnel : {}",
                        if public {
                            "PUBLIC ROUTE VERIFIED"
                        } else {
                            "PUBLIC ROUTE UNAVAILABLE"
                        }
                    );
                }
                if persisted.fleet_token.is_some() {
                    println!("Fleet Token  : configured (zero-config fleet admission enabled)");
                }
                println!("Allowed Keys : {}", persisted.allowed_pubkeys.len());
                for k in &persisted.allowed_pubkeys {
                    println!("  - {k}");
                }
            }
        }
        Some(RelayAction::WatchQuickTunnel {
            cloudflared,
            port,
            no_attach_daemon,
        }) => {
            return quick_tunnel::run(&home_dir, &cloudflared, port, !no_attach_daemon).await;
        }
        Some(RelayAction::Tunnel {
            port,
            allow_pubkeys: sub_keys,
            hostname,
            tunnel_token_stdin,
            fleet_token_stdin,
            no_attach_daemon,
        }) => {
            let validated_keys = validate_relay_pubkeys(allow_pubkeys.into_iter().chain(sub_keys))?;
            let tunnel_token = if tunnel_token_stdin {
                let mut raw = String::new();
                std::io::stdin().read_to_string(&mut raw)?;
                let tok = raw
                    .lines()
                    .next()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "--tunnel-token-stdin expected non-empty Cloudflare token on stdin"
                        )
                    })?
                    .to_string();
                Some(tok)
            } else {
                None
            };
            let clean_hostname = hostname
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| {
                    s.trim_start_matches("https://")
                        .trim_start_matches("http://")
                        .trim_start_matches("wss://")
                        .trim_start_matches("ws://")
                        .trim_end_matches('/')
                        .to_string()
                });
            if clean_hostname.is_some() ^ tunnel_token.is_some() {
                anyhow::bail!(
                    "--hostname and --tunnel-token-stdin must be supplied together for a Named Cloudflare Tunnel"
                );
            }

            let cf_bin = ensure_cloudflared_binary().await?;
            let version = tokio::time::timeout(
                Duration::from_secs(10),
                tokio::process::Command::new(&cf_bin)
                    .arg("--version")
                    .kill_on_drop(true)
                    .output(),
            )
            .await??;
            anyhow::ensure!(version.status.success(), "cloudflared --version failed");
            let mut persisted = RelayPersistedConfig::load_strict(&home_dir)?.unwrap_or_default();
            let fleet_token = if fleet_token_stdin {
                let mut input = String::new();
                std::io::stdin().take(1024).read_to_string(&mut input)?;
                input.trim().to_owned()
            } else if let Some(token) = persisted.fleet_token.clone() {
                token
            } else {
                orbit_client_core::desktop_ops::load_or_create_fleet_relay_token(&home_dir)
                    .map_err(|e| anyhow::anyhow!(e))?
            };
            if clean_hostname.is_none() {
                anyhow::ensure!(
                    relay_recovery::valid_token(&fleet_token),
                    "invalid Quick Tunnel fleet token"
                );
            }
            persisted.listen_addr = SocketAddr::from(([127, 0, 0, 1], port));
            persisted.fleet_token = Some(fleet_token.clone());
            if let Some((_, local_pk)) = read_local_host_identity(&home_dir)
                && !persisted.allowed_pubkeys.contains(&local_pk)
            {
                persisted.allowed_pubkeys.push(local_pk);
            }
            for k in validated_keys {
                if !persisted.allowed_pubkeys.contains(&k) {
                    persisted.allowed_pubkeys.push(k);
                }
            }
            persisted.save(&home_dir)?;

            let mgr = install_and_start_service(ServiceRole::Relay, &home_dir, port, None).await?;
            let tunnel_mgr = start_cloudflare_tunnel_service(
                &home_dir,
                &cf_bin,
                port,
                clean_hostname.as_deref(),
                tunnel_token.as_deref(),
                no_attach_daemon,
            )?;
            let cf_host = if let Some(host) = clean_hostname {
                host
            } else {
                wait_for_trycloudflare_host(&home_dir.join(quick_tunnel::READY_FILE)).await?
            };
            let canonical_url = format!("wss://{cf_host}?ft={fleet_token}");

            let mut attached_local = false;
            if !no_attach_daemon && let Some((hid, _)) = read_local_host_identity(&home_dir) {
                let mut d_cfg = DaemonPersistedConfig::load(&home_dir);
                d_cfg.relay_url = Some(canonical_url.clone());
                if d_cfg.save(&home_dir).is_ok() {
                    attached_local = true;
                    let live_port = find_live_daemon_port_for_host(
                        &hid,
                        d_cfg
                            .listen_addr
                            .unwrap_or_else(default_daemon_listen)
                            .port(),
                    )
                    .await;
                    if probe_daemon_port(live_port, &hid).await == PortOwnership::Mine {
                        let ws_url = format!("ws://127.0.0.1:{live_port}/ws");
                        if let Ok(client) = OrbitClient::connect(&home_dir, &ws_url, false).await {
                            let req_id = Uuid::new_v4();
                            let _ = client
                                .rpc(
                                    req_id,
                                    WireMessage::ConfigureHostRelay {
                                        request_id: req_id,
                                        relay_url: Some(canonical_url.clone()),
                                    },
                                    Duration::from_secs(5),
                                )
                                .await;
                        } else {
                            let _ = install_and_start_service(
                                ServiceRole::Daemon,
                                &home_dir,
                                live_port,
                                Some(&hid),
                            )
                            .await;
                        }
                    }
                }
            }

            if json_mode {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "relay_manager": mgr,
                        "tunnel_manager": tunnel_mgr,
                        "local_listen_addr": persisted.listen_addr.to_string(),
                        "public_url": format!("https://{cf_host}"),
                        "attached_local_daemon": attached_local,
                    }))?
                );
            } else {
                println!(
                    "[✓] Orbit Zero-Port Cloudflare Tunnel Relay running ({mgr} + {tunnel_mgr})!"
                );
                println!("    Local Relay : {}", persisted.listen_addr);
                println!(
                    "    Public URL  : https://{cf_host} (zero inbound firewall ports needed)"
                );
                if attached_local {
                    println!("    Local Daemon: attached and reloaded cleanly");
                }
                println!(
                    "    Share via Orbit pairing or encrypted sync. Keep the fleet token private."
                );
            }
        }
        Some(RelayAction::Down) => {
            stop_cloudflare_tunnel_service(&home_dir)?;
            stop_service(ServiceRole::Relay, &home_dir)?;
            print_out(
                json_mode,
                &serde_json::json!({ "ok": true, "stopped": true }),
                "[✓] Orbit Relay stopped.",
            )?;
        }
    }
    Ok(())
}

// Some releases ship only an x64 build, supported by Windows on ARM emulation.
#[cfg(any(windows, test))]
fn cloudflared_windows_asset<'a>(
    assets: &'a [serde_json::Value],
    arch: &str,
) -> Option<&'a serde_json::Value> {
    [arch, "amd64"].into_iter().find_map(|a| {
        let name = format!("cloudflared-windows-{a}.exe");
        assets.iter().find(|item| item["name"] == name)
    })
}

async fn ensure_cloudflared_binary() -> anyhow::Result<PathBuf> {
    if let Some(path_os) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_os).filter(|d| d.is_absolute()) {
            #[cfg(windows)]
            let candidates = orbit_providers::windows_executable_candidates(
                &dir,
                "cloudflared",
                std::env::var("PATHEXT").ok().as_deref(),
            );
            #[cfg(not(windows))]
            let candidates = [dir.join("cloudflared")];
            if let Some(file) = candidates.into_iter().find(|p| p.is_file()) {
                return Ok(file);
            }
        }
    }
    let home = orbit_client_core::desktop_ops::resolve_user_home()
        .ok_or_else(|| anyhow::anyhow!("cannot resolve user home directory for cloudflared"))?;
    let bin_dir = home.join(".local/bin");
    std::fs::create_dir_all(&bin_dir)?;
    let target = bin_dir.join(format!("cloudflared{}", std::env::consts::EXE_SUFFIX));
    if target.is_file() {
        return Ok(target);
    }

    let arch = match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        other => anyhow::bail!("Unsupported architecture for auto-installing cloudflared: {other}"),
    };
    let os = std::env::consts::OS;
    let client = http_client()?;
    match os {
        #[cfg(windows)]
        "windows" => {
            use sha2::{Digest, Sha256};
            let release: serde_json::Value = client
                .get("https://api.github.com/repos/cloudflare/cloudflared/releases/latest")
                .timeout(Duration::from_secs(30))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            let assets = release["assets"]
                .as_array()
                .ok_or_else(|| anyhow::anyhow!("missing cloudflared release assets"))?;
            let asset = cloudflared_windows_asset(assets, arch)
                .ok_or_else(|| anyhow::anyhow!("no compatible cloudflared Windows asset"))?;
            let url = asset["browser_download_url"]
                .as_str()
                .filter(|url| {
                    url.starts_with("https://github.com/cloudflare/cloudflared/releases/download/")
                })
                .ok_or_else(|| anyhow::anyhow!("invalid cloudflared URL"))?;
            let bytes = client
                .get(url)
                .timeout(Duration::from_secs(90))
                .send()
                .await?
                .error_for_status()?
                .bytes()
                .await?;
            anyhow::ensure!(
                asset["digest"] == format!("sha256:{:x}", Sha256::digest(&bytes)),
                "cloudflared release checksum missing or invalid"
            );
            let temp = target.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
            std::fs::write(&temp, bytes)?;
            std::fs::rename(temp, &target)?;
            Ok(target)
        }
        "linux" => {
            let url = format!(
                "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-{arch}"
            );
            let bytes = client
                .get(&url)
                .timeout(Duration::from_secs(60))
                .send()
                .await?
                .error_for_status()?
                .bytes()
                .await?;
            std::fs::write(&target, &bytes)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o755))?;
            }
            Ok(target)
        }
        "macos" => {
            let url = format!(
                "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-{arch}.tgz"
            );
            let bytes = client
                .get(&url)
                .timeout(Duration::from_secs(60))
                .send()
                .await?
                .error_for_status()?
                .bytes()
                .await?;
            let tmp_tgz = bin_dir.join(format!("cloudflared-{}.tgz", std::process::id()));
            std::fs::write(&tmp_tgz, &bytes)?;
            let extract_ok = std::process::Command::new("tar")
                .args(["-xzf"])
                .arg(&tmp_tgz)
                .arg("-C")
                .arg(&bin_dir)
                .status()
                .is_ok_and(|s| s.success());
            let _ = std::fs::remove_file(&tmp_tgz);
            if !extract_ok || !target.is_file() {
                anyhow::bail!(
                    "Failed to extract cloudflared archive; install manually with `brew install cloudflared`"
                );
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o755))?;
            }
            Ok(target)
        }
        other => anyhow::bail!("Unsupported OS `{other}` for auto-installing cloudflared"),
    }
}

fn start_cloudflare_tunnel_service(
    home_dir: &Path,
    cf_bin: &Path,
    relay_port: u16,
    hostname: Option<&str>,
    tunnel_token: Option<&str>,
    no_attach_daemon: bool,
) -> anyhow::Result<&'static str> {
    std::fs::create_dir_all(home_dir)?;
    let env_path = home_dir.join("cloudflared-tunnel.env");
    let log_path = home_dir.join("cloudflared-tunnel.log");
    let quick = hostname.is_none();
    let pid_path = home_dir.join(if quick {
        quick_tunnel::PID_FILE
    } else {
        "cloudflared-tunnel.pid"
    });
    stop_pid_file_process(&home_dir.join(quick_tunnel::PID_FILE))?;
    stop_pid_file_process(&home_dir.join("cloudflared-tunnel.pid"))?;
    let _ = std::fs::remove_file(home_dir.join(quick_tunnel::READY_FILE));
    let _ = std::fs::write(&log_path, "");

    #[cfg(windows)]
    if env_path.exists() {
        std::fs::remove_file(&env_path)?;
    }
    #[cfg(not(windows))]
    if let Some(tok) = tunnel_token {
        std::fs::write(&env_path, format!("TUNNEL_TOKEN={tok}\n"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&env_path, std::fs::Permissions::from_mode(0o600))?;
        }
    } else if env_path.exists() {
        let _ = std::fs::remove_file(&env_path);
    }

    let mut cmd = if quick {
        let mut cmd = std::process::Command::new(crate::service::resolve_self_exe()?);
        cmd.arg("--home")
            .arg(home_dir)
            .args(["relay", "watch-quick-tunnel", "--cloudflared"])
            .arg(cf_bin)
            .arg("--port")
            .arg(relay_port.to_string());
        if no_attach_daemon {
            cmd.arg("--no-attach-daemon");
        }
        cmd
    } else {
        let mut cmd = std::process::Command::new(cf_bin);
        cmd.args(["tunnel", "--no-autoupdate", "--logfile"])
            .arg(&log_path)
            .arg("run");
        cmd
    };

    // Only write user-wide `~/.config/systemd/user/orbit-relay-tunnel.service` for the default
    // `~/.orbit` home — isolated `--home /tmp/...` runs MUST stay strictly confined to `home_dir`.
    if is_default_orbit_home(home_dir)
        && cfg!(target_os = "linux")
        && let Some(user_home) = orbit_client_core::desktop_ops::resolve_user_home()
        && std::process::Command::new("systemctl")
            .args(["--user", "status"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok()
    {
        let systemd_dir = user_home.join(".config/systemd/user");
        std::fs::create_dir_all(&systemd_dir)?;
        let env_line = if env_path.exists() {
            format!("EnvironmentFile={}\n", env_path.display())
        } else {
            String::new()
        };
        let exec_cmd = std::iter::once(cmd.get_program())
            .chain(cmd.get_args())
            .map(|arg| {
                let arg = arg
                    .to_str()
                    .ok_or_else(|| anyhow::anyhow!("non-UTF8 tunnel service path"))?;
                anyhow::ensure!(!arg.contains(['\r', '\n']), "invalid tunnel service path");
                Ok(format!(
                    "\"{}\"",
                    arg.replace('\\', "\\\\")
                        .replace('"', "\\\"")
                        .replace('%', "%%")
                        .replace('$', "$$")
                ))
            })
            .collect::<anyhow::Result<Vec<_>>>()?
            .join(" ");
        let unit = format!(
            "[Unit]\n\
             Description=Orbit Zero-Port Cloudflare Tunnel Relay\n\
             After=network-online.target\n\
             \n\
             [Service]\n\
             Type=simple\n\
             {env_line}\
             ExecStart={exec_cmd}\n\
             Restart=always\n\
             RestartSec=3\n\
             StandardOutput=append:{log}\n\
             StandardError=append:{log}\n\
             \n\
             [Install]\n\
             WantedBy=default.target\n",
            log = log_path.display()
        );
        std::fs::write(systemd_dir.join("orbit-relay-tunnel.service"), unit)?;
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .status();
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "enable", "orbit-relay-tunnel.service"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
        let ok = std::process::Command::new("systemctl")
            .args(["--user", "restart", "orbit-relay-tunnel.service"])
            .status()
            .is_ok_and(|s| s.success());
        if ok {
            return Ok("systemd --user");
        }
    }

    let out_file = std::fs::File::options()
        .create(true)
        .append(true)
        .open(&log_path)?;
    let err_file = out_file.try_clone()?;

    if let Some(tok) = tunnel_token {
        cmd.env("TUNNEL_TOKEN", tok);
    }
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::from(out_file))
        .stderr(std::process::Stdio::from(err_file));
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0000_0200 | 0x0800_0000);
    }
    let mut child = cmd.spawn()?;
    if let Err(e) = write_pid(&pid_path, child.id()) {
        let _ = child.kill();
        let _ = child.wait();
        return Err(e);
    }
    Ok("background process")
}

fn stop_cloudflare_tunnel_service(home_dir: &Path) -> anyhow::Result<()> {
    if is_default_orbit_home(home_dir)
        && cfg!(target_os = "linux")
        && std::process::Command::new("systemctl")
            .args(["--user", "status"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok()
    {
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "stop", "orbit-relay-tunnel.service"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "disable", "orbit-relay-tunnel.service"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
    stop_pid_file_process(&home_dir.join(quick_tunnel::PID_FILE))?;
    stop_pid_file_process(&home_dir.join("cloudflared-tunnel.pid"))?;
    let _ = std::fs::remove_file(home_dir.join(quick_tunnel::READY_FILE));
    Ok(())
}

async fn wait_for_trycloudflare_host(path: &Path) -> anyhow::Result<String> {
    for _ in 0..240 {
        if let Ok(host) = std::fs::read_to_string(path)
            && relay_recovery::valid_host(&host)
        {
            return Ok(host);
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    anyhow::bail!("Timed out verifying Cloudflare Quick Tunnel. Check cloudflared-tunnel.log")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_cloudflared_prefers_native_assets_and_falls_back_on_arm() {
        let amd = serde_json::json!({"name":"cloudflared-windows-amd64.exe"});
        let arm = serde_json::json!({"name":"cloudflared-windows-arm64.exe"});
        let assets = [amd.clone(), arm.clone()];
        assert_eq!(cloudflared_windows_asset(&assets, "arm64"), Some(&arm));
        assert_eq!(cloudflared_windows_asset(&assets, "amd64"), Some(&amd));
        assert_eq!(
            cloudflared_windows_asset(std::slice::from_ref(&amd), "arm64"),
            Some(&amd)
        );
        assert_eq!(cloudflared_windows_asset(&[arm], "amd64"), None);
    }

    #[test]
    fn validate_relay_pubkey_rejects_garbage_and_accepts_valid_32byte_key() {
        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");
        assert_eq!(
            validate_relay_pubkey(&kp.public_key_b64).expect("valid key"),
            kp.public_key_b64
        );
        assert!(validate_relay_pubkey("").is_err());
        assert!(validate_relay_pubkey("   ").is_err());
        assert!(validate_relay_pubkey("not-a-valid-pubkey!!!").is_err());
        assert!(validate_relay_pubkey("AAAA").is_err());
    }

    #[tokio::test]
    async fn relay_allow_rejects_invalid_pubkey_and_never_starts_stopped_relay() {
        let tmp = std::env::temp_dir().join(format!("orbit_relay_allow_test_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        // 1. Garbage pubkey rejected before touching relay.json
        let err = cmd_relay(
            tmp.clone(),
            true,
            RelayArgs {
                serve_web: None,
                listen: None,
                allow_pubkeys: Vec::new(),
                action: Some(RelayAction::Allow {
                    pubkeys: vec!["not-a-valid-pubkey!!!".into()],
                }),
            },
        )
        .await
        .expect_err("garbage pubkey must error");
        assert!(
            err.to_string().contains("invalid host public key"),
            "unexpected err: {err}"
        );
        assert!(
            !tmp.join("relay.json").exists(),
            "invalid pubkey must not create relay.json"
        );

        // 2. Valid pubkey persists to relay.json WITHOUT starting a stopped relay
        let free_listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind free");
        let free_addr = free_listener.local_addr().expect("addr");
        drop(free_listener);
        let initial = RelayPersistedConfig {
            listen_addr: free_addr,
            allowed_pubkeys: Vec::new(),
            fleet_token: None,
        };
        initial.save(&tmp).expect("save initial relay.json");

        let kp = orbit_crypto::HostIdentityKeypair::generate().expect("keygen");
        cmd_relay(
            tmp.clone(),
            true,
            RelayArgs {
                serve_web: None,
                listen: None,
                allow_pubkeys: Vec::new(),
                action: Some(RelayAction::Allow {
                    pubkeys: vec![kp.public_key_b64.clone()],
                }),
            },
        )
        .await
        .expect("valid allow on stopped relay succeeds");

        let saved = RelayPersistedConfig::load_strict(&tmp)
            .expect("load strict")
            .expect("some cfg");
        assert_eq!(saved.allowed_pubkeys, vec![kp.public_key_b64]);
        assert!(
            !tmp.join("relay.pid").exists(),
            "relay allow must NEVER start a stopped relay"
        );
        assert!(
            !check_local_health_addr(free_addr).await,
            "stopped relay must remain stopped"
        );

        // 3. Corrupt relay.json fails loudly via load_strict
        std::fs::write(tmp.join("relay.json"), "{corrupt json").expect("write corrupt");
        let corrupt_err = cmd_relay(
            tmp.clone(),
            true,
            RelayArgs {
                serve_web: None,
                listen: None,
                allow_pubkeys: Vec::new(),
                action: Some(RelayAction::Status),
            },
        )
        .await
        .expect_err("corrupt relay.json must fail loudly");
        assert!(
            corrupt_err
                .to_string()
                .contains("failed to parse relay config"),
            "unexpected err: {corrupt_err}"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
