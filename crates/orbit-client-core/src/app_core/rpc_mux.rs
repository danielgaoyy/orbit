//! Unified request-ID-correlated RPC table (`PendingRpcTable`) and host RPC dispatch helpers.

mod replies;

use std::any::{Any, TypeId};

pub(super) use replies::try_resolve_simple_rpc;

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

    #[cfg(test)]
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

macro_rules! host_rpc_match {
    (
        $self:expr, $host_id:expr, $timeout_secs:expr, $op:literal,
        |$req_id:ident| $req_msg:expr,
        $variant:ident { $($field:ident),* $(,)? } => $out:expr
    ) => {{
        let $req_id = Uuid::new_v4();
        match $self
            .correlated_host_rpc(
                $host_id,
                $req_id,
                $req_msg,
                Duration::from_secs($timeout_secs),
                move |m| matches!(m, WireMessage::$variant { request_id: rid, .. } if *rid == $req_id),
            )
            .await?
        {
            WireMessage::$variant { $($field,)* .. } => Ok::<_, String>($out),
            _ => Err(concat!("unexpected daemon reply for ", $op).to_string()),
        }
    }};
}

macro_rules! host_rpc {
    ($self:expr, $host_id:expr, $secs:expr, $op:literal, |$req_id:ident| $msg:expr) => {
        $self
            .send_rpc(
                $host_id,
                move |$req_id| $msg,
                $op,
                Duration::from_secs($secs),
            )
            .await
    };
}

macro_rules! host_rpc_ack {
    ($self:expr, $host_id:expr, $timeout_secs:expr, $op:literal, |$req_id:ident| $req_msg:expr) => {
        host_rpc_match!($self, $host_id, $timeout_secs, $op, |$req_id| $req_msg, Ack {} => ())
    };
}

macro_rules! define_host_rpcs {
    ($(
        $(#[$meta:meta])*
        pub async fn $name:ident(
            $this:ident : &Arc<Self> $(, $arg:ident : $ty:ty)* $(,)?
        ) -> $ret:ty [ $host:expr, $secs:expr, $op:literal ] $(own($($own:ident),* $(,)?))?
            => |$req_id:ident| $msg:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub async fn $name($this: &Arc<Self> $(, $arg: $ty)*) -> Result<$ret, String> {
                $($(let $own = $own.to_string();)*)?
                host_rpc!($this, $host, $secs, $op, |$req_id| $msg)
            }
        )*
    };
}

macro_rules! define_host_match_rpcs {
    ($(
        $(#[$meta:meta])*
        pub async fn $name:ident(
            &$this:ident $(, $arg:ident : $ty:ty)* $(,)?
        ) -> $ret:ty [ $host:expr, $secs:expr, $op:literal ]
            => |$req_id:ident| $msg:expr
            => $variant:ident { $($field:ident),* $(,)? } => $out:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub async fn $name(&$this $(, $arg: $ty)*) -> Result<$ret, String> {
                host_rpc_match!(
                    $this, $host, $secs, $op, |$req_id| $msg, $variant { $($field),* } => $out
                )
            }
        )*
    };
}

macro_rules! define_blocking_rpcs {
    ($(
        pub fn $name:ident($this:ident : &Arc<Self> $(, $arg:ident : $ty:ty)* $(,)?) -> $ret:ty
            => $body:expr;
    )*) => {
        $(
            pub fn $name($this: &Arc<Self> $(, $arg: $ty)*) -> Result<$ret, String> {
                $body
            }
        )*
    };
}

struct RpcCleanupGuard<F: FnOnce(&mut HostMemoryState, Uuid)> {
    hosts: Arc<RwLock<HashMap<String, HostMemoryState>>>,
    host_id: String,
    req_id: Uuid,
    cleanup: Option<F>,
}

impl<F: FnOnce(&mut HostMemoryState, Uuid)> RpcCleanupGuard<F> {
    fn disarm(&mut self) {
        self.cleanup = None;
    }
}

impl<F: FnOnce(&mut HostMemoryState, Uuid)> Drop for RpcCleanupGuard<F> {
    fn drop(&mut self) {
        if let Some(cleanup) = self.cleanup.take()
            && let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(&self.host_id)
        {
            cleanup(h, self.req_id);
        }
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

    pub(super) async fn correlated_host_rpc_raw<F>(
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
                    .request_by_id_raw(request_id, msg, timeout, is_reply)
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

    pub(super) fn emit_fleet_and_host_changed(&self, host_id: &str) {
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit_confirmed_host_changed(host_id);
    }

    /// Unified cancellation-safe request/response RPC helper with custom state registration & cleanup.
    pub(super) async fn send_custom_rpc<T: Send + 'static>(
        &self,
        host_id: &str,
        register: impl FnOnce(
            &mut HostMemoryState,
            Uuid,
            tokio::sync::oneshot::Sender<Result<T, String>>,
        ) + Send
        + 'static,
        cleanup: impl FnOnce(&mut HostMemoryState, Uuid) + Send + 'static,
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
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) if h.session.is_some() => {
                        register(h, req_id, ack_tx);
                        None
                    }
                    Some(_) => Some(format!("Host disconnected before {op_label}")),
                    None => Some(format!("host `{owned_host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            let mut guard = RpcCleanupGuard {
                hosts,
                host_id: owned_host_id,
                req_id,
                cleanup: Some(cleanup),
            };
            let out = match tokio::time::timeout(timeout, async {
                session
                    .send_wire(build_wire(req_id))
                    .await
                    .map_err(|e| format!("failed to {op_label}: {e}"))?;
                match ack_rx.await {
                    Ok(res) => {
                        guard.disarm();
                        res
                    }
                    Err(_) => Err(format!("Host disconnected while trying to {op_label}")),
                }
            })
            .await
            {
                Ok(res) => res,
                Err(_) => Err(format!("Timed out waiting for daemon to {op_label}")),
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    /// Unified request/response RPC helper backed by `HostMemoryState::pending_rpcs`.
    pub(super) async fn send_rpc<T: Send + 'static>(
        &self,
        host_id: &str,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<T, String> {
        self.send_custom_rpc(
            host_id,
            |h, req_id, tx| h.pending_rpcs.insert_typed(req_id, tx),
            |h, req_id| {
                h.pending_rpcs.remove(&req_id);
            },
            build_wire,
            op_label,
            timeout,
        )
        .await
    }

    /// Variant of `send_rpc` that also attaches/cleans up auxiliary per-request state on `HostMemoryState`.
    pub(super) async fn send_rpc_with_hooks<T: Send + 'static>(
        &self,
        host_id: &str,
        on_register: impl FnOnce(&mut HostMemoryState, Uuid) + Send + 'static,
        on_cleanup: impl FnOnce(&mut HostMemoryState, Uuid) + Send + 'static,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<T, String> {
        self.send_custom_rpc(
            host_id,
            move |h, req_id, tx| {
                h.pending_rpcs.insert_typed(req_id, tx);
                on_register(h, req_id);
            },
            move |h, req_id| {
                h.pending_rpcs.remove(&req_id);
                on_cleanup(h, req_id);
            },
            build_wire,
            op_label,
            timeout,
        )
        .await
    }
}
