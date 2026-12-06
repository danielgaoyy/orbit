import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { EffectiveTaskRouteView, TaskRoleRule, TaskRoutingPolicy } from "../../lib/orbit-ipc.ts";
import {
  buildTaskRoutingPresetPolicy,
  buildTaskRoutingRoleOverridePolicy,
} from "./task-routing-model.ts";

function makeRule(role: string, preferred_providers: TaskRoleRule["preferred_providers"]): TaskRoleRule {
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
  };
}

function makePolicy(overrides: Partial<TaskRoutingPolicy> = {}): TaskRoutingPolicy {
  return {
    version: 2,
    enabled: true,
    preset: "custom",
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
