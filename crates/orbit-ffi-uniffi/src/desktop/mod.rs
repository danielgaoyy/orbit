//! Native desktop UniFFI bridge (`--features desktop-ffi`).
//!
//! Built into all Apple slices (`macos-arm64`, `ios-arm64`, `ios-arm64-sim`) so `OrbitCoreFFI`
//! exposes a single identical Swift ABI across macOS and iOS, while Android JNI builds omit
//! `desktop-ffi` to keep generated Kotlin bindings compact.
//!
//! Platform-restricted desktop operations perform runtime checks via [`require_desktop_platform`]
//! (never `#[cfg]` on `#[uniffi::export]` signatures) so Swift ABI checksums stay 100% identical
//! between macOS and iOS slices.

mod host_ops;
mod records;
mod session_ops;
mod settings_crud;
mod terminal;
mod workbench;

#[cfg(test)]
mod tests;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use orbit_client_core::app_core::{
    OrbitAppCore, OrbitCoreOpenOptions, default_desktop_worker_threads,
};
use zeroize::Zeroizing;

use crate::conversions::{ffi_core_err, ffi_err};
use crate::{FfiOrbitError, OrbitMobileCore};

pub use records::*;

/// Desktop-capable UniFFI handle sharing the exact same `Arc<OrbitAppCore>` as [`OrbitMobileCore`].
#[derive(uniffi::Object)]
pub struct OrbitDesktopCore {
    pub(crate) inner: Arc<OrbitAppCore>,
    #[cfg(unix)]
    pub(crate) term_relays: std::sync::Mutex<
        std::collections::HashMap<String, orbit_client_core::term_relay::TermRelayHandle>,
    >,
}

impl OrbitDesktopCore {
    pub(crate) fn rpc_json<F, T>(&self, fut: F) -> Result<String, FfiOrbitError>
    where
        F: std::future::Future<Output = Result<T, String>> + Send,
        T: serde::Serialize + Send,
    {
        let value = self.inner.run_mobile_rpc(fut).map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub(crate) fn rpc_ok<F>(&self, fut: F) -> Result<(), FfiOrbitError>
    where
        F: std::future::Future<Output = Result<(), String>> + Send,
    {
        self.inner.run_mobile_rpc(fut).map_err(ffi_err)
    }

    pub(crate) fn rpc_ok_static<F>(&self, fut: F) -> Result<(), FfiOrbitError>
    where
        F: std::future::Future<Output = Result<(), String>> + Send + 'static,
    {
        self.inner
            .try_run_mobile_rpc_static(fut)
            .and_then(|r| r)
            .map_err(ffi_err)
    }
}

/// Reject pure-desktop host operations at runtime on iOS/Android while keeping exported Swift
/// signatures identical across every slice of `OrbitCoreFFI.xcframework`.
pub(crate) fn require_desktop_platform(operation: &str) -> Result<(), FfiOrbitError> {
    if cfg!(any(target_os = "ios", target_os = "android")) {
        return Err(ffi_err(format!(
            "UNSUPPORTED_PLATFORM: `{operation}` is only supported on desktop platforms"
        )));
    }
    Ok(())
}

/// Raise Tokio worker thread QoS on Apple platforms (`QOS_CLASS_USER_INITIATED = 0x19`) so a
/// `.userInteractive` / `.userInitiated` Swift caller waiting in `block_on` avoids priority
/// inversion against default-priority Rust worker threads.
#[cfg(target_vendor = "apple")]
fn apple_worker_qos_hook() -> Option<Arc<dyn Fn() + Send + Sync>> {
    // Darwin `<sys/qos.h>`: `QOS_CLASS_USER_INITIATED = 0x19`.
    const QOS_CLASS_USER_INITIATED: u32 = 0x19;
    unsafe extern "C" {
        fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
    }
    Some(Arc::new(|| {
        // SAFETY: `pthread_set_qos_class_self_np` only adjusts the calling OS thread's Darwin QoS
        // class and takes value parameters with no pointers or memory ownership transfer.
        unsafe {
            let _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
        }
    }))
}

#[cfg(not(target_vendor = "apple"))]
fn apple_worker_qos_hook() -> Option<Arc<dyn Fn() + Send + Sync>> {
    None
}

#[uniffi::export]
impl OrbitMobileCore {
    /// Open an [`OrbitMobileCore`] with full native desktop options: exclusive cross-process lock,
    /// optional 32-byte Keychain master key, optional one-time online backup seeding from a legacy
    /// unkeyed SQLite database, local daemon discovery, and desktop Tokio worker concurrency.
    #[uniffi::constructor]
    pub fn open_desktop(req: FfiDesktopOpenRequest) -> Result<Arc<Self>, FfiOrbitError> {
        let master_key = match req.master_key_bytes {
            Some(bytes) => {
                let raw = Zeroizing::new(bytes);
                if raw.len() != 32 {
                    return Err(ffi_err("expected a 32-byte master key"));
                }
                let mut arr = Zeroizing::new([0u8; 32]);
                arr.copy_from_slice(raw.as_slice());
                Some(arr)
            }
            None => None,
        };
        let worker_threads = req
            .worker_threads
            .map(|n| (n as usize).clamp(1, 8))
            .unwrap_or_else(default_desktop_worker_threads);
        let local_orbit_home = if req.auto_discover_local_daemon {
            orbit_client_core::desktop_ops::resolve_orbit_home_dir()
        } else {
            None
        };
        let opts = OrbitCoreOpenOptions {
            auto_discover_local_daemon: req.auto_discover_local_daemon,
            local_orbit_home,
            master_key,
            require_exclusive_lock: req.require_exclusive_lock,
            lock_retry_timeout: req
                .lock_retry_timeout_ms
                .map(|ms| Duration::from_millis(u64::from(ms.min(30_000)))),
            backup_seed_from: req
                .backup_seed_from
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from),
            worker_threads: Some(worker_threads),
            on_worker_thread_start: apple_worker_qos_hook(),
        };
        let inner = OrbitAppCore::open_with_options(req.db_path, opts).map_err(ffi_core_err)?;
        Ok(Arc::new(Self { inner }))
    }

    /// Obtain the [`OrbitDesktopCore`] facade sharing this core's underlying `Arc<OrbitAppCore>`.
    pub fn desktop_bridge(&self) -> Arc<OrbitDesktopCore> {
        Arc::new(OrbitDesktopCore {
            inner: Arc::clone(&self.inner),
            #[cfg(unix)]
            term_relays: std::sync::Mutex::new(std::collections::HashMap::new()),
        })
    }
}
