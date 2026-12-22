import { resolvePoolAwareQuotaSelection } from "./composer-footer-prefs.ts";
import type {
  AccountSlotAuthState,
  AgentCardView,
  ConversationFailoverState,
  FailoverCandidateSummary,
  ProviderAccountSlot,
  ProviderKind,
  ProviderQuotaSnapshot,
} from "./ipc/types.ts";

export const DEFAULT_ACCOUNT_SLOT_ID = "default";

export const MULTI_ACCOUNT_PROVIDERS: readonly ProviderKind[] = [
  "antigravity",
  "codex",
  "claude_code",
  "pi",
];

export function isMultiAccountProvider(provider: ProviderKind | null | undefined): provider is ProviderKind {
  return Boolean(provider && MULTI_ACCOUNT_PROVIDERS.includes(provider));
}

const AUTO_GENERATED_SLOT_LABEL_RE =
  /^(?:(?:antigravity|codex|claude\s+code|claude|pi|acp)\s+(?:\(default\)|#\d+)|account\s+\d+|slot_\d+)$/i;

/**
 * Return `true` when the user assigned a custom display alias to `slot` distinct from its email
 * and Orbit's auto-generated default labels (e.g. `"Antigravity #1"` / `"Antigravity (Default)"`).
 */
export function hasCustomAccountAlias(
  slot: Pick<ProviderAccountSlot, "slot_id" | "label" | "account_email">,
): boolean {
  const label = slot.label.trim();
  if (!label) return false;
  const email = slot.account_email?.trim();
  if (email && label.toLowerCase() === email.toLowerCase()) return false;
  if (label.toLowerCase() === slot.slot_id.toLowerCase()) return false;
  if (AUTO_GENERATED_SLOT_LABEL_RE.test(label)) return false;
  return true;
}

export function formatAccountDisplayName(slot: ProviderAccountSlot, defaultLabel: string): string {
  if (hasCustomAccountAlias(slot)) {
    return slot.label.trim();
  }
  const email = slot.account_email?.trim();
  if (email) return email;
  const label = slot.label.trim();
  if (label) return label;
  return slot.is_system_default || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID
    ? defaultLabel
    : slot.slot_id;
}

export function formatAccountShortLabel(slot: ProviderAccountSlot, defaultLabel: string): string {
  const full = formatAccountDisplayName(slot, defaultLabel);
  const at = full.indexOf("@");
  if (at > 0) {
    const prefix = full.slice(0, at);
    return prefix.length > 18 ? `${prefix.slice(0, 17)}…` : prefix;
  }
  return full.length > 18 ? `${full.slice(0, 17)}…` : full;
}

export function findQuotaSnapshotForSlot(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default">,
  quotas: readonly ProviderQuotaSnapshot[],
): ProviderQuotaSnapshot | null {
  const isDefault = slot.is_system_default || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
  for (const q of quotas) {
    if (q.provider !== slot.provider) continue;
    if (isDefault) {
      if (!q.account_slot_id || q.account_slot_id === DEFAULT_ACCOUNT_SLOT_ID) {
        return q;
      }
    } else if (q.account_slot_id === slot.slot_id) {
      return q;
    }
  }
  return null;
}

export interface SlotQuotaQueryOptions {
  model?: string | null;
  preferWeekly?: boolean;
}

function computePoolAwareRemainingPercent(
  snap: ProviderQuotaSnapshot,
  options?: SlotQuotaQueryOptions,
): number | null {
  if (snap.error || snap.windows.length === 0) return null;
  return resolvePoolAwareQuotaSelection(
    snap.windows,
    { provider: snap.provider, model: options?.model ?? null },
    Boolean(options?.preferWeekly),
  ).remainingPercent;
}

export function getSlotRemainingPercent(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default">,
  quotas: readonly ProviderQuotaSnapshot[],
  options?: SlotQuotaQueryOptions,
): number | null {
  const snap = findQuotaSnapshotForSlot(slot, quotas);
  if (!snap) return null;
  return computePoolAwareRemainingPercent(snap, options);
}

export function getSlotUsedPercent(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default">,
  quotas: readonly ProviderQuotaSnapshot[],
  options?: SlotQuotaQueryOptions,
): number | null {
  const rem = getSlotRemainingPercent(slot, quotas, options);
  return rem !== null ? Math.round(100 - rem) : null;
}

export function getSlotResetAt(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default" | "cooldown_until">,
  quotas: readonly ProviderQuotaSnapshot[],
): string | null {
  const snap = findQuotaSnapshotForSlot(slot, quotas);
  let earliestTs: number | null = null;
  let earliestIso: string | null = null;
  const consider = (iso: string | null | undefined) => {
    if (!iso) return;
    const ts = Date.parse(iso);
    if (Number.isNaN(ts)) return;
    if (earliestTs === null || ts < earliestTs) {
      earliestTs = ts;
      earliestIso = iso;
    }
  };
  consider(slot.cooldown_until);
  if (snap) {
    for (const w of snap.windows) {
      consider(w.resets_at);
    }
  }
  return earliestIso;
}

export function resolveActiveSlotForAgent(
  agent: Pick<AgentCardView, "provider" | "labels"> | null | undefined,
  slotsForProvider: readonly ProviderAccountSlot[],
  activeFailover?: Pick<ConversationFailoverState, "status" | "current_slot_id"> | null,
): ProviderAccountSlot | null {
  if (slotsForProvider.length === 0) return null;
  const pinnedId = agent?.labels?.["orbit.account_slot_id"]?.trim();
  if (pinnedId) {
    const pinned = slotsForProvider.find((s) => s.slot_id === pinnedId);
    if (pinned) return pinned;
  }
  const failoverSlotId =
    activeFailover && activeFailover.status !== "idle"
      ? activeFailover.current_slot_id?.trim()
      : undefined;
  if (failoverSlotId) {
    const failoverSlot = slotsForProvider.find((s) => s.slot_id === failoverSlotId);
    if (failoverSlot) return failoverSlot;
  }
  return (
    slotsForProvider.find((s) => s.is_default) ??
    slotsForProvider.find((s) => s.is_system_default || s.slot_id === DEFAULT_ACCOUNT_SLOT_ID) ??
    slotsForProvider[0] ??
    null
  );
}

/**
 * Resolve actionable failover candidates for `QuotaFailoverStrip`. Uses daemon-provided
 * `failover.candidates` when present and falls back to ready non-exhausted alternative slots from
 * host state (e.g. when talking to a remote daemon whose failover candidates were not refreshed
 * after a new account was added or promoted to default).
 */
export function resolveEffectiveFailoverCandidates(
  failover:
    | Pick<
        ConversationFailoverState,
        "provider" | "status" | "current_slot_id" | "candidates" | "default_credential_changed"
      >
    | null
    | undefined,
  slots: readonly ProviderAccountSlot[],
  quotas: readonly ProviderQuotaSnapshot[],
  defaultLabel: string,
  nowMs = Date.now(),
): FailoverCandidateSummary[] {
  if (!failover || failover.status === "idle") return [];
  if (failover.candidates.length > 0 || failover.default_credential_changed) {
    return failover.candidates;
  }
  if (
    failover.status !== "paused_partial_turn" &&
    failover.status !== "all_exhausted" &&
    failover.status !== "offer_available"
  ) {
    return [];
  }
  const currentId = failover.current_slot_id?.trim() || DEFAULT_ACCOUNT_SLOT_ID;
  const synthesized: Array<{ cand: FailoverCandidateSummary; isDefault: boolean }> = [];
  for (const slot of slots) {
    if (slot.provider !== failover.provider) continue;
    if (slot.slot_id === currentId) continue;
    if (slot.auth_state === "unauthenticated" || slot.auth_state === "auth_required") continue;
    if (isSlotExhausted(slot, quotas, nowMs)) continue;
    synthesized.push({
      isDefault: Boolean(slot.is_default),
      cand: {
        slot_id: slot.slot_id,
        label: formatAccountDisplayName(slot, defaultLabel),
        remaining_percent: getSlotRemainingPercent(slot, quotas),
        resets_at: getSlotResetAt(slot, quotas),
      },
    });
  }
  synthesized.sort((a, b) => {
    if (a.isDefault !== b.isDefault) return a.isDefault ? -1 : 1;
    const remA = a.cand.remaining_percent ?? 50;
    const remB = b.cand.remaining_percent ?? 50;
    if (remA !== remB) return remB - remA;
    const aSys = a.cand.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
    const bSys = b.cand.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
    return aSys === bSys ? 0 : aSys ? 1 : -1;
  });
  return synthesized.map((entry) => entry.cand);
}

/**
 * Determine which account slot `刷新登录态` (`Refresh login`) should switch or reload onto after
 * refreshing quotas and slots on the host.
 */
export function resolveRefreshLoginTargetSlot(
  failover:
    | Pick<
        ConversationFailoverState,
        "provider" | "status" | "current_slot_id" | "candidates" | "default_credential_changed"
      >
    | null
    | undefined,
  slots: readonly ProviderAccountSlot[],
  quotas: readonly ProviderQuotaSnapshot[],
  nowMs = Date.now(),
): string | null {
  if (!failover) return null;
  const currentId = failover.current_slot_id?.trim() || DEFAULT_ACCOUNT_SLOT_ID;
  const providerSlots = slots.filter((s) => s.provider === failover.provider);
  const hostDefault = providerSlots.find((s) => s.is_default) ?? null;
  if (
    hostDefault &&
    hostDefault.slot_id !== currentId &&
    hostDefault.auth_state !== "unauthenticated" &&
    hostDefault.auth_state !== "auth_required" &&
    !isSlotExhausted(hostDefault, quotas, nowMs)
  ) {
    return hostDefault.slot_id;
  }
  if (currentId === DEFAULT_ACCOUNT_SLOT_ID) {
    return DEFAULT_ACCOUNT_SLOT_ID;
  }
  const fallbackCandidates = resolveEffectiveFailoverCandidates(
    { ...failover, candidates: [] },
    slots,
    quotas,
    DEFAULT_ACCOUNT_SLOT_ID,
    nowMs,
  );
  return fallbackCandidates[0]?.slot_id ?? null;
}

export function countSignedInAccounts(
  slots: readonly ProviderAccountSlot[],
  provider: ProviderKind,
): number {
  let count = 0;
  for (const s of slots) {
    if (s.provider !== provider) continue;
    if (s.auth_state === "unauthenticated") continue;
    count += 1;
  }
  return count;
}

export function countExtraManagedSlots(
  slots: readonly ProviderAccountSlot[],
  provider: ProviderKind,
): number {
  let count = 0;
  for (const s of slots) {
    if (s.provider !== provider) continue;
    if (s.is_system_default || s.slot_id === DEFAULT_ACCOUNT_SLOT_ID) continue;
    count += 1;
  }
  return count;
}

export function isSlotExhausted(
  slot: ProviderAccountSlot,
  quotas: readonly ProviderQuotaSnapshot[],
  nowMs = Date.now(),
  options?: { model?: string | null },
): boolean {
  const remaining = getSlotRemainingPercent(slot, quotas, {
    model: options?.model,
    preferWeekly: false,
  });
  if (remaining !== null && remaining <= 0) {
    return true;
  }
  if (slot.cooldown_until) {
    const ts = Date.parse(slot.cooldown_until);
    if (!Number.isNaN(ts) && ts > nowMs) return true;
  }
  if (slot.auth_state === "exhausted") {
    const isMultiPoolProvider =
      slot.provider === "antigravity" || slot.provider === "claude_code";
    if (
      isMultiPoolProvider &&
      Boolean(options?.model?.trim()) &&
      remaining !== null &&
      remaining > 0
    ) {
      return false;
    }
    return true;
  }
  return false;
}

export function authStateI18nKey(state: AccountSlotAuthState):
  | "accounts.statusReady"
  | "accounts.statusExhausted"
  | "accounts.statusAuthRequired"
  | "accounts.statusUnauthenticated"
  | "accounts.statusCooldown"
  | "accounts.statusUnknown" {
  switch (state) {
    case "ready":
      return "accounts.statusReady";
    case "exhausted":
      return "accounts.statusExhausted";
    case "auth_required":
      return "accounts.statusAuthRequired";
    case "unauthenticated":
      return "accounts.statusUnauthenticated";
    case "cooldown":
      return "accounts.statusCooldown";
    default:
      return "accounts.statusUnknown";
  }
}

export function formatResetRemaining(
  iso: string | null | undefined,
  formatters: {
    now: () => string;
    mins: (m: number) => string;
    hours: (h: number) => string;
    hoursMins: (h: number, m: number) => string;
    days: (d: number) => string;
    daysHours: (d: number, h: number) => string;
  },
  nowMs = Date.now(),
): string | null {
  if (!iso) return null;
  const ts = Date.parse(iso);
  if (Number.isNaN(ts)) return null;
  const diffSecs = Math.round((ts - nowMs) / 1000);
  if (diffSecs <= 0) return formatters.now();
  const totalMins = Math.max(1, Math.round(diffSecs / 60));
  if (totalMins < 60) return formatters.mins(totalMins);
  const hours = Math.floor(totalMins / 60);
  const remMins = totalMins % 60;
  if (hours < 24) {
    return remMins > 0 ? formatters.hoursMins(hours, remMins) : formatters.hours(hours);
  }
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 ? formatters.daysHours(days, remHours) : formatters.days(days);
}

export function normalizeProjectPathForAccountPin(rawPath: string): string {
  let clean = rawPath.trim().replace(/\\/g, "/");
  if (!clean) return "";
  while (clean.length > 1 && clean.endsWith("/")) {
    clean = clean.slice(0, -1);
  }
  return clean;
}

export function projectAccountSlotKey(
  hostId: string,
  cwd: string,
  provider: ProviderKind | string,
): string {
  const h = hostId.trim();
  const p = normalizeProjectPathForAccountPin(cwd);
  const prov = String(provider).trim();
  if (!h || !p || !prov) return "";
  return `${h}::${p}::${prov}`;
}

/**
 * Resolve a project-pinned account slot for `(hostId, cwd, provider)` using exact match first,
 * then longest matching ancestor directory prefix so subdirectories inherit project pins.
 */
export function resolveProjectAccountSlotId(
  map: Readonly<Record<string, string>> | null | undefined,
  hostId: string | null | undefined,
  cwd: string | null | undefined,
  provider: ProviderKind | null | undefined,
): string | null {
  if (!map || !hostId || !cwd || !provider) return null;
  const h = hostId.trim();
  const normCwd = normalizeProjectPathForAccountPin(cwd);
  if (!h || !normCwd) return null;

  const exact = map[`${h}::${normCwd}::${provider}`]?.trim();
  if (exact) return exact;

  const prefix = `${h}::`;
  const suffix = `::${provider}`;
  let bestLen = -1;
  let bestSlot: string | null = null;
  for (const [k, rawVal] of Object.entries(map)) {
    const val = rawVal?.trim();
    if (!val || !k.startsWith(prefix) || !k.endsWith(suffix)) continue;
    const rawDir = k.slice(prefix.length, k.length - suffix.length);
    const pinnedDir = normalizeProjectPathForAccountPin(rawDir);
    if (!pinnedDir) continue;
    if (pinnedDir === normCwd) return val;
    const dirWithSlash = pinnedDir === "/" ? "/" : `${pinnedDir}/`;
    if (normCwd.startsWith(dirWithSlash) && pinnedDir.length > bestLen) {
      bestLen = pinnedDir.length;
      bestSlot = val;
    }
  }
  return bestSlot;
}

/**
 * Predict the slot the daemon will pick when `new_session_strategy === "least_used_weekly"`
 * (pool-aware weekly remaining %, broken by pool-aware 5h/effective headroom %, then default).
 */
export function predictLeastUsedWeeklySlot(
  slots: readonly ProviderAccountSlot[],
  quotas: readonly ProviderQuotaSnapshot[],
  model: string | null = null,
  nowMs = Date.now(),
): ProviderAccountSlot | null {
  let best: {
    slot: ProviderAccountSlot;
    known: boolean;
    weeklyRem: number;
    effRem: number;
    isDef: boolean;
  } | null = null;
  for (const slot of slots) {
    if (
      slot.auth_state === "unauthenticated" ||
      slot.auth_state === "auth_required" ||
      slot.auth_state === "exhausted"
    ) {
      continue;
    }
    if (slot.cooldown_until) {
      const ts = Date.parse(slot.cooldown_until);
      if (!Number.isNaN(ts) && ts > nowMs) continue;
    }
    if (isSlotExhausted(slot, quotas, nowMs, { model })) continue;
    const weeklyRem = getSlotRemainingPercent(slot, quotas, { model, preferWeekly: true });
    const effRem = getSlotRemainingPercent(slot, quotas, { model, preferWeekly: false });
    const cand = {
      slot,
      known: weeklyRem !== null,
      weeklyRem: weeklyRem ?? -1,
      effRem: effRem ?? -1,
      isDef: Boolean(slot.is_default),
    };
    const isBetter =
      !best ||
      (cand.known && !best.known) ||
      (cand.known === best.known &&
        (cand.weeklyRem > best.weeklyRem ||
          (cand.weeklyRem === best.weeklyRem &&
            (cand.effRem > best.effRem ||
              (cand.effRem === best.effRem && cand.isDef && !best.isDef)))));
    if (isBetter) {
      best = cand;
    }
  }
  return best?.slot ?? null;
}

export type DraftAccountSource = "draft_override" | "project_pin" | "auto_least_used" | "host_default";

export interface ResolvedDraftAccount {
  slot: ProviderAccountSlot | null;
  source: DraftAccountSource;
  explicitRequestSlotId: string | null;
}

/**
 * Resolve effective new-session account with strict precedence:
 * `draftOverride > projectPin > hostPolicy (least_used_weekly / default_slot)`.
 */
export function resolveEffectiveDraftAccount(args: {
  draftOverrideSlotId: string | null | undefined;
  projectPinnedSlotId: string | null | undefined;
  slotsForProvider: readonly ProviderAccountSlot[];
  quotas: readonly ProviderQuotaSnapshot[];
  newSessionStrategy: "default_slot" | "least_used_weekly" | null | undefined;
  model?: string | null;
  nowMs?: number;
}): ResolvedDraftAccount {
  const findAuthenticated = (rawId: string | null | undefined): ProviderAccountSlot | null => {
    const id = rawId?.trim();
    if (!id) return null;
    const matched = args.slotsForProvider.find((s) => s.slot_id === id) ?? null;
    if (!matched) return null;
    if (matched.auth_state === "unauthenticated" || matched.auth_state === "auth_required") {
      return null;
    }
    return matched;
  };

  const draftSlot = findAuthenticated(args.draftOverrideSlotId);
  if (draftSlot) {
    return { slot: draftSlot, source: "draft_override", explicitRequestSlotId: draftSlot.slot_id };
  }
  const projectSlot = findAuthenticated(args.projectPinnedSlotId);
  if (projectSlot) {
    return { slot: projectSlot, source: "project_pin", explicitRequestSlotId: projectSlot.slot_id };
  }
  if (args.newSessionStrategy === "least_used_weekly" && args.slotsForProvider.length > 1) {
    const predicted = predictLeastUsedWeeklySlot(
      args.slotsForProvider,
      args.quotas,
      args.model ?? null,
      args.nowMs ?? Date.now(),
    );
    if (predicted) {
      return { slot: predicted, source: "auto_least_used", explicitRequestSlotId: null };
    }
  }
  const fallback = resolveActiveSlotForAgent(null, args.slotsForProvider, null);
  return { slot: fallback, source: "host_default", explicitRequestSlotId: null };
}
