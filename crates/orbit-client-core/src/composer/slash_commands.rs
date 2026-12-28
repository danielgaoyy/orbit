//! Platform command catalog, leading command parsing, and workflow instructions.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SlashDirective {
    Plan,
    Goal,
    Review,
    Compact,
    Orbit,
    OrbitHandoff,
    OrbitCommittee,
    OrbitAdvisor,
}

impl SlashDirective {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Plan => "plan",
            Self::Goal => "goal",
            Self::Review => "review",
            Self::Compact => "compact",
            Self::Orbit => "orbit",
            Self::OrbitHandoff => "orbit-handoff",
            Self::OrbitCommittee => "orbit-committee",
            Self::OrbitAdvisor => "orbit-advisor",
        }
    }

    pub fn badge_label(self) -> &'static str {
        match self {
            Self::Plan => "/plan",
            Self::Goal => "/goal",
            Self::Review => "/review",
            Self::Compact => "/compact",
            Self::Orbit => "/orbit",
            Self::OrbitHandoff => "/orbit-handoff",
            Self::OrbitCommittee => "/orbit-committee",
            Self::OrbitAdvisor => "/orbit-advisor",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FastModeSlashAction {
    Toggle,
    Enable,
    Disable,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClientPlatform {
    #[default]
    Desktop,
    Ios,
    Android,
    Harmony,
    Web,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlashCommandView {
    pub id: String,
    pub command: String,
    pub label: String,
    pub description: String,
    pub shortcut_key: Option<String>,
    pub icon_key: String,
    pub keywords: Vec<String>,
    pub desktop_only: bool,
}

pub fn slash_commands(platform: ClientPlatform) -> Vec<SlashCommandView> {
    let all = vec![
        SlashCommandView {
            id: "fork".into(),
            command: "/fork".into(),
            label: "Fork Conversation".into(),
            description: "Branch chat here, or `/fork worktree` in a new git worktree".into(),
            shortcut_key: None,
            icon_key: "fork".into(),
            keywords: vec![
                "fork".into(),
                "branch".into(),
                "clone".into(),
                "split".into(),
                "worktree".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "btw".into(),
            command: "/btw".into(),
            label: "Ask a Side Question".into(),
            description: "Read-only Q&A without interrupting or altering main chat".into(),
            shortcut_key: Some(";".into()),
            icon_key: "question".into(),
            keywords: vec![
                "btw".into(),
                "side".into(),
                "question".into(),
                "ask".into(),
                "quick".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "plan".into(),
            command: "/plan".into(),
            label: "Draft Implementation Plan".into(),
            description: "Prompt the agent to design a step-by-step plan before editing".into(),
            shortcut_key: None,
            icon_key: "plan".into(),
            keywords: vec![
                "plan".into(),
                "design".into(),
                "architect".into(),
                "checklist".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "goal".into(),
            command: "/goal".into(),
            label: "Set Session Goal".into(),
            description: "Keep working until verified; supports /goal edit and /goal clear".into(),
            shortcut_key: None,
            icon_key: "goal".into(),
            keywords: vec![
                "goal".into(),
                "autonomous".into(),
                "unattended".into(),
                "loop".into(),
                "verify".into(),
                "overnight".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "review".into(),
            command: "/review".into(),
            label: "Code Review Working Tree".into(),
            description: "Attach uncommitted git diff and prepare an engineering review".into(),
            shortcut_key: None,
            icon_key: "review".into(),
            keywords: vec![
                "review".into(),
                "audit".into(),
                "critique".into(),
                "git".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "diff".into(),
            command: "/diff".into(),
            label: "Toggle Diff Review".into(),
            description: "Open or focus the Git & Turn Diff Review inspector".into(),
            shortcut_key: Some("D".into()),
            icon_key: "diff".into(),
            keywords: vec!["diff".into(), "inspector".into(), "changes".into()],
            desktop_only: false,
        },
        SlashCommandView {
            id: "files".into(),
            command: "/files".into(),
            label: "Browse Workspace Files".into(),
            description: "Open the workspace file explorer in Side Panel".into(),
            shortcut_key: None,
            icon_key: "files".into(),
            keywords: vec![
                "files".into(),
                "open".into(),
                "explorer".into(),
                "tree".into(),
                "code".into(),
            ],
            desktop_only: true,
        },
        SlashCommandView {
            id: "browser".into(),
            command: "/browser".into(),
            label: "Open Preview Browser".into(),
            description: "Open the built-in web & dev server preview tab".into(),
            shortcut_key: None,
            icon_key: "browser".into(),
            keywords: vec![
                "browser".into(),
                "preview".into(),
                "web".into(),
                "localhost".into(),
                "url".into(),
            ],
            desktop_only: true,
        },
        SlashCommandView {
            id: "compact".into(),
            command: "/compact".into(),
            label: "Compact Context".into(),
            description: "Ask active agent to summarize and compact conversation history".into(),
            shortcut_key: None,
            icon_key: "compact".into(),
            keywords: vec![
                "compact".into(),
                "summarize".into(),
                "context".into(),
                "memory".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "export".into(),
            command: "/export".into(),
            label: "Export Conversation".into(),
            description: "Export conversation as Markdown, JSON, or HTML".into(),
            shortcut_key: None,
            icon_key: "export".into(),
            keywords: vec![
                "export".into(),
                "save".into(),
                "download".into(),
                "markdown".into(),
                "json".into(),
                "html".into(),
                "transcript".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "copy".into(),
            command: "/copy".into(),
            label: "Copy Code Block".into(),
            description: "Pick a code block or copy the last assistant reply".into(),
            shortcut_key: None,
            icon_key: "copy".into(),
            keywords: vec![
                "copy".into(),
                "code".into(),
                "snippet".into(),
                "block".into(),
                "clipboard".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "fast".into(),
            command: "/fast".into(),
            label: "Toggle Fast Mode".into(),
            description: "Toggle Fast output mode".into(),
            shortcut_key: None,
            icon_key: "zap".into(),
            keywords: vec![
                "fast".into(),
                "speed".into(),
                "turbo".into(),
                "quick".into(),
                "latency".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "orbit".into(),
            command: "/orbit".into(),
            label: "Orbit Multi-Agent".into(),
            description: "Enable structured multi-agent delegation across profiles & hosts".into(),
            shortcut_key: None,
            icon_key: "orbit".into(),
            keywords: vec![
                "orbit".into(),
                "orchestrate".into(),
                "multi".into(),
                "subagent".into(),
                "delegate".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "orbit-handoff".into(),
            command: "/orbit-handoff".into(),
            label: "Task Handoff".into(),
            description: "Hand off the current task cleanly to a specialist profile or worktree"
                .into(),
            shortcut_key: None,
            icon_key: "orbit-handoff".into(),
            keywords: vec![
                "handoff".into(),
                "transfer".into(),
                "delegate".into(),
                "specialist".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "orbit-committee".into(),
            command: "/orbit-committee".into(),
            label: "Committee Planning".into(),
            description:
                "Fan out planning to 2 distinct model families, synthesize, implement & review"
                    .into(),
            shortcut_key: None,
            icon_key: "orbit-committee".into(),
            keywords: vec![
                "committee".into(),
                "consensus".into(),
                "multi-model".into(),
                "plan".into(),
                "review".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "orbit-advisor".into(),
            command: "/orbit-advisor".into(),
            label: "Read-Only Advisor".into(),
            description:
                "Get an independent second opinion or diff review from another model family".into(),
            shortcut_key: None,
            icon_key: "orbit-advisor".into(),
            keywords: vec![
                "advisor".into(),
                "second-opinion".into(),
                "critique".into(),
                "audit".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "supervised".into(),
            command: "/ask".into(),
            label: "Always Ask Permissions".into(),
            description: "Require approval before file edits and shell commands".into(),
            shortcut_key: None,
            icon_key: "shield".into(),
            keywords: vec![
                "ask".into(),
                "supervised".into(),
                "default".into(),
                "safe".into(),
                "permission".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "auto".into(),
            command: "/auto".into(),
            label: "Auto (Guardian) Permissions".into(),
            description: "Auto-approve low-risk reads & tests via Guardian; ask on risky actions"
                .into(),
            shortcut_key: None,
            icon_key: "shield_check".into(),
            keywords: vec![
                "auto".into(),
                "guardian".into(),
                "smart".into(),
                "risk".into(),
                "permission".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "edits".into(),
            command: "/edits".into(),
            label: "Accept Edits Permissions".into(),
            description: "Auto-approve file edits, ask before shell commands".into(),
            shortcut_key: None,
            icon_key: "file_pen".into(),
            keywords: vec![
                "edits".into(),
                "edit".into(),
                "accept".into(),
                "permission".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "full".into(),
            command: "/full".into(),
            label: "Full Access Permissions".into(),
            description: "Edit files and run commands without approval prompts".into(),
            shortcut_key: None,
            icon_key: "shield_off".into(),
            keywords: vec![
                "full".into(),
                "autonomous".into(),
                "bypass".into(),
                "unrestricted".into(),
                "permission".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "terminal".into(),
            command: "/terminal".into(),
            label: "Toggle PTY Terminal".into(),
            description: "Show or hide the persistent multi-slot terminal".into(),
            shortcut_key: Some("J".into()),
            icon_key: "terminal".into(),
            keywords: vec![
                "terminal".into(),
                "pty".into(),
                "shell".into(),
                "console".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "new".into(),
            command: "/new".into(),
            label: "New Agent Session".into(),
            description: "Start a fresh isolated session in the stage".into(),
            shortcut_key: Some("N".into()),
            icon_key: "new".into(),
            keywords: vec![
                "new".into(),
                "thread".into(),
                "session".into(),
                "clear".into(),
            ],
            desktop_only: false,
        },
        SlashCommandView {
            id: "settings".into(),
            command: "/settings".into(),
            label: "Settings".into(),
            description: "Configure hosts, engines, worktrees, and preferences".into(),
            shortcut_key: Some(",".into()),
            icon_key: "settings".into(),
            keywords: vec!["settings".into(), "preferences".into(), "config".into()],
            desktop_only: false,
        },
    ];

    if platform == ClientPlatform::Desktop {
        all
    } else if platform == ClientPlatform::Ios {
        all.into_iter()
            .filter(|c| !c.desktop_only || c.id == "files")
            .collect()
    } else {
        all.into_iter().filter(|c| !c.desktop_only).collect()
    }
}

pub fn filter_slash_commands(query: &str, platform: ClientPlatform) -> Vec<SlashCommandView> {
    let all = slash_commands(platform);
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return all;
    }
    all.into_iter()
        .filter(|c| {
            let cmd_slug = c.command.trim_start_matches('/').to_ascii_lowercase();
            cmd_slug.contains(&q)
                || c.id.to_ascii_lowercase().contains(&q)
                || c.label.to_ascii_lowercase().contains(&q)
                || c.keywords
                    .iter()
                    .any(|k| k.to_ascii_lowercase().contains(&q))
        })
        .collect()
}

pub fn parse_leading_slash_directive(raw_text: &str) -> (Option<SlashDirective>, String) {
    let trimmed = raw_text.trim();
    if !trimmed.starts_with('/') {
        return (None, trimmed.to_string());
    }
    let lower = trimmed.to_ascii_lowercase();
    for (prefix, dir) in [
        ("/orbit-committee", SlashDirective::OrbitCommittee),
        ("/orbit-handoff", SlashDirective::OrbitHandoff),
        ("/orbit-advisor", SlashDirective::OrbitAdvisor),
        ("/orbit", SlashDirective::Orbit),
        ("/plan", SlashDirective::Plan),
        ("/goal", SlashDirective::Goal),
        ("/review", SlashDirective::Review),
        ("/compact", SlashDirective::Compact),
    ] {
        if lower == prefix {
            return (Some(dir), String::new());
        }
        if let Some(after) = trimmed.get(prefix.len()..)
            && lower.starts_with(prefix)
            && after.starts_with(char::is_whitespace)
        {
            return (Some(dir), after.trim().to_string());
        }
    }
    (None, trimmed.to_string())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedForkCommand {
    pub worktree: bool,
    pub branch: Option<String>,
    pub initial_prompt: Option<String>,
}

/// Parse `/fork`, `/fork worktree`, `/fork wt`, `/fork --worktree`, optionally followed by
/// `--branch <name>` and/or an initial follow-up prompt.
pub fn parse_leading_fork_command(raw_text: &str) -> Option<ParsedForkCommand> {
    let trimmed = raw_text.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower == "/fork" {
        return Some(ParsedForkCommand {
            worktree: false,
            branch: None,
            initial_prompt: None,
        });
    }
    if !lower.starts_with("/fork") {
        return None;
    }
    let after = trimmed.get(5..)?;
    if !after.starts_with(char::is_whitespace) {
        return None;
    }

    let mut rest = after.trim();
    let mut worktree = false;
    let mut branch: Option<String> = None;

    // Consume leading `worktree` / `wt` / `--worktree` token if present
    let first_tok = rest.split_whitespace().next().unwrap_or("");
    let first_lower = first_tok.to_ascii_lowercase();
    if matches!(first_lower.as_str(), "worktree" | "wt" | "--worktree") {
        worktree = true;
        rest = rest[first_tok.len()..].trim();
    }

    // Consume optional `--branch <name>` token
    if let Some(after_flag) = rest
        .strip_prefix("--branch")
        .filter(|s| s.starts_with(char::is_whitespace))
    {
        let after_ws = after_flag.trim_start();
        if let Some(br_tok) = after_ws.split_whitespace().next()
            && !br_tok.is_empty()
        {
            worktree = true;
            branch = Some(br_tok.to_string());
            rest = after_ws[br_tok.len()..].trim();
        }
    }

    let initial_prompt = (!rest.is_empty()).then(|| rest.to_string());
    Some(ParsedForkCommand {
        worktree,
        branch,
        initial_prompt,
    })
}

pub fn parse_fast_mode_slash_command(raw_text: &str) -> Option<FastModeSlashAction> {
    let trimmed = raw_text.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower == "/fast" {
        return Some(FastModeSlashAction::Toggle);
    }
    if lower.starts_with("/fast")
        && let Some(after) = trimmed.get(5..)
        && after.starts_with(char::is_whitespace)
    {
        return match after.trim().to_ascii_lowercase().as_str() {
            "" => Some(FastModeSlashAction::Toggle),
            "on" | "true" | "enable" | "enabled" | "1" => Some(FastModeSlashAction::Enable),
            "off" | "false" | "disable" | "disabled" | "0" => Some(FastModeSlashAction::Disable),
            _ => None,
        };
    }
    None
}

pub fn parse_leading_btw_question(raw_text: &str) -> Option<String> {
    let trimmed = raw_text.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower == "/btw" {
        return Some(String::new());
    }
    if lower.starts_with("/btw")
        && let Some(after) = trimmed.get(4..)
        && after.starts_with(char::is_whitespace)
    {
        return Some(after.trim().to_string());
    }
    None
}

pub fn build_workflow_instruction(directive: SlashDirective) -> &'static str {
    match directive {
        SlashDirective::Plan => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/plan\">\n",
            "You are invoked with the /plan workflow.\n",
            "First inspect and verify the relevant codebase files, architecture, and constraints.\n",
            "Clarify any critical ambiguities if needed, then present a concise, structured, step-by-step implementation plan.\n",
            "Do NOT modify files or run mutating commands until the user approves the plan.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::Goal => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/goal\">\n",
            "A persistent autonomous Goal is active for this session. Work end-to-end without pausing to ask unnecessary questions.\n",
            "Fidelity & verification rules:\n",
            "- Keep the full objective intact; never silently narrow scope or declare victory early.\n",
            "- Verify every requirement against authoritative current-state evidence (files, test/build outputs, runtime behavior).\n",
            "- Use `orbit_goal(action=\"get_goal\")` to re-read the goal after compaction, `orbit_goal(action=\"update_goal\", criteria_updates=[...])` to track criteria, `orbit_goal(action=\"pause_goal\", reason=\"...\")` ONLY when genuinely blocked on user input/credentials/external state, and `orbit_goal(action=\"complete_goal\", summary=\"...\")` ONLY once real evidence proves every requirement is satisfied.\n",
            "- If `orbit_goal` is not listed directly in your active MCP tools (for example on an existing session started before `/goal`), invoke it through `orbit_tool_search(action=\"call\", tool=\"orbit_goal\", arguments=\"{\\\"action\\\":\\\"...\\\"}\")`.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::Review => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/review\">\n",
            "You are invoked with the /review workflow.\n",
            "Perform a thorough engineering code review of the attached changes.\n",
            "Focus on correctness bugs, regressions, edge cases, concurrency/state hazards, security, and adherence to project conventions.\n",
            "Cite exact file paths and line numbers, prioritize findings by severity, and do NOT modify files unless asked.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::Compact => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/compact\">\n",
            "Summarize and compact our conversation context into a concise, high-signal checkpoint:\n",
            "1. Core goal & user preferences\n",
            "2. Key architectural decisions & completed changes (with file paths)\n",
            "3. Open issues & immediate next steps\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::Orbit => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit\">\n",
            "You are using Orbit Multi-Agent Orchestration.\n",
            "Use your built-in Orbit MCP tools (`orbit_control(action=\"list_profiles\"|\"list_hosts\")`, `orbit_workspace(action=\"create\")`, `create_agent`, `send_agent_prompt`, `orbit_agent(action=\"status\")`, `handoff_worktree`, and `orbit_tool_search` -> `orbit_schedule(action=\"create_heartbeat\"|\"delete_heartbeat\")`) to coordinate specialist agents.\n",
            "Always isolate parallel edits in git worktrees (`create_agent(worktree=true)` or `orbit_workspace(action=\"create\", isolation=\"worktree\")`), and rely on automatic finish notifications rather than polling loops.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitHandoff => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-handoff\">\n",
            "Hand off this task cleanly to a specialist Orbit agent.\n",
            "1. Call `orbit_control(action=\"list_profiles\")` to choose the best-fit specialist profile (or select an appropriate provider/model directly).\n",
            "2. Use `create_agent(worktree=true, ...)` (or `handoff_worktree` when transferring an existing worktree) if file edits are needed.\n",
            "3. Provide a concise, self-contained briefing (goal, exact file paths, constraints, acceptance criteria).\n",
            "4. Rely on automatic finish notification unless the user explicitly asks to detach.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitCommittee => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-committee\">\n",
            "Run the Orbit Committee Planning & Cross-Provider Review workflow:\n",
            "1. Call `orbit_control(action=\"list_profiles\")` (or `orbit_control(action=\"list_providers\")`) and spawn 2 independent planning/architect agents via `create_agent` from distinct model families with strict read-only instructions.\n",
            "2. End your turn and wait for their automatic finish notifications.\n",
            "3. Synthesize the strongest unified plan, then delegate implementation to a dedicated worktree agent (`create_agent(worktree=true, ...)`).\n",
            "4. After implementation finishes, spawn an independent reviewer agent via `create_agent` from another model family to audit the diff before reporting final results.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitAdvisor => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-advisor\">\n",
            "Consult an independent read-only Advisor agent from a different model family.\n",
            "1. Call `orbit_control(action=\"list_profiles\")` (or `orbit_control(action=\"list_providers\")`) and spawn a read-only reviewer agent via `create_agent` with the focused question, relevant file paths, and constraints.\n",
            "2. Instruct the advisor NOT to edit any files or run mutating commands.\n",
            "3. End your turn to await its automatic finish notification and critically evaluate its feedback before replying.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
    }
}
