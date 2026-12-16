//! CLI subcommands for CLI harness updates, live model catalog refresh, and pulling the latest
//! recommended 10-role sub-agent routing configuration:
//! - `orbit harness list [--include-acp]`
//! - `orbit harness update [HARNESS_ID...] [--include-acp] [--no-refresh-models]`
//! - `orbit harness refresh-models`
//! - `orbit routing show | pull-recommended [--url <HTTPS_URL>] [--reset]`

use std::path::Path;
use std::time::Duration;

use clap::Subcommand;
use orbit_protocol::{
    CliHarnessStatus, CliHarnessUpdateReport, CliUpdateOutcomeStatus, ProviderModelCatalog,
    RecommendedRoutingSourceInfo, WireMessage,
};
use uuid::Uuid;

use crate::cli::connection::{OrbitClient, RemoteRpcError};

#[derive(Subcommand)]
pub enum HarnessAction {
    /// List installed coding agent CLI harnesses, detected versions, and safe update commands.
    List {
        /// Include other installed ACP Registry agents in addition to native CLIs and Hermes.
        #[arg(long)]
        include_acp: bool,
    },
    /// One-click update one or more installed CLI harnesses (omit IDs to update all updatable harnesses).
    Update {
        /// Optional harness IDs (e.g. `claude_code`, `codex`, `antigravity`, `hermes`, `acp:claude-acp`).
        harness_ids: Vec<String>,
        /// Include other updatable ACP Registry agents in addition to native CLIs and Hermes.
        #[arg(long)]
        include_acp: bool,
        /// Skip force-refreshing live provider model catalogs after updating.
        #[arg(long)]
        no_refresh_models: bool,
    },
    /// Force-probe live available models across all installed CLI harnesses and refresh caches.
    RefreshModels,
}

#[derive(Subcommand)]
pub enum RoutingAction {
    /// Inspect the active 10-role sub-agent routing table and recommended baseline source.
    Show,
    /// Pull the latest recommended 10-role sub-agent routing manifest from Orbit (or a custom HTTPS URL).
    PullRecommended {
        /// Optional custom HTTPS manifest URL override.
        #[arg(long)]
        url: Option<String>,
        /// Reset custom role overrides and Orchestrator/Executor pins back to the latest recommended baseline.
        #[arg(long)]
        reset: bool,
    },
}

async fn try_connect_daemon(
    home_dir: &Path,
    explicit_server: Option<&str>,
    resolved_server: &str,
    via_relay: bool,
) -> anyhow::Result<Option<OrbitClient>> {
    if explicit_server.is_none() && !home_dir.join("host-keypair.json").exists() {
        return Ok(None);
    }
    match OrbitClient::connect(home_dir, resolved_server, via_relay).await {
        Ok(client) => Ok(Some(client)),
        Err(err) => {
            if explicit_server.is_some() {
                Err(err)
            } else {
                Ok(None)
            }
        }
    }
}

async fn rpc_or_fallback_local(
    client: &OrbitClient,
    explicit_server: Option<&str>,
    req_id: Uuid,
    msg: WireMessage,
    timeout: Duration,
) -> anyhow::Result<Option<WireMessage>> {
    match client.rpc(req_id, msg, timeout).await {
        Ok(resp) => Ok(Some(resp)),
        Err(err) => {
            if explicit_server.is_some() {
                return Err(err);
            }
            if let Some(remote) = err.downcast_ref::<RemoteRpcError>() {
                if remote.code == "invalid_wire_message" {
                    return Ok(None);
                }
                return Err(err);
            }
            Ok(None)
        }
    }
}

fn print_harnesses(harnesses: &[CliHarnessStatus], json_mode: bool) -> anyhow::Result<()> {
    if json_mode {
        println!("{}", serde_json::to_string_pretty(harnesses)?);
        return Ok(());
    }
    let installed_count = harnesses.iter().filter(|h| h.installed).count();
    let updatable_count = harnesses.iter().filter(|h| h.can_update).count();
    println!(
        "CLI Harnesses ({installed_count} installed, {updatable_count} one-click updatable):\n"
    );
    for h in harnesses {
        let state = if h.installed { "installed" } else { "missing" };
        let ver = h
            .installed_version
            .as_deref()
            .map(|v| format!("v{v}"))
            .unwrap_or_else(|| "-".to_string());
        let cmd = h.update_command_preview.as_deref().unwrap_or("-");
        println!(
            "  {:<18} {:<10} {:<14} {:<16} {}",
            h.harness_id, state, ver, h.display_name, cmd
        );
    }
    Ok(())
}

fn print_update_report(report: &CliHarnessUpdateReport, json_mode: bool) -> anyhow::Result<()> {
    if json_mode {
        println!("{}", serde_json::to_string_pretty(report)?);
        return Ok(());
    }
    if report.results.is_empty() {
        println!("No updatable CLI harnesses found.");
        return Ok(());
    }
    for item in &report.results {
        let icon = match item.status {
            CliUpdateOutcomeStatus::Upgraded => "✓",
            CliUpdateOutcomeStatus::AlreadyUpToDate => "=",
            CliUpdateOutcomeStatus::Failed => "✗",
            CliUpdateOutcomeStatus::Unsupported | CliUpdateOutcomeStatus::SkippedNotInstalled => {
                "-"
            }
        };
        let detail = item
            .error
            .as_deref()
            .or(item.summary.as_deref())
            .unwrap_or("");
        println!(
            "  [{icon}] {:<18} {:<16} {detail}",
            item.harness_id, item.display_name
        );
    }
    println!(
        "\nSummary: {} upgraded, {} up-to-date, {} failed, {} skipped{}",
        report.upgraded_count,
        report.up_to_date_count,
        report.failed_count,
        report.skipped_count,
        if report.models_refreshed {
            " · model catalogs refreshed"
        } else {
            ""
        }
    );
    Ok(())
}

fn print_catalogs(catalogs: &[ProviderModelCatalog], json_mode: bool) -> anyhow::Result<()> {
    if json_mode {
        println!("{}", serde_json::to_string_pretty(catalogs)?);
        return Ok(());
    }
    let total_models: usize = catalogs.iter().map(|c| c.models.len()).sum();
    println!(
        "Refreshed {total_models} models across {} provider catalogs:",
        catalogs.len()
    );
    for cat in catalogs {
        println!(
            "  {:<16} {:>3} models (default: {})",
            cat.provider.display_name(),
            cat.models.len(),
            cat.configured_default_model.as_deref().unwrap_or("-")
        );
    }
    Ok(())
}

pub async fn cmd_harness(
    home_dir: &Path,
    explicit_server: Option<&str>,
    resolved_server: &str,
    via_relay: bool,
    json_mode: bool,
    action: HarnessAction,
) -> anyhow::Result<()> {
    let client = try_connect_daemon(home_dir, explicit_server, resolved_server, via_relay).await?;
    match action {
        HarnessAction::List { include_acp } => {
            if let Some(ref c) = client {
                let req_id = Uuid::new_v4();
                if let Some(WireMessage::CliHarnessesSnapshot { harnesses, .. }) =
                    rpc_or_fallback_local(
                        c,
                        explicit_server,
                        req_id,
                        WireMessage::ListCliHarnesses {
                            request_id: req_id,
                            include_acp,
                        },
                        Duration::from_secs(20),
                    )
                    .await?
                {
                    return print_harnesses(&harnesses, json_mode);
                }
            }
            let harnesses = orbit_providers::inspect_cli_harnesses(home_dir, include_acp).await;
            print_harnesses(&harnesses, json_mode)
        }
        HarnessAction::Update {
            harness_ids,
            include_acp,
            no_refresh_models,
        } => {
            let refresh_models = !no_refresh_models;
            if let Some(ref c) = client {
                let req_id = Uuid::new_v4();
                if let Some(WireMessage::CliHarnessesUpdated { report, .. }) =
                    rpc_or_fallback_local(
                        c,
                        explicit_server,
                        req_id,
                        WireMessage::UpdateCliHarnesses {
                            request_id: req_id,
                            harness_ids: harness_ids.clone(),
                            include_acp,
                            refresh_models,
                        },
                        Duration::from_secs(600),
                    )
                    .await?
                {
                    return print_update_report(&report, json_mode);
                }
            }
            let mut report =
                orbit_providers::update_cli_harnesses(home_dir, &harness_ids, include_acp).await;
            if refresh_models {
                let _ = orbit_providers::probe_all_provider_models_with_options(true).await;
                report.models_refreshed = true;
            }
            print_update_report(&report, json_mode)
        }
        HarnessAction::RefreshModels => {
            if let Some(ref c) = client {
                let req_id = Uuid::new_v4();
                if let Some(WireMessage::ProviderModelsSnapshot { catalogs, .. }) =
                    rpc_or_fallback_local(
                        c,
                        explicit_server,
                        req_id,
                        WireMessage::ListProviderModels {
                            request_id: req_id,
                            force_refresh: true,
                        },
                        Duration::from_secs(45),
                    )
                    .await?
                {
                    return print_catalogs(&catalogs, json_mode);
                }
            }
            let catalogs = orbit_providers::probe_all_provider_models_with_options(true).await;
            print_catalogs(&catalogs, json_mode)
        }
    }
}

fn print_routing_snapshot(
    recommended_source: Option<&RecommendedRoutingSourceInfo>,
    routes: &[orbit_protocol::EffectiveTaskRouteView],
    ready_provider_count: usize,
    distinct_family_count: usize,
    json_mode: bool,
    raw_json: serde_json::Value,
) -> anyhow::Result<()> {
    if json_mode {
        println!("{}", serde_json::to_string_pretty(&raw_json)?);
        return Ok(());
    }
    if let Some(src) = recommended_source {
        println!(
            "Recommended baseline: rev {} ({}{})",
            src.revision,
            src.source,
            src.fetched_at
                .as_deref()
                .map(|ts| format!(", fetched {ts}"))
                .unwrap_or_default()
        );
    }
    println!(
        "Ready providers: {ready_provider_count} · Distinct model families: {distinct_family_count}\n"
    );
    for route in routes {
        let prov = route
            .resolved_provider
            .map(|p| p.display_name())
            .unwrap_or("Parent");
        let model = route.resolved_model.as_deref().unwrap_or("default");
        let effort = route
            .effort
            .map(|e| format!("{e:?}").to_ascii_lowercase())
            .unwrap_or_else(|| "-".into());
        println!(
            "  {:<24} {:<14} {:<26} {}",
            route.role_label, prov, model, effort
        );
    }
    Ok(())
}

pub async fn cmd_routing(
    home_dir: &Path,
    explicit_server: Option<&str>,
    resolved_server: &str,
    via_relay: bool,
    json_mode: bool,
    action: RoutingAction,
) -> anyhow::Result<()> {
    let client = try_connect_daemon(home_dir, explicit_server, resolved_server, via_relay).await?;
    match action {
        RoutingAction::Show => {
            if let Some(ref c) = client {
                let req_id = Uuid::new_v4();
                if let Some(WireMessage::TaskRoutingPolicySnapshot {
                    policy,
                    effective_routes,
                    ready_provider_count,
                    distinct_family_count,
                    recommended_source,
                    ..
                }) = rpc_or_fallback_local(
                    c,
                    explicit_server,
                    req_id,
                    WireMessage::GetTaskRoutingPolicy { request_id: req_id },
                    Duration::from_secs(20),
                )
                .await?
                {
                    let raw = serde_json::json!({
                        "policy": policy,
                        "effective_routes": effective_routes,
                        "ready_provider_count": ready_provider_count,
                        "distinct_family_count": distinct_family_count,
                        "recommended_source": recommended_source,
                    });
                    return print_routing_snapshot(
                        recommended_source.as_deref(),
                        &effective_routes,
                        ready_provider_count,
                        distinct_family_count,
                        json_mode,
                        raw,
                    );
                }
            }
            let mgr = orbit_daemon::task_router::TaskRouterManager::open(home_dir);
            let readiness = orbit_providers::probe_local_provider_readiness();
            let catalogs = orbit_providers::fallback_all_provider_models().await;
            let (routes, ready, families) = mgr
                .effective_route_table(&readiness, &catalogs, &[], &[], None)
                .await;
            let src = mgr.recommended_source_info().await;
            let policy = mgr.get_policy().await;
            let raw = serde_json::json!({
                "policy": policy,
                "effective_routes": routes,
                "ready_provider_count": ready,
                "distinct_family_count": families,
                "recommended_source": src,
            });
            print_routing_snapshot(Some(&src), &routes, ready, families, json_mode, raw)
        }
        RoutingAction::PullRecommended { url, reset } => {
            if let Some(ref c) = client {
                let req_id = Uuid::new_v4();
                if let Some(WireMessage::TaskRoutingPolicySnapshot {
                    policy,
                    effective_routes,
                    ready_provider_count,
                    distinct_family_count,
                    recommended_source,
                    ..
                }) = rpc_or_fallback_local(
                    c,
                    explicit_server,
                    req_id,
                    WireMessage::RefreshRecommendedTaskRouting {
                        request_id: req_id,
                        source_url: url.clone(),
                        reset_custom_overrides: reset,
                    },
                    Duration::from_secs(30),
                )
                .await?
                {
                    let raw = serde_json::json!({
                        "policy": policy,
                        "effective_routes": effective_routes,
                        "ready_provider_count": ready_provider_count,
                        "distinct_family_count": distinct_family_count,
                        "recommended_source": recommended_source,
                    });
                    return print_routing_snapshot(
                        recommended_source.as_deref(),
                        &effective_routes,
                        ready_provider_count,
                        distinct_family_count,
                        json_mode,
                        raw,
                    );
                }
            }
            let mgr = orbit_daemon::task_router::TaskRouterManager::open(home_dir);
            let (policy, src) = mgr
                .refresh_recommended_from_remote(url, reset)
                .await
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let readiness = orbit_providers::probe_local_provider_readiness();
            let catalogs = orbit_providers::fallback_all_provider_models().await;
            let (routes, ready, families) = mgr
                .effective_route_table(&readiness, &catalogs, &[], &[], None)
                .await;
            let raw = serde_json::json!({
                "policy": policy,
                "effective_routes": routes,
                "ready_provider_count": ready,
                "distinct_family_count": families,
                "recommended_source": src,
            });
            print_routing_snapshot(Some(&src), &routes, ready, families, json_mode, raw)
        }
    }
}
