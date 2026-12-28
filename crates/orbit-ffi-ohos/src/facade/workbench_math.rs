use super::{OhosCoreFacade, from_json_ctx, to_json};
use orbit_client_core::math::{
    MathDisplay, is_math_code_fence_lang, latex_to_unicode_fallback, preprocess_markdown_math,
    render_latex_to_mathml,
};
use orbit_client_core::render::DiffFileView;
use orbit_client_core::workbench::{
    DiffHunkInput, build_single_hunk_patch, check_git_branch_name, derive_default_pr_title,
    describe_cron_expr, extract_file_hunks, normalize_and_validate_patch_path,
    parse_board_markdown, parse_hunk_header, validate_cron_expr,
};

impl OhosCoreFacade {
    pub fn validate_git_branch_name_json(&self, raw: &str) -> Result<String, String> {
        to_json(&check_git_branch_name(raw))
    }

    pub fn parse_hunk_header_json(&self, header: &str) -> Result<Option<String>, String> {
        parse_hunk_header(header).map(|h| to_json(&h)).transpose()
    }

    pub fn normalize_and_validate_patch_path(&self, file_path: &str) -> Result<String, String> {
        normalize_and_validate_patch_path(file_path)
    }

    pub fn extract_file_hunks_json(&self, file_json: &str) -> Result<String, String> {
        let file: DiffFileView = from_json_ctx(file_json, "diff file view")?;
        to_json(&extract_file_hunks(&file))
    }

    pub fn build_single_hunk_patch(
        &self,
        file_path: &str,
        hunk_json: &str,
    ) -> Result<String, String> {
        let hunk: DiffHunkInput = from_json_ctx(hunk_json, "diff hunk input")?;
        build_single_hunk_patch(file_path, &hunk)
    }

    pub fn derive_default_pr_title(
        &self,
        branch: Option<&str>,
        last_commit_summary: Option<&str>,
    ) -> String {
        derive_default_pr_title(branch, last_commit_summary)
    }

    pub fn parse_board_markdown_json(&self, raw: &str) -> Result<String, String> {
        to_json(&parse_board_markdown(raw))
    }

    pub fn validate_cron_expr_json(&self, expr: &str) -> Result<String, String> {
        to_json(&validate_cron_expr(expr))
    }

    pub fn describe_cron_expr(&self, expr: &str) -> Option<String> {
        describe_cron_expr(expr)
    }

    pub fn is_math_code_fence_lang(&self, language: &str, raw_code: &str) -> bool {
        is_math_code_fence_lang(language, raw_code)
    }

    pub fn preprocess_markdown_math(&self, markdown: &str) -> String {
        preprocess_markdown_math(markdown)
    }

    pub fn render_latex_to_mathml(&self, latex: &str, display_block: bool) -> String {
        let mode = if display_block {
            MathDisplay::Block
        } else {
            MathDisplay::Inline
        };
        render_latex_to_mathml(latex, mode)
    }

    pub fn latex_to_unicode_fallback_json(&self, tex: &str) -> Result<String, String> {
        to_json(&latex_to_unicode_fallback(tex))
    }
}
