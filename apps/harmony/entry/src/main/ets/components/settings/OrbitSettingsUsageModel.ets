import {
  ProviderQuotaDto,
  QuotaDepletionForecastDto,
  QuotaWindowDto,
  UsageInsightsSnapshotDto,
  UsageModelBreakdownDto,
  UsageProjectBreakdownDto,
  basenameOfPath,
  formatProviderLabel,
  formatQuotaResetCountdown
} from '../../model/OrbitTypes';

export type MobileQuotaProbeStatus = 'ready' | 'unauthenticated' | 'unsupported_auth' | 'error';

export type MobileQuotaErrorCategory =
  | 'auth_expired'
  | 'rate_limited'
  | 'timeout'
  | 'busy'
  | 'unavailable'
  | 'generic';

export type MobileQuotaWindowKind =
  | 'five_hour'
  | 'weekly'
  | 'weekly_opus'
  | 'rate_limit'
  | 'custom';

export type MobileUsageBreakdownKind = 'provider' | 'model' | 'project';

export type QuotaCountdownDisplayKind = 'none' | 'soon' | 'in' | 'raw';

export interface LocalizedQuotaCountdownSpec {
  readonly kind: QuotaCountdownDisplayKind;
  readonly duration: string;
}

export function parseQuotaCountdownSpec(countdownText: string): LocalizedQuotaCountdownSpec {
  const clean = countdownText.trim();
  if (clean.length === 0) {
    return { kind: 'none', duration: '' };
  }
  const lower = clean.toLowerCase();
  if (lower === 'resets soon') {
    return { kind: 'soon', duration: '' };
  }
  if (lower.startsWith('resets in ')) {
    const dur = clean.substring('resets in '.length).trim();
    if (dur.length > 0) {
      return { kind: 'in', duration: dur };
    }
    return { kind: 'soon', duration: '' };
  }
  return { kind: 'raw', duration: clean };
}

export interface MobileQuotaWindowVm {
  key: string;
  rawLabel: string;
  kind: MobileQuotaWindowKind;
  fallbackLabel: string;
  countdownText: string;
  paceDurationText: string;
  paceLikelyExhaust: boolean;
  isUnknown: boolean;
  remainingPercent: number;
  remainingPercentClamped: number;
  remainingPercentRounded: number;
}

export interface MobileQuotaWindowGroupVm {
  key: string;
  groupHeading: string;
  windows: MobileQuotaWindowVm[];
}

export interface MobileProviderQuotaVm {
  key: string;
  provider: string;
  providerLabel: string;
  normalizedSlotId: string;
  showSlotBadge: boolean;
  isDefaultSlot: boolean;
  slotBadgeText: string;
  accountLabel: string;
  creditsText: string;
  windowGroups: MobileQuotaWindowGroupVm[];
}

export interface MobileQuotaErrorVm {
  key: string;
  provider: string;
  providerLabel: string;
  normalizedSlotId: string;
  showSlotBadge: boolean;
  isDefaultSlot: boolean;
  slotBadgeText: string;
  accountLabel: string;
  errorCategory: MobileQuotaErrorCategory;
}

export interface MobilePartitionedQuotasVm {
  active: MobileProviderQuotaVm[];
  errors: MobileQuotaErrorVm[];
  inactiveCount: number;
}

export interface MobileUsageBreakdownRowVm {
  key: string;
  label: string;
  provider: string;
  valueText: string;
  compactTokens: string;
  turns: number;
  shareText: string;
  barPercent: number;
}

export interface MobileSpendOverviewVm {
  totalCostText: string;
  perActiveDayText: string;
  hasPositiveCost: boolean;
  cacheSavingsText: string;
  hasCacheSavings: boolean;
  totalTokensCompact: string;
  totalTurns: number;
  hasActivity: boolean;
}

interface InternalParsedWindow {
  rawLabel: string;
  groupHeading: string;
  kind: MobileQuotaWindowKind;
  fallbackLabel: string;
  originalIdx: number;
  window: QuotaWindowDto;
}

interface InternalGroupBucket {
  heading: string;
  rank: number;
  originalIdx: number;
  items: InternalParsedWindow[];
}

interface InternalBreakdownAcc {
  id: string;
  label: string;
  provider: string;
  cost: number;
  tokens: number;
  turns: number;
}

export function formatUsageTokenCompact(n: number): string {
  if (!Number.isFinite(n) || n <= 0) {
    return '0';
  }
  if (n >= 1000000000) {
    return `${(n / 1000000000).toFixed(2)}B`;
  }
  if (n >= 1000000) {
    return `${(n / 1000000).toFixed(2)}M`;
  }
  if (n >= 1000) {
    return `${(n / 1000).toFixed(1)}k`;
  }
  return `${Math.round(n)}`;
}

export function formatUsageUsd(n: number): string {
  if (!Number.isFinite(n) || n <= 0) {
    return '$0.00';
  }
  if (n < 0.01) {
    return `$${n.toFixed(4)}`;
  }
  const fixed = n.toFixed(2);
  const dotIdx = fixed.indexOf('.');
  const rawInt = dotIdx >= 0 ? fixed.substring(0, dotIdx) : fixed;
  const fracPart = dotIdx >= 0 ? fixed.substring(dotIdx + 1) : '00';
  let intPart = '';
  let count = 0;
  for (let i = rawInt.length - 1; i >= 0; i--) {
    if (count > 0 && count % 3 === 0) {
      intPart = `,${intPart}`;
    }
    intPart = `${rawInt.charAt(i)}${intPart}`;
    count += 1;
  }
  return `$${intPart}.${fracPart}`;
}

export function formatCompactDurationSecs(secs: number): string {
  if (!Number.isFinite(secs) || secs <= 0) {
    return '<1m';
  }
  const mins = Math.max(1, Math.round(secs / 60));
  if (mins < 60) {
    return `${mins}m`;
  }
  const hours = Math.floor(mins / 60);
  const remMins = mins % 60;
  if (hours < 24) {
    return remMins > 0 ? `${hours}h ${remMins}m` : `${hours}h`;
  }
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 ? `${days}d ${remHours}h` : `${days}d`;
}

export function normalizeMobileAccountSlotId(raw: string | null | undefined): string {
  const trimmed = (raw ?? '').trim();
  if (trimmed.length === 0 || trimmed === 'default') {
    return '';
  }
  return trimmed;
}

export function canonicalProviderRank(provider: string): number {
  const slug = provider.trim().toLowerCase();
  if (slug === 'antigravity' || slug === 'agy') {
    return 0;
  }
  if (slug === 'codex') {
    return 1;
  }
  if (slug === 'claude_code' || slug === 'claude') {
    return 2;
  }
  if (slug === 'pi') {
    return 3;
  }
  return 4;
}

export function compareNormalizedSlotIds(aRaw: string, bRaw: string): number {
  const a = normalizeMobileAccountSlotId(aRaw);
  const b = normalizeMobileAccountSlotId(bRaw);
  if (a === b) {
    return 0;
  }
  if (a.length === 0) {
    return -1;
  }
  if (b.length === 0) {
    return 1;
  }
  const aNum = parseManagedSlotNumber(a);
  const bNum = parseManagedSlotNumber(b);
  if (aNum !== null && bNum !== null) {
    if (aNum !== bNum) {
      return aNum - bNum;
    }
    return a < b ? -1 : 1;
  }
  if (aNum !== null) {
    return -1;
  }
  if (bNum !== null) {
    return 1;
  }
  return a < b ? -1 : 1;
}

function parseManagedSlotNumber(slotId: string): number | null {
  if (!slotId.startsWith('slot_')) {
    return null;
  }
  const rest = slotId.substring(5);
  if (rest.length === 0) {
    return null;
  }
  for (let i = 0; i < rest.length; i++) {
    const code = rest.charCodeAt(i);
    if (code < 48 || code > 57) {
      return null;
    }
  }
  const parsed = Number(rest);
  return Number.isFinite(parsed) ? parsed : null;
}

export function compareQuotaSnapshotsCanonical(a: ProviderQuotaDto, b: ProviderQuotaDto): number {
  const rankDiff = canonicalProviderRank(a.provider) - canonicalProviderRank(b.provider);
  if (rankDiff !== 0) {
    return rankDiff;
  }
  const aProv = a.provider.trim().toLowerCase();
  const bProv = b.provider.trim().toLowerCase();
  if (aProv !== bProv) {
    return aProv < bProv ? -1 : 1;
  }
  const slotDiff = compareNormalizedSlotIds(a.account_slot_id ?? '', b.account_slot_id ?? '');
  if (slotDiff !== 0) {
    return slotDiff;
  }
  const aLbl = (a.account_label ?? '').trim().toLowerCase();
  const bLbl = (b.account_label ?? '').trim().toLowerCase();
  if (aLbl !== bLbl) {
    return aLbl < bLbl ? -1 : 1;
  }
  return 0;
}

export function resolveMobileQuotaStatus(q: ProviderQuotaDto): MobileQuotaProbeStatus {
  const rawStatus = (q.status ?? '').trim().toLowerCase();
  if (
    rawStatus === 'ready' ||
    rawStatus === 'unauthenticated' ||
    rawStatus === 'unsupported_auth' ||
    rawStatus === 'error'
  ) {
    return rawStatus as MobileQuotaProbeStatus;
  }
  if ((q.error === null || q.error.trim().length === 0) && (q.windows.length > 0 || q.credits_remaining !== null)) {
    return 'ready';
  }
  if (q.error !== null && q.error.trim().length > 0) {
    const lower = q.error.trim().toLowerCase();
    if (lower.indexOf('api key') >= 0 || lower.indexOf('no subscription') >= 0 || lower.indexOf('adc') >= 0) {
      return 'unsupported_auth';
    }
    if (
      lower.indexOf('not found') >= 0 ||
      lower.indexOf('not signed in') >= 0 ||
      lower.indexOf('not logged in') >= 0 ||
      lower.indexOf('unauthenticated') >= 0 ||
      lower.indexOf('missing') >= 0 ||
      lower.indexOf('no stored token') >= 0 ||
      lower.indexOf('please sign in') >= 0
    ) {
      return 'unauthenticated';
    }
    return 'error';
  }
  return 'ready';
}

export function resolveMobileQuotaErrorCategory(rawError: string | null | undefined): MobileQuotaErrorCategory {
  const lower = (rawError ?? '').trim().toLowerCase();
  if (
    lower.indexOf('401') >= 0 ||
    lower.indexOf('403') >= 0 ||
    lower.indexOf('unauthorized') >= 0 ||
    lower.indexOf('invalid_grant') >= 0 ||
    lower.indexOf('revoked') >= 0 ||
    lower.indexOf('expired') >= 0
  ) {
    return 'auth_expired';
  }
  if (
    lower.indexOf('429') >= 0 ||
    lower.indexOf('rate limit') >= 0 ||
    lower.indexOf('too many requests') >= 0
  ) {
    return 'rate_limited';
  }
  if (lower.indexOf('timed out') >= 0 || lower.indexOf('timeout') >= 0) {
    return 'timeout';
  }
  if (lower.indexOf('already in progress') >= 0) {
    return 'busy';
  }
  if (
    lower.indexOf('http 5') >= 0 ||
    lower.indexOf('network') >= 0 ||
    lower.indexOf('dns') >= 0 ||
    lower.indexOf('connect') >= 0 ||
    lower.indexOf('error sending request') >= 0 ||
    lower.indexOf('failed to send') >= 0
  ) {
    return 'unavailable';
  }
  return 'generic';
}

function isRedundantProviderPrefix(provider: string, prefixLower: string): boolean {
  const p = provider.trim().toLowerCase();
  if (p === 'codex') {
    return prefixLower === 'codex';
  }
  if (p === 'claude_code' || p === 'claude') {
    return prefixLower === 'claude' || prefixLower === 'claude code' || prefixLower === 'claude_code';
  }
  if (p === 'antigravity' || p === 'agy') {
    return prefixLower === 'antigravity' || prefixLower === 'agy';
  }
  if (p === 'gemini_cli') {
    return prefixLower === 'gemini cli' || prefixLower === 'gemini_cli';
  }
  return false;
}

function normalizeWindowGroupHeading(provider: string, rawPrefix: string): string {
  const trimmed = rawPrefix.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const lower = trimmed.toLowerCase();
  if (isRedundantProviderPrefix(provider, lower)) {
    return '';
  }
  if (lower === 'claude and gpt models') {
    return 'Claude & GPT Models';
  }
  return trimmed;
}

function stripSuffixCaseInsensitive(text: string, suffix: string): string {
  if (text.length < suffix.length) {
    return text;
  }
  const tail = text.substring(text.length - suffix.length).toLowerCase();
  if (tail === suffix) {
    return text.substring(0, text.length - suffix.length).trim();
  }
  return text;
}

function classifyWindowKind(cleanedLower: string): MobileQuotaWindowKind {
  if (
    cleanedLower === 'five hour' ||
    cleanedLower === 'five-hour' ||
    cleanedLower === '5-hour' ||
    cleanedLower === '5 hour' ||
    cleanedLower === '5h' ||
    cleanedLower === '5-h' ||
    cleanedLower === 'five hour limit' ||
    cleanedLower === '5-hour limit'
  ) {
    return 'five_hour';
  }
  if (
    cleanedLower === 'weekly' ||
    cleanedLower === '7-day' ||
    cleanedLower === '7 day' ||
    cleanedLower === '7d' ||
    cleanedLower === 'seven day' ||
    cleanedLower === 'weekly limit'
  ) {
    return 'weekly';
  }
  if (
    cleanedLower === 'weekly opus' ||
    cleanedLower === '7-day opus' ||
    cleanedLower === 'seven day opus' ||
    cleanedLower === 'opus weekly' ||
    cleanedLower === 'opus weekly limit'
  ) {
    return 'weekly_opus';
  }
  if (cleanedLower === 'rate' || cleanedLower === 'rate limit') {
    return 'rate_limit';
  }
  return 'custom';
}

function windowKindRank(kind: MobileQuotaWindowKind): number {
  if (kind === 'five_hour') {
    return 0;
  }
  if (kind === 'weekly') {
    return 1;
  }
  if (kind === 'weekly_opus') {
    return 2;
  }
  if (kind === 'rate_limit') {
    return 3;
  }
  return 4;
}

function groupHeadingRank(heading: string): number {
  if (heading === 'Gemini Models') {
    return 0;
  }
  if (heading === 'Claude & GPT Models') {
    return 1;
  }
  return 100;
}

function parseQuotaWindow(
  provider: string,
  win: QuotaWindowDto,
  originalIdx: number
): InternalParsedWindow {
  const trimmed = win.label.trim();
  const sepIdx = trimmed.indexOf('·');
  let rawPrefix = '';
  let rawRest = trimmed;
  if (sepIdx > 0) {
    const left = trimmed.substring(0, sepIdx).trim();
    const right = trimmed.substring(sepIdx + 1).trim();
    if (left.length > 0 && right.length > 0) {
      rawPrefix = left;
      rawRest = right;
    }
  }
  const groupHeading = normalizeWindowGroupHeading(provider, rawPrefix);
  let cleaned = stripSuffixCaseInsensitive(rawRest.trim(), ' limit remaining');
  cleaned = stripSuffixCaseInsensitive(cleaned, ' remaining');
  const withoutWindow = stripSuffixCaseInsensitive(cleaned, ' window');
  if (withoutWindow.length > 0) {
    cleaned = withoutWindow;
  }
  const kind = classifyWindowKind(cleaned.toLowerCase());
  const fallbackLabel = cleaned.length > 0 ? cleaned : (rawRest.length > 0 ? rawRest : win.label);
  return {
    rawLabel: win.label,
    groupHeading: groupHeading,
    kind: kind,
    fallbackLabel: fallbackLabel,
    originalIdx: originalIdx,
    window: win
  };
}

function buildForecastIndex(
  forecasts: QuotaDepletionForecastDto[]
): Map<string, QuotaDepletionForecastDto> {
  const map: Map<string, QuotaDepletionForecastDto> = new Map<string, QuotaDepletionForecastDto>();
  for (let i = 0; i < forecasts.length; i++) {
    const fc = forecasts[i];
    const slot = normalizeMobileAccountSlotId(fc.account_slot_id);
    const exactKey = `${fc.provider}::${slot}::${fc.window_label}`;
    map.set(exactKey, fc);
    if (slot.length > 0) {
      const fallbackKey = `${fc.provider}::::${fc.window_label}`;
      if (!map.has(fallbackKey)) {
        map.set(fallbackKey, fc);
      }
    }
  }
  return map;
}

function buildWindowGroupsForQuota(
  q: ProviderQuotaDto,
  normalizedSlotId: string,
  forecastMap: Map<string, QuotaDepletionForecastDto>
): MobileQuotaWindowGroupVm[] {
  const buckets: InternalGroupBucket[] = [];
  const bucketByHeading: Map<string, InternalGroupBucket> = new Map<string, InternalGroupBucket>();
  for (let i = 0; i < q.windows.length; i++) {
    const parsed = parseQuotaWindow(q.provider, q.windows[i], i);
    const existing = bucketByHeading.get(parsed.groupHeading);
    if (existing !== undefined) {
      existing.items.push(parsed);
    } else {
      const bucket: InternalGroupBucket = {
        heading: parsed.groupHeading,
        rank: groupHeadingRank(parsed.groupHeading),
        originalIdx: buckets.length,
        items: [parsed]
      };
      bucketByHeading.set(parsed.groupHeading, bucket);
      buckets.push(bucket);
    }
  }

  buckets.sort((a: InternalGroupBucket, b: InternalGroupBucket): number => {
    if (a.rank !== b.rank) {
      return a.rank - b.rank;
    }
    return a.originalIdx - b.originalIdx;
  });

  const slotKey = normalizedSlotId.length > 0 ? normalizedSlotId : 'default';
  const out: MobileQuotaWindowGroupVm[] = [];
  for (let g = 0; g < buckets.length; g++) {
    const bucket = buckets[g];
    bucket.items.sort((a: InternalParsedWindow, b: InternalParsedWindow): number => {
      const kd = windowKindRank(a.kind) - windowKindRank(b.kind);
      if (kd !== 0) {
        return kd;
      }
      return a.originalIdx - b.originalIdx;
    });

    const wins: MobileQuotaWindowVm[] = [];
    for (let wIdx = 0; wIdx < bucket.items.length; wIdx++) {
      const parsed = bucket.items[wIdx];
      const w = parsed.window;
      const isUnknown = w.unknown === true || !Number.isFinite(w.used_percent);
      const remaining = isUnknown ? 0 : Math.min(100, Math.max(0, 100 - w.used_percent));
      const rounded = Math.round(remaining);
      const fc =
        forecastMap.get(`${q.provider}::${normalizedSlotId}::${parsed.rawLabel}`) ??
        forecastMap.get(`${q.provider}::::${parsed.rawLabel}`) ??
        null;
      const depletionSecs: number | null =
        fc !== null && fc.estimated_depletion_secs !== null && fc.estimated_depletion_secs !== undefined
          ? fc.estimated_depletion_secs
          : null;
      const hasActivePace =
        !isUnknown &&
        fc !== null &&
        depletionSecs !== null &&
        fc.burn_rate_pct_per_hour > 0.01;
      const paceDurationText =
        hasActivePace && depletionSecs !== null
          ? formatCompactDurationSecs(depletionSecs)
          : '';
      wins.push({
        key: `qw::${q.provider}::${slotKey}::${parsed.rawLabel}::${wIdx}`,
        rawLabel: parsed.rawLabel,
        kind: parsed.kind,
        fallbackLabel: parsed.fallbackLabel,
        countdownText: formatQuotaResetCountdown(w.resets_at),
        paceDurationText: paceDurationText,
        paceLikelyExhaust: hasActivePace && fc !== null && fc.likely_to_exhaust_before_reset,
        isUnknown: isUnknown,
        remainingPercent: remaining,
        remainingPercentClamped: isUnknown ? 0 : rounded,
        remainingPercentRounded: rounded
      });
    }

    out.push({
      key: `qg::${q.provider}::${slotKey}::${bucket.heading.length > 0 ? bucket.heading : '__default__'}`,
      groupHeading: bucket.heading,
      windows: wins
    });
  }
  return out;
}

export function projectMobileQuotas(
  rawQuotas: ProviderQuotaDto[],
  forecasts: QuotaDepletionForecastDto[]
): MobilePartitionedQuotasVm {
  // Deduplicate by (provider, normalizedSlotId), keeping the latest entry.
  const deduped: ProviderQuotaDto[] = [];
  const indexByKey: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < rawQuotas.length; i++) {
    const q = rawQuotas[i];
    const normSlot = normalizeMobileAccountSlotId(q.account_slot_id);
    const dedupKey = `${q.provider.trim().toLowerCase()}::${normSlot}`;
    const existingIdx = indexByKey.get(dedupKey);
    if (existingIdx !== undefined) {
      deduped[existingIdx] = q;
    } else {
      indexByKey.set(dedupKey, deduped.length);
      deduped.push(q);
    }
  }

  const activeRaw: ProviderQuotaDto[] = [];
  const errorRaw: ProviderQuotaDto[] = [];
  let inactiveCount = 0;

  for (let i = 0; i < deduped.length; i++) {
    const q = deduped[i];
    const status = resolveMobileQuotaStatus(q);
    if (status === 'ready') {
      if (q.windows.length > 0 || q.credits_remaining !== null) {
        activeRaw.push(q);
      } else {
        inactiveCount += 1;
      }
    } else if (status === 'error') {
      errorRaw.push(q);
    } else {
      inactiveCount += 1;
    }
  }

  activeRaw.sort(compareQuotaSnapshotsCanonical);
  errorRaw.sort(compareQuotaSnapshotsCanonical);

  const visibleCountByProvider: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < activeRaw.length; i++) {
    const p = activeRaw[i].provider.trim().toLowerCase();
    visibleCountByProvider.set(p, (visibleCountByProvider.get(p) ?? 0) + 1);
  }
  for (let i = 0; i < errorRaw.length; i++) {
    const p = errorRaw[i].provider.trim().toLowerCase();
    visibleCountByProvider.set(p, (visibleCountByProvider.get(p) ?? 0) + 1);
  }

  const forecastMap = buildForecastIndex(forecasts);

  const active: MobileProviderQuotaVm[] = [];
  for (let i = 0; i < activeRaw.length; i++) {
    const q = activeRaw[i];
    const normSlot = normalizeMobileAccountSlotId(q.account_slot_id);
    const slotKey = normSlot.length > 0 ? normSlot : 'default';
    const providerKey = q.provider.trim().toLowerCase();
    const multiAccount = (visibleCountByProvider.get(providerKey) ?? 0) >= 2;
    const creditsText =
      q.credits_remaining !== null && Number.isFinite(q.credits_remaining)
        ? formatUsageUsd(q.credits_remaining)
        : '';
    active.push({
      key: `pq::${providerKey}::${slotKey}`,
      provider: q.provider,
      providerLabel: formatProviderLabel(q.provider),
      normalizedSlotId: normSlot,
      showSlotBadge: multiAccount,
      isDefaultSlot: normSlot.length === 0,
      slotBadgeText: normSlot,
      accountLabel: (q.account_label ?? '').trim(),
      creditsText: creditsText,
      windowGroups: buildWindowGroupsForQuota(q, normSlot, forecastMap)
    });
  }

  const errors: MobileQuotaErrorVm[] = [];
  for (let i = 0; i < errorRaw.length; i++) {
    const q = errorRaw[i];
    const normSlot = normalizeMobileAccountSlotId(q.account_slot_id);
    const slotKey = normSlot.length > 0 ? normSlot : 'default';
    const providerKey = q.provider.trim().toLowerCase();
    const multiAccount = (visibleCountByProvider.get(providerKey) ?? 0) >= 2;
    errors.push({
      key: `pe::${providerKey}::${slotKey}`,
      provider: q.provider,
      providerLabel: formatProviderLabel(q.provider),
      normalizedSlotId: normSlot,
      showSlotBadge: multiAccount,
      isDefaultSlot: normSlot.length === 0,
      slotBadgeText: normSlot,
      accountLabel: (q.account_label ?? '').trim(),
      errorCategory: resolveMobileQuotaErrorCategory(q.error)
    });
  }

  return {
    active: active,
    errors: errors,
    inactiveCount: inactiveCount
  };
}

export function buildMobileSpendOverview(
  snap: UsageInsightsSnapshotDto | null,
  selectedDays: number
): MobileSpendOverviewVm | null {
  if (snap === null) {
    return null;
  }
  const totalTokens =
    snap.total_input_tokens +
    snap.total_output_tokens +
    snap.total_cache_read_tokens +
    (snap.total_cache_write_tokens ?? 0);
  let activeDays = 0;
  for (let i = 0; i < snap.daily.length; i++) {
    const d = snap.daily[i];
    if (d.turns > 0 || d.cost_usd > 0) {
      activeDays += 1;
    }
  }
  const divisor = Math.max(1, activeDays > 0 ? activeDays : selectedDays);
  const hasPositiveCost = Number.isFinite(snap.total_cost_usd) && snap.total_cost_usd > 0;
  const hasCacheSavings =
    Number.isFinite(snap.total_cache_savings_usd) && snap.total_cache_savings_usd >= 0.01;
  return {
    totalCostText: formatUsageUsd(snap.total_cost_usd),
    perActiveDayText: hasPositiveCost ? formatUsageUsd(snap.total_cost_usd / divisor) : '',
    hasPositiveCost: hasPositiveCost,
    cacheSavingsText: hasCacheSavings ? formatUsageUsd(snap.total_cache_savings_usd) : '',
    hasCacheSavings: hasCacheSavings,
    totalTokensCompact: formatUsageTokenCompact(totalTokens),
    totalTurns: snap.total_turns,
    hasActivity:
      hasPositiveCost ||
      totalTokens > 0 ||
      snap.total_turns > 0 ||
      snap.by_model.length > 0 ||
      snap.by_project.length > 0
  };
}

export function buildMobileBreakdownRows(
  snap: UsageInsightsSnapshotDto | null,
  view: MobileUsageBreakdownKind
): MobileUsageBreakdownRowVm[] {
  if (snap === null) {
    return [];
  }
  const acc: InternalBreakdownAcc[] = [];
  if (view === 'project') {
    for (let i = 0; i < snap.by_project.length; i++) {
      const p: UsageProjectBreakdownDto = snap.by_project[i];
      const base = basenameOfPath(p.workspace_cwd);
      acc.push({
        id: `proj::${p.workspace_cwd}`,
        label: base.length > 0 ? base : p.workspace_cwd,
        provider: '',
        cost: p.cost_usd,
        tokens: p.total_tokens,
        turns: p.turns
      });
    }
  } else if (view === 'model') {
    for (let i = 0; i < snap.by_model.length; i++) {
      const m: UsageModelBreakdownDto = snap.by_model[i];
      const toks =
        m.input_tokens + m.output_tokens + m.cache_read_tokens + (m.cache_write_tokens ?? 0);
      acc.push({
        id: `model::${m.provider}::${m.model}`,
        label: m.model,
        provider: m.provider,
        cost: m.cost_usd,
        tokens: toks,
        turns: m.turns
      });
    }
  } else {
    const byProv: Map<string, InternalBreakdownAcc> = new Map<string, InternalBreakdownAcc>();
    for (let i = 0; i < snap.by_model.length; i++) {
      const m: UsageModelBreakdownDto = snap.by_model[i];
      const toks =
        m.input_tokens + m.output_tokens + m.cache_read_tokens + (m.cache_write_tokens ?? 0);
      const existing = byProv.get(m.provider);
      if (existing !== undefined) {
        existing.cost += m.cost_usd;
        existing.tokens += toks;
        existing.turns += m.turns;
      } else {
        const entry: InternalBreakdownAcc = {
          id: `prov::${m.provider}`,
          label: formatProviderLabel(m.provider),
          provider: m.provider,
          cost: m.cost_usd,
          tokens: toks,
          turns: m.turns
        };
        byProv.set(m.provider, entry);
        acc.push(entry);
      }
    }
  }

  let costSum = 0;
  let tokenSum = 0;
  for (let i = 0; i < acc.length; i++) {
    costSum += acc[i].cost;
    tokenSum += acc[i].tokens;
  }
  const useCost = costSum > 0;
  acc.sort((a: InternalBreakdownAcc, b: InternalBreakdownAcc): number => {
    const am = useCost ? a.cost : a.tokens;
    const bm = useCost ? b.cost : b.tokens;
    if (bm !== am) {
      return bm - am;
    }
    return a.label < b.label ? -1 : (a.label > b.label ? 1 : 0);
  });

  const totalMetric = useCost ? costSum : tokenSum;
  const peakMetric = acc.length > 0 ? (useCost ? acc[0].cost : acc[0].tokens) : 0;

  const out: MobileUsageBreakdownRowVm[] = [];
  for (let i = 0; i < acc.length; i++) {
    const row = acc[i];
    const rowMetric = useCost ? row.cost : row.tokens;
    const ratio = totalMetric > 0 ? rowMetric / totalMetric : 0;
    const shareText =
      !Number.isFinite(ratio) || ratio <= 0
        ? '0%'
        : (ratio * 100 < 1 ? '<1%' : `${Math.round(ratio * 100)}%`);
    const barPercent =
      peakMetric > 0 ? Math.min(100, Math.max(0, Math.round((rowMetric / peakMetric) * 100))) : 0;
    out.push({
      key: row.id,
      label: row.label,
      provider: row.provider,
      valueText: useCost ? formatUsageUsd(row.cost) : formatUsageTokenCompact(row.tokens),
      compactTokens: formatUsageTokenCompact(row.tokens),
      turns: row.turns,
      shareText: shareText,
      barPercent: barPercent
    });
  }
  return out;
}
