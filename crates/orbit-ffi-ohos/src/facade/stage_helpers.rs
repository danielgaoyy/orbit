use super::{OhosCoreFacade, from_json_ctx, to_json};
use orbit_client_core::side_question::{
    OverviewSideQuestionThreadInput, canonical_side_question_scope_key,
    collect_overview_side_question_entries,
};
use orbit_client_core::stage::{
    StageActivityWaveInput, disambiguate_file_paths, summarize_stage_activity_wave,
};

impl OhosCoreFacade {
    pub fn summarize_stage_activity_wave_json(
        &self,
        req_json: &str,
    ) -> Result<Option<String>, String> {
        let req: StageActivityWaveInput = from_json_ctx(req_json, "stage activity wave input")?;
        summarize_stage_activity_wave(&req)
            .map(|v| to_json(&v))
            .transpose()
    }

    pub fn disambiguate_file_paths_json(&self, paths_json: &str) -> Result<String, String> {
        let paths: Vec<String> = from_json_ctx(paths_json, "file paths array")?;
        to_json(&disambiguate_file_paths(&paths))
    }

    pub fn canonical_side_question_scope_key(
        &self,
        host_id: &str,
        agent_id: Option<&str>,
        cwd: Option<&str>,
        thread_key: Option<&str>,
    ) -> String {
        canonical_side_question_scope_key(host_id, agent_id, cwd, thread_key)
    }

    pub fn collect_overview_side_question_entries_json(
        &self,
        threads_json: &str,
    ) -> Result<String, String> {
        let threads: Vec<OverviewSideQuestionThreadInput> =
            from_json_ctx(threads_json, "overview side question threads")?;
        to_json(&collect_overview_side_question_entries(&threads))
    }
}
