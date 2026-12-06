//! Daemon-to-Daemon Connected Hosts (Multi-Host Fleet Mesh) for cross-host agent orchestration.
//!
//! Each enabled registration maintains one persistent outbound link to the target Daemon
//! (direct WebSocket or Noise NK E2EE Relay / `ssh+relay://`), pins its remote `host_id`,
//! supports correlated single-hop `WireMessage` RPC forwarding, and broadcasts remote
//! `AgentUpdated` / `TimelineLive` events for cross-host Finish Subscriptions.

use std::collections::{BTreeMap, HashMap};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use futures_util::{SinkExt, StreamExt};
use orbit_crypto::{ClientHandshake, PairingOffer};
use orbit_protocol::{
    AgentSummary, ConnectedHostStatus, ConnectedHostSummary, HostInfo, MeshMemberSpec, MeshScope,
    PROTOCOL_VERSION, TimelineEvent, WireMessage,
};
use orbit_relay_transport::{RelayConnector, RelayWsStream};
use orbit_store::{DEFAULT_MESH_ID, OrbitStore, StoredConnectedHost};
use tokio::sync::{Mutex, RwLock, broadcast, mpsc, oneshot};
use tokio::task::AbortHandle;
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{
        Message as TungMsg,
        client::IntoClientRequest,
        http::{HeaderValue, header::AUTHORIZATION},
        protocol::{WebSocketConfig, frame::coding::CloseCode},
    },
};
use tracing::{info, warn};
use uuid::Uuid;

const DIRECT_BIN_ZSTD_WIRE: u8 = 0x00;

/// Event emitted from a remote connected daemon for cross-host observation.
#[derive(Debug, Clone)]
pub enum RemoteHostEvent {
    AgentUpdated {
        mesh_id: String,
        host_id: String,
        agent: Box<AgentSummary>,
    },
    TimelineLive {
        mesh_id: String,
        host_id: String,
        event: Box<TimelineEvent>,
    },
    HostDisconnected {
        mesh_id: String,
        host_id: String,
        reason: String,
    },
    HostRemoved {
        mesh_id: String,
        host_id: String,
    },
}

struct LiveHostLink {
    mesh_id: String,
    host_id: Option<String>,
    status: ConnectedHostStatus,
    last_error: Option<String>,
    remote_info: Option<HostInfo>,
    tx: Option<mpsc::Sender<WireMessage>>,
    pending_rpcs: Arc<Mutex<HashMap<Uuid, oneshot::Sender<WireMessage>>>>,
    abort_handle: Option<AbortHandle>,
}

/// Manages outbound Daemon-to-Daemon links and single-hop RPC routing.
pub struct ConnectedHostsManager {
    self_host_id: String,
    store: Arc<OrbitStore>,
    links: RwLock<HashMap<String, LiveHostLink>>,
    pub remote_events_tx: broadcast::Sender<RemoteHostEvent>,
    pub status_updates_tx: broadcast::Sender<(String, ConnectedHostSummary)>,
}

fn normalize_mesh_id_or_default(raw: Option<&str>) -> String {
    raw.map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_MESH_ID)
        .to_string()
}

fn clean_endpoints(raw: Vec<String>) -> Vec<String> {
    raw.into_iter()
        .map(|ep| orbit_crypto::normalize_ws_endpoint(&ep))
        .filter(|ep| !ep.is_empty() && !orbit_crypto::is_tun_benchmark_endpoint(ep))
        .collect()
}

fn resolve_mesh_id_from_store(
    store: &OrbitStore,
    requested_mesh_id: Option<&str>,
) -> anyhow::Result<String> {
    if let Some(clean) = requested_mesh_id.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok(clean.to_string());
    }
    let enabled_meshes = store.list_distinct_enabled_connected_host_meshes()?;
    let meshes = if enabled_meshes.is_empty() {
        store.list_distinct_connected_host_meshes()?
    } else {
        enabled_meshes
    };
    if meshes.len() >= 2 {
        if meshes.iter().any(|m| m == DEFAULT_MESH_ID) {
            return Ok(DEFAULT_MESH_ID.to_string());
        }
        anyhow::bail!(
            "multiple isolated meshes configured on this daemon ({}); specify explicit mesh_id",
            meshes.join(", ")
        );
    }
    Ok(meshes
        .into_iter()
        .next()
        .unwrap_or_else(|| DEFAULT_MESH_ID.to_string()))
}

impl ConnectedHostsManager {
    pub fn new(self_host_id: String, store: Arc<OrbitStore>) -> Arc<Self> {
        let (remote_events_tx, _) = broadcast::channel(512);
        let (status_updates_tx, _) = broadcast::channel(128);
        Arc::new(Self {
            self_host_id,
            store,
            links: RwLock::new(HashMap::new()),
            remote_events_tx,
            status_updates_tx,
        })
    }

    /// Bootstrap all saved connected hosts from SQLite on daemon startup.
    pub async fn start_all(self: &Arc<Self>) {
        let Ok(saved) = self.store.list_connected_hosts() else {
            return;
        };
        for host in saved {
            self.ensure_link_task(host).await;
        }
    }

    /// Resolve an explicit `mesh_id` or infer the sole configured enabled mesh, falling back
    /// cleanly to legacy `"default"` when `"default"` coexists with scoped `fleet_*` meshes
    /// and failing closed when >=2 non-default isolated meshes exist for an unscoped caller.
    pub fn resolve_effective_mesh_id(
        &self,
        requested_mesh_id: Option<&str>,
    ) -> anyhow::Result<String> {
        resolve_mesh_id_from_store(&self.store, requested_mesh_id)
    }

    pub async fn list_summaries(&self) -> Vec<ConnectedHostSummary> {
        self.list_summaries_for_scope(None).await
    }

    pub async fn list_summaries_for_mesh(&self, mesh_id: &str) -> Vec<ConnectedHostSummary> {
        let saved = self
            .store
            .list_connected_hosts_for_mesh(mesh_id)
            .unwrap_or_default();
        let links = self.links.read().await;
        saved
            .into_iter()
            .map(|row| build_summary(&row, links.get(&row.registration_id)))
            .collect()
    }

    pub async fn try_list_summaries_for_scope(
        &self,
        scope: Option<&MeshScope>,
    ) -> anyhow::Result<Vec<ConnectedHostSummary>> {
        let mesh_id = self.resolve_effective_mesh_id(scope.map(|s| s.mesh_id.as_str()))?;
        let mut summaries = self.list_summaries_for_mesh(&mesh_id).await;
        if let Some(sc) = scope
            && !sc.allowed_host_ids.is_empty()
        {
            summaries.retain(|s| s.host_id.as_deref().is_some_and(|hid| sc.allows_host(hid)));
        }
        Ok(summaries)
    }

    pub async fn list_summaries_for_scope(
        &self,
        scope: Option<&MeshScope>,
    ) -> Vec<ConnectedHostSummary> {
        self.try_list_summaries_for_scope(scope)
            .await
            .unwrap_or_default()
    }

    pub async fn add_from_pairing_uri(
        self: &Arc<Self>,
        label: Option<String>,
        pairing_uri: &str,
    ) -> anyhow::Result<ConnectedHostSummary> {
        self.add_from_pairing_uri_with_transport(label, pairing_uri, None, None)
            .await
    }

    pub async fn add_from_pairing_uri_scoped(
        self: &Arc<Self>,
        mesh_id: &str,
        label: Option<String>,
        pairing_uri: &str,
    ) -> anyhow::Result<ConnectedHostSummary> {
        self.add_from_pairing_uri_with_transport_scoped(
            mesh_id,
            label,
            pairing_uri,
            None,
            None,
            None,
            None,
        )
        .await
    }

    pub async fn add_from_pairing_uri_with_transport(
        self: &Arc<Self>,
        label: Option<String>,
        pairing_uri: &str,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
    ) -> anyhow::Result<ConnectedHostSummary> {
        let mesh_id = self.resolve_effective_mesh_id(None)?;
        self.add_from_pairing_uri_with_transport_scoped(
            &mesh_id,
            label,
            pairing_uri,
            None,
            ssh_alias,
            remote_daemon_port,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn add_from_pairing_uri_with_transport_scoped(
        self: &Arc<Self>,
        mesh_id: &str,
        label: Option<String>,
        pairing_uri: &str,
        token_id: Option<String>,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
        updated_at_ms: Option<i64>,
    ) -> anyhow::Result<ConnectedHostSummary> {
        let offer = PairingOffer::from_qr_uri(pairing_uri)
            .map_err(|e| anyhow::anyhow!("invalid pairing URI: {e}"))?;
        if offer.host_id == self.self_host_id {
            anyhow::bail!("cannot register this daemon as its own connected host");
        }
        let effective_mesh_id = normalize_mesh_id_or_default(Some(mesh_id));
        let clean_ssh_alias = ssh_alias
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let offer_label = offer.normalized_label();
        let endpoints = clean_endpoints(offer.direct_endpoints);
        // Check if already registered INSIDE this mesh -> update idempotently without leaking across users
        let existing = self
            .store
            .list_connected_hosts_for_mesh(&effective_mesh_id)?
            .into_iter()
            .find(|h| {
                h.daemon_pubkey_b64 == offer.daemon_pubkey_b64
                    || h.host_id.as_deref() == Some(&offer.host_id)
            });

        let now = Utc::now();
        let now_ms = updated_at_ms.unwrap_or_else(|| now.timestamp_millis().max(0));
        let _ = self
            .store
            .clear_mesh_tombstone(&effective_mesh_id, &offer.host_id);
        let offer_hostname = Some(offer.hostname.clone()).filter(|s| !s.is_empty());

        let record = if let Some(mut ex) = existing {
            if let Some(l) = label.filter(|s| !s.trim().is_empty()) {
                ex.label = l;
            } else if let Some(ol) = offer_label
                && (ex.label.trim().is_empty()
                    || ex.label.trim().eq_ignore_ascii_case(offer.hostname.trim())
                    || ex
                        .cached_hostname
                        .as_deref()
                        .is_some_and(|ch| ex.label.trim().eq_ignore_ascii_case(ch.trim())))
            {
                ex.label = ol;
            }
            ex.host_id = Some(offer.host_id);
            ex.daemon_pubkey_b64 = offer.daemon_pubkey_b64;
            ex.direct_endpoints = endpoints;
            ex.relay_url = offer.relay_url;
            ex.pairing_secret = offer.pairing_secret;
            if token_id.is_some() {
                ex.token_id = token_id;
            }
            if clean_ssh_alias.is_some() {
                ex.ssh_alias = clean_ssh_alias;
            }
            if remote_daemon_port.is_some() {
                ex.remote_daemon_port = remote_daemon_port;
            }
            if ex.cached_hostname.is_none() {
                ex.cached_hostname = offer_hostname;
            }
            ex.updated_at_ms = (ex.updated_at_ms + 1).max(now_ms);
            ex.enabled = true;
            ex.updated_at = now;
            ex
        } else {
            StoredConnectedHost {
                registration_id: format!("ch_{}", Uuid::new_v4().simple()),
                mesh_id: effective_mesh_id.clone(),
                host_id: Some(offer.host_id),
                label: label
                    .filter(|s| !s.trim().is_empty())
                    .or(offer_label)
                    .unwrap_or(offer.hostname),
                daemon_pubkey_b64: offer.daemon_pubkey_b64,
                direct_endpoints: endpoints,
                relay_url: offer.relay_url,
                pairing_secret: offer.pairing_secret,
                token_id,
                ssh_alias: clean_ssh_alias,
                remote_daemon_port,
                cached_hostname: offer_hostname,
                cached_providers: Vec::new(),
                updated_at_ms: now_ms,
                enabled: true,
                created_at: now,
                updated_at: now,
            }
        };

        self.store.upsert_connected_host(&record)?;
        self.restart_link_task(record.clone()).await;

        let links = self.links.read().await;
        let summary = build_summary(&record, links.get(&record.registration_id));
        let _ = self
            .status_updates_tx
            .send((record.mesh_id.clone(), summary.clone()));
        Ok(summary)
    }

    pub async fn update_registration(
        self: &Arc<Self>,
        registration_id: &str,
        label: Option<String>,
        enabled: Option<bool>,
    ) -> anyhow::Result<ConnectedHostSummary> {
        self.update_registration_scoped(None, registration_id, label, enabled)
            .await
    }

    pub async fn update_registration_scoped(
        self: &Arc<Self>,
        expected_mesh_id: Option<&str>,
        registration_id: &str,
        label: Option<String>,
        enabled: Option<bool>,
    ) -> anyhow::Result<ConnectedHostSummary> {
        let mut row = self
            .store
            .get_connected_host(registration_id)?
            .ok_or_else(|| anyhow::anyhow!("connected host `{registration_id}` not found"))?;
        if let Some(exp) = expected_mesh_id.map(str::trim).filter(|s| !s.is_empty())
            && row.mesh_id != exp
        {
            anyhow::bail!("connected host `{registration_id}` not found in mesh `{exp}`");
        }
        if let Some(l) = label.filter(|s| !s.trim().is_empty()) {
            row.label = l;
        }
        let enabled_changed = enabled.is_some_and(|en| en != row.enabled);
        if let Some(en) = enabled {
            row.enabled = en;
        }
        let now = Utc::now();
        row.updated_at = now;
        row.updated_at_ms = (row.updated_at_ms + 1).max(now.timestamp_millis().max(0));
        self.store.upsert_connected_host(&row)?;
        if enabled_changed {
            self.restart_link_task(row.clone()).await;
        }

        let links = self.links.read().await;
        let summary = build_summary(&row, links.get(&row.registration_id));
        let _ = self
            .status_updates_tx
            .send((row.mesh_id.clone(), summary.clone()));
        Ok(summary)
    }

    pub async fn remove_registration(
        &self,
        registration_id: &str,
    ) -> anyhow::Result<Option<String>> {
        Ok(self
            .remove_registration_scoped(None, registration_id)
            .await?
            .and_then(|(_, host_id)| host_id))
    }

    pub async fn remove_registration_scoped(
        &self,
        expected_mesh_id: Option<&str>,
        registration_id: &str,
    ) -> anyhow::Result<Option<(String, Option<String>)>> {
        let Some(existing) = self.store.get_connected_host(registration_id)? else {
            return Ok(None);
        };
        if let Some(exp) = expected_mesh_id.map(str::trim).filter(|s| !s.is_empty())
            && existing.mesh_id != exp
        {
            anyhow::bail!("connected host `{registration_id}` not found in mesh `{exp}`");
        }
        let mesh_id = existing.mesh_id.clone();
        let old_host_id = existing.host_id.clone();
        if let Some(link) = self.links.write().await.remove(registration_id)
            && let Some(abort) = link.abort_handle
        {
            abort.abort();
        }
        self.store.delete_connected_host(registration_id)?;
        if let Some(ref hid) = old_host_id {
            let now_ms = Utc::now().timestamp_millis().max(1);
            let _ = self.store.upsert_mesh_tombstone(&mesh_id, hid, now_ms);
            let _ = self.remote_events_tx.send(RemoteHostEvent::HostRemoved {
                mesh_id: mesh_id.clone(),
                host_id: hid.clone(),
            });
        }
        Ok(Some((mesh_id, old_host_id)))
    }

    /// Declaratively reconcile the peer list for one isolated `mesh_id` using Last-Write-Wins
    /// timestamps (`updated_at_ms`) and persistent per-(mesh, host) deletion tombstones.
    pub async fn sync_mesh_members(
        self: &Arc<Self>,
        mesh_id: &str,
        members: Vec<MeshMemberSpec>,
        removed_hosts: HashMap<String, i64>,
    ) -> anyhow::Result<(Vec<ConnectedHostSummary>, Vec<String>)> {
        let effective_mesh_id = normalize_mesh_id_or_default(Some(mesh_id));
        let now = Utc::now();

        // Deduplicate incoming members by trimmed host_id keeping newest updated_at_ms
        let mut incoming_by_host: BTreeMap<String, MeshMemberSpec> = BTreeMap::new();
        for mut m in members {
            let hid = m.host_id.trim().to_string();
            if hid.is_empty() || hid == self.self_host_id {
                continue;
            }
            m.host_id = hid.clone();
            match incoming_by_host.get(&hid) {
                Some(prev) if prev.updated_at_ms > m.updated_at_ms => {}
                _ => {
                    incoming_by_host.insert(hid, m);
                }
            }
        }

        let existing_rows = self
            .store
            .list_connected_hosts_for_mesh(&effective_mesh_id)?;
        let mut by_host: HashMap<String, StoredConnectedHost> = HashMap::new();
        let mut unpinned_rows: Vec<StoredConnectedHost> = Vec::new();
        for row in existing_rows {
            if let Some(ref hid) = row.host_id {
                by_host.insert(hid.clone(), row);
            } else {
                unpinned_rows.push(row);
            }
        }

        let mut removed_reg_ids = Vec::new();

        // 1. Process explicit tombstones first (delete wins over equal timestamp; add > delete wins)
        for (raw_hid, raw_del_ts) in removed_hosts {
            let hid = raw_hid.trim();
            if hid.is_empty() || hid == self.self_host_id {
                continue;
            }
            let del_ts = raw_del_ts.max(1);
            let existing_tomb = self
                .store
                .get_mesh_tombstone(&effective_mesh_id, hid)?
                .unwrap_or(0);
            let effective_del_ts = del_ts.max(existing_tomb);

            if let Some(inc) = incoming_by_host.get(hid) {
                if inc.updated_at_ms > effective_del_ts {
                    continue;
                }
                incoming_by_host.remove(hid);
            }

            if let Some(existing) = by_host.get(hid)
                && existing.updated_at_ms > effective_del_ts
            {
                continue;
            }

            self.store
                .upsert_mesh_tombstone(&effective_mesh_id, hid, effective_del_ts)?;
            if let Some(existing) = by_host.remove(hid) {
                if let Some(link) = self.links.write().await.remove(&existing.registration_id)
                    && let Some(abort) = link.abort_handle
                {
                    abort.abort();
                }
                self.store
                    .delete_connected_host(&existing.registration_id)?;
                removed_reg_ids.push(existing.registration_id);
                let _ = self.remote_events_tx.send(RemoteHostEvent::HostRemoved {
                    mesh_id: effective_mesh_id.clone(),
                    host_id: hid.to_string(),
                });
            }
        }

        // 2. Upsert non-stale members
        for (hid, m) in incoming_by_host {
            if let Some(tomb_ts) = self.store.get_mesh_tombstone(&effective_mesh_id, &hid)? {
                if m.updated_at_ms <= tomb_ts {
                    continue;
                }
                self.store.clear_mesh_tombstone(&effective_mesh_id, &hid)?;
            }

            let existing = by_host.remove(&hid).or_else(|| {
                unpinned_rows
                    .iter()
                    .position(|r| r.daemon_pubkey_b64 == m.daemon_pubkey_b64)
                    .map(|idx| unpinned_rows.remove(idx))
            });

            let endpoints = clean_endpoints(m.direct_endpoints);
            let clean_ssh_alias = m
                .ssh_alias
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let clean_pubkey = m.daemon_pubkey_b64.trim().to_string();
            let clean_hostname = m
                .hostname
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());

            if let Some(ex) = existing {
                if ex.updated_at_ms > m.updated_at_ms {
                    continue;
                }
                let effective_label = if m.label.trim().is_empty() {
                    ex.label.clone()
                } else {
                    m.label.trim().to_string()
                };
                let effective_secret = if m.auth_secret.trim().is_empty() {
                    ex.pairing_secret.clone()
                } else {
                    m.auth_secret.clone()
                };
                let effective_token_id = m.token_id.or_else(|| {
                    if m.auth_secret.trim().is_empty() {
                        ex.token_id.clone()
                    } else {
                        None
                    }
                });
                let effective_pubkey = if clean_pubkey.is_empty() {
                    ex.daemon_pubkey_b64.clone()
                } else {
                    clean_pubkey
                };
                let effective_hostname = clean_hostname.or_else(|| ex.cached_hostname.clone());
                let effective_providers = if m.available_providers.is_empty() {
                    ex.cached_providers.clone()
                } else {
                    m.available_providers
                };

                let transport_changed = ex.daemon_pubkey_b64 != effective_pubkey
                    || ex.direct_endpoints != endpoints
                    || ex.relay_url != m.relay_url
                    || ex.pairing_secret != effective_secret
                    || ex.token_id != effective_token_id
                    || ex.ssh_alias != clean_ssh_alias
                    || ex.remote_daemon_port != m.remote_daemon_port;

                let metadata_changed = ex.label != effective_label
                    || ex.cached_hostname != effective_hostname
                    || ex.cached_providers != effective_providers
                    || ex.host_id.as_deref() != Some(hid.as_str());

                if !transport_changed && !metadata_changed && m.updated_at_ms <= ex.updated_at_ms {
                    continue;
                }

                let updated = StoredConnectedHost {
                    registration_id: ex.registration_id,
                    mesh_id: effective_mesh_id.clone(),
                    host_id: Some(hid),
                    label: effective_label,
                    daemon_pubkey_b64: effective_pubkey,
                    direct_endpoints: endpoints,
                    relay_url: m.relay_url,
                    pairing_secret: effective_secret,
                    token_id: effective_token_id,
                    ssh_alias: clean_ssh_alias,
                    remote_daemon_port: m.remote_daemon_port,
                    cached_hostname: effective_hostname,
                    cached_providers: effective_providers,
                    updated_at_ms: m.updated_at_ms.max(ex.updated_at_ms),
                    enabled: ex.enabled,
                    created_at: ex.created_at,
                    updated_at: now,
                };
                self.store.upsert_connected_host(&updated)?;
                if transport_changed {
                    self.restart_link_task(updated.clone()).await;
                }
                let links = self.links.read().await;
                let summary = build_summary(&updated, links.get(&updated.registration_id));
                let _ = self
                    .status_updates_tx
                    .send((effective_mesh_id.clone(), summary));
            } else {
                if clean_pubkey.is_empty() || m.auth_secret.trim().is_empty() {
                    continue;
                }
                let effective_label = if m.label.trim().is_empty() {
                    clean_hostname.clone().unwrap_or_else(|| hid.clone())
                } else {
                    m.label.trim().to_string()
                };
                let created = StoredConnectedHost {
                    registration_id: format!("ch_{}", Uuid::new_v4().simple()),
                    mesh_id: effective_mesh_id.clone(),
                    host_id: Some(hid),
                    label: effective_label,
                    daemon_pubkey_b64: clean_pubkey,
                    direct_endpoints: endpoints,
                    relay_url: m.relay_url,
                    pairing_secret: m.auth_secret,
                    token_id: m.token_id,
                    ssh_alias: clean_ssh_alias,
                    remote_daemon_port: m.remote_daemon_port,
                    cached_hostname: clean_hostname,
                    cached_providers: m.available_providers,
                    updated_at_ms: m.updated_at_ms.max(0),
                    enabled: true,
                    created_at: now,
                    updated_at: now,
                };
                self.store.upsert_connected_host(&created)?;
                self.restart_link_task(created.clone()).await;
                let links = self.links.read().await;
                let summary = build_summary(&created, links.get(&created.registration_id));
                let _ = self
                    .status_updates_tx
                    .send((effective_mesh_id.clone(), summary));
            }
        }

        let summaries = self.list_summaries_for_mesh(&effective_mesh_id).await;
        Ok((summaries, removed_reg_ids))
    }

    pub async fn is_host_registered(&self, host_id: &str) -> bool {
        let Ok(mesh_id) = self.resolve_effective_mesh_id(None) else {
            return false;
        };
        self.is_host_registered_in_mesh(&mesh_id, host_id).await
    }

    pub async fn is_host_registered_in_mesh(&self, mesh_id: &str, host_id: &str) -> bool {
        self.store
            .get_connected_host_in_mesh(mesh_id, host_id)
            .ok()
            .flatten()
            .is_some_and(|h| h.enabled)
    }

    /// Resolve a target host by exact `host_id`, exact `registration_id`, or `label`
    /// (case-insensitive) within `scope` (failing closed when unscoped across multiple meshes).
    pub async fn resolve_host_id_for_scope(
        &self,
        scope: Option<&MeshScope>,
        query: &str,
    ) -> anyhow::Result<Option<String>> {
        let q = query.trim();
        if q.is_empty() {
            return Ok(None);
        }
        let mesh_id = self.resolve_effective_mesh_id(scope.map(|s| s.mesh_id.as_str()))?;
        let saved: Vec<StoredConnectedHost> = self
            .store
            .list_connected_hosts_for_mesh(&mesh_id)?
            .into_iter()
            .filter(|row| {
                row.enabled
                    && row
                        .host_id
                        .as_deref()
                        .is_some_and(|hid| scope.is_none_or(|sc| sc.allows_host(hid)))
            })
            .collect();

        if let Some(row) = saved.iter().find(|r| r.host_id.as_deref() == Some(q)) {
            return Ok(row.host_id.clone());
        }
        if let Some(row) = saved.iter().find(|r| r.registration_id == q) {
            return Ok(row.host_id.clone());
        }
        let label_matches: Vec<String> = saved
            .into_iter()
            .filter(|r| r.label.eq_ignore_ascii_case(q))
            .filter_map(|r| r.host_id)
            .collect();
        if label_matches.len() > 1 {
            anyhow::bail!(
                "host label `{q}` matches multiple peers in mesh `{mesh_id}`; specify an exact host_id"
            );
        }
        Ok(label_matches.into_iter().next())
    }

    /// Legacy host resolution helper (fails closed if multiple independent meshes exist).
    pub async fn resolve_host_id(&self, query: &str) -> Option<String> {
        self.resolve_host_id_for_scope(None, query)
            .await
            .ok()
            .flatten()
    }

    /// Returns `true` iff the connected peer daemon in `mesh_id` explicitly advertised
    /// `supports_exact_create_mode` during its `Welcome` handshake.
    pub async fn peer_supports_exact_create_mode(
        &self,
        mesh_id: Option<&str>,
        target_host_id: &str,
    ) -> bool {
        let Ok(eff_mesh) = self.resolve_effective_mesh_id(mesh_id) else {
            return false;
        };
        let links = self.links.read().await;
        links
            .values()
            .find(|l| l.mesh_id == eff_mesh && l.host_id.as_deref() == Some(target_host_id))
            .and_then(|l| l.remote_info.as_ref())
            .is_some_and(|info| info.supports_exact_create_mode)
    }

    /// Legacy unscoped RPC helper (fails closed if multiple independent meshes exist).
    pub async fn send_rpc(
        &self,
        target_host_id: &str,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
    ) -> anyhow::Result<WireMessage> {
        let mesh_id = self.resolve_effective_mesh_id(None)?;
        self.send_rpc_in_mesh(&mesh_id, target_host_id, request_id, msg, timeout)
            .await
    }

    /// Send a single-hop correlated RPC to a connected remote Daemon inside `mesh_id` and await its
    /// reply, briefly waiting if the link is still completing its initial handshake (`Connecting`).
    pub async fn send_rpc_in_mesh(
        &self,
        mesh_id: &str,
        target_host_id: &str,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
    ) -> anyhow::Result<WireMessage> {
        let eff_mesh = normalize_mesh_id_or_default(Some(mesh_id));
        let started = tokio::time::Instant::now();
        let wait_budget = timeout.min(Duration::from_secs(6)) / 2;
        let wait_deadline = started + wait_budget;

        let (tx, pending_rpcs) = loop {
            let mut status_rx = self.status_updates_tx.subscribe();
            let state = {
                let links = self.links.read().await;
                let found = links.values().find(|l| {
                    l.mesh_id == eff_mesh && l.host_id.as_deref() == Some(target_host_id)
                });
                match found {
                    None => Err(anyhow::anyhow!(
                        "connected host `{target_host_id}` is not registered in mesh `{eff_mesh}`"
                    )),
                    Some(link) if link.status == ConnectedHostStatus::Online => {
                        if let Some(tx) = link.tx.clone() {
                            Ok(Ok((tx, Arc::clone(&link.pending_rpcs))))
                        } else {
                            Err(anyhow::anyhow!(
                                "connected host `{target_host_id}` transport unavailable"
                            ))
                        }
                    }
                    Some(link) if link.status == ConnectedHostStatus::Connecting => {
                        Ok(Err(link.last_error.clone()))
                    }
                    Some(link) => Err(anyhow::anyhow!(
                        "connected host `{target_host_id}` is not online (status: {:?}{})",
                        link.status,
                        link.last_error
                            .as_deref()
                            .map(|e| format!(", {e}"))
                            .unwrap_or_default()
                    )),
                }
            };

            match state? {
                Ok(ready) => break ready,
                Err(last_err) => {
                    let now = tokio::time::Instant::now();
                    if now >= wait_deadline || wait_budget.is_zero() {
                        anyhow::bail!(
                            "connected host `{target_host_id}` is not online (status: Connecting{})",
                            last_err
                                .as_deref()
                                .map(|e| format!(", {e}"))
                                .unwrap_or_default()
                        );
                    }
                    let wait_for = wait_deadline.saturating_duration_since(now);
                    let _ = tokio::time::timeout(wait_for, async {
                        while let Ok((ev_mesh, summary)) = status_rx.recv().await {
                            if ev_mesh == eff_mesh
                                && summary.host_id.as_deref() == Some(target_host_id)
                                && summary.status != ConnectedHostStatus::Connecting
                            {
                                break;
                            }
                        }
                    })
                    .await;
                }
            }
        };

        let remaining_timeout = timeout.saturating_sub(started.elapsed());
        if remaining_timeout.is_zero() {
            anyhow::bail!("RPC to connected host `{target_host_id}` timed out before send");
        }

        let (resp_tx, resp_rx) = oneshot::channel();
        pending_rpcs.lock().await.insert(request_id, resp_tx);
        if tx.send(msg).await.is_err() {
            pending_rpcs.lock().await.remove(&request_id);
            anyhow::bail!("failed to send RPC to host `{target_host_id}`: link closed");
        }

        match tokio::time::timeout(remaining_timeout, resp_rx).await {
            Ok(Ok(reply)) => Ok(reply),
            Ok(Err(_)) => {
                pending_rpcs.lock().await.remove(&request_id);
                anyhow::bail!("connected host `{target_host_id}` disconnected before replying");
            }
            Err(_) => {
                pending_rpcs.lock().await.remove(&request_id);
                anyhow::bail!("RPC to connected host `{target_host_id}` timed out");
            }
        }
    }

    async fn restart_link_task(self: &Arc<Self>, row: StoredConnectedHost) {
        if let Some(old) = self.links.write().await.remove(&row.registration_id)
            && let Some(abort) = old.abort_handle
        {
            abort.abort();
        }
        self.ensure_link_task(row).await;
    }

    async fn ensure_link_task(self: &Arc<Self>, row: StoredConnectedHost) {
        let reg_id = row.registration_id.clone();
        if !row.enabled {
            self.links.write().await.insert(
                reg_id.clone(),
                LiveHostLink {
                    mesh_id: row.mesh_id,
                    host_id: row.host_id.clone(),
                    status: ConnectedHostStatus::Disabled,
                    last_error: None,
                    remote_info: None,
                    tx: None,
                    pending_rpcs: Arc::new(Mutex::new(HashMap::new())),
                    abort_handle: None,
                },
            );
            return;
        }

        let pending_rpcs = Arc::new(Mutex::new(HashMap::new()));
        let this = Arc::clone(self);
        let row_bg = row.clone();
        let pending_bg = Arc::clone(&pending_rpcs);
        let handle = tokio::spawn(async move {
            this.run_host_connection_loop(row_bg, pending_bg).await;
        });

        self.links.write().await.insert(
            reg_id,
            LiveHostLink {
                mesh_id: row.mesh_id,
                host_id: row.host_id,
                status: ConnectedHostStatus::Connecting,
                last_error: None,
                remote_info: None,
                tx: None,
                pending_rpcs,
                abort_handle: Some(handle.abort_handle()),
            },
        );
    }

    async fn run_host_connection_loop(
        self: Arc<Self>,
        mut row: StoredConnectedHost,
        pending_rpcs: Arc<Mutex<HashMap<Uuid, oneshot::Sender<WireMessage>>>>,
    ) {
        let mut backoff_secs = 1u64;
        loop {
            self.set_link_state(
                &row.registration_id,
                ConnectedHostStatus::Connecting,
                None,
                None,
                None,
            )
            .await;

            match connect_to_peer_daemon(&row, &self.self_host_id).await {
                Ok((host_info, tx, mut rx)) => {
                    // Verify pinned host_id identity to prevent silent MITM / identity swap
                    if let Some(ref pinned) = row.host_id
                        && pinned != &host_info.host_id
                    {
                        let msg = format!(
                            "pinned host identity mismatch: expected `{pinned}`, got `{}`",
                            host_info.host_id
                        );
                        warn!(reg_id = %row.registration_id, "{msg}");
                        self.set_link_state(
                            &row.registration_id,
                            ConnectedHostStatus::Error,
                            Some(msg),
                            None,
                            None,
                        )
                        .await;
                        return;
                    }
                    if row.host_id.is_none() {
                        row.host_id = Some(host_info.host_id.clone());
                        let _ = self
                            .store
                            .pin_connected_host_id(&row.registration_id, &host_info.host_id);
                    }

                    let remote_host_id = host_info.host_id.clone();
                    info!(
                        reg_id = %row.registration_id,
                        remote_host = %remote_host_id,
                        label = %row.label,
                        "Daemon-to-Daemon fleet mesh link ONLINE"
                    );
                    backoff_secs = 1;
                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Online,
                        None,
                        Some(host_info),
                        Some(tx.clone()),
                    )
                    .await;

                    // Keepalive ping loop + inbound frame demuxer + liveness watchdog
                    const MESH_INBOUND_LIVENESS_TIMEOUT: Duration = Duration::from_secs(50);
                    let mut ping_interval = tokio::time::interval(Duration::from_secs(15));
                    let mut last_inbound = tokio::time::Instant::now();
                    loop {
                        tokio::select! {
                            maybe_msg = rx.recv() => {
                                let Some(msg) = maybe_msg else { break; };
                                last_inbound = tokio::time::Instant::now();
                                if let Some(req_id) = extract_response_request_id(&msg)
                                    && let Some(waiter) = pending_rpcs.lock().await.remove(&req_id)
                                {
                                    let _ = waiter.send(msg);
                                    continue;
                                }
                                match msg {
                                    WireMessage::AgentUpdated { agent } => {
                                        let _ = self.remote_events_tx.send(RemoteHostEvent::AgentUpdated {
                                            mesh_id: row.mesh_id.clone(),
                                            host_id: remote_host_id.clone(),
                                            agent: Box::new(agent),
                                        });
                                    }
                                    WireMessage::TimelineLive { event } => {
                                        let _ = self.remote_events_tx.send(RemoteHostEvent::TimelineLive {
                                            mesh_id: row.mesh_id.clone(),
                                            host_id: remote_host_id.clone(),
                                            event: Box::new(event),
                                        });
                                    }
                                    _ => {}
                                }
                            }
                            _ = ping_interval.tick() => {
                                let ts_ms = Utc::now().timestamp_millis().max(0) as u64;
                                if tx.send(WireMessage::Ping { ts_ms }).await.is_err() {
                                    break;
                                }
                            }
                            _ = tokio::time::sleep_until(last_inbound + MESH_INBOUND_LIVENESS_TIMEOUT) => {
                                warn!(
                                    reg_id = %row.registration_id,
                                    remote_host = %remote_host_id,
                                    "Daemon-to-Daemon fleet mesh link timed out without inbound traffic; reconnecting"
                                );
                                break;
                            }
                        }
                    }

                    // Drain failed RPC waiters on disconnect
                    pending_rpcs.lock().await.clear();
                    let _ = self
                        .remote_events_tx
                        .send(RemoteHostEvent::HostDisconnected {
                            mesh_id: row.mesh_id.clone(),
                            host_id: remote_host_id,
                            reason: "connection dropped".into(),
                        });
                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Connecting,
                        Some("connection lost; reconnecting".into()),
                        None,
                        None,
                    )
                    .await;
                }
                Err(e) => {
                    self.set_link_state(
                        &row.registration_id,
                        ConnectedHostStatus::Error,
                        Some(e.to_string()),
                        None,
                        None,
                    )
                    .await;
                }
            }

            tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
            backoff_secs = (backoff_secs * 2).min(15);
        }
    }

    async fn set_link_state(
        &self,
        registration_id: &str,
        status: ConnectedHostStatus,
        last_error: Option<String>,
        remote_info: Option<HostInfo>,
        tx: Option<mpsc::Sender<WireMessage>>,
    ) {
        {
            let mut links = self.links.write().await;
            if let Some(link) = links.get_mut(registration_id) {
                link.status = status;
                link.last_error = last_error;
                if let Some(ref info) = remote_info {
                    link.host_id = Some(info.host_id.clone());
                }
                link.remote_info = remote_info.clone();
                link.tx = tx;
            }
        }
        if let Ok(Some(mut row)) = self.store.get_connected_host(registration_id) {
            if let Some(ref info) = remote_info {
                let next_hostname = Some(info.hostname.clone()).filter(|s| !s.is_empty());
                if row.cached_hostname != next_hostname
                    || row.cached_providers != info.available_providers
                {
                    row.cached_hostname = next_hostname;
                    row.cached_providers = info.available_providers.clone();
                    let _ = self.store.upsert_connected_host(&row);
                }
            }
            let links = self.links.read().await;
            let summary = build_summary(&row, links.get(registration_id));
            let _ = self.status_updates_tx.send((row.mesh_id.clone(), summary));
        }
    }
}

fn build_summary(row: &StoredConnectedHost, link: Option<&LiveHostLink>) -> ConnectedHostSummary {
    let available_providers = link
        .and_then(|l| l.remote_info.as_ref())
        .map(|i| i.available_providers.clone())
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| row.cached_providers.clone());
    let hostname = link
        .and_then(|l| l.remote_info.as_ref())
        .map(|i| i.hostname.clone())
        .or_else(|| row.cached_hostname.clone());

    ConnectedHostSummary {
        registration_id: row.registration_id.clone(),
        host_id: link
            .and_then(|l| l.host_id.clone())
            .or_else(|| row.host_id.clone()),
        label: row.label.clone(),
        daemon_pubkey_b64: row.daemon_pubkey_b64.clone(),
        direct_endpoints: row.direct_endpoints.clone(),
        relay_url: row.relay_url.clone(),
        enabled: row.enabled,
        status: link.map(|l| l.status).unwrap_or(if row.enabled {
            ConnectedHostStatus::Connecting
        } else {
            ConnectedHostStatus::Disabled
        }),
        last_error: link.and_then(|l| l.last_error.clone()),
        available_providers,
        hostname,
        daemon_version: link
            .and_then(|l| l.remote_info.as_ref())
            .map(|i| i.daemon_version.clone()),
        updated_at: row.updated_at,
    }
}

fn extract_response_request_id(msg: &WireMessage) -> Option<Uuid> {
    match msg {
        WireMessage::DiscoveredProjectsSnapshot { request_id, .. }
        | WireMessage::DirectoryEntriesResponse { request_id, .. }
        | WireMessage::ModelsSnapshot { request_id, .. }
        | WireMessage::WorkspacesSnapshot { request_id, .. }
        | WireMessage::WorkspaceCreated { request_id, .. }
        | WireMessage::WorkspaceScriptsSnapshot { request_id, .. }
        | WireMessage::GitStatusResponse { request_id, .. }
        | WireMessage::GitDiffResponse { request_id, .. }
        | WireMessage::GitMutationResult { request_id, .. }
        | WireMessage::GitCollabResponse { request_id, .. }
        | WireMessage::WorkspaceFilesResponse { request_id, .. }
        | WireMessage::WorkspaceSymbolsResponse { request_id, .. }
        | WireMessage::SearchMessagesResult { request_id, .. }
        | WireMessage::WorkspaceFileContentResponse { request_id, .. }
        | WireMessage::WorkspaceFileWritten { request_id, .. }
        | WireMessage::WorkspaceEntryMutated { request_id, .. }
        | WireMessage::AgentsSnapshot { request_id, .. }
        | WireMessage::AgentCreated { request_id, .. }
        | WireMessage::AgentForked { request_id, .. }
        | WireMessage::PendingPermissionsSnapshot { request_id, .. }
        | WireMessage::Ack { request_id }
        | WireMessage::TimelineCatchup { request_id, .. }
        | WireMessage::TimelineHistoryPage { request_id, .. }
        | WireMessage::HostRelayConfigured { request_id, .. }
        | WireMessage::PersonalRouterStatusSnapshot { request_id, .. }
        | WireMessage::RouterCapabilitiesResponse { request_id, .. }
        | WireMessage::FleetRouterHostsSnapshot { request_id, .. }
        | WireMessage::HermesBridgeConfigResponse { request_id, .. }
        | WireMessage::ProjectContextResponse { request_id, .. }
        | WireMessage::TerminalsSnapshot { request_id, .. }
        | WireMessage::TerminalAttached { request_id, .. }
        | WireMessage::TerminalCaptured { request_id, .. }
        | WireMessage::ProviderModelsSnapshot { request_id, .. }
        | WireMessage::AttachmentStaged { request_id, .. }
        | WireMessage::ProfilesSnapshot { request_id, .. }
        | WireMessage::ProfileUpserted { request_id, .. }
        | WireMessage::SchedulesSnapshot { request_id, .. }
        | WireMessage::ScheduleCreated { request_id, .. }
        | WireMessage::ScheduleRunsSnapshot { request_id, .. }
        | WireMessage::ConnectedHostsSnapshot { request_id, .. }
        | WireMessage::ConnectedHostAdded { request_id, .. }
        | WireMessage::MeshTokenIssued { request_id, .. }
        | WireMessage::MeshTokensSnapshot { request_id, .. }
        | WireMessage::OrchestrationConfigSnapshot { request_id, .. }
        | WireMessage::OrchestrationSkillsSnapshot { request_id, .. }
        | WireMessage::PluginsList { request_id, .. }
        | WireMessage::PluginInstalled { request_id, .. }
        | WireMessage::PluginUiRendered { request_id, .. }
        | WireMessage::PluginOpResult { request_id, .. }
        | WireMessage::ManagedSkillsSnapshot { request_id, .. }
        | WireMessage::ManagedSkillContentResponse { request_id, .. }
        | WireMessage::KeepAwakeStatusSnapshot { request_id, .. }
        | WireMessage::ProviderSubagentsSnapshot { request_id, .. }
        | WireMessage::ProviderSubagentTimelineCatchup { request_id, .. }
        | WireMessage::WorktreeHandoffPreviewResult { request_id, .. }
        | WireMessage::WorktreeHandoffExecuted { request_id, .. }
        | WireMessage::ArtifactsSnapshot { request_id, .. }
        | WireMessage::ProjectMemorySaved { request_id, .. }
        | WireMessage::ProjectMemoriesList { request_id, .. }
        | WireMessage::ProjectMemoryRecallResult { request_id, .. }
        | WireMessage::ProjectMemoryDeleted { request_id, .. }
        | WireMessage::ArtifactContent { request_id, .. }
        | WireMessage::InstructionFilesSnapshot { request_id, .. }
        | WireMessage::InstructionFileContentResponse { request_id, .. }
        | WireMessage::InstructionFileSavedResponse { request_id, .. }
        | WireMessage::ExternalMcpServersSnapshot { request_id, .. }
        | WireMessage::ExternalMcpProbeResponse { request_id, .. }
        | WireMessage::PathRulesSnapshot { request_id, .. }
        | WireMessage::MatchedPathRulesResponse { request_id, .. }
        | WireMessage::LspServersSnapshot { request_id, .. }
        | WireMessage::LspSymbolsResponse { request_id, .. }
        | WireMessage::LspDiagnosticsResponse { request_id, .. }
        | WireMessage::LspLocationsResponse { request_id, .. }
        | WireMessage::LspHoverResponse { request_id, .. }
        | WireMessage::LspReferencesResponse { request_id, .. }
        | WireMessage::LspCompletionResponse { request_id, .. }
        | WireMessage::LspCodeActionResponse { request_id, .. }
        | WireMessage::LspWorkspaceEditResponse { request_id, .. }
        | WireMessage::UsageInsightsResponse { request_id, .. }
        | WireMessage::ContextOccupancyResponse { request_id, .. }
        | WireMessage::ControlOperationStatus { request_id, .. }
        | WireMessage::LifecycleHooksSnapshot { request_id, .. }
        | WireMessage::HookTestResultResponse { request_id, .. }
        | WireMessage::ConditionalTimerCreated { request_id, .. }
        | WireMessage::ConditionalTimersSnapshot { request_id, .. }
        | WireMessage::ConditionalTimerUpdated { request_id, .. }
        | WireMessage::WorkspaceBoardSnapshot { request_id, .. }
        | WireMessage::WorkspaceEventsSnapshot { request_id, .. }
        | WireMessage::AcpAgentsSnapshot { request_id, .. }
        | WireMessage::AcpAgentProbeResult { request_id, .. }
        | WireMessage::ConversationHarvested { request_id, .. }
        | WireMessage::GuardianConfigSnapshot { request_id, .. }
        | WireMessage::PermissionRulesSnapshot { request_id, .. }
        | WireMessage::PermissionRuleUpdated { request_id, .. }
        | WireMessage::PermissionRuleDeleted { request_id, .. }
        | WireMessage::PermissionsBatchResolved { request_id, .. }
        | WireMessage::GoalRunUpdated { request_id, .. }
        | WireMessage::GoalRunsSnapshot { request_id, .. }
        | WireMessage::MonitorWatchUpdated { request_id, .. }
        | WireMessage::MonitorWatchesSnapshot { request_id, .. }
        | WireMessage::EventTriggersSnapshot { request_id, .. }
        | WireMessage::EventTriggerTestResponse { request_id, .. }
        | WireMessage::BrowserSessionsSnapshot { request_id, .. }
        | WireMessage::BrowserSessionUpdated { request_id, .. }
        | WireMessage::BrowserActionResponse { request_id, .. }
        | WireMessage::AndroidStatusSnapshot { request_id, .. }
        | WireMessage::AndroidActionResponse { request_id, .. }
        | WireMessage::ExternalSessionsSnapshot { request_id, .. }
        | WireMessage::ExternalSessionImported { request_id, .. }
        | WireMessage::WorkflowRunUpdated { request_id, .. }
        | WireMessage::WorkflowRunsSnapshot { request_id, .. }
        | WireMessage::ImChannelsSnapshot { request_id, .. }
        | WireMessage::ImChannelTestResponse { request_id, .. }
        | WireMessage::PushDevicesSnapshot { request_id, .. }
        | WireMessage::PushTestResponse { request_id, .. }
        | WireMessage::PeerBridgeOpened { request_id, .. }
        | WireMessage::PreviewTunnelOpened { request_id, .. }
        | WireMessage::McpResourceResponse { request_id, .. }
        | WireMessage::ArtifactMcpToolResponse { request_id, .. }
        | WireMessage::PersonalAgentActivitySnapshot { request_id, .. }
        | WireMessage::TaskRoutingPolicySnapshot { request_id, .. }
        | WireMessage::TaskRouteResolved { request_id, .. }
        | WireMessage::AccountSlotCreated { request_id, .. }
        | WireMessage::ConversationAccountSwitched { request_id, .. }
        | WireMessage::RewindPreviewResult { request_id, .. } => Some(*request_id),
        WireMessage::QuotaReport { request_id, .. }
        | WireMessage::ArtifactUpdated { request_id, .. }
        | WireMessage::ArtifactDeleted { request_id, .. }
        | WireMessage::QaVerificationSnapshot { request_id, .. }
        | WireMessage::AccountSlotsSnapshot { request_id, .. }
        | WireMessage::ConversationFailoverUpdated { request_id, .. }
        | WireMessage::RpcError { request_id, .. } => *request_id,
        _ => None,
    }
}

pub(crate) struct SshForwardGuard {
    _child: tokio::process::Child,
}

pub(crate) async fn open_ssh_forward_tunnel(
    ssh_alias: &str,
    remote_port: u16,
) -> anyhow::Result<(u16, SshForwardGuard)> {
    let alias = ssh_alias.trim();
    if alias.is_empty() || alias.starts_with('-') || alias.chars().any(char::is_whitespace) {
        anyhow::bail!("invalid SSH alias for peer bridge tunnel");
    }
    let port = if remote_port == 0 { 6868 } else { remote_port };
    let probe = std::net::TcpListener::bind("127.0.0.1:0")?;
    let local_port = probe.local_addr()?.port();
    drop(probe);

    let forward_arg = format!("127.0.0.1:{local_port}:127.0.0.1:{port}");
    let mut child = crate::platform::headless_tokio_command("ssh")
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ConnectTimeout=5",
            "-o",
            "ServerAliveInterval=20",
            "-N",
            "-L",
            &forward_arg,
            "--",
            alias,
        ])
        .spawn()
        .map_err(|e| anyhow::anyhow!("failed to launch ssh tunnel for `{alias}`: {e}"))?;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait()? {
            anyhow::bail!("ssh forward tunnel for `{alias}` exited early ({status})");
        }
        if tokio::net::TcpStream::connect(("127.0.0.1", local_port))
            .await
            .is_ok()
        {
            return Ok((local_port, SshForwardGuard { _child: child }));
        }
        if tokio::time::Instant::now() >= deadline {
            let _ = child.kill().await;
            anyhow::bail!("timed out waiting for SSH local tunnel to `{alias}`");
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
}

fn direct_ws_to_e2ee_url(ep: &str) -> String {
    orbit_crypto::normalize_e2ee_ws_endpoint(ep)
}

fn prepare_direct_peer_endpoints(raw: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(raw.len());
    for ep in raw {
        let norm = orbit_crypto::normalize_ws_endpoint(ep);
        if norm.is_empty() || orbit_crypto::is_tun_benchmark_endpoint(&norm) {
            continue;
        }
        if !out.contains(&norm) {
            out.push(norm);
        }
    }
    out.sort_by_key(|ep| orbit_crypto::direct_endpoint_priority_tier(ep));
    out
}

/// Dial an upstream peer's raw Noise_NK E2EE WebSocket stream (used by Peer-Bridged tunneling)
/// via LAN direct endpoints (`/ws/e2ee`), intranet/configured Relay, or ephemeral SSH tunnel.
pub(crate) async fn connect_peer_e2ee_ws(
    row: &StoredConnectedHost,
) -> anyhow::Result<(RelayWsStream, Option<SshForwardGuard>)> {
    let mut last_err = anyhow::anyhow!("no reachable endpoints for peer E2EE bridge");
    let mut ws_cfg = WebSocketConfig::default();
    ws_cfg.max_frame_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    ws_cfg.max_message_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);

    // 1. Direct LAN / intranet `/ws/e2ee` (Happy-Eyeballs concurrent race capped at 2.2s so
    //    stale/blackhole endpoints never exhaust the client's 10s PeerBridgeOpen timeout)
    let direct_endpoints = prepare_direct_peer_endpoints(&row.direct_endpoints);
    if !direct_endpoints.is_empty() {
        let mut set = tokio::task::JoinSet::new();
        for (idx, ep) in direct_endpoints.into_iter().enumerate() {
            let e2ee_url = direct_ws_to_e2ee_url(&ep);
            let stagger_ms = (idx as u64) * 60;
            set.spawn(async move {
                if stagger_ms > 0 {
                    tokio::time::sleep(Duration::from_millis(stagger_ms)).await;
                }
                match tokio::time::timeout(
                    Duration::from_millis(1500),
                    connect_async_with_config(&e2ee_url, Some(ws_cfg), false),
                )
                .await
                {
                    Ok(Ok((ws, _))) => Ok(ws),
                    Ok(Err(e)) => Err(anyhow::Error::from(e)),
                    Err(_) => Err(anyhow::anyhow!("timeout connecting to peer {e2ee_url}")),
                }
            });
        }

        let direct_deadline = tokio::time::Instant::now() + Duration::from_millis(2200);
        loop {
            match tokio::time::timeout_at(direct_deadline, set.join_next()).await {
                Ok(Some(Ok(Ok(ws)))) => {
                    set.abort_all();
                    return Ok((RelayWsStream::Direct(Box::new(ws)), None));
                }
                Ok(Some(Ok(Err(e)))) => last_err = e,
                Ok(Some(Err(_))) => {}
                Ok(None) => break,
                Err(_) => {
                    last_err = anyhow::anyhow!("timed out probing peer direct /ws/e2ee endpoints");
                    break;
                }
            }
        }
        set.abort_all();
    }

    // 2. Relay endpoint reachable by this bridge host
    if let Some(ref relay_url) = row.relay_url {
        match RelayConnector::connect(relay_url).await {
            Ok(connector) => {
                let path = format!("/v1/client/{}", row.daemon_pubkey_b64);
                match connector.open_ws(&path).await {
                    Ok(ws) => return Ok((ws, None)),
                    Err(e) => last_err = e.into(),
                }
            }
            Err(e) => last_err = e.into(),
        }
    }

    // 3. SSH local forward fallback (e.g. jump/bastion host or LAN SSH reachable from bridge)
    if let Some(alias) = row
        .ssh_alias
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        match open_ssh_forward_tunnel(alias, row.remote_daemon_port.unwrap_or(6868)).await {
            Ok((local_port, guard)) => {
                let url = format!("ws://127.0.0.1:{local_port}/ws/e2ee");
                match tokio::time::timeout(
                    Duration::from_secs(3),
                    connect_async_with_config(&url, Some(ws_cfg), false),
                )
                .await
                {
                    Ok(Ok((ws, _))) => {
                        return Ok((RelayWsStream::Direct(Box::new(ws)), Some(guard)));
                    }
                    Ok(Err(e)) => last_err = e.into(),
                    Err(_) => last_err = anyhow::anyhow!("timeout dialing SSH-tunneled /ws/e2ee"),
                }
            }
            Err(e) => last_err = e,
        }
    }

    Err(last_err)
}

/// Connect to a remote peer Orbit Daemon via direct endpoints first, falling back to Noise NK Relay
/// and then SSH local forwarding if configured.
async fn connect_to_peer_daemon(
    row: &StoredConnectedHost,
    self_host_id: &str,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    let mut last_err = anyhow::anyhow!("no reachable endpoints");

    // 1. Direct WebSocket endpoints (Happy-Eyeballs concurrent racing capped at 2.5s)
    let direct_endpoints = prepare_direct_peer_endpoints(&row.direct_endpoints);
    let peer_mesh_id = (!row.mesh_id.trim().is_empty()).then(|| row.mesh_id.clone());
    if !direct_endpoints.is_empty() {
        let mut set = tokio::task::JoinSet::new();
        for (idx, ep) in direct_endpoints.into_iter().enumerate() {
            let secret = row.pairing_secret.clone();
            let self_id = self_host_id.to_string();
            let mid = peer_mesh_id.clone();
            let stagger_ms = (idx as u64) * 60;
            set.spawn(async move {
                if stagger_ms > 0 {
                    tokio::time::sleep(Duration::from_millis(stagger_ms)).await;
                }
                let res = match tokio::time::timeout(
                    Duration::from_millis(1500),
                    connect_direct_peer(&ep, &secret, &self_id, mid.as_deref(), None),
                )
                .await
                {
                    Ok(r) => r,
                    Err(_) => Err(anyhow::anyhow!("timeout connecting direct peer `{ep}`")),
                };
                (ep, res)
            });
        }

        let direct_deadline = tokio::time::Instant::now() + Duration::from_millis(2500);
        loop {
            match tokio::time::timeout_at(direct_deadline, set.join_next()).await {
                Ok(Some(Ok((ep, Ok((info, tx, rx)))))) => {
                    if let Some(ref pinned) = row.host_id
                        && pinned != &info.host_id
                    {
                        last_err = anyhow::anyhow!(
                            "direct endpoint `{ep}` belongs to `{}` instead of pinned `{pinned}`",
                            info.host_id
                        );
                        continue;
                    }
                    set.abort_all();
                    return Ok((info, tx, rx));
                }
                Ok(Some(Ok((_, Err(e))))) => last_err = e,
                Ok(Some(Err(_))) => {}
                Ok(None) => break,
                Err(_) => {
                    last_err = anyhow::anyhow!("timed out probing peer direct endpoints");
                    break;
                }
            }
        }
        set.abort_all();
    }

    // 2. Noise NKpsk0 E2EE Relay fallback (supports `ws://`, `wss://`, and zero-port `ssh+relay://`)
    if let Some(ref relay_url) = row.relay_url {
        match connect_relay_peer(
            relay_url,
            &row.daemon_pubkey_b64,
            &row.pairing_secret,
            self_host_id,
            peer_mesh_id.as_deref(),
        )
        .await
        {
            Ok(conn) => return Ok(conn),
            Err(e) => last_err = e,
        }
    }

    // 3. SSH local forward fallback when no direct/relay route succeeded
    if let Some(alias) = row
        .ssh_alias
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        match open_ssh_forward_tunnel(alias, row.remote_daemon_port.unwrap_or(6868)).await {
            Ok((local_port, guard)) => {
                let url = format!("ws://127.0.0.1:{local_port}/ws");
                match connect_direct_peer(
                    &url,
                    &row.pairing_secret,
                    self_host_id,
                    peer_mesh_id.as_deref(),
                    Some(guard),
                )
                .await
                {
                    Ok((info, tx, rx)) => return Ok((info, tx, rx)),
                    Err(e) => last_err = e,
                }
            }
            Err(e) => last_err = e,
        }
    }

    Err(last_err)
}

async fn connect_direct_peer(
    ws_url: &str,
    pairing_secret: &str,
    self_host_id: &str,
    mesh_id: Option<&str>,
    ssh_guard: Option<SshForwardGuard>,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    let secret = pairing_secret.trim();
    if secret.is_empty() {
        anyhow::bail!("missing pairing_secret for direct peer WebSocket authentication");
    }

    let normalized_url = orbit_crypto::normalize_ws_endpoint(ws_url);
    let mut req = normalized_url.as_str().into_client_request()?;
    let auth_header = HeaderValue::from_str(&format!("Bearer {secret}"))
        .map_err(|e| anyhow::anyhow!("invalid pairing_secret header value: {e}"))?;
    req.headers_mut().insert(AUTHORIZATION, auth_header);

    let mut ws_cfg = WebSocketConfig::default();
    ws_cfg.max_frame_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    ws_cfg.max_message_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    let (ws, _) = tokio::time::timeout(
        Duration::from_secs(2),
        connect_async_with_config(req, Some(ws_cfg), false),
    )
    .await??;
    let (mut sink, mut stream) = ws.split();

    let hello = WireMessage::Hello {
        client_id: format!("daemon-mesh-{self_host_id}"),
        client_name: format!("Orbit Daemon Mesh ({self_host_id})"),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        mesh_hosts: None,
    };
    tokio::time::timeout(
        Duration::from_secs(5),
        sink.send(TungMsg::Text(serde_json::to_string(&hello)?.into())),
    )
    .await??;

    let host_info = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(Ok(msg)) = stream.next().await {
            let decoded = match msg {
                TungMsg::Text(t) => serde_json::from_str::<WireMessage>(&t).ok(),
                TungMsg::Binary(b) if !b.is_empty() && b[0] == DIRECT_BIN_ZSTD_WIRE => {
                    WireMessage::decode_zstd(&b[1..]).ok()
                }
                _ => None,
            };
            if let Some(WireMessage::Welcome { host }) = decoded {
                return Some(host);
            }
        }
        None
    })
    .await?
    .ok_or_else(|| anyhow::anyhow!("peer closed before Welcome"))?;

    let (out_tx, mut out_rx) = mpsc::channel::<WireMessage>(256);
    let (in_tx, in_rx) = mpsc::channel::<WireMessage>(512);

    tokio::spawn(async move {
        let _keep_ssh = ssh_guard;
        while let Some(msg) = out_rx.recv().await {
            if let Ok(z) = msg.encode_zstd(3) {
                let mut frame = Vec::with_capacity(1 + z.len());
                frame.push(DIRECT_BIN_ZSTD_WIRE);
                frame.extend_from_slice(&z);
                if sink.send(TungMsg::Binary(frame.into())).await.is_err() {
                    break;
                }
            }
        }
    });

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = in_tx.closed() => break,
                item = stream.next() => {
                    match item {
                        Some(Ok(msg)) => {
                            let decoded = match msg {
                                TungMsg::Text(t) => serde_json::from_str::<WireMessage>(&t).ok(),
                                TungMsg::Binary(b) if !b.is_empty() && b[0] == DIRECT_BIN_ZSTD_WIRE => {
                                    WireMessage::decode_zstd(&b[1..]).ok()
                                }
                                TungMsg::Close(_) => break,
                                _ => None,
                            };
                            if let Some(wire) = decoded
                                && in_tx.send(wire).await.is_err()
                            {
                                break;
                            }
                        }
                        Some(Err(_)) | None => break,
                    }
                }
            }
        }
    });

    Ok((host_info, out_tx, in_rx))
}

async fn connect_relay_peer(
    relay_base: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    self_host_id: &str,
    mesh_id: Option<&str>,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    if pairing_secret.trim().is_empty() {
        anyhow::bail!("missing pairing_secret for relay peer E2EE authentication");
    }
    let pubkey_bytes = orbit_crypto::decode_key_32(daemon_pubkey_b64)?;
    let (hs, msg1) = ClientHandshake::new(&pubkey_bytes, pairing_secret)?;

    let connector = RelayConnector::connect(relay_base).await?;
    let path = format!("/v1/client/{daemon_pubkey_b64}");
    let ws = connector.open_ws(&path).await?;
    let (mut sink, mut stream) = ws.split();

    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(msg1.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending Noise msg1"))??;

    let msg2 = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(item) = stream.next().await {
            match item? {
                TungMsg::Binary(b) => return Ok::<_, anyhow::Error>(b),
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let is_unauth = frame.as_ref().is_some_and(|f| {
                        f.code == CloseCode::Policy || f.reason.eq_ignore_ascii_case("unauthorized")
                    });
                    if is_unauth {
                        anyhow::bail!("relay peer E2EE authentication rejected (unauthorized)");
                    }
                    anyhow::bail!("relay closed before Noise msg2");
                }
                _ => anyhow::bail!("unexpected frame before Noise msg2"),
            }
        }
        anyhow::bail!("relay closed before Noise msg2")
    })
    .await
    .map_err(|_| anyhow::anyhow!("timed out waiting for Noise msg2"))??;

    let chan = Arc::new(Mutex::new(hs.finalize(&msg2)?));

    // Send Hello inside E2EE channel
    let hello = WireMessage::Hello {
        client_id: format!("daemon-mesh-{self_host_id}"),
        client_name: format!("Orbit Daemon Mesh ({self_host_id})"),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        mesh_hosts: None,
    };
    let plain = hello.encode_e2ee(true)?;
    let ct = chan.lock().await.seal_record(&plain)?;
    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(ct.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending E2EE Hello"))??;

    let host_info = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(Ok(m)) = stream.next().await {
            if let TungMsg::Binary(ct) = m
                && let Ok(p) = chan.lock().await.open_record(&ct)
                && let Ok(WireMessage::Welcome { host }) = WireMessage::decode_e2ee(&p)
            {
                return Some(host);
            }
        }
        None
    })
    .await?
    .ok_or_else(|| anyhow::anyhow!("relay peer closed before Welcome"))?;

    let (out_tx, mut out_rx) = mpsc::channel::<WireMessage>(256);
    let (in_tx, in_rx) = mpsc::channel::<WireMessage>(512);

    let chan_w = Arc::clone(&chan);
    tokio::spawn(async move {
        let _keep_connector = connector;
        while let Some(msg) = out_rx.recv().await {
            let plain = match msg.encode_e2ee(true) {
                Ok(frame) => frame,
                Err(_) => continue,
            };
            let Ok(ct) = chan_w.lock().await.seal_record(&plain) else {
                break;
            };
            if sink.send(TungMsg::Binary(ct.into())).await.is_err() {
                break;
            }
        }
    });

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = in_tx.closed() => break,
                item = stream.next() => {
                    match item {
                        Some(Ok(TungMsg::Binary(ct))) => {
                            if let Ok(p) = chan.lock().await.open_record(&ct)
                                && let Ok(wire) = WireMessage::decode_e2ee(&p)
                                && in_tx.send(wire).await.is_err()
                            {
                                break;
                            }
                        }
                        Some(Ok(TungMsg::Close(_))) | Some(Err(_)) | None => break,
                        Some(Ok(_)) => {}
                    }
                }
            }
        }
    });

    Ok((host_info, out_tx, in_rx))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemotePeerUpgradeOutcome {
    Upgraded {
        from_version: String,
        target_version: String,
    },
    AlreadyUpToDate {
        version: String,
    },
    SkippedDisabled,
    Failed(String),
}

#[derive(Debug, Clone)]
pub struct RemotePeerUpgradeReport {
    pub label: String,
    pub host_id: Option<String>,
    pub outcome: RemotePeerUpgradeOutcome,
}

fn compare_semver_triplet(a: &str, b: &str) -> std::cmp::Ordering {
    fn parse_parts(v: &str) -> [u32; 3] {
        let clean = v
            .trim()
            .trim_start_matches(['v', 'V'])
            .split(['+', '-'])
            .next()
            .unwrap_or("0.0.0");
        let mut it = clean.split('.');
        [
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
            it.next().and_then(|s| s.parse().ok()).unwrap_or(0),
        ]
    }
    parse_parts(a).cmp(&parse_parts(b))
}

/// Connect to every enabled daemon-to-daemon Connected Host in `store` concurrently and trigger
/// `WireMessage::UpgradeDaemon` on each reachable peer (direct WS, Noise NK Relay, or `ssh+relay://`).
pub async fn upgrade_all_saved_connected_hosts(
    store: &OrbitStore,
    self_host_id: &str,
    target_version: &str,
    force: bool,
) -> anyhow::Result<Vec<RemotePeerUpgradeReport>> {
    let mesh_id = resolve_mesh_id_from_store(store, None)?;
    upgrade_all_saved_connected_hosts_for_mesh(store, self_host_id, &mesh_id, target_version, force)
        .await
}

pub async fn upgrade_all_saved_connected_hosts_for_mesh(
    store: &OrbitStore,
    self_host_id: &str,
    mesh_id: &str,
    target_version: &str,
    force: bool,
) -> anyhow::Result<Vec<RemotePeerUpgradeReport>> {
    let saved = store.list_connected_hosts_for_mesh(mesh_id)?;
    let target = target_version
        .trim()
        .trim_start_matches(['v', 'V'])
        .to_string();

    let mut handles = Vec::with_capacity(saved.len());
    for row in saved {
        let self_id = self_host_id.to_string();
        let target_ver = target.clone();
        handles.push(tokio::spawn(async move {
            let label = row.label.clone();
            let host_id = row.host_id.clone();
            if !row.enabled {
                return RemotePeerUpgradeReport {
                    label,
                    host_id,
                    outcome: RemotePeerUpgradeOutcome::SkippedDisabled,
                };
            }
            let outcome = upgrade_single_saved_peer(&row, &self_id, &target_ver, force).await;
            RemotePeerUpgradeReport {
                label,
                host_id,
                outcome,
            }
        }));
    }

    let mut reports = Vec::with_capacity(handles.len());
    for h in handles {
        match h.await {
            Ok(rep) => reports.push(rep),
            Err(e) => reports.push(RemotePeerUpgradeReport {
                label: "unknown".to_string(),
                host_id: None,
                outcome: RemotePeerUpgradeOutcome::Failed(format!("upgrade task aborted: {e}")),
            }),
        }
    }
    Ok(reports)
}

async fn upgrade_single_saved_peer(
    row: &StoredConnectedHost,
    self_host_id: &str,
    target_version: &str,
    force: bool,
) -> RemotePeerUpgradeOutcome {
    let (host_info, tx, mut rx) = match connect_to_peer_daemon(row, self_host_id).await {
        Ok(conn) => conn,
        Err(e) => {
            return RemotePeerUpgradeOutcome::Failed(format!("unreachable ({e})"));
        }
    };

    if let Some(ref pinned) = row.host_id
        && pinned != &host_info.host_id
    {
        return RemotePeerUpgradeOutcome::Failed(format!(
            "pinned host identity mismatch: expected `{pinned}`, got `{}`",
            host_info.host_id
        ));
    }

    let current_ver = host_info
        .daemon_version
        .trim()
        .trim_start_matches(['v', 'V'])
        .to_string();

    if !force
        && !target_version.is_empty()
        && compare_semver_triplet(&current_ver, target_version) != std::cmp::Ordering::Less
    {
        return RemotePeerUpgradeOutcome::AlreadyUpToDate {
            version: current_ver,
        };
    }

    let req_id = Uuid::new_v4();
    let msg = WireMessage::UpgradeDaemon {
        request_id: req_id,
        target_version: if target_version.is_empty() {
            None
        } else {
            Some(target_version.to_string())
        },
    };
    if let Err(e) = tx.send(msg).await {
        return RemotePeerUpgradeOutcome::Failed(format!("failed to send UpgradeDaemon: {e}"));
    }

    let wait_res = tokio::time::timeout(Duration::from_secs(95), async {
        while let Some(incoming) = rx.recv().await {
            match incoming {
                WireMessage::Ack { request_id } if request_id == req_id => return Ok(()),
                WireMessage::RpcError {
                    request_id: Some(r),
                    message,
                    ..
                } if r == req_id => return Err(message),
                _ => {}
            }
        }
        // Connection drop right after daemon spawns hot-restart is expected & healthy.
        Ok(())
    })
    .await;

    match wait_res {
        Ok(Ok(())) => RemotePeerUpgradeOutcome::Upgraded {
            from_version: current_ver,
            target_version: target_version.to_string(),
        },
        Ok(Err(rpc_err)) => RemotePeerUpgradeOutcome::Failed(rpc_err),
        Err(_) => RemotePeerUpgradeOutcome::Failed(
            "timed out waiting for remote daemon self-upgrade".to_string(),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compare_semver_triplet_orders_correctly() {
        assert_eq!(
            compare_semver_triplet("0.7.0", "0.7.1"),
            std::cmp::Ordering::Less
        );
        assert_eq!(
            compare_semver_triplet("v0.7.1", "0.7.1"),
            std::cmp::Ordering::Equal
        );
        assert_eq!(
            compare_semver_triplet("0.8.0-rc.1", "0.7.9"),
            std::cmp::Ordering::Greater
        );
    }

    #[test]
    fn extract_response_request_id_recognizes_agent_forked() {
        let req_id = Uuid::new_v4();
        let now = Utc::now();
        let msg = WireMessage::AgentForked {
            request_id: req_id,
            agent: orbit_protocol::AgentSummary {
                agent_id: "ag_fork".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/repo".into(),
                title: "Forked".into(),
                provider: orbit_protocol::ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 2,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels: HashMap::new(),
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                read_seq: 2,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: Some("ag_src".into()),
                forked_at_seq: Some(2),
                acp_agent_id: None,
                has_pending_async_work: false,
            },
            workspace: None,
        };
        assert_eq!(extract_response_request_id(&msg), Some(req_id));
    }

    #[test]
    fn extract_response_request_id_recognizes_workspace_file_responses() {
        let req_id = Uuid::new_v4();
        let read_resp = WireMessage::WorkspaceFileContentResponse {
            request_id: req_id,
            cwd: "/tmp/repo".into(),
            path: "a.rs".into(),
            resolved_path: "/tmp/repo/a.rs".into(),
            content_kind: "text".into(),
            mime_type: Some("text/plain".into()),
            content: "fn main() {}\n".into(),
            size_bytes: 13,
            truncated: false,
            etag: Some("abc".into()),
            mtime_unix_ms: Some(1),
            writable: true,
            line_ending: Some("lf".into()),
            offset_bytes: 0,
            next_offset_bytes: 13,
            etag_mismatch: false,
        };
        let write_resp = WireMessage::WorkspaceFileWritten {
            request_id: req_id,
            cwd: "/tmp/repo".into(),
            path: "a.rs".into(),
            etag: "def".into(),
            size_bytes: 14,
            mtime_unix_ms: Some(2),
            conflict: None,
        };
        let mutate_resp = WireMessage::WorkspaceEntryMutated {
            request_id: req_id,
            cwd: "/tmp/repo".into(),
            path: "a.rs".into(),
            new_path: Some("b.rs".into()),
            action: "renamed".into(),
        };
        assert_eq!(extract_response_request_id(&read_resp), Some(req_id));
        assert_eq!(extract_response_request_id(&write_resp), Some(req_id));
        assert_eq!(extract_response_request_id(&mutate_resp), Some(req_id));
    }

    #[test]
    fn extract_response_request_id_recognizes_external_mcp_responses() {
        let req_id = Uuid::new_v4();
        let snap = WireMessage::ExternalMcpServersSnapshot {
            request_id: req_id,
            servers: Vec::new(),
        };
        let probe = WireMessage::ExternalMcpProbeResponse {
            request_id: req_id,
            server_id: "orbit_user:github".into(),
            result: orbit_protocol::McpProbeResult {
                ok: true,
                server_name: Some("github".into()),
                server_version: Some("1.0.0".into()),
                protocol_version: Some("2025-03-26".into()),
                tools: Vec::new(),
                latency_ms: 12,
                error: None,
                probed_at_ms: 1_760_000_000_000,
            },
        };
        assert_eq!(extract_response_request_id(&snap), Some(req_id));
        assert_eq!(extract_response_request_id(&probe), Some(req_id));
    }

    #[test]
    fn extract_response_request_id_recognizes_conditional_timer_responses() {
        let req_id = Uuid::new_v4();
        let rec = orbit_protocol::ConditionalTimerRecord {
            timer_id: "tmr_1".into(),
            agent_id: "ag_1".into(),
            workspace_id: "ws_1".into(),
            prompt: "Ping".into(),
            duration_seconds: 60,
            condition: orbit_protocol::TimerCondition::AnyMessage,
            state: orbit_protocol::ConditionalTimerState::Armed,
            created_at_ms: 1,
            fire_at_ms: 61_000,
            resolved_at_ms: None,
            resolved_reason: None,
        };
        assert_eq!(
            extract_response_request_id(&WireMessage::ConditionalTimerCreated {
                request_id: req_id,
                timer: rec.clone(),
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::ConditionalTimersSnapshot {
                request_id: req_id,
                timers: vec![rec.clone()],
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::ConditionalTimerUpdated {
                request_id: req_id,
                timer: rec,
            }),
            Some(req_id)
        );
    }

    #[test]
    fn extract_response_request_id_recognizes_browser_responses() {
        let req_id = Uuid::new_v4();
        let sess = orbit_protocol::BrowserSessionSummary {
            session_id: "br_1".into(),
            agent_id: Some("ag_1".into()),
            url: "http://localhost:3000".into(),
            title: "App".into(),
            viewport_width: 1280,
            viewport_height: 800,
            headless: true,
            element_count: 1,
            console_errors: Vec::new(),
            recent_actions: Vec::new(),
            last_screenshot_base64: None,
            updated_at_ms: 1,
        };
        assert_eq!(
            extract_response_request_id(&WireMessage::BrowserSessionsSnapshot {
                request_id: req_id,
                sessions: vec![sess.clone()],
                policy: orbit_protocol::BrowserPolicyConfig::default(),
                chrome_binary: None,
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::BrowserSessionUpdated {
                request_id: req_id,
                session: sess.clone(),
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::BrowserActionResponse {
                request_id: req_id,
                session: sess,
                elements: Vec::new(),
                screenshot_base64: None,
                text_excerpt: None,
                captcha_detected: false,
                picked_element: None,
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::PreviewTunnelOpened {
                request_id: req_id,
                tunnel_id: Uuid::new_v4(),
                target_port: 5173,
            }),
            Some(req_id)
        );
    }

    #[test]
    fn extract_response_request_id_recognizes_workflow_responses() {
        let req_id = Uuid::new_v4();
        let run = orbit_protocol::WorkflowRunRecord {
            run_id: "wf_1".into(),
            name: "Batch".into(),
            kind: orbit_protocol::WorkflowKind::BatchCsv,
            workspace_cwd: "/tmp/repo".into(),
            owner_agent_id: None,
            status: orbit_protocol::WorkflowRunStatus::Running,
            max_concurrency: 2,
            verify_command: None,
            winner_step_id: None,
            steps: Vec::new(),
            created_at_ms: 1,
            updated_at_ms: 1,
            finished_at_ms: None,
        };
        assert_eq!(
            extract_response_request_id(&WireMessage::WorkflowRunUpdated {
                request_id: req_id,
                run: run.clone(),
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::WorkflowRunsSnapshot {
                request_id: req_id,
                runs: vec![run],
            }),
            Some(req_id)
        );
    }

    #[test]
    fn prepare_direct_peer_endpoints_filters_tun_benchmark_and_orders_tiers() {
        let prepared = prepare_direct_peer_endpoints(&[
            "ws://198.18.0.1:6868/ws".into(),
            "192.168.139.5:6868".into(),
            "ws://192.168.50.50:6868/ws".into(),
            "ws://198.19.10.1:6868/ws".into(),
            "127.0.0.1:6868".into(),
            "ws://192.168.50.50:6868/ws".into(),
            "".into(),
        ]);
        assert_eq!(
            prepared,
            vec![
                "ws://127.0.0.1:6868/ws",
                "ws://192.168.50.50:6868/ws",
                "ws://192.168.139.5:6868/ws",
            ]
        );
    }

    #[test]
    fn extract_response_request_id_recognizes_mesh_token_responses() {
        let req_id = Uuid::new_v4();
        let summary = orbit_protocol::MeshTokenSummary {
            token_id: "mt_test".into(),
            mesh_id: "mesh_alice".into(),
            peer_host_id: "host_devbox".into(),
            label: "Devbox".into(),
            allowed_host_ids: vec![],
            created_at: Utc::now(),
            expires_at: None,
            revoked_at: None,
            last_used_at: None,
        };
        assert_eq!(
            extract_response_request_id(&WireMessage::MeshTokenIssued {
                request_id: req_id,
                token: summary.clone(),
                secret: "tok_secret".into(),
            }),
            Some(req_id)
        );
        assert_eq!(
            extract_response_request_id(&WireMessage::MeshTokensSnapshot {
                request_id: req_id,
                tokens: vec![summary],
            }),
            Some(req_id)
        );
    }

    #[tokio::test]
    async fn sync_mesh_members_lww_tombstones_colliding_labels_and_fail_closed() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
        let mgr = ConnectedHostsManager::new("host_devbox".into(), Arc::clone(&store));

        // 1. Alice and Bob both register peers labeled "MacBook Pro" with distinct host_ids
        let alice_members = vec![MeshMemberSpec {
            host_id: "host_mac_alice".into(),
            label: "MacBook Pro".into(),
            daemon_pubkey_b64: "pk_alice".into(),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example.com".into()),
            auth_secret: "tok_alice".into(),
            token_id: Some("mt_alice".into()),
            ssh_alias: None,
            remote_daemon_port: None,
            hostname: Some("alice-mac.local".into()),
            available_providers: vec![orbit_protocol::ProviderKind::ClaudeCode],
            updated_at_ms: 100,
        }];
        let bob_members = vec![MeshMemberSpec {
            host_id: "host_mac_bob".into(),
            label: "MacBook Pro".into(),
            daemon_pubkey_b64: "pk_bob".into(),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example.com".into()),
            auth_secret: "tok_bob".into(),
            token_id: Some("mt_bob".into()),
            ssh_alias: None,
            remote_daemon_port: None,
            hostname: Some("bob-mac.local".into()),
            available_providers: vec![orbit_protocol::ProviderKind::Codex],
            updated_at_ms: 100,
        }];

        let (alice_sum, _) = mgr
            .sync_mesh_members("mesh_alice", alice_members, HashMap::new())
            .await
            .expect("sync alice");
        assert_eq!(alice_sum.len(), 1);
        assert_eq!(
            alice_sum[0].available_providers,
            vec![orbit_protocol::ProviderKind::ClaudeCode]
        );
        assert_eq!(alice_sum[0].hostname.as_deref(), Some("alice-mac.local"));

        let (bob_sum, _) = mgr
            .sync_mesh_members("mesh_bob", bob_members, HashMap::new())
            .await
            .expect("sync bob");
        assert_eq!(bob_sum.len(), 1);

        // Unscoped resolve must fail closed when >= 2 meshes exist
        assert!(mgr.resolve_effective_mesh_id(None).is_err());
        assert!(mgr.resolve_host_id("MacBook Pro").await.is_none());

        // Scoped resolution disambiguates identical labels cleanly
        let alice_scope = MeshScope::new("mesh_alice", []).expect("scope");
        let bob_scope = MeshScope::new("mesh_bob", []).expect("scope");
        assert_eq!(
            mgr.resolve_host_id_for_scope(Some(&alice_scope), "MacBook Pro")
                .await
                .expect("resolve alice host")
                .as_deref(),
            Some("host_mac_alice")
        );
        assert_eq!(
            mgr.resolve_host_id_for_scope(Some(&bob_scope), "MacBook Pro")
                .await
                .expect("resolve bob host")
                .as_deref(),
            Some("host_mac_bob")
        );

        // 2. Delete Alice's member at ts=200; stale iPhone sync at ts=150 MUST NOT resurrect it
        let mut removals = HashMap::new();
        removals.insert("host_mac_alice".to_string(), 200);
        let (after_del, removed_regs) = mgr
            .sync_mesh_members("mesh_alice", vec![], removals)
            .await
            .expect("delete");
        assert!(after_del.is_empty());
        assert_eq!(removed_regs.len(), 1);

        let stale_iphone = vec![MeshMemberSpec {
            host_id: "host_mac_alice".into(),
            label: "MacBook Pro".into(),
            daemon_pubkey_b64: "pk_alice".into(),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example.com".into()),
            auth_secret: "tok_old".into(),
            token_id: Some("mt_old".into()),
            ssh_alias: None,
            remote_daemon_port: None,
            hostname: Some("alice-mac.local".into()),
            available_providers: vec![],
            updated_at_ms: 150,
        }];
        let (after_stale, _) = mgr
            .sync_mesh_members("mesh_alice", stale_iphone, HashMap::new())
            .await
            .expect("stale sync");
        assert!(after_stale.is_empty());

        // 3. Re-add at ts=300 clears tombstone cleanly
        let re_add = vec![MeshMemberSpec {
            host_id: "host_mac_alice".into(),
            label: "Alice Mac Rebuilt".into(),
            daemon_pubkey_b64: "pk_alice".into(),
            direct_endpoints: vec![],
            relay_url: Some("wss://relay.example.com".into()),
            auth_secret: "tok_new".into(),
            token_id: Some("mt_new".into()),
            ssh_alias: None,
            remote_daemon_port: None,
            hostname: Some("alice-mac.local".into()),
            available_providers: vec![],
            updated_at_ms: 300,
        }];
        let (after_readd, _) = mgr
            .sync_mesh_members("mesh_alice", re_add, HashMap::new())
            .await
            .expect("readd");
        assert_eq!(after_readd.len(), 1);
        assert_eq!(after_readd[0].label, "Alice Mac Rebuilt");
    }

    #[tokio::test]
    async fn resolve_effective_mesh_id_legacy_default_and_enabled_only_rules() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Arc::new(OrbitStore::open(dir.path().join("orbit.sqlite")).expect("open"));
        let mgr = ConnectedHostsManager::new("host_devbox".into(), Arc::clone(&store));

        let insert_row =
            |reg_id: &str, mesh_id: &str, host_id: &str, label: &str, enabled: bool| {
                let now = chrono::Utc::now();
                store
                    .upsert_connected_host(&StoredConnectedHost {
                        registration_id: reg_id.into(),
                        mesh_id: mesh_id.into(),
                        host_id: Some(host_id.into()),
                        label: label.into(),
                        daemon_pubkey_b64: format!("pk_{host_id}"),
                        direct_endpoints: Vec::new(),
                        relay_url: Some("wss://relay.example.com".into()),
                        pairing_secret: "sec".into(),
                        token_id: None,
                        ssh_alias: None,
                        remote_daemon_port: None,
                        cached_hostname: None,
                        cached_providers: Vec::new(),
                        updated_at_ms: 100,
                        enabled,
                        created_at: now,
                        updated_at: now,
                    })
                    .expect("upsert connected host");
            };

        // Case 1: ["default", "fleet_a"] -> unscoped falls back to "default"
        insert_row("reg_def", "default", "host_legacy", "Legacy Peer", true);
        insert_row("reg_fa", "fleet_a", "host_fa", "Alice Peer", true);
        assert_eq!(
            mgr.resolve_effective_mesh_id(None)
                .expect("resolve default"),
            "default"
        );
        assert_eq!(
            resolve_mesh_id_from_store(&store, None).expect("store resolve default"),
            "default"
        );

        // Case 2: ["default", "fleet_a", "fleet_b"] -> unscoped still resolves "default",
        // while explicit fleet_a / fleet_b remain strictly isolated
        insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", true);
        assert_eq!(
            mgr.resolve_effective_mesh_id(None)
                .expect("resolve default among 3 meshes"),
            "default"
        );
        let fa_scope = MeshScope::new("fleet_a", Vec::<String>::new()).expect("fa scope");
        let fb_scope = MeshScope::new("fleet_b", Vec::<String>::new()).expect("fb scope");
        assert_eq!(
            mgr.resolve_host_id_for_scope(Some(&fa_scope), "Bob Peer")
                .await
                .expect("fa query bob"),
            None
        );
        assert_eq!(
            mgr.resolve_host_id_for_scope(Some(&fb_scope), "Bob Peer")
                .await
                .expect("fb query bob")
                .as_deref(),
            Some("host_fb")
        );

        // Case 3: Disabled "default" + disabled "fleet_b" -> only enabled "fleet_a" active -> resolves "fleet_a"
        insert_row("reg_def", "default", "host_legacy", "Legacy Peer", false);
        insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", false);
        assert_eq!(
            mgr.resolve_effective_mesh_id(None)
                .expect("resolve sole enabled fleet_a"),
            "fleet_a"
        );

        // Case 4: ["mesh_alice", "mesh_bob"] with no "default" -> STILL fails closed for unscoped
        store.delete_connected_host("reg_def").expect("del def");
        insert_row("reg_fb", "fleet_b", "host_fb", "Bob Peer", true);
        let err = mgr
            .resolve_effective_mesh_id(None)
            .expect_err("non-default multiple meshes must still fail closed");
        assert!(
            err.to_string().contains("multiple isolated meshes"),
            "unexpected error: {err}"
        );
    }
}
