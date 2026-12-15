//! Correlate replies for one connected host, including when a caller drops its RPC.

use std::collections::{HashMap, hash_map::Entry};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use orbit_protocol::{ConnectedHostStatus, WireMessage};
use tokio::sync::oneshot;
use uuid::Uuid;

use super::{ConnectedHostsManager, normalize_mesh_id_or_default};

type Waiters = HashMap<Uuid, oneshot::Sender<WireMessage>>;

#[derive(Default)]
pub(super) struct PendingRpcs(Mutex<Waiters>);

impl PendingRpcs {
    // Drop must be able to unregister synchronously. Never hold this lock over I/O or await.
    fn waiters(&self) -> MutexGuard<'_, Waiters> {
        self.0.lock().unwrap_or_else(|err| err.into_inner())
    }

    pub(super) fn register(self: &Arc<Self>, id: Uuid) -> anyhow::Result<PendingRpc> {
        let mut waiters = self.waiters();
        let Entry::Vacant(slot) = waiters.entry(id) else {
            anyhow::bail!("connected host RPC `{id}` is already pending");
        };
        let (sender, reply) = oneshot::channel();
        slot.insert(sender);
        Ok(PendingRpc {
            pending: Arc::clone(self),
            id,
            reply,
        })
    }

    pub(super) fn take(&self, id: Uuid) -> Option<oneshot::Sender<WireMessage>> {
        self.waiters().remove(&id)
    }

    pub(super) fn clear(&self) {
        let waiters = std::mem::take(&mut *self.waiters());
        drop(waiters);
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.waiters().len()
    }
}

pub(super) struct PendingRpc {
    pending: Arc<PendingRpcs>,
    id: Uuid,
    pub(super) reply: oneshot::Receiver<WireMessage>,
}

impl Drop for PendingRpc {
    fn drop(&mut self) {
        // The reply may have been taken and the ID reused before this future ran again.
        self.reply.close();
        let mut waiters = self.pending.waiters();
        if waiters
            .get(&self.id)
            .is_some_and(oneshot::Sender::is_closed)
        {
            waiters.remove(&self.id);
        }
    }
}

impl ConnectedHostsManager {
    /// Legacy unscoped RPC helper (fails closed if multiple independent meshes exist).
    pub async fn send_rpc(
        &self,
        target_host_id: &str,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
    ) -> anyhow::Result<WireMessage> {
        let mesh_id = self.resolve_effective_mesh_id(None)?;
        self.send_rpc_in_mesh(&mesh_id, target_host_id, request_id, msg, timeout)
            .await
    }

    /// Send a single-hop correlated RPC to a connected remote Daemon inside `mesh_id` and await its
    /// reply, briefly waiting if the link is still completing its initial handshake (`Connecting`).
    pub async fn send_rpc_in_mesh(
        &self,
        mesh_id: &str,
        target_host_id: &str,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
    ) -> anyhow::Result<WireMessage> {
        let eff_mesh = normalize_mesh_id_or_default(Some(mesh_id));
        let started = tokio::time::Instant::now();
        let wait_deadline = started + timeout.min(Duration::from_secs(6)) / 2;

        let (tx, mut rpc) = loop {
            // Subscribe first so a transition after the lookup cannot be missed.
            let mut status_rx = self.status_updates_tx.subscribe();
            {
                let links = self.links.read().await;
                let Some(link) = links.values().find(|l| {
                    l.mesh_id == eff_mesh && l.host_id.as_deref() == Some(target_host_id)
                }) else {
                    anyhow::bail!(
                        "connected host `{target_host_id}` is not registered in mesh `{eff_mesh}`"
                    );
                };
                if link.status == ConnectedHostStatus::Online {
                    let tx = link.tx.clone().ok_or_else(|| {
                        anyhow::anyhow!("connected host `{target_host_id}` transport unavailable")
                    })?;
                    // Register under the read lock so replacement cannot miss this call.
                    break (tx, link.pending_rpcs.register(request_id)?);
                }
                if link.status != ConnectedHostStatus::Connecting
                    || tokio::time::Instant::now() >= wait_deadline
                {
                    anyhow::bail!(
                        "connected host `{target_host_id}` is not online (status: {:?}{})",
                        link.status,
                        link.last_error
                            .as_deref()
                            .map(|e| format!(", {e}"))
                            .unwrap_or_default()
                    );
                }
            }

            // Always recheck the link after a notification, lag or timeout.
            let _ = tokio::time::timeout_at(wait_deadline, async {
                while let Ok((ev_mesh, summary)) = status_rx.recv().await {
                    if ev_mesh == eff_mesh
                        && summary.host_id.as_deref() == Some(target_host_id)
                        && summary.status != ConnectedHostStatus::Connecting
                    {
                        break;
                    }
                }
            })
            .await;
        };

        let remaining_timeout = timeout.saturating_sub(started.elapsed());
        if remaining_timeout.is_zero() {
            anyhow::bail!("RPC to connected host `{target_host_id}` timed out before send");
        }

        // A busy writer must not extend the budget already spent waiting for the link.
        tokio::time::timeout(remaining_timeout, async {
            // A disabled or replaced link can still have a full writer queue.
            let reply = tokio::select! {
                biased;
                reply = &mut rpc.reply => reply,
                sent = tx.send(msg) => {
                    sent.map_err(|_| anyhow::anyhow!("failed to send RPC to host `{target_host_id}`: link closed"))?;
                    (&mut rpc.reply).await
                }
            };
            reply.map_err(|_| {
                anyhow::anyhow!("connected host `{target_host_id}` disconnected before replying")
            })
        })
        .await
        .map_err(|_| anyhow::anyhow!("RPC to connected host `{target_host_id}` timed out"))?
    }
}
