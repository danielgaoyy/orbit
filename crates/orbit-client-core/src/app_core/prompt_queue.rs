//! Queue edits, optimistic updates and reconciliation with daemon snapshots.

use super::*;

fn reorder_prompts(prompts: &mut Vec<QueuedPromptView>, queue_ids: &[String]) {
    let mut by_id: HashMap<_, _> = prompts.drain(..).map(|q| (q.queue_id.clone(), q)).collect();
    for qid in queue_ids {
        if let Some(item) = by_id.remove(qid) {
            prompts.push(item);
        }
    }
    // Prompts received during the edit follow the requested order.
    let mut remaining: Vec<_> = by_id.into_values().collect();
    remaining.sort_by_key(|q| q.created_at);
    prompts.extend(remaining);
}

impl HostMemoryState {
    fn reorder_pending_prompts(&mut self, agent_id: &str, req_id: Uuid, queue_ids: &[String]) {
        let Some(ag) = self.agents.get_mut(agent_id) else {
            return;
        };
        if ag.queued_prompts.len() < 2 {
            return;
        }
        let previous_order = ag.queued_prompts.clone();
        reorder_prompts(&mut ag.queued_prompts, queue_ids);
        self.pending_queue_reorders.insert(
            agent_id.to_string(),
            (req_id, queue_ids.to_vec(), previous_order),
        );
        self.mark_stage_meta_dirty(agent_id);
    }

    fn remove_pending_prompt(&mut self, agent_id: &str, req_id: Uuid, queue_id: &str) {
        let Some(ag) = self.agents.get_mut(agent_id) else {
            return;
        };
        let removed_with_idx = ag
            .queued_prompts
            .iter()
            .position(|q| q.queue_id == queue_id)
            .map(|idx| (idx, ag.queued_prompts.remove(idx)));
        if let Some(adds) = self.pending_queue_adds.get_mut(agent_id) {
            adds.retain(|(_, qv)| qv.queue_id != queue_id);
        }
        if let Some(opt_ids) = self.optimistic_queue_add_ids.get_mut(agent_id) {
            opt_ids.remove(queue_id);
            if opt_ids.is_empty() {
                self.optimistic_queue_add_ids.remove(agent_id);
            }
        }
        self.pending_queue_removals
            .entry(agent_id.to_string())
            .or_default()
            .push((req_id, queue_id.to_string(), removed_with_idx));
        self.mark_stage_meta_dirty(agent_id);
    }
}

impl OrbitAppCore {
    pub fn enqueue_prompt(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        queue_id: Option<String>,
    ) -> String {
        self.enqueue_prompt_with_invocation(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            queue_id,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn enqueue_prompt_with_invocation(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        queue_id: Option<String>,
        command_invocation: Option<orbit_protocol::SlashCommandInvocation>,
    ) -> String {
        let qid = queue_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("q_{}", Uuid::new_v4().simple()));
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());

        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            let qv = QueuedPromptView {
                queue_id: qid.clone(),
                display_text: visible_text,
                badges: badges.clone(),
                created_at: now,
            };
            if !ag.queued_prompts.iter().any(|q| q.queue_id == qid) {
                ag.queued_prompts.push(qv.clone());
            }
            if let Some(rems) = h.pending_queue_removals.get_mut(agent_id) {
                rems.retain(|(_, rem_id, _)| rem_id != &qid);
            }
            if let Some(rejs) = h.rejected_queue_add_ids.get_mut(agent_id) {
                rejs.retain(|id| id != &qid);
                if rejs.is_empty() {
                    h.rejected_queue_add_ids.remove(agent_id);
                }
            }
            h.pending_queue_adds
                .entry(agent_id.to_string())
                .or_default()
                .push((req_id, qv));
            h.optimistic_queue_add_ids
                .entry(agent_id.to_string())
                .or_default()
                .insert(qid.clone());
            h.mark_stage_meta_dirty(agent_id);
            h.last_sent_composer_draft.remove(agent_id);
            h.synced_composer_drafts.remove(agent_id);
        }
        self.cancel_non_empty_pending_composer_draft(host_id, agent_id);

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::EnqueuePrompt {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                prompt: prompt.to_string(),
                display_prompt,
                badges,
                queue_id: Some(qid.clone()),
                command_invocation: command_invocation.map(Box::new),
            },
        );
        qid
    }

    pub fn remove_queued_prompt(self: &Arc<Self>, host_id: &str, agent_id: &str, queue_id: &str) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.remove_pending_prompt(agent_id, req_id, queue_id);
        }

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::RemoveQueuedPrompt {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_id: queue_id.to_string(),
            },
        );
    }

    /// Async queue removal awaiting daemon `request_id`-matched `Ack` or `RpcError` on the active
    /// connection generation, rolling back the removed item if the daemon rejects or disconnects (R3-06).
    pub async fn remove_queued_prompt_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_queue_id = queue_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let session = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx.send(Err(
                                "Host is disconnected; reconnect before removing queued prompt"
                                    .to_string(),
                            ));
                            return;
                        };
                        h.remove_pending_prompt(&owned_agent_id, req_id, &owned_queue_id);
                        if !owned_agent_id.starts_with("opt_") {
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        session
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });

            if let Err(e) = session
                .send_wire(WireMessage::RemoveQueuedPrompt {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    queue_id: owned_queue_id,
                })
                .await
            {
                core.rollback_queue_edit(&owned_host_id, req_id, true);
                let _ = res_tx.send(Err(format!("failed to remove queued prompt: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => {
                    core.rollback_queue_edit(&owned_host_id, req_id, false);
                    Err("Host disconnected while removing queued prompt".to_string())
                }
                Err(_) => {
                    core.rollback_queue_edit(&owned_host_id, req_id, true);
                    Err("Timed out waiting for daemon to remove queued prompt".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Remove queued prompt task canceled".to_string())?
    }

    pub fn flush_queued_prompt_now(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.queued_prompts.retain(|q| q.queue_id != queue_id);
            if let Some(adds) = h.pending_queue_adds.get_mut(agent_id) {
                adds.retain(|(_, qv)| qv.queue_id != queue_id);
            }
            if let Some(opt_ids) = h.optimistic_queue_add_ids.get_mut(agent_id) {
                opt_ids.remove(queue_id);
                if opt_ids.is_empty() {
                    h.optimistic_queue_add_ids.remove(agent_id);
                }
            }
            h.pending_queue_removals
                .entry(agent_id.to_string())
                .or_default()
                .push((req_id, queue_id.to_string(), None));
            h.mark_stage_meta_dirty(agent_id);
        }

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::FlushQueuedPromptNow {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_id: queue_id.to_string(),
                steer_only_if_no_pending_gates: false,
            },
        );
    }

    pub fn reorder_queued_prompts(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_ids: Vec<String>,
    ) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.reorder_pending_prompts(agent_id, req_id, &queue_ids);
        }
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ReorderQueuedPrompts {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_ids,
            },
        );
    }

    /// Async queue reorder awaiting the daemon's `request_id`-matched `Ack` or `RpcError`,
    /// rolling back `ag.queued_prompts` to its pre-reorder order if the daemon rejects or
    /// disconnects before confirming.
    pub async fn reorder_queued_prompts_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_ids: Vec<String>,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let session = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx.send(Err(
                                "Host is disconnected; reconnect before reordering queued prompts"
                                    .to_string(),
                            ));
                            return;
                        };
                        h.reorder_pending_prompts(&owned_agent_id, req_id, &queue_ids);
                        if !owned_agent_id.starts_with("opt_") {
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        session
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });

            if let Err(e) = session
                .send_wire(WireMessage::ReorderQueuedPrompts {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    queue_ids,
                })
                .await
            {
                core.rollback_queue_edit(&owned_host_id, req_id, true);
                let _ = res_tx.send(Err(format!("failed to send queue reorder: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => {
                    core.rollback_queue_edit(&owned_host_id, req_id, false);
                    Err("Host disconnected while reordering queued prompts".to_string())
                }
                Err(_) => {
                    core.rollback_queue_edit(&owned_host_id, req_id, true);
                    Err("Timed out waiting for daemon to confirm queue reorder".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Queue reorder task canceled".to_string())?
    }

    fn rollback_queue_edit(&self, host_id: &str, req_id: Uuid, remove_pending_rpc: bool) {
        let mut rolled_back = false;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if remove_pending_rpc {
                h.pending_rpcs.remove(&req_id);
            }
            rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
        }
        if rolled_back {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
        }
    }
}

pub(super) fn reconcile_pending_queue_ops(state: &mut HostMemoryState, agent: &mut AgentSummary) {
    let ag_id = agent.agent_id.as_str();
    if let Some(rejs) = state.rejected_queue_add_ids.get_mut(ag_id) {
        rejs.retain(|rid| !agent.queued_prompts.iter().any(|q| &q.queue_id == rid));
        if rejs.is_empty() {
            state.rejected_queue_add_ids.remove(ag_id);
        }
    }
    if let Some(opt_ids) = state.optimistic_queue_add_ids.get_mut(ag_id) {
        let mut lost_after_disconnect = Vec::new();
        opt_ids.retain(|qid| {
            // Daemon authoritative snapshot confirms this row -> no longer optimistic.
            if agent.queued_prompts.iter().any(|q| &q.queue_id == qid) {
                return false;
            }
            // Still awaiting confirmation on an active in-flight EnqueuePrompt -> stay optimistic.
            let still_pending = state
                .pending_queue_adds
                .get(ag_id)
                .is_some_and(|adds| adds.iter().any(|(_, pq)| &pq.queue_id == qid));
            if still_pending {
                return true;
            }
            // Disconnected before daemon confirmed AND absent from the new authoritative snapshot:
            // mark rejected unless authoritative timeline already recorded `u_q_<qid>` (R6-03).
            let expected_msg_id = format!("u_q_{qid}");
            let already_on_timeline = state.timelines.get(ag_id).is_some_and(|evs| {
                evs.iter().any(|ev| {
                    ev.seq > 0
                        && matches!(
                            &ev.payload,
                            TimelinePayload::UserPrompt { message_id, .. }
                                if message_id == &expected_msg_id
                        )
                })
            });
            if !already_on_timeline {
                lost_after_disconnect.push(qid.clone());
            }
            false
        });
        if opt_ids.is_empty() {
            state.optimistic_queue_add_ids.remove(ag_id);
        }
        if !lost_after_disconnect.is_empty() {
            let rejs = state
                .rejected_queue_add_ids
                .entry(ag_id.to_string())
                .or_default();
            for qid in lost_after_disconnect {
                if !rejs.iter().any(|existing| existing == &qid) {
                    rejs.push(qid);
                }
            }
        }
    }
    if let Some(adds) = state.pending_queue_adds.get_mut(ag_id) {
        adds.retain(|(_, qv)| {
            !agent
                .queued_prompts
                .iter()
                .any(|q| q.queue_id == qv.queue_id)
        });
        for (_, qv) in adds.iter() {
            agent.queued_prompts.push(qv.clone());
        }
        if adds.is_empty() {
            state.pending_queue_adds.remove(ag_id);
        }
    }
    if let Some(removals) = state.pending_queue_removals.get_mut(ag_id) {
        removals.retain(|(_, qid, _)| agent.queued_prompts.iter().any(|q| q.queue_id == *qid));
        for (_, qid, _) in removals.iter() {
            agent.queued_prompts.retain(|q| q.queue_id != *qid);
        }
        if removals.is_empty() {
            state.pending_queue_removals.remove(ag_id);
        }
    }
    if let Some((_, desired_ids, _)) = state.pending_queue_reorders.get(ag_id) {
        let matches_desired = {
            let mut desired_iter = desired_ids
                .iter()
                .filter(|id| agent.queued_prompts.iter().any(|q| q.queue_id == **id));
            agent
                .queued_prompts
                .iter()
                .all(|q| desired_iter.next().is_none_or(|want| q.queue_id == *want))
        };
        if matches_desired {
            state.pending_queue_reorders.remove(ag_id);
        } else if agent.queued_prompts.len() >= 2 {
            reorder_prompts(&mut agent.queued_prompts, desired_ids);
        }
    }
}

pub(super) fn clear_pending_queue_op_by_req(
    state: &mut HostMemoryState,
    req_id: Uuid,
    rollback_failed_op: bool,
) -> bool {
    let mut changed = false;
    let mut empty_add_keys = Vec::new();
    let mut dirty_add_agents = Vec::new();
    for (ag_id, list) in state.pending_queue_adds.iter_mut() {
        let mut acked_qids = Vec::new();
        let mut rolled_back_qids = Vec::new();
        list.retain(|(rid, qv)| {
            if *rid == req_id {
                if rollback_failed_op {
                    rolled_back_qids.push(qv.queue_id.clone());
                } else {
                    acked_qids.push(qv.queue_id.clone());
                }
                false
            } else {
                true
            }
        });
        if !acked_qids.is_empty()
            && let Some(opt_ids) = state.optimistic_queue_add_ids.get_mut(ag_id)
        {
            for qid in &acked_qids {
                opt_ids.remove(qid);
            }
            if opt_ids.is_empty() {
                state.optimistic_queue_add_ids.remove(ag_id);
            }
        }
        if !rolled_back_qids.is_empty() {
            if let Some(opt_ids) = state.optimistic_queue_add_ids.get_mut(ag_id) {
                for qid in &rolled_back_qids {
                    opt_ids.remove(qid);
                }
                if opt_ids.is_empty() {
                    state.optimistic_queue_add_ids.remove(ag_id);
                }
            }
            if let Some(ag) = state.agents.get_mut(ag_id) {
                ag.queued_prompts
                    .retain(|q| !rolled_back_qids.iter().any(|id| id == &q.queue_id));
                let rejs = state
                    .rejected_queue_add_ids
                    .entry(ag_id.clone())
                    .or_default();
                for qid in &rolled_back_qids {
                    if !rejs.iter().any(|existing| existing == qid) {
                        rejs.push(qid.clone());
                    }
                }
                dirty_add_agents.push(ag_id.clone());
                changed = true;
            }
        }
        if list.is_empty() {
            empty_add_keys.push(ag_id.clone());
        }
    }
    for k in empty_add_keys {
        state.pending_queue_adds.remove(&k);
    }
    for ag_id in dirty_add_agents {
        state.mark_stage_meta_dirty(&ag_id);
    }

    let mut empty_rem_keys = Vec::new();
    let mut dirty_rem_agents = Vec::new();
    for (ag_id, list) in state.pending_queue_removals.iter_mut() {
        let mut restored_items: Vec<(usize, QueuedPromptView)> = Vec::new();
        list.retain(|(rid, _, backup)| {
            if *rid == req_id {
                if rollback_failed_op && let Some(item) = backup.clone() {
                    restored_items.push(item);
                }
                false
            } else {
                true
            }
        });
        if !restored_items.is_empty()
            && let Some(ag) = state.agents.get_mut(ag_id)
        {
            for (orig_idx, qv) in restored_items {
                if !ag.queued_prompts.iter().any(|q| q.queue_id == qv.queue_id) {
                    let insert_at = orig_idx.min(ag.queued_prompts.len());
                    ag.queued_prompts.insert(insert_at, qv);
                    changed = true;
                }
            }
            dirty_rem_agents.push(ag_id.clone());
        }
        if list.is_empty() {
            empty_rem_keys.push(ag_id.clone());
        }
    }
    for k in empty_rem_keys {
        state.pending_queue_removals.remove(&k);
    }
    for ag_id in dirty_rem_agents {
        state.mark_stage_meta_dirty(&ag_id);
    }
    let reorder_agents: Vec<String> = state
        .pending_queue_reorders
        .iter()
        .filter(|(_, (rid, _, _))| *rid == req_id)
        .map(|(ag_id, _)| ag_id.clone())
        .collect();
    for ag_id in reorder_agents {
        if let Some((_, _, previous_order)) = state.pending_queue_reorders.remove(&ag_id)
            && rollback_failed_op
            && let Some(ag) = state.agents.get_mut(&ag_id)
        {
            // Restore only the relative ordering of still-present items from `previous_order`
            // while preserving any concurrently enqueued items (e.g. item C) at the tail (R3-06).
            let mut current_by_id: HashMap<String, QueuedPromptView> = HashMap::new();
            let mut current_order_ids: Vec<String> = Vec::with_capacity(ag.queued_prompts.len());
            for q in ag.queued_prompts.drain(..) {
                current_order_ids.push(q.queue_id.clone());
                current_by_id.insert(q.queue_id.clone(), q);
            }
            let mut restored = Vec::with_capacity(current_by_id.len());
            for prev in &previous_order {
                if let Some(item) = current_by_id.remove(&prev.queue_id) {
                    restored.push(item);
                }
            }
            for qid in current_order_ids {
                if let Some(item) = current_by_id.remove(&qid) {
                    restored.push(item);
                }
            }
            ag.queued_prompts = restored;
            state.mark_stage_meta_dirty(&ag_id);
            changed = true;
        }
    }
    changed
}
