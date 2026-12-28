//! Agent session lifecycle, provider metadata, model catalogs, host identity,
//! composer draft sync, quota snapshots, and control-operation status types.

use std::collections::HashMap;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::{AttentionState, MeshScope, PromptBadge, WorkspaceClusterSuggestion, wire_is_false};

/// First-class supported coding agent CLIs in Orbit (native drivers + Universal ACP).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    #[serde(alias = "agy")]
    Antigravity,
    #[serde(alias = "openai")]
    Codex,
    #[serde(alias = "claude", alias = "claude-code")]
    ClaudeCode,
    #[serde(rename = "opencode", alias = "open_code", alias = "open-code")]
    OpenCode,
    #[serde(alias = "gemini", alias = "gemini-cli")]
    GeminiCli,
    #[serde(alias = "cursor", alias = "cursor-agent")]
    CursorAgent,
    #[serde(alias = "github_copilot", alias = "github-copilot")]
    Copilot,
    Goose,
    #[serde(alias = "pi-coding-agent", alias = "pi_coding_agent")]
    Pi,
    #[serde(alias = "kimi_cli", alias = "kimi-cli")]
    Kimi,
    Cline,
    #[serde(
        alias = "vibe",
        alias = "vibe_acp",
        alias = "vibe-acp",
        alias = "mistral-vibe"
    )]
    MistralVibe,
    #[serde(alias = "auggie", alias = "augment_code", alias = "augment-code")]
    Augment,
    #[serde(
        alias = "deepseek",
        alias = "deepseek-harness",
        alias = "deepseek_harness"
    )]
    Dsh,
    Acp,
}

impl ProviderKind {
    const NATIVE_PROVIDERS: [Self; 14] = [
        Self::ClaudeCode,
        Self::Codex,
        Self::Antigravity,
        Self::OpenCode,
        Self::GeminiCli,
        Self::CursorAgent,
        Self::Copilot,
        Self::Goose,
        Self::Pi,
        Self::Kimi,
        Self::Cline,
        Self::MistralVibe,
        Self::Augment,
        Self::Dsh,
    ];

    const ALL_PROVIDERS: [Self; 15] = [
        Self::ClaudeCode,
        Self::Codex,
        Self::Antigravity,
        Self::OpenCode,
        Self::GeminiCli,
        Self::CursorAgent,
        Self::Copilot,
        Self::Goose,
        Self::Pi,
        Self::Kimi,
        Self::Cline,
        Self::MistralVibe,
        Self::Augment,
        Self::Dsh,
        Self::Acp,
    ];

    /// All 14 first-class native coding agent providers in canonical display order.
    pub const fn native_all() -> &'static [Self] {
        &Self::NATIVE_PROVIDERS
    }

    /// All 15 coding agent providers (14 native + Universal ACP) in canonical display order.
    pub const fn all() -> &'static [Self] {
        &Self::ALL_PROVIDERS
    }

    /// Canonical wire/config slug matching serde serialization.
    pub const fn slug(self) -> &'static str {
        match self {
            Self::Antigravity => "antigravity",
            Self::Codex => "codex",
            Self::ClaudeCode => "claude_code",
            Self::OpenCode => "opencode",
            Self::GeminiCli => "gemini_cli",
            Self::CursorAgent => "cursor_agent",
            Self::Copilot => "copilot",
            Self::Goose => "goose",
            Self::Pi => "pi",
            Self::Kimi => "kimi",
            Self::Cline => "cline",
            Self::MistralVibe => "mistral_vibe",
            Self::Augment => "augment",
            Self::Dsh => "dsh",
            Self::Acp => "acp",
        }
    }

    /// Parse a provider slug or common CLI alias (case-insensitive).
    pub fn from_slug(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "antigravity" | "agy" => Some(Self::Antigravity),
            "codex" | "openai" => Some(Self::Codex),
            "claude_code" | "claude-code" | "claude" => Some(Self::ClaudeCode),
            "opencode" | "open_code" | "open-code" => Some(Self::OpenCode),
            "gemini_cli" | "gemini-cli" | "gemini" => Some(Self::GeminiCli),
            "cursor_agent" | "cursor-agent" | "cursor" => Some(Self::CursorAgent),
            "copilot" | "github_copilot" | "github-copilot" | "gh-copilot" => Some(Self::Copilot),
            "goose" => Some(Self::Goose),
            "pi" | "pi-coding-agent" | "pi_coding_agent" => Some(Self::Pi),
            "kimi" | "kimi_cli" | "kimi-cli" => Some(Self::Kimi),
            "cline" => Some(Self::Cline),
            "mistral_vibe" | "mistral-vibe" | "vibe" | "vibe-acp" | "vibe_acp" => {
                Some(Self::MistralVibe)
            }
            "augment" | "auggie" | "augment_code" | "augment-code" => Some(Self::Augment),
            "dsh" | "deepseek" | "deepseek-harness" | "deepseek_harness" => Some(Self::Dsh),
            "acp" => Some(Self::Acp),
            _ => None,
        }
    }

    pub const fn default_binary(self) -> &'static str {
        match self {
            Self::Antigravity => "agy",
            Self::Codex => "codex",
            Self::ClaudeCode => "claude",
            Self::OpenCode => "opencode",
            Self::GeminiCli => "gemini",
            Self::CursorAgent => "cursor-agent",
            Self::Copilot => "copilot",
            Self::Goose => "goose",
            Self::Pi => "pi",
            Self::Kimi => "kimi",
            Self::Cline => "cline",
            Self::MistralVibe => "vibe-acp",
            Self::Augment => "auggie",
            Self::Dsh => "dsh",
            Self::Acp => "acp",
        }
    }

    /// Alternate binary names checked during PATH discovery when `default_binary()` is absent.
    pub const fn fallback_binaries(self) -> &'static [&'static str] {
        match self {
            Self::MistralVibe => &["vibe"],
            _ => &[],
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Antigravity => "Antigravity",
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude Code",
            Self::OpenCode => "OpenCode",
            Self::GeminiCli => "Gemini CLI",
            Self::CursorAgent => "Cursor Agent",
            Self::Copilot => "GitHub Copilot",
            Self::Goose => "Goose",
            Self::Pi => "Pi",
            Self::Kimi => "Kimi CLI",
            Self::Cline => "Cline",
            Self::MistralVibe => "Mistral Vibe",
            Self::Augment => "Augment",
            Self::Dsh => "DeepSeek Harness",
            Self::Acp => "ACP Agent",
        }
    }

    pub const fn short_label(self) -> &'static str {
        match self {
            Self::Antigravity => "AGY",
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude",
            Self::OpenCode => "OpenCode",
            Self::GeminiCli => "Gemini",
            Self::CursorAgent => "Cursor",
            Self::Copilot => "Copilot",
            Self::Goose => "Goose",
            Self::Pi => "Pi",
            Self::Kimi => "Kimi",
            Self::Cline => "Cline",
            Self::MistralVibe => "Vibe",
            Self::Augment => "Augment",
            Self::Dsh => "DSH",
            Self::Acp => "ACP",
        }
    }

    pub const fn env_override_key(self) -> &'static str {
        match self {
            Self::Antigravity => "ORBIT_AGY_BIN",
            Self::Codex => "ORBIT_CODEX_BIN",
            Self::ClaudeCode => "ORBIT_CLAUDE_BIN",
            Self::OpenCode => "ORBIT_OPENCODE_BIN",
            Self::GeminiCli => "ORBIT_GEMINI_BIN",
            Self::CursorAgent => "ORBIT_CURSOR_AGENT_BIN",
            Self::Copilot => "ORBIT_COPILOT_BIN",
            Self::Goose => "ORBIT_GOOSE_BIN",
            Self::Pi => "ORBIT_PI_BIN",
            Self::Kimi => "ORBIT_KIMI_BIN",
            Self::Cline => "ORBIT_CLINE_BIN",
            Self::MistralVibe => "ORBIT_VIBE_BIN",
            Self::Augment => "ORBIT_AUGGIE_BIN",
            Self::Dsh => "ORBIT_DSH_BIN",
            Self::Acp => "ORBIT_ACP_BIN",
        }
    }

    pub const fn protocol_transport(self) -> &'static str {
        match self {
            Self::Antigravity => "acp-stdio + transcript",
            Self::Codex => "app-server json-rpc",
            Self::ClaudeCode => "stream-json control",
            Self::Pi => "pi-rpc jsonl",
            Self::OpenCode
            | Self::GeminiCli
            | Self::CursorAgent
            | Self::Copilot
            | Self::Goose
            | Self::Kimi
            | Self::Cline
            | Self::MistralVibe
            | Self::Augment
            | Self::Dsh => "acp-stdio",
            Self::Acp => "acp-generic-stdio",
        }
    }

    /// Returns `true` for the 10 first-class ACP stdio providers powered by `acp_providers`.
    pub const fn is_acp_stdio_provider(self) -> bool {
        matches!(
            self,
            Self::OpenCode
                | Self::GeminiCli
                | Self::CursorAgent
                | Self::Copilot
                | Self::Goose
                | Self::Kimi
                | Self::Cline
                | Self::MistralVibe
                | Self::Augment
                | Self::Dsh
        )
    }
}

/// Normalized permission/execution mode across all providers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionMode {
    Default,
    #[serde(rename = "auto")]
    Auto,
    Plan,
    AcceptEdits,
    FullAccess,
    Custom(String),
}

/// Normalized reasoning effort / thinking budget across Codex, Claude Code, and Antigravity.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReasoningEffort {
    Off,
    Low,
    Medium,
    High,
    #[serde(alias = "extra_high")]
    Xhigh,
    Max,
    Ultra,
}

impl ReasoningEffort {
    pub fn from_slug(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "off" | "none" | "disabled" => Some(Self::Off),
            "low" | "minimal" => Some(Self::Low),
            "medium" | "med" => Some(Self::Medium),
            "high" => Some(Self::High),
            "xhigh" | "extra_high" | "extra-high" => Some(Self::Xhigh),
            "max" => Some(Self::Max),
            "ultra" | "ultracode" => Some(Self::Ultra),
            _ => None,
        }
    }

    pub fn display_label(self) -> &'static str {
        match self {
            Self::Off => "Off",
            Self::Low => "Low",
            Self::Medium => "Medium",
            Self::High => "High",
            Self::Xhigh => "Extra High",
            Self::Max => "Max",
            Self::Ultra => "Ultra",
        }
    }
}

/// Supported reasoning/thinking option for a specific provider model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThinkingOptionSpec {
    pub effort: ReasoningEffort,
    pub label: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub is_default: bool,
}

/// Discovered or manifest model entry for a provider (Paseo-style catalog model).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderModelSpec {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub default_effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub thinking_options: Vec<ThinkingOptionSpec>,
    #[serde(default)]
    pub supports_fast_mode: bool,
}

/// Dynamic model & thinking catalog for a single provider on a specific Orbit host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderModelCatalog {
    pub provider: ProviderKind,
    pub models: Vec<ProviderModelSpec>,
    #[serde(default)]
    pub configured_default_model: Option<String>,
    #[serde(default)]
    pub configured_default_effort: Option<ReasoningEffort>,
}

fn wire_is_zero_u32(v: &u32) -> bool {
    *v == 0
}

/// Authoritative structured breakdown of asynchronous dependencies keeping a session waiting
/// (strictly separated from foreground model execution and notification debounce windows).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentWaitingSummary {
    /// Armed conditional timers or provider-internal schedule timers.
    #[serde(default, skip_serializing_if = "wire_is_zero_u32")]
    pub timers: u32,
    /// Active owned subagents (managed descendants, running provider subagents, or owned
    /// non-cyclic finish subscriptions, deduplicated by target).
    #[serde(default, skip_serializing_if = "wire_is_zero_u32")]
    pub subagents: u32,
    /// Active non-timer blocking background commands / tasks (e.g. background shell builds).
    #[serde(default, skip_serializing_if = "wire_is_zero_u32")]
    pub background_tasks: u32,
    /// Active autonomous Goal runs (`Running` or `Verifying`).
    #[serde(default, skip_serializing_if = "wire_is_zero_u32")]
    pub goals: u32,
}

impl AgentWaitingSummary {
    pub const fn is_empty(&self) -> bool {
        self.timers == 0 && self.subagents == 0 && self.background_tasks == 0 && self.goals == 0
    }

    pub const fn is_timer_only(&self) -> bool {
        self.timers > 0 && self.subagents == 0 && self.background_tasks == 0 && self.goals == 0
    }

    pub const fn has_non_timer_work(&self) -> bool {
        self.subagents > 0 || self.background_tasks > 0 || self.goals > 0
    }

    /// Component-wise maximum across two waiting summaries (prevents double counting when
    /// merging provider-reported wait state with persisted SQLite dependency counts).
    pub const fn merge_max(self, other: Self) -> Self {
        Self {
            timers: if self.timers >= other.timers {
                self.timers
            } else {
                other.timers
            },
            subagents: if self.subagents >= other.subagents {
                self.subagents
            } else {
                other.subagents
            },
            background_tasks: if self.background_tasks >= other.background_tasks {
                self.background_tasks
            } else {
                other.background_tasks
            },
            goals: if self.goals >= other.goals {
                self.goals
            } else {
                other.goals
            },
        }
    }

    /// Parse legacy `"waiting:..."` source strings (from pre-refactor SQLite rows or older remote
    /// daemons) into a structured [`AgentWaitingSummary`].
    pub fn parse_legacy_waiting_source(source: &str) -> Self {
        let rest = source
            .trim()
            .strip_prefix("waiting:")
            .unwrap_or(source.trim());
        let mut timers: u32 = 0;
        let mut subagents: u32 = 0;
        let mut background_tasks: u32 = 0;
        let mut goals: u32 = 0;
        for part in rest.split([',', '+']) {
            let trimmed = part.trim().to_ascii_lowercase();
            if trimmed.is_empty() {
                continue;
            }
            let count = trimmed
                .split_whitespace()
                .next()
                .and_then(|tok| tok.parse::<u32>().ok())
                .unwrap_or(1)
                .max(1);
            if trimmed == "timer"
                || trimmed == "timers"
                || trimmed.ends_with(" timer")
                || trimmed.ends_with(" timers")
            {
                timers = timers.saturating_add(count);
            } else if trimmed == "subagent"
                || trimmed == "subagents"
                || trimmed.ends_with(" subagent")
                || trimmed.ends_with(" subagents")
            {
                subagents = subagents.saturating_add(count);
            } else if trimmed == "goal"
                || trimmed == "goals"
                || trimmed.ends_with(" goal")
                || trimmed.ends_with(" goals")
            {
                goals = goals.saturating_add(count);
            } else {
                background_tasks = background_tasks.saturating_add(count);
            }
        }
        if timers == 0 && subagents == 0 && background_tasks == 0 && goals == 0 {
            background_tasks = 1;
        }
        Self {
            timers,
            subagents,
            background_tasks,
            goals,
        }
    }

    /// Concise English waiting summary (e.g. `"Waiting for 1 timer"`, `"Waiting for 2 subagents"`,
    /// `"Waiting for 1 background task, 1 timer"`). Returns `None` when empty.
    pub fn waiting_label(&self) -> Option<String> {
        let mut parts: Vec<String> = Vec::with_capacity(4);
        if self.subagents > 0 {
            parts.push(if self.subagents == 1 {
                "1 subagent".to_string()
            } else {
                format!("{} subagents", self.subagents)
            });
        }
        if self.background_tasks > 0 {
            parts.push(if self.background_tasks == 1 {
                "1 background task".to_string()
            } else {
                format!("{} background tasks", self.background_tasks)
            });
        }
        if self.timers > 0 {
            parts.push(if self.timers == 1 {
                "1 timer".to_string()
            } else {
                format!("{} timers", self.timers)
            });
        }
        if self.goals > 0 {
            parts.push(if self.goals == 1 {
                "1 goal".to_string()
            } else {
                format!("{} goals", self.goals)
            });
        }
        if parts.is_empty() {
            None
        } else {
            Some(format!("Waiting for {}", parts.join(", ")))
        }
    }
}

/// Live execution phase within an active foreground turn (`Running` or active `AutonomousWakeup`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ForegroundTurnPhase {
    /// Model is actively reasoning (`assistant_thinking`).
    Thinking,
    /// Executing synchronous tools or coordinating foreground turn steps.
    Working,
    /// Streaming visible assistant prose (`assistant_message` with `streaming == true`).
    Responding,
    /// Compacting session context (`compaction_live`).
    Compacting,
}

/// Single canonical, mutually-exclusive high-level activity state for a session.
///
/// Enforces strict separation across all layers and clients:
/// - Stopped / terminal: `Idle`, `Error`, `Closed`
/// - Interactive human gate: `AwaitingPermission`
/// - Active foreground execution: `Initializing`, `Thinking`, `Working`
/// - Passive asynchronous waiting (foreground settled; user/peer prompts dispatch immediately):
///   `WaitingForSubagent`, `WaitingForBackgroundTask`, `WaitingForTimer`, `WaitingForGoal`
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentActivityState {
    #[default]
    Idle,
    Initializing,
    Thinking,
    Working,
    AwaitingPermission,
    WaitingForSubagent,
    WaitingForBackgroundTask,
    WaitingForTimer,
    WaitingForGoal,
    Error,
    Closed,
}

impl AgentActivityState {
    pub const fn is_foreground_running(self) -> bool {
        matches!(self, Self::Initializing | Self::Thinking | Self::Working)
    }

    pub const fn is_waiting(self) -> bool {
        matches!(
            self,
            Self::WaitingForSubagent
                | Self::WaitingForBackgroundTask
                | Self::WaitingForTimer
                | Self::WaitingForGoal
        )
    }

    /// True when the session cannot accept a new turn without queueing/steering.
    pub const fn is_turn_busy(self) -> bool {
        self.is_foreground_running() || matches!(self, Self::AwaitingPermission)
    }

    /// True for passive waiting states that represent active compute work (spinner),
    /// excluding quiet `WaitingForTimer` waits.
    pub const fn is_active_async_work(self) -> bool {
        matches!(
            self,
            Self::WaitingForSubagent | Self::WaitingForBackgroundTask | Self::WaitingForGoal
        )
    }

    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Error | Self::Closed)
    }

    pub fn canonical_status_label(
        self,
        waiting_on: Option<AgentWaitingSummary>,
        wakeup_source: Option<&str>,
    ) -> String {
        match self {
            Self::Idle => "Idle".to_string(),
            Self::Initializing => "Starting".to_string(),
            Self::Thinking => "Thinking".to_string(),
            Self::Working => match wakeup_source.map(str::trim).filter(|s| !s.is_empty()) {
                Some(src) => format!("Waking ({src})"),
                None => "Working".to_string(),
            },
            Self::AwaitingPermission => "Needs approval".to_string(),
            Self::WaitingForSubagent
            | Self::WaitingForBackgroundTask
            | Self::WaitingForTimer
            | Self::WaitingForGoal => {
                waiting_on
                    .and_then(|w| w.waiting_label())
                    .unwrap_or_else(|| match self {
                        Self::WaitingForSubagent => "Waiting for subagent".to_string(),
                        Self::WaitingForBackgroundTask => "Waiting for background task".to_string(),
                        Self::WaitingForTimer => "Waiting for timer".to_string(),
                        Self::WaitingForGoal => "Waiting for goal".to_string(),
                        _ => "Waiting".to_string(),
                    })
            }
            Self::Error => "Error".to_string(),
            Self::Closed => "Closed".to_string(),
        }
    }
}

/// Strict algebraic lifecycle state machine for a managed agent session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum AgentStatus {
    Initializing,
    Idle,
    Running {
        turn_id: String,
    },
    /// Actively executing foreground turn triggered autonomously by a completed background task,
    /// timer, or subagent. Strictly foreground-busy — NEVER used for passive waiting.
    AutonomousWakeup {
        turn_id: String,
        source: String,
    },
    /// Foreground turn has settled (talkable immediately; user/peer prompts dispatch directly),
    /// while the provider runtime passively waits on asynchronous background dependencies.
    Waiting {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        turn_id: Option<String>,
        #[serde(default)]
        waiting_on: AgentWaitingSummary,
    },
    /// Blocked on interactive tool approval or clarifying question from the user.
    AwaitingPermission {
        turn_id: String,
        request_id: String,
    },
    Error {
        message: String,
        recoverable: bool,
    },
    Closed,
}

#[derive(Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
enum AgentStatusWire {
    Initializing,
    Idle,
    Running {
        turn_id: String,
    },
    AutonomousWakeup {
        turn_id: String,
        source: String,
    },
    Waiting {
        #[serde(default)]
        turn_id: Option<String>,
        #[serde(default)]
        waiting_on: AgentWaitingSummary,
    },
    AwaitingPermission {
        turn_id: String,
        request_id: String,
    },
    Error {
        message: String,
        recoverable: bool,
    },
    Closed,
}

impl<'de> serde::Deserialize<'de> for AgentStatus {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        let wire = AgentStatusWire::deserialize(deserializer)?;
        Ok(match wire {
            AgentStatusWire::Initializing => Self::Initializing,
            AgentStatusWire::Idle => Self::Idle,
            AgentStatusWire::Running { turn_id } => Self::Running { turn_id },
            AgentStatusWire::AutonomousWakeup { turn_id, source } => {
                if source.trim().starts_with("waiting:") {
                    Self::Waiting {
                        turn_id: (!turn_id.trim().is_empty()).then_some(turn_id),
                        waiting_on: AgentWaitingSummary::parse_legacy_waiting_source(&source),
                    }
                } else {
                    Self::AutonomousWakeup { turn_id, source }
                }
            }
            AgentStatusWire::Waiting {
                turn_id,
                waiting_on,
            } => Self::Waiting {
                turn_id: turn_id.filter(|s| !s.trim().is_empty()),
                waiting_on,
            },
            AgentStatusWire::AwaitingPermission {
                turn_id,
                request_id,
            } => Self::AwaitingPermission {
                turn_id,
                request_id,
            },
            AgentStatusWire::Error {
                message,
                recoverable,
            } => Self::Error {
                message,
                recoverable,
            },
            AgentStatusWire::Closed => Self::Closed,
        })
    }
}

impl AgentStatus {
    /// Returns `true` when the foreground turn has settled and the provider runtime is passively
    /// waiting on asynchronous background dependencies (ready for new user/peer prompts immediately).
    pub const fn is_waiting(&self) -> bool {
        matches!(self, AgentStatus::Waiting { .. })
    }

    /// Returns the structured provider-reported waiting dependencies when in `AgentStatus::Waiting`,
    /// or an empty summary otherwise.
    pub const fn waiting_summary(&self) -> AgentWaitingSummary {
        match self {
            AgentStatus::Waiting { waiting_on, .. } => *waiting_on,
            _ => AgentWaitingSummary {
                timers: 0,
                subagents: 0,
                background_tasks: 0,
                goals: 0,
            },
        }
    }

    /// Returns `true` when the provider is passively waiting exclusively on timers/schedules
    /// rather than active non-daemon shell tasks or running subagents.
    pub const fn is_timer_only_waiting(&self) -> bool {
        matches!(
            self,
            AgentStatus::Waiting { waiting_on, .. } if waiting_on.is_timer_only()
        )
    }

    /// Returns `true` when a foreground turn or active autonomous wakeup is actively executing.
    pub const fn is_foreground_busy(&self) -> bool {
        matches!(
            self,
            AgentStatus::Initializing
                | AgentStatus::Running { .. }
                | AgentStatus::AutonomousWakeup { .. }
        )
    }

    /// Optional active wakeup source label (only populated during active `AutonomousWakeup`).
    pub fn active_wakeup_source(&self) -> Option<&str> {
        match self {
            AgentStatus::AutonomousWakeup { source, .. } => Some(source.as_str()),
            _ => None,
        }
    }
}

/// Single authoritative SSOT resolver mapping protocol status, live foreground phase, and
/// structured async waiting dependencies into a mutually-exclusive [`AgentActivityState`].
pub fn resolve_agent_activity_state(
    status: &AgentStatus,
    foreground_phase: Option<ForegroundTurnPhase>,
    waiting_on: Option<AgentWaitingSummary>,
    archived: bool,
) -> AgentActivityState {
    match status {
        AgentStatus::Closed => return AgentActivityState::Closed,
        AgentStatus::Error { .. } => return AgentActivityState::Error,
        AgentStatus::AwaitingPermission { .. } => return AgentActivityState::AwaitingPermission,
        AgentStatus::Initializing => return AgentActivityState::Initializing,
        AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
            return match foreground_phase {
                Some(ForegroundTurnPhase::Thinking) => AgentActivityState::Thinking,
                _ => AgentActivityState::Working,
            };
        }
        AgentStatus::Idle | AgentStatus::Waiting { .. } => {}
    }
    if archived {
        return AgentActivityState::Idle;
    }
    let combined = waiting_on
        .unwrap_or_default()
        .merge_max(status.waiting_summary());
    if combined.subagents > 0 {
        AgentActivityState::WaitingForSubagent
    } else if combined.background_tasks > 0 {
        AgentActivityState::WaitingForBackgroundTask
    } else if combined.timers > 0 {
        AgentActivityState::WaitingForTimer
    } else if combined.goals > 0 {
        AgentActivityState::WaitingForGoal
    } else if matches!(status, AgentStatus::Waiting { .. }) {
        AgentActivityState::WaitingForBackgroundTask
    } else {
        AgentActivityState::Idle
    }
}

/// Host identity and metadata for Multi-Host fleet management.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostInfo {
    pub host_id: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub public_key_b64: String,
    pub protocol_version: u32,
    pub daemon_version: String,
    pub available_providers: Vec<ProviderKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_url: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub direct_endpoints: Vec<String>,
    /// Whether this daemon enforces `FlushQueuedPromptNow.steer_only_if_no_pending_gates`
    /// atomically without cancelling pending human permission or question gates.
    /// Older v4 daemons omit this field (decoding as `false`).
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_safe_queue_flush: bool,
    /// True when the daemon enforces authoritative server-side CAS (`expected_revision`)
    /// on `WireMessage::UpdateWorkspaceBoard` and returns `WorkspaceBoardSnapshot { conflict, .. }`.
    /// Older daemons omit this field, which deserializes as `false`.
    #[serde(default)]
    pub board_cas_supported: bool,
    /// True when the daemon supports fire-and-forget live composer draft & pre-creation config
    /// synchronization (`WireMessage::SyncComposerDraft` / `ComposerDraftUpdated` /
    /// `ComposerDraftsSnapshot`) and broadcasts `OrchestrationConfigSnapshot` on default mode change.
    /// Older daemons omit this field, which deserializes as `false`.
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub composer_draft_sync_supported: bool,
    /// True when the daemon supports warm read-only `/btw` side sessions (`WarmSideSession`,
    /// `CancelSideQuestion`, `GetSideQuestionThread`, `ResetSideQuestionThread`,
    /// `PromoteSideQuestionToSession`, and structured `SideQuestionEvent` streaming).
    /// Older daemons omit this field, which deserializes as `false`.
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_rich_side_sessions: bool,
    /// True when the daemon honors `orbit.mode_exact = "1"` on `WireMessage::CreateAgent` so an
    /// explicit `SessionMode::Default` ("Ask") override is never widened to a profile's broader
    /// default mode. Older daemons omit this field (decoding as `false`).
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_exact_create_mode: bool,
    /// True when the daemon supports on-demand server-side media optimization (`ReadMediaPreview`),
    /// active media stream cancellation (`CancelMediaStream`), and dedicated `orbit-media-lane`
    /// streaming tunnels. Older daemons omit this field (decoding as `false`).
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_media_preview: bool,
    /// True when the daemon supports live provider discovery broadcasts (`HostCapabilitiesUpdated` /
    /// `RefreshHostCapabilities`) and one-click user-directory CLI harness installation
    /// (`InstallCliHarness` / `CancelCliHarnessInstall` / `UninstallCliHarness`).
    /// Older daemons omit this field (decoding as `false`).
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_cli_install: bool,
    /// True when the daemon supports Command Kernel v2 capabilities (`command_invocation` server
    /// command/skill/review expansion, `CompactAgentContext` focus & follow-up, `@every` sub-minute
    /// / arbitrary interval heartbeats with jitter, and persisted `orbit.pre_plan_mode` turn-start
    /// mode switching). Older daemons omit this field (decoding as `false`).
    #[serde(default, skip_serializing_if = "wire_is_false")]
    pub supports_command_kernel_v2: bool,
}

/// Hard UTF-8 byte cap for a single live-synced composer draft (64 KiB) to bound RAM and relay traffic.
pub const MAX_SYNCED_COMPOSER_DRAFT_BYTES: usize = 65_536;

/// Canonical daemon scope key for unsent new-session composer drafts (text + pre-creation config).
pub const COMPOSER_DRAFT_NEW_SESSION_SCOPE: &str = "__draft__";

/// Persisted `AgentSummary.labels` key storing JSON-encoded pre-`Plan` [`SessionMode`] so automatic
/// `/plan` / `/grill-me` mode shifts survive daemon restarts, turn cancellations, and rewinds.
pub const LABEL_PRE_PLAN_MODE: &str = "orbit.pre_plan_mode";

/// Persisted `AgentSummary.labels` marker (`"1"`) indicating the current `SessionMode::Plan` state
/// was entered automatically via a turn-scoped `/plan` or `/grill-me` badge (rather than manually
/// selected in the persistent permission mode picker), so turn cancellation or rewind restores
/// [`LABEL_PRE_PLAN_MODE`].
pub const LABEL_PLAN_FROM_SLASH: &str = "orbit.plan_from_slash";

/// Persisted `AgentSummary.labels` key storing JSON-encoded `Vec<ProviderSlashCommand>` broadcast
/// dynamically by the running provider session (ACP `available_commands_update`, Claude `init.slash_commands`).
pub const LABEL_PROVIDER_SLASH_COMMANDS: &str = "orbit.provider_slash_commands";

/// Runtime slash command advertised dynamically by an active provider session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct ProviderSlashCommand {
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
}

/// Truncate a UTF-8 string cleanly at a valid char boundary so its byte length is `<= max_bytes`.
pub fn truncate_utf8_bytes(input: &str, max_bytes: usize) -> String {
    if input.len() <= max_bytes {
        return input.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    input[..end].to_string()
}

/// Optional composer session configuration carried alongside a live draft (primarily used for
/// pre-creation new-session drafts where no daemon `AgentSummary` exists yet).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ComposerDraftConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<ProviderKind>,
    /// Explicitly serialize `null` when cleared so peer clients can distinguish resetting back to
    /// default/non-ACP from omitted legacy fields while remaining 100% compatible with older readers.
    #[serde(default)]
    pub acp_agent_id: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<SessionMode>,
}

/// Authoritative in-memory live composer draft state broadcast by `orbit-daemon` across all
/// connected clients for a given scope (`agent_id` or `COMPOSER_DRAFT_NEW_SESSION_SCOPE`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ComposerDraftState {
    pub scope_key: String,
    #[serde(default)]
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<ComposerDraftConfig>,
    /// Daemon-assigned strictly monotonic revision (immune to client clock skew).
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub updated_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin_client_id: Option<String>,
}

/// Selectable LLM model option reported by an installed Provider CLI.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelOption {
    pub id: String,
    pub label: String,
    pub description: Option<String>,
    pub is_default: bool,
}

/// Synchronized follow-up prompt queued on the host daemon for multi-device visibility & offline drain.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedPromptView {
    pub queue_id: String,
    pub display_text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub badges: Vec<PromptBadge>,
    pub created_at: DateTime<Utc>,
}

/// Summary projection of an agent session for fast directory listing.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSummary {
    pub agent_id: String,
    pub workspace_id: String,
    pub cwd: String,
    pub title: String,
    pub provider: ProviderKind,
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub fast_mode: bool,
    pub mode: SessionMode,
    pub status: AgentStatus,
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_host_id: Option<String>,
    pub latest_seq: u64,
    /// Monotonic counter incremented on every server-side timeline rewind so offline/unsubscribed
    /// clients detect history resets even after new post-rewind events surpass prior `latest_seq`.
    #[serde(default)]
    pub timeline_epoch: u64,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub background: bool,
    #[serde(default)]
    pub auto_archive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile_id: Option<String>,
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    pub labels: HashMap<String, String>,
    #[serde(default)]
    pub attention: AttentionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_activity_at: Option<DateTime<Utc>>,
    /// Authoritative timestamp of the most recent human prompt sent or successfully enqueued.
    /// Never bumped by assistant streaming, worker notifications, status/permission changes,
    /// auto-naming, workspace moves, or board edits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_human_prompt_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub queued_prompts: Vec<QueuedPromptView>,
    /// Daemon-authoritative highest timeline `seq` read on ANY connected device (strictly monotonic).
    #[serde(default)]
    pub read_seq: u64,
    /// Daemon-synced pinned flag for cross-device sidebar parity.
    #[serde(default)]
    pub is_pinned: bool,
    /// Monotonic ordering weight for pinned conversations.
    #[serde(default)]
    pub pinned_order: i64,
    /// Short collaborative handle unique within the agent's Mission Workspace (e.g. `lead`, `reviewer`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    /// Optional auto-clustering recommendation or reversible auto-group banner metadata.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cluster_suggestion: Option<WorkspaceClusterSuggestion>,
    /// Concise 1-line AI-generated (or user-edited) summary of what this conversation is currently doing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_summary: Option<String>,
    /// Optional source agent ID when this conversation was branched/forked from another thread.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub forked_from_agent_id: Option<String>,
    /// Optional source timeline sequence number at which this conversation forked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub forked_at_seq: Option<u64>,
    /// Optional ACP registry agent ID when `provider == ProviderKind::Acp` (e.g. `"opencode"`, `"gemini-cli"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    /// Daemon-authoritative live flag indicating this session still has in-flight asynchronous
    /// dependencies (active managed/provider subagents, pending finish subscriptions, blocking
    /// non-daemon background tasks, armed conditional timers, active running/verifying GoalRun,
    /// or an active handoff grace window) and should not yet be treated as finally settled.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_pending_async_work: bool,
    /// Daemon-authoritative structured breakdown of why the session is currently waiting
    /// (timers, subagents, blocking background tasks, active goals), strictly excluding
    /// notification debounce grace windows. `None` when no real async dependency is active.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_on: Option<AgentWaitingSummary>,
    /// Daemon-authoritative Unix timestamp (ms) when the current foreground execution began
    /// (populated only while foreground is actively busy; `None` when idle/waiting/closed/error).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground_started_at_ms: Option<i64>,
    /// Daemon-authoritative live phase within the currently executing foreground turn
    /// (`Thinking`, `Working`, `Responding`, `Compacting`). `None` when foreground is not busy.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground_phase: Option<ForegroundTurnPhase>,
}

impl AgentSummary {
    /// Extract the isolated [`MeshScope`] assigned to this agent via reserved labels.
    pub fn mesh_scope(&self) -> Option<MeshScope> {
        MeshScope::from_labels(&self.labels)
    }

    /// Resolve the canonical mutually-exclusive [`AgentActivityState`] for this summary.
    pub fn activity_state(&self) -> AgentActivityState {
        resolve_agent_activity_state(
            &self.status,
            self.foreground_phase,
            self.waiting_on,
            self.archived_at.is_some(),
        )
    }
}

/// Destination workspace strategy when forking/branching an existing conversation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ForkTarget {
    #[default]
    SameDirectory,
    NewWorktree {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        branch: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base_ref: Option<String>,
    },
}

/// Quota window snapshot (e.g. 5-hour rolling window, weekly quota, or credits).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QuotaWindow {
    pub label: String,
    pub used_percent: f32,
    pub resets_at: Option<DateTime<Utc>>,
    /// True when the upstream payload omitted quota usage/remaining fraction.
    /// Must NEVER be interpreted as 100% remaining (`used_percent == 0.0`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub unknown: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuotaProbeStatus {
    #[default]
    Ready,
    Unauthenticated,
    UnsupportedAuth,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderQuotaSnapshot {
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<QuotaProbeStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_slot_id: Option<String>,
    pub account_label: Option<String>,
    pub windows: Vec<QuotaWindow>,
    pub credits_remaining: Option<f64>,
    pub error: Option<String>,
    pub updated_at: DateTime<Utc>,
}

impl ProviderQuotaSnapshot {
    /// Resolve normalized probe status, falling back cleanly when receiving payloads from
    /// older daemons or fixtures that omit `status`.
    pub fn effective_status(&self) -> QuotaProbeStatus {
        if let Some(status) = self.status {
            return status;
        }
        if self.error.is_none() && (!self.windows.is_empty() || self.credits_remaining.is_some()) {
            return QuotaProbeStatus::Ready;
        }
        if let Some(ref err) = self.error {
            let lower = err.trim().to_ascii_lowercase();
            if lower.contains("api key")
                || lower.contains("no subscription")
                || lower.contains("adc")
            {
                return QuotaProbeStatus::UnsupportedAuth;
            }
            if lower.contains("not found")
                || lower.contains("not signed in")
                || lower.contains("not logged in")
                || lower.contains("unauthenticated")
                || lower.contains("missing")
                || lower.contains("no stored token")
            {
                return QuotaProbeStatus::Unauthenticated;
            }
            return QuotaProbeStatus::Error;
        }
        QuotaProbeStatus::Ready
    }
}

/// Single persisted sub-operation inside a runtime control batch (`R38-03` / `R38-05`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ControlOperationItemView {
    pub item_index: u32,
    pub method: String,
    pub field: String,
    pub target_value: String,
    pub rpc_id: String,
    #[serde(default)]
    pub rpc_id_num: i64,
    /// `"reserved"` | `"dispatched"` | `"applied"` | `"rejected"` | `"write_failed"` | `"cancelled"`.
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub resolved_at_shim_seq: u64,
}

/// Aggregated read-only status for a runtime control operation `op_id` (`ctrl_...`), returned
/// over authenticated client RPC (`WireMessage::ControlOperationStatus`) and HarmonyOS N-API
/// (`R38-05`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ControlOperationStatusView {
    pub found: bool,
    pub op_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    /// `"reserved"` | `"dispatched"` | `"applied"` | `"partially_applied"` | `"rejected"` |
    /// `"write_failed"` | `"cancelled"` | `"not_found"`.
    pub aggregate_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub items: Vec<ControlOperationItemView>,
}

/// Coarse local authentication/session readiness status for a coding agent CLI.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderAuthStatus {
    Authenticated,
    Unauthenticated,
    #[default]
    Unknown,
}

/// Snapshot of a coding agent CLI's installation and login readiness on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderReadinessInfo {
    pub kind: ProviderKind,
    pub display_name: String,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable_path: Option<String>,
    #[serde(default)]
    pub auth_status: ProviderAuthStatus,
    #[serde(default)]
    pub install_hint: String,
    #[serde(default)]
    pub login_hint: String,
}

/// Server-resolved one-click installation channel into the user's managed Orbit tools directory.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CliInstallMethod {
    NativeBinary,
    AcpRegistryArchive,
    NpmUserPrefix,
    UvTool,
    #[default]
    Unsupported,
}

/// Streaming lifecycle stage for an active or finished one-click CLI installation job.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CliInstallStage {
    #[default]
    Pending,
    Resolving,
    BootstrappingRuntime,
    Downloading,
    Verifying,
    Extracting,
    Installing,
    Probing,
    Completed,
    Failed,
    Cancelled,
}

impl CliInstallStage {
    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }
}

/// Streaming progress & final outcome for a one-click CLI harness installation job.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliHarnessInstallJob {
    pub job_id: String,
    pub harness_id: String,
    pub display_name: String,
    pub stage: CliInstallStage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress_pct: Option<u8>,
    #[serde(default)]
    pub bytes_downloaded: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_total: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage_detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installed_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_bin_link: Option<String>,
    #[serde(default)]
    pub can_guided_login: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Package manager or self-update strategy resolved server-side for a coding agent CLI harness.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CliUpdateMethod {
    SelfUpdate,
    Npm,
    Homebrew,
    UvTool,
    Unsupported,
}

/// Outcome of attempting to update a single CLI harness on a host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CliUpdateOutcomeStatus {
    Upgraded,
    AlreadyUpToDate,
    Failed,
    Unsupported,
    SkippedNotInstalled,
}

/// Host-probed version and server-resolved update/install metadata for a native or ACP CLI harness.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliHarnessStatus {
    /// Stable identifier: native provider slug (e.g. `"claude_code"`) or `"acp:<agent_id>"`.
    pub harness_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<ProviderKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    pub display_name: String,
    pub binary_name: String,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installed_version: Option<String>,
    pub update_method: CliUpdateMethod,
    pub can_update: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_command_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_hint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_status: Option<ProviderAuthStatus>,
    #[serde(default)]
    pub can_guided_login: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login_hint: Option<String>,
    #[serde(default)]
    pub can_install: bool,
    #[serde(default)]
    pub install_method: CliInstallMethod,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requires_runtime_bootstrap: Option<String>,
    #[serde(default)]
    pub managed_by_orbit: bool,
    #[serde(default)]
    pub can_uninstall: bool,
}

/// Per-harness outcome entry returned by `WireMessage::CliHarnessesUpdated`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliHarnessUpdateItemResult {
    pub harness_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<ProviderKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    pub display_name: String,
    pub status: CliUpdateOutcomeStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub duration_ms: u64,
}

/// Aggregated report returned after one-click single or batch CLI harness updates.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliHarnessUpdateReport {
    pub results: Vec<CliHarnessUpdateItemResult>,
    pub upgraded_count: usize,
    pub up_to_date_count: usize,
    pub failed_count: usize,
    pub skipped_count: usize,
    pub models_refreshed: bool,
}
