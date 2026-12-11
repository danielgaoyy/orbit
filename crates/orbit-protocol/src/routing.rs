//! Wire & configuration contracts for 10-role zero-config Task Auto-Routing
//! and the hardened Verification / QA Subagent gate.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::{ProviderKind, ReasoningEffort, SessionMode};

/// High-level routing tier separating strategic planning/review from fast execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskRoutingTier {
    Orchestrator,
    Executor,
}

/// Canonical 10-role task taxonomy plus extensible user-defined custom role slugs.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TaskRole {
    Architecture,
    Coding,
    Debug,
    QaVerify,
    UiDesign,
    Research,
    Writing,
    Proofread,
    Frontier,
    Quick,
    Custom(String),
}

impl TaskRole {
    /// All 10 built-in canonical task roles in display order.
    pub fn canonical_all() -> &'static [TaskRole] {
        const ALL: [TaskRole; 10] = [
            TaskRole::Architecture,
            TaskRole::Coding,
            TaskRole::Debug,
            TaskRole::QaVerify,
            TaskRole::UiDesign,
            TaskRole::Research,
            TaskRole::Writing,
            TaskRole::Proofread,
            TaskRole::Frontier,
            TaskRole::Quick,
        ];
        &ALL
    }

    pub fn canonical_slug(&self) -> Option<&'static str> {
        match self {
            Self::Architecture => Some("architecture"),
            Self::Coding => Some("coding"),
            Self::Debug => Some("debug"),
            Self::QaVerify => Some("qa_verify"),
            Self::UiDesign => Some("ui_design"),
            Self::Research => Some("research"),
            Self::Writing => Some("writing"),
            Self::Proofread => Some("proofread"),
            Self::Frontier => Some("frontier"),
            Self::Quick => Some("quick"),
            Self::Custom(_) => None,
        }
    }

    pub fn slug(&self) -> String {
        match self.canonical_slug() {
            Some(s) => s.to_string(),
            None => match self {
                Self::Custom(s) => s.trim().to_ascii_lowercase(),
                _ => "coding".to_string(),
            },
        }
    }

    /// Parse known role slugs/aliases; returns `None` for unregistered custom roles.
    pub fn from_slug(raw: &str) -> Option<Self> {
        let norm = raw.trim().to_ascii_lowercase().replace('-', "_");
        match norm.as_str() {
            "architecture" | "arch" | "plan" | "planning" => Some(Self::Architecture),
            "coding" | "code" | "impl" | "implementation" => Some(Self::Coding),
            "debug" | "debugging" | "bugfix" | "root_cause" => Some(Self::Debug),
            "qa_verify" | "qa" | "verify" | "verification" | "review" => Some(Self::QaVerify),
            "ui_design" | "ui" | "ux" | "frontend_ui" | "design" | "aesthetics" => {
                Some(Self::UiDesign)
            }
            "research" | "investigate" | "search" | "survey" => Some(Self::Research),
            "writing" | "docs" | "documentation" | "technical_writing" => Some(Self::Writing),
            "proofread" | "proofreading" | "copyedit" | "polish" => Some(Self::Proofread),
            "frontier" | "brainstorm" | "divergent" | "explore" => Some(Self::Frontier),
            "quick" | "fast" | "light" | "trivial" => Some(Self::Quick),
            _ => None,
        }
    }

    /// Parse any non-empty slug, mapping unknown strings to [`TaskRole::Custom`].
    pub fn from_slug_or_custom(raw: &str) -> Self {
        Self::from_slug(raw).unwrap_or_else(|| {
            let trimmed = raw.trim().to_string();
            if trimmed.is_empty() {
                Self::Coding
            } else {
                Self::Custom(trimmed)
            }
        })
    }

    pub fn display_label(&self) -> String {
        match self {
            Self::Architecture => "Architecture".to_string(),
            Self::Coding => "Coding".to_string(),
            Self::Debug => "Debugging".to_string(),
            Self::QaVerify => "Verification / QA".to_string(),
            Self::UiDesign => "Frontend UI & Aesthetics".to_string(),
            Self::Research => "Research & Retrieval".to_string(),
            Self::Writing => "Technical Writing".to_string(),
            Self::Proofread => "Proofreading".to_string(),
            Self::Frontier => "Frontier & Brainstorm".to_string(),
            Self::Quick => "Quick Task".to_string(),
            Self::Custom(name) => name.clone(),
        }
    }

    pub fn default_effort(&self) -> ReasoningEffort {
        match self {
            Self::Architecture | Self::Debug | Self::Frontier | Self::Research => {
                ReasoningEffort::High
            }
            Self::Coding
            | Self::QaVerify
            | Self::UiDesign
            | Self::Writing
            | Self::Proofread
            | Self::Custom(_) => ReasoningEffort::Medium,
            Self::Quick => ReasoningEffort::Low,
        }
    }

    pub fn default_mode(&self) -> SessionMode {
        match self {
            Self::Architecture | Self::Research | Self::Proofread => SessionMode::Plan,
            Self::Coding
            | Self::Debug
            | Self::QaVerify
            | Self::UiDesign
            | Self::Writing
            | Self::Frontier
            | Self::Quick
            | Self::Custom(_) => SessionMode::AcceptEdits,
        }
    }

    pub fn prefer_distinct_family_default(&self) -> bool {
        matches!(self, Self::QaVerify | Self::Proofread)
    }

    pub fn default_fan_out(&self) -> u8 {
        match self {
            Self::Frontier => 2,
            _ => 1,
        }
    }

    /// Maps each canonical or custom role onto the top-level Orchestrator vs Executor tier.
    pub fn tier(&self) -> TaskRoutingTier {
        match self {
            Self::Architecture
            | Self::Research
            | Self::QaVerify
            | Self::Proofread
            | Self::Frontier => TaskRoutingTier::Orchestrator,
            Self::Coding
            | Self::Debug
            | Self::UiDesign
            | Self::Writing
            | Self::Quick
            | Self::Custom(_) => TaskRoutingTier::Executor,
        }
    }
}

impl Serialize for TaskRole {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.slug())
    }
}

impl<'de> Deserialize<'de> for TaskRole {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::from_slug_or_custom(&raw))
    }
}

/// Whether a project/role pin blocks when unavailable or degrades cleanly.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PinStrictness {
    #[default]
    SoftPin,
    StrictPin,
}

/// High-level routing posture preset.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskRoutingPreset {
    #[default]
    AutoZeroConfig,
    QualityFirst,
    CostSaver,
    Custom,
}

/// Current schema/defaults revision for [`TaskRoutingPolicy`].
///
/// Bumped from `1` to `2` when built-in 10-role provider ordering, efforts, and
/// provider-scoped model tiering were recalibrated so existing non-custom saved
/// policies migrate cleanly without clobbering user `Custom` overrides.
pub const CURRENT_TASK_ROUTING_POLICY_VERSION: u32 = 2;

fn routing_default_true() -> bool {
    true
}

fn routing_default_version() -> u32 {
    CURRENT_TASK_ROUTING_POLICY_VERSION
}

fn routing_default_one_u8() -> u8 {
    1
}

fn routing_default_self_recall_floor() -> f32 {
    0.60
}

fn routing_default_max_tool_calls() -> u32 {
    20
}

fn routing_default_wall_clock_secs() -> u64 {
    90
}

fn routing_default_max_verdict_tokens() -> u32 {
    2000
}

fn routing_default_small_diff_budget() -> u32 {
    12_000
}

fn routing_default_large_diff_budget() -> u32 {
    40_000
}

/// Rule configuring how a specific [`TaskRole`] selects providers, models, and isolation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskRoleRule {
    pub role: TaskRole,
    #[serde(default = "routing_default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub preferred_providers: Vec<ProviderKind>,
    #[serde(default)]
    pub preferred_models: Vec<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub mode: Option<SessionMode>,
    #[serde(default)]
    pub prefer_distinct_family: bool,
    #[serde(default = "routing_default_one_u8")]
    pub fan_out: u8,
    #[serde(default = "routing_default_true")]
    pub fallback_to_parent: bool,
}

impl TaskRoleRule {
    pub fn default_for(role: TaskRole) -> Self {
        let preferred_providers = match &role {
            TaskRole::Architecture => vec![
                ProviderKind::ClaudeCode,
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::Codex,
            ],
            TaskRole::Coding => vec![
                ProviderKind::Codex,
                ProviderKind::ClaudeCode,
                ProviderKind::Antigravity,
                ProviderKind::Pi,
                ProviderKind::OpenCode,
            ],
            TaskRole::Debug => vec![
                ProviderKind::Codex,
                ProviderKind::Antigravity,
                ProviderKind::ClaudeCode,
                ProviderKind::GeminiCli,
                ProviderKind::CursorAgent,
            ],
            TaskRole::QaVerify => vec![
                ProviderKind::Codex,
                ProviderKind::Antigravity,
                ProviderKind::ClaudeCode,
                ProviderKind::GeminiCli,
            ],
            TaskRole::UiDesign => vec![
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ],
            TaskRole::Research => vec![
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ],
            TaskRole::Writing => vec![
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ],
            TaskRole::Proofread => vec![
                ProviderKind::Codex,
                ProviderKind::Antigravity,
                ProviderKind::ClaudeCode,
                ProviderKind::GeminiCli,
            ],
            TaskRole::Frontier => vec![
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ],
            TaskRole::Quick => vec![
                ProviderKind::ClaudeCode,
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::Codex,
                ProviderKind::Pi,
            ],
            TaskRole::Custom(_) => vec![
                ProviderKind::Antigravity,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ],
        };
        Self {
            effort: Some(role.default_effort()),
            mode: Some(role.default_mode()),
            prefer_distinct_family: role.prefer_distinct_family_default(),
            fan_out: role.default_fan_out(),
            role,
            enabled: true,
            preferred_providers,
            preferred_models: Vec::new(),
            fallback_to_parent: true,
        }
    }
}

/// Optional workspace-level pin overriding default routing for a project (or a role inside it).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectRoutePin {
    pub workspace_cwd: String,
    #[serde(default)]
    pub role: Option<TaskRole>,
    pub provider: ProviderKind,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub account_slot_id: Option<String>,
    #[serde(default)]
    pub strictness: PinStrictness,
}

/// Execution budget for Verification / QA subagents.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaBudget {
    #[serde(default = "routing_default_max_tool_calls")]
    pub max_tool_calls: u32,
    #[serde(default = "routing_default_wall_clock_secs")]
    pub wall_clock_secs: u64,
    #[serde(default = "routing_default_max_verdict_tokens")]
    pub max_verdict_tokens: u32,
    #[serde(default = "routing_default_small_diff_budget")]
    pub small_diff_budget_tokens: u32,
    #[serde(default = "routing_default_large_diff_budget")]
    pub large_diff_budget_tokens: u32,
    #[serde(default = "routing_default_true")]
    pub chunk_large_diffs: bool,
}

impl Default for QaBudget {
    fn default() -> Self {
        Self {
            max_tool_calls: routing_default_max_tool_calls(),
            wall_clock_secs: routing_default_wall_clock_secs(),
            max_verdict_tokens: routing_default_max_verdict_tokens(),
            small_diff_budget_tokens: routing_default_small_diff_budget(),
            large_diff_budget_tokens: routing_default_large_diff_budget(),
            chunk_large_diffs: true,
        }
    }
}

impl QaBudget {
    /// Choose diff input budget based on diff size.
    pub fn adaptive_diff_budget(&self, changed_lines: usize) -> u32 {
        if changed_lines <= 250 {
            self.small_diff_budget_tokens
        } else {
            self.large_diff_budget_tokens
        }
    }
}

/// Explicit `(provider, model, effort)` pin applied to a routing tier (Orchestrator or Executor).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelRouteOverride {
    pub provider: ProviderKind,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
}

/// Host-wide persistent policy for Task Auto-Routing & QA Verification.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskRoutingPolicy {
    #[serde(default = "routing_default_version")]
    pub version: u32,
    #[serde(default = "routing_default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub preset: TaskRoutingPreset,
    #[serde(default)]
    pub orchestrator_model: Option<ModelRouteOverride>,
    #[serde(default)]
    pub executor_model: Option<ModelRouteOverride>,
    #[serde(default)]
    pub role_rules: Vec<TaskRoleRule>,
    #[serde(default)]
    pub project_pins: Vec<ProjectRoutePin>,
    #[serde(default = "routing_default_self_recall_floor")]
    pub qa_self_recall_floor: f32,
    #[serde(default)]
    pub qa_budget: QaBudget,
}

impl Default for TaskRoutingPolicy {
    fn default() -> Self {
        Self::default_for_10_roles()
    }
}

impl TaskRoutingPolicy {
    pub fn default_for_10_roles() -> Self {
        Self {
            version: CURRENT_TASK_ROUTING_POLICY_VERSION,
            enabled: true,
            preset: TaskRoutingPreset::AutoZeroConfig,
            orchestrator_model: None,
            executor_model: None,
            role_rules: TaskRole::canonical_all()
                .iter()
                .cloned()
                .map(TaskRoleRule::default_for)
                .collect(),
            project_pins: Vec::new(),
            qa_self_recall_floor: routing_default_self_recall_floor(),
            qa_budget: QaBudget::default(),
        }
    }
}

/// Server-authoritative independence classification for QA verification.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QaVerificationMode {
    DistinctFamily,
    SameFamily,
    #[default]
    SelfCheck,
    DeterministicOnly,
}

/// Single resolved dispatch target (used directly or as part of `frontier` fan-out).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskRouteTarget {
    pub provider: ProviderKind,
    #[serde(default)]
    pub model: Option<String>,
    pub effort: ReasoningEffort,
    pub mode: SessionMode,
    #[serde(default)]
    pub account_slot_id: Option<String>,
    pub model_family: String,
}

/// Explanation code explaining why a route decision landed on a target.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskRouteReason {
    #[default]
    MatchedMultiSubRule,
    SingleSubModelTiering,
    DistinctFamilySelected,
    FallbackSameFamily,
    FallbackParentSelf,
    FallbackUnknownRole,
    ProjectPinApplied,
    StrictPinBlocked,
    SoftPinDegraded,
    ExplicitOverride,
}

/// Resolution output from `TaskRouterManager`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskRouteDecision {
    pub role: TaskRole,
    #[serde(default)]
    pub resolved_provider: Option<ProviderKind>,
    #[serde(default)]
    pub resolved_model: Option<String>,
    #[serde(default)]
    pub resolved_effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub resolved_mode: Option<SessionMode>,
    #[serde(default)]
    pub resolved_account_slot_id: Option<String>,
    #[serde(default)]
    pub fan_out_targets: Vec<TaskRouteTarget>,
    #[serde(default)]
    pub verification_mode: Option<QaVerificationMode>,
    #[serde(default)]
    pub blocked_reason: Option<String>,
    pub reason: TaskRouteReason,
    pub reason_detail: String,
    #[serde(default)]
    pub classifier_confidence: Option<f32>,
}

/// Host-level summary row displayed in Settings -> Agents ("Effective 10-role routing").
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EffectiveTaskRouteView {
    pub role: TaskRole,
    pub role_label: String,
    #[serde(default)]
    pub resolved_provider: Option<ProviderKind>,
    #[serde(default)]
    pub resolved_model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub mode: Option<SessionMode>,
    #[serde(default)]
    pub account_slot_id: Option<String>,
    #[serde(default = "routing_default_one_u8")]
    pub fan_out_count: u8,
    #[serde(default)]
    pub prefer_distinct_family: bool,
    pub reason: TaskRouteReason,
    pub reason_detail: String,
}

/// Verdict status of a QA run.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QaVerdictStatus {
    Pass,
    Fail,
    #[default]
    Inconclusive,
    Stale,
}

/// Real-time QA execution phase shown inside the Stage card / subagent track.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QaStagePhase {
    #[default]
    ReadingDiff,
    DerivingChecks,
    RunningChecks,
    RenderingVerdict,
    Completed,
}

/// Single check criterion checked by a QA run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaCheckCriterion {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub command_hint: Option<String>,
    #[serde(default = "routing_default_true")]
    pub required: bool,
}

/// Daemon-sandboxed command execution receipt bound to a workspace revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaArtifactEvidence {
    pub artifact_id: String,
    pub command: String,
    pub exit_code: i32,
    pub stdout_excerpt: String,
    pub stderr_excerpt: String,
    pub recorded_at: DateTime<Utc>,
    pub revision: String,
}

/// Structured result of verifying one criterion backed by a daemon-registered artifact ID.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaCheckResult {
    pub criterion_id: String,
    pub status: QaVerdictStatus,
    pub artifact_id: String,
    pub summary: String,
}

/// Concrete defect finding surfaced on `Fail` verdicts for one-click jump/fix actions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaFinding {
    pub severity: String,
    pub criterion_id: String,
    #[serde(default)]
    pub file_path: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    pub message: String,
    #[serde(default)]
    pub suggested_fix: Option<String>,
}

/// Full revision-bound QA verdict record stored in daemon & projected to clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QaVerdictRecord {
    pub verification_id: String,
    pub agent_id: String,
    pub workspace_cwd: String,
    pub revision: String,
    pub status: QaVerdictStatus,
    pub phase: QaStagePhase,
    /// Server-injected authoritative independence mode; worker claims cannot overwrite this.
    pub authoritative_mode: QaVerificationMode,
    #[serde(default)]
    pub implementer_provider: Option<ProviderKind>,
    #[serde(default)]
    pub verifier_provider: Option<ProviderKind>,
    #[serde(default)]
    pub verifier_model: Option<String>,
    #[serde(default)]
    pub verifier_account_slot_id: Option<String>,
    #[serde(default)]
    pub criteria: Vec<QaCheckCriterion>,
    #[serde(default)]
    pub checks: Vec<QaCheckResult>,
    #[serde(default)]
    pub artifacts: Vec<QaArtifactEvidence>,
    #[serde(default)]
    pub findings: Vec<QaFinding>,
    #[serde(default)]
    pub budget: QaBudget,
    #[serde(default)]
    pub tool_calls_used: u32,
    #[serde(default)]
    pub elapsed_ms: u64,
    #[serde(default)]
    pub inconclusive_reason: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_task_roles_cover_all_ten_dimensions_and_preserve_custom_slugs() {
        let all = TaskRole::canonical_all();
        assert_eq!(all.len(), 10);
        let slugs: Vec<String> = all.iter().map(TaskRole::slug).collect();
        for expected in [
            "architecture",
            "coding",
            "debug",
            "qa_verify",
            "ui_design",
            "research",
            "writing",
            "proofread",
            "frontier",
            "quick",
        ] {
            assert!(
                slugs.contains(&expected.to_string()),
                "missing role {expected}"
            );
        }

        let custom: TaskRole = serde_json::from_str("\"perf_profiler\"").expect("custom role");
        assert_eq!(custom, TaskRole::Custom("perf_profiler".to_string()));
        assert_eq!(
            serde_json::to_string(&custom).expect("serialize"),
            "\"perf_profiler\""
        );

        let policy = TaskRoutingPolicy::default_for_10_roles();
        assert_eq!(policy.version, CURRENT_TASK_ROUTING_POLICY_VERSION);
        assert_eq!(policy.role_rules.len(), 10);
        assert_eq!(policy.qa_budget.max_tool_calls, 20);
        assert_eq!(policy.qa_budget.wall_clock_secs, 90);
        assert_eq!(policy.qa_budget.max_verdict_tokens, 2000);
        assert_eq!(policy.qa_budget.adaptive_diff_budget(80), 12_000);
        assert_eq!(policy.qa_budget.adaptive_diff_budget(900), 40_000);

        let rule_for = |role: TaskRole| -> &TaskRoleRule {
            policy
                .role_rules
                .iter()
                .find(|r| r.role == role)
                .expect("canonical role rule")
        };
        assert_eq!(
            rule_for(TaskRole::Architecture).preferred_providers,
            vec![
                ProviderKind::ClaudeCode,
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::Codex,
            ]
        );
        assert_eq!(
            rule_for(TaskRole::Frontier).preferred_providers,
            vec![
                ProviderKind::Antigravity,
                ProviderKind::GeminiCli,
                ProviderKind::ClaudeCode,
                ProviderKind::Codex,
            ]
        );
        assert_eq!(
            rule_for(TaskRole::Research).preferred_providers[0],
            ProviderKind::Antigravity
        );
        assert_eq!(
            rule_for(TaskRole::Research).effort,
            Some(ReasoningEffort::High)
        );
        assert_eq!(
            rule_for(TaskRole::Writing).preferred_providers[0],
            ProviderKind::Antigravity
        );
        assert_eq!(
            rule_for(TaskRole::Writing).effort,
            Some(ReasoningEffort::Medium)
        );
        assert_eq!(
            rule_for(TaskRole::QaVerify).preferred_providers,
            vec![
                ProviderKind::Codex,
                ProviderKind::Antigravity,
                ProviderKind::ClaudeCode,
                ProviderKind::GeminiCli,
            ]
        );
    }
}
