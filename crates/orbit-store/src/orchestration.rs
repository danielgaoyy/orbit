//! Orchestration persistence layer inside `OrbitStore` (SQLite WAL):
//! - Durable finish subscriptions (cross-restart & cross-host)
//! - Host-scoped Agent Profiles
//! - Unified Cron Schedules & Heartbeats + Run Logs
//! - Daemon-to-Daemon Connected Hosts registry
//! - Idempotency request receipts
//! - Provider-native subagent descriptors & read-only timelines

mod finish_subscriptions;
mod mesh;
mod profiles;
mod provider_subagents;
mod receipts;
mod schedules;
mod schema;

pub use finish_subscriptions::StoredFinishSubscription;
pub use mesh::{
    DEFAULT_MESH_ID, MigrateMeshScopeOutcome, StoredConnectedHost, StoredMeshToken,
    ZombieFleetCleanupReport, is_auto_generated_fleet_mesh_id,
};
pub use receipts::ReceiptOutcome;
pub(crate) use schema::migrate_orchestration_schema;
