use super::core::OrbitHarmonyCore;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn classify_external_link(&self, raw_url: String) -> String {
        self.facade.classify_external_link(&raw_url)
    }

    #[napi]
    pub fn is_valid_https_reference_url(&self, raw_url: String) -> bool {
        self.facade.is_valid_https_reference_url(&raw_url)
    }

    #[napi]
    pub fn parse_orbit_link_target_json(&self, raw_href: String) -> Result<Option<String>> {
        self.facade
            .parse_orbit_link_target_json(&raw_href)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn extract_inline_artifact_directives_json(&self, markdown: String) -> Result<String> {
        self.facade
            .extract_inline_artifact_directives_json(&markdown)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn resolve_composer_prompt_dispatch_json(&self, req_json: String) -> Result<String> {
        self.facade
            .resolve_composer_prompt_dispatch_json(&req_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn sanitize_composer_draft_utf8_json(
        &self,
        raw_text: String,
        max_bytes: Option<u32>,
    ) -> Result<String> {
        self.facade
            .sanitize_composer_draft_utf8_json(&raw_text, max_bytes)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn estimate_context_window_label(
        &self,
        provider: String,
        model_id: Option<String>,
    ) -> Option<String> {
        self.facade
            .estimate_context_window_label(&provider, model_id.as_deref())
    }
}
