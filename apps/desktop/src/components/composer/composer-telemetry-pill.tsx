import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Database, Gauge } from "lucide-react";
import { ComposerFooterMetricToggles } from "@/components/composer/composer-footer-metric-toggles";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/overlays";
import {
  type FooterDensityTier,
  computeAverageTtftMs,
  computeCacheHitPercent,
  computeTotalTokens,
  formatCompactTokens,
  formatCostUsd,
  formatExactTokens,
  formatTpsLabel,
  formatTtftLabel,
  isComposerFooterMetricsCustomized,
  resolveEffectiveSessionStats,
  splitDurationParts,
} from "@/lib/composer-footer-prefs";
import { type MessageKey, type TranslationParams, useI18n } from "@/lib/i18n";
import { scheduleIdleTask } from "@/lib/idle-schedule";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

type SettledPhase = "running" | "idle" | "awaiting_permission" | "error" | "none";
export type TelemetryPopoverPanel = "stats" | "tokens";
type PanelKind = TelemetryPopoverPanel;
type TranslateFn = (key: MessageKey, params?: TranslationParams) => string;

function formatLocalizedDuration(
  ms: number | null | undefined,
  t: TranslateFn,
): string | null {
  const parts = splitDurationParts(ms);
  if (!parts) return null;
  switch (parts.kind) {
    case "ms":
      return t("composer.durationMs", { ms: parts.ms });
    case "sec":
      return t("composer.durationSec", { sec: parts.sec });
    case "minSec":
      return t("composer.durationMinSec", { mins: parts.mins, secs: parts.secs });
    case "hourMin":
      return t("composer.durationHourMin", { hours: parts.hours, mins: parts.mins });
  }
}

function formatTurnsLabel(turns: number, t: TranslateFn): string {
  return turns === 1
    ? t("composer.turnSingular")
    : t("composer.turnPlural", { count: turns });
}

function formatStepsLabel(steps: number, t: TranslateFn): string {
  return steps === 1
    ? t("composer.stepSingular")
    : t("composer.stepPlural", { count: steps });
}

function formatRoundsSteps(turns: number, steps: number, t: TranslateFn): string | null {
  if (turns <= 0 && steps <= 0) return null;
  const effectiveTurns = turns > 0 ? turns : 1;
  const turnsLabel = formatTurnsLabel(effectiveTurns, t);
  if (steps <= 0) return turnsLabel;
  return t("composer.turnsStepsPair", {
    turns: turnsLabel,
    steps: formatStepsLabel(steps, t),
  });
}

function TelemetryKvRow({
  label,
  value,
  valueClassName,
}: {
  label: string;
  value: string;
  valueClassName?: string;
}) {
  return (
    <div className="flex items-baseline justify-between gap-3 text-[12px] leading-[22px]">
      <span className="text-ink-muted truncate">{label}</span>
      <span
        className={cn(
          "text-ink-primary shrink-0 font-mono text-[11.5px] tabular-nums",
          valueClassName,
        )}
      >
        {value}
      </span>
    </div>
  );
}

/**
 * Dual DeepSeek/OMP-inspired external footer telemetry pills (`Session Stats` + `Token Usage & Cost`).
 * Uses pure click-to-toggle popovers and supports optional controlled panel state so sibling footer
 * popovers stay mutually exclusive.
 */
export const ComposerTelemetryPill = memo(function ComposerTelemetryPill({
  hostId,
  agentId,
  densityTier,
  hideNonTelemetryToggles = false,
  activePanel: controlledActivePanel,
  onPanelOpenChange,
}: {
  hostId: string;
  agentId: string | null;
  densityTier: FooterDensityTier;
  hideNonTelemetryToggles?: boolean;
  activePanel?: TelemetryPopoverPanel | null;
  onPanelOpenChange?: (panel: TelemetryPopoverPanel, nextOpen: boolean) => void;
}) {
  const { t } = useI18n();
  const prefs = useOrbitSelector((s) => s.composerFooterMetrics);
  const scopeKey = hostId && agentId ? `${hostId}::${agentId}` : null;
  const snapshot = useOrbitSelector((s) =>
    scopeKey ? (s.sessionTelemetryByScope[scopeKey] ?? null) : null,
  );
  const agentTelemetryKey = useOrbitSelector((s): string => {
    if (!hostId || !agentId) return "none\0";
    const detail = s.hostDetails[hostId];
    const ag = detail?.agents.find((a) => a.agent_id === agentId);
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
      s.fleet.hosts.find((h) => h.host_id === hostId)?.connection_state;
    const hostOnline =
      connState === "online_direct" || connState === "online_relay" ? "1" : "0";
    // Skip `s.stages` during active streaming so `TOPIC_BIT.stage` does not wake this pill on every frame.
    const effectiveSeq =
      phase === "running"
        ? 0
        : Math.max(
            ag.latest_seq ?? 0,
            s.stages[`${hostId}::${agentId}`]?.latest_seq ?? 0,
          );
    return `${phase}\0${ag.model ?? ""}\0${effectiveSeq}\0${hostOnline}`;
  });

  const [agentPhaseRaw, activeModelRaw, latestSeqRaw, hostOnlineRaw] =
    agentTelemetryKey.split("\0");
  const agentPhase = (agentPhaseRaw || "none") as SettledPhase;
  const latestSeq = Number(latestSeqRaw) || 0;
  const hostOnline = hostOnlineRaw === "1";

  const [internalPanel, setInternalPanel] = useState<PanelKind | null>(null);
  const activePanel =
    controlledActivePanel !== undefined ? controlledActivePanel : internalPanel;
  const onPanelOpenChangeRef = useRef(onPanelOpenChange);
  onPanelOpenChangeRef.current = onPanelOpenChange;
  const handlePanelOpenChange = useCallback((panel: PanelKind, nextOpen: boolean) => {
    if (onPanelOpenChangeRef.current) {
      onPanelOpenChangeRef.current(panel, nextOpen);
    } else {
      setInternalPanel((cur) => (nextOpen ? panel : cur === panel ? null : cur));
    }
  }, []);

  const prevPhaseRef = useRef<SettledPhase>(agentPhase);
  const prevModelRef = useRef<string>(activeModelRaw ?? "");
  const prevSeqRef = useRef<number>(latestSeq);
  const prevOnlineRef = useRef<boolean>(hostOnline);

  // Reset uncontrolled state and lazily fetch telemetry on session switch.
  useEffect(() => {
    if (!onPanelOpenChangeRef.current) {
      setInternalPanel(null);
    }
    prevPhaseRef.current = agentPhase;
    prevModelRef.current = activeModelRaw ?? "";
    prevSeqRef.current = latestSeq;
    prevOnlineRef.current = hostOnline;
    if (!hostId || !agentId) return;
    return scheduleIdleTask(() => {
      void orbitActions.refreshSessionTelemetry(hostId, agentId);
    }, 800);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hostId, agentId]);

  // Refresh authoritatively when turn settles, model switches, seq advances, or host reconnects.
  useEffect(() => {
    const prevPhase = prevPhaseRef.current;
    const prevModel = prevModelRef.current;
    const prevSeq = prevSeqRef.current;
    const prevOnline = prevOnlineRef.current;
    prevPhaseRef.current = agentPhase;
    prevModelRef.current = activeModelRaw ?? "";
    prevSeqRef.current = latestSeq;
    prevOnlineRef.current = hostOnline;
    if (!hostId || !agentId) return;
    const isSettled =
      agentPhase === "idle" ||
      agentPhase === "awaiting_permission" ||
      agentPhase === "error";
    const modelChanged = prevModel !== (activeModelRaw ?? "");
    const reconnected = !prevOnline && hostOnline;
    const settledAdvanced = isSettled && (prevPhase !== agentPhase || prevSeq !== latestSeq);
    if (settledAdvanced || modelChanged || reconnected) {
      void orbitActions.refreshSessionTelemetry(hostId, agentId);
    }
  }, [agentPhase, activeModelRaw, latestSeq, hostOnline, hostId, agentId]);

  const turn = snapshot?.last_turn ?? null;
  const stats = useMemo(() => resolveEffectiveSessionStats(snapshot), [snapshot]);
  const isStreaming = Boolean(turn?.is_streaming);

  const effectiveTps = stats?.output_tps ?? turn?.output_tps ?? null;
  const isEstimatedTps = Boolean(isStreaming && turn?.is_estimated);
  const tpsInlineStr = formatTpsLabel(effectiveTps, isEstimatedTps);
  const tpsPopoverStr = formatTpsLabel(effectiveTps, false);
  const avgTtftMs = stats
    ? computeAverageTtftMs(stats.ttft_sum_ms, stats.ttft_samples, turn?.ttft_ms)
    : null;
  const avgTtftShortStr = formatTtftLabel(avgTtftMs);
  const roundsStepsHeader = stats
    ? formatRoundsSteps(stats.turns, stats.steps, t)
    : null;

  const statsSummary = useMemo(() => {
    if (!stats) return "";
    const parts: string[] = [];
    if (densityTier === "full" && roundsStepsHeader && (prefs.tps || prefs.ttft)) {
      parts.push(roundsStepsHeader);
    }
    if (prefs.tps && tpsInlineStr) {
      parts.push(tpsInlineStr);
    }
    if (prefs.ttft && avgTtftShortStr && (densityTier === "full" || parts.length === 0)) {
      parts.push(`TTFT ${avgTtftShortStr}`);
    }
    if (densityTier === "medium" || densityTier === "compact") {
      return parts.slice(0, 1).join(" · ");
    }
    return parts.join(" · ");
  }, [stats, densityTier, roundsStepsHeader, prefs.tps, prefs.ttft, tpsInlineStr, avgTtftShortStr]);

  const totalTokens = stats
    ? computeTotalTokens(
        stats.input_tokens,
        stats.output_tokens,
        stats.cache_read_tokens,
        stats.cache_write_tokens,
      )
    : 0;
  const cacheHitPct = stats
    ? (stats.cache_hit_pct ??
      computeCacheHitPercent(
        stats.input_tokens,
        stats.cache_read_tokens,
        stats.cache_write_tokens,
      ))
    : null;
  const latestCacheHitPct = stats?.latest_cache_hit_pct ?? null;
  const showLatestCacheHit =
    stats !== null &&
    latestCacheHitPct !== null &&
    (stats.steps > 1 || stats.turns > 1 || latestCacheHitPct !== cacheHitPct);
  const cacheResetCount = stats?.cache_reset_count ?? 0;
  const costStr = stats ? formatCostUsd(stats.cost_usd) : null;
  const savingsStr = stats ? formatCostUsd(stats.cache_savings_usd) : null;

  const tokensSummary = useMemo(() => {
    if (!stats || (totalTokens <= 0 && !costStr)) return "";
    const parts: string[] = [];
    if (prefs.tokens && totalTokens > 0) {
      const compact = formatCompactTokens(totalTokens);
      parts.push(densityTier === "full" ? `${compact} tok` : compact);
    }
    if (prefs.cache && cacheHitPct !== null && densityTier !== "compact") {
      parts.push(
        densityTier === "full"
          ? t("composer.inlineCacheHit", { percent: cacheHitPct })
          : `${cacheHitPct}%`,
      );
    }
    if (prefs.cost && costStr && densityTier !== "compact") {
      parts.push(`${stats.cost_is_official ? "" : "≈ "}${costStr}`);
    }
    if (densityTier === "compact") return parts.slice(0, 1).join(" · ");
    if (densityTier === "medium") return parts.slice(0, 2).join(" · ");
    return parts.join(" · ");
  }, [stats, totalTokens, costStr, prefs.tokens, prefs.cache, prefs.cost, cacheHitPct, densityTier, t]);

  const hasTelemetry = Boolean(hostId && agentId && snapshot && stats);
  const anyTelemetryEnabled =
    prefs.tps || prefs.ttft || prefs.tokens || prefs.cache || prefs.cost;
  const showTokensPill = hasTelemetry && Boolean(tokensSummary);
  const showStatsPill =
    hasTelemetry &&
    (Boolean(statsSummary) || (!anyTelemetryEnabled && !showTokensPill));

  useEffect(() => {
    if (activePanel === "stats" && !showStatsPill) {
      handlePanelOpenChange("stats", false);
    } else if (activePanel === "tokens" && !showTokensPill) {
      handlePanelOpenChange("tokens", false);
    }
  }, [activePanel, showStatsPill, showTokensPill, handlePanelOpenChange]);

  if (!stats || (!showStatsPill && !showTokensPill)) {
    return null;
  }

  const customized = isComposerFooterMetricsCustomized(prefs);
  const modelDurationStr = formatLocalizedDuration(stats.model_duration_ms, t) ?? "—";
  const toolDurationStr = formatLocalizedDuration(stats.tool_duration_ms, t) ?? "—";
  const avgTtftDurationStr = formatLocalizedDuration(avgTtftMs, t) ?? "—";
  const statsTpsValueStr = tpsPopoverStr
    ? isEstimatedTps
      ? t("composer.telemetrySpeedEstimated", { speed: tpsPopoverStr })
      : tpsPopoverStr
    : "—";

  const customizerSection = (
    <div className="border-border-subtle flex flex-col gap-1.5 border-t pt-2">
      <div className="flex items-center justify-between gap-2">
        <span className="text-ink-faint text-[10.5px] font-medium tracking-[0.02em] uppercase">
          {t("composer.telemetryFooterDisplay")}
        </span>
        {customized && (
          <button
            type="button"
            onClick={() => orbitActions.resetComposerFooterMetrics()}
            className="text-ink-muted hover:text-ink-primary cursor-pointer text-[11px] transition-colors"
          >
            {t("composer.telemetryReset")}
          </button>
        )}
      </div>
      <ComposerFooterMetricToggles
        prefs={prefs}
        variant="popover"
        hideNonTelemetryItems={hideNonTelemetryToggles}
      />
    </div>
  );

  return (
    <div className="flex shrink-0 items-center gap-1">
      {showStatsPill && (
        <Popover
          open={activePanel === "stats"}
          onOpenChange={(nextOpen) => {
            handlePanelOpenChange("stats", nextOpen);
            if (nextOpen && hostId && agentId) {
              void orbitActions.refreshSessionTelemetry(hostId, agentId);
            }
          }}
        >
          <PopoverTrigger asChild>
            <button
              type="button"
              data-slot="composer-stats-pill"
              aria-expanded={activePanel === "stats"}
              aria-label={
                statsSummary
                  ? `${t("composer.sessionStatsTitle")}: ${statsSummary}`
                  : t("composer.sessionStatsTitle")
              }
              className={cn(
                "inline-flex h-[24px] shrink-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 font-mono text-[11px] leading-none tabular-nums transition-colors",
                activePanel === "stats"
                  ? "bg-surface-recessed text-ink-primary"
                  : "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed/80",
              )}
            >
              {isStreaming && (
                <span
                  aria-hidden="true"
                  className="bg-signal-success/80 size-[5px] shrink-0 animate-pulse rounded-full motion-reduce:animate-none"
                />
              )}
              <Gauge className="size-[12px] shrink-0 stroke-[1.75]" />
              {statsSummary && (
                <span className="whitespace-nowrap">{statsSummary}</span>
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
            aria-label={t("composer.sessionStatsTitle")}
            className="w-[276px] rounded-[12px] p-3"
          >
            <div className="flex flex-col gap-2.5">
              {/* Header */}
              <div className="border-border-subtle flex items-center justify-between gap-2 border-b pb-2">
                <div className="flex min-w-0 items-center gap-1.5">
                  <Gauge className="text-ink-primary size-[13.5px] shrink-0 stroke-[1.75]" />
                  <span className="text-ink-primary truncate text-[13px] font-medium tracking-[-0.01em]">
                    {t("composer.sessionStatsTitle")}
                  </span>
                  {isStreaming && (
                    <span className="bg-surface-recessed text-ink-secondary inline-flex shrink-0 items-center gap-1 rounded-full px-1.5 py-0.5 font-mono text-[10px] leading-none">
                      <span className="bg-signal-success/85 size-[5px] rounded-full" />
                      {t("composer.telemetryLiveBadge")}
                    </span>
                  )}
                </div>
                {roundsStepsHeader && (
                  <span className="text-ink-primary shrink-0 font-mono text-[12px] font-medium tabular-nums">
                    {roundsStepsHeader}
                  </span>
                )}
              </div>

              {/* Metrics Breakdown */}
              <div className="flex flex-col gap-0.5">
                <TelemetryKvRow label={t("composer.modelDuration")} value={modelDurationStr} />
                <TelemetryKvRow label={t("composer.toolDuration")} value={toolDurationStr} />
                <TelemetryKvRow label={t("composer.avgTtft")} value={avgTtftDurationStr} />
                <TelemetryKvRow label={t("composer.outputSpeedTps")} value={statsTpsValueStr} />
              </div>

              {customizerSection}
            </div>
          </PopoverContent>
        </Popover>
      )}

      {showTokensPill && (
        <Popover
          open={activePanel === "tokens"}
          onOpenChange={(nextOpen) => {
            handlePanelOpenChange("tokens", nextOpen);
            if (nextOpen && hostId && agentId) {
              void orbitActions.refreshSessionTelemetry(hostId, agentId);
            }
          }}
        >
          <PopoverTrigger asChild>
            <button
              type="button"
              data-slot="composer-tokens-pill"
              aria-expanded={activePanel === "tokens"}
              aria-label={`${t("composer.tokenUsageTitle")}: ${tokensSummary}`}
              className={cn(
                "inline-flex h-[24px] shrink-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 font-mono text-[11px] leading-none tabular-nums transition-colors",
                activePanel === "tokens"
                  ? "bg-surface-recessed text-ink-primary"
                  : "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed/80",
              )}
            >
              <Database className="size-[12px] shrink-0 stroke-[1.75]" />
              <span className="whitespace-nowrap">{tokensSummary}</span>
            </button>
          </PopoverTrigger>

          <PopoverContent
            side="top"
            align="end"
            sideOffset={8}
            collisionPadding={12}
            initialFocus={false}
            finalFocus={false}
            aria-label={t("composer.tokenUsageTitle")}
            className="w-[276px] rounded-[12px] p-3"
          >
            <div className="flex flex-col gap-2.5">
              {/* Header */}
              <div className="border-border-subtle flex items-center justify-between gap-2 border-b pb-2">
                <div className="flex min-w-0 items-center gap-1.5">
                  <Database className="text-ink-primary size-[13.5px] shrink-0 stroke-[1.75]" />
                  <span className="text-ink-primary truncate text-[13px] font-medium tracking-[-0.01em]">
                    {t("composer.tokenUsageTitle")}
                  </span>
                </div>
                <span className="text-ink-primary shrink-0 font-mono text-[12px] font-medium tabular-nums">
                  {`${formatExactTokens(totalTokens)} tok`}
                </span>
              </div>

              {/* Token Buckets */}
              <div className="flex flex-col gap-0.5">
                {cacheHitPct !== null && (
                  <TelemetryKvRow
                    label={t("composer.telemetryCacheHit")}
                    value={`${cacheHitPct}%`}
                  />
                )}
                {showLatestCacheHit && (
                  <TelemetryKvRow
                    label={t("composer.telemetryLatestCacheHit")}
                    value={`${latestCacheHitPct}%`}
                  />
                )}
                {cacheResetCount > 0 && (
                  <TelemetryKvRow
                    label={t("composer.telemetryCacheResets")}
                    value={String(cacheResetCount)}
                    valueClassName="text-signal-warning"
                  />
                )}
                <TelemetryKvRow
                  label={t("composer.uncachedInput")}
                  value={`${formatExactTokens(stats.input_tokens)} tok`}
                />
                {(stats.cache_read_tokens > 0 || stats.cache_write_tokens > 0) && (
                  <TelemetryKvRow
                    label={t("composer.cacheRead")}
                    value={`${formatExactTokens(stats.cache_read_tokens)} tok`}
                  />
                )}
                {stats.cache_write_tokens > 0 && (
                  <TelemetryKvRow
                    label={t("composer.cacheWrite")}
                    value={`${formatExactTokens(stats.cache_write_tokens)} tok`}
                  />
                )}
                <TelemetryKvRow
                  label={t("composer.outputTokens")}
                  value={`${formatExactTokens(stats.output_tokens)} tok`}
                />
              </div>

              {/* OMP Cost & Cache Savings */}
              {(costStr || savingsStr) && (
                <div className="border-border-subtle flex flex-col gap-0.5 border-t pt-2">
                  {costStr && (
                    <TelemetryKvRow
                      label={
                        stats.cost_is_official
                          ? t("composer.officialCost")
                          : t("composer.telemetryEstCost")
                      }
                      value={`${stats.cost_is_official ? "" : "≈ "}${costStr}`}
                    />
                  )}
                  {savingsStr && (
                    <TelemetryKvRow
                      label={t("composer.telemetryCacheSavings")}
                      value={savingsStr}
                    />
                  )}
                </div>
              )}

              {customizerSection}
            </div>
          </PopoverContent>
        </Popover>
      )}
    </div>
  );
});
