//! Orbit MCP dispatches return a managed thread ID in the result payload.
use orbit_protocol::{ProviderKind, ToolCallDetail};
use serde_json::Value;

fn normalize_tool_words(name: &str) -> String {
    let normal = name
        .trim()
        .to_ascii_lowercase()
        .replace(['_', '/', ':', '.'], " ");
    let words = normal.split_whitespace().collect::<Vec<_>>().join(" ");
    words
        .strip_prefix("run ")
        .map(str::to_owned)
        .unwrap_or(words)
}

pub(super) fn is_launch(name: &str) -> bool {
    let leaf = normalize_tool_words(name);
    matches!(
        leaf.strip_prefix("mcp orbit ")
            .or_else(|| leaf.strip_prefix("orbit "))
            .unwrap_or(leaf.as_str()),
        "create agent" | "spawn workspace peer"
    )
}

fn is_lazy_mcp_wrapper(name: &str) -> bool {
    normalize_tool_words(name) == "call mcp tool"
}

fn is_prev_lazy_mcp_wrapper(previous: Option<&ToolCallDetail>) -> bool {
    match previous {
        Some(ToolCallDetail::Generic { tool_name, .. }) => {
            is_lazy_mcp_wrapper(tool_name)
                || tool_name.to_ascii_lowercase().starts_with("mcp__orbit__")
        }
        Some(ToolCallDetail::Shell { command, .. }) => is_lazy_mcp_wrapper(command),
        _ => false,
    }
}

fn is_orbit_mcp_server(server: &str) -> bool {
    matches!(
        server.trim().to_ascii_lowercase().as_str(),
        "orbit" | "orbit-orchestrator" | "orbit_orchestrator" | "mcp_orbit" | "mcp__orbit"
    )
}

fn unquote_str_value(val: &Value) -> Option<String> {
    let s = val.as_str()?.trim();
    if s.is_empty() {
        return None;
    }
    if s.starts_with('"')
        && s.ends_with('"')
        && s.len() >= 2
        && let Ok(inner) = serde_json::from_str::<String>(s)
    {
        let trimmed = inner.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_owned());
    }
    Some(s.to_owned())
}

fn parse_nested_args(val: Option<&Value>) -> Option<Value> {
    match val? {
        Value::Object(map) => Some(Value::Object(map.clone())),
        Value::String(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return None;
            }
            if let Ok(parsed) = serde_json::from_str::<Value>(trimmed) {
                match parsed {
                    Value::Object(map) => Some(Value::Object(map)),
                    Value::String(inner) => serde_json::from_str::<Value>(inner.trim())
                        .ok()
                        .filter(Value::is_object),
                    _ => None,
                }
            } else {
                None
            }
        }
        _ => None,
    }
}

/// Unwraps lazy MCP wrapper calls such as Antigravity's
/// `call_mcp_tool(ServerName="orbit", ToolName="create_agent", Arguments={...})`,
/// including split ACP updates where the initial frame only sent `title: "Run call_mcp_tool"`
/// and a follow-up update omitted `title` while carrying `rawInput`.
pub(super) fn unwrap_orbit_mcp_call_with_prev(
    name_or_title: &str,
    raw_input: Option<&Value>,
    previous: Option<&ToolCallDetail>,
) -> Option<(String, Option<Value>)> {
    if !is_lazy_mcp_wrapper(name_or_title) && !is_prev_lazy_mcp_wrapper(previous) {
        return None;
    }
    let obj = raw_input?.as_object()?;
    let inner_tool = ["ToolName", "tool_name", "toolName"]
        .iter()
        .find_map(|k| obj.get(*k).and_then(unquote_str_value))?;
    let server = ["ServerName", "server_name", "serverName"]
        .iter()
        .find_map(|k| obj.get(*k).and_then(unquote_str_value));
    let is_orbit = match server.as_deref() {
        Some(s) => is_orbit_mcp_server(s),
        None => is_launch(&inner_tool),
    };
    if !is_orbit {
        return None;
    }
    let inner_args = parse_nested_args(
        obj.get("Arguments")
            .or_else(|| obj.get("arguments"))
            .or_else(|| obj.get("args")),
    );
    Some((inner_tool, inner_args))
}

pub(super) fn is_launch_call(name_or_title: &str, raw_input: Option<&Value>) -> bool {
    is_launch_call_with_prev(name_or_title, raw_input, None)
}

pub(super) fn is_launch_call_with_prev(
    name_or_title: &str,
    raw_input: Option<&Value>,
    previous: Option<&ToolCallDetail>,
) -> bool {
    is_launch(name_or_title)
        || unwrap_orbit_mcp_call_with_prev(name_or_title, raw_input, previous)
            .is_some_and(|(inner_tool, _)| is_launch(&inner_tool))
}

pub(super) fn generic_orbit_mcp_detail(
    name_or_title: &str,
    raw_input: Option<&Value>,
    previous: Option<&ToolCallDetail>,
    max_args_chars: Option<usize>,
) -> Option<ToolCallDetail> {
    if let Some((inner_tool, inner_args_opt)) =
        unwrap_orbit_mcp_call_with_prev(name_or_title, raw_input, previous)
    {
        if is_launch(&inner_tool) {
            return None;
        }
        let trimmed = inner_tool.trim();
        let canonical_name = if trimmed.to_ascii_lowercase().starts_with("mcp__orbit__") {
            trimmed.to_owned()
        } else {
            format!("mcp__orbit__{trimmed}")
        };
        let mut arguments_json = match inner_args_opt {
            Some(args) => args.to_string(),
            None => match previous {
                Some(ToolCallDetail::Generic {
                    tool_name,
                    arguments_json,
                }) if tool_name.eq_ignore_ascii_case(&canonical_name)
                    && !arguments_json.trim().is_empty()
                    && arguments_json.trim() != "{}" =>
                {
                    return Some(ToolCallDetail::Generic {
                        tool_name: canonical_name,
                        arguments_json: arguments_json.clone(),
                    });
                }
                _ => "{}".to_owned(),
            },
        };
        if let Some(limit) = max_args_chars
            && arguments_json.chars().count() > limit
        {
            let mut clipped: String = arguments_json.chars().take(limit).collect();
            clipped.push('…');
            arguments_json = clipped;
        }
        return Some(ToolCallDetail::Generic {
            tool_name: canonical_name,
            arguments_json,
        });
    }
    if matches!(
        previous,
        Some(ToolCallDetail::Generic { tool_name, .. })
            if tool_name.to_ascii_lowercase().starts_with("mcp__orbit__")
    ) && (raw_input.is_none() || is_lazy_mcp_wrapper(name_or_title))
    {
        return previous.cloned();
    }
    None
}

fn field<'a>(object: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| {
        object
            .get(key)?
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    })
}

fn result_field(output: &Value, keys: &[&str], accept: fn(&str) -> bool) -> Option<String> {
    const ENVELOPE_KEYS: &[&str] = &[
        "structuredContent",
        "content",
        "result",
        "output",
        "stdout",
        "text",
    ];
    match output {
        Value::Object(_) => keys
            .iter()
            .filter_map(|key| output.get(key)?.as_str().map(str::trim))
            .find(|value| accept(value))
            .map(str::to_owned)
            .or_else(|| {
                ENVELOPE_KEYS
                    .iter()
                    .find_map(|key| result_field(output.get(key)?, keys, accept))
            }),
        Value::Array(blocks) => blocks
            .iter()
            .find_map(|block| result_field(block, keys, accept)),
        Value::String(text) => {
            if let Ok(value) = serde_json::from_str::<Value>(text) {
                return result_field(&value, keys, accept);
            }
            // Prose-prefixed and truncated results may still contain a complete JSON string field.
            keys.iter().chain(ENVELOPE_KEYS).find_map(|key| {
                let quoted = format!("\"{key}\"");
                text.match_indices(&quoted).find_map(|(index, _)| {
                    let tail = &text[index + quoted.len()..];
                    let tail = tail.trim_start().strip_prefix(':')?.trim_start();
                    let value = serde_json::Deserializer::from_str(tail)
                        .into_iter::<String>()
                        .next()?
                        .ok()?;
                    if keys.contains(key) {
                        return accept(value.trim()).then(|| value.trim().to_owned());
                    }
                    result_field(&Value::String(value), keys, accept)
                })
            })
        }
        _ => None,
    }
}

pub(super) fn child_id(output: &Value) -> Option<String> {
    result_field(output, &["child_agent_id", "agent_id"], |id| {
        id.starts_with("ag_")
    })
}

fn parse_requested_provider_and_model(
    input: &Value,
    output: &Value,
) -> (Option<ProviderKind>, Option<String>) {
    let raw_provider = field(input, &["provider"])
        .map(str::to_owned)
        .or_else(|| result_field(output, &["provider"], |v| !v.is_empty()));
    let (provider, inline_model) = match raw_provider.as_deref() {
        Some(raw) => match raw.split_once('/') {
            Some((p, m)) => (
                ProviderKind::from_slug(p.trim()),
                (!m.trim().is_empty()).then(|| m.trim().to_string()),
            ),
            None => (ProviderKind::from_slug(raw.trim()), None),
        },
        None => (None, None),
    };
    let explicit_model = field(input, &["model", "Model"])
        .filter(|m| !m.eq_ignore_ascii_case("inherit") && !m.eq_ignore_ascii_case("default"))
        .map(str::to_owned)
        .or(inline_model)
        .or_else(|| {
            result_field(output, &["model"], |v| {
                !v.is_empty() && !v.eq_ignore_ascii_case("default")
            })
        });
    (provider, explicit_model)
}

fn extract_error_preview(output: &Value) -> Option<String> {
    let raw = result_field(output, &["error", "error_message", "message"], |v| {
        !v.is_empty()
    })?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(trimmed.chars().take(240).collect())
}

pub(super) fn acp_detail(update: &Value, previous: Option<&ToolCallDetail>) -> ToolCallDetail {
    let title = update.get("title").and_then(Value::as_str).unwrap_or("");
    let unwrapped_input = unwrap_orbit_mcp_call_with_prev(title, update.get("rawInput"), previous)
        .map(|(_, a)| a.unwrap_or_else(|| Value::Object(serde_json::Map::new())));
    let effective_input = unwrapped_input.as_ref().unwrap_or(&update["rawInput"]);
    let mut dispatch = detail(effective_input, &update["rawOutput"], previous);
    let is_failed = update
        .get("status")
        .and_then(|v| v.as_str())
        .is_some_and(|s| s.eq_ignore_ascii_case("failed"));
    if let ToolCallDetail::Subagent {
        child_agent_id,
        role,
        error_preview,
        ..
    } = &mut dispatch
    {
        if child_agent_id.is_none() {
            *child_agent_id = child_id(&update["content"]);
        }
        if role == "Subagent"
            && let Some(summary) = field(update, &["toolSummary"])
        {
            *role = summary.into();
        }
        if is_failed && error_preview.is_none() {
            *error_preview = extract_error_preview(&update["rawOutput"])
                .or_else(|| extract_error_preview(&update["content"]));
        }
    }
    dispatch
}

pub(super) fn detail_for_call(
    tool_name: &str,
    input: &Value,
    output: &Value,
    previous: Option<&ToolCallDetail>,
) -> ToolCallDetail {
    let unwrapped_input = unwrap_orbit_mcp_call_with_prev(tool_name, Some(input), previous)
        .map(|(_, a)| a.unwrap_or_else(|| Value::Object(serde_json::Map::new())));
    let effective_input = unwrapped_input.as_ref().unwrap_or(input);
    detail(effective_input, output, previous)
}

pub(super) fn detail(
    input: &Value,
    output: &Value,
    previous: Option<&ToolCallDetail>,
) -> ToolCallDetail {
    let (old_id, old_role, old_prompt, old_provider, old_model, old_error) = match previous {
        Some(ToolCallDetail::Subagent {
            child_agent_id,
            role,
            prompt_preview,
            provider,
            model,
            error_preview,
        }) => (
            child_agent_id.as_ref(),
            role.as_str(),
            prompt_preview.as_str(),
            *provider,
            model.as_ref(),
            error_preview.as_ref(),
        ),
        _ => (None, "Subagent", "", None, None, None),
    };
    let (parsed_provider, parsed_model) = parse_requested_provider_and_model(input, output);
    let parsed_error = extract_error_preview(output);
    ToolCallDetail::Subagent {
        child_agent_id: child_id(output).or_else(|| old_id.cloned()),
        role: field(
            input,
            &["title", "handle", "toolSummary", "Role", "role", "TypeName"],
        )
        .or_else(|| (old_role != "Subagent").then_some(old_role))
        .map(str::to_owned)
        .or_else(|| {
            result_field(
                output,
                &["title", "handle", "toolSummary", "Role", "role"],
                |v| !v.is_empty(),
            )
        })
        .unwrap_or_else(|| "Subagent".into()),
        prompt_preview: field(input, &["initial_prompt", "Prompt", "prompt"])
            .unwrap_or(old_prompt)
            .chars()
            .take(240)
            .collect(),
        provider: parsed_provider.or(old_provider),
        model: parsed_model.or_else(|| old_model.cloned()),
        error_preview: parsed_error.or_else(|| old_error.cloned()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn extracts_managed_ids_from_acp_result_envelopes_and_text_blocks() {
        let encoded = json!({"agent_id": "ag_peer"}).to_string();
        for update in [
            json!({"rawOutput": {"stdout": encoded}}),
            json!({"rawOutput": format!("Completed: [{{\"type\":\"text\",\"text\":{}, ...", json!(encoded))}),
            json!({"content": [{"type": "content", "content": {
                "type": "text", "text": json!(encoded).to_string()
            }}]}),
            json!({"rawOutput": {"structuredContent": {"agent_id": "native"},
                "content": [{"text": "Created: {\"agent_id\":\"ag_peer\",\"title\":"}]}}),
        ] {
            assert!(
                matches!(acp_detail(&update, None),
                ToolCallDetail::Subagent { child_agent_id: Some(id), .. } if id == "ag_peer"),
                "missing child identity in {update}"
            );
        }
        assert_eq!(child_id(&json!({"text": "{\"agent_id\": \"ag_part"})), None);
    }

    #[test]
    fn recognizes_namespaced_acp_launch_titles() {
        for title in [
            "Run orbit/create_agent",
            "orbit:spawn_workspace_peer",
            "Run mcp.orbit.create_agent",
        ] {
            assert!(is_launch(title), "unrecognized launch title {title}");
        }
        assert!(!is_launch("other/create_agent"));
    }

    #[test]
    fn failed_create_agent_preserves_target_provider_model_and_error_preview() {
        let start = detail(
            &json!({
                "title": "[Claude-Opus] Global Attribution",
                "provider": "claude_code",
                "model": "claude-opus-4-6",
                "initial_prompt": "Inspect timeline"
            }),
            &Value::Null,
            None,
        );
        let failed = detail(
            &Value::Null,
            &json!({
                "isError": true,
                "error": "remote host offline: failed to reach daemon"
            }),
            Some(&start),
        );
        match failed {
            ToolCallDetail::Subagent {
                child_agent_id,
                role,
                prompt_preview,
                provider,
                model,
                error_preview,
            } => {
                assert_eq!(child_agent_id, None);
                assert_eq!(role, "[Claude-Opus] Global Attribution");
                assert_eq!(prompt_preview, "Inspect timeline");
                assert_eq!(provider, Some(ProviderKind::ClaudeCode));
                assert_eq!(model.as_deref(), Some("claude-opus-4-6"));
                assert!(
                    error_preview
                        .as_deref()
                        .is_some_and(|e| e.contains("remote host offline")),
                    "expected error_preview to be preserved, got {error_preview:?}"
                );
            }
            other => panic!("expected ToolCallDetail::Subagent, got {other:?}"),
        }
    }

    #[test]
    fn unwraps_antigravity_lazy_call_mcp_tool_for_orbit_launches_and_messages() {
        let launch_input = json!({
            "ServerName": "orbit",
            "ToolName": "create_agent",
            "Arguments": {
                "provider": "codex",
                "model": "gpt-5.4",
                "title": "Codex Auditor",
                "initial_prompt": "Audit overview visibility"
            }
        });
        assert!(is_launch_call("call_mcp_tool", Some(&launch_input)));
        assert!(is_launch_call("Run call_mcp_tool", Some(&launch_input)));

        let start = acp_detail(
            &json!({
                "title": "Run call_mcp_tool",
                "kind": "execute",
                "rawInput": launch_input
            }),
            None,
        );
        let done = acp_detail(
            &json!({
                "status": "completed",
                "rawOutput": {
                    "content": [{ "type": "text", "text": "{\"agent_id\":\"ag_codex_99\",\"provider\":\"codex\",\"model\":\"gpt-5.4\"}" }]
                }
            }),
            Some(&start),
        );
        match done {
            ToolCallDetail::Subagent {
                child_agent_id,
                role,
                prompt_preview,
                provider,
                model,
                ..
            } => {
                assert_eq!(child_agent_id.as_deref(), Some("ag_codex_99"));
                assert_eq!(role, "Codex Auditor");
                assert_eq!(prompt_preview, "Audit overview visibility");
                assert_eq!(provider, Some(ProviderKind::Codex));
                assert_eq!(model.as_deref(), Some("gpt-5.4"));
            }
            other => panic!("expected ToolCallDetail::Subagent, got {other:?}"),
        }

        // String-encoded Arguments (transcript format) also unwrap cleanly.
        let string_args_input = json!({
            "ServerName": "\"orbit\"",
            "ToolName": "\"spawn_workspace_peer\"",
            "Arguments": "{\"provider\":\"codex\",\"handle\":\"reviewer\",\"initial_prompt\":\"Check diff\"}"
        });
        assert!(is_launch_call("call_mcp_tool", Some(&string_args_input)));
        let peer = detail_for_call("call_mcp_tool", &string_args_input, &Value::Null, None);
        assert!(matches!(
            peer,
            ToolCallDetail::Subagent {
                ref role,
                ref prompt_preview,
                provider: Some(ProviderKind::Codex),
                ..
            } if role == "reviewer" && prompt_preview == "Check diff"
        ));

        // Non-launch Orbit MCP calls unwrap to canonical `mcp__orbit__*` and survive updates without rawInput.
        let msg_input = json!({
            "ServerName": "orbit",
            "ToolName": "send_agent_prompt",
            "Arguments": { "agent_id": "ag_codex_99", "prompt": "Follow up" }
        });
        assert!(!is_launch_call("call_mcp_tool", Some(&msg_input)));
        let unwrapped_msg =
            generic_orbit_mcp_detail("Run call_mcp_tool", Some(&msg_input), None, None)
                .expect("expected unwrapped orbit generic detail");
        assert!(matches!(
            &unwrapped_msg,
            ToolCallDetail::Generic { tool_name, arguments_json }
                if tool_name == "mcp__orbit__send_agent_prompt"
                    && arguments_json.contains("ag_codex_99")
        ));
        let preserved =
            generic_orbit_mcp_detail("Run call_mcp_tool", None, Some(&unwrapped_msg), None);
        assert!(matches!(
            preserved,
            Some(ToolCallDetail::Generic { ref tool_name, ref arguments_json })
                if tool_name == "mcp__orbit__send_agent_prompt"
                    && arguments_json.contains("ag_codex_99")
        ));

        // Non-Orbit MCP servers must never be misclassified as Orbit dispatches.
        let external = json!({
            "ServerName": "github",
            "ToolName": "create_agent",
            "Arguments": { "title": "Not Orbit" }
        });
        assert!(!is_launch_call("call_mcp_tool", Some(&external)));
        assert!(generic_orbit_mcp_detail("call_mcp_tool", Some(&external), None, None).is_none());
    }

    #[test]
    fn unwraps_split_acp_lazy_mcp_updates_and_preserves_omitted_arguments() {
        // Frame 1 carries only the wrapper title with no rawInput (mapped to Shell).
        let frame1_shell = ToolCallDetail::Shell {
            command: "Run call_mcp_tool".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        };
        // Frame 2 omits title ("tool") and supplies rawInput + rawOutput for create_agent.
        let frame2_launch = json!({
            "status": "completed",
            "rawInput": {
                "ServerName": "orbit",
                "ToolName": "create_agent",
                "Arguments": {
                    "provider": "codex",
                    "title": "Split Codex",
                    "initial_prompt": "Run split audit"
                }
            },
            "rawOutput": { "agent_id": "ag_split_1" }
        });
        assert!(is_launch_call_with_prev(
            "tool",
            frame2_launch.get("rawInput"),
            Some(&frame1_shell)
        ));
        let launch_detail = acp_detail(&frame2_launch, Some(&frame1_shell));
        assert!(matches!(
            launch_detail,
            ToolCallDetail::Subagent {
                child_agent_id: Some(ref cid),
                ref role,
                ref prompt_preview,
                provider: Some(ProviderKind::Codex),
                ..
            } if cid == "ag_split_1"
                && role == "Split Codex"
                && prompt_preview == "Run split audit"
        ));

        // Non-launch split update: Frame 1 Shell -> Frame 2 omitted title + full Arguments ->
        // Frame 3 omitted title + repeated ServerName/ToolName WITHOUT Arguments.
        let frame2_msg = json!({
            "ServerName": "orbit",
            "ToolName": "send_agent_prompt",
            "Arguments": { "agent_id": "ag_split_1", "prompt": "Check edge case" }
        });
        let msg_detail =
            generic_orbit_mcp_detail("tool", Some(&frame2_msg), Some(&frame1_shell), None)
                .expect("split non-launch orbit call must unwrap");
        assert!(matches!(
            &msg_detail,
            ToolCallDetail::Generic { tool_name, arguments_json }
                if tool_name == "mcp__orbit__send_agent_prompt"
                    && arguments_json.contains("ag_split_1")
                    && arguments_json.contains("Check edge case")
        ));

        let frame3_no_args = json!({
            "ServerName": "orbit",
            "ToolName": "send_agent_prompt"
        });
        let preserved =
            generic_orbit_mcp_detail("tool", Some(&frame3_no_args), Some(&msg_detail), None)
                .expect("follow-up omitting Arguments must stay unwrapped");
        assert!(matches!(
            preserved,
            ToolCallDetail::Generic { ref tool_name, ref arguments_json }
                if tool_name == "mcp__orbit__send_agent_prompt"
                    && arguments_json.contains("ag_split_1")
                    && arguments_json.contains("Check edge case")
        ));
    }
}
