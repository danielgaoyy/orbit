import assert from "node:assert/strict";
import test from "node:test";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  countExtraManagedSlots,
  countSignedInAccounts,
  formatAccountDisplayName,
  formatAccountShortLabel,
  formatResetRemaining,
  getSlotRemainingPercent,
  getSlotResetAt,
  getSlotUsedPercent,
  isSlotExhausted,
  predictAutoSelectedSlot,
  predictLeastUsedWeeklySlot,
  projectAccountSlotKey,
  resolveActiveSlotForAgent,
  resolveEffectiveDraftAccount,
  resolveEffectiveFailoverCandidates,
  resolveProjectAccountSlotId,
  resolveRefreshLoginTargetSlot,
  summarizeProviderAvailability,
} from "./accounts.ts";
import type {
  ConversationFailoverState,
  ProviderAccountSlot,
  ProviderQuotaSnapshot,
} from "./ipc/types.ts";

function makeSlot(overrides: Partial<ProviderAccountSlot> = {}): ProviderAccountSlot {
  return {
    slot_id: DEFAULT_ACCOUNT_SLOT_ID,
    provider: "antigravity",
    label: "Antigravity (Default)",
    isolation_kind: "env_dir",
    account_email: "alice@gmail.com",
    is_system_default: true,
    principal_hash: "sha256:1234",
    is_default: true,
    auth_state: "ready",
    cooldown_until: null,
    created_at: "2026-12-11T00:00:00Z",
    last_used_at: null,
    ...overrides,
  };
}

test("formatAccountDisplayName and short label prefer email cleanly", () => {
  const slot = makeSlot({ account_email: "daniel.gaoyy@gmail.com", label: "Antigravity #1" });
  assert.equal(formatAccountDisplayName(slot, "Default account"), "daniel.gaoyy@gmail.com");
  assert.equal(formatAccountShortLabel(slot, "Default account"), "daniel.gaoyy");

  const noEmail = makeSlot({ account_email: null, label: "Backup Work" });
  assert.equal(formatAccountDisplayName(noEmail, "Default account"), "Backup Work");
  assert.equal(formatAccountShortLabel(noEmail, "Default account"), "Backup Work");
});

test("quota matching separates host default slot from isolated slots", () => {
  const defaultSlot = makeSlot({ slot_id: "default", is_system_default: true });
  const spareSlot = makeSlot({
    slot_id: "slot_1",
    is_system_default: false,
    is_default: false,
    account_email: "backup@gmail.com",
  });
  const quotas: ProviderQuotaSnapshot[] = [
    {
      provider: "antigravity",
      account_slot_id: null,
      account_label: "Pro",
      windows: [
        { label: "Gemini · Weekly", used_percent: 42, resets_at: "2026-12-13T00:00:00Z" },
        { label: "Gemini · 5h", used_percent: 4, resets_at: "2026-12-11T18:00:00Z" },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-11T12:00:00Z",
    },
    {
      provider: "antigravity",
      account_slot_id: "slot_1",
      account_label: "Free",
      windows: [{ label: "Gemini · Weekly", used_percent: 100, resets_at: "2026-12-12T06:00:00Z" }],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-11T12:00:00Z",
    },
  ];

  assert.equal(getSlotRemainingPercent(defaultSlot, quotas), 58);
  assert.equal(getSlotUsedPercent(defaultSlot, quotas), 42);
  assert.equal(getSlotResetAt(defaultSlot, quotas), "2026-12-11T18:00:00Z");
  assert.equal(isSlotExhausted(defaultSlot, quotas), false);

  assert.equal(getSlotRemainingPercent(spareSlot, quotas), 0);
  assert.equal(getSlotUsedPercent(spareSlot, quotas), 100);
  assert.equal(getSlotResetAt(spareSlot, quotas), "2026-12-12T06:00:00Z");
  assert.equal(isSlotExhausted(spareSlot, quotas), true);
});

test("active slot resolution and signed-in / extra counts stay accurate", () => {
  const sDefault = makeSlot({ slot_id: "default", is_system_default: true, is_default: true });
  const s1 = makeSlot({ slot_id: "slot_1", is_system_default: false, is_default: false, auth_state: "ready" });
  const s2 = makeSlot({ slot_id: "slot_2", is_system_default: false, is_default: false, auth_state: "unauthenticated" });
  const all = [sDefault, s1, s2];

  assert.equal(countSignedInAccounts(all, "antigravity"), 2);
  assert.equal(countExtraManagedSlots(all, "antigravity"), 2);

  assert.equal(resolveActiveSlotForAgent({ provider: "antigravity", labels: {} }, all)?.slot_id, "default");
  assert.equal(
    resolveActiveSlotForAgent(
      { provider: "antigravity", labels: { "orbit.account_slot_id": "slot_1" } },
      all,
    )?.slot_id,
    "slot_1",
  );
});

test("formatResetRemaining formats 41h reset cleanly into days and hours", () => {
  const nowMs = Date.parse("2026-12-11T12:00:00Z");
  const resetIso = new Date(nowMs + (41 * 3600 + 5 * 60) * 1000).toISOString();
  const formatted = formatResetRemaining(
    resetIso,
    {
      now: () => "now",
      mins: (m) => `${m}m`,
      hours: (h) => `${h}h`,
      hoursMins: (h, m) => `${h}h ${m}m`,
      days: (d) => `${d}d`,
      daysHours: (d, h) => `${d}d ${h}h`,
    },
    nowMs,
  );
  assert.equal(formatted, "1d 17h");
});

test("active slot resolution respects non-idle failover slot for unpinned conversations", () => {
  const sDefault = makeSlot({
    slot_id: "default",
    is_system_default: true,
    is_default: false,
    auth_state: "exhausted",
  });
  const s1 = makeSlot({
    slot_id: "slot_1",
    is_system_default: false,
    is_default: true,
    account_email: "new@gmail.com",
    auth_state: "ready",
  });
  const all = [sDefault, s1];

  // Unpinned conversation paused on "default" must still resolve to "default" (not new host default "slot_1").
  assert.equal(
    resolveActiveSlotForAgent(
      { provider: "antigravity", labels: {} },
      all,
      { status: "paused_partial_turn", current_slot_id: "default" },
    )?.slot_id,
    "default",
  );

  // Explicit pinned label takes priority over failover state.
  assert.equal(
    resolveActiveSlotForAgent(
      { provider: "antigravity", labels: { "orbit.account_slot_id": "slot_1" } },
      all,
      { status: "paused_partial_turn", current_slot_id: "default" },
    )?.slot_id,
    "slot_1",
  );

  // Idle failover falls back to host default ("slot_1").
  assert.equal(
    resolveActiveSlotForAgent(
      { provider: "antigravity", labels: {} },
      all,
      { status: "idle", current_slot_id: "default" },
    )?.slot_id,
    "slot_1",
  );
});

test("failover candidate synthesis and refresh-login target handle newly switched host default slots", () => {
  const sDefault = makeSlot({
    slot_id: "default",
    is_system_default: true,
    is_default: false,
    account_email: "old@gmail.com",
    auth_state: "exhausted",
  });
  const s1 = makeSlot({
    slot_id: "slot_1",
    is_system_default: false,
    is_default: true,
    account_email: "fresh@gmail.com",
    auth_state: "ready",
  });
  const s2 = makeSlot({
    slot_id: "slot_2",
    is_system_default: false,
    is_default: false,
    account_email: "unauth@gmail.com",
    auth_state: "unauthenticated",
  });
  const quotas: ProviderQuotaSnapshot[] = [
    {
      provider: "antigravity",
      account_slot_id: null,
      account_label: "old@gmail.com",
      windows: [{ label: "Gemini · Weekly", used_percent: 100, resets_at: null }],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-17T00:00:00Z",
    },
    {
      provider: "antigravity",
      account_slot_id: "slot_1",
      account_label: "fresh@gmail.com",
      windows: [{ label: "Gemini · Weekly", used_percent: 22, resets_at: null }],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-17T00:00:00Z",
    },
  ];
  const stalePaused: ConversationFailoverState = {
    agent_id: "ag_1",
    provider: "antigravity",
    current_slot_id: "default",
    status: "paused_partial_turn",
    epoch: 1,
    generation: 0,
    burst_retries: 0,
    pending_msg_id: null,
    candidates: [],
    earliest_reset_at: null,
    partial_turn_summary: "Quota exhausted after partial output or side-effecting tools; paused safely at checkpoint.",
    detail: null,
    updated_at: "2026-12-17T00:00:00Z",
  };

  // Even if an older daemon sent empty candidates, ready host default "slot_1" (78%) is surfaced!
  const candidates = resolveEffectiveFailoverCandidates(
    stalePaused,
    [sDefault, s1, s2],
    quotas,
    "Default account",
  );
  assert.equal(candidates.length, 1);
  assert.equal(candidates[0]?.slot_id, "slot_1");
  assert.equal(candidates[0]?.label, "fresh@gmail.com");
  assert.equal(candidates[0]?.remaining_percent, 78);

  // Refresh login prefers switching to the newly active ready host default slot ("slot_1").
  assert.equal(
    resolveRefreshLoginTargetSlot(stalePaused, [sDefault, s1, s2], quotas),
    "slot_1",
  );

  // When "default" is still the host default (e.g. external `agy login`), refresh reloads "default".
  const onlyDefault = makeSlot({
    slot_id: "default",
    is_system_default: true,
    is_default: true,
    auth_state: "ready",
  });
  assert.equal(
    resolveRefreshLoginTargetSlot(stalePaused, [onlyDefault], []),
    "default",
  );
});

test("custom aliases take precedence over email while auto-generated labels still fall back to email", () => {
  const renamed = makeSlot({
    slot_id: "slot_1",
    account_email: "daniel.gaoyy@gmail.com",
    label: "Work Ultra",
  });
  assert.equal(formatAccountDisplayName(renamed, "Default account"), "Work Ultra");
  assert.equal(formatAccountShortLabel(renamed, "Default account"), "Work Ultra");

  const defaultAuto = makeSlot({
    slot_id: "default",
    account_email: "daniel.gaoyy@gmail.com",
    label: "Antigravity (Default)",
  });
  assert.equal(formatAccountDisplayName(defaultAuto, "Default account"), "daniel.gaoyy@gmail.com");

  // User-chosen aliases ending in `#2` or `(default)` must NOT be mistaken for auto-generated names.
  const numberedCustom = makeSlot({
    slot_id: "slot_2",
    account_email: "work@company.com",
    label: "Work #2",
  });
  assert.equal(formatAccountDisplayName(numberedCustom, "Default account"), "Work #2");
  const suffixCustom = makeSlot({
    slot_id: "slot_3",
    account_email: "client@company.com",
    label: "Client (default)",
  });
  assert.equal(formatAccountDisplayName(suffixCustom, "Default account"), "Client (default)");
});

test("isSlotExhausted honors active cooldown and exhausted auth_state even when cached quota snapshot is stale", () => {
  const nowMs = Date.parse("2026-12-18T12:00:00Z");
  const codexExhausted = makeSlot({
    provider: "codex",
    slot_id: "slot_1",
    is_system_default: false,
    is_default: false,
    auth_state: "exhausted",
    cooldown_until: "2026-12-18T14:00:00Z",
    account_email: "codex@company.com",
  });
  const staleCodexQuotas: ProviderQuotaSnapshot[] = [
    {
      provider: "codex",
      account_slot_id: "slot_1",
      account_label: "codex@company.com",
      windows: [{ label: "Codex · Weekly Window", used_percent: 40, resets_at: null }],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-18T11:30:00Z",
    },
  ];

  // Stale 60% snapshot must NOT hide active cooldown / exhausted auth_state on Codex.
  assert.equal(isSlotExhausted(codexExhausted, staleCodexQuotas, nowMs), true);
  assert.equal(
    isSlotExhausted(codexExhausted, staleCodexQuotas, nowMs, { model: "gpt-5.4" }),
    true,
  );
  // Even without cooldown_until, single-pool `auth_state === "exhausted"` stays exhausted.
  assert.equal(
    isSlotExhausted({ ...codexExhausted, cooldown_until: null }, staleCodexQuotas, nowMs, {
      model: "gpt-5.4",
    }),
    true,
  );
});

test("Antigravity dual-pool quota does not mark Gemini-healthy slot exhausted when Claude & GPT hits 0%", () => {
  const slot = makeSlot({
    slot_id: "slot_2",
    is_system_default: false,
    is_default: false,
    account_email: "two@gmail.com",
  });
  const quotas: ProviderQuotaSnapshot[] = [
    {
      provider: "antigravity",
      account_slot_id: "slot_2",
      account_label: "two@gmail.com",
      windows: [
        { label: "Gemini Models · Weekly Quota", used_percent: 1, resets_at: null },
        { label: "Gemini Models · 5-Hour Quota", used_percent: 15, resets_at: null },
        { label: "Claude & GPT Models · Weekly Quota", used_percent: 100, resets_at: null },
        { label: "Claude & GPT Models · 5-Hour Quota", used_percent: 100, resets_at: null },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-18T00:00:00Z",
    },
  ];

  // Overall slot and Gemini pool remain healthy.
  assert.equal(isSlotExhausted(slot, quotas), false);
  assert.equal(isSlotExhausted(slot, quotas, Date.now(), { model: "gemini-4-neon" }), false);
  assert.equal(
    getSlotRemainingPercent(slot, quotas, { model: "gemini-4-neon", preferWeekly: true }),
    99,
  );
  // Claude & GPT pool is accurately reported as exhausted.
  assert.equal(isSlotExhausted(slot, quotas, Date.now(), { model: "claude-sonnet-4-6" }), true);
  assert.equal(
    getSlotRemainingPercent(slot, quotas, { model: "claude-sonnet-4-6", preferWeekly: true }),
    0,
  );
});

test("project account pinning resolves exact + longest ancestor prefix and honors draft > project > auto > default precedence", () => {
  const keyRoot = projectAccountSlotKey("host_1", "/Users/dev/work/", "antigravity");
  assert.equal(keyRoot, "host_1::/Users/dev/work::antigravity");
  const keyNested = projectAccountSlotKey("host_1", "/Users/dev/work/subrepo", "antigravity");
  const pinMap: Record<string, string> = {
    [keyRoot]: "slot_1",
    [keyNested]: "slot_2",
  };

  assert.equal(
    resolveProjectAccountSlotId(pinMap, "host_1", "/Users/dev/work", "antigravity"),
    "slot_1",
  );
  assert.equal(
    resolveProjectAccountSlotId(pinMap, "host_1", "/Users/dev/work/apps/macos", "antigravity"),
    "slot_1",
  );
  assert.equal(
    resolveProjectAccountSlotId(pinMap, "host_1", "/Users/dev/work/subrepo/src", "antigravity"),
    "slot_2",
  );
  assert.equal(
    resolveProjectAccountSlotId(pinMap, "host_1", "/Users/dev/personal", "antigravity"),
    null,
  );

  const sDefault = makeSlot({ slot_id: "default", is_system_default: true, is_default: true });
  const s1 = makeSlot({ slot_id: "slot_1", is_system_default: false, is_default: false });
  const s2 = makeSlot({ slot_id: "slot_2", is_system_default: false, is_default: false });
  const quotas: ProviderQuotaSnapshot[] = [
    {
      provider: "antigravity",
      account_slot_id: "slot_1",
      account_label: "one@gmail.com",
      windows: [
        { label: "Claude & GPT Models · Weekly Quota", used_percent: 20, resets_at: null },
        { label: "Claude & GPT Models · 5-Hour Quota", used_percent: 85, resets_at: null },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-21T00:00:00Z",
    },
    {
      provider: "antigravity",
      account_slot_id: "slot_2",
      account_label: "two@gmail.com",
      windows: [
        { label: "Claude & GPT Models · Weekly Quota", used_percent: 20, resets_at: null },
        { label: "Claude & GPT Models · 5-Hour Quota", used_percent: 10, resets_at: null },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-21T00:00:00Z",
    },
  ];

  // Weekly tie (both 80%) breaks in favor of higher 5h pool headroom (slot_2: 90% vs slot_1: 15%).
  assert.equal(
    predictLeastUsedWeeklySlot([sDefault, s1, s2], quotas, "claude-opus-4-6")?.slot_id,
    "slot_2",
  );

  // 1. Draft override beats project pin & auto policy.
  const fromDraft = resolveEffectiveDraftAccount({
    draftOverrideSlotId: "default",
    projectPinnedSlotId: "slot_1",
    slotsForProvider: [sDefault, s1, s2],
    quotas,
    newSessionStrategy: "least_used_weekly",
    model: "claude-opus-4-6",
  });
  assert.equal(fromDraft.source, "draft_override");
  assert.equal(fromDraft.explicitRequestSlotId, "default");

  // 2. Project pin beats auto least_used_weekly when draft override is absent.
  const fromProject = resolveEffectiveDraftAccount({
    draftOverrideSlotId: null,
    projectPinnedSlotId: "slot_1",
    slotsForProvider: [sDefault, s1, s2],
    quotas,
    newSessionStrategy: "least_used_weekly",
    model: "claude-opus-4-6",
  });
  assert.equal(fromProject.source, "project_pin");
  assert.equal(fromProject.explicitRequestSlotId, "slot_1");

  // 3. Auto policy returns predicted slot but leaves explicitRequestSlotId null for daemon routing.
  const fromAuto = resolveEffectiveDraftAccount({
    draftOverrideSlotId: null,
    projectPinnedSlotId: null,
    slotsForProvider: [sDefault, s1, s2],
    quotas,
    newSessionStrategy: "least_used_weekly",
    model: "claude-opus-4-6",
  });
  assert.equal(fromAuto.source, "auto_least_used");
  assert.equal(fromAuto.slot?.slot_id, "slot_2");
  assert.equal(fromAuto.explicitRequestSlotId, null);

  // 4. DefaultSlot skips exhausted default; SoonestReset enforces headroom floor & roles.
  const nowMs = Date.parse("2026-12-22T00:00:00Z");
  const soonQuotas: ProviderQuotaSnapshot[] = [
    {
      provider: "antigravity",
      account_slot_id: null,
      account_label: null,
      windows: [
        {
          label: "Claude & GPT Models · 5-Hour Quota",
          used_percent: 100,
          resets_at: new Date(nowMs + 3_600_000).toISOString(),
          unknown: false,
        },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-22T00:00:00Z",
    },
    {
      provider: "antigravity",
      account_slot_id: "slot_1",
      account_label: null,
      windows: [
        {
          label: "Claude & GPT Models · 5-Hour Quota",
          used_percent: 45,
          resets_at: new Date(nowMs + 7_200_000).toISOString(),
          unknown: false,
        },
        {
          label: "Claude & GPT Models · Weekly Quota",
          used_percent: 30,
          resets_at: new Date(nowMs + 96 * 3_600_000).toISOString(),
          unknown: false,
        },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-22T00:00:00Z",
    },
    {
      provider: "antigravity",
      account_slot_id: "slot_2",
      account_label: null,
      windows: [
        {
          label: "Claude & GPT Models · 5-Hour Quota",
          used_percent: 92, // 8% remaining < 15% floor
          resets_at: new Date(nowMs + 1_800_000).toISOString(),
          unknown: false,
        },
        {
          label: "Claude & GPT Models · Weekly Quota",
          used_percent: 20,
          resets_at: new Date(nowMs + 120 * 3_600_000).toISOString(),
          unknown: false,
        },
      ],
      credits_remaining: null,
      error: null,
      updated_at: "2026-12-22T00:00:00Z",
    },
  ];
  const defSkip = resolveEffectiveDraftAccount({
    draftOverrideSlotId: null,
    projectPinnedSlotId: null,
    slotsForProvider: [sDefault, s1, s2],
    quotas: soonQuotas,
    newSessionStrategy: "default_slot",
    model: "claude-opus-4-6",
    nowMs,
  });
  assert.equal(defSkip.source, "auto_fallback");
  assert.equal(defSkip.slot?.slot_id, "slot_1");
  assert.equal(defSkip.skippedExhaustedPreferred, true);
  assert.equal(defSkip.explicitRequestSlotId, null);

  const projectSkip = resolveEffectiveDraftAccount({
    draftOverrideSlotId: null,
    projectPinnedSlotId: "default",
    slotsForProvider: [sDefault, s1, s2],
    quotas: soonQuotas,
    newSessionStrategy: "soonest_reset",
    model: "claude-opus-4-6",
    nowMs,
  });
  assert.equal(projectSkip.source, "auto_fallback");
  assert.equal(projectSkip.slot?.slot_id, "slot_1");
  assert.equal(projectSkip.skippedExhaustedPreferred, true);
  assert.equal(projectSkip.explicitRequestSlotId, null);

  const soonest = resolveEffectiveDraftAccount({
    draftOverrideSlotId: null,
    projectPinnedSlotId: null,
    slotsForProvider: [sDefault, s1, s2],
    quotas: soonQuotas,
    newSessionStrategy: "soonest_reset",
    model: "claude-opus-4-6",
    nowMs,
  });
  assert.equal(soonest.source, "auto_soonest_reset");
  assert.equal(soonest.slot?.slot_id, "slot_1");

  const pausedFallback = predictAutoSelectedSlot(
    [sDefault, s1, s2],
    soonQuotas,
    "soonest_reset",
    { "antigravity::slot_1": "paused" },
    "claude-opus-4-6",
    nowMs,
  );
  assert.equal(pausedFallback?.slot_id, "slot_2");

  const avail = summarizeProviderAvailability(
    [sDefault, s1, s2],
    soonQuotas,
    { "antigravity::slot_1": "paused" },
    "claude-opus-4-6",
    nowMs,
  );
  assert.equal(avail.readyCount, 1);
  assert.equal(avail.totalSignedIn, 3);
  assert.equal(avail.earliestExhaustedResetAt, new Date(nowMs + 3_600_000).toISOString());
});
