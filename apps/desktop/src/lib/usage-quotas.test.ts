import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import type { ProviderQuotaSnapshot } from "./ipc/types.ts";
import {
  formatQuotaErrorSummary,
  formatQuotaWindowLabel,
  groupQuotaWindows,
  parseQuotaWindow,
  partitionAndSortQuotas,
  peakQuotaUsagePercent,
  resolveQuotaStatus,
} from "./usage-quotas.ts";

function makeSnap(partial: Partial<ProviderQuotaSnapshot>): ProviderQuotaSnapshot {
  return {
    provider: "codex",
    account_label: null,
    windows: [],
    credits_remaining: null,
    error: null,
    updated_at: "2026-12-11T07:00:00Z",
    ...partial,
  };
}

describe("usage-quotas partitioning & error normalization", () => {
  it("hides unauthenticated and API-key siblings while ranking active quotas by peak usage", () => {
    const snapshots: ProviderQuotaSnapshot[] = [
      makeSnap({
        provider: "claude_code",
        status: "unauthenticated",
        error: "Claude OAuth credentials not found",
      }),
      makeSnap({
        provider: "codex",
        status: "unsupported_auth",
        error: "Codex using API key (no subscription quota)",
      }),
      makeSnap({
        provider: "antigravity",
        status: "ready",
        account_label: "a@example.com",
        windows: [
          { label: "Gemini · 5h", used_percent: 25, resets_at: null },
          { label: "Claude · 5h", used_percent: 82, resets_at: null },
          { label: "Mystery", used_percent: 99, resets_at: null, unknown: true },
        ],
      }),
      makeSnap({
        provider: "codex",
        status: "ready",
        account_slot_id: "slot_1",
        account_label: "work@example.com (PLUS)",
        windows: [{ label: "5h", used_percent: 91, resets_at: null }],
      }),
      makeSnap({
        provider: "claude_code",
        status: "error",
        account_label: "Claude MAX",
        error: "HTTP 401 Unauthorized",
      }),
    ];

    const res = partitionAndSortQuotas(snapshots);
    assert.equal(res.inactiveCount, 2);
    assert.equal(res.errors.length, 1);
    assert.equal(res.errors[0].provider, "claude_code");

    assert.equal(res.active.length, 2);
    assert.equal(res.active[0].provider, "codex");
    assert.equal(peakQuotaUsagePercent(res.active[0]), 91);
    // unknown window (99%) must be ignored when computing peak usage (82%)
    assert.equal(res.active[1].provider, "antigravity");
    assert.equal(peakQuotaUsagePercent(res.active[1]), 82);
  });

  it("falls back cleanly for legacy daemon payloads without explicit status", () => {
    assert.equal(
      resolveQuotaStatus(makeSnap({ provider: "claude_code", error: "Claude OAuth credentials not found" })),
      "unauthenticated",
    );
    assert.equal(
      resolveQuotaStatus(makeSnap({ provider: "codex", error: "Codex using API key (no subscription quota)" })),
      "unsupported_auth",
    );
    assert.equal(
      resolveQuotaStatus(makeSnap({ provider: "antigravity", error: "agy /usage timed out" })),
      "error",
    );
    assert.equal(
      resolveQuotaStatus(makeSnap({ provider: "antigravity", credits_remaining: 40 })),
      "ready",
    );
  });

  it("maps error categories to stable localized message keys", () => {
    const identity = (k: string) => k;
    assert.equal(
      formatQuotaErrorSummary(makeSnap({ error: "HTTP 401" }), identity),
      "usage.quotaErrorAuthExpired",
    );
    assert.equal(
      formatQuotaErrorSummary(makeSnap({ error: "HTTP 429 Too Many Requests" }), identity),
      "usage.quotaErrorRateLimited",
    );
    assert.equal(
      formatQuotaErrorSummary(makeSnap({ error: "agy /usage timed out" }), identity),
      "usage.quotaErrorTimeout",
    );
    assert.equal(
      formatQuotaErrorSummary(
        makeSnap({ error: "another Antigravity probe is already in progress" }),
        identity,
      ),
      "usage.quotaErrorBusy",
    );
    assert.equal(
      formatQuotaErrorSummary(makeSnap({ error: "HTTP 503 Service Unavailable" }), identity),
      "usage.quotaErrorUnavailable",
    );
    assert.equal(
      formatQuotaErrorSummary(makeSnap({ error: "unexpected json failure" }), identity),
      "usage.quotaErrorGeneric",
    );
  });
});

describe("quota window parsing, grouping & stacked layout parity", () => {
  const translateIdentity = (k: string) => k;

  it("groups Antigravity windows by model group, removes Limit Remaining contradiction, and preserves rawLabel", () => {
    const rawWindows = [
      { label: "Gemini Models · Weekly Limit Remaining", used_percent: 33, resets_at: null },
      { label: "Gemini Models · Five Hour Limit Remaining", used_percent: 2, resets_at: null },
      { label: "Claude and GPT models · Weekly Limit Remaining", used_percent: 0, resets_at: null },
      { label: "Claude and GPT models · Five Hour Limit Remaining", used_percent: 0, resets_at: null },
    ];
    const groups = groupQuotaWindows("antigravity", rawWindows);
    assert.equal(groups.length, 2);

    assert.equal(groups[0].group, "Gemini Models");
    assert.equal(groups[0].windows.length, 2);
    assert.equal(groups[0].windows[0].kind, "weekly");
    assert.equal(groups[0].windows[0].rawLabel, "Gemini Models · Weekly Limit Remaining");
    assert.equal(formatQuotaWindowLabel(groups[0].windows[0], translateIdentity), "usage.windowWeekly");
    assert.equal(groups[0].windows[1].kind, "five_hour");
    assert.equal(groups[0].windows[1].rawLabel, "Gemini Models · Five Hour Limit Remaining");
    assert.equal(formatQuotaWindowLabel(groups[0].windows[1], translateIdentity), "usage.windowFiveHour");

    assert.equal(groups[1].group, "Claude & GPT Models");
    assert.equal(groups[1].windows.length, 2);
    assert.equal(groups[1].windows[0].kind, "weekly");
    assert.equal(groups[1].windows[1].kind, "five_hour");

    for (const g of groups) {
      for (const item of g.windows) {
        const display = formatQuotaWindowLabel(item, translateIdentity);
        assert.ok(!display.toLowerCase().includes("remaining"));
      }
    }
  });

  it("strips redundant provider prefixes from Codex and Claude Code into ungrouped lists", () => {
    const codexGroups = groupQuotaWindows("codex", [
      { label: "Codex · 5-Hour Window", used_percent: 12, resets_at: null },
      { label: "Codex · Weekly Window", used_percent: 45, resets_at: null },
      { label: "Codex · Rate Window", used_percent: 18, resets_at: null },
    ]);
    assert.equal(codexGroups.length, 1);
    assert.equal(codexGroups[0].group, null);
    assert.deepEqual(
      codexGroups[0].windows.map((w) => w.kind),
      ["five_hour", "weekly", "rate_limit"],
    );

    const claudeGroups = groupQuotaWindows("claude_code", [
      { label: "Claude · 5-Hour Window", used_percent: 8, resets_at: null },
      { label: "Claude · Weekly Window", used_percent: 30, resets_at: null },
      { label: "Claude · Weekly Opus", used_percent: 10, resets_at: null },
    ]);
    assert.equal(claudeGroups.length, 1);
    assert.equal(claudeGroups[0].group, null);
    assert.deepEqual(
      claudeGroups[0].windows.map((w) => w.kind),
      ["five_hour", "weekly", "weekly_opus"],
    );
  });

  it("falls back cleanly for custom or future window & group labels without losing identity", () => {
    const customGrouped = parseQuotaWindow("antigravity", {
      label: "Vertex Preview · Burst Limit Remaining",
      used_percent: 5,
      resets_at: null,
    });
    assert.equal(customGrouped.group, "Vertex Preview");
    assert.equal(customGrouped.kind, "custom");
    assert.equal(customGrouped.fallbackLabel, "Burst");
    assert.equal(formatQuotaWindowLabel(customGrouped, translateIdentity), "Burst");

    const customDaily = parseQuotaWindow("codex", {
      label: "Daily Window",
      used_percent: 20,
      resets_at: null,
    });
    assert.equal(customDaily.group, null);
    assert.equal(customDaily.kind, "custom");
    assert.equal(customDaily.fallbackLabel, "Daily");

    const shortFiveHour = parseQuotaWindow("codex", {
      label: "5h",
      used_percent: 15,
      resets_at: null,
    });
    assert.equal(shortFiveHour.group, null);
    assert.equal(shortFiveHour.kind, "five_hour");
    assert.equal(formatQuotaWindowLabel(shortFiveHour, translateIdentity), "usage.windowFiveHour");
  });

  it("renders stacked non-truncating quota rows in HostUsageSection while preserving rawLabel forecast keys", () => {
    const src = readFileSync(
      resolve(dirname(fileURLToPath(import.meta.url)), "../components/settings/host-usage-section.tsx"),
      "utf8",
    );
    assert.match(src, /\bgroupQuotaWindows\b/);
    assert.match(src, /\bformatQuotaWindowLabel\b/);
    assert.match(src, /data-slot="quota-group-heading"/);
    assert.match(src, /data-slot="quota-window-row"/);
    assert.match(src, /data-slot="quota-window-label"/);
    assert.match(src, /data-slot="quota-window-label"[\s\S]{0,160}break-words/);
    assert.doesNotMatch(src, /data-slot="quota-window-label"[\s\S]{0,160}\btruncate\b/);
    assert.doesNotMatch(src, /\bw-\[(?:100|140)px\]/);
    assert.doesNotMatch(src, /@lg:w-\[210px\]/);
    assert.match(src, /forecastByKey\.get\(\s*`\$\{q\.provider\}::\$\{q\.account_slot_id \?\? ""\}::\$\{parsed\.rawLabel\}`/);
    assert.match(src, /forecastByKey\.get\(`\$\{q\.provider\}::::\$\{parsed\.rawLabel\}`\)/);
  });

  it("orders Gemini Models before Claude & GPT Models regardless of backend emission order", () => {
    const rawReversed = [
      { label: "Claude and GPT models · Weekly Limit Remaining", used_percent: 10, resets_at: null },
      { label: "Gemini Models · Weekly Limit Remaining", used_percent: 42, resets_at: null },
    ];
    const groups = groupQuotaWindows("antigravity", rawReversed);
    assert.equal(groups.length, 2);
    assert.equal(groups[0].group, "Gemini Models");
    assert.equal(groups[1].group, "Claude & GPT Models");
  });

  it("renders side-by-side 2-column quota groups and non-overflowing spend values in HostUsageSection", () => {
    const src = readFileSync(
      resolve(dirname(fileURLToPath(import.meta.url)), "../components/settings/host-usage-section.tsx"),
      "utf8",
    );
    assert.match(src, /data-slot=\{windowGroups\.length >= 2 \? "quota-group-grid" : undefined\}/);
    assert.match(src, /@lg:grid-cols-2/);
    assert.doesNotMatch(src, /\bw-\[68px\]/);
    assert.match(src, /data-slot="usage-breakdown-value"/);
    assert.match(src, /minWidth:\s*`\$\{breakdownValueMinWidthCh\}ch`/);
    assert.match(src, /data-slot="usage-breakdown-value"[\s\S]{0,160}whitespace-nowrap/);
    assert.match(src, /minimumFractionDigits:\s*2,\s*maximumFractionDigits:\s*2/);
  });
});
