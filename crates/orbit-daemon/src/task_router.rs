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

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use orbit_protocol::{
    CURRENT_TASK_ROUTING_POLICY_VERSION, EffectiveTaskRouteView, ModelRouteOverride, PinStrictness,
    ProjectRoutePin, ProviderKind, ProviderModelCatalog, ProviderModelSpec, ProviderQuotaSnapshot,
    ReasoningEffort, RecommendedProviderModelRankings, RecommendedRoutingSourceInfo,
    RecommendedTaskRoutingBundle, SessionMode, TaskRole, TaskRoleRule, TaskRouteDecision,
    TaskRouteReason, TaskRouteTarget, TaskRoutingPolicy, TaskRoutingPreset, TaskRoutingTier,
    default_recommended_task_routing_url,
};
use orbit_providers::{ProviderAuthStatus, ProviderReadinessInfo};
use serde::{Deserialize, Serialize};
use tokio::sync::RwLock;
use uuid::Uuid;

pub const TASK_ROUTING_CONFIG_FILE: &str = "task_routing.json";
pub const TASK_ROUTING_RECOMMENDED_FILE: &str = "task_routing_recommended.json";
const MAX_RECOMMENDED_ROUTING_BYTES: usize = 256 * 1024;
const BUNDLED_RECOMMENDED_ROUTING_JSON: &str =
    include_str!("../../../deploy/recommended-task-routing.json");

/// Lightweight account-slot availability view passed into routing resolution.
#[derive(Debug, Clone, PartialEq)]
pub struct RoutingSlotAvailability {
    pub slot_id: String,
    pub provider: ProviderKind,
    pub label: String,
    pub remaining_percent: Option<f32>,
    pub ready: bool,
    pub is_default: bool,
    pub is_standby: bool,
    pub preference_rank: Option<usize>,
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

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedRecommendedRoutingFile {
    bundle: RecommendedTaskRoutingBundle,
    source_info: RecommendedRoutingSourceInfo,
}

#[derive(Debug, Clone)]
struct ActiveRecommendedBundle {
    bundle: RecommendedTaskRoutingBundle,
    source_info: RecommendedRoutingSourceInfo,
}

pub fn builtin_recommended_routing_bundle() -> RecommendedTaskRoutingBundle {
    serde_json::from_str::<RecommendedTaskRoutingBundle>(BUNDLED_RECOMMENDED_ROUTING_JSON)
        .unwrap_or_else(|_| RecommendedTaskRoutingBundle {
            schema_version: RecommendedTaskRoutingBundle::CURRENT_SCHEMA_VERSION,
            revision: "builtin".to_string(),
            updated_at: None,
            notes: None,
            roles: Default::default(),
            model_rankings: Default::default(),
        })
}

fn builtin_active_recommended_bundle() -> ActiveRecommendedBundle {
    let bundle = builtin_recommended_routing_bundle();
    let source_info = RecommendedRoutingSourceInfo {
        source: "builtin".to_string(),
        revision: bundle.revision.clone(),
        manifest_updated_at: bundle.updated_at.clone(),
        fetched_at: None,
        source_url: Some(default_recommended_task_routing_url()),
        notes: bundle.notes.clone(),
    };
    ActiveRecommendedBundle {
        bundle,
        source_info,
    }
}

fn load_persisted_recommended_bundle(home_dir: &Path) -> Option<ActiveRecommendedBundle> {
    let path = home_dir.join(TASK_ROUTING_RECOMMENDED_FILE);
    let raw = std::fs::read_to_string(path).ok()?;
    let parsed: PersistedRecommendedRoutingFile = serde_json::from_str(&raw).ok()?;
    parsed.bundle.validate().ok()?;
    Some(ActiveRecommendedBundle {
        bundle: parsed.bundle,
        source_info: parsed.source_info,
    })
}

fn save_recommended_bundle_atomic(
    home_dir: &Path,
    active: &ActiveRecommendedBundle,
) -> std::io::Result<()> {
    std::fs::create_dir_all(home_dir)?;
    let payload = serde_json::to_string_pretty(&PersistedRecommendedRoutingFile {
        bundle: active.bundle.clone(),
        source_info: active.source_info.clone(),
    })
    .map_err(std::io::Error::other)?;
    let target = home_dir.join(TASK_ROUTING_RECOMMENDED_FILE);
    let tmp = home_dir.join(format!(
        ".task_routing_recommended.json.tmp.{}",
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

/// Daemon manager owning persistent [`TaskRoutingPolicy`], active recommended baseline, and routing resolution.
pub struct TaskRouterManager {
    home_dir: PathBuf,
    policy: Arc<RwLock<TaskRoutingPolicy>>,
    recommended: Arc<RwLock<ActiveRecommendedBundle>>,
}

impl TaskRouterManager {
    /// Load `$ORBIT_HOME/task_routing.json` and `$ORBIT_HOME/task_routing_recommended.json` if present,
    /// or synthesize zero-config 10-role defaults from the bundled manifest.
    pub fn open(home_dir: &Path) -> Arc<Self> {
        let active_rec = load_persisted_recommended_bundle(home_dir)
            .unwrap_or_else(builtin_active_recommended_bundle);
        let loaded = load_task_routing_policy(home_dir).unwrap_or_else(|| {
            let mut p = TaskRoutingPolicy::default_for_10_roles();
            p.role_rules = TaskRole::canonical_all()
                .iter()
                .cloned()
                .map(|r| active_rec.bundle.role_rule_for(r))
                .collect();
            p
        });
        let normalized = normalize_policy_with_bundle(loaded, &active_rec.bundle);
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            policy: Arc::new(RwLock::new(normalized)),
            recommended: Arc::new(RwLock::new(active_rec)),
        })
    }

    pub async fn get_policy(&self) -> TaskRoutingPolicy {
        self.policy.read().await.clone()
    }

    pub async fn recommended_source_info(&self) -> RecommendedRoutingSourceInfo {
        self.recommended.read().await.source_info.clone()
    }

    pub async fn update_policy(
        &self,
        policy: TaskRoutingPolicy,
    ) -> std::io::Result<TaskRoutingPolicy> {
        let bundle = self.recommended.read().await.bundle.clone();
        let normalized = normalize_policy_with_bundle(policy, &bundle);
        save_task_routing_policy_atomic(&self.home_dir, &normalized)?;
        *self.policy.write().await = normalized.clone();
        Ok(normalized)
    }

    /// Apply an already-validated recommended routing bundle, persist it atomically (`0o600`),
    /// and update canonical role rules (preserving explicit custom overrides unless
    /// `reset_custom_overrides` is `true`).
    pub async fn apply_recommended_bundle(
        &self,
        bundle: RecommendedTaskRoutingBundle,
        source: &str,
        source_url: Option<String>,
        fetched_at: Option<String>,
        reset_custom_overrides: bool,
    ) -> Result<(TaskRoutingPolicy, RecommendedRoutingSourceInfo), String> {
        bundle.validate()?;
        let source_info = RecommendedRoutingSourceInfo {
            source: source.to_string(),
            revision: bundle.revision.clone(),
            manifest_updated_at: bundle.updated_at.clone(),
            fetched_at,
            source_url,
            notes: bundle.notes.clone(),
        };
        let active = ActiveRecommendedBundle {
            bundle: bundle.clone(),
            source_info: source_info.clone(),
        };
        save_recommended_bundle_atomic(&self.home_dir, &active)
            .map_err(|e| format!("Failed to persist recommended routing config: {e}"))?;

        let updated_policy = {
            let current = self.policy.read().await.clone();
            merge_policy_with_recommended_bundle(current, &bundle, reset_custom_overrides)
        };
        save_task_routing_policy_atomic(&self.home_dir, &updated_policy)
            .map_err(|e| format!("Failed to persist updated task routing policy: {e}"))?;

        *self.recommended.write().await = active;
        *self.policy.write().await = updated_policy.clone();
        Ok((updated_policy, source_info))
    }

    /// Fetch the latest recommended 10-role routing configuration from GitHub Raw (or an explicit
    /// HTTPS manifest URL), validate it, persist it atomically, and apply it to the host's routing policy.
    pub async fn refresh_recommended_from_remote(
        &self,
        source_url: Option<String>,
        reset_custom_overrides: bool,
    ) -> Result<(TaskRoutingPolicy, RecommendedRoutingSourceInfo), String> {
        let effective_url = resolve_recommended_routing_url(source_url.as_deref());
        let parsed_url = orbit_providers::validate_remote_registry_url(&effective_url)?;
        let client = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(15))
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("orbit-daemon/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| format!("Failed to construct HTTP client: {e}"))?;

        let resp = client
            .get(parsed_url)
            .send()
            .await
            .map_err(|e| format!("Failed to fetch recommended routing manifest: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!(
                "Recommended routing manifest returned HTTP {}",
                resp.status()
            ));
        }
        if let Some(len) = resp.content_length()
            && len as usize > MAX_RECOMMENDED_ROUTING_BYTES
        {
            return Err(format!(
                "Recommended routing manifest exceeds {} KiB limit",
                MAX_RECOMMENDED_ROUTING_BYTES / 1024
            ));
        }
        let body = resp
            .bytes()
            .await
            .map_err(|e| format!("Failed reading recommended routing manifest body: {e}"))?;
        if body.len() > MAX_RECOMMENDED_ROUTING_BYTES {
            return Err(format!(
                "Recommended routing manifest exceeds {} KiB limit",
                MAX_RECOMMENDED_ROUTING_BYTES / 1024
            ));
        }
        let bundle: RecommendedTaskRoutingBundle = serde_json::from_slice(&body)
            .map_err(|e| format!("Invalid recommended routing JSON manifest: {e}"))?;
        bundle.validate()?;

        let fetched_at = chrono::Utc::now().to_rfc3339();
        self.apply_recommended_bundle(
            bundle,
            "remote",
            Some(effective_url),
            Some(fetched_at),
            reset_custom_overrides,
        )
        .await
    }

    /// Resolve a routing decision using current persisted policy, active recommended baseline, and live state.
    pub async fn resolve_route(&self, input: &RoutingResolutionInput<'_>) -> TaskRouteDecision {
        let policy = self.policy.read().await.clone();
        let bundle = self.recommended.read().await.bundle.clone();
        resolve_task_route_with_policy_and_bundle(&policy, &bundle, input)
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
        let bundle = self.recommended.read().await.bundle.clone();
        compute_effective_route_table_with_bundle(
            &policy,
            &bundle,
            readiness,
            catalogs,
            quotas,
            account_slots,
            workspace_cwd,
        )
    }
}

pub fn resolve_recommended_routing_url(explicit_url: Option<&str>) -> String {
    if let Some(raw) = explicit_url.map(str::trim).filter(|s| !s.is_empty()) {
        return raw.to_string();
    }
    if let Ok(env_url) = std::env::var("ORBIT_RECOMMENDED_ROUTING_URL") {
        let trimmed = env_url.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    default_recommended_task_routing_url()
}

fn merge_policy_with_recommended_bundle(
    mut policy: TaskRoutingPolicy,
    bundle: &RecommendedTaskRoutingBundle,
    reset_custom_overrides: bool,
) -> TaskRoutingPolicy {
    let preserved_custom: Vec<TaskRoleRule> = policy
        .role_rules
        .iter()
        .filter(|r| r.role.canonical_slug().is_none())
        .cloned()
        .collect();

    if reset_custom_overrides {
        policy.enabled = true;
        policy.preset = TaskRoutingPreset::AutoZeroConfig;
        policy.orchestrator_model = None;
        policy.executor_model = None;
        let mut rebuilt: Vec<TaskRoleRule> = TaskRole::canonical_all()
            .iter()
            .cloned()
            .map(|canonical| bundle.role_rule_for(canonical))
            .collect();
        rebuilt.extend(preserved_custom);
        policy.role_rules = rebuilt;
        return normalize_policy_with_bundle(policy, bundle);
    }

    let existing_canonical: HashMap<String, TaskRoleRule> = policy
        .role_rules
        .iter()
        .filter(|r| r.role.canonical_slug().is_some())
        .map(|r| (r.role.slug(), r.clone()))
        .collect();

    let mut rebuilt: Vec<TaskRoleRule> = Vec::with_capacity(10 + preserved_custom.len());
    for canonical in TaskRole::canonical_all() {
        let slug = canonical.slug();
        if let Some(prev) = existing_canonical.get(&slug) {
            if has_explicit_per_role_override(&policy, prev) {
                rebuilt.push(prev.clone());
                continue;
            }
            let mut next = bundle.role_rule_for(canonical.clone());
            next.enabled = prev.enabled;
            rebuilt.push(next);
        } else {
            rebuilt.push(bundle.role_rule_for(canonical.clone()));
        }
    }
    rebuilt.extend(preserved_custom);
    policy.role_rules = rebuilt;
    normalize_policy_with_bundle(policy, bundle)
}

fn sanitize_model_route_override(ov: &mut Option<ModelRouteOverride>) {
    if let Some(inner) = ov {
        inner.model = inner
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
    }
}

fn normalize_policy_with_bundle(
    mut policy: TaskRoutingPolicy,
    bundle: &RecommendedTaskRoutingBundle,
) -> TaskRoutingPolicy {
    sanitize_model_route_override(&mut policy.orchestrator_model);
    sanitize_model_route_override(&mut policy.executor_model);
    let needs_v2_defaults_migration = policy.version < CURRENT_TASK_ROUTING_POLICY_VERSION
        && policy.preset != TaskRoutingPreset::Custom;
    if policy.version < CURRENT_TASK_ROUTING_POLICY_VERSION {
        policy.version = CURRENT_TASK_ROUTING_POLICY_VERSION;
    }

    if needs_v2_defaults_migration {
        let prior_enabled: HashMap<String, bool> = policy
            .role_rules
            .iter()
            .filter(|r| r.role.canonical_slug().is_some())
            .map(|r| (r.role.slug(), r.enabled))
            .collect();
        let preserved_custom: Vec<TaskRoleRule> = policy
            .role_rules
            .into_iter()
            .filter(|r| r.role.canonical_slug().is_none())
            .collect();
        let mut rebuilt: Vec<TaskRoleRule> = TaskRole::canonical_all()
            .iter()
            .cloned()
            .map(|canonical| {
                let slug = canonical.slug();
                let mut rule = bundle.role_rule_for(canonical);
                if let Some(&enabled) = prior_enabled.get(&slug) {
                    rule.enabled = enabled;
                }
                rule
            })
            .collect();
        rebuilt.extend(preserved_custom);
        policy.role_rules = rebuilt;
    } else {
        let mut existing: HashSet<String> =
            policy.role_rules.iter().map(|r| r.role.slug()).collect();
        for canonical in TaskRole::canonical_all() {
            if !existing.contains(&canonical.slug()) {
                existing.insert(canonical.slug());
                policy
                    .role_rules
                    .push(bundle.role_rule_for(canonical.clone()));
            }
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
        ProviderKind::Dsh => "deepseek",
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
                "breakthrough",
                "hard problem",
                "deeply stuck",
                "发散探索",
                "前沿探索",
                "头脑风暴",
                "脑暴",
                "多方案博弈",
                "发散",
                "超难",
                "疑难突破",
                "场景突破",
                "攻坚",
                "硬骨头",
                "卡壳突破",
                "突破瓶颈",
            ],
            medium: &[
                "brainstorming",
                "alternatives",
                "tradeoff",
                "trade-off",
                "unconventional",
                "break through",
                "stuck on",
                "novel approach",
                "多路径",
                "开放式探讨",
                "尝试不同方向",
                "突破",
                "棘手",
                "卡住了",
                "另辟蹊径",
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
        let best_ready = matching_slots.iter().filter(|s| s.ready).min_by(|a, b| {
            a.is_standby.cmp(&b.is_standby).then_with(|| {
                match (a.preference_rank, b.preference_rank) {
                    (Some(ra), Some(rb)) => ra.cmp(&rb),
                    (Some(_), None) => std::cmp::Ordering::Less,
                    (None, Some(_)) => std::cmp::Ordering::Greater,
                    (None, None) => {
                        let rem_a = a.remaining_percent.unwrap_or(50.0);
                        let rem_b = b.remaining_percent.unwrap_or(50.0);
                        rem_b
                            .total_cmp(&rem_a)
                            .then_with(|| b.is_default.cmp(&a.is_default))
                    }
                }
            })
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
    let known_best_remaining =
        orbit_protocol::quota_snapshot_pool_remaining_for_model(q, None, false);
    let exhausted = known_best_remaining.is_some_and(|r| r <= 0.01);
    (known_best_remaining, exhausted, None)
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

fn is_orchestrator_model(spec: &ProviderModelSpec) -> bool {
    spec.id.to_ascii_lowercase().contains("orchestrator")
        || spec.label.to_ascii_lowercase().contains("orchestrator")
}

fn find_matching_catalog_model<F>(
    models: &[ProviderModelSpec],
    patterns: &[&str],
    predicate: F,
) -> Option<String>
where
    F: Fn(&ProviderModelSpec) -> bool,
{
    for pat in patterns {
        if let Some(found) = models.iter().find(|m| {
            predicate(m)
                && (m.id.to_ascii_lowercase().contains(pat)
                    || m.label.to_ascii_lowercase().contains(pat))
        }) {
            return Some(found.id.clone());
        }
    }
    None
}

/// Select an intra-provider model tier when a provider exposes multiple catalog models;
/// returns `None` (100% transparent passthrough) if the provider exposes <= 1 models.
pub fn pick_intra_provider_model(
    role: &TaskRole,
    provider: ProviderKind,
    catalogs: &[ProviderModelCatalog],
) -> Option<String> {
    pick_intra_provider_model_for_preset(
        role,
        provider,
        catalogs,
        TaskRoutingPreset::AutoZeroConfig,
    )
}

/// Provider-scoped and preset-aware intra-provider model tier selector using the built-in manifest.
pub fn pick_intra_provider_model_for_preset(
    role: &TaskRole,
    provider: ProviderKind,
    catalogs: &[ProviderModelCatalog],
    preset: TaskRoutingPreset,
) -> Option<String> {
    pick_intra_provider_model_for_preset_with_bundle(role, provider, catalogs, preset, None)
}

fn resolve_bundle_patterns<'a>(
    rankings: &'a RecommendedProviderModelRankings,
    role: &TaskRole,
    provider: ProviderKind,
    preset: TaskRoutingPreset,
) -> Option<&'a [String]> {
    if let Some(explicit) = rankings.role_overrides.get(&role.slug())
        && !explicit.is_empty()
    {
        return Some(explicit.as_slice());
    }
    let slice: &[String] = match provider {
        ProviderKind::Antigravity | ProviderKind::GeminiCli => match (preset, role) {
            (_, TaskRole::Quick) => &rankings.quick,
            (
                TaskRoutingPreset::CostSaver,
                TaskRole::Coding
                | TaskRole::UiDesign
                | TaskRole::Writing
                | TaskRole::Proofread
                | TaskRole::Custom(_),
            ) => &rankings.cost_saver,
            (TaskRoutingPreset::CostSaver, _) => &rankings.cost_saver_deep,
            (TaskRoutingPreset::QualityFirst, _) => &rankings.quality_first,
            _ => &rankings.default,
        },
        ProviderKind::ClaudeCode => match (preset, role) {
            (_, TaskRole::Quick) => &rankings.quick,
            (
                TaskRoutingPreset::CostSaver,
                TaskRole::Architecture | TaskRole::Frontier | TaskRole::Debug,
            ) => &rankings.cost_saver_deep,
            (TaskRoutingPreset::CostSaver, _) => &rankings.cost_saver,
            (TaskRoutingPreset::QualityFirst, _) => &rankings.quality_first,
            (_, TaskRole::Architecture | TaskRole::Frontier | TaskRole::Debug) => &rankings.deep,
            _ => &rankings.default,
        },
        ProviderKind::Codex => match (preset, role) {
            (_, TaskRole::Quick) => &rankings.quick,
            (
                TaskRoutingPreset::CostSaver,
                TaskRole::Debug | TaskRole::QaVerify | TaskRole::Architecture | TaskRole::Frontier,
            ) => &rankings.cost_saver_deep,
            (TaskRoutingPreset::CostSaver, _) => &rankings.cost_saver,
            (TaskRoutingPreset::QualityFirst, _) => &rankings.quality_first,
            _ => &rankings.default,
        },
        _ => match (preset, role) {
            (_, TaskRole::Quick) => &rankings.quick,
            (TaskRoutingPreset::CostSaver, TaskRole::Architecture) => {
                &rankings.cost_saver_architecture
            }
            (TaskRoutingPreset::CostSaver, _) => &rankings.cost_saver,
            (_, TaskRole::Architecture) => &rankings.architecture,
            (
                _,
                TaskRole::Frontier | TaskRole::Research | TaskRole::Writing | TaskRole::UiDesign,
            ) => &rankings.creative,
            _ => &rankings.default,
        },
    };
    if !slice.is_empty() {
        Some(slice)
    } else if !rankings.default.is_empty() {
        Some(rankings.default.as_slice())
    } else {
        None
    }
}

/// Provider-scoped and preset-aware intra-provider model tier selector backed by an optional
/// remote/persisted [`RecommendedTaskRoutingBundle`].
pub fn pick_intra_provider_model_for_preset_with_bundle(
    role: &TaskRole,
    provider: ProviderKind,
    catalogs: &[ProviderModelCatalog],
    preset: TaskRoutingPreset,
    bundle: Option<&RecommendedTaskRoutingBundle>,
) -> Option<String> {
    let catalog = catalogs.iter().find(|c| c.provider == provider)?;
    if catalog.models.len() <= 1 {
        return None;
    }

    let bundle_patterns: Option<Vec<&str>> = bundle.and_then(|b| {
        let rankings = b
            .model_rankings
            .get(provider.slug())
            .or_else(|| {
                matches!(provider, ProviderKind::GeminiCli)
                    .then(|| b.model_rankings.get(ProviderKind::Antigravity.slug()))
                    .flatten()
            })
            .or_else(|| b.model_rankings.get("fallback"))?;
        resolve_bundle_patterns(rankings, role, provider, preset)
            .map(|items| items.iter().map(String::as_str).collect())
    });

    let picked = match provider {
        ProviderKind::Antigravity | ProviderKind::GeminiCli => {
            let static_patterns: &[&str] = match (preset, role) {
                (_, TaskRole::Quick) => &[
                    "hydrogen", "flash", "lite", "mini", "carbon", "argon", "neon", "gemini",
                ],
                (
                    TaskRoutingPreset::CostSaver,
                    TaskRole::Coding
                    | TaskRole::UiDesign
                    | TaskRole::Writing
                    | TaskRole::Proofread
                    | TaskRole::Custom(_),
                ) => &[
                    "carbon", "argon", "hydrogen", "flash", "neon", "pro", "gemini",
                ],
                _ => &[
                    "neon",
                    "gemini-4-pro",
                    "gemini-3.1-pro",
                    "gemini-3-pro",
                    "gemini-2.5-pro",
                    "pro",
                    "carbon",
                    "argon",
                    "gemini",
                ],
            };
            let patterns = bundle_patterns.as_deref().unwrap_or(static_patterns);
            find_matching_catalog_model(&catalog.models, patterns, |m| {
                !is_orchestrator_model(m)
                    && provider_model_family(provider, Some(&m.id)) == "google"
            })
            .or_else(|| {
                find_matching_catalog_model(&catalog.models, patterns, |m| {
                    !is_orchestrator_model(m)
                })
            })
        }
        ProviderKind::ClaudeCode => {
            let static_patterns: &[&str] = match (preset, role) {
                (_, TaskRole::Quick) => &["haiku", "sonnet", "opus"],
                (
                    TaskRoutingPreset::CostSaver,
                    TaskRole::Architecture | TaskRole::Frontier | TaskRole::Debug,
                ) => &["sonnet", "opus", "haiku"],
                (TaskRoutingPreset::CostSaver, _) => &["haiku", "sonnet", "opus"],
                (TaskRoutingPreset::QualityFirst, _) => &["opus", "fable", "sonnet"],
                (_, TaskRole::Architecture | TaskRole::Frontier | TaskRole::Debug) => {
                    &["opus", "fable", "sonnet"]
                }
                _ => &["sonnet", "opus"],
            };
            let patterns = bundle_patterns.as_deref().unwrap_or(static_patterns);
            find_matching_catalog_model(&catalog.models, patterns, |_| true)
        }
        ProviderKind::Codex => {
            let static_patterns: &[&str] = match (preset, role) {
                (_, TaskRole::Quick) => &["luna", "mini", "nano", "sol", "gpt"],
                (
                    TaskRoutingPreset::CostSaver,
                    TaskRole::Debug
                    | TaskRole::QaVerify
                    | TaskRole::Architecture
                    | TaskRole::Frontier,
                ) => &["sol", "astra", "codex", "gpt-6", "gpt-5", "gpt"],
                (TaskRoutingPreset::CostSaver, _) => &["luna", "sol", "mini", "gpt"],
                _ => &["astra", "o3", "gpt-6", "gpt-5", "codex", "sol", "gpt"],
            };
            let patterns = bundle_patterns.as_deref().unwrap_or(static_patterns);
            find_matching_catalog_model(&catalog.models, patterns, |_| true)
        }
        _ => {
            let static_patterns: &[&str] = match (preset, role) {
                (_, TaskRole::Quick) => &[
                    "hydrogen", "flash", "haiku", "luna", "mini", "lite", "nano", "fast",
                ],
                (TaskRoutingPreset::CostSaver, TaskRole::Architecture) => {
                    &["sonnet", "carbon", "opus", "neon", "gemini", "pro", "gpt"]
                }
                (TaskRoutingPreset::CostSaver, _) => &[
                    "carbon", "sonnet", "sol", "flash", "haiku", "luna", "mini", "gemini", "gpt",
                ],
                (_, TaskRole::Architecture) => {
                    &["opus", "neon", "gemini", "sonnet", "pro", "astra", "gpt"]
                }
                (
                    _,
                    TaskRole::Frontier
                    | TaskRole::Research
                    | TaskRole::Writing
                    | TaskRole::UiDesign,
                ) => &["neon", "gemini", "opus", "sonnet", "pro", "astra", "gpt"],
                _ => &[
                    "astra", "codex", "gpt-6", "gpt-5", "gpt", "sonnet", "neon", "gemini", "opus",
                ],
            };
            let patterns = bundle_patterns.as_deref().unwrap_or(static_patterns);
            find_matching_catalog_model(&catalog.models, patterns, |m| !is_orchestrator_model(m))
                .or_else(|| find_matching_catalog_model(&catalog.models, patterns, |_| true))
        }
    };

    picked
        .or_else(|| {
            catalog
                .configured_default_model
                .clone()
                .filter(|id| !id.to_ascii_lowercase().contains("orchestrator"))
        })
        .or_else(|| {
            catalog
                .models
                .iter()
                .find(|m| m.is_default && !is_orchestrator_model(m))
                .map(|m| m.id.clone())
        })
        .or_else(|| {
            catalog
                .models
                .iter()
                .find(|m| !is_orchestrator_model(m))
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

fn has_explicit_per_role_override(policy: &TaskRoutingPolicy, rule: &TaskRoleRule) -> bool {
    policy.preset == TaskRoutingPreset::Custom
        && (!rule.preferred_models.is_empty() || rule.preferred_providers.len() == 1)
}

fn preferred_model_applies_to_candidate(
    rule: &TaskRoleRule,
    candidate_provider: ProviderKind,
    catalogs: &[ProviderModelCatalog],
) -> Option<String> {
    let preferred = rule
        .preferred_models
        .first()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())?;
    if !rule.preferred_providers.is_empty() {
        return rule
            .preferred_providers
            .contains(&candidate_provider)
            .then(|| preferred.to_string());
    }
    if let Some(cat) = catalogs.iter().find(|c| c.provider == candidate_provider)
        && !cat.models.is_empty()
    {
        let lower = preferred.to_ascii_lowercase();
        if cat.models.iter().any(|m| {
            let ml = m.id.to_ascii_lowercase();
            ml == lower || lower.starts_with(&format!("{ml}-"))
        }) {
            return Some(preferred.to_string());
        }
        return None;
    }
    let cand_family = provider_model_family(candidate_provider, None);
    let model_family = provider_model_family(candidate_provider, Some(preferred));
    (cand_family == model_family).then(|| preferred.to_string())
}

fn apply_preset_override(
    preset: TaskRoutingPreset,
    role: &TaskRole,
    effort: ReasoningEffort,
) -> ReasoningEffort {
    match preset {
        TaskRoutingPreset::CostSaver => match role {
            TaskRole::Architecture | TaskRole::Debug | TaskRole::Frontier => {
                ReasoningEffort::Medium
            }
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
    resolve_task_route_with_policy_and_bundle_opt(policy, None, input)
}

pub fn resolve_task_route_with_policy_and_bundle(
    policy: &TaskRoutingPolicy,
    bundle: &RecommendedTaskRoutingBundle,
    input: &RoutingResolutionInput<'_>,
) -> TaskRouteDecision {
    resolve_task_route_with_policy_and_bundle_opt(policy, Some(bundle), input)
}

fn resolve_task_route_with_policy_and_bundle_opt(
    policy: &TaskRoutingPolicy,
    bundle: Option<&RecommendedTaskRoutingBundle>,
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
            blocked_reason: None,
            reason: TaskRouteReason::FallbackUnknownRole,
            reason_detail: "Unknown custom task role smoothly fell back to parent channel"
                .to_string(),
            classifier_confidence: confidence,
        };
    }

    let rule = custom_rule.cloned().unwrap_or_else(|| {
        bundle
            .map(|b| b.role_rule_for(role.clone()))
            .unwrap_or_else(|| TaskRoleRule::default_for(role.clone()))
    });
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
        let model = input.explicit_model.map(ToOwned::to_owned).or_else(|| {
            pick_intra_provider_model_for_preset_with_bundle(
                &role,
                provider,
                input.catalogs,
                policy.preset,
                bundle,
            )
        });
        let slot_id = ready_candidates
            .iter()
            .find(|c| c.provider == provider)
            .and_then(|c| c.best_slot_id.clone())
            .or_else(|| input.parent_slot_id.map(ToOwned::to_owned));
        let family = provider_model_family(provider, model.as_deref());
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
            blocked_reason: None,
            reason: TaskRouteReason::ExplicitOverride,
            reason_detail: format!("Explicit provider override `{}` applied", provider.slug()),
            classifier_confidence: confidence,
        };
    }

    // 2. Project pin check (`StrictPin` vs `SoftPin`).
    if let Some(pin) = find_matching_project_pin(&policy.project_pins, input.workspace_cwd, &role) {
        if let Some(cand) = ready_candidates.iter().find(|c| c.provider == pin.provider) {
            let model = pin.model.clone().or_else(|| {
                pick_intra_provider_model_for_preset_with_bundle(
                    &role,
                    pin.provider,
                    input.catalogs,
                    policy.preset,
                    bundle,
                )
            });
            let slot_id = pin
                .account_slot_id
                .clone()
                .or_else(|| cand.best_slot_id.clone());
            let family = provider_model_family(pin.provider, model.as_deref());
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

    // Ordered candidates: rule preference first (falling back to built-in role defaults when
    // empty, e.g. after returning a role to Auto in custom mode), then remaining ready candidates.
    let default_preferred_providers;
    let effective_preferred_providers: &[ProviderKind] = if rule.preferred_providers.is_empty() {
        default_preferred_providers = bundle
            .map(|b| b.role_rule_for(role.clone()).preferred_providers)
            .unwrap_or_else(|| TaskRoleRule::default_for(role.clone()).preferred_providers);
        &default_preferred_providers
    } else {
        &rule.preferred_providers
    };

    let mut ordered: Vec<&ReadyProviderCandidate> = Vec::new();
    for pref in effective_preferred_providers {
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

    let resolve_candidate_model_and_family = |cand: &ReadyProviderCandidate,
                                              allow_preferred_model: bool|
     -> (Option<String>, &'static str) {
        let model = if allow_preferred_model {
            preferred_model_applies_to_candidate(&rule, cand.provider, input.catalogs)
        } else {
            None
        }
        .or_else(|| {
            pick_intra_provider_model_for_preset_with_bundle(
                &role,
                cand.provider,
                input.catalogs,
                policy.preset,
                bundle,
            )
        });
        let family = provider_model_family(cand.provider, model.as_deref());
        (model, family)
    };

    let tier_override = match role.tier() {
        TaskRoutingTier::Orchestrator => policy.orchestrator_model.as_ref(),
        TaskRoutingTier::Executor => policy.executor_model.as_ref(),
    };
    let tier_override_candidate = if !has_explicit_per_role_override(policy, &rule) {
        tier_override.and_then(|ov| {
            ready_candidates
                .iter()
                .find(|c| c.provider == ov.provider)
                .map(|cand| (ov, cand))
        })
    } else {
        None
    };

    // Priority order when resolving the active target:
    // 1) Explicit per-role custom override (`preferred_providers`/`preferred_models`)
    // 2) Tier-level Orchestrator / Executor override when its provider is ready
    // 3) Distinct-family selection on QA / Proofread, or top ordered candidate.
    let (selected, selected_model, selected_family, effective_effort) =
        if let Some((ov, cand)) = tier_override_candidate {
            let model = ov
                .model
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .or_else(|| {
                    pick_intra_provider_model_for_preset_with_bundle(
                        &role,
                        cand.provider,
                        input.catalogs,
                        policy.preset,
                        bundle,
                    )
                });
            let family = provider_model_family(cand.provider, model.as_deref());
            let effort = input
                .explicit_effort
                .or(ov.effort)
                .unwrap_or(resolved_effort);
            (cand, model, family, effort)
        } else if rule.prefer_distinct_family
            && let Some(pf) = parent_family
            && let Some((cand, model, family)) = ordered.iter().copied().find_map(|c| {
                let (model, family) = resolve_candidate_model_and_family(c, true);
                (family != pf).then_some((c, model, family))
            })
        {
            (cand, model, family, resolved_effort)
        } else {
            let cand = ordered[0];
            let (model, family) = resolve_candidate_model_and_family(cand, true);
            (cand, model, family, resolved_effort)
        };

    // Build fan-out targets (`frontier` defaults to 2 distinct resolved model families when available).
    let mut fan_out_targets = Vec::new();
    let target_fan = rule.fan_out.clamp(1, 3) as usize;
    if target_fan > 1 && ordered.len() >= 2 {
        let mut used_families = HashSet::new();
        used_families.insert(selected_family);
        fan_out_targets.push(TaskRouteTarget {
            provider: selected.provider,
            model: selected_model.clone(),
            effort: effective_effort,
            mode: resolved_mode.clone(),
            account_slot_id: selected.best_slot_id.clone(),
            model_family: selected_family.to_string(),
        });
        for cand in &ordered {
            if fan_out_targets.len() >= target_fan {
                break;
            }
            if cand.provider == selected.provider {
                continue;
            }
            let (model, actual_family) = resolve_candidate_model_and_family(cand, false);
            if used_families.insert(actual_family) {
                fan_out_targets.push(TaskRouteTarget {
                    provider: cand.provider,
                    model,
                    effort: resolved_effort,
                    mode: resolved_mode.clone(),
                    account_slot_id: cand.best_slot_id.clone(),
                    model_family: actual_family.to_string(),
                });
            }
        }
    }
    if fan_out_targets.is_empty() {
        fan_out_targets.push(TaskRouteTarget {
            provider: selected.provider,
            model: selected_model.clone(),
            effort: effective_effort,
            mode: resolved_mode.clone(),
            account_slot_id: selected.best_slot_id.clone(),
            model_family: selected_family.to_string(),
        });
    }

    let reason = if soft_pin_degraded {
        TaskRouteReason::SoftPinDegraded
    } else if tier_override_candidate.is_some() {
        TaskRouteReason::ExplicitOverride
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
        TaskRouteReason::ExplicitOverride => format!(
            "Applied tier override for {} to `{}` ({})",
            role.slug(),
            selected.provider.slug(),
            selected_model.as_deref().unwrap_or("default")
        ),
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
        resolved_effort: Some(effective_effort),
        resolved_mode: Some(resolved_mode),
        resolved_account_slot_id: selected.best_slot_id.clone(),
        fan_out_targets,
        blocked_reason: None,
        reason,
        reason_detail,
        classifier_confidence: confidence,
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
    compute_effective_route_table_with_bundle_opt(
        policy,
        None,
        readiness,
        catalogs,
        quotas,
        account_slots,
        workspace_cwd,
    )
}

pub fn compute_effective_route_table_with_bundle(
    policy: &TaskRoutingPolicy,
    bundle: &RecommendedTaskRoutingBundle,
    readiness: &[ProviderReadinessInfo],
    catalogs: &[ProviderModelCatalog],
    quotas: &[ProviderQuotaSnapshot],
    account_slots: &[RoutingSlotAvailability],
    workspace_cwd: Option<&str>,
) -> (Vec<EffectiveTaskRouteView>, usize, usize) {
    compute_effective_route_table_with_bundle_opt(
        policy,
        Some(bundle),
        readiness,
        catalogs,
        quotas,
        account_slots,
        workspace_cwd,
    )
}

fn compute_effective_route_table_with_bundle_opt(
    policy: &TaskRoutingPolicy,
    bundle: Option<&RecommendedTaskRoutingBundle>,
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
        let decision = resolve_task_route_with_policy_and_bundle_opt(
            policy,
            bundle,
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

        // Layer 1 QA role falls back cleanly to same family when only 1 account exists.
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
        assert_eq!(single_qa.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(single_qa.reason, TaskRouteReason::FallbackSameFamily);

        // Layer 2: Multi-account pick picks spare slot with highest remaining %
        let slots = vec![
            RoutingSlotAvailability {
                slot_id: "slot_1".into(),
                provider: ProviderKind::Codex,
                label: "Primary".into(),
                remaining_percent: Some(0.0),
                ready: false,
                is_default: true,
                is_standby: false,
                preference_rank: None,
            },
            RoutingSlotAvailability {
                slot_id: "slot_2".into(),
                provider: ProviderKind::Codex,
                label: "Spare".into(),
                remaining_percent: Some(88.0),
                ready: true,
                is_default: false,
                is_standby: false,
                preference_rank: Some(0),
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
            status: None,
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

    #[test]
    fn v2_defaults_route_gemini_neon_opus_and_gpt_by_strength_without_catalog_hijack() {
        let policy = TaskRoutingPolicy::default_for_10_roles();
        let ready = vec![
            make_ready(ProviderKind::ClaudeCode, true),
            make_ready(ProviderKind::Codex, true),
            make_ready(ProviderKind::Antigravity, true),
            make_ready(ProviderKind::Pi, true),
        ];
        let catalogs = vec![
            make_catalog(
                ProviderKind::ClaudeCode,
                &[
                    "claude-opus-5-5",
                    "claude-fable-5-1",
                    "claude-sonnet-4-6",
                    "claude-haiku-4-5",
                ],
            ),
            make_catalog(
                ProviderKind::Codex,
                &[
                    "gpt-6.2-sol",
                    "gpt-6.2-astra",
                    "gpt-6.1-terra",
                    "gpt-6-luna",
                ],
            ),
            make_catalog(
                ProviderKind::Antigravity,
                &[
                    "gemini-pro-orchestrator-neon",
                    "gemini-4-neon",
                    "gemini-4-carbon",
                    "gemini-4-hydrogen",
                    "claude-opus-5-5",
                    "claude-sonnet-5-5",
                ],
            ),
            make_catalog(
                ProviderKind::Pi,
                &["default", "anthropic/claude-sonnet-4-5", "openai/gpt-5"],
            ),
        ];

        let resolve = |role: TaskRole,
                       parent: Option<ProviderKind>,
                       parent_model: Option<&str>,
                       quotas: &[ProviderQuotaSnapshot]| {
            resolve_task_route_with_policy(
                &policy,
                &RoutingResolutionInput {
                    prompt: "",
                    explicit_role: Some(role),
                    workspace_cwd: None,
                    explicit_provider: None,
                    explicit_model: None,
                    explicit_effort: None,
                    explicit_mode: None,
                    parent_provider: parent,
                    parent_model,
                    parent_slot_id: None,
                    readiness: &ready,
                    catalogs: &catalogs,
                    quotas,
                    account_slots: &[],
                },
            )
        };

        // Architecture: Opus first; if ClaudeCode is exhausted, fall back to Gemini Neon (NOT Codex).
        let arch = resolve(TaskRole::Architecture, Some(ProviderKind::Codex), None, &[]);
        assert_eq!(arch.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(arch.resolved_model.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(arch.resolved_effort, Some(ReasoningEffort::High));

        let exhausted_claude = vec![ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: None,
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
        let arch_fallback = resolve(
            TaskRole::Architecture,
            Some(ProviderKind::ClaudeCode),
            None,
            &exhausted_claude,
        );
        assert_eq!(
            arch_fallback.resolved_provider,
            Some(ProviderKind::Antigravity)
        );
        assert_eq!(
            arch_fallback.resolved_model.as_deref(),
            Some("gemini-4-neon")
        );

        // Frontier: Gemini Neon leads + 2x fan-out pairs Google (gemini-4-neon) + Anthropic (claude-opus-5-5).
        let frontier = resolve(TaskRole::Frontier, Some(ProviderKind::Codex), None, &[]);
        assert_eq!(frontier.resolved_provider, Some(ProviderKind::Antigravity));
        assert_eq!(frontier.resolved_model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(frontier.resolved_effort, Some(ReasoningEffort::High));
        assert_eq!(frontier.fan_out_targets.len(), 2);
        assert_eq!(
            frontier.fan_out_targets[0].provider,
            ProviderKind::Antigravity
        );
        assert_eq!(
            frontier.fan_out_targets[0].model.as_deref(),
            Some("gemini-4-neon")
        );
        assert_eq!(frontier.fan_out_targets[0].model_family, "google");
        assert_eq!(
            frontier.fan_out_targets[1].provider,
            ProviderKind::ClaudeCode
        );
        assert_eq!(
            frontier.fan_out_targets[1].model.as_deref(),
            Some("claude-opus-5-5")
        );
        assert_eq!(frontier.fan_out_targets[1].model_family, "anthropic");

        // Research, Writing, UI Design: all resolve to native gemini-4-neon (never claude-sonnet/haiku/orchestrator).
        let research = resolve(
            TaskRole::Research,
            Some(ProviderKind::ClaudeCode),
            None,
            &[],
        );
        assert_eq!(research.resolved_provider, Some(ProviderKind::Antigravity));
        assert_eq!(research.resolved_model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(research.resolved_effort, Some(ReasoningEffort::High));

        let writing = resolve(TaskRole::Writing, Some(ProviderKind::ClaudeCode), None, &[]);
        assert_eq!(writing.resolved_provider, Some(ProviderKind::Antigravity));
        assert_eq!(writing.resolved_model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(writing.resolved_effort, Some(ReasoningEffort::Medium));

        let ui = resolve(
            TaskRole::UiDesign,
            Some(ProviderKind::ClaudeCode),
            None,
            &[],
        );
        assert_eq!(ui.resolved_provider, Some(ProviderKind::Antigravity));
        assert_eq!(ui.resolved_model.as_deref(), Some("gemini-4-neon"));

        // Coding & Debug: rigorous GPT-6.2 Astra on Codex; Debug falls back to Gemini Neon before Claude.
        let coding = resolve(TaskRole::Coding, Some(ProviderKind::ClaudeCode), None, &[]);
        assert_eq!(coding.resolved_provider, Some(ProviderKind::Codex));
        assert_eq!(coding.resolved_model.as_deref(), Some("gpt-6.2-astra"));
        assert_eq!(coding.resolved_effort, Some(ReasoningEffort::Medium));

        let debug = resolve(TaskRole::Debug, Some(ProviderKind::ClaudeCode), None, &[]);
        assert_eq!(debug.resolved_provider, Some(ProviderKind::Codex));
        assert_eq!(debug.resolved_model.as_deref(), Some("gpt-6.2-astra"));
        assert_eq!(debug.resolved_effort, Some(ReasoningEffort::High));

        // QA Verify: rigorous GPT when Claude/Gemini implemented; switches to Gemini Neon when Codex implemented.
        let qa_after_claude = resolve(
            TaskRole::QaVerify,
            Some(ProviderKind::ClaudeCode),
            Some("claude-opus-5-5"),
            &[],
        );
        assert_eq!(qa_after_claude.resolved_provider, Some(ProviderKind::Codex));
        assert_eq!(
            qa_after_claude.resolved_model.as_deref(),
            Some("gpt-6.2-astra")
        );
        assert_eq!(
            qa_after_claude.reason,
            TaskRouteReason::DistinctFamilySelected
        );

        let qa_after_codex = resolve(
            TaskRole::QaVerify,
            Some(ProviderKind::Codex),
            Some("gpt-6.2-astra"),
            &[],
        );
        assert_eq!(
            qa_after_codex.resolved_provider,
            Some(ProviderKind::Antigravity)
        );
        assert_eq!(
            qa_after_codex.resolved_model.as_deref(),
            Some("gemini-4-neon")
        );
        assert_eq!(
            qa_after_codex.reason,
            TaskRouteReason::DistinctFamilySelected
        );

        // Proofread: rigorous GPT when Gemini Neon authored the doc; switches to Gemini Neon when Codex authored it.
        let proofread_after_neon = resolve(
            TaskRole::Proofread,
            Some(ProviderKind::Antigravity),
            Some("gemini-4-neon"),
            &[],
        );
        assert_eq!(
            proofread_after_neon.resolved_provider,
            Some(ProviderKind::Codex)
        );
        assert_eq!(
            proofread_after_neon.resolved_model.as_deref(),
            Some("gpt-6.2-astra")
        );

        let proofread_after_codex = resolve(
            TaskRole::Proofread,
            Some(ProviderKind::Codex),
            Some("gpt-6.2-astra"),
            &[],
        );
        assert_eq!(
            proofread_after_codex.resolved_provider,
            Some(ProviderKind::Antigravity)
        );
        assert_eq!(
            proofread_after_codex.resolved_model.as_deref(),
            Some("gemini-4-neon")
        );

        // Quick: cheap fast tier (`claude-haiku-4-5`, falling back to `gemini-4-hydrogen`).
        let quick = resolve(TaskRole::Quick, Some(ProviderKind::Codex), None, &[]);
        assert_eq!(quick.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(quick.resolved_model.as_deref(), Some("claude-haiku-4-5"));
        assert_eq!(quick.resolved_effort, Some(ReasoningEffort::Low));

        let quick_fallback = resolve(
            TaskRole::Quick,
            Some(ProviderKind::Codex),
            None,
            &exhausted_claude,
        );
        assert_eq!(
            quick_fallback.resolved_provider,
            Some(ProviderKind::Antigravity)
        );
        assert_eq!(
            quick_fallback.resolved_model.as_deref(),
            Some("gemini-4-hydrogen")
        );
    }

    #[test]
    fn empty_preferred_providers_falls_back_to_role_defaults_and_presets_tune_model_tiers() {
        let ready = vec![
            make_ready(ProviderKind::ClaudeCode, true),
            make_ready(ProviderKind::Codex, true),
            make_ready(ProviderKind::Antigravity, true),
        ];
        let catalogs = vec![
            make_catalog(
                ProviderKind::ClaudeCode,
                &["claude-opus-5-5", "claude-sonnet-4-6", "claude-haiku-4-5"],
            ),
            make_catalog(
                ProviderKind::Codex,
                &["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-luna"],
            ),
            make_catalog(
                ProviderKind::Antigravity,
                &["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen"],
            ),
        ];

        // Custom rule returned to `__auto__` (`preferred_providers: []`) uses built-in role order,
        // not raw readiness index 0 (`ClaudeCode`).
        let mut auto_cleared = TaskRoutingPolicy::default_for_10_roles();
        auto_cleared.preset = TaskRoutingPreset::Custom;
        if let Some(w) = auto_cleared
            .role_rules
            .iter_mut()
            .find(|r| r.role == TaskRole::Writing)
        {
            w.preferred_providers.clear();
        }
        let writing_auto = resolve_task_route_with_policy(
            &auto_cleared,
            &RoutingResolutionInput {
                prompt: "",
                explicit_role: Some(TaskRole::Writing),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: Some(ProviderKind::ClaudeCode),
                parent_model: None,
                parent_slot_id: None,
                readiness: &ready,
                catalogs: &catalogs,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(
            writing_auto.resolved_provider,
            Some(ProviderKind::Antigravity)
        );
        assert_eq!(
            writing_auto.resolved_model.as_deref(),
            Some("gemini-4-neon")
        );

        // CostSaver downgrades non-heavy model tiers (e.g. Writing -> gemini-4-carbon, Debug -> gpt-6.2-sol).
        let mut cost_saver = TaskRoutingPolicy::default_for_10_roles();
        cost_saver.preset = TaskRoutingPreset::CostSaver;
        let cheap_writing = resolve_task_route_with_policy(
            &cost_saver,
            &RoutingResolutionInput {
                prompt: "",
                explicit_role: Some(TaskRole::Writing),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: None,
                parent_model: None,
                parent_slot_id: None,
                readiness: &ready,
                catalogs: &catalogs,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(
            cheap_writing.resolved_model.as_deref(),
            Some("gemini-4-carbon")
        );
        assert_eq!(cheap_writing.resolved_effort, Some(ReasoningEffort::Low));

        let cheap_debug = resolve_task_route_with_policy(
            &cost_saver,
            &RoutingResolutionInput {
                prompt: "",
                explicit_role: Some(TaskRole::Debug),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: None,
                parent_model: None,
                parent_slot_id: None,
                readiness: &ready,
                catalogs: &catalogs,
                quotas: &[],
                account_slots: &[],
            },
        );
        assert_eq!(cheap_debug.resolved_model.as_deref(), Some("gpt-6.2-sol"));
        assert_eq!(cheap_debug.resolved_effort, Some(ReasoningEffort::Medium));
    }

    #[test]
    fn frontier_classifier_catches_hard_breakthrough_prompts_bilingually() {
        for prompt in [
            "这个超难场景一直卡壳突破不了，帮我想一个另辟蹊径的攻坚方案",
            "We are deeply stuck on a hard problem and need a novel approach for a breakthrough",
        ] {
            let (role, conf) = classify_task_intent(prompt);
            assert_eq!(
                role,
                TaskRole::Frontier,
                "prompt `{prompt}` should route to frontier"
            );
            assert!(conf >= 0.70);
        }
    }

    #[tokio::test]
    async fn v1_policy_migrates_non_custom_defaults_and_preserves_custom_overrides() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_task_routing_v1_mig_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");

        // 1. Legacy v1 QualityFirst policy (non-custom) with old Writing->ClaudeCode, a disabled
        // canonical rule, a custom role, and a project pin -> canonical rules upgrade to v2 while
        // preserving preset, disabled toggle, custom role, and project pin.
        let v1_non_custom = serde_json::json!({
            "policy": {
                "version": 1,
                "enabled": true,
                "preset": "quality_first",
                "role_rules": [
                    {
                        "role": "writing",
                        "enabled": false,
                        "preferred_providers": ["claude_code", "antigravity", "codex"],
                        "preferred_models": [],
                        "effort": "low",
                        "mode": "accept_edits",
                        "prefer_distinct_family": false,
                        "fan_out": 1,
                        "fallback_to_parent": true
                    },
                    {
                        "role": "perf_audit",
                        "enabled": true,
                        "preferred_providers": ["codex"],
                        "preferred_models": [],
                        "effort": "high",
                        "mode": "plan",
                        "prefer_distinct_family": false,
                        "fan_out": 1,
                        "fallback_to_parent": true
                    }
                ],
                "project_pins": [
                    {
                        "workspace_cwd": "/w/pinned",
                        "role": "coding",
                        "provider": "claude_code",
                        "strictness": "soft_pin"
                    }
                ]
            }
        });
        std::fs::write(
            dir.join(TASK_ROUTING_CONFIG_FILE),
            serde_json::to_string_pretty(&v1_non_custom).expect("json"),
        )
        .expect("write v1");

        let mgr = TaskRouterManager::open(&dir);
        let migrated = mgr.get_policy().await;
        assert_eq!(migrated.version, CURRENT_TASK_ROUTING_POLICY_VERSION);
        assert_eq!(migrated.preset, TaskRoutingPreset::QualityFirst);
        assert_eq!(migrated.project_pins.len(), 1);
        let writing = migrated
            .role_rules
            .iter()
            .find(|r| r.role == TaskRole::Writing)
            .expect("writing rule");
        assert_eq!(writing.preferred_providers[0], ProviderKind::Antigravity);
        assert_eq!(writing.effort, Some(ReasoningEffort::Medium));
        assert!(
            !writing.enabled,
            "disabled toggle must survive v1->v2 migration"
        );
        assert!(
            migrated
                .role_rules
                .iter()
                .any(|r| r.role == TaskRole::Custom("perf_audit".into())),
            "custom role must survive v1->v2 migration"
        );

        // 2. Legacy v1 Custom policy -> user's explicit canonical provider override is preserved!
        let v1_custom = serde_json::json!({
            "policy": {
                "version": 1,
                "enabled": true,
                "preset": "custom",
                "role_rules": [
                    {
                        "role": "writing",
                        "enabled": true,
                        "preferred_providers": ["codex"],
                        "preferred_models": [],
                        "effort": "low",
                        "mode": "accept_edits",
                        "prefer_distinct_family": false,
                        "fan_out": 1,
                        "fallback_to_parent": true
                    }
                ],
                "project_pins": []
            }
        });
        std::fs::write(
            dir.join(TASK_ROUTING_CONFIG_FILE),
            serde_json::to_string_pretty(&v1_custom).expect("json"),
        )
        .expect("write v1 custom");

        let mgr_custom = TaskRouterManager::open(&dir);
        let preserved = mgr_custom.get_policy().await;
        assert_eq!(preserved.version, CURRENT_TASK_ROUTING_POLICY_VERSION);
        assert_eq!(preserved.preset, TaskRoutingPreset::Custom);
        let custom_writing = preserved
            .role_rules
            .iter()
            .find(|r| r.role == TaskRole::Writing)
            .expect("custom writing rule");
        assert_eq!(
            custom_writing.preferred_providers,
            vec![ProviderKind::Codex]
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn tier_overrides_route_orchestrator_and_executor_with_role_precedence_and_safe_fallback() {
        let ready = vec![
            make_ready(ProviderKind::ClaudeCode, true),
            make_ready(ProviderKind::Codex, true),
            make_ready(ProviderKind::Antigravity, true),
        ];
        let catalogs = vec![
            make_catalog(
                ProviderKind::ClaudeCode,
                &["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-4-5"],
            ),
            make_catalog(
                ProviderKind::Codex,
                &["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-luna"],
            ),
            make_catalog(
                ProviderKind::Antigravity,
                &["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen"],
            ),
        ];

        // Legacy JSON without tier overrides deserializes cleanly with None.
        let legacy: TaskRoutingPolicy =
            serde_json::from_str("{}").expect("legacy TaskRoutingPolicy JSON");
        assert_eq!(legacy.orchestrator_model, None);
        assert_eq!(legacy.executor_model, None);

        let mut policy = TaskRoutingPolicy::default_for_10_roles();
        policy.orchestrator_model = Some(ModelRouteOverride {
            provider: ProviderKind::Antigravity,
            model: Some("gemini-4-neon".into()),
            effort: Some(ReasoningEffort::Xhigh),
        });
        policy.executor_model = Some(ModelRouteOverride {
            provider: ProviderKind::Codex,
            model: Some("gpt-6.2-sol".into()),
            effort: Some(ReasoningEffort::Medium),
        });

        let resolve =
            |pol: &TaskRoutingPolicy, role: TaskRole, quotas: &[ProviderQuotaSnapshot]| {
                resolve_task_route_with_policy(
                    pol,
                    &RoutingResolutionInput {
                        prompt: "",
                        explicit_role: Some(role),
                        workspace_cwd: None,
                        explicit_provider: None,
                        explicit_model: None,
                        explicit_effort: None,
                        explicit_mode: None,
                        parent_provider: Some(ProviderKind::ClaudeCode),
                        parent_model: Some("claude-opus-5-5"),
                        parent_slot_id: None,
                        readiness: &ready,
                        catalogs: &catalogs,
                        quotas,
                        account_slots: &[],
                    },
                )
            };

        // All 5 Orchestrator-tier roles inherit `orchestrator_model`.
        for orch_role in [
            TaskRole::Architecture,
            TaskRole::Research,
            TaskRole::QaVerify,
            TaskRole::Proofread,
            TaskRole::Frontier,
        ] {
            let d = resolve(&policy, orch_role.clone(), &[]);
            assert_eq!(
                d.resolved_provider,
                Some(ProviderKind::Antigravity),
                "role {} should use orchestrator_model provider",
                orch_role.slug()
            );
            assert_eq!(d.resolved_model.as_deref(), Some("gemini-4-neon"));
            assert_eq!(d.resolved_effort, Some(ReasoningEffort::Xhigh));
            assert_eq!(d.reason, TaskRouteReason::ExplicitOverride);
        }
        // Frontier still keeps 2 distinct families in fan-out with orchestrator_model first.
        let frontier = resolve(&policy, TaskRole::Frontier, &[]);
        assert_eq!(frontier.fan_out_targets.len(), 2);
        assert_eq!(
            frontier.fan_out_targets[0].provider,
            ProviderKind::Antigravity
        );
        assert_ne!(
            frontier.fan_out_targets[0].model_family,
            frontier.fan_out_targets[1].model_family
        );

        // All 5 Executor-tier roles inherit `executor_model`.
        for exec_role in [
            TaskRole::Coding,
            TaskRole::Debug,
            TaskRole::UiDesign,
            TaskRole::Writing,
            TaskRole::Quick,
        ] {
            let d = resolve(&policy, exec_role.clone(), &[]);
            assert_eq!(
                d.resolved_provider,
                Some(ProviderKind::Codex),
                "role {} should use executor_model provider",
                exec_role.slug()
            );
            assert_eq!(d.resolved_model.as_deref(), Some("gpt-6.2-sol"));
            assert_eq!(d.resolved_effort, Some(ReasoningEffort::Medium));
        }

        // Per-role override takes precedence for Quick only; Coding keeps executor_model.
        let mut custom_policy = policy.clone();
        custom_policy.preset = TaskRoutingPreset::Custom;
        if let Some(q) = custom_policy
            .role_rules
            .iter_mut()
            .find(|r| r.role == TaskRole::Quick)
        {
            q.preferred_providers = vec![ProviderKind::ClaudeCode];
            q.preferred_models = vec!["claude-haiku-4-5".into()];
            q.effort = Some(ReasoningEffort::Low);
        }
        let quick_pin = resolve(&custom_policy, TaskRole::Quick, &[]);
        assert_eq!(quick_pin.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(
            quick_pin.resolved_model.as_deref(),
            Some("claude-haiku-4-5")
        );
        assert_eq!(quick_pin.resolved_effort, Some(ReasoningEffort::Low));
        let coding_still_tier = resolve(&custom_policy, TaskRole::Coding, &[]);
        assert_eq!(
            coding_still_tier.resolved_provider,
            Some(ProviderKind::Codex)
        );
        assert_eq!(
            coding_still_tier.resolved_model.as_deref(),
            Some("gpt-6.2-sol")
        );

        // Exhausted tier override degrades cleanly without leaking `gemini-4-neon` onto fallback provider.
        let exhausted_agy = vec![ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: None,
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
        let arch_degraded = resolve(&policy, TaskRole::Architecture, &exhausted_agy);
        assert_eq!(
            arch_degraded.resolved_provider,
            Some(ProviderKind::ClaudeCode)
        );
        assert_eq!(
            arch_degraded.resolved_model.as_deref(),
            Some("claude-opus-5-5")
        );

        // Regression: per-role `preferred_models` must NOT leak across providers when pinned provider is exhausted!
        let exhausted_claude = vec![ProviderQuotaSnapshot {
            provider: ProviderKind::ClaudeCode,
            status: None,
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
        let quick_degraded = resolve(&custom_policy, TaskRole::Quick, &exhausted_claude);
        assert_ne!(
            quick_degraded.resolved_provider,
            Some(ProviderKind::ClaudeCode)
        );
        assert_ne!(
            quick_degraded.resolved_model.as_deref(),
            Some("claude-haiku-4-5"),
            "cross-provider degradation must never leak Claude's preferred model onto Antigravity/Codex"
        );
    }

    #[tokio::test]
    async fn recommended_bundle_updates_rankings_preserves_custom_pins_and_reloads_from_disk() {
        let home =
            std::env::temp_dir().join(format!("orbit_rec_routing_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&home).expect("mkdir");

        let mgr = TaskRouterManager::open(&home);
        assert_eq!(mgr.recommended_source_info().await.source, "builtin");

        // Customize one role (`coding` pinned to Claude) + custom user role + orchestrator tier pin.
        let mut pol = mgr.get_policy().await;
        pol.preset = TaskRoutingPreset::Custom;
        pol.orchestrator_model = Some(ModelRouteOverride {
            provider: ProviderKind::Antigravity,
            model: Some("gemini-4-neon".into()),
            effort: Some(ReasoningEffort::High),
        });
        if let Some(coding) = pol
            .role_rules
            .iter_mut()
            .find(|r| r.role == TaskRole::Coding)
        {
            coding.preferred_providers = vec![ProviderKind::ClaudeCode];
            coding.preferred_models = vec!["claude-sonnet-4-5".into()];
        }
        pol.role_rules.push(TaskRoleRule {
            role: TaskRole::Custom("ml_train".into()),
            enabled: true,
            preferred_providers: vec![ProviderKind::Codex],
            preferred_models: Vec::new(),
            effort: Some(ReasoningEffort::High),
            mode: Some(SessionMode::AcceptEdits),
            prefer_distinct_family: false,
            fan_out: 1,
            fallback_to_parent: true,
        });
        mgr.update_policy(pol).await.expect("save custom policy");

        // Build a remote bundle introducing a brand-new flagship model and reordered `debug` provider.
        let mut remote_bundle = builtin_recommended_routing_bundle();
        remote_bundle.revision = "2026-12-13.99".into();
        remote_bundle.notes = Some("Added aurora/hyper models".into());
        if let Some(debug_cfg) = remote_bundle.roles.get_mut("debug") {
            debug_cfg.preferred_providers = vec![ProviderKind::ClaudeCode, ProviderKind::Codex];
        }
        if let Some(claude_rank) = remote_bundle.model_rankings.get_mut("claude_code") {
            claude_rank.deep = vec!["aurora".into(), "opus".into(), "sonnet".into()];
        }

        // 1) Pull without reset -> preserves custom `coding` pin, orchestrator pin, and custom role,
        //    while updating non-customized `debug` role and dynamic model rankings.
        let (merged_policy, src) = mgr
            .apply_recommended_bundle(
                remote_bundle.clone(),
                "remote",
                Some("https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/recommended-task-routing.json".into()),
                Some("2026-12-13T00:00:00Z".into()),
                false,
            )
            .await
            .expect("apply remote bundle");
        assert_eq!(src.source, "remote");
        assert_eq!(src.revision, "2026-12-13.99");
        assert!(merged_policy.orchestrator_model.is_some());
        let coding_after = merged_policy
            .role_rules
            .iter()
            .find(|r| r.role == TaskRole::Coding)
            .expect("coding rule");
        assert_eq!(
            coding_after.preferred_providers,
            vec![ProviderKind::ClaudeCode]
        );
        assert_eq!(
            coding_after.preferred_models,
            vec!["claude-sonnet-4-5".to_string()]
        );
        let debug_after = merged_policy
            .role_rules
            .iter()
            .find(|r| r.role == TaskRole::Debug)
            .expect("debug rule");
        assert_eq!(
            debug_after.preferred_providers,
            vec![ProviderKind::ClaudeCode, ProviderKind::Codex]
        );
        assert!(
            merged_policy
                .role_rules
                .iter()
                .any(|r| r.role == TaskRole::Custom("ml_train".into()))
        );

        // Verify live resolution picks the brand-new remote-ranked model `claude-5-aurora` for Debug.
        let readiness = vec![
            ProviderReadinessInfo {
                kind: ProviderKind::ClaudeCode,
                display_name: "Claude Code".into(),
                installed: true,
                executable_path: Some("/usr/local/bin/claude".into()),
                auth_status: ProviderAuthStatus::Authenticated,
                install_hint: String::new(),
                login_hint: String::new(),
            },
            ProviderReadinessInfo {
                kind: ProviderKind::Codex,
                display_name: "Codex".into(),
                installed: true,
                executable_path: Some("/usr/local/bin/codex".into()),
                auth_status: ProviderAuthStatus::Authenticated,
                install_hint: String::new(),
                login_hint: String::new(),
            },
        ];
        let catalogs = vec![ProviderModelCatalog {
            provider: ProviderKind::ClaudeCode,
            configured_default_model: Some("claude-sonnet-4-5".into()),
            configured_default_effort: None,
            models: vec![
                ProviderModelSpec {
                    id: "claude-sonnet-4-5".into(),
                    label: "Sonnet 4.5".into(),
                    description: String::new(),
                    is_default: true,
                    default_effort: None,
                    thinking_options: Vec::new(),
                    supports_fast_mode: false,
                },
                ProviderModelSpec {
                    id: "claude-5-aurora".into(),
                    label: "Aurora 5".into(),
                    description: String::new(),
                    is_default: false,
                    default_effort: None,
                    thinking_options: Vec::new(),
                    supports_fast_mode: false,
                },
            ],
        }];
        let decision = mgr
            .resolve_route(&RoutingResolutionInput {
                prompt: "debug this race",
                explicit_role: Some(TaskRole::Debug),
                workspace_cwd: None,
                explicit_provider: None,
                explicit_model: None,
                explicit_effort: None,
                explicit_mode: None,
                parent_provider: None,
                parent_model: None,
                parent_slot_id: None,
                readiness: &readiness,
                catalogs: &catalogs,
                quotas: &[],
                account_slots: &[],
            })
            .await;
        assert_eq!(decision.resolved_provider, Some(ProviderKind::ClaudeCode));
        assert_eq!(decision.resolved_model.as_deref(), Some("claude-5-aurora"));

        // 2) Re-open from disk -> persisted remote bundle survives daemon restart.
        let reopened = TaskRouterManager::open(&home);
        assert_eq!(
            reopened.recommended_source_info().await.revision,
            "2026-12-13.99"
        );

        // 3) Pull with reset_custom_overrides=true -> clears orchestrator pin & resets coding, keeps custom role.
        let (reset_policy, _) = reopened
            .apply_recommended_bundle(remote_bundle, "remote", None, None, true)
            .await
            .expect("reset with remote bundle");
        assert!(reset_policy.orchestrator_model.is_none());
        assert_eq!(reset_policy.preset, TaskRoutingPreset::AutoZeroConfig);
        assert!(
            reset_policy
                .role_rules
                .iter()
                .any(|r| r.role == TaskRole::Custom("ml_train".into()))
        );

        // 4) Unsafe URLs are rejected fail-closed.
        assert!(
            reopened
                .refresh_recommended_from_remote(Some("http://example.com/r.json".into()), false)
                .await
                .is_err()
        );
        assert!(
            reopened
                .refresh_recommended_from_remote(Some("https://127.0.0.1/r.json".into()), false)
                .await
                .is_err()
        );

        let _ = std::fs::remove_dir_all(&home);
    }
}
