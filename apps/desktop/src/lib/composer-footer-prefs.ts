/**
 * Pure formatting helpers & user display preferences for the Composer Footer Bar.
 *
 * Intentionally DOM- and React-free so unit tests run directly in Node (`--experimental-strip-types`).
 */

export const COMPOSER_FOOTER_METRIC_KEYS = [
  "tps",
  "ttft",
  "tokens",
  "cache",
  "cost",
  "quota",
  "branch",
  "context",
] as const;

export type ComposerFooterMetricKey = (typeof COMPOSER_FOOTER_METRIC_KEYS)[number];

export type ComposerFooterMetricsPref = Record<ComposerFooterMetricKey, boolean>;

export const DEFAULT_COMPOSER_FOOTER_METRICS: Readonly<ComposerFooterMetricsPref> = {
  tps: true,
  ttft: false,
  tokens: true,
  cache: true,
  cost: true,
  quota: true,
  branch: true,
  context: true,
};

export function normalizeComposerFooterMetrics(raw: unknown): ComposerFooterMetricsPref {
  const src = raw && typeof raw === "object" ? (raw as Record<string, unknown>) : {};
  return {
    tps: typeof src.tps === "boolean" ? src.tps : DEFAULT_COMPOSER_FOOTER_METRICS.tps,
    ttft: typeof src.ttft === "boolean" ? src.ttft : DEFAULT_COMPOSER_FOOTER_METRICS.ttft,
    tokens: typeof src.tokens === "boolean" ? src.tokens : DEFAULT_COMPOSER_FOOTER_METRICS.tokens,
    cache: typeof src.cache === "boolean" ? src.cache : DEFAULT_COMPOSER_FOOTER_METRICS.cache,
    cost: typeof src.cost === "boolean" ? src.cost : DEFAULT_COMPOSER_FOOTER_METRICS.cost,
    quota: typeof src.quota === "boolean" ? src.quota : DEFAULT_COMPOSER_FOOTER_METRICS.quota,
    branch: typeof src.branch === "boolean" ? src.branch : DEFAULT_COMPOSER_FOOTER_METRICS.branch,
    context: typeof src.context === "boolean" ? src.context : DEFAULT_COMPOSER_FOOTER_METRICS.context,
  };
}

export function composerFooterMetricsEqual(
  a: Readonly<ComposerFooterMetricsPref>,
  b: Readonly<ComposerFooterMetricsPref>,
): boolean {
  for (const key of COMPOSER_FOOTER_METRIC_KEYS) {
    if (a[key] !== b[key]) return false;
  }
  return true;
}

export function isComposerFooterMetricsCustomized(
  pref: Readonly<ComposerFooterMetricsPref>,
): boolean {
  return !composerFooterMetricsEqual(pref, DEFAULT_COMPOSER_FOOTER_METRICS);
}

/** Format output tokens per second (`~74 tok/s` when estimated during streaming, `68 tok/s` settled). */
export function formatTpsLabel(
  tps: number | null | undefined,
  isEstimated = false,
): string | null {
  if (typeof tps !== "number" || !Number.isFinite(tps) || tps <= 0) return null;
  const formatted = tps < 10 ? tps.toFixed(1) : String(Math.round(tps));
  return `${isEstimated ? "~" : ""}${formatted} tok/s`;
}

/** Format Time-to-First-Token (`820ms`, `1.2s`, `12s`). */
export function formatTtftLabel(ttftMs: number | null | undefined): string | null {
  if (typeof ttftMs !== "number" || !Number.isFinite(ttftMs) || ttftMs <= 0) return null;
  if (ttftMs < 1000) return `${Math.round(ttftMs)}ms`;
  if (ttftMs < 10_000) return `${(ttftMs / 1000).toFixed(1)}s`;
  return `${Math.round(ttftMs / 1000)}s`;
}

/** Format token counts compactly (`842`, `1.2k`, `148k`, `2.8M`, `12M`). */
export function formatCompactTokens(tokens: number | null | undefined): string {
  if (typeof tokens !== "number" || !Number.isFinite(tokens) || tokens <= 0) return "0";
  if (tokens >= 10_000_000) return `${Math.round(tokens / 1_000_000)}M`;
  if (tokens >= 1_000_000) return `${(tokens / 1_000_000).toFixed(1)}M`;
  if (tokens >= 100_000) return `${Math.round(tokens / 1_000)}k`;
  if (tokens >= 1_000) return `${(tokens / 1_000).toFixed(1)}k`;
  return String(Math.round(tokens));
}

/** Format exact integer token count with thousands separators (`2,796,541`). */
export function formatExactTokens(tokens: number | null | undefined): string {
  if (typeof tokens !== "number" || !Number.isFinite(tokens) || tokens <= 0) return "0";
  return Math.round(tokens).toLocaleString("en-US");
}

/** Sum all token buckets safely into a non-negative integer total. */
export function computeTotalTokens(
  inputTokens: number,
  outputTokens: number,
  cacheReadTokens: number,
  cacheWriteTokens = 0,
): number {
  const safe = (v: number): number =>
    typeof v === "number" && Number.isFinite(v) && v > 0 ? Math.round(v) : 0;
  return safe(inputTokens) + safe(outputTokens) + safe(cacheReadTokens) + safe(cacheWriteTokens);
}

/**
 * Compute cache hit percentage (`cacheRead / (uncachedInput + cacheWrite + cacheRead)`),
 * or `null` when cache reads are zero/unavailable.
 */
export function computeCacheHitPercent(
  inputTokens: number,
  cacheReadTokens: number,
  cacheWriteTokens = 0,
): number | null {
  if (
    !Number.isFinite(inputTokens) ||
    !Number.isFinite(cacheReadTokens) ||
    cacheReadTokens <= 0
  ) {
    return null;
  }
  const safeInput = Math.max(0, inputTokens);
  const safeWrite =
    typeof cacheWriteTokens === "number" && Number.isFinite(cacheWriteTokens) && cacheWriteTokens > 0
      ? cacheWriteTokens
      : 0;
  const denom = safeInput + safeWrite + cacheReadTokens;
  if (denom <= 0) return null;
  return Math.min(100, Math.max(0, Math.round((cacheReadTokens / denom) * 100)));
}

/** Compute average TTFT across inference steps, falling back to single-turn TTFT when unset. */
export function computeAverageTtftMs(
  ttftSumMs: number | null | undefined,
  ttftSamples: number | null | undefined,
  fallbackTtftMs?: number | null,
): number | null {
  if (
    typeof ttftSumMs === "number" &&
    Number.isFinite(ttftSumMs) &&
    ttftSumMs > 0 &&
    typeof ttftSamples === "number" &&
    Number.isFinite(ttftSamples) &&
    ttftSamples > 0
  ) {
    return ttftSumMs / ttftSamples;
  }
  if (typeof fallbackTtftMs === "number" && Number.isFinite(fallbackTtftMs) && fallbackTtftMs > 0) {
    return fallbackTtftMs;
  }
  return null;
}

export type DurationParts =
  | { kind: "ms"; ms: number }
  | { kind: "sec"; sec: string }
  | { kind: "minSec"; mins: number; secs: number }
  | { kind: "hourMin"; hours: number; mins: number };

/** Decompose millisecond durations into localized formatting buckets without rounding overflow. */
export function splitDurationParts(ms: number | null | undefined): DurationParts | null {
  if (typeof ms !== "number" || !Number.isFinite(ms) || ms <= 0) return null;
  if (ms < 100) return { kind: "ms", ms: Math.round(ms) };
  const totalSec = ms / 1000;
  if (totalSec < 60) {
    const sec = totalSec < 10 ? totalSec.toFixed(1) : String(Math.round(totalSec));
    if (sec === "60") {
      return { kind: "minSec", mins: 1, secs: 0 };
    }
    return { kind: "sec", sec };
  }
  const roundedSec = Math.round(totalSec);
  if (roundedSec < 3600) {
    return {
      kind: "minSec",
      mins: Math.floor(roundedSec / 60),
      secs: roundedSec % 60,
    };
  }
  const roundedMins = Math.round(totalSec / 60);
  return {
    kind: "hourMin",
    hours: Math.floor(roundedMins / 60),
    mins: roundedMins % 60,
  };
}

export interface NormalizedSessionTelemetryStats {
  turns: number;
  steps: number;
  model_duration_ms: number;
  tool_duration_ms: number;
  active_generation_ms: number;
  ttft_sum_ms: number;
  ttft_samples: number;
  output_tps: number | null;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens: number;
  cache_hit_pct: number | null;
  latest_cache_hit_pct: number | null;
  cache_reset_count: number;
  cost_usd: number;
  cache_savings_usd: number;
  cost_is_official: boolean;
}

export interface SessionTelemetrySnapshotLike {
  last_turn?: {
    output_tps?: number | null;
    ttft_ms?: number | null;
    active_generation_ms?: number;
    total_duration_ms?: number;
    steps?: number;
    model_duration_ms?: number;
    tool_duration_ms?: number;
    ttft_sum_ms?: number;
    ttft_samples?: number;
    input_tokens?: number;
    output_tokens?: number;
    cache_read_tokens?: number;
    cache_write_tokens?: number;
    last_call_cache_hit_pct?: number | null;
    cache_reset_count?: number;
    estimated_cost_usd?: number;
    cost_is_official?: boolean;
    is_estimated?: boolean;
  } | null;
  session_usage: {
    turns: number;
    input_tokens: number;
    output_tokens: number;
    cache_read_tokens: number;
    cache_write_tokens: number;
    estimated_cost_usd: number;
    cache_savings_usd: number;
  };
  session_stats?: Partial<NormalizedSessionTelemetryStats> | null;
}

/**
 * Resolve unified session telemetry stats from modern `session_stats` when populated,
 * cleanly falling back to `session_usage` + `last_turn` for legacy daemons.
 */
export function resolveEffectiveSessionStats(
  snapshot: SessionTelemetrySnapshotLike | null | undefined,
): NormalizedSessionTelemetryStats | null {
  if (!snapshot) return null;
  const turn = snapshot.last_turn ?? null;
  const usage = snapshot.session_usage;
  const raw = snapshot.session_stats ?? null;

  const num = (v: unknown): number =>
    typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0;
  const pctOpt = (v: unknown): number | null =>
    typeof v === "number" && Number.isFinite(v)
      ? Math.min(100, Math.max(0, Math.round(v)))
      : null;

  const fallbackLatestPct = (): number | null => {
    if (!turn || turn.is_estimated) return null;
    const explicit = pctOpt(turn.last_call_cache_hit_pct);
    if (explicit !== null) return explicit;
    return computeCacheHitPercent(
      num(turn.input_tokens),
      num(turn.cache_read_tokens),
      num(turn.cache_write_tokens),
    );
  };

  if (raw) {
    const turns = num(raw.turns);
    const steps = num(raw.steps);
    const input_tokens = num(raw.input_tokens);
    const output_tokens = num(raw.output_tokens);
    const cache_read_tokens = num(raw.cache_read_tokens);
    const cache_write_tokens = num(raw.cache_write_tokens);
    const cost_usd = num(raw.cost_usd);
    const model_duration_ms = num(raw.model_duration_ms);
    const tool_duration_ms = num(raw.tool_duration_ms);
    const hasData =
      turns > 0 ||
      steps > 0 ||
      input_tokens > 0 ||
      output_tokens > 0 ||
      cache_read_tokens > 0 ||
      cache_write_tokens > 0 ||
      cost_usd > 0 ||
      model_duration_ms > 0 ||
      tool_duration_ms > 0;
    if (hasData) {
      const tps =
        typeof raw.output_tps === "number" && Number.isFinite(raw.output_tps) && raw.output_tps > 0
          ? raw.output_tps
          : typeof turn?.output_tps === "number" &&
              Number.isFinite(turn.output_tps) &&
              turn.output_tps > 0
            ? turn.output_tps
            : null;
      const cache_hit_pct =
        pctOpt(raw.cache_hit_pct) ??
        computeCacheHitPercent(input_tokens, cache_read_tokens, cache_write_tokens);
      const latest_cache_hit_pct =
        pctOpt(raw.latest_cache_hit_pct) ?? fallbackLatestPct();
      return {
        turns,
        steps,
        model_duration_ms,
        tool_duration_ms,
        active_generation_ms: num(raw.active_generation_ms),
        ttft_sum_ms: num(raw.ttft_sum_ms),
        ttft_samples: num(raw.ttft_samples),
        output_tps: tps,
        input_tokens,
        output_tokens,
        cache_read_tokens,
        cache_write_tokens,
        cache_hit_pct,
        latest_cache_hit_pct,
        cache_reset_count: num(raw.cache_reset_count),
        cost_usd,
        cache_savings_usd: num(raw.cache_savings_usd),
        cost_is_official: Boolean(raw.cost_is_official),
      };
    }
  }

  const turns = num(usage.turns) > 0 ? num(usage.turns) : turn ? 1 : 0;
  const input_tokens =
    num(usage.input_tokens) > 0 ? num(usage.input_tokens) : num(turn?.input_tokens);
  const output_tokens =
    num(usage.output_tokens) > 0 ? num(usage.output_tokens) : num(turn?.output_tokens);
  const cache_read_tokens =
    num(usage.cache_read_tokens) > 0 ? num(usage.cache_read_tokens) : num(turn?.cache_read_tokens);
  const cache_write_tokens =
    num(usage.cache_write_tokens) > 0
      ? num(usage.cache_write_tokens)
      : num(turn?.cache_write_tokens);
  const cost_usd =
    num(usage.estimated_cost_usd) > 0
      ? num(usage.estimated_cost_usd)
      : num(turn?.estimated_cost_usd);

  if (turns === 0 && input_tokens === 0 && output_tokens === 0 && cost_usd === 0 && !turn) {
    return null;
  }

  return {
    turns,
    steps: num(turn?.steps),
    model_duration_ms: num(turn?.model_duration_ms) || num(turn?.active_generation_ms),
    tool_duration_ms: num(turn?.tool_duration_ms),
    active_generation_ms: num(turn?.active_generation_ms),
    ttft_sum_ms: num(turn?.ttft_sum_ms) || num(turn?.ttft_ms),
    ttft_samples: num(turn?.ttft_samples) || (num(turn?.ttft_ms) > 0 ? 1 : 0),
    output_tps:
      typeof turn?.output_tps === "number" && Number.isFinite(turn.output_tps) && turn.output_tps > 0
        ? turn.output_tps
        : null,
    input_tokens,
    output_tokens,
    cache_read_tokens,
    cache_write_tokens,
    cache_hit_pct: computeCacheHitPercent(input_tokens, cache_read_tokens, cache_write_tokens),
    latest_cache_hit_pct: fallbackLatestPct(),
    cache_reset_count: num(turn?.cache_reset_count),
    cost_usd,
    cache_savings_usd: num(usage.cache_savings_usd),
    cost_is_official: Boolean(turn?.cost_is_official),
  };
}

/** Format positive USD cost (`$0.004`, `$0.14`, `$12.4`). */
export function formatCostUsd(usd: number | null | undefined): string | null {
  if (typeof usd !== "number" || !Number.isFinite(usd) || usd <= 0) return null;
  if (usd < 0.01) return `$${usd.toFixed(3)}`;
  if (usd < 10) return `$${usd.toFixed(2)}`;
  return `$${usd.toFixed(1)}`;
}

/** Format duration cleanly (`820ms`, `4.2s`, `1m 14s`). */
export function formatDurationShortMs(ms: number | null | undefined): string | null {
  if (typeof ms !== "number" || !Number.isFinite(ms) || ms <= 0) return null;
  if (ms < 1000) return `${Math.round(ms)}ms`;
  const totalSec = ms / 1000;
  if (totalSec < 60) return `${totalSec.toFixed(1)}s`;
  const mins = Math.floor(totalSec / 60);
  const secs = Math.round(totalSec % 60);
  return `${mins}m ${secs}s`;
}

export type FooterDensityTier = "full" | "medium" | "compact";

/** Resolve responsive footer density tier from measured composer width (`0` treated as `"full"` on initial paint). */
export function resolveFooterDensityTier(widthPx: number): FooterDensityTier {
  if (!Number.isFinite(widthPx) || widthPx <= 0 || widthPx >= 560) {
    return "full";
  }
  if (widthPx >= 440) {
    return "medium";
  }
  return "compact";
}

export type QuotaSeverity = "normal" | "warning" | "danger";

export interface QuotaSummaryView {
  /** Remaining percentage for the displayed cadence window (`0..100`), or `null` when unavailable. */
  remainingPercent: number | null;
  severity: QuotaSeverity;
  /** Remaining credits when reported cleanly (`>= 0`), or `null`. */
  creditsRemaining: number | null;
  /** `true` when `remainingPercent` was computed from weekly / 7-day cadence window(s). */
  isWeekly: boolean;
}

export interface QuotaWindowLike {
  label?: string;
  used_percent: number;
  unknown?: boolean;
}

export interface QuotaSummaryContext {
  provider?: string | null;
  model?: string | null;
}

/**
 * Filter multi-pool provider quota windows to those relevant to the active `(provider, model)` so
 * exhausting an unrelated model pool (e.g. Antigravity's `Claude & GPT Models` while running
 * Gemini, or Claude's `Weekly Opus` while running Sonnet/Haiku) never falsely flags the active
 * composer pill as `0%` remaining. Falls back to all windows when model context is absent or no
 * pool label matches.
 */
export function filterRelevantQuotaWindows<T extends QuotaWindowLike>(
  windows: readonly T[],
  context?: QuotaSummaryContext,
): readonly T[] {
  if (windows.length <= 1 || !context) return windows;
  const provider = (context.provider ?? "").trim().toLowerCase();
  const model = (context.model ?? "").trim().toLowerCase();
  if (!model) return windows;

  const labelOf = (w: T): string => (w.label ?? "").trim().toLowerCase();

  if (provider === "antigravity" || provider === "agy") {
    const isGeminiModel = model.includes("gemini");
    const isClaudeOrGptModel =
      model.includes("claude") ||
      model.includes("opus") ||
      model.includes("sonnet") ||
      model.includes("haiku") ||
      model.includes("gpt");

    if (isGeminiModel) {
      const matched = windows.filter((w) => {
        const lbl = labelOf(w);
        if (!lbl) return true;
        if (lbl.includes("gemini")) return true;
        if (
          lbl.includes("claude") ||
          lbl.includes("gpt") ||
          lbl.includes("opus") ||
          lbl.includes("sonnet")
        ) {
          return false;
        }
        return true;
      });
      if (matched.length > 0) return matched;
    } else if (isClaudeOrGptModel) {
      const matched = windows.filter((w) => {
        const lbl = labelOf(w);
        if (!lbl) return true;
        if (
          lbl.includes("claude") ||
          lbl.includes("gpt") ||
          lbl.includes("opus") ||
          lbl.includes("sonnet")
        ) {
          return true;
        }
        if (lbl.includes("gemini")) return false;
        return true;
      });
      if (matched.length > 0) return matched;
    }
  }

  if (provider === "claude_code" || provider === "claude") {
    const isOpus = model.includes("opus");
    if (!isOpus && (model.includes("sonnet") || model.includes("haiku"))) {
      const matched = windows.filter((w) => !labelOf(w).includes("opus"));
      if (matched.length > 0) return matched;
    }
  }

  return windows;
}

const WEEKLY_QUOTA_WINDOW_LABELS = new Set([
  "weekly",
  "7-day",
  "7 day",
  "7d",
  "seven day",
  "weekly limit",
  "weekly opus",
  "7-day opus",
  "seven day opus",
  "opus weekly",
  "opus weekly limit",
]);

/**
 * Return `true` when `window` represents a weekly / 7-day cadence bucket (e.g.
 * `"Gemini Models · Weekly Limit Remaining"`, `"Codex · Weekly Window"`, `"Claude · Weekly Opus"`).
 */
export function isWeeklyQuotaWindow(window: QuotaWindowLike): boolean {
  const raw = (window.label ?? "").trim();
  if (!raw) return false;
  const sepMatch = /\s*·\s*/.exec(raw);
  let rest =
    sepMatch && sepMatch.index !== undefined
      ? raw.slice(sepMatch.index + sepMatch[0].length).trim()
      : raw;
  rest = rest.replace(/\s+limit\s+remaining$/i, "").trim();
  rest = rest.replace(/\s+remaining$/i, "").trim();
  const withoutWindow = rest.replace(/\s+window$/i, "").trim();
  if (withoutWindow.length > 0) {
    rest = withoutWindow;
  }
  const normalized = rest.toLowerCase();
  return (
    WEEKLY_QUOTA_WINDOW_LABELS.has(normalized) ||
    /\b(?:weekly|7[\s-]?day|seven[\s-]?day|7d)\b/.test(normalized)
  );
}

export interface PoolAwareQuotaSelection {
  remainingPercent: number | null;
  isWeekly: boolean;
}

function minRemainingOverKnownWindows(
  windows: readonly QuotaWindowLike[],
  preferWeekly: boolean,
): PoolAwareQuotaSelection {
  const known = windows.filter((w) => !w.unknown && Number.isFinite(w.used_percent));
  if (known.length === 0) return { remainingPercent: null, isWeekly: false };
  const weekly = preferWeekly ? known.filter(isWeeklyQuotaWindow) : [];
  const isWeekly = weekly.length > 0;
  const target = isWeekly ? weekly : known;
  let minRemaining: number | null = null;
  for (const w of target) {
    const rem = Math.max(0, Math.min(100, 100 - w.used_percent));
    minRemaining = minRemaining === null ? rem : Math.min(minRemaining, rem);
  }
  return {
    remainingPercent: minRemaining !== null ? Math.round(minRemaining) : null,
    isWeekly,
  };
}

function resolveModelPoolKey(provider: string, model: string): string | null {
  if (!model) return null;
  if (provider === "antigravity" || provider === "agy") {
    if (model.includes("gemini")) return "gemini";
    if (
      model.includes("claude") ||
      model.includes("opus") ||
      model.includes("sonnet") ||
      model.includes("haiku") ||
      model.includes("gpt")
    ) {
      return "claude_gpt";
    }
    return null;
  }
  if (provider === "claude_code" || provider === "claude") {
    if (model.includes("opus")) return "opus";
    if (model.includes("sonnet") || model.includes("haiku")) return "general";
    return null;
  }
  return null;
}

/**
 * Shared pool-aware quota readout used by both `ComposerQuotaPill` (`resolveQuotaSummary`) and
 * account-slot helpers (`getSlotRemainingPercent` / `isSlotExhausted`).
 *
 * - When `(provider, model)` identifies a specific model pool, scopes strictly to that pool.
 * - When `model` is omitted or unrecognized on a multi-pool provider, picks the healthiest pool
 *   for Antigravity (`max(gemini, claude_gpt)`) and the non-Opus general pool for Claude Code, so
 *   exhausting one pool never masks a healthy sibling pool.
 */
export function resolvePoolAwareQuotaSelection(
  windows: readonly QuotaWindowLike[],
  context: QuotaSummaryContext | undefined,
  preferWeekly: boolean,
): PoolAwareQuotaSelection {
  if (windows.length === 0) {
    return { remainingPercent: null, isWeekly: false };
  }
  const provider = (context?.provider ?? "").trim().toLowerCase();
  const model = (context?.model ?? "").trim().toLowerCase();
  const poolKey = resolveModelPoolKey(provider, model);

  if (poolKey !== null) {
    const relevant = filterRelevantQuotaWindows(windows, { provider, model });
    return minRemainingOverKnownWindows(relevant, preferWeekly);
  }

  if (provider === "antigravity" || provider === "agy") {
    const gemini: QuotaWindowLike[] = [];
    const claudeGpt: QuotaWindowLike[] = [];
    const shared: QuotaWindowLike[] = [];
    for (const w of windows) {
      const lower = (w.label ?? "").toLowerCase();
      if (lower.includes("gemini")) {
        gemini.push(w);
      } else if (
        lower.includes("claude") ||
        lower.includes("gpt") ||
        lower.includes("opus") ||
        lower.includes("sonnet")
      ) {
        claudeGpt.push(w);
      } else {
        shared.push(w);
      }
    }
    if (gemini.length > 0 || claudeGpt.length > 0) {
      let best: PoolAwareQuotaSelection | null = null;
      for (const pool of [gemini, claudeGpt]) {
        if (pool.length === 0) continue;
        const candidate = minRemainingOverKnownWindows([...pool, ...shared], preferWeekly);
        if (
          candidate.remainingPercent !== null &&
          (best === null ||
            best.remainingPercent === null ||
            candidate.remainingPercent > best.remainingPercent)
        ) {
          best = candidate;
        }
      }
      if (best !== null) return best;
    }
  }

  if (provider === "claude_code" || provider === "claude") {
    const general = windows.filter((w) => !(w.label ?? "").toLowerCase().includes("opus"));
    const candidate = minRemainingOverKnownWindows(general, preferWeekly);
    if (candidate.remainingPercent !== null) return candidate;
  }

  return minRemainingOverKnownWindows(windows, preferWeekly);
}

/**
 * Summarize a provider quota snapshot for `ComposerQuotaPill`, scoping to windows relevant to
 * the active `(provider, model)` and always displaying the **weekly** quota window when available
 * (never letting a tighter 5-hour window override the weekly readout). Falls back to known
 * non-weekly windows only when the provider/tier reports no known weekly window.
 */
export function resolveQuotaSummary(
  snapshot:
    | {
        provider?: string | null;
        windows: readonly QuotaWindowLike[];
        credits_remaining: number | null;
      }
    | null
    | undefined,
  context?: QuotaSummaryContext,
): QuotaSummaryView | null {
  if (!snapshot) return null;
  const effectiveContext: QuotaSummaryContext | undefined =
    context || snapshot.provider
      ? {
          provider: context?.provider ?? snapshot.provider ?? null,
          model: context?.model ?? null,
        }
      : undefined;
  const { remainingPercent, isWeekly } = resolvePoolAwareQuotaSelection(
    snapshot.windows,
    effectiveContext,
    true,
  );
  const creditsRemaining =
    typeof snapshot.credits_remaining === "number" &&
    Number.isFinite(snapshot.credits_remaining) &&
    snapshot.credits_remaining >= 0
      ? snapshot.credits_remaining
      : null;

  if (remainingPercent === null && creditsRemaining === null) {
    return null;
  }

  const severity: QuotaSeverity =
    remainingPercent === null
      ? "normal"
      : remainingPercent <= 10
        ? "danger"
        : remainingPercent <= 25
          ? "warning"
          : "normal";

  return {
    remainingPercent,
    severity,
    creditsRemaining,
    isWeekly,
  };
}

export interface QuotaPillPresentationInput {
  summary: QuotaSummaryView | null;
  isSlotExhausted: boolean;
  hasFailoverForSlot: boolean;
}

export interface QuotaPillPresentation {
  visible: boolean;
  effectiveRemaining: number | null;
  creditsRemaining: number | null;
  isZeroExhausted: boolean;
  isWeekly: boolean;
  severity: QuotaSeverity;
}

/**
 * Resolve visual tone and remaining readout for `ComposerQuotaPill`.
 *
 * When a ready quota snapshot reports a known remaining percentage for the active model pool
 * (e.g. `78%`), severity derives strictly from that displayed percentage (`<= 10%` danger,
 * `<= 25%` warning, otherwise normal) so healthy remaining balance is never painted red due to a
 * stale failover banner or an unrelated exhausted model pool.
 */
export function resolveQuotaPillPresentation({
  summary,
  isSlotExhausted,
  hasFailoverForSlot,
}: QuotaPillPresentationInput): QuotaPillPresentation {
  const creditsRemaining = summary?.creditsRemaining ?? null;
  const knownRemaining = summary?.remainingPercent ?? null;
  const isWeekly = Boolean(summary?.isWeekly);
  if (knownRemaining !== null) {
    const isZeroExhausted = knownRemaining <= 0;
    const severity: QuotaSeverity =
      knownRemaining <= 10 ? "danger" : knownRemaining <= 25 ? "warning" : "normal";
    return {
      visible: true,
      effectiveRemaining: knownRemaining,
      creditsRemaining,
      isZeroExhausted,
      isWeekly,
      severity,
    };
  }
  if (isSlotExhausted || hasFailoverForSlot) {
    return {
      visible: true,
      effectiveRemaining: 0,
      creditsRemaining,
      isZeroExhausted: true,
      isWeekly: false,
      severity: "danger",
    };
  }
  if (creditsRemaining !== null) {
    return {
      visible: true,
      effectiveRemaining: null,
      creditsRemaining,
      isZeroExhausted: false,
      isWeekly: false,
      severity: "normal",
    };
  }
  return {
    visible: false,
    effectiveRemaining: null,
    creditsRemaining: null,
    isZeroExhausted: false,
    isWeekly: false,
    severity: "normal",
  };
}
