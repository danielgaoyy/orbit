//! Client timeline subscriptions, reconnect catchup, and historical page loading.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use orbit_protocol::{TimelineEvent, WireMessage};
use uuid::Uuid;

use super::OrbitAppCore;
use super::notifications::CoreNotification;
use super::state::HostMemoryState;

impl OrbitAppCore {
    fn store_replica_contiguous_seq_for_host(&self, host_id: &str, agent_id: &str) -> u64 {
        let scoped = self
            .store
            .get_replica_contiguous_seq_for_host(host_id, agent_id)
            .unwrap_or(0);
        if scoped > 0 || host_id.is_empty() {
            scoped
        } else {
            self.store
                .get_replica_contiguous_seq_for_host("", agent_id)
                .unwrap_or(0)
        }
    }

    fn replica_contiguous_seq_for_host_state(&self, h: &HostMemoryState, agent_id: &str) -> u64 {
        if h.is_local {
            // Never fall through to SQLite (or legacy `host_id = ""` rows) for `is_local == true`
            // hosts: an absent or cleared `local_contiguous_seqs` entry (e.g. after rewind /
            // `timeline_epoch` reset) must return `0` so catchup starts cleanly from authoritative `orbit.db`.
            return h.local_contiguous_seqs.get(agent_id).copied().unwrap_or(0);
        }
        self.store_replica_contiguous_seq_for_host(&h.profile.host_id, agent_id)
    }

    /// Caller MUST NOT hold `self.hosts.write()` (use `safe_catchup_since_seq_for_host_state`
    /// when `HostMemoryState` is already borrowed under `self.hosts`).
    fn replica_contiguous_seq_for_host(&self, host_id: &str, agent_id: &str) -> u64 {
        let local_seq = self.hosts.read().ok().and_then(|guard| {
            let h = guard.get(host_id)?;
            h.is_local
                .then(|| h.local_contiguous_seqs.get(agent_id).copied().unwrap_or(0))
        });
        if let Some(seq) = local_seq {
            return seq;
        }
        self.store_replica_contiguous_seq_for_host(host_id, agent_id)
    }

    fn replica_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
        limit: usize,
    ) -> Result<(Vec<TimelineEvent>, bool), orbit_store::StoreError> {
        let (evs, has_more) = self
            .store
            .fetch_replica_timeline_before_for_host(host_id, agent_id, before_seq, limit)?;
        if !evs.is_empty() || host_id.is_empty() {
            Ok((evs, has_more))
        } else {
            self.store
                .fetch_replica_timeline_before_for_host("", agent_id, before_seq, limit)
        }
    }

    fn replica_has_timeline_before_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        before_seq: u64,
    ) -> bool {
        if self
            .store
            .has_replica_timeline_before_for_host(host_id, agent_id, before_seq)
            .unwrap_or(false)
        {
            return true;
        }
        !host_id.is_empty()
            && self
                .store
                .has_replica_timeline_before_for_host("", agent_id, before_seq)
                .unwrap_or(false)
    }

    pub(super) fn safe_catchup_since_seq_for_host_state(
        &self,
        h: &HostMemoryState,
        agent_id: &str,
        mem_max_seq: u64,
    ) -> u64 {
        let contiguous_seq = self.replica_contiguous_seq_for_host_state(h, agent_id);
        if contiguous_seq == 0 {
            0
        } else {
            contiguous_seq.min(mem_max_seq)
        }
    }

    /// Caller MUST NOT hold `self.hosts.write()`.
    pub(super) fn safe_catchup_since_seq_for_host(
        &self,
        host_id: &str,
        agent_id: &str,
        mem_max_seq: u64,
    ) -> u64 {
        let contiguous_seq = self.replica_contiguous_seq_for_host(host_id, agent_id);
        // Only perform incremental catchup when a contiguous replica cursor has been confirmed;
        // otherwise start from `0` so any historical gap from a prior interrupted sync self-heals.
        if contiguous_seq == 0 {
            0
        } else {
            contiguous_seq.min(mem_max_seq)
        }
    }

    pub(super) fn collect_timeline_resubscriptions(
        &self,
        h: &HostMemoryState,
    ) -> Vec<(String, u64)> {
        let mut agent_ids: HashSet<&str> = HashSet::new();
        for aid in h.timelines.keys() {
            if !aid.starts_with("opt_") {
                agent_ids.insert(aid.as_str());
            }
        }
        for aid in &h.subscribed_timelines {
            if !aid.starts_with("opt_") {
                agent_ids.insert(aid.as_str());
            }
        }
        if let Some(ref active) = h.active_timeline_agent_id
            && !active.starts_with("opt_")
        {
            agent_ids.insert(active.as_str());
        }
        agent_ids
            .into_iter()
            .map(|aid| {
                let mem_max_seq = h.timelines.get(aid).map_or(0, |evs| evs.max_seq);
                (
                    aid.to_string(),
                    self.safe_catchup_since_seq_for_host_state(h, aid, mem_max_seq),
                )
            })
            .collect()
    }

    pub(super) fn schedule_timeline_gap_watchdog(
        self: &Arc<Self>,
        host_id: String,
        agent_id: String,
    ) {
        let core = Arc::clone(self);
        let delay = if cfg!(test) {
            Duration::from_millis(40)
        } else {
            Duration::from_millis(1500)
        };
        self.runtime.spawn(async move {
            tokio::time::sleep(delay).await;
            let catchup = core.hosts.write().ok().and_then(|mut guard| {
                let h = guard.get_mut(&host_id)?;
                h.pending_gap_resubscribe.remove(&agent_id);
                let handle = h.session.clone()?;
                if !h.is_timeline_subscribed(&agent_id)
                    || h.pending_tail_catchups.contains(&agent_id)
                {
                    return None;
                }
                let remote_seq = h.agents.get(&agent_id).map_or(0, |a| a.latest_seq);
                let local_seq = h.timelines.get(&agent_id).map_or(0, |evs| evs.max_seq);
                if remote_seq <= local_seq {
                    return None;
                }
                let since_seq = core.safe_catchup_since_seq_for_host_state(h, &agent_id, local_seq);
                h.caught_up_agents.remove(&agent_id);
                if since_seq == 0 {
                    h.pending_tail_catchups.insert(agent_id.clone());
                }
                Some((handle, since_seq))
            });
            if let Some((handle, since_seq)) = catchup {
                let _ = handle
                    .send_wire(WireMessage::SubscribeTimeline {
                        request_id: Uuid::new_v4(),
                        agent_id,
                        since_seq,
                        tail_limit: Some(300),
                    })
                    .await;
            }
        });
    }

    pub fn open_agent_timeline(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        if agent_id.starts_with("opt_") {
            return;
        }
        self.prehydrate_timeline_outside_lock(host_id, agent_id);
        let mem_max_seq = if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.active_timeline_agent_id = Some(agent_id.to_string());
            h.subscribed_timelines.insert(agent_id.to_string());
            h.caught_up_agents.remove(agent_id);
            h.timelines.get(agent_id).map_or(0, |list| list.max_seq)
        } else {
            0
        };
        let since_seq = self.safe_catchup_since_seq_for_host(host_id, agent_id, mem_max_seq);
        if since_seq == 0
            && let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.pending_tail_catchups.insert(agent_id.to_string());
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SubscribeTimeline {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
                since_seq,
                tail_limit: Some(300),
            },
        );
    }

    /// Passively warms a session's local SQLite replica, optional projected `stage_cache`, and
    /// (when `fetch_remote` is true and the host is online with newer events) issues a bounded
    /// `SubscribeTimeline` catchup **without** overwriting `active_timeline_agent_id`.
    /// Returns `true` when local timeline events are already warm in memory.
    pub fn prewarm_agent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        fetch_remote: bool,
        warm_stage_cache: bool,
    ) -> bool {
        let host_id = host_id.trim();
        let agent_id = agent_id.trim();
        if host_id.is_empty() || agent_id.is_empty() || agent_id.starts_with("opt_") {
            return false;
        }
        self.prehydrate_timeline_outside_lock(host_id, agent_id);
        let state_snapshot = self.hosts.read().ok().and_then(|guard| {
            let h = guard.get(host_id)?;
            let timeline = h.timelines.get(agent_id);
            let has_events = timeline.is_some_and(|list| !list.events.is_empty());
            let mem_max_seq = timeline.map_or(0, |list| list.max_seq);
            let remote_seq_opt = h.agents.get(agent_id).map(|a| a.latest_seq);
            let is_online = h.session.is_some();
            let pending_tail = h.pending_tail_catchups.contains(agent_id);
            let caught_up = h.caught_up_agents.contains(agent_id);
            Some((
                has_events,
                mem_max_seq,
                remote_seq_opt,
                is_online,
                pending_tail,
                caught_up,
            ))
        });
        let Some((has_events, mem_max_seq, remote_seq_opt, is_online, pending_tail, caught_up)) =
            state_snapshot
        else {
            return false;
        };

        let needs_remote = fetch_remote
            && is_online
            && !pending_tail
            && match remote_seq_opt {
                Some(remote_seq) => remote_seq > mem_max_seq,
                None => mem_max_seq == 0 && !caught_up,
            };

        if needs_remote {
            let since_seq = self.safe_catchup_since_seq_for_host(host_id, agent_id, mem_max_seq);
            let should_send = if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
                && h.session.is_some()
                && !h.pending_tail_catchups.contains(agent_id)
            {
                h.subscribed_timelines.insert(agent_id.to_string());
                h.caught_up_agents.remove(agent_id);
                if since_seq == 0 {
                    h.pending_tail_catchups.insert(agent_id.to_string());
                }
                true
            } else {
                false
            };
            if should_send {
                self.dispatch_wire_queued(
                    host_id,
                    WireMessage::SubscribeTimeline {
                        request_id: Uuid::new_v4(),
                        agent_id: agent_id.to_string(),
                        since_seq,
                        tail_limit: Some(300),
                    },
                );
            }
        }

        if warm_stage_cache && has_events {
            self.ensure_stage_fresh_and_read(host_id, agent_id, |_, _| ());
        }
        has_events
    }

    pub fn load_older_agent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        limit_events: u32,
    ) -> bool {
        if agent_id.starts_with("opt_") {
            return false;
        }
        let limit = limit_events.clamp(50, 500);
        let (oldest_seq, has_older_flag, has_session, already_loading) = {
            let Ok(guard) = self.hosts.read() else {
                return false;
            };
            let Some(h) = guard.get(host_id) else {
                return false;
            };
            let oldest_seq = h
                .timelines
                .get(agent_id)
                .and_then(|evs| evs.iter().filter(|e| e.seq > 0).map(|e| e.seq).min())
                .unwrap_or(0);
            let has_older_flag = h.effective_timeline_has_older(agent_id, oldest_seq);
            let has_session = h.session.is_some();
            let already_loading = h.timeline_loading_older.contains(agent_id);
            (oldest_seq, has_older_flag, has_session, already_loading)
        };

        if oldest_seq <= 1 {
            return false;
        }

        if let Ok((local_older, local_has_more)) =
            self.replica_timeline_before_for_host(host_id, agent_id, oldest_seq, limit as usize)
            && !local_older.is_empty()
        {
            let new_oldest_opt = if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
            {
                for ev in &local_older {
                    h.observe_outline_prompt(ev);
                }
                let list = h.timelines.entry(agent_id.to_string()).or_default();
                let new_oldest = list.prepend_older(local_older);
                h.mark_stage_dirty(agent_id, 0, true);
                Some(new_oldest)
            } else {
                None
            };
            if let Some(new_oldest) = new_oldest_opt {
                // Perform SQLite lookups strictly outside `self.hosts.write()`.
                let still_local = local_has_more
                    || self.replica_has_timeline_before_for_host(host_id, agent_id, new_oldest);
                let remote_store_flag = self.replica_has_older_for_host(host_id, agent_id);
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                {
                    let remote_flag = remote_store_flag
                        || (!h.timeline_reached_origin.contains(agent_id)
                            && h.outline_proves_older(agent_id, new_oldest));
                    h.timeline_has_older
                        .insert(agent_id.to_string(), still_local || remote_flag);
                }
            }
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: host_id.to_string(),
                agent_id: agent_id.to_string(),
            });
            return true;
        }

        if !has_older_flag || !has_session || already_loading {
            return false;
        }

        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.timeline_loading_older.contains(agent_id) {
                return false;
            }
            h.timeline_loading_older.insert(agent_id.to_string());
            h.pending_timeline_before_requests
                .insert(req_id, agent_id.to_string());
        } else {
            return false;
        }

        self.dispatch_wire(
            host_id,
            WireMessage::FetchTimelineBefore {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                before_seq: oldest_seq,
                limit,
            },
        );
        true
    }
}

#[cfg(test)]
mod tests {
    use chrono::Utc;
    use orbit_protocol::{TimelineEvent, TimelinePayload};

    use crate::app_core::OrbitAppCore;
    use crate::app_core::state::HostMemoryState;
    use crate::viewmodel::{HostConnectionState, HostRouteMode, SavedHostProfile};

    #[test]
    fn collect_timeline_resubscriptions_under_hosts_write_lock_reads_local_zero_replica_cursor() {
        let core = OrbitAppCore::open_in_memory().expect("open core");
        {
            let mut guard = core.hosts.write().expect("hosts write lock");
            let mut mem = HostMemoryState::new(SavedHostProfile {
                host_id: "h_local".into(),
                hostname: "local".into(),
                custom_name: None,
                ssh_alias: None,
                route_mode: HostRouteMode::Auto,
                remote_daemon_port: 6868,
                custom_direct_endpoint: None,
                daemon_pubkey_b64: "pk".into(),
                direct_endpoints: vec![],
                relay_url: None,
                pairing_secret: String::new(),
                pairing_secret_updated_at_ms: 0,
                mesh_participate: true,
                state: HostConnectionState::OnlineDirect,
            });
            mem.is_local = true;
            mem.subscribed_timelines.insert("ag1".into());
            mem.local_contiguous_seqs.insert("ag1".into(), 7);
            let list = mem.timelines.entry("ag1".into()).or_default();
            list.prepend_older(vec![TimelineEvent {
                seq: 9,
                epoch: 1,
                agent_id: "ag1".into(),
                turn_id: None,
                timestamp: Utc::now(),
                payload: TimelinePayload::AssistantMessage {
                    item_id: "m1".into(),
                    text: "ok".into(),
                    streaming: false,
                },
            }]);
            guard.insert("h_local".into(), mem);

            // Must execute strictly while `guard` (`core.hosts.write()`) is held without re-entrant deadlock.
            let h = guard.get("h_local").expect("h_local");
            let resubs = core.collect_timeline_resubscriptions(h);
            assert_eq!(resubs, vec![("ag1".to_string(), 7)]);
        }
    }
}
