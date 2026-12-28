//! Permission request evaluation pipeline, rules, Guardian auto-resolve, and plan approvals.

#[allow(unused_imports)]
use super::*;

pub(super) fn default_permission_journal_state() -> String {
    "delivered".to_string()
}

/// Durable record of a permission decision either about to be written to the supervised child
/// (`state == "pending_delivery"`, pre-send intent journal, R22-04) or already written to the
/// supervised child's stdin (`state == "delivered"`, `WriteStdinAck { ok: true }`) whose local
/// atomic SQLite commit has not yet completed (R21-04 / R22-04).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct DeliveredPermissionRecord {
    pub(super) agent_id: String,
    pub(super) request_id: String,
    pub(super) decision: String,
    pub(super) shim_generation_id: String,
    pub(super) source_shim_seq: u64,
    pub(super) provider_rpc_id_json: String,
    #[serde(default = "default_permission_journal_state")]
    pub(super) state: String,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct DeliveredPlanApprovalRecord {
    pub(super) agent_id: String,
    pub(super) request_id: String,
    pub(super) provider: ProviderKind,
    pub(super) pending: PendingPermissionSummary,
    pub(super) action: orbit_protocol::PlanApprovalAction,
    pub(super) effective_target_mode: SessionMode,
    pub(super) effective_edited: Option<String>,
    pub(super) feedback: Option<String>,
    pub(super) driver_is_live: bool,
    /// Durable lifecycle state: `"pending_delivery"` | `"delivered"` | `"sqlite_committed"`.
    pub(super) state: String,
    /// Deterministic idempotency message ID for any required post-approval follow-up prompt.
    pub(super) followup_message_id: String,
}

impl DeliveredPermissionRecord {
    pub(super) fn is_delivered(&self) -> bool {
        self.state != "pending_delivery"
    }
}

/// RAII guard tracking an in-flight `DriverEvent::PermissionRequest` while `PreToolUse` hooks
/// and/or Guardian classification are evaluating. Guarantees cleanup on every early return or drop.
pub(super) struct EvaluatingPermissionGuard {
    pub(super) set: Arc<std::sync::Mutex<std::collections::HashSet<(String, String)>>>,
    pub(super) key: Option<(String, String)>,
}

impl EvaluatingPermissionGuard {
    pub(super) fn disarm(&mut self) {
        if let Some(key) = self.key.take() {
            self.set
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .remove(&key);
        }
    }
}

impl Drop for EvaluatingPermissionGuard {
    fn drop(&mut self) {
        self.disarm();
    }
}

fn json_journal_entry_path(dir: &Path, agent_id: &str, request_id: &str) -> PathBuf {
    let sanitize = |s: &str| -> String {
        s.chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                    c
                } else {
                    '_'
                }
            })
            .collect()
    };
    dir.join(format!(
        "{}__{}.json",
        sanitize(agent_id),
        sanitize(request_id)
    ))
}

fn write_atomic_json_journal<T: serde::Serialize>(
    dir: &Path,
    path: &Path,
    label: &str,
    rec: &T,
) -> anyhow::Result<()> {
    use std::io::Write;
    std::fs::create_dir_all(dir)
        .map_err(|e| anyhow::anyhow!("failed to create {label} dir `{}`: {e}", dir.display()))?;
    let tmp = path.with_extension(format!(
        "json.tmp.{}.{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    let bytes =
        serde_json::to_vec(rec).map_err(|e| anyhow::anyhow!("failed to serialize {label}: {e}"))?;
    {
        let mut file = std::fs::File::create(&tmp).map_err(|e| {
            anyhow::anyhow!("failed to create temp {label} `{}`: {e}", tmp.display())
        })?;
        if let Err(e) = file.write_all(&bytes).and_then(|_| file.sync_all()) {
            let _ = std::fs::remove_file(&tmp);
            return Err(anyhow::anyhow!(
                "failed to write/sync temp {label} `{}`: {e}",
                tmp.display()
            ));
        }
    }
    if let Err(e) = std::fs::rename(&tmp, path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(anyhow::anyhow!(
            "failed to atomically rename {label} `{}` -> `{}`: {e}",
            tmp.display(),
            path.display()
        ));
    }
    Ok(())
}

fn load_json_journal<T: serde::de::DeserializeOwned>(path: &Path) -> Option<T> {
    let bytes = std::fs::read(path).ok()?;
    serde_json::from_slice::<T>(&bytes).ok()
}

fn list_json_journal<T: serde::de::DeserializeOwned>(
    dir: &Path,
    agent_id: Option<&str>,
    rec_agent_id: impl Fn(&T) -> &str,
) -> Vec<T> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if let Ok(bytes) = std::fs::read(&path)
            && let Ok(rec) = serde_json::from_slice::<T>(&bytes)
            && agent_id.is_none_or(|aid| rec_agent_id(&rec) == aid)
        {
            out.push(rec);
        }
    }
    out
}

async fn await_permission_delivery_receipt(
    rx: tokio::sync::oneshot::Receiver<Result<(), String>>,
) -> Result<(), String> {
    match tokio::time::timeout(Duration::from_secs(6), rx).await {
        Ok(Ok(Ok(()))) => Ok(()),
        Ok(Ok(Err(msg))) => Err(msg),
        Ok(Err(_)) => Err("attached driver dropped permission delivery receipt".into()),
        Err(_) => Err("timed out awaiting permission delivery confirmation".into()),
    }
}

impl AgentOrchestrator {
    pub(super) fn permission_delivery_journal_dir(&self) -> PathBuf {
        self.home_dir.join("permission-delivery-journal")
    }

    pub(super) fn plan_approval_journal_dir(&self) -> PathBuf {
        self.home_dir.join("plan-approval-journal")
    }

    pub(super) fn plan_approval_journal_path(&self, agent_id: &str, request_id: &str) -> PathBuf {
        json_journal_entry_path(&self.plan_approval_journal_dir(), agent_id, request_id)
    }

    pub(super) fn write_plan_approval_journal(
        &self,
        rec: &DeliveredPlanApprovalRecord,
    ) -> anyhow::Result<()> {
        let dir = self.plan_approval_journal_dir();
        let path = self.plan_approval_journal_path(&rec.agent_id, &rec.request_id);
        write_atomic_json_journal(&dir, &path, "plan approval journal", rec)
    }

    pub(super) fn load_plan_approval_journal_entry(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Option<DeliveredPlanApprovalRecord> {
        load_json_journal(&self.plan_approval_journal_path(agent_id, request_id))
    }

    pub(super) fn remove_plan_approval_journal(&self, agent_id: &str, request_id: &str) {
        let _ = std::fs::remove_file(self.plan_approval_journal_path(agent_id, request_id));
    }

    pub(super) fn list_disk_plan_approval_journal(
        &self,
        agent_id: Option<&str>,
    ) -> Vec<DeliveredPlanApprovalRecord> {
        list_json_journal(
            &self.plan_approval_journal_dir(),
            agent_id,
            |r: &DeliveredPlanApprovalRecord| &r.agent_id,
        )
    }

    pub(super) fn permission_delivery_journal_path(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> PathBuf {
        json_journal_entry_path(
            &self.permission_delivery_journal_dir(),
            agent_id,
            request_id,
        )
    }

    pub(super) fn write_permission_delivery_journal(
        &self,
        rec: &DeliveredPermissionRecord,
    ) -> anyhow::Result<()> {
        let dir = self.permission_delivery_journal_dir();
        let path = self.permission_delivery_journal_path(&rec.agent_id, &rec.request_id);
        write_atomic_json_journal(&dir, &path, "permission delivery journal", rec)
    }

    pub(super) fn is_confirmed_unsent_permission_error(err_msg: &str) -> bool {
        err_msg.contains("predates pipe write-ack")
            || err_msg.contains("shim failed to write to child stdin")
            || err_msg.contains("Broken pipe")
            || err_msg.contains("child stdin pipe closed")
            || err_msg.contains("not found in attached")
            || err_msg.contains("driver channel closed")
            || err_msg.contains("closed before delivery")
    }

    pub(super) fn canonicalize_permission_decision_meta(meta: Option<&str>) -> &'static str {
        match meta.map(|m| m.trim().to_ascii_lowercase()).as_deref() {
            Some("allow_always") => "allow_always",
            Some("allow" | "allow_once" | "accept") => "allow",
            _ => "deny",
        }
    }

    /// Reconciles pending permission requests and pre-send `"pending_delivery"` intent journals
    /// against a surviving candidate shim's authoritative `WriteIdempotencyLedger` (`QueryWriteStatus`,
    /// R22-03 / R22-04). Any permission whose write already completed on child stdin is committed
    /// locally in SQLite without EVER sending a second response to the peer. Returns the set of
    /// `request_id`s settled during this call.
    pub(super) async fn reconcile_pending_permissions_against_shim(
        &self,
        agent_id: &str,
        shim_socket: &Path,
    ) -> std::collections::HashSet<String> {
        let mut settled = std::collections::HashSet::new();
        let disk_entries = self.list_disk_permission_delivery_journal(Some(agent_id));
        let mut intent_by_req: HashMap<String, DeliveredPermissionRecord> = HashMap::new();
        for rec in disk_entries {
            if !rec.is_delivered() {
                intent_by_req.insert(rec.request_id.clone(), rec);
            }
        }
        let aid = agent_id.to_string();
        let sql_pending = self
            .try_store(move |s| s.list_pending_permission_requests(Some(&aid)))
            .await
            .unwrap_or_default();

        struct CandidateMeta {
            request_id: String,
            shim_generation_id: String,
            source_shim_seq: u64,
            provider_rpc_id_json: String,
            intent_decision: Option<String>,
        }
        let mut candidates: HashMap<String, CandidateMeta> = HashMap::new();
        for row in sql_pending {
            let intent_dec = intent_by_req
                .get(&row.request_id)
                .map(|r| r.decision.clone());
            candidates.insert(
                row.request_id.clone(),
                CandidateMeta {
                    request_id: row.request_id,
                    shim_generation_id: row.shim_generation_id,
                    source_shim_seq: row.source_shim_seq,
                    provider_rpc_id_json: row.provider_rpc_id_json,
                    intent_decision: intent_dec,
                },
            );
        }
        for (req_id, rec) in &intent_by_req {
            candidates.entry(req_id.clone()).or_insert(CandidateMeta {
                request_id: req_id.clone(),
                shim_generation_id: rec.shim_generation_id.clone(),
                source_shim_seq: rec.source_shim_seq,
                provider_rpc_id_json: rec.provider_rpc_id_json.clone(),
                intent_decision: Some(rec.decision.clone()),
            });
        }
        if candidates.is_empty() {
            return settled;
        }

        let keys: Vec<String> = candidates
            .keys()
            .map(|req_id| orbit_providers::driver::permission_write_idempotency_key(req_id))
            .collect();
        let Ok(query_res) = orbit_shim::ShimClient::query_write_status(shim_socket, &keys).await
        else {
            return settled;
        };
        if !query_res.supported {
            return settled;
        }

        for entry in query_res.entries {
            let Some(req_id) = entry.idempotency_key.strip_prefix("perm:") else {
                continue;
            };
            let Some(cand) = candidates.get(req_id) else {
                continue;
            };
            match entry.status {
                orbit_shim::ShimWriteStatus::Delivered { meta, .. } => {
                    let decision = cand.intent_decision.clone().unwrap_or_else(|| {
                        Self::canonicalize_permission_decision_meta(meta.as_deref()).to_string()
                    });
                    let delivered_rec = DeliveredPermissionRecord {
                        agent_id: agent_id.to_string(),
                        request_id: cand.request_id.clone(),
                        decision,
                        shim_generation_id: cand.shim_generation_id.clone(),
                        source_shim_seq: cand.source_shim_seq,
                        provider_rpc_id_json: cand.provider_rpc_id_json.clone(),
                        state: "delivered".to_string(),
                    };
                    let key = (agent_id.to_string(), cand.request_id.clone());
                    self.delivered_permission_decisions
                        .write()
                        .await
                        .insert(key, delivered_rec.clone());
                    let _ = self.write_permission_delivery_journal(&delivered_rec);
                    if self
                        .commit_delivered_permission_record(&delivered_rec)
                        .await
                        .is_ok()
                    {
                        settled.insert(cand.request_id.clone());
                    }
                }
                orbit_shim::ShimWriteStatus::Failed { .. }
                | orbit_shim::ShimWriteStatus::Unknown
                | orbit_shim::ShimWriteStatus::NotDelivered => {
                    if intent_by_req.contains_key(req_id) {
                        self.remove_permission_delivery_journal(agent_id, req_id);
                    }
                }
                orbit_shim::ShimWriteStatus::InFlight { .. } => {
                    // Keep the pre-send intent journal intact while child stdin write is still in flight.
                }
            }
        }
        settled
    }

    pub(super) fn remove_permission_delivery_journal(&self, agent_id: &str, request_id: &str) {
        let path = self.permission_delivery_journal_path(agent_id, request_id);
        let _ = std::fs::remove_file(path);
    }

    pub(super) fn load_permission_delivery_journal_entry(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Option<DeliveredPermissionRecord> {
        load_json_journal(&self.permission_delivery_journal_path(agent_id, request_id))
    }

    pub(super) fn list_disk_permission_delivery_journal(
        &self,
        agent_id: Option<&str>,
    ) -> Vec<DeliveredPermissionRecord> {
        list_json_journal(
            &self.permission_delivery_journal_dir(),
            agent_id,
            |r: &DeliveredPermissionRecord| &r.agent_id,
        )
    }

    /// Commits a peer-delivered permission resolution in ONE atomic SQLite transaction
    /// (`resolved_permission_requests` + `DELETE pending_permission_requests` + `PermissionResolved`
    /// timeline event + optional `AttentionState::Permission -> None` reset), cleaning up the
    /// delivery journal ONLY after the transaction commits and propagating any SQLite error
    /// (R21-03 / R21-04).
    pub(super) async fn commit_delivered_permission_record(
        &self,
        rec: &DeliveredPermissionRecord,
    ) -> anyhow::Result<()> {
        let key = (rec.agent_id.clone(), rec.request_id.clone());
        let clear_attn = !self.has_pending_human_gates(&rec.agent_id).await;
        let aid = rec.agent_id.clone();
        let req_id = rec.request_id.clone();
        let decision = rec.decision.clone();
        let sgen = rec.shim_generation_id.clone();
        let sseq = rec.source_shim_seq;
        let rpc_json = rec.provider_rpc_id_json.clone();
        let (ev, mutated, updated_opt) = self
            .try_store(move |s| {
                s.commit_permission_resolution_atomic(
                    &aid, &req_id, &decision, &sgen, sseq, &rpc_json, clear_attn,
                )
            })
            .await
            .map_err(|err| {
                anyhow::anyhow!(
                    "permission decision `{}` was delivered to agent `{}`, but local SQLite commit failed: {err} (retryable without re-sending to peer)",
                    rec.request_id,
                    rec.agent_id
                )
            })?;
        self.delivered_permission_decisions
            .write()
            .await
            .remove(&key);
        self.remove_permission_delivery_journal(&rec.agent_id, &rec.request_id);
        self.pending_permissions.write().await.remove(&key);
        self.pending_permission_routes.write().await.remove(&key);
        if mutated {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        let snapshot = self.list_pending_permissions(None).await;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::PendingPermissionsChanged(snapshot));
        Ok(())
    }

    /// Replays any persisted peer-delivered permission decisions whose local SQLite commit had
    /// previously failed (R21-04). Commits ONLY confirmed `"delivered"` entries locally in SQLite
    /// (never `"pending_delivery"` pre-send intents, which must be verified against the shim
    /// ledger first) and NEVER re-sends to the peer.
    pub(super) async fn flush_permission_delivery_journal(&self, agent_id: Option<&str>) {
        let mut records: HashMap<(String, String), DeliveredPermissionRecord> = HashMap::new();
        for rec in self.list_disk_permission_delivery_journal(agent_id) {
            if rec.is_delivered() {
                records.insert((rec.agent_id.clone(), rec.request_id.clone()), rec);
            }
        }
        {
            let mem = self.delivered_permission_decisions.read().await;
            for (k, v) in mem.iter() {
                if agent_id.is_none_or(|aid| k.0 == aid) && v.is_delivered() {
                    records.entry(k.clone()).or_insert_with(|| v.clone());
                }
            }
        }
        if records.is_empty() {
            return;
        }
        {
            let mut mem = self.delivered_permission_decisions.write().await;
            for (k, v) in &records {
                mem.entry(k.clone()).or_insert_with(|| v.clone());
            }
        }
        for (_, rec) in records {
            if let Err(err) = self.commit_delivered_permission_record(&rec).await {
                tracing::warn!(
                    agent_id = %rec.agent_id,
                    request_id = %rec.request_id,
                    %err,
                    "Deferred local SQLite commit for peer-delivered permission decision still failing; preserving journal"
                );
            }
        }
    }

    /// Hydrates durable pending permission summaries & provider wire routing metadata from SQLite
    /// `pending_permission_requests` into in-memory orchestrator maps without overwriting any
    /// already-loaded entries (R20-03 / R21-04). Flushes any peer-delivered journal entries first
    /// so already-delivered decisions NEVER resurrect on startup.
    pub(super) async fn hydrate_pending_permissions_from_store(&self, agent_id: Option<&str>) {
        self.flush_permission_delivery_journal(agent_id).await;
        let disk_plan_entries = self.list_disk_plan_approval_journal(agent_id);
        let mut suppressed_plan_keys = std::collections::HashSet::new();
        if !disk_plan_entries.is_empty() {
            let mut delivered_plans = self.delivered_plan_approvals.write().await;
            for rec in disk_plan_entries {
                let key = (rec.agent_id.clone(), rec.request_id.clone());
                suppressed_plan_keys.insert(key.clone());
                if rec.state == "delivered" || rec.state == "sqlite_committed" {
                    delivered_plans.entry(key).or_insert(rec);
                }
            }
        }
        let aid_opt = agent_id.map(ToOwned::to_owned);
        let Ok(rows) = self
            .try_store(move |s| s.list_pending_permission_requests(aid_opt.as_deref()))
            .await
        else {
            return;
        };
        if rows.is_empty() {
            return;
        }
        let delivered = self.delivered_permission_decisions.read().await;
        let mut perms = self.pending_permissions.write().await;
        let mut routes = self.pending_permission_routes.write().await;
        for row in rows {
            let key = (row.agent_id.clone(), row.request_id.clone());
            if delivered
                .get(&key)
                .is_some_and(DeliveredPermissionRecord::is_delivered)
                || suppressed_plan_keys.contains(&key)
            {
                continue;
            }
            routes
                .entry(key.clone())
                .or_insert((row.provider_rpc_id_json, row.provider_routing_json));
            if !perms.contains_key(&key)
                && let Ok(summary) =
                    serde_json::from_str::<PendingPermissionSummary>(&row.summary_json)
            {
                perms.insert(key, summary);
            }
        }
    }

    /// Best-effort lazy reattach to an attachable surviving shim when a permission decision
    /// arrives after a transient `AliveButBusy` startup window (R20-03). Never kills or replaces
    /// the surviving shim.
    pub(super) async fn try_lazy_reattach_for_permission(
        self: &Arc<Self>,
        agent_id: &str,
    ) -> Option<(mpsc::Sender<DriverCommand>, bool)> {
        let primary = self.shim_socket_path("a", agent_id).ok();
        let legacy = self.legacy_shim_socket_path("agent", agent_id);
        let attachable = if let Some(ref p) = primary
            && p.exists()
            && probe_existing_shim(p).await
        {
            true
        } else {
            legacy.exists() && probe_existing_shim(&legacy).await
        };
        if !attachable {
            return None;
        }
        let aid = agent_id.to_string();
        let (ag, resume_ref) = self
            .try_store(move |s| -> anyhow::Result<_> {
                Ok((
                    s.get_agent(&aid)?,
                    s.get_persistence_ref(&aid).ok().flatten(),
                ))
            })
            .await
            .ok()?;
        let ag = ag?;
        let (executable, _) = self
            .resolve_launch_executable(ag.provider, ag.acp_agent_id.as_deref())
            .await
            .ok()?;
        let launch_gen = self.bump_generation(&ag.agent_id).await;
        self.keep_awake
            .notify_agent_status(&ag.agent_id, &ag.status);
        if self
            .spawn_and_wire_driver(
                &ag, executable, resume_ref, None, false, None, true, launch_gen,
            )
            .await
            .is_ok()
        {
            self.live_agent_tx_with_real_flag(agent_id).await
        } else {
            None
        }
    }

    pub(super) fn clear_permission_attention_in_store(
        store: &OrbitStore,
        agent_id: &str,
    ) -> Option<AgentSummary> {
        let ag = store.get_agent(agent_id).ok().flatten()?;
        if ag.attention != AttentionState::Permission {
            return None;
        }
        store
            .set_agent_attention(agent_id, AttentionState::None)
            .ok()?;
        store.get_agent(agent_id).ok().flatten()
    }

    pub(super) async fn cancel_pending_permissions_and_questions(&self, agent_id: &str) {
        let mut cancelled_perms: Vec<String> = {
            let mut guard = self.pending_permissions.write().await;
            let req_ids: Vec<String> = guard
                .keys()
                .filter(|(aid, _)| aid == agent_id)
                .map(|(_, rid)| rid.clone())
                .collect();
            guard.retain(|(aid, _), _| aid != agent_id);
            req_ids
        };
        let mut cancelled_questions = self
            .pending_questions
            .write()
            .await
            .remove(agent_id)
            .unwrap_or_default();
        let clear_attn = !self.has_pending_human_gates(agent_id).await;
        let aid = agent_id.to_string();
        if let Ok((evs, updated_opt)) = self
            .with_store(move |s| {
                let persisted_ag = s.get_agent(&aid).ok().flatten();
                let epoch = persisted_ag
                    .as_ref()
                    .map(|a| u32::try_from(a.timeline_epoch.max(1)).unwrap_or(u32::MAX))
                    .unwrap_or(1);
                if let Ok((open_perms, open_questions)) = s.list_unresolved_timeline_gates(&aid) {
                    for req_id in open_perms {
                        if !cancelled_perms.iter().any(|id| id == &req_id) {
                            cancelled_perms.push(req_id);
                        }
                    }
                    for req_id in open_questions {
                        if !cancelled_questions.iter().any(|id| id == &req_id) {
                            cancelled_questions.push(req_id);
                        }
                    }
                }
                if let Some(AgentStatus::AwaitingPermission { request_id, .. }) =
                    persisted_ag.as_ref().map(|a| &a.status)
                    && !cancelled_perms.iter().any(|id| id == request_id)
                    && !cancelled_questions.iter().any(|id| id == request_id)
                {
                    cancelled_perms.push(request_id.clone());
                }
                if cancelled_perms.is_empty() && cancelled_questions.is_empty() && !clear_attn {
                    return (Vec::new(), None);
                }
                let mut out = Vec::new();
                for request_id in cancelled_perms {
                    if let Ok(ev) = s.append_timeline_event(
                        &aid,
                        epoch,
                        None,
                        TimelinePayload::PermissionResolved {
                            request_id,
                            decision: "cancelled".into(),
                        },
                    ) {
                        out.push(ev);
                    }
                }
                for request_id in cancelled_questions {
                    if let Ok(ev) = s.append_timeline_event(
                        &aid,
                        epoch,
                        None,
                        TimelinePayload::QuestionResolved {
                            request_id,
                            answers: Vec::new(),
                        },
                    ) {
                        out.push(ev);
                    }
                }
                let updated = if clear_attn {
                    Self::clear_permission_attention_in_store(s, &aid)
                } else {
                    None
                };
                (out, updated)
            })
            .await
        {
            for ev in evs {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(ev.into()));
            }
            if let Some(updated) = updated_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
        }
    }

    /// Reconcile eligible ordinary pending permission requests after an acknowledged transition
    /// into `SessionMode::FullAccess`.
    ///
    /// Security invariants:
    /// - Strictly preserves plan approval gates, `human_only` / fail-closed / High-Critical
    ///   Guardian assessments, questions (separate queue), PreToolUse hook blocks, and active
    ///   explicit `Deny` permission rules (fail-closed if the rules store is unreadable).
    /// - Re-verifies generation, live `FullAccess` mode, and pending presence before resolving.
    /// - Never mints persistent `allow_always` grants (uses audited single-shot `allow` only).
    pub(super) async fn reconcile_pending_permissions_on_full_access(
        self: &Arc<Self>,
        agent_id: &str,
    ) {
        let expected_gen = self.current_generation(agent_id).await;
        let pending = self.list_pending_permissions(Some(agent_id)).await;
        if pending.is_empty() {
            return;
        }
        let aid_init = agent_id.to_string();
        let Ok(Some(ag_init)) = self.try_store(move |s| s.get_agent(&aid_init)).await else {
            return;
        };
        if !matches!(ag_init.mode, SessionMode::FullAccess) {
            return;
        }
        let cwd_rules = ag_init.cwd.clone();
        let rules = match self
            .try_store(move |s| s.list_permission_rules(Some(&cwd_rules)))
            .await
        {
            Ok(r) => r,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    error = %err,
                    "Permission rules store unavailable during FullAccess transition reconciliation; failing closed"
                );
                return;
            }
        };

        for perm in pending {
            if perm.plan_approval.is_some()
                || perm.human_only
                || perm
                    .guardian_assessment
                    .as_ref()
                    .is_some_and(crate::guardian::assessment_requires_human_only)
            {
                continue;
            }
            if !perm.allowed_decisions.is_empty()
                && !crate::permission_rules::permits_allow_decision(&perm.allowed_decisions)
            {
                continue;
            }
            if let Some(matched) = crate::permission_rules::evaluate_permission_rules(
                &rules,
                &crate::permission_rules::PermissionRuleEvalContext {
                    project_cwd: &ag_init.cwd,
                    provider: ag_init.provider,
                    title: &perm.title,
                    detail: &perm.detail,
                    has_plan_approval: false,
                },
            ) && matches!(
                matched.rule.decision,
                orbit_protocol::PermissionRuleDecision::Deny
            ) {
                continue;
            }

            let (primary_tool, hook_targets) =
                crate::hooks::tool_detail_hook_targets(&perm.detail, &perm.title);
            let (_, target_summary) =
                crate::guardian::summarize_tool_request(&perm.detail, &perm.title);
            let hook_cwd = PathBuf::from(&ag_init.cwd);
            let pre_payload = serde_json::json!({
                "event": "pre_tool_use",
                "agent_id": agent_id,
                "workspace_id": &ag_init.workspace_id,
                "cwd": &ag_init.cwd,
                "provider": ag_init.provider.slug(),
                "request_id": &perm.request_id,
                "title": &perm.title,
                "tool_name": &primary_tool,
                "tool_detail": &perm.detail,
                "tool_input": crate::hooks::tool_detail_input_value(&perm.detail),
                "target_summary": &target_summary,
                "is_plan_approval": false,
            });
            let pre_outcome = self
                .hooks
                .dispatch_event_with_targets(
                    orbit_protocol::HookEventKind::PreToolUse,
                    Some(hook_cwd.as_path()),
                    &hook_targets,
                    pre_payload,
                )
                .await;
            if pre_outcome.decision == orbit_protocol::HookDecision::Block
                || pre_outcome.updated_input.is_some()
            {
                continue;
            }

            // Re-check generation, authoritative mode, fresh Deny rules, and live pending presence
            // after awaiting PreToolUse hooks (so a Deny rule added concurrently always wins).
            if self.current_generation(agent_id).await != expected_gen {
                return;
            }
            let aid_fresh = agent_id.to_string();
            let still_full = self
                .try_store(move |s| s.get_agent(&aid_fresh))
                .await
                .ok()
                .flatten()
                .is_some_and(|fresh| matches!(fresh.mode, SessionMode::FullAccess));
            if !still_full {
                return;
            }
            let cwd_rules_fresh = ag_init.cwd.clone();
            let fresh_rules = match self
                .try_store(move |s| s.list_permission_rules(Some(&cwd_rules_fresh)))
                .await
            {
                Ok(r) => r,
                Err(err) => {
                    tracing::warn!(
                        agent_id = %agent_id,
                        request_id = %perm.request_id,
                        error = %err,
                        "Permission rules store unavailable on post-hook FullAccess re-check; failing closed"
                    );
                    return;
                }
            };
            if let Some(matched) = crate::permission_rules::evaluate_permission_rules(
                &fresh_rules,
                &crate::permission_rules::PermissionRuleEvalContext {
                    project_cwd: &ag_init.cwd,
                    provider: ag_init.provider,
                    title: &perm.title,
                    detail: &perm.detail,
                    has_plan_approval: false,
                },
            ) && matches!(
                matched.rule.decision,
                orbit_protocol::PermissionRuleDecision::Deny
            ) {
                continue;
            }
            if self
                .get_pending_permission(agent_id, &perm.request_id)
                .await
                .is_none()
            {
                continue;
            }

            let allow_decision = if perm.allowed_decisions.is_empty() {
                "allow".to_string()
            } else {
                crate::guardian::pick_auto_allow_decision(&perm.allowed_decisions)
            };
            // Final generation, live `FullAccess` mode, and fresh `Deny` rule checks are
            // validated atomically under `permission_policy_lock` when claiming and dispatching
            // the request inside `resolve_permission_for_full_access_reconcile`.
            if Box::pin(self.resolve_permission_for_full_access_reconcile(
                agent_id,
                perm.request_id.clone(),
                allow_decision,
                expected_gen,
            ))
            .await
            .is_ok()
            {
                let aid_audit = agent_id.to_string();
                let host_id_audit = self.host_id.clone();
                let audit_details = serde_json::json!({
                    "request_id": perm.request_id,
                    "agent_title": ag_init.title,
                    "summary": target_summary,
                    "mode": "full_access",
                    "reason": "FullAccess transition reconciled eligible ordinary pending permission",
                });
                let _ = self
                    .with_store(move |s| {
                        let _ = s.append_audit_event_with_host(
                            orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                            "allow",
                            "full_access_transition",
                            Some(host_id_audit.as_str()),
                            Some(aid_audit.as_str()),
                            "applied",
                            &audit_details,
                        );
                    })
                    .await;
            }
        }
    }

    pub(super) async fn record_pending_request(
        map: &RwLock<HashMap<String, Vec<String>>>,
        agent_id: &str,
        request_id: &str,
    ) {
        let mut guard = map.write().await;
        let list = guard.entry(agent_id.to_string()).or_default();
        if !list.iter().any(|id| id == request_id) {
            list.push(request_id.to_string());
        }
    }

    pub(super) async fn remove_pending_request(
        map: &RwLock<HashMap<String, Vec<String>>>,
        agent_id: &str,
        request_id: &str,
    ) {
        let mut guard = map.write().await;
        if let Some(list) = guard.get_mut(agent_id) {
            list.retain(|id| id != request_id);
            if list.is_empty() {
                guard.remove(agent_id);
            }
        }
    }

    pub(super) async fn clear_pending_requests(&self, agent_id: &str) {
        let removed_perms = {
            let mut perms = self.pending_permissions.write().await;
            let before = perms.len();
            perms.retain(|(aid, _), _| aid != agent_id);
            perms.len() != before
        };
        self.pending_permission_routes
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.guardian_auto_resolved_requests
            .write()
            .await
            .retain(|(aid, _)| aid != agent_id);
        self.pending_questions.write().await.remove(agent_id);
        if removed_perms {
            let snapshot = self.list_pending_permissions(None).await;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::PendingPermissionsChanged(snapshot));
        }
    }

    pub async fn resolve_permission(
        self: &Arc<Self>,
        agent_id: &str,
        request_id: String,
        decision: String,
    ) -> anyhow::Result<()> {
        self.resolve_permission_inner(agent_id, request_id, decision, true, None)
            .await
    }

    /// Agent/Router-originated permission resolution path: strictly rejects human-only
    /// plan approval gates (`plan_approval.is_some()`) and fail-closed/human-only permissions
    /// (`human_only == true`).
    pub async fn resolve_permission_by_agent(
        self: &Arc<Self>,
        agent_id: &str,
        request_id: String,
        decision: String,
    ) -> anyhow::Result<()> {
        self.resolve_permission_inner(agent_id, request_id, decision, false, None)
            .await
    }

    /// FullAccess transition reconciliation path: validates `expected_generation`, live
    /// `SessionMode::FullAccess`, and fresh `Deny` permission rules atomically while claiming the
    /// pending permission and dispatching to the driver under `permission_policy_lock`.
    pub(super) async fn resolve_permission_for_full_access_reconcile(
        self: &Arc<Self>,
        agent_id: &str,
        request_id: String,
        decision: String,
        expected_generation: u64,
    ) -> anyhow::Result<()> {
        self.resolve_permission_inner(
            agent_id,
            request_id,
            decision,
            false,
            Some(expected_generation),
        )
        .await
    }

    pub(super) async fn resolve_permission_inner(
        self: &Arc<Self>,
        agent_id: &str,
        request_id: String,
        decision: String,
        allow_human_only_resolution: bool,
        reconcile_expected_gen: Option<u64>,
    ) -> anyhow::Result<()> {
        #[derive(Clone, Copy, PartialEq, Eq)]
        enum CanonicalDecision {
            Allow,
            AllowAlways,
            Deny,
        }

        impl CanonicalDecision {
            fn parse_requested(raw: &str) -> Option<Self> {
                match raw.trim().to_ascii_lowercase().as_str() {
                    "allow" | "allow_once" | "accept" => Some(Self::Allow),
                    "allow_always" => Some(Self::AllowAlways),
                    "deny" | "reject" | "reject_once" | "decline" => Some(Self::Deny),
                    _ => None,
                }
            }

            fn parse_persisted(raw: &str) -> Option<Self> {
                match raw.trim().to_ascii_lowercase().as_str() {
                    "allow" | "allow_once" | "accept" | "approved" | "approve" => Some(Self::Allow),
                    "allow_always" => Some(Self::AllowAlways),
                    "deny" | "reject" | "reject_once" | "decline" | "rejected" | "dismissed"
                    | "denied" => Some(Self::Deny),
                    _ => None,
                }
            }

            fn as_str(self) -> &'static str {
                match self {
                    Self::Allow => "allow",
                    Self::AllowAlways => "allow_always",
                    Self::Deny => "deny",
                }
            }
        }

        let check_resolved_decision = |resolved_raw: &str,
                                       requested: CanonicalDecision|
         -> anyhow::Result<()> {
            match CanonicalDecision::parse_persisted(resolved_raw) {
                Some(resolved_canon) if resolved_canon == requested => Ok(()),
                Some(resolved_canon) => anyhow::bail!(
                    "permission request `{request_id}` on agent `{agent_id}` was already resolved with conflicting decision `{}` (cannot apply `{}`)",
                    resolved_canon.as_str(),
                    requested.as_str()
                ),
                None => anyhow::bail!(
                    "permission request `{request_id}` on agent `{agent_id}` was already resolved with conflicting decision `{}` (cannot apply `{}`)",
                    resolved_raw.trim(),
                    requested.as_str()
                ),
            }
        };

        // Validate & canonicalize the requested decision FIRST before any journal/SQLite replay or
        // provider dispatch so malformed inputs and forbidden agent-minted `allow_always` grants
        // always fail deterministically (R23-02).
        let canonical = CanonicalDecision::parse_requested(&decision).ok_or_else(|| {
            anyhow::anyhow!(
                "invalid permission decision `{decision}` (expected `allow`, `allow_always`, or `deny`)"
            )
        })?;
        // Security invariant: agents/routers NEVER mint persistent `allow_always` grants.
        if !allow_human_only_resolution && canonical == CanonicalDecision::AllowAlways {
            anyhow::bail!(
                "persistent `allow_always` grants require explicit human approval and cannot be issued by an agent"
            );
        }

        let key = (agent_id.to_string(), request_id.clone());
        // R21-04 / R22-03 / R22-04 / R23-02:
        // 1. If the peer ALREADY received this permission decision (`state == "delivered"`),
        //    replay ONLY the local atomic SQLite commit and NEVER send a duplicate to the peer.
        //    Return `Ok(())` on matching decision or an explicit terminal conflict error if the
        //    caller asked for a different decision than what was delivered.
        // 2. If a pre-send `"pending_delivery"` intent exists from a previous timeout/crash,
        //    reconcile against the surviving shim's authoritative `WriteIdempotencyLedger`
        //    BEFORE deciding whether to re-dispatch; if the shim already delivered it, commit
        //    SQLite locally and settle idempotently (or report terminal conflict) without sending
        //    a 2nd response to the peer!
        let existing_journal = {
            let mem = self.delivered_permission_decisions.read().await;
            mem.get(&key).cloned()
        }
        .or_else(|| self.load_permission_delivery_journal_entry(agent_id, &request_id));
        if let Some(rec) = existing_journal {
            if rec.is_delivered() {
                self.commit_delivered_permission_record(&rec).await?;
                return check_resolved_decision(&rec.decision, canonical);
            }
            let primary = self.shim_socket_path("a", agent_id).ok();
            let legacy = self.legacy_shim_socket_path("agent", agent_id);
            let sock_opt = primary
                .filter(|p| p.exists())
                .or_else(|| legacy.exists().then_some(legacy));
            if let Some(sock) = sock_opt {
                let settled = self
                    .reconcile_pending_permissions_against_shim(agent_id, &sock)
                    .await;
                if settled.contains(&request_id) {
                    let aid_q = agent_id.to_string();
                    let rid_q = request_id.clone();
                    let resolved_dec = self
                        .try_store(move |s| s.get_resolved_permission_decision(&aid_q, &rid_q))
                        .await?
                        .unwrap_or_else(|| rec.decision.clone());
                    return check_resolved_decision(&resolved_dec, canonical);
                }
                let post_reconcile_delivered = {
                    let mem = self.delivered_permission_decisions.read().await;
                    mem.get(&key).filter(|r| r.is_delivered()).cloned()
                };
                if let Some(del_rec) = post_reconcile_delivered {
                    self.commit_delivered_permission_record(&del_rec).await?;
                    return check_resolved_decision(&del_rec.decision, canonical);
                }
            }
        }
        let (peeked, eval_has_other_for_agent) = {
            let guard = self.pending_permissions.read().await;
            let eval_other = {
                let eval_guard = self
                    .evaluating_permissions
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
                if eval_guard.contains(&key) {
                    anyhow::bail!(
                        "permission `{request_id}` is currently being evaluated by PreToolUse / Guardian and cannot be resolved yet"
                    );
                }
                eval_guard.iter().any(|(aid, _)| aid == agent_id)
            };
            if let Some(existing) = guard.get(&key)
                && !allow_human_only_resolution
                && (existing.human_only
                    || existing
                        .guardian_assessment
                        .as_ref()
                        .is_some_and(crate::guardian::assessment_requires_human_only))
            {
                anyhow::bail!(
                    "permission `{request_id}` is marked human-only and cannot be resolved by an agent"
                );
            }
            (guard.get(&key).cloned(), eval_other)
        };

        // R23-02: If `(agent_id, request_id)` is no longer pending in memory (e.g. cold reattach
        // or previous reconciliation already settled it via shim ledger and deleted the delivery
        // journal), consult SQLite's durable terminal resolution BEFORE touching the live driver.
        // Same canonical decision -> idempotent `Ok(())` (0 writes to peer, 0 new journals);
        // conflicting decision -> explicit non-retryable terminal conflict error.
        if peeked.is_none() {
            let aid_q = agent_id.to_string();
            let rid_q = request_id.clone();
            if let Some(resolved_dec) = self
                .try_store(move |s| s.get_resolved_permission_decision(&aid_q, &rid_q))
                .await?
            {
                return check_resolved_decision(&resolved_dec, canonical);
            }
            if !allow_human_only_resolution || eval_has_other_for_agent {
                anyhow::bail!("no pending permission `{request_id}` for agent `{agent_id}`");
            }
        }

        let allowed_decisions: &[String] = peeked
            .as_ref()
            .map(|p| p.allowed_decisions.as_slice())
            .unwrap_or(&[]);

        // Enforce per-request allowed-decision & Guardian constraints on live pending requests.
        match canonical {
            CanonicalDecision::Allow => {
                if !allowed_decisions.is_empty()
                    && !crate::permission_rules::permits_allow_decision(allowed_decisions)
                {
                    anyhow::bail!(
                        "permission request `{request_id}` does not permit single-shot `allow`"
                    );
                }
            }
            CanonicalDecision::AllowAlways => {
                if !allowed_decisions.is_empty()
                    && !crate::permission_rules::permits_allow_always_decision(allowed_decisions)
                {
                    anyhow::bail!(
                        "permission request `{request_id}` does not permit `allow_always`"
                    );
                }
                if peeked
                    .as_ref()
                    .and_then(|p| p.guardian_assessment.as_ref())
                    .is_some_and(|a| {
                        matches!(
                            a.risk_level,
                            orbit_protocol::GuardianRiskLevel::High
                                | orbit_protocol::GuardianRiskLevel::Critical
                        )
                    })
                {
                    anyhow::bail!(
                        "High/Critical risk actions cannot mint Always-Allow rules; choose one-time `allow` or `deny`"
                    );
                }
            }
            CanonicalDecision::Deny => {}
        }

        // Security invariant: handle human-only plan approval gates via dedicated workflow.
        if let Some(ref existing) = peeked
            && existing.plan_approval.is_some()
        {
            if !allow_human_only_resolution {
                anyhow::bail!(
                    "plan approval gate `{request_id}` requires explicit human review and cannot be resolved by an agent"
                );
            }
            if canonical == CanonicalDecision::AllowAlways {
                anyhow::bail!("plan approval gate `{request_id}` does not support `allow_always`");
            }
            let (action, target_mode) = match canonical {
                CanonicalDecision::Allow => {
                    (orbit_protocol::PlanApprovalAction::ApproveAndBuild, None)
                }
                CanonicalDecision::Deny => (orbit_protocol::PlanApprovalAction::Dismiss, None),
                CanonicalDecision::AllowAlways => unreachable!(),
            };
            return Box::pin(self.resolve_plan_approval(
                agent_id,
                request_id,
                action,
                None,
                None,
                target_mode,
            ))
            .await;
        }

        // Handle `allow_always` with Orbit SQLite as the single authoritative persistence layer:
        // derive & persist the Orbit rule FIRST, then dispatch a one-shot `allow` to the provider
        // whenever `allow` is supported so revoking a rule or adding a `Deny` rule takes effect
        // immediately across all providers (Claude, Codex, Antigravity, ACP).
        let (wire_decision, timeline_decision) = if canonical == CanonicalDecision::AllowAlways {
            let Some(ref pending) = peeked else {
                anyhow::bail!(
                    "no pending permission `{request_id}` for agent `{agent_id}` to save as Always-Allow"
                );
            };
            let provider_supports_one_shot_allow =
                crate::permission_rules::permits_allow_decision(&pending.allowed_decisions);
            let live_opt = match self.live_agent_tx_with_real_flag(agent_id).await {
                Some(v) => Some(v),
                None => self.try_lazy_reattach_for_permission(agent_id).await,
            };
            let Some((tx, is_real_driver)) = live_opt else {
                anyhow::bail!(
                    "agent session `{agent_id}` is not attached; permission decision `{request_id}` could not be delivered (retryable)"
                );
            };
            let permit = tx
                .reserve()
                .await
                .map_err(|_| anyhow::anyhow!("agent session not active"))?;

            let aid_scope = agent_id.to_string();
            let ag = self
                .try_store(move |s| s.get_agent(&aid_scope))
                .await
                .map_err(|e| anyhow::anyhow!("failed to look up agent scope: {e}"))?
                .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;

            let derived_rule = crate::permission_rules::derive_rule_from_always_allow(
                &ag.cwd,
                ag.provider,
                &pending.title,
                &pending.detail,
                false,
            );

            if provider_supports_one_shot_allow && derived_rule.is_none() {
                anyhow::bail!(
                    "cannot create a safe persistent Always-Allow rule for this request (compound/expanding command, multi-file/placeholder path, or display-title confirmation); choose one-time Allow instead"
                );
            }

            // Atomically claim the exact pending entry FIRST so a concurrent caller that already
            // denied/resolved this request never causes a stale Always-Allow rule to be persisted.
            let claimed_pending = {
                let mut guard = self.pending_permissions.write().await;
                let still_matches = guard.get(&key).is_some_and(|cur| {
                    cur.created_at == pending.created_at && cur.plan_approval.is_none()
                });
                if !still_matches {
                    anyhow::bail!("permission request `{request_id}` was already resolved");
                }
                guard.remove(&key)
            };

            // Persist the Orbit SQLite rule BEFORE dispatching to the driver; on persistence
            // failure restore the claimed pending entry so the human can retry cleanly.
            if let Some(ref rule_input) = derived_rule {
                let rule_clone = rule_input.clone();
                if let Err(e) = self
                    .try_store(move |s| s.upsert_permission_rule(&rule_clone))
                    .await
                {
                    if let Some(restored) = claimed_pending {
                        self.pending_permissions.write().await.insert(key, restored);
                    }
                    anyhow::bail!("failed to persist Always-Allow rule: {e}");
                }
            }

            let (shim_gen, rpc_id_json) = {
                let sgen = self
                    .live_agents
                    .read()
                    .await
                    .get(agent_id)
                    .map(|e| e.shim_generation_id.clone())
                    .unwrap_or_default();
                let rpc = self
                    .pending_permission_routes
                    .read()
                    .await
                    .get(&key)
                    .map(|(r, _)| r.clone())
                    .unwrap_or_else(|| "null".to_string());
                (sgen, rpc)
            };
            let intent_rec = DeliveredPermissionRecord {
                agent_id: agent_id.to_string(),
                request_id: request_id.clone(),
                decision: "allow_always".into(),
                shim_generation_id: shim_gen.clone(),
                source_shim_seq: 0,
                provider_rpc_id_json: rpc_id_json.clone(),
                state: "pending_delivery".to_string(),
            };
            if is_real_driver
                && let Err(j_err) = self.write_permission_delivery_journal(&intent_rec)
            {
                if let Some(restored) = claimed_pending {
                    self.pending_permissions.write().await.insert(key, restored);
                }
                anyhow::bail!(
                    "failed to persist pre-send permission delivery intent for `{request_id}` on agent `{agent_id}` before dispatching to peer: {j_err}"
                );
            }

            let dispatch_dec = if provider_supports_one_shot_allow {
                crate::guardian::pick_auto_allow_decision(&pending.allowed_decisions)
            } else {
                "allow_always".to_string()
            };
            let receipt_rx = if is_real_driver {
                let (receipt, rx) = orbit_providers::driver::PermissionDeliveryReceipt::new();
                permit.send(DriverCommand::ResolvePermission {
                    request_id: request_id.clone(),
                    decision: dispatch_dec,
                    delivery_receipt: Some(receipt),
                });
                Some(rx)
            } else {
                permit.send(DriverCommand::ResolvePermission {
                    request_id: request_id.clone(),
                    decision: dispatch_dec,
                    delivery_receipt: None,
                });
                None
            };
            if let Some(rx) = receipt_rx
                && let Err(err_msg) = await_permission_delivery_receipt(rx).await
            {
                if Self::is_confirmed_unsent_permission_error(&err_msg) {
                    self.remove_permission_delivery_journal(agent_id, &request_id);
                }
                if let Some(restored) = claimed_pending {
                    self.pending_permissions.write().await.insert(key, restored);
                }
                anyhow::bail!(
                    "permission decision `{request_id}` could not be delivered to agent `{agent_id}`: {err_msg} (retryable)"
                );
            }
            let delivered_rec = DeliveredPermissionRecord {
                agent_id: agent_id.to_string(),
                request_id: request_id.clone(),
                decision: "allow_always".into(),
                shim_generation_id: shim_gen,
                source_shim_seq: 0,
                provider_rpc_id_json: rpc_id_json,
                state: "delivered".to_string(),
            };
            self.delivered_permission_decisions
                .write()
                .await
                .insert(key.clone(), delivered_rec.clone());
            let journal_res = self.write_permission_delivery_journal(&delivered_rec);
            if let Err(sql_err) = self
                .commit_delivered_permission_record(&delivered_rec)
                .await
            {
                if let Err(j_err) = journal_res {
                    anyhow::bail!(
                        "{sql_err}; additionally failed to update delivery journal: {j_err}"
                    );
                }
                return Err(sql_err);
            }
            return Ok(());
        } else {
            let wire_dec = match canonical {
                CanonicalDecision::Allow => {
                    if allowed_decisions.is_empty() {
                        "allow".to_string()
                    } else {
                        crate::guardian::pick_auto_allow_decision(allowed_decisions)
                    }
                }
                CanonicalDecision::Deny => {
                    if allowed_decisions.is_empty() {
                        "deny".to_string()
                    } else {
                        crate::guardian::pick_auto_deny_decision(allowed_decisions)
                    }
                }
                CanonicalDecision::AllowAlways => unreachable!(),
            };
            let timeline_dec = match canonical {
                CanonicalDecision::Allow => "allow".to_string(),
                CanonicalDecision::Deny => "deny".to_string(),
                CanonicalDecision::AllowAlways => unreachable!(),
            };
            (wire_dec, timeline_dec)
        };

        let live_opt = match self.live_agent_tx_with_real_flag(agent_id).await {
            Some(v) => Some(v),
            None => self.try_lazy_reattach_for_permission(agent_id).await,
        };
        if let Some((tx, is_real_driver)) = live_opt {
            let permit = tx
                .reserve()
                .await
                .map_err(|_| anyhow::anyhow!("agent session not active"))?;
            let (claimed_pending, shim_gen, rpc_id_json, receipt_rx) = {
                // Lock order strictly matches driver shutdown (`live_agents` -> `slot.state`
                // -> `pending_permissions` -> `pending_permission_routes` -> `store.conn`).
                let live_guard = self.live_agents.read().await;
                let gen_slot = if reconcile_expected_gen.is_some() {
                    self.slots.get(agent_id)
                } else {
                    None
                };
                let mut guard = self.pending_permissions.write().await;
                let routes_guard = self.pending_permission_routes.read().await;
                {
                    let eval_guard = self
                        .evaluating_permissions
                        .lock()
                        .unwrap_or_else(|poisoned| poisoned.into_inner());
                    if eval_guard.contains(&key) {
                        anyhow::bail!(
                            "permission `{request_id}` is currently being evaluated by PreToolUse / Guardian and cannot be resolved yet"
                        );
                    }
                }
                type PermissionReceiptRx = tokio::sync::oneshot::Receiver<Result<(), String>>;
                type PermissionClaimOutcome = (
                    Option<PendingPermissionSummary>,
                    String,
                    String,
                    Option<PermissionReceiptRx>,
                );
                let claim_and_dispatch = |guard: &mut HashMap<
                    (String, String),
                    PendingPermissionSummary,
                >|
                 -> anyhow::Result<PermissionClaimOutcome> {
                    let claimed = if let Some(ref expected) = peeked {
                        match guard.get(&key) {
                            Some(existing) if existing.plan_approval.is_some() => {
                                anyhow::bail!(
                                    "plan approval gate `{request_id}` requires explicit human review"
                                );
                            }
                            Some(existing)
                                if !allow_human_only_resolution
                                    && (existing.human_only
                                        || existing.guardian_assessment.as_ref().is_some_and(
                                            crate::guardian::assessment_requires_human_only,
                                        )) =>
                            {
                                anyhow::bail!(
                                    "permission `{request_id}` is marked human-only and cannot be resolved by an agent"
                                );
                            }
                            Some(existing) if existing.created_at == expected.created_at => {
                                guard.remove(&key)
                            }
                            _ => {
                                anyhow::bail!(
                                    "permission request `{request_id}` was already resolved"
                                );
                            }
                        }
                    } else {
                        if let Some(existing) = guard.get(&key) {
                            if existing.plan_approval.is_some() {
                                anyhow::bail!(
                                    "plan approval gate `{request_id}` requires explicit human review"
                                );
                            }
                            if !allow_human_only_resolution
                                && (existing.human_only
                                    || existing.guardian_assessment.as_ref().is_some_and(
                                        crate::guardian::assessment_requires_human_only,
                                    ))
                            {
                                anyhow::bail!(
                                    "permission `{request_id}` is marked human-only and cannot be resolved by an agent"
                                );
                            }
                        }
                        guard.remove(&key)
                    };
                    let sgen = live_guard
                        .get(agent_id)
                        .map(|e| e.shim_generation_id.clone())
                        .unwrap_or_default();
                    let rpc = routes_guard
                        .get(&key)
                        .map(|(r, _)| r.clone())
                        .unwrap_or_else(|| "null".to_string());
                    let intent_rec = DeliveredPermissionRecord {
                        agent_id: agent_id.to_string(),
                        request_id: request_id.clone(),
                        decision: timeline_decision.clone(),
                        shim_generation_id: sgen.clone(),
                        source_shim_seq: 0,
                        provider_rpc_id_json: rpc.clone(),
                        state: "pending_delivery".to_string(),
                    };
                    if is_real_driver
                        && let Err(j_err) = self.write_permission_delivery_journal(&intent_rec)
                    {
                        if let Some(restored) = claimed {
                            guard.insert(key.clone(), restored);
                        }
                        anyhow::bail!(
                            "failed to persist pre-send permission delivery intent for `{request_id}` on agent `{agent_id}` before dispatching to peer: {j_err}"
                        );
                    }
                    let rx_opt = if is_real_driver {
                        let (receipt, rx) =
                            orbit_providers::driver::PermissionDeliveryReceipt::new();
                        permit.send(DriverCommand::ResolvePermission {
                            request_id: request_id.clone(),
                            decision: wire_decision,
                            delivery_receipt: Some(receipt),
                        });
                        Some(rx)
                    } else {
                        permit.send(DriverCommand::ResolvePermission {
                            request_id: request_id.clone(),
                            decision: wire_decision,
                            delivery_receipt: None,
                        });
                        None
                    };
                    Ok((claimed, sgen, rpc, rx_opt))
                };

                if let Some(expected_gen) = reconcile_expected_gen {
                    // Serialize reconciliation verification + claim + driver dispatch under the
                    // store's SQLite connection lock — the exact boundary covering ALL mode
                    // commits (including provider control settlement) and ALL permission rules.
                    self.store
                        .with_agent_and_permission_rules_locked(
                            agent_id,
                            |fresh_agent_opt, fresh_rules| -> anyhow::Result<_> {
                                let current_gen = gen_slot
                                    .as_ref()
                                    .map(|slot| {
                                        slot.state
                                            .lock()
                                            .unwrap_or_else(|p| p.into_inner())
                                            .generation
                                    })
                                    .unwrap_or(0);
                                let live_gen =
                                    live_guard.get(agent_id).map(|e| e.generation).unwrap_or(0);
                                if current_gen != expected_gen || live_gen != expected_gen {
                                    anyhow::bail!(
                                        "agent `{agent_id}` generation changed before FullAccess reconciliation commit"
                                    );
                                }
                                let Some(live_pending) = guard.get(&key) else {
                                    anyhow::bail!(
                                        "permission request `{request_id}` was already resolved"
                                    );
                                };
                                if live_pending.plan_approval.is_some()
                                    || live_pending.human_only
                                    || live_pending
                                        .guardian_assessment
                                        .as_ref()
                                        .is_some_and(
                                            crate::guardian::assessment_requires_human_only,
                                        )
                                {
                                    anyhow::bail!(
                                        "permission `{request_id}` requires human approval and cannot be reconciled automatically"
                                    );
                                }
                                let fresh_agent = fresh_agent_opt.ok_or_else(|| {
                                    anyhow::anyhow!(
                                        "agent `{agent_id}` not found at reconciliation commit"
                                    )
                                })?;
                                if !matches!(fresh_agent.mode, SessionMode::FullAccess) {
                                    anyhow::bail!(
                                        "agent `{agent_id}` exited FullAccess before reconciliation commit"
                                    );
                                }
                                if let Some(matched) =
                                    crate::permission_rules::evaluate_permission_rules(
                                        &fresh_rules,
                                        &crate::permission_rules::PermissionRuleEvalContext {
                                            project_cwd: &fresh_agent.cwd,
                                            provider: fresh_agent.provider,
                                            title: &live_pending.title,
                                            detail: &live_pending.detail,
                                            has_plan_approval: false,
                                        },
                                    )
                                    && matches!(
                                        matched.rule.decision,
                                        orbit_protocol::PermissionRuleDecision::Deny
                                    )
                                {
                                    anyhow::bail!(
                                        "permission `{request_id}` matches a Deny rule at reconciliation commit"
                                    );
                                }
                                claim_and_dispatch(&mut guard)
                            },
                        )
                        .map_err(|e| {
                            anyhow::anyhow!(
                                "permission store unavailable at reconciliation commit: {e}"
                            )
                        })??
                } else {
                    claim_and_dispatch(&mut guard)?
                }
            };
            if let Some(rx) = receipt_rx
                && let Err(err_msg) = await_permission_delivery_receipt(rx).await
            {
                if Self::is_confirmed_unsent_permission_error(&err_msg) {
                    self.remove_permission_delivery_journal(agent_id, &request_id);
                }
                if let Some(restored) = claimed_pending {
                    self.pending_permissions.write().await.insert(key, restored);
                }
                anyhow::bail!(
                    "permission decision `{request_id}` could not be delivered to agent `{agent_id}`: {err_msg} (retryable)"
                );
            }
            let delivered_rec = DeliveredPermissionRecord {
                agent_id: agent_id.to_string(),
                request_id: request_id.clone(),
                decision: timeline_decision,
                shim_generation_id: shim_gen,
                source_shim_seq: 0,
                provider_rpc_id_json: rpc_id_json,
                state: "delivered".to_string(),
            };
            self.delivered_permission_decisions
                .write()
                .await
                .insert(key.clone(), delivered_rec.clone());
            let journal_res = self.write_permission_delivery_journal(&delivered_rec);
            if let Err(sql_err) = self
                .commit_delivered_permission_record(&delivered_rec)
                .await
            {
                if let Err(j_err) = journal_res {
                    anyhow::bail!(
                        "{sql_err}; additionally failed to update delivery journal: {j_err}"
                    );
                }
                return Err(sql_err);
            }
        } else {
            let aid_route = agent_id.to_string();
            let rid_route = request_id.clone();
            let has_durable_route = self.pending_permissions.read().await.contains_key(&key)
                || self
                    .try_store(move |s| {
                        Ok::<bool, orbit_store::StoreError>(
                            s.list_pending_permission_requests(Some(&aid_route))?
                                .into_iter()
                                .any(|r| r.request_id == rid_route),
                        )
                    })
                    .await
                    .unwrap_or(false);
            let primary = self.shim_socket_path("a", agent_id).ok();
            let legacy = self.legacy_shim_socket_path("agent", agent_id);
            let has_surviving_shim = primary
                .as_ref()
                .is_some_and(|p| orbit_shim::is_recorded_shim_alive(p))
                || orbit_shim::is_recorded_shim_alive(&legacy);
            if has_durable_route || has_surviving_shim {
                // R20-03: Never silently report `Ok(())` or wipe a pending permission gate /
                // attention state when a live shim or durable permission route exists but no
                // driver is currently attached to deliver the decision to the upstream peer!
                anyhow::bail!(
                    "agent session `{agent_id}` is not attached; permission decision `{request_id}` could not be delivered (retryable)"
                );
            }
            // #116: Truly dead/orphaned non-live agent with no surviving shim or durable route ->
            // settle the open timeline gate & normalize stale AwaitingPermission to Closed.
            self.pending_permissions.write().await.remove(&key);
            let clear_attn = !self.has_pending_human_gates(agent_id).await;
            let aid = agent_id.to_string();
            if let Ok((ev_opt, updated_opt)) = self
                .with_store(move |s| {
                    let persisted = s.get_agent(&aid).ok().flatten();
                    let epoch = persisted
                        .as_ref()
                        .map(|a| u32::try_from(a.timeline_epoch.max(1)).unwrap_or(u32::MAX))
                        .unwrap_or(1);
                    let ev = s
                        .append_timeline_event(
                            &aid,
                            epoch,
                            None,
                            TimelinePayload::PermissionResolved {
                                request_id,
                                decision: "cancelled".into(),
                            },
                        )
                        .ok();
                    let mut mutated = false;
                    if clear_attn {
                        if persisted.as_ref().is_some_and(|a| {
                            matches!(a.status, AgentStatus::AwaitingPermission { .. })
                        }) {
                            let _ = s.update_agent_status(&aid, &AgentStatus::Closed);
                            mutated = true;
                        }
                        if Self::clear_permission_attention_in_store(s, &aid).is_some() {
                            mutated = true;
                        }
                    }
                    let updated = if mutated {
                        s.get_agent(&aid).ok().flatten()
                    } else {
                        None
                    };
                    (ev, updated)
                })
                .await
            {
                if let Some(ev) = ev_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(ev.into()));
                }
                if let Some(updated) = updated_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
        }
        Ok(())
    }

    pub fn list_permission_rules(
        &self,
        project_cwd: Option<&str>,
    ) -> anyhow::Result<Vec<orbit_protocol::PermissionRuleRecord>> {
        self.store
            .list_permission_rules(project_cwd)
            .map_err(|e| anyhow::anyhow!("list permission rules failed: {e}"))
    }

    pub fn upsert_permission_rule(
        &self,
        input: orbit_protocol::UpsertPermissionRuleInput,
    ) -> anyhow::Result<orbit_protocol::PermissionRuleRecord> {
        crate::permission_rules::validate_permission_rule_input(&input)
            .map_err(|e| anyhow::anyhow!(e))?;
        self.store
            .upsert_permission_rule(&input)
            .map_err(|e| anyhow::anyhow!("upsert permission rule failed: {e}"))
    }

    pub fn delete_permission_rule(&self, rule_id: &str) -> anyhow::Result<bool> {
        self.store
            .delete_permission_rule(rule_id)
            .map_err(|e| anyhow::anyhow!("delete permission rule failed: {e}"))
    }

    /// Server-verified safe batch permission resolution (`ResolvePermissionsBatch`).
    ///
    /// Security invariants (enforced independently on the daemon regardless of client filtering):
    /// - Strictly rejects `"allow_always"` or unknown batch decisions (only `"allow"` or `"deny"`).
    /// - Strictly skips any item with `plan_approval.is_some()`.
    /// - For `"allow"`: requires Guardian to be enabled on this host, requires agent scope and
    ///   permission-rule store lookups to succeed (fail-closed), strictly skips items matching a
    ///   `Deny` rule, strictly skips items that do not permit `"allow"` in `allowed_decisions`,
    ///   strictly skips `High`/`Critical`/`fail_closed`/`guardian_disabled` assessments, and
    ///   evaluates uncached items under the **current host Guardian policy** (including host
    ///   `blocked_command_patterns`).
    /// - Atomically reserves the session channel permit and claims the exact pending entry under
    ///   lock before dispatching so concurrent callers can never double-dispatch or drop items.
    pub async fn resolve_permissions_batch(
        self: &Arc<Self>,
        items: Vec<(String, String)>,
        decision: String,
    ) -> anyhow::Result<orbit_protocol::ResolvePermissionsBatchResult> {
        self.resolve_checked_permissions(items, decision, None)
            .await
    }

    /// Apply the same Guardian/rule checks as single-shot batch approval, with the voice
    /// eligibility check repeated while atomically claiming the live pending request.
    pub(crate) async fn approve_voice_permission(
        self: &Arc<Self>,
        pending: PendingPermissionSummary,
    ) -> anyhow::Result<bool> {
        let result = self
            .resolve_checked_permissions(
                vec![(pending.agent_id, pending.request_id)],
                "allow".into(),
                Some(pending.created_at),
            )
            .await?;
        Ok(result.resolved_count == 1)
    }

    pub(super) async fn resolve_checked_permissions(
        self: &Arc<Self>,
        items: Vec<(String, String)>,
        decision: String,
        voice_request_created_at: Option<chrono::DateTime<Utc>>,
    ) -> anyhow::Result<orbit_protocol::ResolvePermissionsBatchResult> {
        let normalized_decision = decision.trim().to_ascii_lowercase();
        let is_allow_batch = match normalized_decision.as_str() {
            "allow" | "allow_once" | "accept" => true,
            "deny" | "reject" | "reject_once" | "decline" => false,
            _ => anyhow::bail!(
                "unsupported batch permission decision `{decision}` (only `allow` or `deny` permitted)"
            ),
        };

        let host_guardian_cfg = self.guardian.get_config().await;
        let mut seen = std::collections::HashSet::new();
        let mut resolved_count = 0usize;
        let mut skipped_reasons = Vec::new();

        for (agent_id, perm_id) in items {
            let key = (agent_id.clone(), perm_id.clone());
            if !seen.insert(key.clone()) {
                continue;
            }

            let (pending, initial_live_gen) = {
                let guard = self.pending_permissions.read().await;
                let live_guard = self.live_agents.read().await;
                (
                    guard.get(&key).cloned(),
                    live_guard.get(&agent_id).map(|e| e.generation),
                )
            };
            let Some(pending) = pending else {
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "not_pending".into(),
                });
                continue;
            };

            // Security invariant 1: plan approval gates NEVER batch-resolve.
            if pending.plan_approval.is_some() {
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "plan_approval_requires_individual_review".into(),
                });
                continue;
            }

            let (resolved_wire_decision, timeline_decision) = if is_allow_batch {
                // Security invariant 1b: human-only verdicts (PreToolUse fail-closed, LLM fail-closed)
                // NEVER batch-approve.
                if pending.human_only {
                    skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                        agent_id,
                        permission_request_id: perm_id,
                        reason: "human_only_requires_individual_review".into(),
                    });
                    continue;
                }

                // Security invariant 2: `allowed_decisions` must explicitly permit `"allow"`.
                if !crate::permission_rules::permits_allow_decision(&pending.allowed_decisions) {
                    skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                        agent_id,
                        permission_request_id: perm_id,
                        reason: "allow_decision_not_permitted".into(),
                    });
                    continue;
                }

                // Security invariant 3: Guardian MUST be enabled on this host to certify safe batch.
                if !host_guardian_cfg.enabled {
                    skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                        agent_id,
                        permission_request_id: perm_id,
                        reason: "guardian_disabled".into(),
                    });
                    continue;
                }

                // Security invariant 4: fail-closed on agent-scope or permission-rules store failure.
                let aid_chk = agent_id.clone();
                let scope_and_rules = self
                    .with_store(move |s| {
                        let ag = match s.get_agent(&aid_chk) {
                            Ok(Some(ag)) => ag,
                            Ok(None) | Err(_) => return Err("agent_scope_unavailable"),
                        };
                        let rules = match s.list_permission_rules(Some(&ag.cwd)) {
                            Ok(rules) => rules,
                            Err(_) => return Err("permission_rules_store_unavailable"),
                        };
                        Ok((ag, rules))
                    })
                    .await;
                let (ag, rules) = match scope_and_rules {
                    Ok(Ok(pair)) => pair,
                    Ok(Err(reason)) => {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: reason.into(),
                        });
                        continue;
                    }
                    Err(_) => {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: "agent_scope_unavailable".into(),
                        });
                        continue;
                    }
                };

                // Respect any active Deny permission rule even if added after the prompt arrived.
                if let Some(matched) = crate::permission_rules::evaluate_permission_rules(
                    &rules,
                    &crate::permission_rules::PermissionRuleEvalContext {
                        project_cwd: &ag.cwd,
                        provider: ag.provider,
                        title: &pending.title,
                        detail: &pending.detail,
                        has_plan_approval: false,
                    },
                ) && matches!(
                    matched.rule.decision,
                    orbit_protocol::PermissionRuleDecision::Deny
                ) {
                    skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                        agent_id,
                        permission_request_id: perm_id,
                        reason: "denied_by_permission_rule".into(),
                    });
                    continue;
                }

                // Security invariant 5: validate cached assessment (rejecting disabled/fail-closed/
                // High/Critical/AutoDeny) AND evaluate uncached or policy-constrained items against
                // the CURRENT host Guardian policy (preserving `blocked_command_patterns`).
                let is_unassessed_or_disabled = |a: &orbit_protocol::GuardianAssessment| -> bool {
                    a.classifier_tier == "fail_closed"
                        || a.signals
                            .iter()
                            .any(|s| s == "guardian_disabled" || s == "fail_closed")
                };

                if let Some(ref cached) = pending.guardian_assessment {
                    if is_unassessed_or_disabled(cached) {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: "guardian_disabled".into(),
                        });
                        continue;
                    }
                    if cached.risk_level >= orbit_protocol::GuardianRiskLevel::High
                        || cached.decision == orbit_protocol::GuardianDecision::AutoDeny
                    {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: "high_or_critical_risk".into(),
                        });
                        continue;
                    }
                }

                if pending.guardian_assessment.is_none()
                    || !host_guardian_cfg.blocked_command_patterns.is_empty()
                {
                    let eval_req = crate::guardian::GuardianEvalRequest {
                        agent_id: &agent_id,
                        request_id: &perm_id,
                        title: &pending.title,
                        detail: &pending.detail,
                        workspace_cwd: &ag.cwd,
                        agent_provider: Some(ag.provider),
                    };
                    let assessment = self
                        .guardian
                        .assess_with_config(&eval_req, &host_guardian_cfg)
                        .await;
                    if is_unassessed_or_disabled(&assessment) {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: "guardian_disabled".into(),
                        });
                        continue;
                    }
                    if assessment.risk_level >= orbit_protocol::GuardianRiskLevel::High
                        || assessment.decision == orbit_protocol::GuardianDecision::AutoDeny
                        || orbit_protocol::assessment_requires_human_only(&assessment)
                    {
                        skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                            agent_id,
                            permission_request_id: perm_id,
                            reason: "high_or_critical_risk".into(),
                        });
                        continue;
                    }
                }

                (
                    crate::guardian::pick_auto_allow_decision(&pending.allowed_decisions),
                    "allow".to_string(),
                )
            } else {
                (
                    crate::guardian::pick_auto_deny_decision(&pending.allowed_decisions),
                    "deny".to_string(),
                )
            };

            // Security invariant 6 (Atomic claim & session-bound dispatch):
            // Bind to the live session generation observed when reading `pending`, reserve a send
            // permit first, then atomically verify generation + exact pending entry under lock
            // before sending synchronously on the permit.
            let Some((expected_gen, tx, is_real_driver, shim_gen_id)) = ({
                let live_guard = self.live_agents.read().await;
                live_guard.get(&agent_id).and_then(|e| {
                    (initial_live_gen == Some(e.generation)).then(|| {
                        (
                            e.generation,
                            e.cmd_tx.clone(),
                            e.evt_tx.is_some(),
                            e.shim_generation_id.clone(),
                        )
                    })
                })
            }) else {
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "agent_session_not_active".into(),
                });
                continue;
            };
            let Ok(permit) = tx.reserve().await else {
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "agent_session_not_active".into(),
                });
                continue;
            };

            let claimed_pending = {
                let mut guard = self.pending_permissions.write().await;
                let live_guard = self.live_agents.read().await;
                let session_still_bound = live_guard
                    .get(&agent_id)
                    .is_some_and(|e| e.generation == expected_gen);
                let matches_snapshot = session_still_bound
                    && guard.get(&key).is_some_and(|cur| {
                        cur.created_at == pending.created_at
                            && cur.plan_approval.is_none()
                            && cur.allowed_decisions == pending.allowed_decisions
                            && voice_request_created_at.is_none_or(|created_at| {
                                cur.created_at == created_at
                                    && orbit_protocol::evaluate_voice_approval_safety(
                                        Some(cur),
                                        true,
                                    ) == orbit_protocol::VoiceApprovalSafety::Allowed
                                    && !self
                                        .evaluating_permissions
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner())
                                        .contains(&key)
                            })
                    });
                if matches_snapshot {
                    guard.remove(&key)
                } else {
                    None
                }
            };

            let Some(claimed_summary) = claimed_pending else {
                // Drop `permit` without sending — another caller already resolved or replaced it.
                drop(permit);
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "already_resolved".into(),
                });
                continue;
            };

            let rpc_id_json = self
                .pending_permission_routes
                .read()
                .await
                .get(&key)
                .map(|(r, _)| r.clone())
                .unwrap_or_else(|| "null".to_string());
            let intent_rec = DeliveredPermissionRecord {
                agent_id: agent_id.clone(),
                request_id: perm_id.clone(),
                decision: timeline_decision.clone(),
                shim_generation_id: shim_gen_id.clone(),
                source_shim_seq: 0,
                provider_rpc_id_json: rpc_id_json.clone(),
                state: "pending_delivery".to_string(),
            };
            if is_real_driver
                && let Err(j_err) = self.write_permission_delivery_journal(&intent_rec)
            {
                drop(permit);
                self.pending_permissions
                    .write()
                    .await
                    .insert(key, claimed_summary);
                tracing::warn!(
                    agent_id = %agent_id,
                    permission_request_id = %perm_id,
                    %j_err,
                    "Batch permission pre-send delivery intent journal failed; skipping without writing to peer"
                );
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "journal_write_failed".into(),
                });
                continue;
            }

            let receipt_rx = if is_real_driver {
                let (receipt, rx) = orbit_providers::driver::PermissionDeliveryReceipt::new();
                permit.send(DriverCommand::ResolvePermission {
                    request_id: perm_id.clone(),
                    decision: resolved_wire_decision,
                    delivery_receipt: Some(receipt),
                });
                Some(rx)
            } else {
                permit.send(DriverCommand::ResolvePermission {
                    request_id: perm_id.clone(),
                    decision: resolved_wire_decision,
                    delivery_receipt: None,
                });
                None
            };
            if let Some(rx) = receipt_rx
                && let Err(err_msg) = await_permission_delivery_receipt(rx).await
            {
                if Self::is_confirmed_unsent_permission_error(&err_msg) {
                    self.remove_permission_delivery_journal(&agent_id, &perm_id);
                }
                self.pending_permissions
                    .write()
                    .await
                    .insert(key, claimed_summary);
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "delivery_failed".into(),
                });
                continue;
            }
            let delivered_rec = DeliveredPermissionRecord {
                agent_id: agent_id.clone(),
                request_id: perm_id.clone(),
                decision: timeline_decision,
                shim_generation_id: shim_gen_id,
                source_shim_seq: 0,
                provider_rpc_id_json: rpc_id_json,
                state: "delivered".to_string(),
            };
            self.delivered_permission_decisions
                .write()
                .await
                .insert(key, delivered_rec.clone());
            if let Err(j_err) = self.write_permission_delivery_journal(&delivered_rec) {
                tracing::warn!(
                    agent_id = %agent_id,
                    permission_request_id = %perm_id,
                    %j_err,
                    "Batch permission delivered to peer but updating delivery journal failed; attempting local SQLite commit"
                );
            }
            if let Err(err) = self
                .commit_delivered_permission_record(&delivered_rec)
                .await
            {
                tracing::warn!(
                    agent_id = %agent_id,
                    permission_request_id = %perm_id,
                    %err,
                    "Batch permission delivered to peer but local SQLite commit failed; preserved in delivery journal"
                );
                skipped_reasons.push(orbit_protocol::BatchPermissionSkipReason {
                    agent_id,
                    permission_request_id: perm_id,
                    reason: "local_commit_failed".into(),
                });
                continue;
            }
            resolved_count += 1;
        }

        let skipped_count = skipped_reasons.len();
        Ok(orbit_protocol::ResolvePermissionsBatchResult {
            resolved_count,
            skipped_count,
            skipped_reasons,
        })
    }

    pub async fn evaluate_claude_pre_tool_use(
        &self,
        agent_id: &str,
        tool_name: &str,
        tool_input: &serde_json::Value,
        _tool_use_id: Option<&str>,
    ) -> Option<String> {
        let aid = agent_id.to_string();
        let ag = self
            .try_store(move |s| s.get_agent(&aid))
            .await
            .ok()
            .flatten()?;
        let detail = orbit_providers::claude::map_claude_tool_detail(tool_name, tool_input, None);
        let title = format!("Claude wants to use {tool_name}");
        let (primary_tool, hook_targets) = crate::hooks::tool_detail_hook_targets(&detail, &title);
        let (_, target_summary) = crate::guardian::summarize_tool_request(&detail, &title);
        let hook_cwd = PathBuf::from(&ag.cwd);
        let pre_payload = serde_json::json!({
            "event": "pre_tool_use",
            "agent_id": agent_id,
            "workspace_id": &ag.workspace_id,
            "cwd": &ag.cwd,
            "provider": ag.provider.slug(),
            "title": &title,
            "tool_name": &primary_tool,
            "tool_detail": &detail,
            "tool_input": crate::hooks::tool_detail_input_value(&detail),
            "target_summary": &target_summary,
            "is_plan_approval": false,
        });
        let pre_outcome = self
            .hooks
            .dispatch_event_with_targets(
                orbit_protocol::HookEventKind::PreToolUse,
                Some(hook_cwd.as_path()),
                &hook_targets,
                pre_payload,
            )
            .await;
        let unsupported_input_rewrite = pre_outcome.decision != orbit_protocol::HookDecision::Block
            && pre_outcome.updated_input.is_some();
        if pre_outcome.decision == orbit_protocol::HookDecision::Block || unsupported_input_rewrite
        {
            let hook_name = pre_outcome
                .blocking_hook_name
                .as_deref()
                .or_else(|| pre_outcome.records.last().map(|r| r.hook_name.as_str()))
                .unwrap_or("lifecycle hook");
            let reason = if unsupported_input_rewrite {
                "PreToolUse updated_input is not supported for this provider tool (fail-closed)"
            } else {
                pre_outcome
                    .reason
                    .as_deref()
                    .unwrap_or("blocked by PreToolUse hook")
            };
            let notice = TimelinePayload::Notice {
                level: "warning".into(),
                message: format!(
                    "PreToolUse hook `{hook_name}` blocked `{primary_tool}` ({target_summary}): {reason}"
                ),
            };
            let aid_n = agent_id.to_string();
            if let Ok(Ok((saved_ev, true))) = self
                .with_store(move |s| s.append_timeline_event_deduped(&aid_n, 1, None, notice))
                .await
            {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
            }
            return Some(format!("PreToolUse hook `{hook_name}` blocked: {reason}"));
        }

        // Remember recent allowed PreToolUse so an immediate follow-up `can_use_tool` does not double-fire.
        {
            let mut guard = self.pre_tool_hook_evaluated.write().await;
            guard.retain(|_, ts| ts.elapsed() < std::time::Duration::from_secs(5));
            while guard.len() >= 256 {
                if let Some(oldest_key) = guard
                    .iter()
                    .min_by_key(|(_, ts)| *ts)
                    .map(|(k, _)| k.clone())
                {
                    guard.remove(&oldest_key);
                } else {
                    break;
                }
            }
            guard.insert(
                (
                    agent_id.to_string(),
                    primary_tool.clone(),
                    target_summary.clone(),
                ),
                std::time::Instant::now(),
            );
        }

        // Evaluate Orbit PermissionRules Deny rules even on Claude built-in auto-allowed tools (e.g. `echo`, `ls`).
        let cwd_rules = ag.cwd.clone();
        let rules = match self
            .try_store(move |s| s.list_permission_rules(Some(&cwd_rules)))
            .await
        {
            Ok(r) => r,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    error = %err,
                    "Permission rules store unavailable during internal PreToolUse check"
                );
                return Some("Permission rules store unavailable (fail-closed)".to_string());
            }
        };
        if let Some(matched) = crate::permission_rules::evaluate_permission_rules(
            &rules,
            &crate::permission_rules::PermissionRuleEvalContext {
                project_cwd: &ag.cwd,
                provider: ag.provider,
                title: &title,
                detail: &detail,
                has_plan_approval: false,
            },
        ) && matches!(
            matched.rule.decision,
            orbit_protocol::PermissionRuleDecision::Deny
        ) {
            let matched_at = Utc::now();
            let decided_at_ms = u64::try_from(matched_at.timestamp_millis()).unwrap_or(0);
            let pre_req_id = format!("pre_{}", &Uuid::new_v4().simple().to_string()[..12]);
            let notice = TimelinePayload::Notice {
                level: "warning".into(),
                message: format!(
                    "Permission rule denied (`{}`): {target_summary}",
                    matched.rule.pattern
                ),
            };
            let rule_id_s = matched.rule.id.clone();
            let aid_s = agent_id.to_string();
            let host_id_s = self.host_id.clone();
            let audit_payload = serde_json::json!({
                "request_id": &pre_req_id,
                "agent_title": &ag.title,
                "summary": &target_summary,
                "risk_level": "high",
                "classifier_tier": "deterministic",
                "reason": &matched.reason,
            });
            let saved_ev_opt = self
                .with_store(move |s| {
                    let _ = s.record_permission_rule_match(&rule_id_s, matched_at);
                    let _ = s.append_audit_event_with_host(
                        orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                        "deny",
                        "permission_rule",
                        Some(host_id_s.as_str()),
                        Some(aid_s.as_str()),
                        "applied",
                        &audit_payload,
                    );
                    match s.append_timeline_event_deduped(&aid_s, 1, None, notice) {
                        Ok((ev, true)) => Some(ev),
                        _ => None,
                    }
                })
                .await
                .ok()
                .flatten();
            self.guardian
                .record_audit_entry(orbit_protocol::GuardianAuditEntry {
                    id: format!("pr_{}", &Uuid::new_v4().simple().to_string()[..12]),
                    agent_id: agent_id.to_string(),
                    request_id: pre_req_id,
                    tool_name: primary_tool,
                    target_summary: target_summary.clone(),
                    assessment: orbit_protocol::GuardianAssessment {
                        risk_level: orbit_protocol::GuardianRiskLevel::High,
                        decision: orbit_protocol::GuardianDecision::AutoDeny,
                        confidence: 1.0,
                        classifier_tier: "deterministic".into(),
                        reason: matched.reason.clone(),
                        signals: vec![
                            "permission_rule".into(),
                            matched.rule.scope_kind.as_str().into(),
                            matched.rule.source.as_str().into(),
                        ],
                        latency_ms: 0,
                    },
                    decided_at_ms,
                })
                .await;
            if let Some(saved_ev) = saved_ev_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
            }
            return Some(format!(
                "Blocked by Orbit permission rule `{}` ({})",
                matched.rule.pattern, matched.reason
            ));
        }

        None
    }

    /// Commits SQLite state for any confirmed `"delivered"` plan approval journals BEFORE the
    /// startup orphan-permission sweep runs, and returns the set of `(agent_id, request_id)` pairs
    /// backed by confirmed deliveries so orphan cleanup NEVER cancels a provider-confirmed
    /// approval even if the pre-sweep SQLite commit suffers a transient failure.
    pub(super) async fn flush_delivered_plan_approval_sqlite_before_sweep(
        &self,
    ) -> std::collections::HashSet<(String, String)> {
        let mut protected = std::collections::HashSet::new();
        let entries = self.list_disk_plan_approval_journal(None);
        for rec in entries {
            if rec.state != "delivered" && rec.state != "sqlite_committed" {
                continue;
            }
            let key = (rec.agent_id.clone(), rec.request_id.clone());
            protected.insert(key.clone());
            if rec.state != "delivered" {
                self.delivered_plan_approvals
                    .write()
                    .await
                    .entry(key)
                    .or_insert(rec);
                continue;
            }
            #[cfg(test)]
            if self
                .fail_pre_sweep_plan_flush_once
                .swap(false, Ordering::AcqRel)
            {
                tracing::warn!(
                    agent_id = %rec.agent_id,
                    request_id = %rec.request_id,
                    "Simulated transient pre-sweep SQLite flush failure; keeping approval protected from orphan cancellation"
                );
                self.delivered_plan_approvals.write().await.insert(key, rec);
                continue;
            }
            let is_approve_build = matches!(
                rec.action,
                orbit_protocol::PlanApprovalAction::ApproveAndBuild
            );
            let aid = rec.agent_id.clone();
            let rid = rec.request_id.clone();
            let decision_str = rec.action.as_decision_str().to_string();
            let target_mode_opt = is_approve_build.then(|| rec.effective_target_mode.clone());
            match self
                .try_store(move |s| {
                    s.commit_plan_approval_atomic(
                        &aid,
                        &rid,
                        &decision_str,
                        target_mode_opt.as_ref(),
                        false,
                        false,
                    )
                })
                .await
            {
                Ok(orbit_store::PlanApprovalCommitOutcome::Committed { .. })
                | Ok(orbit_store::PlanApprovalCommitOutcome::AlreadyCommitted) => {
                    let mut committed_rec = rec.clone();
                    committed_rec.state = "sqlite_committed".to_string();
                    if let Err(j_err) = self.write_plan_approval_journal(&committed_rec) {
                        tracing::warn!(
                            agent_id = %rec.agent_id,
                            request_id = %rec.request_id,
                            error = %j_err,
                            "Failed to checkpoint sqlite_committed plan approval journal before startup sweep"
                        );
                    }
                    self.delivered_plan_approvals
                        .write()
                        .await
                        .insert(key, committed_rec);
                }
                Ok(orbit_store::PlanApprovalCommitOutcome::Conflict(stored)) => {
                    tracing::warn!(
                        agent_id = %rec.agent_id,
                        request_id = %rec.request_id,
                        stored_decision = %stored,
                        "Plan approval journal conflicted with persisted resolution during startup flush; removing stale journal"
                    );
                    protected.remove(&key);
                    self.delivered_plan_approvals.write().await.remove(&key);
                    self.remove_plan_approval_journal(&rec.agent_id, &rec.request_id);
                }
                Err(err) => {
                    tracing::warn!(
                        agent_id = %rec.agent_id,
                        request_id = %rec.request_id,
                        error = %err,
                        "Failed to flush delivered plan approval SQLite commit before startup sweep; protecting gate from orphan cancellation"
                    );
                    self.delivered_plan_approvals.write().await.insert(key, rec);
                }
            }
        }
        protected
    }

    /// Automatically claims and finalizes any durable `"delivered"`, `"sqlite_committed"`, or
    /// SQLite-confirmed `"pending_delivery"` plan approval journals left behind by a restart or
    /// transient follow-up/checkpoint failure so approved builds resume without manual resubmission.
    pub(super) async fn replay_plan_approval_journals(self: &Arc<Self>, agent_id: Option<&str>) {
        let entries = self.list_disk_plan_approval_journal(agent_id);
        for mut rec in entries {
            let key = (rec.agent_id.clone(), rec.request_id.clone());
            if rec.state == "pending_delivery" {
                let aid_q = rec.agent_id.clone();
                let rid_q = rec.request_id.clone();
                let stored = self
                    .try_store(move |s| s.get_resolved_permission_decision(&aid_q, &rid_q))
                    .await
                    .ok()
                    .flatten();
                match stored {
                    Some(stored_dec)
                        if stored_dec.eq_ignore_ascii_case(rec.action.as_decision_str()) =>
                    {
                        rec.state = "sqlite_committed".to_string();
                        if let Err(j_err) = self.write_plan_approval_journal(&rec) {
                            tracing::warn!(
                                agent_id = %rec.agent_id,
                                request_id = %rec.request_id,
                                error = %j_err,
                                "Failed to checkpoint reconciled pending_delivery plan approval journal"
                            );
                        }
                    }
                    Some(stored_dec) => {
                        tracing::warn!(
                            agent_id = %rec.agent_id,
                            request_id = %rec.request_id,
                            stored_decision = %stored_dec,
                            "Removing stale pending_delivery plan approval journal superseded by conflicting resolution"
                        );
                        self.remove_plan_approval_journal(&rec.agent_id, &rec.request_id);
                        continue;
                    }
                    None => continue,
                }
            } else if rec.state != "delivered" && rec.state != "sqlite_committed" {
                continue;
            }
            {
                let mut in_flight = self.in_flight_plan_approvals.write().await;
                if in_flight.contains_key(&key) {
                    continue;
                }
                in_flight.insert(key.clone(), ());
            }
            self.delivered_plan_approvals
                .write()
                .await
                .entry(key.clone())
                .or_insert_with(|| rec.clone());
            if let Err(err) = self.commit_delivered_plan_approval(&rec).await {
                tracing::warn!(
                    agent_id = %rec.agent_id,
                    request_id = %rec.request_id,
                    error = %err,
                    "Deferred plan-approval journal replay failed; durable record retained for retry"
                );
            }
            self.in_flight_plan_approvals.write().await.remove(&key);
        }
    }

    pub(super) async fn commit_delivered_plan_approval(
        self: &Arc<Self>,
        rec: &DeliveredPlanApprovalRecord,
    ) -> anyhow::Result<()> {
        let key = (rec.agent_id.clone(), rec.request_id.clone());
        let is_approve_build = matches!(
            rec.action,
            orbit_protocol::PlanApprovalAction::ApproveAndBuild
        );

        if rec.state != "sqlite_committed" {
            let no_pending = !self.has_pending_human_gates(&rec.agent_id).await;
            let aid_after = rec.agent_id.clone();
            let rid_after = rec.request_id.clone();
            let decision_str = rec.action.as_decision_str().to_string();
            let target_mode_opt = is_approve_build.then(|| rec.effective_target_mode.clone());
            let driver_is_live = rec.driver_is_live;

            let outcome = self
                .try_store(move |s| {
                    s.commit_plan_approval_atomic(
                        &aid_after,
                        &rid_after,
                        &decision_str,
                        target_mode_opt.as_ref(),
                        no_pending,
                        !driver_is_live,
                    )
                })
                .await?;

            match outcome {
                orbit_store::PlanApprovalCommitOutcome::Conflict(stored) => {
                    self.delivered_plan_approvals.write().await.remove(&key);
                    self.remove_plan_approval_journal(&rec.agent_id, &rec.request_id);
                    anyhow::bail!(
                        "plan approval `{}` was already resolved as `{stored}` (cannot apply `{}`)",
                        rec.request_id,
                        rec.action.as_decision_str()
                    );
                }
                orbit_store::PlanApprovalCommitOutcome::Committed {
                    pre_updated,
                    resolved_event,
                    post_updated,
                } => {
                    // Advance durable state to `sqlite_committed` BEFORE sending any follow-up
                    // prompt; propagate checkpoint errors so callers never observe silent drift.
                    let mut committed_rec = rec.clone();
                    committed_rec.state = "sqlite_committed".to_string();
                    self.write_plan_approval_journal(&committed_rec)?;
                    self.delivered_plan_approvals
                        .write()
                        .await
                        .insert(key.clone(), committed_rec);

                    if let Some(updated) = pre_updated {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::AgentUpdated(updated));
                    }
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(resolved_event.into()));
                    if is_approve_build {
                        let aid_clr = rec.agent_id.clone();
                        let cleared = self
                            .try_store(move |s| {
                                s.set_agent_pre_plan_state(&aid_clr, None, Some(false))
                            })
                            .await
                            .ok()
                            .flatten();
                        if let Some(updated) = cleared.or(post_updated) {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(updated));
                        }
                    } else if let Some(updated) = post_updated {
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::AgentUpdated(updated));
                    }
                }
                orbit_store::PlanApprovalCommitOutcome::AlreadyCommitted => {
                    // Prior commit with the same decision already persisted; preserve any later
                    // mode downgrade and advance checkpoint to resume only the idempotent follow-up.
                    let mut committed_rec = rec.clone();
                    committed_rec.state = "sqlite_committed".to_string();
                    self.write_plan_approval_journal(&committed_rec)?;
                    self.delivered_plan_approvals
                        .write()
                        .await
                        .insert(key.clone(), committed_rec);
                }
            }
        }

        if let Some(followup) = crate::plan_approval::decide_plan_followup(
            rec.provider,
            Some(&rec.pending),
            &rec.request_id,
            rec.action,
            rec.effective_edited.as_deref(),
            rec.feedback.as_deref(),
            rec.driver_is_live,
        ) {
            self.send_prompt_with_options_with_human_flag(
                &rec.agent_id,
                followup.wire_prompt,
                Some(followup.display_prompt),
                Vec::new(),
                followup.behavior,
                Some(rec.followup_message_id.clone()),
                false,
            )
            .await?;
        }

        // Remove the durable record ONLY after both SQLite commit AND any required follow-up succeed.
        self.delivered_plan_approvals.write().await.remove(&key);
        self.remove_plan_approval_journal(&rec.agent_id, &rec.request_id);
        Ok(())
    }

    async fn rollback_plan_approval_claim(
        &self,
        agent_id: &str,
        key: (String, String),
        pending: PendingPermissionSummary,
        saved_pre_plan: Option<SessionMode>,
        remove_journal: bool,
    ) {
        if remove_journal {
            self.remove_plan_approval_journal(agent_id, &key.1);
        }
        if let Some(prev) = saved_pre_plan {
            self.slots.with_state_mut(agent_id, |st| {
                st.pre_plan_mode = Some(prev);
            });
        }
        self.pending_permissions
            .write()
            .await
            .insert(key.clone(), pending);
        self.in_flight_plan_approvals.write().await.remove(&key);
    }

    pub async fn resolve_plan_approval(
        self: &Arc<Self>,
        agent_id: &str,
        request_id: String,
        action: orbit_protocol::PlanApprovalAction,
        edited_plan_markdown: Option<String>,
        feedback: Option<String>,
        target_mode: Option<SessionMode>,
    ) -> anyhow::Result<()> {
        let key = (agent_id.to_string(), request_id.clone());
        // 1. Atomically acquire single-flight ownership of `key` BEFORE inspecting disk/memory
        //    state or dispatching so concurrent retries never double-finalize or deadlock.
        {
            let mut in_flight = self.in_flight_plan_approvals.write().await;
            if in_flight.contains_key(&key) {
                anyhow::bail!(
                    "plan approval `{request_id}` is already awaiting provider acknowledgement; wait for settlement before retrying"
                );
            }
            in_flight.insert(key.clone(), ());
        }
        // 2. Check durable/in-memory delivery records in a separate scope (dropping read lock
        //    strictly before awaiting `commit_delivered_plan_approval`).
        let existing_record = {
            let mem = self.delivered_plan_approvals.read().await;
            mem.get(&key).cloned()
        }
        .or_else(|| self.load_plan_approval_journal_entry(agent_id, &request_id));
        if let Some(mut existing) = existing_record {
            if existing.state == "delivered" || existing.state == "sqlite_committed" {
                if existing.action != action {
                    self.in_flight_plan_approvals.write().await.remove(&key);
                    anyhow::bail!(
                        "plan approval `{request_id}` was already delivered to the provider with `{:?}`; cannot re-apply `{action:?}`",
                        existing.action
                    );
                }
                let res = Box::pin(self.commit_delivered_plan_approval(&existing)).await;
                self.in_flight_plan_approvals.write().await.remove(&key);
                return res;
            }
            // Pre-restart `"pending_delivery"` intent: compare SQLite against the journal FIRST
            // so a conflicting caller action NEVER deletes a valid committed build follow-up.
            let aid_q = agent_id.to_string();
            let rid_q = request_id.clone();
            let already_resolved = self
                .try_store(move |s| s.get_resolved_permission_decision(&aid_q, &rid_q))
                .await
                .ok()
                .flatten();
            if let Some(stored_dec) = already_resolved {
                if stored_dec.eq_ignore_ascii_case(existing.action.as_decision_str()) {
                    // SQLite and journal agree: preserve the recorded approval/follow-up.
                    if existing.action != action {
                        self.in_flight_plan_approvals.write().await.remove(&key);
                        anyhow::bail!(
                            "plan approval `{request_id}` was already resolved as `{stored_dec}`; cannot apply `{}`",
                            action.as_decision_str()
                        );
                    }
                    existing.state = "sqlite_committed".to_string();
                    if let Err(j_err) = self.write_plan_approval_journal(&existing) {
                        self.in_flight_plan_approvals.write().await.remove(&key);
                        return Err(j_err);
                    }
                    let res = Box::pin(self.commit_delivered_plan_approval(&existing)).await;
                    self.in_flight_plan_approvals.write().await.remove(&key);
                    return res;
                }
                // SQLite disagrees with journal (e.g., `"cancelled"` on restart vs `"approved"`):
                // remove the stale journal without touching mode or sending a follow-up.
                self.remove_plan_approval_journal(agent_id, &request_id);
                self.delivered_plan_approvals.write().await.remove(&key);
                self.in_flight_plan_approvals.write().await.remove(&key);
                anyhow::bail!(
                    "plan approval `{request_id}` was already resolved as `{stored_dec}` (cannot apply `{}`)",
                    action.as_decision_str()
                );
            }
            self.in_flight_plan_approvals.write().await.remove(&key);
            anyhow::bail!(
                "plan approval `{request_id}` has an unresolved pre-restart delivery intent; inspect agent status before retrying"
            );
        }

        // Atomically verify & single-claim the pending plan approval gate so concurrent or stale
        // calls cannot execute a build/mode transition twice and non-plan permissions are untouched.
        let pending_res: anyhow::Result<PendingPermissionSummary> = async {
            let mut guard = self.pending_permissions.write().await;
            if self
                .evaluating_permissions
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .contains(&key)
            {
                anyhow::bail!(
                    "permission `{request_id}` is currently being evaluated by PreToolUse / Guardian and cannot be resolved yet"
                );
            }
            match guard.get(&key) {
                None => {
                    anyhow::bail!("no pending plan approval `{request_id}` for agent `{agent_id}`");
                }
                Some(p) if p.plan_approval.is_none() => {
                    anyhow::bail!(
                        "pending permission `{request_id}` for agent `{agent_id}` is not a plan approval gate"
                    );
                }
                Some(_) => match guard.remove(&key) {
                    Some(claimed) => Ok(claimed),
                    None => {
                        anyhow::bail!(
                            "no pending plan approval `{request_id}` for agent `{agent_id}`"
                        );
                    }
                },
            }
        }
        .await;
        let pending = match pending_res {
            Ok(p) => p,
            Err(e) => {
                self.in_flight_plan_approvals.write().await.remove(&key);
                return Err(e);
            }
        };

        let Some(plan) = pending.plan_approval.clone() else {
            self.rollback_plan_approval_claim(agent_id, key, pending, None, false)
                .await;
            anyhow::bail!(
                "pending permission `{request_id}` for agent `{agent_id}` is not a plan approval gate"
            );
        };

        let aid_plan = agent_id.to_string();
        let agent = match self.try_store(move |s| s.get_agent(&aid_plan)).await {
            Ok(Some(ag)) => ag,
            Ok(None) => {
                self.rollback_plan_approval_claim(agent_id, key, pending, None, false)
                    .await;
                anyhow::bail!("agent `{agent_id}` not found");
            }
            Err(e) => {
                self.rollback_plan_approval_claim(agent_id, key, pending, None, false)
                    .await;
                return Err(e);
            }
        };

        let saved_pre_plan =
            if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
                self.slots
                    .with_existing_state_mut(agent_id, |st| st.pre_plan_mode.take())
                    .flatten()
                    .or_else(|| {
                        agent
                            .labels
                            .get(orbit_protocol::LABEL_PRE_PLAN_MODE)
                            .and_then(|raw| serde_json::from_str::<SessionMode>(raw).ok())
                    })
                    .filter(|m| !matches!(m, SessionMode::Plan))
            } else {
                None
            };
        let account_default_mode = self
            .orch_config
            .read()
            .await
            .default_session_mode
            .clone()
            .filter(|m| !matches!(m, SessionMode::Plan));
        let effective_target_mode = target_mode
            .or_else(|| saved_pre_plan.clone())
            .or(account_default_mode)
            .unwrap_or(SessionMode::Default);
        let effective_edited = edited_plan_markdown
            .filter(|edited| orbit_protocol::is_plan_edited(&plan.plan_markdown, Some(edited)));

        // Reserve a delivery permit on the live driver channel BEFORE mutating disk or mode so
        // driver send failure (including a dying `live_agents` entry whose `cmd_tx` just closed)
        // never leaves mode mutated or silently consumes the pending gate.
        let live_opt = self
            .live_agents
            .read()
            .await
            .get(agent_id)
            .map(|e| (e.cmd_tx.clone(), e.evt_tx.is_some()));
        let driver_is_live = live_opt.is_some();
        let (driver_permit, is_real_driver) = if let Some((ref tx, is_real)) = live_opt {
            match tx.reserve().await {
                Ok(permit) => (Some(permit), is_real),
                Err(_) => {
                    self.rollback_plan_approval_claim(
                        agent_id,
                        key,
                        pending,
                        saved_pre_plan,
                        false,
                    )
                    .await;
                    anyhow::bail!("agent session not active");
                }
            }
        } else {
            (None, false)
        };

        if matches!(action, orbit_protocol::PlanApprovalAction::ApproveAndBuild) {
            // Sole plan-file write owner: ONLY persist back to disk when `plan_file_backed`
            // verified that `plan_file_path` is the exact file loaded into the card, and surface
            // any persistence failure cleanly before mutating mode or releasing the gate.
            if let Some(ref edited) = effective_edited
                && plan.plan_file_backed
                && let Some(ref fp) = plan.plan_file_path
            {
                let extra_plan_roots = self
                    .extra_plan_roots_for_agent(agent.provider, agent.account_slot_id())
                    .await;
                match orbit_providers::plan_approval::write_edited_plan_file_safe_with_extra_roots(
                    fp,
                    Path::new(&agent.cwd),
                    edited,
                    &extra_plan_roots,
                ) {
                    Ok(true) => {}
                    Ok(false) => {
                        drop(driver_permit);
                        self.rollback_plan_approval_claim(
                            agent_id,
                            key,
                            pending,
                            saved_pre_plan,
                            false,
                        )
                        .await;
                        anyhow::bail!(
                            "cannot save edited plan: `{fp}` is outside verified plan roots"
                        );
                    }
                    Err(err_msg) => {
                        drop(driver_permit);
                        self.rollback_plan_approval_claim(
                            agent_id,
                            key,
                            pending,
                            saved_pre_plan,
                            false,
                        )
                        .await;
                        anyhow::bail!("{err_msg}");
                    }
                }
            }
        }

        let mut delivered_rec = DeliveredPlanApprovalRecord {
            agent_id: agent_id.to_string(),
            request_id: request_id.clone(),
            provider: agent.provider,
            pending: pending.clone(),
            action,
            effective_target_mode: effective_target_mode.clone(),
            effective_edited: effective_edited.clone(),
            feedback: feedback.clone(),
            driver_is_live,
            state: "pending_delivery".to_string(),
            followup_message_id: format!("plan_followup_{request_id}"),
        };

        // Persist durable `"pending_delivery"` intent BEFORE dispatching to a live real driver so
        // a daemon crash/restart after provider acceptance never loses delivery state.
        if driver_permit.is_some()
            && is_real_driver
            && let Err(j_err) = self.write_plan_approval_journal(&delivered_rec)
        {
            drop(driver_permit);
            self.rollback_plan_approval_claim(agent_id, key, pending, saved_pre_plan, false)
                .await;
            anyhow::bail!(
                "failed to persist pre-send plan approval delivery intent for `{request_id}`: {j_err}"
            );
        }

        // Dispatch to live driver and await driver acknowledgement BEFORE committing the new
        // mode or `PermissionResolved` in SQLite so an unsupported/failed provider mode switch
        // leaves both driver and daemon consistently in Plan with the gate still pending.
        let plan_receipt_rx = if let Some(permit) = driver_permit {
            if is_real_driver {
                let (receipt, rx) = orbit_providers::driver::PermissionDeliveryReceipt::new();
                permit.send(DriverCommand::ResolvePlanApproval {
                    request_id: request_id.clone(),
                    action,
                    edited_plan_markdown: effective_edited.clone(),
                    feedback: feedback.clone(),
                    target_mode: effective_target_mode.clone(),
                    delivery_receipt: Some(receipt),
                });
                Some(rx)
            } else {
                permit.send(DriverCommand::ResolvePlanApproval {
                    request_id: request_id.clone(),
                    action,
                    edited_plan_markdown: effective_edited.clone(),
                    feedback: feedback.clone(),
                    target_mode: effective_target_mode.clone(),
                    delivery_receipt: None,
                });
                None
            }
        } else {
            None
        };

        if let Some(mut rx) = plan_receipt_rx {
            match tokio::time::timeout(Duration::from_secs(10), &mut rx).await {
                Ok(Ok(Ok(()))) => {
                    delivered_rec.state = "delivered".to_string();
                    if let Err(j_err) = self.write_plan_approval_journal(&delivered_rec) {
                        self.delivered_plan_approvals
                            .write()
                            .await
                            .insert(key.clone(), delivered_rec);
                        self.in_flight_plan_approvals.write().await.remove(&key);
                        return Err(j_err);
                    }
                    self.delivered_plan_approvals
                        .write()
                        .await
                        .insert(key.clone(), delivered_rec.clone());
                }
                Ok(Ok(Err(msg))) => {
                    // Confirmed non-delivery: driver retained/re-inserted the pending gate and
                    // did NOT change native mode or release the provider. Safe to restore state.
                    self.rollback_plan_approval_claim(agent_id, key, pending, saved_pre_plan, true)
                        .await;
                    anyhow::bail!("{msg}");
                }
                Ok(Err(_)) => {
                    // Driver dropped the receipt channel (exited/disconnected while in flight or
                    // after native mode already switched): leave durable `pending_delivery` record
                    // on disk and do NOT reopen the gate as retryable.
                    self.in_flight_plan_approvals.write().await.remove(&key);
                    anyhow::bail!(
                        "plan approval `{request_id}` outcome is indeterminate (driver disconnected before acknowledging)"
                    );
                }
                Err(_) => {
                    // Timed out while the driver still owns the in-flight mode switch. Keep `key`
                    // in `in_flight_plan_approvals` and keep the durable `"pending_delivery"`
                    // journal on disk; reconcile asynchronously when the driver finally settles.
                    let orch_bg = Arc::clone(self);
                    let key_bg = key.clone();
                    let aid_bg = agent_id.to_string();
                    let rid_bg = request_id.clone();
                    tokio::spawn(async move {
                        match rx.await {
                            Ok(Ok(())) => {
                                delivered_rec.state = "delivered".to_string();
                                if let Err(j_err) =
                                    orch_bg.write_plan_approval_journal(&delivered_rec)
                                {
                                    tracing::warn!(
                                        agent_id = %aid_bg,
                                        request_id = %rid_bg,
                                        error = %j_err,
                                        "Failed to checkpoint late-delivered plan approval journal; retaining in memory for recovery"
                                    );
                                }
                                orch_bg
                                    .delivered_plan_approvals
                                    .write()
                                    .await
                                    .insert(key_bg.clone(), delivered_rec.clone());
                                if let Err(commit_err) =
                                    orch_bg.commit_delivered_plan_approval(&delivered_rec).await
                                {
                                    tracing::warn!(
                                        agent_id = %aid_bg,
                                        request_id = %rid_bg,
                                        error = %commit_err,
                                        "Late plan-approval commit/follow-up failed; durable record retained for retry or startup reconciliation"
                                    );
                                }
                                orch_bg
                                    .in_flight_plan_approvals
                                    .write()
                                    .await
                                    .remove(&key_bg);
                            }
                            Ok(Err(_)) => {
                                orch_bg
                                    .rollback_plan_approval_claim(
                                        &aid_bg,
                                        key_bg,
                                        pending,
                                        saved_pre_plan,
                                        true,
                                    )
                                    .await;
                                let snapshot = orch_bg.list_pending_permissions(None).await;
                                let _ = orch_bg
                                    .broadcast_tx
                                    .send(DaemonBroadcast::PendingPermissionsChanged(snapshot));
                            }
                            Err(_) => {
                                // Leave durable `pending_delivery` journal on disk.
                                orch_bg
                                    .in_flight_plan_approvals
                                    .write()
                                    .await
                                    .remove(&key_bg);
                            }
                        }
                    });
                    anyhow::bail!(
                        "timed out awaiting plan approval driver acknowledgement; awaiting settlement before retry"
                    );
                }
            }
        } else {
            delivered_rec.state = "delivered".to_string();
            if let Err(j_err) = self.write_plan_approval_journal(&delivered_rec) {
                self.delivered_plan_approvals
                    .write()
                    .await
                    .insert(key.clone(), delivered_rec);
                self.in_flight_plan_approvals.write().await.remove(&key);
                return Err(j_err);
            }
            self.delivered_plan_approvals
                .write()
                .await
                .insert(key.clone(), delivered_rec.clone());
        }

        let commit_res = Box::pin(self.commit_delivered_plan_approval(&delivered_rec)).await;
        self.in_flight_plan_approvals.write().await.remove(&key);
        commit_res
    }

    pub async fn answer_question(
        &self,
        agent_id: &str,
        request_id: String,
        answers: Vec<Vec<String>>,
    ) -> anyhow::Result<()> {
        self.pending_permissions
            .write()
            .await
            .remove(&(agent_id.to_string(), request_id.clone()));
        if let Some(tx) = self.live_agent_tx(agent_id).await {
            tx.send(DriverCommand::AnswerQuestion {
                request_id: request_id.clone(),
                answers: answers.clone(),
            })
            .await
            .map_err(|_| anyhow::anyhow!("agent session not active"))?;

            Self::remove_pending_request(&self.pending_questions, agent_id, &request_id).await;

            let clear_attn = !self.has_pending_human_gates(agent_id).await;
            let aid_q = agent_id.to_string();
            if let Ok((ev_opt, updated_opt)) = self
                .with_store(move |s| {
                    let ev = s
                        .append_timeline_event(
                            &aid_q,
                            1,
                            None,
                            TimelinePayload::QuestionResolved {
                                request_id,
                                answers,
                            },
                        )
                        .ok();
                    let updated = if clear_attn {
                        Self::clear_permission_attention_in_store(s, &aid_q)
                    } else {
                        None
                    };
                    (ev, updated)
                })
                .await
            {
                if let Some(ev) = ev_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(ev.into()));
                }
                if let Some(updated) = updated_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
        } else {
            Self::remove_pending_request(&self.pending_questions, agent_id, &request_id).await;
            if !self.has_pending_human_gates(agent_id).await {
                let aid_q = agent_id.to_string();
                if let Ok(Some(updated)) = self
                    .with_store(move |s| Self::clear_permission_attention_in_store(s, &aid_q))
                    .await
                {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
        }
        Ok(())
    }

    pub async fn list_pending_permissions(
        &self,
        agent_id: Option<&str>,
    ) -> Vec<PendingPermissionSummary> {
        let guard = self.pending_permissions.read().await;
        let mut out: Vec<PendingPermissionSummary> = guard
            .values()
            .filter(|p| agent_id.is_none_or(|id| p.agent_id == id))
            .cloned()
            .collect();
        out.sort_by_key(|p| p.created_at);
        out
    }

    pub async fn get_pending_permission(
        &self,
        agent_id: &str,
        request_id: &str,
    ) -> Option<PendingPermissionSummary> {
        self.pending_permissions
            .read()
            .await
            .get(&(agent_id.to_string(), request_id.to_string()))
            .cloned()
    }

    /// Attach a non-binding Personal Agent recommendation (`allow` | `deny` + reason) to a pending
    /// permission entry in memory and broadcast the updated snapshot to all connected clients.
    pub async fn recommend_permission(
        &self,
        agent_id: &str,
        request_id: &str,
        decision: String,
        reason: String,
    ) -> anyhow::Result<orbit_protocol::RouterRecommendation> {
        let normalized_decision = decision.trim().to_ascii_lowercase();
        if !matches!(normalized_decision.as_str(), "allow" | "deny") {
            anyhow::bail!("recommendation decision must be `allow` or `deny`");
        }
        let trimmed_reason = reason.trim();
        if trimmed_reason.is_empty() {
            anyhow::bail!("recommendation reason must not be empty");
        }
        let recommendation = orbit_protocol::RouterRecommendation {
            decision: normalized_decision,
            reason: trimmed_reason.to_string(),
            created_at: Utc::now(),
        };
        let key = (agent_id.to_string(), request_id.to_string());
        let snapshot = {
            let mut guard = self.pending_permissions.write().await;
            let Some(entry) = guard.get_mut(&key) else {
                anyhow::bail!("no pending permission `{request_id}` for agent `{agent_id}`");
            };
            entry.router_recommendation = Some(recommendation.clone());
            let mut out: Vec<PendingPermissionSummary> = guard.values().cloned().collect();
            out.sort_by_key(|p| p.created_at);
            out
        };
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::PendingPermissionsChanged(snapshot));
        Ok(recommendation)
    }

    pub async fn has_pending_permissions(&self, agent_id: &str) -> bool {
        self.pending_permissions
            .read()
            .await
            .keys()
            .any(|(aid, _)| aid == agent_id)
    }

    pub fn has_evaluating_permissions(&self, agent_id: &str) -> bool {
        self.evaluating_permissions
            .lock()
            .map(|guard| guard.iter().any(|(aid, _)| aid == agent_id))
            .unwrap_or(false)
    }

    pub async fn has_pending_questions(&self, agent_id: &str) -> bool {
        self.pending_questions
            .read()
            .await
            .get(agent_id)
            .is_some_and(|ids| !ids.is_empty())
    }

    pub async fn has_pending_human_gates(&self, agent_id: &str) -> bool {
        self.has_pending_permissions(agent_id).await
            || self.has_pending_questions(agent_id).await
            || self.has_evaluating_permissions(agent_id)
    }

    #[cfg(test)]
    pub(crate) async fn insert_pending_permission_for_test(
        &self,
        summary: PendingPermissionSummary,
    ) {
        let gate_lock = self.agent_gate_lock(&summary.agent_id).await;
        let _gate_guard = gate_lock.lock().await;
        self.pending_permissions.write().await.insert(
            (summary.agent_id.clone(), summary.request_id.clone()),
            summary,
        );
    }

    // ==================== UNIFIED PERMISSION INGRESS PIPELINE ====================

    /// Unified auto-resolve executor replacing the 5 copy-pasted auto-resolve blocks across
    /// `PreToolUse`, `PermissionRule`, `FullAccess`, `Guardian::AutoAllow`, and `Guardian::AutoDeny`.
    ///
    /// Guarantees:
    /// 1. Records `(agent_id, request_id)` in FIFO [`BoundedKeyRing`] BEFORE dispatching so
    ///    trailing `StatusChanged::AwaitingPermission` never flashes stale permission attention.
    /// 2. Rolls back the ring entry and returns `false` if live driver dispatch fails (fail-closed).
    /// 3. Offloads ALL SQLite mutations (rule match count, audit event, attention clear, timeline
    ///    notice) in ONE non-blocking `with_store` call and broadcasts `TimelineLive`/`AgentUpdated`.
    async fn try_auto_resolve_permission(
        &self,
        agent_id: &str,
        request_id: &str,
        plan: PermissionAutoResolve,
    ) -> bool {
        let resolved_key = (agent_id.to_string(), request_id.to_string());
        self.guardian_auto_resolved_requests
            .write()
            .await
            .insert(resolved_key.clone());

        let dispatched = if let Some(tx) = self.live_agent_tx(agent_id).await {
            tx.send(DriverCommand::ResolvePermission {
                request_id: request_id.to_string(),
                decision: plan.wire_decision,
                delivery_receipt: None,
            })
            .await
            .is_ok()
        } else {
            false
        };

        if !dispatched {
            self.guardian_auto_resolved_requests
                .write()
                .await
                .remove(&resolved_key);
            return false;
        }

        let clear_attn = !self.has_pending_human_gates(agent_id).await;
        let aid_s = agent_id.to_string();
        let host_id_s = self.host_id.clone();
        let rule_match = plan.rule_match;
        let audit = plan.audit;
        let notice = plan.notice;
        if let Ok((saved_ev_opt, updated_opt)) = self
            .with_store(move |s| {
                if let Some((rule_id, matched_at)) = rule_match {
                    let _ = s.record_permission_rule_match(&rule_id, matched_at);
                }
                if let Some(a) = audit {
                    let _ = s.append_audit_event_with_host(
                        orbit_protocol::AUDIT_CATEGORY_PERSONAL_AGENT_DECISION,
                        a.action,
                        a.actor,
                        Some(host_id_s.as_str()),
                        Some(aid_s.as_str()),
                        "applied",
                        &a.details,
                    );
                }
                let updated = if clear_attn {
                    Self::clear_permission_attention_in_store(s, &aid_s)
                } else {
                    None
                };
                let ev = notice.and_then(|n| {
                    match s.append_timeline_event_deduped(&aid_s, 1, None, n) {
                        Ok((ev, true)) => Some(ev),
                        _ => None,
                    }
                });
                (ev, updated)
            })
            .await
        {
            if let Some(saved_ev) = saved_ev_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
            }
            if let Some(updated) = updated_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
        }
        if let Some(entry) = plan.guardian_entry {
            self.guardian.record_audit_entry(entry).await;
        }
        true
    }

    /// Unified ingress handler for `DriverEvent::PermissionRequest`:
    /// PreToolHook -> PermissionRule -> FullAccess fallback -> Guardian -> HumanGate + Router pre-review.
    ///
    /// Returns `Ok(None)` when the request was already resolved, superseded by generation change,
    /// or cleanly auto-resolved; returns `Ok(Some(payload))` when the request must be persisted
    /// onto the agent timeline for human/router review.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn handle_permission_request(
        &self,
        agent_id: &str,
        expected_gen: u64,
        request_id: String,
        title: String,
        detail: ToolCallDetail,
        allowed_decisions: Vec<String>,
        mut plan_approval: Option<orbit_protocol::PlanApprovalPayload>,
        source_shim_gen: &str,
        source_shim_seq: u64,
        resolved_turn_id: Option<&str>,
        strict_persist: bool,
    ) -> anyhow::Result<Option<TimelinePayload>> {
        // R20-03 / R21-03 / R21-04: Skip silently if already resolved so lagged-cursor replays
        // NEVER reopen a pending gate or emit a duplicate `PermissionRequest`.
        let perm_key = (agent_id.to_string(), request_id.clone());
        let already_delivered = self
            .delivered_permission_decisions
            .read()
            .await
            .contains_key(&perm_key);
        let aid_res_chk = agent_id.to_string();
        let rid_res_chk = request_id.clone();
        let already_resolved_in_store = already_delivered
            || self
                .try_store(move |s| s.is_permission_request_resolved(&aid_res_chk, &rid_res_chk))
                .await
                .unwrap_or(false);
        if already_resolved_in_store {
            return Ok(None);
        }

        if let Some(existing_summary) = self
            .pending_permissions
            .read()
            .await
            .get(&perm_key)
            .cloned()
        {
            if let Some((rpc_id_json, routing_json)) = self
                .pending_permission_routes
                .read()
                .await
                .get(&perm_key)
                .cloned()
                && let Ok(summary_json) = serde_json::to_string(&existing_summary)
            {
                let rec = orbit_store::StoredPendingPermissionRequest {
                    agent_id: agent_id.to_string(),
                    request_id: request_id.clone(),
                    shim_generation_id: source_shim_gen.to_string(),
                    source_shim_seq,
                    turn_id: resolved_turn_id.map(ToOwned::to_owned),
                    provider_rpc_id_json: rpc_id_json,
                    provider_routing_json: routing_json,
                    summary_json,
                    created_at: existing_summary.created_at.to_rfc3339(),
                };
                let _ = self
                    .try_store(move |s| s.upsert_pending_permission_request(&rec))
                    .await;
            }
            return Ok(Some(TimelinePayload::PermissionRequest {
                request_id,
                title: existing_summary.title,
                detail: existing_summary.detail,
                allowed_decisions: existing_summary.allowed_decisions,
                guardian_assessment: existing_summary.guardian_assessment,
                plan_approval: existing_summary.plan_approval,
            }));
        }

        // Serialized under `agent_gate_lock` so protective queue flush cannot commit a Steer after
        // this PermissionRequest enters evaluation (R3-03).
        {
            let gate_lock = self.agent_gate_lock(agent_id).await;
            let _gate_guard = gate_lock.lock().await;
            self.evaluating_permissions
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .insert(perm_key.clone());
        }
        let mut eval_guard = EvaluatingPermissionGuard {
            set: Arc::clone(&self.evaluating_permissions),
            key: Some(perm_key.clone()),
        };

        let aid_perm = agent_id.to_string();
        let agent_opt = match self.try_store(move |s| s.get_agent(&aid_perm)).await {
            Ok(ag) => ag,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    error = %err,
                    "Failed to read agent scope during permission ingress; failing closed"
                );
                None
            }
        };

        if plan_approval.is_none() {
            let in_plan_mode = agent_opt
                .as_ref()
                .is_some_and(|ag| matches!(ag.mode, SessionMode::Plan));
            plan_approval = orbit_protocol::extract_plan_approval_from_detail(
                &detail,
                Some(&title),
                in_plan_mode,
            );
        }
        if let (Some(mut plan), Some(ag)) = (plan_approval.take(), agent_opt.as_ref()) {
            let aid_enr = agent_id.to_string();
            let cwd_enr = PathBuf::from(&ag.cwd);
            let extra_plan_roots = self
                .extra_plan_roots_for_agent(ag.provider, ag.account_slot_id())
                .await;
            if let Ok(enriched) = self
                .with_store(move |s| {
                    crate::plan_approval::enrich_plan_approval_from_store_with_extra_roots(
                        s,
                        &aid_enr,
                        &cwd_enr,
                        &extra_plan_roots,
                        &mut plan,
                    );
                    plan
                })
                .await
            {
                plan_approval = Some(enriched);
            }
        }

        let mut guardian_assessment = None;

        // Stage 1: Synchronous PreToolUse lifecycle hook gate (never auto-approves; Block fails closed).
        let (pre_hook_blocked, pre_hook_resolved) = self
            .evaluate_permission_pre_tool_hook(
                agent_id,
                expected_gen,
                &request_id,
                &title,
                &detail,
                &allowed_decisions,
                plan_approval.is_some(),
                agent_opt.as_ref(),
                &mut guardian_assessment,
            )
            .await;
        if pre_hook_resolved {
            return Ok(None);
        }

        // Stage 2: Persisted fine-grained PermissionRules (excluding PreToolUse-blocked & plan gates).
        let mut rules_store_unavailable = false;
        if !pre_hook_blocked
            && plan_approval.is_none()
            && let Some(ref ag) = agent_opt
        {
            match self
                .evaluate_permission_rules_gate(
                    agent_id,
                    ag,
                    &request_id,
                    &title,
                    &detail,
                    &allowed_decisions,
                )
                .await
            {
                PermissionRuleGateOutcome::AutoResolved => return Ok(None),
                PermissionRuleGateOutcome::StoreUnavailable => {
                    rules_store_unavailable = true;
                }
                PermissionRuleGateOutcome::Continue => {}
            }
        }

        // Stage 3: Fail-closed rules error, FullAccess defense-in-depth, or Guardian Auto/Tier-1.
        if !pre_hook_blocked && plan_approval.is_none() {
            if rules_store_unavailable {
                guardian_assessment = Some(Self::fail_closed_assessment(
                    0.0,
                    "Permission rules store unavailable; requires human approval",
                    vec!["permission_rules_store_error".into(), "fail_closed".into()],
                ));
            } else if let Some(ref ag) = agent_opt {
                if matches!(ag.mode, SessionMode::FullAccess) {
                    if self
                        .evaluate_full_access_fallback_gate(
                            agent_id,
                            ag,
                            &request_id,
                            &title,
                            &detail,
                            &allowed_decisions,
                        )
                        .await
                    {
                        return Ok(None);
                    }
                } else if (matches!(ag.mode, SessionMode::Auto)
                    || (!ag.is_personal_router()
                        && (ag.routed_by_agent_id().is_some() || ag.parent_agent_id.is_some())))
                    && self
                        .evaluate_guardian_gate(
                            agent_id,
                            expected_gen,
                            ag,
                            &request_id,
                            &title,
                            &detail,
                            &allowed_decisions,
                            &mut guardian_assessment,
                        )
                        .await
                {
                    return Ok(None);
                }
            }
        }

        // Stage 4: Persist & surface to human / Personal Router Tier-2 pre-review.
        let human_only = plan_approval.is_some()
            || pre_hook_blocked
            || guardian_assessment
                .as_ref()
                .is_some_and(crate::guardian::assessment_requires_human_only);

        let mut allowed_decisions = allowed_decisions;
        if guardian_assessment.as_ref().is_some_and(|a| {
            matches!(
                a.risk_level,
                orbit_protocol::GuardianRiskLevel::High
                    | orbit_protocol::GuardianRiskLevel::Critical
            )
        }) {
            allowed_decisions.retain(|d| d != "allow_always");
        }

        if let Some(ref ag) = agent_opt {
            let pending_summary = PendingPermissionSummary {
                agent_id: agent_id.to_string(),
                agent_title: ag.title.clone(),
                workspace_id: ag.workspace_id.clone(),
                request_id: request_id.clone(),
                title: title.clone(),
                detail: detail.clone(),
                allowed_decisions: allowed_decisions.clone(),
                guardian_assessment: guardian_assessment.clone(),
                plan_approval: plan_approval.clone(),
                human_only,
                router_recommendation: None,
                created_at: Utc::now(),
            };
            // R20-03: Durably persist pending permission summary + RPC route BEFORE releasing
            // `evaluating_permissions`.
            if let Ok(summary_json) = serde_json::to_string(&pending_summary) {
                let (rpc_id_json, routing_json) = self
                    .pending_permission_routes
                    .read()
                    .await
                    .get(&perm_key)
                    .cloned()
                    .unwrap_or_else(|| ("null".to_string(), "{}".to_string()));
                let rec = orbit_store::StoredPendingPermissionRequest {
                    agent_id: agent_id.to_string(),
                    request_id: request_id.clone(),
                    shim_generation_id: source_shim_gen.to_string(),
                    source_shim_seq,
                    turn_id: resolved_turn_id.map(ToOwned::to_owned),
                    provider_rpc_id_json: rpc_id_json,
                    provider_routing_json: routing_json,
                    summary_json,
                    created_at: pending_summary.created_at.to_rfc3339(),
                };
                let persist_res = self
                    .try_store(move |s| s.upsert_pending_permission_request(&rec))
                    .await;
                if let Err(err) = persist_res
                    && strict_persist
                {
                    return Err(err);
                }
            }
            {
                let gate_lock = self.agent_gate_lock(agent_id).await;
                let _gate_guard = gate_lock.lock().await;
                self.pending_permissions
                    .write()
                    .await
                    .insert(perm_key, pending_summary);
                // Transition atomically: remove from `evaluating_permissions` STRICTLY AFTER
                // inserting the settled entry into `pending_permissions`.
                eval_guard.disarm();
            }

            self.notify_router_permission_pre_review(
                agent_id,
                ag,
                &request_id,
                &title,
                &detail,
                &allowed_decisions,
                human_only,
                guardian_assessment.as_ref(),
            )
            .await;
        }

        Ok(Some(TimelinePayload::PermissionRequest {
            request_id,
            title,
            detail,
            allowed_decisions,
            guardian_assessment,
            plan_approval,
        }))
    }

    fn fail_closed_assessment(
        confidence: f32,
        reason: impl Into<String>,
        signals: Vec<String>,
    ) -> orbit_protocol::GuardianAssessment {
        orbit_protocol::GuardianAssessment {
            risk_level: orbit_protocol::GuardianRiskLevel::High,
            decision: orbit_protocol::GuardianDecision::RequireHuman,
            confidence,
            classifier_tier: "fail_closed".into(),
            reason: reason.into(),
            signals,
            latency_ms: 0,
        }
    }

    /// Stage 1 of [`Self::handle_permission_request`]. Returns `(pre_hook_blocked, early_exit)`.
    #[allow(clippy::too_many_arguments)]
    async fn evaluate_permission_pre_tool_hook(
        &self,
        agent_id: &str,
        expected_gen: u64,
        request_id: &str,
        title: &str,
        detail: &ToolCallDetail,
        allowed_decisions: &[String],
        is_plan_approval: bool,
        agent_opt: Option<&AgentSummary>,
        guardian_assessment: &mut Option<orbit_protocol::GuardianAssessment>,
    ) -> (bool, bool) {
        let (primary_tool, hook_targets) = crate::hooks::tool_detail_hook_targets(detail, title);
        let (_, target_summary) = crate::guardian::summarize_tool_request(detail, title);
        let recently_checked_by_claude_hook = {
            let key = (
                agent_id.to_string(),
                primary_tool.clone(),
                target_summary.clone(),
            );
            let mut guard = self.pre_tool_hook_evaluated.write().await;
            guard.retain(|_, ts| ts.elapsed() < std::time::Duration::from_secs(5));
            guard.remove(&key).is_some()
        };
        let hook_cwd = agent_opt.map(|ag| PathBuf::from(&ag.cwd));
        let pre_payload = serde_json::json!({
            "event": "pre_tool_use",
            "agent_id": agent_id,
            "workspace_id": agent_opt.map(|ag| ag.workspace_id.as_str()),
            "cwd": agent_opt.map(|ag| ag.cwd.as_str()),
            "provider": agent_opt.map(|ag| ag.provider.slug()),
            "request_id": request_id,
            "title": title,
            "tool_name": &primary_tool,
            "tool_detail": detail,
            "tool_input": crate::hooks::tool_detail_input_value(detail),
            "target_summary": &target_summary,
            "is_plan_approval": is_plan_approval,
        });
        let pre_outcome = if recently_checked_by_claude_hook {
            crate::hooks::HookDispatchOutcome::default()
        } else {
            self.hooks
                .dispatch_event_with_targets(
                    orbit_protocol::HookEventKind::PreToolUse,
                    hook_cwd.as_deref(),
                    &hook_targets,
                    pre_payload,
                )
                .await
        };
        if self.current_generation(agent_id).await != expected_gen {
            return (false, true);
        }
        let unsupported_input_rewrite = pre_outcome.decision != orbit_protocol::HookDecision::Block
            && pre_outcome.updated_input.is_some();
        if pre_outcome.decision != orbit_protocol::HookDecision::Block && !unsupported_input_rewrite
        {
            return (false, false);
        }

        let hook_name = pre_outcome
            .blocking_hook_name
            .as_deref()
            .or_else(|| pre_outcome.records.last().map(|r| r.hook_name.as_str()))
            .unwrap_or("lifecycle hook");
        let reason = if unsupported_input_rewrite {
            "PreToolUse updated_input is not supported for this provider tool (fail-closed)"
        } else {
            pre_outcome
                .reason
                .as_deref()
                .unwrap_or("blocked by PreToolUse hook")
        };
        let deny_decision = crate::guardian::pick_auto_deny_decision(allowed_decisions);
        let blocked_msg = format!(
            "PreToolUse hook `{hook_name}` blocked `{primary_tool}` ({target_summary}): {reason}"
        );
        if self
            .try_auto_resolve_permission(
                agent_id,
                request_id,
                PermissionAutoResolve {
                    wire_decision: deny_decision,
                    notice: Some(TimelinePayload::Notice {
                        level: "warning".into(),
                        message: blocked_msg.clone(),
                    }),
                    audit: None,
                    rule_match: None,
                    guardian_entry: None,
                },
            )
            .await
        {
            return (true, true);
        }

        // Fail-closed: live driver deny dispatch unavailable -> never auto-allow; surface warning.
        let notice = TimelinePayload::Notice {
            level: "warning".into(),
            message: format!("{blocked_msg} (deny dispatch unavailable)"),
        };
        let aid_n = agent_id.to_string();
        if let Ok(Ok((saved_ev, true))) = self
            .with_store(move |s| s.append_timeline_event_deduped(&aid_n, 1, None, notice))
            .await
        {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(saved_ev.into()));
        }
        *guardian_assessment = Some(Self::fail_closed_assessment(
            1.0,
            format!("PreToolUse hook `{hook_name}` blocked `{primary_tool}`: {reason}"),
            vec!["pre_tool_use_hook_blocked".into(), "fail_closed".into()],
        ));
        (true, false)
    }

    /// Stage 2 of [`Self::handle_permission_request`]: persisted fine-grained permission rules.
    async fn evaluate_permission_rules_gate(
        &self,
        agent_id: &str,
        ag: &AgentSummary,
        request_id: &str,
        title: &str,
        detail: &ToolCallDetail,
        allowed_decisions: &[String],
    ) -> PermissionRuleGateOutcome {
        let cwd_rules = ag.cwd.clone();
        let rules = match self
            .try_store(move |s| s.list_permission_rules(Some(&cwd_rules)))
            .await
        {
            Ok(r) => r,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    error = %err,
                    "Permission rules store unavailable on ingress; failing closed to human review"
                );
                return PermissionRuleGateOutcome::StoreUnavailable;
            }
        };
        let Some(matched) = crate::permission_rules::evaluate_permission_rules(
            &rules,
            &crate::permission_rules::PermissionRuleEvalContext {
                project_cwd: &ag.cwd,
                provider: ag.provider,
                title,
                detail,
                has_plan_approval: false,
            },
        ) else {
            return PermissionRuleGateOutcome::Continue;
        };

        let is_allow = matches!(
            matched.rule.decision,
            orbit_protocol::PermissionRuleDecision::Allow
        );
        let can_dispatch_match = !is_allow
            || allowed_decisions.is_empty()
            || crate::permission_rules::permits_allow_decision(allowed_decisions);
        if !can_dispatch_match {
            return PermissionRuleGateOutcome::Continue;
        }
        let wire_decision = if is_allow {
            crate::guardian::pick_auto_allow_decision(allowed_decisions)
        } else {
            crate::guardian::pick_auto_deny_decision(allowed_decisions)
        };
        let matched_at = Utc::now();
        let decided_at_ms = u64::try_from(matched_at.timestamp_millis()).unwrap_or(0);
        let (tool_name, target_summary) = crate::guardian::summarize_tool_request(detail, title);
        let notice = TimelinePayload::Notice {
            level: if is_allow { "info" } else { "warning" }.into(),
            message: if is_allow {
                format!(
                    "Permission rule auto-approved (`{}`): {target_summary}",
                    matched.rule.pattern
                )
            } else {
                format!(
                    "Permission rule denied (`{}`): {target_summary}",
                    matched.rule.pattern
                )
            },
        };
        let resolved = self
            .try_auto_resolve_permission(
                agent_id,
                request_id,
                PermissionAutoResolve {
                    wire_decision,
                    notice: Some(notice),
                    audit: Some(PermissionAutoResolveAudit {
                        action: if is_allow { "allow" } else { "deny" },
                        actor: "permission_rule",
                        details: serde_json::json!({
                            "request_id": request_id,
                            "agent_title": ag.title,
                            "summary": &target_summary,
                            "risk_level": if is_allow { "low" } else { "high" },
                            "classifier_tier": "deterministic",
                            "reason": &matched.reason,
                        }),
                    }),
                    rule_match: Some((matched.rule.id.clone(), matched_at)),
                    guardian_entry: Some(orbit_protocol::GuardianAuditEntry {
                        id: format!("pr_{}", &Uuid::new_v4().simple().to_string()[..12]),
                        agent_id: agent_id.to_string(),
                        request_id: request_id.to_string(),
                        tool_name,
                        target_summary,
                        assessment: orbit_protocol::GuardianAssessment {
                            risk_level: if is_allow {
                                orbit_protocol::GuardianRiskLevel::Low
                            } else {
                                orbit_protocol::GuardianRiskLevel::High
                            },
                            decision: if is_allow {
                                orbit_protocol::GuardianDecision::AutoAllow
                            } else {
                                orbit_protocol::GuardianDecision::AutoDeny
                            },
                            confidence: 1.0,
                            classifier_tier: "deterministic".into(),
                            reason: matched.reason,
                            signals: vec![
                                "permission_rule".into(),
                                matched.rule.scope_kind.as_str().into(),
                                matched.rule.source.as_str().into(),
                            ],
                            latency_ms: 0,
                        },
                        decided_at_ms,
                    }),
                },
            )
            .await;
        if resolved {
            PermissionRuleGateOutcome::AutoResolved
        } else {
            PermissionRuleGateOutcome::Continue
        }
    }

    /// Stage 3a of [`Self::handle_permission_request`]: FullAccess defense-in-depth auto-approve.
    async fn evaluate_full_access_fallback_gate(
        &self,
        agent_id: &str,
        ag: &AgentSummary,
        request_id: &str,
        title: &str,
        detail: &ToolCallDetail,
        allowed_decisions: &[String],
    ) -> bool {
        let full_access_decision = if allowed_decisions.is_empty() {
            Some("allow".to_string())
        } else if crate::permission_rules::permits_allow_decision(allowed_decisions) {
            Some(crate::guardian::pick_auto_allow_decision(allowed_decisions))
        } else {
            allowed_decisions
                .iter()
                .find(|d| d.eq_ignore_ascii_case("allow_always"))
                .cloned()
        };
        let Some(allow_decision) = full_access_decision else {
            return false;
        };
        let (_, target_summary) = crate::guardian::summarize_tool_request(detail, title);
        self.try_auto_resolve_permission(
            agent_id,
            request_id,
            PermissionAutoResolve {
                wire_decision: allow_decision,
                notice: None,
                audit: Some(PermissionAutoResolveAudit {
                    action: "allow",
                    actor: "full_access_fallback",
                    details: serde_json::json!({
                        "request_id": request_id,
                        "agent_title": ag.title,
                        "summary": target_summary,
                        "mode": "full_access",
                        "reason": "FullAccess session mode daemon fallback auto-approved",
                    }),
                }),
                rule_match: None,
                guardian_entry: None,
            },
        )
        .await
    }

    /// Stage 3b of [`Self::handle_permission_request`]: Guardian Tier-1 classifier (`Auto` mode or
    /// routed/child worker assessment). Returns `true` if auto-resolved or superseded by generation change.
    #[allow(clippy::too_many_arguments)]
    async fn evaluate_guardian_gate(
        &self,
        agent_id: &str,
        expected_gen: u64,
        ag: &AgentSummary,
        request_id: &str,
        title: &str,
        detail: &ToolCallDetail,
        allowed_decisions: &[String],
        guardian_assessment: &mut Option<orbit_protocol::GuardianAssessment>,
    ) -> bool {
        let started_in_auto = matches!(ag.mode, SessionMode::Auto);
        let eval_req = crate::guardian::GuardianEvalRequest {
            agent_id,
            request_id,
            title,
            detail,
            workspace_cwd: &ag.cwd,
            agent_provider: Some(ag.provider),
        };
        let assessment = self
            .guardian
            .assess_and_record_with_options(&eval_req, ag.is_personal_router())
            .await;
        // Re-verify generation and current mode after async classification (TOCTOU guard).
        if self.current_generation(agent_id).await != expected_gen {
            return true;
        }
        let aid_auto = agent_id.to_string();
        let still_auto = started_in_auto
            && self
                .try_store(move |s| s.get_agent(&aid_auto))
                .await
                .ok()
                .flatten()
                .is_some_and(|fresh| matches!(fresh.mode, SessionMode::Auto));
        let (_, target_summary) = crate::guardian::summarize_tool_request(detail, title);

        if !still_auto {
            let mut escalated = assessment;
            escalated.decision = orbit_protocol::GuardianDecision::RequireHuman;
            if started_in_auto {
                escalated.classifier_tier = "fail_closed".into();
                escalated.reason =
                    "Session mode changed during Guardian evaluation; requires approval".into();
            }
            *guardian_assessment = Some(escalated);
            return false;
        }

        let (is_allow, wire_decision, notice) = match assessment.decision {
            orbit_protocol::GuardianDecision::AutoAllow => (
                true,
                crate::guardian::pick_auto_allow_decision(allowed_decisions),
                TimelinePayload::Notice {
                    level: "info".into(),
                    message: format!(
                        "Guardian auto-approved ({}): {target_summary}",
                        assessment.risk_level.as_str()
                    ),
                },
            ),
            orbit_protocol::GuardianDecision::AutoDeny => (
                false,
                crate::guardian::pick_auto_deny_decision(allowed_decisions),
                TimelinePayload::Notice {
                    level: "warning".into(),
                    message: format!(
                        "Guardian denied ({}): {}",
                        assessment.risk_level.as_str(),
                        assessment.reason
                    ),
                },
            ),
            orbit_protocol::GuardianDecision::RequireHuman => {
                *guardian_assessment = Some(assessment);
                return false;
            }
        };

        let resolved = self
            .try_auto_resolve_permission(
                agent_id,
                request_id,
                PermissionAutoResolve {
                    wire_decision,
                    notice: Some(notice),
                    audit: Some(PermissionAutoResolveAudit {
                        action: if is_allow { "allow" } else { "deny" },
                        actor: "guardian_tier1",
                        details: serde_json::json!({
                            "request_id": request_id,
                            "agent_title": ag.title,
                            "summary": target_summary,
                            "risk_level": assessment.risk_level.as_str(),
                            "classifier_tier": assessment.classifier_tier,
                            "reason": assessment.reason,
                        }),
                    }),
                    rule_match: None,
                    guardian_entry: None,
                },
            )
            .await;
        if resolved {
            return true;
        }

        // Fail-closed: if auto-resolve dispatch failed, escalate to human.
        let mut escalated = assessment;
        escalated.decision = orbit_protocol::GuardianDecision::RequireHuman;
        escalated.classifier_tier = "fail_closed".into();
        escalated.reason = if is_allow {
            "Auto-approval dispatch unavailable; requires human approval".into()
        } else {
            "Auto-deny dispatch unavailable; requires human approval".into()
        };
        *guardian_assessment = Some(escalated);
        false
    }

    /// Stage 4 helper: notify active Personal Router for Tier-2 Medium pre-review strictly for
    /// workers routed/spawned by this Router (Tier-3 High/Critical & plan approvals stay human-only).
    #[allow(clippy::too_many_arguments)]
    async fn notify_router_permission_pre_review(
        &self,
        agent_id: &str,
        ag: &AgentSummary,
        request_id: &str,
        title: &str,
        detail: &ToolCallDetail,
        allowed_decisions: &[String],
        human_only: bool,
        guardian_assessment: Option<&orbit_protocol::GuardianAssessment>,
    ) {
        if ag.is_personal_router()
            || (ag.routed_by_agent_id().is_none() && ag.parent_agent_id.is_none())
        {
            return;
        }
        if ag
            .labels
            .get(orbit_protocol::LABEL_SESSION_TIER)
            .and_then(|v| orbit_protocol::SessionTier::from_slug(v))
            == Some(orbit_protocol::SessionTier::Subagent)
        {
            return;
        }
        let Some(router) = self.personal_router().await else {
            return;
        };
        let active_router_id = router.active_router_agent_id().await;
        let is_routed_conversation = ag.routed_by_agent_id().is_some()
            || (active_router_id.is_some()
                && ag.parent_agent_id.as_deref() == active_router_id.as_deref());
        if !is_routed_conversation {
            return;
        }
        let risk_level = guardian_assessment
            .map(|a| a.risk_level)
            .unwrap_or(orbit_protocol::GuardianRiskLevel::High);
        router.emit_external_webhook_event(
            "worker.permission_checkpoint",
            serde_json::json!({
                "agent_id": agent_id,
                "agent_title": ag.title,
                "workspace_id": ag.workspace_id,
                "request_id": request_id,
                "title": title,
                "risk_level": risk_level.as_str(),
                "human_only": human_only,
            }),
        );
        let cfg = router.config().await;
        if human_only
            || !matches!(
                cfg.pre_review_mode,
                orbit_protocol::RouterPreReviewMode::MediumRiskOnly
                    | orbit_protocol::RouterPreReviewMode::AssistOnly
            )
            || !matches!(
                risk_level,
                orbit_protocol::GuardianRiskLevel::Low | orbit_protocol::GuardianRiskLevel::Medium
            )
        {
            return;
        }
        let Some(router_id) = active_router_id else {
            return;
        };
        if (ag.routed_by_agent_id() != Some(router_id.as_str())
            && ag.parent_agent_id.as_deref() != Some(router_id.as_str()))
            || router_id == agent_id
        {
            return;
        }
        let Some(delivery) = self.message_delivery().await else {
            return;
        };
        let body = if cfg.pre_review_mode == orbit_protocol::RouterPreReviewMode::AssistOnly {
            format!(
                "Worker `{}` ({}) requests Tier-2 ({}) permission `{}`: {}.\n\
                 Pre-review mode is `assist_only`: do NOT resolve directly. \
                 Call `orbit_control(action=\"recommend_permission\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\"|\"deny\", reason=\"...\")` \
                 to attach your recommendation for the human.",
                ag.title,
                agent_id,
                risk_level.as_str(),
                request_id,
                title,
                agent_id,
                request_id
            )
        } else {
            format!(
                "Worker `{}` ({}) requests Tier-2 ({}) permission `{}`: {}.\n\
                 Evaluate whether this aligns with the user's stated intent. \
                 If aligned and mode allows, call `orbit_control(action=\"respond_permission\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\", reason=\"...\")`; \
                 otherwise deny or call `orbit_control(action=\"recommend_permission\", agent_id=\"{}\", request_id=\"{}\", decision=\"allow\"|\"deny\", reason=\"...\")` for human review.",
                ag.title,
                agent_id,
                risk_level.as_str(),
                request_id,
                title,
                agent_id,
                request_id,
                agent_id,
                request_id
            )
        };
        let _ = delivery
            .enqueue(crate::messaging::QueuedAgentMessage {
                recipient_id: router_id,
                message_id: format!("pr_{}", Uuid::new_v4().simple()),
                source: crate::messaging::AgentPromptSource {
                    kind: AgentMessageKind::FinishNotification,
                    source_agent_id: Some(agent_id.to_string()),
                    source_host_id: Some(self.host_id.clone()),
                    source_title: Some(ag.title.clone()),
                    event: Some("permission_pre_review".to_string()),
                    permission_context: Some(orbit_protocol::PermissionCheckpointRef {
                        agent_id: agent_id.to_string(),
                        request_id: request_id.to_string(),
                        host_id: Some(self.host_id.clone()),
                        title: title.to_string(),
                        detail: detail.clone(),
                        allowed_decisions: allowed_decisions.to_vec(),
                    }),
                },
                body,
                active_turn_behavior: ActiveTurnBehavior::Queue,
                session_mode: None,
                unarchive: false,
            })
            .await;
    }

    async fn extra_plan_roots_for_agent(
        &self,
        provider: ProviderKind,
        account_slot_id: Option<&str>,
    ) -> Vec<PathBuf> {
        let Some(mgr) = self.account_slots().await else {
            return Vec::new();
        };
        let effective_slot = match account_slot_id {
            Some(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
            _ => mgr.default_slot_for(provider).await,
        };
        let Some(sid) = effective_slot
            .as_deref()
            .filter(|s| *s != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
        else {
            return Vec::new();
        };
        let slot_env = mgr.slot_env_for(provider, sid).await;
        orbit_providers::plan_approval::extra_plan_roots_from_session_env(&slot_env)
    }
}

struct PermissionAutoResolveAudit {
    action: &'static str,
    actor: &'static str,
    details: serde_json::Value,
}

struct PermissionAutoResolve {
    wire_decision: String,
    notice: Option<TimelinePayload>,
    audit: Option<PermissionAutoResolveAudit>,
    rule_match: Option<(String, chrono::DateTime<Utc>)>,
    guardian_entry: Option<orbit_protocol::GuardianAuditEntry>,
}

enum PermissionRuleGateOutcome {
    AutoResolved,
    StoreUnavailable,
    Continue,
}
