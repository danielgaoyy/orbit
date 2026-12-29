import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  DEFAULT_COMPOSER_FOOTER_METRICS,
  composerFooterMetricsEqual,
  computeAverageTtftMs,
  computeCacheHitPercent,
  computeTotalTokens,
  filterRelevantQuotaWindows,
  formatCompactTokens,
  formatCostUsd,
  formatDurationShortMs,
  formatExactTokens,
  formatTpsLabel,
  formatTtftLabel,
  isComposerFooterMetricsCustomized,
  isWeeklyQuotaWindow,
  normalizeComposerFooterMetrics,
  resolveEffectiveSessionStats,
  resolveFooterDensityTier,
  resolveQuotaPillPresentation,
  resolveQuotaSummary,
  splitDurationParts,
} from "./composer-footer-prefs.ts";

describe("composer-footer-prefs", () => {
  it("normalizes missing, partial, and malformed metric preferences safely", () => {
    assert.deepEqual(normalizeComposerFooterMetrics(undefined), DEFAULT_COMPOSER_FOOTER_METRICS);
    assert.deepEqual(normalizeComposerFooterMetrics(null), DEFAULT_COMPOSER_FOOTER_METRICS);
    assert.deepEqual(normalizeComposerFooterMetrics("bad"), DEFAULT_COMPOSER_FOOTER_METRICS);

    assert.deepEqual(
      normalizeComposerFooterMetrics({
        tps: false,
        cost: true,
        cache: "yes",
        tokens: 1,
      }),
      {
        ...DEFAULT_COMPOSER_FOOTER_METRICS,
        tps: false,
        cost: true,
        quota: true,
      },
    );
  });

  it("tracks customization and equality accurately", () => {
    const base = { ...DEFAULT_COMPOSER_FOOTER_METRICS };
    assert.equal(isComposerFooterMetricsCustomized(base), false);
    assert.equal(composerFooterMetricsEqual(base, DEFAULT_COMPOSER_FOOTER_METRICS), true);

    const modified = { ...base, ttft: true };
    assert.equal(isComposerFooterMetricsCustomized(modified), true);
    assert.equal(composerFooterMetricsEqual(base, modified), false);
  });

  it("formats TPS with streaming prefix and precision thresholds", () => {
    assert.equal(formatTpsLabel(null), null);
    assert.equal(formatTpsLabel(0), null);
    assert.equal(formatTpsLabel(-5), null);
    assert.equal(formatTpsLabel(Number.NaN), null);
    assert.equal(formatTpsLabel(4.84), "4.8 tok/s");
    assert.equal(formatTpsLabel(9.94, true), "~9.9 tok/s");
    assert.equal(formatTpsLabel(68.4), "68 tok/s");
    assert.equal(formatTpsLabel(74.2, true), "~74 tok/s");
  });

  it("formats TTFT, durations, compact tokens, cache hits, and USD costs", () => {
    assert.equal(formatTtftLabel(null), null);
    assert.equal(formatTtftLabel(0), null);
    assert.equal(formatTtftLabel(820), "820ms");
    assert.equal(formatTtftLabel(1240), "1.2s");
    assert.equal(formatTtftLabel(12_400), "12s");

    assert.equal(formatDurationShortMs(null), null);
    assert.equal(formatDurationShortMs(650), "650ms");
    assert.equal(formatDurationShortMs(4200), "4.2s");
    assert.equal(formatDurationShortMs(74_000), "1m 14s");

    assert.equal(formatCompactTokens(null), "0");
    assert.equal(formatCompactTokens(842), "842");
    assert.equal(formatCompactTokens(1_240), "1.2k");
    assert.equal(formatCompactTokens(148_200), "148k");
    assert.equal(formatCompactTokens(2_796_541), "2.8M");
    assert.equal(formatCompactTokens(12_400_000), "12M");
    assert.equal(formatExactTokens(2_796_541), "2,796,541");
    assert.equal(computeTotalTokens(74_236, 19_713, 2_702_592), 2_796_541);
    assert.equal(computeTotalTokens(1_000, 200, 3_000, 500), 4_700);

    assert.equal(computeCacheHitPercent(1000, 0), null);
    assert.equal(computeCacheHitPercent(0, 0), null);
    assert.equal(computeCacheHitPercent(2500, 7500), 75);
    assert.equal(computeCacheHitPercent(74_236, 2_702_592), 97);
    assert.equal(computeCacheHitPercent(1_000, 8_000, 1_000), 80);
    assert.equal(computeCacheHitPercent(0, 1000), 100);

    assert.equal(computeAverageTtftMs(0, 0, null), null);
    assert.equal(computeAverageTtftMs(2_400, 4, 800), 600);
    assert.equal(computeAverageTtftMs(0, 0, 820), 820);

    assert.deepEqual(splitDurationParts(0), null);
    assert.deepEqual(splitDurationParts(85), { kind: "ms", ms: 85 });
    assert.deepEqual(splitDurationParts(600), { kind: "sec", sec: "0.6" });
    assert.deepEqual(splitDurationParts(106_000), { kind: "minSec", mins: 1, secs: 46 });
    assert.deepEqual(splitDurationParts(3_900_000), { kind: "hourMin", hours: 1, mins: 5 });

    assert.equal(formatCostUsd(0), null);
    assert.equal(formatCostUsd(0.0042), "$0.004");
    assert.equal(formatCostUsd(0.148), "$0.15");
    assert.equal(formatCostUsd(12.34), "$12.3");
  });

  it("resolves effective session stats for both modern session_stats and legacy snapshots", () => {
    const modern = resolveEffectiveSessionStats({
      last_turn: { output_tps: 200 },
      session_usage: {
        turns: 1,
        input_tokens: 74_236,
        output_tokens: 19_713,
        cache_read_tokens: 2_702_592,
        cache_write_tokens: 0,
        estimated_cost_usd: 0.18,
        cache_savings_usd: 0.09,
      },
      session_stats: {
        turns: 1,
        steps: 42,
        model_duration_ms: 106_000,
        tool_duration_ms: 333_000,
        active_generation_ms: 80_000,
        ttft_sum_ms: 25_200,
        ttft_samples: 42,
        output_tps: 248,
        input_tokens: 74_236,
        output_tokens: 19_713,
        cache_read_tokens: 2_702_592,
        cache_write_tokens: 0,
        cache_hit_pct: 97,
        latest_cache_hit_pct: 99,
        cache_reset_count: 1,
        cost_usd: 0.18,
        cache_savings_usd: 0.09,
        cost_is_official: true,
      },
    });
    assert.equal(modern?.steps, 42);
    assert.equal(modern?.output_tps, 248);
    assert.equal(modern?.cost_is_official, true);
    assert.equal(modern?.cache_hit_pct, 97);
    assert.equal(modern?.latest_cache_hit_pct, 99);
    assert.equal(modern?.cache_reset_count, 1);

    // Authoritative Rust `cache_hit_pct` takes precedence over raw totals that include estimated fallbacks.
    const estimatedExcluded = resolveEffectiveSessionStats({
      last_turn: {
        input_tokens: 5_793,
        cache_read_tokens: 0,
        is_estimated: true,
      },
      session_usage: {
        turns: 3,
        input_tokens: 111_284,
        output_tokens: 11_950,
        cache_read_tokens: 557_934,
        cache_write_tokens: 0,
        estimated_cost_usd: 0.47,
        cache_savings_usd: 1.0,
      },
      session_stats: {
        turns: 3,
        steps: 9,
        model_duration_ms: 72_000,
        tool_duration_ms: 21_000,
        active_generation_ms: 28_000,
        ttft_sum_ms: 37_000,
        ttft_samples: 8,
        output_tps: 110,
        input_tokens: 111_284,
        output_tokens: 11_950,
        cache_read_tokens: 557_934,
        cache_write_tokens: 0,
        cache_hit_pct: 84,
        latest_cache_hit_pct: 94,
        cache_reset_count: 0,
        cost_usd: 0.47,
        cache_savings_usd: 1.0,
        cost_is_official: false,
      },
    });
    assert.equal(estimatedExcluded?.cache_hit_pct, 84);
    assert.equal(estimatedExcluded?.latest_cache_hit_pct, 94);
    assert.equal(estimatedExcluded?.cache_reset_count, 0);

    const legacy = resolveEffectiveSessionStats({
      last_turn: {
        output_tps: 68.4,
        ttft_ms: 820,
        active_generation_ms: 4200,
        input_tokens: 1_000,
        cache_read_tokens: 9_000,
        cost_is_official: false,
        is_estimated: false,
      },
      session_usage: {
        turns: 3,
        input_tokens: 12_000,
        output_tokens: 900,
        cache_read_tokens: 9_000,
        cache_write_tokens: 300,
        estimated_cost_usd: 0.05,
        cache_savings_usd: 0.02,
      },
    });
    assert.equal(legacy?.turns, 3);
    assert.equal(legacy?.steps, 0);
    assert.equal(legacy?.output_tps, 68.4);
    assert.equal(legacy?.ttft_sum_ms, 820);
    assert.equal(legacy?.ttft_samples, 1);
    assert.equal(legacy?.cache_hit_pct, 42);
    assert.equal(legacy?.latest_cache_hit_pct, 90);
    assert.equal(legacy?.cache_reset_count, 0);
  });

  it("resolves footer width density breakpoints cleanly", () => {
    assert.equal(resolveFooterDensityTier(0), "full");
    assert.equal(resolveFooterDensityTier(740), "full");
    assert.equal(resolveFooterDensityTier(560), "full");
    assert.equal(resolveFooterDensityTier(559), "medium");
    assert.equal(resolveFooterDensityTier(440), "medium");
    assert.equal(resolveFooterDensityTier(439), "compact");
  });

  it("summarizes bottleneck provider quota windows and thresholds accurately", () => {
    assert.equal(resolveQuotaSummary(null), null);
    assert.equal(resolveQuotaSummary({ windows: [], credits_remaining: null }), null);
    assert.equal(
      resolveQuotaSummary({
        windows: [{ used_percent: 50, unknown: true }],
        credits_remaining: null,
      }),
      null,
    );

    assert.deepEqual(
      resolveQuotaSummary({
        windows: [
          { used_percent: 32 },
          { used_percent: 61.4 },
          { used_percent: 99, unknown: true },
        ],
        credits_remaining: 42.5,
      }),
      {
        remainingPercent: 39,
        severity: "normal",
        creditsRemaining: 42.5,
        isWeekly: false,
      },
    );

    assert.deepEqual(
      resolveQuotaSummary({
        windows: [{ used_percent: 76 }],
        credits_remaining: null,
      }),
      {
        remainingPercent: 24,
        severity: "warning",
        creditsRemaining: null,
        isWeekly: false,
      },
    );

    assert.deepEqual(
      resolveQuotaSummary({
        windows: [{ used_percent: 91.2 }],
        credits_remaining: null,
      }),
      {
        remainingPercent: 9,
        severity: "danger",
        creditsRemaining: null,
        isWeekly: false,
      },
    );

    assert.deepEqual(
      resolveQuotaSummary({
        windows: [],
        credits_remaining: 15,
      }),
      {
        remainingPercent: null,
        severity: "normal",
        creditsRemaining: 15,
        isWeekly: false,
      },
    );
  });

  it("scopes multi-pool quota summary to the active model family without false 0% alerts", () => {
    const agySnapshot = {
      provider: "antigravity",
      windows: [
        { label: "Gemini Models · Weekly Limit Remaining", used_percent: 20 },
        { label: "Gemini Models · Five Hour Limit Remaining", used_percent: 5 },
        { label: "Claude and GPT models · Weekly Limit Remaining", used_percent: 100 },
        { label: "Claude and GPT models · Five Hour Limit Remaining", used_percent: 100 },
      ],
      credits_remaining: null,
    };

    // Gemini 4 Neon must NOT show 0% remaining when only Claude & GPT pool is exhausted.
    assert.deepEqual(
      resolveQuotaSummary(agySnapshot, { provider: "antigravity", model: "gemini-4-neon-xhigh" }),
      {
        remainingPercent: 80,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Selecting Claude Opus on Antigravity scopes to the Claude & GPT pool and reports 0% danger.
    assert.deepEqual(
      resolveQuotaSummary(agySnapshot, { provider: "antigravity", model: "claude-opus-4-6" }),
      {
        remainingPercent: 0,
        severity: "danger",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Omitted or unrecognized model on Antigravity picks the healthiest sibling pool (80%, not 0%).
    assert.deepEqual(
      resolveQuotaSummary(agySnapshot, { provider: "antigravity", model: null }),
      {
        remainingPercent: 80,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );
    assert.deepEqual(
      resolveQuotaSummary(agySnapshot, { provider: "antigravity", model: "custom-unknown-model" }),
      {
        remainingPercent: 80,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Claude Code Sonnet ignores exhausted Weekly Opus window.
    const claudeSnapshot = {
      provider: "claude_code",
      windows: [
        { label: "Claude · 5-Hour Window", used_percent: 15 },
        { label: "Claude · Weekly Window", used_percent: 30 },
        { label: "Claude · Weekly Opus", used_percent: 100 },
      ],
      credits_remaining: null,
    };
    assert.deepEqual(
      resolveQuotaSummary(claudeSnapshot, { provider: "claude_code", model: "claude-sonnet-4-6" }),
      {
        remainingPercent: 70,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );
    assert.deepEqual(
      resolveQuotaSummary(claudeSnapshot, { provider: "claude_code", model: "claude-opus-4-6" }),
      {
        remainingPercent: 0,
        severity: "danger",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Fallback: without model context or when no pool label matches, all windows remain included.
    assert.equal(
      filterRelevantQuotaWindows(agySnapshot.windows, { provider: "antigravity", model: null })
        .length,
      4,
    );
    assert.equal(
      filterRelevantQuotaWindows(agySnapshot.windows, {
        provider: "antigravity",
        model: "unknown-model",
      }).length,
      4,
    );
  });

  it("displays fixed weekly quota in Composer rather than min(weekly, 5h) and falls back cleanly", () => {
    assert.equal(
      isWeeklyQuotaWindow({ label: "Gemini Models · Weekly Limit Remaining", used_percent: 10 }),
      true,
    );
    assert.equal(
      isWeeklyQuotaWindow({ label: "Gemini Models · Five Hour Limit Remaining", used_percent: 90 }),
      false,
    );
    assert.equal(
      isWeeklyQuotaWindow({ label: "Codex · Weekly Window", used_percent: 25 }),
      true,
    );
    assert.equal(
      isWeeklyQuotaWindow({ label: "Claude · 5-Hour Window", used_percent: 95 }),
      false,
    );

    // Antigravity: tighter 5-hour window MUST NOT override weekly remaining percentage.
    const agyTightFiveHour = {
      provider: "antigravity",
      windows: [
        { label: "Gemini Models · Weekly Limit Remaining", used_percent: 15 },
        { label: "Gemini Models · Five Hour Limit Remaining", used_percent: 95 },
        { label: "Claude and GPT models · Weekly Limit Remaining", used_percent: 12 },
        { label: "Claude and GPT models · Five Hour Limit Remaining", used_percent: 90 },
      ],
      credits_remaining: null,
    };
    assert.deepEqual(
      resolveQuotaSummary(agyTightFiveHour, {
        provider: "antigravity",
        model: "gemini-4-neon-xhigh",
      }),
      {
        remainingPercent: 85,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );
    assert.deepEqual(
      resolveQuotaSummary(agyTightFiveHour, {
        provider: "antigravity",
        model: "claude-opus-4-6",
      }),
      {
        remainingPercent: 88,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Codex: always prefers Weekly Window over tighter 5-Hour Window.
    const codexTightFiveHour = {
      provider: "codex",
      windows: [
        { label: "Codex · 5-Hour Window", used_percent: 92 },
        { label: "Codex · Weekly Window", used_percent: 25 },
      ],
      credits_remaining: null,
    };
    assert.deepEqual(
      resolveQuotaSummary(codexTightFiveHour, { provider: "codex", model: "gpt-5.4" }),
      {
        remainingPercent: 75,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Claude Code: Sonnet shows Weekly Window even when 5-Hour is nearly exhausted and Opus is 0%.
    const claudeTightFiveHour = {
      provider: "claude_code",
      windows: [
        { label: "Claude · 5-Hour Window", used_percent: 95 },
        { label: "Claude · Weekly Window", used_percent: 20 },
        { label: "Claude · Weekly Opus", used_percent: 60 },
      ],
      credits_remaining: null,
    };
    assert.deepEqual(
      resolveQuotaSummary(claudeTightFiveHour, {
        provider: "claude_code",
        model: "claude-sonnet-4-6",
      }),
      {
        remainingPercent: 80,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );
    // Opus still ignores 5-Hour (5%) and reflects its weekly cadence (40%).
    assert.deepEqual(
      resolveQuotaSummary(claudeTightFiveHour, {
        provider: "claude_code",
        model: "claude-opus-4-6",
      }),
      {
        remainingPercent: 40,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: true,
      },
    );

    // Graceful fallback: when weekly window is absent or unknown, falls back to 5-Hour window and marks isWeekly=false.
    assert.deepEqual(
      resolveQuotaSummary(
        {
          provider: "antigravity",
          windows: [
            { label: "Gemini Models · Weekly Limit Remaining", used_percent: 0, unknown: true },
            { label: "Gemini Models · Five Hour Limit Remaining", used_percent: 35 },
          ],
          credits_remaining: null,
        },
        { provider: "antigravity", model: "gemini-4-neon" },
      ),
      {
        remainingPercent: 65,
        severity: "normal",
        creditsRemaining: null,
        isWeekly: false,
      },
    );
  });

  it("never paints healthy remaining quota (e.g. 78%) danger red due to stale failover or slot exhaustion", () => {
    // Regression: 78% remaining alongside active failover / stale slot exhaustion must stay normal.
    assert.deepEqual(
      resolveQuotaPillPresentation({
        summary: { remainingPercent: 78, severity: "normal", creditsRemaining: null, isWeekly: true },
        isSlotExhausted: true,
        hasFailoverForSlot: true,
      }),
      {
        visible: true,
        effectiveRemaining: 78,
        creditsRemaining: null,
        isZeroExhausted: false,
        isWeekly: true,
        severity: "normal",
      },
    );

    // Warning and danger thresholds still derive accurately from displayed remaining balance.
    assert.equal(
      resolveQuotaPillPresentation({
        summary: { remainingPercent: 18, severity: "warning", creditsRemaining: null, isWeekly: true },
        isSlotExhausted: true,
        hasFailoverForSlot: true,
      }).severity,
      "warning",
    );
    assert.equal(
      resolveQuotaPillPresentation({
        summary: { remainingPercent: 8, severity: "danger", creditsRemaining: null, isWeekly: false },
        isSlotExhausted: false,
        hasFailoverForSlot: false,
      }).severity,
      "danger",
    );

    // Explicit 0% window marks zero-exhausted warning pill cleanly.
    assert.deepEqual(
      resolveQuotaPillPresentation({
        summary: { remainingPercent: 0, severity: "danger", creditsRemaining: null, isWeekly: true },
        isSlotExhausted: false,
        hasFailoverForSlot: false,
      }),
      {
        visible: true,
        effectiveRemaining: 0,
        creditsRemaining: null,
        isZeroExhausted: true,
        isWeekly: true,
        severity: "danger",
      },
    );

    // When quota snapshot is missing, active failover or slot exhaustion falls back to 0% exhausted.
    assert.deepEqual(
      resolveQuotaPillPresentation({
        summary: null,
        isSlotExhausted: false,
        hasFailoverForSlot: true,
      }),
      {
        visible: true,
        effectiveRemaining: 0,
        creditsRemaining: null,
        isZeroExhausted: true,
        isWeekly: false,
        severity: "danger",
      },
    );

    // Credits-only snapshot stays visible and normal when not exhausted.
    assert.deepEqual(
      resolveQuotaPillPresentation({
        summary: { remainingPercent: null, severity: "normal", creditsRemaining: 12, isWeekly: false },
        isSlotExhausted: false,
        hasFailoverForSlot: false,
      }),
      {
        visible: true,
        effectiveRemaining: null,
        creditsRemaining: 12,
        isZeroExhausted: false,
        isWeekly: false,
        severity: "normal",
      },
    );

    // Empty state stays hidden.
    assert.equal(
      resolveQuotaPillPresentation({
        summary: null,
        isSlotExhausted: false,
        hasFailoverForSlot: false,
      }).visible,
      false,
    );
  });
});
