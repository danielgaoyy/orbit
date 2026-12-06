import type {
  CanonicalTaskRole,
  EffectiveTaskRouteView,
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
