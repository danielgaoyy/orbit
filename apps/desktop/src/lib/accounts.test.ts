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
  resolveActiveSlotForAgent,
  resolveEffectiveFailoverCandidates,
  resolveRefreshLoginTargetSlot,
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
