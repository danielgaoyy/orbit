use super::core::OrbitHarmonyCore;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn summarize_stage_activity_wave_json(&self, req_json: String) -> Result<Option<String>> {
        self.facade
            .summarize_stage_activity_wave_json(&req_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn disambiguate_file_paths_json(&self, paths_json: String) -> Result<String> {
        self.facade
            .disambiguate_file_paths_json(&paths_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn canonical_side_question_scope_key(
        &self,
        host_id: String,
        agent_id: Option<String>,
        cwd: Option<String>,
        thread_key: Option<String>,
    ) -> String {
        self.facade.canonical_side_question_scope_key(
            &host_id,
            agent_id.as_deref(),
            cwd.as_deref(),
            thread_key.as_deref(),
        )
    }

    #[napi]
    pub fn collect_overview_side_question_entries_json(
        &self,
        threads_json: String,
    ) -> Result<String> {
        self.facade
            .collect_overview_side_question_entries_json(&threads_json)
            .map_err(Error::from_reason)
    }
}
