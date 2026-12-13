//! Unified Agent Client Protocol (ACP) JSON-RPC 2.0 driver engine shared by Generic ACP
//! (`acp_generic`) and all 9 built-in ACP providers (`acp_providers`).

pub(crate) mod actor;
pub(crate) mod handlers;
pub(crate) mod protocol;

#[cfg(all(test, unix))]
pub(crate) use actor::run_acp_actor;
pub(crate) use actor::run_acp_actor_with_readiness;
#[cfg(test)]
pub(crate) use handlers::{
    handle_acp_permission_request, handle_acp_session_update, map_acp_tool_detail,
};
pub(crate) use protocol::AcpDialect;
#[cfg(test)]
pub(crate) use protocol::{
    AcpConfigOptionMeta, AcpStreamSegmentState, BootRpcError, is_auth_or_http_error,
    is_missing_session_error, should_retry_mcp_fallback,
};
