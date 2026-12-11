import type { ProviderQuotaSnapshot, QuotaProbeStatus, QuotaWindow } from "@/lib/ipc/types";

export interface PartitionedQuotas {
  active: ProviderQuotaSnapshot[];
  errors: ProviderQuotaSnapshot[];
  inactiveCount: number;
}

const VALID_STATUSES = new Set<QuotaProbeStatus>([
  "ready",
  "unauthenticated",
  "unsupported_auth",
  "error",
]);

/**
 * Normalize a provider quota snapshot status, falling back gracefully when connected to
 * an older daemon that omits the structured `status` field.
 */
export function resolveQuotaStatus(q: ProviderQuotaSnapshot): QuotaProbeStatus {
  if (q.status && VALID_STATUSES.has(q.status)) {
    return q.status;
  }
  if (!q.error && (q.windows.length > 0 || q.credits_remaining !== null)) {
    return "ready";
  }
  if (q.error) {
    const lower = q.error.trim().toLowerCase();
    if (lower.includes("api key") || lower.includes("no subscription") || lower.includes("adc")) {
      return "unsupported_auth";
    }
    if (
      lower.includes("not found") ||
      lower.includes("not signed in") ||
      lower.includes("not logged in") ||
      lower.includes("unauthenticated") ||
      lower.includes("missing") ||
      lower.includes("no stored token")
    ) {
      return "unauthenticated";
    }
    return "error";
  }
  return "ready";
}

/**
 * Highest known usage percentage across known quota windows (`-1` when none exist).
 */
export function peakQuotaUsagePercent(q: ProviderQuotaSnapshot): number {
  let peak = -1;
  for (const w of q.windows) {
    if (w.unknown || !Number.isFinite(w.used_percent)) continue;
    if (w.used_percent > peak) {
      peak = w.used_percent;
    }
  }
  return peak;
}

/**
 * Tier provider quota snapshots into:
 * - `active`: authenticated subscription quotas with live windows or credits (sorted most-used first)
 * - `errors`: genuine transient/auth-expired failures on configured accounts
 * - `inactiveCount`: silent unauthenticated / API-key siblings hidden from primary view
 */
export function partitionAndSortQuotas(quotas: readonly ProviderQuotaSnapshot[]): PartitionedQuotas {
  const active: ProviderQuotaSnapshot[] = [];
  const errors: ProviderQuotaSnapshot[] = [];
  let inactiveCount = 0;

  for (const q of quotas) {
    const status = resolveQuotaStatus(q);
    if (status === "ready") {
      if (q.windows.length > 0 || q.credits_remaining !== null) {
        active.push(q);
      } else {
        inactiveCount += 1;
      }
    } else if (status === "error") {
      errors.push(q);
    } else {
      inactiveCount += 1;
    }
  }

  active.sort((a, b) => {
    const peakDiff = peakQuotaUsagePercent(b) - peakQuotaUsagePercent(a);
    if (Math.abs(peakDiff) > 0.001) return peakDiff;
    const provDiff = a.provider.localeCompare(b.provider);
    if (provDiff !== 0) return provDiff;
    const slotDiff = (a.account_slot_id ?? "").localeCompare(b.account_slot_id ?? "");
    if (slotDiff !== 0) return slotDiff;
    return (a.account_label ?? "").localeCompare(b.account_label ?? "");
  });

  return { active, errors, inactiveCount };
}

export type QuotaErrorKey =
  | "usage.quotaErrorAuthExpired"
  | "usage.quotaErrorRateLimited"
  | "usage.quotaErrorTimeout"
  | "usage.quotaErrorBusy"
  | "usage.quotaErrorUnavailable"
  | "usage.quotaErrorGeneric";

/**
 * Resolve the i18n message key for a failed provider quota snapshot without exposing
 * internal filesystem paths.
 */
export function resolveQuotaErrorKey(q: ProviderQuotaSnapshot): QuotaErrorKey {
  const raw = (q.error ?? "").trim();
  const lower = raw.toLowerCase();
  if (
    lower.includes("401") ||
    lower.includes("403") ||
    lower.includes("unauthorized") ||
    lower.includes("invalid_grant") ||
    lower.includes("revoked") ||
    lower.includes("expired")
  ) {
    return "usage.quotaErrorAuthExpired";
  }
  if (lower.includes("429") || lower.includes("rate limit") || lower.includes("too many requests")) {
    return "usage.quotaErrorRateLimited";
  }
  if (lower.includes("timed out") || lower.includes("timeout")) {
    return "usage.quotaErrorTimeout";
  }
  if (lower.includes("already in progress")) {
    return "usage.quotaErrorBusy";
  }
  if (
    lower.includes("http 5") ||
    lower.includes("network") ||
    lower.includes("dns") ||
    lower.includes("connect") ||
    lower.includes("error sending request") ||
    lower.includes("failed to send")
  ) {
    return "usage.quotaErrorUnavailable";
  }
  return "usage.quotaErrorGeneric";
}

/**
 * Map raw daemon/HTTP quota probe error strings to calm localized copy without leaking
 * internal filesystem paths.
 */
export function formatQuotaErrorSummary(
  q: ProviderQuotaSnapshot,
  translate: (key: QuotaErrorKey) => string,
): string {
  return translate(resolveQuotaErrorKey(q));
}

export type QuotaWindowKind = "five_hour" | "weekly" | "weekly_opus" | "rate_limit" | "custom";

export type QuotaWindowLabelKey =
  | "usage.windowFiveHour"
  | "usage.windowWeekly"
  | "usage.windowWeeklyOpus"
  | "usage.windowRateLimit";

export interface ParsedQuotaWindow {
  /** Exact raw `window.label` from daemon (used for forecast matching & React keys). */
  rawLabel: string;
  /** Optional model-group heading, omitted when absent or redundant with provider name. */
  group: string | null;
  kind: QuotaWindowKind;
  /** Cleaned display label when `kind === "custom"`. */
  fallbackLabel: string;
  window: QuotaWindow;
}

export interface QuotaWindowGroup {
  group: string | null;
  windows: ParsedQuotaWindow[];
}

const REDUNDANT_PROVIDER_PREFIXES: Readonly<Record<string, readonly string[]>> = {
  codex: ["codex"],
  claude_code: ["claude", "claude code", "claude_code"],
  antigravity: ["antigravity", "agy"],
  gemini_cli: ["gemini cli", "gemini_cli"],
};

const WINDOW_KIND_MAP: Readonly<Record<string, QuotaWindowKind>> = {
  "five hour": "five_hour",
  "five-hour": "five_hour",
  "5-hour": "five_hour",
  "5 hour": "five_hour",
  "5h": "five_hour",
  "5-h": "five_hour",
  "five hour limit": "five_hour",
  "5-hour limit": "five_hour",
  weekly: "weekly",
  "7-day": "weekly",
  "7 day": "weekly",
  "7d": "weekly",
  "seven day": "weekly",
  "weekly limit": "weekly",
  "weekly opus": "weekly_opus",
  "7-day opus": "weekly_opus",
  "seven day opus": "weekly_opus",
  "opus weekly": "weekly_opus",
  "opus weekly limit": "weekly_opus",
  rate: "rate_limit",
  "rate limit": "rate_limit",
};

const WINDOW_KIND_LABEL_KEY: Readonly<Record<Exclude<QuotaWindowKind, "custom">, QuotaWindowLabelKey>> = {
  five_hour: "usage.windowFiveHour",
  weekly: "usage.windowWeekly",
  weekly_opus: "usage.windowWeeklyOpus",
  rate_limit: "usage.windowRateLimit",
};

function normalizeWindowGroup(provider: string, rawPrefix: string | null): string | null {
  if (!rawPrefix) return null;
  const lower = rawPrefix.toLowerCase();
  const redundant = REDUNDANT_PROVIDER_PREFIXES[provider];
  if (redundant?.includes(lower)) {
    return null;
  }
  if (lower === "claude and gpt models") {
    return "Claude & GPT Models";
  }
  return rawPrefix;
}

/**
 * Parse a backend `QuotaWindow` label into an optional model-group heading and a
 * normalized cadence kind, stripping redundant provider prefixes and misleading
 * `"Limit Remaining"` / `"Window"` suffixes while preserving `rawLabel` for forecasts.
 */
export function parseQuotaWindow(provider: string, window: QuotaWindow): ParsedQuotaWindow {
  const trimmed = window.label.trim();
  const sepMatch = /\s*·\s*/.exec(trimmed);
  let rawPrefix: string | null = null;
  let rawRest = trimmed;

  if (sepMatch && sepMatch.index !== undefined) {
    const left = trimmed.slice(0, sepMatch.index).trim();
    const right = trimmed.slice(sepMatch.index + sepMatch[0].length).trim();
    if (left.length > 0 && right.length > 0) {
      rawPrefix = left;
      rawRest = right;
    }
  }

  const group = normalizeWindowGroup(provider, rawPrefix);

  let cleaned = rawRest.trim();
  cleaned = cleaned.replace(/\s+limit\s+remaining$/i, "").trim();
  cleaned = cleaned.replace(/\s+remaining$/i, "").trim();
  const withoutWindow = cleaned.replace(/\s+window$/i, "").trim();
  if (withoutWindow.length > 0) {
    cleaned = withoutWindow;
  }

  const kind = WINDOW_KIND_MAP[cleaned.toLowerCase()] ?? "custom";
  const fallbackLabel = cleaned || rawRest || window.label;

  return {
    rawLabel: window.label,
    group,
    kind,
    fallbackLabel,
    window,
  };
}

/**
 * Resolve the localized display label for a parsed quota window.
 */
export function formatQuotaWindowLabel(
  parsed: ParsedQuotaWindow,
  translate: (key: QuotaWindowLabelKey) => string,
): string {
  if (parsed.kind === "custom") {
    return parsed.fallbackLabel;
  }
  return translate(WINDOW_KIND_LABEL_KEY[parsed.kind]);
}

const QUOTA_GROUP_ORDER: Readonly<Record<string, number>> = {
  "Gemini Models": 0,
  "Claude & GPT Models": 1,
};

/**
 * Cluster parsed quota windows by their optional model group while maintaining deterministic
 * side-by-side column order (`Gemini Models` left, `Claude & GPT Models` right) and preserving
 * original order within each group.
 */
export function groupQuotaWindows(
  provider: string,
  windows: readonly QuotaWindow[],
): QuotaWindowGroup[] {
  const grouped = new Map<string | null, ParsedQuotaWindow[]>();
  for (const w of windows) {
    const parsed = parseQuotaWindow(provider, w);
    const existing = grouped.get(parsed.group);
    if (existing) {
      existing.push(parsed);
    } else {
      grouped.set(parsed.group, [parsed]);
    }
  }
  const entries = Array.from(grouped.entries(), ([group, items], originalIdx) => ({
    group,
    windows: items,
    rank: group ? (QUOTA_GROUP_ORDER[group] ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER,
    originalIdx,
  }));
  entries.sort((a, b) => a.rank - b.rank || a.originalIdx - b.originalIdx);
  return entries.map(({ group, windows: items }) => ({ group, windows: items }));
}
