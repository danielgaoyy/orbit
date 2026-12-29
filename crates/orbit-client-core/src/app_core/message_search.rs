//! Conversation search across the local replica and connected hosts.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_protocol::{RemoteMessageSearchHit, WireMessage};
use uuid::Uuid;

use crate::HostSessionHandle;
use crate::contract::{ConversationSearchHit, SearchMessagesRequest, SearchMessagesResponse};
use crate::viewmodel::cwd_paths_equivalent;

use super::OrbitAppCore;

#[derive(Debug, Clone)]
pub(super) struct CandidateSearchHit {
    pub(super) host_id: String,
    pub(super) agent_id: String,
    pub(super) seq: u64,
    pub(super) turn_id: Option<String>,
    pub(super) role: String,
    pub(super) snippet: String,
    pub(super) timestamp_rfc3339: Option<String>,
    pub(super) bm25_score: f64,
    pub(super) agent_title: Option<String>,
    pub(super) cwd: Option<String>,
    pub(super) from_local: bool,
    pub(super) from_remote: bool,
}

impl CandidateSearchHit {
    fn from_local(hit: orbit_store::MessageSearchHit) -> Self {
        Self {
            host_id: hit.host_id,
            agent_id: hit.agent_id,
            seq: hit.seq,
            turn_id: hit.turn_id,
            role: hit.role,
            snippet: hit.snippet,
            timestamp_rfc3339: hit.timestamp_rfc3339,
            bm25_score: if hit.rank.is_finite() { hit.rank } else { 0.0 },
            agent_title: None,
            cwd: None,
            from_local: true,
            from_remote: false,
        }
    }

    fn from_remote(host_id: String, hit: RemoteMessageSearchHit) -> Self {
        Self {
            host_id,
            agent_id: hit.agent_id,
            seq: hit.seq,
            turn_id: hit.turn_id,
            role: hit.role,
            snippet: hit.snippet,
            timestamp_rfc3339: hit.timestamp,
            bm25_score: if hit.bm25_score.is_finite() {
                hit.bm25_score
            } else {
                0.0
            },
            agent_title: (!hit.agent_title.trim().is_empty()).then_some(hit.agent_title),
            cwd: (!hit.cwd.trim().is_empty()).then_some(hit.cwd),
            from_local: false,
            from_remote: true,
        }
    }

    fn from_local_daemon_ipc(host_id: String, hit: RemoteMessageSearchHit) -> Self {
        let mut c = Self::from_remote(host_id, hit);
        c.from_local = true;
        c.from_remote = false;
        c
    }
}

fn centered_match_snippet(text: &str, byte_match_offset: usize, max_chars: usize) -> String {
    let prefix_chars = text[..byte_match_offset].chars().count();
    let start_char = prefix_chars.saturating_sub(max_chars / 3);
    let mut out = String::new();
    if start_char > 0 {
        out.push('…');
    }
    let slice: String = text.chars().skip(start_char).take(max_chars).collect();
    out.push_str(&slice);
    if text.chars().count() > start_char + max_chars {
        out.push('…');
    }
    out
}

/// Lower score = better rank, preserving SQLite FTS5 BM25 convention (more negative is stronger)
/// while adding a gentle bounded recency bonus (`[-0.35, 0.0]`) so near-ties favor fresh hits.
fn combined_search_rank_score(
    bm25_score: f64,
    timestamp_rfc3339: Option<&str>,
    now: chrono::DateTime<Utc>,
) -> f64 {
    let base = if bm25_score.is_finite() {
        bm25_score
    } else {
        0.0
    };
    let recency_bonus = timestamp_rfc3339
        .and_then(|ts| chrono::DateTime::parse_from_rfc3339(ts).ok())
        .map(|dt| {
            let age_secs = (now - dt.with_timezone(&Utc)).num_seconds().max(0) as f64;
            let age_days = age_secs / 86_400.0;
            -0.35 / (1.0 + age_days / 7.0)
        })
        .unwrap_or(0.0);
    base + recency_bonus
}

/// Merge local replica and remote daemon hits, deduplicating by `(host_id, agent_id, seq)` and
/// ranking deterministically by BM25 + recency.
pub(super) fn merge_and_rank_search_candidates(
    local: Vec<CandidateSearchHit>,
    remote: Vec<CandidateSearchHit>,
    now: chrono::DateTime<Utc>,
) -> Vec<CandidateSearchHit> {
    let mut by_key: HashMap<(String, String, u64), CandidateSearchHit> =
        HashMap::with_capacity(local.len() + remote.len());

    for cand in local {
        let key = (cand.host_id.clone(), cand.agent_id.clone(), cand.seq);
        by_key.entry(key).or_insert(cand);
    }

    for cand in remote {
        let key = (cand.host_id.clone(), cand.agent_id.clone(), cand.seq);
        if let Some(existing) = by_key.get_mut(&key) {
            existing.from_remote = true;
            if cand.bm25_score.is_finite() && cand.bm25_score < existing.bm25_score {
                existing.bm25_score = cand.bm25_score;
            }
            if existing.turn_id.is_none() && cand.turn_id.is_some() {
                existing.turn_id = cand.turn_id;
            }
            if existing
                .timestamp_rfc3339
                .as_deref()
                .map(str::trim)
                .is_none_or(str::is_empty)
                && cand.timestamp_rfc3339.is_some()
            {
                existing.timestamp_rfc3339 = cand.timestamp_rfc3339;
            }
            if existing.snippet.trim().is_empty() && !cand.snippet.trim().is_empty() {
                existing.snippet = cand.snippet;
            }
            if existing.agent_title.is_none() && cand.agent_title.is_some() {
                existing.agent_title = cand.agent_title;
            }
            if existing.cwd.is_none() && cand.cwd.is_some() {
                existing.cwd = cand.cwd;
            }
        } else {
            by_key.insert(key, cand);
        }
    }

    let mut merged: Vec<CandidateSearchHit> = by_key.into_values().collect();
    merged.sort_by(|a, b| {
        let sa = combined_search_rank_score(a.bm25_score, a.timestamp_rfc3339.as_deref(), now);
        let sb = combined_search_rank_score(b.bm25_score, b.timestamp_rfc3339.as_deref(), now);
        sa.total_cmp(&sb)
            .then_with(|| b.seq.cmp(&a.seq))
            .then_with(|| a.host_id.cmp(&b.host_id))
            .then_with(|| a.agent_id.cmp(&b.agent_id))
    });
    merged
}

impl OrbitAppCore {
    /// Cross-conversation full-text search across all locally replicated timeline messages,
    /// backed by SQLite FTS5 + BM25 ranking and enriched with host/project/title metadata.
    pub fn search_messages(
        &self,
        query: impl AsRef<str>,
        limit: u32,
    ) -> Vec<ConversationSearchHit> {
        let q = query.as_ref().trim();
        if q.is_empty() {
            return Vec::new();
        }
        let max_hits = if limit == 0 {
            20
        } else {
            (limit as usize).min(100)
        };
        let raw_hits = match self.store.search_replica_messages(q, max_hits) {
            Ok(hits) => hits,
            Err(err) => {
                tracing::warn!(query = %q, error = %err, "FTS5 message search failed");
                Vec::new()
            }
        };
        let local_candidates: Vec<CandidateSearchHit> = raw_hits
            .into_iter()
            .map(CandidateSearchHit::from_local)
            .collect();
        let mut mem_candidates = self.scan_in_memory_local_timelines(q, None, None, max_hits);
        // For connected `is_local == true` hosts (which intentionally skip `ReplicaWriter`
        // SQLite double-writes), query the authoritative local `orbit.db` over `<0.5ms` local IPC
        // when invoked outside an async worker so unopened conversations are also searchable.
        mem_candidates.extend(self.query_connected_local_daemon_fts_blocking(q, max_hits));
        if local_candidates.is_empty() && mem_candidates.is_empty() {
            return Vec::new();
        }
        let merged = merge_and_rank_search_candidates(local_candidates, mem_candidates, Utc::now());
        self.enrich_search_candidates(merged, max_hits)
    }

    fn query_connected_local_daemon_fts_blocking(
        &self,
        query: &str,
        max_hits: usize,
    ) -> Vec<CandidateSearchHit> {
        // Never block one of `self.runtime`'s own async worker threads; any other thread
        // (including external Tokio `spawn_blocking` threads or 512 KiB GCD threads) can safely
        // wait on a `std::sync::mpsc` channel fed by `self.runtime.spawn(...)` with zero thread spawn.
        if std::thread::current().name() == Some("orbit-core-worker") {
            return Vec::new();
        }
        let local_sessions: Vec<(String, HostSessionHandle)> = match self.hosts.read() {
            Ok(guard) => guard
                .iter()
                .filter_map(|(hid, h)| {
                    if h.is_local {
                        h.session.clone().map(|s| (hid.clone(), s))
                    } else {
                        None
                    }
                })
                .collect(),
            Err(_) => Vec::new(),
        };
        if local_sessions.is_empty() {
            return Vec::new();
        }
        let q_owned = query.to_string();
        let limit_u32 = max_hits.min(100) as u32;
        let mut out = Vec::new();
        for (target_host_id, session) in local_sessions {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let registered = match self.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&target_host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs
                            .insert_typed::<Vec<RemoteMessageSearchHit>>(req_id, ack_tx);
                        true
                    }
                    _ => false,
                },
                Err(_) => false,
            };
            if !registered {
                continue;
            }
            let msg = WireMessage::SearchMessages {
                request_id: req_id,
                query: q_owned.clone(),
                agent_id: None,
                limit: Some(limit_u32),
            };
            let (done_tx, done_rx) = std::sync::mpsc::sync_channel(1);
            self.runtime.spawn(async move {
                let res = async {
                    session
                        .send_wire(msg)
                        .await
                        .map_err(|e| format!("send failed: {e}"))?;
                    tokio::time::timeout(Duration::from_millis(120), ack_rx)
                        .await
                        .map_err(|_| "local search timed out".to_string())?
                        .map_err(|_| "local search canceled".to_string())?
                }
                .await;
                let _ = done_tx.send(res);
            });
            match done_rx.recv_timeout(Duration::from_millis(150)) {
                Ok(Ok(hits)) => {
                    for hit in hits {
                        out.push(CandidateSearchHit::from_local_daemon_ipc(
                            target_host_id.clone(),
                            hit,
                        ));
                    }
                }
                Ok(Err(_)) | Err(_) => {
                    if let Ok(mut guard) = self.hosts.write()
                        && let Some(h) = guard.get_mut(&target_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                }
            }
        }
        out
    }

    fn scan_in_memory_local_timelines(
        &self,
        query: &str,
        host_filter: Option<&str>,
        agent_filter: Option<&str>,
        max_hits: usize,
    ) -> Vec<CandidateSearchHit> {
        let needle = query.trim().to_lowercase();
        if needle.is_empty() {
            return Vec::new();
        }
        let Ok(guard) = self.hosts.read() else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for (host_id, host_state) in guard.iter() {
            if !host_state.is_local {
                continue;
            }
            if let Some(hf) = host_filter
                && host_id != hf
            {
                continue;
            }
            for (agent_id, tl) in &host_state.timelines {
                if let Some(af) = agent_filter
                    && agent_id != af
                {
                    continue;
                }
                let ag_meta = host_state.agents.get(agent_id);
                for ev in tl.events.iter().rev() {
                    if ev.seq == 0 {
                        continue;
                    }
                    let (role, text) = match &ev.payload {
                        orbit_protocol::TimelinePayload::UserPrompt { text, .. } => {
                            ("user", text.as_str())
                        }
                        orbit_protocol::TimelinePayload::AssistantMessage { text, .. } => {
                            ("assistant", text.as_str())
                        }
                        orbit_protocol::TimelinePayload::AgentMessage { text, .. } => {
                            ("agent", text.as_str())
                        }
                        _ => continue,
                    };
                    let lowered = text.to_lowercase();
                    if let Some(byte_pos) = lowered.find(&needle) {
                        let snippet = if lowered.len() == text.len() {
                            centered_match_snippet(text, byte_pos, 180)
                        } else {
                            text.chars().take(180).collect()
                        };
                        out.push(CandidateSearchHit {
                            host_id: host_id.clone(),
                            agent_id: agent_id.clone(),
                            seq: ev.seq,
                            turn_id: ev.turn_id.clone(),
                            role: role.to_string(),
                            snippet,
                            timestamp_rfc3339: Some(ev.timestamp.to_rfc3339()),
                            bm25_score: -1.0,
                            agent_title: ag_meta.map(|a| a.title.clone()),
                            cwd: ag_meta.map(|a| a.cwd.clone()),
                            from_local: true,
                            from_remote: false,
                        });
                        if out.len() >= max_hits.saturating_mul(2) {
                            return out;
                        }
                    }
                }
            }
        }
        out
    }

    /// Hybrid local-replica + concurrent remote-daemon full-history SQLite FTS5 search.
    ///
    /// - Queries local `client_timeline_fts` immediately so offline/slow hosts never drop local hits.
    /// - Fans out `WireMessage::SearchMessages` concurrently to every relevant online host with a
    ///   tight `2500ms` timeout per host.
    /// - Merges and deduplicates by `(host_id, agent_id, seq)`, ranks by BM25 + recency, and tags
    ///   `is_remote` / `is_unloaded` so clicking an un-replicated historical turn auto-paginates
    ///   directly to that `seq`.
    pub async fn search_messages_remote(
        self: &Arc<Self>,
        req: SearchMessagesRequest,
    ) -> SearchMessagesResponse {
        const REMOTE_SEARCH_TIMEOUT: Duration = Duration::from_millis(2500);

        let q = req.query.trim().to_string();
        if q.is_empty() {
            return SearchMessagesResponse::default();
        }
        if matches!(req.limit, Some(0)) {
            return SearchMessagesResponse::default();
        }
        let host_filter = req
            .host_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let agent_filter = req
            .agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let max_hits = match req.limit {
            Some(n) => (n as usize).clamp(1, 100),
            None => {
                if agent_filter.is_some() {
                    100
                } else {
                    20
                }
            }
        };

        // 1. Local SQLite replica search (fast, local-first)
        let local_raw = if let Some(ref aid) = agent_filter {
            self.store
                .search_replica_messages_for_agent(&q, host_filter.as_deref(), aid, max_hits)
        } else {
            self.store
                .search_replica_messages_for_host(&q, host_filter.as_deref(), max_hits)
        };
        let local_candidates: Vec<CandidateSearchHit> = match local_raw {
            Ok(hits) => hits
                .into_iter()
                .map(CandidateSearchHit::from_local)
                .collect(),
            Err(err) => {
                tracing::warn!(query = %q, error = %err, "local replica FTS5 search failed");
                Vec::new()
            }
        };

        // 2. Identify online target hosts to fan out `WireMessage::SearchMessages`
        let targets: Vec<(String, HostSessionHandle)> = match self.hosts.read() {
            Ok(guard) => {
                if let Some(ref hid) = host_filter {
                    guard
                        .get(hid)
                        .and_then(|h| h.session.clone().map(|s| (hid.clone(), s)))
                        .into_iter()
                        .collect()
                } else if let Some(ref aid) = agent_filter {
                    let exact: Vec<(String, HostSessionHandle)> = guard
                        .iter()
                        .filter_map(|(hid, h)| {
                            if h.agents.contains_key(aid) {
                                h.session.clone().map(|s| (hid.clone(), s))
                            } else {
                                None
                            }
                        })
                        .collect();
                    if !exact.is_empty() {
                        exact
                    } else {
                        guard
                            .iter()
                            .filter_map(|(hid, h)| h.session.clone().map(|s| (hid.clone(), s)))
                            .collect()
                    }
                } else {
                    guard
                        .iter()
                        .filter_map(|(hid, h)| h.session.clone().map(|s| (hid.clone(), s)))
                        .collect()
                }
            }
            Err(_) => Vec::new(),
        };

        // 3. Fan out concurrently onto `self.runtime` with a tight 2500ms timeout per host
        let (remote_candidates, remote_hosts_queried, remote_hosts_failed) = if targets.is_empty() {
            (Vec::new(), 0u32, 0u32)
        } else {
            let core = Arc::clone(self);
            let q_owned = q.clone();
            let agent_owned = agent_filter.clone();
            let limit_u32 = max_hits as u32;
            let (res_tx, res_rx) = tokio::sync::oneshot::channel();

            self.runtime.spawn(async move {
                let futs = targets.into_iter().map(|(target_host_id, session)| {
                    let core = Arc::clone(&core);
                    let query = q_owned.clone();
                    let agent_id = agent_owned.clone();
                    async move {
                        let req_id = Uuid::new_v4();
                        let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

                        let registered = match core.hosts.write() {
                            Ok(mut guard) => match guard.get_mut(&target_host_id) {
                                Some(h) if h.session.is_some() => {
                                    h.pending_rpcs.insert_typed::<Vec<RemoteMessageSearchHit>>(
                                        req_id, ack_tx,
                                    );
                                    true
                                }
                                _ => false,
                            },
                            Err(_) => false,
                        };
                        if !registered {
                            return (target_host_id, Err("host disconnected".to_string()));
                        }

                        let send_res = session
                            .send_wire(WireMessage::SearchMessages {
                                request_id: req_id,
                                query,
                                agent_id,
                                limit: Some(limit_u32),
                            })
                            .await;
                        if let Err(err) = send_res {
                            if let Ok(mut guard) = core.hosts.write()
                                && let Some(h) = guard.get_mut(&target_host_id)
                            {
                                h.pending_rpcs.remove(&req_id);
                            }
                            return (target_host_id, Err(format!("send failed: {err}")));
                        }

                        match tokio::time::timeout(REMOTE_SEARCH_TIMEOUT, ack_rx).await {
                            Ok(Ok(Ok(hits))) => (target_host_id, Ok(hits)),
                            Ok(Ok(Err(rpc_err))) => (target_host_id, Err(rpc_err)),
                            Ok(Err(_)) => (target_host_id, Err("host disconnected".to_string())),
                            Err(_) => {
                                if let Ok(mut guard) = core.hosts.write()
                                    && let Some(h) = guard.get_mut(&target_host_id)
                                {
                                    h.pending_rpcs.remove(&req_id);
                                }
                                (target_host_id, Err("timed out".to_string()))
                            }
                        }
                    }
                });

                let outcomes = futures_util::future::join_all(futs).await;
                let mut merged_remote = Vec::new();
                let mut queried = 0u32;
                let mut failed = 0u32;
                for (hid, outcome) in outcomes {
                    match outcome {
                        Ok(hits) => {
                            queried += 1;
                            for h in hits {
                                merged_remote.push(CandidateSearchHit::from_remote(hid.clone(), h));
                            }
                        }
                        Err(err) => {
                            failed += 1;
                            tracing::debug!(
                                host_id = %hid,
                                error = %err,
                                "remote FTS5 SearchMessages skipped for host"
                            );
                        }
                    }
                }
                let _ = res_tx.send((merged_remote, queried, failed));
            });

            res_rx.await.unwrap_or_else(|_| (Vec::new(), 0, 0))
        };

        // 4. Resolve empty host_id on local candidates and include live in-memory local events
        let mut resolved_local = self.resolve_local_candidate_host_ids(local_candidates);
        resolved_local.extend(self.scan_in_memory_local_timelines(
            &q,
            host_filter.as_deref(),
            agent_filter.as_deref(),
            max_hits,
        ));

        // 5. Merge, deduplicate by `(host_id, agent_id, seq)`, rank by BM25 + recency, and enrich
        let merged =
            merge_and_rank_search_candidates(resolved_local, remote_candidates, Utc::now());
        let hits = self.enrich_search_candidates(merged, max_hits);

        SearchMessagesResponse {
            hits,
            remote_hosts_queried,
            remote_hosts_failed,
        }
    }

    pub fn search_messages_remote_blocking(
        self: &Arc<Self>,
        req: SearchMessagesRequest,
    ) -> SearchMessagesResponse {
        self.run_mobile_rpc(self.search_messages_remote(req))
    }

    fn resolve_local_candidate_host_ids(
        &self,
        candidates: Vec<CandidateSearchHit>,
    ) -> Vec<CandidateSearchHit> {
        let Ok(hosts_guard) = self.hosts.read() else {
            return candidates;
        };
        candidates
            .into_iter()
            .map(|mut c| {
                if c.host_id.is_empty()
                    && let Some((hid, _)) = hosts_guard
                        .iter()
                        .find(|(_, mem)| mem.agents.contains_key(&c.agent_id))
                {
                    c.host_id = hid.clone();
                }
                c
            })
            .collect()
    }

    fn enrich_search_candidates(
        &self,
        candidates: Vec<CandidateSearchHit>,
        max_hits: usize,
    ) -> Vec<ConversationSearchHit> {
        if candidates.is_empty() || max_hits == 0 {
            return Vec::new();
        }
        let Ok(hosts_guard) = self.hosts.read() else {
            return Vec::new();
        };
        let projects_guard = self.projects.read().ok();
        let mut results = Vec::with_capacity(candidates.len().min(max_hits));

        for cand in candidates {
            let matched_pair = if !cand.host_id.is_empty() {
                hosts_guard
                    .get(&cand.host_id)
                    .map(|mem| (cand.host_id.as_str(), mem))
            } else {
                hosts_guard
                    .iter()
                    .find(|(_, mem)| mem.agents.contains_key(&cand.agent_id))
                    .map(|(hid, mem)| (hid.as_str(), mem))
            };

            let Some((hid, mem)) = matched_pair else {
                continue;
            };
            if hid.is_empty() {
                continue;
            }

            let mem_agent = mem.agents.get(&cand.agent_id);
            // Local-only orphan FTS rows whose agent no longer exists on the host must never surface.
            if mem_agent.is_none() && !cand.from_remote {
                continue;
            }

            let resolved_host_id = hid.to_string();
            let mut host_name = mem.effective_display_name();
            if host_name.is_empty() {
                host_name = resolved_host_id.clone();
            }

            let title = if let Some(ag) = mem_agent {
                if ag.title.trim().is_empty() {
                    cand.agent_title
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Conversation")
                        .to_string()
                } else {
                    ag.title.clone()
                }
            } else {
                cand.agent_title
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Conversation")
                    .to_string()
            };

            let mut updated_at_rfc3339 = cand.timestamp_rfc3339.clone().unwrap_or_default();
            if updated_at_rfc3339.is_empty()
                && let Some(ag) = mem_agent
            {
                updated_at_rfc3339 = ag.last_activity_at.unwrap_or(ag.updated_at).to_rfc3339();
            }

            let fallback_cwd = cand.cwd.as_deref().unwrap_or("");
            let ag_cwd = mem_agent.map(|ag| ag.cwd.as_str()).unwrap_or(fallback_cwd);
            let effective_cwd = mem_agent
                .and_then(|ag| {
                    mem.workspaces
                        .iter()
                        .find(|w| w.workspace_id == ag.workspace_id)
                        .and_then(|w| {
                            w.project_root
                                .as_deref()
                                .or(w.source_cwd.as_deref())
                                .or(Some(w.cwd.as_str()))
                        })
                })
                .unwrap_or(ag_cwd);

            let mut project_name = String::new();
            if let Some(ref projects) = projects_guard
                && let Some(proj) = projects.values().find(|p| {
                    p.host_id == resolved_host_id
                        && p.directories.iter().any(|dir| {
                            (!effective_cwd.is_empty() && cwd_paths_equivalent(effective_cwd, dir))
                                || (!ag_cwd.is_empty() && cwd_paths_equivalent(ag_cwd, dir))
                        })
                })
            {
                project_name = proj.name.clone();
            }
            if project_name.is_empty() && !effective_cwd.is_empty() {
                project_name = crate::sidebar::basename_of_project_path(effective_cwd);
            }

            let is_unloaded = match mem.timelines.get(&cand.agent_id) {
                Some(evs) if !evs.is_empty() => {
                    let oldest_loaded_seq = evs
                        .iter()
                        .filter(|e| e.seq > 0)
                        .map(|e| e.seq)
                        .min()
                        .unwrap_or(0);
                    oldest_loaded_seq > 0 && cand.seq < oldest_loaded_seq
                }
                _ => !cand.from_local,
            };

            results.push(ConversationSearchHit {
                host_id: resolved_host_id,
                host_name,
                agent_id: cand.agent_id,
                seq: cand.seq,
                turn_id: cand.turn_id,
                role: cand.role,
                title,
                project_name,
                snippet: cand.snippet,
                updated_at_rfc3339,
                is_remote: cand.from_remote && !cand.from_local,
                is_unloaded,
            });
            if results.len() >= max_hits {
                break;
            }
        }
        results
    }
}
