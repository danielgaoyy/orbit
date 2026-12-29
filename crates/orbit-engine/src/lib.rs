//! `orbit-engine` — Headless Multi-Host System & Protocol Core for Orbit Native v3
//! (`#![forbid(unsafe_code)]`).
//!
//! Layers cleanly beneath all 4 pure-native clients (`apps/macos`, `apps/ios`,
//! `apps/android`, `apps/harmony`) and `orbit-cli`:
//! - Re-exports the single authoritative headless domain modules (`catalog`, `cloud_sync`,
//!   `composer`, `contract`, `desktop_ops`, `links`, `local_daemon`, `math`, `personal_agent`,
//!   `relay_discovery`, `safety`, `side_question`, `sidebar`, `subagents`, `workbench`) with
//!   **zero duplicated business logic**.
//! - Provides generation-counted `(HostSlot, HostGen, AgentHandle, TurnSlot)` interning
//!   ([`FleetSlotInterner`]), zero-string-clone binary `Turn` / `StepGroup` indexing
//!   ([`TurnStepIndex`]), unified zero-WebView Diagram & 2D LaTeX Math [`OrbitVectorDisplayList`]
//!   compilation, platform-aware client DB path resolution ([`resolve_client_db_path`]), and
//!   automated golden conformance suite generation ([`conformance`]).

#![forbid(unsafe_code)]

pub mod conformance;
pub mod db_path;
pub mod interner;
pub mod turn_index;
pub mod vector_service;

pub use db_path::{
    CLI_CLIENT_DB_FILENAME, ClientDbPlatform, LEGACY_TAURI_DB_FILENAME, MACOS_CLIENT_DB_FILENAME,
    resolve_client_db_path, resolve_client_db_path_for_platform, resolve_legacy_seed_db_path,
    resolve_native_gui_db_path,
};
pub use interner::FleetSlotInterner;
pub use turn_index::{
    OrbitStepGroupBoundaryC, OrbitTurnBoundaryC, TURN_FLAG_AWAITING_INPUT,
    TURN_FLAG_HAS_MID_TURN_STEER, TURN_FLAG_IS_COMPACTION, TURN_FLAG_IS_STREAMING, TurnStepIndex,
    build_turn_step_index,
};
pub use vector_service::{
    EngineVectorError, render_diagram_to_display_list, render_math_to_display_list,
};

// Re-export authoritative headless domain services so Native v3 clients & CLI depend on a single
// `orbit-engine` crate without pulling `syntect` or `vt100` view trees.
pub use orbit_client_core::{
    HostConnectionState, HostRouteMode, SavedHostProfile, accounts_projection, catalog, composer,
    contract, diagram, export, links, math, personal_agent, safety, side_question, sidebar,
    subagents, viewmodel, workbench,
};

#[cfg(feature = "native")]
pub use orbit_client_core::{cloud_sync, desktop_ops, local_daemon, logging, relay_discovery};

#[cfg(feature = "app-core")]
pub use orbit_client_core::app_core;
