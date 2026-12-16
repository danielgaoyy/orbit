//! Local composer draft storage and live draft synchronization.

use super::*;

impl OrbitAppCore {
    pub(super) fn cancel_pending_composer_draft(&self, host_id: &str, scope_key: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            pending.remove(&(host_id.to_string(), scope_key.to_string()));
        }
    }

    /// Cancels a queued non-empty typing frame when submitting/enqueuing a prompt, while
    /// preserving an explicit immediate clear (`text.is_empty()`) queued right before submit so
    /// peer devices clear their composer immediately without waiting for `SendPrompt` Ack.
    pub(super) fn cancel_non_empty_pending_composer_draft(&self, host_id: &str, scope_key: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            let key = (host_id.to_string(), scope_key.to_string());
            if pending
                .get(&key)
                .is_some_and(|entry| !entry.text.is_empty())
            {
                pending.remove(&key);
            }
        }
    }

    pub(super) fn cancel_pending_composer_drafts_for_host(&self, host_id: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            pending.retain(|(hid, _), _| hid != host_id);
        }
    }

    /// Publish a live composer draft (text and/or pre-creation config) to `orbit-daemon`
    /// using an adaptive trailing-edge throttle (80ms normal typing, 250ms >4 KiB pastes,
    /// 0ms immediate on clear/config-change/explicit immediate). Safe no-op against older daemons.
    pub fn sync_composer_draft(
        self: &Arc<Self>,
        host_id: &str,
        scope_key: &str,
        text: &str,
        config: Option<orbit_protocol::ComposerDraftConfig>,
        immediate: bool,
    ) {
        let clean_host = host_id.trim();
        let clean_scope = scope_key.trim();
        if clean_host.is_empty()
            || clean_scope.is_empty()
            || clean_scope.len() > 256
            || clean_scope.starts_with("opt_")
        {
            return;
        }
        let bounded_text = orbit_protocol::truncate_utf8_bytes(
            text,
            orbit_protocol::MAX_SYNCED_COMPOSER_DRAFT_BYTES,
        );
        let now_ms = Utc::now().timestamp_millis();
        let (supported, config_changed, unchanged) = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let Some(h) = guard.get_mut(clean_host) else {
                return;
            };
            let supported = h.composer_draft_sync_supported && h.session.is_some();
            let prev_sent = h.last_sent_composer_draft.get(clean_scope);
            let unchanged = prev_sent.is_some_and(|(pt, pc)| pt == &bounded_text && pc == &config);
            let config_changed = prev_sent.map(|(_, pc)| pc) != Some(&config);
            if bounded_text.is_empty() && config.is_none() {
                h.synced_composer_drafts.remove(clean_scope);
            } else {
                let prev_rev = h
                    .synced_composer_drafts
                    .get(clean_scope)
                    .map(|d| d.revision)
                    .unwrap_or(0);
                h.synced_composer_drafts.insert(
                    clean_scope.to_string(),
                    orbit_protocol::ComposerDraftState {
                        scope_key: clean_scope.to_string(),
                        text: bounded_text.clone(),
                        config: config.clone(),
                        revision: prev_rev,
                        updated_at_ms: now_ms,
                        origin_client_id: Some(self.client_instance_id.clone()),
                    },
                );
            }
            (supported, config_changed, unchanged)
        };
        if !supported || unchanged {
            // Cancel any queued coalescer entry for this scope so rapid type-then-delete-all
            // returning to `last_sent` never flushes the stale deleted text 80ms later.
            self.cancel_pending_composer_draft(clean_host, clean_scope);
            return;
        }
        let flush_now = immediate || bounded_text.is_empty() || config_changed;
        let delay = if flush_now {
            Duration::ZERO
        } else if bounded_text.len() > COMPOSER_DRAFT_LARGE_PASTE_BYTES {
            Duration::from_millis(COMPOSER_DRAFT_LARGE_INTERVAL_MS)
        } else {
            Duration::from_millis(COMPOSER_DRAFT_SYNC_INTERVAL_MS)
        };
        let now_inst = std::time::Instant::now();
        let target_due = now_inst + delay;
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            let key = (clean_host.to_string(), clean_scope.to_string());
            let effective_due = if flush_now {
                now_inst
            } else if let Some(existing) = pending.get(&key) {
                // Keep earliest deadline so continuous typing streams every 80ms instead of starving.
                existing.due_at.min(target_due)
            } else {
                target_due
            };
            pending.insert(
                key,
                PendingComposerDraftSend {
                    scope_key: clean_scope.to_string(),
                    text: bounded_text,
                    config,
                    updated_at_ms: now_ms,
                    due_at: effective_due,
                },
            );
        }
        self.draft_coalescer.notify.notify_one();
    }

    pub(super) fn flush_composer_draft_wire(
        self: &Arc<Self>,
        host_id: &str,
        scope_key: &str,
        text: String,
        config: Option<orbit_protocol::ComposerDraftConfig>,
        updated_at_ms: i64,
    ) {
        let maybe_send = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let Some(h) = guard.get_mut(host_id) else {
                return;
            };
            if !h.composer_draft_sync_supported {
                return;
            }
            let Some(session) = h.session.clone() else {
                return;
            };
            if h.last_sent_composer_draft
                .get(scope_key)
                .is_some_and(|(pt, pc)| pt == &text && pc == &config)
            {
                return;
            }
            let seq = h
                .composer_draft_client_seq
                .entry(scope_key.to_string())
                .and_modify(|v| *v = v.saturating_add(1))
                .or_insert(1);
            let client_seq = *seq;
            h.last_sent_composer_draft
                .insert(scope_key.to_string(), (text.clone(), config.clone()));
            let msg = WireMessage::SyncComposerDraft {
                scope_key: scope_key.to_string(),
                text,
                config: config.map(Box::new),
                client_id: self.client_instance_id.clone(),
                client_seq,
                updated_at_ms,
            };
            Some((session, msg))
        };
        if let Some((session, msg)) = maybe_send {
            self.runtime.spawn(async move {
                let _ = session.send_wire(msg).await;
            });
        }
    }

    /// Read the latest daemon-synced live composer draft for `(host_id, scope_key)` from RAM (O(1)).
    pub fn synced_composer_draft(
        &self,
        host_id: &str,
        scope_key: &str,
    ) -> Option<orbit_protocol::ComposerDraftState> {
        let guard = self.hosts.read().ok()?;
        guard
            .get(host_id.trim())?
            .synced_composer_drafts
            .get(scope_key.trim())
            .cloned()
    }

    /// List all currently cached live composer drafts for `host_id` from RAM.
    pub fn list_synced_composer_drafts(
        &self,
        host_id: &str,
    ) -> Vec<orbit_protocol::ComposerDraftState> {
        let Ok(guard) = self.hosts.read() else {
            return Vec::new();
        };
        let Some(h) = guard.get(host_id.trim()) else {
            return Vec::new();
        };
        let mut out: Vec<orbit_protocol::ComposerDraftState> =
            h.synced_composer_drafts.values().cloned().collect();
        out.sort_by_key(|d| d.revision);
        out
    }

    /// Persist a per-conversation composer draft in SQLite (`composer_drafts`).
    pub fn set_composer_draft(&self, draft_key: &str, draft_json: &str) -> Result<(), String> {
        self.store
            .set_composer_draft(draft_key, draft_json, unix_ms_now() as i64)
            .map_err(|e| e.to_string())
    }

    /// Load a previously persisted composer draft from SQLite (`composer_drafts`).
    pub fn get_composer_draft(&self, draft_key: &str) -> Result<Option<String>, String> {
        self.store
            .get_composer_draft(draft_key)
            .map_err(|e| e.to_string())
    }

    /// Delete a persisted composer draft from SQLite (`composer_drafts`).
    pub fn delete_composer_draft(&self, draft_key: &str) -> Result<(), String> {
        self.store
            .delete_composer_draft(draft_key)
            .map_err(|e| e.to_string())
    }
}
