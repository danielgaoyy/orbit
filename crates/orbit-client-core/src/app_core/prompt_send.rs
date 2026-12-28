//! Sending prompts, displaying pending messages and reconciling failed sends.

use super::*;

fn prompt_message_id(id: Option<String>) -> String {
    id.map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("u_{}", Uuid::new_v4().simple()))
}

impl HostMemoryState {
    fn record_optimistic_prompt(
        &mut self,
        agent_id: &str,
        req_id: Uuid,
        now: chrono::DateTime<Utc>,
        message_id: &str,
        visible_text: String,
        badges: &[PromptBadge],
    ) {
        if !agent_id.starts_with("opt_") {
            self.subscribed_timelines.insert(agent_id.to_string());
            self.agent_req_by_req_id
                .insert(req_id, agent_id.to_string());
            self.pending_optimistic_prompt_by_req_id
                .insert(req_id, (agent_id.to_string(), message_id.to_string()));
        }
        let list = self.timelines.entry(agent_id.to_string()).or_default();
        let push_idx = list.len();
        list.push(TimelineEvent {
            seq: 0,
            epoch: 1,
            agent_id: agent_id.to_string(),
            turn_id: None,
            timestamp: now,
            payload: TimelinePayload::UserPrompt {
                message_id: message_id.to_string(),
                text: visible_text,
                badges: badges.to_vec(),
            },
        });
        self.mark_stage_dirty(agent_id, push_idx, false);
        self.mark_stage_meta_dirty(agent_id);
        self.last_sent_composer_draft.remove(agent_id);
        self.synced_composer_drafts.remove(agent_id);
    }
}

impl OrbitAppCore {
    pub fn send_prompt_request(self: &Arc<Self>, req: crate::contract::SendPromptRequest) {
        self.send_prompt_with_behavior_id_and_invocation(
            &req.host_id,
            &req.agent_id,
            &req.prompt,
            req.display_prompt,
            req.badges,
            ActiveTurnBehavior::Steer,
            None,
            req.command_invocation,
        );
    }

    pub fn send_prompt(self: &Arc<Self>, host_id: &str, agent_id: &str, prompt: &str) {
        self.send_prompt_with_meta(host_id, agent_id, prompt, None, Vec::new());
    }

    pub fn send_prompt_with_meta(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
    ) {
        self.send_prompt_with_behavior(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            ActiveTurnBehavior::Steer,
        );
    }

    /// Async variant of `send_prompt_with_meta` that awaits the daemon's `request_id`-matched
    /// `Ack` or `RpcError` on the active connection generation. On transport failure, disconnect,
    /// timeout, or daemon rejection, removes the unconfirmed optimistic `seq == 0` `UserPrompt`
    /// so legacy local-queue auto-drain can safely retain the queued item and its attachments (R3-07).
    pub async fn send_prompt_with_meta_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
    ) -> Result<(), String> {
        self.send_prompt_with_meta_and_id_async(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            None,
        )
        .await
    }

    /// Stable-`message_id` async variant of `send_prompt_with_meta_async` (R4-08).
    /// Reuses caller-supplied `stable_message_id` across retries so daemon-side deduplication
    /// (`has_user_prompt_message_id`) prevents double execution after a lost Ack, and first checks
    /// the authoritative (`seq > 0`) timeline so retries against older daemons after reconnect also
    /// settle idempotently without re-sending an already-persisted prompt.
    pub async fn send_prompt_with_meta_and_id_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        stable_message_id: Option<String>,
    ) -> Result<(), String> {
        self.send_prompt_with_behavior_and_id_async(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            ActiveTurnBehavior::Steer,
            stable_message_id,
        )
        .await
    }

    /// Ack-awaited `SendPrompt` with explicit `ActiveTurnBehavior` and stable `message_id`
    /// (R4-08 / R6-04). Waits for daemon `request_id`-matched `Ack` or `RpcError` (rolling back
    /// the optimistic timeline bubble on rejection, disconnect, or timeout).
    #[allow(clippy::too_many_arguments)]
    pub async fn send_prompt_with_behavior_and_id_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
    ) -> Result<(), String> {
        self.send_prompt_with_behavior_id_and_invocation_async(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            active_turn_behavior,
            stable_message_id,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_prompt_with_behavior_id_and_invocation_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
        command_invocation: Option<orbit_protocol::SlashCommandInvocation>,
    ) -> Result<(), String> {
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());
        let opt_msg_id = prompt_message_id(stable_message_id);
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_prompt = prompt.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let (session, prev_status) = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        // Authoritative timeline dedup check before re-sending (R4-08): if a
                        // previous attempt already persisted `UserPrompt { message_id }` (seq > 0)
                        // on the daemon before the Ack was lost, treat retry as already delivered.
                        let already_persisted =
                            h.timelines.get(&owned_agent_id).is_some_and(|evs| {
                                evs.iter().any(|ev| {
                                    ev.seq > 0
                                        && matches!(
                                            &ev.payload,
                                            TimelinePayload::UserPrompt { message_id, .. }
                                                if message_id == &opt_msg_id
                                        )
                                })
                            });
                        if already_persisted {
                            let _ = res_tx.send(Ok(()));
                            return;
                        }
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx
                                .send(Err("Host is disconnected; reconnect before sending prompt"
                                    .to_string()));
                            return;
                        };
                        h.cancelled_optimistic_agents.remove(&owned_agent_id);
                        let prev_status = h.agents.get(&owned_agent_id).map(|ag| ag.status.clone());
                        if let Some(ag) = h.agents.get_mut(&owned_agent_id) {
                            ag.status = AgentStatus::Running {
                                turn_id: "pending".into(),
                            };
                            ag.archived_at = None;
                            ag.updated_at = now;
                        }
                        h.record_optimistic_prompt(
                            &owned_agent_id,
                            req_id,
                            now,
                            &opt_msg_id,
                            visible_text,
                            &badges,
                        );
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        (session, prev_status)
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
            core.cancel_non_empty_pending_composer_draft(&owned_host_id, &owned_agent_id);

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });
            core.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: owned_host_id.clone(),
                agent_id: owned_agent_id.clone(),
            });

            let outcome = match session
                .send_wire(WireMessage::SendPrompt(Box::new(
                    orbit_protocol::SendPromptRequest {
                        request_id: req_id,
                        agent_id: owned_agent_id.clone(),
                        prompt: owned_prompt,
                        display_prompt,
                        badges,
                        active_turn_behavior,
                        message_id: Some(opt_msg_id.clone()),
                        caller_agent_id: None,
                        caller_host_id: None,
                        caller_title: None,
                        notify_on_finish: None,
                        command_invocation,
                    },
                )))
                .await
            {
                Err(e) => Err(format!("failed to send prompt: {e}")),
                Ok(()) => match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                    Ok(Ok(result)) => result,
                    Ok(Err(_)) => Err("Host disconnected while sending prompt".to_string()),
                    Err(_) => Err("Timed out waiting for daemon to confirm prompt".to_string()),
                },
            };
            if outcome.is_err() {
                core.rollback_unconfirmed_send(
                    &owned_host_id,
                    &owned_agent_id,
                    req_id,
                    &opt_msg_id,
                    prev_status,
                );
            }
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Send prompt task canceled".to_string())?
    }

    pub fn send_prompt_with_behavior(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
    ) {
        self.send_prompt_with_behavior_and_id(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            active_turn_behavior,
            None,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn send_prompt_with_behavior_and_id(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
    ) {
        self.send_prompt_with_behavior_id_and_invocation(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            active_turn_behavior,
            stable_message_id,
            None,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn send_prompt_with_behavior_id_and_invocation(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
        command_invocation: Option<orbit_protocol::SlashCommandInvocation>,
    ) {
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());
        let opt_msg_id = prompt_message_id(stable_message_id);
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.cancelled_optimistic_agents.remove(agent_id);
            if let Some(ag) = h.agents.get_mut(agent_id) {
                if !matches!(ag.status, AgentStatus::AwaitingPermission { .. }) {
                    ag.status = AgentStatus::Running {
                        turn_id: "pending".into(),
                    };
                }
                ag.archived_at = None;
                ag.updated_at = now;
            }
            h.record_optimistic_prompt(agent_id, req_id, now, &opt_msg_id, visible_text, &badges);
        }
        self.cancel_non_empty_pending_composer_draft(host_id, agent_id);

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                prompt: prompt.to_string(),
                display_prompt,
                badges,
                active_turn_behavior,
                message_id: Some(opt_msg_id),
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
                command_invocation,
            })),
        );
    }

    fn rollback_unconfirmed_send(
        &self,
        host_id: &str,
        agent_id: &str,
        req_id: Uuid,
        msg_id: &str,
        prev_status: Option<AgentStatus>,
    ) {
        let mut mutated_timeline = false;
        let mut mutated_host = false;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.pending_rpcs.remove(&req_id);
            h.agent_req_by_req_id.remove(&req_id);
            h.pending_optimistic_prompt_by_req_id.remove(&req_id);
            if let Some(list) = h.timelines.get_mut(agent_id) {
                let before_len = list.len();
                list.retain_local(|ev| {
                    !matches!(
                        &ev.payload,
                        TimelinePayload::UserPrompt { message_id, .. }
                            if message_id == msg_id
                    )
                });
                if list.len() != before_len {
                    mutated_timeline = true;
                    h.mark_stage_dirty(agent_id, 0, true);
                }
            }
            if let Some(prev) = prev_status
                && let Some(ag) = h.agents.get_mut(agent_id)
                && matches!(
                    &ag.status,
                    AgentStatus::Running { turn_id } if turn_id == "pending"
                )
            {
                ag.status = prev;
                mutated_host = true;
            }
            if mutated_timeline || mutated_host {
                h.mark_stage_meta_dirty(agent_id);
            }
        }
        if mutated_host {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
        }
        if mutated_timeline {
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: host_id.to_string(),
                agent_id: agent_id.to_string(),
            });
        }
    }
}
