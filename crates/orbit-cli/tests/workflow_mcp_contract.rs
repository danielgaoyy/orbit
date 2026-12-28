//! Regression guard ensuring every MCP tool name, parameter key, and `action` enum value
//! referenced inside built-in slash workflow instructions
//! (`orbit-client-core::composer::build_workflow_instruction`) matches
//! `orbit-daemon::tools::list_tool_definitions`.

use std::collections::HashMap;

use orbit_client_core::composer::{SlashDirective, build_workflow_instruction};
use orbit_daemon::tools::list_tool_definitions;
use orbit_protocol::McpToolPolicy;
use serde_json::Value;

#[test]
fn all_slash_workflow_instructions_reference_registered_mcp_tools_and_params() {
    let registered: HashMap<String, Value> = list_tool_definitions(&McpToolPolicy::default())
        .into_iter()
        .map(|d| (d.name.to_string(), d.input_schema))
        .collect();

    let directives = [
        SlashDirective::Plan,
        SlashDirective::Goal,
        SlashDirective::Review,
        SlashDirective::Compact,
        SlashDirective::Orbit,
        SlashDirective::OrbitHandoff,
        SlashDirective::OrbitCommittee,
        SlashDirective::OrbitAdvisor,
    ];

    let mut checked_calls = 0usize;
    for dir in directives {
        let instr = build_workflow_instruction(dir);
        for segment in instr.split('`').skip(1).step_by(2) {
            let trimmed = segment.trim();
            if trimmed.is_empty() || trimmed.starts_with('/') || trimmed.starts_with('<') {
                continue;
            }
            let (candidate, args_opt) = match trimmed.split_once('(') {
                Some((name, rest)) => (name.trim(), Some(rest.trim_end_matches(')').trim())),
                None => (trimmed, None),
            };
            if !(candidate.contains('_')
                && candidate
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_'))
            {
                continue;
            }
            if matches!(candidate, "criteria_updates") {
                continue;
            }
            let schema = registered.get(candidate).unwrap_or_else(|| {
                panic!(
                    "Directive {:?} references unregistered MCP tool `{}` in:\n{}",
                    dir, candidate, instr
                )
            });
            checked_calls += 1;

            if let Some(args_raw) = args_opt {
                let props = schema
                    .get("properties")
                    .and_then(Value::as_object)
                    .expect("tool schema must have properties object");

                for part in args_raw.split(',') {
                    let p = part.trim();
                    if p.is_empty() || p == "..." {
                        continue;
                    }
                    let Some((param_key, param_val)) = p.split_once('=') else {
                        continue;
                    };
                    let key = param_key.trim();
                    let prop_schema = props.get(key).unwrap_or_else(|| {
                        panic!(
                            "Directive {:?} passes unknown parameter `{}` to MCP tool `{}` (valid: {:?}) in:\n{}",
                            dir,
                            key,
                            candidate,
                            props.keys().collect::<Vec<_>>(),
                            instr
                        )
                    });

                    if key == "action"
                        && let Some(allowed_actions) =
                            prop_schema.get("enum").and_then(Value::as_array)
                    {
                        let allowed: Vec<&str> =
                            allowed_actions.iter().filter_map(Value::as_str).collect();
                        for raw_choice in param_val.split('|') {
                            let choice = raw_choice.trim().trim_matches('"').trim_matches('\'');
                            if choice.is_empty() || choice == "..." {
                                continue;
                            }
                            assert!(
                                allowed.contains(&choice),
                                "Directive {:?} passes invalid action `{}` to `{}` (allowed: {:?})",
                                dir,
                                choice,
                                candidate,
                                allowed
                            );
                        }
                    }
                }
            }
        }
    }
    assert!(
        checked_calls >= 10,
        "Expected to verify at least 10 MCP tool references across workflow instructions, got {checked_calls}"
    );
}
