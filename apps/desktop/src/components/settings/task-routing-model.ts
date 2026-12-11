import type {
  CanonicalTaskRole,
  EffectiveTaskRouteView,
  ModelRouteOverride,
  ProviderKind,
  TaskRoleRule,
  TaskRoutingPolicy,
  TaskRoutingPreset,
} from "@/lib/orbit-ipc";

export const CANONICAL_TASK_ROLES: ReadonlySet<string> = new Set<CanonicalTaskRole>([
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
]);

/**
 * Build the updated `TaskRoutingPolicy` when switching the global preset dropdown.
 *
 * Switching from `"custom"` back to a built-in preset (`"auto_zero_config"`,
 * `"quality_first"`, or `"cost_saver"`) strips canonical role overrides so the daemon
 * regenerates the built-in 10-role defaults instead of keeping stale custom rules
 * hidden behind an "Auto" dropdown, while preserving any user-defined custom roles.
 */
export function buildTaskRoutingPresetPolicy(
  policy: TaskRoutingPolicy,
  preset: TaskRoutingPreset,
): TaskRoutingPolicy {
  const role_rules =
    preset === "custom"
      ? policy.role_rules
      : policy.role_rules.filter((rule) => !CANONICAL_TASK_ROLES.has(rule.role));
  return {
    ...policy,
    preset,
    role_rules,
  };
}

/**
 * Build the updated `TaskRoutingPolicy` when updating the primary two-role
 * Orchestrator / Executor model overrides without clobbering `preset` or per-role rules.
 */
export function buildTaskRoutingTierOverridePolicy(
  policy: TaskRoutingPolicy,
  tier: "orchestrator" | "executor",
  selection: ModelRouteOverride | null,
): TaskRoutingPolicy {
  if (tier === "orchestrator") {
    return { ...policy, orchestrator_model: selection };
  }
  return { ...policy, executor_model: selection };
}

/**
 * Resolve the explicit `(provider, model, effort)` pin on a single role rule,
 * returning `null` when the role inherits Auto / tier / preset defaults.
 */
export function resolveRoleExplicitOverride(
  policy: TaskRoutingPolicy,
  role: string,
): ModelRouteOverride | null {
  if (policy.preset !== "custom") return null;
  const rule = policy.role_rules.find((r) => r.role === role);
  if (!rule) return null;
  if (rule.preferred_providers.length === 1) {
    return {
      provider: rule.preferred_providers[0],
      model: rule.preferred_models[0]?.trim() || null,
      effort: rule.effort ?? null,
    };
  }
  return null;
}

/**
 * Count how many of the 10 canonical roles currently carry explicit custom overrides.
 */
export function countCustomRoleOverrides(policy: TaskRoutingPolicy): number {
  if (policy.preset !== "custom") return 0;
  return policy.role_rules.filter(
    (r) =>
      CANONICAL_TASK_ROLES.has(r.role) &&
      (r.preferred_providers.length === 1 || r.preferred_models.length > 0),
  ).length;
}

/**
 * Whether any routing preference diverges from out-of-the-box zero-config defaults.
 */
export function hasCustomRoutingOverrides(policy: TaskRoutingPolicy): boolean {
  return Boolean(
    policy.orchestrator_model ||
      policy.executor_model ||
      policy.preset !== "auto_zero_config" ||
      !policy.enabled ||
      countCustomRoleOverrides(policy) > 0,
  );
}

/**
 * Reset Orchestrator/Executor pins, preset, and canonical role rules back to defaults
 * while preserving user-defined custom role slugs.
 */
export function buildTaskRoutingResetPolicy(policy: TaskRoutingPolicy): TaskRoutingPolicy {
  return {
    ...policy,
    enabled: true,
    preset: "auto_zero_config",
    orchestrator_model: null,
    executor_model: null,
    role_rules: policy.role_rules.filter((rule) => !CANONICAL_TASK_ROLES.has(rule.role)),
  };
}

/**
 * Build the updated `TaskRoutingPolicy` when overriding (or clearing to Auto)
 * a single role's `(provider, model, effort)` tuple.
 */
export function buildTaskRoutingRoleModelOverridePolicy(
  policy: TaskRoutingPolicy,
  route: EffectiveTaskRouteView,
  selection: ModelRouteOverride | null,
): TaskRoutingPolicy {
  const nextRules: TaskRoleRule[] = [...policy.role_rules];
  const idx = nextRules.findIndex((r) => r.role === route.role);
  const preferredProviders: ProviderKind[] = selection ? [selection.provider] : [];
  const preferredModels: string[] = selection?.model ? [selection.model] : [];
  const nextEffort = selection ? selection.effort : null;

  if (idx >= 0) {
    nextRules[idx] = {
      ...nextRules[idx],
      preferred_providers: preferredProviders,
      preferred_models: preferredModels,
      effort: nextEffort,
    };
  } else {
    nextRules.push({
      role: route.role,
      enabled: true,
      preferred_providers: preferredProviders,
      preferred_models: preferredModels,
      effort: nextEffort,
      mode: route.mode,
      prefer_distinct_family: route.prefer_distinct_family,
      fan_out: route.fan_out_count,
      fallback_to_parent: true,
    });
  }
  return {
    ...policy,
    preset: "custom",
    role_rules: nextRules,
  };
}

/**
 * Build the updated `TaskRoutingPolicy` when overriding (or resetting to `"__auto__"`)
 * a single role row's provider selector.
 */
export function buildTaskRoutingRoleOverridePolicy(
  policy: TaskRoutingPolicy,
  route: EffectiveTaskRouteView,
  choice: string,
): TaskRoutingPolicy {
  const nextRules: TaskRoleRule[] = [...policy.role_rules];
  const idx = nextRules.findIndex((r) => r.role === route.role);
  const preferred: ProviderKind[] = choice === "__auto__" ? [] : [choice as ProviderKind];
  if (idx >= 0) {
    nextRules[idx] = {
      ...nextRules[idx],
      preferred_providers: preferred,
    };
  } else {
    nextRules.push({
      role: route.role,
      enabled: true,
      preferred_providers: preferred,
      preferred_models: [],
      effort: route.effort,
      mode: route.mode,
      prefer_distinct_family: route.prefer_distinct_family,
      fan_out: route.fan_out_count,
      fallback_to_parent: true,
    });
  }
  return {
    ...policy,
    preset: "custom",
    role_rules: nextRules,
  };
}
