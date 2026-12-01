import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import {
  type PersonalAgentActivityEntry,
  type PersonalAgentBriefingView,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { orbitActions, subscribeOrbitTopics, useOrbitSelector } from "@/state/orbit-store";
import { selectPersonalAgentRef } from "@/state/selectors/personal-agent-selectors";
import {
  type SinceLastVisitSummary,
  computeActivityTriggerSignature,
  computeSinceLastVisitSummary,
  createActivityFetchBackoffController,
  filterActivityForPersonalAgent,
  getHostActivityEpoch,
} from "./personal-agent-briefing-model";

export { computeActivityTriggerSignature };

const BRIEFING_THROTTLE_MS = 160;
const ACTIVITY_THROTTLE_MS = 750;
const ACTIVITY_FETCH_LIMIT = 50;
const LAST_VISIT_STORAGE_KEY = "orbit.desktop.pa.last_visit_ms.v1";

interface BriefingStoreSnapshot {
  briefing: PersonalAgentBriefingView | null;
  activity: PersonalAgentActivityEntry[];
  loading: boolean;
  activityLoading: boolean;
}

const EMPTY_ACTIVITY: PersonalAgentActivityEntry[] = [];

let currentSnapshot: BriefingStoreSnapshot = {
  briefing: null,
  activity: EMPTY_ACTIVITY,
  loading: false,
  activityLoading: false,
};

const listeners = new Set<() => void>();
let unsubscribeOrbitFleet: (() => void) | null = null;
let activityConsumerCount = 0;

let briefingTimerId: number | null = null;
let briefingReqSeq = 0;
let activityTimerId: number | null = null;
let activityReqSeq = 0;
let lastActivitySignature = "";
let lastActivityHostId: string | null = null;
const activityBackoff = createActivityFetchBackoffController();

function emitChange(): void {
  for (const listener of listeners) {
    listener();
  }
}

function updateSnapshot(patch: Partial<BriefingStoreSnapshot>): void {
  currentSnapshot = { ...currentSnapshot, ...patch };
  emitChange();
}

function resolveActivityHostId(
  explicitHostId?: string | null,
): string | null {
  const snap = orbitActions.getSnapshot();
  const pa = selectPersonalAgentRef(snap);
  return (
    explicitHostId ??
    pa?.hostId ??
    currentSnapshot.briefing?.personal_agent?.host_id ??
    null
  );
}

async function fetchBriefingNow(): Promise<void> {
  const reqId = ++briefingReqSeq;
  const snap = orbitActions.getSnapshot();
  const primaryHostId = snap.primaryRouterHostId;
  if (currentSnapshot.briefing === null && !currentSnapshot.loading) {
    updateSnapshot({ loading: true });
  }
  try {
    const view = await orbitIpc.getPersonalAgentBriefing(primaryHostId);
    if (reqId !== briefingReqSeq) return;
    updateSnapshot({ briefing: view, loading: false });
  } catch {
    if (reqId !== briefingReqSeq) return;
    updateSnapshot({ loading: false });
  }
}

async function fetchActivityNow(
  explicitHostId?: string | null,
  options?: { force?: boolean },
): Promise<void> {
  const snap = orbitActions.getSnapshot();
  const hostId = resolveActivityHostId(explicitHostId);
  if (!hostId) {
    if (currentSnapshot.activity.length > 0 || currentSnapshot.activityLoading) {
      updateSnapshot({ activity: EMPTY_ACTIVITY, activityLoading: false });
    }
    return;
  }

  const hostEpoch = getHostActivityEpoch(snap.hostDetails[hostId]);
  activityBackoff.reconcileHostEpoch(hostId, hostEpoch);
  const nowMs = Date.now();
  if (!activityBackoff.canFetch(hostId, nowMs, options)) {
    if (currentSnapshot.activityLoading) {
      updateSnapshot({ activityLoading: false });
    }
    return;
  }

  const reqId = ++activityReqSeq;
  lastActivityHostId = hostId;
  if (currentSnapshot.activity.length === 0 && !currentSnapshot.activityLoading) {
    updateSnapshot({ activityLoading: true });
  }
  try {
    const entries = await orbitIpc.listPersonalAgentActivity(hostId, ACTIVITY_FETCH_LIMIT);
    if (reqId !== activityReqSeq) return;
    activityBackoff.recordSuccess(hostId);
    updateSnapshot({ activity: entries ?? EMPTY_ACTIVITY, activityLoading: false });
  } catch (err) {
    if (reqId !== activityReqSeq) return;
    activityBackoff.recordFailure(hostId, err, Date.now(), hostEpoch);
    updateSnapshot({ activityLoading: false });
  }
}

function scheduleBriefingRefresh(immediate = false): void {
  if (typeof window === "undefined") {
    void fetchBriefingNow();
    return;
  }
  if (immediate) {
    if (briefingTimerId !== null) {
      window.clearTimeout(briefingTimerId);
      briefingTimerId = null;
    }
    void fetchBriefingNow();
    return;
  }
  if (briefingTimerId !== null) return;
  briefingTimerId = window.setTimeout(() => {
    briefingTimerId = null;
    void fetchBriefingNow();
  }, BRIEFING_THROTTLE_MS);
}

function scheduleActivityRefresh(immediate = false, options?: { force?: boolean }): void {
  if (activityConsumerCount <= 0) return;
  const hostId = resolveActivityHostId();
  let delayMs = immediate ? 0 : ACTIVITY_THROTTLE_MS;
  if (hostId && !options?.force) {
    const snap = orbitActions.getSnapshot();
    activityBackoff.reconcileHostEpoch(hostId, getHostActivityEpoch(snap.hostDetails[hostId]));
    const backoffDelay = activityBackoff.getDelayMs(hostId, Date.now());
    if (backoffDelay === null) {
      // RPC is unsupported by this daemon version; stay paused until host reconnects/upgrades.
      return;
    }
    if (backoffDelay > delayMs) {
      delayMs = backoffDelay;
    }
  }
  if (typeof window === "undefined") {
    if (delayMs === 0) {
      void fetchActivityNow(hostId, options);
    }
    return;
  }
  if (delayMs === 0) {
    if (activityTimerId !== null) {
      window.clearTimeout(activityTimerId);
      activityTimerId = null;
    }
    void fetchActivityNow(hostId, options);
    return;
  }
  if (activityTimerId !== null) return;
  activityTimerId = window.setTimeout(() => {
    activityTimerId = null;
    void fetchActivityNow(undefined, options);
  }, delayMs);
}

function onFleetStoreChanged(): void {
  scheduleBriefingRefresh(false);
  if (activityConsumerCount > 0) {
    const snap = orbitActions.getSnapshot();
    const pa = selectPersonalAgentRef(snap);
    const activeHostId = pa?.hostId ?? currentSnapshot.briefing?.personal_agent?.host_id ?? null;
    const epochReset = activeHostId
      ? activityBackoff.reconcileHostEpoch(
          activeHostId,
          getHostActivityEpoch(snap.hostDetails[activeHostId]),
        )
      : false;
    const nextSig = computeActivityTriggerSignature(snap.hostDetails, pa);
    const hostChanged = (pa?.hostId ?? null) !== lastActivityHostId;
    if (hostChanged || epochReset || nextSig !== lastActivitySignature) {
      lastActivitySignature = nextSig;
      scheduleActivityRefresh(hostChanged || epochReset);
    }
  }
}

function ensureFleetSubscription(): void {
  if (unsubscribeOrbitFleet !== null) return;
  unsubscribeOrbitFleet = subscribeOrbitTopics("fleet", onFleetStoreChanged);
  scheduleBriefingRefresh(true);
}

function releaseFleetSubscriptionIfIdle(): void {
  if (listeners.size > 0) return;
  unsubscribeOrbitFleet?.();
  unsubscribeOrbitFleet = null;
  if (briefingTimerId !== null && typeof window !== "undefined") {
    window.clearTimeout(briefingTimerId);
    briefingTimerId = null;
  }
  if (activityTimerId !== null && typeof window !== "undefined") {
    window.clearTimeout(activityTimerId);
    activityTimerId = null;
  }
}

function subscribeBriefingStore(listener: () => void): () => void {
  listeners.add(listener);
  ensureFleetSubscription();
  return () => {
    listeners.delete(listener);
    releaseFleetSubscriptionIfIdle();
  };
}

function getBriefingSnapshot(): BriefingStoreSnapshot {
  return currentSnapshot;
}

/**
 * Triggers an immediate refresh of the Personal Agent briefing projection and (when active)
 * its automated decision activity log.
 */
export function refreshPersonalAgentBriefing(opts?: { includeActivity?: boolean }): void {
  scheduleBriefingRefresh(true);
  if (opts?.includeActivity) {
    void fetchActivityNow(undefined, { force: true });
  } else if (activityConsumerCount > 0) {
    scheduleActivityRefresh(true, { force: true });
  }
}

/**
 * Subscribes to the throttled `getPersonalAgentBriefing` projection and, when `includeActivity`
 * is true (i.e. Personal Agent home is open), refreshes `listPersonalAgentActivity` on open
 * and on permission/agent updates.
 */
export function usePersonalAgentBriefing(opts?: {
  enabled?: boolean;
  includeActivity?: boolean;
}): {
  briefing: PersonalAgentBriefingView | null;
  activity: PersonalAgentActivityEntry[];
  loading: boolean;
  activityLoading: boolean;
  refresh: (refreshOpts?: { includeActivity?: boolean }) => void;
} {
  const enabled = opts?.enabled ?? true;
  const includeActivity = Boolean(enabled && opts?.includeActivity);

  const paRef = useOrbitSelector(selectPersonalAgentRef);
  const paHostId = paRef?.hostId ?? null;
  const paAgentId = paRef?.agentId ?? null;

  const snap = useSyncExternalStore(
    enabled ? subscribeBriefingStore : noopSubscribe,
    getBriefingSnapshot,
    getBriefingSnapshot,
  );

  useEffect(() => {
    if (!includeActivity) return;
    activityConsumerCount += 1;
    const snap = orbitActions.getSnapshot();
    lastActivitySignature = computeActivityTriggerSignature(
      snap.hostDetails,
      paHostId && paAgentId ? { hostId: paHostId, agentId: paAgentId } : null,
    );
    void fetchActivityNow(paHostId);
    return () => {
      activityConsumerCount = Math.max(0, activityConsumerCount - 1);
      if (activityConsumerCount === 0 && activityTimerId !== null && typeof window !== "undefined") {
        window.clearTimeout(activityTimerId);
        activityTimerId = null;
      }
    };
  }, [includeActivity, paHostId, paAgentId]);

  const filteredActivity = useMemo(
    () =>
      includeActivity
        ? filterActivityForPersonalAgent(
            snap.activity,
            snap.briefing,
            paHostId && paAgentId ? { hostId: paHostId, agentId: paAgentId } : null,
          )
        : EMPTY_ACTIVITY,
    [includeActivity, snap.activity, snap.briefing, paHostId, paAgentId],
  );

  const refresh = useCallback((refreshOpts?: { includeActivity?: boolean }) => {
    refreshPersonalAgentBriefing({
      includeActivity: refreshOpts?.includeActivity ?? includeActivity,
    });
  }, [includeActivity]);

  return {
    briefing: enabled ? snap.briefing : null,
    activity: filteredActivity,
    loading: enabled ? snap.loading : false,
    activityLoading: includeActivity ? snap.activityLoading : false,
    refresh,
  };
}

function noopSubscribe(): () => void {
  return () => {};
}

function readStoredLastVisitMap(): Record<string, number> {
  if (typeof window === "undefined") return {};
  try {
    const raw = window.localStorage.getItem(LAST_VISIT_STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    return parsed && typeof parsed === "object" ? (parsed as Record<string, number>) : {};
  } catch {
    return {};
  }
}

function writeStoredLastVisit(scopeKey: string, tsMs: number): void {
  if (typeof window === "undefined" || !scopeKey) return;
  try {
    const map = readStoredLastVisitMap();
    map[scopeKey] = tsMs;
    window.localStorage.setItem(LAST_VISIT_STORAGE_KEY, JSON.stringify(map));
  } catch {
    // Ignore storage quota / privacy errors
  }
}

/**
 * Tracks the user's previous Personal Agent visit timestamp so the conversation can show a
 * dismissible "While you were away" summary (`completed` + `auto_handled`).
 */
export function usePersonalAgentAwayBanner(
  scopeKey: string | null,
  briefing: PersonalAgentBriefingView | null,
  filteredActivity: readonly PersonalAgentActivityEntry[],
): {
  summary: SinceLastVisitSummary;
  dismissed: boolean;
  dismiss: () => void;
} {
  const [dismissedScopeKey, setDismissedScopeKey] = useState<string | null>(null);
  const previousVisitRef = useRef<{ scopeKey: string | null; tsMs: number | null }>({
    scopeKey: null,
    tsMs: null,
  });

  if (scopeKey !== previousVisitRef.current.scopeKey) {
    const stored = scopeKey ? (readStoredLastVisitMap()[scopeKey] ?? null) : null;
    previousVisitRef.current = { scopeKey, tsMs: stored };
  }

  useEffect(() => {
    if (!scopeKey) return;
    const recordNow = () => writeStoredLastVisit(scopeKey, Date.now());
    const onVisibility = () => {
      if (document.visibilityState !== "visible") {
        recordNow();
      }
    };
    window.addEventListener("pagehide", recordNow);
    document.addEventListener("visibilitychange", onVisibility);
    return () => {
      recordNow();
      window.removeEventListener("pagehide", recordNow);
      document.removeEventListener("visibilitychange", onVisibility);
    };
  }, [scopeKey]);

  const summary = useMemo(
    () =>
      computeSinceLastVisitSummary(
        briefing,
        filteredActivity,
        previousVisitRef.current.tsMs,
      ),
    [briefing, filteredActivity],
  );

  const dismiss = useCallback(() => {
    if (!scopeKey) return;
    setDismissedScopeKey(scopeKey);
    const now = Date.now();
    previousVisitRef.current = { scopeKey, tsMs: now };
    writeStoredLastVisit(scopeKey, now);
  }, [scopeKey]);

  return {
    summary,
    dismissed: scopeKey !== null && dismissedScopeKey === scopeKey,
    dismiss,
  };
}
