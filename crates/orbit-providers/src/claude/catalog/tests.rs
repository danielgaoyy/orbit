use super::*;

#[test]
fn fallback_catalog_fast_mode_flags() {
    let cat = fallback_claude_models();
    let opus = cat
        .models
        .iter()
        .find(|m| m.id == "claude-opus-4-6")
        .expect("opus 4.6");
    let haiku = cat
        .models
        .iter()
        .find(|m| m.id == "claude-haiku-4-5")
        .expect("haiku 4.5");
    assert!(opus.supports_fast_mode);
    assert!(!haiku.supports_fast_mode);
    assert!(claude_model_supports_fast_mode("opus"));
    assert!(claude_model_supports_fast_mode("claude-opus-4-6"));
    assert!(!claude_model_supports_fast_mode("claude-sonnet-4-6"));
    assert!(!claude_model_supports_fast_mode("sonnet"));
}

#[test]
fn parse_claude_initialize_models_deduplicates_default_and_maps_efforts_and_fast_mode() {
    let init_val = json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": "probe_init",
            "response": {
                "models": [
                    {
                        "value": "default",
                        "resolvedModel": "claude-opus-5-5",
                        "displayName": "Default (recommended)",
                        "description": "Use the default model",
                        "supportsEffort": true,
                        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                        "supportsFastMode": true
                    },
                    {
                        "value": "opus",
                        "resolvedModel": "claude-opus-5-5",
                        "displayName": "Opus 5.5",
                        "description": "Custom Opus model (claude-opus-5-5)",
                        "supportsEffort": true,
                        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                        "supportsFastMode": true
                    },
                    {
                        "value": "fable",
                        "resolvedModel": "claude-fable-5-1",
                        "displayName": "Fable",
                        "description": "Fable 5.1 · Most capable",
                        "supportsEffort": true,
                        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
                    },
                    {
                        "value": "sonnet",
                        "resolvedModel": "claude-sonnet-4-6",
                        "displayName": "Sonnet 4.6",
                        "description": "Custom Sonnet model",
                        "supportsEffort": true,
                        "supportedEffortLevels": ["off", "low", "medium", "high", "max"]
                    },
                    {
                        "value": "haiku",
                        "resolvedModel": "claude-haiku-4-5",
                        "displayName": "Haiku 4.5",
                        "description": "Custom Haiku model"
                    }
                ]
            }
        }
    });

    let cat = parse_claude_initialize_models(&init_val).expect("parsed catalog");
    assert_eq!(cat.provider, ProviderKind::ClaudeCode);
    assert_eq!(
        cat.configured_default_model.as_deref(),
        Some("claude-opus-5-5")
    );
    assert_eq!(cat.models.len(), 4);
    assert!(cat.models[0].is_default);
    assert_eq!(cat.models[0].id, "claude-opus-5-5");
    assert!(cat.models[0].supports_fast_mode);

    let fable = cat
        .models
        .iter()
        .find(|m| m.id == "claude-fable-5-1")
        .expect("fable");
    assert_eq!(fable.label, "Fable 5.1");
    assert!(!fable.supports_fast_mode);

    let sonnet = cat
        .models
        .iter()
        .find(|m| m.id == "claude-sonnet-4-6")
        .expect("sonnet");
    assert!(
        !sonnet
            .thinking_options
            .iter()
            .any(|o| o.effort == ReasoningEffort::Off),
        "unsupported Off effort must be filtered out"
    );

    let haiku = cat
        .models
        .iter()
        .find(|m| m.id == "claude-haiku-4-5")
        .expect("haiku");
    assert!(haiku.thinking_options.is_empty());
    assert_eq!(haiku.default_effort, None);
}
