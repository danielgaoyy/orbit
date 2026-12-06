import {
  memo,
  useCallback,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import {
  observeElementOffset,
  useVirtualizer,
  type Range,
  type ReactVirtualizer,
  type Virtualizer,
} from "@tanstack/react-virtual";
import {
  type ArtifactSummary,
  type PromptBadge,
  type StageTurnView,
} from "@/lib/orbit-ipc";
import {
  type ResolvedSubagentItem,
  type SubagentNameMatcher,
} from "@/lib/subagents";
import { useDelegationDispatches } from "./use-delegation-dispatches";
import { resolveTypography } from "@/lib/typography";
import { cn } from "@/lib/utils";
import { useOrbitSelector } from "@/state/orbit-store";
import {
  EMPTY_TURN_TIMINGS,
  FAST_FLICK_PX_PER_SEC,
  IDLE_LOOKAHEAD_DOWN_PX,
  IDLE_LOOKAHEAD_UP_PX,
  IDLE_PREWARM_BATCH,
  MAX_OVERSCAN_ITEMS_PER_SIDE,
  type PromptImagePreviewTarget,
  SCROLL_FAST_LEADING_PX,
  SCROLL_LEADING_PX,
  SCROLL_TRAILING_PX,
  type ScrollVelocityState,
  type StageTimingHistory,
  type TurnListRow,
  type ViewportAnchorHoldFn,
  WARM_RESTING_CAP,
  WARM_SCROLLING_CAP,
  buildTurnHeightCachePrefix,
  createTurnProseMatcherLookup,
  getCachedHistoricalThinkingSignature,
  getCachedTurnHeight,
  getTurnItemHeight,
  setCachedTurnHeight,
  turnHasSubagentReferences,
} from "./stage-helpers";
import { TurnStageSection } from "./stage-turn-card";

export interface TurnJump {
  index: number;
  align: "start" | "center";
  behavior: "auto" | "smooth";
}

export const VirtualizedTurnList = memo(function VirtualizedTurnList({
  selectedHostId,
  selectedAgentId,
  stageTurns,
  hasPlanSteps,
  rows,
  jumpToTurnRef,
  highlightedTurnKey,
  hasPendingJump,
  isLatestTurnActive,
  agentStatusLabel,
  hasLiveBackgroundTasks,
  baselineMaxSeq,
  isNetworkOffline,
  autoFoldCompleted,
  stepDisplayMode,
  effectiveCwd,
  stageMaxContentWidthPx,
  hostArtifacts,
  timingHistory,
  scrollRef,
  stickToBottomRef,
  holdActiveRef,
  restoringPrependRef,
  virtualizerRef,
  holdViewport,
  onRequestRewind,
  onRequestFork,
  canForkWorktree,
  onPreviewImage,
  sessionSubagents,
  sessionSubagentMatcher,
  onOpenSubagent,
  isPersonalAgentSession,
}: {
  selectedHostId: string;
  selectedAgentId: string;
  stageTurns: StageTurnView[];
  hasPlanSteps: boolean;
  rows: readonly TurnListRow[];
  jumpToTurnRef: React.RefObject<((jump: TurnJump) => void) | null>;
  highlightedTurnKey: string | null;
  hasPendingJump: boolean;
  isLatestTurnActive: boolean;
  agentStatusLabel: string | null;
  hasLiveBackgroundTasks: boolean;
  baselineMaxSeq: number;
  isNetworkOffline: boolean;
  autoFoldCompleted: boolean;
  stepDisplayMode?: "always_collapsed" | "expand_active" | "always_expanded";
  effectiveCwd: string;
  stageMaxContentWidthPx: number | null;
  hostArtifacts: readonly ArtifactSummary[];
  timingHistory: StageTimingHistory;
  scrollRef: React.RefObject<HTMLDivElement | null>;
  stickToBottomRef: React.RefObject<boolean>;
  holdActiveRef: React.RefObject<boolean>;
  restoringPrependRef: React.RefObject<boolean>;
  virtualizerRef: React.MutableRefObject<ReactVirtualizer<HTMLDivElement, HTMLDivElement> | null>;
  holdViewport: ViewportAnchorHoldFn;
  onRequestRewind: (seq: number, promptText: string, badges: readonly PromptBadge[]) => void;
  onRequestFork: (upToSeq: number | null, worktree: boolean) => void;
  canForkWorktree: boolean;
  onPreviewImage: (img: PromptImagePreviewTarget) => void;
  sessionSubagents: readonly ResolvedSubagentItem[];
  sessionSubagentMatcher: SubagentNameMatcher | null;
  onOpenSubagent: (subagent: ResolvedSubagentItem) => void;
  isPersonalAgentSession: boolean;
}) {
  const widthBucket = stageMaxContentWidthPx ? Math.round(stageMaxContentWidthPx / 32) : 24;
  const selectionTurnsRef = useRef<number[]>([]);
  const warmKeysRef = useRef<Set<string>>(new Set());
  const [warmRevision, setWarmRevision] = useState(0);
  const scrollVelocityRef = useRef<ScrollVelocityState>({
    offset: 0,
    ts: 0,
    dir: null,
    fast: false,
    wasScrolling: false,
  });
  const localVirtualizerRef = useRef<ReactVirtualizer<HTMLDivElement, HTMLDivElement> | null>(null);
  const [turnJump, setTurnJump] = useState<TurnJump | null>(null);
  useImperativeHandle(jumpToTurnRef, () => setTurnJump, []);

  const dispatches = useDelegationDispatches(stageTurns, sessionSubagents, selectedHostId);

  const proseMatcherForTurn = useMemo(
    () => createTurnProseMatcherLookup(sessionSubagentMatcher),
    [sessionSubagentMatcher],
  );

  const turnsRef = useRef(stageTurns);
  turnsRef.current = stageTurns;
  const turnIndexByKeyRef = useRef<Map<string, number>>(new Map());
  useMemo(() => {
    const map = new Map<string, number>();
    for (let i = 0; i < stageTurns.length; i += 1) {
      map.set(stageTurns[i].key, i);
    }
    turnIndexByKeyRef.current = map;
  }, [stageTurns]);
  const activeRef = useRef(isLatestTurnActive);
  activeRef.current = isLatestTurnActive;

  useEffect(() => {
    const onSelectionChange = () => {
      const sel = window.getSelection();
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
        selectionTurnsRef.current = [];
        return;
      }
      const getTurnIndex = (node: Node | null): number | null => {
        const el = node instanceof Element ? node : (node?.parentElement ?? null);
        const host = el?.closest<HTMLElement>("[data-orbit-turn-index]");
        if (!host) return null;
        const parsed = Number.parseInt(host.dataset.orbitTurnIndex ?? "", 10);
        return Number.isNaN(parsed) ? null : parsed;
      };
      const aIdx = getTurnIndex(sel.anchorNode);
      const fIdx = getTurnIndex(sel.focusNode);
      const pins: number[] = [];
      if (aIdx !== null && fIdx !== null) {
        const lo = Math.min(aIdx, fIdx);
        const hi = Math.max(aIdx, fIdx);
        if (hi - lo <= 8) {
          for (let k = lo; k <= hi; k += 1) pins.push(k);
        } else {
          pins.push(aIdx, fIdx);
        }
      } else {
        if (aIdx !== null) pins.push(aIdx);
        if (fIdx !== null && fIdx !== aIdx) pins.push(fIdx);
      }
      selectionTurnsRef.current = pins;
    };
    document.addEventListener("selectionchange", onSelectionChange);
    return () => document.removeEventListener("selectionchange", onSelectionChange);
  }, []);

  const readScrollVelocity = useCallback(
    (v: Virtualizer<HTMLDivElement, HTMLDivElement> | null): ScrollVelocityState => {
      const prev = scrollVelocityRef.current;
      if (!v) return prev;
      const offset = v.scrollOffset ?? 0;
      const isScrolling = Boolean(v.isScrolling);
      if (offset === prev.offset && isScrolling === prev.wasScrolling) {
        return prev;
      }

      const now = performance.now();
      const dt = now - prev.ts;
      const delta = offset - prev.offset;
      let dir = prev.dir;
      let fast = prev.fast;

      if (!isScrolling) {
        dir = null;
        fast = false;
      } else if (Math.abs(delta) > 0.5) {
        dir = delta < 0 ? "up" : "down";
        if (dt >= 2 && dt <= 250) {
          const speed = (Math.abs(delta) * 1000) / dt;
          fast = speed >= FAST_FLICK_PX_PER_SEC;
        } else if (dt > 250) {
          fast = false;
        }
      }

      const next: ScrollVelocityState = {
        offset,
        ts: now,
        dir,
        fast,
        wasScrolling: isScrolling,
      };
      scrollVelocityRef.current = next;
      return next;
    },
    [],
  );

  const conversationFontSize = useOrbitSelector((s) => s.conversationFontSize);
  const codeFontSize = useOrbitSelector((s) => s.codeFontSize);
  const uiFontId = useOrbitSelector((s) => s.uiFontId);
  const contentFontId = useOrbitSelector((s) => s.contentFontId);
  const codeFontId = useOrbitSelector((s) => s.codeFontId);
  const uiFontCustom = useOrbitSelector((s) => s.uiFontCustom);
  const contentFontCustom = useOrbitSelector((s) => s.contentFontCustom);
  const codeFontCustom = useOrbitSelector((s) => s.codeFontCustom);
  const { typographyKey, readScale, codeLinePx } = useMemo(
    () =>
      resolveTypography({
        conversationFontSize,
        codeFontSize,
        uiFontId,
        contentFontId,
        codeFontId,
        uiFontCustom,
        contentFontCustom,
        codeFontCustom,
      }),
    [
      conversationFontSize,
      codeFontSize,
      uiFontId,
      contentFontId,
      codeFontId,
      uiFontCustom,
      contentFontCustom,
      codeFontCustom,
    ],
  );
  const turnSizeMetrics = useMemo(() => ({ readScale, codeLinePx }), [readScale, codeLinePx]);

  const heightCachePrefix = buildTurnHeightCachePrefix(
    selectedHostId,
    selectedAgentId,
    widthBucket,
    typographyKey,
  );
  const getItemKey = useCallback((index: number) => rows[index].key, [rows]);
  const estimateSize = useCallback(
    (index: number) => {
      const row = rows[index];
      const contentHeight = getCachedTurnHeight(heightCachePrefix + row.key);
      return getTurnItemHeight(turnsRef.current[index], row, contentHeight, turnSizeMetrics);
    },
    [rows, heightCachePrefix, turnSizeMetrics],
  );

  const rangeExtractor = useCallback(
    (range: Range): number[] => {
      const turns = turnsRef.current;
      const total = turns.length;
      if (total === 0) {
        warmKeysRef.current.clear();
        return [];
      }

      const v = localVirtualizerRef.current;
      const measurements = v?.measurementsCache;
      const isScrolling = Boolean(v?.isScrolling);
      const vel = readScrollVelocity(v);

      let upBudgetPx = IDLE_LOOKAHEAD_UP_PX;
      let downBudgetPx = IDLE_LOOKAHEAD_DOWN_PX;
      if (vel.dir === "up") {
        upBudgetPx = vel.fast ? SCROLL_FAST_LEADING_PX : SCROLL_LEADING_PX;
        downBudgetPx = SCROLL_TRAILING_PX;
      } else if (vel.dir === "down") {
        upBudgetPx = SCROLL_TRAILING_PX;
        downBudgetPx = vel.fast ? SCROLL_FAST_LEADING_PX : SCROLL_LEADING_PX;
      }

      const clampedStart = Math.max(0, Math.min(range.startIndex, total - 1));
      const clampedEnd = Math.max(clampedStart, Math.min(range.endIndex, total - 1));

      let windowStart = clampedStart;
      let accUp = 0;
      while (
        windowStart > 0 &&
        accUp < upBudgetPx &&
        clampedStart - windowStart < MAX_OVERSCAN_ITEMS_PER_SIDE
      ) {
        const prevIdx = windowStart - 1;
        accUp += measurements?.[prevIdx]?.size ?? estimateSize(prevIdx);
        windowStart = prevIdx;
      }

      let windowEnd = clampedEnd;
      let accDown = 0;
      while (
        windowEnd < total - 1 &&
        accDown < downBudgetPx &&
        windowEnd - clampedEnd < MAX_OVERSCAN_ITEMS_PER_SIDE
      ) {
        const nextIdx = windowEnd + 1;
        accDown += measurements?.[nextIdx]?.size ?? estimateSize(nextIdx);
        windowEnd = nextIdx;
      }

      const activeSet = new Set<number>();
      for (let i = windowStart; i <= windowEnd; i += 1) {
        activeSet.add(i);
      }
      if (activeRef.current) {
        activeSet.add(total - 1);
      }
      for (const idx of selectionTurnsRef.current) {
        if (idx >= 0 && idx < total) {
          activeSet.add(idx);
        }
      }

      const prevWarmKeys = warmKeysRef.current;
      const nextWarmKeys = new Set<string>();
      const merged = new Set<number>(activeSet);
      for (const idx of activeSet) {
        nextWarmKeys.add(turns[idx].key);
      }
      if (prevWarmKeys.size > 0) {
        const indexByKey = turnIndexByKeyRef.current;
        for (const key of prevWarmKeys) {
          const idx = indexByKey.get(key);
          if (idx !== undefined && idx < total) {
            merged.add(idx);
            nextWarmKeys.add(key);
          }
        }
      }

      const cap = isScrolling ? WARM_SCROLLING_CAP : WARM_RESTING_CAP;
      if (merged.size > cap) {
        const center = (clampedStart + clampedEnd) * 0.5;
        const evictable: number[] = [];
        for (const idx of merged) {
          if (!activeSet.has(idx)) {
            evictable.push(idx);
          }
        }
        evictable.sort((a, b) => Math.abs(b - center) - Math.abs(a - center));
        for (const idx of evictable) {
          if (merged.size <= cap) break;
          merged.delete(idx);
          nextWarmKeys.delete(turns[idx].key);
        }
      }

      warmKeysRef.current = nextWarmKeys;
      return Array.from(merged).sort((a, b) => a - b);
    },
    [readScrollVelocity, warmRevision, estimateSize],
  );

  const handleVirtualizerChange = useCallback(
    (instance: Virtualizer<HTMLDivElement, HTMLDivElement>) => {
      const wasScrolling = scrollVelocityRef.current.wasScrolling;
      readScrollVelocity(instance);
      if (wasScrolling && !instance.isScrolling && warmKeysRef.current.size > WARM_RESTING_CAP) {
        setWarmRevision((n) => n + 1);
      }
    },
    [readScrollVelocity],
  );

  const initialRect = useMemo(() => {
    const el = scrollRef.current;
    const width =
      el && el.clientWidth > 0
        ? el.clientWidth
        : typeof window !== "undefined"
          ? Math.max(360, window.innerWidth)
          : 1280;
    const height =
      el && el.clientHeight > 0
        ? el.clientHeight
        : typeof window !== "undefined"
          ? Math.max(400, window.innerHeight - 160)
          : 720;
    return { width, height };
    // Compute initial viewport estimate only when mounting a fresh session list
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selectedAgentId]);

  const hasPendingJumpRef = useRef(hasPendingJump);
  hasPendingJumpRef.current = hasPendingJump;

  const initialBottomOffset = useMemo(() => {
    if (hasPendingJump || stageTurns.length === 0) return 0;
    let total = 0;
    for (let i = 0; i < stageTurns.length; i += 1) {
      total += estimateSize(i);
    }
    return Math.max(0, total - initialRect.height);
    // Compute initial bottom anchor only when mounting a fresh session list
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selectedAgentId, initialRect.height, hasPendingJump]);

  const observeOffsetWithBottomSeed = useCallback(
    (
      instance: Virtualizer<HTMLDivElement, HTMLDivElement>,
      cb: (offset: number, isScrolling: boolean) => void,
    ) => {
      const el = instance.scrollElement;
      if (
        el &&
        stickToBottomRef.current &&
        !hasPendingJumpRef.current &&
        initialBottomOffset > 0 &&
        el.scrollTop === 0
      ) {
        const maxTop = Math.max(0, el.scrollHeight - el.clientHeight);
        if (maxTop > 0) {
          el.scrollTop = maxTop;
        }
      }
      return observeElementOffset(instance, cb);
    },
    [initialBottomOffset, stickToBottomRef],
  );

  // TanStack caches the full border box by turn key. The reusable session cache
  // stores the content height so a prepend can give the same turn a new gap.
  const measuredSpacing = useRef(new Map<string, number>());
  const measureTurn = useCallback(
    (
      el: HTMLDivElement,
      entry: ResizeObserverEntry | undefined,
      instance: Virtualizer<HTMLDivElement, HTMLDivElement>,
    ) => {
      const row = rows[instance.indexFromElement(el)];
      const oldSpacing = measuredSpacing.current.get(row.key);
      // Fractional line heights accumulate over many peer reports. Preserve the
      // border-box precision instead of rounding every virtual row to whole pixels.
      const cached =
        !entry && oldSpacing === row.spacingPx ? instance.itemSizeCache.get(row.key) : undefined;
      const size =
        entry?.borderBoxSize?.[0]?.blockSize ?? cached ?? el.getBoundingClientRect().height;
      measuredSpacing.current.set(row.key, row.spacingPx);
      if (size > 0 || el.getClientRects().length > 0) {
        setCachedTurnHeight(heightCachePrefix + row.key, size - row.spacingPx);
      }
      return size;
    },
    [heightCachePrefix, rows],
  );

  const virtualizer = useVirtualizer<HTMLDivElement, HTMLDivElement>({
    count: stageTurns.length,
    getScrollElement: () => scrollRef.current,
    getItemKey,
    estimateSize,
    measureElement: measureTurn,
    initialRect,
    initialOffset: initialBottomOffset,
    observeElementOffset: observeOffsetWithBottomSeed,
    rangeExtractor,
    onChange: handleVirtualizerChange,
    gap: 0,
    // scrollToIndex aligns the padded border box. Advance its target to the
    // content edge (or half the inset for its center), even while remeasuring.
    scrollPaddingStart: turnJump
      ? -(rows[turnJump.index]?.topGapPx ?? 0) / (turnJump.align === "center" ? 2 : 1)
      : 0,
    overscan: 0,
    useScrollendEvent: true,
    useAnimationFrameWithResizeObserver: true,
    directDomUpdates: true,
  });

  // A measured row may be offscreen when its predecessor changes. Correct its
  // padded size before the parent's prepend effect snapshots the new height.
  useLayoutEffect(() => {
    rows.forEach((row, index) => {
      const oldSpacing = measuredSpacing.current.get(row.key);
      if (oldSpacing === undefined || oldSpacing === row.spacingPx) return;
      measuredSpacing.current.set(row.key, row.spacingPx);
      const size = virtualizer.itemSizeCache.get(row.key);
      if (size !== undefined) {
        virtualizer.resizeItem(
          index,
          getTurnItemHeight(turnsRef.current[index], row, size - oldSpacing),
        );
      }
    });
  }, [rows, virtualizer]);

  useLayoutEffect(() => {
    if (turnJump) virtualizer.scrollToIndex(turnJump.index, turnJump);
  }, [turnJump, virtualizer]);

  const prevTypographyKeyRef = useRef(typographyKey);
  useLayoutEffect(() => {
    if (prevTypographyKeyRef.current === typographyKey) return;
    prevTypographyKeyRef.current = typographyKey;
    const el = scrollRef.current;
    const wasStuck = stickToBottomRef.current;
    let anchor: { index: number; offsetInItem: number } | null = null;
    if (el && !wasStuck) {
      const scrollTop = el.scrollTop;
      const vItems = virtualizer.getVirtualItems();
      const firstVisible = vItems.find((item) => item.end > scrollTop) ?? vItems[0];
      if (firstVisible) {
        anchor = {
          index: firstVisible.index,
          offsetInItem: scrollTop - firstVisible.start,
        };
      }
    }
    virtualizer.measure();
    const rafId = window.requestAnimationFrame(() => {
      const currentEl = scrollRef.current;
      if (!currentEl) return;
      if (wasStuck) {
        currentEl.scrollTop = Math.max(0, currentEl.scrollHeight - currentEl.clientHeight);
        return;
      }
      if (anchor) {
        virtualizer.scrollToIndex(anchor.index, { align: "start" });
        if (Math.abs(anchor.offsetInItem) > 0.5) {
          const nextTop = currentEl.scrollTop + anchor.offsetInItem;
          const maxTop = Math.max(0, currentEl.scrollHeight - currentEl.clientHeight);
          currentEl.scrollTop = Math.max(0, Math.min(maxTop, nextTop));
        }
      }
    });
    return () => window.cancelAnimationFrame(rafId);
  }, [typographyKey, virtualizer, scrollRef, stickToBottomRef]);

  virtualizer.shouldAdjustScrollPositionOnItemSizeChange = (item, _delta, instance) => {
    if (holdActiveRef.current || restoringPrependRef.current) {
      return false;
    }
    const scrollOffset = instance.scrollOffset ?? 0;
    if (stickToBottomRef.current) {
      return item.end <= scrollOffset;
    }
    const key = String(item.key);
    const alreadyMeasured = instance.itemSizeCache.has(key);
    return alreadyMeasured ? item.end <= scrollOffset : item.start < scrollOffset;
  };

  localVirtualizerRef.current = virtualizer;
  virtualizerRef.current = virtualizer;
  useEffect(() => {
    return () => {
      if (localVirtualizerRef.current === virtualizer) {
        localVirtualizerRef.current = null;
      }
      if (virtualizerRef.current === virtualizer) {
        virtualizerRef.current = null;
      }
    };
  }, [virtualizer, virtualizerRef]);

  // Gently pre-warm offscreen preceding turns during idle time (never while streaming or scrolling)
  useEffect(() => {
    if (isLatestTurnActive || stageTurns.length <= 2) return;

    let cancelled = false;
    let initialTimer: number | null = null;
    let fallbackTimer: number | null = null;
    let idleHandle: number | null = null;

    const scheduleStep = () => {
      if (cancelled) return;
      if (typeof window.requestIdleCallback === "function") {
        idleHandle = window.requestIdleCallback(runStep, { timeout: 180 });
      } else {
        fallbackTimer = window.setTimeout(runStep, 48);
      }
    };

    const runStep = () => {
      idleHandle = null;
      fallbackTimer = null;
      if (cancelled) return;

      if (localVirtualizerRef.current?.isScrolling) {
        scheduleStep();
        return;
      }

      const turns = turnsRef.current;
      const warm = warmKeysRef.current;
      if (turns.length === 0 || warm.size >= WARM_RESTING_CAP) {
        return;
      }

      let lowestMounted = turns.length;
      for (let i = 0; i < turns.length; i += 1) {
        if (warm.has(turns[i].key)) {
          lowestMounted = i;
          break;
        }
      }

      let added = 0;
      for (
        let idx = lowestMounted - 1;
        idx >= 0 && added < IDLE_PREWARM_BATCH && warm.size < WARM_RESTING_CAP;
        idx -= 1
      ) {
        const key = turns[idx].key;
        if (!warm.has(key)) {
          warm.add(key);
          added += 1;
        }
      }

      if (added > 0) {
        setWarmRevision((n) => n + 1);
        if (warm.size < WARM_RESTING_CAP) {
          scheduleStep();
        }
      }
    };

    initialTimer = window.setTimeout(scheduleStep, 220);

    return () => {
      cancelled = true;
      if (initialTimer !== null) window.clearTimeout(initialTimer);
      if (fallbackTimer !== null) window.clearTimeout(fallbackTimer);
      if (idleHandle !== null && typeof window.cancelIdleCallback === "function") {
        window.cancelIdleCallback(idleHandle);
      }
    };
  }, [selectedAgentId, stageTurns.length, isLatestTurnActive]);

  const virtualItems = virtualizer.getVirtualItems();

  return (
    <div ref={virtualizer.containerRef} className="relative w-full min-w-0">
      {virtualItems.map((vItem) => {
        const turn = stageTurns[vItem.index];
        if (!turn) return null;
        const isLast = vItem.index === stageTurns.length - 1;
        const turnActive = isLast && isLatestTurnActive;
        const isFreshLivePrompt =
          turn.user_prompt?.item_type === "user_prompt" &&
          turn.user_prompt.seq > baselineMaxSeq;
        const needsSubagents = turnActive || turnHasSubagentReferences(turn);
        const timings =
          timingHistory.get(`${selectedHostId}::${selectedAgentId}::${turn.key}`) ??
          EMPTY_TURN_TIMINGS;
        const thinkingSignature = getCachedHistoricalThinkingSignature(
          turn,
          selectedAgentId,
          timings.thinking,
          timings.thinkingVersion,
          turnActive,
        );

        const isHighlighted = highlightedTurnKey === turn.key;

        return (
          <div
            key={vItem.key}
            data-index={vItem.index}
            data-orbit-turn-index={vItem.index}
            ref={virtualizer.measureElement}
            style={{ paddingTop: rows[vItem.index].topGapPx }}
            className={cn(
              "absolute top-0 left-0 w-full min-w-0 rounded-2xl transition-colors duration-700",
              isHighlighted &&
                "bg-foreground/[0.035] ring-1 ring-inset ring-foreground/[0.12] dark:bg-foreground/[0.055] dark:ring-foreground/[0.18]",
            )}
          >
            <TurnStageSection
              turn={turn}
              hasPlanSteps={hasPlanSteps}
              dispatches={needsSubagents ? dispatches : undefined}
              isTurnActive={turnActive}
              isLastTurn={isLast}
              agentStatusLabel={turnActive ? agentStatusLabel : null}
              hasLiveBackgroundTasks={turnActive && hasLiveBackgroundTasks}
              isNetworkOffline={isNetworkOffline}
              animatePromptEntrance={isFreshLivePrompt}
              autoFoldCompleted={autoFoldCompleted}
              stepDisplayMode={stepDisplayMode}
              hostId={selectedHostId}
              cwd={effectiveCwd}
              agentId={selectedAgentId}
              hostArtifacts={hostArtifacts}
              timing={timings.timing}
              thinkingSignature={thinkingSignature}
              getThinkingDurationMs={timings.getThinkingDurationMs}
              holdViewport={holdViewport}
              onRequestRewind={onRequestRewind}
              onRequestFork={onRequestFork}
              canForkWorktree={canForkWorktree}
              onPreviewImage={onPreviewImage}
              sessionSubagents={needsSubagents ? sessionSubagents : undefined}
              sessionSubagentMatcher={needsSubagents ? sessionSubagentMatcher : proseMatcherForTurn(turn)}
              onOpenSubagent={onOpenSubagent}
              isPersonalAgentSession={isPersonalAgentSession}
            />
          </div>
        );
      })}
    </div>
  );
});
