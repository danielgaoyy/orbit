//! Claude Code model discovery, fallback catalog, and model capabilities.

use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use orbit_protocol::{
    ProviderKind, ProviderModelCatalog, ProviderModelSpec, ReasoningEffort, ThinkingOptionSpec,
};
use serde_json::{Value, json};

pub fn claude_model_supports_fast_mode(model_id: &str) -> bool {
    let trimmed = model_id.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    if let Some(row) = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(&lower))
    {
        return row.supports_fast_mode;
    }
    if lower == "opus" {
        return true;
    }
    if lower.starts_with("claude-opus-") {
        return lower.starts_with("claude-opus-4-6")
            || lower.starts_with("claude-opus-4.6")
            || lower.starts_with("claude-opus-4-8")
            || lower.starts_with("claude-opus-4.8")
            || lower.starts_with("claude-opus-5")
            || lower.starts_with("claude-opus-6");
    }
    false
}

// --- Paseo-Aligned Claude Code First-Party Model Manifest (`model-manifest.ts`) ---

struct ClaudeManifestRow {
    id: &'static str,
    label: &'static str,
    description: &'static str,
    min_version: Option<(u32, u32, u32)>,
    default_priority: u8,
    default_effort: Option<ReasoningEffort>,
    efforts: &'static [ReasoningEffort],
    supports_fast_mode: bool,
}

const EFFORTS_XHIGH: &[ReasoningEffort] = &[
    ReasoningEffort::Low,
    ReasoningEffort::Medium,
    ReasoningEffort::High,
    ReasoningEffort::Xhigh,
    ReasoningEffort::Max,
];

const EFFORTS_STANDARD: &[ReasoningEffort] = &[
    ReasoningEffort::Low,
    ReasoningEffort::Medium,
    ReasoningEffort::High,
    ReasoningEffort::Max,
];

const CLAUDE_MANIFEST: &[ClaudeManifestRow] = &[
    ClaudeManifestRow {
        id: "claude-opus-5-5",
        label: "Opus 5.5",
        description: "Opus 5.5 · Latest release",
        min_version: Some((2, 1, 280)),
        default_priority: 3,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-fable-5-2",
        label: "Fable 5.2",
        description: "Fable 5.2 · Most powerful model",
        min_version: Some((2, 1, 321)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-5-5",
        label: "Sonnet 5.5",
        description: "Sonnet 5.5 · Best for everyday tasks",
        min_version: Some((2, 1, 284)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-haiku-5-5",
        label: "Haiku 5.5",
        description: "Haiku 5.5 · Fastest for quick answers",
        min_version: Some((2, 1, 293)),
        default_priority: 0,
        default_effort: Some(ReasoningEffort::Medium),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-opus-5",
        label: "Opus 5",
        description: "Opus 5 · Previous release",
        min_version: Some((2, 1, 219)),
        default_priority: 2,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-fable-5-1",
        label: "Fable 5.1",
        description: "Fable 5.1 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-5",
        label: "Sonnet 5",
        description: "Sonnet 5 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-opus-4-8",
        label: "Opus 4.8",
        description: "Opus 4.8 · Previous release",
        min_version: None,
        default_priority: 1,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_XHIGH,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-opus-4-6",
        label: "Opus 4.6",
        description: "Opus 4.6 · Most capable for complex work",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_STANDARD,
        supports_fast_mode: true,
    },
    ClaudeManifestRow {
        id: "claude-sonnet-4-6",
        label: "Sonnet 4.6",
        description: "Sonnet 4.6 · Best for everyday tasks",
        min_version: None,
        default_priority: 0,
        default_effort: Some(ReasoningEffort::High),
        efforts: EFFORTS_STANDARD,
        supports_fast_mode: false,
    },
    ClaudeManifestRow {
        id: "claude-haiku-4-5",
        label: "Haiku 4.5",
        description: "Haiku 4.5 · Previous release",
        min_version: None,
        default_priority: 0,
        default_effort: None,
        efforts: &[],
        supports_fast_mode: false,
    },
];

fn parse_semver_prefix(raw: &str) -> Option<(u32, u32, u32)> {
    for tok in raw.split_whitespace() {
        let cleaned = tok.trim_start_matches('v');
        let mut parts = cleaned.split(['.', '-']);
        if let (Some(a), Some(b), Some(c)) = (parts.next(), parts.next(), parts.next())
            && let (Ok(maj), Ok(min), Ok(pat)) =
                (a.parse::<u32>(), b.parse::<u32>(), c.parse::<u32>())
        {
            return Some((maj, min, pat));
        }
    }
    None
}

fn build_claude_catalog_for_version(version: Option<(u32, u32, u32)>) -> ProviderModelCatalog {
    let eligible: Vec<&ClaudeManifestRow> = CLAUDE_MANIFEST
        .iter()
        .filter(|row| match (row.min_version, version) {
            (Some(min_v), Some(cur_v)) => cur_v >= min_v,
            _ => true,
        })
        .collect();

    let best_default_id = eligible
        .iter()
        .max_by_key(|row| row.default_priority)
        .map(|row| row.id);

    let models = eligible
        .into_iter()
        .map(|row| {
            let thinking_options = row
                .efforts
                .iter()
                .map(|eff| ThinkingOptionSpec {
                    effort: *eff,
                    label: eff.display_label().to_string(),
                    description: None,
                    is_default: Some(*eff) == row.default_effort,
                })
                .collect();

            ProviderModelSpec {
                id: row.id.to_string(),
                label: row.label.to_string(),
                description: row.description.to_string(),
                is_default: Some(row.id) == best_default_id,
                default_effort: row.default_effort,
                thinking_options,
                supports_fast_mode: row.supports_fast_mode,
            }
        })
        .collect();

    ProviderModelCatalog {
        provider: ProviderKind::ClaudeCode,
        models,
        configured_default_model: best_default_id.map(ToOwned::to_owned),
        configured_default_effort: Some(ReasoningEffort::Medium),
    }
}

fn format_claude_fallback_label(id: &str) -> String {
    let trimmed = id.trim();
    if let Some(row) = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(trimmed))
    {
        return row.label.to_string();
    }
    let without_prefix = trimmed
        .strip_prefix("claude-")
        .or_else(|| trimmed.strip_prefix("CLAUDE-"))
        .unwrap_or(trimmed);
    without_prefix
        .split('-')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) if first.is_ascii_alphabetic() => {
                    format!("{}{}", first.to_ascii_uppercase(), chars.as_str())
                }
                _ => w.to_string(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn parse_claude_entry_to_spec(
    entry: &Value,
    id: &str,
    is_default: bool,
    force_prettify_label: bool,
) -> ProviderModelSpec {
    let manifest_row = CLAUDE_MANIFEST
        .iter()
        .find(|r| r.id.eq_ignore_ascii_case(id));

    let raw_display = entry
        .get("displayName")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let label = if force_prettify_label {
        format_claude_fallback_label(id)
    } else if let Some(disp) = raw_display {
        if disp.eq_ignore_ascii_case("default")
            || disp.to_ascii_lowercase().starts_with("default (")
        {
            format_claude_fallback_label(id)
        } else if !disp.bytes().any(|b| b.is_ascii_digit())
            && let Some(row) = manifest_row
        {
            row.label.to_string()
        } else {
            disp.to_string()
        }
    } else {
        format_claude_fallback_label(id)
    };

    let description = entry
        .get("description")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    let supports_effort = entry
        .get("supportsEffort")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    let mut supported_efforts: Vec<ReasoningEffort> = Vec::new();
    if supports_effort
        && let Some(levels) = entry
            .get("supportedEffortLevels")
            .and_then(|v| v.as_array())
    {
        for lvl in levels {
            if let Some(slug) = lvl.as_str()
                && let Some(eff) = ReasoningEffort::from_slug(slug)
                && eff != ReasoningEffort::Off
                && !supported_efforts.contains(&eff)
            {
                supported_efforts.push(eff);
            }
        }
    }

    let default_effort = if supported_efforts.is_empty() {
        None
    } else if let Some(row_def) = manifest_row.and_then(|r| r.default_effort)
        && supported_efforts.contains(&row_def)
    {
        Some(row_def)
    } else if supported_efforts.contains(&ReasoningEffort::Medium) {
        Some(ReasoningEffort::Medium)
    } else if supported_efforts.contains(&ReasoningEffort::High) {
        Some(ReasoningEffort::High)
    } else {
        supported_efforts.first().copied()
    };

    let thinking_options = supported_efforts
        .into_iter()
        .map(|eff| ThinkingOptionSpec {
            effort: eff,
            label: eff.display_label().to_string(),
            description: None,
            is_default: Some(eff) == default_effort,
        })
        .collect();

    let supports_fast_mode = entry
        .get("supportsFastMode")
        .or_else(|| entry.get("supports_fast_mode"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    ProviderModelSpec {
        id: id.to_string(),
        label,
        description,
        is_default,
        default_effort,
        thinking_options,
        supports_fast_mode,
    }
}

fn parse_claude_initialize_models(init_val: &Value) -> Option<ProviderModelCatalog> {
    let entries = init_val
        .pointer("/response/response/models")
        .or_else(|| init_val.pointer("/response/models"))
        .or_else(|| init_val.get("models"))
        .and_then(|v| v.as_array())?;

    let default_entry = entries.iter().find(|item| {
        item.get("value")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("default"))
    });
    let default_model_id = default_entry
        .and_then(|item| item.get("resolvedModel").and_then(|v| v.as_str()))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);

    let mut models = Vec::new();
    let mut seen_ids = HashSet::new();

    for entry in entries {
        let val_slug = entry
            .get("value")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if val_slug.eq_ignore_ascii_case("default") {
            continue;
        }
        let Some(id) = entry
            .get("resolvedModel")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| (!val_slug.is_empty()).then_some(val_slug))
        else {
            continue;
        };
        let lower_id = id.to_ascii_lowercase();
        if !seen_ids.insert(lower_id) {
            continue;
        }
        let is_default = default_model_id
            .as_deref()
            .is_some_and(|def| def.eq_ignore_ascii_case(id));
        models.push(parse_claude_entry_to_spec(entry, id, is_default, false));
    }

    if let Some(def_id) = default_model_id.as_deref()
        && !seen_ids.contains(&def_id.to_ascii_lowercase())
        && let Some(def_entry) = default_entry
    {
        models.insert(0, parse_claude_entry_to_spec(def_entry, def_id, true, true));
    }

    if models.is_empty() {
        return None;
    }

    if !models.iter().any(|m| m.is_default)
        && let Some(first) = models.first_mut()
    {
        first.is_default = true;
    }

    let active_default = models
        .iter()
        .find(|m| m.is_default)
        .or_else(|| models.first());
    let configured_default_model =
        default_model_id.or_else(|| active_default.map(|m| m.id.clone()));
    let configured_default_effort = active_default
        .and_then(|m| m.default_effort)
        .or(Some(ReasoningEffort::Medium));

    Some(ProviderModelCatalog {
        provider: ProviderKind::ClaudeCode,
        models,
        configured_default_model,
        configured_default_effort,
    })
}

async fn probe_claude_initialize_models(executable: &Path) -> Option<ProviderModelCatalog> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let rpc_res = tokio::time::timeout(Duration::from_secs(4), async {
        let launch = crate::resolve_executable_for_launch(executable);
        let probe_args: Vec<String> = [
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--permission-prompt-tool",
            "stdio",
            "--no-session-persistence",
        ]
        .into_iter()
        .map(str::to_string)
        .collect();
        let mut cmd = launch.to_tokio_command(&probe_args);
        cmd.env("NO_COLOR", "1")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        crate::shell_snapshot::apply_login_shell_env_async(&mut cmd).await;
        let mut child = cmd.spawn().ok()?;

        let mut stdin = child.stdin.take()?;
        let stdout = child.stdout.take()?;
        let mut lines = BufReader::new(stdout).lines();

        let init_req = json!({
            "request_id": "probe_init",
            "type": "control_request",
            "request": { "subtype": "initialize" }
        });
        stdin
            .write_all(format!("{init_req}\n").as_bytes())
            .await
            .ok()?;
        stdin.flush().await.ok()?;

        let mut init_val: Option<Value> = None;
        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("type").and_then(|t| t.as_str()) == Some("control_response")
                && v.pointer("/response/request_id").and_then(|r| r.as_str()) == Some("probe_init")
            {
                init_val = Some(v);
                break;
            }
        }
        let _ = child.kill().await;
        init_val
    })
    .await
    .ok()
    .flatten()?;

    parse_claude_initialize_models(&rpc_res)
}

pub fn fallback_claude_models() -> ProviderModelCatalog {
    build_claude_catalog_for_version(None)
}

pub async fn probe_claude_models(executable: Option<&Path>) -> ProviderModelCatalog {
    let Some(exe) = executable else {
        return fallback_claude_models();
    };
    if let Some(live) = probe_claude_initialize_models(exe).await {
        return live;
    }
    let ver = tokio::time::timeout(Duration::from_secs(2), async {
        let launch = crate::resolve_executable_for_launch(exe);
        let mut cmd = launch.to_tokio_command(&["--version".to_string()]);
        cmd.env("NO_COLOR", "1")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        crate::shell_snapshot::apply_login_shell_env_async(&mut cmd).await;
        let child = cmd.spawn().ok()?;
        let out = child.wait_with_output().await.ok()?;
        parse_semver_prefix(&String::from_utf8_lossy(&out.stdout))
    })
    .await
    .ok()
    .flatten();

    build_claude_catalog_for_version(ver)
}

#[cfg(test)]
mod tests;
