//! Unified request-ID-correlated RPC table (`PendingRpcTable`) and host RPC dispatch helpers.

use std::any::{Any, TypeId};

use super::*;

trait RpcCompleter: Send + Sync {
    fn expected_type_id(&self) -> TypeId;
    fn resolve_any(self: Box<Self>, value: Box<dyn Any + Send>);
    fn fail(self: Box<Self>, error: String);
    fn disconnect(self: Box<Self>, reason: String);
}

struct TypedRpcWaiter<T: Send + 'static> {
    tx: tokio::sync::oneshot::Sender<Result<T, String>>,
    drop_on_disconnect: bool,
}

impl<T: Send + 'static> RpcCompleter for TypedRpcWaiter<T> {
    fn expected_type_id(&self) -> TypeId {
        TypeId::of::<T>()
    }

    fn resolve_any(self: Box<Self>, value: Box<dyn Any + Send>) {
        match value.downcast::<T>() {
            Ok(typed) => {
                let _ = self.tx.send(Ok(*typed));
            }
            Err(_) => {
                let _ = self
                    .tx
                    .send(Err("unexpected RPC response payload type".to_string()));
            }
        }
    }

    fn fail(self: Box<Self>, error: String) {
        let _ = self.tx.send(Err(error));
    }

    fn disconnect(self: Box<Self>, reason: String) {
        if self.drop_on_disconnect {
            drop(self.tx);
        } else {
            let _ = self.tx.send(Err(reason));
        }
    }
}

/// Unified request-ID-correlated waiter table replacing 84 redundant `pending_*` HashMaps on
/// `HostMemoryState`. Every waiter registers by `Uuid` and receives either its typed `Ok(T)`
/// reply, an `RpcError` via `fail_rpc`, or disconnect cleanup via `fail_all`.
#[derive(Default)]
pub(super) struct PendingRpcTable {
    entries: HashMap<Uuid, Box<dyn RpcCompleter>>,
}

impl PendingRpcTable {
    pub(super) fn new() -> Self {
        Self::default()
    }

    /// Register a typed RPC waiter and return its `oneshot::Receiver`.
    pub(super) fn register<T: Send + 'static>(
        &mut self,
        req_id: Uuid,
    ) -> tokio::sync::oneshot::Receiver<Result<T, String>> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.insert_typed(req_id, tx);
        rx
    }

    /// Insert a pre-created typed `oneshot::Sender` for `req_id`.
    pub(super) fn insert_typed<T: Send + 'static>(
        &mut self,
        req_id: Uuid,
        tx: tokio::sync::oneshot::Sender<Result<T, String>>,
    ) {
        self.entries.insert(
            req_id,
            Box::new(TypedRpcWaiter {
                tx,
                drop_on_disconnect: false,
            }),
        );
    }

    /// Insert a pre-created typed `oneshot::Sender` that drops on disconnect.
    pub(super) fn insert_typed_drop_on_disconnect<T: Send + 'static>(
        &mut self,
        req_id: Uuid,
        tx: tokio::sync::oneshot::Sender<Result<T, String>>,
    ) {
        self.entries.insert(
            req_id,
            Box::new(TypedRpcWaiter {
                tx,
                drop_on_disconnect: true,
            }),
        );
    }

    /// Resolve a pending waiter whose expected reply type matches `T`.
    /// Returns `true` if a matching waiter existed and was resolved.
    pub(super) fn resolve<T: Send + 'static>(&mut self, req_id: Uuid, value: T) -> bool {
        if self
            .entries
            .get(&req_id)
            .is_some_and(|w| w.expected_type_id() == TypeId::of::<T>())
            && let Some(waiter) = self.entries.remove(&req_id)
        {
            waiter.resolve_any(Box::new(value));
            return true;
        }
        false
    }

    /// Lazily construct and deliver a typed reply `T` only if a matching waiter is registered.
    /// Avoids unnecessary cloning when unsolicited broadcasts arrive with no active waiter.
    pub(super) fn resolve_with<T: Send + 'static>(
        &mut self,
        req_id: Uuid,
        build: impl FnOnce() -> T,
    ) -> bool {
        if self
            .entries
            .get(&req_id)
            .is_some_and(|w| w.expected_type_id() == TypeId::of::<T>())
            && let Some(waiter) = self.entries.remove(&req_id)
        {
            waiter.resolve_any(Box::new(build()));
            return true;
        }
        false
    }

    /// Fail a single pending RPC by `request_id` (e.g. upon receiving `WireMessage::RpcError`).
    /// Returns `true` if a waiter was present and notified.
    pub(super) fn fail_rpc(&mut self, req_id: Uuid, error: String) -> bool {
        if let Some(waiter) = self.entries.remove(&req_id) {
            waiter.fail(error);
            true
        } else {
            false
        }
    }

    /// Fail all in-flight RPCs on disconnect or session replacement.
    pub(super) fn fail_all(&mut self, reason: &str) {
        for (_, waiter) in self.entries.drain() {
            waiter.disconnect(reason.to_string());
        }
    }

    pub(super) fn remove(&mut self, req_id: &Uuid) -> bool {
        self.entries.remove(req_id).is_some()
    }

    #[cfg(test)]
    pub(super) fn contains_key(&self, req_id: &Uuid) -> bool {
        self.entries.contains_key(req_id)
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.entries.len()
    }

    #[cfg(test)]
    pub(super) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[cfg(test)]
    pub(super) fn clear(&mut self) {
        self.entries.clear();
    }
}

impl OrbitAppCore {
    pub(super) async fn correlated_host_rpc<F>(
        &self,
        host_id: &str,
        request_id: Uuid,
        msg: WireMessage,
        timeout: Duration,
        is_reply: F,
    ) -> Result<WireMessage, String>
    where
        F: FnMut(&WireMessage) -> bool + Send + 'static,
    {
        let session = self.require_online_session(host_id)?;
        self.runtime
            .spawn(async move {
                session
                    .request_by_id(request_id, msg, timeout, is_reply)
                    .await
                    .map_err(|e| e.to_string())
            })
            .await
            .map_err(|e| format!("host RPC task failed: {e}"))?
    }

    pub(super) async fn confirm_host_ack(
        &self,
        host_id: &str,
        request_id: Uuid,
        message: WireMessage,
    ) -> Result<(), String> {
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                message,
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("expected daemon acknowledgment".into()),
        }
    }

    pub(super) fn update_confirmed_host(
        &self,
        host_id: &str,
        update: impl FnOnce(&mut HostMemoryState),
    ) {
        if let Ok(mut hosts) = self.hosts.write()
            && let Some(host) = hosts.get_mut(host_id)
        {
            update(host);
        }
        self.emit_confirmed_host_changed(host_id);
    }

    pub(super) fn emit_confirmed_host_changed(&self, host_id: &str) {
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    /// Unified request/response RPC helper backed by `HostMemoryState::pending_rpcs`.
    pub(super) async fn send_rpc<T: Send + 'static>(
        &self,
        host_id: &str,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<T, String> {
        let session = self.require_online_session(host_id)?;
        let hosts = Arc::clone(&self.hosts);
        let owned_host_id = host_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let ack_rx = match hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) if h.session.is_some() => Ok(h.pending_rpcs.register::<T>(req_id)),
                    Some(_) => Err(format!("Host disconnected before {op_label}")),
                    None => Err(format!("host `{owned_host_id}` removed")),
                },
                Err(_) => Err("host state lock poisoned".to_string()),
            };
            let ack_rx = match ack_rx {
                Ok(rx) => rx,
                Err(err) => {
                    let _ = res_tx.send(Err(err));
                    return;
                }
            };
            if let Err(e) = session.send_wire(build_wire(req_id)).await {
                if let Ok(mut guard) = hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to {op_label}: {e}")));
                return;
            }
            let out = match tokio::time::timeout(timeout, ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected while trying to {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!("Timed out waiting for daemon to {op_label}"))
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }
}
