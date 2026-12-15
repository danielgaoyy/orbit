import { useCallback, useLayoutEffect, useMemo, useRef, type RefObject } from "react";
import {
  observeElementOffset,
  useVirtualizer,
  type Range,
  type ReactVirtualizer,
  type Virtualizer,
} from "@tanstack/react-virtual";
import type {
  AgentActivityState,
  ForegroundTurnPhase,
  StageTurnView,
} from "@/lib/orbit-ipc";
import { getAgentActivityState, getAgentForegroundPhase } from "@/lib/agent-status";
import { useTypography } from "@/lib/use-typography";
import { useOrbitSelector } from "@/state/orbit-store";
import {
  type TurnListRow,
  buildTurnHeightCachePrefix,
  getCachedTurnHeight,
  getTurnItemHeight,
  setCachedTurnHeight,
} from "./stage-helpers";
import type { PromptSourceMeta } from "./stage-prompt-controls";

export interface TurnListAgentMeta {
  foregroundStartedAtMs: number | null;
  activityState: AgentActivityState | null;
  foregroundPhase: ForegroundTurnPhase | null;
  parentSource: PromptSourceMeta | null;
}

/**
 * Single list-level subscription for per-agent metadata shared by all rendered
 * `TurnStageSection` cards, eliminating 3 per-turn `s.hostDetails` selectors.
 */
export function useTurnListAgentMeta(
  hostId: string,
  agentId: string,
  isActive: boolean,
): TurnListAgentMeta {
  const foregroundStartedAtMs = useOrbitSelector((s) =>
    isActive
      ? (s.hostDetails?.[hostId]?.agents?.find((a) => a.agent_id === agentId)
          ?.foreground_started_at_ms ?? null)
      : null,
  );
  const activityState = useOrbitSelector((s) => {
    if (!isActive) return null;
    const ag = s.hostDetails?.[hostId]?.agents?.find((a) => a.agent_id === agentId);
    return ag ? getAgentActivityState(ag) : null;
  });
  const foregroundPhase = useOrbitSelector((s) => {
    if (!isActive) return null;
    const ag = s.hostDetails?.[hostId]?.agents?.find((a) => a.agent_id === agentId);
    return ag ? getAgentForegroundPhase(ag) : null;
  });
  // Pack parent source into a single primitive string so `useSyncExternalStore` stays 100% stable.
  const packedParentSource = useOrbitSelector((s) => {
    const ag = s.hostDetails?.[hostId]?.agents?.find((a) => a.agent_id === agentId);
    if (!ag?.parent_agent_id) return null;
    return `${ag.parent_host_id ?? hostId}\0${ag.parent_agent_id}`;
  });
  const parentSource = useMemo<PromptSourceMeta | null>(() => {
    if (!packedParentSource) return null;
    const sep = packedParentSource.indexOf("\0");
    if (sep <= 0) return null;
    return {
      hostId: packedParentSource.slice(0, sep),
      agentId: packedParentSource.slice(sep + 1),
    };
  }, [packedParentSource]);

  return { foregroundStartedAtMs, activityState, foregroundPhase, parentSource };
}

export interface UseTurnListVirtualizerOptions {
  /** Stable session/scope key used to compute initial rect & bottom seed once per session. */
  scopeKey: string;
  /** Namespace + scope parts passed into `buildTurnHeightCachePrefix`. */
  cacheNamespace: string;
  cacheScopeId: string;
  cacheWidthBucket: number | string;
  turns: readonly StageTurnView[];
  rows: readonly TurnListRow[];
  scrollRef: RefObject<HTMLDivElement | null>;
  stickToBottomRef: RefObject<boolean>;
  hasPendingJump?: boolean;
  holdActiveRef?: RefObject<boolean>;
  defaultViewportWidth?: number;
  defaultViewportHeight?: number;
  rangeExtractor?: (range: Range, estimateSize: (index: number) => number) => number[];
  onChange?: (instance: Virtualizer<HTMLDivElement, HTMLDivElement>) => void;
  scrollPaddingStart?: number;
  overscan?: number;
}

export interface UseTurnListVirtualizerResult {
  virtualizer: ReactVirtualizer<HTMLDivElement, HTMLDivElement>;
  turnsRef: RefObject<readonly StageTurnView[]>;
  rowsRef: RefObject<readonly TurnListRow[]>;
  estimateSize: (index: number) => number;
}

/**
 * Shared virtualization core for `VirtualizedTurnList` (main stage) and `SidePanelTurnList`
 * (subagent / peer split viewports).
 *
 * Keeps `getItemKey`, `estimateSize`, `measureElement`, and `getScrollElement` referentially
 * stable across 32ms streaming deltas via refs (`rowsRef`, `turnsRef`, `heightCachePrefixRef`,
 * `turnSizeMetricsRef`) so `@tanstack/react-virtual` never rebuilds internal observers or
 * re-measures unchanged turns during streaming.
 */
export function useTurnListVirtualizer({
  scopeKey,
  cacheNamespace,
  cacheScopeId,
  cacheWidthBucket,
  turns,
  rows,
  scrollRef,
  stickToBottomRef,
  hasPendingJump = false,
  holdActiveRef,
  defaultViewportWidth = 480,
  defaultViewportHeight = 720,
  rangeExtractor,
  onChange,
  scrollPaddingStart = 0,
  overscan = 4,
}: UseTurnListVirtualizerOptions): UseTurnListVirtualizerResult {
  const { typographyKey, readScale, codeLinePx } = useTypography();
  const turnSizeMetrics = useMemo(() => ({ readScale, codeLinePx }), [readScale, codeLinePx]);
  const heightCachePrefix = buildTurnHeightCachePrefix(
    cacheNamespace,
    cacheScopeId,
    cacheWidthBucket,
    typographyKey,
  );

  // Ref mirrors keep all virtualizer callbacks 0-dep & referentially stable across streaming deltas.
  const turnsRef = useRef(turns);
  turnsRef.current = turns;
  const rowsRef = useRef(rows);
  rowsRef.current = rows;
  const heightCachePrefixRef = useRef(heightCachePrefix);
  heightCachePrefixRef.current = heightCachePrefix;
  const turnSizeMetricsRef = useRef(turnSizeMetrics);
  turnSizeMetricsRef.current = turnSizeMetrics;
  const hasPendingJumpRef = useRef(hasPendingJump);
  hasPendingJumpRef.current = hasPendingJump;

  const getScrollElement = useCallback(() => scrollRef.current, [scrollRef]);
  // Rows retain identity across token updates, but a same-length history
  // replacement must invalidate TanStack's memoized index-to-key mapping.
  const getItemKey = useCallback((index: number) => rows[index]?.key ?? index, [rows]);
  const estimateSize = useCallback((index: number) => {
    const row = rowsRef.current[index];
    if (!row) return 120;
    const contentHeight = getCachedTurnHeight(heightCachePrefixRef.current + row.key);
    return getTurnItemHeight(
      turnsRef.current[index],
      row,
      contentHeight,
      turnSizeMetricsRef.current,
    );
  }, []);

  const initialRect = useMemo(() => {
    const el = scrollRef.current;
    return {
      width: el && el.clientWidth > 0 ? el.clientWidth : defaultViewportWidth,
      height: el && el.clientHeight > 0 ? el.clientHeight : defaultViewportHeight,
    };
    // Compute initial viewport estimate only when mounting a fresh scope
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [scopeKey]);

  const initialBottomOffset = useMemo(() => {
    if (hasPendingJump || turns.length === 0) return 0;
    let total = 0;
    for (let i = 0; i < turns.length; i += 1) {
      total += estimateSize(i);
    }
    return Math.max(0, total - initialRect.height);
    // Compute initial bottom anchor only when mounting a fresh scope
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [scopeKey, initialRect.height, hasPendingJump]);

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
      const row = rowsRef.current[instance.indexFromElement(el)];
      if (!row) return 0;
      const oldSpacing = measuredSpacing.current.get(row.key);
      // Fractional line heights accumulate over many peer reports. Preserve the
      // border-box precision instead of rounding every virtual row to whole pixels.
      const cached =
        !entry && oldSpacing === row.spacingPx ? instance.itemSizeCache.get(row.key) : undefined;
      const size =
        entry?.borderBoxSize?.[0]?.blockSize ?? cached ?? el.getBoundingClientRect().height;
      measuredSpacing.current.set(row.key, row.spacingPx);
      if (size > 0 || el.getClientRects().length > 0) {
        setCachedTurnHeight(heightCachePrefixRef.current + row.key, size - row.spacingPx);
      }
      return size;
    },
    [],
  );

  const boundRangeExtractor = useMemo(
    () => (rangeExtractor ? (range: Range) => rangeExtractor(range, estimateSize) : undefined),
    [rangeExtractor, estimateSize],
  );

  const virtualizer = useVirtualizer<HTMLDivElement, HTMLDivElement>({
    count: turns.length,
    getScrollElement,
    getItemKey,
    // Resolve the visible key before extracting the new range on prepend.
    // Follow-at-bottom is owned by the stage, including holds and dock resizes.
    anchorTo: "end",
    scrollEndThreshold: -1,
    estimateSize,
    measureElement: measureTurn,
    initialRect,
    initialOffset: initialBottomOffset,
    observeElementOffset: observeOffsetWithBottomSeed,
    ...(boundRangeExtractor ? { rangeExtractor: boundRangeExtractor } : {}),
    ...(onChange ? { onChange } : {}),
    gap: 0,
    scrollPaddingStart,
    overscan,
    useScrollendEvent: true,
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
          getTurnItemHeight(
            turnsRef.current[index],
            row,
            size - oldSpacing,
            turnSizeMetricsRef.current,
          ),
        );
      }
    });
  }, [rows, virtualizer]);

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
    if (holdActiveRef?.current) {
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

  return {
    virtualizer,
    turnsRef,
    rowsRef,
    estimateSize,
  };
}
