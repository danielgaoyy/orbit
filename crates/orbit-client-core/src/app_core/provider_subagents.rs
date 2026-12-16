//! Provider-native timeline subscriptions and per-host cache management.

use super::*;

mod projection;

pub(super) fn collect_running_provider_subagent_parents(h: &HostMemoryState) -> Vec<String> {
    let mut parents: Vec<String> = h
        .provider_subagents
        .iter()
        .filter(|(parent_id, subs)| {
            !parent_id.starts_with("opt_")
                && subs
                    .iter()
                    .any(|s| s.status == orbit_protocol::ProviderSubagentStatus::Running)
        })
        .map(|(parent_id, _)| parent_id.clone())
        .collect();
    parents.sort();
    parents
}

pub(super) fn collect_provider_subagent_resubscriptions(
    h: &HostMemoryState,
) -> Vec<(String, String, u64)> {
    let mut keys: Vec<(String, String)> = h.subscribed_provider_subagents.keys().cloned().collect();
    if let Some(ref active) = h.active_provider_subagent
        && !keys.contains(active)
    {
        keys.push(active.clone());
    }
    keys.sort();
    keys.into_iter()
        .map(|key| {
            let since_seq = h.provider_subagent_since(&key);
            (key.0, key.1, since_seq)
        })
        .collect()
}

impl HostMemoryState {
    // The daemon can still deliver queued pages and live frames after local eviction.
    pub(super) fn wants_provider_subagent(&self, key: &(String, String)) -> bool {
        self.active_provider_subagent.as_ref() == Some(key)
            || self.subscribed_provider_subagents.contains_key(key)
    }

    pub(super) fn apply_provider_subagent_page(
        &mut self,
        key: &(String, String),
        events: Vec<ProviderSubagentEvent>,
        has_more: bool,
        page: Option<orbit_protocol::ProviderSubagentPageCursor>,
    ) -> Option<(u64, Option<u64>)> {
        let list = self
            .provider_subagent_timelines
            .entry(key.clone())
            .or_default();
        let prev_max_seq = list.iter().map(|e| e.seq).max().unwrap_or(0);
        let batch_max_seq = events.iter().map(|e| e.seq).max();
        let mut seq_to_idx: HashMap<u64, usize> = list
            .iter()
            .enumerate()
            .map(|(idx, e)| (e.seq, idx))
            .collect();
        // The index outlives edits to the backing events. Live comparisons can borrow.
        let owned_key = |payload: &TimelinePayload| {
            payload
                .provider_subagent_key()
                .map(|(tag, id)| (tag, id.to_owned()))
        };
        let mut logical_to_idx: HashMap<_, usize> = list
            .iter()
            .enumerate()
            .filter_map(|(idx, e)| owned_key(&e.payload).map(|k| (k, idx)))
            .collect();
        let mut advanced = false;
        let mut inserted_any = false;
        for ev in events {
            if ev.seq > prev_max_seq {
                advanced = true;
            }
            let lkey = owned_key(&ev.payload);
            if let Some(&idx) = seq_to_idx.get(&ev.seq) {
                list[idx] = ev;
                if let Some(k) = lkey {
                    logical_to_idx.insert(k, idx);
                }
            } else if let Some(ref k) = lkey
                && let Some(&idx) = logical_to_idx.get(k)
            {
                if ev.seq >= list[idx].seq {
                    seq_to_idx.remove(&list[idx].seq);
                    seq_to_idx.insert(ev.seq, idx);
                    if ev.seq > list[idx].seq {
                        inserted_any = true;
                    }
                    list[idx] = ev;
                }
            } else {
                let idx = list.len();
                seq_to_idx.insert(ev.seq, idx);
                if let Some(k) = lkey {
                    logical_to_idx.insert(k, idx);
                }
                list.push(ev);
                inserted_any = true;
            }
        }
        list.sort_by_key(|e| e.seq);
        let mut continuation = None;
        if has_more
            && let Some(page_end) = batch_max_seq
            && page_end > 0
        {
            // A whole page can replace cached rows without growing the timeline.
            // Old daemons only understand a single cursor and may repeat a page.
            let next = match page {
                Some(p) if page_end > p.after_seq => Some((p.since_seq, Some(page_end))),
                None if advanced || inserted_any => Some((page_end, None)),
                _ => None,
            };
            if let Some((since_seq, after_seq)) = next {
                if let Some(restart) = self.subscribed_provider_subagents.get_mut(key) {
                    *restart = Some(since_seq);
                }
                continuation = Some((since_seq, after_seq));
            }
        } else if !has_more && let Some(restart) = self.subscribed_provider_subagents.get_mut(key) {
            *restart = None;
        }
        self.touch_provider_subagent_lru(key);
        self.enforce_provider_subagent_timeline_bounds(Some(key));
        continuation
    }

    pub(super) fn apply_provider_subagent_live(&mut self, event: ProviderSubagentEvent) -> bool {
        let key = (event.parent_agent_id.clone(), event.subagent_id.clone());
        if !self.wants_provider_subagent(&key) {
            return false;
        }
        let list = self
            .provider_subagent_timelines
            .entry(key.clone())
            .or_default();
        if let Some(slot) = list.iter_mut().find(|e| e.seq == event.seq) {
            *slot = event;
        } else if let Some(k) = event.payload.provider_subagent_key()
            && let Some(slot) = list
                .iter_mut()
                .find(|e| e.payload.provider_subagent_key() == Some(k))
        {
            if event.seq >= slot.seq {
                *slot = event;
                list.sort_by_key(|e| e.seq);
            }
        } else {
            list.push(event);
        }
        self.touch_provider_subagent_lru(&key);
        self.enforce_provider_subagent_timeline_bounds(Some(&key));
        true
    }

    pub(super) fn prune_provider_subagent_history(&mut self) {
        let active_parent = |parent: &str| {
            self.agents.get(parent).is_some_and(|agent| {
                agent.archived_at.is_none() && !matches!(agent.status, AgentStatus::Closed)
            })
        };
        self.provider_subagents
            .retain(|parent, _| active_parent(parent));
        self.subscribed_provider_subagents
            .retain(|(parent, _), _| active_parent(parent));
        self.enforce_provider_subagent_timeline_bounds(None);
    }

    pub(super) fn remove_provider_subagent_history(&mut self, agent_id: &str) {
        self.provider_subagents.remove(agent_id);
        self.provider_subagent_timelines
            .retain(|(pid, _), _| pid != agent_id);
        self.provider_subagent_access_order
            .retain(|(pid, _)| pid != agent_id);
        if self
            .active_provider_subagent
            .as_ref()
            .is_some_and(|(pid, _)| pid == agent_id)
        {
            self.active_provider_subagent = None;
        }
        self.subscribed_provider_subagents
            .retain(|(pid, _), _| pid != agent_id);
        self.transient_requests.retain(|request| {
            !matches!(
                request,
                WireMessage::SubscribeProviderSubagent { parent_agent_id, .. }
                    | WireMessage::ListProviderSubagents { parent_agent_id, .. }
                    if parent_agent_id == agent_id
            )
        });
    }

    pub(super) fn touch_provider_subagent_lru(&mut self, key: &(String, String)) {
        if let Some(pos) = self
            .provider_subagent_access_order
            .iter()
            .position(|k| k == key)
        {
            self.provider_subagent_access_order.remove(pos);
        }
        self.provider_subagent_access_order.push_back(key.clone());
    }

    pub(super) fn provider_subagent_since(&self, key: &(String, String)) -> u64 {
        self.subscribed_provider_subagents
            .get(key)
            .copied()
            .flatten()
            .or_else(|| {
                self.provider_subagent_timelines
                    .get(key)?
                    .iter()
                    .map(|e| e.seq)
                    .max()
            })
            .unwrap_or(0)
    }

    pub(super) fn is_provider_subagent_running(
        &self,
        parent_agent_id: &str,
        subagent_id: &str,
    ) -> bool {
        self.provider_subagents
            .get(parent_agent_id)
            .is_some_and(|list| {
                list.iter().any(|ps| {
                    ps.subagent_id == subagent_id
                        && ps.status == orbit_protocol::ProviderSubagentStatus::Running
                })
            })
    }

    pub(super) fn enforce_provider_subagent_timeline_bounds(
        &mut self,
        keep_key: Option<&(String, String)>,
    ) {
        const MAX_PROVIDER_SUBAGENT_TIMELINES_PER_HOST: usize = 8;

        // Drop stale access-order entries no longer present in the map.
        self.provider_subagent_access_order
            .retain(|k| self.provider_subagent_timelines.contains_key(k));

        if self.provider_subagent_timelines.len() <= MAX_PROVIDER_SUBAGENT_TIMELINES_PER_HOST {
            return;
        }

        // First evict oldest finished entries tracked in LRU order.
        let mut idx = 0;
        while self.provider_subagent_timelines.len() > MAX_PROVIDER_SUBAGENT_TIMELINES_PER_HOST
            && idx < self.provider_subagent_access_order.len()
        {
            let candidate = self.provider_subagent_access_order[idx].clone();
            let is_pinned = keep_key.is_some_and(|k| k == &candidate)
                || self
                    .active_provider_subagent
                    .as_ref()
                    .is_some_and(|active| active == &candidate);
            if is_pinned || self.is_provider_subagent_running(&candidate.0, &candidate.1) {
                idx += 1;
                continue;
            }
            self.provider_subagent_access_order.remove(idx);
            self.provider_subagent_timelines.remove(&candidate);
            self.subscribed_provider_subagents.remove(&candidate);
        }

        // Fallback: evict any untracked finished keys (e.g. inserted directly without LRU touch).
        if self.provider_subagent_timelines.len() > MAX_PROVIDER_SUBAGENT_TIMELINES_PER_HOST {
            let extra: Vec<(String, String)> = self
                .provider_subagent_timelines
                .keys()
                .filter(|k| {
                    !keep_key.is_some_and(|keep| keep == *k)
                        && !self
                            .active_provider_subagent
                            .as_ref()
                            .is_some_and(|active| active == *k)
                        && !self.is_provider_subagent_running(&k.0, &k.1)
                        && !self.provider_subagent_access_order.contains(*k)
                })
                .cloned()
                .collect();
            let mut to_remove = self
                .provider_subagent_timelines
                .len()
                .saturating_sub(MAX_PROVIDER_SUBAGENT_TIMELINES_PER_HOST);
            for k in extra {
                if to_remove == 0 {
                    break;
                }
                self.provider_subagent_timelines.remove(&k);
                self.subscribed_provider_subagents.remove(&k);
                to_remove -= 1;
            }
        }
    }
}

impl OrbitAppCore {
    pub fn list_provider_subagents(self: &Arc<Self>, host_id: &str, parent_agent_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListProviderSubagents {
                request_id: Uuid::new_v4(),
                parent_agent_id: parent_agent_id.to_string(),
            },
        );
    }

    pub fn open_provider_subagent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
    ) {
        let key = (parent_agent_id.to_string(), subagent_id.to_string());
        let since_seq = self
            .hosts
            .write()
            .ok()
            .and_then(|mut g| {
                let host_state = g.get_mut(host_id)?;
                host_state.active_provider_subagent = Some(key.clone());
                host_state
                    .subscribed_provider_subagents
                    .entry(key.clone())
                    .or_default();
                if host_state.provider_subagent_timelines.contains_key(&key) {
                    host_state.touch_provider_subagent_lru(&key);
                }
                Some(host_state.provider_subagent_since(&key))
            })
            .unwrap_or(0);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::SubscribeProviderSubagent {
                request_id: Uuid::new_v4(),
                parent_agent_id: parent_agent_id.to_string(),
                subagent_id: subagent_id.to_string(),
                since_seq,
                after_seq: None,
            },
        );
    }

    /// Passively pre-warms a provider-native subagent timeline without overwriting
    /// `active_provider_subagent`. When `only_if_empty` is true and events are already cached in
    /// RAM, touches LRU and returns `true` with zero wire traffic.
    pub fn prewarm_provider_subagent_timeline(
        self: &Arc<Self>,
        host_id: &str,
        parent_agent_id: &str,
        subagent_id: &str,
        only_if_empty: bool,
    ) -> bool {
        let host_id = host_id.trim();
        let parent_agent_id = parent_agent_id.trim();
        let subagent_id = subagent_id.trim();
        if host_id.is_empty() || parent_agent_id.is_empty() || subagent_id.is_empty() {
            return false;
        }
        let key = (parent_agent_id.to_string(), subagent_id.to_string());
        let decision = self.hosts.write().ok().and_then(|mut g| {
            let host_state = g.get_mut(host_id)?;
            let cached = host_state.provider_subagent_timelines.get(&key);
            let had_entry = cached.is_some();
            let has_events = cached.is_some_and(|list| !list.is_empty());
            if only_if_empty && has_events {
                host_state.touch_provider_subagent_lru(&key);
                return Some((true, None));
            }
            if host_state.session.is_none() {
                return Some((has_events, None));
            }
            host_state
                .subscribed_provider_subagents
                .entry(key.clone())
                .or_default();
            if had_entry {
                host_state.touch_provider_subagent_lru(&key);
            }
            Some((has_events, Some(host_state.provider_subagent_since(&key))))
        });
        let Some((has_events, maybe_since)) = decision else {
            return false;
        };
        if let Some(since_seq) = maybe_since {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SubscribeProviderSubagent {
                    request_id: Uuid::new_v4(),
                    parent_agent_id: parent_agent_id.to_string(),
                    subagent_id: subagent_id.to_string(),
                    since_seq,
                    after_seq: None,
                },
            );
        }
        has_events
    }
}
