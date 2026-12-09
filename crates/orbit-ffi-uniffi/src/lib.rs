//! Strongly-typed UniFFI v0.32 native bridge for:
//! - iOS 16.4+ (`Swift` + `SwiftUI`)
//! - Android `minSdk 29` / `targetSdk 36` (`Kotlin 2` + `Jetpack Compose`)

mod conversions;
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
    ProviderModelCatalog, ProviderModelSpec, QaBudget, QaCheckCriterion, ScheduleNewAgentConfig,
    ScheduleTarget, TaskRole, TaskRoutingPolicy, ToolCallDetail, WorkspaceIsolation,
};

use conversions::BridgeSubscriber;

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
include!("helpers.rs");

#[derive(uniffi::Object)]
pub struct OrbitMobileCore {
    pub(crate) inner: Arc<OrbitAppCore>,
}

include!("methods/fleet_stage.rs");
include!("methods/session_tools.rs");
include!("methods/workspaces_acp.rs");
include!("methods/automation_sync.rs");
include!("methods/routing_accounts.rs");
