//! Wire & configuration contracts for 10-role zero-config Task Auto-Routing.

use std::collections::BTreeMap;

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

/// Explicit `(provider, model, effort)` pin applied to a routing tier (Orchestrator or Executor).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelRouteOverride {
    pub provider: ProviderKind,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
}

/// Host-wide persistent policy for Task Auto-Routing.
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
        }
    }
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

/// Metadata describing the currently active recommended 10-role routing baseline on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecommendedRoutingSourceInfo {
    /// `"builtin"` or `"remote"`.
    pub source: String,
    /// Manifest revision identifier (e.g. `"2026-12-12.1"`).
    pub revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifest_updated_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetched_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
}

/// Recommended rule baseline for a single task role in `recommended-task-routing.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecommendedTaskRoleConfig {
    #[serde(default)]
    pub preferred_providers: Vec<ProviderKind>,
    #[serde(default)]
    pub preferred_models: Vec<String>,
    #[serde(default)]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub mode: Option<SessionMode>,
    #[serde(default)]
    pub prefer_distinct_family: Option<bool>,
    #[serde(default)]
    pub fan_out: Option<u8>,
}

/// Recommended intra-provider model pattern rankings across task tiers and presets.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecommendedProviderModelRankings {
    #[serde(default)]
    pub default: Vec<String>,
    #[serde(default)]
    pub deep: Vec<String>,
    #[serde(default)]
    pub quick: Vec<String>,
    #[serde(default)]
    pub cost_saver: Vec<String>,
    #[serde(default)]
    pub cost_saver_deep: Vec<String>,
    #[serde(default)]
    pub quality_first: Vec<String>,
    #[serde(default)]
    pub architecture: Vec<String>,
    #[serde(default)]
    pub creative: Vec<String>,
    #[serde(default)]
    pub cost_saver_architecture: Vec<String>,
    /// Optional explicit per-role pattern list overriding tier defaults for this provider.
    #[serde(default)]
    pub role_overrides: BTreeMap<String, Vec<String>>,
}

/// Versioned manifest defining recommended 10-role sub-agent routing rules and provider model rankings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecommendedTaskRoutingBundle {
    pub schema_version: u32,
    pub revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
    #[serde(default)]
    pub roles: BTreeMap<String, RecommendedTaskRoleConfig>,
    #[serde(default)]
    pub model_rankings: BTreeMap<String, RecommendedProviderModelRankings>,
}

impl RecommendedTaskRoutingBundle {
    pub const CURRENT_SCHEMA_VERSION: u32 = 1;

    /// Validate structural invariants for a remote or persisted recommended routing manifest.
    pub fn validate(&self) -> Result<(), String> {
        if self.schema_version != Self::CURRENT_SCHEMA_VERSION {
            return Err(format!(
                "Unsupported recommended routing schema_version {} (expected {})",
                self.schema_version,
                Self::CURRENT_SCHEMA_VERSION
            ));
        }
        let rev = self.revision.trim();
        if rev.is_empty() || rev.len() > 128 {
            return Err("Recommended routing manifest must contain a non-empty revision".into());
        }
        if self.roles.is_empty() {
            return Err("Recommended routing manifest must define at least one role".into());
        }
        for (slug, cfg) in &self.roles {
            if cfg.preferred_providers.is_empty() {
                return Err(format!(
                    "Recommended role `{slug}` must specify at least one preferred provider"
                ));
            }
            if let Some(fan_out) = cfg.fan_out
                && !(1..=3).contains(&fan_out)
            {
                return Err(format!(
                    "Recommended role `{slug}` has out-of-range fan_out {fan_out} (expected 1..=3)"
                ));
            }
        }
        Ok(())
    }

    /// Build a [`TaskRoleRule`] for `role` using this manifest, falling back gracefully to
    /// compiled defaults when a role entry is absent.
    pub fn role_rule_for(&self, role: TaskRole) -> TaskRoleRule {
        let mut base = TaskRoleRule::default_for(role.clone());
        let key = role.slug();
        let entry = self
            .roles
            .get(&key)
            .or_else(|| role.canonical_slug().and_then(|s| self.roles.get(s)))
            .or_else(|| {
                matches!(role, TaskRole::Custom(_))
                    .then(|| self.roles.get("default"))
                    .flatten()
            });
        if let Some(cfg) = entry {
            if !cfg.preferred_providers.is_empty() {
                base.preferred_providers = cfg.preferred_providers.clone();
            }
            base.preferred_models = cfg
                .preferred_models
                .iter()
                .map(|m| m.trim().to_string())
                .filter(|m| !m.is_empty())
                .collect();
            if let Some(effort) = cfg.effort {
                base.effort = Some(effort);
            }
            if let Some(mode) = cfg.mode.clone() {
                base.mode = Some(mode);
            }
            if let Some(distinct) = cfg.prefer_distinct_family {
                base.prefer_distinct_family = distinct;
            }
            if let Some(fan_out) = cfg.fan_out {
                base.fan_out = fan_out.clamp(1, 3);
            }
        }
        base
    }
}

/// Default HTTPS raw GitHub manifest URL for recommended sub-agent routing configuration.
pub fn default_recommended_task_routing_url() -> String {
    let repo = crate::configured_github_repo();
    format!("https://raw.githubusercontent.com/{repo}/main/deploy/recommended-task-routing.json")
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

    #[test]
    fn bundled_recommended_routing_manifest_validates_and_matches_canonical_defaults() {
        let raw = include_str!("../../../deploy/recommended-task-routing.json");
        let bundle: RecommendedTaskRoutingBundle =
            serde_json::from_str(raw).expect("parse deploy/recommended-task-routing.json");
        bundle.validate().expect("manifest passes validation");
        for role in TaskRole::canonical_all() {
            let from_manifest = bundle.role_rule_for(role.clone());
            let builtin = TaskRoleRule::default_for(role.clone());
            assert_eq!(
                from_manifest.preferred_providers, builtin.preferred_providers,
                "provider list mismatch for role {:?}",
                role
            );
            assert_eq!(from_manifest.effort, builtin.effort);
            assert_eq!(from_manifest.mode, builtin.mode);
            assert_eq!(
                from_manifest.prefer_distinct_family,
                builtin.prefer_distinct_family
            );
            assert_eq!(from_manifest.fan_out, builtin.fan_out);
        }
    }
}
