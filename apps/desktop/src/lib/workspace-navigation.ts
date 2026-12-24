import {
  isAgentAsyncWorkRunning,
  isAgentForegroundRunning,
  isAgentSessionInFlight,
  isAgentTimerWaiting,
} from "./agent-status.ts";
import { isSubagentCard } from "./session-tier.ts";
import { unwrapModelSlugTuple } from "./model-metadata.ts";
import {
  applyManualThreadOrder,
  compareAgentsByRecentHumanPrompt,
  isSidebarAgentArchived,
  isSidebarConversationUnread,
} from "../components/sidebar/sidebar-model.ts";
import type {
  AgentCardView,
  HostDetailView,
  PendingPermissionSummary,
  SidebarConversationView,
  WorkspaceEventRecord,
  WorkspaceSummary,
} from "./orbit-ipc.ts";
import type {
  ArchivedThreadEntry,
  SidebarProjectSort,
  WorkspacePanelMode,
} from "../state/store-types.ts";

/**
 * Canonical session signal priority shared across FleetSidebar rows,
 * Workspace group headers, TopBar session tabs, and the Workspace Session Directory.
 * Priority: awaiting_permission > error > manual_unread > running > timer > unread > worktree > idle
 */
export type SessionSignalKind =
  | "awaiting_permission"
  | "error"
  | "manual_unread"
  | "running"
  | "timer"
  | "unread"
  | "worktree"
  | "idle";

export interface ResolveSessionSignalInput {
  agent: Pick<
    AgentCardView,
    | "is_awaiting_permission"
    | "status_label"
    | "attention"
    | "is_running"
    | "has_background_tasks"
    | "has_armed_timers"
    | "has_running_subagents"
    | "has_pending_async_work"
    | "worktree_branch"
  >;
  isUnread?: boolean;
  isWorktree?: boolean;
  hasRunningSubagents?: boolean;
}

export function resolveSessionSignal({
  agent,
  isUnread = false,
  isWorktree = false,
  hasRunningSubagents = false,
}: ResolveSessionSignalInput): SessionSignalKind {
  if (agent.is_awaiting_permission) return "awaiting_permission";
  if (agent.status_label === "Error" || agent.attention === "error") return "error";
  if (isUnread && agent.attention === "manual_unread") return "manual_unread";
  if (isAgentForegroundRunning(agent) || isAgentAsyncWorkRunning(agent, hasRunningSubagents)) {
    return "running";
  }
  if (isAgentTimerWaiting(agent)) return "timer";
  if (isUnread) return "unread";
  if (isWorktree || Boolean(agent.worktree_branch)) return "worktree";
  return "idle";
}

export function sessionSignalPriority(signal: SessionSignalKind): number {
  switch (signal) {
    case "awaiting_permission":
      return 7;
    case "error":
      return 6;
    case "manual_unread":
      return 5;
    case "running":
      return 4;
    case "timer":
      return 3;
    case "unread":
      return 2;
    case "worktree":
      return 1;
    case "idle":
      return 0;
  }
}

const GENERIC_TITLES = new Set([
  "new conversation",
  "new session",
  "新会话",
  "新对话",
  "新しい会話",
  "新しいセッション",
]);

function normalizeCompactText(raw: string | null | undefined): string {
  return (raw ?? "").replace(/\s+/g, " ").trim();
}

export function resolveEffectiveSessionTitle(
  agent: Pick<AgentCardView, "title" | "handle">,
  customTitle?: string | null,
  fallback = "New Session",
): string {
  const custom = normalizeCompactText(customTitle);
  if (custom) return custom;
  const title = normalizeCompactText(agent.title);
  if (title) return title;
  const handle = normalizeCompactText(agent.handle).replace(/^@+/, "");
  if (handle) return `@${handle}`;
  return fallback;
}

export function hasDistinctCustomTitle(
  agent: Pick<AgentCardView, "title">,
  customTitle?: string | null,
): boolean {
  const custom = normalizeCompactText(customTitle);
  if (!custom) return false;
  return custom !== normalizeCompactText(agent.title);
}

export interface SessionSecondaryLineResult {
  text: string | null;
  tone: "default" | "warning" | "danger" | "info";
}

const GENERIC_STATUS_LABELS = new Set([
  "",
  "idle",
  "running",
  "working",
  "working…",
  "thinking",
  "thinking…",
  "ready",
  "waiting",
  "stopped",
  "closed",
  "error",
]);

/**
 * Computes the single high-signal 2nd line for a session entry in the
 * Workspace Session Directory and hover preview cards so users can tell
 * concurrent unnamed sessions apart at a glance.
 */
export function resolveSessionSecondaryLine(params: {
  agent: Pick<
    AgentCardView,
    | "title"
    | "task_summary"
    | "status_label"
    | "is_awaiting_permission"
    | "is_running"
    | "has_background_tasks"
    | "has_armed_timers"
    | "has_running_subagents"
    | "has_pending_async_work"
    | "attention"
    | "worktree_branch"
    | "handle"
  >;
  effectiveTitle: string;
  signal: SessionSignalKind;
  pendingPermissionTitle?: string | null;
  waitingApprovalLabel: string;
  runningFallbackLabel: string;
  errorFallbackLabel: string;
  timerFallbackLabel: string;
  remoteHostName?: string | null;
}): SessionSecondaryLineResult {
  const {
    agent,
    effectiveTitle,
    signal,
    pendingPermissionTitle,
    waitingApprovalLabel,
    runningFallbackLabel,
    errorFallbackLabel,
    timerFallbackLabel,
    remoteHostName,
  } = params;

  const normTitle = normalizeCompactText(effectiveTitle).toLowerCase();
  const rawSummary = normalizeCompactText(agent.task_summary);
  const summaryDistinct =
    rawSummary.length > 0 &&
    rawSummary.toLowerCase() !== normTitle &&
    !normTitle.includes(rawSummary.toLowerCase()) &&
    !(GENERIC_TITLES.has(normTitle) && rawSummary.length === 0);

  if (signal === "awaiting_permission") {
    const permText = normalizeCompactText(pendingPermissionTitle);
    return {
      text: permText ? `${waitingApprovalLabel}: ${permText}` : waitingApprovalLabel,
      tone: "warning",
    };
  }

  if (signal === "error") {
    if (summaryDistinct) {
      return { text: rawSummary, tone: "danger" };
    }
    return { text: errorFallbackLabel, tone: "danger" };
  }

  if (signal === "running") {
    const rawStatus = normalizeCompactText(agent.status_label);
    if (rawStatus && !GENERIC_STATUS_LABELS.has(rawStatus.toLowerCase())) {
      return { text: rawStatus, tone: "default" };
    }
    if (summaryDistinct) {
      return { text: rawSummary, tone: "default" };
    }
    return { text: runningFallbackLabel, tone: "default" };
  }

  if (summaryDistinct) {
    return { text: rawSummary, tone: "default" };
  }

  if (signal === "timer") {
    return { text: timerFallbackLabel, tone: "default" };
  }

  const branch = normalizeCompactText(agent.worktree_branch);
  if (branch && remoteHostName) {
    return { text: `${branch} · ${remoteHostName}`, tone: "default" };
  }
  if (branch) {
    return { text: branch, tone: "default" };
  }
  if (remoteHostName) {
    return { text: remoteHostName, tone: "default" };
  }
  return { text: null, tone: "default" };
}

export function buildSessionTooltip(params: {
  title: string;
  projectName?: string | null;
  providerLabel?: string | null;
  modelLabel?: string | null;
  handle?: string | null;
  summary?: string | null;
  secondaryHint?: string | null;
  hasUnsentDraft?: boolean;
  unsentDraftLabel?: string;
}): string {
  const header = params.projectName ? `${params.title} · ${params.projectName}` : params.title;
  const cleanModelLabel = params.modelLabel ? unwrapModelSlugTuple(params.modelLabel) : null;
  const runtime = [params.providerLabel, cleanModelLabel].filter(Boolean).join(" · ");
  const cleanHandle = normalizeCompactText(params.handle).replace(/^@+/, "");
  const cleanSummary = normalizeCompactText(params.summary);
  const lines: string[] = [header];
  if (runtime) lines.push(runtime);
  if (cleanHandle) lines.push(`@${cleanHandle}`);
  if (params.hasUnsentDraft && params.unsentDraftLabel) lines.push(params.unsentDraftLabel);
  if (cleanSummary && cleanSummary.toLowerCase() !== normalizeCompactText(params.title).toLowerCase()) {
    lines.push(cleanSummary);
  }
  if (params.secondaryHint) lines.push(params.secondaryHint);
  return lines.join("\n");
}

export interface WorkspaceDirectoryMember {
  hostId: string;
  agent: AgentCardView;
  effectiveTitle: string;
  isCustomTitle: boolean;
  isWorktree: boolean;
  isUnread: boolean;
  hasRunningSubagents: boolean;
  signal: SessionSignalKind;
  pendingPermissionTitle: string | null;
}

export interface WorkspaceDirectoryModel {
  hostId: string;
  workspaceId: string;
  workspace: WorkspaceSummary | null;
  isCurated: boolean;
  hasConflict: boolean;
  latestConflictSummary: string | null;
  latestConflictFilePath: string | null;
  activeConflictCount: number;
  boardRevision: number;
  members: WorkspaceDirectoryMember[];
  activeIndex: number;
  totalCount: number;
  awaitingCount: number;
  errorCount: number;
  runningCount: number;
  unreadCount: number;
  timerCount: number;
  topSignal: SessionSignalKind;
}

const WORKSPACE_CONFLICT_IDLE_DECAY_MS = 30 * 60 * 1000;

export function normalizeConflictFilePath(raw: string): string {
  const trimmed = raw.trim().replace(/^`|`$/g, "");
  if (!trimmed) return "";
  let stripped = trimmed;
  if (/^\\\\\?\\unc\\/i.test(stripped)) {
    stripped = `//${stripped.slice(8)}`;
  } else if (/^\\\\\?\\[a-zA-Z]:/.test(stripped)) {
    stripped = stripped.slice(4);
  }
  let slashed = stripped.replace(/\\/g, "/");
  while (slashed.startsWith("./")) {
    slashed = slashed.slice(2);
  }
  const isUnc = slashed.startsWith("//");
  const collapsed = isUnc
    ? `//${slashed.slice(2).replace(/\/{2,}/g, "/")}`
    : slashed.replace(/\/{2,}/g, "/");
  if (collapsed.length > 1 && collapsed.endsWith("/") && !/^[a-zA-Z]:\/$/.test(collapsed)) {
    return collapsed.replace(/\/+$/, "");
  }
  return collapsed;
}

export function conflictFilePathKey(raw: string): string {
  const norm = normalizeConflictFilePath(raw);
  if (norm.startsWith("//") || /^[a-zA-Z]:/.test(norm)) {
    return norm.toLowerCase();
  }
  return norm;
}

/**
 * Mirrors Rust `orbit_protocol::compute_active_workspace_conflicts`:
 * order-agnostic active unresolved conflict alerts (newest-first, deduplicated per file).
 */
export function getActiveWorkspaceConflicts(
  events: readonly WorkspaceEventRecord[],
  opts?: { nowMs?: number | null; allPeersIdle?: boolean },
): WorkspaceEventRecord[] {
  if (!events || events.length === 0) return [];
  let resetSeq = 0;
  let globalResolvedSeq = 0;
  const resolvedByPath = new Map<string, number>();

  for (const ev of events) {
    if (ev.kind === "board_updated" && ev.summary.startsWith("Reset Shared Board") && ev.seq > resetSeq) {
      resetSeq = ev.seq;
    }
  }
  for (const ev of events) {
    if (ev.seq <= resetSeq || ev.kind !== "conflict_resolved") continue;
    const key = ev.file_path ? conflictFilePathKey(ev.file_path) : "";
    if (!key) {
      if (ev.seq > globalResolvedSeq) globalResolvedSeq = ev.seq;
    } else {
      const prev = resolvedByPath.get(key) ?? 0;
      if (ev.seq > prev) resolvedByPath.set(key, ev.seq);
    }
  }

  const cutoffSeq = Math.max(resetSeq, globalResolvedSeq);
  const idleCutoffMs =
    opts?.allPeersIdle && typeof opts.nowMs === "number"
      ? opts.nowMs - WORKSPACE_CONFLICT_IDLE_DECAY_MS
      : null;

  const latestByKey = new Map<string, WorkspaceEventRecord>();
  for (const ev of events) {
    if (ev.kind !== "conflict_warning" || ev.seq <= cutoffSeq) continue;
    if (idleCutoffMs !== null) {
      const createdMs = Date.parse(ev.created_at);
      if (Number.isFinite(createdMs) && createdMs < idleCutoffMs) continue;
    }
    const pathKey = ev.file_path ? conflictFilePathKey(ev.file_path) : "";
    if (pathKey) {
      const resolvedSeq = resolvedByPath.get(pathKey);
      if (resolvedSeq !== undefined && resolvedSeq > ev.seq) continue;
    }
    const dedupKey = pathKey || `__seq_${ev.seq}`;
    const existing = latestByKey.get(dedupKey);
    if (!existing || ev.seq > existing.seq) {
      latestByKey.set(dedupKey, ev);
    }
  }

  return Array.from(latestByKey.values()).sort((a, b) => b.seq - a.seq);
}

export function workspaceScopeKey(hostId: string, workspaceId: string): string {
  return `${hostId}::${workspaceId}`;
}

/**
 * Computes the complete, undeduplicated, canonically ordered member list for a workspace.
 * TopBar session tabs, keyboard prev/next stepping, and the Workspace Session Directory read from
 * this single source of truth so counts and order never drift against Needs Attention / Pinned.
 */
export function resolveWorkspaceDirectoryModel(params: {
  hostId: string;
  workspaceId: string;
  hostDetail: HostDetailView | null | undefined;
  sidebarConversations?: readonly SidebarConversationView[];
  archivedThreads: Record<string, ArchivedThreadEntry>;
  threadCustomTitles: Record<string, string>;
  sidebarProjectSort: SidebarProjectSort;
  threadManualOrder: Record<string, string[]>;
  runningParentThreadKeys: ReadonlySet<string>;
  workspacePanel: WorkspacePanelMode;
  isDraftNewSession: boolean;
  selectedHostId: string | null;
  selectedAgentId: string | null;
  fallbackTitle?: string;
}): WorkspaceDirectoryModel {
  const {
    hostId,
    workspaceId,
    hostDetail,
    sidebarConversations,
    archivedThreads,
    threadCustomTitles,
    sidebarProjectSort,
    threadManualOrder,
    runningParentThreadKeys,
    workspacePanel,
    isDraftNewSession,
    selectedHostId,
    selectedAgentId,
    fallbackTitle = "New Session",
  } = params;

  const workspace =
    hostDetail?.workspaces.find((w) => w.workspace_id === workspaceId) ?? null;
  const isCurated = Boolean(workspace?.is_curated);

  // Map sidebar conversation metadata (is_unread / is_worktree / seen_seq) when available.
  const convByAgentId = new Map<string, SidebarConversationView>();
  if (sidebarConversations) {
    for (const c of sidebarConversations) {
      if (c.host_id === hostId && c.agent.workspace_id === workspaceId) {
        convByAgentId.set(c.agent.agent_id, c);
      }
    }
  }

  // Prefer live hostDetail.agents when available; fall back to sidebarConversations.
  const rawAgents: AgentCardView[] = [];
  if (hostDetail) {
    for (const ag of hostDetail.agents) {
      if (
        ag.workspace_id !== workspaceId ||
        ag.background ||
        isSubagentCard(ag) ||
        isSidebarAgentArchived(hostId, ag, archivedThreads)
      ) {
        continue;
      }
      rawAgents.push(ag);
    }
  } else if (sidebarConversations) {
    for (const c of sidebarConversations) {
      if (
        c.host_id !== hostId ||
        c.agent.workspace_id !== workspaceId ||
        c.agent.background ||
        isSubagentCard(c.agent) ||
        isSidebarAgentArchived(hostId, c.agent, archivedThreads)
      ) {
        continue;
      }
      rawAgents.push(c.agent);
    }
  }

  // Build synthetic SidebarConversationView items so ordering matches sidebar-model 1:1.
  let wrapped: SidebarConversationView[] = rawAgents
    .sort(compareAgentsByRecentHumanPrompt)
    .map((ag) => {
      const existing = convByAgentId.get(ag.agent_id);
      if (existing) {
        return { ...existing, agent: ag };
      }
      return {
        host_id: hostId,
        agent: ag,
        is_worktree: Boolean(ag.worktree_branch || workspace?.is_worktree),
        is_pinned: false,
        is_unread: Boolean(ag.is_unread),
        seen_seq: 0,
      };
    });

  const wsManualScope = `ws:${hostId}::${workspaceId}`;
  if (sidebarProjectSort === "manual" && threadManualOrder[wsManualScope]?.length) {
    wrapped = applyManualThreadOrder(wrapped, threadManualOrder[wsManualScope]);
  }

  const pendingPermByAgent = new Map<string, PendingPermissionSummary>();
  for (const perm of hostDetail?.pending_permissions ?? []) {
    if (!pendingPermByAgent.has(perm.agent_id)) {
      pendingPermByAgent.set(perm.agent_id, perm);
    }
  }

  let awaitingCount = 0;
  let errorCount = 0;
  let runningCount = 0;
  let unreadCount = 0;
  let timerCount = 0;
  let topSignal: SessionSignalKind = "idle";

  const members: WorkspaceDirectoryMember[] = wrapped.map((conv) => {
    const ag = conv.agent;
    const tKey = `${hostId}::${ag.agent_id}`;
    const hasRunningSubagents =
      Boolean(ag.has_running_subagents) || runningParentThreadKeys.has(tKey);
    const isUnread = isSidebarConversationUnread(conv, {
      workspacePanel,
      isDraftNewSession,
      selectedHostId,
      selectedAgentId,
      hasRunningSubagents,
    });
    const isWorktree = Boolean(conv.is_worktree || ag.worktree_branch);
    const signal = resolveSessionSignal({
      agent: ag,
      isUnread,
      isWorktree,
      hasRunningSubagents,
    });

    if (signal === "awaiting_permission") awaitingCount += 1;
    else if (signal === "error") errorCount += 1;
    else if (signal === "running") runningCount += 1;
    else if (signal === "manual_unread" || signal === "unread") unreadCount += 1;
    else if (signal === "timer") timerCount += 1;

    if (sessionSignalPriority(signal) > sessionSignalPriority(topSignal)) {
      topSignal = signal;
    }

    const customTitle = threadCustomTitles[tKey];
    const effectiveTitle = resolveEffectiveSessionTitle(ag, customTitle, fallbackTitle);
    const isCustomTitle = hasDistinctCustomTitle(ag, customTitle);
    const pendingPerm = pendingPermByAgent.get(ag.agent_id);

    return {
      hostId,
      agent: ag,
      effectiveTitle,
      isCustomTitle,
      isWorktree,
      isUnread,
      hasRunningSubagents,
      signal,
      pendingPermissionTitle: pendingPerm?.title ?? null,
    };
  });

  const activeIndex =
    workspacePanel === "conversation" &&
    !isDraftNewSession &&
    selectedHostId === hostId &&
    selectedAgentId
      ? members.findIndex((m) => m.agent.agent_id === selectedAgentId)
      : -1;

  const events = hostDetail?.workspace_events?.[workspaceId] ?? [];
  const allPeersIdle = awaitingCount === 0 && runningCount === 0;
  const activeConflicts = getActiveWorkspaceConflicts(events, {
    nowMs: Date.now(),
    allPeersIdle,
  });
  const latestConflict = activeConflicts.length > 0 ? activeConflicts[0] : null;
  const boardRevision =
    hostDetail?.workspace_boards?.[workspaceId]?.revision ?? workspace?.board_revision ?? 0;

  return {
    hostId,
    workspaceId,
    workspace,
    isCurated,
    hasConflict: activeConflicts.length > 0,
    latestConflictSummary: latestConflict?.summary ?? null,
    latestConflictFilePath: latestConflict?.file_path ?? null,
    activeConflictCount: activeConflicts.length,
    boardRevision,
    members,
    activeIndex,
    totalCount: members.length,
    awaitingCount,
    errorCount,
    runningCount,
    unreadCount,
    timerCount,
    topSignal,
  };
}

/**
 * Resolves the target agent when clicking a collapsed Workspace row in the sidebar:
 * 1. Restore the last visited valid session in this workspace on this device.
 * 2. Otherwise fall back to the first member in canonical directory order.
 * 3. Return `null` when the workspace has 0 active sessions (caller opens draft).
 */
export function resolveWorkspaceEntryAgentId(
  members: readonly Pick<WorkspaceDirectoryMember, "agent">[],
  lastSelectedAgentId?: string | null,
): string | null {
  if (members.length === 0) return null;
  if (lastSelectedAgentId && members.some((m) => m.agent.agent_id === lastSelectedAgentId)) {
    return lastSelectedAgentId;
  }
  return members[0].agent.agent_id;
}

/**
 * Resolves the adjacent workspace session ID when stepping backward (-1) or forward (+1).
 * Clamps cleanly at the ends (non-wrapping) so swipe/arrow boundaries feel physically grounded.
 */
export function resolveAdjacentWorkspaceMember<T extends Pick<WorkspaceDirectoryMember, "agent">>(
  members: readonly T[],
  activeAgentId: string | null | undefined,
  direction: -1 | 1,
): T | null {
  if (!activeAgentId || members.length < 2) return null;
  const idx = members.findIndex((m) => m.agent.agent_id === activeAgentId);
  if (idx < 0) return null;
  const nextIdx = idx + direction;
  if (nextIdx < 0 || nextIdx >= members.length) return null;
  return members[nextIdx];
}

/**
 * Chrome-style tab close focus selection:
 * When archiving the currently active session inside a workspace, prefer the next sibling
 * tab to the right (`idx + 1`), or the previous sibling to the left (`idx - 1`) when closing
 * the rightmost tab. Returns `null` when no other sibling remains in the workspace.
 */
export function resolveNextWorkspaceMemberAfterArchive<
  T extends Pick<WorkspaceDirectoryMember, "agent">,
>(members: readonly T[], archivingAgentId: string): T | null {
  if (members.length <= 1) return null;
  const idx = members.findIndex((m) => m.agent.agent_id === archivingAgentId);
  if (idx < 0) return null;
  return members[idx + 1] ?? members[idx - 1] ?? null;
}

export interface HorizontalSwipeTrackerState {
  accumulatedX: number;
  accumulatedY: number;
  lastEventAtMs: number;
  lockedUntilIdle: boolean;
  lastPeakAbsX: number;
}

export function createHorizontalSwipeTrackerState(): HorizontalSwipeTrackerState {
  return {
    accumulatedX: 0,
    accumulatedY: 0,
    lastEventAtMs: 0,
    lockedUntilIdle: false,
    lastPeakAbsX: 0,
  };
}

export interface HorizontalSwipeSample {
  deltaX: number;
  deltaY: number;
  shiftKey?: boolean;
  nowMs: number;
}

export interface HorizontalSwipeDecision {
  /** Committed step direction: -1 (previous) or +1 (next), or 0 when not yet committed */
  step: -1 | 0 | 1;
  /** Preview direction while building intent before commit */
  previewDirection: -1 | 0 | 1;
  /** Whether the wheel event was horizontally consumed */
  consumed: boolean;
  nextState: HorizontalSwipeTrackerState;
}

export const TITLEBAR_SWIPE_THRESHOLD_PX = 48;
export const TITLEBAR_SWIPE_IDLE_RESET_MS = 260;

/**
 * Pure intent-classifier for TopBar title-zone horizontal trackpad swipe and Shift+Wheel.
 * Enforces:
 * - Horizontal dominance (`|dx| >= 2 * |dy|`) unless explicit `Shift+Wheel`.
 * - Single commit per inertial gesture (locks until pause >= 260ms or velocity decay + direction reversal).
 * - Clamped preview hint while building momentum.
 */
export function evaluateTitlebarHorizontalSwipe(
  prev: HorizontalSwipeTrackerState,
  sample: HorizontalSwipeSample,
): HorizontalSwipeDecision {
  const { nowMs, shiftKey = false } = sample;
  const effectiveDx =
    shiftKey && Math.abs(sample.deltaX) < 0.5 && Math.abs(sample.deltaY) >= 1
      ? sample.deltaY
      : sample.deltaX;
  const effectiveDy = shiftKey && effectiveDx !== sample.deltaX ? 0 : sample.deltaY;

  const isFreshGesture =
    prev.lastEventAtMs === 0 || nowMs - prev.lastEventAtMs >= TITLEBAR_SWIPE_IDLE_RESET_MS;

  const base: HorizontalSwipeTrackerState = isFreshGesture
    ? {
        accumulatedX: 0,
        accumulatedY: 0,
        lastEventAtMs: nowMs,
        lockedUntilIdle: false,
        lastPeakAbsX: 0,
      }
    : { ...prev, lastEventAtMs: nowMs };

  if (base.lockedUntilIdle) {
    // Keep ignoring inertial tail of the already-committed gesture until pause >= IDLE_RESET_MS.
    const consumed = Math.abs(effectiveDx) >= Math.abs(effectiveDy) * 1.5;
    return {
      step: 0,
      previewDirection: 0,
      consumed,
      nextState: base,
    };
  }

  // Reset accumulator on sharp direction reversal within the same gesture
  if (
    base.accumulatedX !== 0 &&
    effectiveDx !== 0 &&
    Math.sign(base.accumulatedX) !== Math.sign(effectiveDx)
  ) {
    base.accumulatedX = 0;
    base.accumulatedY = 0;
  }

  base.accumulatedX += effectiveDx;
  base.accumulatedY += effectiveDy;
  base.lastPeakAbsX = Math.max(base.lastPeakAbsX, Math.abs(effectiveDx));

  const absX = Math.abs(base.accumulatedX);
  const absY = Math.abs(base.accumulatedY);
  const isHorizontalIntent = shiftKey || (absX >= 8 && absX >= absY * 2);

  if (!isHorizontalIntent) {
    return {
      step: 0,
      previewDirection: 0,
      consumed: false,
      nextState: base,
    };
  }

  const direction: -1 | 1 = base.accumulatedX > 0 ? 1 : -1;
  if (absX >= TITLEBAR_SWIPE_THRESHOLD_PX) {
    return {
      step: direction,
      previewDirection: 0,
      consumed: true,
      nextState: {
        accumulatedX: 0,
        accumulatedY: 0,
        lastEventAtMs: nowMs,
        lockedUntilIdle: true,
        lastPeakAbsX: 0,
      },
    };
  }

  return {
    step: 0,
    previewDirection: direction,
    consumed: true,
    nextState: base,
  };
}

export function isWorkspaceSessionInFlight(
  agent: Pick<
    AgentCardView,
    | "is_running"
    | "has_background_tasks"
    | "has_armed_timers"
    | "has_running_subagents"
    | "has_pending_async_work"
    | "status_label"
  >,
  hasRunningSubagents = false,
): boolean {
  return isAgentSessionInFlight(agent, hasRunningSubagents);
}
