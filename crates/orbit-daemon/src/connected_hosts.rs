//! Daemon-to-Daemon Connected Hosts (Multi-Host Fleet Mesh) for cross-host agent orchestration.
//!
//! Each enabled registration maintains one persistent outbound link to the target Daemon
//! (direct WebSocket or Noise NK E2EE Relay / `ssh+relay://`), pins its remote `host_id`,
//! supports correlated single-hop `WireMessage` RPC forwarding, and broadcasts remote
//! `AgentUpdated` / `TimelineLive` events for cross-host Finish Subscriptions.

use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_crypto::PairingOffer;
use orbit_protocol::{
    AgentSummary, ConnectedHostStatus, ConnectedHostSummary, HostInfo, MeshMemberSpec, MeshScope,
    TimelineEvent, WireMessage,
};
use orbit_store::{DEFAULT_MESH_ID, OrbitStore, StoredConnectedHost};
use tokio::sync::{RwLock, broadcast, mpsc};
use tokio::task::AbortHandle;
use uuid::Uuid;

mod link;
mod rpc;
#[cfg(test)]
mod rpc_tests;
#[cfg(test)]
mod tests;
mod transport;
mod upgrade;

use rpc::PendingRpcs;
pub(crate) use transport::connect_peer_e2ee_ws;
use transport::connect_to_peer_daemon;
#[cfg(test)]
use transport::prepare_direct_peer_endpoints;
pub use upgrade::{
    RemotePeerUpgradeOutcome, RemotePeerUpgradeReport, upgrade_all_saved_connected_hosts,
    upgrade_all_saved_connected_hosts_for_mesh,
};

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
    pending_rpcs: Arc<PendingRpcs>,
    abort_handle: Option<AbortHandle>,
}

impl Drop for LiveHostLink {
    fn drop(&mut self) {
        if let Some(task) = &self.abort_handle {
            task.abort();
        }
        // Aborting a connection task skips its normal disconnect path.
        self.pending_rpcs.clear();
    }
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
            self.restart_link_task(host).await;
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
        self.links.write().await.remove(registration_id);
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
                if inc.updated_at_ms <= effective_del_ts {
                    incoming_by_host.remove(hid);
                } else if by_host.contains_key(hid) {
                    // An update can reuse the existing registration. A new peer must
                    // first supply a complete record before it can supersede a deletion.
                    continue;
                }
            }

            if let Some(existing) = by_host.get(hid)
                && existing.updated_at_ms > effective_del_ts
            {
                continue;
            }

            self.store
                .upsert_mesh_tombstone(&effective_mesh_id, hid, effective_del_ts)?;
            if let Some(existing) = by_host.remove(hid) {
                self.links.write().await.remove(&existing.registration_id);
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
            let tombstone = self.store.get_mesh_tombstone(&effective_mesh_id, &hid)?;
            if tombstone.is_some_and(|ts| m.updated_at_ms <= ts) {
                continue;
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

            let (row, restart) = if let Some(ex) = existing {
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
                (updated, transport_changed)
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
                (created, true)
            };

            self.store.upsert_connected_host(&row)?;
            if tombstone.is_some()
                && let Some(host_id) = &row.host_id
            {
                self.store
                    .clear_mesh_tombstone(&effective_mesh_id, host_id)?;
            }
            if restart {
                self.restart_link_task(row.clone()).await;
            }
            let links = self.links.read().await;
            let summary = build_summary(&row, links.get(&row.registration_id));
            let _ = self
                .status_updates_tx
                .send((effective_mesh_id.clone(), summary));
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

        let (tx, mut rpc) = loop {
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
                            // Register under the read lock so replacement cannot miss this call.
                            Ok(Ok((tx, link.pending_rpcs.register(request_id)?)))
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

        // A busy writer must not extend the budget already spent waiting for the link.
        tokio::time::timeout(remaining_timeout, async {
            // A disabled or replaced link can still have a full writer queue.
            let reply = tokio::select! {
                biased;
                reply = &mut rpc.reply => reply,
                sent = tx.send(msg) => {
                    sent.map_err(|_| anyhow::anyhow!("failed to send RPC to host `{target_host_id}`: link closed"))?;
                    (&mut rpc.reply).await
                }
            };
            reply.map_err(|_| {
                anyhow::anyhow!("connected host `{target_host_id}` disconnected before replying")
            })
        })
        .await
        .map_err(|_| anyhow::anyhow!("RPC to connected host `{target_host_id}` timed out"))?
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
    msg.response_request_id()
}
