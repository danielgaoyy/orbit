#[uniffi::export]
pub fn detect_diagram_kind(language: String, source: String) -> Option<FfiDiagramKind> {
    core_detect_diagram_kind(&language, &source).map(Into::into)
}

// --- Pure-Rust Catalog & Formatting Helpers Exported to Swift & Kotlin ---

#[uniffi::export]
pub fn fallback_provider_catalog(provider: FfiProviderKind) -> FfiProviderModelCatalog {
    core_fallback_provider_catalog(provider.into()).into()
}

#[uniffi::export]
pub fn fallback_provider_catalogs() -> Vec<FfiProviderModelCatalog> {
    ProviderKind::all()
        .iter()
        .copied()
        .map(|p| core_fallback_provider_catalog(p).into())
        .collect()
}

#[uniffi::export]
pub fn format_effort_label(effort: FfiReasoningEffort) -> String {
    core_format_effort_label(effort.into()).to_string()
}

#[uniffi::export]
pub fn default_effort_description(effort: FfiReasoningEffort) -> String {
    core_default_effort_description(effort.into()).to_string()
}

#[uniffi::export]
pub fn format_catalog_model_label(
    catalog: FfiProviderModelCatalog,
    raw_model_id: Option<String>,
) -> String {
    let core_cat: ProviderModelCatalog = catalog.into();
    core_format_catalog_model_label(&core_cat, raw_model_id.as_deref())
}

#[uniffi::export]
pub fn resolve_supported_effort_for_model(
    spec: Option<FfiProviderModelSpec>,
    desired: Option<FfiReasoningEffort>,
    catalog_default: Option<FfiReasoningEffort>,
) -> Option<FfiReasoningEffort> {
    let core_spec: Option<ProviderModelSpec> = spec.map(Into::into);
    core_resolve_supported_effort_for_model(
        core_spec.as_ref(),
        desired.map(Into::into),
        catalog_default.map(Into::into),
    )
    .map(Into::into)
}

#[uniffi::export]
pub fn parse_markdown_preview(markdown: String, streaming: bool) -> Vec<FfiRichBlock> {
    core_parse_markdown_blocks(&markdown, streaming)
        .into_iter()
        .map(Into::into)
        .collect()
}

#[uniffi::export]
pub fn suggest_verify_command_from_workspace_files(files: Vec<String>) -> Option<String> {
    orbit_client_core::composer::suggest_verify_command_from_workspace_files(&files)
}
