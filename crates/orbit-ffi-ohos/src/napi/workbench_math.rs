use super::core::OrbitHarmonyCore;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn validate_git_branch_name_json(&self, raw: String) -> Result<String> {
        self.facade
            .validate_git_branch_name_json(&raw)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn parse_hunk_header_json(&self, header: String) -> Result<Option<String>> {
        self.facade
            .parse_hunk_header_json(&header)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn normalize_and_validate_patch_path(&self, file_path: String) -> Result<String> {
        self.facade
            .normalize_and_validate_patch_path(&file_path)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn extract_file_hunks_json(&self, file_json: String) -> Result<String> {
        self.facade
            .extract_file_hunks_json(&file_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn build_single_hunk_patch(&self, file_path: String, hunk_json: String) -> Result<String> {
        self.facade
            .build_single_hunk_patch(&file_path, &hunk_json)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn derive_default_pr_title(
        &self,
        branch: Option<String>,
        last_commit_summary: Option<String>,
    ) -> String {
        self.facade
            .derive_default_pr_title(branch.as_deref(), last_commit_summary.as_deref())
    }

    #[napi]
    pub fn parse_board_markdown_json(&self, raw: String) -> Result<String> {
        self.facade
            .parse_board_markdown_json(&raw)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn validate_cron_expr_json(&self, expr: String) -> Result<String> {
        self.facade
            .validate_cron_expr_json(&expr)
            .map_err(Error::from_reason)
    }

    #[napi]
    pub fn describe_cron_expr(&self, expr: String) -> Option<String> {
        self.facade.describe_cron_expr(&expr)
    }

    #[napi]
    pub fn is_math_code_fence_lang(&self, language: String, raw_code: String) -> bool {
        self.facade.is_math_code_fence_lang(&language, &raw_code)
    }

    #[napi]
    pub fn preprocess_markdown_math(&self, markdown: String) -> String {
        self.facade.preprocess_markdown_math(&markdown)
    }

    #[napi]
    pub fn render_latex_to_mathml(&self, latex: String, display_block: bool) -> String {
        self.facade.render_latex_to_mathml(&latex, display_block)
    }

    #[napi]
    pub fn latex_to_unicode_fallback_json(&self, tex: String) -> Result<String> {
        self.facade
            .latex_to_unicode_fallback_json(&tex)
            .map_err(Error::from_reason)
    }
}
