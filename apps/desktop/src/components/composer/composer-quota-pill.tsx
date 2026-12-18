import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/overlays";
import { Progress } from "@/components/ui/progress";
import { ProviderIcon } from "@/components/ui/provider-icons";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  findQuotaSnapshotForSlot,
  formatResetRemaining,
  getSlotResetAt,
  resolveActiveSlotForAgent,
} from "@/lib/accounts";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import {
  resolveQuotaPillPresentation,
  resolveQuotaSummary,
} from "@/lib/composer-footer-prefs";
import { useI18n } from "@/lib/i18n";
import { scheduleIdleTask } from "@/lib/idle-schedule";
import {
  type ProviderAccountSlot,
  type ProviderKind,
  type ProviderQuotaSnapshot,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { formatQuotaWindowLabel, groupQuotaWindows, resolveQuotaStatus } from "@/lib/usage-quotas";
import { cn } from "@/lib/utils";
import { useOrbitSelector } from "@/state/orbit-store";

const EMPTY_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = [];

const IDLE_PROBE_TTL_MS = 60_000;
const QUOTA_REVALIDATE_TTL_MS = 6_000;

const lastIdleProbeByHost = new Map<string, number>();
const lastQuotaProbeByHost = new Map<string, number>();

export interface ComposerQuotaPillProps {
  hostId: string;
  agentId: string | null;
  provider: ProviderKind | null | undefined;
  model?: string | null;
  compact?: boolean;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}

/**
 * Calm, read-only current provider quota indicator for `ComposerFooterBar`.
 * Shows a draining remaining-balance bar + localized remaining percentage (or credits) plus
 * a clean click-only popover breakdown by cadence window, automatically kept fresh via
 * `useAutoRevalidate`.
 */
export const ComposerQuotaPill = memo(function ComposerQuotaPill({
  hostId,
  agentId,
  provider,
  model = null,
  compact = false,
  open: controlledOpen,
  onOpenChange,
}: ComposerQuotaPillProps) {
  const { t } = useI18n();
  const allSlots = useOrbitSelector((s) => s.hostDetails[hostId]?.account_slots ?? EMPTY_SLOTS);
  const quotas = useOrbitSelector((s) => s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS);
  const pinnedSlotId = useOrbitSelector((s) => {
    if (!agentId) return null;
    const ag = s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
    return ag?.labels?.["orbit.account_slot_id"] ?? null;
  });
  const activeFailover = useOrbitSelector((s) =>
    agentId
      ? (s.hostDetails[hostId]?.active_failovers?.find((f) => f.agent_id === agentId) ?? null)
      : null,
  );

  const [internalOpen, setInternalOpen] = useState(false);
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

  // Passive initial quota & account-slot fetch when host has zero cached data yet.
  useEffect(() => {
    if (!hostId || !provider || (quotas.length > 0 && allSlots.length > 0)) return;
    return scheduleIdleTask(() => {
      if (allSlots.length === 0) {
        void orbitIpc.listAccountSlots(hostId).catch(() => null);
      }
      if (quotas.length === 0 && shouldRunWithTtl(lastIdleProbeByHost, hostId, IDLE_PROBE_TTL_MS)) {
        void orbitIpc.refreshQuotas(hostId).catch(() => null);
      }
    }, 1500);
  }, [hostId, provider, quotas.length, allSlots.length]);

  const revalidateQuotas = useCallback(async () => {
    if (!hostId) return;
    const tasks: Promise<unknown>[] = [];
    if (allSlots.length === 0) {
      tasks.push(orbitIpc.listAccountSlots(hostId).catch(() => null));
    }
    if (shouldRunWithTtl(lastQuotaProbeByHost, hostId, QUOTA_REVALIDATE_TTL_MS)) {
      tasks.push(orbitIpc.refreshQuotas(hostId).catch(() => null));
    }
    if (tasks.length > 0) {
      await Promise.all(tasks);
    }
  }, [hostId, allSlots.length]);

  const { markFresh } = useAutoRevalidate({
    scopeKey: hostId,
    enabled: Boolean(hostId && provider),
    revalidateOnFocus: true,
    focusCooldownMs: 30_000,
    pollIntervalMs: open ? 60_000 : 0,
    onRevalidate: revalidateQuotas,
  });

  const resetFormatters = useMemo(
    () => ({
      now: () => t("usage.now"),
      mins: (mins: number) => t("usage.durationMins", { mins }),
      hours: (hours: number) => t("usage.durationHours", { hours }),
      hoursMins: (hours: number, mins: number) => t("usage.durationHoursMins", { hours, mins }),
      days: (days: number) => t("usage.durationDays", { days }),
      daysHours: (days: number, hours: number) => t("usage.durationDaysHours", { days, hours }),
    }),
    [t],
  );

  const { activeSlot, snapshot, presentation, resetAtIso } = useMemo(() => {
    if (!provider) {
      return {
        activeSlot: null,
        snapshot: null,
        presentation: resolveQuotaPillPresentation({
          summary: null,
          isSlotExhausted: false,
          hasFailoverForSlot: false,
        }),
        resetAtIso: null,
      };
    }
    const providerSlots = allSlots.filter((sl) => sl.provider === provider);
    const slotHint = pinnedSlotId
      ? { provider, labels: { "orbit.account_slot_id": pinnedSlotId } }
      : { provider, labels: undefined };
    const slot = resolveActiveSlotForAgent(slotHint, providerSlots, activeFailover);
    const snap = slot
      ? findQuotaSnapshotForSlot(slot, quotas)
      : ((pinnedSlotId
          ? findQuotaSnapshotForSlot(
              {
                provider,
                slot_id: pinnedSlotId,
                is_system_default: pinnedSlotId === DEFAULT_ACCOUNT_SLOT_ID,
              },
              quotas,
            )
          : null) ??
        quotas.find(
          (q) =>
            q.provider === provider &&
            (!q.account_slot_id || q.account_slot_id === DEFAULT_ACCOUNT_SLOT_ID),
        ) ??
        quotas.find((q) => q.provider === provider) ??
        null);
    const status = snap ? resolveQuotaStatus(snap) : null;
    const resolvedSummary =
      snap && status === "ready" ? resolveQuotaSummary(snap, { provider, model }) : null;
    const slotCooldownActive = Boolean(
      slot?.cooldown_until &&
        !Number.isNaN(Date.parse(slot.cooldown_until)) &&
        Date.parse(slot.cooldown_until) > Date.now(),
    );
    const slotExplicitlyExhausted = slot?.auth_state === "exhausted" || slotCooldownActive;
    const hasFailoverForSlot = Boolean(
      activeFailover &&
        activeFailover.status !== "idle" &&
        (!activeFailover.current_slot_id ||
          !slot ||
          activeFailover.current_slot_id === slot.slot_id),
    );
    const resolvedPresentation = resolveQuotaPillPresentation({
      summary: resolvedSummary,
      isSlotExhausted: slotExplicitlyExhausted,
      hasFailoverForSlot,
    });
    const resetIso = slot ? getSlotResetAt(slot, quotas) : null;
    return {
      activeSlot: slot,
      snapshot: snap,
      presentation: resolvedPresentation,
      resetAtIso: resetIso,
    };
  }, [provider, model, allSlots, pinnedSlotId, quotas, activeFailover]);

  const windowGroups = useMemo(
    () => (open && snapshot ? groupQuotaWindows(snapshot.provider, snapshot.windows) : []),
    [open, snapshot],
  );
  const resetDuration = useMemo(
    () => (open && resetAtIso ? formatResetRemaining(resetAtIso, resetFormatters) : null),
    [open, resetAtIso, resetFormatters],
  );

  if (!hostId || !provider || !presentation.visible) {
    return null;
  }

  const { effectiveRemaining, creditsRemaining, isZeroExhausted, severity } = presentation;
  const providerLabel = formatProviderLabel(provider);
  const isDanger = severity === "danger";
  const isWarning = severity === "warning";
  const creditsLabel =
    creditsRemaining !== null
      ? t("usage.credits", {
          count: Number.isInteger(creditsRemaining)
            ? String(creditsRemaining)
            : creditsRemaining.toFixed(1),
        })
      : null;

  const ariaLabel =
    effectiveRemaining !== null
      ? t("composer.quotaPillAria", { provider: providerLabel, percent: effectiveRemaining })
      : t("composer.quotaCreditsAria", { provider: providerLabel, credits: creditsLabel ?? "" });

  return (
    <Popover
      open={open}
      onOpenChange={(nextOpen) => {
        setOpen(nextOpen);
        if (nextOpen) {
          markFresh();
          void revalidateQuotas();
        }
      }}
    >
      <PopoverTrigger asChild>
        <button
          type="button"
          data-slot="composer-quota-pill"
          aria-expanded={open}
          aria-label={ariaLabel}
          className={cn(
            "inline-flex h-[24px] shrink-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 font-mono text-[11px] leading-none tabular-nums transition-colors",
            isZeroExhausted
              ? "bg-signal-warning-bg text-signal-warning hover:opacity-90"
              : isDanger
                ? cn(
                    "text-signal-danger",
                    open ? "bg-surface-recessed" : "hover:bg-surface-recessed/80",
                  )
                : isWarning
                  ? cn(
                      "text-signal-warning",
                      open ? "bg-surface-recessed" : "hover:bg-surface-recessed/80",
                    )
                  : open
                    ? "bg-surface-recessed text-ink-primary"
                    : "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed/80",
          )}
        >
          {effectiveRemaining !== null ? (
            <>
              {!compact && (
                <span
                  aria-hidden="true"
                  className="bg-surface-recessed relative h-[3.5px] w-[18px] shrink-0 overflow-hidden rounded-full"
                >
                  <span
                    style={{ width: `${Math.min(100, Math.max(0, effectiveRemaining))}%` }}
                    className={cn(
                      "block h-full rounded-full transition-[width] duration-300 ease-[var(--ease-out-expo)]",
                      isDanger
                        ? "bg-signal-danger"
                        : isWarning
                          ? "bg-signal-warning"
                          : "bg-foreground/50",
                    )}
                  />
                </span>
              )}
              <span className="whitespace-nowrap">
                {compact
                  ? `${effectiveRemaining}%`
                  : t("accounts.remainingPct", { pct: effectiveRemaining })}
              </span>
            </>
          ) : (
            <span className="whitespace-nowrap">{creditsLabel}</span>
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
        aria-label={t("composer.quotaPopoverTitle", { provider: providerLabel })}
        className="w-[276px] rounded-[12px] p-3"
      >
        <div className="flex flex-col gap-2.5">
          {/* Header */}
          <div className="flex min-w-0 items-center gap-1.5">
            <ProviderIcon provider={provider} className="size-[13.5px] shrink-0" />
            <span className="text-ink-primary truncate text-[13px] font-medium tracking-[-0.01em]">
              {t("composer.quotaPopoverTitle", { provider: providerLabel })}
            </span>
          </div>

          {/* Window breakdown */}
          {windowGroups.length > 0 ? (
            <div className="border-border-subtle flex flex-col gap-2.5 border-t pt-2">
              {windowGroups.map((groupItem, groupIdx) => (
                <div
                  key={groupItem.group ?? `__default_${groupIdx}`}
                  className="flex flex-col gap-2"
                >
                  {groupItem.group && (
                    <span className="text-ink-faint text-[10.5px] font-medium tracking-[0.02em] uppercase">
                      {groupItem.group}
                    </span>
                  )}
                  {groupItem.windows.map((parsed, wIdx) => {
                    const w = parsed.window;
                    const displayLabel = formatQuotaWindowLabel(parsed, t);
                    const isUnknown = Boolean(w.unknown) || !Number.isFinite(w.used_percent);
                    const remainingPct = isUnknown
                      ? null
                      : Math.round(Math.max(0, Math.min(100, 100 - w.used_percent)));
                    const rowDanger = remainingPct !== null && remainingPct <= 10;
                    const rowWarn = remainingPct !== null && !rowDanger && remainingPct <= 25;
                    const rowReset = w.resets_at
                      ? formatResetRemaining(w.resets_at, resetFormatters)
                      : null;
                    return (
                      <div key={`${parsed.rawLabel}::${wIdx}`} className="flex flex-col gap-1">
                        <div className="flex items-baseline justify-between gap-2 text-[11px] leading-[16px]">
                          <span className="text-ink-secondary min-w-0 truncate">{displayLabel}</span>
                          <span
                            className={cn(
                              "shrink-0 font-mono font-medium tabular-nums",
                              isUnknown
                                ? "text-ink-muted"
                                : rowDanger
                                  ? "text-signal-danger"
                                  : rowWarn
                                    ? "text-signal-warning"
                                    : "text-ink-primary",
                            )}
                          >
                            {remainingPct !== null
                              ? t("accounts.remainingPct", { pct: remainingPct })
                              : "—"}
                          </span>
                        </div>
                        <Progress
                          value={remainingPct ?? 0}
                          max={100}
                          aria-label={`${providerLabel} ${displayLabel}`}
                          className="h-[4px]"
                          indicatorClassName={
                            rowDanger
                              ? "bg-signal-danger"
                              : rowWarn
                                ? "bg-signal-warning"
                                : "bg-ink-secondary"
                          }
                        />
                        {rowReset && (
                          <span className="text-ink-faint text-[10.5px] leading-tight">
                            {t("usage.resetsIn", { duration: rowReset })}
                          </span>
                        )}
                      </div>
                    );
                  })}
                </div>
              ))}
            </div>
          ) : isZeroExhausted ? (
            <div className="border-border-subtle flex items-center justify-between gap-2 border-t pt-2 text-[11px]">
              <span className="text-signal-warning font-medium">
                {t("accounts.statusExhausted")}
              </span>
              {resetDuration && (
                <span className="text-ink-faint font-mono text-[10.5px] tabular-nums">
                  {t("usage.resetsIn", { duration: resetDuration })}
                </span>
              )}
            </div>
          ) : activeSlot && activeSlot.auth_state !== "ready" ? (
            <div className="border-border-subtle text-signal-warning border-t pt-2 text-[11px]">
              {t("accounts.statusExhausted")}
            </div>
          ) : null}

          {/* Credits summary if available */}
          {creditsLabel && (
            <div className="border-border-subtle flex items-baseline justify-between gap-2 border-t pt-2 text-[11px] leading-[16px]">
              <span className="text-ink-muted">{providerLabel}</span>
              <span className="text-ink-primary font-mono font-medium tabular-nums">
                {creditsLabel}
              </span>
            </div>
          )}
        </div>
      </PopoverContent>
    </Popover>
  );
});
