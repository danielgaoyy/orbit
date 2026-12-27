//! Fleet mesh reconciliation, peer bridges, personal router, daemon upgrade, and cloud sync.

use super::*;

pub(super) struct ResetAtomicBoolGuard<'a>(pub(super) &'a AtomicBool);
impl Drop for ResetAtomicBoolGuard<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

pub(super) fn normalize_etag_for_compare(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    let stripped = trimmed.strip_prefix("W/").unwrap_or(trimmed).trim();
    if stripped.is_empty() {
        None
    } else {
        Some(stripped)
    }
}

pub(super) fn reconcile_manual_passphrase_from_remote(
    cfg: &mut PersistedCloudSyncConfig,
    remote_payload: Option<&crate::cloud_sync::CloudVaultPayload>,
) -> bool {
    let Some(remote) = remote_payload else {
        return false;
    };
    if remote.require_manual_passphrase_updated_at_ms > cfg.require_manual_passphrase_updated_at_ms
    {
        cfg.require_manual_passphrase = remote.require_manual_passphrase;
        cfg.require_manual_passphrase_updated_at_ms =
            remote.require_manual_passphrase_updated_at_ms;
        return true;
    }
    if remote.require_manual_passphrase_updated_at_ms == 0
        && cfg.require_manual_passphrase_updated_at_ms == 0
        && remote.require_manual_passphrase
        && !cfg.require_manual_passphrase
    {
        cfg.require_manual_passphrase = true;
        return true;
    }
    false
}

pub(super) fn format_cloud_sync_error(err: &CloudSyncError) -> String {
    match err {
        CloudSyncError::RateLimited {
            retry_after_secs, ..
        } => format!(
            "Orbit Cloud Sync rate limit exceeded; auto-sync paused for ~{retry_after_secs}s"
        ),
        _ => err.to_string(),
    }
}

impl OrbitAppCore {
    /// Toggle whether `host_id` participates in this user's Auto-Scoped Fleet Mesh (`mesh_participate`).
    ///
    /// When set to `false`, the host remains paired in this client's Fleet UI, all Scoped Mesh Tokens
    /// issued for/by this host are revoked immediately on reachable daemons, and an LWW tombstone
    /// removes it from peers' daemon `connected_hosts` tables.
    pub fn set_host_mesh_participate(
        self: &Arc<Self>,
        host_id: &str,
        participate: bool,
    ) -> Result<HostCardView, ClientCoreError> {
        let now_ms = now_unix_ms();
        let (card, stored, changed, target_session, online_peer_sessions) = {
            let mut guard = self
                .hosts
                .write()
                .map_err(|_| ClientCoreError::LockPoisoned)?;
            let h = guard.get_mut(host_id).ok_or(ClientCoreError::Unreachable)?;
            let changed = h.profile.mesh_participate != participate;
            h.profile.mesh_participate = participate;
            let card = h.to_card();
            let stored = h.to_stored_host();
            let target_sess = h.session.clone();
            let peers: Vec<HostSessionHandle> = guard
                .iter()
                .filter(|(hid, _)| hid.as_str() != host_id)
                .filter_map(|(_, other)| other.session.clone())
                .collect();
            (card, stored, changed, target_sess, peers)
        };
        if changed {
            self.store.upsert_client_host(&stored)?;
            self.record_cloud_meta_mutation(|meta| meta.record_host_mutated(host_id, now_ms));
            if participate {
                Self::clear_mesh_opt_out_tombstone(&self.store, host_id, now_ms);
            } else {
                Self::record_mesh_opt_out_tombstone(&self.store, host_id, now_ms);
                Self::invalidate_cached_mesh_tokens_for_host(&self.store, host_id);
                let mesh_id = self.active_mesh_id();
                if let Some(sess) = target_session {
                    let mid = mesh_id.clone();
                    self.runtime.spawn(async move {
                        let _ = sess
                            .send_wire(WireMessage::RevokeMeshToken {
                                request_id: Uuid::new_v4(),
                                token_id: None,
                                mesh_id: Some(mid),
                                peer_host_id: None,
                            })
                            .await;
                    });
                }
                for peer_sess in online_peer_sessions {
                    let mid = mesh_id.clone();
                    let hid = host_id.to_string();
                    self.runtime.spawn(async move {
                        let _ = peer_sess
                            .send_wire(WireMessage::RevokeMeshToken {
                                request_id: Uuid::new_v4(),
                                token_id: None,
                                mesh_id: Some(mid),
                                peer_host_id: Some(hid),
                            })
                            .await;
                    });
                }
            }
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
            self.schedule_cloud_auto_sync(false);
            self.schedule_fleet_mesh_reconcile();
        }
        Ok(card)
    }

    pub fn add_connected_host(
        self: &Arc<Self>,
        host_id: &str,
        label: Option<String>,
        pairing_uri: &str,
    ) {
        self.add_connected_host_with_transport(host_id, label, pairing_uri, None, None);
    }

    pub fn active_mesh_id(&self) -> String {
        if let Some(net) = load_fleet_network_from_store(&self.store)
            && let Some(ref fid) = net.fleet_id
        {
            let clean = fid.trim();
            if !clean.is_empty() {
                return clean.to_string();
            }
        }
        if let Ok(Some(existing)) = self.store.get_client_kv(KV_LOCAL_FLEET_ID) {
            let clean = existing.trim();
            if !clean.is_empty() {
                return clean.to_string();
            }
        }
        let generated = format!("fleet_{}", Uuid::new_v4().simple());
        let _ = self
            .store
            .set_client_kv(KV_LOCAL_FLEET_ID, &generated, now_unix_ms());
        generated
    }

    pub(super) fn load_mesh_token_cache(store: &OrbitStore) -> HashMap<String, CachedMeshToken> {
        store
            .get_client_kv(KV_MESH_TOKEN_CACHE)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default()
    }

    pub(super) fn save_mesh_token_cache(
        store: &OrbitStore,
        cache: &HashMap<String, CachedMeshToken>,
    ) {
        if let Ok(raw) = serde_json::to_string(cache) {
            let _ = store.set_client_kv(KV_MESH_TOKEN_CACHE, &raw, now_unix_ms());
        }
    }

    pub(super) fn mesh_token_cache_key(
        issuer_host_id: &str,
        mesh_id: &str,
        peer_host_id: &str,
    ) -> String {
        format!("{issuer_host_id}|{mesh_id}|{peer_host_id}")
    }

    pub(super) fn invalidate_cached_mesh_tokens_for_host(store: &OrbitStore, host_id: &str) {
        let mut cache = Self::load_mesh_token_cache(store);
        let issuer_prefix = format!("{host_id}|");
        let peer_suffix = format!("|{host_id}");
        let before = cache.len();
        cache.retain(|k, _| !k.starts_with(&issuer_prefix) && !k.ends_with(&peer_suffix));
        if cache.len() != before {
            Self::save_mesh_token_cache(store, &cache);
        }
    }

    pub(super) fn invalidate_cached_mesh_tokens_issued_by(
        store: &OrbitStore,
        issuer_host_id: &str,
    ) {
        let mut cache = Self::load_mesh_token_cache(store);
        let issuer_prefix = format!("{issuer_host_id}|");
        let before = cache.len();
        cache.retain(|k, _| !k.starts_with(&issuer_prefix));
        if cache.len() != before {
            Self::save_mesh_token_cache(store, &cache);
        }
    }

    pub(super) fn invalidate_cached_mesh_tokens_for_mesh(store: &OrbitStore, mesh_id: &str) {
        let mut cache = Self::load_mesh_token_cache(store);
        let needle = format!("|{mesh_id}|");
        let before = cache.len();
        cache.retain(|k, _| !k.contains(&needle));
        if cache.len() != before {
            Self::save_mesh_token_cache(store, &cache);
        }
    }

    pub(super) fn parse_retired_mesh_target(message: &str) -> Option<String> {
        let marker = "was retired in favor of `";
        let rest = message.split_once(marker)?.1;
        let target = rest.split_once('`')?.0.trim();
        if target.is_empty()
            || target.len() > 128
            || target.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return None;
        }
        Some(target.to_string())
    }

    async fn handle_retired_mesh_error(self: &Arc<Self>, retired_mesh_id: &str, message: &str) {
        Self::invalidate_cached_mesh_tokens_for_mesh(&self.store, retired_mesh_id);
        if crate::cloud_sync::load_sync_config_from_store(&self.store).is_signed_in() {
            self.schedule_cloud_auto_sync(true);
        }
        let Some(canonical_mesh) = Self::parse_retired_mesh_target(message) else {
            return;
        };
        if canonical_mesh == retired_mesh_id || self.active_mesh_id() != retired_mesh_id {
            return;
        }
        let now_ms = now_unix_ms();
        let mut net = load_fleet_network_from_store(&self.store).unwrap_or_default();
        let net_matches_retired = net
            .fleet_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .is_none_or(|fid| fid == retired_mesh_id);
        if !net_matches_retired {
            return;
        }
        let _ = self
            .store
            .set_client_kv(KV_LOCAL_FLEET_ID, &canonical_mesh, now_ms);
        if net.fleet_id.is_some() {
            net.fleet_id = Some(canonical_mesh.clone());
            net.updated_at_ms = net.updated_at_ms.max(now_ms);
            let _ = save_fleet_network_to_store(&self.store, &net);
        }
        let (all_host_ids, online_sessions): (Vec<String>, Vec<HostSessionHandle>) = self
            .hosts
            .read()
            .map(|g| {
                let ids = g.keys().cloned().collect();
                let sessions = g.values().filter_map(|h| h.session.clone()).collect();
                (ids, sessions)
            })
            .unwrap_or_default();
        Self::record_pending_mesh_migration_for_hosts(
            &self.store,
            &all_host_ids,
            retired_mesh_id,
            &canonical_mesh,
        );
        for sess in online_sessions {
            let _ = sess
                .send_wire(WireMessage::Hello {
                    client_id: Uuid::new_v4().to_string(),
                    client_name: "orbit-client".into(),
                    protocol_version: orbit_protocol::PROTOCOL_VERSION,
                    supports_zstd: true,
                    mesh_id: Some(canonical_mesh.clone()),
                    mesh_hosts: None,
                })
                .await;
            let _ = sess
                .send_wire(WireMessage::ListConnectedHosts {
                    request_id: Uuid::new_v4(),
                    mesh_id: Some(canonical_mesh.clone()),
                })
                .await;
        }
        self.schedule_fleet_mesh_reconcile();
        self.emit(|revision| CoreNotification::FleetChanged { revision });
    }

    pub(super) fn is_mesh_auth_error(err: Option<&str>) -> bool {
        let Some(raw) = err else {
            return false;
        };
        let lower = raw.to_ascii_lowercase();
        lower.contains("unauthorized")
            || lower.contains("authentication rejected")
            || lower.contains("e2ee mutual authentication failed")
            || lower.contains("http error: 401")
            || lower.contains("mesh_token_forbidden")
    }

    pub(super) fn load_pending_mesh_migrations(store: &OrbitStore) -> HashMap<String, Vec<String>> {
        store
            .get_client_kv(KV_PENDING_MESH_MIGRATIONS)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default()
    }

    pub(super) fn save_pending_mesh_migrations(
        store: &OrbitStore,
        map: &HashMap<String, Vec<String>>,
    ) {
        if let Ok(raw) = serde_json::to_string(map) {
            let _ = store.set_client_kv(KV_PENDING_MESH_MIGRATIONS, &raw, now_unix_ms());
        }
    }

    pub(super) fn record_pending_mesh_migration_for_hosts(
        store: &OrbitStore,
        host_ids: &[String],
        from_mesh_id: &str,
        to_mesh_id: &str,
    ) {
        let from_clean = from_mesh_id.trim();
        let to_clean = to_mesh_id.trim();
        if from_clean.is_empty() || to_clean.is_empty() || from_clean == to_clean {
            return;
        }
        let mut map = Self::load_pending_mesh_migrations(store);
        let mut changed = false;
        for hid in host_ids {
            let entry = map.entry(hid.clone()).or_default();
            entry.retain(|m| m != to_clean);
            if !entry.iter().any(|m| m == from_clean) {
                entry.push(from_clean.to_string());
                if entry.len() > 16 {
                    let excess = entry.len() - 16;
                    entry.drain(0..excess);
                }
                changed = true;
            }
        }
        if changed {
            Self::save_pending_mesh_migrations(store, &map);
        }
    }

    pub(super) fn maybe_heal_mesh_auth_failures(
        self: &Arc<Self>,
        target_host_id: &str,
        auth_failed_peers: &[String],
        online_peers: &[String],
    ) {
        if !online_peers.is_empty()
            && let Ok(mut guard) = self.mesh_auth_heal_cooldowns.lock()
        {
            for peer_id in online_peers {
                guard.remove(&(target_host_id.to_string(), peer_id.clone()));
            }
        }
        if auth_failed_peers.is_empty() {
            return;
        }
        let mesh_id = self.active_mesh_id();
        let now = Instant::now();
        let cooldown = Duration::from_secs(MESH_AUTH_HEAL_COOLDOWN_SECS);
        let mut peers_to_heal: Vec<String> = Vec::new();
        if let Ok(mut guard) = self.mesh_auth_heal_cooldowns.lock() {
            for peer_id in auth_failed_peers {
                let key = (target_host_id.to_string(), peer_id.clone());
                let due = guard
                    .get(&key)
                    .is_none_or(|prev| now.duration_since(*prev) >= cooldown);
                if due {
                    guard.insert(key, now);
                    peers_to_heal.push(peer_id.clone());
                }
            }
        }
        if peers_to_heal.is_empty() {
            return;
        }
        let mut cache = Self::load_mesh_token_cache(&self.store);
        let mut dirty = false;
        for peer_id in &peers_to_heal {
            let cache_key = Self::mesh_token_cache_key(peer_id, &mesh_id, target_host_id);
            if cache.remove(&cache_key).is_some() {
                dirty = true;
            }
        }
        if dirty {
            Self::save_mesh_token_cache(&self.store, &cache);
        }
        self.schedule_fleet_mesh_reconcile();
    }

    pub(super) fn load_mesh_opt_out_tombstones(store: &OrbitStore) -> HashMap<String, i64> {
        store
            .get_client_kv(KV_MESH_OPT_OUT_TOMBSTONES)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default()
    }

    pub(super) fn record_mesh_opt_out_tombstone(store: &OrbitStore, host_id: &str, ts_ms: i64) {
        let mut map = Self::load_mesh_opt_out_tombstones(store);
        let slot = map.entry(host_id.to_string()).or_insert(0);
        if ts_ms > *slot {
            *slot = ts_ms;
        }
        if let Ok(raw) = serde_json::to_string(&map) {
            let _ = store.set_client_kv(KV_MESH_OPT_OUT_TOMBSTONES, &raw, now_unix_ms());
        }
    }

    pub(super) fn clear_mesh_opt_out_tombstone(store: &OrbitStore, host_id: &str, ts_ms: i64) {
        let mut map = Self::load_mesh_opt_out_tombstones(store);
        if let Some(prev) = map.get(host_id).copied()
            && ts_ms >= prev
        {
            map.remove(host_id);
            if let Ok(raw) = serde_json::to_string(&map) {
                let _ = store.set_client_kv(KV_MESH_OPT_OUT_TOMBSTONES, &raw, now_unix_ms());
            }
        }
    }

    pub fn add_connected_host_with_transport(
        self: &Arc<Self>,
        host_id: &str,
        label: Option<String>,
        pairing_uri: &str,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
    ) {
        let mesh_id = Some(self.active_mesh_id());
        self.dispatch_wire_queued(
            host_id,
            WireMessage::AddConnectedHost {
                request_id: Uuid::new_v4(),
                label,
                pairing_uri: pairing_uri.to_string(),
                ssh_alias,
                remote_daemon_port,
                mesh_id,
                token_id: None,
            },
        );
    }

    pub fn update_connected_host(
        self: &Arc<Self>,
        host_id: &str,
        registration_id: &str,
        label: Option<String>,
        enabled: Option<bool>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateConnectedHost {
                request_id: Uuid::new_v4(),
                registration_id: registration_id.to_string(),
                label,
                enabled,
            },
        );
    }

    pub async fn update_connected_host_confirmed(
        &self,
        host_id: &str,
        registration_id: &str,
        label: Option<String>,
        enabled: Option<bool>,
    ) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        self.confirm_host_ack(
            host_id,
            request_id,
            WireMessage::UpdateConnectedHost {
                request_id,
                registration_id: registration_id.to_string(),
                label: label.clone(),
                enabled,
            },
        )
        .await?;
        self.update_confirmed_host(host_id, |state| {
            if let Some(host) = state
                .connected_hosts
                .iter_mut()
                .find(|host| host.registration_id == registration_id)
            {
                if let Some(label) = label {
                    host.label = label;
                }
                if let Some(enabled) = enabled {
                    host.enabled = enabled;
                }
            }
        });
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(())
    }

    pub fn remove_connected_host(self: &Arc<Self>, host_id: &str, registration_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::RemoveConnectedHost {
                request_id: Uuid::new_v4(),
                registration_id: registration_id.to_string(),
            },
        );
    }

    pub fn schedule_fleet_mesh_reconcile(self: &Arc<Self>) {
        if self
            .mesh_reconcile_scheduled
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            tokio::time::sleep(Duration::from_millis(MESH_RECONCILE_DEBOUNCE_MS)).await;
            core.mesh_reconcile_scheduled.store(false, Ordering::SeqCst);
            let _ = core.reconcile_fleet_mesh_async(None).await;
        });
    }

    pub(super) fn is_pre_scoped_mesh_daemon(
        daemon_version: Option<&str>,
        protocol_version: Option<u32>,
    ) -> bool {
        if protocol_version.is_some_and(|v| v < 4) {
            return true;
        }
        if let Some(ver) = daemon_version
            && let Some(triplet) = Self::parse_semver_triplet(ver)
        {
            return triplet < (0, 11, 16);
        }
        false
    }

    /// Reconcile this user's Auto-Scoped Fleet Mesh across online participating hosts using
    /// revocable least-privilege Scoped Mesh Tokens and declarative LWW + tombstone convergence.
    pub async fn reconcile_fleet_mesh_async(
        self: &Arc<Self>,
        only_target_host_id: Option<&str>,
    ) -> u32 {
        #[derive(Clone)]
        struct HostSnap {
            host_id: String,
            label: String,
            hostname: String,
            daemon_pubkey_b64: String,
            direct_endpoints: Vec<String>,
            relay_url: Option<String>,
            pairing_secret: String,
            ssh_alias: Option<String>,
            remote_daemon_port: u16,
            available_providers: Vec<ProviderKind>,
            mesh_participate: bool,
            daemon_version: Option<String>,
            daemon_protocol_version: Option<u32>,
            connected_hosts: Vec<ConnectedHostSummary>,
            session: Option<HostSessionHandle>,
        }

        let _reconcile_guard = self.mesh_reconcile_mutex.lock().await;
        let mesh_id = self.active_mesh_id();
        let meta = load_sync_meta_from_store(&self.store);
        let opt_outs = Self::load_mesh_opt_out_tombstones(&self.store);
        let suppress_deletes = !self.cloud_initial_pull_done.load(Ordering::SeqCst)
            && crate::cloud_sync::load_sync_config_from_store(&self.store).is_signed_in();

        let snaps: Vec<HostSnap> = {
            let Ok(guard) = self.hosts.read() else {
                return 0;
            };
            guard
                .values()
                .map(|h| HostSnap {
                    host_id: h.profile.host_id.clone(),
                    label: h.effective_display_name(),
                    hostname: h.profile.hostname.clone(),
                    daemon_pubkey_b64: h.profile.daemon_pubkey_b64.clone(),
                    direct_endpoints: {
                        let mut eps = h.profile.direct_endpoints.clone();
                        if let Some(ref custom) = h.profile.custom_direct_endpoint
                            && !custom.trim().is_empty()
                            && !eps.contains(custom)
                        {
                            eps.insert(0, custom.clone());
                        }
                        filter_shareable_endpoints(&eps)
                    },
                    relay_url: h.profile.relay_url.clone(),
                    pairing_secret: if h.is_local {
                        crate::desktop_ops::read_local_daemon_pairing_secret()
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or_else(|| h.profile.pairing_secret.clone())
                    } else {
                        h.profile.pairing_secret.clone()
                    },
                    ssh_alias: h.profile.ssh_alias.clone(),
                    remote_daemon_port: h.profile.remote_daemon_port,
                    available_providers: h.available_providers.clone(),
                    mesh_participate: h.profile.mesh_participate,
                    daemon_version: h.daemon_version.clone(),
                    daemon_protocol_version: h.daemon_protocol_version,
                    connected_hosts: h.connected_hosts.clone(),
                    session: h.session.clone(),
                })
                .collect()
        };

        let mut removed_hosts: HashMap<String, i64> = if suppress_deletes {
            HashMap::new()
        } else {
            let mut rm = meta.host_deleted_at_ms.clone();
            for (hid, ts) in opt_outs {
                let slot = rm.entry(hid).or_insert(0);
                if ts > *slot {
                    *slot = ts;
                }
            }
            let now_ms = now_unix_ms();
            for h in &snaps {
                if !h.mesh_participate {
                    let ts = meta
                        .host_updated_at_ms
                        .get(&h.host_id)
                        .copied()
                        .unwrap_or(now_ms);
                    let slot = rm.entry(h.host_id.clone()).or_insert(0);
                    if ts > *slot {
                        *slot = ts;
                    }
                }
            }
            rm
        };

        let participating: Vec<&HostSnap> = snaps.iter().filter(|s| s.mesh_participate).collect();
        for p in &participating {
            let update_ts = meta
                .host_updated_at_ms
                .get(&p.host_id)
                .copied()
                .unwrap_or(0);
            if removed_hosts
                .get(&p.host_id)
                .is_some_and(|rm_ts| update_ts > *rm_ts)
            {
                removed_hosts.remove(&p.host_id);
            }
        }
        let allowed_host_ids: Vec<String> = {
            let set: std::collections::BTreeSet<String> = participating
                .iter()
                .map(|s| s.host_id.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            set.into_iter().collect()
        };

        let target_hosts: Vec<&HostSnap> = participating
            .iter()
            .copied()
            .filter(|h| {
                h.session.is_some()
                    && only_target_host_id.is_none_or(|only| only == h.host_id.as_str())
            })
            .collect();

        if target_hosts.is_empty() {
            return 0;
        }

        // Flush any pending `prev_mesh_id -> active_mesh_id` migrations onto online targets so
        // pre-existing conversations and schedules follow the latest active Fleet Mesh.
        let mut pending_migrations = Self::load_pending_mesh_migrations(&self.store);
        let mut migrations_dirty = false;
        for target in &target_hosts {
            if Self::is_pre_scoped_mesh_daemon(
                target.daemon_version.as_deref(),
                target.daemon_protocol_version,
            ) {
                continue;
            }
            let Some(from_list) = pending_migrations.get(&target.host_id).cloned() else {
                continue;
            };
            let mut remaining = Vec::new();
            for from_mid in from_list {
                if from_mid.trim().is_empty() || from_mid == mesh_id {
                    migrations_dirty = true;
                    continue;
                }
                let req_id = Uuid::new_v4();
                let mig_msg = WireMessage::MigrateMeshScope {
                    request_id: req_id,
                    from_mesh_id: from_mid.clone(),
                    to_mesh_id: mesh_id.clone(),
                };
                match self
                    .correlated_host_rpc_raw(
                        &target.host_id,
                        req_id,
                        mig_msg,
                        Duration::from_secs(5),
                        move |m| {
                            matches!(
                                m,
                                WireMessage::MeshScopeMigrated { request_id: rid, .. }
                                    | WireMessage::RpcError { request_id: Some(rid), .. }
                                    if *rid == req_id
                            )
                        },
                    )
                    .await
                {
                    Ok(WireMessage::MeshScopeMigrated { .. }) => {
                        migrations_dirty = true;
                    }
                    Ok(WireMessage::RpcError { code, .. })
                        if code == "unknown_request" || code == "unsupported" =>
                    {
                        migrations_dirty = true;
                    }
                    Ok(_) | Err(_) => {
                        remaining.push(from_mid);
                    }
                }
            }
            if remaining.is_empty() {
                if pending_migrations.remove(&target.host_id).is_some() {
                    migrations_dirty = true;
                }
            } else if pending_migrations.get(&target.host_id) != Some(&remaining) {
                pending_migrations.insert(target.host_id.clone(), remaining);
                migrations_dirty = true;
            }
        }
        if migrations_dirty {
            Self::save_pending_mesh_migrations(&self.store, &pending_migrations);
        }

        let mut token_cache = Self::load_mesh_token_cache(&self.store);
        let mut cache_dirty = false;
        let mut updated_peer_bridges: Vec<(String, StoredHostProfile)> = Vec::new();
        let now_ms = now_unix_ms();

        // Update local bridge_host_ids hints for online targets (preserving existing bridge logic)
        if let Ok(mut guard) = self.hosts.write() {
            for target in &target_hosts {
                for (hid, h) in guard.iter_mut() {
                    if hid != &target.host_id
                        && h.profile.mesh_participate
                        && !h.bridge_host_ids.iter().any(|b| b == &target.host_id)
                    {
                        h.bridge_host_ids.insert(0, target.host_id.clone());
                        h.bridge_host_ids.truncate(16);
                        updated_peer_bridges.push((hid.clone(), h.to_stored_host()));
                    }
                }
            }
        }
        for (peer_hid, stored) in &updated_peer_bridges {
            let _ = self.store.upsert_client_host(stored);
            self.record_cloud_meta_mutation(|m| m.record_host_mutated(peer_hid, now_ms));
        }

        let mut total_synced = 0u32;
        for target in target_hosts {
            let mut members = Vec::new();
            for peer in &participating {
                if peer.host_id == target.host_id {
                    continue;
                }
                let cache_key =
                    Self::mesh_token_cache_key(&peer.host_id, &mesh_id, &target.host_id);
                let target_has_auth_error = target.connected_hosts.iter().any(|ch| {
                    ch.host_id.as_deref() == Some(peer.host_id.as_str())
                        && ch.status == orbit_protocol::ConnectedHostStatus::Error
                        && Self::is_mesh_auth_error(ch.last_error.as_deref())
                });
                let cached = token_cache.get(&cache_key).and_then(|c| {
                    let hosts_match =
                        !c.allowed_host_ids.is_empty() && c.allowed_host_ids == allowed_host_ids;
                    if target_has_auth_error || !hosts_match {
                        None
                    } else {
                        Some((Some(c.token_id.clone()), c.secret.clone()))
                    }
                });
                if cached.is_none()
                    && token_cache.contains_key(&cache_key)
                    && peer.session.is_some()
                {
                    token_cache.remove(&cache_key);
                    cache_dirty = true;
                }

                let mut refreshed_token = false;
                let resolved_cred: Option<(Option<String>, String)> =
                    if Self::is_pre_scoped_mesh_daemon(
                        peer.daemon_version.as_deref(),
                        peer.daemon_protocol_version,
                    ) && !peer.pairing_secret.trim().is_empty()
                    {
                        // Legacy pre-0.11.16 daemons do not recognize `IssueMeshToken`; keep compatibility
                        // immediately without waiting on a 5-second RPC timeout.
                        Some((None, peer.pairing_secret.clone()))
                    } else if let Some(hit) = cached {
                        Some(hit)
                    } else if peer.session.is_some() {
                        let req_id = Uuid::new_v4();
                        let issue_msg = WireMessage::IssueMeshToken {
                            request_id: req_id,
                            mesh_id: mesh_id.clone(),
                            peer_host_id: target.host_id.clone(),
                            label: Some(target.label.clone()),
                            allowed_host_ids: allowed_host_ids.clone(),
                            ttl_secs: None,
                        };
                        match self
                            .correlated_host_rpc_raw(
                                &peer.host_id,
                                req_id,
                                issue_msg,
                                Duration::from_secs(5),
                                move |m| {
                                    matches!(
                                        m,
                                        WireMessage::MeshTokenIssued { request_id: rid, .. }
                                            | WireMessage::RpcError { request_id: Some(rid), .. }
                                            if *rid == req_id
                                    )
                                },
                            )
                            .await
                        {
                            Ok(WireMessage::MeshTokenIssued { token, secret, .. }) => {
                                token_cache.insert(
                                    cache_key,
                                    CachedMeshToken {
                                        token_id: token.token_id.clone(),
                                        secret: secret.clone(),
                                        updated_at_ms: now_ms,
                                        allowed_host_ids: allowed_host_ids.clone(),
                                    },
                                );
                                cache_dirty = true;
                                refreshed_token = true;
                                Some((Some(token.token_id), secret))
                            }
                            Ok(WireMessage::RpcError { code, message, .. })
                                if code == "mesh_retired" =>
                            {
                                self.handle_retired_mesh_error(&mesh_id, &message).await;
                                return total_synced;
                            }
                            Ok(WireMessage::RpcError { code, .. })
                                if code == "unknown_request" || code == "unsupported" =>
                            {
                                // Older pre-token daemon explicitly indicated unsupported RPC
                                if peer
                                    .daemon_protocol_version
                                    .is_some_and(|v| v < orbit_protocol::PROTOCOL_VERSION)
                                    && !peer.pairing_secret.trim().is_empty()
                                {
                                    Some((None, peer.pairing_secret.clone()))
                                } else {
                                    None
                                }
                            }
                            Ok(_) | Err(_) => {
                                // Never leak master pairing_secret if token issuance timed out/failed on modern daemon
                                None
                            }
                        }
                    } else {
                        // Peer is offline with no fresh cached token; fall back to existing cached
                        // token (if any) when not auth-rejected, otherwise wait until peer comes online.
                        if !target_has_auth_error {
                            token_cache
                                .get(&cache_key)
                                .map(|c| (Some(c.token_id.clone()), c.secret.clone()))
                        } else {
                            None
                        }
                    };

                let Some((token_id, auth_secret)) = resolved_cred else {
                    continue;
                };
                if auth_secret.trim().is_empty() {
                    continue;
                }

                let mut peer_updated_at = meta
                    .host_updated_at_ms
                    .get(&peer.host_id)
                    .copied()
                    .unwrap_or(now_ms)
                    .max(1);
                if refreshed_token || target_has_auth_error {
                    // Guarantee LWW `SyncMeshMembers` replaces a stale/revoked credential on `target`.
                    peer_updated_at = peer_updated_at.max(now_ms);
                }
                members.push(MeshMemberSpec {
                    host_id: peer.host_id.clone(),
                    label: peer.label.clone(),
                    daemon_pubkey_b64: peer.daemon_pubkey_b64.clone(),
                    direct_endpoints: peer.direct_endpoints.clone(),
                    relay_url: peer.relay_url.clone(),
                    auth_secret,
                    token_id,
                    ssh_alias: peer.ssh_alias.clone(),
                    remote_daemon_port: Some(peer.remote_daemon_port),
                    hostname: Some(peer.hostname.clone()),
                    available_providers: peer.available_providers.clone(),
                    updated_at_ms: peer_updated_at,
                });
            }

            if Self::is_pre_scoped_mesh_daemon(
                target.daemon_version.as_deref(),
                target.daemon_protocol_version,
            ) {
                for m in members {
                    let raw_hostname = m.hostname.clone().unwrap_or_default();
                    let clean_label = m.label.trim();
                    let offer_label = if !clean_label.is_empty()
                        && !clean_label.eq_ignore_ascii_case(raw_hostname.trim())
                    {
                        Some(clean_label.to_string())
                    } else {
                        None
                    };
                    let offer = orbit_crypto::PairingOffer {
                        host_id: m.host_id.clone(),
                        hostname: raw_hostname,
                        label: offer_label,
                        daemon_pubkey_b64: m.daemon_pubkey_b64.clone(),
                        direct_endpoints: m.direct_endpoints.clone(),
                        relay_url: m.relay_url.clone(),
                        pairing_secret: m.auth_secret,
                    };
                    let Ok(pairing_uri) = offer.to_qr_uri() else {
                        continue;
                    };
                    let req_id = Uuid::new_v4();
                    let add_msg = WireMessage::AddConnectedHost {
                        request_id: req_id,
                        label: Some(m.label),
                        pairing_uri,
                        ssh_alias: m.ssh_alias,
                        remote_daemon_port: m.remote_daemon_port,
                        mesh_id: None,
                        token_id: None,
                    };
                    if let Ok(WireMessage::ConnectedHostAdded { .. }) = self
                        .correlated_host_rpc(
                            &target.host_id,
                            req_id,
                            add_msg,
                            Duration::from_secs(5),
                            move |w| {
                                matches!(
                                    w,
                                    WireMessage::ConnectedHostAdded { request_id: rid, .. }
                                        | WireMessage::RpcError { request_id: Some(rid), .. }
                                        if *rid == req_id
                                )
                            },
                        )
                        .await
                    {
                        total_synced = total_synced.saturating_add(1);
                    }
                }
                continue;
            }

            let req_id = Uuid::new_v4();
            let member_count = members.len() as u32;
            let sync_msg = WireMessage::SyncMeshMembers {
                request_id: req_id,
                mesh_id: mesh_id.clone(),
                members,
                removed_hosts: removed_hosts.clone(),
            };
            match self
                .correlated_host_rpc_raw(
                    &target.host_id,
                    req_id,
                    sync_msg,
                    Duration::from_secs(5),
                    move |m| {
                        matches!(
                            m,
                            WireMessage::ConnectedHostsSnapshot { request_id: rid, .. }
                                | WireMessage::RpcError { request_id: Some(rid), .. }
                                if *rid == req_id
                        )
                    },
                )
                .await
            {
                Ok(WireMessage::ConnectedHostsSnapshot { hosts, .. }) => {
                    let mut mesh_label_changed: Vec<String> = Vec::new();
                    if let Ok(mut guard) = self.hosts.write() {
                        if let Some(h) = guard.get_mut(&target.host_id) {
                            h.connected_hosts = hosts;
                        }
                        mesh_label_changed = recompute_mesh_labels(&mut guard);
                    }
                    if !mesh_label_changed.is_empty() {
                        self.emit(|revision| CoreNotification::FleetChanged { revision });
                    }
                    self.emit(|revision| CoreNotification::HostChanged {
                        revision,
                        host_id: target.host_id.clone(),
                    });
                    for changed_hid in mesh_label_changed {
                        if changed_hid != target.host_id {
                            self.emit(|revision| CoreNotification::HostChanged {
                                revision,
                                host_id: changed_hid,
                            });
                        }
                    }
                    total_synced = total_synced.saturating_add(member_count);
                }
                Ok(WireMessage::RpcError { code, message, .. }) if code == "mesh_retired" => {
                    self.handle_retired_mesh_error(&mesh_id, &message).await;
                    return total_synced;
                }
                Ok(_) | Err(_) => {}
            }
        }

        if cache_dirty {
            Self::save_mesh_token_cache(&self.store, &token_cache);
        }
        total_synced
    }

    /// 1-click / manual Mesh Sync: reconciles the Auto-Scoped Fleet Mesh onto `target_host_id`.
    pub fn sync_fleet_connected_hosts(self: &Arc<Self>, target_host_id: &str) -> u32 {
        let eligible_count = self
            .hosts
            .read()
            .map(|guard| {
                let target_ok = guard
                    .get(target_host_id)
                    .is_some_and(|h| h.profile.mesh_participate);
                if !target_ok {
                    return 0;
                }
                guard
                    .values()
                    .filter(|h| h.profile.host_id != target_host_id && h.profile.mesh_participate)
                    .count() as u32
            })
            .unwrap_or(0);
        let core = Arc::clone(self);
        let tid = target_host_id.to_string();
        self.runtime.spawn(async move {
            let _ = core.reconcile_fleet_mesh_async(Some(&tid)).await;
        });
        eligible_count
    }

    pub(super) fn kick_pending_host_reconnects_excluding(
        self: &Arc<Self>,
        newly_online_host_id: &str,
    ) {
        let to_wake: Vec<String> = if let Ok(mut guard) = self.hosts.write() {
            guard
                .iter_mut()
                .filter_map(|(hid, h)| {
                    if hid != newly_online_host_id && h.session.is_none() && !h.connecting_in_flight
                    {
                        h.reconnect_scheduled = false;
                        h.reconnect_attempt = 0;
                        Some(hid.clone())
                    } else {
                        None
                    }
                })
                .collect()
        } else {
            Vec::new()
        };
        for hid in to_wake {
            self.connect_host_async(hid);
        }
    }

    pub(super) fn spawn_on_host_connected_fabric(self: &Arc<Self>, connected_host_id: String) {
        let _ = connected_host_id;
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            // 1. Reconcile Auto-Scoped Fleet Mesh across all online participating hosts,
            //    issuing Scoped Mesh Tokens for the newly connected host and updating peers.
            core.schedule_fleet_mesh_reconcile();

            // 2. Ensure the account has an active primary Relay propagated across all hosts.
            core.ensure_fleet_relay_fabric_async().await;
        });
    }

    pub(super) async fn ensure_fleet_relay_fabric_async(self: &Arc<Self>) {
        if self.is_ephemeral_memory {
            return;
        }
        if self
            .fleet_relay_fabric_in_flight
            .swap(true, Ordering::SeqCst)
        {
            return;
        }
        let _reset = ResetAtomicBoolGuard(&self.fleet_relay_fabric_in_flight);

        let mut net = load_fleet_network_from_store(&self.store).unwrap_or_default();
        if net.is_primary_relay_explicitly_cleared() {
            return;
        }
        let primary_missing_or_legacy = net
            .primary_relay_url
            .as_deref()
            .is_none_or(is_legacy_ssh_relay_without_ft);
        if primary_missing_or_legacy {
            let had_legacy_primary = net.primary_relay_url.is_some();
            // Adopt any existing saved host's relay_url, fleet relay_urls, or local daemon config,
            // preferring modern `ft=` / Cloudflare / HTTPS relays over legacy allowlist-only `ssh+relay://`.
            let mut candidates: Vec<(bool, bool, usize, String, Option<String>)> = Vec::new();
            let mut push_cand = |raw: &str, host_id: Option<String>| {
                if let Ok(url) = orbit_relay_transport::normalize_relay_url(raw) {
                    let has_ft = url.contains("?ft=") || url.contains("&ft=");
                    let non_legacy = !is_legacy_ssh_relay_without_ft(&url);
                    let idx = candidates.len();
                    candidates.push((has_ft, non_legacy, idx, url, host_id));
                }
            };
            if let Some((local_hid, local_pub)) = read_local_daemon_identity()
                && self.hosts.read().ok().is_some_and(|g| {
                    g.get(&local_hid)
                        .is_some_and(|h| h.profile.daemon_pubkey_b64 == local_pub)
                })
                && let Some(local_relay) = read_local_daemon_relay_url()
            {
                push_cand(&local_relay, Some(local_hid));
            }
            if let Ok(g) = self.hosts.read() {
                for h in g.values() {
                    if let Some(ref raw) = h.profile.relay_url {
                        push_cand(raw, Some(h.profile.host_id.clone()));
                    }
                }
            }
            for raw in &net.relay_urls {
                push_cand(raw, None);
            }
            candidates.sort_by_key(|(has_ft, non_legacy, idx, _, _)| {
                (
                    std::cmp::Reverse(*has_ft),
                    std::cmp::Reverse(*non_legacy),
                    *idx,
                )
            });
            if let Some((_, non_legacy, _, url, host_id)) = candidates.into_iter().next()
                && (!had_legacy_primary || non_legacy)
            {
                net.primary_relay_url = Some(url.clone());
                net.primary_relay_cleared_at_ms = 0;
                if let Some(hid) = host_id {
                    net.primary_relay_host_id = Some(hid);
                }
                net.relay_urls.retain(|u| u != &url);
                net.relay_urls.insert(0, url);
                net.relay_urls
                    .truncate(crate::cloud_sync::MAX_SYNCED_RELAY_URLS);
                net.updated_at_ms = now_unix_ms();
                let _ = save_fleet_network_to_store(&self.store, &net);
                self.schedule_cloud_auto_sync(false);
            }
        }

        // If still no relay exists in the fleet and an eligible SSH host is present, quietly
        // auto-provision a private SSH E2EE Relay with shared fleet_token once per session.
        if cfg!(all(
            any(target_os = "macos", target_os = "linux"),
            not(target_env = "ohos")
        )) && net.primary_relay_url.is_none()
            && !self.fleet_relay_auto_attempted.swap(true, Ordering::SeqCst)
            && let Some(home_dir) = resolve_orbit_home_dir()
        {
            struct SshRelayCandidate {
                host_id: String,
                alias: String,
                hostname: String,
                pubkeys: Vec<String>,
            }
            let ssh_candidate: Option<SshRelayCandidate> = self.hosts.read().ok().and_then(|g| {
                let all_pubkeys: Vec<String> = g
                    .values()
                    .map(|h| h.profile.daemon_pubkey_b64.clone())
                    .collect();
                g.values().find_map(|h| {
                    let alias = h
                        .profile
                        .ssh_alias
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?
                        .to_string();
                    Some(SshRelayCandidate {
                        host_id: h.profile.host_id.clone(),
                        alias,
                        hostname: h.profile.hostname.clone(),
                        pubkeys: all_pubkeys.clone(),
                    })
                })
            });

            if let Some(SshRelayCandidate {
                host_id,
                alias,
                hostname,
                pubkeys,
            }) = ssh_candidate
            {
                let tag_owner = host_id.chars().take(12).collect::<String>();
                if let Ok(relay_uri) = tokio::task::spawn_blocking(move || {
                    provision_ssh_tunnel_relay_with_home(
                        &home_dir, &alias, &hostname, None, None, 7878, &pubkeys, &tag_owner,
                    )
                })
                .await
                .unwrap_or_else(|e| Err(e.to_string()))
                {
                    net.primary_relay_url = Some(relay_uri.clone());
                    net.primary_relay_cleared_at_ms = 0;
                    net.primary_relay_host_id = Some(host_id);
                    net.relay_urls.retain(|u| u != &relay_uri);
                    net.relay_urls.insert(0, relay_uri);
                    net.relay_urls
                        .truncate(crate::cloud_sync::MAX_SYNCED_RELAY_URLS);
                    net.updated_at_ms = now_unix_ms();
                    let _ = save_fleet_network_to_store(&self.store, &net);
                }
            }
        }

        let Some(primary_relay) = net.primary_relay_url.as_deref() else {
            return;
        };
        self.propagate_fleet_relay_to_online_hosts(primary_relay);
    }

    pub(super) fn propagate_fleet_relay_to_online_hosts(self: &Arc<Self>, relay_url: &str) {
        if is_legacy_ssh_relay_without_ft(relay_url) {
            // Never spray legacy allowlist-only ssh+relay:// without `?ft=` onto peers
            // that weren't explicitly authorized on the remote allowlist (causes HTTP 403 storms).
            return;
        }
        let mut to_push: Vec<(String, HostSessionHandle, StoredHostProfile)> = Vec::new();
        let mut offline_updated: Vec<(String, StoredHostProfile)> = Vec::new();
        let relay_base = relay_url.split('?').next().unwrap_or(relay_url);
        let relay_has_ft = relay_url.contains("?ft=") || relay_url.contains("&ft=");
        if let Ok(mut guard) = self.hosts.write() {
            for (hid, h) in guard.iter_mut() {
                if matches!(h.profile.route_mode, HostRouteMode::DirectOnly) {
                    continue;
                }
                let needs_update = match h.profile.relay_url.as_deref() {
                    None => true,
                    Some(cur) => {
                        let cur_base = cur.split('?').next().unwrap_or(cur);
                        let cur_has_ft = cur.contains("?ft=") || cur.contains("&ft=");
                        (cur_base == relay_base && relay_has_ft && !cur_has_ft)
                            || (relay_has_ft && is_legacy_ssh_relay_without_ft(cur))
                    }
                };
                if needs_update {
                    h.profile.relay_url = Some(relay_url.to_string());
                    let stored = h.to_stored_host();
                    if let Some(ref session) = h.session {
                        to_push.push((hid.clone(), session.clone(), stored));
                    } else {
                        offline_updated.push((hid.clone(), stored));
                    }
                }
            }
        }
        let now_ms = now_unix_ms();
        let mut affected_hosts: Vec<String> = Vec::new();
        for (hid, session, stored) in to_push {
            let _ = self.store.upsert_client_host(&stored);
            self.record_cloud_meta_mutation(|meta| {
                meta.record_host_mutated(&hid, now_ms);
            });
            affected_hosts.push(hid);
            let owned_url = relay_url.to_string();
            self.runtime.spawn(async move {
                let _ = session
                    .send_wire(WireMessage::ConfigureHostRelay {
                        request_id: Uuid::new_v4(),
                        relay_url: Some(owned_url),
                    })
                    .await;
            });
        }
        for (hid, stored) in offline_updated {
            let _ = self.store.upsert_client_host(&stored);
            self.record_cloud_meta_mutation(|meta| {
                meta.record_host_mutated(&hid, now_ms);
            });
            affected_hosts.push(hid.clone());
            self.connect_host_async(hid);
        }
        if !affected_hosts.is_empty() {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            for hid in affected_hosts {
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: hid.clone(),
                });
            }
            self.schedule_cloud_auto_sync(false);
        }
    }

    pub fn set_account_default_mode(self: &Arc<Self>, mode: SessionMode, updated_at_ms: i64) {
        if matches!(mode, SessionMode::Plan) {
            return;
        }
        let mut should_broadcast = true;
        if let Ok(mut guard) = self.account_default_mode.write() {
            let should_store = match guard.as_ref() {
                None => true,
                Some((_, prev_ts)) => updated_at_ms > 0 && updated_at_ms >= *prev_ts,
            };
            if should_store {
                *guard = Some((mode.clone(), updated_at_ms));
            } else {
                should_broadcast = false;
            }
        }
        if !should_broadcast {
            return;
        }
        let host_ids: Vec<String> = self
            .hosts
            .read()
            .map(|guard| guard.keys().cloned().collect())
            .unwrap_or_default();
        for host_id in host_ids {
            if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(&host_id)
            {
                let should_update = if updated_at_ms > 0 {
                    updated_at_ms >= h.orchestration_config.default_session_mode_updated_at_ms
                } else {
                    h.orchestration_config.default_session_mode.is_none()
                };
                if should_update {
                    h.orchestration_config.default_session_mode = Some(mode.clone());
                    if updated_at_ms > 0 {
                        h.orchestration_config.default_session_mode_updated_at_ms = updated_at_ms;
                    }
                }
            }
            self.dispatch_wire_queued(
                &host_id,
                WireMessage::SetAccountDefaultMode {
                    request_id: Uuid::new_v4(),
                    mode: mode.clone(),
                    updated_at_ms,
                },
            );
        }
    }

    pub fn update_orchestration_config(
        self: &Arc<Self>,
        host_id: &str,
        config: OrchestrationConfig,
    ) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.orchestration_config = config.clone();
            if let Some(ref mut ka) = h.keep_awake_status {
                ka.enabled = config.keep_awake_while_running;
                if !ka.enabled {
                    ka.active = false;
                }
            }
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateOrchestrationConfig {
                request_id: Uuid::new_v4(),
                config,
            },
        );
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn sync_orchestration_skills(self: &Arc<Self>, host_id: &str, skill_ids: Vec<String>) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SyncOrchestrationSkills {
                request_id: Uuid::new_v4(),
                skill_ids,
            },
        );
    }

    /// Upgrade a remote Orbit daemon directly over the existing E2EE WebSocket/Relay channel
    /// (works even without SSH access!).
    ///
    /// - Protocol v4+: sends `WireMessage::UpgradeDaemon` so the remote daemon downloads, verifies,
    ///   atomically installs, and hot-restarts itself (`orbit shim` keeps all agents alive).
    /// - Pre-v4 fallback: creates a hidden one-shot remote PTY (`CreateTerminal` + `SendTerminalKeys`)
    ///   to run `install.sh && orbit daemon up; exit` automatically with zero user copy-pasting.
    pub async fn upgrade_host_daemon_over_wire(
        self: &Arc<Self>,
        host_id: &str,
        target_version: Option<String>,
    ) -> Result<String, String> {
        let (session, daemon_pv, is_windows_remote) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            let session = h.session.clone().ok_or_else(|| {
                format!("Host `{}` is currently offline", h.effective_display_name())
            })?;
            let is_win = h
                .os_arch
                .as_deref()
                .is_some_and(|s| s.to_ascii_lowercase().starts_with("windows"));
            (session, h.daemon_protocol_version.unwrap_or(0), is_win)
        };

        let owned_host_id = host_id.to_string();
        if daemon_pv >= 4 {
            let res: Result<(), String> = self
                .send_custom_rpc(
                    host_id,
                    |h, req_id, tx| h.pending_rpcs.insert_typed_drop_on_disconnect(req_id, tx),
                    |h, req_id| {
                        h.pending_rpcs.remove(&req_id);
                    },
                    move |request_id| WireMessage::UpgradeDaemon {
                        request_id,
                        target_version,
                    },
                    "self-upgrade remote daemon",
                    Duration::from_secs(600),
                )
                .await;
            let msg = match res {
                Ok(()) => "Daemon upgraded and restarting",
                // Connection drop right after daemon starts restarting is expected & healthy
                Err(ref e) if e.starts_with("Host disconnected while trying to") => {
                    "Daemon restarting with update"
                }
                Err(err) => return Err(err),
            };
            let core = Arc::clone(self);
            self.runtime
                .spawn(async move {
                    tokio::time::sleep(Duration::from_millis(1800)).await;
                    core.connect_host_async(owned_host_id);
                })
                .await
                .map_err(|_| "Remote upgrade task terminated unexpectedly".to_string())?;
            return Ok(msg.to_string());
        }

        // Pre-v4 remote daemon fallback: execute installer + `orbit daemon up` over a one-shot remote PTY
        let terminal_id: String = host_rpc!(
            self,
            host_id,
            12,
            "open remote update shell",
            |request_id| {
                WireMessage::CreateTerminal {
                    request_id,
                    cwd: "~".to_string(),
                    title: Some("Orbit Auto-Update".to_string()),
                    cols: 120,
                    rows: 30,
                    slot: None,
                }
            }
        )?;
        let repo = orbit_protocol::configured_github_repo();
        let cmd = if is_windows_remote {
            format!(
                "$env:ORBIT_GITHUB_REPO = '{repo}'; irm https://raw.githubusercontent.com/{repo}/main/deploy/install.ps1 | iex; & \"$env:USERPROFILE\\.local\\bin\\orbit.exe\" daemon up; exit"
            )
        } else {
            format!(
                "export PATH=\"$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH\" && curl -fsSL https://raw.githubusercontent.com/{repo}/main/deploy/install.sh | ORBIT_GITHUB_REPO='{repo}' sh && orbit daemon up; exit"
            )
        };
        let core = Arc::clone(self);
        self.runtime
            .spawn(async move {
                session
                    .send_wire(WireMessage::SendTerminalKeys {
                        request_id: Uuid::new_v4(),
                        terminal_id,
                        text: Some(cmd),
                        keys: vec!["Enter".to_string()],
                    })
                    .await
                    .map_err(|e| format!("Failed to dispatch remote update command: {e}"))?;
                // Give the remote host a few seconds to download, swap, and restart `orbit daemon up`
                tokio::time::sleep(Duration::from_secs(6)).await;
                core.connect_host_async(owned_host_id);
                Ok("Remote daemon update triggered".to_string())
            })
            .await
            .map_err(|_| "Remote upgrade task terminated unexpectedly".to_string())?
    }

    pub fn upgrade_host_daemon_over_wire_blocking(
        self: &Arc<Self>,
        host_id: &str,
        target_version: Option<String>,
    ) -> Result<String, String> {
        self.run_mobile_rpc(self.upgrade_host_daemon_over_wire(host_id, target_version))
    }

    /// Fetch the Personal Router ("分工师") status snapshot for a specific host.
    pub async fn get_personal_router_status_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<orbit_protocol::RouterStatusSnapshot, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::GetPersonalRouterStatus { request_id: req_id },
            "send failed",
            Duration::from_secs(12),
        )
        .await
    }

    /// Configure (and optionally activate) the Personal Router ("分工师") on a specific host.
    pub async fn configure_personal_router_on_host(
        self: &Arc<Self>,
        host_id: &str,
        config: orbit_protocol::PersonalRouterConfig,
        external_webhook_secret: Option<String>,
        activate: bool,
    ) -> Result<orbit_protocol::RouterStatusSnapshot, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ConfigurePersonalRouter {
                request_id: req_id,
                config: Box::new(config),
                external_webhook_secret,
                activate,
            },
            "send failed",
            Duration::from_secs(30),
        )
        .await
    }

    /// Auto-discover Personal Router & Hermes readiness across ALL hosts in the client's Multi-Host
    /// Fleet pool concurrently, ranked by `recommended_score` descending so the user can pull in
    /// the best host (e.g., an always-on Mac mini or Devbox with Hermes + existing memory) in 1 click.
    pub async fn discover_fleet_router_hosts(
        self: &Arc<Self>,
    ) -> Result<Vec<orbit_protocol::RouterHostCapabilities>, String> {
        let host_entries: Vec<_> = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .iter()
                .map(|(hid, h)| {
                    let custom_alias = h
                        .profile
                        .custom_name
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned);
                    (
                        hid.clone(),
                        h.effective_display_name(),
                        custom_alias,
                        h.is_local,
                        h.session.is_some(),
                    )
                })
                .collect()
        };

        let fallback_cap = |host_id, host_name, is_local, online, score, reason: &str| {
            orbit_protocol::RouterHostCapabilities {
                host_id,
                host_name,
                is_local,
                online,
                hermes_installed: false,
                hermes_version: None,
                hermes_has_existing_memory: false,
                hermes_acp_ready: false,
                hermes_gateway_running: false,
                available_providers: Vec::new(),
                active_router_agent_id: None,
                active_router_status: None,
                router_enabled: false,
                recommended_score: score,
                recommendation_reason: Some(reason.to_string()),
            }
        };

        let core = Arc::clone(self);
        self.runtime
            .spawn(async move {
                let mut tasks = Vec::with_capacity(host_entries.len());
                for (hid, name, custom_alias, is_local, online) in host_entries {
                    let c = Arc::clone(&core);
                    tasks.push(core.runtime.spawn(async move {
                        if !online {
                            return fallback_cap(hid, name, is_local, false, 0, "主机未连接");
                        }
                        if let Ok(mut cap) = c
                            .send_rpc::<orbit_protocol::RouterHostCapabilities>(
                                &hid,
                                |request_id| WireMessage::ProbeRouterCapabilities { request_id },
                                "probe router capabilities",
                                Duration::from_secs(6),
                            )
                            .await
                        {
                            cap.host_id = hid;
                            cap.is_local = is_local;
                            cap.online = true;
                            if let Some(alias) = custom_alias {
                                cap.host_name = alias;
                            } else if cap.host_name.trim().is_empty() {
                                cap.host_name = name;
                            }
                            return cap;
                        }
                        fallback_cap(
                            hid,
                            name,
                            is_local,
                            true,
                            5,
                            "该主机 Daemon 版本较旧或探测超时",
                        )
                    }));
                }

                let mut out = Vec::with_capacity(tasks.len());
                for t in tasks {
                    if let Ok(cap) = t.await {
                        out.push(cap);
                    }
                }
                out.sort_by(|a, b| {
                    b.recommended_score
                        .cmp(&a.recommended_score)
                        .then_with(|| b.online.cmp(&a.online))
                        .then_with(|| a.host_name.cmp(&b.host_name))
                });
                out
            })
            .await
            .map_err(|_| "fleet router discovery cancelled".to_string())
    }

    /// Build a zero-IO chief-of-staff briefing projection across all paired hosts in memory.
    pub fn personal_agent_briefing(
        &self,
        primary_router_host_id: Option<String>,
    ) -> crate::personal_agent::PersonalAgentBriefingView {
        let hosts_guard = self.hosts.read().ok();
        let prefs_guard = self.thread_prefs.read().ok();

        struct OwnedBriefingHost {
            host_id: String,
            host_name: String,
            online: bool,
            agents: Vec<AgentCardView>,
            pending_permissions: Vec<PendingPermissionSummary>,
            conditional_timers: Vec<ConditionalTimerRecord>,
            goal_runs: Vec<GoalRunRecord>,
            agent_read_at_ms: HashMap<String, i64>,
            step_previews: HashMap<String, String>,
        }

        let mut owned_hosts: Vec<OwnedBriefingHost> = Vec::new();
        if let Some(ref hg) = hosts_guard {
            let active_subagent_parents = collect_parents_with_running_subagents(hg);
            for (hid, state) in hg.iter() {
                let armed_timer_agents = collect_agents_with_armed_timers(state);
                let active_goal_agents = collect_agents_with_active_goals(state);
                let mut agent_read_at_ms = HashMap::new();
                let mut step_previews = HashMap::new();
                let agents: Vec<AgentCardView> = state
                    .agents
                    .values()
                    .map(|a| {
                        let pref = prefs_guard
                            .as_ref()
                            .and_then(|p| p.get(&(hid.clone(), a.agent_id.clone())));
                        if let Some(p) = pref
                            && p.updated_at_ms > 0
                        {
                            agent_read_at_ms.insert(a.agent_id.clone(), p.updated_at_ms);
                        }
                        let has_running_subagents =
                            active_subagent_parents.contains(&(hid.clone(), a.agent_id.clone()));
                        let card = agent_to_card_view_with_async_state(
                            a,
                            pref,
                            has_running_subagents,
                            armed_timer_agents.contains(&a.agent_id),
                            active_goal_agents.contains(&a.agent_id),
                        );
                        if let Some(cached) = state.stage_cache.get(&a.agent_id)
                            && let Some(last_turn) = cached.turns.last()
                        {
                            let preview = if card.is_running && !card.has_background_tasks {
                                &last_turn.work_summary_live_label
                            } else {
                                &last_turn.work_summary_label
                            };
                            if !preview.trim().is_empty() {
                                step_previews.insert(a.agent_id.clone(), preview.clone());
                            }
                        }
                        card
                    })
                    .collect();

                owned_hosts.push(OwnedBriefingHost {
                    host_id: hid.clone(),
                    host_name: state.effective_display_name(),
                    online: matches!(
                        state.profile.state,
                        HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
                    ),
                    agents,
                    pending_permissions: state.pending_permissions.clone(),
                    conditional_timers: state.conditional_timers.clone(),
                    goal_runs: state.goal_runs.clone(),
                    agent_read_at_ms,
                    step_previews,
                });
            }
        }
        drop(prefs_guard);
        drop(hosts_guard);

        let inputs: Vec<crate::personal_agent::BriefingHostInput<'_>> = owned_hosts
            .iter()
            .map(|h| crate::personal_agent::BriefingHostInput {
                host_id: h.host_id.as_str(),
                host_name: h.host_name.as_str(),
                online: h.online,
                agents: h.agents.as_slice(),
                pending_permissions: h.pending_permissions.as_slice(),
                conditional_timers: h.conditional_timers.as_slice(),
                goal_runs: h.goal_runs.as_slice(),
                agent_read_at_ms: &h.agent_read_at_ms,
                step_previews: &h.step_previews,
            })
            .collect();

        crate::personal_agent::build_personal_agent_briefing(
            &inputs,
            primary_router_host_id.as_deref(),
            unix_ms_now() as i64,
        )
    }

    /// Fetch recent Personal Agent / Guardian / permission-rule auto-handled decisions from a host.
    pub async fn list_personal_agent_activity(
        &self,
        host_id: &str,
        limit: u32,
        since_ms: Option<i64>,
    ) -> Result<Vec<orbit_protocol::PersonalAgentActivityEntry>, String> {
        let clamped_limit = limit.clamp(1, 200);
        host_rpc_match!(
            self,
            host_id,
            15,
            "list_personal_agent_activity",
            |request_id| WireMessage::ListPersonalAgentActivity {
                request_id,
                limit: clamped_limit,
                since_ms,
            },
            PersonalAgentActivitySnapshot { entries } => entries
        )
    }

    /// Return the user's persisted global Primary Personal Router host selection (if configured).
    pub fn get_primary_router_selection(&self) -> Option<orbit_protocol::PrimaryRouterSelection> {
        let raw = self
            .store
            .get_client_kv("primary_router_selection")
            .ok()
            .flatten()?;
        serde_json::from_str(&raw).ok()
    }

    /// Persist (or clear) the user's global Primary Personal Router host selection across the Fleet
    /// and sync across devices via Cloud Sync preferences.
    pub fn set_primary_router_selection(
        self: &Arc<Self>,
        selection: Option<orbit_protocol::PrimaryRouterSelection>,
    ) -> Result<Option<orbit_protocol::PrimaryRouterSelection>, String> {
        let now_ms = chrono::Utc::now().timestamp_millis().max(0);
        let result = match selection {
            Some(mut sel) => {
                if sel.updated_at_ms == 0 {
                    sel.updated_at_ms = now_ms as u64;
                }
                let json = serde_json::to_string(&sel)
                    .map_err(|e| format!("failed to serialize primary router selection: {e}"))?;
                self.store
                    .set_client_kv("primary_router_selection", &json, now_ms)
                    .map_err(|e| format!("failed to persist primary router selection: {e}"))?;
                let mut prefs = load_sync_prefs_from_store(&self.store);
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(&json) {
                    prefs.insert(
                        "primary_router_selection".to_string(),
                        SyncedPreferenceEntry {
                            value: val,
                            updated_at_ms: now_ms,
                        },
                    );
                    let _ = save_sync_prefs_to_store(&self.store, &prefs);
                }
                Some(sel)
            }
            None => {
                self.store
                    .set_client_kv("primary_router_selection", "null", now_ms)
                    .map_err(|e| format!("failed to clear primary router selection: {e}"))?;
                let mut prefs = load_sync_prefs_from_store(&self.store);
                prefs.insert(
                    "primary_router_selection".to_string(),
                    SyncedPreferenceEntry {
                        value: serde_json::Value::Null,
                        updated_at_ms: now_ms,
                    },
                );
                let _ = save_sync_prefs_to_store(&self.store, &prefs);
                None
            }
        };
        if let Some(ref sel) = result {
            self.sync_fleet_connected_hosts(&sel.host_id);
        }
        if self.cloud_sync_status().state == crate::cloud_sync::CloudSyncState::Ready {
            self.schedule_cloud_auto_sync(false);
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(result)
    }

    /// Export ready-to-paste external Hermes Gateway MCP + SOUL/Skill configuration for a host.
    pub async fn export_hermes_bridge_config_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<orbit_protocol::HermesBridgeBundle, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ExportHermesBridgeConfig { request_id: req_id },
            "send failed",
            Duration::from_secs(12),
        )
        .await
    }

    /// Current mesh registrations grouped by the host that owns them, including offline hosts.
    pub fn get_fleet_mesh_snapshot(
        &self,
    ) -> Result<HashMap<String, Vec<ConnectedHostSummary>>, String> {
        Ok(self
            .hosts
            .read()
            .map_err(|_| "host lock poisoned")?
            .iter()
            .map(|(id, h)| (id.clone(), h.connected_hosts.clone()))
            .collect())
    }

    // --- Serverless E2EE Cloud Sync (Cloudflare Workers + D1, GitHub & Google OAuth) ---

    pub(super) fn cloud_client(&self) -> OrbitCloudClient {
        self.cloud_sync_client
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    #[cfg(test)]
    pub(crate) fn set_cloud_sync_base_url_for_test(&self, base_url: impl Into<String>) {
        if let Ok(mut g) = self.cloud_sync_client.write() {
            *g = OrbitCloudClient::with_base_url(base_url);
        }
    }

    #[cfg(test)]
    pub(crate) fn cloud_sync_login_with_session_for_test(
        self: &Arc<Self>,
        session_token: &str,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        let cfg = load_sync_config_from_store(&self.store);
        let base_url = self
            .cloud_client()
            .resolve_base_url(None, cfg.server_url.as_deref())?;
        self.finalize_cloud_login_blocking(&base_url, session_token, None)
    }

    pub(super) fn record_cloud_meta_mutation(
        &self,
        f: impl FnOnce(&mut crate::cloud_sync::CloudSyncLocalMeta),
    ) {
        let mut meta = load_sync_meta_from_store(&self.store);
        f(&mut meta);
        let _ = save_sync_meta_to_store(&self.store, &meta);
    }

    /// Inspect current Cloud Sync state, account identity, and last sync summary.
    pub fn cloud_sync_status(&self) -> CloudSyncStatusView {
        let cfg = load_sync_config_from_store(&self.store);
        self.refresh_cloud_sync_poll_eligible(&cfg);
        cfg.to_status_view(self.cloud_sync_in_flight.load(Ordering::SeqCst))
    }

    /// Generate a high-entropy human-readable Recovery Key (`orbit-XXXX-XXXX-XXXX-XXXX-XXXX`).
    pub fn cloud_sync_generate_passphrase(&self) -> String {
        generate_sync_passphrase()
    }

    /// Persist (or clear) a custom Orbit Cloud Sync server URL (e.g. `https://orbit-cloud-sync.<subdomain>.workers.dev`).
    pub fn cloud_sync_set_server_url(
        &self,
        server_url: Option<String>,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        let normalized = match server_url
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(normalize_cloud_sync_server_url(raw)?),
            None => None,
        };
        let mut cfg = load_sync_config_from_store(&self.store);
        cfg.server_url = normalized;
        cfg.provider = crate::cloud_sync::CloudSyncProviderKind::OrbitCloud;
        save_sync_config_to_store(&self.store, &cfg)?;
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(cfg.to_status_view(self.cloud_sync_in_flight.load(Ordering::SeqCst)))
    }

    /// Toggle automatic background Cloud Sync when hosts/projects/preferences change.
    pub fn cloud_sync_set_auto_sync(
        &self,
        enabled: bool,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        let mut cfg = load_sync_config_from_store(&self.store);
        cfg.auto_sync_enabled = enabled;
        save_sync_config_to_store(&self.store, &cfg)?;
        self.refresh_cloud_sync_poll_eligible(&cfg);
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(cfg.to_status_view(self.cloud_sync_in_flight.load(Ordering::SeqCst)))
    }

    /// Start 1-click browser OAuth sign-in (`github` or `google`) via the Orbit Cloud Sync Worker.
    pub fn cloud_sync_start_auth_flow(
        &self,
        provider: CloudAuthProvider,
        server_url_override: Option<String>,
    ) -> Result<CloudAuthFlowStartView, ClientCoreError> {
        let mut cfg = load_sync_config_from_store(&self.store);
        if let Some(raw) = server_url_override
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let normalized = normalize_cloud_sync_server_url(raw)?;
            cfg.server_url = Some(normalized);
            cfg.provider = crate::cloud_sync::CloudSyncProviderKind::OrbitCloud;
            save_sync_config_to_store(&self.store, &cfg)?;
        }
        let client = self.cloud_client();
        let base_url =
            client.resolve_base_url(server_url_override.as_deref(), cfg.server_url.as_deref())?;
        let device_label = std::env::var("HOSTNAME")
            .or_else(|_| std::env::var("COMPUTERNAME"))
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let started = self.run_mobile_rpc(client.start_auth_flow(
            &base_url,
            provider,
            device_label.as_deref(),
        ))?;
        Ok(started)
    }

    /// Poll the Orbit Cloud Sync Worker once for browser sign-in completion.
    pub fn cloud_sync_poll_auth_flow(
        self: &Arc<Self>,
        flow_id: &str,
        poll_secret: &str,
        server_url_override: Option<String>,
    ) -> Result<CloudSyncDevicePollView, ClientCoreError> {
        let cfg = load_sync_config_from_store(&self.store);
        let client = self.cloud_client();
        let base_url =
            client.resolve_base_url(server_url_override.as_deref(), cfg.server_url.as_deref())?;
        let outcome = match self.run_mobile_rpc(client.poll_auth_flow_once(
            &base_url,
            flow_id,
            poll_secret,
        )) {
            Ok(outcome) => outcome,
            Err(err) if err.is_transient_poll_error() => {
                let wait = err.backoff_hint_secs().unwrap_or(5).clamp(2, 60);
                return Ok(CloudSyncDevicePollView {
                    status: CloudSyncDevicePollStatus::SlowDown,
                    interval_secs: Some(wait),
                    error: Some(format_cloud_sync_error(&err)),
                    sync_status: None,
                });
            }
            Err(err) => return Err(err.into()),
        };

        match outcome {
            AuthPollOutcome::Pending { interval_secs } => Ok(CloudSyncDevicePollView {
                status: CloudSyncDevicePollStatus::Pending,
                interval_secs,
                error: None,
                sync_status: None,
            }),
            AuthPollOutcome::SlowDown { interval_secs } => Ok(CloudSyncDevicePollView {
                status: CloudSyncDevicePollStatus::SlowDown,
                interval_secs: Some(interval_secs),
                error: None,
                sync_status: None,
            }),
            AuthPollOutcome::Expired => Ok(CloudSyncDevicePollView {
                status: CloudSyncDevicePollStatus::Expired,
                interval_secs: None,
                error: Some("Sign-in session expired — please start again.".into()),
                sync_status: None,
            }),
            AuthPollOutcome::Denied { error } => Ok(CloudSyncDevicePollView {
                status: CloudSyncDevicePollStatus::Denied,
                interval_secs: None,
                error: Some(error.unwrap_or_else(|| "Sign-in was cancelled.".into())),
                sync_status: None,
            }),
            AuthPollOutcome::Authorized {
                session_token,
                user,
            } => {
                let status =
                    self.finalize_cloud_login_blocking(&base_url, &session_token, Some(user))?;
                Ok(CloudSyncDevicePollView {
                    status: CloudSyncDevicePollStatus::Authorized,
                    interval_secs: None,
                    error: None,
                    sync_status: Some(status),
                })
            }
        }
    }

    pub(super) fn mirror_cloud_sync_to_cli_file_if_local(&self, cfg: &PersistedCloudSyncConfig) {
        if self.is_ephemeral_memory {
            return;
        }
        if let Some(orbit_home) = crate::desktop_ops::resolve_orbit_home_dir() {
            let _ = crate::cloud_sync::save_cli_sync_config(&orbit_home, cfg);
        }
    }

    pub(super) fn finalize_cloud_login_blocking(
        self: &Arc<Self>,
        base_url: &str,
        session_token: &str,
        preverified_user: Option<crate::cloud_sync::CloudUserProfile>,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        let trimmed_token = session_token.trim().to_string();
        let client = self.cloud_client();
        let mut cfg = load_sync_config_from_store(&self.store);

        let user = match preverified_user {
            Some(u) => u,
            None => self.run_mobile_rpc(client.verify_session(base_url, &trimmed_token))?,
        };
        self.reset_cloud_sync_backoff();
        let account_changed = cfg.account_id.as_deref() != Some(user.id.as_str());
        if account_changed {
            cfg.clear_derived_key();
            cfg.last_etag = None;
            cfg.last_synced_at_ms = None;
            cfg.last_vault_revision = 0;
            cfg.remote_vault_exists = false;
        }
        cfg.provider = crate::cloud_sync::CloudSyncProviderKind::OrbitCloud;
        if cfg.server_url.is_none() && crate::cloud_sync::DEFAULT_CLOUD_SYNC_URL.trim() != base_url
        {
            cfg.server_url = Some(base_url.to_string());
        }
        cfg.session_token = Some(trimmed_token.clone());
        cfg.auth_provider = Some(user.provider.as_str().to_string());
        cfg.account_id = Some(user.id);
        cfg.account_login = Some(user.login);
        cfg.account_name = user.name;
        cfg.account_avatar_url = user.avatar_url;
        cfg.last_error = None;
        cfg.last_error_kind = None;
        cfg.backoff_until_ms = None;

        // Persist verified session immediately before fetching vault bundle.
        save_sync_config_to_store(&self.store, &cfg)?;
        self.mirror_cloud_sync_to_cli_file_if_local(&cfg);

        let need_auto_key = !cfg.require_manual_passphrase;
        let fetched = self.run_mobile_rpc(client.fetch_vault_and_auto_key(
            base_url,
            &trimmed_token,
            need_auto_key,
        ));
        let (remote_vault, remote_auto_key) = match fetched {
            Ok(pair) => pair,
            Err(err) => {
                self.record_cloud_sync_failure_and_persist(&err);
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                return Err(err.into());
            }
        };

        let mut sync_immediately = false;
        if let Some(vault) = remote_vault {
            cfg.remote_vault_exists = true;
            if let Some(ref etag) = vault.etag {
                cfg.last_etag = Some(etag.clone());
            }

            if !cfg.require_manual_passphrase
                && let Some(ref auto_key) = remote_auto_key
                && let Ok(key) =
                    crate::cloud_sync::derived_key_from_auto_unlock(auto_key, Some(&vault))
                && decrypt_remote_with_cached_key(&key, &vault).is_ok()
            {
                cfg.set_derived_key(&key);
                sync_immediately = true;
            } else if let Some(cached) = cfg.derived_key() {
                if !cached.matches_envelope(&vault.envelope) {
                    cfg.clear_derived_key();
                } else {
                    sync_immediately = true;
                }
            }
        } else {
            cfg.remote_vault_exists = false;
            if !cfg.require_manual_passphrase {
                if let Some(ref auto_key) = remote_auto_key
                    && let Ok(key) = crate::cloud_sync::derived_key_from_auto_unlock(auto_key, None)
                {
                    cfg.set_derived_key(&key);
                } else {
                    let key = cfg
                        .derived_key()
                        .unwrap_or_else(orbit_crypto::generate_random_vault_key);
                    match self.run_mobile_rpc(client.save_auto_unlock_key(
                        base_url,
                        &trimmed_token,
                        &key,
                    )) {
                        Ok(()) => cfg.set_derived_key(&key),
                        Err(err) => {
                            self.record_cloud_sync_failure_and_persist(&err);
                            self.emit(|revision| CoreNotification::FleetChanged { revision });
                            return Err(err.into());
                        }
                    }
                }
                sync_immediately = true;
            }
        }
        let auto_sync_ready = cfg.derived_key().is_some();
        save_sync_config_to_store(&self.store, &cfg)?;
        self.mirror_cloud_sync_to_cli_file_if_local(&cfg);
        self.refresh_cloud_sync_poll_eligible(&cfg);
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        if sync_immediately {
            let _ = self.cloud_sync_now();
        } else if auto_sync_ready {
            self.schedule_cloud_auto_sync(false);
        }
        Ok(load_sync_config_from_store(&self.store).to_status_view(false))
    }

    /// Export a self-contained `orbit://sync-login?v=2&p=...` URI so another device (e.g. mobile or CLI)
    /// can link the current Orbit Cloud Sync session & master vault key in one QR scan.
    pub fn cloud_sync_export_device_link_uri(self: &Arc<Self>) -> Result<String, ClientCoreError> {
        let cfg = load_sync_config_from_store(&self.store);
        let token = cfg
            .session_token
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or(CloudSyncError::NotSignedIn)?
            .to_string();
        let key = cfg.derived_key().ok_or(CloudSyncError::VaultLocked)?;
        let server_url = self
            .cloud_client()
            .resolve_base_url(None, cfg.server_url.as_deref())
            .ok();
        let primary_relay_url = load_fleet_network_from_store(&self.store)
            .and_then(|n| n.primary_relay_url)
            .or_else(|| {
                self.hosts
                    .read()
                    .ok()
                    .and_then(|g| g.values().find_map(|h| h.profile.relay_url.clone()))
            });
        let payload = crate::cloud_sync::CloudSyncDeviceLinkPayload {
            v: crate::cloud_sync::CLOUD_SYNC_DEVICE_LINK_VERSION,
            session_token: token,
            server_url,
            key_b64: Some(key.key_b64().to_string()),
            salt_b64: Some(key.salt_b64),
            kdf_params: Some(key.kdf_params),
            auth_provider: cfg.auth_provider,
            account_login: cfg.account_login,
            relay_url: primary_relay_url,
        };
        crate::cloud_sync::encode_device_link_uri(&payload)
            .map_err(|e| ClientCoreError::Transport(e.to_string()))
    }

    /// Import an `orbit://sync-login?v=2&p=...` Device Link URI, verify the session, hydrate the local
    /// decryption key, seed the shared Relay URL if present, and run an immediate Cloud Sync.
    pub fn cloud_sync_import_device_link_uri(
        self: &Arc<Self>,
        uri: &str,
    ) -> Result<CloudSyncResultView, ClientCoreError> {
        let payload = crate::cloud_sync::decode_device_link_uri(uri)
            .map_err(|e| ClientCoreError::Transport(e.to_string()))?;
        let token = payload.session_token.trim().to_string();
        let client = self.cloud_client();
        let mut cfg = load_sync_config_from_store(&self.store);
        let base_url =
            client.resolve_base_url(payload.server_url.as_deref(), cfg.server_url.as_deref())?;
        let user = self.run_mobile_rpc(client.verify_session(&base_url, &token))?;
        self.reset_cloud_sync_backoff();
        let account_changed = cfg.account_id.as_deref() != Some(user.id.as_str());
        if account_changed {
            cfg.clear_derived_key();
            cfg.last_etag = None;
            cfg.last_synced_at_ms = None;
            cfg.last_vault_revision = 0;
            cfg.remote_vault_exists = false;
        }
        let need_auto_key = payload.key_b64.is_none() && !cfg.require_manual_passphrase;
        let (remote_vault, remote_auto_key) =
            self.run_mobile_rpc(client.fetch_vault_and_auto_key(&base_url, &token, need_auto_key))?;
        cfg.provider = crate::cloud_sync::CloudSyncProviderKind::OrbitCloud;
        if let Some(ref url) = payload.server_url {
            cfg.server_url = Some(normalize_cloud_sync_server_url(url)?);
        }
        cfg.session_token = Some(token);
        cfg.auth_provider = Some(user.provider.as_str().to_string());
        cfg.account_id = Some(user.id);
        cfg.account_login = Some(user.login);
        cfg.account_name = user.name;
        cfg.account_avatar_url = user.avatar_url;
        cfg.last_error = None;
        cfg.last_error_kind = None;
        cfg.backoff_until_ms = None;
        self.mirror_cloud_sync_to_cli_file_if_local(&cfg);
        if let Some(ref vault) = remote_vault {
            cfg.remote_vault_exists = true;
            if let Some(ref etag) = vault.etag {
                cfg.last_etag = Some(etag.clone());
            }
        }

        if let Some(ref key_b64) = payload.key_b64 {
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
            let key = orbit_crypto::DerivedVaultKey::from_b64(key_b64, salt, params)
                .map_err(CloudSyncError::from)?;
            cfg.set_derived_key(&key);
        } else if let Some(ref auto_key) = remote_auto_key {
            let key =
                crate::cloud_sync::derived_key_from_auto_unlock(auto_key, remote_vault.as_ref())?;
            cfg.set_derived_key(&key);
        }

        if let Some(ref relay_url) = payload.relay_url
            && let Some(normalized) = normalize_relay_input(Some(relay_url))
        {
            let mut net = load_fleet_network_from_store(&self.store).unwrap_or_default();
            if net.primary_relay_url.is_none() && !net.is_primary_relay_explicitly_cleared() {
                net.primary_relay_url = Some(normalized.clone());
                net.relay_urls.retain(|u| u != &normalized);
                net.relay_urls.insert(0, normalized);
                net.relay_urls
                    .truncate(crate::cloud_sync::MAX_SYNCED_RELAY_URLS);
                // Use bootstrap timestamp `1` so remote vault's authoritative `fleet_network`
                // wins without causing a spurious re-push on QR import.
                net.updated_at_ms = net.updated_at_ms.max(1);
                let _ = save_fleet_network_to_store(&self.store, &net);
            }
        }

        save_sync_config_to_store(&self.store, &cfg)?;
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.cloud_sync_now()
    }

    /// Enable manual passphrase mode on new devices after proving that `passphrase` can decrypt
    /// the remote vault. If `passphrase` already decrypts the remote vault (Path A), no
    /// re-encryption is performed; otherwise (Path B) the vault is decrypted with the locally
    /// cached key, re-encrypted with a fresh key derived from `passphrase`, pushed, and read back
    /// to verify decryption before the remote auto-unlock key gist is deleted.
    pub fn cloud_sync_enable_manual_passphrase(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        let core = Arc::clone(self);
        let pass = passphrase.to_string();
        self.run_mobile_rpc(core.cloud_sync_enable_manual_passphrase_async(&pass))
            .map_err(Into::into)
    }

    pub(super) async fn cloud_sync_enable_manual_passphrase_async(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncStatusView, CloudSyncError> {
        let _guard = self.cloud_sync_mutex.lock().await;
        self.cloud_sync_in_flight.store(true, Ordering::SeqCst);
        let res = self
            .cloud_sync_enable_manual_passphrase_inner(passphrase)
            .await;
        self.cloud_sync_in_flight.store(false, Ordering::SeqCst);
        res
    }

    pub(super) async fn cloud_sync_enable_manual_passphrase_inner(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncStatusView, CloudSyncError> {
        // 1. Preconditions: signed in, non-empty trimmed passphrase, cached local key.
        // Never mutate local or remote state if any precondition fails.
        let mut cfg = load_sync_config_from_store(&self.store);
        let token = cfg
            .session_token
            .clone()
            .filter(|s| !s.trim().is_empty())
            .ok_or(CloudSyncError::NotSignedIn)?;

        let trimmed_pass = passphrase.trim();
        if trimmed_pass.is_empty() {
            return Err(CloudSyncError::Crypto(
                orbit_crypto::VaultCryptoError::EmptyPassphrase,
            ));
        }

        let cached_key = cfg.derived_key().ok_or(CloudSyncError::VaultLocked)?;

        // 2. Fetch the current remote vault (capturing its ETag).
        let client = self.cloud_client();
        let base_url = client.resolve_base_url(None, cfg.server_url.as_deref())?;
        let (remote_vault, remote_etag) = match client
            .fetch_vault_conditional(&base_url, &token, None)
            .await?
        {
            VaultConditionalFetch::Updated { vault, etag } => (Some(*vault), etag),
            VaultConditionalFetch::NotModified | VaultConditionalFetch::NotFound => (None, None),
        };
        let remote_vault = remote_vault.ok_or_else(|| {
            CloudSyncError::InvalidVault(
                "no remote cloud vault exists yet — sync once before enabling manual passphrase mode"
                    .into(),
            )
        })?;

        let now_ms = now_unix_ms();

        // 3. Path A: prove whether `trimmed_pass` already decrypts the current remote vault.
        let direct_verified = orbit_crypto::derive_vault_key(
            trimmed_pass,
            &remote_vault.envelope.salt_b64,
            remote_vault.envelope.kdf_params,
        )
        .ok()
        .and_then(|candidate_key| {
            orbit_crypto::decrypt_vault_json::<crate::cloud_sync::CloudVaultPayload>(
                &candidate_key,
                &remote_vault.envelope,
            )
            .ok()
            .map(|payload| (candidate_key, payload))
        });

        let (manual_ts, pushed_manual_flag) = if let Some((verified_key, remote_payload)) =
            direct_verified
        {
            // Path A succeeded without re-encryption: remote salt stays untouched.
            cfg.set_derived_key(&verified_key);
            cfg.remote_vault_exists = true;
            let manual_ts = now_ms
                .max(
                    cfg.require_manual_passphrase_updated_at_ms
                        .saturating_add(1),
                )
                .max(
                    remote_payload
                        .require_manual_passphrase_updated_at_ms
                        .saturating_add(1),
                );
            (manual_ts, false)
        } else {
            // 4. Path B: guard against stale local cache before re-encrypting & pushing.
            if let Some(local_etag) = cfg
                .last_etag
                .as_deref()
                .and_then(normalize_etag_for_compare)
                && let Some(cur_remote_etag) =
                    remote_etag.as_deref().and_then(normalize_etag_for_compare)
                && local_etag != cur_remote_etag
            {
                return Err(CloudSyncError::InvalidVault(
                    "remote cloud vault was updated on another device — run Sync Now before enabling manual passphrase mode"
                        .into(),
                ));
            }
            // Decrypt remote payload with locally cached key, re-encrypt with a fresh key derived
            // from `trimmed_pass`, push, then re-fetch and verify decryption before touching the
            // auto-unlock key.
            let remote_payload = decrypt_remote_with_cached_key(&cached_key, &remote_vault)?;
            let manual_ts = now_ms
                .max(
                    cfg.require_manual_passphrase_updated_at_ms
                        .saturating_add(1),
                )
                .max(
                    remote_payload
                        .require_manual_passphrase_updated_at_ms
                        .saturating_add(1),
                );
            let mut next_payload = remote_payload.clone();
            next_payload.require_manual_passphrase = true;
            next_payload.require_manual_passphrase_updated_at_ms = manual_ts;
            next_payload.revision = next_payload.revision.saturating_add(1);
            next_payload.updated_at_ms = next_payload.updated_at_ms.max(now_ms);

            let new_key = orbit_crypto::derive_new_vault_key(trimmed_pass)?;
            let (pushed_rev, pushed_etag) =
                push_vault_payload_with_etag(&client, &base_url, &token, &new_key, &next_payload)
                    .await?;

            // Mandatory read-back verification before auto-key may ever be deleted.
            let verified_vault = client
                    .fetch_vault(&base_url, &token)
                    .await
                    .map_err(|err| {
                        CloudSyncError::InvalidVault(format!(
                            "vault was re-encrypted with the new passphrase, but verification failed ({err}); save your passphrase and retry"
                        ))
                    })?
                    .ok_or_else(|| {
                        CloudSyncError::InvalidVault(
                            "vault was re-encrypted with the new passphrase, but verification failed; save your passphrase and retry"
                                .into(),
                        )
                    })?;

            let envelope_matches_new_key = verified_vault.envelope.salt_b64 == new_key.salt_b64
                && verified_vault.envelope.kdf_params == new_key.kdf_params;
            let verified_payload = if envelope_matches_new_key {
                orbit_crypto::derive_vault_key(
                    trimmed_pass,
                    &verified_vault.envelope.salt_b64,
                    verified_vault.envelope.kdf_params,
                )
                .ok()
                .and_then(|re_derived| {
                    orbit_crypto::decrypt_vault_json::<crate::cloud_sync::CloudVaultPayload>(
                        &re_derived,
                        &verified_vault.envelope,
                    )
                    .ok()
                })
            } else {
                None
            };

            let Some(verified_payload) = verified_payload.filter(|p| *p == next_payload) else {
                return Err(CloudSyncError::InvalidVault(
                        "vault was re-encrypted with the new passphrase, but verification failed; save your passphrase and retry"
                            .into(),
                    ));
            };
            debug_assert_eq!(verified_payload.hosts, remote_payload.hosts);
            debug_assert_eq!(verified_payload.projects, remote_payload.projects);
            debug_assert_eq!(verified_payload.project_order, remote_payload.project_order);
            debug_assert_eq!(verified_payload.preferences, remote_payload.preferences);
            debug_assert_eq!(verified_payload.fleet_network, remote_payload.fleet_network);

            // Persist the verified new key before deleting auto-key so a transient delete error
            // keeps the local device unlocked and ready to retry via Path A.
            cfg.set_derived_key(&new_key);
            cfg.remote_vault_exists = true;
            cfg.last_etag = pushed_etag;
            cfg.last_vault_revision = pushed_rev.max(next_payload.revision);
            save_sync_config_to_store(&self.store, &cfg)?;
            (manual_ts, true)
        };

        // 5. Verification has succeeded — now delete the remote auto-unlock key.
        client.delete_auto_unlock_key(&base_url, &token).await?;

        cfg.require_manual_passphrase = true;
        cfg.require_manual_passphrase_updated_at_ms = manual_ts;
        if !pushed_manual_flag {
            // Force the follow-up sync to push the new `require_manual_passphrase` flag
            // instead of short-circuiting on a conditional 304 Not Modified.
            cfg.last_etag = None;
        }
        cfg.last_error = None;
        save_sync_config_to_store(&self.store, &cfg)?;
        self.reset_cloud_sync_backoff();
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        if !pushed_manual_flag {
            self.schedule_cloud_auto_sync(false);
        }
        Ok(cfg.to_status_view(false))
    }

    /// Toggle whether Cloud Sync requires manual passphrase entry on new devices
    /// (defaults to `false` = Dual-Gist Instant Unlock).
    ///
    /// Enabling manual passphrase mode (`require_manual == true`) is unconditionally rejected
    /// here because deleting the auto-unlock key without verifying a passphrase can permanently
    /// lock out zero-passphrase vaults. Callers must use [`Self::cloud_sync_enable_manual_passphrase`]
    /// with a verified passphrase instead.
    pub fn cloud_sync_set_manual_passphrase_mode(
        self: &Arc<Self>,
        require_manual: bool,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        if require_manual {
            return Err(CloudSyncError::InvalidVault(
                "enabling manual passphrase mode requires providing and verifying a sync passphrase"
                    .into(),
            )
            .into());
        }
        let core = Arc::clone(self);
        self.run_mobile_rpc(core.cloud_sync_disable_manual_passphrase_async())
            .map_err(Into::into)
    }

    pub(super) async fn cloud_sync_disable_manual_passphrase_async(
        self: &Arc<Self>,
    ) -> Result<CloudSyncStatusView, CloudSyncError> {
        let guard = self.cloud_sync_mutex.lock().await;
        self.cloud_sync_in_flight.store(true, Ordering::SeqCst);
        let res = self.cloud_sync_disable_manual_passphrase_inner().await;
        self.cloud_sync_in_flight.store(false, Ordering::SeqCst);
        drop(guard);
        if res.is_ok() {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            self.schedule_cloud_auto_sync(false);
        }
        res
    }

    pub(super) async fn cloud_sync_disable_manual_passphrase_inner(
        self: &Arc<Self>,
    ) -> Result<CloudSyncStatusView, CloudSyncError> {
        let mut cfg = load_sync_config_from_store(&self.store);
        cfg.require_manual_passphrase = false;
        cfg.require_manual_passphrase_updated_at_ms = now_unix_ms().max(
            cfg.require_manual_passphrase_updated_at_ms
                .saturating_add(1),
        );
        if let Some(token) = cfg.session_token.clone().filter(|s| !s.trim().is_empty())
            && let Some(key) = cfg.derived_key()
        {
            let client = self.cloud_client();
            let base_url = client.resolve_base_url(None, cfg.server_url.as_deref())?;
            client.save_auto_unlock_key(&base_url, &token, &key).await?;
        }
        save_sync_config_to_store(&self.store, &cfg)?;
        self.reset_cloud_sync_backoff();
        Ok(cfg.to_status_view(false))
    }

    pub(super) fn reset_cloud_sync_backoff(&self) {
        self.cloud_sync_consecutive_errors
            .store(0, Ordering::SeqCst);
        self.cloud_sync_backoff_until_ms.store(0, Ordering::SeqCst);
    }

    pub(super) fn record_cloud_sync_success(&self) {
        self.reset_cloud_sync_backoff();
        self.cloud_sync_last_auto_ms
            .store(unix_ms_now(), Ordering::SeqCst);
        let mut cfg = load_sync_config_from_store(&self.store);
        if cfg.last_error.is_some()
            || cfg.last_error_kind.is_some()
            || cfg.backoff_until_ms.is_some()
        {
            cfg.last_error = None;
            cfg.last_error_kind = None;
            cfg.backoff_until_ms = None;
            let _ = save_sync_config_to_store(&self.store, &cfg);
        }
        self.refresh_cloud_sync_poll_eligible(&cfg);
    }

    pub(super) fn record_cloud_sync_failure(&self, err: &CloudSyncError) -> u64 {
        let attempt = self
            .cloud_sync_consecutive_errors
            .fetch_add(1, Ordering::SeqCst)
            .saturating_add(1);
        let delay_ms = match err {
            CloudSyncError::RateLimited {
                retry_after_secs, ..
            } => (*retry_after_secs).clamp(60, 3600).saturating_mul(1_000),
            CloudSyncError::ServerApi { status: 401, .. } | CloudSyncError::NotSignedIn => {
                3_600_000
            }
            CloudSyncError::VaultLocked | CloudSyncError::PassphraseRotationRequired => 300_000,
            _ => {
                let exp_shift = attempt.saturating_sub(1).min(4);
                let exp_ms = 5_000u64.saturating_mul(1u64 << exp_shift).min(300_000);
                let hint_ms = err.backoff_hint_secs().unwrap_or(0).saturating_mul(1_000);
                exp_ms.max(hint_ms).min(300_000)
            }
        };
        let until = unix_ms_now().saturating_add(delay_ms);
        self.cloud_sync_backoff_until_ms
            .fetch_max(until, Ordering::SeqCst);
        if err.is_auth_expired() {
            self.cloud_sync_poll_eligible
                .store(false, Ordering::Relaxed);
        }
        until
    }

    pub(super) fn record_cloud_sync_failure_and_persist(&self, err: &CloudSyncError) {
        let until = self.record_cloud_sync_failure(err);
        let mut cfg = load_sync_config_from_store(&self.store);
        if matches!(err, CloudSyncError::PassphraseRotationRequired) {
            cfg.clear_derived_key();
        }
        cfg.last_error = Some(format_cloud_sync_error(err));
        cfg.last_error_kind = Some(err.error_kind());
        cfg.backoff_until_ms = Some(until as i64);
        let _ = save_sync_config_to_store(&self.store, &cfg);
        self.refresh_cloud_sync_poll_eligible(&cfg);
    }

    pub(super) async fn ensure_auto_unlock_key_locked(
        client: &OrbitCloudClient,
        base_url: &str,
        token: &str,
        key: &orbit_crypto::DerivedVaultKey,
        remote_vault: Option<&crate::cloud_sync::RemoteVault>,
        remote_auto_key: Option<&crate::cloud_sync::AutoUnlockKeyEnvelope>,
    ) -> Result<bool, CloudSyncError> {
        if let Some(ak) = remote_auto_key {
            let matches = crate::cloud_sync::derived_key_from_auto_unlock(ak, remote_vault)
                .is_ok_and(|k| k.key_b64() == key.key_b64());
            if matches {
                return Ok(false);
            }
            match client.save_auto_unlock_key(base_url, token, key).await {
                Ok(()) => return Ok(true),
                Err(err @ CloudSyncError::RateLimited { .. }) => return Err(err),
                Err(err) => {
                    tracing::warn!(error = %err, "Failed to update stale auto-unlock key");
                    return Ok(false);
                }
            }
        }
        match client.save_auto_unlock_key(base_url, token, key).await {
            Ok(()) => return Ok(true),
            Err(err @ CloudSyncError::RateLimited { .. }) => return Err(err),
            Err(err) => {
                tracing::warn!(
                    error = %err,
                    "Failed to backfill auto-unlock key; continuing vault sync"
                );
            }
        }
        Ok(false)
    }

    /// Unlock (or initialize) the E2EE Cloud Vault with the user's Sync Passphrase and perform an immediate sync.
    pub fn cloud_sync_unlock_with_passphrase(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncResultView, ClientCoreError> {
        let core = Arc::clone(self);
        let pass = passphrase.to_string();
        self.run_mobile_rpc(core.cloud_sync_unlock_async(&pass))
            .map_err(Into::into)
    }

    /// Run a full bidirectional pull -> LWW merge -> push Cloud Sync cycle now.
    pub fn cloud_sync_now(self: &Arc<Self>) -> Result<CloudSyncResultView, ClientCoreError> {
        let core = Arc::clone(self);
        self.run_mobile_rpc(core.cloud_sync_now_async())
            .map_err(Into::into)
    }

    /// Sign out of Cloud Sync on this device (revokes only this device's session token on the server;
    /// leaves remote encrypted vault and other devices untouched).
    pub fn cloud_sync_logout(
        &self,
        clear_local_hosts: bool,
    ) -> Result<CloudSyncStatusView, ClientCoreError> {
        self.reset_cloud_sync_backoff();
        let prev = load_sync_config_from_store(&self.store);
        if let Some(old_token) = prev
            .session_token
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
        {
            let client = self.cloud_client();
            if let Ok(base_url) = client.resolve_base_url(None, prev.server_url.as_deref()) {
                self.runtime.spawn(async move {
                    let _ = client.logout_session(&base_url, &old_token, false).await;
                });
            }
        }
        let cleared = PersistedCloudSyncConfig {
            server_url: prev.server_url,
            auto_sync_enabled: prev.auto_sync_enabled,
            ..PersistedCloudSyncConfig::default()
        };
        save_sync_config_to_store(&self.store, &cleared)?;
        self.mirror_cloud_sync_to_cli_file_if_local(&cleared);
        self.refresh_cloud_sync_poll_eligible(&cleared);

        if clear_local_hosts {
            let host_ids: Vec<String> = self
                .hosts
                .read()
                .map(|g| g.keys().cloned().collect())
                .unwrap_or_default();
            for hid in host_ids {
                let _ = self.store.delete_client_host(&hid);
            }
            if let Ok(mut guard) = self.hosts.write() {
                for (hid, mut h) in guard.drain() {
                    if let Some(abort) = h.connect_abort.take() {
                        abort.abort();
                    }
                    h.replace_session(None);
                    self.media_server.invalidate_host_media_lanes(&hid);
                    fail_pending_host_requests(&mut h, "Signed out of Cloud Sync");
                }
            }
            if let Ok(mut routes) = self.last_route_was_relay.write() {
                routes.clear();
            }
            if let Ok(mut projs) = self.projects.write() {
                projs.clear();
            }
        }

        self.emit(|revision| CoreNotification::FleetChanged { revision });
        Ok(cleared.to_status_view(false))
    }

    /// Return the current merged cross-device user preferences (`key -> JSON value`).
    /// Includes legacy keys plus backward-compatible mirrors projected from `ClientUiPrefsState`.
    pub fn cloud_sync_get_preferences(&self) -> HashMap<String, serde_json::Value> {
        let mut out: HashMap<String, serde_json::Value> = load_sync_prefs_from_store(&self.store)
            .into_iter()
            .filter(|(k, _)| !k.starts_with(orbit_protocol::CLOUD_UI_PREF_V2_PREFIX))
            .map(|(k, entry)| (k, entry.value))
            .collect();
        if let Ok(guard) = self.ui_prefs.read() {
            for (k, v, _) in guard.to_cloud_pref_entries() {
                if !k.starts_with(orbit_protocol::CLOUD_UI_PREF_V2_PREFIX) {
                    out.insert(k, v);
                }
            }
            if let Some(ref dm) = guard.default_session_mode {
                out.insert(
                    "draftModeUpdatedAtMs".to_string(),
                    serde_json::json!(dm.updated_at_ms),
                );
            }
        }
        out
    }

    /// Update one or more cross-device user preferences locally and schedule an auto-sync push.
    /// Legacy callers are transparently bridged into strongly-typed `ui_prefs` + Daemon realtime sync.
    pub fn cloud_sync_update_preferences(
        self: &Arc<Self>,
        patch: HashMap<String, serde_json::Value>,
    ) -> Result<(), ClientCoreError> {
        if patch.is_empty() {
            return Ok(());
        }
        let now_ms = now_unix_ms();
        let mut prefs = load_sync_prefs_from_store(&self.store);
        let mut changed = false;
        let mut ui_mask = orbit_protocol::UiPrefsChangeMask::default();
        let mut snapshot_state: Option<orbit_protocol::ClientUiPrefsState> = None;

        let mut default_mode_sync: Option<(SessionMode, i64)> = None;

        for (k, v) in patch {
            let mut entry_ts = now_ms;
            if let Ok(mut ui_guard) = self.ui_prefs.write() {
                entry_ts = ui_guard.max_updated_at_ms().saturating_add(1).max(now_ms);
                let m = ui_guard.merge_cloud_pref_entry(&k, &v, entry_ts);
                if m.any_changed {
                    ui_mask.any_changed = true;
                    ui_mask.sidebar_changed |= m.sidebar_changed;
                    ui_mask.default_mode_changed |= m.default_mode_changed;
                    if m.default_mode_changed {
                        default_mode_sync = ui_guard.default_session_mode.as_ref().and_then(|s| {
                            parse_session_mode_str(&s.value).map(|mode| (mode, s.updated_at_ms))
                        });
                    }
                    snapshot_state = Some(ui_guard.clone());
                }
            }
            let legacy_unchanged = prefs.get(&k).is_some_and(|existing| existing.value == v);
            if !legacy_unchanged || ui_mask.any_changed {
                prefs.insert(
                    k,
                    SyncedPreferenceEntry {
                        value: v,
                        updated_at_ms: entry_ts,
                    },
                );
                changed = true;
            }
        }
        if let Some((mode, ts)) = default_mode_sync {
            self.set_account_default_mode(mode, ts);
        }
        if let Some(ref ui_state) = snapshot_state
            && let Ok(raw) = serde_json::to_string(ui_state)
        {
            self.store.set_client_kv(
                orbit_protocol::KV_CLIENT_UI_PREFS_V2,
                &raw,
                ui_state.max_updated_at_ms().max(now_ms),
            )?;
            self.broadcast_ui_prefs_to_online_hosts(ui_state, None);
        }
        if changed {
            save_sync_prefs_to_store(&self.store, &prefs)?;
            self.schedule_cloud_auto_sync(false);
        }
        if ui_mask.any_changed {
            self.emit(|revision| CoreNotification::UiPreferencesChanged { revision });
            if ui_mask.sidebar_changed {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }
        Ok(())
    }

    pub(super) async fn cloud_sync_unlock_async(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncResultView, CloudSyncError> {
        let _guard = self.cloud_sync_mutex.lock().await;
        self.cloud_sync_in_flight.store(true, Ordering::SeqCst);
        let res = self.cloud_sync_unlock_inner(passphrase).await;
        self.cloud_sync_in_flight.store(false, Ordering::SeqCst);
        match &res {
            Ok(_) => self.record_cloud_sync_success(),
            Err(err) => {
                self.record_cloud_sync_failure(err);
                let mut cfg = load_sync_config_from_store(&self.store);
                cfg.last_error = Some(format_cloud_sync_error(err));
                let _ = save_sync_config_to_store(&self.store, &cfg);
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }
        res
    }

    pub(super) async fn cloud_sync_unlock_inner(
        self: &Arc<Self>,
        passphrase: &str,
    ) -> Result<CloudSyncResultView, CloudSyncError> {
        let mut cfg = load_sync_config_from_store(&self.store);
        let token = cfg
            .session_token
            .clone()
            .filter(|s| !s.trim().is_empty())
            .ok_or(CloudSyncError::NotSignedIn)?;

        let client = self.cloud_client();
        let base_url = client.resolve_base_url(None, cfg.server_url.as_deref())?;
        let (key, remote_vault, remote_payload) =
            unlock_remote_vault_with_passphrase(&client, &base_url, &token, passphrase).await?;

        cfg.set_derived_key(&key);
        if let Some(ref vault) = remote_vault {
            cfg.remote_vault_exists = true;
            if let Some(ref etag) = vault.etag {
                cfg.last_etag = Some(etag.clone());
            }
        }
        cfg.last_error = None;
        reconcile_manual_passphrase_from_remote(&mut cfg, remote_payload.as_ref());
        if !cfg.require_manual_passphrase {
            let remote_auto_key = client
                .fetch_vault_and_auto_key(&base_url, &token, true)
                .await
                .ok()
                .and_then(|(_, ak)| ak);
            let _ = Self::ensure_auto_unlock_key_locked(
                &client,
                &base_url,
                &token,
                &key,
                remote_vault.as_ref(),
                remote_auto_key.as_ref(),
            )
            .await?;
        }
        save_sync_config_to_store(&self.store, &cfg)?;

        self.merge_apply_and_push_locked(
            &client,
            &base_url,
            &token,
            &key,
            &mut cfg,
            remote_payload.as_ref(),
        )
        .await
    }

    pub(super) async fn cloud_sync_now_async(
        self: &Arc<Self>,
    ) -> Result<CloudSyncResultView, CloudSyncError> {
        let _guard = self.cloud_sync_mutex.lock().await;
        self.cloud_sync_in_flight.store(true, Ordering::SeqCst);
        let res = self.cloud_sync_now_inner().await;
        self.cloud_sync_in_flight.store(false, Ordering::SeqCst);
        match &res {
            Ok(_) => self.record_cloud_sync_success(),
            Err(err) => {
                self.record_cloud_sync_failure_and_persist(err);
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }
        res
    }

    pub(super) async fn cloud_sync_now_inner(
        self: &Arc<Self>,
    ) -> Result<CloudSyncResultView, CloudSyncError> {
        let mut cfg = load_sync_config_from_store(&self.store);
        let token = cfg
            .session_token
            .clone()
            .filter(|s| !s.trim().is_empty())
            .ok_or(CloudSyncError::NotSignedIn)?;

        let client = self.cloud_client();
        let base_url = client.resolve_base_url(None, cfg.server_url.as_deref())?;
        let need_key_lookup = cfg.derived_key().is_none() && !cfg.require_manual_passphrase;
        let has_local_dirty = self.store.cloud_dirty_revision().ok().flatten().is_some();
        let (remote_vault, remote_auto_key, fetched_etag) = if !need_key_lookup {
            let conditional_etag = if !has_local_dirty && cfg.last_synced_at_ms.is_some() {
                cfg.last_etag.as_deref()
            } else {
                None
            };
            match client
                .fetch_vault_conditional(&base_url, &token, conditional_etag)
                .await?
            {
                VaultConditionalFetch::NotModified => {
                    let now_ms = now_unix_ms();
                    cfg.last_synced_at_ms = Some(now_ms);
                    cfg.last_error = None;
                    cfg.last_error_kind = None;
                    cfg.backoff_until_ms = None;
                    let _ = save_sync_config_to_store(&self.store, &cfg);
                    return Ok(CloudSyncResultView {
                        vault_revision: cfg.last_vault_revision,
                        synced_at_ms: now_ms,
                        ..Default::default()
                    });
                }
                VaultConditionalFetch::Updated { vault, etag } => (Some(*vault), None, etag),
                VaultConditionalFetch::NotFound => (None, None, None),
            }
        } else {
            let (vault, auto_key) = client
                .fetch_vault_and_auto_key(&base_url, &token, !cfg.require_manual_passphrase)
                .await?;
            let etag = vault.as_ref().and_then(|v| v.etag.clone());
            (vault, auto_key, etag)
        };
        if let Some(etag) = fetched_etag {
            cfg.last_etag = Some(etag);
        }

        let key = if let Some(cached) = cfg.derived_key() {
            cached
        } else if !cfg.require_manual_passphrase
            && let Some(ref auto_key) = remote_auto_key
        {
            let derived =
                crate::cloud_sync::derived_key_from_auto_unlock(auto_key, remote_vault.as_ref())?;
            cfg.set_derived_key(&derived);
            save_sync_config_to_store(&self.store, &cfg)?;
            derived
        } else {
            return Err(CloudSyncError::VaultLocked);
        };

        let remote_payload = if let Some(ref vault) = remote_vault {
            cfg.remote_vault_exists = true;
            Some(decrypt_remote_with_cached_key(&key, vault)?)
        } else {
            cfg.remote_vault_exists = false;
            None
        };

        let cfg_updated =
            reconcile_manual_passphrase_from_remote(&mut cfg, remote_payload.as_ref());
        let auto_key_synced = !cfg.require_manual_passphrase
            && remote_auto_key.is_some()
            && Self::ensure_auto_unlock_key_locked(
                &client,
                &base_url,
                &token,
                &key,
                remote_vault.as_ref(),
                remote_auto_key.as_ref(),
            )
            .await?;
        if auto_key_synced || cfg_updated {
            save_sync_config_to_store(&self.store, &cfg)?;
        }

        self.merge_apply_and_push_locked(
            &client,
            &base_url,
            &token,
            &key,
            &mut cfg,
            remote_payload.as_ref(),
        )
        .await
    }

    pub(super) async fn merge_apply_and_push_locked(
        self: &Arc<Self>,
        client: &OrbitCloudClient,
        base_url: &str,
        token: &str,
        key: &orbit_crypto::DerivedVaultKey,
        cfg: &mut PersistedCloudSyncConfig,
        remote_payload: Option<&crate::cloud_sync::CloudVaultPayload>,
    ) -> Result<CloudSyncResultView, CloudSyncError> {
        let now_ms = now_unix_ms();
        reconcile_manual_passphrase_from_remote(cfg, remote_payload);
        let mut local_meta = load_sync_meta_from_store(&self.store);
        let mut local_prefs = load_sync_prefs_from_store(&self.store);
        for pref in self
            .store
            .list_client_thread_prefs()
            .map_err(|e| CloudSyncError::Storage(e.to_string()))?
        {
            if pref.updated_at_ms > 0 {
                let key = thread_sync_key(&pref);
                let value = serde_json::to_value(&pref)
                    .map_err(|e| CloudSyncError::Storage(e.to_string()))?;
                local_prefs.insert(
                    key,
                    SyncedPreferenceEntry {
                        value,
                        updated_at_ms: pref.updated_at_ms,
                    },
                );
            }
        }
        if !local_prefs.contains_key("primary_router_selection")
            && let Ok(Some(raw_sel)) = self.store.get_client_kv("primary_router_selection")
            && let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw_sel)
        {
            let ts = val
                .get("updated_at_ms")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            local_prefs.insert(
                "primary_router_selection".to_string(),
                SyncedPreferenceEntry {
                    value: val,
                    updated_at_ms: ts,
                },
            );
        }
        if let Ok(ui_guard) = self.ui_prefs.read() {
            for (k, v, ts) in ui_guard.to_cloud_pref_entries() {
                let should_insert = local_prefs
                    .get(&k)
                    .is_none_or(|existing| ts >= existing.updated_at_ms);
                if should_insert {
                    local_prefs.insert(
                        k,
                        SyncedPreferenceEntry {
                            value: v,
                            updated_at_ms: ts,
                        },
                    );
                }
            }
        }
        let prev_mesh_id = self.active_mesh_id();
        let mut local_fleet_network =
            load_fleet_network_from_store(&self.store).unwrap_or_default();
        if local_fleet_network
            .fleet_id
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
        {
            local_fleet_network.fleet_id = Some(prev_mesh_id.clone());
        }
        let local_fleet_network = Some(local_fleet_network);

        // Authoritatively prefer this machine's persisted `$ORBIT_HOME/pairing-secret` and
        // `$ORBIT_HOME/config.json` relay_url over any cached or remote synced value before merging
        // so rotated secrets or upgraded Cloudflare relays never roll back.
        let (local_daemon_id, local_daemon_secret) = read_local_host_identity_and_secret();
        let local_daemon_relay = read_local_daemon_relay_url();
        let mut refreshed_local_stored: Option<StoredHostProfile> = None;
        let mut refreshed_local_ts: Option<(String, i64)> = None;
        if let Some((local_hid, local_pub)) = local_daemon_id.as_ref()
            && let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(local_hid)
            && h.profile.daemon_pubkey_b64 == *local_pub
        {
            let remote_host_ts = remote_payload
                .and_then(|r| r.hosts.get(local_hid))
                .map(|r| r.updated_at_ms)
                .unwrap_or(0);
            if let Some(local_secret) = local_daemon_secret.as_ref() {
                let remote_secret_ts = remote_payload
                    .and_then(|r| r.hosts.get(local_hid))
                    .map(|r| r.pairing_secret_updated_at_ms)
                    .unwrap_or(0);
                let remote_secret_differs = remote_payload
                    .and_then(|r| r.hosts.get(local_hid))
                    .is_some_and(|r| r.pairing_secret != *local_secret);
                if h.profile.pairing_secret != *local_secret
                    || (remote_secret_differs
                        && h.profile.pairing_secret_updated_at_ms <= remote_secret_ts)
                {
                    let fresh_ts = now_ms
                        .max(h.profile.pairing_secret_updated_at_ms.saturating_add(1))
                        .max(remote_secret_ts.saturating_add(1));
                    h.profile.pairing_secret = local_secret.clone();
                    h.profile.pairing_secret_updated_at_ms = fresh_ts;
                    h.is_local = true;
                    refreshed_local_stored = Some(h.to_stored_host());
                }
            }
            if let Some(ref daemon_relay) = local_daemon_relay
                && should_adopt_daemon_relay(
                    h.profile.relay_url.as_deref(),
                    daemon_relay,
                    true,
                    h.pending_relay_override,
                )
            {
                let existing_meta_ts = local_meta
                    .host_updated_at_ms
                    .get(local_hid)
                    .copied()
                    .unwrap_or(0);
                let fresh_ts = now_ms
                    .max(remote_host_ts.saturating_add(1))
                    .max(existing_meta_ts.saturating_add(1));
                h.profile.relay_url = Some(daemon_relay.clone());
                h.is_local = true;
                refreshed_local_stored = Some(h.to_stored_host());
                refreshed_local_ts = Some((local_hid.clone(), fresh_ts));
            }
        }
        if let Some(ref stored) = refreshed_local_stored {
            let _ = self.store.upsert_client_host(stored);
        }
        if let Some((ref hid, ts)) = refreshed_local_ts {
            local_meta.record_host_mutated(hid, ts);
        }

        // Snapshot local hosts, projects, and project order without holding locks across `.await`
        let fallback_host_ts = if remote_payload.is_none() { now_ms } else { 1 };
        let local_hosts: Vec<LocalHostSyncRecord> = self
            .hosts
            .read()
            .map(|guard| {
                guard
                    .values()
                    .map(|h| {
                        let ts = local_meta
                            .host_updated_at_ms
                            .get(&h.profile.host_id)
                            .copied()
                            .unwrap_or(fallback_host_ts);
                        LocalHostSyncRecord {
                            profile: h.to_stored_host(),
                            os_arch: h.os_arch.clone(),
                            updated_at_ms: ts,
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();

        let local_projects: Vec<StoredClientProject> = self
            .projects
            .read()
            .map(|guard| {
                guard
                    .values()
                    .map(|p| StoredClientProject {
                        project_id: p.project_id.clone(),
                        host_id: p.host_id.clone(),
                        name: p.name.clone(),
                        directories: p.directories.clone(),
                        updated_at_ms: p.updated_at_ms,
                    })
                    .collect()
            })
            .unwrap_or_default();

        let local_project_order = self.project_order();

        let mut outcome = merge_cloud_vault_with_network(
            remote_payload,
            &local_hosts,
            &local_projects,
            &local_project_order,
            &local_prefs,
            &local_meta,
            local_fleet_network.as_ref(),
            now_ms,
        );
        outcome.merged.require_manual_passphrase = cfg.require_manual_passphrase;
        outcome.merged.require_manual_passphrase_updated_at_ms =
            cfg.require_manual_passphrase_updated_at_ms;
        let remote_manual_differs = remote_payload.is_some_and(|r| {
            r.require_manual_passphrase != cfg.require_manual_passphrase
                || r.require_manual_passphrase_updated_at_ms
                    != cfg.require_manual_passphrase_updated_at_ms
        });
        if remote_manual_differs && !outcome.needs_push {
            outcome.merged.revision = outcome.merged.revision.saturating_add(1);
            outcome.needs_push = true;
        }

        // Apply remote host changes locally
        let mut hosts_to_connect: Vec<String> = Vec::new();
        let mut synced_hosts_changed: Vec<String> = Vec::new();
        let mut push_synced_host = |hid: &str| {
            if !hid.is_empty() && !synced_hosts_changed.iter().any(|h| h == hid) {
                synced_hosts_changed.push(hid.to_string());
            }
        };
        if let Some(ref stored) = refreshed_local_stored {
            push_synced_host(&stored.host_id);
        }
        for synced in &outcome.hosts_to_upsert {
            push_synced_host(&synced.host_id);
            let mut stored = stored_host_from_synced(synced);
            let is_this_machine = local_daemon_id.as_ref().is_some_and(|(lid, lpub)| {
                *lid == stored.host_id && *lpub == stored.daemon_pubkey_b64
            });
            let remote_port = stored
                .meta
                .remote_daemon_port
                .or_else(|| extract_ws_port(&stored.direct_endpoints))
                .unwrap_or(6868);
            if is_this_machine {
                let loopback = format!("ws://127.0.0.1:{remote_port}/ws");
                if !stored.direct_endpoints.contains(&loopback) {
                    stored.direct_endpoints.insert(0, loopback);
                }
                if let Some(ref local_secret) = local_daemon_secret
                    && stored.pairing_secret != *local_secret
                {
                    let fresh_ts =
                        now_ms.max(stored.meta.pairing_secret_updated_at_ms.saturating_add(1));
                    stored.pairing_secret = local_secret.clone();
                    stored.meta.pairing_secret_updated_at_ms = fresh_ts;
                    if let Some(merged_entry) = outcome.merged.hosts.get_mut(&stored.host_id) {
                        merged_entry.pairing_secret = local_secret.clone();
                        merged_entry.pairing_secret_updated_at_ms = fresh_ts;
                        outcome.needs_push = true;
                    }
                }
            } else {
                stored
                    .direct_endpoints
                    .retain(|ep| !is_loopback_endpoint(ep));
            }
            let _ = self.store.upsert_client_host(&stored);
            local_meta.record_host_mutated(&stored.host_id, synced.updated_at_ms);

            if let Ok(mut guard) = self.hosts.write() {
                let bridge_ids = stored.meta.bridge_host_ids.clone();
                let profile = SavedHostProfile {
                    host_id: stored.host_id.clone(),
                    hostname: stored.display_name.clone(),
                    custom_name: stored.meta.custom_name.clone(),
                    ssh_alias: stored.meta.ssh_alias.clone(),
                    route_mode: HostRouteMode::from_opt_str(stored.meta.route_mode.as_deref()),
                    remote_daemon_port: remote_port,
                    custom_direct_endpoint: stored.meta.custom_direct_endpoint.clone(),
                    daemon_pubkey_b64: stored.daemon_pubkey_b64.clone(),
                    direct_endpoints: stored.direct_endpoints.clone(),
                    relay_url: stored.relay_url.clone(),
                    pairing_secret: stored.pairing_secret.clone(),
                    pairing_secret_updated_at_ms: stored.meta.pairing_secret_updated_at_ms,
                    mesh_participate: stored.mesh_participate,
                    state: HostConnectionState::Disconnected,
                };
                if let Some(existing) = guard.get_mut(&stored.host_id) {
                    if !existing.profile.pairing_secret.is_empty()
                        && existing.profile.pairing_secret != profile.pairing_secret
                    {
                        Self::invalidate_cached_mesh_tokens_issued_by(&self.store, &stored.host_id);
                    }
                    let prev_state = existing.profile.state;
                    existing.profile = profile;
                    existing.profile.state = prev_state;
                    existing.is_local = is_this_machine;
                    existing.bridge_host_ids = bridge_ids;
                    if existing.session.is_none() {
                        hosts_to_connect.push(stored.host_id.clone());
                    }
                } else {
                    let mut mem = HostMemoryState::new(profile);
                    mem.is_local = is_this_machine;
                    mem.bridge_host_ids = bridge_ids;
                    if let Some(ref oa) = synced.os_arch {
                        mem.os_arch = Some(oa.clone());
                    }
                    guard.insert(stored.host_id.clone(), mem);
                    hosts_to_connect.push(stored.host_id.clone());
                }
            }
            if stored.mesh_participate {
                Self::clear_mesh_opt_out_tombstone(
                    &self.store,
                    &stored.host_id,
                    synced.updated_at_ms,
                );
            } else {
                Self::record_mesh_opt_out_tombstone(
                    &self.store,
                    &stored.host_id,
                    synced.updated_at_ms,
                );
                Self::invalidate_cached_mesh_tokens_for_host(&self.store, &stored.host_id);
            }
        }

        for removed_hid in &outcome.hosts_to_remove {
            let _ = self.store.delete_client_host(removed_hid);
            Self::invalidate_cached_mesh_tokens_for_host(&self.store, removed_hid);
            let del_ts = outcome
                .merged
                .hosts
                .get(removed_hid)
                .and_then(|h| h.deleted_at_ms)
                .unwrap_or(now_ms);
            local_meta.record_host_deleted(removed_hid, del_ts);
            if let Ok(mut guard) = self.hosts.write()
                && let Some(mut removed) = guard.remove(removed_hid)
            {
                if let Some(abort) = removed.connect_abort.take() {
                    abort.abort();
                }
                removed.replace_session(None);
                self.media_server.invalidate_host_media_lanes(removed_hid);
                fail_pending_host_requests(&mut removed, "Host removed via Cloud Sync");
            }
            if let Ok(mut routes) = self.last_route_was_relay.write() {
                routes.remove(removed_hid);
            }
            if let Ok(mut projs) = self.projects.write() {
                projs.retain(|_, p| p.host_id != *removed_hid);
            }
        }

        // Apply remote project changes locally and converge host daemons
        let mut cloud_projects_mutated = false;
        for proj in &outcome.projects_to_upsert {
            let stored = StoredClientProject {
                project_id: proj.project_id.clone(),
                host_id: proj.host_id.clone(),
                name: proj.name.clone(),
                directories: proj.directories.clone(),
                updated_at_ms: proj.updated_at_ms,
            };
            let _ = self.store.upsert_client_project(&stored);
            local_meta.record_project_mutated(&proj.project_id);
            if let Ok(mut guard) = self.projects.write() {
                guard.insert(
                    proj.project_id.clone(),
                    ClientProjectView {
                        project_id: proj.project_id.clone(),
                        host_id: proj.host_id.clone(),
                        name: proj.name.clone(),
                        directories: proj.directories.clone(),
                        updated_at_ms: proj.updated_at_ms,
                    },
                );
            }
            if !outcome.hosts_to_remove.contains(&proj.host_id) {
                let req_id = Uuid::new_v4();
                let wire_project = HostProjectEntry {
                    project_id: proj.project_id.clone(),
                    name: proj.name.clone(),
                    directories: proj.directories.clone(),
                    sort_order: 0,
                    hidden: false,
                    updated_at_ms: proj.updated_at_ms,
                };
                if let Ok(mut hosts) = self.hosts.write()
                    && let Some(h) = hosts.get_mut(&proj.host_id)
                {
                    h.pending_project_deletes.remove(&proj.project_id);
                    if h.session.is_some() {
                        h.pending_project_upserts.insert(
                            proj.project_id.clone(),
                            PendingProjectUpsertGuard {
                                req_id,
                                project: wire_project.clone(),
                                set_at: std::time::Instant::now(),
                            },
                        );
                    }
                }
                self.dispatch_wire_or_queue(
                    &proj.host_id,
                    WireMessage::UpsertHostProject {
                        request_id: req_id,
                        project: wire_project,
                    },
                );
            }
            cloud_projects_mutated = true;
        }
        for removed_pid in &outcome.projects_to_remove {
            let existing_host_id = self
                .projects
                .read()
                .ok()
                .and_then(|g| g.get(removed_pid).map(|p| p.host_id.clone()));
            let _ = self.store.delete_client_project(removed_pid);
            let del_ts = outcome
                .merged
                .projects
                .get(removed_pid)
                .and_then(|p| p.deleted_at_ms)
                .unwrap_or(now_ms);
            local_meta.record_project_deleted(removed_pid, del_ts);
            if let Ok(mut guard) = self.projects.write() {
                guard.remove(removed_pid);
            }
            if outcome.project_order_changed.is_none()
                && let Ok(mut order) = self.project_order.write()
            {
                let before = order.len();
                order.retain(|k| k != removed_pid);
                if order.len() != before
                    && let Ok(json) = serde_json::to_string(&*order)
                {
                    let _ = self.store.set_client_kv("project_order", &json, del_ts);
                }
            }
            let target_host_id = existing_host_id
                .or_else(|| {
                    outcome
                        .merged
                        .projects
                        .get(removed_pid)
                        .map(|p| p.host_id.clone())
                        .filter(|h| !h.is_empty())
                })
                .or_else(|| {
                    let (candidate_hid, _) = removed_pid.split_once("::")?;
                    let exists = self
                        .hosts
                        .read()
                        .ok()
                        .is_some_and(|g| g.contains_key(candidate_hid));
                    exists.then(|| candidate_hid.to_string())
                });
            if let Some(hid) = target_host_id
                && !outcome.hosts_to_remove.contains(&hid)
            {
                let req_id = Uuid::new_v4();
                if let Ok(mut hosts) = self.hosts.write()
                    && let Some(h) = hosts.get_mut(&hid)
                {
                    h.pending_project_upserts.remove(removed_pid);
                    if h.session.is_some() {
                        h.pending_project_deletes.insert(
                            removed_pid.clone(),
                            PendingProjectDeleteGuard {
                                req_id,
                                deleted_at_ms: del_ts,
                                set_at: std::time::Instant::now(),
                            },
                        );
                    }
                }
                self.dispatch_wire_or_queue(
                    &hid,
                    WireMessage::DeleteHostProject {
                        request_id: req_id,
                        project_id: removed_pid.clone(),
                    },
                );
            }
            cloud_projects_mutated = true;
        }

        // Apply merged project order if remote won
        if let Some((ref new_order, order_ts)) = outcome.project_order_changed {
            if let Ok(json) = serde_json::to_string(new_order) {
                let _ = self.store.set_client_kv("project_order", &json, order_ts);
            }
            if let Ok(mut guard) = self.project_order.write() {
                *guard = new_order.clone();
            }
            local_meta.record_project_order_mutated(order_ts);
            cloud_projects_mutated = true;
        }
        if cloud_projects_mutated {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
        }

        // Apply merged preferences if remote won
        let mut cloud_ui_mask = orbit_protocol::UiPrefsChangeMask::default();
        let mut cloud_ui_snapshot: Option<orbit_protocol::ClientUiPrefsState> = None;
        let mut cloud_default_mode: Option<(SessionMode, i64)> = None;
        if !outcome.preferences_to_apply.is_empty() {
            for (k, entry) in &outcome.preferences_to_apply {
                if k.starts_with(THREAD_SYNC_PREFIX) {
                    let pref: ClientThreadPref = serde_json::from_value(entry.value.clone())
                        .map_err(|e| CloudSyncError::InvalidVault(e.to_string()))?;
                    if thread_sync_key(&pref) != *k || pref.updated_at_ms != entry.updated_at_ms {
                        return Err(CloudSyncError::InvalidVault(
                            "invalid thread preference identity or timestamp".into(),
                        ));
                    }
                    if outcome
                        .merged
                        .hosts
                        .get(&pref.host_id)
                        .is_some_and(|h| h.deleted_at_ms.is_none())
                    {
                        let mut guard = self.thread_prefs.write().map_err(|_| {
                            CloudSyncError::Storage("thread preference lock poisoned".into())
                        })?;
                        let id = (pref.host_id.clone(), pref.agent_id.clone());
                        if guard
                            .get(&id)
                            .is_none_or(|current| current.updated_at_ms < pref.updated_at_ms)
                        {
                            self.store
                                .upsert_client_thread_pref(&pref)
                                .map_err(|e| CloudSyncError::Storage(e.to_string()))?;
                            self.pin_order_seq
                                .fetch_max(pref.pinned_order.max(0) as u64, Ordering::Relaxed);
                            push_synced_host(&pref.host_id);
                            guard.insert(id, pref);
                        }
                    }
                    continue;
                }
                if let Ok(mut ui_guard) = self.ui_prefs.write() {
                    let m = ui_guard.merge_cloud_pref_entry(k, &entry.value, entry.updated_at_ms);
                    if m.any_changed {
                        cloud_ui_mask.any_changed = true;
                        cloud_ui_mask.sidebar_changed |= m.sidebar_changed;
                        cloud_ui_mask.default_mode_changed |= m.default_mode_changed;
                        cloud_ui_snapshot = Some(ui_guard.clone());
                        if m.default_mode_changed {
                            cloud_default_mode =
                                ui_guard.default_session_mode.as_ref().and_then(|v| {
                                    parse_session_mode_str(&v.value).map(|md| (md, v.updated_at_ms))
                                });
                        }
                    }
                }
                if k.starts_with(orbit_protocol::CLOUD_UI_PREF_V2_PREFIX) {
                    continue;
                }
                local_prefs.insert(k.clone(), entry.clone());
                if k == "primary_router_selection"
                    && let Ok(raw_json) = serde_json::to_string(&entry.value)
                {
                    let _ = self.store.set_client_kv(
                        "primary_router_selection",
                        &raw_json,
                        entry.updated_at_ms,
                    );
                }
            }
            local_prefs.retain(|k, _| {
                !k.starts_with(THREAD_SYNC_PREFIX)
                    && !k.starts_with(orbit_protocol::CLOUD_UI_PREF_V2_PREFIX)
            });
            save_sync_prefs_to_store(&self.store, &local_prefs)?;
        }
        if let Some(ref ui_state) = cloud_ui_snapshot
            && let Ok(raw) = serde_json::to_string(ui_state)
        {
            let _ = self.store.set_client_kv(
                orbit_protocol::KV_CLIENT_UI_PREFS_V2,
                &raw,
                ui_state.max_updated_at_ms().max(now_ms),
            );
            if let Some((mode, ts)) = cloud_default_mode {
                self.set_account_default_mode(mode, ts);
            }
            self.broadcast_ui_prefs_to_online_hosts(ui_state, None);
            self.emit(|revision| CoreNotification::UiPreferencesChanged { revision });
            if cloud_ui_mask.sidebar_changed {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
            }
        }

        if let Some(ref net) = outcome.fleet_network_changed {
            let _ = save_fleet_network_to_store(&self.store, net);
            if let Some(ref fid) = net.fleet_id {
                let clean = fid.trim();
                if !clean.is_empty() {
                    let _ = self.store.set_client_kv(KV_LOCAL_FLEET_ID, clean, now_ms);
                }
            }
            if let Some(ref primary_relay) = net.primary_relay_url {
                self.propagate_fleet_relay_to_online_hosts(primary_relay);
            }
        }

        // Record authoritative merged host timestamps so local-only pre-sync hosts stay monotonic
        for (hid, entry) in &outcome.merged.hosts {
            if entry.deleted_at_ms.is_none() {
                local_meta
                    .host_updated_at_ms
                    .entry(hid.clone())
                    .or_insert(entry.updated_at_ms);
            }
        }
        let _ = save_sync_meta_to_store(&self.store, &local_meta);

        let vault_fp = vault_fingerprint(&outcome.merged);
        if let Ok(mut fp_guard) = self.last_vault_fingerprint.write() {
            *fp_guard = Some(vault_fp.clone());
        }

        // Snapshot dirty revision AFTER remote-apply SQLite writes and BEFORE network push so
        // remote pulls never leave `cloud_sync_dirty` stuck true while concurrent local edits
        // made during `push_vault_payload` advance past `synced_dirty_rev` and stay dirty.
        let synced_dirty_rev = self.store.cloud_dirty_revision().ok().flatten();

        // Push encrypted vault to Orbit Cloud Sync if local state contributed new changes
        if outcome.needs_push {
            let (saved_rev, etag) =
                push_vault_payload_with_etag(client, base_url, token, key, &outcome.merged).await?;
            outcome.merged.revision = saved_rev.max(outcome.merged.revision);
            cfg.remote_vault_exists = true;
            if let Some(next_etag) = etag {
                cfg.last_etag = Some(next_etag);
            }

            // Broadcast immediate Vault change notification over any shared online Daemons so
            // sibling devices signed into the same account pull immediately without waiting for poll.
            let online_sessions: Vec<HostSessionHandle> = self
                .hosts
                .read()
                .map(|g| g.values().filter_map(|h| h.session.clone()).collect())
                .unwrap_or_default();
            let rev = outcome.merged.revision;
            for session in online_sessions {
                let fp_clone = vault_fp.clone();
                self.runtime.spawn(async move {
                    let _ = session
                        .send_wire(WireMessage::NotifyFleetVaultChanged {
                            request_id: Uuid::new_v4(),
                            vault_fingerprint: fp_clone,
                            revision: rev,
                        })
                        .await;
                });
            }
        }

        let active_hosts = outcome
            .merged
            .hosts
            .values()
            .filter(|h| h.deleted_at_ms.is_none())
            .count() as u32;
        let active_projects = outcome
            .merged
            .projects
            .values()
            .filter(|p| p.deleted_at_ms.is_none())
            .count() as u32;

        cfg.last_synced_at_ms = Some(now_ms);
        cfg.last_vault_revision = outcome.merged.revision;
        cfg.synced_host_count = active_hosts;
        cfg.synced_project_count = active_projects;
        cfg.last_error = None;
        save_sync_config_to_store(&self.store, cfg)?;
        self.refresh_cloud_sync_poll_eligible(cfg);
        if let Some(revision) = synced_dirty_rev {
            let _ = self.store.clear_cloud_dirty_revision(revision);
        }

        if let Ok(mut guard) = self.hosts.write() {
            for (hid, h) in guard.iter_mut() {
                if h.session.is_none() && !h.connecting_in_flight {
                    h.reconnect_attempt = 0;
                    h.reconnect_scheduled = false;
                    if !hosts_to_connect.iter().any(|existing| existing == hid) {
                        hosts_to_connect.push(hid.clone());
                    }
                }
            }
        }
        self.cloud_initial_pull_done.store(true, Ordering::SeqCst);
        let next_mesh_id = self.active_mesh_id();
        if next_mesh_id != prev_mesh_id {
            let (all_host_ids, online_sessions): (Vec<String>, Vec<HostSessionHandle>) = self
                .hosts
                .read()
                .map(|g| {
                    let ids = g.keys().cloned().collect();
                    let sessions = g.values().filter_map(|h| h.session.clone()).collect();
                    (ids, sessions)
                })
                .unwrap_or_default();
            Self::record_pending_mesh_migration_for_hosts(
                &self.store,
                &all_host_ids,
                &prev_mesh_id,
                &next_mesh_id,
            );
            for sess in online_sessions {
                let _ = sess
                    .send_wire(WireMessage::Hello {
                        client_id: Uuid::new_v4().to_string(),
                        client_name: "orbit-client".into(),
                        protocol_version: orbit_protocol::PROTOCOL_VERSION,
                        supports_zstd: true,
                        mesh_id: Some(next_mesh_id.clone()),
                        mesh_hosts: None,
                    })
                    .await;
                let _ = sess
                    .send_wire(WireMessage::ListConnectedHosts {
                        request_id: Uuid::new_v4(),
                        mesh_id: Some(next_mesh_id.clone()),
                    })
                    .await;
            }
        }
        for hid in hosts_to_connect {
            self.connect_host_async(hid);
        }
        self.schedule_fleet_mesh_reconcile();
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        for hid in synced_hosts_changed {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: hid.clone(),
            });
        }

        Ok(CloudSyncResultView {
            hosts_added: outcome.hosts_added_count,
            hosts_updated: outcome.hosts_updated_count,
            hosts_removed: outcome.hosts_removed_count,
            projects_added: outcome.projects_added_count,
            projects_updated: outcome.projects_updated_count,
            projects_removed: outcome.projects_removed_count,
            preferences_updated: outcome.preferences_updated_count,
            pushed_remote: outcome.needs_push,
            vault_revision: outcome.merged.revision,
            synced_at_ms: now_ms,
        })
    }

    pub(super) fn spawn_cloud_sync_etag_poller(self: &Arc<Self>) {
        let weak_core = Arc::downgrade(self);
        self.runtime.spawn(async move {
            let mut interval =
                tokio::time::interval(Duration::from_secs(CLOUD_SYNC_ETAG_POLL_INTERVAL_SECS));
            interval.tick().await;
            loop {
                interval.tick().await;
                let Some(core) = weak_core.upgrade() else {
                    break;
                };
                if core.app_in_background.load(Ordering::Relaxed)
                    || !core.network_online.load(Ordering::Relaxed)
                    || !core.cloud_sync_poll_eligible.load(Ordering::Relaxed)
                {
                    continue;
                }
                if unix_ms_now() < core.cloud_sync_backoff_until_ms.load(Ordering::SeqCst) {
                    continue;
                }
                let cfg = load_sync_config_from_store(&core.store);
                core.refresh_cloud_sync_poll_eligible(&cfg);
                if !cfg.auto_sync_enabled
                    || !cfg.is_signed_in()
                    || cfg.derived_key().is_none()
                    || core.cloud_sync_in_flight.load(Ordering::SeqCst)
                {
                    continue;
                }
                let Some(token) = cfg
                    .session_token
                    .clone()
                    .filter(|s| !s.trim().is_empty())
                else {
                    continue;
                };
                let Some(key) = cfg.derived_key() else {
                    continue;
                };
                let client = core.cloud_client();
                let Ok(base_url) = client.resolve_base_url(None, cfg.server_url.as_deref()) else {
                    continue;
                };
                match client
                    .fetch_vault_conditional(&base_url, &token, cfg.last_etag.as_deref())
                    .await
                {
                    Ok(VaultConditionalFetch::NotModified) => {
                        if core.store.cloud_dirty_revision().ok().flatten().is_some() {
                            core.schedule_cloud_auto_sync(true);
                        }
                        continue;
                    }
                    Ok(VaultConditionalFetch::Updated { vault, etag }) => {
                        let _guard = core.cloud_sync_mutex.lock().await;
                        core.cloud_sync_in_flight.store(true, Ordering::SeqCst);
                        let mut fresh_cfg = load_sync_config_from_store(&core.store);
                        if let Some(next_etag) = etag {
                            fresh_cfg.last_etag = Some(next_etag);
                        }
                        fresh_cfg.remote_vault_exists = true;
                        let sync_res = match decrypt_remote_with_cached_key(&key, &vault) {
                            Ok(payload) => {
                                reconcile_manual_passphrase_from_remote(
                                    &mut fresh_cfg,
                                    Some(&payload),
                                );
                                core.merge_apply_and_push_locked(
                                    &client,
                                    &base_url,
                                    &token,
                                    &key,
                                    &mut fresh_cfg,
                                    Some(&payload),
                                )
                                .await
                            }
                            Err(e) => Err(e),
                        };
                        core.cloud_sync_in_flight.store(false, Ordering::SeqCst);
                        match sync_res {
                            Ok(_) => core.record_cloud_sync_success(),
                            Err(err) => {
                                core.record_cloud_sync_failure_and_persist(&err);
                                tracing::debug!(error = %err, "ETag conditional vault refresh failed");
                                core.emit(|revision| CoreNotification::FleetChanged { revision });
                            }
                        }
                    }
                    Ok(VaultConditionalFetch::NotFound) => continue,
                    Err(err) => {
                        if matches!(
                            err,
                            CloudSyncError::RateLimited { .. }
                                | CloudSyncError::ServerApi { status: 401, .. }
                        ) {
                            core.record_cloud_sync_failure_and_persist(&err);
                            core.emit(|revision| CoreNotification::FleetChanged { revision });
                        } else {
                            let _ = core.record_cloud_sync_failure(&err);
                        }
                        continue;
                    }
                }
            }
        });
    }
}
