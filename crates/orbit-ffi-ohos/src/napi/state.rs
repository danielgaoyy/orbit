use super::core::OrbitHarmonyCore;
use super::run_mobile_deferred;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn personal_agent_briefing_json(
        &self,
        primary_router_host_id: Option<String>,
    ) -> Result<String> {
        self.facade
            .personal_agent_briefing_json(primary_router_host_id)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn personal_agent_briefing_json_async(
        &self,
        env: Env,
        primary_router_host_id: Option<String>,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.personal_agent_briefing_json(primary_router_host_id)
        })
    }

    #[napi]
    pub fn search_messages_json_async(
        &self,
        env: Env,
        query: String,
        limit: Option<u32>,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.search_messages_json(&query, limit)
        })
    }

    #[napi]
    pub fn highlight_workspace_code_json_async(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.highlight_workspace_code_json(&req_json)
        })
    }

    #[napi]
    pub fn provider_subagent_turns_json_async(
        &self,
        env: Env,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        fallback_prompt: Option<String>,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.provider_subagent_turns_json(
                host_id,
                parent_agent_id,
                subagent_id,
                fallback_prompt,
            )
        })
    }

    #[napi]
    pub fn workspace_files_json_async(
        &self,
        env: Env,
        host_id: String,
        cwd: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.workspace_files_json(&host_id, &cwd)
        })
    }

    #[napi]
    pub fn agent_stage_turns_slice_json(
        &self,
        host_id: String,
        agent_id: String,
        start_turn_index: u32,
        count: u32,
    ) -> Result<String> {
        self.facade
            .agent_stage_turns_slice_json(&host_id, &agent_id, start_turn_index, count)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn list_personal_agent_activity_json(
        &self,
        env: Env,
        host_id: String,
        limit: u32,
        since_ms: Option<i64>,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.list_personal_agent_activity_json(&host_id, limit, since_ms)
        })
    }

    #[napi]
    pub fn fleet_overview_json_async(&self, env: Env) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, |facade| facade.fleet_overview_json())
    }

    #[napi]
    pub fn host_detail_json_async(
        &self,
        env: Env,
        host_id: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.host_detail_json(&host_id)
        })
    }

    #[napi]
    pub fn fleet_sidebar_by_request_json_async(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.fleet_sidebar_by_request_json(&req_json)
        })
    }

    #[napi]
    pub fn agent_stage_delta_by_request_json_async(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.agent_stage_delta_by_request_json(&req_json)
        })
    }

    #[napi]
    pub fn get_composer_draft_json(&self, draft_key: String) -> Result<Option<String>> {
        self.facade
            .get_composer_draft_json(&draft_key)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn set_composer_draft(&self, draft_key: String, draft_json: String) -> Result<()> {
        self.facade
            .set_composer_draft(&draft_key, &draft_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn delete_composer_draft(&self, draft_key: String) -> Result<()> {
        self.facade
            .delete_composer_draft(&draft_key)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn agent_stage_turns_slice_json_async(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
        start_turn_index: u32,
        count: u32,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.agent_stage_turns_slice_json(&host_id, &agent_id, start_turn_index, count)
        })
    }

    #[napi]
    pub fn agent_stage_prepend_delta_json_async(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.agent_stage_prepend_delta_json(&req_json)
        })
    }

    #[napi]
    pub fn load_older_agent_timeline_async(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
        limit_events: u32,
    ) -> Result<PromiseRaw<'_, bool>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            Ok(facade.load_older_agent_timeline(&host_id, &agent_id, limit_events))
        })
    }

    #[napi]
    pub fn open_agent_timeline_async(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
    ) -> Result<PromiseRaw<'_, bool>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.open_agent_timeline(&host_id, &agent_id);
            Ok(true)
        })
    }

    #[napi]
    pub fn prewarm_agent_timeline_async(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
        fetch_remote: bool,
        warm_stage_cache: bool,
    ) -> Result<PromiseRaw<'_, bool>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            Ok(facade.prewarm_agent_timeline(&host_id, &agent_id, fetch_remote, warm_stage_cache))
        })
    }
}
