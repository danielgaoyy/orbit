//! Group B: Pull-based raw binary PTY streaming (`FfiTerminalByteStream`) and desktop terminal
//! slot control.
//!
//! Design invariant (RFC §3.3 & §5.3): NEVER push bytes into a foreign Swift callback from
//! `handle_inbound_terminal` (which holds the `hosts` write lock). Instead, callers drain
//! [`FfiTerminalByteStream::next_chunk`] from a dedicated background reader thread; `close()` and
//! `Drop` unsubscribe immediately in O(1) without locking the reader mutex, waking any blocked
//! waiter cleanly.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use orbit_client_core::app_core::{OrbitAppCore, TerminalBinaryReceiver};

use crate::FfiOrbitError;
use crate::conversions::ffi_err;
use crate::desktop::{FfiTerminalByteChunk, OrbitDesktopCore};

/// Pull-based raw binary PTY stream bound to a single `(host_id, terminal_id / slot)` surface.
///
/// Note: holds an `Arc<OrbitAppCore>` reference; drop all stream/bridge handles before tearing
/// down and immediately reopening the same exclusive-locked desktop database.
#[derive(uniffi::Object)]
pub struct FfiTerminalByteStream {
    inner: Arc<OrbitAppCore>,
    subscription_id: String,
    closed: AtomicBool,
    rx: tokio::sync::Mutex<Option<TerminalBinaryReceiver>>,
}

impl FfiTerminalByteStream {
    pub(crate) fn new(inner: Arc<OrbitAppCore>, rx: TerminalBinaryReceiver) -> Self {
        let subscription_id = rx.subscription_id().to_string();
        Self {
            inner,
            subscription_id,
            closed: AtomicBool::new(false),
            rx: tokio::sync::Mutex::new(Some(rx)),
        }
    }
}

impl Drop for FfiTerminalByteStream {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::SeqCst);
        self.inner
            .unsubscribe_terminal_binary(&self.subscription_id);
    }
}

#[uniffi::export]
impl FfiTerminalByteStream {
    pub fn subscription_id(&self) -> String {
        self.subscription_id.clone()
    }

    /// Close this stream immediately (lock-free w.r.t. an in-flight `next_chunk` call), waking any
    /// blocked consumer thread with `closed = true`.
    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.inner
            .unsubscribe_terminal_binary(&self.subscription_id);
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Pull the next coalesced raw PTY byte chunk, waiting at most `timeout_ms` (`1..=30000`).
    ///
    /// - Fast-paths already-buffered bytes via non-blocking `try_recv_chunk` with zero async cost.
    /// - Uses `block_on_shallow` (zero per-call OS thread spawn) and rejects calls from Tokio
    ///   worker threads or concurrent readers on the same stream.
    /// - Returns `Ok(Some(chunk))` with `chunk.closed == false` when bytes are ready.
    /// - Returns `Ok(Some(chunk))` with `chunk.closed == true` once unsubscribed or closed.
    /// - Returns `Ok(None)` when `timeout_ms` elapses with no new bytes and the stream is still open.
    pub fn next_chunk(
        &self,
        timeout_ms: u32,
    ) -> Result<Option<FfiTerminalByteChunk>, FfiOrbitError> {
        if self.closed.load(Ordering::SeqCst) {
            return Ok(Some(FfiTerminalByteChunk {
                bytes: Vec::new(),
                is_resync: false,
                closed: true,
            }));
        }
        let mut guard = self.rx.try_lock().map_err(|_| {
            ffi_err(
                "CONCURRENT_READER: another thread is already pulling from this terminal stream",
            )
        })?;
        let Some(rx) = guard.as_mut() else {
            self.closed.store(true, Ordering::SeqCst);
            return Ok(Some(FfiTerminalByteChunk {
                bytes: Vec::new(),
                is_resync: false,
                closed: true,
            }));
        };
        if let Some(chunk) = rx.try_recv_chunk() {
            return Ok(Some(FfiTerminalByteChunk {
                bytes: chunk.bytes,
                is_resync: chunk.is_resync,
                closed: false,
            }));
        }
        if rx.is_closed() {
            self.closed.store(true, Ordering::SeqCst);
            *guard = None;
            return Ok(Some(FfiTerminalByteChunk {
                bytes: Vec::new(),
                is_resync: false,
                closed: true,
            }));
        }
        let clamped_ms = u64::from(timeout_ms.clamp(1, 30_000));
        let wait_result = self
            .inner
            .block_on_shallow(async {
                tokio::time::timeout(Duration::from_millis(clamped_ms), rx.recv_chunk()).await
            })
            .map_err(ffi_err)?;

        match wait_result {
            Ok(Some(chunk)) => Ok(Some(FfiTerminalByteChunk {
                bytes: chunk.bytes,
                is_resync: chunk.is_resync,
                closed: false,
            })),
            Ok(None) => {
                self.closed.store(true, Ordering::SeqCst);
                *guard = None;
                Ok(Some(FfiTerminalByteChunk {
                    bytes: Vec::new(),
                    is_resync: false,
                    closed: true,
                }))
            }
            Err(_elapsed) => {
                if self.closed.load(Ordering::SeqCst) {
                    *guard = None;
                    Ok(Some(FfiTerminalByteChunk {
                        bytes: Vec::new(),
                        is_resync: false,
                        closed: true,
                    }))
                } else {
                    Ok(None)
                }
            }
        }
    }
}

#[uniffi::export]
impl OrbitDesktopCore {
    /// Open a pull-based raw binary PTY stream for `(host_id, terminal_id)` with optional fallback
    /// wire slot. Bind the returned [`FfiTerminalByteStream`] to the terminal surface's lifetime so
    /// reparenting across windows never re-subscribes or duplicates history replay.
    pub fn open_terminal_byte_stream(
        &self,
        host_id: String,
        terminal_id: String,
        slot_fallback: Option<u8>,
    ) -> Result<Arc<FfiTerminalByteStream>, FfiOrbitError> {
        let host = host_id.trim();
        let tid = terminal_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        if tid.is_empty() && slot_fallback.is_none() {
            return Err(ffi_err("terminal_id or slot_fallback is required"));
        }
        let rx = self
            .inner
            .subscribe_terminal_binary_with_slot(host, tid, slot_fallback);
        Ok(Arc::new(FfiTerminalByteStream::new(
            Arc::clone(&self.inner),
            rx,
        )))
    }

    /// Ensure `(host_id, terminal_id)` is attached to a wire slot and return its slot number.
    pub fn ensure_terminal_slot(
        &self,
        host_id: String,
        terminal_id: String,
    ) -> Result<u8, FfiOrbitError> {
        let host = host_id.trim();
        let tid = terminal_id.trim();
        if host.is_empty() || tid.is_empty() {
            return Err(ffi_err("host_id and terminal_id are required"));
        }
        self.inner
            .ensure_terminal_attached_checked(host, tid)
            .map_err(ffi_err)
    }

    /// Write raw PTY input bytes (mapped from Swift `Data`) to an attached wire slot (`1..=250`)
    /// with fail-closed generation/binding validation.
    pub fn write_terminal_input_bytes(
        &self,
        host_id: String,
        slot: u8,
        bytes: Vec<u8>,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        if !(1..=250).contains(&slot) {
            return Err(ffi_err("slot must be in 1..=250"));
        }
        if bytes.is_empty() {
            return Ok(());
        }
        self.rpc_ok(
            self.inner
                .write_terminal_input_slot_checked(host, slot, &bytes),
        )
    }

    /// Write raw PTY input bytes addressed by `(host_id, terminal_id)`.
    pub fn write_terminal_input_by_id_bytes(
        &self,
        host_id: String,
        terminal_id: String,
        bytes: Vec<u8>,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        let tid = terminal_id.trim();
        if host.is_empty() || tid.is_empty() {
            return Err(ffi_err("host_id and terminal_id are required"));
        }
        if bytes.is_empty() {
            return Ok(());
        }
        self.rpc_ok(self.inner.write_terminal_input_checked(host, tid, &bytes))
    }

    /// Propagate viewport dimensions (`cols x rows`) for a bound terminal slot (`1..=250`).
    pub fn resize_terminal_slot_checked(
        &self,
        host_id: String,
        slot: u8,
        cols: u16,
        rows: u16,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        if !(1..=250).contains(&slot) {
            return Err(ffi_err("slot must be in 1..=250"));
        }
        self.inner
            .resize_terminal_slot(host, slot, cols.clamp(20, 500), rows.clamp(4, 200));
        Ok(())
    }
}
