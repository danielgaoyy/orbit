//! Durable, host-scoped FIFO delivery for queued wire requests.

use super::*;

impl HostMemoryState {
    fn reject_outbox_prompt(
        &mut self,
        request_id: Uuid,
        agent_id: &str,
        message_id: Option<&str>,
        reason: &str,
    ) -> (bool, bool) {
        self.agent_req_by_req_id.remove(&request_id);
        self.pending_optimistic_prompt_by_req_id.remove(&request_id);
        let Some(message_id) = message_id else {
            return (false, false);
        };
        let (timeline_changed, host_changed) =
            self.rollback_optimistic_prompt_by_message_id(agent_id, message_id);
        if timeline_changed {
            record_agent_rpc_error(
                self,
                agent_id,
                reason,
                format!("[send_prompt_failed] {reason}"),
                false,
            );
        }
        (timeline_changed, host_changed)
    }
}

impl OrbitAppCore {
    fn enqueue_handle_wire(&self, handle: HostSessionHandle, msg: WireMessage) {
        if let Some(msg) = handle.try_send_wire_or_return_if_full(msg) {
            self.runtime.spawn(async move {
                let _ = handle.send_wire(msg).await;
            });
        }
    }

    pub(super) fn dispatch_wire(&self, host_id: &str, msg: WireMessage) {
        let session = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).and_then(|h| h.session.clone()));
        if let Some(handle) = session {
            self.enqueue_handle_wire(handle, msg);
        }
    }

    pub(super) fn flush_host_outbox(&self, host_id: &str) {
        const OUTBOX_MAX_AGE_MS: i64 = 7 * 24 * 60 * 60 * 1000;
        const MAX_OUTBOX_ATTEMPTS: u32 = 8;
        let Some(writer) = self.hosts.read().ok().and_then(|hosts| {
            let h = hosts.get(host_id)?;
            h.session.as_ref()?;
            Some(h.outbox_writer.clone())
        }) else {
            return;
        };
        let hosts = Arc::clone(&self.hosts);
        let store = Arc::clone(&self.store);
        let subscribers = Arc::clone(&self.subscribers);
        let revision = Arc::clone(&self.revision);
        let app_in_background = Arc::clone(&self.app_in_background);
        let pending_bg_resync = Arc::clone(&self.pending_bg_resync);
        let host_id = host_id.to_owned();
        self.runtime.spawn(async move {
            let emit_ev = |make_event: Box<dyn FnOnce(u64) -> CoreNotification + Send>| {
                let rev = revision.fetch_add(1, Ordering::SeqCst) + 1;
                if app_in_background.load(Ordering::Relaxed) {
                    pending_bg_resync.store(true, Ordering::Relaxed);
                    return;
                }
                let ev = make_event(rev);
                let subs = subscribers
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                for s in subs {
                    s.on_notification(ev.clone());
                }
            };
            let rollback_evicted_send_prompt = |request_id: Uuid,
                                                agent_id: &str,
                                                message_id: Option<&str>,
                                                reason: &str| {
                let (mutated_timeline, mutated_host) = {
                    let Ok(mut guard) = hosts.write() else { return };
                    let Some(h) = guard.get_mut(&host_id) else { return };
                    h.reject_outbox_prompt(request_id, agent_id, message_id, reason)
                };
                if mutated_host {
                    let hid = host_id.clone();
                    emit_ev(Box::new(move |rev| CoreNotification::HostChanged {
                        revision: rev,
                        host_id: hid,
                    }));
                }
                if mutated_timeline {
                    let hid = host_id.clone();
                    let aid = agent_id.to_string();
                    emit_ev(Box::new(move |rev| CoreNotification::TimelineChanged {
                        revision: rev,
                        host_id: hid,
                        agent_id: aid,
                    }));
                }
            };
            let _guard = writer.lock().await;
            let Some(handle) = hosts.read().ok().and_then(|hosts| {
                let h = hosts.get(&host_id)?;
                if Arc::ptr_eq(&writer, &h.outbox_writer) {
                    h.session.clone()
                } else {
                    None
                }
            }) else {
                return;
            };
            let list_store = Arc::clone(&store);
            let list_host = host_id.clone();
            let rows = match tokio::task::spawn_blocking(move || {
                let _ = list_store.prune_stale_outbox(OUTBOX_MAX_AGE_MS);
                list_store.list_pending_outbox(&list_host)
            })
            .await
            {
                Ok(Ok(rows)) => rows,
                Ok(Err(error)) => {
                    tracing::warn!(%host_id, %error, "outbox load deferred");
                    return;
                }
                Err(error) => {
                    tracing::warn!(%host_id, %error, "outbox load worker failed");
                    return;
                }
            };
            for row in rows {
                let row_id = row.id;
                let remove_row = || {
                    let store = Arc::clone(&store);
                    tokio::task::spawn_blocking(move || store.remove_pending_outbox(row_id))
                };
                if row.attempts >= MAX_OUTBOX_ATTEMPTS {
                    tracing::warn!(
                        %host_id,
                        outbox_id = row_id,
                        attempts = row.attempts,
                        "evicting poison-pill outbox entry after max retries"
                    );
                    if let Ok(WireMessage::SendPrompt(req)) = WireMessage::from_json_str(&row.payload_json) {
                        rollback_evicted_send_prompt(
                            req.request_id,
                            &req.agent_id,
                            req.message_id.as_deref(),
                            "Prompt could not be delivered after repeated retries",
                        );
                    }
                    let _ = remove_row().await;
                    continue;
                }
                let msg = match WireMessage::from_json_str(&row.payload_json) {
                    Ok(msg) => msg,
                    Err(error) => {
                        tracing::warn!(
                            %host_id,
                            outbox_id = row_id,
                            %error,
                            "evicting unparseable stored outbox frame"
                        );
                        let _ = remove_row().await;
                        continue;
                    }
                };
                let prompt_ids = match &msg {
                    WireMessage::SendPrompt(req) => Some((
                        req.request_id,
                        req.agent_id.clone(),
                        req.message_id.clone(),
                    )),
                    _ => None,
                };
                match handle.send_wire_confirmed(msg).await {
                    Ok(()) => {
                        if let Ok(Err(error)) = remove_row().await {
                            tracing::warn!(%host_id, outbox_id = row_id, %error, "outbox remove failed");
                        }
                    }
                    Err(crate::OutboxSendError::EncodeFailed) => {
                        tracing::warn!(
                            %host_id,
                            outbox_id = row_id,
                            "evicting non-encodable outbox frame"
                        );
                        if let Some((request_id, agent_id, message_id)) = prompt_ids {
                            rollback_evicted_send_prompt(
                                request_id,
                                &agent_id,
                                message_id.as_deref(),
                                "Prompt could not be encoded for transport",
                            );
                        }
                        let _ = remove_row().await;
                    }
                    Err(crate::OutboxSendError::TransportFailed) => {
                        let mark_store = Arc::clone(&store);
                        let _ = tokio::task::spawn_blocking(move || {
                            mark_store.mark_outbox_attempt(row_id, "transport write failed")
                        })
                        .await;
                        tracing::warn!(%host_id, outbox_id = row_id, "outbox delivery deferred");
                        break;
                    }
                }
            }
        });
    }

    pub(super) fn dispatch_wire_or_queue(&self, host_id: &str, msg: WireMessage) {
        if matches!(msg, WireMessage::Ping { .. } | WireMessage::Pong { .. }) {
            self.dispatch_wire(host_id, msg);
            return;
        }
        let is_transient = matches!(
            msg,
            WireMessage::AttachTerminal { .. }
                | WireMessage::SubscribeTimeline { .. }
                | WireMessage::SubscribeProviderSubagent { .. }
                | WireMessage::GetGitDiff { .. }
                | WireMessage::GetGitStatus { .. }
                | WireMessage::GetWorkspaceBoard { .. }
                | WireMessage::InspectGitRepos { .. }
                | WireMessage::ListAcpAgents { .. }
                | WireMessage::ListDirectory { .. }
                | WireMessage::ListPendingPermissions { .. }
                | WireMessage::ListProviderModels { .. }
                | WireMessage::ListProviderSubagents { .. }
                | WireMessage::ListScheduleRuns { .. }
                | WireMessage::ListWorkspaceEvents { .. }
                | WireMessage::ListWorkspaceFiles { .. }
                | WireMessage::ListWorkspaceScripts { .. }
                | WireMessage::RefreshQuotas { .. }
                | WireMessage::GetTaskRoutingPolicy { .. }
                | WireMessage::ListCliHarnesses { .. }
                | WireMessage::ResolveTaskRoute { .. }
                | WireMessage::ListAccountSlots { .. }
        );
        if is_transient {
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(host_id)
            {
                if let Some(handle) = h.session.clone() {
                    drop(hosts);
                    self.enqueue_handle_wire(handle, msg);
                } else {
                    h.transient_requests.push(msg);
                }
            }
            return;
        }
        let host_exists = self
            .hosts
            .read()
            .ok()
            .is_some_and(|hosts| hosts.contains_key(host_id));
        if !host_exists {
            return;
        }
        // Perform JSON serialization and SQLite outbox persistence OUTSIDE `self.hosts.write()`
        // so disk I/O never stalls UI readers or incoming wire handlers.
        let result = msg
            .to_json_string()
            .map_err(orbit_store::StoreError::from)
            .and_then(|json| self.store.enqueue_pending_outbox(host_id, &json));
        if let Err(error) = result {
            let mut changed_agent = None;
            if let Ok(mut hosts) = self.hosts.write()
                && let Some(h) = hosts.get_mut(host_id)
            {
                h.last_error = Some(error.to_string());
                if let WireMessage::SendPrompt(req) = &msg {
                    let (timeline_changed, _) = h.reject_outbox_prompt(
                        req.request_id,
                        &req.agent_id,
                        req.message_id.as_deref(),
                        "Prompt could not be saved to the outbox",
                    );
                    if timeline_changed {
                        changed_agent = Some(&req.agent_id);
                    }
                }
            }
            tracing::warn!(%host_id, %error, "could not queue host request");
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_owned(),
            });
            if let Some(agent_id) = changed_agent {
                self.emit(|revision| CoreNotification::TimelineChanged {
                    revision,
                    host_id: host_id.to_owned(),
                    agent_id: agent_id.clone(),
                });
            }
            return;
        }
        self.flush_host_outbox(host_id);
    }

    pub(super) fn dispatch_wire_queued(self: &Arc<Self>, host_id: &str, msg: WireMessage) {
        self.dispatch_wire_or_queue(host_id, msg);
        if self.hosts.read().ok().and_then(|hosts| {
            hosts
                .get(host_id)
                .map(|h| h.session.is_none() && !h.connecting_in_flight)
        }) == Some(true)
        {
            self.connect_host_async(host_id.to_owned());
        }
    }
}
