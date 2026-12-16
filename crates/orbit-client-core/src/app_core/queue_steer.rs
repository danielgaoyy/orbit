//! Steer a queued prompt on the current connection while preserving human approvals.

use super::*;
use tokio::sync::{oneshot, watch};
use tokio::time::{Instant, timeout_at};

const CONNECTION_CHANGED: &str =
    "Host connection changed while steering queued prompt; retry safely";

struct QueueSteer {
    session: HostSessionHandle,
    generation: u64,
    changes: watch::Receiver<u64>,
    deadline: Instant,
}

impl QueueSteer {
    fn check_current(&self, host: &HostMemoryState, agent_id: &str) -> Result<(), String> {
        if host.session_gen != self.generation
            || !host
                .session
                .as_ref()
                .is_some_and(|live| live.same_channel(&self.session))
            || self.session.is_closed()
        {
            return Err(CONNECTION_CHANGED.into());
        }
        OrbitAppCore::validate_safe_queue_flush_locked(host, agent_id)
    }

    async fn send(
        mut self,
        core: &OrbitAppCore,
        host_id: &str,
        agent_id: String,
        queue_id: String,
        ack: Option<oneshot::Sender<Result<(), String>>>,
    ) -> Result<Uuid, String> {
        // Reserve outside the lock. An approval may arrive while the channel is full.
        let mut checks = tokio::time::interval(Duration::from_millis(25));
        checks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        checks.tick().await;
        let permit = loop {
            tokio::select! {
                biased;
                _ = self.changes.changed() => return Err(CONNECTION_CHANGED.into()),
                _ = tokio::time::sleep_until(self.deadline) => {
                    return Err("Timed out waiting for outbound connection capacity to steer queued prompt".into());
                }
                permit = self.session.reserve_wire_permit() => {
                    break permit.map_err(|e| format!("failed to send steer request: {e}"))?;
                }
                _ = checks.tick() => {
                    let valid = core.hosts.read().ok().is_some_and(|guard| {
                        guard.get(host_id).is_some_and(|h| self.check_current(h, &agent_id).is_ok())
                    });
                    if !valid {
                        return Err(CONNECTION_CHANGED.into());
                    }
                }
            }
        };

        // Recheck and commit under one lock so a reconnect cannot redirect the request.
        let request_id = Uuid::new_v4();
        let mut guard = core
            .hosts
            .write()
            .map_err(|_| "host state lock poisoned".to_string())?;
        let host = guard
            .get_mut(host_id)
            .ok_or_else(|| format!("host `{host_id}` not found"))?;
        self.check_current(host, &agent_id)?;
        if let Some(tx) = ack {
            host.pending_rpcs.insert_typed(request_id, tx);
        }
        if !agent_id.starts_with("opt_") {
            host.agent_req_by_req_id
                .insert(request_id, agent_id.clone());
        }
        permit.send(crate::OutboundPayload::Wire(
            WireMessage::FlushQueuedPromptNow {
                request_id,
                agent_id,
                queue_id,
                steer_only_if_no_pending_gates: true,
            },
        ));
        Ok(request_id)
    }
}

impl OrbitAppCore {
    fn validate_safe_queue_flush_locked(h: &HostMemoryState, agent_id: &str) -> Result<(), String> {
        if !h.supports_safe_queue_flush {
            return Err(
                "Host daemon does not support gate-preserving queue flush; upgrade daemon or wait for the current turn to finish"
                    .to_string(),
            );
        }
        let awaiting_agent = h
            .agents
            .get(agent_id)
            .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }));
        let has_pending_perm = h.pending_permissions.iter().any(|p| p.agent_id == agent_id);
        let has_pending_question = host_agent_has_unresolved_questions(h, agent_id);
        if awaiting_agent || has_pending_perm || has_pending_question {
            return Err("Resolve pending approval before steering queued prompts".to_string());
        }
        Ok(())
    }

    fn queue_steer(
        &self,
        host_id: &str,
        agent_id: &str,
        deadline: Instant,
    ) -> Result<QueueSteer, String> {
        let guard = self
            .hosts
            .read()
            .map_err(|_| "host state lock poisoned".to_string())?;
        let host = guard
            .get(host_id)
            .ok_or_else(|| format!("host `{host_id}` not found"))?;
        Self::validate_safe_queue_flush_locked(host, agent_id)?;
        let session = host
            .session
            .as_ref()
            .filter(|session| !session.is_closed())
            .ok_or_else(|| {
                "Host is disconnected; reconnect before steering queued prompts".to_string()
            })?;
        Ok(QueueSteer {
            session: session.clone(),
            generation: host.session_gen,
            changes: host.session_gen_tx.subscribe(),
            deadline,
        })
    }

    /// Validate before returning and dispatch in the background.
    pub fn flush_queued_prompt_now_preserving_gates(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let steer =
            self.queue_steer(host_id, agent_id, Instant::now() + Duration::from_secs(20))?;
        let core = Arc::clone(self);
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        let queue_id = queue_id.to_string();
        self.runtime.spawn(async move {
            let _ = steer.send(&core, &host_id, agent_id, queue_id, None).await;
        });
        Ok(())
    }

    /// Wait for both outbound capacity and the daemon's acknowledgement within one deadline.
    pub async fn flush_queued_prompt_now_preserving_gates_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        let queue_id = queue_id.to_string();
        self.runtime
            .spawn(async move {
                let deadline = Instant::now() + Duration::from_secs(20);
                let steer = core.queue_steer(&host_id, &agent_id, deadline)?;
                let (ack_tx, ack_rx) = oneshot::channel();
                let req_id = steer
                    .send(&core, &host_id, agent_id, queue_id, Some(ack_tx))
                    .await?;
                match timeout_at(deadline, ack_rx).await {
                    Ok(Ok(result)) => result,
                    Ok(Err(_)) => Err("Host disconnected while steering queued prompt".to_string()),
                    Err(_) => {
                        if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&host_id)
                        {
                            h.pending_rpcs.remove(&req_id);
                        }
                        Err(
                            "Timed out waiting for daemon to confirm queued prompt steer"
                                .to_string(),
                        )
                    }
                }
            })
            .await
            .map_err(|_| "Queued prompt steer task canceled".to_string())?
    }
}
