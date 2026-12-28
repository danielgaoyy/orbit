use super::{OhosCoreFacade, from_json_ctx, to_json};
use orbit_client_core::catalog::estimate_context_window_label;
use orbit_client_core::composer::{
    ComposerPromptDispatchInput, resolve_composer_prompt_dispatch, sanitize_composer_draft_utf8,
};
use orbit_client_core::links::{
    ExternalLinkClassification, classify_external_link, extract_inline_artifact_directives,
    is_valid_https_reference_url, parse_orbit_link_target,
};
use orbit_protocol::ProviderKind;

impl OhosCoreFacade {
    pub fn classify_external_link(&self, raw_url: &str) -> String {
        match classify_external_link(raw_url) {
            ExternalLinkClassification::Unsupported => "unsupported",
            ExternalLinkClassification::PublicWeb => "public_web",
            ExternalLinkClassification::LocalOrPrivateWeb => "local_or_private_web",
            ExternalLinkClassification::NonWebScheme => "non_web_scheme",
        }
        .to_string()
    }

    pub fn is_valid_https_reference_url(&self, raw_url: &str) -> bool {
        is_valid_https_reference_url(raw_url)
    }

    pub fn parse_orbit_link_target_json(&self, raw_href: &str) -> Result<Option<String>, String> {
        parse_orbit_link_target(raw_href)
            .map(|t| to_json(&t))
            .transpose()
    }

    pub fn extract_inline_artifact_directives_json(
        &self,
        markdown: &str,
    ) -> Result<String, String> {
        to_json(&extract_inline_artifact_directives(markdown))
    }

    pub fn resolve_composer_prompt_dispatch_json(&self, req_json: &str) -> Result<String, String> {
        let req: ComposerPromptDispatchInput =
            from_json_ctx(req_json, "composer prompt dispatch input")?;
        Ok(resolve_composer_prompt_dispatch(&req).as_str().to_string())
    }

    pub fn sanitize_composer_draft_utf8_json(
        &self,
        raw_text: &str,
        max_bytes: Option<u32>,
    ) -> Result<String, String> {
        to_json(&sanitize_composer_draft_utf8(
            raw_text,
            max_bytes.map(|n| n as usize),
        ))
    }

    pub fn estimate_context_window_label(
        &self,
        provider: &str,
        model_id: Option<&str>,
    ) -> Option<String> {
        let prov = ProviderKind::from_slug(provider)?;
        estimate_context_window_label(prov, model_id).map(ToString::to_string)
    }
}
