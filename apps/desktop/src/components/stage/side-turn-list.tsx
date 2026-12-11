import { memo, useMemo, useRef, type RefObject } from "react";
import type { ArtifactSummary, StageTurnView } from "@/lib/orbit-ipc";
import type { ResolvedSubagentItem, SubagentNameMatcher } from "@/lib/subagents";
import type { resolveDelegationDispatches } from "@/lib/subagents";
import {
  EMPTY_TURN_TIMINGS,
  type PromptImagePreviewTarget,
  type StageTimingHistory,
  type ThinkingDurationLookupFn,
  type TurnListRow,
  type TurnTimingRecord,
  type ViewportAnchorHoldFn,
  createTurnProseMatcherLookup,
  getCachedHistoricalThinkingSignature,
  getTurnListRows,
  turnHasSubagentReferences,
} from "./stage-helpers";
import type { PromptSourceMeta } from "./stage-prompt-controls";
import { TurnStageSection } from "./stage-turn-card";
import { useTurnListAgentMeta, useTurnListVirtualizer } from "./use-turn-list-virtualizer";

const NOOP_REWIND = () => {};
const NOOP_THINKING_DURATION: ThinkingDurationLookupFn = () => null;
const EMPTY_TIMING_HISTORY: StageTimingHistory = new Map();

export interface SidePanelTurnListProps {
  scopeKey: string;
  hostId: string;
  agentId: string;
  cwd: string;
  turns: StageTurnView[];
  isRunning: boolean;
  liveStatusLabel: string | null;
  hasLiveBackgroundTasks: boolean;
  isNetworkOffline: boolean;
  autoFoldCompleted: boolean;
  stepDisplayMode?: "always_collapsed" | "expand_active" | "always_expanded";
  hostArtifacts: readonly ArtifactSummary[];
  scrollRef: RefObject<HTMLDivElement | null>;
  stickToBottomRef: RefObject<boolean>;
  holdViewport: ViewportAnchorHoldFn;
  onPreviewImage: (img: PromptImagePreviewTarget) => void;
  dispatches: ReturnType<typeof resolveDelegationDispatches>;
  sessionSubagents: readonly ResolvedSubagentItem[];
  sessionSubagentMatcher: SubagentNameMatcher | null;
  onOpenSubagent: (subagent: ResolvedSubagentItem) => void;
  parentMessageLabel?: string | null;
  isProviderSubagent?: boolean;
  delegatedPromptSource?: PromptSourceMeta | null;
  thinkingTimings?: Record<string, TurnTimingRecord>;
  thinkingTimingsVersion?: number;
  getThinkingDurationMs?: ThinkingDurationLookupFn;
}

/**
 * Shared virtualized turn list for secondary conversation viewports (`SubagentTab` & `AgentStagePane`):
 * - Shares `useTurnListVirtualizer` with `StreamStage`'s `VirtualizedTurnList` so spacing,
 *   measurement caching, typography scroll-anchor preservation, and streaming callback stability
 *   stay 100% aligned across primary and side viewports.
 */
export const SidePanelTurnList = memo(function SidePanelTurnList({
  scopeKey,
  hostId,
  agentId,
  cwd,
  turns,
  isRunning,
  liveStatusLabel,
  hasLiveBackgroundTasks,
  isNetworkOffline,
  autoFoldCompleted,
  stepDisplayMode,
  hostArtifacts,
  scrollRef,
  stickToBottomRef,
  holdViewport,
  onPreviewImage,
  dispatches,
  sessionSubagents,
  sessionSubagentMatcher,
  onOpenSubagent,
  parentMessageLabel,
  isProviderSubagent = false,
  delegatedPromptSource = null,
  thinkingTimings,
  thinkingTimingsVersion = 0,
  getThinkingDurationMs = NOOP_THINKING_DURATION,
}: SidePanelTurnListProps) {
  const prevRowsRef = useRef<readonly TurnListRow[]>([]);
  const rows = useMemo(() => {
    const next = getTurnListRows(turns, scopeKey, EMPTY_TIMING_HISTORY, isRunning, prevRowsRef.current);
    prevRowsRef.current = next;
    return next;
  }, [turns, scopeKey, isRunning]);

  const proseMatcherForTurn = useMemo(
    () => createTurnProseMatcherLookup(sessionSubagentMatcher),
    [sessionSubagentMatcher],
  );
  const agentMeta = useTurnListAgentMeta(hostId, agentId, isRunning);

  const { virtualizer } = useTurnListVirtualizer({
    scopeKey,
    cacheNamespace: "side",
    cacheScopeId: scopeKey,
    cacheWidthBucket: "panel",
    turns,
    rows,
    scrollRef,
    stickToBottomRef,
    defaultViewportWidth: 480,
    defaultViewportHeight: 720,
    overscan: 4,
  });

  const virtualItems = virtualizer.getVirtualItems();
  const timingsRecord = thinkingTimings ?? EMPTY_TURN_TIMINGS.thinking;

  return (
    <div ref={virtualizer.containerRef} className="relative w-full min-w-0">
      {virtualItems.map((vItem) => {
        const turn = turns[vItem.index];
        if (!turn) return null;
        const isLastTurn = vItem.index === turns.length - 1;
        const isTurnActive = isLastTurn && isRunning;
        const needsSubagents = isTurnActive || turnHasSubagentReferences(turn);
        const thinkingSignature = thinkingTimings
          ? getCachedHistoricalThinkingSignature(
              turn,
              agentId,
              timingsRecord,
              thinkingTimingsVersion,
              isTurnActive,
            )
          : "";

        return (
          <div
            key={vItem.key}
            data-index={vItem.index}
            ref={virtualizer.measureElement}
            style={{ paddingTop: rows[vItem.index].topGapPx }}
            className="absolute top-0 left-0 w-full min-w-0"
          >
            <TurnStageSection
              turn={turn}
              dispatches={needsSubagents ? dispatches : undefined}
              isTurnActive={isTurnActive}
              isLastTurn={isLastTurn}
              agentStatusLabel={isTurnActive ? liveStatusLabel : null}
              agentActivityState={isTurnActive ? agentMeta.activityState : null}
              agentForegroundPhase={isTurnActive ? agentMeta.foregroundPhase : null}
              agentForegroundStartedAtMs={isTurnActive ? agentMeta.foregroundStartedAtMs : null}
              agentParentSource={turn.turn_index === 0 ? agentMeta.parentSource : null}
              hasLiveBackgroundTasks={isTurnActive && hasLiveBackgroundTasks}
              isNetworkOffline={isNetworkOffline}
              autoFoldCompleted={autoFoldCompleted}
              stepDisplayMode={stepDisplayMode}
              hostId={hostId}
              cwd={cwd}
              agentId={agentId}
              hostArtifacts={hostArtifacts}
              thinkingSignature={thinkingSignature}
              getThinkingDurationMs={getThinkingDurationMs}
              holdViewport={holdViewport}
              onRequestRewind={NOOP_REWIND}
              onPreviewImage={onPreviewImage}
              sessionSubagents={needsSubagents ? sessionSubagents : undefined}
              sessionSubagentMatcher={needsSubagents ? sessionSubagentMatcher : proseMatcherForTurn(turn)}
              onOpenSubagent={onOpenSubagent}
              parentMessageLabel={parentMessageLabel}
              isProviderSubagent={isProviderSubagent}
              delegatedPromptSource={delegatedPromptSource}
            />
          </div>
        );
      })}
    </div>
  );
});
