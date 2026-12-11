import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { EffectiveTaskRouteView, TaskRoleRule, TaskRoutingPolicy } from "../../lib/orbit-ipc.ts";
import {
  buildTaskRoutingPresetPolicy,
  buildTaskRoutingResetPolicy,
  buildTaskRoutingRoleModelOverridePolicy,
  buildTaskRoutingRoleOverridePolicy,
  buildTaskRoutingTierOverridePolicy,
  countCustomRoleOverrides,
  hasCustomRoutingOverrides,
  resolveRoleExplicitOverride,
} from "./task-routing-model.ts";

function makeRule(
  role: string,
  preferred_providers: TaskRoleRule["preferred_providers"],
  overrides: Partial<TaskRoleRule> = {},
): TaskRoleRule {
  return {
    role,
    enabled: true,
    preferred_providers,
    preferred_models: [],
    effort: "medium",
    mode: "accept_edits",
    prefer_distinct_family: false,
    fan_out: 1,
    fallback_to_parent: true,
    ...overrides,
  };
}

function makePolicy(overrides: Partial<TaskRoutingPolicy> = {}): TaskRoutingPolicy {
  return {
    version: 2,
    enabled: true,
    preset: "custom",
    orchestrator_model: null,
    executor_model: null,
    role_rules: [
      makeRule("writing", ["codex"]),
      makeRule("architecture", ["antigravity"]),
      makeRule("perf_audit", ["claude_code"]),
    ],
    project_pins: [],
    qa_self_recall_floor: 0.6,
    qa_budget: {
      max_tool_calls: 20,
      wall_clock_secs: 90,
      max_verdict_tokens: 2000,
      small_diff_budget_tokens: 12000,
      large_diff_budget_tokens: 40000,
      chunk_large_diffs: true,
    },
    ...overrides,
  };
}

describe("task routing preset switching", () => {
  it("clears canonical overrides when leaving custom preset while keeping custom roles", () => {
    const policy = makePolicy();
    const auto = buildTaskRoutingPresetPolicy(policy, "auto_zero_config");
    assert.equal(auto.preset, "auto_zero_config");
    assert.deepEqual(
      auto.role_rules.map((r) => r.role),
      ["perf_audit"],
    );

    const quality = buildTaskRoutingPresetPolicy(policy, "quality_first");
    assert.equal(quality.preset, "quality_first");
    assert.deepEqual(
      quality.role_rules.map((r) => r.role),
      ["perf_audit"],
    );

    const saver = buildTaskRoutingPresetPolicy(policy, "cost_saver");
    assert.equal(saver.preset, "cost_saver");
    assert.deepEqual(
      saver.role_rules.map((r) => r.role),
      ["perf_audit"],
    );
  });

  it("preserves all rules when staying in or selecting custom preset", () => {
    const policy = makePolicy({ preset: "auto_zero_config" });
    const next = buildTaskRoutingPresetPolicy(policy, "custom");
    assert.equal(next.preset, "custom");
    assert.deepEqual(
      next.role_rules.map((r) => r.role),
      ["writing", "architecture", "perf_audit"],
    );
  });
});

describe("task routing role override", () => {
  const writingRoute: EffectiveTaskRouteView = {
    role: "writing",
    role_label: "Technical Writing",
    resolved_provider: "antigravity",
    resolved_model: "gemini-4-neon",
    effort: "medium",
    mode: "accept_edits",
    account_slot_id: null,
    fan_out_count: 1,
    prefer_distinct_family: false,
    reason: "matched_multi_sub_rule",
    reason_detail: "Auto-routed writing to `antigravity` (gemini-4-neon)",
  };

  it("sets a single provider override and switches preset to custom", () => {
    const policy = makePolicy({ preset: "auto_zero_config" });
    const next = buildTaskRoutingRoleOverridePolicy(policy, writingRoute, "claude_code");
    assert.equal(next.preset, "custom");
    assert.deepEqual(
      next.role_rules.find((r) => r.role === "writing")?.preferred_providers,
      ["claude_code"],
    );
  });

  it("clears preferred_providers when returning a role to __auto__", () => {
    const policy = makePolicy();
    const next = buildTaskRoutingRoleOverridePolicy(policy, writingRoute, "__auto__");
    assert.equal(next.preset, "custom");
    assert.deepEqual(next.role_rules.find((r) => r.role === "writing")?.preferred_providers, []);
  });
});

describe("two-role orchestrator/executor overrides and role model tuples", () => {
  const codingRoute: EffectiveTaskRouteView = {
    role: "coding",
    role_label: "Coding",
    resolved_provider: "codex",
    resolved_model: "gpt-6.2-astra",
    effort: "medium",
    mode: "accept_edits",
    account_slot_id: null,
    fan_out_count: 1,
    prefer_distinct_family: false,
    reason: "matched_multi_sub_rule",
    reason_detail: "Auto-routed coding",
  };

  it("sets and clears orchestrator/executor overrides without clobbering preset or role rules", () => {
    const base = makePolicy({
      preset: "quality_first",
      role_rules: [makeRule("coding", ["codex", "claude_code"]), makeRule("perf_audit", ["codex"])],
    });
    assert.equal(hasCustomRoutingOverrides(makePolicy({ preset: "auto_zero_config", role_rules: [] })), false);

    const withOrch = buildTaskRoutingTierOverridePolicy(base, "orchestrator", {
      provider: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
    });
    assert.equal(withOrch.preset, "quality_first");
    assert.deepEqual(withOrch.orchestrator_model, {
      provider: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
    });
    assert.equal(withOrch.executor_model ?? null, null);
    assert.equal(hasCustomRoutingOverrides(withOrch), true);

    const withExec = buildTaskRoutingTierOverridePolicy(withOrch, "executor", {
      provider: "codex",
      model: "gpt-6.2-sol",
      effort: "low",
    });
    assert.deepEqual(withExec.executor_model, {
      provider: "codex",
      model: "gpt-6.2-sol",
      effort: "low",
    });

    const reset = buildTaskRoutingResetPolicy(withExec);
    assert.equal(reset.enabled, true);
    assert.equal(reset.preset, "auto_zero_config");
    assert.equal(reset.orchestrator_model, null);
    assert.equal(reset.executor_model, null);
    assert.deepEqual(
      reset.role_rules.map((r) => r.role),
      ["perf_audit"],
    );
    assert.equal(hasCustomRoutingOverrides(reset), false);
  });

  it("writes, resolves, counts, and clears full (provider, model, effort) role overrides", () => {
    const base = makePolicy({ preset: "auto_zero_config", role_rules: [] });
    assert.equal(resolveRoleExplicitOverride(base, "coding"), null);
    assert.equal(countCustomRoleOverrides(base), 0);

    const pinned = buildTaskRoutingRoleModelOverridePolicy(base, codingRoute, {
      provider: "claude_code",
      model: "claude-sonnet-5-5",
      effort: "high",
    });
    assert.equal(pinned.preset, "custom");
    assert.equal(countCustomRoleOverrides(pinned), 1);
    assert.deepEqual(resolveRoleExplicitOverride(pinned, "coding"), {
      provider: "claude_code",
      model: "claude-sonnet-5-5",
      effort: "high",
    });

    const cleared = buildTaskRoutingRoleModelOverridePolicy(pinned, codingRoute, null);
    assert.equal(countCustomRoleOverrides(cleared), 0);
    assert.equal(resolveRoleExplicitOverride(cleared, "coding"), null);
  });
});
