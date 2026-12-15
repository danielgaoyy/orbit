use super::*;

#[test]
fn codex_catalog_marks_gpt5_and_codex_models_as_fast_capable() {
    assert!(codex_model_supports_fast_mode("gpt-5.4", None));
    assert!(codex_model_supports_fast_mode("gpt-5.3-codex", None));
    assert!(codex_model_supports_fast_mode("gpt-6.2-sol", None));
    assert!(!codex_model_supports_fast_mode("gpt-oss-120b", None));
    assert!(!codex_model_supports_fast_mode("o3-mini", None));
    assert!(codex_model_supports_fast_mode(
        "custom-model",
        Some(&json!({ "supportedServiceTiers": ["standard", "fast"] }))
    ));
    assert!(codex_model_supports_fast_mode(
        "custom-model",
        Some(&json!({ "additionalSpeedTiers": ["fast"] }))
    ));
    assert!(codex_model_supports_fast_mode(
        "custom-model",
        Some(&json!({ "serviceTiers": [{ "id": "priority", "name": "Fast" }] }))
    ));
    assert!(!codex_model_supports_fast_mode(
        "gpt-6.1-terra",
        Some(&json!({ "additionalSpeedTiers": [], "serviceTiers": [] }))
    ));
    assert!(!codex_model_supports_fast_mode(
        "gpt-5.4",
        Some(&json!({ "supportsFastMode": false }))
    ));
}

#[test]
fn codex_default_effort_clamps_configured_ultra_on_luna_without_fabricating_option() {
    let luna_entries = vec![
        (ReasoningEffort::Low, None),
        (ReasoningEffort::Medium, None),
        (ReasoningEffort::High, None),
        (ReasoningEffort::Xhigh, None),
        (ReasoningEffort::Max, None),
    ];
    let resolved = resolve_codex_model_default_effort(
        &luna_entries,
        Some(ReasoningEffort::Ultra),
        Some(ReasoningEffort::Medium),
    );
    assert_eq!(resolved, Some(ReasoningEffort::Medium));
    let opts = build_codex_thinking_options(&luna_entries, resolved);
    assert!(
        !opts.iter().any(|o| o.effort == ReasoningEffort::Ultra),
        "unsupported Ultra must NOT be fabricated onto luna thinking_options"
    );
    assert!(
        opts.iter()
            .any(|o| o.effort == ReasoningEffort::Medium && o.is_default)
    );
}
