//! Regression guard ensuring every MCP tool name referenced inside built-in slash workflow
//! instructions (`orbit-client-core::composer::build_workflow_instruction`) is registered in
//! `orbit-daemon::tools::list_tool_definitions`.

use std::collections::HashSet;

use orbit_client_core::composer::{SlashDirective, build_workflow_instruction};
use orbit_daemon::tools::list_tool_definitions;
use orbit_protocol::McpToolPolicy;

#[test]
fn all_slash_workflow_instructions_reference_registered_mcp_tools() {
    let registered: HashSet<String> = list_tool_definitions(&McpToolPolicy::default())
        .into_iter()
        .map(|d| d.name.to_string())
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
        // Check every `<tool_name>(` invocation inside backticks as well as plain backticked
        // snake_case Orbit MCP tool identifiers (`orbit_*`, `create_agent`, `send_agent_prompt`,
        // `handoff_worktree`, etc.).
        for segment in instr.split('`').skip(1).step_by(2) {
            let trimmed = segment.trim();
            if trimmed.is_empty() || trimmed.starts_with('/') || trimmed.starts_with('<') {
                continue;
            }
            let candidate = trimmed.split('(').next().unwrap_or("").trim();
            if candidate.contains('_')
                && candidate
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
            {
                // Skip parameter names like `criteria_updates` that are not tool invocations
                if matches!(candidate, "criteria_updates") {
                    continue;
                }
                assert!(
                    registered.contains(candidate),
                    "Directive {:?} references unregistered MCP tool `{}` in:\n{}",
                    dir,
                    candidate,
                    instr
                );
                checked_calls += 1;
            }
        }
    }
    assert!(
        checked_calls >= 10,
        "Expected to verify at least 10 MCP tool references across workflow instructions, got {checked_calls}"
    );
}
