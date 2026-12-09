//! Unified Actor interface (`DriverCommand` / `DriverEvent`) and shared driver runtime primitives
//! used by Antigravity, Codex, Claude Code, Pi, and the Unified ACP Engine.

mod actor_common;
mod attribution;
mod control_ops;
mod reattach;
mod receipts;
mod rpc_registry;
mod runtime;
mod types;

#[cfg(test)]
mod tests;

pub(crate) use actor_common::*;
pub use attribution::*;
pub use control_ops::*;
pub(crate) use control_ops::{PlannedControlStep, submit_planned_control_batch};
pub use reattach::*;
pub use receipts::*;
pub use rpc_registry::*;
pub use runtime::*;
pub(crate) use runtime::{
    ProcessGroupDropGuard, configure_isolated_process_group, spawn_or_sync_terminate_live_pgid,
    terminate_live_pgid_escalating, terminate_process_group_async, terminate_process_group_sync,
};
pub use types::*;
