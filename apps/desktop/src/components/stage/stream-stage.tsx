import {
  Suspense,
  lazy,
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
} from "react";
import { type ReactVirtualizer } from "@tanstack/react-virtual";
import { GitBranch, Laptop, Plus, RefreshCw, RotateCcw } from "lucide-react";
import { ComposerGoalShelf } from "@/components/composer/composer-goal-shelf";
import { LaunchpadCliInstallCard } from "@/components/onboarding/cli-setup-card";
import { Button } from "@/components/ui/button";
import { ComposerPlanShelf } from "@/components/composer/composer-plan-shelf";
import {
  planSourceTurn,
  resolvePlanActivityMode,
} from "@/components/composer/composer-plan-shelf-model";
import { OmniComposer } from "@/components/composer/omni-composer";
import { useWorkspaceMotion } from "@/components/layout/workspace-motion";
import { useViewportTracking } from "@/components/conversation/conversation-viewport";
import { useStageFind } from "@/components/stage/use-stage-find";
import { type OutlinePromptItem } from "@/components/stage/stage-outline-rail";
import { resolveOutlinePrompts } from "@/lib/outline-rail";
import {
  StageBottomViewportOverlay,
  StageDockedComposer,
  StageHydratingFallback,
  StageOutlineRailBridge,
} from "@/components/stage/stage-viewport-chrome";
import { StreamStageActivityWave } from "@/components/stage/stage-activity-wave";
import { selectIsSelectedAgentPersonalAgent } from "@/state/selectors/personal-agent-selectors";
import {
  selectActiveGoalForAgent,
  selectArmedTimerCountForAgent,
} from "@/state/selectors/session-selectors";
import { FileDropOverlay } from "@/components/ui/drag-feedback";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ScrollArea } from "@/components/ui/scroll-area";
import {
  type PromptBadge,
  type SessionPlanStepView,
  type StageTurnView,
  type TimelineItemView,
  isAgentForegroundRunning,
  isTauriRuntime,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { useFileDrop } from "@/lib/drag/use-file-drop";
import { useI18n } from "@/lib/i18n";
import { isAgentInGitRepo } from "@/lib/projects";
import {
  type ResolvedSubagentItem,
  buildSubagentNameMatcher,
} from "@/lib/subagents";
import { openSubagent } from "./subagent-crew-dock";
import { computePrependRestoredScrollTop } from "@/lib/stage-pagination";
import {
  OPEN_STAGE_REWIND_DIALOG_EVENT,
  type OpenStageRewindDialogDetail,
} from "@/lib/slash-dialog-events";
import { stripWorkspacePrefix } from "@/lib/timeline-coalesce";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import {
  EMPTY_DIFF_FILES,
  EMPTY_INSIGHTS,
  EMPTY_TURNS,
  type OutlinePromptWithIndex,
  type PromptImagePreviewTarget,
  type RewindFileEntry,
  type RewindRequestTarget,
  STAGE_JUMP_LATEST_THRESHOLD_PX,
  type StageScrollUiStore,
  type StageTimingHistory,
  type TurnListRow,
  computeStageScrollState,
  createHostAgentSelector,
  createStableHostArtifactsSelector,
  createStageScrollUiStore,
  createStageSessionSelector,
  extractUserPromptPresentation,
  findTurnIndexForSeq,
  getTurnContentStart,
  getTurnListRows,
  isRevertibleWorkspaceFile,
  updateStageTimingHistory,
} from "./stage-helpers";
import {
  ForkedFromBanner,
  PromptImageLightbox,
} from "./stage-prompt-controls";
const LazyRewindTurnDialog = lazy(() =>
  import("./rewind-turn-dialog").then((m) => ({ default: m.RewindTurnDialog })),
);
import { StageFailoverDock } from "./stage-failover-dock";
import { TurnStageSection } from "./stage-turn-card";
import { VirtualizedTurnList, type TurnJump } from "./virtualized-turn-list";

const LazyDecisionDock = lazy(() =>
  import("@/components/stage/stage-approval-dock").then((m) => ({ default: m.DecisionDock })),
);
const LazyStageFindBar = lazy(() =>
  import("@/components/stage/stage-find-bar").then((m) => ({ default: m.StageFindBar })),
);
const LazyPlanReviewCard = lazy(() =>
  import("./plan-review-card").then((m) => ({ default: m.PlanReviewCard })),
);
const LazyPersonalAgentBriefingRail = lazy(() =>
  import("@/components/personal-agent/personal-agent-briefing-rail").then((m) => ({
    default: m.PersonalAgentBriefingRail,
  })),
);
const LazyPersonalAgentStageAwayBanner = lazy(() =>
  import("@/components/personal-agent/personal-agent-briefing-rail").then((m) => ({
    default: m.PersonalAgentStageAwayBanner,
  })),
);
const LazyStageOverviewPanel = lazy(() =>
  import("@/components/stage/stage-overview-panel").then((m) => ({
    default: m.StageOverviewPanel,
  })),
);

export { PromptImageLightbox, TurnStageSection };
export type { PromptImagePreviewTarget };

function stageDroppedComposerFiles(files: File[], container: HTMLElement | null) {
  for (const file of files) void orbitActions.stageAndAttachFile(file);
  container?.querySelector<HTMLTextAreaElement>('[data-orbit-composer-input="true"]')?.focus();
}

const NewSessionLaunchpad = memo(function NewSessionLaunchpad() {
  const { t } = useI18n();
  const containerRef = useRef<HTMLDivElement | null>(null);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const showZeroCliInstallCard = useOrbitSelector((s) => {
    if (!s.selectedHostId) return false;
    const detail = s.hostDetails[s.selectedHostId];
    const card = detail?.host ?? s.fleet.hosts.find((h) => h.host_id === s.selectedHostId);
    if (!card || !card.connection_state.startsWith("online")) return false;
    if (card.available_providers.length > 0) return false;
    const hasInstalledAcp = Boolean(detail?.acp_agents?.some((a) => a.installed && a.spec.enabled));
    return !hasInstalledAcp;
  });
  const { isDraggingFiles, dropHandlers } = useFileDrop({
    onDropFiles: (files) => stageDroppedComposerFiles(files, containerRef.current),
  });
  return (
    <div
      ref={containerRef}
      {...dropHandlers}
      className="orbit-stage-enter relative flex h-full w-full flex-col justify-center px-[24px] py-12 pb-[10vh]"
    >
      <div className="mx-auto flex w-full max-w-[var(--orbit-stage-max-w,740px)] flex-col gap-6">
        <h1 className="text-ink-primary px-1 text-center text-[24px] font-medium tracking-[-0.02em]">
          {t("composer.heroTitle")}
        </h1>
        {showZeroCliInstallCard && selectedHostId ? (
          <LaunchpadCliInstallCard hostId={selectedHostId} />
        ) : (
          <OmniComposer variant="hero" stageDraggingFiles={isDraggingFiles} externalDropSurface />
        )}
      </div>
      <FileDropOverlay visible={isDraggingFiles} label={t("composer.dropToAttach")} />
    </div>
  );
});

const STAGE_TOP_PAGINATE_THRESHOLD_PX = 480;
const EMPTY_PLAN_STEPS: readonly SessionPlanStepView[] = [];

export function StreamStage() {
  const { t } = useI18n();
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const isPersonalAgentSession = useOrbitSelector(selectIsSelectedAgentPersonalAgent);
  const selectedCwd = useOrbitSelector((s) => s.selectedWorkspaceCwd);
  const isDraft = useOrbitSelector((s) => s.isDraftNewSession);
  const sessionScrollNonce = useOrbitSelector((s) => s.sessionScrollNonce);
  const stageTransitionDirection = useOrbitSelector((s) => s.stageTransitionDirection);
  const stageTransitionNonce = useOrbitSelector((s) => s.stageTransitionNonce);
  const pendingJumpTarget = useOrbitSelector((s) => s.pendingJumpTarget);
  const stageFindFocusNonce = useOrbitSelector((s) => s.stageFindFocusNonce);
  const stepDisplayMode = useOrbitSelector((s) => s.stepDisplayMode);
  const coalesceExploration = useOrbitSelector((s) => s.coalesceExploration);
  const [highlightedTurnKey, setHighlightedTurnKey] = useState<string | null>(null);
  const [jumpFallbackNonce, setJumpFallbackNonce] = useState<number | null>(null);
  const pendingJumpPaginateReqIdRef = useRef(0);
  const repaintFindHighlightsRef = useRef<() => void>(() => {});
  const highlightTimerRef = useRef<number | null>(null);
  const jumpFallbackTimerRef = useRef<number | null>(null);
  const jumpRafRef = useRef<{ raf1: number | null; raf2: number | null }>({
    raf1: null,
    raf2: null,
  });
  const isNetworkOffline = useOrbitSelector((s) => s.isBrowserOffline);
  const {
    isStageWide,
    overviewReservePx,
    overviewReserveTransition,
    stageShiftPx,
    stageTransition,
    stageMaxContentWidthPx,
    outlineOffsetPx,
    outlineTransition,
    isAnimating,
    isResizing,
    canDockOverview,
    onStageTransitionEnd,
  } = useWorkspaceMotion();
  const selectHostAgent = useMemo(
    () => createHostAgentSelector(selectedHostId, selectedAgentId),
    [selectedHostId, selectedAgentId],
  );
  const hostAgent = useOrbitSelector(selectHostAgent);
  const selectStableArtifacts = useMemo(
    () => createStableHostArtifactsSelector(selectedHostId),
    [selectedHostId],
  );
  const stableHostArtifacts = useOrbitSelector(selectStableArtifacts);
  const stageView = useOrbitSelector((s) =>
    s.selectedHostId && s.selectedAgentId
      ? (s.stages[`${s.selectedHostId}::${s.selectedAgentId}`] ?? null)
      : null,
  );
  const wasSessionRewound = useOrbitSelector((s) =>
    s.selectedHostId && s.selectedAgentId
      ? Boolean(s.rewoundSessions[`${s.selectedHostId}::${s.selectedAgentId}`])
      : false,
  );

  const stageContainerRef = useRef<HTMLDivElement | null>(null);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);
  const virtualizerRef = useRef<ReactVirtualizer<HTMLDivElement, HTMLDivElement> | null>(null);
  const jumpToTurnRef = useRef<((jump: TurnJump) => void) | null>(null);
  const lastObservedScrollTopRef = useRef<number>(0);
  const lastObservedClientHeightRef = useRef<number>(0);
  const stickToBottomRef = useRef<boolean>(true);
  const sessionEntryLockUntilRef = useRef<number>(0);
  const turnSettleUntilRef = useRef(0);
  const previousLatestKeyRef = useRef<string | undefined>(undefined);
  const prevTurnsCountRef = useRef<number>(0);
  const holdActiveRef = useRef(false);
  const restoringPrependRef = useRef(false);
  const programmaticScrollRef = useRef<boolean>(false);
  const programmaticScrollTimerRef = useRef<number | null>(null);
  const [jumpingToOutlineSeq, setJumpingToOutlineSeq] = useState<number | null>(null);
  const outlineJumpReqIdRef = useRef(0);
  const scrollRafRef = useRef<number | null>(null);
  const bottomSyncRafRef = useRef<number | null>(null);
  const lastOutlineSyncAtRef = useRef<number>(0);
  const scrollUiStoreRef = useRef<StageScrollUiStore | null>(null);
  if (scrollUiStoreRef.current === null) {
    scrollUiStoreRef.current = createStageScrollUiStore();
  }
  const scrollUiStore = scrollUiStoreRef.current;

  const [timingHistory, setTimingHistory] = useState<StageTimingHistory>(() => new Map());
  const mountedBaselineRef = useRef<{ agentId: string | null; maxSeq: number }>({
    agentId: null,
    maxSeq: 0,
  });

  const isStageWideRef = useRef(isStageWide);
  isStageWideRef.current = isStageWide;
  const isShellLayoutMovingRef = useRef(isAnimating || isResizing);
  isShellLayoutMovingRef.current = isAnimating || isResizing;
  const [rewindTarget, setRewindTarget] = useState<RewindRequestTarget | null>(null);
  const [rewindSubmitting, setRewindSubmitting] = useState(false);
  const [loadingEarlierTurns, setLoadingEarlierTurns] = useState(false);
  const loadingEarlierTurnsRef = useRef(false);
  const earlierLoadReqIdRef = useRef(0);
  const pendingTurnPrependRef = useRef<{
    scope: string;
    prevScrollHeight: number;
    prevScrollTop: number;
    anchors: { key: string; contentStart: number }[];
  } | null>(null);
  const prevWindowStartRef = useRef<{
    scope: string | null;
    windowStart: number;
    firstTurnKey: string | null;
    turnCount: number;
    oldestSeq: number;
  }>({
    scope: null,
    windowStart: 0,
    firstTurnKey: null,
    turnCount: 0,
    oldestSeq: 0,
  });
  const jumpEarlierAttemptedNonceRef = useRef<number | null>(null);
  const [imagePreviewTarget, setImagePreviewTarget] =
    useState<PromptImagePreviewTarget | null>(null);
  const handleCloseImagePreview = useCallback(() => setImagePreviewTarget(null), []);
  const handleRewindOpenChange = useCallback((open: boolean) => {
    if (!open) setRewindTarget(null);
  }, []);

  const currentAgent = hostAgent ?? stageView?.agent ?? null;
  const currentWorkspaceBranch = useOrbitSelector((s) => {
    if (!selectedHostId || !currentAgent?.workspace_id) return null;
    return (
      s.hostDetails[selectedHostId]?.workspaces.find(
        (w) => w.workspace_id === currentAgent.workspace_id,
      )?.git_branch ?? null
    );
  });
  const isAgentRunning = isAgentForegroundRunning(currentAgent);
  const fleetHydrated = useOrbitSelector((s) => s.fleetHydrated);
  const bootstrapError = useOrbitSelector((s) => s.bootstrapError);
  const localBootstrapStage = useOrbitSelector((s) => s.fleet.local_bootstrap?.stage ?? "idle");
  const localBootstrapError = useOrbitSelector((s) => s.fleet.local_bootstrap?.error ?? null);
  const localBootstrapOptedOut = useOrbitSelector((s) => Boolean(s.fleet.local_bootstrap?.opted_out));

  const stageTurns = stageView?.turns ?? EMPTY_TURNS;
  const latestTurn = stageTurns.at(-1) ?? null;
  const isLatestTurnActive = Boolean(latestTurn && isAgentRunning);
  const isLatestTurnActiveRef = useRef(isLatestTurnActive);
  useLayoutEffect(() => {
    turnSettleUntilRef.current = isLatestTurnActiveRef.current && !isLatestTurnActive && stickToBottomRef.current
      ? performance.now() + 320
      : 0;
    isLatestTurnActiveRef.current = isLatestTurnActive;
  }, [isLatestTurnActive]);
  const firstTurnKey = stageTurns[0]?.key ?? null;
  const firstTurnKeyRef = useRef(firstTurnKey);
  firstTurnKeyRef.current = firstTurnKey;
  const turnsLengthRef = useRef(stageTurns.length);
  turnsLengthRef.current = stageTurns.length;
  const oldestSeq = stageView?.oldest_loaded_seq ?? 0;
  const oldestSeqRef = useRef(oldestSeq);
  oldestSeqRef.current = oldestSeq;
  const windowStartTurnIndex = Math.max(0, stageView?.window_start_turn_index ?? 0);
  const windowStartTurnIndexRef = useRef(windowStartTurnIndex);
  windowStartTurnIndexRef.current = windowStartTurnIndex;
  const hasOlderHistory = Boolean(stageView?.has_older_history);
  const hasOlderHistoryRef = useRef(hasOlderHistory);
  hasOlderHistoryRef.current = hasOlderHistory;
  const activeHostIdRef = useRef(selectedHostId);
  activeHostIdRef.current = selectedHostId;
  const activeAgentIdRef = useRef(selectedAgentId);
  activeAgentIdRef.current = selectedAgentId;
  const activeSessionScope =
    !isDraft && selectedHostId && selectedAgentId
      ? `${selectedHostId}::${selectedAgentId}`
      : null;
  const activeSessionScopeRef = useRef<string | null>(activeSessionScope);
  activeSessionScopeRef.current = activeSessionScope;
  const rowsRef = useRef<readonly TurnListRow[]>([]);
  const turnRows = useMemo(() => {
    const rows = getTurnListRows(stageTurns, activeSessionScope, timingHistory, isLatestTurnActive, rowsRef.current);
    rowsRef.current = rows;
    return rows;
  }, [stageTurns, activeSessionScope, timingHistory, isLatestTurnActive]);
  const selectSession = useMemo(
    () => createStageSessionSelector(selectedHostId, selectedAgentId),
    [selectedHostId, selectedAgentId],
  );
  const { subagents: sessionSubagents, decisions: unifiedDecisions } = useOrbitSelector(selectSession);
  const pendingPlanApproval = unifiedDecisions.pendingPlanApproval;
  const pendingPermissions = unifiedDecisions.parentPermissions;
  const pendingQuestions = unifiedDecisions.parentQuestions;
  const subagentPermissions = unifiedDecisions.subagentPermissions;
  const hasPendingDecisions = unifiedDecisions.totalCount > 0;
  // A child approval yields the shelf while the parent can still be working.
  const isPlanForegroundRunning =
    isAgentRunning && !currentAgent?.is_awaiting_permission &&
    pendingPlanApproval === null &&
    pendingPermissions.length === 0 && pendingQuestions.length === 0;
  const sessionTurnDiffs = stageView?.session_turn_diffs ?? EMPTY_DIFF_FILES;
  const stageInsights = stageView?.insights ?? EMPTY_INSIGHTS;
  const planSteps = stageInsights.plan_steps ?? EMPTY_PLAN_STEPS;
  const firstStepSeq = planSteps[0]?.updated_seq;
  const sourceTurn = useMemo(
    () => planSourceTurn(stageTurns, firstStepSeq),
    [stageTurns, firstStepSeq],
  );

  const sessionSubagentMatcher = useMemo(
    () => buildSubagentNameMatcher(sessionSubagents),
    [sessionSubagents],
  );

  const handleOpenSubagent = useCallback(
    (sa: ResolvedSubagentItem) => openSubagent(selectedAgentId ?? undefined, sa),
    [selectedAgentId],
  );
  const runningBackgroundTasks = useMemo(
    () => stageInsights.background_tasks.filter((task) => task.status === "running"),
    [stageInsights.background_tasks],
  );
  const armedTimersCount = useOrbitSelector((s) =>
    selectedHostId && selectedAgentId
      ? selectArmedTimerCountForAgent(s.hostDetails[selectedHostId], selectedAgentId)
      : 0,
  );
  const hasActiveGoalForPlan = useOrbitSelector((s) => {
    if (!selectedHostId || !selectedAgentId) return false;
    const goal = selectActiveGoalForAgent(s.hostDetails[selectedHostId], selectedAgentId);
    return Boolean(goal && goal.status !== "paused");
  });
  const activeSubagentsCount = useMemo(
    () =>
      sessionSubagents.reduce(
        (acc, sa) => acc + (sa.status === "running" || sa.status === "awaiting_permission" ? 1 : 0),
        0,
      ),
    [sessionSubagents],
  );
  const planActivityMode = resolvePlanActivityMode({
    isForegroundRunning: isPlanForegroundRunning,
    hasPendingDecisions,
    isAwaitingPermission: Boolean(currentAgent?.is_awaiting_permission),
    hasBackgroundTasks: Boolean(currentAgent?.has_background_tasks),
    hasRunningSubagents: Boolean(currentAgent?.has_running_subagents),
    hasArmedTimers: Boolean(currentAgent?.has_armed_timers),
    activeSubagentsCount,
    runningBackgroundTasksCount: runningBackgroundTasks.length,
    armedTimersCount,
    hasActiveGoal: hasActiveGoalForPlan,
  });

  // Record live turn & per-thinking-block start/completion durations for the active session
  const currentAgentForegroundStartedAtMs = currentAgent?.foreground_started_at_ms ?? null;
  useEffect(() => {
    if (!selectedHostId || !selectedAgentId || !latestTurn) return;
    const now = Date.now();
    setTimingHistory((history) =>
      updateStageTimingHistory(
        history,
        selectedHostId,
        selectedAgentId,
        latestTurn,
        isLatestTurnActive,
        now,
        currentAgentForegroundStartedAtMs,
      ),
    );
  }, [selectedHostId, selectedAgentId, latestTurn, isLatestTurnActive, currentAgentForegroundStartedAtMs]);

  const isOverviewRequested = useOrbitSelector((s) =>
    canDockOverview ? s.overviewDesktopOpenPref : s.overviewPopoverOpen,
  );
  const [overviewHydratedOnce, setOverviewHydratedOnce] = useState(isOverviewRequested);
  useEffect(() => {
    if (isOverviewRequested && !overviewHydratedOnce) {
      setOverviewHydratedOnce(true);
    }
  }, [isOverviewRequested, overviewHydratedOnce]);

  const stagePushStyle = useMemo<CSSProperties>(
    () => ({
      transform: stageShiftPx !== 0 ? `translate3d(${stageShiftPx}px, 0, 0)` : undefined,
      transition: stageTransition,
      willChange: isAnimating ? "transform" : undefined,
    }),
    [stageShiftPx, stageTransition, isAnimating],
  );

  const promptFallback = t("stage.prompt");
  // Loaded prompt turns map seq -> virtualizer turnIndex for O(log N) scroll-sync binary search.
  // Cache prompt previews per user_prompt object reference and short-circuit when turn prompt
  // boundaries didn't change so 32ms streaming deltas never O(N) regex-scan 120 turns.
  const prevLoadedOutlineRef = useRef<{
    turns: StageTurnView[];
    fallback: string;
    anchors: OutlinePromptWithIndex[];
  }>({ turns: [], fallback: "", anchors: [] });
  const promptPreviewCacheRef = useRef(
    new WeakMap<object, { fallback: string; preview: string }>(),
  );
  const loadedOutlineAnchors = useMemo<OutlinePromptWithIndex[]>(() => {
    const prev = prevLoadedOutlineRef.current;
    if (prev.fallback === promptFallback && prev.turns.length === stageTurns.length) {
      let promptsUnchanged = true;
      for (let i = 0; i < stageTurns.length; i += 1) {
        const curT = stageTurns[i];
        const prevT = prev.turns[i];
        if (curT === prevT) continue;
        if (
          curT.anchor_seq !== prevT.anchor_seq ||
          curT.user_prompt !== prevT.user_prompt ||
          curT.is_compaction_command !== prevT.is_compaction_command
        ) {
          promptsUnchanged = false;
          break;
        }
      }
      if (promptsUnchanged) {
        prev.turns = stageTurns;
        return prev.anchors;
      }
    }

    const cache = promptPreviewCacheRef.current;
    const out: OutlinePromptWithIndex[] = [];
    for (let turnIndex = 0; turnIndex < stageTurns.length; turnIndex += 1) {
      const turn = stageTurns[turnIndex];
      if (turn.user_prompt?.item_type === "user_prompt" && !turn.is_compaction_command) {
        const promptItem = turn.user_prompt as Extract<TimelineItemView, { item_type: "user_prompt" }>;
        let cached = cache.get(promptItem);
        if (!cached || cached.fallback !== promptFallback) {
          const pres = extractUserPromptPresentation(promptItem);
          const summary =
            pres.cleanText || pres.badges.map((b) => b.label).join(" ") || promptFallback;
          cached = {
            fallback: promptFallback,
            preview: summary.replace(/\s+/g, " ").trim().slice(0, 110),
          };
          cache.set(promptItem, cached);
        }
        out.push({
          seq: turn.anchor_seq,
          turnIndex,
          preview: cached.preview,
        });
      }
    }
    const prevAnchors = prev.anchors;
    if (
      prevAnchors.length === out.length &&
      out.every(
        (item, i) =>
          item.seq === prevAnchors[i].seq &&
          item.turnIndex === prevAnchors[i].turnIndex &&
          item.preview === prevAnchors[i].preview,
      )
    ) {
      prevLoadedOutlineRef.current = { turns: stageTurns, fallback: promptFallback, anchors: prevAnchors };
      return prevAnchors;
    }
    prevLoadedOutlineRef.current = { turns: stageTurns, fallback: promptFallback, anchors: out };
    return out;
  }, [stageTurns, promptFallback]);

  // Prefer full-history outline anchors projected by Rust core (independent of tail-first pagination).
  // Fall back to or union with confirmed loaded turns so anchors never drop on legacy/partial snapshots.
  const coreOutlinePrompts = stageInsights.outline_prompts;
  const outlinePrompts = useMemo<readonly OutlinePromptItem[]>(
    () => resolveOutlinePrompts(coreOutlinePrompts, loadedOutlineAnchors, promptFallback),
    [coreOutlinePrompts, loadedOutlineAnchors, promptFallback],
  );

  const loadedOutlineAnchorsRef = useRef(loadedOutlineAnchors);
  loadedOutlineAnchorsRef.current = loadedOutlineAnchors;
  const stageTurnsRef = useRef(stageTurns);
  stageTurnsRef.current = stageTurns;
  const turnsCountRef = useRef(stageTurns.length);
  turnsCountRef.current = stageTurns.length;

  const effectiveCwdRef = useRef("");
  effectiveCwdRef.current = selectedCwd || currentAgent?.cwd || "";

  const handleRequestRewind = useCallback(
    (seq: number, promptText: string, promptBadges: readonly PromptBadge[] = []) => {
      const activeCwd = effectiveCwdRef.current;
      const affected = stageTurnsRef.current.filter((t) => t.anchor_seq >= seq);
      const byPath = new Map<string, RewindFileEntry>();

      const recordFile = (rawPath: string, additions: number, deletions: number) => {
        if (!isRevertibleWorkspaceFile(rawPath, activeCwd)) return;
        const displayPath = stripWorkspacePrefix(rawPath, activeCwd).replace(/^\.\//, "");
        if (!displayPath) return;
        const prev = byPath.get(displayPath);
        if (prev) {
          prev.additions += additions;
          prev.deletions += deletions;
        } else {
          const basename = displayPath.split("/").pop() || displayPath;
          byPath.set(displayPath, {
            displayPath,
            basename,
            additions,
            deletions,
          });
        }
      };

      for (const turn of affected) {
        for (const diff of turn.turn_diffs) {
          if (diff.path) recordFile(diff.path, diff.additions, diff.deletions);
        }
        for (const seg of turn.live_segments) {
          if (seg.kind !== "step_group") continue;
          for (const step of seg.items) {
            if (
              step.item_type === "tool_call" &&
              step.detail.kind === "file_edit" &&
              step.detail.path &&
              step.diff_files.length === 0
            ) {
              recordFile(step.detail.path, 0, 0);
            }
          }
        }
      }

      setRewindTarget({
        seq,
        promptText,
        promptBadges,
        affectedTurnsCount: Math.max(1, affected.length),
        editedFiles: Array.from(byPath.values()),
      });
    },
    [],
  );

  const openRewindForTurnAt = useCallback(
    (turnIndex: number) => {
      const turns = stageTurnsRef.current;
      if (turnIndex < 0 || turnIndex >= turns.length) return;
      const t = turns[turnIndex];
      if (!t) return;
      if (t.user_prompt?.item_type === "user_prompt") {
        const pres = extractUserPromptPresentation(t.user_prompt);
        handleRequestRewind(t.anchor_seq, pres.cleanText, pres.badges);
      } else {
        handleRequestRewind(t.anchor_seq, "", []);
      }
    },
    [handleRequestRewind],
  );

  useEffect(() => {
    const onOpenRewind = (e: Event) => {
      const detail = (e as CustomEvent<OpenStageRewindDialogDetail>).detail;
      if (!detail) return;
      if (detail.hostId !== selectedHostId || detail.agentId !== selectedAgentId) return;
      const turns = stageTurnsRef.current;
      if (turns.length === 0) return;
      const matchedIdx =
        detail.anchorSeq != null
          ? turns.findIndex((t) => t.anchor_seq === detail.anchorSeq)
          : turns.length - 1;
      openRewindForTurnAt(matchedIdx >= 0 ? matchedIdx : turns.length - 1);
    };
    window.addEventListener(OPEN_STAGE_REWIND_DIALOG_EVENT, onOpenRewind);
    return () => window.removeEventListener(OPEN_STAGE_REWIND_DIALOG_EVENT, onOpenRewind);
  }, [openRewindForTurnAt, selectedAgentId, selectedHostId]);

  const currentRewindTurnIdx = useMemo(() => {
    if (!rewindTarget) return -1;
    return stageTurns.findIndex((t) => t.anchor_seq === rewindTarget.seq);
  }, [rewindTarget, stageTurns]);

  const handleRequestFork = useCallback(
    (upToSeq: number | null, worktree: boolean) => {
      if (!selectedHostId || !selectedAgentId) return;
      void orbitActions.forkAgent({
        hostId: selectedHostId,
        sourceAgentId: selectedAgentId,
        upToSeq,
        worktree,
      });
    },
    [selectedHostId, selectedAgentId],
  );

  const canForkWorktree = useOrbitSelector((s) =>
    isAgentInGitRepo(
      selectedHostId,
      currentAgent,
      selectedHostId ? (s.hostDetails[selectedHostId] ?? null) : null,
      s.sidebarView,
    ),
  );

  const handleConfirmRewind = useCallback(
    async (restoreFiles: boolean, restorePaths?: string[] | null) => {
      if (!rewindTarget || !selectedHostId || !selectedAgentId || rewindSubmitting) return;
      setRewindSubmitting(true);
      try {
        const ok = await orbitActions.rewindAgent(
          selectedHostId,
          selectedAgentId,
          rewindTarget.seq,
          restoreFiles,
          rewindTarget.promptText,
          rewindTarget.promptBadges,
          restorePaths ?? null,
        );
        if (ok) {
          setRewindTarget(null);
        }
      } finally {
        setRewindSubmitting(false);
      }
    },
    [rewindTarget, selectedHostId, selectedAgentId, rewindSubmitting],
  );

  const handleConfirmRewindSync = useCallback(
    (restoreFiles: boolean, restorePaths?: string[] | null) => {
      void handleConfirmRewind(restoreFiles, restorePaths);
    },
    [handleConfirmRewind],
  );

  useEffect(() => {
    return () => {
      if (programmaticScrollTimerRef.current !== null) {
        window.clearTimeout(programmaticScrollTimerRef.current);
      }
      if (scrollRafRef.current !== null) {
        window.cancelAnimationFrame(scrollRafRef.current);
      }
      if (bottomSyncRafRef.current !== null) {
        window.cancelAnimationFrame(bottomSyncRafRef.current);
      }
    };
  }, []);

  const capturePrependPosition = useCallback((el: HTMLDivElement, scope: string) => {
    const virtualizer = virtualizerRef.current;
    const item = virtualizer?.getVirtualItemForOffset(el.scrollTop);
    const anchors = [];
    if (item && virtualizer) {
      // The oldest turn can merge with earlier events and get a different key.
      // In that case, its next surviving neighbor still gives a stable offset.
      for (const index of [item.index, item.index + 1]) {
        const row = rowsRef.current[index];
        const measurement = virtualizer.measurementsCache[index];
        if (row && measurement?.key === row.key) {
          anchors.push({ key: row.key, contentStart: getTurnContentStart(row, measurement.start) });
        }
      }
    }
    pendingTurnPrependRef.current = {
      scope,
      prevScrollTop: el.scrollTop,
      prevScrollHeight: el.scrollHeight,
      anchors,
    };
  }, []);

  const triggerLoadEarlierTurns = useCallback(
    () => {
      const hostId = activeHostIdRef.current;
      const agentId = activeAgentIdRef.current;
      const scope = activeSessionScopeRef.current;
      const curWindowStart = windowStartTurnIndexRef.current;
      const canLoadOlder = curWindowStart > 0 || hasOlderHistoryRef.current;
      if (!hostId || !agentId || !scope || !canLoadOlder || loadingEarlierTurnsRef.current ||
          restoringPrependRef.current || programmaticScrollRef.current || holdActiveRef.current ||
          hasPendingJumpForActiveRef.current) {
        return;
      }
      stickToBottomRef.current = false;
      if (scrollRef.current) {
        capturePrependPosition(scrollRef.current, scope);
      }

      loadingEarlierTurnsRef.current = true;
      setLoadingEarlierTurns(true);
      const reqId = (earlierLoadReqIdRef.current += 1);

      void orbitActions
        .loadEarlierStageTurns(hostId, agentId)
        .then((loadedCount) => {
          if (earlierLoadReqIdRef.current !== reqId) return;
          if (loadedCount === 0) {
            pendingTurnPrependRef.current = null;
          }
        })
        .catch(() => {
          if (earlierLoadReqIdRef.current !== reqId) return;
          pendingTurnPrependRef.current = null;
        })
        .finally(() => {
          if (earlierLoadReqIdRef.current === reqId) {
            loadingEarlierTurnsRef.current = false;
            setLoadingEarlierTurns(false);
          }
        });
    },
    [capturePrependPosition],
  );

  const snapScrollerToBottom = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    el.scrollTop = el.scrollHeight;
    lastObservedScrollTopRef.current = el.scrollTop;
  }, []);

  const canAutoFollow = useCallback((turnAppended = false) => {
    const now = performance.now();
    return stickToBottomRef.current && !programmaticScrollRef.current &&
      !loadingEarlierTurnsRef.current && !holdActiveRef.current && !restoringPrependRef.current &&
      (isLatestTurnActiveRef.current || now < sessionEntryLockUntilRef.current ||
       now < turnSettleUntilRef.current || turnAppended);
  }, []);

  const syncScrollMetrics = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    const currentTop = el.scrollTop;
    const prevTop = lastObservedScrollTopRef.current;
    lastObservedScrollTopRef.current = currentTop;

    const currentClientHeight = el.clientHeight;
    const prevClientHeight = lastObservedClientHeightRef.current || currentClientHeight;
    lastObservedClientHeightRef.current = currentClientHeight;

    const distanceFromBottom = Math.max(0, el.scrollHeight - currentTop - currentClientHeight);
    const hasTurns = turnsCountRef.current > 0;
    // Shrinking a bottom dock/shelf (ComposerPlanShelf, DecisionDock, Composer) grows
    // `clientHeight` and causes the browser to clamp `scrollTop` downward at the bottom;
    // never misinterpret that viewport clamp as a human upward scroll gesture.
    const clampedAtBottomByViewportGrow =
      currentClientHeight > prevClientHeight && distanceFromBottom <= 2;

    const programmatic = programmaticScrollRef.current;
    if (programmatic && distanceFromBottom < 8) {
      programmaticScrollRef.current = false;
      if (programmaticScrollTimerRef.current !== null) {
        window.clearTimeout(programmaticScrollTimerRef.current);
        programmaticScrollTimerRef.current = null;
      }
    }
    const rawState = computeStageScrollState({
      currentTop,
      previousTop: clampedAtBottomByViewportGrow ? currentTop : prevTop,
      distanceFromBottom,
      stickToBottom: stickToBottomRef.current,
      holdActive: holdActiveRef.current || restoringPrependRef.current || programmatic,
      isShellLayoutMoving: isShellLayoutMovingRef.current,
      hasTurns,
    });
    // If the session is idle (auto-follow inactive) and layout/virtualizer/dock growth pushed
    // the viewport past the jump threshold while stickToBottom remained true, detach so the
    // Scroll-to-latest button and bottom occlusion affordance surface reliably.
    const idleDiverged =
      rawState.stickToBottom &&
      hasTurns &&
      !programmatic &&
      !holdActiveRef.current &&
      !restoringPrependRef.current &&
      !isShellLayoutMovingRef.current &&
      distanceFromBottom > STAGE_JUMP_LATEST_THRESHOLD_PX &&
      !canAutoFollow();
    const state = idleDiverged
      ? computeStageScrollState({
          currentTop,
          previousTop: clampedAtBottomByViewportGrow ? currentTop : prevTop,
          distanceFromBottom,
          stickToBottom: false,
          holdActive: false,
          isShellLayoutMoving: false,
          hasTurns,
        })
      : rawState;
    stickToBottomRef.current = state.stickToBottom;

    if (
      loadingEarlierTurnsRef.current &&
      pendingTurnPrependRef.current &&
      pendingTurnPrependRef.current.scope === activeSessionScopeRef.current
    ) {
      capturePrependPosition(el, pendingTurnPrependRef.current.scope);
    }

    let nextActiveSeq = scrollUiStore.getSnapshot().activePromptSeq;
    const loadedAnchors = loadedOutlineAnchorsRef.current;
    if (isStageWideRef.current && loadedAnchors.length >= 1) {
      const now = performance.now();
      if (now - lastOutlineSyncAtRef.current >= 80) {
        lastOutlineSyncAtRef.current = now;
        const measurements = virtualizerRef.current?.measurementsCache;
        const anchorOffset = Math.max(0, currentTop + 96);
        if (measurements && measurements.length > 0) {
          let lo = 0;
          let hi = loadedAnchors.length - 1;
          let best = loadedAnchors[0].seq;
          while (lo <= hi) {
            const mid = (lo + hi) >> 1;
            const m = measurements[loadedAnchors[mid].turnIndex];
            const row = m && rowsRef.current[m.index];
            if (!row || row.key !== m.key || getTurnContentStart(row, m.start) <= anchorOffset) {
              best = loadedAnchors[mid].seq;
              lo = mid + 1;
            } else {
              hi = mid - 1;
            }
          }
          nextActiveSeq = best;
        }
      }
    }

    scrollUiStore.update({
      isOccludingText: !programmatic && state.isOccludingText,
      showJumpLatest: !programmatic && state.showJumpLatest,
      activePromptSeq: nextActiveSeq,
    });
  }, [canAutoFollow, scrollUiStore, capturePrependPosition]);

  const scheduleBottomSync = useCallback(() => {
    if (bottomSyncRafRef.current !== null) return;
    bottomSyncRafRef.current = window.requestAnimationFrame(() => {
      bottomSyncRafRef.current = null;
      if (canAutoFollow()) {
        snapScrollerToBottom();
      }
      syncScrollMetrics();
    });
  }, [canAutoFollow, snapScrollerToBottom, syncScrollMetrics]);

  const handleScroll = useCallback(() => {
    if (scrollRafRef.current !== null) return;
    scrollRafRef.current = window.requestAnimationFrame(() => {
      scrollRafRef.current = null;
      syncScrollMetrics();
      repaintFindHighlightsRef.current();
    });
  }, [syncScrollMetrics]);

  // Layout, streaming and anchor restoration also sync metrics. Only a scroll
  // entering the top region (or reaching the top) should request another page.
  const handleViewportScroll = useCallback(() => {
    const el = scrollRef.current;
    const prevTop = lastObservedScrollTopRef.current;
    if (el && el.scrollTop < STAGE_TOP_PAGINATE_THRESHOLD_PX &&
        (prevTop >= STAGE_TOP_PAGINATE_THRESHOLD_PX || (prevTop > 0 && el.scrollTop <= 0)) &&
        el.scrollHeight > el.clientHeight && el.clientHeight === lastObservedClientHeightRef.current) {
      triggerLoadEarlierTurns();
    }
    handleScroll();
  }, [handleScroll, triggerLoadEarlierTurns]);

  const { cancelHold, holdViewport } = useViewportTracking(
    scrollRef, stickToBottomRef, holdActiveRef, syncScrollMetrics, activeSessionScope,
  );
  const interruptFollow = useCallback(() => {
    outlineJumpReqIdRef.current += 1;
    setJumpingToOutlineSeq(null);
    cancelHold();
    virtualizerRef.current?.cancelScroll();
    sessionEntryLockUntilRef.current = 0;
    turnSettleUntilRef.current = 0;
    stickToBottomRef.current = false;
    if (programmaticScrollRef.current) {
      const el = scrollRef.current;
      el?.scrollTo({ top: el.scrollTop, behavior: "instant" });
      programmaticScrollRef.current = false;
    }
    if (programmaticScrollTimerRef.current !== null) {
      window.clearTimeout(programmaticScrollTimerRef.current);
      programmaticScrollTimerRef.current = null;
    }
  }, [cancelHold]);

  useEffect(() => {
    const el = scrollRef.current;
    if (!el) return;
    const onPassiveWheel = (e: WheelEvent) => {
      if (e.deltaY < 0) {
        interruptFollow();
        if (
          el.scrollTop < STAGE_TOP_PAGINATE_THRESHOLD_PX &&
          (windowStartTurnIndexRef.current > 0 || hasOlderHistoryRef.current)
        ) {
          triggerLoadEarlierTurns();
        }
      } else if (e.deltaY > 0) {
        cancelHold();
      }
    };
    const onPointerDown = (e: PointerEvent) => {
      if (e.target === el && e.clientX >= el.getBoundingClientRect().right - 20) interruptFollow();
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "ArrowUp" || e.key === "PageUp" || e.key === "Home") {
        interruptFollow();
        if (el.scrollTop < 1) triggerLoadEarlierTurns();
      }
    };
    el.addEventListener("wheel", onPassiveWheel, { passive: true });
    el.addEventListener("touchstart", interruptFollow, { passive: true });
    el.addEventListener("touchmove", interruptFollow, { passive: true });
    el.addEventListener("pointerdown", onPointerDown, { passive: true });
    el.addEventListener("keydown", onKeyDown);
    return () => {
      el.removeEventListener("wheel", onPassiveWheel);
      el.removeEventListener("touchstart", interruptFollow);
      el.removeEventListener("touchmove", interruptFollow);
      el.removeEventListener("pointerdown", onPointerDown);
      el.removeEventListener("keydown", onKeyDown);
    };
  }, [isDraft, selectedHostId, selectedAgentId, cancelHold, interruptFollow, triggerLoadEarlierTurns]);

  useLayoutEffect(() => {
    const contentEl = contentRef.current;
    const scrollerEl = scrollRef.current;
    if (!contentEl || !scrollerEl || typeof ResizeObserver === "undefined") return;

    let lastScrollHeight = scrollerEl.scrollHeight;
    let lastClientHeight = scrollerEl.clientHeight;
    let rafId: number | null = null;

    const ro = new ResizeObserver(() => {
      if (rafId !== null) return;
      rafId = window.requestAnimationFrame(() => {
        rafId = null;
        const sh = scrollerEl.scrollHeight;
        const ch = scrollerEl.clientHeight;
        const clientShrankBy = lastClientHeight - ch;
        const heightChanged = sh !== lastScrollHeight || ch !== lastClientHeight;
        lastScrollHeight = sh;
        lastClientHeight = ch;

        if (heightChanged) {
          if (canAutoFollow()) {
            snapScrollerToBottom();
            // Coalesce state sync onto the single scroll rAF instead of running both
            // `bottomSyncRafRef` and `scrollRafRef` on every streaming frame.
            handleScroll();
          } else if (
            clientShrankBy > 0.5 &&
            stickToBottomRef.current &&
            !programmaticScrollRef.current &&
            !holdActiveRef.current &&
            !restoringPrependRef.current
          ) {
            // Bottom dock/shelf grew (e.g. expanding ComposerPlanShelf or multi-line composer);
            // keep the bottom line visible right above it even when the session is idle.
            scrollerEl.scrollTop += clientShrankBy;
            lastObservedScrollTopRef.current = scrollerEl.scrollTop;
            handleScroll();
          } else {
            scheduleBottomSync();
          }
        } else {
          handleScroll();
        }
      });
    });
    ro.observe(contentEl);
    ro.observe(scrollerEl);
    return () => {
      if (rafId !== null) window.cancelAnimationFrame(rafId);
      ro.disconnect();
    };
  }, [
    isDraft,
    selectedHostId,
    selectedAgentId,
    canAutoFollow,
    snapScrollerToBottom,
    scheduleBottomSync,
    handleScroll,
  ]);

  const scrollToLatest = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    cancelHold();
    virtualizerRef.current?.cancelScroll();
    pendingTurnPrependRef.current = null;
    programmaticScrollRef.current = true;
    stickToBottomRef.current = true;
    scrollUiStore.update({ isOccludingText: false, showJumpLatest: false });

    if (programmaticScrollTimerRef.current !== null) {
      window.clearTimeout(programmaticScrollTimerRef.current);
    }
    programmaticScrollTimerRef.current = window.setTimeout(() => {
      programmaticScrollRef.current = false;
      programmaticScrollTimerRef.current = null;
      syncScrollMetrics();
    }, 800);

    el.scrollTo({ top: el.scrollHeight, behavior: "smooth" });
  }, [cancelHold, scrollUiStore, syncScrollMetrics]);

  const paginateUntilSeqLoaded = useCallback(
    async (
      hostId: string,
      agentId: string,
      scope: string,
      seq: number,
      isCancelled: () => boolean,
    ): Promise<{ index: number; exact: boolean }> => {
      for (let attempt = 0; attempt < 30; attempt += 1) {
        if (isCancelled() || activeSessionScopeRef.current !== scope) {
          return { index: -1, exact: false };
        }
        const match = findTurnIndexForSeq(stageTurnsRef.current, seq);
        if (match.exact && match.index >= 0) {
          return match;
        }
        if (windowStartTurnIndexRef.current <= 0 && !hasOlderHistoryRef.current) {
          return match;
        }
        const loadedCount = await orbitActions.loadEarlierStageTurns(hostId, agentId, 0);
        if (isCancelled() || activeSessionScopeRef.current !== scope) {
          return { index: -1, exact: false };
        }
        if (loadedCount === 0) break;
        // Wait one frame for React & virtualizer rows to settle before re-checking `stageTurnsRef`.
        await new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));
      }
      if (isCancelled() || activeSessionScopeRef.current !== scope) {
        return { index: -1, exact: false };
      }
      return findTurnIndexForSeq(stageTurnsRef.current, seq);
    },
    [],
  );

  const jumpToPromptSeq = useCallback(
    (seq: number) => {
      const markProgrammaticJump = () => {
        programmaticScrollRef.current = true;
        if (programmaticScrollTimerRef.current !== null) {
          window.clearTimeout(programmaticScrollTimerRef.current);
        }
        programmaticScrollTimerRef.current = window.setTimeout(() => {
          programmaticScrollTimerRef.current = null;
          programmaticScrollRef.current = false;
        }, 700);
      };

      const loaded = loadedOutlineAnchorsRef.current.find((p) => p.seq === seq);
      if (loaded) {
        interruptFollow();
        markProgrammaticJump();
        scrollUiStore.update({ activePromptSeq: seq });
        jumpToTurnRef.current?.({ index: loaded.turnIndex, align: "start", behavior: "smooth" });
        return;
      }

      const hostId = activeHostIdRef.current;
      const agentId = activeAgentIdRef.current;
      const scope = activeSessionScopeRef.current;
      if (!hostId || !agentId || !scope) return;

      interruptFollow();
      scrollUiStore.update({ activePromptSeq: seq });
      const reqId = (outlineJumpReqIdRef.current += 1);
      setJumpingToOutlineSeq(seq);

      void (async () => {
        try {
          const finalMatch = await paginateUntilSeqLoaded(
            hostId,
            agentId,
            scope,
            seq,
            () => outlineJumpReqIdRef.current !== reqId,
          );
          if (outlineJumpReqIdRef.current !== reqId || activeSessionScopeRef.current !== scope) {
            return;
          }
          if (finalMatch.index >= 0) {
            const idx = finalMatch.index;
            markProgrammaticJump();
            jumpToTurnRef.current?.({ index: idx, align: "start", behavior: "auto" });
            window.requestAnimationFrame(() => {
              if (outlineJumpReqIdRef.current !== reqId) return;
              markProgrammaticJump();
              jumpToTurnRef.current?.({ index: idx, align: "start", behavior: "auto" });
              syncScrollMetrics();
            });
          }
        } finally {
          if (outlineJumpReqIdRef.current === reqId) {
            setJumpingToOutlineSeq(null);
          }
        }
      })();
    },
    [interruptFollow, paginateUntilSeqLoaded, scrollUiStore, syncScrollMetrics],
  );

  const stageFind = useStageFind({
    selectedHostId,
    selectedAgentId,
    activeSessionScope,
    isDraft,
    stageFindFocusNonce,
    stageTurns,
    oldestLoadedSeq: oldestSeq,
    windowStartTurnIndex,
    hasOlderHistory,
    stageContainerRef,
    scrollRef,
    contentRef,
    jumpToTurnRef,
    activeSessionScopeRef,
    interruptFollow,
    syncScrollMetrics,
    paginateUntilSeqLoaded,
  });
  repaintFindHighlightsRef.current = stageFind.repaintHighlights;
  const resetStageFindRef = useRef(stageFind.resetForSessionChange);
  resetStageFindRef.current = stageFind.resetForSessionChange;

  const hasPendingJumpForActive = Boolean(
    pendingJumpTarget &&
      selectedHostId &&
      selectedAgentId &&
      pendingJumpTarget.hostId === selectedHostId &&
      pendingJumpTarget.agentId === selectedAgentId,
  );
  const hasPendingJumpForActiveRef = useRef(hasPendingJumpForActive);
  hasPendingJumpForActiveRef.current = hasPendingJumpForActive;

  useLayoutEffect(() => {
    earlierLoadReqIdRef.current += 1;
    outlineJumpReqIdRef.current += 1;
    pendingJumpPaginateReqIdRef.current += 1;
    setJumpingToOutlineSeq(null);
    resetStageFindRef.current();
    loadingEarlierTurnsRef.current = false;
    setLoadingEarlierTurns(false);
    pendingTurnPrependRef.current = null;
    jumpEarlierAttemptedNonceRef.current = null;
    lastObservedClientHeightRef.current = scrollRef.current?.clientHeight ?? 0;
    prevWindowStartRef.current = {
      scope: activeSessionScope,
      windowStart: windowStartTurnIndexRef.current,
      firstTurnKey: firstTurnKeyRef.current,
      turnCount: turnsLengthRef.current,
      oldestSeq: oldestSeqRef.current,
    };

    if (!activeSessionScope) {
      prevTurnsCountRef.current = 0;
      return;
    }
    if (programmaticScrollTimerRef.current !== null) {
      window.clearTimeout(programmaticScrollTimerRef.current);
      programmaticScrollTimerRef.current = null;
    }
    if (jumpRafRef.current.raf1 !== null) {
      window.cancelAnimationFrame(jumpRafRef.current.raf1);
      jumpRafRef.current.raf1 = null;
    }
    if (jumpRafRef.current.raf2 !== null) {
      window.cancelAnimationFrame(jumpRafRef.current.raf2);
      jumpRafRef.current.raf2 = null;
    }
    if (jumpFallbackTimerRef.current !== null) {
      window.clearTimeout(jumpFallbackTimerRef.current);
      jumpFallbackTimerRef.current = null;
    }
    setJumpFallbackNonce(null);
    programmaticScrollRef.current = false;
    cancelHold();
    turnSettleUntilRef.current = 0;
    const isTargetedJump = hasPendingJumpForActiveRef.current;
    if (!isTargetedJump) {
      if (highlightTimerRef.current !== null) {
        window.clearTimeout(highlightTimerRef.current);
        highlightTimerRef.current = null;
      }
      setHighlightedTurnKey(null);
    }
    stickToBottomRef.current = !isTargetedJump;
    sessionEntryLockUntilRef.current = isTargetedJump ? 0 : performance.now() + 200;
    lastObservedScrollTopRef.current = 0;
    prevTurnsCountRef.current = turnsCountRef.current;
    scrollUiStore.update({
      isOccludingText: false,
      showJumpLatest: false,
      activePromptSeq: null,
    });
    setRewindTarget(null);

    if (isTargetedJump) {
      return;
    }

    const anchorToBottom = () => {
      if (!canAutoFollow()) return;
      if (turnsCountRef.current > 0) {
        virtualizerRef.current?.scrollToIndex(turnsCountRef.current - 1, { align: "end" });
      }
      snapScrollerToBottom();
    };

    anchorToBottom();
    scheduleBottomSync();

    let raf2: number | null = null;
    const raf1 = window.requestAnimationFrame(() => {
      anchorToBottom();
      raf2 = window.requestAnimationFrame(() => {
        anchorToBottom();
        syncScrollMetrics();
      });
    });
    return () => {
      window.cancelAnimationFrame(raf1);
      if (raf2 !== null) window.cancelAnimationFrame(raf2);
    };
  }, [
    activeSessionScope,
    sessionScrollNonce,
    cancelHold,
    canAutoFollow,
    scrollUiStore,
    snapScrollerToBottom,
    scheduleBottomSync,
    syncScrollMetrics,
  ]);

  // Zero-jump scroll anchoring right after prepending earlier historical turns above the viewport
  useLayoutEffect(() => {
    const prev = prevWindowStartRef.current;
    prevWindowStartRef.current = {
      scope: activeSessionScope,
      windowStart: windowStartTurnIndex,
      firstTurnKey,
      turnCount: stageTurns.length,
      oldestSeq,
    };
    const wirePrepended =
      firstTurnKey !== null &&
      prev.firstTurnKey !== null &&
      firstTurnKey !== prev.firstTurnKey &&
      (stageTurns.length > prev.turnCount || (oldestSeq > 0 && oldestSeq < prev.oldestSeq));
    if (
      !activeSessionScope ||
      prev.scope !== activeSessionScope ||
      (windowStartTurnIndex >= prev.windowStart && !wirePrepended)
    ) {
      return;
    }
    const snap = pendingTurnPrependRef.current;
    pendingTurnPrependRef.current = null;
    const el = scrollRef.current;
    if (!snap || snap.scope !== activeSessionScope || !el) return;
    if (hasPendingJumpForActiveRef.current) return;

    // Anchor to the same turn's content, including its new top gap if it used
    // to be first. Streaming or expanding content below it must not move it.
    let restoredTop = computePrependRestoredScrollTop(snap.prevScrollTop, snap.prevScrollHeight, el.scrollHeight);
    for (const anchor of snap.anchors) {
      const index = rowsRef.current.findIndex((row) => row.key === anchor.key);
      const item = virtualizerRef.current?.measurementsCache[index];
      if (item?.key === anchor.key) {
        const contentStart = getTurnContentStart(rowsRef.current[index], item.start);
        restoredTop = Math.max(0, snap.prevScrollTop + contentStart - anchor.contentStart);
        break;
      }
    }
    if (restoredTop !== el.scrollTop) {
      restoringPrependRef.current = true;
      el.scrollTop = restoredTop;
      lastObservedScrollTopRef.current = el.scrollTop;
      const raf = window.requestAnimationFrame(() => {
        restoringPrependRef.current = false;
        syncScrollMetrics();
      });
      return () => {
        window.cancelAnimationFrame(raf);
        restoringPrependRef.current = false;
      };
    }
  }, [activeSessionScope, windowStartTurnIndex, firstTurnKey, stageTurns.length, oldestSeq, syncScrollMetrics]);

  useEffect(() => {
    if (!activeSessionScope || !pendingJumpTarget) return;
    if (
      pendingJumpTarget.hostId !== selectedHostId ||
      pendingJumpTarget.agentId !== selectedAgentId
    ) {
      return;
    }
    if (stageTurns.length === 0) return;

    const firstLoadedAnchorSeq = stageTurns[0]?.anchor_seq ?? 0;
    if ((windowStartTurnIndex > 0 || hasOlderHistory) && pendingJumpTarget.seq < firstLoadedAnchorSeq) {
      if (loadingEarlierTurns) {
        return;
      }
      if (jumpEarlierAttemptedNonceRef.current !== pendingJumpTarget.nonce) {
        stickToBottomRef.current = false;
        sessionEntryLockUntilRef.current = 0;
        jumpEarlierAttemptedNonceRef.current = pendingJumpTarget.nonce;
        const reqId = (pendingJumpPaginateReqIdRef.current += 1);
        const targetSeq = pendingJumpTarget.seq;
        const hostId = selectedHostId;
        const agentId = selectedAgentId;
        const scope = activeSessionScope;
        void (async () => {
          setLoadingEarlierTurns(true);
          try {
            await paginateUntilSeqLoaded(
              hostId,
              agentId,
              scope,
              targetSeq,
              () => pendingJumpPaginateReqIdRef.current !== reqId,
            );
          } finally {
            if (pendingJumpPaginateReqIdRef.current === reqId) {
              setLoadingEarlierTurns(false);
            }
          }
        })();
        return;
      }
    }

    const match = findTurnIndexForSeq(stageTurns, pendingJumpTarget.seq);
    if (match.index < 0) return;
    const jumpNonce = pendingJumpTarget.nonce;
    const stageLatestSeq = stageView?.latest_seq ?? 0;

    if (!match.exact && stageLatestSeq < pendingJumpTarget.seq && jumpFallbackNonce !== jumpNonce) {
      stickToBottomRef.current = false;
      sessionEntryLockUntilRef.current = 0;
      if (jumpFallbackTimerRef.current === null) {
        jumpFallbackTimerRef.current = window.setTimeout(() => {
          jumpFallbackTimerRef.current = null;
          setJumpFallbackNonce(jumpNonce);
        }, 1500);
      }
      return;
    }

    if (jumpFallbackTimerRef.current !== null) {
      window.clearTimeout(jumpFallbackTimerRef.current);
      jumpFallbackTimerRef.current = null;
    }

    cancelHold();
    const turnIdx = match.index;
    const targetTurn = stageTurns[turnIdx];

    stickToBottomRef.current = false;
    sessionEntryLockUntilRef.current = 0;
    programmaticScrollRef.current = true;
    if (programmaticScrollTimerRef.current !== null) {
      window.clearTimeout(programmaticScrollTimerRef.current);
    }
    programmaticScrollTimerRef.current = window.setTimeout(() => {
      programmaticScrollRef.current = false;
      programmaticScrollTimerRef.current = null;
      syncScrollMetrics();
    }, 250);

    const performJump = () => {
      jumpToTurnRef.current?.({
        index: turnIdx,
        align: "center",
        behavior: "auto",
      });
    };

    if (jumpRafRef.current.raf1 !== null) {
      window.cancelAnimationFrame(jumpRafRef.current.raf1);
      jumpRafRef.current.raf1 = null;
    }
    if (jumpRafRef.current.raf2 !== null) {
      window.cancelAnimationFrame(jumpRafRef.current.raf2);
      jumpRafRef.current.raf2 = null;
    }

    performJump();
    jumpRafRef.current.raf1 = window.requestAnimationFrame(() => {
      jumpRafRef.current.raf1 = null;
      performJump();
      jumpRafRef.current.raf2 = window.requestAnimationFrame(() => {
        jumpRafRef.current.raf2 = null;
        performJump();
        syncScrollMetrics();
      });
    });

    setHighlightedTurnKey(targetTurn.key);
    if (highlightTimerRef.current !== null) {
      window.clearTimeout(highlightTimerRef.current);
    }
    highlightTimerRef.current = window.setTimeout(() => {
      setHighlightedTurnKey((cur) => (cur === targetTurn.key ? null : cur));
      highlightTimerRef.current = null;
    }, 1800);

    orbitActions.clearPendingJumpTarget(jumpNonce);
  }, [
    activeSessionScope,
    selectedHostId,
    selectedAgentId,
    pendingJumpTarget,
    stageTurns,
    windowStartTurnIndex,
    hasOlderHistory,
    loadingEarlierTurns,
    stageView?.latest_seq,
    jumpFallbackNonce,
    cancelHold,
    syncScrollMetrics,
    paginateUntilSeqLoaded,
  ]);

  useEffect(() => {
    return () => {
      if (highlightTimerRef.current !== null) {
        window.clearTimeout(highlightTimerRef.current);
      }
      if (jumpFallbackTimerRef.current !== null) {
        window.clearTimeout(jumpFallbackTimerRef.current);
      }
      if (jumpRafRef.current.raf1 !== null) {
        window.cancelAnimationFrame(jumpRafRef.current.raf1);
      }
      if (jumpRafRef.current.raf2 !== null) {
        window.cancelAnimationFrame(jumpRafRef.current.raf2);
      }
    };
  }, []);

  useLayoutEffect(() => {
    if (!activeSessionScope) return;
    const prevCount = prevTurnsCountRef.current;
    prevTurnsCountRef.current = stageTurns.length;

    const appended = stageTurns.length > prevCount && latestTurn?.key !== previousLatestKeyRef.current;
    previousLatestKeyRef.current = latestTurn?.key;
    if (prevCount === 0 && appended && canAutoFollow(true)) {
      sessionEntryLockUntilRef.current = performance.now() + 600;
      virtualizerRef.current?.scrollToIndex(stageTurns.length - 1, { align: "end" });
    }
    if (canAutoFollow(appended)) snapScrollerToBottom();
    scheduleBottomSync();
  }, [
    activeSessionScope,
    stageView?.latest_seq,
    latestTurn?.key,
    stageTurns.length,
    isLatestTurnActive,
    canAutoFollow,
    snapScrollerToBottom,
    scheduleBottomSync,
  ]);

  const scrollViewportStyle = useMemo<CSSProperties>(
    () => ({
      paddingRight: `${24 + overviewReservePx}px`,
      transition: overviewReserveTransition,
    }),
    [overviewReservePx, overviewReserveTransition],
  );

  const { isDraggingFiles: isStageDraggingFiles, dropHandlers: stageFileDropHandlers } =
    useFileDrop({
      disabled: !selectedHostId || isDraft || !selectedAgentId,
      onDropFiles: (files) => stageDroppedComposerFiles(files, stageContainerRef.current),
    });

  if (!selectedHostId) {
    if (!fleetHydrated) {
      return <StageHydratingFallback bootstrapError={bootstrapError} />;
    }
    if (!isTauriRuntime()) {
      return (
        <div className="text-muted-foreground flex flex-1 items-center justify-center text-[13px]">
          {t("stage.selectHost")}
        </div>
      );
    }
    const isStartingLocal =
      !localBootstrapOptedOut &&
      (localBootstrapStage === "installing_runtime" ||
        localBootstrapStage === "starting_daemon" ||
        localBootstrapStage === "connecting" ||
        localBootstrapStage === "idle");
    if (isStartingLocal) {
      const label =
        localBootstrapStage === "installing_runtime"
          ? t("onboarding.localInstalling")
          : localBootstrapStage === "connecting"
            ? t("onboarding.localConnecting")
            : t("onboarding.localStarting");
      return (
        <div className="text-muted-foreground flex flex-1 flex-col items-center justify-center gap-3 px-6 text-center text-[13px]">
          <OrbitSpinner size={18} />
          <span>{label}</span>
        </div>
      );
    }
    return (
      <div className="flex flex-1 flex-col items-center justify-center gap-4 px-6 text-center">
        <div className="bg-surface-recessed border-border-subtle text-ink-secondary inline-flex size-10 items-center justify-center rounded-xl border">
          <Laptop className="size-4.5 stroke-[1.75]" />
        </div>
        <div className="max-w-[380px] space-y-1">
          <div className="text-ink-primary text-[14px] font-medium">
            {localBootstrapStage === "failed"
              ? t("onboarding.localFailed")
              : t("onboarding.localOptedOut")}
          </div>
          {localBootstrapError && (
            <div className="text-signal-danger text-[12px]">{localBootstrapError}</div>
          )}
        </div>
        <div className="flex flex-wrap items-center justify-center gap-2">
          <Button
            type="button"
            size="sm"
            onClick={() => {
              void orbitIpc.retryLocalBootstrap();
            }}
          >
            <RefreshCw className="size-3.5" />
            <span>
              {localBootstrapOptedOut
                ? t("onboarding.connectThisMachine")
                : t("onboarding.retryLocal")}
            </span>
          </Button>
          <Button
            type="button"
            size="sm"
            variant="outline"
            onClick={() => orbitActions.openSettings("add_host")}
          >
            <Plus className="size-3.5" />
            <span>{t("onboarding.addRemoteHost")}</span>
          </Button>
        </div>
      </div>
    );
  }

  if (isDraft || !selectedAgentId) {
    mountedBaselineRef.current = { agentId: null, maxSeq: 0 };
    return (
      <ScrollArea
        className="min-h-0 flex-1"
        viewportClassName="[&>div]:h-full"
        style={
          stageMaxContentWidthPx
            ? ({ "--orbit-stage-max-w": `${stageMaxContentWidthPx}px` } as CSSProperties)
            : undefined
        }
      >
        <div className="h-full w-full" style={stagePushStyle}>
          <NewSessionLaunchpad />
        </div>
      </ScrollArea>
    );
  }

  if (mountedBaselineRef.current.agentId !== selectedAgentId) {
    const isFreshFirstTurn = stageTurns.length === 1 && isLatestTurnActive;
    mountedBaselineRef.current = {
      agentId: selectedAgentId,
      maxSeq: isFreshFirstTurn
        ? 0
        : (stageView?.latest_seq ?? Number.MAX_SAFE_INTEGER),
    };
  } else if (
    stageView &&
    stageView.latest_seq < mountedBaselineRef.current.maxSeq
  ) {
    mountedBaselineRef.current = {
      agentId: selectedAgentId,
      maxSeq: stageView.latest_seq,
    };
  }
  const baselineMaxSeq = mountedBaselineRef.current.maxSeq;

  const effectiveCwd = selectedCwd || currentAgent?.cwd || "";

  const effectiveHighlightedTurnKey = stageFind.activeTurnKey ?? highlightedTurnKey;

  return (
    <div
      ref={stageContainerRef}
      {...stageFileDropHandlers}
      data-orbit-stage="true"
      tabIndex={-1}
      style={
        stageMaxContentWidthPx
          ? ({ "--orbit-stage-max-w": `${stageMaxContentWidthPx}px` } as CSSProperties)
          : undefined
      }
      className="relative flex min-h-0 flex-1 flex-col overflow-hidden outline-none"
    >
      {/* Peripheral Megathread Outline Rail (clean left gutter >= 800px / < 776px) */}
      {outlinePrompts.length >= 1 && (
        <StageOutlineRailBridge
          visible={isStageWide}
          offsetPx={outlineOffsetPx}
          offsetTransition={outlineTransition}
          isAnimating={isAnimating}
          scrollUiStore={scrollUiStore}
          prompts={outlinePrompts}
          jumpingToSeq={jumpingToOutlineSeq}
          onJumpToSeq={jumpToPromptSeq}
        />
      )}

      {/* Subtle 1-line provenance chip when viewing a forked conversation */}
      {selectedHostId && currentAgent?.forked_from_agent_id && (
        <div
          style={{
            paddingRight: `${24 + overviewReservePx}px`,
            transition: overviewReserveTransition,
          }}
          className="shrink-0 pl-[24px]"
        >
          <div style={stagePushStyle}>
            <ForkedFromBanner hostId={selectedHostId} agent={currentAgent} />
          </div>
        </div>
      )}

      {/* Dismissible 1-line "While you were away" summary when viewing Personal Agent */}
      {isPersonalAgentSession && selectedHostId && selectedAgentId && (
        <Suspense fallback={null}>
          <LazyPersonalAgentStageAwayBanner
            hostId={selectedHostId}
            agentId={selectedAgentId}
            overviewReservePx={overviewReservePx}
            overviewReserveTransition={overviewReserveTransition}
            stagePushStyle={stagePushStyle}
          />
        </Suspense>
      )}

      {/* 1. Unified Scrollable Conversation Viewport + Floating Overlays */}
      <div className="relative flex min-h-0 flex-1 flex-col overflow-hidden">
        {stageFind.open && (
          <Suspense fallback={null}>
            <LazyStageFindBar
              open={stageFind.open}
              focusNonce={stageFindFocusNonce}
              query={stageFind.query}
              onQueryChange={stageFind.onQueryChange}
              activeIndex={stageFind.activeIndex}
              totalMatches={stageFind.totalMatches}
              hasUnloadedMatches={stageFind.hasUnloadedMatches}
              isActiveMatchUnloaded={stageFind.isActiveMatchUnloaded}
              isRemoteSearching={stageFind.isRemoteSearching}
              isPaginatingJump={stageFind.isPaginatingJump}
              overviewReservePx={overviewReservePx}
              overviewReserveTransition={overviewReserveTransition}
              onStep={stageFind.onStep}
              onClose={stageFind.onClose}
            />
          </Suspense>
        )}

        {loadingEarlierTurns && (
          <div
            style={{
              paddingRight: `${overviewReservePx}px`,
              transition: overviewReserveTransition,
            }}
            className="pointer-events-none absolute top-2.5 right-0 left-0 z-10 flex justify-center"
          >
            <div
              style={stagePushStyle}
              className="border-border/70 bg-elevated/90 text-muted-foreground inline-flex h-[24px] items-center justify-center rounded-full border px-2.5 shadow-xs backdrop-blur-sm"
            >
              <OrbitSpinner size={12} className="text-foreground/70" />
            </div>
          </div>
        )}

        <ScrollArea
          className="min-h-0 flex-1"
          viewportRef={scrollRef}
          onViewportScroll={handleViewportScroll}
          viewportStyle={scrollViewportStyle}
          onViewportTransitionEnd={onStageTransitionEnd}
          viewportClassName="pt-6 pb-[24px] pl-[24px] [overflow-anchor:none]"
          contentClassName={stageTurns.length === 0 ? "flex min-h-full flex-col" : undefined}
        >
          <div
            key={`${selectedAgentId ?? ""}:${stageTransitionNonce}`}
            ref={contentRef}
            onTransitionEnd={onStageTransitionEnd}
            style={stagePushStyle}
            className={cn(
              "mx-auto w-full min-w-0 max-w-[var(--orbit-stage-max-w,740px)]",
              stageTransitionDirection === "next"
                ? "orbit-stage-flip-next"
                : stageTransitionDirection === "prev"
                  ? "orbit-stage-flip-prev"
                  : undefined,
              stageTurns.length === 0 && "flex flex-1 flex-col",
            )}
          >
            {stageTurns.length === 0 &&
              wasSessionRewound &&
              stageView !== null &&
              (stageView.agent?.latest_seq ?? 0) === 0 &&
              !isAgentRunning && (() => {
                const rawDir = (effectiveCwd || "").trim();
                const cleanDir = /^[A-Za-z]:[\\/]*$/.test(rawDir)
                  ? `${rawDir[0].toUpperCase()}:/`
                  : rawDir.replace(/[\\/]+$/, "");
                const folderLabel =
                  cleanDir && cleanDir !== "~" ? cleanDir.split(/[\\/]/).pop() || cleanDir : null;
                const wsBranch = currentWorkspaceBranch;
                return (
                  <div className="flex flex-1 flex-col items-center justify-center pb-12 text-center select-none">
                    <div className="bg-foreground/[0.035] text-muted-foreground/70 mb-3 flex size-9 items-center justify-center rounded-full ring-1 ring-inset ring-black/[0.06] dark:bg-white/[0.045] dark:ring-white/[0.08]">
                      <RotateCcw className="size-4 stroke-[1.7]" />
                    </div>
                    <p className="text-foreground/85 text-[13px] font-medium tracking-[-0.012em]">
                      {t("stage.backToStart")}
                    </p>
                    {(folderLabel || wsBranch) && (
                      <div className="text-muted-foreground/70 mt-1 flex items-center justify-center gap-1.5 text-[11px]">
                        {folderLabel && <span className="max-w-[220px] truncate">{folderLabel}</span>}
                        {folderLabel && wsBranch && <span className="opacity-45">·</span>}
                        {wsBranch && (
                          <span className="inline-flex max-w-[180px] items-center gap-1 truncate font-mono text-[11px]">
                            <GitBranch className="size-3 shrink-0 opacity-75" />
                            <span className="truncate">{wsBranch}</span>
                          </span>
                        )}
                      </div>
                    )}
                  </div>
                );
              })()}

            {stageTurns.length > 0 && (
              <>
                <VirtualizedTurnList
                  key={activeSessionScope ?? selectedAgentId}
                  selectedHostId={selectedHostId}
                  selectedAgentId={selectedAgentId}
                  stageTurns={stageTurns}
                  hasPlanSteps={planSteps.length > 0}
                  rows={turnRows}
                  jumpToTurnRef={jumpToTurnRef}
                  highlightedTurnKey={effectiveHighlightedTurnKey}
                  hasPendingJump={hasPendingJumpForActive}
                  isLatestTurnActive={isLatestTurnActive}
                  agentStatusLabel={isLatestTurnActive ? (currentAgent?.status_label ?? null) : null}
                  hasLiveBackgroundTasks={runningBackgroundTasks.length > 0}
                  baselineMaxSeq={baselineMaxSeq}
                  isNetworkOffline={isNetworkOffline}
                  autoFoldCompleted={coalesceExploration}
                  stepDisplayMode={stepDisplayMode}
                  effectiveCwd={effectiveCwd}
                  stageMaxContentWidthPx={stageMaxContentWidthPx}
                  hostArtifacts={stableHostArtifacts}
                  timingHistory={timingHistory}
                  scrollRef={scrollRef}
                  stickToBottomRef={stickToBottomRef}
                  holdActiveRef={holdActiveRef}
                  virtualizerRef={virtualizerRef}
                  holdViewport={holdViewport}
                  onRequestRewind={handleRequestRewind}
                  onRequestFork={handleRequestFork}
                  canForkWorktree={canForkWorktree}
                  onPreviewImage={setImagePreviewTarget}
                  sessionSubagents={sessionSubagents}
                  isPersonalAgentSession={isPersonalAgentSession}
                  sessionSubagentMatcher={sessionSubagentMatcher}
                  onOpenSubagent={handleOpenSubagent}
                />

                <StreamStageActivityWave
                  hostId={selectedHostId}
                  agentId={selectedAgentId}
                  sessionSubagents={sessionSubagents}
                  runningBackgroundTasks={runningBackgroundTasks}
                  isForegroundRunning={isLatestTurnActive}
                />
              </>
            )}
          </div>
        </ScrollArea>

        <StageBottomViewportOverlay
          scrollUiStore={scrollUiStore}
          stagePushStyle={stagePushStyle}
          overviewReservePx={overviewReservePx}
          overviewReserveTransition={overviewReserveTransition}
          onJumpLatest={scrollToLatest}
          isGenerating={isLatestTurnActive}
        />
      </div>

      {/* DecisionDock, session plan, then the composer's queue and input. */}
      <div className="bg-surface-base relative z-20 shrink-0">
        <div
          style={{
            paddingRight: `${overviewReservePx}px`,
            transition: overviewReserveTransition,
          }}
        >
          <div style={stagePushStyle}>
            <StageFailoverDock
              hostId={selectedHostId}
              agentId={selectedAgentId}
              provider={currentAgent?.provider}
            />
            {pendingPlanApproval && (
              <Suspense fallback={null}>
                <LazyPlanReviewCard
                  hostId={selectedHostId}
                  agentId={selectedAgentId}
                  cwd={effectiveCwd}
                  plan={pendingPlanApproval}
                />
              </Suspense>
            )}
            {hasPendingDecisions && (
              <Suspense fallback={null}>
                <LazyDecisionDock
                  hostId={selectedHostId}
                  agentId={selectedAgentId}
                  cwd={effectiveCwd}
                  permissions={pendingPermissions}
                  questions={pendingQuestions}
                  subagentPermissions={subagentPermissions}
                />
              </Suspense>
            )}
            {stageView && (
              <ComposerGoalShelf
                hostId={selectedHostId}
                agentId={selectedAgentId}
                latestTurnAnchorSeq={latestTurn?.anchor_seq ?? null}
                hasPendingDecisions={hasPendingDecisions}
              />
            )}
            {stageView && (
              <ComposerPlanShelf
                hostId={selectedHostId}
                agentId={selectedAgentId}
                planSteps={planSteps}
                sourceTurn={sourceTurn}
                latestTurnAnchorSeq={latestTurn?.anchor_seq ?? null}
                activityMode={planActivityMode}
                hasPendingDecisions={hasPendingDecisions}
              />
            )}
            <StageDockedComposer
              scrollUiStore={scrollUiStore}
              hasPendingDecisions={hasPendingDecisions}
              stageDraggingFiles={isStageDraggingFiles}
            />
          </div>
        </div>
      </div>

      {/* 3. Top-Right Viewport-Anchored Rail (Personal Agent Briefing Rail vs Session Overview HUD) */}
      {(overviewHydratedOnce || isOverviewRequested) &&
        (isPersonalAgentSession ? (
          <Suspense fallback={null}>
            <LazyPersonalAgentBriefingRail
              canDock={canDockOverview}
              hostId={selectedHostId}
              agentId={selectedAgentId}
              stageContainerRef={stageContainerRef}
            />
          </Suspense>
        ) : (
          <Suspense fallback={null}>
            <LazyStageOverviewPanel
              canDock={canDockOverview}
              hostId={selectedHostId}
              agentId={selectedAgentId}
              cwd={effectiveCwd}
              insights={stageInsights}
              sessionTurnDiffs={sessionTurnDiffs}
              currentAgent={currentAgent}
              stageContainerRef={stageContainerRef}
            />
          </Suspense>
        ))}

      {rewindTarget !== null && (
        <Suspense fallback={null}>
          <LazyRewindTurnDialog
            hostId={selectedHostId}
            agentId={selectedAgentId}
            target={rewindTarget}
            isAgentRunning={isAgentRunning}
            submitting={rewindSubmitting}
            canStepPrevTurn={currentRewindTurnIdx > 0}
            canStepNextTurn={
              currentRewindTurnIdx >= 0 && currentRewindTurnIdx + 1 < stageTurns.length
            }
            onStepTurn={(delta) => {
              if (currentRewindTurnIdx >= 0) {
                openRewindForTurnAt(currentRewindTurnIdx + delta);
              }
            }}
            onOpenChange={handleRewindOpenChange}
            onConfirm={handleConfirmRewindSync}
          />
        </Suspense>
      )}

      <PromptImageLightbox
        target={imagePreviewTarget}
        onClose={handleCloseImagePreview}
      />

      <FileDropOverlay visible={isStageDraggingFiles} label={t("composer.dropToAttach")} />
    </div>
  );
}
