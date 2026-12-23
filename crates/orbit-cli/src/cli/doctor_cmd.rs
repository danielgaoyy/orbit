//! Host diagnostics (`doctor`), provider quotas (`quotas`), and PR Patrol (`review-pr`).

use std::collections::BTreeSet;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use orbit_daemon::{DaemonPersistedConfig, DaemonRuntime};
use orbit_protocol::WireMessage;
use orbit_providers::{
    discover_installed_providers, probe_all_provider_quotas, resolve_login_shell_env_cached,
    set_snapshot_orbit_home, shell_snapshot_stats,
};
use orbit_relay_transport::redact_relay_url;
use orbit_store::OrbitStore;
use uuid::Uuid;

use crate::cli::connection::{OrbitClient, read_local_host_identity, resolve_local_hostname};
use crate::cli::output::print_out;
use crate::service::{
    PortOwnership, connectable_ip_for_bind, default_daemon_listen, find_live_daemon_addr_for_host,
    probe_daemon_addr,
};
use crate::ssh_config::discover_ssh_hosts;

#[derive(clap::Args)]
pub struct ReviewPrArgs {
    /// Repository directory to review.
    #[arg(long, default_value = ".")]
    pub cwd: PathBuf,
    /// Base git ref for diff review.
    #[arg(long)]
    pub base: Option<String>,
    /// Head git ref for diff review.
    #[arg(long)]
    pub head: Option<String>,
    /// GitHub pull request number to review.
    #[arg(long)]
    pub pr: Option<u64>,
    /// Submit verified findings as inline comments on this PR.
    #[arg(long, requires = "pr")]
    pub post: bool,
}

#[cfg(windows)]
fn windows_diagnostics<'a>(
    home: &Path,
    providers: impl Iterator<Item = (&'a str, &'a Path)>,
) -> serde_json::Value {
    use std::os::windows::process::CommandExt;
    fn registry(key: &str, value: &str) -> Option<String> {
        let mut cmd = std::process::Command::new(
            PathBuf::from(std::env::var_os("SystemRoot")?).join("System32/reg.exe"),
        );
        cmd.creation_flags(0x0800_0000).args(["query", key]);
        if value.is_empty() {
            cmd.arg("/s");
        } else {
            cmd.args(["/v", value]);
        }
        let out = cmd.output().ok()?;
        out.status
            .success()
            .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
    }
    let build = registry(
        r"HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion",
        "CurrentBuildNumber",
    )
    .and_then(|s| s.split_whitespace().last()?.parse::<u32>().ok());
    let long_paths = registry(
        r"HKLM\SYSTEM\CurrentControlSet\Control\FileSystem",
        "LongPathsEnabled",
    )
    .map(|s| s.trim_end().ends_with("0x1"));
    let webview = ["HKCU", "HKLM"].iter().any(|root| {
        [r"SOFTWARE", r"SOFTWARE\WOW6432Node"].iter().any(|base| {
            registry(&format!(r"{root}\{base}\Microsoft\EdgeUpdate\Clients"), "")
                .is_some_and(|s| s.to_ascii_lowercase().contains("webview2"))
        })
    });
    let supervisor = match std::fs::read_to_string(home.join("orbit-daemon.supervisor")).as_deref()
    {
        Ok("task") => "Task Scheduler (interactive)",
        Ok("scm") => "SCM (LocalService)",
        _ => "No recognized supervisor marker",
    };
    let cli = std::env::var_os("PATH").and_then(|p| {
        std::env::split_paths(&p)
            .map(|d| d.join("orbit.exe"))
            .find(|f| f.is_file())
    });
    let checks: serde_json::Map<String, serde_json::Value> = providers
        .map(|(name, path)| {
            use std::io::Read;
            let ext = path
                .extension()
                .unwrap_or_default()
                .to_string_lossy()
                .to_ascii_lowercase();
            let mut magic = [0; 2];
            let readable = std::fs::File::open(path)
                .and_then(|mut f| f.read_exact(&mut magic))
                .is_ok();
            let valid = readable
                && match ext.as_str() {
                    "exe" | "com" => magic == *b"MZ",
                    "cmd" | "bat" => {
                        std::env::var_os("ComSpec").is_some_and(|p| Path::new(&p).is_file())
                    }
                    _ => false,
                };
            (name.to_owned(), valid.into())
        })
        .collect();
    serde_json::json!({
        "supervisor":supervisor,"orbit_on_path":cli,"conpty_supported_by_build":build.map(|v|v>=17763),
        "webview2_registered":webview,"long_paths_enabled":long_paths,
        "provider_executable_format":checks,
        "sandbox":"Process isolation alone does not enforce filesystem or network restrictions. Check kernel_enforced for each sandbox."
    })
}

pub async fn cmd_doctor(
    home_dir: &Path,
    bundle: Option<PathBuf>,
    json_mode: bool,
) -> anyhow::Result<()> {
    // Non-blocking shell cache inspection: ONLY touch the on-disk snapshot directory when it
    // already exists so `orbit doctor` never stalls 3s on a blocking login-shell probe and
    // never creates directories inside an uninitialized `--home`.
    if home_dir.join("shell_snapshots").is_dir() {
        set_snapshot_orbit_home(home_dir);
        let _ = resolve_login_shell_env_cached();
    }
    let snap_stats = shell_snapshot_stats();

    let identity = read_local_host_identity(home_dir);
    let persisted = DaemonPersistedConfig::load(home_dir);
    let live_addr = orbit_daemon::read_live_daemon_addr(home_dir);
    let fallback_addr = live_addr
        .or(persisted.listen_addr)
        .unwrap_or_else(default_daemon_listen);

    let (active_addr, daemon_live) = match &identity {
        Some((hid, _)) => {
            let addr = find_live_daemon_addr_for_host(hid, fallback_addr).await;
            let live = probe_daemon_addr(addr, hid).await == PortOwnership::Mine;
            (addr, live)
        }
        None => (fallback_addr, false),
    };
    let active_port = active_addr.port();

    if let Some(path) = bundle {
        let diag_bundle = if daemon_live {
            let sock = SocketAddr::new(connectable_ip_for_bind(active_addr.ip()), active_port);
            let addr = format!("ws://{sock}/ws");
            let client = OrbitClient::connect(home_dir, &addr, false).await?;
            let id = Uuid::new_v4();
            match client
                .rpc(
                    id,
                    WireMessage::ExportDiagnosticBundle { request_id: id },
                    Duration::from_secs(60),
                )
                .await?
            {
                WireMessage::DiagnosticBundleReady { bundle, .. } => bundle,
                _ => anyhow::bail!("unexpected diagnostic bundle response"),
            }
        } else {
            let runtime = DaemonRuntime::bootstrap(home_dir).await?;
            orbit_daemon::diagnostics::bundle(&runtime).await?
        };
        orbit_daemon::diagnostics::write_private(&path, |f| {
            Ok(serde_json::to_writer_pretty(f, &diag_bundle)?)
        })?;
        print_out(
            json_mode,
            &serde_json::json!({
                "ok": true,
                "bundle_path": path.display().to_string(),
            }),
            &format!("Wrote diagnostics to {}", path.display()),
        )?;
        return Ok(());
    }

    let hostname = resolve_local_hostname();
    let side_needs_unshare_net = orbit_daemon::sandbox::Boundary::peek_policy(home_dir)
        .await
        .is_some();
    let scratch_candidate = home_dir.join("btw-scratch");
    let scratch_owned = scratch_candidate.is_dir().then_some(scratch_candidate);
    let (probe_res, side_probe_res) = tokio::join!(
        tokio::task::spawn_blocking(orbit_shim::probe_sandbox_support),
        tokio::task::spawn_blocking(move || {
            orbit_shim::sandbox::probe_side_sandbox_support_uncached(
                side_needs_unshare_net,
                scratch_owned.as_deref(),
            )
        }),
    );
    let probe = probe_res?;
    let side_probe = side_probe_res?;

    let effective_relay = persisted
        .relay_url
        .or_else(|| orbit_daemon::read_live_daemon_relay(home_dir));
    let redacted_relay = effective_relay.as_deref().map(redact_relay_url);
    let fleet_mesh_diag = inspect_local_fleet_mesh(home_dir);
    let providers = discover_installed_providers();
    let daemon_live_providers: Option<Vec<orbit_protocol::ProviderKind>> = if daemon_live {
        let sock = SocketAddr::new(connectable_ip_for_bind(active_addr.ip()), active_port);
        let addr = format!("ws://{sock}/ws");
        if let Ok(client) = OrbitClient::connect(home_dir, &addr, false).await {
            let cap_req = Uuid::new_v4();
            match client
                .rpc(
                    cap_req,
                    WireMessage::RefreshHostCapabilities {
                        request_id: cap_req,
                        force: false,
                    },
                    Duration::from_secs(5),
                )
                .await
            {
                Ok(WireMessage::HostCapabilitiesUpdated {
                    available_providers,
                    ..
                }) => Some(available_providers),
                _ => client.welcome_host().map(|h| h.available_providers.clone()),
            }
        } else {
            None
        }
    } else {
        None
    };
    let ssh_hosts = discover_ssh_hosts();

    #[cfg(windows)]
    let windows = windows_diagnostics(
        home_dir,
        providers
            .iter()
            .map(|p| (p.kind.display_name(), p.executable_path.as_path())),
    );
    let host_id = identity.as_ref().map(|(hid, _)| hid.as_str());
    let public_key = identity.as_ref().map(|(_, pk)| pk.as_str());

    if json_mode {
        let providers_json: Vec<serde_json::Value> = providers
            .iter()
            .map(|p| {
                serde_json::json!({
                    "kind": p.kind,
                    "name": p.kind.display_name(),
                    "executable_path": p.executable_path.display().to_string(),
                    "protocol_transport": p.protocol_transport,
                })
            })
            .collect();
        let ssh_json: Vec<serde_json::Value> = ssh_hosts
            .iter()
            .map(|h| {
                serde_json::json!({
                    "alias": h.alias,
                    "target": h.display_target(),
                })
            })
            .collect();
        let payload = serde_json::json!({
            "initialized": identity.is_some(),
            "host_id": host_id,
            "hostname": hostname,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "orbit_home": home_dir.display().to_string(),
            "public_key_b64": public_key,
            "daemon_running": daemon_live,
            "daemon_addr": active_addr.to_string(),
            "daemon_port": active_port,
            "relay_url": redacted_relay,
            "fleet_mesh": fleet_mesh_diag.as_ref().map(|d| serde_json::json!({
                "distinct_meshes": d.distinct_meshes,
                "connected_hosts": d.connected_hosts,
                "active_mesh_tokens": d.active_mesh_tokens,
                "retired_meshes": d.retired_meshes,
                "duplicate_mesh_warning": d.distinct_meshes > 1,
            })),
            "shell_cache": {
                "shell": snap_stats.shell,
                "warm": snap_stats.warm,
                "var_count": snap_stats.var_count,
                "age_secs": snap_stats.age_secs,
                "hits": snap_stats.hits,
                "misses": snap_stats.misses,
                "probe_errors": snap_stats.probe_errors,
            },
            "sandbox": {
                "backend": probe.backend,
                "available": probe.available,
                "kernel_enforced": probe.kernel_enforced,
            },
            "side_sandbox": {
                "backend": side_probe.backend,
                "tier": format!("{:?}", side_probe.tier),
                "kernel_enforced": side_probe.kernel_enforced,
            },
            "providers": providers_json,
            "daemon_providers": daemon_live_providers,
            "ssh_hosts": ssh_json,
        });
        #[cfg(windows)]
        let payload = {
            let mut report = payload;
            report["windows"] = windows;
            report
        };
        println!("{}", serde_json::to_string_pretty(&payload)?);
        return Ok(());
    }

    // Print the main header FIRST before all diagnostic lines!
    println!("=== Orbit Host Diagnostics ===");
    println!(
        "Host ID      : {}",
        host_id.unwrap_or("(not initialized — run `orbit daemon up`)")
    );
    println!("Hostname     : {hostname}");
    println!(
        "Platform     : {}/{}",
        std::env::consts::OS,
        std::env::consts::ARCH
    );
    println!("Orbit Home   : {}", home_dir.display());
    println!(
        "Public Key   : {}",
        public_key.unwrap_or("(not initialized)")
    );
    println!(
        "Daemon State : {} (port {})",
        if daemon_live {
            "running"
        } else {
            "stopped (run `orbit daemon up`)"
        },
        active_port
    );
    match &redacted_relay {
        Some(r) => println!("Relay Route  : {r} (Noise NK E2EE)"),
        None if active_addr.ip().is_loopback() => println!(
            "Relay Route  : (not configured — local loopback only; run `orbit use-relay <HOST:PORT>` for remote/mobile)"
        ),
        None => println!(
            "Relay Route  : (not configured — LAN/Tailscale only; run `orbit use-relay <HOST:PORT>`)"
        ),
    }
    if let Some(ref fm) = fleet_mesh_diag {
        let warn = if fm.distinct_meshes > 1 {
            " [!] multiple active meshes detected — restart daemon or run SyncMeshMembers to retire stale duplicates"
        } else {
            ""
        };
        println!(
            "Fleet Mesh   : {} mesh(es), {} connected host(s), {} active token(s), {} retired{}",
            fm.distinct_meshes, fm.connected_hosts, fm.active_mesh_tokens, fm.retired_meshes, warn
        );
    }
    if snap_stats.warm {
        println!(
            "Shell Cache  : {} ({} vars, age {}s, hits {}, misses {})",
            snap_stats.shell,
            snap_stats.var_count,
            snap_stats.age_secs.unwrap_or(0),
            snap_stats.hits,
            snap_stats.misses
        );
    } else {
        println!(
            "Shell Cache  : {} (cold, errors {}, hits {}, misses {})",
            snap_stats.shell, snap_stats.probe_errors, snap_stats.hits, snap_stats.misses
        );
    }
    println!(
        "Sandbox      : {} (available {}, kernel enforced {})",
        probe.backend, probe.available, probe.kernel_enforced
    );
    println!(
        "Side Sandbox : {} (tier {:?}, kernel enforced {})",
        side_probe.backend, side_probe.tier, side_probe.kernel_enforced
    );

    #[cfg(windows)]
    println!(
        "\nWindows diagnostics\n{}",
        serde_json::to_string_pretty(&windows)?
    );
    println!("\nDiscovered Coding Agent CLIs:");
    if providers.is_empty() {
        println!("  (none detected in PATH / ~/.local/bin / Orbit managed tools)");
        println!(
            "  Tip: install one with `orbit harness install claude_code` (or run `orbit harness list`)."
        );
    } else {
        for p in &providers {
            println!(
                "  [✓] {:<15} -> {} ({})",
                p.kind.display_name(),
                p.executable_path.display(),
                p.protocol_transport
            );
        }
    }
    if let Some(ref daemon_provs) = daemon_live_providers {
        let missing_in_daemon: Vec<&str> = providers
            .iter()
            .filter(|p| !daemon_provs.contains(&p.kind))
            .map(|p| p.kind.display_name())
            .collect();
        if !missing_in_daemon.is_empty() {
            println!(
                "\n[!] Notice: local shell detects {}, but the running daemon does not yet see them. Run `orbit harness refresh-models` or `orbit daemon restart`.",
                missing_in_daemon.join(", ")
            );
        }
    }
    if !ssh_hosts.is_empty() {
        println!("\nDiscovered SSH Config Servers (1-Command Auto-Deploy & Attach):");
        for h in &ssh_hosts {
            println!(
                "  orbit use-relay {:<14} # auto-deploys Relay on {}",
                h.alias,
                h.display_target()
            );
        }
    } else if let Some(pk) = public_key {
        println!("\nQuick Relay Setup (on your cloud VM / devbox):");
        println!("  orbit relay up --allow-pubkey {pk}");
    }
    Ok(())
}

struct FleetMeshDiag {
    distinct_meshes: usize,
    connected_hosts: usize,
    active_mesh_tokens: usize,
    retired_meshes: usize,
}

fn inspect_local_fleet_mesh(home_dir: &Path) -> Option<FleetMeshDiag> {
    // Only inspect an already-existing `orbit.db` so `orbit doctor` never creates files in an
    // uninitialized `--home`.
    let db_path = home_dir.join("orbit.db");
    if !db_path.is_file() {
        return None;
    }
    let store = OrbitStore::open(&db_path).ok()?;
    let now = chrono::Utc::now();
    let hosts = store.list_connected_hosts().ok()?;
    let active_tokens = store.list_active_mesh_tokens(now).ok()?;
    let retired = store.list_retired_meshes().ok().unwrap_or_default();
    let mut meshes: BTreeSet<String> = BTreeSet::new();
    for h in &hosts {
        meshes.insert(h.mesh_id.clone());
    }
    for t in &active_tokens {
        meshes.insert(t.mesh_id.clone());
    }
    Some(FleetMeshDiag {
        distinct_meshes: meshes.len(),
        connected_hosts: hosts.len(),
        active_mesh_tokens: active_tokens.len(),
        retired_meshes: retired.len(),
    })
}

pub async fn cmd_quotas(home_dir: &Path, json_mode: bool) -> anyhow::Result<()> {
    if home_dir.join("shell_snapshots").is_dir() {
        set_snapshot_orbit_home(home_dir);
    }
    if !json_mode {
        println!("Probing real-time quotas across installed providers...");
    }
    let snapshots = probe_all_provider_quotas().await;
    if json_mode {
        println!("{}", serde_json::to_string_pretty(&snapshots)?);
        return Ok(());
    }
    if snapshots.is_empty() {
        println!("No quota-enabled coding agent CLIs detected on this host.");
        println!(
            "Install one with `orbit harness install claude_code` (or `codex`) and sign in to view live usage quotas."
        );
        return Ok(());
    }
    for snap in snapshots {
        println!(
            "\n[{}] {}",
            snap.provider.display_name(),
            snap.account_label.as_deref().unwrap_or("")
        );
        if let Some(err) = snap.error {
            println!("  ! Notice: {err}");
        }
        for w in snap.windows {
            let reset_str = w
                .resets_at
                .map(|t| format!(" (resets {})", t.format("%Y-%m-%d %H:%M UTC")))
                .unwrap_or_default();
            println!(
                "  - {:<36}: {:>5.1}% used{}",
                w.label, w.used_percent, reset_str
            );
        }
        if let Some(cred) = snap.credits_remaining {
            println!("  - Credits Remaining                   : {cred:.1}");
        }
    }
    Ok(())
}

pub async fn cmd_review_pr(ctx: &crate::cli::CliCtx, args: ReviewPrArgs) -> anyhow::Result<()> {
    let ReviewPrArgs {
        cwd,
        base,
        head,
        pr,
        post,
    } = args;
    let home_dir = &ctx.home_dir;
    let server = ctx.server.as_str();
    let explicit_server = ctx.explicit_server.as_deref();
    let via_relay = ctx.via_relay;
    let json_mode = ctx.json;
    let report = if explicit_server.is_some() || via_relay {
        let client = OrbitClient::connect(home_dir, server, via_relay).await?;
        let id = Uuid::new_v4();
        let response = client
            .rpc(
                id,
                WireMessage::RunPrPatrol {
                    request_id: id,
                    cwd: cwd.display().to_string(),
                    base_ref: base,
                    head_ref: head,
                    pr_number: pr,
                    post_github_comments: post,
                },
                Duration::from_secs(130),
            )
            .await?;
        let WireMessage::PrPatrolCompleted { report, .. } = response else {
            anyhow::bail!("Unexpected PR Patrol response");
        };
        report
    } else {
        Box::new(
            orbit_daemon::pr_patrol::run(&cwd, base.as_deref(), head.as_deref(), pr, post).await?,
        )
    };
    if json_mode {
        println!("{}", serde_json::to_string_pretty(&report)?);
    } else {
        println!("{}", report.summary);
        for f in report.findings {
            println!(
                "[{:?}] {}:{} {}\n  {}",
                f.severity, f.file_path, f.start_line, f.title, f.suggested_fix
            );
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn windows_doctor_checks_marker_and_rejects_broken_provider() -> std::io::Result<()> {
        let home = tempfile::tempdir()?;
        let fake = home.path().join("fake.exe");
        std::fs::write(&fake, "not executable")?;
        for (marker, label) in [("scm", "SCM"), ("task", "Task Scheduler")] {
            std::fs::write(home.path().join("orbit-daemon.supervisor"), marker)?;
            let report = windows_diagnostics(home.path(), [("fake", fake.as_path())].into_iter());
            assert!(
                report["supervisor"]
                    .as_str()
                    .is_some_and(|s| s.starts_with(label))
            );
            assert_eq!(report["provider_executable_format"]["fake"], false);
        }
        Ok(())
    }

    #[tokio::test]
    async fn doctor_on_empty_home_is_fast_and_creates_no_files() {
        let tmp = std::env::temp_dir().join(format!("orbit_doc_ro_{}", Uuid::new_v4()));
        let before = shell_snapshot_stats();
        cmd_doctor(&tmp, None, true)
            .await
            .expect("doctor on empty home succeeds");
        let after = shell_snapshot_stats();
        assert!(
            !tmp.exists(),
            "orbit doctor must not create home directory or orbit.db"
        );
        assert_eq!(
            after.misses, before.misses,
            "orbit doctor must never trigger a blocking login-shell probe on an empty home"
        );
        assert_eq!(
            after.probe_errors, before.probe_errors,
            "orbit doctor must never trigger a blocking login-shell probe on an empty home"
        );
    }
}
