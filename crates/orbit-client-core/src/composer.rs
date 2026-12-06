//! Unified Composer domain engine shared across Desktop, iOS, Android, and HarmonyOS:
//! - Canonical slash command catalog & fuzzy filtering
//! - `/plan`, `/review`, `/compact`, `/btw` directive parsing & workflow instruction assembly
//! - User-facing prompt badges + structured agent wire prompt composition
//! - `@` workspace file & context mention fuzzy ranking

use std::collections::{HashMap, HashSet};

use orbit_protocol::{PromptBadge, ProviderKind};
use serde::{Deserialize, Serialize};

use crate::stage::basename_of_path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SlashDirective {
    Plan,
    Goal,
    Review,
    Verify,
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
            Self::Verify => "verify",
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
            Self::Verify => "/verify",
            Self::Compact => "/compact",
            Self::Orbit => "/orbit",
            Self::OrbitHandoff => "/orbit-handoff",
            Self::OrbitCommittee => "/orbit-committee",
            Self::OrbitAdvisor => "/orbit-advisor",
        }
    }
}

/// Canonical prompt dispatch resolution shared across Desktop, iOS, Android, and HarmonyOS.
/// Active-turn send behavior is strictly `Queue | Steer` (legacy `"interrupt"` degrades to `Queue`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptDispatchMode {
    /// Target agent is idle; send immediately as a fresh turn.
    Direct,
    /// Target agent is busy; append to the follow-up queue (or client-side fallback queue).
    Queue,
    /// Target agent is busy and supports live steering; steer the active turn.
    Steer,
}

/// Resolves how a submitted prompt should be dispatched given current turn state, permission
/// approval gate (Option-A invariant: never steer while awaiting human approval), and the user's
/// synced `ActiveTurnSendBehavior` preference (`Queue | Steer`).
pub fn resolve_prompt_dispatch_mode(
    is_turn_busy: bool,
    is_awaiting_permission: bool,
    pref: orbit_protocol::ActiveTurnSendBehavior,
) -> PromptDispatchMode {
    if is_awaiting_permission {
        return PromptDispatchMode::Queue;
    }
    if !is_turn_busy {
        return PromptDispatchMode::Direct;
    }
    match pref {
        orbit_protocol::ActiveTurnSendBehavior::Steer => PromptDispatchMode::Steer,
        orbit_protocol::ActiveTurnSendBehavior::Queue => PromptDispatchMode::Queue,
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
            id: "verify".into(),
            command: "/verify".into(),
            label: "Verify Changes".into(),
            description:
                "Run an independent QA verification pass against the current workspace diff".into(),
            shortcut_key: None,
            icon_key: "verify".into(),
            keywords: vec![
                "verify".into(),
                "qa".into(),
                "test".into(),
                "check".into(),
                "regression".into(),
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
        ("/verify", SlashDirective::Verify),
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
        SlashDirective::Verify => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/verify\">\n",
            "You are invoked with the /verify workflow (Verification / QA Subagent).\n",
            "Verify the current workspace changes independently with zero speculation:\n",
            "1. Inspect the uncommitted diff and derive concrete pass/fail check criteria.\n",
            "2. Run bounded real checks/tests and bind every conclusion to observed command outputs and file:line evidence.\n",
            "3. Report concrete defects with file, line, severity, and suggested fix; return `Inconclusive` rather than guessing if checks could not run.\n",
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
            "Use your built-in Orbit MCP tools (`list_profiles`, `list_hosts`, `create_workspace`, `create_agent`, `send_agent_prompt`, `get_agent_status`, `create_heartbeat`, `delete_heartbeat`) to coordinate specialist agents.\n",
            "Always create isolated worktrees via `create_workspace(isolation='worktree')` for parallel edits, and rely on automatic finish notifications rather than polling loops.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitHandoff => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-handoff\">\n",
            "Hand off this task cleanly to a specialist Orbit agent.\n",
            "1. Call `list_profiles` to choose the best-fit specialist profile.\n",
            "2. Create an isolated worktree if file edits are needed.\n",
            "3. Spawn the specialist with `create_agent` using a concise, self-contained briefing (goal, exact file paths, constraints, acceptance criteria).\n",
            "4. Rely on automatic finish notification unless the user explicitly asks to detach.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitCommittee => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-committee\">\n",
            "Run the Orbit Committee Planning & Cross-Provider Review workflow:\n",
            "1. Call `list_profiles` and spawn 2 independent planning/architect agents from distinct model families in read-only/plan mode.\n",
            "2. End your turn and wait for their automatic finish notifications.\n",
            "3. Synthesize the strongest unified plan, then delegate implementation to a dedicated worktree agent.\n",
            "4. After implementation finishes, spawn an independent reviewer agent from another model family to audit the diff before reporting final results.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
        SlashDirective::OrbitAdvisor => concat!(
            "<WORKFLOW_INSTRUCTION command=\"/orbit-advisor\">\n",
            "Consult an independent read-only Advisor agent from a different model family.\n",
            "1. Call `list_profiles` and spawn a `plan`-mode reviewer agent with the focused question, relevant file paths, and constraints.\n",
            "2. Instruct the advisor NOT to edit any files.\n",
            "3. Wait for its automatic finish notification and critically evaluate its feedback before replying.\n",
            "</WORKFLOW_INSTRUCTION>"
        ),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ComposerContextInput {
    Image {
        path: String,
        filename: String,
    },
    Pdf {
        path: String,
        filename: String,
    },
    Audio {
        path: String,
        filename: String,
    },
    Video {
        path: String,
        filename: String,
    },
    StagedFile {
        path: String,
        filename: String,
    },
    WorkspaceFile {
        path: String,
    },
    GitDiff {
        #[serde(default)]
        staged: bool,
        label: String,
        #[serde(default)]
        diff_text: Option<String>,
    },
    TerminalOutput {
        label: String,
        content: String,
    },
    AssistantQuote {
        label: String,
        content: String,
    },
    WorkspacePeer {
        handle: String,
        #[serde(default)]
        summary: String,
    },
    CodeSymbol {
        name: String,
        #[serde(default)]
        symbol_kind: String,
        path: String,
        start_line: u32,
        end_line: u32,
        #[serde(default)]
        signature: Option<String>,
        #[serde(default)]
        container: Option<String>,
        #[serde(default)]
        language: String,
        #[serde(default)]
        snippet: Option<String>,
    },
    DomElement {
        selector: String,
        tag: String,
        #[serde(default)]
        text_preview: String,
        #[serde(default)]
        attributes: std::collections::BTreeMap<String, String>,
        #[serde(default)]
        computed_box: Option<orbit_protocol::PickedElementBox>,
        #[serde(default)]
        outer_html_excerpt: String,
        #[serde(default)]
        page_url: String,
    },
    WorkspaceFolder {
        path: String,
        #[serde(default)]
        file_count: u32,
        #[serde(default)]
        tree_summary: Option<String>,
    },
    PullRequest {
        number: u32,
        title: String,
        #[serde(default)]
        url: Option<String>,
        #[serde(default)]
        state: Option<String>,
        #[serde(default)]
        head_ref: Option<String>,
        #[serde(default)]
        base_ref: Option<String>,
        #[serde(default)]
        summary: Option<String>,
    },
    WebUrl {
        url: String,
        #[serde(default)]
        label: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposerQuoteInput {
    pub path: String,
    #[serde(default)]
    pub line_number: Option<u32>,
    pub code: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposerPasteInput {
    pub label: String,
    #[serde(default)]
    pub filename: Option<String>,
    pub content: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposePromptRequest {
    pub provider: ProviderKind,
    #[serde(default)]
    pub raw_text: String,
    #[serde(default)]
    pub explicit_directive: Option<SlashDirective>,
    #[serde(default)]
    pub host_id: Option<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub contexts: Vec<ComposerContextInput>,
    #[serde(default)]
    pub quotes: Vec<ComposerQuoteInput>,
    #[serde(default)]
    pub pastes: Vec<ComposerPasteInput>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposedPromptView {
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<PromptBadge>,
    pub effective_directive: Option<SlashDirective>,
    pub is_compact: bool,
    pub is_btw: bool,
    pub btw_question: Option<String>,
    #[serde(default)]
    pub is_fork: bool,
    #[serde(default)]
    pub fork_worktree: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode_action: Option<FastModeSlashAction>,
    pub is_empty: bool,
}

fn inferred_staged_media_kind(filename: &str, path: &str) -> Option<&'static str> {
    let candidate = if filename.trim().is_empty() {
        path.trim()
    } else {
        filename.trim()
    };
    let ext = candidate.rsplit('.').next()?.to_ascii_lowercase();
    if !candidate.contains('.') {
        return None;
    }
    match ext.as_str() {
        "pdf" => Some("pdf"),
        "mp3" | "wav" | "m4a" | "aac" | "ogg" | "flac" | "opus" | "weba" => Some("audio"),
        "mp4" | "mov" | "m4v" | "webm" | "mkv" => Some("video"),
        _ => None,
    }
}

fn clip_utf8_prefix(raw: &str, max_bytes: usize) -> &str {
    if raw.len() <= max_bytes {
        return raw;
    }
    let mut end = max_bytes;
    while end > 0 && !raw.is_char_boundary(end) {
        end -= 1;
    }
    &raw[..end]
}

fn escape_xml_attr(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\r' => out.push_str("&#13;"),
            '\n' => out.push_str("&#10;"),
            _ => out.push(ch),
        }
    }
    out
}

fn sanitize_fence_language(raw: &str) -> String {
    raw.trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '+' | '-' | '#'))
        .take(24)
        .collect()
}

fn dynamic_backtick_fence(body: &str) -> String {
    let mut max_run = 0usize;
    let mut cur = 0usize;
    for b in body.bytes() {
        if b == b'`' {
            cur += 1;
            if cur > max_run {
                max_run = cur;
            }
        } else {
            cur = 0;
        }
    }
    "`".repeat(max_run.max(2) + 1)
}

fn neutralize_close_tag(body: &str, needle: &str) -> String {
    let lower = body.to_ascii_lowercase();
    if !lower.contains(needle) {
        return body.to_string();
    }
    let mut out = String::with_capacity(body.len() + 8);
    let mut cursor = 0usize;
    while let Some(rel_pos) = lower[cursor..].find(needle) {
        let abs_pos = cursor + rel_pos;
        out.push_str(&body[cursor..abs_pos]);
        // Insert a backslash after `<` to prevent premature tag breakout while keeping content readable
        out.push_str("<\\");
        out.push_str(&body[abs_pos + 1..abs_pos + needle.len()]);
        cursor = abs_pos + needle.len();
    }
    out.push_str(&body[cursor..]);
    out
}

fn neutralize_symbol_ref_close_tag(body: &str) -> String {
    neutralize_close_tag(body, "</symbol_ref")
}

/// Strictly validate an explicit `https://...` URL reference without performing any network I/O.
pub fn is_valid_https_reference_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.len() < 10 || trimmed.len() > 2048 {
        return false;
    }
    let Some(rest) = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("HTTPS://"))
    else {
        return false;
    };
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>' | '"' | '\''))
    {
        return false;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let host = authority.split(':').next().unwrap_or("");
    !host.is_empty()
        && host.chars().any(|c| c.is_ascii_alphanumeric())
        && (host.contains('.') || host.eq_ignore_ascii_case("localhost"))
}

fn short_web_url_label(url: &str) -> String {
    let trimmed = url.trim();
    let without_scheme = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("HTTPS://"))
        .unwrap_or(trimmed);
    let clean = without_scheme.trim_end_matches('/');
    if clean.len() <= 44 {
        clean.to_string()
    } else {
        format!("{}…", clip_utf8_prefix(clean, 43))
    }
}

fn is_mention_ident_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_' || ch == '$'
}

/// Returns `true` when `token` (e.g. `@run`) appears in `text` on clean token boundaries
/// (not immediately followed by `[A-Za-z0-9_$]`, `::`, or `:L<digit>`).
fn contains_mention_token(text: &str, token: &str) -> bool {
    if token.is_empty() || text.is_empty() {
        return false;
    }
    let mut search_from = 0usize;
    while let Some(rel) = text[search_from..].find(token) {
        let start = search_from + rel;
        let end = start + token.len();
        let left_ok = text[..start]
            .chars()
            .next_back()
            .is_none_or(|c| !is_mention_ident_char(c));
        let rest = &text[end..];
        let right_ok = match rest.chars().next() {
            None => true,
            Some(c) if is_mention_ident_char(c) => false,
            Some(':') => {
                if rest.starts_with("::") {
                    false
                } else if let Some(after_l) = rest.strip_prefix(":L") {
                    !after_l.chars().next().is_some_and(|d| d.is_ascii_digit())
                } else {
                    true
                }
            }
            Some(_) => true,
        };
        if left_ok && right_ok {
            return true;
        }
        if let Some(ch) = text[start..].chars().next() {
            search_from = start + ch.len_utf8();
        } else {
            break;
        }
    }
    false
}

pub fn compose_prompt(
    req: &ComposePromptRequest,
    fallback_working_diff: Option<&str>,
    fallback_staged_diff: Option<&str>,
) -> ComposedPromptView {
    let raw_trimmed = req.raw_text.trim();
    if req.explicit_directive.is_none()
        && let Some(fork_cmd) = parse_leading_fork_command(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: true,
            fork_worktree: fork_cmd.worktree,
            fork_branch: fork_cmd.branch,
            fork_prompt: fork_cmd.initial_prompt,
            fast_mode_action: None,
            is_empty: false,
        };
    }
    if req.explicit_directive.is_none()
        && let Some(action) = parse_fast_mode_slash_command(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: Some(action),
            is_empty: false,
        };
    }
    if req.explicit_directive.is_none()
        && let Some(btw_q) = parse_leading_btw_question(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: true,
            btw_question: Some(btw_q),
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: false,
        };
    }

    let (parsed_dir, clean_user_text) = if req.explicit_directive.is_some() {
        (None, raw_trimmed.to_string())
    } else {
        parse_leading_slash_directive(raw_trimmed)
    };
    let effective_directive = req.explicit_directive.or(parsed_dir);

    if effective_directive == Some(SlashDirective::Compact) {
        let badges = vec![PromptBadge {
            kind: "slash".into(),
            label: "/compact".into(),
            path: None,
        }];
        let wire_prompt = match req.provider {
            ProviderKind::ClaudeCode | ProviderKind::Antigravity => {
                if clean_user_text.is_empty() {
                    "/compact".to_string()
                } else {
                    format!("/compact {clean_user_text}")
                }
            }
            ProviderKind::Codex | ProviderKind::Pi if clean_user_text.is_empty() => {
                "/compact".to_string()
            }
            _ => {
                let instr = build_workflow_instruction(SlashDirective::Compact);
                if clean_user_text.is_empty() {
                    instr.to_string()
                } else {
                    format!("{instr}\n\n<USER_REQUEST>\n{clean_user_text}\n</USER_REQUEST>")
                }
            }
        };
        return ComposedPromptView {
            wire_prompt,
            display_prompt: clean_user_text,
            badges,
            effective_directive,
            is_compact: true,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: false,
        };
    }

    let mut contexts = req.contexts.clone();
    if matches!(
        effective_directive,
        Some(SlashDirective::Review | SlashDirective::Verify)
    ) && !contexts
        .iter()
        .any(|c| matches!(c, ComposerContextInput::GitDiff { .. }))
    {
        contexts.push(ComposerContextInput::GitDiff {
            staged: false,
            label: "Working Tree Diff".into(),
            diff_text: None,
        });
    }

    let has_substantive = !clean_user_text.is_empty()
        || !contexts.is_empty()
        || !req.quotes.is_empty()
        || !req.pastes.is_empty();
    if !has_substantive
        && !matches!(
            effective_directive,
            Some(SlashDirective::Review | SlashDirective::Verify)
        )
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: true,
        };
    }

    let mut badges: Vec<PromptBadge> = Vec::new();
    if let Some(dir) = effective_directive {
        badges.push(PromptBadge {
            kind: "slash".into(),
            label: dir.badge_label().into(),
            path: None,
        });
    }

    let mut image_paths: Vec<String> = Vec::new();
    let mut pdf_paths: Vec<String> = Vec::new();
    let mut audio_paths: Vec<String> = Vec::new();
    let mut video_paths: Vec<String> = Vec::new();
    let mut staged_file_paths: Vec<String> = Vec::new();
    let mut workspace_file_paths: Vec<String> = Vec::new();
    let mut context_blocks: Vec<String> = Vec::new();

    for ctx in &contexts {
        match ctx {
            ComposerContextInput::Image { path, filename } => {
                let clean_path = path.trim();
                badges.push(PromptBadge {
                    kind: "image".into(),
                    label: filename.clone(),
                    path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                });
                image_paths.push(path.clone());
            }
            ComposerContextInput::Pdf { path, filename } => {
                let lbl = if filename.trim().is_empty() {
                    basename_of_path(path)
                } else {
                    filename.clone()
                };
                let clean_path = path.trim();
                badges.push(PromptBadge {
                    kind: "pdf".into(),
                    label: lbl,
                    path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                });
                pdf_paths.push(path.clone());
            }
            ComposerContextInput::Audio { path, filename } => {
                let lbl = if filename.trim().is_empty() {
                    basename_of_path(path)
                } else {
                    filename.clone()
                };
                let clean_path = path.trim();
                badges.push(PromptBadge {
                    kind: "audio".into(),
                    label: lbl,
                    path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                });
                audio_paths.push(path.clone());
            }
            ComposerContextInput::Video { path, filename } => {
                let lbl = if filename.trim().is_empty() {
                    basename_of_path(path)
                } else {
                    filename.clone()
                };
                let clean_path = path.trim();
                badges.push(PromptBadge {
                    kind: "video".into(),
                    label: lbl,
                    path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                });
                video_paths.push(path.clone());
            }
            ComposerContextInput::StagedFile { path, filename } => {
                let lbl = if filename.trim().is_empty() {
                    basename_of_path(path)
                } else {
                    filename.clone()
                };
                let clean_path = path.trim();
                match inferred_staged_media_kind(&lbl, path) {
                    Some("pdf") => {
                        badges.push(PromptBadge {
                            kind: "pdf".into(),
                            label: lbl,
                            path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                        });
                        pdf_paths.push(path.clone());
                    }
                    Some("audio") => {
                        badges.push(PromptBadge {
                            kind: "audio".into(),
                            label: lbl,
                            path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                        });
                        audio_paths.push(path.clone());
                    }
                    Some("video") => {
                        badges.push(PromptBadge {
                            kind: "video".into(),
                            label: lbl,
                            path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                        });
                        video_paths.push(path.clone());
                    }
                    _ => {
                        badges.push(PromptBadge {
                            kind: "file".into(),
                            label: lbl,
                            path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                        });
                        staged_file_paths.push(path.clone());
                    }
                }
            }
            ComposerContextInput::WorkspaceFile { path } => {
                let base = basename_of_path(path);
                let clean_path = path.trim();
                if !clean_user_text.contains(&format!("@{base}"))
                    && !clean_user_text.contains(&format!("@{path}"))
                {
                    badges.push(PromptBadge {
                        kind: "file".into(),
                        label: base,
                        path: (!clean_path.is_empty()).then(|| clean_path.to_string()),
                    });
                }
                workspace_file_paths.push(path.clone());
            }
            ComposerContextInput::GitDiff {
                staged,
                label,
                diff_text,
            } => {
                let alias = if *staged {
                    "@staged-diff"
                } else {
                    "@working-diff"
                };
                if !clean_user_text.contains(alias)
                    && !matches!(
                        effective_directive,
                        Some(SlashDirective::Review | SlashDirective::Verify)
                    )
                {
                    badges.push(PromptBadge {
                        kind: "git_diff".into(),
                        label: label.clone(),
                        path: None,
                    });
                }
                let raw_diff = diff_text
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .or(if *staged {
                        fallback_staged_diff
                    } else {
                        fallback_working_diff
                    })
                    .unwrap_or("");
                if !raw_diff.trim().is_empty() {
                    let clipped = clip_utf8_prefix(raw_diff, 14_000);
                    context_blocks.push(format!("{label}:\n```diff\n{clipped}\n```"));
                } else {
                    let scope = if *staged { "staged" } else { "working tree" };
                    context_blocks.push(format!(
                        "Context: Inspect {scope} git changes in workspace."
                    ));
                }
            }
            ComposerContextInput::TerminalOutput { label, content } => {
                if !clean_user_text.contains("@terminal") {
                    badges.push(PromptBadge {
                        kind: "terminal".into(),
                        label: label.clone(),
                        path: None,
                    });
                }
                context_blocks.push(format!("{label}:\n```text\n{content}\n```"));
            }
            ComposerContextInput::AssistantQuote { label, content } => {
                badges.push(PromptBadge {
                    kind: "quote".into(),
                    label: label.clone(),
                    path: None,
                });
                context_blocks.push(format!("{label}:\n```text\n{content}\n```"));
            }
            ComposerContextInput::WorkspacePeer { handle, summary } => {
                let clean_handle = handle.trim().trim_start_matches('@');
                let tag = format!("@{clean_handle}");
                if !clean_handle.is_empty() && !clean_user_text.contains(&tag) {
                    badges.push(PromptBadge {
                        kind: "peer".into(),
                        label: tag.clone(),
                        path: None,
                    });
                }
                if !summary.trim().is_empty() {
                    context_blocks.push(format!(
                        "Referenced Mission Workspace peer `{tag}`:\n{}",
                        summary.trim()
                    ));
                }
            }
            ComposerContextInput::CodeSymbol {
                name,
                symbol_kind,
                path,
                start_line,
                end_line,
                signature,
                container,
                language,
                snippet,
            } => {
                let clean_name = name.trim();
                let clean_path = path.trim();
                let clean_kind = if symbol_kind.trim().is_empty() {
                    "symbol"
                } else {
                    symbol_kind.trim()
                };
                let safe_start = (*start_line).max(1);
                let safe_end = (*end_line).max(safe_start);
                let loc = format!("{clean_path}:{safe_start}");
                let base_token = format!("@{clean_name}");
                let container_token = container
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|c| format!("@{c}::{clean_name}"));
                let line_token = format!("@{clean_name}:L{safe_start}");
                let inline_mentioned = !clean_name.is_empty()
                    && (contains_mention_token(&clean_user_text, &base_token)
                        || container_token
                            .as_deref()
                            .is_some_and(|t| contains_mention_token(&clean_user_text, t))
                        || contains_mention_token(&clean_user_text, &line_token));
                if !clean_name.is_empty() && !inline_mentioned {
                    badges.push(PromptBadge {
                        kind: "symbol".into(),
                        label: base_token,
                        path: (!clean_path.is_empty()).then_some(loc),
                    });
                }
                let container_attr = container
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|c| format!(" container=\"{}\"", escape_xml_attr(c)))
                    .unwrap_or_default();
                let lines_attr = if safe_end > safe_start {
                    format!("L{safe_start}-L{safe_end}")
                } else {
                    format!("L{safe_start}")
                };
                let lang_tag = sanitize_fence_language(language);
                let body = if let Some(code) = snippet.as_deref().filter(|s| !s.trim().is_empty()) {
                    let clipped = clip_utf8_prefix(code.trim_end(), 8_000);
                    let safe_body = neutralize_symbol_ref_close_tag(clipped);
                    let fence = dynamic_backtick_fence(&safe_body);
                    format!("{fence}{lang_tag}\n{safe_body}\n{fence}")
                } else if let Some(sig) = signature.as_deref().filter(|s| !s.trim().is_empty()) {
                    let clipped = clip_utf8_prefix(sig.trim(), 1_000);
                    let safe_sig = neutralize_symbol_ref_close_tag(clipped);
                    let fence = dynamic_backtick_fence(&safe_sig);
                    format!("{fence}{lang_tag}\n{safe_sig}\n{fence}")
                } else {
                    let fallback = format!("Symbol `{clean_name}` at `{clean_path}:{lines_attr}`");
                    neutralize_symbol_ref_close_tag(&fallback)
                };
                context_blocks.push(format!(
                    "<SYMBOL_REF path=\"{}\" lines=\"{lines_attr}\" kind=\"{}\" name=\"{}\"{container_attr}>\n{body}\n</SYMBOL_REF>",
                    escape_xml_attr(clean_path),
                    escape_xml_attr(clean_kind),
                    escape_xml_attr(clean_name),
                ));
            }
            ComposerContextInput::DomElement {
                selector,
                tag,
                text_preview,
                attributes,
                computed_box,
                outer_html_excerpt,
                page_url,
            } => {
                let clean_selector = selector.trim();
                let clean_tag = if tag.trim().is_empty() {
                    "element"
                } else {
                    tag.trim()
                };
                let short_label = if clean_selector.is_empty() {
                    format!("@element <{clean_tag}>")
                } else {
                    format!("@element {}", clip_utf8_prefix(clean_selector, 48))
                };
                badges.push(PromptBadge {
                    kind: "element".into(),
                    label: short_label,
                    path: (!page_url.trim().is_empty()).then_some(page_url.trim().to_string()),
                });
                let box_attr = computed_box
                    .as_ref()
                    .map(|b| {
                        format!(
                            " box=\"{:.0},{:.0} {:.0}x{:.0}\"",
                            b.x, b.y, b.width, b.height
                        )
                    })
                    .unwrap_or_default();
                let mut lines: Vec<String> = Vec::new();
                if !text_preview.trim().is_empty() {
                    lines.push(format!(
                        "Text: {}",
                        clip_utf8_prefix(text_preview.trim(), 240)
                    ));
                }
                if !attributes.is_empty() {
                    let attrs_str = attributes
                        .iter()
                        .take(16)
                        .map(|(k, v)| format!("{k}={:?}", clip_utf8_prefix(v, 120)))
                        .collect::<Vec<_>>()
                        .join(", ");
                    lines.push(format!("Attributes: {attrs_str}"));
                }
                if !outer_html_excerpt.trim().is_empty() {
                    let clipped = clip_utf8_prefix(outer_html_excerpt.trim(), 600);
                    let fence = dynamic_backtick_fence(clipped);
                    lines.push(format!("{fence}html\n{clipped}\n{fence}"));
                }
                let body = lines.join("\n");
                context_blocks.push(format!(
                    "<DOM_ELEMENT selector=\"{}\" tag=\"{}\" page_url=\"{}\"{box_attr}>\n{body}\n</DOM_ELEMENT>",
                    escape_xml_attr(clean_selector),
                    escape_xml_attr(clean_tag),
                    escape_xml_attr(page_url.trim()),
                ));
            }
            ComposerContextInput::WorkspaceFolder {
                path,
                file_count,
                tree_summary,
            } => {
                let clean_path = path.trim().trim_end_matches('/');
                if clean_path.is_empty() {
                    continue;
                }
                let token = format!("@folder:{clean_path}");
                let slash_token = format!("@{clean_path}/");
                if !clean_user_text.contains(&token) && !clean_user_text.contains(&slash_token) {
                    badges.push(PromptBadge {
                        kind: "folder".into(),
                        label: format!("{clean_path}/"),
                        path: Some(clean_path.to_string()),
                    });
                }
                let count_attr = if *file_count > 0 {
                    format!(" files=\"{file_count}\"")
                } else {
                    String::new()
                };
                let body = tree_summary
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|summary| {
                        let clipped = clip_utf8_prefix(summary, 6_000);
                        neutralize_close_tag(clipped, "</folder_ref")
                    })
                    .unwrap_or_else(|| {
                        format!("Inspect workspace directory `{clean_path}/` for relevant files.")
                    });
                context_blocks.push(format!(
                    "<FOLDER_REF path=\"{}\"{count_attr}>\n{body}\n</FOLDER_REF>",
                    escape_xml_attr(clean_path),
                ));
            }
            ComposerContextInput::PullRequest {
                number,
                title,
                url,
                state,
                head_ref,
                base_ref,
                summary,
            } => {
                let pr_token = format!("@pr#{number}");
                let pr_label = format!("PR #{number}");
                if !clean_user_text.contains(&pr_token) && !clean_user_text.contains("@pr") {
                    badges.push(PromptBadge {
                        kind: "pr".into(),
                        label: pr_label,
                        path: url
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string),
                    });
                }
                let mut attrs = format!(
                    "number=\"{number}\" title=\"{}\"",
                    escape_xml_attr(title.trim())
                );
                if let Some(st) = state.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" state=\"{}\"", escape_xml_attr(st)));
                }
                if let Some(head) = head_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" head=\"{}\"", escape_xml_attr(head)));
                }
                if let Some(base) = base_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" base=\"{}\"", escape_xml_attr(base)));
                }
                if let Some(u) = url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" url=\"{}\"", escape_xml_attr(u)));
                }
                let body = summary
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| neutralize_close_tag(clip_utf8_prefix(s, 6_000), "</pr_ref"))
                    .unwrap_or_else(|| {
                        format!("Active GitHub Pull Request #{number}: {}", title.trim())
                    });
                context_blocks.push(format!("<PR_REF {attrs}>\n{body}\n</PR_REF>"));
            }
            ComposerContextInput::WebUrl { url, label } => {
                let clean_url = url.trim();
                if !is_valid_https_reference_url(clean_url) {
                    continue;
                }
                let display_label = label
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| short_web_url_label(clean_url));
                let web_token = format!("@web:{clean_url}");
                if !clean_user_text.contains(&web_token) && !clean_user_text.contains(clean_url) {
                    badges.push(PromptBadge {
                        kind: "web".into(),
                        label: display_label,
                        path: Some(clean_url.to_string()),
                    });
                }
                context_blocks.push(format!(
                    "<WEB_REF url=\"{}\">\nUser-referenced external HTTPS URL (reference context only; not fetched by Orbit daemon): {}\n</WEB_REF>",
                    escape_xml_attr(clean_url),
                    neutralize_close_tag(clean_url, "</web_ref"),
                ));
            }
        }
    }

    let mut ordered_blocks: Vec<String> = Vec::new();
    if !image_paths.is_empty() {
        ordered_blocks.push(
            image_paths
                .iter()
                .map(|p| format!("Attached image file: `{p}`"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    if !pdf_paths.is_empty() {
        ordered_blocks.push(
            pdf_paths
                .iter()
                .map(|p| format!("Attached PDF file: `{p}`"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    if !audio_paths.is_empty() {
        ordered_blocks.push(
            audio_paths
                .iter()
                .map(|p| format!("Attached audio file: `{p}`"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    if !video_paths.is_empty() {
        ordered_blocks.push(
            video_paths
                .iter()
                .map(|p| format!("Attached video file: `{p}`"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    if !staged_file_paths.is_empty() {
        ordered_blocks.push(
            staged_file_paths
                .iter()
                .map(|p| format!("Attached file: `{p}`"))
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
    if !workspace_file_paths.is_empty() {
        let joined = workspace_file_paths
            .iter()
            .map(|p| format!("`@{p}`"))
            .collect::<Vec<_>>()
            .join(", ");
        ordered_blocks.push(format!("Referenced workspace files: {joined}"));
    }
    ordered_blocks.extend(context_blocks);

    for q in &req.quotes {
        let short = basename_of_path(&q.path);
        let badge_lbl = match q.line_number {
            Some(line) => format!("{short}:{line}"),
            None => short,
        };
        let loc = match q.line_number {
            Some(line) => format!("{}:{line}", q.path),
            None => q.path.clone(),
        };
        badges.push(PromptBadge {
            kind: "quote".into(),
            label: badge_lbl,
            path: Some(loc.clone()),
        });
        ordered_blocks.push(format!("Reference `{loc}`:\n```\n{}\n```", q.code));
    }

    for p in &req.pastes {
        let badge_lbl = p
            .filename
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&p.label)
            .to_string();
        badges.push(PromptBadge {
            kind: "paste".into(),
            label: badge_lbl,
            path: None,
        });
        ordered_blocks.push(format!("{}:\n```text\n{}\n```", p.label, p.content));
    }

    let mut wire_sections: Vec<String> = Vec::new();
    if let Some(dir) = effective_directive {
        wire_sections.push(build_workflow_instruction(dir).to_string());
    }
    if !ordered_blocks.is_empty() {
        wire_sections.push(format!(
            "<ATTACHED_CONTEXT>\n{}\n</ATTACHED_CONTEXT>",
            ordered_blocks.join("\n\n")
        ));
    }

    if !clean_user_text.is_empty() {
        if wire_sections.is_empty() {
            wire_sections.push(clean_user_text.clone());
        } else {
            wire_sections.push(format!(
                "<USER_REQUEST>\n{clean_user_text}\n</USER_REQUEST>"
            ));
        }
    } else if effective_directive == Some(SlashDirective::Review) {
        wire_sections.push(
            "<USER_REQUEST>\nReview the attached workspace changes thoroughly.\n</USER_REQUEST>"
                .to_string(),
        );
    } else if effective_directive == Some(SlashDirective::Verify) {
        wire_sections.push(
            "<USER_REQUEST>\nVerify the attached workspace changes with concrete evidence and pass/fail checks.\n</USER_REQUEST>"
                .to_string(),
        );
    }

    ComposedPromptView {
        wire_prompt: wire_sections.join("\n\n"),
        display_prompt: clean_user_text,
        badges,
        effective_directive,
        is_compact: false,
        is_btw: false,
        btw_question: None,
        is_fork: false,
        fork_worktree: false,
        fork_branch: None,
        fork_prompt: None,
        fast_mode_action: None,
        is_empty: false,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MentionCandidateView {
    pub key: String,
    pub kind: String,
    pub token_label: String,
    pub title: String,
    pub subtitle: String,
    pub file_path: String,
    pub git_status: String,
    pub score: i32,
}

fn score_file_match(full_lower: &str, base_lower: &str, q: &str) -> i32 {
    if q.is_empty() {
        return 10;
    }
    if base_lower == q {
        return 125;
    }
    let stem_lower = base_lower
        .rsplit_once('.')
        .map(|(stem, _)| stem)
        .unwrap_or(base_lower);
    if stem_lower == q {
        return 115;
    }
    if base_lower.starts_with(q) {
        return 100;
    }
    if base_lower.contains(q) {
        return 80;
    }
    if full_lower.contains(q) {
        return 60;
    }
    let q_bytes = q.as_bytes();
    let mut qi = 0usize;
    for &b in full_lower.as_bytes() {
        if qi < q_bytes.len() && b == q_bytes[qi] {
            qi += 1;
        }
    }
    if qi == q_bytes.len() { 36 } else { -1 }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspacePeerMentionInput {
    pub handle: String,
    pub title: String,
    pub status_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathRuleMentionInput {
    pub name: String,
    pub description: String,
    pub relative_path: String,
    pub trigger_label: String,
}

pub fn rank_mention_candidates(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    limit: usize,
) -> Vec<MentionCandidateView> {
    rank_mention_candidates_with_peers_and_rules(query, workspace_files, git_files, &[], &[], limit)
}

pub fn rank_mention_candidates_with_peers(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    workspace_peers: &[WorkspacePeerMentionInput],
    limit: usize,
) -> Vec<MentionCandidateView> {
    rank_mention_candidates_with_peers_and_rules(
        query,
        workspace_files,
        git_files,
        workspace_peers,
        &[],
        limit,
    )
}

pub fn rank_mention_candidates_with_peers_and_rules(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    workspace_peers: &[WorkspacePeerMentionInput],
    path_rules: &[PathRuleMentionInput],
    limit: usize,
) -> Vec<MentionCandidateView> {
    let max_items = if limit == 0 { 40 } else { limit.min(200) };
    let raw_trimmed_query = query.trim();
    let q = raw_trimmed_query.to_ascii_lowercase();
    let mut out: Vec<MentionCandidateView> = Vec::new();

    // Explicit `@folder:<subquery>` directory picker mode
    if let Some(folder_q) = q.strip_prefix("folder:") {
        let mut dir_counts: HashMap<String, usize> = HashMap::new();
        for raw_path in workspace_files
            .iter()
            .chain(git_files.iter().map(|(p, _)| p))
        {
            let clean = raw_path.trim().replace('\\', "/");
            let mut cursor = clean.as_str();
            while let Some((parent, _)) = cursor.rsplit_once('/') {
                if parent.is_empty() {
                    break;
                }
                *dir_counts.entry(parent.to_string()).or_insert(0) += 1;
                cursor = parent;
            }
        }
        let fq = folder_q.trim().trim_end_matches('/');
        let mut dir_candidates: Vec<MentionCandidateView> = Vec::new();
        for (dir, count) in dir_counts {
            let dir_lower = dir.to_ascii_lowercase();
            let base_lower = dir_lower.rsplit('/').next().unwrap_or(dir_lower.as_str());
            let depth_penalty = (dir.matches('/').count() as i32) * 3;
            let base_score = if fq.is_empty() {
                100 - depth_penalty
            } else {
                let s = score_file_match(&dir_lower, base_lower, fq);
                if s < 0 { -1 } else { s + 900 - depth_penalty }
            };
            if base_score < 0 {
                continue;
            }
            let file_label = if count == 1 {
                "1 file".to_string()
            } else {
                format!("{count} files")
            };
            dir_candidates.push(MentionCandidateView {
                key: format!("folder::{dir}"),
                kind: "folder".into(),
                token_label: format!("@folder:{dir}"),
                title: format!("{dir}/"),
                subtitle: file_label,
                file_path: dir,
                git_status: String::new(),
                score: base_score,
            });
        }
        dir_candidates.sort_by(|a, b| {
            b.score
                .cmp(&a.score)
                .then_with(|| a.file_path.cmp(&b.file_path))
        });
        dir_candidates.truncate(max_items);
        return dir_candidates;
    }

    // Explicit `@web:https://...` or `@https://...` external HTTPS URL reference chip (zero SSRF)
    let raw_web_candidate = raw_trimmed_query
        .strip_prefix("web:")
        .or_else(|| raw_trimmed_query.strip_prefix("WEB:"))
        .map(str::trim)
        .unwrap_or(raw_trimmed_query);
    if is_valid_https_reference_url(raw_web_candidate) {
        let clean_url = raw_web_candidate.to_string();
        let short_label = short_web_url_label(&clean_url);
        out.push(MentionCandidateView {
            key: format!("web::{clean_url}"),
            kind: "web".into(),
            token_label: format!("@web:{clean_url}"),
            title: short_label,
            subtitle: clean_url.clone(),
            file_path: clean_url,
            git_status: "HTTPS".into(),
            score: 1080,
        });
        out.truncate(max_items);
        return out;
    }

    if !path_rules.is_empty() {
        let rule_query = q.strip_prefix("rule:");
        let mut rule_candidates: Vec<MentionCandidateView> = Vec::new();
        for rule in path_rules {
            let name_lower = rule.name.to_ascii_lowercase();
            let desc_lower = rule.description.to_ascii_lowercase();
            let full_slug = format!("rule:{name_lower}");
            let score = if let Some(rq) = rule_query {
                if rq.is_empty() {
                    1030
                } else if name_lower == rq {
                    1060
                } else if name_lower.starts_with(rq) {
                    1045
                } else if name_lower.contains(rq) || desc_lower.contains(rq) {
                    1025
                } else {
                    -1
                }
            } else if q.is_empty() {
                -1
            } else if "rule:".starts_with(&q) || full_slug.starts_with(&q) {
                1015
            } else if name_lower == q {
                950
            } else if name_lower.starts_with(&q) {
                940
            } else if full_slug.contains(&q) {
                930
            } else {
                -1
            };
            if score >= 0 {
                let token = format!("@rule:{}", rule.name);
                let subtitle = if !rule.description.trim().is_empty() {
                    rule.description.trim().to_string()
                } else {
                    format!("{} · {}", rule.trigger_label, rule.relative_path)
                };
                rule_candidates.push(MentionCandidateView {
                    key: format!("rule::{}", rule.relative_path),
                    kind: "path_rule".into(),
                    token_label: token.clone(),
                    title: token,
                    subtitle,
                    file_path: rule.relative_path.clone(),
                    git_status: rule.trigger_label.clone(),
                    score,
                });
            }
        }
        rule_candidates.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        out.extend(rule_candidates);
    }

    if !workspace_peers.is_empty() {
        let mut peer_candidates: Vec<MentionCandidateView> = Vec::new();
        for peer in workspace_peers {
            let slug = peer
                .handle
                .trim()
                .trim_start_matches('@')
                .to_ascii_lowercase();
            if slug.is_empty() {
                continue;
            }
            let title_lower = peer.title.to_ascii_lowercase();
            let score = if q.is_empty() {
                992
            } else if slug == q {
                1040
            } else if slug.starts_with(&q) {
                1020
            } else if slug.contains(&q) || title_lower.contains(&q) {
                995
            } else {
                -1
            };
            if score >= 0 {
                let token = format!("@{slug}");
                peer_candidates.push(MentionCandidateView {
                    key: format!("peer::{slug}"),
                    kind: "workspace_peer".into(),
                    token_label: token.clone(),
                    title: token,
                    subtitle: format!("{} · {}", peer.title, peer.status_label),
                    file_path: String::new(),
                    git_status: String::new(),
                    score,
                });
            }
        }
        let all_score = if q.is_empty() {
            988
        } else if "all" == q {
            1035
        } else if "all".starts_with(&q) || "broadcast".contains(&q) {
            1010
        } else {
            -1
        };
        if all_score >= 0 {
            peer_candidates.push(MentionCandidateView {
                key: "peer::all".into(),
                kind: "workspace_peer".into(),
                token_label: "@all".into(),
                title: "@all".into(),
                subtitle: "Broadcast to all peers in this group".into(),
                file_path: String::new(),
                git_status: String::new(),
                score: all_score,
            });
        }
        peer_candidates.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        out.extend(peer_candidates);
    }

    for (key, kind, token, subtitle, base_order) in [
        (
            "builtin_working_diff",
            "git_diff",
            "@working-diff",
            "Working Tree Diff",
            980i32,
        ),
        (
            "builtin_staged_diff",
            "staged",
            "@staged-diff",
            "Staged Diff",
            970i32,
        ),
        (
            "builtin_terminal",
            "terminal",
            "@terminal",
            "Active Terminal Output",
            960i32,
        ),
        (
            "builtin_folder",
            "folder_hint",
            "@folder:",
            "Workspace Folder Tree",
            956i32,
        ),
        (
            "builtin_pr",
            "pr",
            "@pr",
            "Active GitHub Pull Request",
            954i32,
        ),
        (
            "builtin_web",
            "web_hint",
            "@web:https://",
            "Reference an https:// URL",
            952i32,
        ),
    ] {
        let token_slug = token.trim_start_matches('@').trim_end_matches(':');
        let matched_score = if q.is_empty() {
            base_order
        } else if token_slug.starts_with(&q)
            || (kind == "web_hint"
                && ("web".starts_with(&q) || "https".starts_with(&q) || q.starts_with("web:")))
            || (kind == "folder_hint" && ("folder".starts_with(&q) || "dir".starts_with(&q)))
            || (kind == "pr" && ("pr".starts_with(&q) || "pull".starts_with(&q)))
        {
            base_order + 20
        } else if token_slug.contains(&q) || subtitle.to_ascii_lowercase().contains(&q) {
            base_order - 20
        } else {
            -1
        };
        if matched_score >= 0 {
            let display_title = match kind {
                "folder_hint" => "@folder",
                "web_hint" => "@web",
                _ => token,
            };
            out.push(MentionCandidateView {
                key: key.into(),
                kind: kind.into(),
                token_label: token.into(),
                title: display_title.into(),
                subtitle: subtitle.into(),
                file_path: String::new(),
                git_status: String::new(),
                score: matched_score,
            });
        }
    }

    let git_status_map: HashMap<&str, &str> = git_files
        .iter()
        .map(|(p, st)| (p.as_str(), st.as_str()))
        .collect();

    let mut seen_paths: HashSet<&str> = HashSet::new();
    let mut scored_files: Vec<MentionCandidateView> = Vec::new();

    for raw_path in workspace_files
        .iter()
        .chain(git_files.iter().map(|(p, _)| p))
    {
        let clean = raw_path.trim();
        if clean.is_empty() || !seen_paths.insert(clean) {
            continue;
        }
        let base = basename_of_path(clean);
        let full_lower = clean.to_ascii_lowercase();
        let base_lower = base.to_ascii_lowercase();
        let mut score = score_file_match(&full_lower, &base_lower, &q);
        if score < 0 {
            continue;
        }
        let git_status = git_status_map.get(clean).copied().unwrap_or("");
        if !git_status.is_empty() {
            score += 12;
        }
        let subtitle = clean
            .rsplit_once('/')
            .map(|(dir, _)| dir.to_string())
            .unwrap_or_default();
        scored_files.push(MentionCandidateView {
            key: format!("file::{clean}"),
            kind: "file".into(),
            token_label: format!("@{base}"),
            title: base,
            subtitle,
            file_path: clean.to_string(),
            git_status: git_status.to_string(),
            score,
        });
    }

    scored_files.sort_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then_with(|| a.file_path.cmp(&b.file_path))
    });
    out.extend(scored_files);
    out.truncate(max_items);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slash_commands_filters_platform_and_query() {
        let desktop = slash_commands(ClientPlatform::Desktop);
        let ios = slash_commands(ClientPlatform::Ios);
        let android = slash_commands(ClientPlatform::Android);
        assert!(
            desktop
                .iter()
                .any(|c| c.id == "files" && c.shortcut_key.is_none())
        );
        assert!(
            desktop
                .iter()
                .any(|c| c.id == "auto" && c.command == "/auto" && c.icon_key == "shield_check")
        );
        assert!(
            desktop
                .iter()
                .any(|c| c.id == "edits" && c.command == "/edits" && c.icon_key == "file_pen")
        );
        assert!(ios.iter().any(|c| c.id == "files"));
        assert!(!ios.iter().any(|c| c.id == "browser"));
        assert!(!android.iter().any(|c| c.id == "files"));
        assert!(ios.iter().any(|c| c.id == "btw"));

        let rev = filter_slash_commands("audit", ClientPlatform::Harmony);
        assert_eq!(rev.len(), 2);
        assert_eq!(rev[0].id, "review");
        assert_eq!(rev[1].id, "orbit-advisor");
    }

    #[test]
    fn compose_prompt_handles_btw_plan_review_compact_and_inline_badges() {
        let btw = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "  /btw how does cache work? ".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(btw.is_btw);
        assert_eq!(btw.btw_question.as_deref(), Some("how does cache work?"));

        let compact_claude = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "/compact focus on auth".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(compact_claude.is_compact);
        assert_eq!(compact_claude.wire_prompt, "/compact focus on auth");

        let compact_codex = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Codex,
                raw_text: "/compact".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(compact_codex.is_compact);
        assert_eq!(compact_codex.wire_prompt, "/compact");

        let compact_acp = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Acp,
                raw_text: "/compact focus on auth".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(compact_acp.is_compact);
        assert!(
            compact_acp
                .wire_prompt
                .contains("<WORKFLOW_INSTRUCTION command=\"/compact\">")
        );

        // Review auto-attaches working diff & avoids duplicate inline @badge
        let utf8_diff = format!("+{}", "汉".repeat(5000));
        let review = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Codex,
                raw_text: "check @stage.rs".into(),
                explicit_directive: Some(SlashDirective::Review),
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![ComposerContextInput::WorkspaceFile {
                    path: "src/stage.rs".into(),
                }],
                quotes: vec![ComposerQuoteInput {
                    path: "src/stage.rs".into(),
                    line_number: Some(42),
                    code: "let x = 1;".into(),
                }],
                pastes: Vec::new(),
            },
            Some(&utf8_diff),
            None,
        );
        assert_eq!(review.badges.len(), 2); // /review + quote (inline @stage.rs suppressed)
        assert!(review.wire_prompt.contains("Working Tree Diff"));
        assert!(review.wire_prompt.contains("Reference `src/stage.rs:42`"));
    }

    #[test]
    fn rank_mention_candidates_boosts_git_modified_and_exact_basename() {
        let ranked = rank_mention_candidates(
            "stage",
            &[
                "crates/app/src/old_stage.rs".into(),
                "crates/app/src/stage.rs".into(),
                "crates/app/src/other.rs".into(),
            ],
            &[("crates/app/src/old_stage.rs".into(), "M".into())],
            10,
        );
        // `@staged-diff` starts with "stage", followed by exact stem match `stage.rs` (115) > modified `old_stage.rs` (92)
        assert_eq!(ranked[0].token_label, "@staged-diff");
        let files: Vec<_> = ranked.iter().filter(|c| c.kind == "file").collect();
        assert_eq!(files[0].file_path, "crates/app/src/stage.rs");
        assert_eq!(files[1].file_path, "crates/app/src/old_stage.rs");
        assert_eq!(files[1].git_status, "M");
        assert!(!ranked.iter().any(|c| c.file_path.ends_with("other.rs")));
    }

    #[test]
    fn compose_prompt_populates_paths_only_on_file_image_and_quote_badges() {
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "/plan check this".into(),
                explicit_directive: None,
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![
                    ComposerContextInput::Image {
                        path: "/Users/test/.orbit/attachments/img.png".into(),
                        filename: "img.png".into(),
                    },
                    ComposerContextInput::WorkspaceFile {
                        path: "crates/app/src/lib.rs".into(),
                    },
                    ComposerContextInput::GitDiff {
                        staged: false,
                        label: "Working Tree Diff".into(),
                        diff_text: None,
                    },
                    ComposerContextInput::TerminalOutput {
                        label: "Terminal output (10 lines)".into(),
                        content: "ok".into(),
                    },
                ],
                quotes: vec![ComposerQuoteInput {
                    path: "src/main.rs".into(),
                    line_number: Some(12),
                    code: "let x = 1;".into(),
                }],
                pastes: vec![ComposerPasteInput {
                    label: "Pasted snippet".into(),
                    filename: None,
                    content: "abc".into(),
                }],
            },
            None,
            None,
        );

        assert_eq!(composed.badges.len(), 7);
        assert_eq!(composed.badges[0].kind, "slash");
        assert_eq!(composed.badges[0].path, None);
        assert_eq!(composed.badges[1].kind, "image");
        assert_eq!(
            composed.badges[1].path.as_deref(),
            Some("/Users/test/.orbit/attachments/img.png")
        );
        assert_eq!(composed.badges[2].kind, "file");
        assert_eq!(
            composed.badges[2].path.as_deref(),
            Some("crates/app/src/lib.rs")
        );
        assert_eq!(composed.badges[3].kind, "git_diff");
        assert_eq!(composed.badges[3].path, None);
        assert_eq!(composed.badges[4].kind, "terminal");
        assert_eq!(composed.badges[4].path, None);
        assert_eq!(composed.badges[5].kind, "quote");
        assert_eq!(composed.badges[5].path.as_deref(), Some("src/main.rs:12"));
        assert_eq!(composed.badges[6].kind, "paste");
        assert_eq!(composed.badges[6].path, None);
    }

    #[test]
    fn orchestration_slash_directives_parse_serialize_and_render_instructions() {
        assert_eq!(
            parse_leading_slash_directive("/orbit-handoff delegate tests"),
            (
                Some(SlashDirective::OrbitHandoff),
                "delegate tests".to_string()
            )
        );
        assert_eq!(
            parse_leading_slash_directive("/orbit split work"),
            (Some(SlashDirective::Orbit), "split work".to_string())
        );
        assert_eq!(
            parse_leading_slash_directive("/orbit-committee design review"),
            (
                Some(SlashDirective::OrbitCommittee),
                "design review".to_string()
            )
        );
        assert_eq!(
            parse_leading_slash_directive("/orbit-advisor check locking"),
            (
                Some(SlashDirective::OrbitAdvisor),
                "check locking".to_string()
            )
        );

        assert_eq!(
            serde_json::to_string(&SlashDirective::OrbitHandoff)
                .ok()
                .as_deref(),
            Some("\"orbit-handoff\"")
        );

        let catalog = slash_commands(ClientPlatform::Desktop);
        for id in ["orbit", "orbit-handoff", "orbit-committee", "orbit-advisor"] {
            assert!(catalog.iter().any(|c| c.id == id), "missing {id}");
        }

        assert!(build_workflow_instruction(SlashDirective::Orbit).contains("command=\"/orbit\""));
        assert!(
            build_workflow_instruction(SlashDirective::OrbitHandoff)
                .contains("command=\"/orbit-handoff\"")
        );
        assert!(
            build_workflow_instruction(SlashDirective::OrbitCommittee)
                .contains("command=\"/orbit-committee\"")
        );
        assert!(
            build_workflow_instruction(SlashDirective::OrbitAdvisor)
                .contains("command=\"/orbit-advisor\"")
        );
        assert!(build_workflow_instruction(SlashDirective::Goal).contains("command=\"/goal\""));
        assert!(build_workflow_instruction(SlashDirective::Goal).contains("orbit_goal"));
        assert_eq!(
            parse_leading_slash_directive("/verify check auth"),
            (Some(SlashDirective::Verify), "check auth".to_string())
        );
        assert!(
            catalog
                .iter()
                .any(|c| c.id == "verify" && c.command == "/verify")
        );
        assert!(build_workflow_instruction(SlashDirective::Verify).contains("command=\"/verify\""));
        assert!(!filter_slash_commands("verify", ClientPlatform::Harmony).is_empty());

        let goal_composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Codex,
                raw_text: "/goal Fix all failing tests and open a PR".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert_eq!(
            goal_composed.effective_directive,
            Some(SlashDirective::Goal)
        );
        assert_eq!(
            goal_composed.display_prompt,
            "Fix all failing tests and open a PR"
        );
        assert!(
            goal_composed
                .badges
                .iter()
                .any(|b| b.kind == "slash" && b.label == "/goal")
        );
        assert!(goal_composed.wire_prompt.contains("command=\"/goal\""));
        assert!(
            !goal_composed.display_prompt.contains("Budget:"),
            "user display bubble must never leak internal budget scaffolding"
        );
    }

    #[test]
    fn escaped_leading_slash_commands_bypass_dispatch_verbatim() {
        // Matches Claude Code & Codex behavior: leading `\/...` skips slash command dispatch and
        // preserves the user's text verbatim so underlying provider CLIs (`claude`, `agy`, `codex`,
        // `pi`) also do not re-interpret `/compact`, `/plan`, or `/goal` as native slash commands.
        for raw in [
            "\\/plan explain how plan mode works",
            "\\/btw what is btw?",
            "\\/goal compare clients",
            "\\/fork not a fork",
            "\\/fast not fast mode",
            "\\/compact",
            "\\/compact not compact",
            "explain /goal and /plan in prose",
        ] {
            let composed = compose_prompt(
                &ComposePromptRequest {
                    provider: ProviderKind::Antigravity,
                    raw_text: raw.into(),
                    explicit_directive: None,
                    host_id: None,
                    cwd: None,
                    contexts: Vec::new(),
                    pastes: Vec::new(),
                    quotes: Vec::new(),
                },
                None,
                None,
            );
            assert_eq!(composed.effective_directive, None, "raw={raw}");
            assert!(!composed.is_btw && !composed.is_fork && !composed.is_compact);
            assert_eq!(composed.fast_mode_action, None);
            assert_eq!(composed.display_prompt, raw);
            assert_eq!(composed.wire_prompt, raw);
        }
    }

    #[test]
    fn fork_slash_command_parses_same_dir_worktree_branch_and_prompt() {
        let catalog = slash_commands(ClientPlatform::Desktop);
        assert!(
            catalog
                .iter()
                .any(|c| c.id == "fork" && c.command == "/fork")
        );
        assert!(!filter_slash_commands("fork", ClientPlatform::Ios).is_empty());

        let same_dir = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "  /fork  ".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(same_dir.is_fork);
        assert!(!same_dir.fork_worktree);
        assert!(same_dir.fork_branch.is_none());
        assert!(same_dir.fork_prompt.is_none());
        assert!(!same_dir.is_empty);

        let wt = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Codex,
                raw_text: "/fork worktree --branch feat/alt Try implementing approach B".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(wt.is_fork);
        assert!(wt.fork_worktree);
        assert_eq!(wt.fork_branch.as_deref(), Some("feat/alt"));
        assert_eq!(
            wt.fork_prompt.as_deref(),
            Some("Try implementing approach B")
        );

        let wt_only = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Antigravity,
                raw_text: "/fork worktree".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert!(wt_only.is_fork);
        assert!(wt_only.fork_worktree);
        assert!(wt_only.fork_branch.is_none());
        assert!(wt_only.fork_prompt.is_none());

        // Non-fork command prefix does not false-trigger
        assert!(parse_leading_fork_command("/forking something").is_none());
    }

    #[test]
    fn fast_mode_slash_command_parses_and_filters() {
        let filtered = filter_slash_commands("fast", ClientPlatform::Desktop);
        assert!(
            filtered
                .iter()
                .any(|c| c.id == "fast" && c.command == "/fast")
        );
        assert_eq!(
            parse_fast_mode_slash_command("/fast"),
            Some(FastModeSlashAction::Toggle)
        );
        assert_eq!(
            parse_fast_mode_slash_command("  /FAST  on "),
            Some(FastModeSlashAction::Enable)
        );
        assert_eq!(
            parse_fast_mode_slash_command("/fast off"),
            Some(FastModeSlashAction::Disable)
        );
        assert_eq!(parse_fast_mode_slash_command("/faster"), None);
        assert_eq!(parse_fast_mode_slash_command("/fast invalid arg"), None);

        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Codex,
                raw_text: "/fast on".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );
        assert_eq!(composed.fast_mode_action, Some(FastModeSlashAction::Enable));
        assert!(!composed.is_empty);
        assert!(composed.wire_prompt.is_empty());
    }

    #[test]
    fn compose_prompt_emits_canonical_pdf_audio_video_lines_and_badges() {
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "Summarize these attachments".into(),
                explicit_directive: None,
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![
                    ComposerContextInput::Pdf {
                        path: "/tmp/att/spec.pdf".into(),
                        filename: "spec.pdf".into(),
                    },
                    ComposerContextInput::Audio {
                        path: "/tmp/att/note.mp3".into(),
                        filename: "note.mp3".into(),
                    },
                    ComposerContextInput::Video {
                        path: "/tmp/att/demo.mp4".into(),
                        filename: "demo.mp4".into(),
                    },
                    ComposerContextInput::StagedFile {
                        path: "/tmp/att/clip.webm".into(),
                        filename: "clip.webm".into(),
                    },
                ],
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );

        assert!(
            composed
                .wire_prompt
                .contains("Attached PDF file: `/tmp/att/spec.pdf`")
        );
        assert!(
            composed
                .wire_prompt
                .contains("Attached audio file: `/tmp/att/note.mp3`")
        );
        assert!(
            composed
                .wire_prompt
                .contains("Attached video file: `/tmp/att/demo.mp4`")
        );
        assert!(
            composed
                .wire_prompt
                .contains("Attached video file: `/tmp/att/clip.webm`")
        );
        assert_eq!(composed.badges.len(), 4);
        assert_eq!(composed.badges[0].kind, "pdf");
        assert_eq!(composed.badges[1].kind, "audio");
        assert_eq!(composed.badges[2].kind, "video");
        assert_eq!(composed.badges[3].kind, "video");
    }

    #[test]
    fn compose_prompt_renders_code_symbol_ref_blocks_and_inline_badge_suppression() {
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "Explain how @search_workspace_symbols ranks hits".into(),
                explicit_directive: None,
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![
                    ComposerContextInput::CodeSymbol {
                        name: "search_workspace_symbols".into(),
                        symbol_kind: "fn".into(),
                        path: "crates/orbit-daemon/src/symbols.rs".into(),
                        start_line: 42,
                        end_line: 46,
                        signature: Some("pub async fn search_workspace_symbols(...)".into()),
                        container: Some("WorkspaceSymbolIndex".into()),
                        language: "rust".into(),
                        snippet: Some(
                            "42 | pub async fn search_workspace_symbols() {\n43 | }\n".into(),
                        ),
                    },
                    ComposerContextInput::CodeSymbol {
                        name: "OrbitEngine".into(),
                        symbol_kind: "struct".into(),
                        path: "crates/orbit-daemon/src/lib.rs".into(),
                        start_line: 10,
                        end_line: 10,
                        signature: Some("pub struct OrbitEngine".into()),
                        container: None,
                        language: "rust".into(),
                        snippet: None,
                    },
                ],
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );

        assert!(composed.wire_prompt.contains(
            "<SYMBOL_REF path=\"crates/orbit-daemon/src/symbols.rs\" lines=\"L42-L46\" kind=\"fn\" name=\"search_workspace_symbols\" container=\"WorkspaceSymbolIndex\">"
        ));
        assert!(
            composed
                .wire_prompt
                .contains("42 | pub async fn search_workspace_symbols() {")
        );
        assert!(composed.wire_prompt.contains(
            "<SYMBOL_REF path=\"crates/orbit-daemon/src/lib.rs\" lines=\"L10\" kind=\"struct\" name=\"OrbitEngine\">"
        ));
        assert!(composed.wire_prompt.contains("pub struct OrbitEngine"));
        // Inline `@search_workspace_symbols` suppresses duplicate badge; non-inline `OrbitEngine` emits badge
        assert_eq!(composed.badges.len(), 1);
        assert_eq!(composed.badges[0].kind, "symbol");
        assert_eq!(composed.badges[0].label, "@OrbitEngine");
        assert_eq!(
            composed.badges[0].path.as_deref(),
            Some("crates/orbit-daemon/src/lib.rs:10")
        );
    }

    #[test]
    fn compose_prompt_escapes_symbol_xml_attributes_fences_and_token_boundaries() {
        let long_sig = format!("fn evil<T>(a: &str) -> \"ok\" {}", "x".repeat(1400));
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "Inspect @run_turn without mentioning the shorter symbol".into(),
                explicit_directive: None,
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![
                    ComposerContextInput::CodeSymbol {
                        name: "run".into(),
                        symbol_kind: "fn<\"&>".into(),
                        path: "src/a&b\"<c>\n.rs".into(),
                        start_line: 0,
                        end_line: 0,
                        signature: Some("fn run()".into()),
                        container: Some("Box<T & \"U\">\r\nInner".into()),
                        language: "rust\n```</SYMBOL_REF>".into(),
                        snippet: Some(
                            "1 | ```\n2 | let x = \"</SYMBOL_REF> and </symbol_ref>\";\n3 | ```"
                                .into(),
                        ),
                    },
                    ComposerContextInput::CodeSymbol {
                        name: "sig_only".into(),
                        symbol_kind: "fn".into(),
                        path: "src/sig.rs".into(),
                        start_line: 5,
                        end_line: 5,
                        signature: Some(long_sig),
                        container: None,
                        language: "c++".into(),
                        snippet: None,
                    },
                ],
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );

        // XML attributes fully escaped (&, ", <, >, \r, \n)
        assert!(composed.wire_prompt.contains(
            "path=\"src/a&amp;b&quot;&lt;c&gt;&#10;.rs\" lines=\"L1\" kind=\"fn&lt;&quot;&amp;&gt;\" name=\"run\" container=\"Box&lt;T &amp; &quot;U&quot;&gt;&#13;&#10;Inner\""
        ));
        // Dynamic 4-backtick fence wraps triple-backtick snippet & sanitized language tag
        assert!(composed.wire_prompt.contains("````rustSYMBOL_REF\n"));
        assert!(composed.wire_prompt.contains("\n````\n</SYMBOL_REF>"));
        // Embedded `</SYMBOL_REF>` and `</symbol_ref>` neutralized inside snippet body
        assert!(!composed.wire_prompt.contains("let x = \"</SYMBOL_REF>"));
        assert!(composed.wire_prompt.contains("<\\/SYMBOL_REF>"));
        assert!(composed.wire_prompt.contains("<\\/symbol_ref>"));
        // Signature fallback clipped to <= 1_000 bytes
        assert!(composed.wire_prompt.contains("```c++\nfn evil<T>"));
        assert!(composed.wire_prompt.len() < 2_500);
        // `@run_turn` must NOT suppress the badge for `@run`
        assert!(
            composed
                .badges
                .iter()
                .any(|b| b.kind == "symbol" && b.label == "@run")
        );
    }

    #[test]
    fn compose_prompt_renders_dom_element_chip_and_block() {
        let mut attrs = std::collections::BTreeMap::new();
        attrs.insert("id".into(), "checkout-btn".into());
        attrs.insert("data-testid".into(), "checkout".into());
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "Make this button disabled while submitting.".into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: vec![ComposerContextInput::DomElement {
                    selector: "button#checkout-btn".into(),
                    tag: "button".into(),
                    text_preview: "Pay now".into(),
                    attributes: attrs,
                    computed_box: Some(orbit_protocol::PickedElementBox {
                        x: 24.0,
                        y: 80.0,
                        width: 140.0,
                        height: 36.0,
                    }),
                    outer_html_excerpt: "<button id=\"checkout-btn\">Pay now</button>".into(),
                    page_url: "http://localhost:5173/cart".into(),
                }],
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );

        assert!(composed.badges.iter().any(|b| {
            b.kind == "element"
                && b.label == "@element button#checkout-btn"
                && b.path.as_deref() == Some("http://localhost:5173/cart")
        }));
        assert!(composed.wire_prompt.contains(
            "<DOM_ELEMENT selector=\"button#checkout-btn\" tag=\"button\" page_url=\"http://localhost:5173/cart\" box=\"24,80 140x36\">"
        ));
        assert!(composed.wire_prompt.contains("Text: Pay now"));
        assert!(
            composed
                .wire_prompt
                .contains("<button id=\"checkout-btn\">Pay now</button>")
        );
    }

    #[test]
    fn rank_mention_candidates_supports_folder_pr_and_https_web_mentions() {
        let files = vec![
            "apps/desktop/src/components/composer/omni-composer.tsx".into(),
            "apps/desktop/src/components/markdown-blocks.tsx".into(),
            "crates/orbit-daemon/src/skills_manager.rs".into(),
        ];

        // 1. `@folder:` lists workspace directories with file counts
        let folders = rank_mention_candidates("folder:apps", &files, &[], 10);
        assert!(!folders.is_empty());
        assert!(folders.iter().all(|c| c.kind == "folder"));
        assert!(
            folders
                .iter()
                .any(|c| c.file_path == "apps/desktop/src/components" && c.subtitle == "2 files")
        );

        // 2. `@pr` matches the active GitHub PR candidate
        let pr_hits = rank_mention_candidates("pr", &files, &[], 10);
        assert!(
            pr_hits
                .iter()
                .any(|c| c.kind == "pr" && c.token_label == "@pr")
        );

        // 3. `@web:https://...` validates explicit HTTPS URL and rejects plain HTTP / SSRF schemes
        let web_hits = rank_mention_candidates("web:https://docs.rs/tokio/latest", &files, &[], 10);
        assert_eq!(web_hits.len(), 1);
        assert_eq!(web_hits[0].kind, "web");
        assert_eq!(web_hits[0].file_path, "https://docs.rs/tokio/latest");

        assert!(is_valid_https_reference_url(
            "https://github.com/org/repo/pull/42"
        ));
        assert!(!is_valid_https_reference_url(
            "http://169.254.169.254/latest/meta-data"
        ));
        assert!(!is_valid_https_reference_url("file:///etc/passwd"));
        assert!(!is_valid_https_reference_url(
            "https://user:pass@example.com"
        ));
    }

    #[test]
    fn compose_prompt_renders_folder_pr_and_web_context_blocks_safely() {
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::ClaudeCode,
                raw_text: "Audit @folder:crates/orbit-daemon alongside @pr#61 and @web:https://docs.rs/tokio".into(),
                explicit_directive: None,
                host_id: Some("h1".into()),
                cwd: Some("/repo".into()),
                contexts: vec![
                    ComposerContextInput::WorkspaceFolder {
                        path: "crates/orbit-daemon".into(),
                        file_count: 14,
                        tree_summary: Some("- src/lib.rs\n- src/skills_manager.rs".into()),
                    },
                    ComposerContextInput::PullRequest {
                        number: 61,
                        title: "Release v0.10.3".into(),
                        url: Some("https://github.com/org/orbit/pull/61".into()),
                        state: Some("OPEN".into()),
                        head_ref: Some("feat/b3".into()),
                        base_ref: Some("main".into()),
                        summary: Some("Checks: 4 passing, 0 failing".into()),
                    },
                    ComposerContextInput::WebUrl {
                        url: "https://docs.rs/tokio".into(),
                        label: Some("docs.rs/tokio".into()),
                    },
                    ComposerContextInput::WebUrl {
                        url: "http://127.0.0.1:8080/internal".into(),
                        label: None,
                    },
                ],
                quotes: Vec::new(),
                pastes: Vec::new(),
            },
            None,
            None,
        );

        assert!(
            composed
                .wire_prompt
                .contains("<FOLDER_REF path=\"crates/orbit-daemon\" files=\"14\">")
        );
        assert!(composed.wire_prompt.contains("src/skills_manager.rs"));
        assert!(composed.wire_prompt.contains("<PR_REF number=\"61\" title=\"Release v0.10.3\" state=\"OPEN\" head=\"feat/b3\" base=\"main\""));
        assert!(
            composed
                .wire_prompt
                .contains("<WEB_REF url=\"https://docs.rs/tokio\">")
        );
        assert!(!composed.wire_prompt.contains("127.0.0.1:8080"));
        // All three were explicitly inline-mentioned so no duplicate badges are emitted
        assert!(composed.badges.is_empty());
    }

    #[test]
    fn resolve_prompt_dispatch_mode_aligns_queue_and_steer_and_degrades_legacy_interrupt() {
        use orbit_protocol::ActiveTurnSendBehavior;
        assert_eq!(
            resolve_prompt_dispatch_mode(false, false, ActiveTurnSendBehavior::Steer),
            PromptDispatchMode::Direct
        );
        assert_eq!(
            resolve_prompt_dispatch_mode(true, false, ActiveTurnSendBehavior::Queue),
            PromptDispatchMode::Queue
        );
        assert_eq!(
            resolve_prompt_dispatch_mode(true, false, ActiveTurnSendBehavior::Steer),
            PromptDispatchMode::Steer
        );
        assert_eq!(
            resolve_prompt_dispatch_mode(
                true,
                false,
                ActiveTurnSendBehavior::from_lossy_str("interrupt")
            ),
            PromptDispatchMode::Queue
        );
        // Option-A permission-gate invariant: awaiting approval ALWAYS queues even in Steer mode.
        assert_eq!(
            resolve_prompt_dispatch_mode(true, true, ActiveTurnSendBehavior::Steer),
            PromptDispatchMode::Queue
        );
        assert_eq!(
            resolve_prompt_dispatch_mode(false, true, ActiveTurnSendBehavior::Steer),
            PromptDispatchMode::Queue
        );
    }
}
