//! Fleet overview, host pairing/configuration, projects, preferences, mesh, cloud sync, and update commands.

use std::collections::HashMap;
use std::sync::Arc;

use orbit_client_core::HostRouteMode;
use orbit_client_core::app_core::{
    ClientProjectView, FleetOverviewView, HostCardView, HostDetailView,
};
use orbit_client_core::cloud_sync::{
    CloudSyncDevicePollView, CloudSyncResultView, CloudSyncStatusView, GitHubDeviceFlowStartView,
};
use orbit_client_core::contract::FleetSidebarRequest;
use orbit_client_core::desktop_ops::{
    provision_cloudflare_tunnel_relay_over_ssh, provision_relay_over_ssh,
    upgrade_remote_daemon_over_ssh,
};
use orbit_client_core::sidebar::FleetSidebarView;
use orbit_protocol::{AgentProfile, ClientUiPreferencesPatch, ClientUiPreferencesView};
use tauri::{AppHandle, State, ipc::Channel};

use crate::DesktopAppState;
use crate::commands::{
    core_async, core_blocking, core_blocking_try, core_passthrough, run_blocking_try,
};
use crate::updater::{
    AppUpdateProgress, CURRENT_APP_VERSION, LocalDaemonSyncResult, ReleaseUpdateInfo,
    UpdateTransactionStatus, check_latest_release, ensure_bundled_sidecar_installed,
    get_last_update_status_impl, perform_one_click_update,
    sync_local_daemon as run_sync_local_daemon,
};

core_blocking! {
    get_fleet_overview() -> FleetOverviewView => |c| c.fleet_overview();
    get_fleet_sidebar(req: FleetSidebarRequest) -> FleetSidebarView => |c| c.fleet_sidebar_by_request(&req);
    get_host_detail(host_id: String) -> Option<HostDetailView> => |c| c.host_detail(&host_id);
    on_app_foreground() -> () => |c| c.on_app_foreground();
    on_app_background() -> () => |c| c.on_app_background();
    on_network_changed() -> () => |c| c.on_network_changed();
    get_ui_preferences() -> ClientUiPreferencesView => |c| c.ui_preferences();
    sync_fleet_connected_hosts(target_host_id: String) -> u32 => |c| c.sync_fleet_connected_hosts(&target_host_id);
    get_cloud_sync_status() -> CloudSyncStatusView => |c| c.cloud_sync_status();
    cloud_sync_generate_passphrase() -> String => |c| c.cloud_sync_generate_passphrase();
    cloud_sync_get_preferences() -> HashMap<String, serde_json::Value> => |c| c.cloud_sync_get_preferences();
}

core_blocking_try! {
    pair_host(pairing_uri: String) -> HostCardView => |c| c.pair_host(&pairing_uri);
    export_host_pairing_uri(host_id: String) -> String => |c| c.export_host_pairing_uri(&host_id);
    pair_ssh_host(ssh_alias: String, remote_port: Option<u16>) -> HostCardView
        => |c| c.pair_ssh_host_blocking(&ssh_alias, remote_port);
    pair_local_host() -> HostCardView => |c| {
        if let Err(err) = ensure_bundled_sidecar_installed() {
            tracing::error!(
                error = %err,
                "Failed to install bundled orbit CLI sidecar into ~/.local/bin before pairing local host"
            );
            return Err(format!(
                "Failed to install local Orbit CLI runtime before connecting this machine: {err}"
            ));
        }
        c.pair_local_host_blocking().map_err(|e| e.to_string())
    };
    remove_host(host_id: String) -> () => |c| c.remove_host(&host_id);
    update_host_config(
        host_id: String,
        custom_name: Option<String>,
        route_mode: Option<HostRouteMode>,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
        custom_direct_endpoint: Option<String>,
        relay_url: Option<String>,
        reconnect: Option<bool>
    ) -> HostCardView => |c| c.update_host_config(
        &host_id,
        custom_name,
        route_mode,
        ssh_alias,
        remote_daemon_port,
        custom_direct_endpoint,
        relay_url,
        reconnect.unwrap_or(true),
    );
    set_host_mesh_participate(host_id: String, participate: bool) -> HostCardView
        => |c| c.set_host_mesh_participate(&host_id, participate);
    update_host_relay(host_id: String, relay_url: Option<String>) -> ()
        => |c| c.update_host_relay(&host_id, relay_url.as_deref());
    apply_relay_to_all_hosts(raw_relay_url: String) -> u32
        => |c| c.apply_relay_to_fleet(&raw_relay_url);
    upsert_project(
        project_id: Option<String>,
        host_id: String,
        name: String,
        directories: Vec<String>
    ) -> ClientProjectView => |c| c.upsert_project(project_id.as_deref(), &host_id, &name, directories);
    remove_project(project_id: String) -> () => |c| c.remove_project(&project_id);
    reorder_projects(ordered_keys: Vec<String>) -> Vec<String> => |c| c.reorder_projects(ordered_keys);
    update_ui_preferences(patch: ClientUiPreferencesPatch) -> ClientUiPreferencesView
        => |c| c.update_ui_preferences(patch);
    seed_ui_preferences(patch: ClientUiPreferencesPatch) -> ClientUiPreferencesView
        => |c| c.seed_ui_preferences_if_unset(patch);
    reorder_pinned_agents(ordered_keys: Vec<String>) -> Vec<String>
        => |c| c.reorder_pinned_agents(ordered_keys);
    cloud_sync_set_github_client_id(client_id: Option<String>) -> CloudSyncStatusView
        => |c| c.cloud_sync_set_github_client_id(client_id);
    cloud_sync_set_auto_sync(enabled: bool) -> CloudSyncStatusView
        => |c| c.cloud_sync_set_auto_sync(enabled);
    cloud_sync_start_github_device_flow(client_id_override: Option<String>) -> GitHubDeviceFlowStartView
        => |c| c.cloud_sync_start_github_device_flow(client_id_override);
    cloud_sync_poll_github_device_flow(device_code: String, client_id_override: Option<String>) -> CloudSyncDevicePollView
        => |c| c.cloud_sync_poll_github_device_flow(&device_code, client_id_override);
    cloud_sync_login_with_token(token: String) -> CloudSyncStatusView
        => |c| c.cloud_sync_login_with_token(&token);
    cloud_sync_unlock_with_passphrase(passphrase: String) -> CloudSyncResultView
        => |c| c.cloud_sync_unlock_with_passphrase(&passphrase);
    cloud_sync_now() -> CloudSyncResultView => |c| c.cloud_sync_now();
    cloud_sync_export_device_link_uri() -> String => |c| c.cloud_sync_export_device_link_uri();
    cloud_sync_import_device_link_uri(uri: String) -> CloudSyncResultView
        => |c| c.cloud_sync_import_device_link_uri(&uri);
    cloud_sync_enable_manual_passphrase(passphrase: String) -> CloudSyncStatusView
        => |c| c.cloud_sync_enable_manual_passphrase(&passphrase);
    cloud_sync_set_manual_passphrase_mode(require_manual: bool) -> CloudSyncStatusView
        => |c| c.cloud_sync_set_manual_passphrase_mode(require_manual);
    cloud_sync_logout(clear_local_hosts: bool) -> CloudSyncStatusView
        => |c| c.cloud_sync_logout(clear_local_hosts);
}

core_passthrough! {
    connect_host(host_id: String) => |c| c.reconnect_host_async(host_id);
    connect_all_hosts() => |c| c.connect_all_hosts();
    refresh_host(host_id: String) => |c| c.refresh_host(&host_id);
    refresh_quotas(host_id: String) => |c| c.refresh_quotas(&host_id);
    refresh_provider_models(host_id: String, force_refresh: bool)
        => |c| c.refresh_provider_models(&host_id, force_refresh);
    upsert_profile(host_id: String, profile: AgentProfile) => |c| c.upsert_profile(&host_id, profile);
    delete_profile(host_id: String, profile_id: String) => |c| c.delete_profile(&host_id, &profile_id);
    add_connected_host(host_id: String, label: Option<String>, pairing_uri: String)
        => |c| c.add_connected_host(&host_id, label, &pairing_uri);
    update_connected_host(host_id: String, registration_id: String, label: Option<String>, enabled: Option<bool>)
        => |c| c.update_connected_host(&host_id, &registration_id, label, enabled);
    remove_connected_host(host_id: String, registration_id: String)
        => |c| c.remove_connected_host(&host_id, &registration_id);
}

core_async! {
    upgrade_host_daemon_over_wire(host_id: String, target_version: Option<String>) -> String
        => |c| c.upgrade_host_daemon_over_wire(&host_id, target_version);
}

#[tauri::command]
pub async fn upgrade_remote_daemon(
    state: State<'_, DesktopAppState>,
    host_id: String,
    ssh_alias: String,
    remote_port: Option<u16>,
) -> Result<String, String> {
    let core = Arc::clone(&state.core);
    run_blocking_try(
        "upgrade_remote_daemon",
        move || -> Result<String, String> {
            let alias_copy = ssh_alias.clone();
            let (ver, maybe_uri) = upgrade_remote_daemon_over_ssh(&ssh_alias, remote_port)?;
            if let Some(uri) = maybe_uri {
                let _ = core.pair_host(&uri);
                let _ = core.update_host_config(
                    &host_id,
                    None,
                    None,
                    Some(alias_copy),
                    None,
                    None,
                    None,
                    true,
                );
            } else {
                core.connect_host_async(host_id);
            }
            Ok(ver)
        },
    )
    .await
}

#[tauri::command]
pub async fn provision_ssh_relay(
    state: State<'_, DesktopAppState>,
    target_host_id: String,
    ssh_alias: String,
    fallback_hostname: String,
    relay_port: u16,
    apply_to_all_hosts: Option<bool>,
) -> Result<String, String> {
    let core = Arc::clone(&state.core);
    run_blocking_try("provision_ssh_relay", move || -> Result<String, String> {
        let pubkeys: Vec<String> = core
            .fleet_overview()
            .hosts
            .into_iter()
            .map(|h| h.daemon_pubkey_b64)
            .collect();
        let relay_url =
            provision_relay_over_ssh(&ssh_alias, &fallback_hostname, relay_port, &pubkeys)?;
        if apply_to_all_hosts.unwrap_or(true) {
            let _ = core
                .apply_relay_to_fleet(&relay_url)
                .map_err(|e| e.to_string())?;
        } else {
            core.update_host_relay(&target_host_id, Some(&relay_url))
                .map_err(|e| e.to_string())?;
        }
        Ok(relay_url)
    })
    .await
}

#[tauri::command]
pub async fn provision_cloudflare_tunnel_relay(
    state: State<'_, DesktopAppState>,
    target_host_id: String,
    ssh_alias: String,
    relay_port: u16,
    public_hostname: Option<String>,
    tunnel_token: Option<String>,
    apply_to_all_hosts: Option<bool>,
) -> Result<String, String> {
    let core = Arc::clone(&state.core);
    run_blocking_try(
        "provision_cloudflare_tunnel_relay",
        move || -> Result<String, String> {
            let pubkeys: Vec<String> = core
                .fleet_overview()
                .hosts
                .into_iter()
                .map(|h| h.daemon_pubkey_b64)
                .collect();
            let relay_url = provision_cloudflare_tunnel_relay_over_ssh(
                &ssh_alias,
                relay_port,
                &pubkeys,
                public_hostname.as_deref(),
                tunnel_token.as_deref(),
            )?;
            if apply_to_all_hosts.unwrap_or(true) {
                let _ = core
                    .apply_relay_to_fleet(&relay_url)
                    .map_err(|e| e.to_string())?;
            } else {
                core.update_host_relay(&target_host_id, Some(&relay_url))
                    .map_err(|e| e.to_string())?;
            }
            Ok(relay_url)
        },
    )
    .await
}

#[tauri::command]
pub fn get_app_version() -> &'static str {
    CURRENT_APP_VERSION
}

#[tauri::command]
pub async fn check_app_update() -> Result<ReleaseUpdateInfo, String> {
    check_latest_release().await
}

#[tauri::command]
pub async fn perform_app_self_update(
    app: AppHandle,
    target_tag: Option<String>,
    on_progress: Channel<AppUpdateProgress>,
) -> Result<(), String> {
    perform_one_click_update(&app, target_tag, on_progress).await
}

#[tauri::command]
pub fn get_last_update_status() -> Result<Option<UpdateTransactionStatus>, String> {
    get_last_update_status_impl()
}

#[tauri::command]
pub async fn sync_local_daemon(
    state: State<'_, DesktopAppState>,
    host_id: Option<String>,
    force: Option<bool>,
) -> Result<LocalDaemonSyncResult, String> {
    let result = run_sync_local_daemon(force.unwrap_or(false)).await?;
    if result.status != "skipped_dev"
        && let Some(hid) = host_id
    {
        state.core.connect_host_async(hid.clone());
        state.core.refresh_host(&hid);
    }
    Ok(result)
}
