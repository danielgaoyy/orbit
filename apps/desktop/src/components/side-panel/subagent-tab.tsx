import { memo, useCallback, useEffect, useEffectEvent, useMemo, useRef, useState } from "react";
import { ArrowUpRight, Check, ChevronDown, ChevronLeft, ChevronRight, GitBranch } from "lucide-react";
import {
  ConversationViewport,
  useViewportAnchorHold,
} from "@/components/conversation/conversation-viewport";
import { DecisionDock } from "@/components/stage/stage-approval-dock";
import { PlanReviewCard } from "@/components/stage/plan-review-card";
import {
  StageActivityWave,
  summarizeActiveSubagents,
} from "@/components/stage/stage-activity-wave";
import {
  PromptImageLightbox,
  type PromptImagePreviewTarget,
} from "@/components/stage/stream-stage";
import { SidePanelTurnList } from "@/components/stage/side-turn-list";
import {
  DelegatedDirectiveCard,
  buildDelegatedPromptDirectiveItem,
} from "@/components/stage/subagents-track";
import { useDelegationDispatches } from "@/components/stage/use-delegation-dispatches";
import {
  createStableHostArtifactsSelector,
  createStageSessionSelector,
  type TurnTimingRecord,
} from "@/components/stage/stage-helpers";
import { Button } from "@/components/ui/button";
import { ContextBanner } from "@/components/ui/context-banner";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Popover, PopoverContent, PopoverTrigger, SimpleTooltip } from "@/components/ui/overlays";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { SubagentAvatar } from "@/components/ui/subagent-avatar";
import {
  type AgentListItemStatus,
  formatAgentListItemStatusLabel,
  mapAgentCardToItemStatus,
} from "@/lib/agent-list-item";
import { cn } from "@/lib/utils";
import {
  type AgentCardView,
  type HostCardView,
  type HostDetailView,
  type PendingPermissionSummary,
  type StageTurnView,
  type SubagentLineageStepView,
  type TimelineItemView,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { formatEffortLabel } from "@/lib/model-metadata";
import { computeSubagentTurnsFingerprint, MAX_CACHED_STAGE_VIEWS } from "@/lib/stage-cache";
import {
  type ResolvedSubagentItem,
  buildSubagentNameMatcher,
  formatSubagentRuntimeDisplay,
  inferNativeSubagentModel,
  mapManagedStatus,
  resolveAgentAncestorLineage,
} from "@/lib/subagents";
import { useI18n } from "@/lib/i18n";
import {
  type PendingPermissionTimelineItem,
  type PendingQuestionTimelineItem,
  type UnifiedPendingSubagentPermission,
  selectActiveGoalForAgent,
  selectArmedTimerCountForAgent,
} from "@/state/selectors/session-selectors";
import { upsertLruRecord } from "@/state/store-helpers";
import { type SidePanelTab, orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_TURNS: StageTurnView[] = [];
const EMPTY_HOST_PERMS: readonly PendingPermissionSummary[] = [];
const EMPTY_QUESTIONS: readonly PendingQuestionTimelineItem[] = [];
const EMPTY_SUBAGENT_PERMS: readonly UnifiedPendingSubagentPermission[] = [];
const EMPTY_HOST_DETAILS: Record<string, HostDetailView> = {};
const EMPTY_FLEET_HOSTS: readonly HostCardView[] = [];
let providerTurnCache: Record<string, StageTurnView[]> = {};
const HYDRATION_TIMEOUT_MS = 1500;

export function mergeAgentPendingPermissions(
  agentId: string | null | undefined,
  stagePendingPermissions: readonly PendingPermissionTimelineItem[],
  stageRawPermissions: readonly TimelineItemView[] | undefined,
  hostPendingPermissions: readonly PendingPermissionSummary[] | undefined,
  excludeRequestId?: string | null,
): readonly PendingPermissionTimelineItem[] {
  if (!agentId || !hostPendingPermissions || hostPendingPermissions.length === 0) {
    return stagePendingPermissions;
  }
  const knownIds = new Set<string>();
  if (excludeRequestId) {
    knownIds.add(excludeRequestId);
  }
  for (const item of stagePendingPermissions) {
    knownIds.add(item.request_id);
  }
  if (stageRawPermissions) {
    for (const item of stageRawPermissions) {
      if (
        item.item_type === "permission_request" &&
        (item.resolved_decision !== null || item.plan_approval != null)
      ) {
        knownIds.add(item.request_id);
      }
    }
  }
  let extras: PendingPermissionTimelineItem[] | null = null;
  for (const perm of hostPendingPermissions) {
    if (perm.agent_id !== agentId || perm.plan_approval != null || knownIds.has(perm.request_id)) {
      continue;
    }
    knownIds.add(perm.request_id);
    const ts = Date.parse(perm.created_at);
    extras ??= [...stagePendingPermissions];
    extras.push({
      item_type: "permission_request",
      seq: Number.isFinite(ts) ? ts : 0,
      request_id: perm.request_id,
      title: perm.title,
      detail: perm.detail,
      allowed_decisions: perm.allowed_decisions,
      resolved_decision: null,
      guardian_assessment: perm.guardian_assessment ?? null,
      plan_approval: perm.plan_approval ?? null,
      timestamp_ms: Number.isFinite(ts) ? ts : null,
    });
  }
  return extras ?? stagePendingPermissions;
}

function hasProviderContent(turns: StageTurnView[]): boolean {
  return turns.some((turn) =>
    turn.live_segments.length > 0 || turn.folded_steps.length > 0 ||
    turn.terminal_reply !== null || turn.agent_message !== null || turn.notices.length > 0 ||
    turn.compactions.length > 0 || turn.turn_diffs.length > 0,
  );
}

export const SubagentTab = memo(function SubagentTab({ tab }: { tab: SidePanelTab }) {
  const { t } = useI18n();
  const hostId = tab.hostId ?? null;
  const isManaged = Boolean(hostId && tab.childAgentId);
  const parentHostId = tab.parentHostId ?? hostId;
  const providerId = isManaged ? null : tab.providerSubagentId;
  const stepDisplayMode = useOrbitSelector((s) => s.stepDisplayMode);
  const coalesceExploration = useOrbitSelector((s) => s.coalesceExploration);
  const remoteHostName = useOrbitSelector((s) => {
    if (!hostId || !parentHostId || hostId === parentHostId) return null;
    return (
      s.fleet.hosts.find((h) => h.host_id === hostId)?.display_name ??
      s.hostDetails[hostId]?.host.display_name ??
      hostId
    );
  });
  const parentAgentId = tab.parentAgentId ?? tab.agentId ?? null;
  const parentHostRevision = useOrbitSelector((s) =>
    providerId && parentHostId ? (s.hostDetails[parentHostId]?.revision ?? 0) : 0,
  );
  const connectionState = useOrbitSelector((s) => hostId
    ? s.fleet.hosts.find((host) => host.host_id === hostId)?.connection_state ??
      s.hostDetails[hostId]?.host.connection_state
    : null,
  );
  const isNetworkOffline = connectionState === "disconnected";
  const hostConnected = connectionState === "online_direct" || connectionState === "online_relay";
  const childStage = useOrbitSelector((s) =>
    hostId && tab.childAgentId
      ? (s.stages[`${hostId}::${tab.childAgentId}`] ?? null)
      : null,
  );
  const childAgent = useOrbitSelector((s) =>
    hostId && tab.childAgentId
      ? (s.hostDetails[hostId]?.agents.find((a) => a.agent_id === tab.childAgentId) ??
          s.stages[`${hostId}::${tab.childAgentId}`]?.agent ??
          null)
      : null,
  );
  const isChildArchived = useOrbitSelector((s) =>
    Boolean(
      hostId &&
        tab.childAgentId &&
        (s.archivedThreads[`${hostId}::${tab.childAgentId}`] ||
          s.hostDetails[hostId]?.agents.find((a) => a.agent_id === tab.childAgentId)
            ?.archived_at_rfc3339 ||
          s.stages[`${hostId}::${tab.childAgentId}`]?.agent?.archived_at_rfc3339),
    ),
  );
  const cwd = tab.cwd || childAgent?.cwd || "~";
  const childArmedTimersCount = useOrbitSelector((s) =>
    isManaged && hostId && tab.childAgentId
      ? selectArmedTimerCountForAgent(s.hostDetails[hostId], tab.childAgentId)
      : 0,
  );
  const childHasActiveGoal = useOrbitSelector((s) => {
    if (!isManaged || !hostId || !tab.childAgentId) return false;
    const goal = selectActiveGoalForAgent(s.hostDetails[hostId], tab.childAgentId);
    return Boolean(goal && goal.status !== "paused");
  });
  const hostPendingPermissions = useOrbitSelector((s) =>
    hostId ? (s.hostDetails[hostId]?.pending_permissions ?? EMPTY_HOST_PERMS) : EMPTY_HOST_PERMS,
  );
  const providerSubagent = useOrbitSelector((s) =>
    parentHostId && parentAgentId && providerId
      ? (s.hostDetails[parentHostId]?.provider_subagents?.[parentAgentId]?.find(
          (ps) => ps.subagent_id === providerId,
        ) ?? null)
      : null,
  );
  const parentSubagent = useOrbitSelector((s) => {
    if (!parentHostId || !parentAgentId || !tab.subagentCallId) return null;
    const parentStage = s.stages[`${parentHostId}::${parentAgentId}`];
    return parentStage?.insights.subagents.find((sa) => sa.id === tab.subagentCallId) ?? null;
  });

  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const rawStatus: AgentListItemStatus = childAgent
    ? childAgent.parent_agent_id
      ? mapManagedStatus(childAgent)
      : mapAgentCardToItemStatus(childAgent)
    : providerSubagent
      ? providerSubagent.status === "running"
        ? "running"
        : providerSubagent.status === "completed"
          ? "completed"
          : providerSubagent.status === "canceled" || providerSubagent.status === "stopped"
            ? "canceled"
            : "failed"
      : parentSubagent?.status === "running"
        ? "running"
        : parentSubagent?.status === "failed" || parentSubagent?.status === "denied"
          ? "failed"
          : "completed";
  const status: AgentListItemStatus =
    isChildArchived && (rawStatus === "running" || rawStatus === "awaiting_permission")
      ? "completed"
      : rawStatus;

  const resolvedPrompt = tab.subagentPrompt || providerSubagent?.subtitle || "";
  const providerKey = providerId && parentHostId && parentAgentId
    ? JSON.stringify([parentHostId, parentAgentId, providerId])
    : null;
  const [providerSnapshot, setProviderSnapshot] = useState<{ key: string; turns: StageTurnView[] } | null>(null);
  const cachedProviderTurns = providerKey ? providerTurnCache[providerKey] : undefined;
  const providerTurns = providerSnapshot?.key === providerKey
    ? providerSnapshot.turns
    : cachedProviderTurns ?? EMPTY_TURNS;
  const refreshProvider = useRef<(() => void) | null>(null);
  const readProviderTurns = useEffectEvent((host: string, parent: string, child: string) =>
    orbitIpc.getProviderSubagentTurns(host, parent, child, resolvedPrompt),
  );
  const wasHostConnected = useRef(hostConnected);
  const isActiveTab = useOrbitSelector((s) => s.sidePanelOpen && s.activeSidePanelTabId === tab.id);
  const thinkingTimingsRef = useRef<Record<string, TurnTimingRecord>>({});
  const [thinkingTick, setThinkingTick] = useState(0);
  const viewportRef = useRef<HTMLDivElement | null>(null);
  const stickToBottomRef = useRef<boolean>(true);
  const holdViewport = useViewportAnchorHold(viewportRef, stickToBottomRef);
  const [imagePreviewTarget, setImagePreviewTarget] =
    useState<PromptImagePreviewTarget | null>(null);
  const handleCloseImagePreview = useCallback(() => setImagePreviewTarget(null), []);

  const getThinkingDurationMs = useCallback((thinkKey: string): number | null => {
    return thinkingTimingsRef.current[thinkKey]?.durationMs ?? null;
  }, []);

  // Coalesce revisions during IPC, but always project once after the subscription opens.
  useEffect(() => {
    if (!isActiveTab || !parentHostId || !parentAgentId || !providerId || !providerKey) return;
    const subscribe = () => orbitActions.openProviderSubagentTimeline(parentHostId, parentAgentId, providerId);
    const opened = isNetworkOffline ? Promise.resolve() : subscribe().catch(() => undefined);
    let cancelled = false;
    let reading = false;
    let queued = false;
    let retried = false;

    const sync = async () => {
      if (reading) {
        queued = true;
        return;
      }
      reading = true;
      try {
        await opened;
        while (!cancelled) {
          queued = false;
          const turns = await readProviderTurns(parentHostId, parentAgentId, providerId);
          if (cancelled) return;
          const cached = providerTurnCache[providerKey];
          if (cached && hasProviderContent(cached) && !hasProviderContent(turns)) {
            // Preserve the last transcript during a transient Core cache miss.
            if (retried || isNetworkOffline) return;
            retried = true;
            await subscribe();
            continue;
          }
          retried = false;
          const unchanged = cached &&
            computeSubagentTurnsFingerprint(cached) === computeSubagentTurnsFingerprint(turns);
          const next = unchanged ? cached : turns;
          if (!unchanged) {
            providerTurnCache = upsertLruRecord(providerTurnCache, providerKey, next, MAX_CACHED_STAGE_VIEWS);
          }
          setProviderSnapshot((prev) =>
            prev?.key === providerKey && prev.turns === next ? prev : { key: providerKey, turns: next },
          );
          if (!queued) return;
        }
      } finally {
        reading = false;
      }
    };
    refreshProvider.current = () => { void sync().catch(() => undefined); };
    refreshProvider.current();
    return () => {
      cancelled = true;
      refreshProvider.current = null;
    };
  }, [isActiveTab, parentHostId, parentAgentId, providerId, providerKey, hostConnected, isNetworkOffline, tab]);

  useEffect(() => {
    refreshProvider.current?.();
  }, [parentHostRevision, providerSubagent?.updated_at, status, resolvedPrompt]);

  useEffect(() => {
    const reconnected = hostConnected && !wasHostConnected.current;
    wasHostConnected.current = hostConnected;
    if (reconnected && hostId && tab.childAgentId) {
      void orbitActions.hydrateSubagentStage(hostId, tab.childAgentId).catch(() => undefined);
    }
  }, [hostConnected, hostId, tab.childAgentId]);

  // Core can project just the descriptor's synthetic prompt before any events arrive.
  const solePrompt = providerTurns.length === 1 ? providerTurns[0].user_prompt : null;
  const projectedPromptOnly = solePrompt?.item_type === "user_prompt" && solePrompt.seq === 0 &&
    solePrompt.message_id === `sub_prompt_${providerId}` && !hasProviderContent(providerTurns);
  const emptyPrompt = projectedPromptOnly ? solePrompt.text : resolvedPrompt;
  const displayTurns = isManaged
    ? childStage?.turns ?? EMPTY_TURNS
    : projectedPromptOnly ? EMPTY_TURNS : providerTurns;
  const timelineKey = isManaged ? JSON.stringify([hostId, tab.childAgentId]) : providerKey;
  const [expiredKey, setExpiredKey] = useState<string | null>(null);
  const hydrating = Boolean(
    timelineKey && !displayTurns.length && expiredKey !== timelineKey &&
    providerSnapshot?.key !== timelineKey,
  );
  useEffect(() => {
    if (!hydrating) return;
    const timer = window.setTimeout(() => setExpiredKey(timelineKey), HYDRATION_TIMEOUT_MS);
    return () => window.clearTimeout(timer);
  }, [hydrating, timelineKey]);

  const displayTurnsFingerprint = useMemo(
    () => computeSubagentTurnsFingerprint(displayTurns),
    [displayTurns],
  );
  const contentVersion = `${childStage?.revision ?? 0}:${displayTurnsFingerprint}`;
  const effectiveAgentId = tab.childAgentId ?? tab.providerSubagentId ?? parentAgentId ?? "";
  const effectiveHostId = isManaged ? (hostId ?? "") : (parentHostId ?? "");
  const selectStableArtifacts = useMemo(
    () => createStableHostArtifactsSelector(effectiveHostId || null),
    [effectiveHostId],
  );
  const stableHostArtifacts = useOrbitSelector(selectStableArtifacts);
  const selectChildren = useMemo(
    () => createStageSessionSelector(effectiveHostId, effectiveAgentId),
    [effectiveHostId, effectiveAgentId],
  );
  const selectSiblings = useMemo(
    () => createStageSessionSelector(parentHostId, parentAgentId),
    [parentHostId, parentAgentId],
  );
  const { subagents: children, decisions: childDecisions } = useOrbitSelector(selectChildren);
  const { subagents: siblings, decisions: parentDecisions } = useOrbitSelector(selectSiblings);
  const effectiveCwd = childAgent?.cwd || cwd || "";
  const pendingPlanApproval = isManaged ? childDecisions.pendingPlanApproval : null;
  const pendingPermissions = useMemo(
    () =>
      isManaged
        ? mergeAgentPendingPermissions(
            tab.childAgentId,
            childDecisions.parentPermissions,
            childStage?.pending_permissions,
            hostPendingPermissions,
            pendingPlanApproval?.request_id ?? null,
          )
        : childDecisions.parentPermissions,
    [
      isManaged,
      tab.childAgentId,
      childDecisions.parentPermissions,
      childStage?.pending_permissions,
      hostPendingPermissions,
      pendingPlanApproval?.request_id,
    ],
  );
  const pendingQuestions = isManaged ? childDecisions.parentQuestions : EMPTY_QUESTIONS;
  const nestedSubagentPermissions = isManaged ? childDecisions.subagentPermissions : EMPTY_SUBAGENT_PERMS;
  const hasManagedDecisions = Boolean(
    isManaged &&
      hostId &&
      tab.childAgentId &&
      (pendingPlanApproval !== null ||
        pendingPermissions.length > 0 ||
        pendingQuestions.length > 0 ||
        nestedSubagentPermissions.length > 0),
  );
  const isActiveProviderSubagent =
    !isManaged && (status === "running" || status === "awaiting_permission");
  const showParentFallbackDock = Boolean(
    isActiveProviderSubagent &&
      parentHostId &&
      parentAgentId &&
      (parentDecisions.pendingPlanApproval !== null ||
        parentDecisions.parentPermissions.length > 0 ||
        parentDecisions.parentQuestions.length > 0),
  );
  const currentPeer = siblings.find((sa) =>
    (tab.childAgentId && sa.childAgentId === tab.childAgentId) ||
    (tab.providerSubagentId && sa.providerSubagentId === tab.providerSubagentId) ||
    sa.callId === tab.subagentCallId,
  );
  const subagentSessionSubagents = useMemo(() => {
    const peers = new Map(siblings.map((sa) => [sa.key, sa]));
    for (const child of children) peers.set(child.key, child);
    return Array.from(peers.values());
  }, [children, siblings]);
  const dispatches = useDelegationDispatches(displayTurns, children, effectiveHostId, subagentSessionSubagents);

  const subagentNameMatcher = useMemo(
    () => buildSubagentNameMatcher(subagentSessionSubagents),
    [subagentSessionSubagents],
  );

  const handleOpenNestedSubagent = useCallback(
    (sa: ResolvedSubagentItem) => {
      orbitActions.openSubagentTab({
        callId: sa.callId,
        role: sa.title,
        promptPreview: sa.promptPreview,
        childAgentId: sa.childAgentId,
        childHostId: sa.childHostId || undefined,
        providerSubagentId: sa.providerSubagentId,
        parentAgentId: parentAgentId || effectiveAgentId || undefined,
      });
    },
    [effectiveAgentId, parentAgentId],
  );

  const latestTurn = displayTurns[displayTurns.length - 1] ?? null;
  const isLatestTurnActive = Boolean(latestTurn && status === "running");

  const nestedSubagentActivity = useMemo(
    () => summarizeActiveSubagents(children),
    [children],
  );

  const runningBackgroundTasks = useMemo(
    () =>
      isManaged
        ? (childStage?.insights.background_tasks ?? []).filter((task) => task.status === "running")
        : [],
    [isManaged, childStage?.insights.background_tasks],
  );

  const handleNestedWaveClick = useMemo(() => {
    const target = nestedSubagentActivity.firstActive;
    if (!target) return undefined;
    return () => handleOpenNestedSubagent(target);
  }, [nestedSubagentActivity.firstActive, handleOpenNestedSubagent]);

  const effectiveContentVersion = `${contentVersion}:${nestedSubagentActivity.runningCount}:${nestedSubagentActivity.awaitingCount}:${runningBackgroundTasks.length}`;

  // Track live per-thinking-block start/completion durations matching StreamStage
  useEffect(() => {
    if (!effectiveAgentId) return;
    let changed = false;
    const now = Date.now();
    const activeThinkKeys = new Set<string>();

    if (latestTurn) {
      const lastSeg = latestTurn.live_segments[latestTurn.live_segments.length - 1] ?? null;
      const lastSegItem =
        lastSeg?.kind === "step_group" ? (lastSeg.items[lastSeg.items.length - 1] ?? null) : null;

      for (const seg of latestTurn.live_segments) {
        if (seg.kind !== "step_group") continue;
        for (const item of seg.items) {
          if (item.item_type !== "assistant_thinking") continue;

          const thinkKey = `${effectiveAgentId}::think::${item.item_id || item.seq}`;
          const isCurrentlyThinking =
            isLatestTurnActive &&
            lastSegItem?.item_type === "assistant_thinking" &&
            lastSegItem.seq === item.seq;
          const prevThink = thinkingTimingsRef.current[thinkKey];

          if (isCurrentlyThinking) {
            activeThinkKeys.add(thinkKey);
            if (!prevThink) {
              const seededStartMs =
                item.timestamp_ms != null && item.timestamp_ms <= now ? item.timestamp_ms : now;
              thinkingTimingsRef.current[thinkKey] = {
                startedAtMs: seededStartMs,
                completedAtMs: null,
                durationMs: null,
                workDurationMs: null,
              };
              changed = true;
            }
          } else if (prevThink && prevThink.completedAtMs === null) {
            thinkingTimingsRef.current[thinkKey] = {
              ...prevThink,
              completedAtMs: now,
              durationMs: Math.max(0, now - prevThink.startedAtMs),
            };
            changed = true;
          }
        }
      }
    }

    const prefix = `${effectiveAgentId}::think::`;
    for (const [k, rec] of Object.entries(thinkingTimingsRef.current)) {
      if (k.startsWith(prefix) && rec.completedAtMs === null && !activeThinkKeys.has(k)) {
        thinkingTimingsRef.current[k] = {
          ...rec,
          completedAtMs: now,
          durationMs: Math.max(0, now - rec.startedAtMs),
        };
        changed = true;
      }
    }

    if (changed) {
      setThinkingTick((n) => n + 1);
    }
  }, [effectiveAgentId, latestTurn, isLatestTurnActive]);

  const viewportResetKey = `${tab.id}:${tab.childAgentId ?? tab.providerSubagentId ?? tab.subagentCallId ?? ""}`;

  const stageAncestorLineage = childStage?.insights?.ancestor_lineage ?? null;
  const needsLineageLookup =
    isManaged &&
    Boolean(hostId) &&
    Boolean(tab.childAgentId) &&
    !(stageAncestorLineage && stageAncestorLineage.length > 0);
  const lineageHostDetails = useOrbitSelector((s) =>
    needsLineageLookup ? s.hostDetails : EMPTY_HOST_DETAILS,
  );
  const lineageFleetHosts = useOrbitSelector((s) =>
    needsLineageLookup ? s.fleet.hosts : EMPTY_FLEET_HOSTS,
  );
  const ancestorLineage = useMemo((): SubagentLineageStepView[] => {
    if (!isManaged || !hostId || !tab.childAgentId) return [];
    return resolveAgentAncestorLineage({
      hostId,
      agentId: tab.childAgentId,
      stageAncestorLineage,
      hostDetails: lineageHostDetails,
      fleetHosts: lineageFleetHosts,
    });
  }, [isManaged, hostId, tab.childAgentId, stageAncestorLineage, lineageHostDetails, lineageFleetHosts]);

  const handleOpenLineageStep = useCallback(
    (step: SubagentLineageStepView, index: number) => {
      if (index === 0) {
        orbitActions.selectAgent(step.host_id, step.agent_id);
        return;
      }
      const prevStep = ancestorLineage[index - 1];
      orbitActions.openSubagentTab({
        callId: step.agent_id,
        role: step.title,
        promptPreview: "",
        childAgentId: step.agent_id,
        childHostId: step.host_id,
        parentAgentId: prevStep?.agent_id,
      });
    },
    [ancestorLineage],
  );

  const parentRuntimeKey = useOrbitSelector((s) => {
    if (!parentHostId || !parentAgentId) return "";
    const ag = s.hostDetails[parentHostId]?.agents.find((a) => a.agent_id === parentAgentId);
    if (!ag) return "";
    return `${ag.provider ?? ""}\0${ag.provider === "acp" ? (ag.acp_agent_id ?? "") : ""}`;
  });
  const [parentProviderRaw, parentAcpAgentRaw] = parentRuntimeKey ? parentRuntimeKey.split("\0") : ["", ""];
  const effectiveProvider =
    childAgent?.provider ?? ((parentProviderRaw || null) as AgentCardView["provider"] | null);
  const effectiveAcpAgentId =
    childAgent?.acp_agent_id ?? (parentAcpAgentRaw || null);
  const effectiveRawModel =
    childAgent?.model?.trim() ||
    inferNativeSubagentModel(effectiveProvider, providerSubagent) ||
    null;
  const effectiveEffort = childAgent?.effort ?? null;
  const runtimeProviderCatalogs = useOrbitSelector((s) => {
    const detail = (hostId ? s.hostDetails[hostId] : null) ?? (parentHostId ? s.hostDetails[parentHostId] : null);
    return detail?.provider_catalogs;
  });
  const runtimeAcpAgents = useOrbitSelector((s) => {
    const detail = (hostId ? s.hostDetails[hostId] : null) ?? (parentHostId ? s.hostDetails[parentHostId] : null);
    return detail?.acp_agents;
  });
  const runtimeDisplay = useMemo(
    () =>
      formatSubagentRuntimeDisplay({
        provider: effectiveProvider,
        acpAgentId: effectiveAcpAgentId,
        rawModel: effectiveRawModel,
        effort: effectiveEffort,
        providerCatalogs: runtimeProviderCatalogs,
        acpAgents: runtimeAcpAgents,
      }),
    [
      effectiveProvider,
      effectiveAcpAgentId,
      effectiveRawModel,
      effectiveEffort,
      runtimeProviderCatalogs,
      runtimeAcpAgents,
    ],
  );
  const effortLabelText = runtimeDisplay.effort ? formatEffortLabel(runtimeDisplay.effort, t) : null;
  const worktreeBranch = childAgent?.worktree_branch ?? null;
  // Direct parent shortcut for nested subagents (`depth >= 2`); full lineage & worktree/host metadata
  // live on-demand inside the compact details popover so the 32px header stays calm and uncluttered.
  const directParentStep =
    ancestorLineage.length > 2 ? ancestorLineage[ancestorLineage.length - 2] : null;
  const directParentIndex = ancestorLineage.length > 2 ? ancestorLineage.length - 2 : -1;
  const [detailsOpen, setDetailsOpen] = useState(false);

  const currentSiblingIdx = useMemo(() => {
    if (!currentPeer || siblings.length === 0) return -1;
    return siblings.findIndex((sa) => sa.key === currentPeer.key);
  }, [currentPeer, siblings]);

  const handleSelectSibling = useCallback(
    (sa: ResolvedSubagentItem) => {
      setDetailsOpen(false);
      orbitActions.openSubagentTab({
        callId: sa.callId,
        role: sa.title,
        promptPreview: sa.promptPreview,
        childAgentId: sa.childAgentId,
        childHostId: sa.childHostId || undefined,
        parentHostId: parentHostId || undefined,
        providerSubagentId: sa.providerSubagentId,
        parentAgentId: parentAgentId || undefined,
      });
    },
    [parentHostId, parentAgentId],
  );

  const stepSibling = useCallback(
    (delta: -1 | 1) => {
      if (siblings.length < 2 || currentSiblingIdx < 0) return;
      const nextIdx = currentSiblingIdx + delta;
      if (nextIdx < 0 || nextIdx >= siblings.length) return;
      handleSelectSibling(siblings[nextIdx]);
    },
    [siblings, currentSiblingIdx, handleSelectSibling],
  );

  const hasPopoverDetails = Boolean(
    ancestorLineage.length > 1 || worktreeBranch || remoteHostName || siblings.length > 1,
  );
  const statusLabelText = formatAgentListItemStatusLabel(status, t);
  // Top-level standalone/root workers opened from Personal Agent Briefing can be focused in
  // the main stage, whereas child subagents live exclusively in the Right Side Panel.
  const canFocusInMainStage = Boolean(
    isManaged &&
      hostId &&
      tab.childAgentId &&
      childAgent &&
      !childAgent.parent_agent_id &&
      !(selectedHostId === hostId && selectedAgentId === tab.childAgentId),
  );

  // Show an actionable fallback banner ONLY when awaiting approval without a live DecisionDock payload
  // (e.g. cold hydration or provider-only subagent whose gate lives on the parent).
  const showApprovalFallbackBanner =
    status === "awaiting_permission" && !hasManagedDecisions && !showParentFallbackDock;
  const showInlineContextBar = showApprovalFallbackBanner;

  const handleFallbackApprovalAction = useCallback(() => {
    if (isManaged && hostId && tab.childAgentId) {
      void orbitActions.hydrateSubagentStage(hostId, tab.childAgentId).catch(() => undefined);
      void orbitIpc.refreshPendingPermissions(hostId).catch(() => undefined);
      return;
    }
    if (parentHostId && parentAgentId) {
      orbitActions.selectAgent(parentHostId, parentAgentId);
    }
  }, [isManaged, hostId, tab.childAgentId, parentHostId, parentAgentId]);

  return (
    <div className="orbit-stage-enter bg-surface-base flex min-h-0 flex-1 flex-col overflow-hidden">
      <div
        data-slot="subagent-context-header"
        className="border-border-subtle bg-surface-base flex h-[32px] shrink-0 items-center justify-between gap-2 overflow-hidden border-b px-3 text-[11px] select-none"
      >
        <div className="flex min-w-0 flex-1 items-center gap-1 overflow-hidden">
          {directParentStep && directParentIndex >= 0 && (
            <SimpleTooltip label={t("nav.backToParent", { title: directParentStep.title })} side="bottom">
              <button
                type="button"
                aria-label={t("nav.backToParent", { title: directParentStep.title })}
                onClick={() => handleOpenLineageStep(directParentStep, directParentIndex)}
                className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex size-[20px] shrink-0 cursor-pointer items-center justify-center rounded-[5px] transition-colors"
              >
                <ChevronLeft className="size-[13px] stroke-[1.9]" />
              </button>
            </SimpleTooltip>
          )}

          {(effectiveProvider || runtimeDisplay.agentLabel || runtimeDisplay.modelLabel || effortLabelText) && (
            hasPopoverDetails ? (
              <Popover open={detailsOpen} onOpenChange={setDetailsOpen}>
                <SimpleTooltip label={t("nav.subagentDetailsAndLineage")} side="bottom">
                  <PopoverTrigger asChild>
                    <button
                      type="button"
                      data-slot="subagent-details-trigger"
                      className={cn(
                        "hover:bg-accent inline-flex h-[22px] min-w-0 max-w-full cursor-pointer items-center gap-1.5 overflow-hidden rounded-[6px] px-1.5 transition-colors",
                        detailsOpen && "bg-accent",
                      )}
                    >
                      {effectiveProvider && (
                        <ProviderIcon
                          provider={effectiveProvider}
                          className="size-[13px] shrink-0 opacity-85"
                        />
                      )}
                      {runtimeDisplay.agentLabel && (
                        <span className="text-ink-primary shrink-0 font-medium">
                          {runtimeDisplay.agentLabel}
                        </span>
                      )}
                      {(runtimeDisplay.modelLabel || effortLabelText) && (
                        <>
                          {runtimeDisplay.agentLabel && (
                            <span aria-hidden="true" className="text-ink-faint shrink-0">
                              ·
                            </span>
                          )}
                          <span className="flex min-w-0 items-center gap-1 overflow-hidden">
                            {runtimeDisplay.modelLabel && (
                              <span
                                title={runtimeDisplay.rawModel ?? runtimeDisplay.modelLabel}
                                className="text-ink-secondary min-w-0 truncate"
                              >
                                {runtimeDisplay.modelLabel}
                              </span>
                            )}
                            {effortLabelText && (
                              <span className="text-ink-muted shrink-0">
                                {effortLabelText}
                              </span>
                            )}
                          </span>
                        </>
                      )}
                      <ChevronDown
                        className={cn(
                          "text-ink-faint size-[11px] shrink-0 transition-transform duration-150",
                          detailsOpen && "rotate-180",
                        )}
                      />
                    </button>
                  </PopoverTrigger>
                </SimpleTooltip>
                <PopoverContent
                  align="start"
                  side="bottom"
                  sideOffset={6}
                  collisionPadding={12}
                  className="floating-surface border-border-default flex w-[300px] max-h-[min(420px,65vh)] flex-col gap-2 overflow-y-auto rounded-xl border p-2.5 select-none"
                >
                  {ancestorLineage.length > 1 && (
                    <div className="flex flex-col gap-1">
                      <div className="text-ink-faint px-1 text-[11px] font-medium">
                        {t("nav.lineage")}
                      </div>
                      <div className="flex flex-col gap-0.5">
                        {ancestorLineage.map((step, idx) => {
                          const isSelf = idx === ancestorLineage.length - 1;
                          return (
                            <button
                              key={`${step.host_id}::${step.agent_id}`}
                              type="button"
                              disabled={isSelf}
                              onClick={() => {
                                setDetailsOpen(false);
                                handleOpenLineageStep(step, idx);
                              }}
                              style={{ paddingLeft: `${8 + Math.min(idx, 4) * 12}px` }}
                              className={cn(
                                "flex h-[26px] w-full items-center gap-1.5 rounded-[6px] pr-2 text-left text-[12px] transition-colors",
                                isSelf
                                  ? "bg-accent text-ink-primary font-medium"
                                  : "text-ink-secondary hover:bg-accent/60 hover:text-ink-primary cursor-pointer",
                              )}
                            >
                              {idx > 0 && (
                                <ChevronRight aria-hidden="true" className="text-ink-faint size-3 shrink-0" />
                              )}
                              <span className="min-w-0 flex-1 truncate">{step.title}</span>
                              {step.host_name && (
                                <span className="text-ink-faint shrink-0 text-[10.5px]">
                                  {step.host_name}
                                </span>
                              )}
                            </button>
                          );
                        })}
                      </div>
                    </div>
                  )}

                  {(worktreeBranch || remoteHostName) && (
                    <div className="border-border-subtle flex flex-wrap items-center gap-1.5 border-t pt-2">
                      {worktreeBranch && (
                        <span
                          title={worktreeBranch}
                          className="bg-surface-recessed text-ink-tertiary inline-flex max-w-full items-center gap-1 rounded-[5px] px-1.5 py-0.5 font-mono text-[10.5px] leading-none"
                        >
                          <GitBranch className="size-[10px] shrink-0 opacity-75" />
                          <span className="truncate">{worktreeBranch}</span>
                        </span>
                      )}
                      {remoteHostName && (
                        <span
                          title={remoteHostName}
                          className="bg-surface-recessed text-ink-tertiary border-border-subtle max-w-full truncate rounded-[5px] border px-1.5 py-0.5 text-[10.5px] leading-none"
                        >
                          {remoteHostName}
                        </span>
                      )}
                    </div>
                  )}

                  {siblings.length > 1 && (
                    <div className="border-border-subtle flex flex-col gap-1 border-t pt-2">
                      <div className="text-ink-faint px-1 text-[11px] font-medium">
                        {t("nav.siblingsInSession")}
                      </div>
                      <div className="flex flex-col gap-0.5">
                        {siblings.map((sa) => {
                          const isCur = currentPeer?.key === sa.key;
                          return (
                            <button
                              key={sa.key}
                              type="button"
                              onClick={() => handleSelectSibling(sa)}
                              className={cn(
                                "flex h-[28px] w-full cursor-pointer items-center justify-between gap-2 rounded-[7px] px-1.5 text-left text-[12px] transition-colors",
                                isCur
                                  ? "bg-accent text-ink-primary font-medium"
                                  : "text-ink-secondary hover:bg-accent/60 hover:text-ink-primary",
                              )}
                            >
                              <span className="flex min-w-0 items-center gap-2">
                                <SubagentAvatar
                                  character={sa.character}
                                  seedKey={sa.childAgentId || sa.providerSubagentId || sa.callId || sa.key}
                                  status={sa.status}
                                  size="xs"
                                />
                                <span className="min-w-0 truncate">{sa.title}</span>
                              </span>
                              {isCur && <Check className="text-ink-primary size-[12px] shrink-0" />}
                            </button>
                          );
                        })}
                      </div>
                    </div>
                  )}
                </PopoverContent>
              </Popover>
            ) : (
              <div className="flex min-w-0 items-center gap-1.5 overflow-hidden px-1">
                {effectiveProvider && (
                  <ProviderIcon
                    provider={effectiveProvider}
                    className="size-[13px] shrink-0 opacity-85"
                  />
                )}
                {runtimeDisplay.agentLabel && (
                  <span className="text-ink-primary shrink-0 font-medium">
                    {runtimeDisplay.agentLabel}
                  </span>
                )}
                {(runtimeDisplay.modelLabel || effortLabelText) && (
                  <>
                    {runtimeDisplay.agentLabel && (
                      <span aria-hidden="true" className="text-ink-faint shrink-0">
                        ·
                      </span>
                    )}
                    <span className="flex min-w-0 items-center gap-1 overflow-hidden">
                      {runtimeDisplay.modelLabel && (
                        <span
                          title={runtimeDisplay.rawModel ?? runtimeDisplay.modelLabel}
                          className="text-ink-secondary min-w-0 truncate"
                        >
                          {runtimeDisplay.modelLabel}
                        </span>
                      )}
                      {effortLabelText && (
                        <span className="text-ink-muted shrink-0">
                          {effortLabelText}
                        </span>
                      )}
                    </span>
                  </>
                )}
              </div>
            )
          )}

          {siblings.length > 1 && currentSiblingIdx >= 0 && (
            <div
              data-slot="subagent-crew-stepper"
              className="flex shrink-0 items-center gap-0.5 pl-0.5"
            >
              <SimpleTooltip label={t("nav.prevSubagent")} side="bottom">
                <button
                  type="button"
                  disabled={currentSiblingIdx <= 0}
                  aria-label={t("nav.prevSubagent")}
                  onClick={() => stepSibling(-1)}
                  className={cn(
                    "inline-flex size-[18px] items-center justify-center rounded-[4px] transition-colors",
                    currentSiblingIdx > 0
                      ? "text-ink-muted hover:text-ink-primary hover:bg-accent cursor-pointer"
                      : "text-ink-faint/40 cursor-default",
                  )}
                >
                  <ChevronLeft className="size-[11.5px]" />
                </button>
              </SimpleTooltip>
              <button
                type="button"
                onClick={() => setDetailsOpen(true)}
                className="text-ink-muted hover:text-ink-primary cursor-pointer px-0.5 font-mono text-[10.5px] leading-none tabular-nums"
              >
                {currentSiblingIdx + 1}/{siblings.length}
              </button>
              <SimpleTooltip label={t("nav.nextSubagent")} side="bottom">
                <button
                  type="button"
                  disabled={currentSiblingIdx >= siblings.length - 1}
                  aria-label={t("nav.nextSubagent")}
                  onClick={() => stepSibling(1)}
                  className={cn(
                    "inline-flex size-[18px] items-center justify-center rounded-[4px] transition-colors",
                    currentSiblingIdx < siblings.length - 1
                      ? "text-ink-muted hover:text-ink-primary hover:bg-accent cursor-pointer"
                      : "text-ink-faint/40 cursor-default",
                  )}
                >
                  <ChevronRight className="size-[11.5px]" />
                </button>
              </SimpleTooltip>
            </div>
          )}
        </div>

        <div className="flex shrink-0 items-center gap-1.5">
          <span
            className={cn(
              "inline-flex shrink-0 items-center gap-1.5",
              status === "awaiting_permission"
                ? "text-signal-warning font-medium"
                : status === "failed"
                  ? "text-signal-danger"
                  : status === "running"
                    ? "text-ink-secondary"
                    : "text-ink-tertiary",
            )}
          >
            {status === "running" && (
              <span
                aria-hidden="true"
                className="bg-signal-success size-[6px] shrink-0 animate-pulse rounded-full motion-reduce:animate-none [.orbit-window-hidden_&]:[animation-play-state:paused]"
              />
            )}
            {status === "awaiting_permission" && (
              <span aria-hidden="true" className="bg-signal-warning size-[6px] shrink-0 rounded-full" />
            )}
            {status === "failed" && (
              <span aria-hidden="true" className="bg-signal-danger size-[6px] shrink-0 rounded-full" />
            )}
            <span>{statusLabelText}</span>
          </span>
          {canFocusInMainStage && hostId && tab.childAgentId && (
            <IconButton
              size="xs"
              tooltip={t("overview.focusSession")}
              aria-label={t("overview.focusSession")}
              onClick={() => orbitActions.selectAgent(hostId, tab.childAgentId!)}
              className="text-ink-muted hover:text-ink-primary"
            >
              <ArrowUpRight className="size-3" />
            </IconButton>
          )}
        </div>
      </div>
      {showInlineContextBar && (
        <ContextBanner
          variant="strip"
          tone="warning"
          icon={
            <SubagentAvatar
              character={currentPeer?.character}
              seedKey={tab.childAgentId || tab.providerSubagentId || tab.subagentCallId || tab.title}
              status={status}
              size="xs"
            />
          }
          actions={
            <Button
              type="button"
              variant="outline"
              size="xs"
              onClick={handleFallbackApprovalAction}
            >
              {isManaged ? t("common.refresh") : t("approval.inspectSubagent")}
            </Button>
          }
        >
          <span className="font-medium">{t("overview.subagentApprovalRequired")}</span>
        </ContextBanner>
      )}

      {/* Main Conversation Stream Parity (identical TurnStageSection, spacing, and typography; no Composer) */}
      <ConversationViewport
        hostId={effectiveHostId}
        cwd={cwd}
        resetKey={viewportResetKey}
        contentVersion={effectiveContentVersion}
        viewportRef={viewportRef}
        stickToBottomRef={stickToBottomRef}
        viewportClassName="px-6 pt-6 pb-[24px]"
      >
        <div className="orbit-stage-enter mx-auto w-full min-w-0 max-w-[740px]">
          {displayTurns.length > 0 ? (
            <>
              <SidePanelTurnList
                key={viewportResetKey}
                scopeKey={viewportResetKey}
                hostId={effectiveHostId}
                agentId={effectiveAgentId}
                cwd={cwd}
                turns={displayTurns}
                isRunning={status === "running"}
                liveStatusLabel={
                  isManaged
                    ? (childAgent?.status_label ?? null)
                    : status === "running"
                      ? t("stage.working")
                      : null
                }
                hasLiveBackgroundTasks={runningBackgroundTasks.length > 0}
                isNetworkOffline={isNetworkOffline}
                autoFoldCompleted={coalesceExploration}
                stepDisplayMode={stepDisplayMode}
                hostArtifacts={stableHostArtifacts}
                scrollRef={viewportRef}
                stickToBottomRef={stickToBottomRef}
                holdViewport={holdViewport}
                onPreviewImage={setImagePreviewTarget}
                dispatches={dispatches}
                sessionSubagents={subagentSessionSubagents}
                sessionSubagentMatcher={subagentNameMatcher}
                onOpenSubagent={handleOpenNestedSubagent}
                parentMessageLabel="Sent to parent"
                isProviderSubagent={!isManaged}
                delegatedPromptSource={
                  !isManaged && parentAgentId
                    ? { agentId: parentAgentId, hostId: parentHostId ?? hostId ?? undefined }
                    : null
                }
                thinkingTimings={thinkingTimingsRef.current}
                thinkingTimingsVersion={thinkingTick}
                getThinkingDurationMs={getThinkingDurationMs}
              />
              <StageActivityWave
                runningSubagentsCount={nestedSubagentActivity.runningCount}
                awaitingSubagentsCount={nestedSubagentActivity.awaitingCount}
                runningBackgroundTasks={runningBackgroundTasks}
                armedTimersCount={childArmedTimersCount}
                hasActiveGoal={childHasActiveGoal}
                isForegroundRunning={isLatestTurnActive}
                onClick={handleNestedWaveClick}
                className="mt-3 mb-1"
              />
            </>
          ) : hydrating ? (
            <div role="status" className="text-ink-muted flex items-center justify-center gap-2 py-6 text-[13px]">
              <OrbitSpinner size={14} />
              {t("common.syncing")}
            </div>
          ) : emptyPrompt.trim() ? (
            <DelegatedDirectiveCard
              hostId={effectiveHostId}
              agentId={effectiveAgentId}
              holdViewport={holdViewport}
              item={buildDelegatedPromptDirectiveItem({
                messageId: `sub_prompt_${providerId ?? tab.id}`,
                text: emptyPrompt,
                source: parentAgentId
                  ? { agentId: parentAgentId, hostId: parentHostId ?? hostId ?? undefined }
                  : null,
              })}
            />
          ) : (
            <div className="text-muted-foreground flex flex-col items-center justify-center gap-2.5 py-20 text-center text-[13px]">
              {status === "running" && <OrbitSpinner size={16} className="text-foreground/65" />}
              <span>
                {status === "running"
                  ? "Running in an isolated context…"
                  : status === "canceled"
                    ? "Subagent run was canceled."
                    : status === "idle"
                      ? t("overview.noTurnsYet")
                      : "Subagent outputs were folded into the main conversation."}
              </span>
            </div>
          )}
        </div>
      </ConversationViewport>

      {hasManagedDecisions && hostId && tab.childAgentId ? (
        <div className="bg-surface-base relative z-20 shrink-0 pt-2">
          {pendingPlanApproval && (
            <PlanReviewCard
              hostId={hostId}
              agentId={tab.childAgentId}
              cwd={effectiveCwd}
              plan={pendingPlanApproval}
              compact
            />
          )}
          <DecisionDock
            hostId={hostId}
            agentId={tab.childAgentId}
            cwd={effectiveCwd}
            permissions={pendingPermissions}
            questions={pendingQuestions}
            subagentPermissions={nestedSubagentPermissions}
            registerGlobalShortcuts={false}
            compact
          />
        </div>
      ) : showParentFallbackDock && parentHostId && parentAgentId ? (
        <div className="bg-surface-base relative z-20 shrink-0 pt-2">
          {parentDecisions.pendingPlanApproval && (
            <PlanReviewCard
              hostId={parentHostId}
              agentId={parentAgentId}
              cwd={effectiveCwd}
              plan={parentDecisions.pendingPlanApproval}
              compact
            />
          )}
          <DecisionDock
            hostId={parentHostId}
            agentId={parentAgentId}
            cwd={effectiveCwd}
            permissions={parentDecisions.parentPermissions}
            questions={parentDecisions.parentQuestions}
            registerGlobalShortcuts={false}
            compact
          />
        </div>
      ) : null}

      <PromptImageLightbox
        target={imagePreviewTarget}
        onClose={handleCloseImagePreview}
      />
    </div>
  );
});
