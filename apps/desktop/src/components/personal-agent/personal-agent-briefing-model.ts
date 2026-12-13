import {
  type AgentListItemStatus,
  mapBriefingWorkerStateToStatus,
} from "../../lib/agent-list-item.ts";
import type {
  AgentCardView,
  BriefingDecision,
  BriefingMission,
  BriefingWaitItem,
  BriefingWorker,
  ConditionalTimerRecord,
  GoalRunRecord,
  HostDetailView,
  PersonalAgentActivityEntry,
  PersonalAgentBriefingView,
  PersonalRouterConfig,
  ProviderKind,
  RouterHostCapabilities,
} from "../../lib/orbit-ipc.ts";
import type { ArchivedThreadEntry, WindowedAgentStageView } from "../../state/store-types.ts";

export const PA_LAST_VISIT_STORAGE_KEY = "orbit.desktop.pa.last_visit_ms.v1";

export function readStoredPaLastVisitMap(): Record<string, number> {
  if (typeof window === "undefined") return {};
  try {
    const raw = window.localStorage.getItem(PA_LAST_VISIT_STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    return parsed && typeof parsed === "object" ? (parsed as Record<string, number>) : {};
  } catch {
    return {};
  }
}

export function mergeSyncedPaLastVisitMs(synced: Readonly<Record<string, number>>): void {
  if (typeof window === "undefined") return;
  const entries = Object.entries(synced);
  if (entries.length === 0) return;
  try {
    const map = readStoredPaLastVisitMap();
    let changed = false;
    for (const [scopeKey, tsMs] of entries) {
      if (!scopeKey || typeof tsMs !== "number" || !Number.isFinite(tsMs) || tsMs <= 0) continue;
      if ((map[scopeKey] ?? 0) < tsMs) {
        map[scopeKey] = Math.trunc(tsMs);
        changed = true;
      }
    }
    if (changed) {
      window.localStorage.setItem(PA_LAST_VISIT_STORAGE_KEY, JSON.stringify(map));
    }
  } catch {
    // Ignore storage quota / privacy errors
  }
}

export interface PersonalAgentIdentity {
  readonly hostId: string;
  readonly agentId: string;
}

export interface SinceLastVisitSummary {
  readonly completed: number;
  readonly autoHandled: number;
  readonly hasSummary: boolean;
}

export type LiveBriefingAgentCard = AgentCardView & {
  status?: { state: string; source?: string };
};

export interface PartitionedBriefingWorker {
  readonly key: string;
  readonly worker: BriefingWorker;
  readonly status: AgentListItemStatus;
  readonly indentLevel: number;
  readonly parentHostId: string | null;
  readonly lineage: string | null;
  readonly archivable: boolean;
  readonly fromOtherActive: boolean;
}

export interface PartitionedBriefingWorkers {
  readonly runningMissionWorkers: readonly PartitionedBriefingWorker[];
  readonly runningOtherWorkers: readonly PartitionedBriefingWorker[];
  readonly completedWorkers: readonly PartitionedBriefingWorker[];
  readonly archivableCompletedWorkers: readonly PartitionedBriefingWorker[];
  readonly inProgressCount: number;
}

export function briefingWorkerKey(hostId: string, agentId: string): string {
  return `${hostId}::${agentId}`;
}

function isBriefingAgentArchived(
  liveAgent: LiveBriefingAgentCard | null,
  archivedThreads: Readonly<Record<string, ArchivedThreadEntry>> | undefined,
  hostId: string,
  agentId: string,
): boolean {
  if (liveAgent?.archived_at_rfc3339) return true;
  return Boolean(archivedThreads?.[briefingWorkerKey(hostId, agentId)]);
}

function isLiveAgentStatusFailed(liveAgent: LiveBriefingAgentCard): boolean {
  const state = liveAgent.status?.state;
  const lower = liveAgent.status_label?.toLowerCase() ?? "";
  return state === "error" || /error|fail/.test(lower);
}

function isLiveAgentStatusCanceled(liveAgent: LiveBriefingAgentCard): boolean {
  const state = liveAgent.status?.state;
  const lower = liveAgent.status_label?.toLowerCase() ?? "";
  return state === "closed" || /cancel|interrupt|stopped|closed/.test(lower);
}

/**
 * Resolves the authoritative live `AgentListItemStatus` for a briefing worker by reconciling
 * the Rust briefing projection with the latest in-memory `AgentCardView` from `hostDetails`.
 *
 * Guarantees that completed, idle, stopped, or timer/background-waiting sessions are NEVER
 * classified as `"running"` even during brief briefing refresh windows.
 */
export function resolveEffectiveBriefingWorkerStatus(
  worker: BriefingWorker,
  liveAgent: LiveBriefingAgentCard | null,
  hasActiveManagedChild = false,
): AgentListItemStatus {
  if (!liveAgent) {
    return mapBriefingWorkerStateToStatus(worker.state, null);
  }

  const liveState = liveAgent.status?.state;
  if (liveAgent.is_awaiting_permission || liveState === "awaiting_permission") {
    return "awaiting_permission";
  }
  if (isLiveAgentStatusFailed(liveAgent)) {
    return "failed";
  }

  const isWakeupWaiting =
    liveState === "waiting" ||
    (liveState === "autonomous_wakeup" &&
      typeof liveAgent.status?.source === "string" &&
      liveAgent.status.source.trim().startsWith("waiting:"));

  const isLiveForegroundRunning =
    !liveAgent.has_background_tasks &&
    !isWakeupWaiting &&
    (liveState === "initializing" ||
      liveState === "running" ||
      liveState === "autonomous_wakeup" ||
      (liveState === undefined &&
        liveAgent.is_running &&
        !/^(?:waiting\b|running\s*\(.*background task|background task$)/i.test(
          liveAgent.status_label?.trim() ?? "",
        )));

  if (isLiveForegroundRunning) {
    return "running";
  }

  if (isLiveAgentStatusCanceled(liveAgent)) {
    return "canceled";
  }

  if (
    liveAgent.has_background_tasks ||
    liveAgent.has_armed_timers ||
    (isWakeupWaiting && !liveAgent.has_running_subagents) ||
    (liveAgent.has_pending_async_work && !liveAgent.has_running_subagents)
  ) {
    return "idle";
  }

  // Preserve running state at the Conversation dimension when this conversation owns active
  // internal subagents (managed or provider-native) that are not projected as separate rows.
  if (
    liveAgent.has_running_subagents &&
    !hasActiveManagedChild &&
    worker.state === "running"
  ) {
    return "running";
  }

  if (liveAgent.latest_seq > 0 || worker.state === "done") {
    return "completed";
  }

  return "idle";
}

function isWorkerArchivable(
  liveAgent: LiveBriefingAgentCard | null,
  status: AgentListItemStatus,
): boolean {
  if (status === "running" || status === "awaiting_permission") return false;
  if (
    liveAgent?.has_background_tasks ||
    liveAgent?.has_armed_timers ||
    liveAgent?.has_pending_async_work
  ) {
    return false;
  }
  return true;
}

/**
 * Splits Personal Agent briefing missions and `other_active` workers strictly by true live
 * execution state:
 * - `runningMissionWorkers` / `runningOtherWorkers`: ONLY actively executing (`"running"`)
 *   workers (plus any un-surfaced `"awaiting_permission"` fallback not already in `needs_you`).
 * - `completedWorkers`: settled PA workers (`"completed"`, `"canceled"`, `"idle"`, and any
 *   un-surfaced `"failed"` fallback), preserving mission indentation when siblings share the
 *   same group and preserving parent lineage in hover tooltips when split across groups.
 * - Deduplicates agents already surfaced in `needs_you` and omits archived settled workers.
 */
export function partitionBriefingWorkers(params: {
  missions: readonly BriefingMission[];
  otherActive: readonly BriefingWorker[];
  needsYou: readonly BriefingDecision[];
  hostDetails: Readonly<Record<string, HostDetailView>>;
  archivedThreads?: Readonly<Record<string, ArchivedThreadEntry>>;
}): PartitionedBriefingWorkers {
  const { missions, otherActive, needsYou, hostDetails, archivedThreads } = params;

  const findLiveAgent = (hostId: string, agentId: string): LiveBriefingAgentCard | null =>
    (hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId) as
      | LiveBriefingAgentCard
      | undefined) ?? null;

  const needsYouAgentKeys = new Set<string>();
  for (const decision of needsYou) {
    needsYouAgentKeys.add(briefingWorkerKey(decision.host_id, decision.agent_id));
  }

  const seenKeys = new Set<string>();
  const runningMissionWorkers: PartitionedBriefingWorker[] = [];
  const completedWorkers: PartitionedBriefingWorker[] = [];

  for (const mission of missions) {
    const childEntries = mission.workers.map((child) => {
      const key = briefingWorkerKey(child.host_id, child.agent_id);
      const liveAgent = findLiveAgent(child.host_id, child.agent_id);
      const status = resolveEffectiveBriefingWorkerStatus(child, liveAgent, false);
      return { worker: child, key, liveAgent, status };
    });

    const hasActiveManagedChild = childEntries.some(
      (c) => c.status === "running" || c.status === "awaiting_permission",
    );

    const rootKey = briefingWorkerKey(mission.root.host_id, mission.root.agent_id);
    const rootLive = findLiveAgent(mission.root.host_id, mission.root.agent_id);
    const rootStatus = resolveEffectiveBriefingWorkerStatus(
      mission.root,
      rootLive,
      hasActiveManagedChild,
    );
    const rootArchived = isBriefingAgentArchived(
      rootLive,
      archivedThreads,
      mission.root.host_id,
      mission.root.agent_id,
    );
    const rootInNeedsYou = needsYouAgentKeys.has(rootKey);

    let rootPlacedInRunning = false;
    let rootPlacedInCompleted = false;

    if (!seenKeys.has(rootKey)) {
      seenKeys.add(rootKey);
      if (rootStatus === "running" || (rootStatus === "awaiting_permission" && !rootInNeedsYou)) {
        runningMissionWorkers.push({
          key: rootKey,
          worker: mission.root,
          status: rootStatus,
          indentLevel: 0,
          parentHostId: null,
          lineage: null,
          archivable: false,
          fromOtherActive: false,
        });
        rootPlacedInRunning = true;
      } else if (
        !rootArchived &&
        rootStatus !== "awaiting_permission" &&
        !(rootStatus === "failed" && rootInNeedsYou)
      ) {
        completedWorkers.push({
          key: rootKey,
          worker: mission.root,
          status: rootStatus,
          indentLevel: 0,
          parentHostId: null,
          lineage: null,
          archivable: isWorkerArchivable(rootLive, rootStatus),
          fromOtherActive: false,
        });
        rootPlacedInCompleted = true;
      }
    }

    for (const child of childEntries) {
      if (seenKeys.has(child.key)) continue;
      seenKeys.add(child.key);

      const childArchived = isBriefingAgentArchived(
        child.liveAgent,
        archivedThreads,
        child.worker.host_id,
        child.worker.agent_id,
      );
      const childInNeedsYou = needsYouAgentKeys.has(child.key);
      const lineage =
        mission.root.title.trim() && mission.root.title.trim() !== child.worker.title.trim()
          ? `${mission.root.title.trim()} → ${child.worker.title.trim()}`
          : null;

      if (
        child.status === "running" ||
        (child.status === "awaiting_permission" && !childInNeedsYou)
      ) {
        runningMissionWorkers.push({
          key: child.key,
          worker: child.worker,
          status: child.status,
          indentLevel: rootPlacedInRunning ? 1 : 0,
          parentHostId: rootPlacedInRunning ? mission.root.host_id : null,
          lineage,
          archivable: false,
          fromOtherActive: false,
        });
      } else if (
        !childArchived &&
        child.status !== "awaiting_permission" &&
        !(child.status === "failed" && childInNeedsYou)
      ) {
        completedWorkers.push({
          key: child.key,
          worker: child.worker,
          status: child.status,
          indentLevel: rootPlacedInCompleted ? 1 : 0,
          parentHostId: rootPlacedInCompleted ? mission.root.host_id : null,
          lineage,
          archivable: isWorkerArchivable(child.liveAgent, child.status),
          fromOtherActive: false,
        });
      }
    }
  }

  const runningOtherWorkers: PartitionedBriefingWorker[] = [];
  for (const worker of otherActive) {
    const key = briefingWorkerKey(worker.host_id, worker.agent_id);
    if (seenKeys.has(key)) continue;
    seenKeys.add(key);

    const liveAgent = findLiveAgent(worker.host_id, worker.agent_id);
    const status = resolveEffectiveBriefingWorkerStatus(worker, liveAgent, false);
    const inNeedsYou = needsYouAgentKeys.has(key);
    const archived = isBriefingAgentArchived(
      liveAgent,
      archivedThreads,
      worker.host_id,
      worker.agent_id,
    );

    if (archived) continue;
    if (status === "running" || (status === "awaiting_permission" && !inNeedsYou)) {
      runningOtherWorkers.push({
        key,
        worker,
        status,
        indentLevel: 0,
        parentHostId: null,
        lineage: null,
        archivable: false,
        fromOtherActive: true,
      });
    }
  }

  const archivableCompletedWorkers = completedWorkers.filter((item) => item.archivable);
  const inProgressCount = runningMissionWorkers.length + runningOtherWorkers.length;

  return {
    runningMissionWorkers,
    runningOtherWorkers,
    completedWorkers,
    archivableCompletedWorkers,
    inProgressCount,
  };
}

/**
 * Resolves the live `GoalRunRecord` backing a `BriefingWaitItem` so the Briefing Rail can
 * directly render the shared interactive `OverviewGoalRow`.
 */
export function findLiveBriefingGoal(
  item: BriefingWaitItem,
  hostDetails: Readonly<Record<string, HostDetailView>>,
): GoalRunRecord | null {
  if (item.kind !== "goal") return null;
  const goals = hostDetails[item.host_id]?.goal_runs;
  if (!goals || goals.length === 0) return null;
  const exact = goals.find((g) => `goal:${item.host_id}:${g.goal_id}` === item.key);
  if (exact && exact.status !== "succeeded" && exact.status !== "failed" && exact.status !== "canceled") {
    return exact;
  }
  return (
    goals.find(
      (g) =>
        g.agent_id === item.agent_id &&
        (g.status === "running" || g.status === "verifying" || g.status === "paused"),
    ) ?? null
  );
}

/**
 * Resolves the live armed `ConditionalTimerRecord` backing a `BriefingWaitItem` so the
 * Briefing Rail can directly render the shared interactive `ArmedTimerRow`.
 */
export function findLiveBriefingTimer(
  item: BriefingWaitItem,
  hostDetails: Readonly<Record<string, HostDetailView>>,
): ConditionalTimerRecord | null {
  if (item.kind !== "timer") return null;
  const timers = hostDetails[item.host_id]?.conditional_timers;
  if (!timers || timers.length === 0) return null;
  return (
    timers.find(
      (tm) => `timer:${item.host_id}:${tm.timer_id}` === item.key && tm.state === "armed",
    ) ?? null
  );
}

/**
 * Filters raw daemon activity logs (which include all Guardian Tier-1 / permission-rule
 * auto-decisions on the host) to strictly the Personal Agent and its dispatched worker subtree.
 */
export function filterActivityForPersonalAgent(
  entries: readonly PersonalAgentActivityEntry[],
  briefing: PersonalAgentBriefingView | null,
  pa: PersonalAgentIdentity | null,
  sourceHostId?: string | null,
): PersonalAgentActivityEntry[] {
  if (entries.length === 0) return [];
  if (!pa) return [];
  if (sourceHostId && sourceHostId !== pa.hostId) return [];

  const paScopedKeys = new Set<string>([`${pa.hostId}::${pa.agentId}`]);
  const paAgentIds = new Set<string>([pa.agentId]);

  const addWorker = (w: BriefingWorker) => {
    paScopedKeys.add(`${w.host_id}::${w.agent_id}`);
    paAgentIds.add(w.agent_id);
  };

  if (briefing) {
    for (const mission of briefing.missions) {
      addWorker(mission.root);
      for (const worker of mission.workers) {
        addWorker(worker);
      }
    }
    for (const decision of briefing.needs_you) {
      if (decision.dispatched_by_personal_agent) {
        paScopedKeys.add(`${decision.host_id}::${decision.agent_id}`);
        paAgentIds.add(decision.agent_id);
      }
    }
  }

  return entries.filter((entry) => {
    if (entry.actor === "personal_agent") return true;
    if (!entry.agent_id) return false;
    if (entry.host_id) {
      return paScopedKeys.has(`${entry.host_id}::${entry.agent_id}`);
    }
    return paAgentIds.has(entry.agent_id);
  });
}

/**
 * Combines Rust core's `since_last_visit.completed` with frontend-observed auto-handled
 * activity entries created after the user's previous Personal Agent visit timestamp.
 */
export function computeSinceLastVisitSummary(
  briefing: PersonalAgentBriefingView | null,
  filteredActivity: readonly PersonalAgentActivityEntry[],
  previousVisitMs: number | null,
): SinceLastVisitSummary {
  const completed = briefing?.since_last_visit.completed ?? 0;
  const coreAutoHandled = briefing?.since_last_visit.auto_handled ?? 0;
  const activityAutoHandled =
    previousVisitMs !== null && previousVisitMs > 0
      ? filteredActivity.filter((e) => e.timestamp_ms > previousVisitMs).length
      : 0;
  const autoHandled = Math.max(coreAutoHandled, activityAutoHandled);
  return {
    completed,
    autoHandled,
    hasSummary: completed > 0 || autoHandled > 0,
  };
}

/**
 * Selects the recommended host for one-click Personal Agent activation from
 * `discoverFleetRouterHosts()`, preferring online hosts with highest score.
 */
export function selectRecommendedRouterHost(
  hosts: readonly RouterHostCapabilities[],
): RouterHostCapabilities | null {
  if (hosts.length === 0) return null;
  const sorted = [...hosts].sort((a, b) => {
    if (a.online !== b.online) return a.online ? -1 : 1;
    if (b.recommended_score !== a.recommended_score) {
      return b.recommended_score - a.recommended_score;
    }
    if (a.hermes_installed !== b.hermes_installed) return a.hermes_installed ? -1 : 1;
    if (a.is_local !== b.is_local) return a.is_local ? 1 : -1;
    return a.host_name.localeCompare(b.host_name);
  });
  return sorted[0] ?? null;
}

/**
 * Builds the default `PersonalRouterConfig` payload for one-click Personal Agent enablement.
 */
export function buildDefaultRouterConfig(
  target: RouterHostCapabilities,
  existing?: PersonalRouterConfig | null,
): PersonalRouterConfig {
  const fallbackProvider: ProviderKind = target.hermes_installed
    ? "acp"
    : (target.available_providers[0] ?? "claude_code");
  const fallbackAcpAgentId = target.hermes_installed ? "hermes" : null;

  const useExistingEngine = Boolean(
    existing &&
      (existing.enabled ||
        existing.router_agent_id ||
        existing.provider !== "acp" ||
        target.hermes_installed),
  );

  return {
    enabled: true,
    router_agent_id: existing?.router_agent_id ?? target.active_router_agent_id ?? null,
    provider: useExistingEngine && existing ? existing.provider : fallbackProvider,
    acp_agent_id:
      useExistingEngine && existing ? (existing.acp_agent_id ?? null) : fallbackAcpAgentId,
    model: existing?.model ?? null,
    effort: existing?.effort ?? null,
    cwd: existing?.cwd ?? null,
    scope: existing?.scope ?? "global_fleet",
    pre_review_mode: existing?.pre_review_mode ?? "medium_risk_only",
    share_host_hermes_memory: existing?.share_host_hermes_memory ?? true,
    soul_prompt_override: existing?.soul_prompt_override ?? null,
    external_webhook_url: existing?.external_webhook_url ?? null,
    has_external_webhook_secret: existing?.has_external_webhook_secret ?? false,
  };
}

export function formatBriefingElapsed(tsMs: number, nowMs: number): string {
  if (!tsMs || !Number.isFinite(tsMs)) return "";
  const sec = Math.max(0, Math.floor((nowMs - tsMs) / 1000));
  if (sec < 60) return `${sec}s`;
  const min = Math.floor(sec / 60);
  if (min < 60) return `${min}m`;
  const hr = Math.floor(min / 60);
  if (hr < 24) return `${hr}h`;
  return `${Math.floor(hr / 24)}d`;
}

export function computeMissionDiffTotals(
  mission: BriefingMission,
  stages: Readonly<Record<string, WindowedAgentStageView>>,
): { additions: number; deletions: number } {
  let additions = 0;
  let deletions = 0;
  const seen = new Set<string>();
  const workers = [mission.root, ...mission.workers];
  for (const w of workers) {
    const key = `${w.host_id}::${w.agent_id}`;
    if (seen.has(key)) continue;
    seen.add(key);
    const diffs = stages[key]?.session_turn_diffs;
    if (!diffs) continue;
    for (const d of diffs) {
      additions += d.additions;
      deletions += d.deletions;
    }
  }
  return { additions, deletions };
}

export const ACTIVITY_BACKOFF_SCHEDULE_MS = [5_000, 15_000, 60_000] as const;

/**
 * Computes a trigger signature for refreshing `listPersonalAgentActivity`.
 *
 * Strictly tracks only signals that can actually change the Personal Agent's activity log:
 * pending permissions, total agent count, running/awaiting counts, and the Personal Agent's
 * own `latest_seq`. Excludes unrelated child/sibling agents' `latest_seq` so high-frequency
 * token streaming elsewhere on the host never triggers an RPC storm.
 */
export function computeActivityTriggerSignature(
  hostDetails: Readonly<Record<string, HostDetailView>>,
  personalAgent?: PersonalAgentIdentity | null,
): string {
  const parts: string[] = [];
  for (const [hostId, detail] of Object.entries(hostDetails)) {
    const permIds = (detail.pending_permissions ?? [])
      .map((p) => `${p.agent_id}:${p.request_id}:${p.router_recommendation?.decision ?? ""}`)
      .join(",");
    let paLatestSeq = 0;
    let runningCount = 0;
    let awaitingCount = 0;
    for (const ag of detail.agents) {
      if (personalAgent && personalAgent.hostId === hostId && ag.agent_id === personalAgent.agentId) {
        paLatestSeq = ag.latest_seq;
      }
      if (ag.is_running) runningCount += 1;
      if (ag.is_awaiting_permission) awaitingCount += 1;
    }
    parts.push(
      `${hostId}|${permIds}|${detail.agents.length}|${paLatestSeq}|${runningCount}|${awaitingCount}`,
    );
  }
  return parts.sort().join(";");
}

/**
 * Captures the host connection/version epoch so protocol-unsupported pauses and failure
 * backoffs automatically reset when a host reconnects or upgrades its daemon.
 */
export function getHostActivityEpoch(detail: HostDetailView | undefined): string {
  const host = detail?.host;
  if (!host) return "";
  return `${host.connection_state}|${host.daemon_version ?? ""}|${host.daemon_protocol_version ?? ""}`;
}

export function isUnsupportedPersonalAgentActivityError(error: unknown): boolean {
  const text =
    error instanceof Error
      ? error.message
      : typeof error === "string"
        ? error
        : String(error ?? "");
  const lower = text.toLowerCase();
  if (lower.includes("unknown variant")) {
    return (
      lower.includes("list_personal_agent_activity") ||
      lower.includes("wiremessage") ||
      lower.includes("wire_message")
    );
  }
  return (
    (lower.includes("unsupported") ||
      lower.includes("not supported") ||
      lower.includes("unimplemented")) &&
    (lower.includes("list_personal_agent_activity") ||
      lower.includes("personal_agent_activity") ||
      lower.includes("personal agent activity"))
  );
}

export interface HostActivityBackoffEntry {
  readonly consecutiveFailures: number;
  readonly nextAllowedAtMs: number;
  readonly unsupported: boolean;
  readonly hostEpoch: string;
}

export function createActivityFetchBackoffController(
  scheduleMs: readonly number[] = ACTIVITY_BACKOFF_SCHEDULE_MS,
) {
  const byHost = new Map<string, HostActivityBackoffEntry>();

  return {
    reconcileHostEpoch(hostId: string, hostEpoch: string): boolean {
      const existing = byHost.get(hostId);
      if (!existing || existing.hostEpoch === hostEpoch) return false;
      byHost.delete(hostId);
      return true;
    },
    canFetch(hostId: string, nowMs: number, options?: { force?: boolean }): boolean {
      const existing = byHost.get(hostId);
      if (!existing) return true;
      if (options?.force) return true;
      if (existing.unsupported) return false;
      return nowMs >= existing.nextAllowedAtMs;
    },
    getDelayMs(hostId: string, nowMs: number): number | null {
      const existing = byHost.get(hostId);
      if (!existing) return 0;
      if (existing.unsupported) return null;
      return Math.max(0, existing.nextAllowedAtMs - nowMs);
    },
    recordSuccess(hostId: string): void {
      byHost.delete(hostId);
    },
    recordFailure(
      hostId: string,
      error: unknown,
      nowMs: number,
      hostEpoch: string,
    ): HostActivityBackoffEntry {
      const prev = byHost.get(hostId);
      const consecutiveFailures = (prev?.consecutiveFailures ?? 0) + 1;
      // Once a host is proven unsupported on this epoch, never downgrade it back to a
      // transient timed backoff on subsequent/late timeout errors until epoch changes or success.
      if (
        isUnsupportedPersonalAgentActivityError(error) ||
        (prev?.unsupported && prev.hostEpoch === hostEpoch)
      ) {
        const next: HostActivityBackoffEntry = {
          consecutiveFailures,
          nextAllowedAtMs: Number.POSITIVE_INFINITY,
          unsupported: true,
          hostEpoch,
        };
        byHost.set(hostId, next);
        return next;
      }
      const idx = Math.min(consecutiveFailures - 1, Math.max(0, scheduleMs.length - 1));
      const delay = scheduleMs[idx] ?? 5_000;
      const next: HostActivityBackoffEntry = {
        consecutiveFailures,
        nextAllowedAtMs: nowMs + delay,
        unsupported: false,
        hostEpoch,
      };
      byHost.set(hostId, next);
      return next;
    },
    getState(hostId: string): HostActivityBackoffEntry | null {
      return byHost.get(hostId) ?? null;
    },
    reset(): void {
      byHost.clear();
    },
  };
}

export interface HostIsolatedActivityState {
  readonly activityByHost: Readonly<Record<string, readonly PersonalAgentActivityEntry[]>>;
  readonly loadingByHost: Readonly<Record<string, boolean>>;
}

const EMPTY_HOST_ACTIVITY: readonly PersonalAgentActivityEntry[] = [];

/**
 * Per-host coordinator for Personal Agent activity fetches:
 * - Isolates cached activity arrays and loading flags strictly by `hostId` so switching to a
 *   backed-off or unsupported host never renders another host's cached entries.
 * - Deduplicates concurrent in-flight fetches per `hostId`.
 * - Records failures into per-host exponential backoff unconditionally unless a strictly newer
 *   request for the SAME `hostId` has already succeeded, preventing overlapping requests from
 *   bypassing backoff.
 */
export function createPersonalAgentActivityCoordinator(options?: {
  scheduleMs?: readonly number[];
  now?: () => number;
  onChange?: (state: HostIsolatedActivityState) => void;
}) {
  const backoff = createActivityFetchBackoffController(options?.scheduleMs);
  const now = options?.now ?? (() => Date.now());
  const onChange = options?.onChange;

  let activityByHost: Record<string, readonly PersonalAgentActivityEntry[]> = {};
  let loadingByHost: Record<string, boolean> = {};
  const inFlightByHost = new Map<string, Promise<void>>();
  const reqGenByHost = new Map<string, number>();
  const latestOutcomeGenByHost = new Map<string, number>();

  const emit = () => {
    onChange?.({ activityByHost, loadingByHost });
  };

  const setHostLoading = (hostId: string, loading: boolean) => {
    if (Boolean(loadingByHost[hostId]) === loading) return;
    loadingByHost = { ...loadingByHost, [hostId]: loading };
    emit();
  };

  const setHostResult = (hostId: string, entries: readonly PersonalAgentActivityEntry[]) => {
    activityByHost = { ...activityByHost, [hostId]: entries };
    loadingByHost = { ...loadingByHost, [hostId]: false };
    emit();
  };

  return {
    backoff,
    getState(): HostIsolatedActivityState {
      return { activityByHost, loadingByHost };
    },
    getActivity(hostId: string | null | undefined): readonly PersonalAgentActivityEntry[] {
      if (!hostId) return EMPTY_HOST_ACTIVITY;
      return activityByHost[hostId] ?? EMPTY_HOST_ACTIVITY;
    },
    isLoading(hostId: string | null | undefined): boolean {
      if (!hostId) return false;
      return Boolean(loadingByHost[hostId]);
    },
    reconcileHostEpoch(hostId: string, hostEpoch: string): boolean {
      return backoff.reconcileHostEpoch(hostId, hostEpoch);
    },
    getDelayMs(hostId: string): number | null {
      return backoff.getDelayMs(hostId, now());
    },
    fetchHost(
      hostId: string,
      hostEpoch: string,
      fetcher: (targetHostId: string) => Promise<PersonalAgentActivityEntry[] | null | undefined>,
      fetchOpts?: { force?: boolean },
    ): Promise<void> {
      backoff.reconcileHostEpoch(hostId, hostEpoch);
      const currentNow = now();
      if (!backoff.canFetch(hostId, currentNow, fetchOpts)) {
        setHostLoading(hostId, false);
        return Promise.resolve();
      }

      if (!fetchOpts?.force) {
        const existingInFlight = inFlightByHost.get(hostId);
        if (existingInFlight) {
          return existingInFlight;
        }
      }

      const reqGen = (reqGenByHost.get(hostId) ?? 0) + 1;
      reqGenByHost.set(hostId, reqGen);

      const hasCached = (activityByHost[hostId]?.length ?? 0) > 0;
      if (!hasCached && !loadingByHost[hostId]) {
        setHostLoading(hostId, true);
      }

      const promise = (async () => {
        try {
          const entries = await fetcher(hostId);
          // Ignore stale out-of-order responses whose generation precedes an already-settled
          // newer outcome (success, backoff timeout, or unsupported circuit-breaker).
          const latestOutcome = latestOutcomeGenByHost.get(hostId) ?? 0;
          if (reqGen >= latestOutcome) {
            latestOutcomeGenByHost.set(hostId, reqGen);
            backoff.recordSuccess(hostId);
          }
          if (reqGen === reqGenByHost.get(hostId)) {
            setHostResult(hostId, entries ?? EMPTY_HOST_ACTIVITY);
          }
        } catch (err) {
          // Record failure unless a strictly newer request for this host has already settled
          // an outcome; stale older failures never overwrite newer backoff/unsupported state.
          const latestOutcome = latestOutcomeGenByHost.get(hostId) ?? 0;
          if (reqGen >= latestOutcome) {
            latestOutcomeGenByHost.set(hostId, reqGen);
            backoff.recordFailure(hostId, err, now(), hostEpoch);
          }
          if (reqGen === reqGenByHost.get(hostId)) {
            setHostLoading(hostId, false);
          }
        } finally {
          if (reqGen === reqGenByHost.get(hostId)) {
            inFlightByHost.delete(hostId);
          }
        }
      })();

      inFlightByHost.set(hostId, promise);
      return promise;
    },
    reset(): void {
      activityByHost = {};
      loadingByHost = {};
      inFlightByHost.clear();
      reqGenByHost.clear();
      latestOutcomeGenByHost.clear();
      backoff.reset();
      emit();
    },
  };
}
