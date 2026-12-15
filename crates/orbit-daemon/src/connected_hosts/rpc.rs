//! Correlate replies for one connected host, including when a caller drops its RPC.

use std::collections::{HashMap, hash_map::Entry};
use std::sync::{Arc, Mutex, MutexGuard};

use orbit_protocol::WireMessage;
use tokio::sync::oneshot;
use uuid::Uuid;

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
