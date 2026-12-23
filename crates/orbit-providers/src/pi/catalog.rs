//! Pi model discovery, fallback catalog, and thinking levels.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use orbit_protocol::{
    ProviderKind, ProviderModelCatalog, ProviderModelSpec, ReasoningEffort, ThinkingOptionSpec,
};

fn pi_thinking_options() -> Vec<ThinkingOptionSpec> {
    [
        (ReasoningEffort::Off, "Off", "Thinking disabled"),
        (ReasoningEffort::Low, "Low", "Fast & concise"),
        (ReasoningEffort::Medium, "Medium", "Balanced speed & depth"),
        (ReasoningEffort::High, "High", "Greater reasoning depth"),
        (
            ReasoningEffort::Xhigh,
            "Extra High",
            "Maximum Pi thinking budget",
        ),
    ]
    .into_iter()
    .map(|(effort, label, desc)| ThinkingOptionSpec {
        effort,
        label: label.to_string(),
        description: Some(desc.to_string()),
        is_default: effort == ReasoningEffort::Medium,
    })
    .collect()
}

fn pi_default_model() -> ProviderModelSpec {
    ProviderModelSpec {
        id: "default".to_string(),
        label: "Pi Default".to_string(),
        description: "Active model configured in Pi CLI".to_string(),
        is_default: true,
        default_effort: Some(ReasoningEffort::Medium),
        thinking_options: pi_thinking_options(),
        supports_fast_mode: false,
    }
}

/// Instant fallback model catalog for Pi (no subprocess startup delay).
pub fn fallback_pi_models() -> ProviderModelCatalog {
    ProviderModelCatalog {
        provider: ProviderKind::Pi,
        configured_default_model: Some("default".to_string()),
        configured_default_effort: Some(ReasoningEffort::Medium),
        models: vec![
            pi_default_model(),
            ProviderModelSpec {
                id: "anthropic/claude-sonnet-4-5".to_string(),
                label: "Claude Sonnet 4.5".to_string(),
                description: "Anthropic Sonnet via Pi".to_string(),
                is_default: false,
                default_effort: Some(ReasoningEffort::Medium),
                thinking_options: pi_thinking_options(),
                supports_fast_mode: false,
            },
            ProviderModelSpec {
                id: "openai/gpt-5".to_string(),
                label: "GPT-5".to_string(),
                description: "OpenAI flagship via Pi".to_string(),
                is_default: false,
                default_effort: Some(ReasoningEffort::Medium),
                thinking_options: pi_thinking_options(),
                supports_fast_mode: false,
            },
        ],
    }
}

/// Parse `pi --list-models` tabular stdout into a live [`ProviderModelCatalog`].
pub fn parse_pi_list_models_output(stdout: &str) -> Option<ProviderModelCatalog> {
    struct ParsedPiModelRow {
        provider_name: String,
        model_name: String,
        ctx: Option<String>,
        max_out: Option<String>,
        supports_thinking: bool,
    }

    let mut rows: Vec<ParsedPiModelRow> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for raw_line in stdout.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty()
            || trimmed.starts_with('-')
            || trimmed.starts_with('=')
            || trimmed.starts_with("No models")
        {
            continue;
        }
        let cols: Vec<&str> = trimmed.split_whitespace().collect();
        if cols.len() < 2 {
            continue;
        }
        if cols[0].eq_ignore_ascii_case("provider") && cols[1].eq_ignore_ascii_case("model") {
            continue;
        }
        let provider_name = cols[0].trim();
        let model_name = cols[1].trim();
        if provider_name.is_empty() || model_name.is_empty() {
            continue;
        }
        let full_id = format!("{provider_name}/{model_name}");
        if !seen_ids.insert(full_id.to_ascii_lowercase()) {
            continue;
        }
        let ctx = cols.get(2).map(|s| (*s).to_string());
        let max_out = cols.get(3).map(|s| (*s).to_string());
        let supports_thinking = cols
            .get(4)
            .is_some_and(|s| matches!(s.to_ascii_lowercase().as_str(), "yes" | "true" | "1"));
        rows.push(ParsedPiModelRow {
            provider_name: provider_name.to_string(),
            model_name: model_name.to_string(),
            ctx,
            max_out,
            supports_thinking,
        });
    }

    if rows.is_empty() {
        return None;
    }

    let mut model_name_counts = HashMap::<String, usize>::new();
    for row in &rows {
        *model_name_counts
            .entry(row.model_name.to_ascii_lowercase())
            .or_insert(0) += 1;
    }

    let mut models = Vec::with_capacity(rows.len() + 1);
    models.push(pi_default_model());

    for ParsedPiModelRow {
        provider_name,
        model_name,
        ctx,
        max_out,
        supports_thinking,
    } in rows
    {
        let duplicate_name = model_name_counts
            .get(&model_name.to_ascii_lowercase())
            .copied()
            .unwrap_or(0)
            > 1;
        let label = if duplicate_name {
            format!("{model_name} ({provider_name})")
        } else {
            model_name.clone()
        };
        let mut desc_parts = vec![provider_name.clone()];
        if let Some(c) = ctx.filter(|s| !s.is_empty() && s != "-") {
            desc_parts.push(format!("ctx {c}"));
        }
        if let Some(m) = max_out.filter(|s| !s.is_empty() && s != "-") {
            desc_parts.push(format!("max {m}"));
        }
        models.push(ProviderModelSpec {
            id: format!("{provider_name}/{model_name}"),
            label,
            description: desc_parts.join(" · "),
            is_default: false,
            default_effort: supports_thinking.then_some(ReasoningEffort::Medium),
            thinking_options: if supports_thinking {
                pi_thinking_options()
            } else {
                Vec::new()
            },
            supports_fast_mode: false,
        });
    }

    Some(ProviderModelCatalog {
        provider: ProviderKind::Pi,
        configured_default_model: Some("default".to_string()),
        configured_default_effort: Some(ReasoningEffort::Medium),
        models,
    })
}

/// Probe live configured models from `pi --list-models`, falling back to `fallback_pi_models()`.
pub async fn probe_pi_models(executable: Option<&Path>) -> ProviderModelCatalog {
    let Some(exe) = executable else {
        return fallback_pi_models();
    };
    let launch = crate::resolve_executable_for_launch(exe);
    let mut cmd = launch.to_tokio_command(&["--list-models".to_string()]);
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_login_shell_env_async(&mut cmd).await;
    cmd.env("NO_COLOR", "1");
    cmd.env("CI", "1");

    let Ok(output) = tokio::time::timeout(std::time::Duration::from_secs(8), cmd.output()).await
    else {
        return fallback_pi_models();
    };
    let Ok(out) = output else {
        return fallback_pi_models();
    };
    if !out.status.success() {
        return fallback_pi_models();
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    parse_pi_list_models_output(&stdout).unwrap_or_else(fallback_pi_models)
}

pub fn pi_thinking_level(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off => "off",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh | ReasoningEffort::Max | ReasoningEffort::Ultra => "xhigh",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_pi_list_models_parses_tabular_output_with_thinking_flags() {
        let sample = "\
    provider   model                     context  max-out  thinking  images
    glm-spark  GLM-5.3-Flash-EXL3        262.1K   32.8K    yes       yes
    openai     gpt-5-mini                128K     16K      no        yes
    ";
        let cat = parse_pi_list_models_output(sample).expect("parsed pi models");
        assert_eq!(cat.provider, ProviderKind::Pi);
        assert_eq!(cat.models.len(), 3);
        assert_eq!(cat.models[0].id, "default");
        assert_eq!(cat.models[0], fallback_pi_models().models[0]);
        assert_eq!(cat.models[1].id, "glm-spark/GLM-5.3-Flash-EXL3");
        assert!(!cat.models[1].thinking_options.is_empty());
        assert_eq!(
            cat.models[1].thinking_options,
            cat.models[0].thinking_options
        );
        assert_eq!(cat.models[2].id, "openai/gpt-5-mini");
        assert!(cat.models[2].thinking_options.is_empty());
    }
}
