//! Zero-Config 10-Role Multi-Subagent Task Router & Bilingual Intent Classifier.
//!
//! Responsibilities:
//! - Persists `$ORBIT_HOME/task_routing.json` atomically with `0o600` permissions on Unix.
//! - Classifies free-form bilingual prompts into one of the 10 canonical [`TaskRole`]s.
//! - Resolves the best provider, intra-provider model tier, effort, session mode, and
//!   account slot using a 4-layer graceful degradation strategy:
//!   1. Single subscription, 1 account: silent intra-provider tiering + parent fallback.
//!   2. Single harness, 2-3 account slots: automatically picks healthy spare slot on depletion.
//!   3. Multi-subscription fleet: cross-family routing, `prefer_distinct_family` for QA/Proofread,
//!      and 2-family `fan_out` for Frontier exploration.
//!   4. Full customization: Host policy > Explicit/Project pin (`StrictPin` vs `SoftPin`) >
//!      Project rule > User rule > Built-in 10-role defaults.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use orbit_protocol::{
    EffectiveTaskRouteView, PinStrictness, ProjectRoutePin, ProviderKind, ProviderModelCatalog,
    ProviderQuotaSnapshot, QaVerificationMode, ReasoningEffort, SessionMode, TaskRole,
    TaskRoleRule, TaskRouteDecision, TaskRouteReason, TaskRouteTarget, TaskRoutingPolicy,
    TaskRoutingPreset,
};
use orbit_providers::{ProviderAuthStatus, ProviderReadinessInfo};
use serde::{Deserialize, Serialize};
use tokio::sync::RwLock;
use uuid::Uuid;

pub const TASK_ROUTING_CONFIG_FILE: &str = "task_routing.json";

/// Lightweight account-slot availability view passed into routing resolution.
#[derive(Debug, Clone, PartialEq)]
pub struct RoutingSlotAvailability {
    pub slot_id: String,
    pub provider: ProviderKind,
    pub label: String,
    pub remaining_percent: Option<f32>,
    pub ready: bool,
    pub is_default: bool,
}

/// Complete environmental inputs needed to resolve a task route deterministically.
#[derive(Debug, Clone)]
pub struct RoutingResolutionInput<'a> {
    pub prompt: &'a str,
    pub explicit_role: Option<TaskRole>,
    pub workspace_cwd: Option<&'a str>,
    pub explicit_provider: Option<ProviderKind>,
    pub explicit_model: Option<&'a str>,
    pub explicit_effort: Option<ReasoningEffort>,
    pub explicit_mode: Option<SessionMode>,
    pub parent_provider: Option<ProviderKind>,
    pub parent_model: Option<&'a str>,
    pub parent_slot_id: Option<&'a str>,
    pub readiness: &'a [ProviderReadinessInfo],
    pub catalogs: &'a [ProviderModelCatalog],
    pub quotas: &'a [ProviderQuotaSnapshot],
    pub account_slots: &'a [RoutingSlotAvailability],
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedTaskRoutingFile {
    #[serde(default)]
    policy: TaskRoutingPolicy,
}

/// Daemon manager owning persistent [`TaskRoutingPolicy`] and stateless/stateful resolution.
pub struct TaskRouterManager {
    home_dir: PathBuf,
    policy: Arc<RwLock<TaskRoutingPolicy>>,
}

impl TaskRouterManager {
    /// Load `$ORBIT_HOME/task_routing.json` if present, or synthesize zero-config 10-role defaults.
    pub fn open(home_dir: &Path) -> Arc<Self> {
        let loaded = load_task_routing_policy(home_dir).unwrap_or_default();
        let normalized = normalize_policy(loaded);
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            policy: Arc::new(RwLock::new(normalized)),
        })
    }

    pub async fn get_policy(&self) -> TaskRoutingPolicy {
        self.policy.read().await.clone()
    }

    pub async fn update_policy(
        &self,
        policy: TaskRoutingPolicy,
    ) -> std::io::Result<TaskRoutingPolicy> {
        let normalized = normalize_policy(policy);
        save_task_routing_policy_atomic(&self.home_dir, &normalized)?;
        *self.policy.write().await = normalized.clone();
        Ok(normalized)
    }

    /// Resolve a routing decision using current persisted policy and live environment state.
    pub async fn resolve_route(&self, input: &RoutingResolutionInput<'_>) -> TaskRouteDecision {
        let policy = self.policy.read().await.clone();
        resolve_task_route_with_policy(&policy, input)
    }

    /// Build the host-wide 10-role "Effective routing table" displayed in Settings -> Agents.
    pub async fn effective_route_table(
        &self,
        readiness: &[ProviderReadinessInfo],
        catalogs: &[ProviderModelCatalog],
        quotas: &[ProviderQuotaSnapshot],
        account_slots: &[RoutingSlotAvailability],
        workspace_cwd: Option<&str>,
    ) -> (Vec<EffectiveTaskRouteView>, usize, usize) {
        let policy = self.policy.read().await.clone();
        compute_effective_route_table(
            &policy,
            readiness,
            catalogs,
            quotas,
            account_slots,
            workspace_cwd,
        )
    }
}

fn normalize_policy(mut policy: TaskRoutingPolicy) -> TaskRoutingPolicy {
    if policy.version == 0 {
        policy.version = 1;
    }
    if !(0.0..=1.0).contains(&policy.qa_self_recall_floor) {
        policy.qa_self_recall_floor = 0.60;
    }
    if policy.qa_budget.max_tool_calls == 0 {
        policy.qa_budget.max_tool_calls = 20;
    }
    if policy.qa_budget.wall_clock_secs == 0 {
        policy.qa_budget.wall_clock_secs = 90;
    }
    if policy.qa_budget.max_verdict_tokens == 0 {
        policy.qa_budget.max_verdict_tokens = 2000;
    }
    let mut existing: HashSet<String> = policy.role_rules.iter().map(|r| r.role.slug()).collect();
    for canonical in TaskRole::canonical_all() {
        if !existing.contains(&canonical.slug()) {
            existing.insert(canonical.slug());
            policy
                .role_rules
                .push(TaskRoleRule::default_for(canonical.clone()));
        }
    }
    for rule in &mut policy.role_rules {
        rule.fan_out = rule.fan_out.clamp(1, 3);
    }
    policy
}

fn load_task_routing_policy(home_dir: &Path) -> Option<TaskRoutingPolicy> {
    let path = home_dir.join(TASK_ROUTING_CONFIG_FILE);
    let raw = std::fs::read_to_string(path).ok()?;
    if let Ok(wrapped) = serde_json::from_str::<PersistedTaskRoutingFile>(&raw)
        && !wrapped.policy.role_rules.is_empty()
    {
        return Some(wrapped.policy);
    }
    serde_json::from_str::<TaskRoutingPolicy>(&raw).ok()
}

pub fn save_task_routing_policy_atomic(
    home_dir: &Path,
    policy: &TaskRoutingPolicy,
) -> std::io::Result<()> {
    std::fs::create_dir_all(home_dir)?;
    let payload = serde_json::to_string_pretty(&PersistedTaskRoutingFile {
        policy: policy.clone(),
    })
    .map_err(std::io::Error::other)?;
    let target = home_dir.join(TASK_ROUTING_CONFIG_FILE);
    let tmp = home_dir.join(format!(
        ".task_routing.json.tmp.{}",
        Uuid::new_v4().simple()
    ));

    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(payload.as_bytes())?;
        file.sync_all()?;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    {
        std::fs::write(&tmp, payload.as_bytes())?;
    }

    if let Err(err) = std::fs::rename(&tmp, &target) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// Map a `(provider, optional model)` pair onto a coarse model family identifier
/// so `prefer_distinct_family` distinguishes Anthropic vs OpenAI/Codex vs Google/Gemini.
pub fn provider_model_family(provider: ProviderKind, model: Option<&str>) -> &'static str {
    if let Some(m) = model.map(|s| s.trim().to_ascii_lowercase()) {
        if m.contains("claude") || m.contains("sonnet") || m.contains("opus") || m.contains("haiku")
        {
            return "anthropic";
        }
        if m.contains("codex")
            || m.contains("gpt")
            || m.starts_with("o1")
            || m.starts_with("o3")
            || m.starts_with("o4")
        {
            return "openai";
        }
        if m.contains("gemini") || m.contains("agy") {
            return "google";
        }
        if m.contains("grok") {
            return "xai";
        }
        if m.contains("deepseek") {
            return "deepseek";
        }
        if m.contains("mistral") || m.contains("codestral") || m.contains("devstral") {
            return "mistral";
        }
        if m.contains("kimi") || m.contains("moonshot") {
            return "moonshot";
        }
    }

    match provider {
        ProviderKind::ClaudeCode => "anthropic",
        ProviderKind::Codex => "openai",
        ProviderKind::Antigravity | ProviderKind::GeminiCli => "google",
        ProviderKind::MistralVibe => "mistral",
        ProviderKind::Kimi => "moonshot",
        ProviderKind::Copilot => "openai",
        ProviderKind::CursorAgent
        | ProviderKind::OpenCode
        | ProviderKind::Goose
        | ProviderKind::Pi
        | ProviderKind::Cline
        | ProviderKind::Augment
        | ProviderKind::Acp => "other",
    }
}

/// Classify bilingual user/subagent prompts into one of the 10 canonical [`TaskRole`]s.
pub fn classify_task_intent(prompt: &str) -> (TaskRole, f32) {
    let trimmed = prompt.trim();
    if trimmed.is_empty() {
        return (TaskRole::Coding, 0.30);
    }
    let lower = trimmed.to_ascii_lowercase();

    struct RoleKeywords {
        role: TaskRole,
        strong: &'static [&'static str],
        medium: &'static [&'static str],
    }

    const TABLE: &[RoleKeywords] = &[
        RoleKeywords {
            role: TaskRole::Proofread,
            strong: &[
                "proofread",
                "proofreading",
                "typos",
                "typo",
                "grammar check",
                "copyedit",
                "校对",
                "错别字",
                "错字",
                "语病",
                "文字润色",
                "润色",
            ],
            medium: &["spelling", "punctuation", "grammar", "标点", "通顺"],
        },
        RoleKeywords {
            role: TaskRole::QaVerify,
            strong: &[
                "qa ",
                "qa:",
                "qa_verify",
                "verify changes",
                "run verification",
                "regression test",
                "acceptance check",
                "code review",
                "独立验证",
                "验收",
                "回归测试",
                "qa验证",
                "评审改动",
                "审查改动",
                "查漏",
            ],
            medium: &[
                "verify",
                "audit",
                "test suite",
                "review",
                "验证",
                "审查",
                "测试覆盖",
                "检查回归",
            ],
        },
        RoleKeywords {
            role: TaskRole::UiDesign,
            strong: &[
                "ui design",
                "ui/ux",
                "ux design",
                "aesthetics",
                "visual hierarchy",
                "tailwind",
                "shadcn",
                "css layout",
                "前端ui",
                "视觉审美",
                "界面设计",
                "布局排版",
                "审美",
                "视觉设计",
                "设计系统",
            ],
            medium: &[
                "frontend",
                "styling",
                "typography",
                "responsive",
                "animation",
                "component",
                "前端",
                "样式",
                "排版",
                "配色",
                "动效",
            ],
        },
        RoleKeywords {
            role: TaskRole::Frontier,
            strong: &[
                "frontier",
                "brainstorm",
                "divergent",
                "explore alternative",
                "explore options",
                "发散探索",
                "前沿探索",
                "头脑风暴",
                "脑暴",
                "多方案博弈",
                "发散",
            ],
            medium: &[
                "brainstorming",
                "alternatives",
                "tradeoff",
                "trade-off",
                "unconventional",
                "多路径",
                "开放式探讨",
                "尝试不同方向",
            ],
        },
        RoleKeywords {
            role: TaskRole::Debug,
            strong: &[
                "debug",
                "stack trace",
                "traceback",
                "root cause",
                "race condition",
                "deadlock",
                "flaky test",
                "排查",
                "根因分析",
                "定位问题",
                "为什么报错",
                "死锁",
                "崩溃",
            ],
            medium: &[
                "bug", "crash", "panic", "error", "failing", "broken", "报错", "异常", "故障",
                "复现",
            ],
        },
        RoleKeywords {
            role: TaskRole::Architecture,
            strong: &[
                "architecture",
                "system design",
                "technical architecture",
                "protocol design",
                "schema design",
                "migration plan",
                "架构设计",
                "系统架构",
                "方案规划",
                "技术方案",
                "协议设计",
                "总体设计",
            ],
            medium: &[
                "architect",
                "roadmap",
                "boundaries",
                "data flow",
                "state machine",
                "架构",
                "规划",
                "拆解模块",
                "状态机",
            ],
        },
        RoleKeywords {
            role: TaskRole::Writing,
            strong: &[
                "write documentation",
                "write a readme",
                "release notes",
                "changelog",
                "write prd",
                "write rfc",
                "写文档",
                "技术写作",
                "撰写说明",
                "发布说明",
                "更新日志",
            ],
            medium: &[
                "documentation",
                "readme",
                "tutorial",
                "guide",
                "summary doc",
                "文档",
                "说明书",
                "撰写",
                "手册",
            ],
        },
        RoleKeywords {
            role: TaskRole::Research,
            strong: &[
                "research",
                "investigate",
                "survey",
                "competitor analysis",
                "deep dive",
                "调研",
                "资料检索",
                "竞品分析",
                "通读代码库",
                "全仓检索",
            ],
            medium: &[
                "compare",
                "search",
                "how does",
                "find all",
                "literature",
                "检索",
                "查一下",
                "了解",
                "研究",
            ],
        },
        RoleKeywords {
            role: TaskRole::Quick,
            strong: &[
                "commit message",
                "one-liner",
                "tldr",
                "tl;dr",
                "rename variable",
                "rename symbol",
                "quick rename",
                "提交信息",
                "重命名",
                "一句话总结",
                "快速改一下",
            ],
            medium: &[
                "briefly",
                "summarize",
                "short summary",
                "quick",
                "minor tweak",
                "简短总结",
                "摘要",
                "微调",
                "顺手",
            ],
        },
        RoleKeywords {
            role: TaskRole::Coding,
            strong: &[
                "implement feature",
                "write code",
                "add endpoint",
                "build function",
                "实现功能",
                "写代码",
                "开发功能",
                "新增接口",
            ],
            medium: &[
                "implement",
                "refactor",
                "function",
                "module",
                "struct",
                "class",
                "实现",
                "编写",
                "编码",
                "重构",
            ],
        },
    ];

    let mut best_role = TaskRole::Coding;
    let mut best_score = 0.0f32;
    for entry in TABLE {
        let mut score = 0.0f32;
        for kw in entry.strong {
            if lower.contains(kw) || trimmed.contains(kw) {
                score += 3.0;
            }
        }
        for kw in entry.medium {
            if lower.contains(kw) || trimmed.contains(kw) {
                score += 1.25;
            }
        }
        if score > best_score {
            best_score = score;
            best_role = entry.role.clone();
        }
    }

    if best_score == 0.0 {
        return (TaskRole::Coding, 0.45);
    }
    let confidence = (0.55 + (best_score / 10.0)).min(0.98);
    (best_role, confidence)
}

#[derive(Debug, Clone)]
struct ReadyProviderCandidate {
    provider: ProviderKind,
    remaining_percent: Option<f32>,
    exhausted: bool,
    best_slot_id: Option<String>,
    family: &'static str,
}

fn quota_exhausted_and_remaining(
    provider: ProviderKind,
    quotas: &[ProviderQuotaSnapshot],
    account_slots: &[RoutingSlotAvailability],
) -> (Option<f32>, bool, Option<String>) {
    let matching_slots: Vec<&RoutingSlotAvailability> = account_slots
        .iter()
        .filter(|s| s.provider == provider)
        .collect();
    if !matching_slots.is_empty() {
        let best_ready = matching_slots.iter().filter(|s| s.ready).max_by(|a, b| {
            let ra = a.remaining_percent.unwrap_or(50.0);
            let rb = b.remaining_percent.unwrap_or(50.0);
            ra.total_cmp(&rb)
                .then_with(|| a.is_default.cmp(&b.is_default))
        });
        if let Some(slot) = best_ready {
            return (slot.remaining_percent, false, Some(slot.slot_id.clone()));
        }
        return (Some(0.0), true, None);
    }

    let snap = quotas.iter().find(|q| q.provider == provider);
    let Some(q) = snap else {
        return (None, false, None);
    };
    if q.windows.is_empty() {
        return (None, false, None);
    }
    let mut known_min_remaining: Option<f32> = None;
    for w in &q.windows {
        if w.unknown {
            continue;
        }
        let rem = (100.0 - w.used_percent).clamp(0.0, 100.0);
        known_min_remaining = Some(match known_min_remaining {
            Some(prev) => prev.min(rem),
            None => rem,
        });
    }
    let exhausted = known_min_remaining.is_some_and(|r| r <= 0.01);
    (known_min_remaining, exhausted, None)
}

fn collect_ready_candidates(
    readiness: &[ProviderReadinessInfo],
    quotas: &[ProviderQuotaSnapshot],
    account_slots: &[RoutingSlotAvailability],
) -> Vec<ReadyProviderCandidate> {
    let mut out = Vec::new();
    for info in readiness {
        if !info.installed || info.auth_status != ProviderAuthStatus::Authenticated {
            continue;
        }
        let (remaining_percent, exhausted, best_slot_id) =
            quota_exhausted_and_remaining(info.kind, quotas, account_slots);
        if exhausted {
            continue;
        }
        out.push(ReadyProviderCandidate {
            provider: info.kind,
            remaining_percent,
            exhausted,
            best_slot_id,
            family: provider_model_family(info.kind, None),
        });
    }
    out
}

/// Select an intra-provider model tier when a provider exposes multiple catalog models;
/// returns `None` (100% transparent passthrough) if the provider exposes <= 1 models.
pub fn pick_intra_provider_model(
    role: &TaskRole,
    provider: ProviderKind,
    catalogs: &[ProviderModelCatalog],
) -> Option<String> {
    let catalog = catalogs.iter().find(|c| c.provider == provider)?;
    if catalog.models.len() <= 1 {
        return None;
    }

    let wanted_patterns: &[&str] = match role {
        TaskRole::Architecture | TaskRole::Debug | TaskRole::Frontier => &[
            "opus", "gpt-6", "gpt-5", "o3", "astra", "neon", "pro", "high", "max",
        ],
        TaskRole::Quick | TaskRole::Writing => &[
            "haiku", "mini", "flash", "lite", "nano", "luna", "hydrogen", "fast",
        ],
        TaskRole::UiDesign => &["gemini", "sonnet", "pro", "opus"],
        TaskRole::Coding
        | TaskRole::QaVerify
        | TaskRole::Research
        | TaskRole::Proofread
        | TaskRole::Custom(_) => &["sonnet", "codex", "pro", "gpt"],
    };

    for pat in wanted_patterns {
        if let Some(found) = catalog.models.iter().find(|m| {
            m.id.to_ascii_lowercase().contains(pat) || m.label.to_ascii_lowercase().contains(pat)
        }) {
            return Some(found.id.clone());
        }
    }

    catalog
        .configured_default_model
        .clone()
        .or_else(|| {
            catalog
                .models
                .iter()
                .find(|m| m.is_default)
                .map(|m| m.id.clone())
        })
        .or_else(|| catalog.models.first().map(|m| m.id.clone()))
}

fn find_matching_project_pin<'a>(
    pins: &'a [ProjectRoutePin],
    workspace_cwd: Option<&str>,
    role: &TaskRole,
) -> Option<&'a ProjectRoutePin> {
    let cwd = workspace_cwd?.trim();
    if cwd.is_empty() {
        return None;
    }
    pins.iter()
        .find(|p| p.workspace_cwd.trim() == cwd && p.role.as_ref() == Some(role))
        .or_else(|| {
            pins.iter()
                .find(|p| p.workspace_cwd.trim() == cwd && p.role.is_none())
        })
}

fn apply_preset_override(
    preset: TaskRoutingPreset,
    role: &TaskRole,
    effort: ReasoningEffort,
) -> ReasoningEffort {
    match preset {
        TaskRoutingPreset::CostSaver => match role {
            TaskRole::Architecture | TaskRole::Debug => ReasoningEffort::Medium,
            _ => ReasoningEffort::Low,
        },
        TaskRoutingPreset::QualityFirst => match role {
            TaskRole::Quick => ReasoningEffort::Medium,
            _ => ReasoningEffort::High,
        },
        TaskRoutingPreset::AutoZeroConfig | TaskRoutingPreset::Custom => effort,
    }
}

/// Core 4-layer routing resolver shared by agent dispatch, `orbit_control`, and Settings preview.
pub fn resolve_task_route_with_policy(
    policy: &TaskRoutingPolicy,
    input: &RoutingResolutionInput<'_>,
) -> TaskRouteDecision {
    let (role, confidence) = match &input.explicit_role {
        Some(explicit) => (explicit.clone(), None),
        None => {
            let (detected, conf) = classify_task_intent(input.prompt);
            (detected, Some(conf))
        }
    };

    // Unknown custom role slug without an explicit user rule smoothly falls back to parent.
    let custom_rule = policy.role_rules.iter().find(|r| r.role == role);
    if matches!(role, TaskRole::Custom(_))
        && custom_rule.is_none()
        && input.explicit_provider.is_none()
    {
        let model_family = input
            .parent_provider
            .map(|p| provider_model_family(p, input.parent_model).to_string())
            .unwrap_or_else(|| "other".to_string());
        let effort = input
            .explicit_effort
            .unwrap_or_else(|| role.default_effort());
        let mode = input
            .explicit_mode
            .clone()
            .unwrap_or_else(|| role.default_mode());
        let fan_out_targets = input
            .parent_provider
            .map(|p| {
                vec![TaskRouteTarget {
                    provider: p,
                    model: input.parent_model.map(ToOwned::to_owned),
                    effort,
                    mode: mode.clone(),
                    account_slot_id: input.parent_slot_id.map(ToOwned::to_owned),
                    model_family,
                }]
            })
            .unwrap_or_default();
        return TaskRouteDecision {
            role,
            resolved_provider: input.parent_provider,
            resolved_model: input.parent_model.map(ToOwned::to_owned),
            resolved_effort: Some(effort),
            resolved_mode: Some(mode),
            resolved_account_slot_id: input.parent_slot_id.map(ToOwned::to_owned),
            fan_out_targets,
            verification_mode: None,
            blocked_reason: None,
            reason: TaskRouteReason::FallbackUnknownRole,
            reason_detail: "Unknown custom task role smoothly fell back to parent channel"
                .to_string(),
            classifier_confidence: confidence,
        };
    }

    let rule = custom_rule
        .cloned()
        .unwrap_or_else(|| TaskRoleRule::default_for(role.clone()));
    let base_effort = input
        .explicit_effort
        .or(rule.effort)
        .unwrap_or_else(|| role.default_effort());
    let resolved_effort = apply_preset_override(policy.preset, &role, base_effort);
    let resolved_mode = input
        .explicit_mode
        .clone()
        .or_else(|| rule.mode.clone())
        .unwrap_or_else(|| role.default_mode());

    let ready_candidates =
        collect_ready_candidates(input.readiness, input.quotas, input.account_slots);
    let parent_family = input
        .parent_provider
        .map(|p| provider_model_family(p, input.parent_model));

    // 1. Explicit caller provider override always wins.
    if let Some(provider) = input.explicit_provider {
        let model = input
            .explicit_model
            .map(ToOwned::to_owned)
            .or_else(|| pick_intra_provider_model(&role, provider, input.catalogs));
        let slot_id = ready_candidates
            .iter()
            .find(|c| c.provider == provider)
            .and_then(|c| c.best_slot_id.clone())
            .or_else(|| input.parent_slot_id.map(ToOwned::to_owned));
        let family = provider_model_family(provider, model.as_deref());
        let ver_mode = compute_verification_mode(
            &role,
            parent_family,
            Some(provider),
            Some(family),
            input.parent_provider,
            input.parent_slot_id,
            slot_id.as_deref(),
        );
        return TaskRouteDecision {
            role,
            resolved_provider: Some(provider),
            resolved_model: model.clone(),
            resolved_effort: Some(resolved_effort),
            resolved_mode: Some(resolved_mode.clone()),
            resolved_account_slot_id: slot_id.clone(),
            fan_out_targets: vec![TaskRouteTarget {
                provider,
                model,
                effort: resolved_effort,
                mode: resolved_mode,
                account_slot_id: slot_id,
                model_family: family.to_string(),
            }],
            verification_mode: ver_mode,
            blocked_reason: None,
            reason: TaskRouteReason::ExplicitOverride,
            reason_detail: format!("Explicit provider override `{}` applied", provider.slug()),
            classifier_confidence: confidence,
        };
    }

    // 2. Project pin check (`StrictPin` vs `SoftPin`).
    if let Some(pin) = find_matching_project_pin(&policy.project_pins, input.workspace_cwd, &role) {
        if let Some(cand) = ready_candidates.iter().find(|c| c.provider == pin.provider) {
            let model = pin
                .model
                .clone()
                .or_else(|| pick_intra_provider_model(&role, pin.provider, input.catalogs));
            let slot_id = pin
                .account_slot_id
                .clone()
                .or_else(|| cand.best_slot_id.clone());
            let family = provider_model_family(pin.provider, model.as_deref());
            let ver_mode = compute_verification_mode(
                &role,
                parent_family,
                Some(pin.provider),
                Some(family),
                input.parent_provider,
                input.parent_slot_id,
                slot_id.as_deref(),
            );
            return TaskRouteDecision {
                role,
                resolved_provider: Some(pin.provider),
                resolved_model: model.clone(),
                resolved_effort: Some(resolved_effort),
                resolved_mode: Some(resolved_mode.clone()),
                resolved_account_slot_id: slot_id.clone(),
                fan_out_targets: vec![TaskRouteTarget {
                    provider: pin.provider,
                    model,
                    effort: resolved_effort,
                    mode: resolved_mode,
                    account_slot_id: slot_id,
                    model_family: family.to_string(),
                }],
                verification_mode: ver_mode,
                blocked_reason: None,
                reason: TaskRouteReason::ProjectPinApplied,
                reason_detail: format!("Workspace pin applied for `{}`", pin.provider.slug()),
                classifier_confidence: confidence,
            };
        }
        if pin.strictness == PinStrictness::StrictPin {
            return TaskRouteDecision {
                role,
                resolved_provider: None,
                resolved_model: None,
                resolved_effort: Some(resolved_effort),
                resolved_mode: Some(resolved_mode),
                resolved_account_slot_id: None,
                fan_out_targets: Vec::new(),
                verification_mode: None,
                blocked_reason: Some(format!(
                    "Pinned provider `{}` is unavailable or exhausted under strict_pin",
                    pin.provider.display_name()
                )),
                reason: TaskRouteReason::StrictPinBlocked,
                reason_detail: format!(
                    "Strict workspace pin blocked fallback when `{}` had no ready capacity",
                    pin.provider.slug()
                ),
                classifier_confidence: confidence,
            };
        }
    }

    let soft_pin_degraded =
        find_matching_project_pin(&policy.project_pins, input.workspace_cwd, &role)
            .is_some_and(|p| p.strictness == PinStrictness::SoftPin);

    // 3. Disabled router or rule -> transparent parent passthrough.
    if !policy.enabled || !rule.enabled || ready_candidates.is_empty() {
        let ver_mode = input.parent_provider.and_then(|p| {
            compute_verification_mode(
                &role,
                parent_family,
                Some(p),
                parent_family,
                input.parent_provider,
                input.parent_slot_id,
                input.parent_slot_id,
            )
        });
        let targets = input
            .parent_provider
            .map(|p| {
                vec![TaskRouteTarget {
                    provider: p,
                    model: input.parent_model.map(ToOwned::to_owned),
                    effort: resolved_effort,
                    mode: resolved_mode.clone(),
                    account_slot_id: input.parent_slot_id.map(ToOwned::to_owned),
                    model_family: parent_family.unwrap_or("other").to_string(),
                }]
            })
            .unwrap_or_default();
        return TaskRouteDecision {
            role,
            resolved_provider: input.parent_provider,
            resolved_model: input.parent_model.map(ToOwned::to_owned),
            resolved_effort: Some(resolved_effort),
            resolved_mode: Some(resolved_mode),
            resolved_account_slot_id: input.parent_slot_id.map(ToOwned::to_owned),
            fan_out_targets: targets,
            verification_mode: ver_mode,
            blocked_reason: None,
            reason: if soft_pin_degraded {
                TaskRouteReason::SoftPinDegraded
            } else {
                TaskRouteReason::FallbackParentSelf
            },
            reason_detail: "Fell back to parent session channel with zero friction".to_string(),
            classifier_confidence: confidence,
        };
    }

    let distinct_families: HashSet<&'static str> =
        ready_candidates.iter().map(|c| c.family).collect();

    // Ordered candidates: rule preference first, then remaining ready candidates.
    let mut ordered: Vec<&ReadyProviderCandidate> = Vec::new();
    for pref in &rule.preferred_providers {
        if let Some(c) = ready_candidates.iter().find(|cand| cand.provider == *pref)
            && !ordered
                .iter()
                .any(|existing| existing.provider == c.provider)
        {
            ordered.push(c);
        }
    }
    let mut extra: Vec<&ReadyProviderCandidate> = ready_candidates
        .iter()
        .filter(|cand| {
            !ordered
                .iter()
                .any(|existing| existing.provider == cand.provider)
        })
        .collect();
    extra.sort_by(|a, b| {
        b.remaining_percent
            .unwrap_or(50.0)
            .total_cmp(&a.remaining_percent.unwrap_or(50.0))
    });
    ordered.extend(extra);

    // Enforce distinct-family selection on QA / Proofread when another family is ready.
    let selected = if rule.prefer_distinct_family
        && let Some(pf) = parent_family
        && let Some(distinct) = ordered.iter().copied().find(|c| c.family != pf)
    {
        distinct
    } else {
        ordered[0]
    };

    let selected_model = if !rule.preferred_models.is_empty() {
        rule.preferred_models.first().cloned()
    } else {
        pick_intra_provider_model(&role, selected.provider, input.catalogs)
    };
    let selected_family = provider_model_family(selected.provider, selected_model.as_deref());

    // Build fan-out targets (`frontier` defaults to 2 distinct families when available).
    let mut fan_out_targets = Vec::new();
    let target_fan = rule.fan_out.clamp(1, 3) as usize;
    if target_fan > 1 && distinct_families.len() >= 2 {
        let mut used_families = HashSet::new();
        for cand in &ordered {
            if fan_out_targets.len() >= target_fan {
                break;
            }
            if used_families.insert(cand.family) {
                let model = pick_intra_provider_model(&role, cand.provider, input.catalogs);
                fan_out_targets.push(TaskRouteTarget {
                    provider: cand.provider,
                    model: model.clone(),
                    effort: resolved_effort,
                    mode: resolved_mode.clone(),
                    account_slot_id: cand.best_slot_id.clone(),
                    model_family: provider_model_family(cand.provider, model.as_deref())
                        .to_string(),
                });
            }
        }
    }
    if fan_out_targets.is_empty() {
        fan_out_targets.push(TaskRouteTarget {
            provider: selected.provider,
            model: selected_model.clone(),
            effort: resolved_effort,
            mode: resolved_mode.clone(),
            account_slot_id: selected.best_slot_id.clone(),
            model_family: selected_family.to_string(),
        });
    }

    let ver_mode = compute_verification_mode(
        &role,
        parent_family,
        Some(selected.provider),
        Some(selected_family),
        input.parent_provider,
        input.parent_slot_id,
        selected.best_slot_id.as_deref(),
    );

    let reason = if soft_pin_degraded {
        TaskRouteReason::SoftPinDegraded
    } else if rule.prefer_distinct_family && parent_family.is_some_and(|pf| pf != selected_family) {
        TaskRouteReason::DistinctFamilySelected
    } else if rule.prefer_distinct_family && distinct_families.len() <= 1 {
        TaskRouteReason::FallbackSameFamily
    } else if ready_candidates.len() == 1 {
        TaskRouteReason::SingleSubModelTiering
    } else {
        TaskRouteReason::MatchedMultiSubRule
    };

    let reason_detail = match reason {
        TaskRouteReason::DistinctFamilySelected => format!(
            "Selected distinct model family `{selected_family}` ({}) for independent {}",
            selected.provider.slug(),
            role.slug()
        ),
        TaskRouteReason::SingleSubModelTiering => format!(
            "Single subscription active: tuned `{}` model tier for {}",
            selected.provider.slug(),
            role.slug()
        ),
        TaskRouteReason::FallbackSameFamily => format!(
            "Only one model family ready (`{selected_family}`): isolated {} sub-session",
            role.slug()
        ),
        TaskRouteReason::SoftPinDegraded => format!(
            "Soft workspace pin unavailable: degraded cleanly to `{}`",
            selected.provider.slug()
        ),
        _ => format!(
            "Auto-routed {} to `{}` ({})",
            role.slug(),
            selected.provider.slug(),
            selected_model.as_deref().unwrap_or("default")
        ),
    };

    let _ = ready_candidates.iter().all(|c| !c.exhausted);

    TaskRouteDecision {
        role,
        resolved_provider: Some(selected.provider),
        resolved_model: selected_model,
        resolved_effort: Some(resolved_effort),
        resolved_mode: Some(resolved_mode),
        resolved_account_slot_id: selected.best_slot_id.clone(),
        fan_out_targets,
        verification_mode: ver_mode,
        blocked_reason: None,
        reason,
        reason_detail,
        classifier_confidence: confidence,
    }
}

fn compute_verification_mode(
    role: &TaskRole,
    parent_family: Option<&str>,
    selected_provider: Option<ProviderKind>,
    selected_family: Option<&str>,
    parent_provider: Option<ProviderKind>,
    parent_slot: Option<&str>,
    selected_slot: Option<&str>,
) -> Option<QaVerificationMode> {
    if !matches!(role, TaskRole::QaVerify | TaskRole::Proofread) {
        return None;
    }
    match (parent_family, selected_family) {
        (Some(pf), Some(sf)) if pf != sf => Some(QaVerificationMode::DistinctFamily),
        (Some(_), Some(_)) => {
            let same_provider = parent_provider == selected_provider;
            let distinct_explicit_slots = match (parent_slot, selected_slot) {
                (Some(p), Some(s)) => p != s,
                _ => false,
            };
            if same_provider && !distinct_explicit_slots {
                Some(QaVerificationMode::SelfCheck)
            } else {
                Some(QaVerificationMode::SameFamily)
            }
        }
        _ => Some(QaVerificationMode::SelfCheck),
    }
}

pub fn compute_effective_route_table(
    policy: &TaskRoutingPolicy,
    readiness: &[ProviderReadinessInfo],
    catalogs: &[ProviderModelCatalog],
    quotas: &[ProviderQuotaSnapshot],
    account_slots: &[RoutingSlotAvailability],
    workspace_cwd: Option<&str>,
) -> (Vec<EffectiveTaskRouteView>, usize, usize) {
    let ready_candidates = collect_ready_candidates(readiness, quotas, account_slots);
    let ready_count = ready_candidates.len();
    let distinct_families: HashSet<&'static str> =
        ready_candidates.iter().map(|c| c.family).collect();
    let family_count = distinct_families.len();
    let baseline_parent = ready_candidates.first().map(|c| c.provider);

    let mut rows = Vec::new();
    for role in TaskRole::canonical_all() {
        let decision = resolve_task_route_with_policy(
            policy,
            &RoutingResolutionInput {
                prompt: "",
                explicit_role: Some(role.clone()),
                workspace_cwd,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: baseline_parent,
                parent_model: None,
                parent_slot_id: ready_candidates
                    .first()
                    .and_then(|c| c.best_slot_id.as_deref()),
                readiness,
                catalogs,
                quotas,
                account_slots,
            },
        );
        let rule_distinct = policy
            .role_rules
            .iter()
            .find(|r| &r.role == role)
            .map(|r| r.prefer_distinct_family)
            .unwrap_or_else(|| role.prefer_distinct_family_default());
        rows.push(EffectiveTaskRouteView {
            role: role.clone(),
            role_label: role.display_label(),
            resolved_provider: decision.resolved_provider,
            resolved_model: decision.resolved_model,
            effort: decision.resolved_effort,
            mode: decision.resolved_mode,
            account_slot_id: decision.resolved_account_slot_id,
            fan_out_count: decision.fan_out_targets.len().max(1) as u8,
            prefer_distinct_family: rule_distinct,
            reason: decision.reason,
            reason_detail: decision.reason_detail,
        });
    }
    (rows, ready_count, family_count)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;
    use orbit_protocol::{ProviderModelSpec, QuotaWindow};

    fn make_ready(kind: ProviderKind, ready: bool) -> ProviderReadinessInfo {
        ProviderReadinessInfo {
            kind,
            display_name: kind.display_name().to_string(),
            installed: ready,
            executable_path: ready.then(|| format!("/usr/bin/{}", kind.slug())),
            auth_status: if ready {
                ProviderAuthStatus::Authenticated
            } else {
                ProviderAuthStatus::Unauthenticated
            },
            install_hint: String::new(),
            login_hint: String::new(),
        }
    }

    fn make_catalog(provider: ProviderKind, model_ids: &[&str]) -> ProviderModelCatalog {
        ProviderModelCatalog {
            provider,
            models: model_ids
                .iter()
                .enumerate()
                .map(|(i, id)| ProviderModelSpec {
                    id: (*id).to_string(),
                    label: (*id).to_string(),
                    description: String::new(),
                    is_default: i == 0,
                    default_effort: None,
                    thinking_options: Vec::new(),
                    supports_fast_mode: false,
                })
                .collect(),
            configured_default_model: model_ids.first().map(|s| (*s).to_string()),
            configured_default_effort: None,
        }
    }

    #[test]
    fn bilingual_classifier_covers_all_ten_roles_without_tautology() {
        let cases: &[(&str, TaskRole)] = &[
            (
                "Please sketch the system architecture and protocol boundaries before coding",
                TaskRole::Architecture,
            ),
            (
                "先做一下整体架构规划，拆解模块边界和数据流",
                TaskRole::Architecture,
            ),
            (
                "Implement the OAuth callback handler in rust and wire the store method",
                TaskRole::Coding,
            ),
            ("帮我实现这个登录回调接口并补全单元测试", TaskRole::Coding),
            (
                "There is a panic and stack trace in turn settlement; find the root cause",
                TaskRole::Debug,
            ),
            ("线上突然崩溃报错，请帮我排查死锁的根因", TaskRole::Debug),
            (
                "Run QA verification on my working tree diff and check for regressions",
                TaskRole::QaVerify,
            ),
            (
                "帮我独立验证并验收这批改动有没有回归测试问题",
                TaskRole::QaVerify,
            ),
            (
                "Polish the frontend UI visual hierarchy, CSS typography, and responsive spacing",
                TaskRole::UiDesign,
            ),
            (
                "重构前端UI组件，提升界面设计审美和排版层级",
                TaskRole::UiDesign,
            ),
            (
                "Do a codebase survey and competitor analysis on sandboxed agent routing",
                TaskRole::Research,
            ),
            (
                "全仓检索调研一下现有的配额刷新机制是怎么实现的",
                TaskRole::Research,
            ),
            (
                "Write documentation and changelog release notes for version 0.12",
                TaskRole::Writing,
            ),
            (
                "帮忙撰写一份清晰的发布说明文档和更新日志",
                TaskRole::Writing,
            ),
            (
                "Proofread this README carefully for typos, grammar, and punctuation errors",
                TaskRole::Proofread,
            ),
            (
                "帮我仔细校对并润色这段中文文档，挑出错别字和语病",
                TaskRole::Proofread,
            ),
            (
                "Let us brainstorm and do divergent frontier exploration of three radically different approaches",
                TaskRole::Frontier,
            ),
            (
                "做一次发散探索和头脑风暴，比较几种前沿方案的利弊",
                TaskRole::Frontier,
            ),
            (
                "Just give me a quick commit message and tldr rename for this small tweak",
                TaskRole::Quick,
            ),
            (
                "顺手给这个提交写一个一句话总结和 commit message",
                TaskRole::Quick,
            ),
        ];

        for (prompt, expected) in cases {
            let (got, conf) = classify_task_intent(prompt);
            assert_eq!(
                &got,
                expected,
                "prompt `{prompt}` classified as `{}` instead of `{}`",
                got.slug(),
                expected.slug()
            );
            assert!(conf >= 0.55);
        }
    }

    #[test]
    fn four_layer_routing_degrades_gracefully_and_enforces_pins_and_families() {
        let policy = TaskRoutingPolicy::default_for_10_roles();

        // Layer 1: Single subscription (only ClaudeCode with 3 models)
        let single_ready = vec![make_ready(ProviderKind::ClaudeCode, true)];
        let single_cat = vec![make_catalog(
            ProviderKind::ClaudeCode,
            &["claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5"],
        )];
        let arch = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "system architecture plan",
                explicit_role: Some(TaskRole::Architecture),
                workspace_cwd: Some("/w/app"),
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: Some("claude-sonnet-4-5"),
                parent_slot_id: Some("slot_1"),
                readiness: &single_ready,
                catalogs: &single_cat,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(arch.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(arch.resolved_model.as_deref(), Some("claude-opus-4-5"));
        assert_eq!(arch.resolved_effort, Some(ReasoningEffort::High));
        assert_eq!(arch.reason, TaskRouteReason::SingleSubModelTiering);

        let quick = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "quick rename",
                explicit_role: Some(TaskRole::Quick),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: None,
                readiness: &single_ready,
                catalogs: &single_cat,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(quick.resolved_model.as_deref(), Some("claude-haiku-4-5"));
        assert_eq!(quick.resolved_effort, Some(ReasoningEffort::Low));

        // Single-model provider -> 100% transparent passthrough (resolved_model = None).
        let pi_only = vec![make_ready(ProviderKind::Pi, true)];
        let pi_cat = vec![make_catalog(ProviderKind::Pi, &["only-model"])];
        let pi_decision = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "architecture",
                explicit_role: Some(TaskRole::Architecture),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::Pi),
                parent_model: None,
                parent_slot_id: None,
                readiness: &pi_only,
                catalogs: &pi_cat,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(pi_decision.resolved_provider, Some(ProviderKind::Pi));
        assert_eq!(pi_decision.resolved_model, None);

        // Layer 1 QA mode -> SelfCheck when only 1 account exists.
        let single_qa = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "verify changes",
                explicit_role: Some(TaskRole::QaVerify),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: Some("slot_1"),
                readiness: &single_ready,
                catalogs: &single_cat,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(
            single_qa.verification_mode,
            Some(QaVerificationMode::SelfCheck)
        );

        // Layer 2: Multi-account pick picks spare slot with highest remaining %
        let slots = vec![
            RoutingSlotAvailability {
                slot_id: "slot_1".into(),
                provider: ProviderKind::Codex,
                label: "Primary".into(),
                remaining_percent: Some(0.0),
                ready: false,
                is_default: true,
            },
            RoutingSlotAvailability {
                slot_id: "slot_2".into(),
                provider: ProviderKind::Codex,
                label: "Spare".into(),
                remaining_percent: Some(88.0),
                ready: true,
                is_default: false,
            },
        ];
        let multi_ready = vec![
            make_ready(ProviderKind::ClaudeCode, true),
            make_ready(ProviderKind::Codex, true),
            make_ready(ProviderKind::Antigravity, true),
        ];
        let qa_distinct = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "qa verify",
                explicit_role: Some(TaskRole::QaVerify),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: Some("claude-sonnet-4-5"),
                parent_slot_id: Some("slot_1"),
                readiness: &multi_ready,
                catalogs: &[],
                quotas: &[],
                account_slots: &slots,
            },
        );
        assert_eq!(qa_distinct.resolved_provider, Some(ProviderKind::Codex));
        assert_eq!(
            qa_distinct.resolved_account_slot_id.as_deref(),
            Some("slot_2")
        );
        assert_eq!(
            qa_distinct.verification_mode,
            Some(QaVerificationMode::DistinctFamily)
        );
        assert_eq!(qa_distinct.reason, TaskRouteReason::DistinctFamilySelected);

        // Layer 3: Frontier fans out across 2 distinct families.
        let frontier = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "frontier explore",
                explicit_role: Some(TaskRole::Frontier),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: None,
                readiness: &multi_ready,
                catalogs: &[],
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(frontier.fan_out_targets.len(), 2);
        assert_ne!(
            frontier.fan_out_targets[0].model_family,
            frontier.fan_out_targets[1].model_family
        );

        // Layer 4: Strict pin blocks when pinned provider is exhausted/unavailable; Soft pin degrades.
        let mut strict_policy = policy.clone();
        strict_policy.project_pins.push(ProjectRoutePin {
            workspace_cwd: "/w/strict".into(),
            role: Some(TaskRole::Coding),
            provider: ProviderKind::Codex,
            model: None,
            account_slot_id: None,
            strictness: PinStrictness::StrictPin,
        });
        let exhausted_codex_quota = vec![ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            account_slot_id: None,
            account_label: None,
            windows: vec![QuotaWindow {
                label: "5h".into(),
                used_percent: 100.0,
                resets_at: None,
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: Utc::now(),
        }];
        let strict_res = resolve_task_route_with_policy(
            &strict_policy,
            &RoutingResolutionInput {
                prompt: "coding",
                explicit_role: Some(TaskRole::Coding),
                workspace_cwd: Some("/w/strict"),
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: None,
                readiness: &multi_ready,
                catalogs: &[],
                quotas: &exhausted_codex_quota,
                account_slots: &[],
            },
        );
        assert_eq!(strict_res.reason, TaskRouteReason::StrictPinBlocked);
        assert!(strict_res.blocked_reason.is_some());
        assert_eq!(strict_res.resolved_provider, None);

        strict_policy.project_pins[0].strictness = PinStrictness::SoftPin;
        let soft_res = resolve_task_route_with_policy(
            &strict_policy,
            &RoutingResolutionInput {
                prompt: "coding",
                explicit_role: Some(TaskRole::Coding),
                workspace_cwd: Some("/w/strict"),
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: None,
                readiness: &multi_ready,
                catalogs: &[],
                quotas: &exhausted_codex_quota,
                account_slots: &[],
            },
        );
        assert_eq!(soft_res.reason, TaskRouteReason::SoftPinDegraded);
        assert!(soft_res.resolved_provider.is_some());

        // Unknown custom role never errors -> smoothly falls back to parent.
        let unknown = resolve_task_route_with_policy(
            &policy,
            &RoutingResolutionInput {
                prompt: "custom",
                explicit_role: Some(TaskRole::Custom("quantum_compiler".into())),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: Some("claude-sonnet-4-5"),
                parent_slot_id: Some("slot_1"),
                readiness: &single_ready,
                catalogs: &[],
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(unknown.reason, TaskRouteReason::FallbackUnknownRole);
        assert_eq!(unknown.resolved_provider, Some(ProviderKind::ClaudeCode));
    }

    #[tokio::test]
    async fn task_routing_persists_atomically_with_0600_mode() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_task_routing_cfg_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = TaskRouterManager::open(&dir);
        let mut pol = mgr.get_policy().await;
        pol.preset = TaskRoutingPreset::QualityFirst;
        mgr.update_policy(pol).await.expect("save");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.join(TASK_ROUTING_CONFIG_FILE))
                .expect("meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        let mgr2 = TaskRouterManager::open(&dir);
        assert_eq!(
            mgr2.get_policy().await.preset,
            TaskRoutingPreset::QualityFirst
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
