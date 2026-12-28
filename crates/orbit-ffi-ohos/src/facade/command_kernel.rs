use super::{OhosCoreFacade, from_json_ctx, to_json};
use orbit_client_core::composer::{CommandCatalogQuery, ResolveSlashInputRequest};
use orbit_client_core::contract::CompactAgentContextRequest;

impl OhosCoreFacade {
    pub fn query_slash_commands_json(&self, req_json: &str) -> Result<String, String> {
        let req: CommandCatalogQuery = from_json_ctx(req_json, "command catalog query")?;
        to_json(&self.inner.query_slash_commands(req))
    }

    pub fn resolve_slash_input_json(&self, req_json: &str) -> Result<String, String> {
        let req: ResolveSlashInputRequest = from_json_ctx(req_json, "resolve slash input")?;
        to_json(&self.inner.resolve_slash_input(req))
    }

    pub fn suggest_workspace_verify_command(&self, host_id: &str, cwd: &str) -> Option<String> {
        self.inner.suggest_workspace_verify_command(host_id, cwd)
    }

    pub fn compact_agent_context_v2_json(&self, req_json: &str) -> Result<(), String> {
        let req: CompactAgentContextRequest =
            from_json_ctx(req_json, "compact_agent_context_v2 payload")?;
        self.inner
            .run_mobile_rpc(self.inner.compact_agent_context_with_options(
                &req.host_id,
                &req.agent_id,
                req.focus,
                req.follow_up_prompt,
            ))
    }
}
