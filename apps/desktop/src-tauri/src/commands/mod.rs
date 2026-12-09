//! Domain-partitioned Tauri IPC command handlers and shared dispatch macros.

pub mod automations;
pub mod desktop_ops;
pub mod fleet;
pub mod git;
pub mod stage;
pub mod terminal;
pub mod workspace;

use std::fmt::Display;

/// Execute a blocking closure on Tokio's blocking thread pool so heavy SQLite,
/// filesystem, process, or CPU operations never stall the WebView main thread
/// or async executor workers.
pub(crate) async fn run_blocking<T, F>(task_name: &'static str, f: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce() -> T + Send + 'static,
{
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| format!("{task_name} task error: {e}"))
}

/// Execute a fallible blocking closure on Tokio's blocking thread pool, mapping
/// both join errors and domain errors into IPC error strings.
pub(crate) async fn run_blocking_try<T, E, F>(task_name: &'static str, f: F) -> Result<T, String>
where
    T: Send + 'static,
    E: Display + Send + 'static,
    F: FnOnce() -> Result<T, E> + Send + 'static,
{
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| format!("{task_name} task error: {e}"))?
        .map_err(|e| e.to_string())
}

/// Generate `#[tauri::command] pub async fn` handlers that await directly on
/// `OrbitAppCore` (which returns `Result<T, String>`).
macro_rules! core_async {
    (
        $(
            $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) -> $ret:ty => |$core:ident| $body:expr;
        )*
    ) => {
        $(
            #[allow(clippy::too_many_arguments)]
            #[tauri::command]
            pub async fn $name(
                state: ::tauri::State<'_, crate::DesktopAppState>,
                $($arg: $ty),*
            ) -> Result<$ret, String> {
                let $core = &state.core;
                $body.await
            }
        )*
    };
}

/// Generate `#[tauri::command] pub async fn` handlers that offload infallible
/// synchronous `OrbitAppCore` calls to `tokio::task::spawn_blocking`.
macro_rules! core_blocking {
    (
        $(
            $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) -> $ret:ty => |$core:ident| $body:expr;
        )*
    ) => {
        $(
            #[allow(clippy::too_many_arguments)]
            #[tauri::command]
            pub async fn $name(
                state: ::tauri::State<'_, crate::DesktopAppState>,
                $($arg: $ty),*
            ) -> Result<$ret, String> {
                let $core = ::std::sync::Arc::clone(&state.core);
                crate::commands::run_blocking(stringify!($name), move || $body).await
            }
        )*
    };
}

/// Generate `#[tauri::command] pub async fn` handlers that offload fallible
/// synchronous `OrbitAppCore` calls (`Result<T, E: Display>`) to `tokio::task::spawn_blocking`.
macro_rules! core_blocking_try {
    (
        $(
            $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) -> $ret:ty => |$core:ident| $body:expr;
        )*
    ) => {
        $(
            #[allow(clippy::too_many_arguments)]
            #[tauri::command]
            pub async fn $name(
                state: ::tauri::State<'_, crate::DesktopAppState>,
                $($arg: $ty),*
            ) -> Result<$ret, String> {
                let $core = ::std::sync::Arc::clone(&state.core);
                crate::commands::run_blocking_try(stringify!($name), move || $body).await
            }
        )*
    };
}

/// Generate lightweight synchronous `#[tauri::command] pub fn` handlers for
/// O(1) non-blocking fire-and-forget wire dispatches and order-sensitive PTY writes.
macro_rules! core_passthrough {
    (
        $(
            $name:ident ( $($arg:ident : $ty:ty),* $(,)? ) $(-> $ret:ty)? => |$core:ident| $body:expr;
        )*
    ) => {
        $(
            #[allow(clippy::too_many_arguments)]
            #[tauri::command]
            pub fn $name(
                state: ::tauri::State<'_, crate::DesktopAppState>,
                $($arg: $ty),*
            ) $(-> $ret)? {
                let $core = &state.core;
                $body
            }
        )*
    };
}

pub(crate) use {core_async, core_blocking, core_blocking_try, core_passthrough};
