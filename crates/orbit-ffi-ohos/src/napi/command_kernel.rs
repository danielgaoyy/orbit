use super::core::OrbitHarmonyCore;
use super::run_mobile_deferred;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn query_slash_commands_json(&self, req_json: String) -> Result<String> {
        self.facade
            .query_slash_commands_json(&req_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn resolve_slash_input_json(&self, req_json: String) -> Result<String> {
        self.facade
            .resolve_slash_input_json(&req_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn suggest_workspace_verify_command(&self, host_id: String, cwd: String) -> Option<String> {
        self.facade.suggest_workspace_verify_command(&host_id, &cwd)
    }

    #[napi]
    pub fn compact_agent_context_v2_json(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, ()>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.compact_agent_context_v2_json(&req_json)
        })
    }
}
