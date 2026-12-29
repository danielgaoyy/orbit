//! Strongly-typed UniFFI v0.32 native bridge for:
//! - iOS 16.4+ (`Swift` + `SwiftUI`)
//! - Android `minSdk 29` / `targetSdk 36` (`Kotlin 2` + `Jetpack Compose`)

#[macro_use]
mod conversions;
#[cfg(feature = "desktop-ffi")]
mod desktop;
mod harmony_parity;
mod mobile;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::sync::Arc;

use orbit_client_core::app_core::{
    AskSideQuestionRequest, CreateAgentRequest, OrbitAppCore, SubscribeOptions,
};
use orbit_client_core::catalog::{
    default_effort_description as core_default_effort_description,
    fallback_provider_catalog as core_fallback_provider_catalog,
    format_catalog_model_label as core_format_catalog_model_label,
    format_effort_label as core_format_effort_label,
    resolve_supported_effort_for_model as core_resolve_supported_effort_for_model,
};
use orbit_client_core::composer::ComposePromptRequest;
use orbit_client_core::contract::{
    AgentStageDeltaRequest, CancelWorkflowRunRequest, ControlGoalRunRequest, CreateSessionRequest,
    FleetSidebarRequest, MentionRankRequest, ModelSelectionRequest, StopMonitorWatchRequest,
    UpdateGoalRunRequest,
};
use orbit_client_core::diagram::detect_diagram_kind as core_detect_diagram_kind;
use orbit_client_core::export::ExportOptions;
use orbit_client_core::render::{
    DiffFileView, parse_markdown_blocks as core_parse_markdown_blocks,
};
use orbit_client_core::stage::describe_tool_detail;
use orbit_protocol::{
    AccountFailoverPolicy, AccountIsolationKind, FailoverReconcileAction, ProviderKind,
    ProviderModelCatalog, ProviderModelSpec, ScheduleNewAgentConfig, ScheduleTarget, TaskRole,
    TaskRoutingPolicy, ToolCallDetail, WorkspaceIsolation,
};

use conversions::{
    BridgeSubscriber, ffi_err, ffi_res, ffi_res_vec, ffi_vec, opt_trimmed, parse_provider,
};

// Re-export Direct C-ABI entrypoints (`orbit_abi_version`, `orbit_channel_*`, `orbit_syntax_*`)
// from `orbit-ffi-c` so `liborbit_ffi_uniffi.a` inside `OrbitCoreFFI.xcframework` carries all
// Native v3 Direct C-ABI symbols in a single unified Rust static archive (zero duplicate `rust_std`
// symbols during Phase 2-3 before UniFFI retires in Phase 4).
pub use orbit_ffi_c::ffi::*;

uniffi::setup_scaffolding!();

// Root-namespace UniFFI declarations are organized into domain files and included at the crate
// root so `module_path!()` remains `"orbit_ffi_uniffi"`, preserving exact UniFFI ABI checksums
// and generated Swift/Kotlin binding ordering with zero breaking diff.
include!("records/core.rs");
include!("records/fleet.rs");
include!("records/automation.rs");
include!("records/timeline.rs");
include!("records/stage_sidebar.rs");
include!("records/workspace_tools.rs");
include!("records/composer_requests.rs");
include!("records/usage_sync_push.rs");
include!("records/accounts.rs");
include!("records/safety_accounts.rs");
include!("records/workbench_math.rs");
include!("helpers.rs");

/// Marks the calling persistent `>= 2 MiB`-stack worker thread (e.g. an Apple `OrbitCoreExecutor`
/// lane thread) so `OrbitAppCore::run_mobile_rpc` executes directly in-place with zero per-call
/// OS thread creation.
#[uniffi::export]
pub fn orbit_mark_current_thread_large_stack() {
    orbit_client_core::app_core::mark_current_thread_has_large_stack();
}

#[derive(uniffi::Object)]
pub struct OrbitMobileCore {
    pub(crate) inner: Arc<OrbitAppCore>,
}

impl OrbitMobileCore {
    pub(crate) fn rpc<F, T, U>(&self, fut: F) -> Result<U, FfiOrbitError>
    where
        F: std::future::Future<Output = Result<T, String>> + Send,
        T: Send,
        U: From<T>,
    {
        ffi_res(self.inner.run_mobile_rpc(fut))
    }

    pub(crate) fn rpc_vec<F, T, U>(&self, fut: F) -> Result<Vec<U>, FfiOrbitError>
    where
        F: std::future::Future<Output = Result<Vec<T>, String>> + Send,
        T: Send,
        U: From<T>,
    {
        ffi_res_vec(self.inner.run_mobile_rpc(fut))
    }

    pub(crate) fn rpc_opt<F, T, U>(&self, fut: F) -> Result<Option<U>, FfiOrbitError>
    where
        F: std::future::Future<Output = Result<Option<T>, String>> + Send,
        T: Send,
        U: From<T>,
    {
        self.inner
            .run_mobile_rpc(fut)
            .map(|opt| opt.map(Into::into))
            .map_err(ffi_err)
    }

    pub(crate) fn rpc_raw<F, T>(&self, fut: F) -> Result<T, FfiOrbitError>
    where
        F: std::future::Future<Output = Result<T, String>> + Send,
        T: Send,
    {
        self.inner.run_mobile_rpc(fut).map_err(ffi_err)
    }
}

include!("methods/fleet_stage.rs");
include!("methods/session_tools.rs");
include!("methods/workspaces_acp.rs");
include!("methods/automation_sync.rs");
include!("methods/routing_accounts.rs");
