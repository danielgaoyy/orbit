//! Headless & Interactive CLI Cloud Sync (`orbit login`, `orbit sync`, `orbit logout`).
//!
//! Uses 1-click GitHub or Google OAuth via the Orbit Cloud Sync Worker (Cloudflare Workers + D1)
//! to synchronize Orbit hosts, projects, and settings through an Argon2id + AES-256-GCM
//! end-to-end encrypted vault.

use std::io::{IsTerminal, Read as _, Write};
use std::path::Path;
use std::time::Duration;

use orbit_client_core::cloud_sync::{
    AuthPollOutcome, CLOUD_SYNC_DEVICE_LINK_VERSION, CloudAuthProvider, CloudSyncDeviceLinkPayload,
    CloudSyncProviderKind, CloudVaultPayload, LocalHostSyncRecord, OrbitCloudClient,
    PersistedCloudSyncConfig, SyncedHostEntry, decode_device_link_uri,
    decrypt_remote_with_cached_key, delete_cli_sync_config, derived_key_from_auto_unlock,
    encode_device_link_uri, filter_shareable_endpoints, generate_sync_passphrase,
    is_legacy_ssh_relay_without_ft, load_cli_sync_config, load_fleet_network_from_store,
    normalize_cloud_sync_server_url, now_unix_ms, push_vault_payload_with_etag,
    save_cli_sync_config, save_fleet_network_to_store, save_sync_config_to_store,
    unlock_remote_vault_with_passphrase,
};
use orbit_client_core::desktop_ops::open_external_url;
use orbit_crypto::PairingOffer;
use orbit_daemon::{DaemonPersistedConfig, DaemonRuntime};
use orbit_protocol::WireMessage;
use orbit_relay_transport::redact_relay_url;
use orbit_store::{OrbitStore, StoredHostMeta, StoredHostProfile};
use uuid::Uuid;

use crate::cli::connection::{OrbitClient, advertised_direct_endpoints, read_local_host_identity};
use crate::service::{
    PortOwnership, default_daemon_listen, find_live_daemon_port_for_host, probe_daemon_port,
};

/// Secret-free JSON summary emitted by `orbit login --json` and `orbit sync --json`.
/// Never serializes `pairing_secret` or raw SSH relay credentials to routine stdout.
fn hosts_to_cli_json_views(hosts: &[SyncedHostEntry]) -> Vec<serde_json::Value> {
    hosts
        .iter()
        .map(|h| {
            serde_json::json!({
                "host_id": h.host_id,
                "hostname": h.hostname,
                "daemon_pubkey_b64": h.daemon_pubkey_b64,
                "direct_endpoints": h.direct_endpoints,
                "relay_url": h.relay_url.as_deref().map(redact_relay_url),
                "custom_name": h.custom_name,
                "ssh_alias": h.ssh_alias,
                "route_mode": h.route_mode,
                "remote_daemon_port": h.remote_daemon_port,
                "custom_direct_endpoint": h.custom_direct_endpoint,
                "os_arch": h.os_arch,
                "updated_at_ms": h.updated_at_ms,
            })
        })
        .collect()
}

fn open_cli_accessible_client_store(
    home_dir: &Path,
) -> Result<OrbitStore, orbit_store::StoreError> {
    let preferred = orbit_engine::resolve_client_db_path(home_dir);
    match OrbitStore::open(&preferred) {
        Ok(store) => Ok(store),
        Err(err) if err.is_master_key_required() => {
            // Keyed native GUI database (`macos-client.sqlite`) requires the app bundle's
            // Keychain master key; fall back cleanly to CLI-accessible `client-state.sqlite`
            // so headless `orbit login` / `orbit sync` keep working.
            OrbitStore::open(home_dir.join(orbit_engine::CLI_CLIENT_DB_FILENAME))
        }
        Err(err) => Err(err),
    }
}

#[derive(clap::Args)]
pub struct LoginArgs {
    /// Sign-in provider (`github` or `google`).
    #[arg(long, default_value = "github")]
    pub provider: String,
    /// Orbit Cloud Sync server URL (e.g. `https://orbit-cloud-sync.<subdomain>.workers.dev`).
    #[arg(long, env = "ORBIT_CLOUD_SYNC_URL")]
    pub server_url: Option<String>,
    /// Optional Sync Passphrase to unlock or initialize the encrypted Vault non-interactively.
    #[arg(long, env = "ORBIT_SYNC_PASSPHRASE")]
    pub passphrase: Option<String>,
    /// Import an `orbit://sync-login?v=2&p=...` Device Link URI from an existing Orbit device.
    #[arg(long, env = "ORBIT_DEVICE_LINK_URI")]
    pub device_link: Option<String>,
    /// Read an `orbit://sync-login?v=2&p=...` Device Link URI from stdin (recommended over passing secrets in argv).
    #[arg(long)]
    pub device_link_stdin: bool,
    /// Force a new browser sign-in even if a valid cached Orbit Cloud session already exists locally.
    #[arg(long)]
    pub reauth: bool,
    /// Require manual Sync Passphrase entry on new devices instead of Instant Unlock.
    #[arg(long)]
    pub manual_passphrase: bool,
    /// Skip registering this machine's local Orbit Daemon into the synced fleet.
    #[arg(long)]
    pub no_register_host: bool,
    /// Also wire all other synced hosts into this machine's local Daemon Connected Hosts mesh.
    #[arg(long)]
    pub mesh: bool,
}

#[derive(clap::Args)]
pub struct SyncArgs {
    /// Pull/merge without pushing this machine's local Daemon identity.
    #[arg(long)]
    pub no_register_host: bool,
    /// Also wire all other synced hosts into this machine's local Daemon Connected Hosts mesh.
    #[arg(long)]
    pub mesh: bool,
    /// Print an `orbit://sync-login?v=2&p=...` 1-scan Device Link URI for onboarding another phone/laptop.
    #[arg(long)]
    pub export_device_link: bool,
}

pub struct LoginOptions {
    pub provider: String,
    pub server_url: Option<String>,
    pub passphrase: Option<String>,
    pub device_link: Option<String>,
    pub device_link_stdin: bool,
    pub reauth: bool,
    pub manual_passphrase: bool,
    pub no_register_host: bool,
    pub sync_mesh: bool,
    pub json_mode: bool,
}

impl LoginOptions {
    pub fn from_args(args: LoginArgs, json_mode: bool) -> Self {
        Self {
            provider: args.provider,
            server_url: args.server_url,
            passphrase: args.passphrase,
            device_link: args.device_link,
            device_link_stdin: args.device_link_stdin,
            reauth: args.reauth,
            manual_passphrase: args.manual_passphrase,
            no_register_host: args.no_register_host,
            sync_mesh: args.mesh,
            json_mode,
        }
    }
}

pub struct SyncOptions {
    pub no_register_host: bool,
    pub sync_mesh: bool,
    pub export_device_link: bool,
    pub json_mode: bool,
}

impl SyncOptions {
    pub fn from_args(args: SyncArgs, json_mode: bool) -> Self {
        Self {
            no_register_host: args.no_register_host,
            sync_mesh: args.mesh,
            export_device_link: args.export_device_link,
            json_mode,
        }
    }
}

pub async fn cmd_login(home_dir: &Path, opts: LoginOptions) -> anyhow::Result<()> {
    let client = OrbitCloudClient::new();
    let mut cfg = load_combined_sync_config(home_dir);

    if let Some(ref raw_url) = opts.server_url {
        let trimmed = raw_url.trim();
        if !trimmed.is_empty() {
            cfg.server_url = Some(normalize_cloud_sync_server_url(trimmed)?);
        }
    }

    // Fast 1-Scan Device Link path: imports existing Orbit Cloud session + vault key directly.
    if opts.device_link_stdin
        || opts
            .device_link
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
    {
        let raw_uri = if opts.device_link_stdin {
            let mut buf = String::new();
            std::io::stdin().read_to_string(&mut buf)?;
            buf.trim().to_string()
        } else {
            opts.device_link
                .clone()
                .unwrap_or_default()
                .trim()
                .to_string()
        };
        let payload = decode_device_link_uri(&raw_uri)?;
        let base_url =
            client.resolve_base_url(payload.server_url.as_deref(), cfg.server_url.as_deref())?;
        let token = payload.session_token.trim().to_string();
        let user = client.verify_session(&base_url, &token).await?;
        let (remote_vault, remote_auto_key) = client
            .fetch_vault_and_auto_key(&base_url, &token, payload.key_b64.is_none())
            .await?;

        let account_changed = cfg.account_id.as_deref() != Some(user.id.as_str());
        if account_changed {
            cfg.clear_derived_key();
            cfg.last_etag = None;
            cfg.last_synced_at_ms = None;
            cfg.last_vault_revision = 0;
            cfg.remote_vault_exists = false;
        }
        cfg.provider = CloudSyncProviderKind::OrbitCloud;
        if let Some(ref url) = payload.server_url {
            cfg.server_url = Some(normalize_cloud_sync_server_url(url)?);
        }
        cfg.session_token = Some(token);
        cfg.auth_provider = Some(user.provider.as_str().to_string());
        cfg.account_id = Some(user.id.clone());
        cfg.account_login = Some(user.login.clone());
        cfg.account_name = user.name.clone();
        cfg.account_avatar_url = user.avatar_url.clone();
        cfg.last_error = None;
        cfg.last_error_kind = None;
        cfg.backoff_until_ms = None;
        if let Some(ref vault) = remote_vault {
            cfg.remote_vault_exists = true;
            if let Some(ref etag) = vault.etag {
                cfg.last_etag = Some(etag.clone());
            }
        }

        let key = if let Some(ref key_b64) = payload.key_b64 {
            let (salt, params) = if let Some(ref vault) = remote_vault {
                (vault.envelope.salt_b64.clone(), vault.envelope.kdf_params)
            } else {
                (
                    payload
                        .salt_b64
                        .clone()
                        .unwrap_or_else(orbit_crypto::generate_vault_salt_b64),
                    payload.kdf_params.unwrap_or_default(),
                )
            };
            orbit_crypto::DerivedVaultKey::from_b64(key_b64, salt, params)?
        } else if let Some(ref auto_key) = remote_auto_key {
            derived_key_from_auto_unlock(auto_key, remote_vault.as_ref())?
        } else {
            anyhow::bail!(
                "Device link URI has no vault key and no auto-unlock key exists; sign in and pass `--passphrase`."
            );
        };
        cfg.set_derived_key(&key);

        if let Some(ref relay_url) = payload.relay_url
            && let Ok(normalized) = orbit_relay_transport::normalize_relay_url(relay_url)
            && let Ok(store) = open_cli_accessible_client_store(home_dir)
        {
            let mut net = load_fleet_network_from_store(&store).unwrap_or_default();
            if !net.is_primary_relay_explicitly_cleared()
                && (net.primary_relay_url.is_none()
                    || (net
                        .primary_relay_url
                        .as_deref()
                        .is_some_and(is_legacy_ssh_relay_without_ft)
                        && !is_legacy_ssh_relay_without_ft(&normalized)))
            {
                net.primary_relay_url = Some(normalized.clone());
                net.primary_relay_cleared_at_ms = 0;
                net.relay_urls.retain(|u| u != &normalized);
                net.relay_urls.insert(0, normalized);
                net.relay_urls
                    .truncate(orbit_client_core::cloud_sync::MAX_SYNCED_RELAY_URLS);
                net.updated_at_ms = now_unix_ms();
                let _ = save_fleet_network_to_store(&store, &net);
            }
        }

        if !opts.json_mode {
            eprintln!(
                "[✓] Linked device to Orbit Cloud ({}) as {} in 1 step.",
                user.provider.as_str(),
                user.login
            );
        }

        let remote_payload = if let Some(ref vault) = remote_vault {
            Some(decrypt_remote_with_cached_key(&key, vault)?)
        } else {
            None
        };
        reconcile_cli_manual_passphrase_from_remote(&mut cfg, remote_payload.as_ref());
        let summary = execute_cli_sync(
            home_dir,
            &client,
            &base_url,
            &mut cfg,
            &key,
            remote_payload.as_ref(),
            CliSyncOptions {
                register_this_host: !opts.no_register_host,
                sync_mesh: opts.sync_mesh,
            },
        )
        .await?;

        if opts.json_mode {
            println!(
                "{}",
                serde_json::to_string_pretty(&serde_json::json!({
                    "status": "signed_in",
                    "auth_provider": cfg.auth_provider,
                    "account_login": cfg.account_login,
                    "registered_this_host": summary.registered_host_id,
                    "vault_revision": summary.vault_revision,
                    "hosts": hosts_to_cli_json_views(&summary.active_hosts),
                    "projects_count": summary.active_projects_count,
                    "mesh_registered": summary.mesh_registered,
                }))?
            );
        } else {
            print_sync_summary(&cfg, &summary);
        }
        return Ok(());
    }

    if opts.manual_passphrase {
        cfg.require_manual_passphrase = true;
        cfg.require_manual_passphrase_updated_at_ms = now_unix_ms();
    }

    let base_url =
        client.resolve_base_url(opts.server_url.as_deref(), cfg.server_url.as_deref())?;
    let auth_provider = CloudAuthProvider::parse(&opts.provider)?;

    // 1. Obtain Orbit Cloud session token (reuse valid local session unless `--reauth`,
    //    or run 1-click browser OAuth sign-in via the Cloudflare Worker)
    let (token, user) = if !opts.reauth
        && let Some((tok, u)) =
            try_reuse_local_cloud_session(&client, &base_url, home_dir, &cfg).await
    {
        if !opts.json_mode {
            eprintln!(
                "[✓] Reusing active Orbit Cloud session ({}) as {} (pass --reauth to re-authenticate)",
                u.provider.as_str(),
                u.login
            );
        }
        (tok, u)
    } else {
        run_interactive_browser_auth_flow(&client, &base_url, auth_provider).await?
    };

    let account_changed = cfg.account_id.as_deref() != Some(user.id.as_str());
    if account_changed {
        cfg.clear_derived_key();
        cfg.last_etag = None;
        cfg.last_synced_at_ms = None;
        cfg.last_vault_revision = 0;
        cfg.remote_vault_exists = false;
    }
    cfg.provider = CloudSyncProviderKind::OrbitCloud;
    cfg.session_token = Some(token.clone());
    cfg.auth_provider = Some(user.provider.as_str().to_string());
    cfg.account_id = Some(user.id.clone());
    cfg.account_login = Some(user.login.clone());
    cfg.account_name = user.name.clone();
    cfg.account_avatar_url = user.avatar_url.clone();
    cfg.last_error = None;
    cfg.last_error_kind = None;
    cfg.backoff_until_ms = None;
    let _ = save_cli_sync_config(home_dir, &cfg);

    let (remote_vault, remote_auto_key) = client
        .fetch_vault_and_auto_key(&base_url, &token, !cfg.require_manual_passphrase)
        .await?;
    if let Some(ref vault) = remote_vault {
        cfg.remote_vault_exists = true;
        if let Some(ref etag) = vault.etag {
            cfg.last_etag = Some(etag.clone());
        }
    } else {
        cfg.remote_vault_exists = false;
    }

    if !opts.json_mode {
        eprintln!(
            "[✓] Signed in to Orbit Cloud ({}) as {}{}",
            user.provider.as_str(),
            user.login,
            user.name
                .as_deref()
                .map(|n| format!(" ({n})"))
                .unwrap_or_default()
        );
    }

    // 2. Obtain master vault key via Instant Unlock by default, or passphrase if
    //    `--manual-passphrase` / `--passphrase` / passphrase-protected vault.
    let mut generated_recovery: Option<String> = None;
    let (key, unlocked_vault, remote_payload) = if let Some(p) = opts
        .passphrase
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        unlock_remote_vault_with_passphrase(&client, &base_url, &token, p).await?
    } else if !opts.manual_passphrase && !cfg.require_manual_passphrase {
        if let Some(ref auto_key) = remote_auto_key
            && let Ok(key) = derived_key_from_auto_unlock(auto_key, remote_vault.as_ref())
        {
            let remote_payload = if let Some(ref vault) = remote_vault {
                Some(decrypt_remote_with_cached_key(&key, vault)?)
            } else {
                None
            };
            (key, remote_vault.clone(), remote_payload)
        } else if remote_vault.is_none() {
            let key = cfg
                .derived_key()
                .unwrap_or_else(orbit_crypto::generate_random_vault_key);
            client.save_auto_unlock_key(&base_url, &token, &key).await?;
            (key, None, None)
        } else if let Some(ref vault) = remote_vault
            && let Some(cached) = cfg.derived_key()
            && cached.matches_envelope(&vault.envelope)
        {
            let remote_payload = Some(decrypt_remote_with_cached_key(&cached, vault)?);
            (cached, remote_vault.clone(), remote_payload)
        } else {
            let pass = if !std::io::stdin().is_terminal() {
                anyhow::bail!(
                    "Existing passphrase-protected Orbit Vault found; pass `--passphrase <PASSPHRASE>` (or `ORBIT_SYNC_PASSPHRASE`), or link from an unlocked device via `--device-link`."
                );
            } else {
                eprintln!("\nExisting passphrase-protected Orbit Cloud Vault found.");
                prompt_secret("Enter your Sync Passphrase to unlock: ")?
            };
            unlock_remote_vault_with_passphrase(&client, &base_url, &token, &pass).await?
        }
    } else {
        let passphrase = if remote_vault.is_some() {
            if !std::io::stdin().is_terminal() {
                anyhow::bail!(
                    "Existing encrypted Orbit Vault found; pass `--passphrase <PASSPHRASE>` (or `ORBIT_SYNC_PASSPHRASE`)."
                );
            }
            eprintln!("\nExisting encrypted Orbit Cloud Vault found.");
            prompt_secret("Enter your Sync Passphrase to unlock: ")?
        } else {
            if !std::io::stdin().is_terminal() {
                anyhow::bail!(
                    "Pass `--passphrase <PASSPHRASE>` (or `ORBIT_SYNC_PASSPHRASE`) to initialize your encrypted Orbit Vault."
                );
            }
            eprintln!("\nNo existing Orbit Cloud Vault found — creating a new E2EE vault.");
            let entered = prompt_secret(
                "Create Sync Passphrase (leave blank to auto-generate a Recovery Key): ",
            )?;
            if entered.trim().is_empty() {
                let rec = generate_sync_passphrase();
                generated_recovery = Some(rec.clone());
                rec
            } else {
                let confirm = prompt_secret("Confirm Sync Passphrase: ")?;
                if entered.trim() != confirm.trim() {
                    anyhow::bail!("Sync Passphrases did not match");
                }
                entered
            }
        };
        unlock_remote_vault_with_passphrase(&client, &base_url, &token, &passphrase).await?
    };

    cfg.set_derived_key(&key);
    if unlocked_vault.is_some() {
        cfg.remote_vault_exists = true;
    }
    if !opts.manual_passphrase {
        reconcile_cli_manual_passphrase_from_remote(&mut cfg, remote_payload.as_ref());
        ensure_cli_auto_unlock_key(
            &client,
            &base_url,
            &token,
            &cfg,
            &key,
            remote_vault.as_ref(),
            remote_auto_key.as_ref(),
        )
        .await;
    }

    let summary = execute_cli_sync(
        home_dir,
        &client,
        &base_url,
        &mut cfg,
        &key,
        remote_payload.as_ref(),
        CliSyncOptions {
            register_this_host: !opts.no_register_host,
            sync_mesh: opts.sync_mesh,
        },
    )
    .await?;

    if opts.json_mode {
        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "status": "signed_in",
                "auth_provider": cfg.auth_provider,
                "account_login": cfg.account_login,
                "recovery_passphrase": generated_recovery,
                "registered_this_host": summary.registered_host_id,
                "vault_revision": summary.vault_revision,
                "hosts": hosts_to_cli_json_views(&summary.active_hosts),
                "projects_count": summary.active_projects_count,
                "mesh_registered": summary.mesh_registered,
            }))?
        );
    } else {
        if let Some(ref rec) = generated_recovery {
            println!("\n╔══════════════════════════════════════════════════════════╗");
            println!("║  SAVE YOUR ORBIT SYNC RECOVERY KEY (shown once!)        ║");
            println!("║                                                          ║");
            println!("║    {rec:<50}    ║");
            println!("║                                                          ║");
            println!("║  Store it in your password manager to unlock new devices ║");
            println!("╚══════════════════════════════════════════════════════════╝");
        }
        print_sync_summary(&cfg, &summary);
    }

    Ok(())
}

pub async fn cmd_sync(home_dir: &Path, opts: SyncOptions) -> anyhow::Result<()> {
    let mut cfg = load_combined_sync_config(home_dir);
    let token = cfg
        .session_token
        .clone()
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| {
            anyhow::anyhow!("Not signed in to Orbit Cloud Sync. Run `orbit login` first.")
        })?;

    let client = OrbitCloudClient::new();
    let base_url = client.resolve_base_url(None, cfg.server_url.as_deref())?;
    let need_key_lookup = cfg.derived_key().is_none() && !cfg.require_manual_passphrase;
    let (remote_vault, remote_auto_key) = if !need_key_lookup {
        (client.fetch_vault(&base_url, &token).await?, None)
    } else {
        client
            .fetch_vault_and_auto_key(&base_url, &token, true)
            .await?
    };

    let key = if let Some(cached) = cfg.derived_key() {
        cached
    } else if !cfg.require_manual_passphrase
        && let Some(ref auto_key) = remote_auto_key
    {
        let derived = derived_key_from_auto_unlock(auto_key, remote_vault.as_ref())?;
        cfg.set_derived_key(&derived);
        derived
    } else {
        anyhow::bail!(
            "Orbit Cloud Vault is locked. Run `orbit login` to unlock with your Sync Passphrase."
        );
    };

    let remote_payload = if let Some(ref vault) = remote_vault {
        cfg.remote_vault_exists = true;
        if let Some(ref etag) = vault.etag {
            cfg.last_etag = Some(etag.clone());
        }
        Some(decrypt_remote_with_cached_key(&key, vault)?)
    } else {
        cfg.remote_vault_exists = false;
        None
    };

    reconcile_cli_manual_passphrase_from_remote(&mut cfg, remote_payload.as_ref());
    if !cfg.require_manual_passphrase && remote_auto_key.is_some() {
        ensure_cli_auto_unlock_key(
            &client,
            &base_url,
            &token,
            &cfg,
            &key,
            remote_vault.as_ref(),
            remote_auto_key.as_ref(),
        )
        .await;
    }

    let summary = execute_cli_sync(
        home_dir,
        &client,
        &base_url,
        &mut cfg,
        &key,
        remote_payload.as_ref(),
        CliSyncOptions {
            register_this_host: !opts.no_register_host,
            sync_mesh: opts.sync_mesh,
        },
    )
    .await?;

    let device_link_uri = if opts.export_device_link {
        let primary_relay_url = open_cli_accessible_client_store(home_dir)
            .ok()
            .and_then(|s| load_fleet_network_from_store(&s))
            .and_then(|n| n.primary_relay_url);
        Some(encode_device_link_uri(&CloudSyncDeviceLinkPayload {
            v: CLOUD_SYNC_DEVICE_LINK_VERSION,
            session_token: token,
            server_url: Some(base_url),
            key_b64: Some(key.key_b64().to_string()),
            salt_b64: Some(key.salt_b64),
            kdf_params: Some(key.kdf_params),
            auth_provider: cfg.auth_provider.clone(),
            account_login: cfg.account_login.clone(),
            relay_url: primary_relay_url,
        })?)
    } else {
        None
    };

    if opts.json_mode {
        let mut json = serde_json::json!({
            "status": "synced",
            "auth_provider": cfg.auth_provider,
            "account_login": cfg.account_login,
            "registered_this_host": summary.registered_host_id,
            "pushed_remote": summary.pushed_remote,
            "vault_revision": summary.vault_revision,
            "hosts": hosts_to_cli_json_views(&summary.active_hosts),
            "projects_count": summary.active_projects_count,
            "mesh_registered": summary.mesh_registered,
        });
        if let Some(ref uri) = device_link_uri
            && let Some(obj) = json.as_object_mut()
        {
            obj.insert(
                "device_link_uri".into(),
                serde_json::Value::String(uri.clone()),
            );
        }
        println!("{}", serde_json::to_string_pretty(&json)?);
    } else {
        print_sync_summary(&cfg, &summary);
        if let Some(ref uri) = device_link_uri {
            println!("\nDevice Link URI (1-scan mobile / CLI linking — keep secret):");
            println!("  {uri}");
        }
    }

    Ok(())
}

pub async fn cmd_logout(
    home_dir: &Path,
    clear_local_hosts: bool,
    json_mode: bool,
) -> anyhow::Result<()> {
    let prev_cli = load_combined_sync_config(home_dir);
    if let Some(tok) = prev_cli
        .session_token
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let client = OrbitCloudClient::new();
        if let Ok(base_url) = client.resolve_base_url(None, prev_cli.server_url.as_deref()) {
            let _ = client.logout_session(&base_url, tok, false).await;
        }
    }
    delete_cli_sync_config(home_dir)?;

    let desktop_db = orbit_engine::resolve_client_db_path(home_dir);
    if desktop_db.is_file() {
        match orbit_store::OrbitStore::open(&desktop_db) {
            Ok(store) => {
                let prev = orbit_client_core::cloud_sync::load_sync_config_from_store(&store);
                let cleared = PersistedCloudSyncConfig {
                    server_url: prev.server_url,
                    auto_sync_enabled: prev.auto_sync_enabled,
                    ..PersistedCloudSyncConfig::default()
                };
                let _ = save_sync_config_to_store(&store, &cleared);
                if clear_local_hosts {
                    for host in store.list_client_hosts().unwrap_or_default() {
                        let _ = store.delete_client_host(&host.host_id);
                    }
                }
            }
            Err(err) if err.is_master_key_required() => {
                if !json_mode {
                    eprintln!(
                        "Note: {} is protected by a platform master key; also sign out from the Orbit desktop app to clear its cached token.",
                        desktop_db.display()
                    );
                }
            }
            Err(_) => {}
        }
    }

    if json_mode {
        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "status": "signed_out",
                "cleared_local_hosts": clear_local_hosts,
            }))?
        );
    } else {
        println!("[✓] Signed out of Orbit Cloud Sync on this machine.");
        println!("    (Your encrypted cloud vault and other signed-in devices remain untouched.)");
    }
    Ok(())
}

fn reconcile_cli_manual_passphrase_from_remote(
    cfg: &mut PersistedCloudSyncConfig,
    remote_payload: Option<&CloudVaultPayload>,
) {
    if let Some(remote) = remote_payload
        && remote.require_manual_passphrase_updated_at_ms
            > cfg.require_manual_passphrase_updated_at_ms
    {
        cfg.require_manual_passphrase = remote.require_manual_passphrase;
        cfg.require_manual_passphrase_updated_at_ms =
            remote.require_manual_passphrase_updated_at_ms;
    }
}

async fn ensure_cli_auto_unlock_key(
    client: &OrbitCloudClient,
    base_url: &str,
    token: &str,
    cfg: &PersistedCloudSyncConfig,
    key: &orbit_crypto::DerivedVaultKey,
    remote_vault: Option<&orbit_client_core::cloud_sync::RemoteVault>,
    remote_auto_key: Option<&orbit_client_core::cloud_sync::AutoUnlockKeyEnvelope>,
) {
    if cfg.require_manual_passphrase {
        return;
    }
    if let Some(ak) = remote_auto_key {
        let matches = derived_key_from_auto_unlock(ak, remote_vault)
            .is_ok_and(|k| k.key_b64() == key.key_b64());
        if !matches && let Err(err) = client.save_auto_unlock_key(base_url, token, key).await {
            eprintln!("[!] Warning: failed to update stale auto-unlock key: {err}");
        }
    } else if let Err(err) = client.save_auto_unlock_key(base_url, token, key).await {
        eprintln!("[!] Warning: failed to publish auto-unlock key: {err}");
    }
}

struct CliSyncSummary {
    registered_host_id: Option<String>,
    pushed_remote: bool,
    vault_revision: u64,
    active_hosts: Vec<SyncedHostEntry>,
    active_projects_count: usize,
    mesh_registered: usize,
}

struct CliSyncOptions {
    register_this_host: bool,
    sync_mesh: bool,
}

async fn execute_cli_sync(
    home_dir: &Path,
    client: &OrbitCloudClient,
    base_url: &str,
    cfg: &mut PersistedCloudSyncConfig,
    key: &orbit_crypto::DerivedVaultKey,
    remote_payload: Option<&CloudVaultPayload>,
    sync_opts: CliSyncOptions,
) -> anyhow::Result<CliSyncSummary> {
    let token = cfg
        .session_token
        .clone()
        .ok_or_else(|| anyhow::anyhow!("missing Orbit Cloud session token"))?;
    let now_ms = now_unix_ms();

    // Load or create active CLI-accessible client SQLite store (`client-state.sqlite` or unkeyed
    // GUI store, falling back seamlessly to `client-state.sqlite` when `macos-client.sqlite` is
    // protected by a GUI-only Keychain master key).
    let store = open_cli_accessible_client_store(home_dir).map_err(anyhow::Error::from)?;

    let mut local_hosts_map: std::collections::HashMap<String, LocalHostSyncRecord> =
        std::collections::HashMap::new();
    let mut local_meta = orbit_client_core::cloud_sync::load_sync_meta_from_store(&store);
    let fallback_ts = if remote_payload.is_none() { now_ms } else { 1 };

    for h in store.list_client_hosts().unwrap_or_default() {
        let ts = local_meta
            .host_updated_at_ms
            .get(&h.host_id)
            .copied()
            .unwrap_or(fallback_ts);
        local_hosts_map.insert(
            h.host_id.clone(),
            LocalHostSyncRecord {
                profile: h,
                os_arch: None,
                updated_at_ms: ts,
            },
        );
    }

    // Optionally snapshot this machine's Orbit Daemon identity & active endpoints into the sync payload!
    let mut registered_host_id = None;
    let local_identity = read_local_host_identity(home_dir);
    let local_daemon_secret = orbit_daemon::read_pairing_secret(home_dir);
    if sync_opts.register_this_host {
        let local_rec =
            build_this_machine_sync_record(home_dir, now_ms, &local_hosts_map, remote_payload)
                .await?;
        registered_host_id = Some(local_rec.profile.host_id.clone());
        local_meta.record_host_mutated(&local_rec.profile.host_id, now_ms);
        local_hosts_map.insert(local_rec.profile.host_id.clone(), local_rec);
    } else if let (Some((local_hid, local_pub)), Some(local_secret)) =
        (local_identity.as_ref(), local_daemon_secret.as_ref())
        && let Some(existing) = local_hosts_map.get_mut(local_hid)
        && existing.profile.daemon_pubkey_b64 == *local_pub
    {
        let remote_secret_ts = remote_payload
            .and_then(|r| r.hosts.get(local_hid))
            .map(|r| r.pairing_secret_updated_at_ms)
            .unwrap_or(0);
        let remote_secret_differs = remote_payload
            .and_then(|r| r.hosts.get(local_hid))
            .is_some_and(|r| r.pairing_secret != *local_secret);
        if existing.profile.pairing_secret != *local_secret
            || (remote_secret_differs
                && existing.profile.meta.pairing_secret_updated_at_ms <= remote_secret_ts)
        {
            existing.profile.pairing_secret = local_secret.clone();
            existing.profile.meta.pairing_secret_updated_at_ms = now_ms
                .max(
                    existing
                        .profile
                        .meta
                        .pairing_secret_updated_at_ms
                        .saturating_add(1),
                )
                .max(remote_secret_ts.saturating_add(1));
        }
        if let Some(local_relay) = DaemonPersistedConfig::load(home_dir).relay_url
            && existing.profile.relay_url.as_deref().is_none_or(|cur| {
                cur != local_relay
                    && (is_legacy_ssh_relay_without_ft(cur)
                        && !is_legacy_ssh_relay_without_ft(&local_relay))
            })
        {
            existing.profile.relay_url = Some(local_relay);
            existing.updated_at_ms = now_ms.max(existing.updated_at_ms.saturating_add(1));
            local_meta.record_host_mutated(local_hid, existing.updated_at_ms);
        }
    }

    let local_hosts: Vec<LocalHostSyncRecord> = local_hosts_map.into_values().collect();
    let local_projects = store.list_client_projects().unwrap_or_default();
    let local_project_order: Vec<String> = store
        .get_client_kv("project_order")
        .ok()
        .flatten()
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default();
    let mut local_prefs = orbit_client_core::cloud_sync::load_sync_prefs_from_store(&store);
    let mut local_fleet_network =
        orbit_client_core::cloud_sync::load_fleet_network_from_store(&store).unwrap_or_default();
    if local_fleet_network
        .fleet_id
        .as_deref()
        .is_none_or(|s| s.trim().is_empty())
    {
        let existing_or_new = store
            .get_client_kv("orbit_local_fleet_id_v1")
            .ok()
            .flatten()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("fleet_{}", Uuid::new_v4().simple()));
        let _ = store.set_client_kv("orbit_local_fleet_id_v1", &existing_or_new, now_ms);
        local_fleet_network.fleet_id = Some(existing_or_new);
    }

    let mut outcome = orbit_client_core::cloud_sync::merge_cloud_vault_with_network(
        remote_payload,
        &local_hosts,
        &local_projects,
        &local_project_order,
        &local_prefs,
        &local_meta,
        Some(&local_fleet_network),
        now_ms,
    );

    outcome.merged.require_manual_passphrase = cfg.require_manual_passphrase;
    outcome.merged.require_manual_passphrase_updated_at_ms =
        cfg.require_manual_passphrase_updated_at_ms;
    if let Some(remote) = remote_payload
        && (remote.require_manual_passphrase != outcome.merged.require_manual_passphrase
            || remote.require_manual_passphrase_updated_at_ms
                != outcome.merged.require_manual_passphrase_updated_at_ms)
        && !outcome.needs_push
    {
        outcome.needs_push = true;
        outcome.merged.revision = outcome.merged.revision.saturating_add(1);
    }

    // Authoritatively prefer this machine's persisted `$ORBIT_HOME/pairing-secret` over any
    // stale remote synced value even when pulling this host into a fresh local store.
    if let (Some((local_hid, local_pub)), Some(local_secret)) =
        (local_identity.as_ref(), local_daemon_secret.as_ref())
        && let Some(entry) = outcome.merged.hosts.get_mut(local_hid)
        && entry.deleted_at_ms.is_none()
        && entry.daemon_pubkey_b64 == *local_pub
        && entry.pairing_secret != *local_secret
    {
        entry.pairing_secret = local_secret.clone();
        entry.pairing_secret_updated_at_ms =
            now_ms.max(entry.pairing_secret_updated_at_ms.saturating_add(1));
        outcome.needs_push = true;
    }

    // Persist merged hosts/projects/order/prefs into `~/.orbit/desktop-client.sqlite` so Desktop sees them instantly!
    for host in outcome.merged.hosts.values() {
        if let Some(del_ts) = host.deleted_at_ms {
            let _ = store.delete_client_host(&host.host_id);
            local_meta.record_host_deleted(&host.host_id, del_ts);
        } else {
            let mut stored = orbit_client_core::cloud_sync::stored_host_from_synced(host);
            let is_this_machine = registered_host_id.as_deref() == Some(host.host_id.as_str())
                || local_identity.as_ref().is_some_and(|(lid, lpub)| {
                    *lid == host.host_id && *lpub == host.daemon_pubkey_b64
                });
            if is_this_machine {
                let port = stored.meta.remote_daemon_port.unwrap_or(6868);
                let loopback = format!("ws://127.0.0.1:{port}/ws");
                if !stored.direct_endpoints.contains(&loopback) {
                    stored.direct_endpoints.insert(0, loopback);
                }
            }
            let _ = store.upsert_client_host(&stored);
            local_meta.record_host_mutated(&host.host_id, host.updated_at_ms);
        }
    }

    for proj in outcome.merged.projects.values() {
        if let Some(del_ts) = proj.deleted_at_ms {
            let _ = store.delete_client_project(&proj.project_id);
            local_meta.record_project_deleted(&proj.project_id, del_ts);
        } else {
            let _ = store.upsert_client_project(&orbit_store::StoredClientProject {
                project_id: proj.project_id.clone(),
                host_id: proj.host_id.clone(),
                name: proj.name.clone(),
                directories: proj.directories.clone(),
                updated_at_ms: proj.updated_at_ms,
            });
            local_meta.record_project_mutated(&proj.project_id);
        }
    }

    if let Some((ref new_order, ts)) = outcome.project_order_changed {
        if let Ok(json) = serde_json::to_string(new_order) {
            let _ = store.set_client_kv("project_order", &json, ts);
        }
        local_meta.record_project_order_mutated(ts);
    }

    if !outcome.preferences_to_apply.is_empty() {
        for (k, v) in &outcome.preferences_to_apply {
            local_prefs.insert(k.clone(), v.clone());
        }
        let _ = orbit_client_core::cloud_sync::save_sync_prefs_to_store(&store, &local_prefs);
    }
    if let Some(ref net) = outcome.fleet_network_changed {
        let _ = orbit_client_core::cloud_sync::save_fleet_network_to_store(&store, net);
        if let Some(ref fid) = net.fleet_id {
            let clean = fid.trim();
            if !clean.is_empty() {
                let _ = store.set_client_kv("orbit_local_fleet_id_v1", clean, now_ms);
            }
        }
    }
    let _ = orbit_client_core::cloud_sync::save_sync_meta_to_store(&store, &local_meta);

    if outcome.needs_push {
        let (saved_rev, etag) =
            push_vault_payload_with_etag(client, base_url, &token, key, &outcome.merged).await?;
        outcome.merged.revision = saved_rev.max(outcome.merged.revision);
        cfg.remote_vault_exists = true;
        cfg.last_etag = etag;
    }

    let mut active_hosts: Vec<SyncedHostEntry> = outcome
        .merged
        .hosts
        .values()
        .filter(|h| h.deleted_at_ms.is_none())
        .cloned()
        .collect();
    active_hosts.sort_by(|a, b| a.hostname.cmp(&b.hostname));

    let active_projects_count = outcome
        .merged
        .projects
        .values()
        .filter(|p| p.deleted_at_ms.is_none())
        .count();

    cfg.last_synced_at_ms = Some(now_ms);
    cfg.last_vault_revision = outcome.merged.revision;
    cfg.synced_host_count = active_hosts.len() as u32;
    cfg.synced_project_count = active_projects_count as u32;
    cfg.last_error = None;

    // Persist identical config into both `~/.orbit/cloud-sync.json` (0600) AND Desktop SQLite `client_kv`
    save_cli_sync_config(home_dir, cfg)?;
    save_sync_config_to_store(&store, cfg)?;

    // Optionally register all remote synced hosts into this machine's running Daemon connected-host mesh!
    // Also adopt the account fleet relay URL on this daemon if it is unset.
    let mut mesh_registered = 0usize;
    if sync_opts.sync_mesh {
        let fleet_relay = outcome
            .merged
            .fleet_network
            .as_ref()
            .and_then(|n| n.primary_relay_url.as_deref());
        let fleet_mesh_id = outcome
            .merged
            .fleet_network
            .as_ref()
            .and_then(|n| n.fleet_id.as_deref());
        mesh_registered = register_synced_hosts_into_local_daemon_mesh(
            home_dir,
            registered_host_id.as_deref(),
            &active_hosts,
            fleet_relay,
            fleet_mesh_id,
        )
        .await;
    }

    Ok(CliSyncSummary {
        registered_host_id,
        pushed_remote: outcome.needs_push,
        vault_revision: outcome.merged.revision,
        active_hosts,
        active_projects_count,
        mesh_registered,
    })
}

async fn build_this_machine_sync_record(
    home_dir: &Path,
    now_ms: i64,
    existing_local_hosts: &std::collections::HashMap<String, LocalHostSyncRecord>,
    remote_payload: Option<&CloudVaultPayload>,
) -> anyhow::Result<LocalHostSyncRecord> {
    let runtime = DaemonRuntime::bootstrap(home_dir).await?;
    let persisted = DaemonPersistedConfig::load(home_dir);
    let configured_listen = persisted.listen_addr.unwrap_or_else(default_daemon_listen);
    let live_addr = orbit_daemon::read_live_daemon_addr(home_dir);
    let preferred_port = live_addr
        .map(|a| a.port())
        .unwrap_or_else(|| configured_listen.port());
    let port = find_live_daemon_port_for_host(&runtime.host_info.host_id, preferred_port).await;
    let bind_ip = if let Some(la) = live_addr
        && la.port() == port
        && probe_daemon_port(port, &runtime.host_info.host_id).await == PortOwnership::Mine
    {
        la.ip()
    } else {
        configured_listen.ip()
    };
    let raw_endpoints = advertised_direct_endpoints(bind_ip, port);
    let endpoints = filter_shareable_endpoints(&raw_endpoints);
    let os_arch = format!("{}/{}", runtime.host_info.os, runtime.host_info.arch);
    let pairing_secret = runtime.active_pairing_secret().ok_or_else(|| {
        anyhow::anyhow!(
            "missing or invalid pairing secret at {}",
            home_dir
                .join(orbit_daemon::PAIRING_SECRET_FILENAME)
                .display()
        )
    })?;

    let existing = existing_local_hosts.get(&runtime.host_info.host_id);
    let remote_host = remote_payload.and_then(|r| r.hosts.get(&runtime.host_info.host_id));
    let existing_ts = existing
        .map(|e| e.profile.meta.pairing_secret_updated_at_ms)
        .unwrap_or(0);
    let remote_ts = remote_host
        .map(|r| r.pairing_secret_updated_at_ms)
        .unwrap_or(0);
    let remote_differs = remote_host.is_some_and(|r| r.pairing_secret != pairing_secret);
    let pairing_secret_updated_at_ms = match existing {
        Some(e)
            if e.profile.pairing_secret == pairing_secret
                && existing_ts > 0
                && (!remote_differs || existing_ts > remote_ts) =>
        {
            existing_ts
        }
        _ => now_ms
            .max(existing_ts.saturating_add(1))
            .max(remote_ts.saturating_add(1)),
    };

    Ok(LocalHostSyncRecord {
        profile: StoredHostProfile {
            host_id: runtime.host_info.host_id.clone(),
            display_name: runtime.host_info.hostname.clone(),
            daemon_pubkey_b64: runtime.keypair.public_key_b64.clone(),
            direct_endpoints: endpoints,
            relay_url: persisted.relay_url,
            pairing_secret,
            mesh_participate: true,
            meta: StoredHostMeta {
                remote_daemon_port: Some(port),
                route_mode: Some("auto".to_string()),
                pairing_secret_updated_at_ms,
                ..StoredHostMeta::default()
            },
        },
        os_arch: Some(os_arch),
        updated_at_ms: now_ms,
    })
}

async fn register_synced_hosts_into_local_daemon_mesh(
    home_dir: &Path,
    self_host_id: Option<&str>,
    hosts: &[SyncedHostEntry],
    fleet_primary_relay: Option<&str>,
    fleet_mesh_id: Option<&str>,
) -> usize {
    let owned_local_id = self_host_id
        .map(ToOwned::to_owned)
        .or_else(|| read_local_host_identity(home_dir).map(|(hid, _)| hid));
    let Some(local_host_id) = owned_local_id else {
        return 0;
    };
    let port = find_live_daemon_port_for_host(
        &local_host_id,
        orbit_daemon::read_live_daemon_port(home_dir),
    )
    .await;
    if probe_daemon_port(port, &local_host_id).await != PortOwnership::Mine {
        return 0;
    }
    let Some(local_secret) = orbit_daemon::read_pairing_secret(home_dir) else {
        return 0;
    };
    let ws_url = format!("ws://127.0.0.1:{port}/ws");
    let Ok(conn) = OrbitClient::connect_verified(&local_host_id, &ws_url, &local_secret).await
    else {
        return 0;
    };
    if let Some(relay_url) = fleet_primary_relay
        && orbit_daemon::DaemonPersistedConfig::load(home_dir)
            .relay_url
            .as_deref()
            .is_none_or(|cur| {
                is_legacy_ssh_relay_without_ft(cur) && !is_legacy_ssh_relay_without_ft(relay_url)
            })
    {
        let req_id = Uuid::new_v4();
        let _ = conn
            .rpc(
                req_id,
                WireMessage::ConfigureHostRelay {
                    request_id: req_id,
                    relay_url: Some(relay_url.to_string()),
                },
                Duration::from_secs(5),
            )
            .await;
    }
    let mut registered = 0usize;
    let mesh_id = fleet_mesh_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    for host in hosts {
        if host.host_id == local_host_id || !host.mesh_participate {
            continue;
        }
        let offer = PairingOffer {
            host_id: host.host_id.clone(),
            hostname: host.hostname.clone(),
            label: host
                .custom_name
                .as_deref()
                .or(host.ssh_alias.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case(host.hostname.trim()))
                .map(ToOwned::to_owned),
            daemon_pubkey_b64: host.daemon_pubkey_b64.clone(),
            direct_endpoints: host.direct_endpoints.clone(),
            relay_url: host.relay_url.clone(),
            pairing_secret: host.pairing_secret.clone(),
        };
        let Ok(uri) = offer.to_qr_uri() else {
            continue;
        };
        let req_id = Uuid::new_v4();
        let label = host
            .custom_name
            .clone()
            .or_else(|| Some(host.hostname.clone()));
        let res = conn
            .rpc(
                req_id,
                WireMessage::AddConnectedHost {
                    request_id: req_id,
                    label,
                    pairing_uri: uri,
                    ssh_alias: host.ssh_alias.clone(),
                    remote_daemon_port: host.remote_daemon_port,
                    mesh_id: mesh_id.clone(),
                    token_id: None,
                },
                Duration::from_secs(5),
            )
            .await;
        if res.is_ok() {
            registered += 1;
        }
    }
    registered
}

async fn run_interactive_browser_auth_flow(
    client: &OrbitCloudClient,
    base_url: &str,
    provider: CloudAuthProvider,
) -> anyhow::Result<(String, orbit_client_core::cloud_sync::CloudUserProfile)> {
    let device_label = std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let started = client
        .start_auth_flow(base_url, provider, device_label.as_deref())
        .await?;
    let label = match started.provider {
        CloudAuthProvider::Github => "GitHub",
        CloudAuthProvider::Google => "Google",
    };
    eprintln!("=== Orbit Cloud Sync ({label} Sign-In, E2EE) ===");
    eprintln!("  Open in your browser to sign in (no code to type):");
    eprintln!("  {}\n", started.authorize_url);

    let has_gui = cfg!(target_os = "macos")
        || std::env::var_os("DISPLAY").is_some()
        || std::env::var_os("WAYLAND_DISPLAY").is_some();
    if has_gui {
        let _ = open_external_url(&started.authorize_url);
    }

    eprint!("Waiting for {label} sign-in");
    let _ = std::io::stderr().flush();

    let mut interval = started.interval_secs.max(2);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(started.expires_in_secs);

    loop {
        if tokio::time::Instant::now() >= deadline {
            eprintln!();
            anyhow::bail!("Orbit Cloud sign-in timed out — please run `orbit login` again.");
        }
        tokio::time::sleep(Duration::from_secs(interval)).await;
        match client
            .poll_auth_flow_once(base_url, &started.flow_id, &started.poll_secret)
            .await
        {
            Ok(AuthPollOutcome::Pending { interval_secs }) => {
                if let Some(secs) = interval_secs {
                    interval = secs.clamp(2, 15);
                }
                eprint!(".");
                let _ = std::io::stderr().flush();
            }
            Ok(AuthPollOutcome::SlowDown { interval_secs }) => {
                interval = interval_secs.max(interval + 3);
            }
            Ok(AuthPollOutcome::Authorized {
                session_token,
                user,
            }) => {
                eprintln!();
                return Ok((session_token, user));
            }
            Ok(AuthPollOutcome::Expired) => {
                eprintln!();
                anyhow::bail!("Sign-in link expired — please run `orbit login` again.");
            }
            Ok(AuthPollOutcome::Denied { error }) => {
                eprintln!();
                anyhow::bail!(
                    "{}",
                    error.unwrap_or_else(|| "Sign-in was cancelled.".into())
                );
            }
            Err(err) if err.is_transient_poll_error() => {
                let wait = err.backoff_hint_secs().unwrap_or(interval + 3).clamp(3, 60);
                interval = interval.max(wait);
                eprint!("!");
                let _ = std::io::stderr().flush();
            }
            Err(err) => {
                eprintln!();
                return Err(err.into());
            }
        }
    }
}

async fn try_reuse_local_cloud_session(
    client: &OrbitCloudClient,
    base_url: &str,
    home_dir: &Path,
    primary_cfg: &PersistedCloudSyncConfig,
) -> Option<(String, orbit_client_core::cloud_sync::CloudUserProfile)> {
    let mut candidates: Vec<String> = Vec::new();
    if let Some(tok) = primary_cfg
        .session_token
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        candidates.push(tok.to_string());
    }
    let desktop_db = orbit_engine::resolve_client_db_path(home_dir);
    if desktop_db.is_file()
        && let Ok(store) = OrbitStore::open(&desktop_db)
    {
        let db_cfg = orbit_client_core::cloud_sync::load_sync_config_from_store(&store);
        if let Some(tok) = db_cfg
            .session_token
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && !candidates.iter().any(|c| c == tok)
        {
            candidates.push(tok.to_string());
        }
    }
    for tok in candidates {
        if let Ok(user) = client.verify_session(base_url, &tok).await {
            return Some((tok, user));
        }
    }
    None
}

fn load_combined_sync_config(home_dir: &Path) -> PersistedCloudSyncConfig {
    let cli_cfg = load_cli_sync_config(home_dir);
    if cli_cfg.is_signed_in() {
        return cli_cfg;
    }
    let desktop_db = orbit_engine::resolve_client_db_path(home_dir);
    if desktop_db.is_file()
        && let Ok(store) = OrbitStore::open(&desktop_db)
    {
        let db_cfg = orbit_client_core::cloud_sync::load_sync_config_from_store(&store);
        if db_cfg.is_signed_in() {
            return db_cfg;
        }
    }
    cli_cfg
}

fn prompt_secret(prompt: &str) -> anyhow::Result<String> {
    if std::io::stdin().is_terminal() {
        return Ok(rpassword::prompt_password(prompt)?.trim().to_owned());
    }
    let mut line = String::new();
    std::io::stdin().read_line(&mut line)?;
    Ok(line.trim().to_string())
}

fn print_sync_summary(cfg: &PersistedCloudSyncConfig, summary: &CliSyncSummary) {
    println!(
        "\n[✓] Orbit Cloud Sync complete (vault rev #{}, {} / {})",
        summary.vault_revision,
        cfg.auth_provider.as_deref().unwrap_or("orbit"),
        cfg.account_login.as_deref().unwrap_or("unknown")
    );
    if let Some(ref hid) = summary.registered_host_id {
        println!("    This Host   : {hid} (registered & up to date)");
    }
    if summary.mesh_registered > 0 {
        println!(
            "    Fleet Mesh  : registered {} peer host(s) into local Daemon",
            summary.mesh_registered
        );
    }

    println!(
        "\nSynced Fleet ({} host(s), {} project(s)):",
        summary.active_hosts.len(),
        summary.active_projects_count
    );
    for h in &summary.active_hosts {
        let label = h.custom_name.as_deref().unwrap_or(&h.hostname);
        let relay = h
            .relay_url
            .as_deref()
            .map(redact_relay_url)
            .unwrap_or_else(|| "-".to_string());
        let direct = if h.direct_endpoints.is_empty() {
            "-".to_string()
        } else {
            h.direct_endpoints.join(", ")
        };
        let marker = if summary.registered_host_id.as_deref() == Some(h.host_id.as_str()) {
            " (this machine)"
        } else {
            ""
        };
        println!(
            "  - {:<20} {:<22} direct={}  relay={}{}",
            label, h.host_id, direct, relay, marker
        );
    }
    println!(
        "\nNext: Sign in with GitHub or Google in Orbit Desktop / iOS / Android / HarmonyOS to sync all hosts automatically."
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_sync_json_view_omits_pairing_secret_and_redacts_relay() {
        let secret = "super-sensitive-pairing-secret-0123456789abcdef";
        let host = SyncedHostEntry {
            host_id: "host-abc".into(),
            hostname: "workstation".into(),
            daemon_pubkey_b64: "pk-abc".into(),
            direct_endpoints: vec!["ws://10.0.0.5:6868/ws".into()],
            relay_url: Some("ssh+relay://user@relay.example:22/7878?key=RAW_SSH_SECRET_KEY".into()),
            pairing_secret: secret.into(),
            pairing_secret_updated_at_ms: 12345,
            custom_name: Some("Lab Box".into()),
            ssh_alias: None,
            route_mode: Some("auto".into()),
            remote_daemon_port: Some(6868),
            custom_direct_endpoint: None,
            os_arch: Some("linux/x86_64".into()),
            bridge_host_ids: Vec::new(),
            mesh_participate: true,
            updated_at_ms: 99999,
            deleted_at_ms: None,
        };
        let views = hosts_to_cli_json_views(&[host]);
        let json = serde_json::to_string(&views).expect("serialize cli host views");
        assert!(json.contains("host-abc"));
        assert!(json.contains("Lab Box"));
        assert!(
            !json.contains("pairing_secret"),
            "CLI JSON must never include pairing_secret field: {json}"
        );
        assert!(
            !json.contains(secret),
            "CLI JSON must never contain raw pairing secret value: {json}"
        );
        assert!(
            !json.contains("RAW_SSH_SECRET_KEY"),
            "CLI JSON must redact embedded SSH relay credentials: {json}"
        );
    }
}
