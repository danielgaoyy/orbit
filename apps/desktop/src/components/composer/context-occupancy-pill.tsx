import { memo, useCallback, useEffect, useRef, useState } from "react";
import { AlertCircle, RefreshCw } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/overlays";
import type { ContextOccupancyBreakdown } from "@/lib/orbit-ipc";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { type MessageKey, useI18n } from "@/lib/i18n";
import { scheduleIdleTask } from "@/lib/idle-schedule";
import { cn } from "@/lib/utils";

function formatTokenShort(tokens: number): string {
  if (!Number.isFinite(tokens) || tokens <= 0) return "0";
  if (tokens >= 1_000_000) return `${(tokens / 1_000_000).toFixed(2)}M`;
  if (tokens >= 1_000) return `${(tokens / 1_000).toFixed(1)}k`;
  return String(Math.round(tokens));
}

function resolveSegmentLabel(
  category: string,
  fallbackLabel: string,
  t: (key: MessageKey) => string,
): string {
  switch (category) {
    case "system_tools":
      return t("composer.ctxSegSystemTools");
    case "instructions":
      return t("composer.ctxSegInstructions");
    case "rules":
      return t("composer.ctxSegRules");
    case "skills":
      return t("composer.ctxSegSkills");
    case "history":
      return t("composer.ctxSegHistory");
    case "tool_outputs":
      return t("composer.ctxSegToolOutputs");
    case "reasoning":
      return t("composer.ctxSegReasoning");
    case "free":
      return t("composer.ctxSegFree");
    default:
      return fallbackLabel;
  }
}

function segmentBarTone(category: string): string {
  switch (category) {
    case "system_tools":
    case "instructions":
      return "bg-foreground/82";
    case "rules":
      return "bg-foreground/68";
    case "skills":
      return "bg-foreground/54";
    case "history":
      return "bg-foreground/44";
    case "tool_outputs":
      return "bg-foreground/28";
    case "reasoning":
      return "bg-foreground/18";
    case "free":
      return "bg-transparent";
    default:
      return "bg-foreground/30";
  }
}

function segmentDotTone(category: string): string {
  switch (category) {
    case "system_tools":
    case "instructions":
      return "bg-foreground/82";
    case "rules":
      return "bg-foreground/68";
    case "skills":
      return "bg-foreground/54";
    case "history":
      return "bg-foreground/44";
    case "tool_outputs":
      return "bg-foreground/28";
    case "reasoning":
      return "bg-foreground/18";
    default:
      return "bg-ink-faint";
  }
}

type SettledPhase = "running" | "idle" | "awaiting_permission" | "error" | "none";

const RUNNING_REFRESH_MS = 10_000;

/**
 * Minimalist context window ring in the active session composer / footer.
 * - Uses click-only Base UI `<Popover>` with optional controlled `open`/`onOpenChange`
 *   for footer mutual exclusion.
 * - Refreshes on session change, model switch, turn settle, and throttled `10s` running ticks.
 * - Localizes all breakdown categories, shows interactive segment hover highlighting inside the
 *   popover, model window scale, high-occupancy numeric hint, and recoverable error retry state.
 */
export const ContextOccupancyPill = memo(function ContextOccupancyPill({
  variant = "composer",
  open: controlledOpen,
  onOpenChange,
}: {
  variant?: "composer" | "footer";
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
} = {}) {
  const isFooter = variant === "footer";
  const { t } = useI18n();
  const isDraft = useOrbitSelector((s) => s.isDraftNewSession);
  const hostId = useOrbitSelector((s) => s.selectedHostId);
  const agentId = useOrbitSelector((s) => s.selectedAgentId);
  const agentContextKey = useOrbitSelector((s): string => {
    if (s.isDraftNewSession || !s.selectedHostId || !s.selectedAgentId) return "none\0";
    const detail = s.hostDetails[s.selectedHostId];
    const ag = detail?.agents.find((a) => a.agent_id === s.selectedAgentId);
    if (!ag) return "none\0";
    let phase: SettledPhase = "idle";
    if (ag.is_running) phase = "running";
    else if (ag.is_awaiting_permission) phase = "awaiting_permission";
    else {
      const lower = ag.status_label.toLowerCase();
      if (lower.includes("error") || lower.includes("failed")) phase = "error";
    }
    const connState =
      detail?.host.connection_state ??
      s.fleet.hosts.find((h) => h.host_id === s.selectedHostId)?.connection_state;
    const hostOnline =
      connState === "online_direct" || connState === "online_relay" ? "1" : "0";
    // Skip `s.stages` seq during active streaming so `TOPIC_BIT.stage` does not wake the context ring on every frame,
    // while tracking the latest completed compaction seq so mid-turn auto-compaction refreshes immediately.
    const stage = s.stages[`${s.selectedHostId}::${s.selectedAgentId}`];
    let latestCompactionSeq = 0;
    if (stage?.turns?.length) {
      for (let i = stage.turns.length - 1; i >= 0; i -= 1) {
        const comps = stage.turns[i].compactions;
        if (comps && comps.length > 0) {
          latestCompactionSeq = comps[comps.length - 1].seq ?? 0;
          break;
        }
      }
    }
    const effectiveSeq =
      phase === "running"
        ? 0
        : Math.max(ag.latest_seq ?? 0, stage?.latest_seq ?? 0);
    return `${phase}\0${ag.model ?? ""}\0${effectiveSeq}\0${hostOnline}\0${latestCompactionSeq}`;
  });

  const [agentPhaseRaw, activeModelRaw, latestSeqRaw, hostOnlineRaw, compactionSeqRaw] =
    agentContextKey.split("\0");
  const agentPhase = (agentPhaseRaw || "none") as SettledPhase;
  const latestSeq = Number(latestSeqRaw) || 0;
  const hostOnline = hostOnlineRaw === "1";
  const compactionSeq = Number(compactionSeqRaw) || 0;
  const currentScopeKey = !isDraft && hostId && agentId ? `${hostId}::${agentId}` : null;

  const [internalOpen, setInternalOpen] = useState(false);
  const [breakdown, setBreakdown] = useState<ContextOccupancyBreakdown | null>(null);
  const [failedScopeKey, setFailedScopeKey] = useState<string | null>(null);
  const [hoveredCategory, setHoveredCategory] = useState<string | null>(null);

  const activeBreakdown =
    currentScopeKey !== null && breakdown?.agent_id === agentId ? breakdown : null;
  const loadFailed = currentScopeKey !== null && failedScopeKey === currentScopeKey;

  const open = controlledOpen !== undefined ? controlledOpen : internalOpen;
  const onOpenChangeRef = useRef(onOpenChange);
  onOpenChangeRef.current = onOpenChange;
  const setOpen = useCallback((next: boolean) => {
    if (onOpenChangeRef.current) {
      onOpenChangeRef.current(next);
    } else {
      setInternalOpen(next);
    }
  }, []);
  const reqSeqRef = useRef(0);
  const activeScopeRef = useRef<{ hostId: string | null; agentId: string | null }>({
    hostId,
    agentId,
  });
  activeScopeRef.current = { hostId, agentId };
  const prevPhaseRef = useRef<SettledPhase>(agentPhase);
  const prevModelRef = useRef<string>(activeModelRaw ?? "");
  const prevSeqRef = useRef<number>(latestSeq);
  const prevOnlineRef = useRef<boolean>(hostOnline);
  const prevCompactionSeqRef = useRef<number>(compactionSeq);

  const fetchBreakdown = useCallback(
    async (targetHostId: string | null, targetAgentId: string | null) => {
      if (!targetHostId || !targetAgentId || targetAgentId.startsWith("opt_")) {
        setBreakdown(null);
        setFailedScopeKey(null);
        return;
      }
      const targetScopeKey = `${targetHostId}::${targetAgentId}`;
      const seq = ++reqSeqRef.current;
      try {
        const next = await orbitActions.getContextOccupancy(targetHostId, targetAgentId);
        if (
          reqSeqRef.current !== seq ||
          activeScopeRef.current.hostId !== targetHostId ||
          activeScopeRef.current.agentId !== targetAgentId ||
          next.agent_id !== targetAgentId
        ) {
          return;
        }
        setBreakdown(next);
        setFailedScopeKey(null);
      } catch {
        if (
          reqSeqRef.current === seq &&
          activeScopeRef.current.hostId === targetHostId &&
          activeScopeRef.current.agentId === targetAgentId
        ) {
          setFailedScopeKey(targetScopeKey);
        }
      }
    },
    [],
  );

  // Reset immediately and fetch once when switching active session `(hostId, agentId)`.
  useEffect(() => {
    reqSeqRef.current += 1;
    setBreakdown(null);
    setFailedScopeKey(null);
    if (!onOpenChangeRef.current) {
      setInternalOpen(false);
    }
    setHoveredCategory(null);
    prevPhaseRef.current = agentPhase;
    prevModelRef.current = activeModelRaw ?? "";
    prevSeqRef.current = latestSeq;
    prevOnlineRef.current = hostOnline;
    prevCompactionSeqRef.current = compactionSeq;
    if (isDraft || !hostId || !agentId) {
      return;
    }
    return scheduleIdleTask(() => {
      void fetchBreakdown(hostId, agentId);
    }, 150);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [isDraft, hostId, agentId, fetchBreakdown]);

  // Refresh quietly when an agent settles after a turn, advances settled/stage seq (e.g. `/compact`),
  // completes a mid-turn auto-compaction, switches models mid-session, OR when its host reconnects.
  useEffect(() => {
    const prevPhase = prevPhaseRef.current;
    const prevModel = prevModelRef.current;
    const prevSeq = prevSeqRef.current;
    const prevOnline = prevOnlineRef.current;
    const prevCompactionSeq = prevCompactionSeqRef.current;
    prevPhaseRef.current = agentPhase;
    prevModelRef.current = activeModelRaw ?? "";
    prevSeqRef.current = latestSeq;
    prevOnlineRef.current = hostOnline;
    prevCompactionSeqRef.current = compactionSeq;
    if (isDraft || !hostId || !agentId) return;
    const isSettled =
      agentPhase === "idle" ||
      agentPhase === "awaiting_permission" ||
      agentPhase === "error";
    const modelChanged = prevModel !== (activeModelRaw ?? "");
    const reconnected = !prevOnline && hostOnline;
    const settledAdvanced = isSettled && (prevPhase !== agentPhase || prevSeq !== latestSeq);
    const compactionAdvanced = compactionSeq > 0 && prevCompactionSeq !== compactionSeq;
    if (settledAdvanced || modelChanged || reconnected || compactionAdvanced) {
      void fetchBreakdown(hostId, agentId);
    }
  }, [
    agentPhase,
    activeModelRaw,
    latestSeq,
    hostOnline,
    compactionSeq,
    isDraft,
    hostId,
    agentId,
    fetchBreakdown,
  ]);

  // Gentle throttled refresh while a long multi-step turn is running so high occupancy surfaces early.
  useEffect(() => {
    if (isDraft || !hostId || !agentId || agentPhase !== "running") return;
    const id = window.setInterval(() => {
      if (typeof document !== "undefined" && document.hidden) return;
      void fetchBreakdown(hostId, agentId);
    }, RUNNING_REFRESH_MS);
    return () => window.clearInterval(id);
  }, [agentPhase, isDraft, hostId, agentId, fetchBreakdown]);

  const handlePopoverOpenChange = useCallback(
    (nextOpen: boolean) => {
      setOpen(nextOpen);
      if (nextOpen) {
        if (!isDraft && hostId && agentId) {
          void fetchBreakdown(hostId, agentId);
        }
      } else {
        setHoveredCategory(null);
      }
    },
    [setOpen, isDraft, hostId, agentId, fetchBreakdown],
  );

  if (isDraft || !hostId || !agentId) {
    return null;
  }

  // Reserve exact slot width while loading so toolbar never jumps horizontally
  if (!activeBreakdown && !loadFailed) {
    const loadingSize = isFooter ? 13 : 15;
    const loadingCenter = isFooter ? 6.5 : 7.5;
    const loadingR = isFooter ? 4.8 : 5.6;
    return (
      <span
        aria-label={t("composer.contextLoadingAria")}
        className={cn(
          "text-ink-faint inline-flex shrink-0 items-center justify-center opacity-55",
          isFooter ? "h-[24px] w-[42px] rounded-[6px]" : "size-8.5 rounded-full",
        )}
      >
        <svg
          width={loadingSize}
          height={loadingSize}
          viewBox={`0 0 ${loadingSize} ${loadingSize}`}
          className="shrink-0"
          aria-hidden="true"
        >
          <circle
            cx={loadingCenter}
            cy={loadingCenter}
            r={loadingR}
            fill="none"
            stroke="currentColor"
            strokeOpacity="0.28"
            strokeWidth={isFooter ? "1.5" : "1.65"}
          />
        </svg>
      </span>
    );
  }

  if (!activeBreakdown && loadFailed) {
    return (
      <Popover open={open} onOpenChange={handlePopoverOpenChange}>
        <PopoverTrigger asChild>
          <button
            type="button"
            aria-label={t("composer.contextLoadFailed")}
            className={cn(
              "text-ink-faint hover:text-ink-primary inline-flex shrink-0 cursor-pointer items-center justify-center transition-colors",
              isFooter
                ? "hover:bg-surface-recessed/80 h-[24px] rounded-[6px] px-1.5"
                : "hover:bg-accent size-8.5 rounded-full",
            )}
          >
            <AlertCircle className={cn("stroke-[1.75]", isFooter ? "size-3" : "size-3.5")} />
          </button>
        </PopoverTrigger>
        <PopoverContent
          side="top"
          align="end"
          sideOffset={8}
          collisionPadding={12}
          initialFocus={false}
          finalFocus={false}
          className="w-[228px] rounded-[12px] p-3"
        >
          <div className="flex flex-col gap-2">
            <span className="text-ink-secondary text-[13px]">{t("composer.contextLoadFailed")}</span>
            <Button
              type="button"
              variant="outline"
              size="xs"
              onClick={() => {
                setFailedScopeKey(null);
                void fetchBreakdown(hostId, agentId);
              }}
              className="h-[28px] w-full gap-1.5 text-[13px]"
            >
              <RefreshCw className="size-3 stroke-[1.8]" />
              <span>{t("composer.contextRetry")}</span>
            </Button>
          </div>
        </PopoverContent>
      </Popover>
    );
  }

  // TypeScript narrow guard (`activeBreakdown` is guaranteed non-null below)
  if (!activeBreakdown) return null;

  const rawOccupancyPct = Number.isFinite(activeBreakdown.occupancy_percent)
    ? activeBreakdown.occupancy_percent
    : 0;
  const pct = Math.min(100, Math.max(0, rawOccupancyPct));
  const roundedPct = Math.round(pct);
  const resolvedLevel =
    activeBreakdown.level ??
    (pct >= 90 ? "critical" : pct >= 70 ? "warning" : "normal");
  const isWarning = resolvedLevel === "warning";
  const isCritical = resolvedLevel === "critical";
  const showCompactPct = isFooter || pct >= 75;
  const windowTokens = Number.isFinite(activeBreakdown.context_window_tokens)
    ? activeBreakdown.context_window_tokens
    : 0;
  const usedTokens = Number.isFinite(activeBreakdown.total_used_tokens)
    ? activeBreakdown.total_used_tokens
    : 0;
  const remainingTokens = Math.max(0, windowTokens - usedTokens);
  const visibleSegments = activeBreakdown.segments.filter(
    (seg) => seg.category !== "free" && seg.tokens > 0,
  );

  const svgSize = isFooter ? 13 : 15;
  const center = isFooter ? 6.5 : 7.5;
  const radius = isFooter ? 4.8 : 5.6;
  const strokeWidth = isFooter ? 1.5 : 1.65;
  const circumference = 2 * Math.PI * radius;
  const dashOffset = circumference * (1 - pct / 100);

  return (
    <Popover open={open} onOpenChange={handlePopoverOpenChange}>
      <PopoverTrigger asChild>
        <button
          type="button"
          aria-expanded={open}
          aria-label={t("composer.contextWindowAria", { percent: roundedPct })}
          className={cn(
            "inline-flex shrink-0 cursor-pointer items-center justify-center transition-colors",
            isFooter
              ? cn(
                  "h-[24px] gap-1 rounded-[6px] px-1.5",
                  open ? "bg-surface-recessed" : "hover:bg-surface-recessed/80",
                )
              : cn(
                  "h-8.5 rounded-full",
                  showCompactPct ? "gap-1 px-2" : "w-8.5",
                  open ? "bg-accent" : "hover:bg-accent",
                ),
            isCritical
              ? "text-signal-danger"
              : isWarning
                ? "text-signal-warning"
                : open
                  ? "text-ink-primary"
                  : "text-ink-muted hover:text-ink-primary",
          )}
        >
          <svg
            width={svgSize}
            height={svgSize}
            viewBox={`0 0 ${svgSize} ${svgSize}`}
            className="shrink-0 -rotate-90"
            aria-hidden="true"
          >
            <circle
              cx={center}
              cy={center}
              r={radius}
              fill="none"
              stroke="currentColor"
              strokeOpacity="0.22"
              strokeWidth={strokeWidth}
            />
            <circle
              cx={center}
              cy={center}
              r={radius}
              fill="none"
              stroke="currentColor"
              strokeWidth={strokeWidth}
              strokeDasharray={circumference}
              strokeDashoffset={dashOffset}
              strokeLinecap="round"
              className="transition-[stroke-dashoffset] duration-300 ease-[var(--ease-out-expo)]"
            />
          </svg>
          {showCompactPct && (
            <span className="tabular-nums font-mono text-[11px] font-medium leading-none">
              {roundedPct}%
            </span>
          )}
        </button>
      </PopoverTrigger>

      <PopoverContent
        side="top"
        align="end"
        sideOffset={8}
        collisionPadding={12}
        initialFocus={false}
        finalFocus={false}
        aria-label={t("composer.contextWindowUsage")}
        className="w-[264px] rounded-[12px] p-3"
      >
        <div className="flex flex-col gap-2">
          {/* Header: quiet label + crisp percentage */}
          <div className="flex items-baseline justify-between gap-2">
            <span className="text-ink-primary truncate text-[13px] font-medium tracking-[-0.01em]">
              {t("composer.contextWindow")}
            </span>
            <span
              className={cn(
                "tabular-nums shrink-0 font-mono text-[13px] font-medium",
                isCritical
                  ? "text-signal-danger"
                  : isWarning
                    ? "text-signal-warning"
                    : "text-ink-primary",
              )}
            >
              {pct >= 10 || pct === 0 ? `${roundedPct}%` : `${pct.toFixed(1)}%`}
            </span>
          </div>

          {/* Ultra-fine 4px monochrome stacked bar with subtle 1.5px segment cuts & hover highlight */}
          <div className="flex flex-col gap-1">
            <div className="bg-surface-recessed flex h-[4px] w-full gap-[1.5px] overflow-hidden rounded-full">
              {visibleSegments.map((seg) => {
                const dimmed = hoveredCategory !== null && hoveredCategory !== seg.category;
                const safeSegPct = Number.isFinite(seg.percent) ? seg.percent : 0;
                return (
                  <div
                    key={seg.category}
                    style={{ width: `${Math.max(1, safeSegPct)}%` }}
                    className={cn(
                      "h-full transition-opacity duration-150",
                      segmentBarTone(seg.category),
                      dimmed && "opacity-25",
                    )}
                  />
                );
              })}
            </div>
            <div className="text-ink-muted tabular-nums flex items-center justify-between font-mono text-[11px]">
              <span>
                {formatTokenShort(usedTokens)} /{" "}
                {formatTokenShort(windowTokens)}
              </span>
              <span>
                {t("composer.contextLeft", { remaining: formatTokenShort(remainingTokens) })}
              </span>
            </div>
          </div>

          {/* Non-zero category breakdown (localized, scannable, hover-linked to progress bar) */}
          {visibleSegments.length > 0 && (
            <div
              className="border-border-subtle flex flex-col gap-0.5 border-t pt-1.5"
              onMouseLeave={() => setHoveredCategory(null)}
            >
              {visibleSegments.map((seg) => {
                const safePct = Number.isFinite(seg.percent) ? seg.percent : 0;
                const segPct = safePct >= 1 ? `${Math.round(safePct)}%` : "<1%";
                const active = hoveredCategory === seg.category;
                return (
                  <div
                    key={seg.category}
                    onMouseEnter={() => setHoveredCategory(seg.category)}
                    className={cn(
                      "flex items-center justify-between gap-2 rounded-[6px] px-1 py-0.5 text-[13px] leading-[18px] transition-colors",
                      active && "bg-accent/65",
                    )}
                  >
                    <span className="flex min-w-0 items-center gap-1.5">
                      <span
                        className={cn(
                          "size-1.5 shrink-0 rounded-full",
                          segmentDotTone(seg.category),
                        )}
                      />
                      <span className="text-ink-secondary truncate">
                        {resolveSegmentLabel(seg.category, seg.label, t)}
                      </span>
                    </span>
                    <span className="text-ink-muted tabular-nums flex shrink-0 items-baseline gap-1.5 font-mono text-[11px]">
                      <span>{formatTokenShort(seg.tokens)}</span>
                      <span className="text-ink-faint w-[30px] text-right text-[11px]">
                        {segPct}
                      </span>
                    </span>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      </PopoverContent>
    </Popover>
  );
});
