import type {
  AccountSlotAuthState,
  AgentCardView,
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

export function formatAccountDisplayName(slot: ProviderAccountSlot, defaultLabel: string): string {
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

export function getSlotRemainingPercent(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default">,
  quotas: readonly ProviderQuotaSnapshot[],
): number | null {
  const snap = findQuotaSnapshotForSlot(slot, quotas);
  if (!snap || snap.error || snap.windows.length === 0) return null;
  let minRem: number | null = null;
  for (const w of snap.windows) {
    if (w.unknown || !Number.isFinite(w.used_percent)) continue;
    const rem = Math.max(0, Math.min(100, 100 - w.used_percent));
    minRem = minRem === null ? rem : Math.min(minRem, rem);
  }
  return minRem !== null ? Math.round(minRem) : null;
}

export function getSlotUsedPercent(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id" | "is_system_default">,
  quotas: readonly ProviderQuotaSnapshot[],
): number | null {
  const snap = findQuotaSnapshotForSlot(slot, quotas);
  if (!snap || snap.error || snap.windows.length === 0) return null;
  let maxUsed: number | null = null;
  for (const w of snap.windows) {
    if (w.unknown || !Number.isFinite(w.used_percent)) continue;
    const used = Math.max(0, Math.min(100, w.used_percent));
    maxUsed = maxUsed === null ? used : Math.max(maxUsed, used);
  }
  return maxUsed !== null ? Math.round(maxUsed) : null;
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
): ProviderAccountSlot | null {
  if (slotsForProvider.length === 0) return null;
  const pinnedId = agent?.labels?.["orbit.account_slot_id"]?.trim();
  if (pinnedId) {
    const pinned = slotsForProvider.find((s) => s.slot_id === pinnedId);
    if (pinned) return pinned;
  }
  return (
    slotsForProvider.find((s) => s.is_default) ??
    slotsForProvider.find((s) => s.is_system_default || s.slot_id === DEFAULT_ACCOUNT_SLOT_ID) ??
    slotsForProvider[0] ??
    null
  );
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
): boolean {
  if (slot.auth_state === "exhausted") return true;
  if (slot.cooldown_until) {
    const ts = Date.parse(slot.cooldown_until);
    if (!Number.isNaN(ts) && ts > nowMs) return true;
  }
  const used = getSlotUsedPercent(slot, quotas);
  return used !== null && used >= 100;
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
