import { memo, useCallback, useMemo, useState } from "react";
import {
  AlertTriangle,
  ArrowRightLeft,
  Plus,
  RefreshCw,
  RotateCw,
} from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { Button } from "@/components/ui/button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  formatResetRemaining,
  resolveEffectiveFailoverCandidates,
  resolveRefreshLoginTargetSlot,
} from "@/lib/accounts";
import { useI18n } from "@/lib/i18n";
import {
  type ConversationFailoverState,
  type FailoverReconcileAction,
  type ProviderAccountSlot,
  type ProviderQuotaSnapshot,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { getOrbitState, orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = [];

export interface QuotaFailoverStripProps {
  hostId: string;
  agentId: string;
  failover: ConversationFailoverState | null;
  slotCountForProvider: number;
  compact?: boolean;
}

export const QuotaFailoverStrip = memo(function QuotaFailoverStrip({
  hostId,
  agentId,
  failover,
  slotCountForProvider,
  compact = false,
}: QuotaFailoverStripProps) {
  const { t } = useI18n();
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [loginOpen, setLoginOpen] = useState(false);
  const allSlots = useOrbitSelector((s) => s.hostDetails[hostId]?.account_slots ?? EMPTY_SLOTS);
  const quotas = useOrbitSelector((s) => s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS);
  const defaultAccountLabel = t("accounts.defaultLabel");
  const effectiveCandidates = useMemo(
    () => resolveEffectiveFailoverCandidates(failover, allSlots, quotas, defaultAccountLabel),
    [allSlots, defaultAccountLabel, failover, quotas],
  );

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

  const handleSwitch = useCallback(
    async (targetSlotId: string | null, resumePartialTurn: boolean, successLabel?: string) => {
      if (busyKey || !hostId || !agentId) return;
      const key = `switch:${targetSlotId ?? "auto"}`;
      setBusyKey(key);
      try {
        const res = await orbitIpc.switchConversationAccount(
          hostId,
          agentId,
          targetSlotId,
          resumePartialTurn,
        );
        if (res && successLabel) {
          orbitActions.showToast(
            res.deferred
              ? t("accounts.switchDeferredToast", { label: successLabel })
              : res.transfer_tier === "tier2_credential_reload"
                ? t("accounts.reloadedToast", { label: successLabel })
                : res.transfer_tier === "tier2_tail_handoff"
                  ? t("accounts.switchedRestoredToast", { label: successLabel })
                  : t("accounts.switchedToast", { label: successLabel }),
          );
        }
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setBusyKey(null);
      }
    },
    [agentId, busyKey, hostId, t],
  );

  const handleReconcile = useCallback(
    async (action: FailoverReconcileAction) => {
      if (busyKey || !hostId || !agentId) return;
      const key = `reconcile:${action}`;
      setBusyKey(key);
      try {
        await orbitIpc.reconcileConversationFailover(hostId, agentId, action);
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setBusyKey(null);
      }
    },
    [agentId, busyKey, hostId],
  );

  const handleRefreshLogin = useCallback(async () => {
    if (busyKey || !hostId || !failover) return;
    setBusyKey("refresh");
    try {
      const [, slotsSnap] = await Promise.all([
        orbitIpc.refreshQuotas(hostId).catch(() => null),
        orbitIpc.listAccountSlots(hostId).catch(() => null),
      ]);
      const latestQuotas = getOrbitState().hostDetails[hostId]?.quotas ?? quotas;
      const latestSlots = slotsSnap?.slots ?? allSlots;
      const targetSlotId = resolveRefreshLoginTargetSlot(failover, latestSlots, latestQuotas);
      if (targetSlotId) {
        await orbitIpc.switchConversationAccount(
          hostId,
          agentId,
          targetSlotId,
          failover.status === "paused_partial_turn",
        );
      }
    } catch (err) {
      orbitActions.showToast(String(err));
    } finally {
      setBusyKey(null);
    }
  }, [agentId, allSlots, busyKey, failover, hostId, quotas]);

  if (!failover) {
    return null;
  }

  if (failover.status === "idle") {
    const pendingSlotId = failover.pending_switch_slot_id;
    if (!pendingSlotId) return null;
    const pendingSlot = allSlots.find((sl) => sl.slot_id === pendingSlotId) ?? null;
    const pendingLabel = pendingSlot
      ? pendingSlot.label || pendingSlot.account_email || defaultAccountLabel
      : pendingSlotId;
    return (
      <div className={cn("pb-2", compact ? "px-3" : "px-[24px]")}>
        <div
          data-slot="quota-failover-strip"
          className="composer-queue-surface border-border-default bg-surface-raised mx-auto flex w-full max-w-[var(--orbit-stage-max-w,740px)] flex-wrap items-center justify-between gap-3 rounded-2xl border px-3.5 py-2"
        >
          <span className="text-ink-primary text-[12.5px] font-medium">
            {t("accounts.switchPendingBanner", { label: pendingLabel })}
          </span>
          <div className="flex items-center gap-1.5">
            <Button
              size="sm"
              variant="outline"
              disabled={Boolean(busyKey)}
              onClick={async () => {
                setBusyKey("pending:now");
                try {
                  const res = await orbitIpc.switchConversationAccount(
                    hostId,
                    agentId,
                    pendingSlotId,
                    false,
                    "interrupt_now",
                  );
                  if (res) {
                    orbitActions.showToast(
                      res.transfer_tier === "tier2_tail_handoff"
                        ? t("accounts.switchedRestoredToast", { label: pendingLabel })
                        : t("accounts.switchedToast", { label: pendingLabel }),
                    );
                  }
                } catch (err) {
                  orbitActions.showToast(String(err));
                } finally {
                  setBusyKey(null);
                }
              }}
            >
              {t("accounts.switchNowAction")}
            </Button>
            <Button
              size="sm"
              variant="ghost"
              disabled={Boolean(busyKey)}
              onClick={async () => {
                setBusyKey("pending:cancel");
                try {
                  const res = await orbitIpc.switchConversationAccount(
                    hostId,
                    agentId,
                    null,
                    false,
                    "cancel_pending",
                  );
                  if (res?.transfer_tier === "cancelled_pending") {
                    orbitActions.showToast(t("accounts.switchCancelledToast"));
                  }
                } catch (err) {
                  orbitActions.showToast(String(err));
                } finally {
                  setBusyKey(null);
                }
              }}
            >
              {t("accounts.cancelSwitchAction")}
            </Button>
          </div>
        </div>
      </div>
    );
  }

  const providerLabel = formatProviderLabel(failover.provider);
  const resetDuration = formatResetRemaining(failover.earliest_reset_at, resetFormatters);
  const isDanger = failover.status === "all_exhausted" || failover.status === "delivery_uncertain";
  const isReloginDetected = Boolean(failover.default_credential_changed);
  const detectedAccount =
    failover.detected_default_account ?? effectiveCandidates[0]?.label ?? providerLabel;
  const effectiveSignedInCount = Math.max(1, slotCountForProvider);
  const isPausedPartial = failover.status === "paused_partial_turn";

  const headline = (() => {
    if (isReloginDetected) {
      return t("failover.reloginDetected", {
        provider: providerLabel,
        account: detectedAccount,
      });
    }
    switch (failover.status) {
      case "burst_backoff":
        return t("failover.burstBackoff", { count: String(failover.burst_retries) });
      case "offer_available":
        return resetDuration
          ? t("failover.offerAvailableReset", { provider: providerLabel, duration: resetDuration })
          : t("failover.offerAvailable", { provider: providerLabel });
      case "switching":
        return t("failover.switching");
      case "paused_partial_turn":
        return failover.partial_turn_summary || t("failover.pausedPartialTurn");
      case "delivery_uncertain":
        return t("failover.deliveryUncertain");
      case "all_exhausted":
        if (resetDuration) {
          return t("failover.allExhaustedAt", { provider: providerLabel, time: resetDuration });
        }
        return effectiveSignedInCount > 1
          ? t("failover.allExhaustedPlural", {
              provider: providerLabel,
              count: String(effectiveSignedInCount),
            })
          : t("failover.allExhausted", {
              provider: providerLabel,
              count: String(effectiveSignedInCount),
            });
      default:
        return t("failover.offerAvailable", { provider: providerLabel });
    }
  })();

  const subline = (() => {
    if (failover.status === "all_exhausted" && resetDuration) {
      return effectiveSignedInCount > 1
        ? t("failover.allExhaustedPlural", {
            provider: providerLabel,
            count: String(effectiveSignedInCount),
          })
        : t("failover.allExhausted", {
            provider: providerLabel,
            count: String(effectiveSignedInCount),
          });
    }
    if (
      failover.detail &&
      failover.status !== "paused_partial_turn" &&
      failover.status !== "offer_available" &&
      failover.status !== "all_exhausted" &&
      !isReloginDetected
    ) {
      return failover.detail;
    }
    return null;
  })();

  return (
    <>
      <div className={cn("pb-2", compact ? "px-3" : "px-[24px]")}>
        <div
          data-slot="quota-failover-strip"
          className="composer-queue-surface border-border-default bg-surface-raised mx-auto flex w-full max-w-[var(--orbit-stage-max-w,740px)] flex-wrap items-center justify-between gap-3 rounded-2xl border px-3.5 py-2.5"
        >
          <div className="flex min-w-0 flex-1 items-start gap-2.5 text-[13px]">
            <span className="flex h-[1lh] shrink-0 items-center">
              {failover.status === "switching" ? (
                <OrbitSpinner size={13} />
              ) : (
                <AlertTriangle
                  className={cn(
                    "size-[14px]",
                    isDanger ? "text-signal-danger" : "text-signal-warning",
                  )}
                  aria-hidden="true"
                />
              )}
            </span>
            <div className="min-w-0 flex-1">
              <div className="text-ink-primary font-medium leading-[1.45] text-pretty">
                {headline}
              </div>
              {subline && (
                <p className="text-ink-muted mt-0.5 text-[11px] leading-[1.35] text-pretty">
                  {subline}
                </p>
              )}
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-1.5">
            {isReloginDetected && (
              <Button
                type="button"
                size="xs"
                variant="default"
                disabled={busyKey !== null}
                onClick={() =>
                  void handleSwitch(DEFAULT_ACCOUNT_SLOT_ID, isPausedPartial, detectedAccount)
                }
              >
                {busyKey === `switch:${DEFAULT_ACCOUNT_SLOT_ID}` ? (
                  <OrbitSpinner size={11} />
                ) : (
                  <RotateCw data-icon="inline-start" />
                )}
                <span>{t("failover.applyNewLogin", { account: detectedAccount })}</span>
              </Button>
            )}

            {!isReloginDetected &&
              (failover.status === "offer_available" ||
                failover.status === "paused_partial_turn" ||
                failover.status === "all_exhausted") &&
              effectiveCandidates.map((cand, idx) => (
                <Button
                  key={cand.slot_id}
                  type="button"
                  size="xs"
                  variant={idx === 0 ? "default" : "outline"}
                  disabled={busyKey !== null}
                  onClick={() => void handleSwitch(cand.slot_id, isPausedPartial, cand.label)}
                >
                  {busyKey === `switch:${cand.slot_id}` ? (
                    <OrbitSpinner size={11} />
                  ) : (
                    <ArrowRightLeft data-icon="inline-start" />
                  )}
                  <span>
                    {isPausedPartial
                      ? t("failover.switchAndResume", { label: cand.label })
                      : t("failover.switchToAccount", { label: cand.label })}
                  </span>
                  {cand.remaining_percent !== null && (
                    <span
                      className={cn(
                        "font-mono text-[11px] tabular-nums",
                        idx === 0 ? "opacity-80" : "text-ink-muted",
                      )}
                    >
                      {t("accounts.remainingPct", {
                        pct: Math.round(Math.max(0, Math.min(100, cand.remaining_percent))),
                      })}
                    </span>
                  )}
                </Button>
              ))}

            {!isReloginDetected &&
              effectiveCandidates.length === 0 &&
              (failover.status === "all_exhausted" ||
                failover.status === "paused_partial_turn") && (
              <>
                <Button
                  type="button"
                  size="xs"
                  variant="default"
                  disabled={busyKey !== null}
                  onClick={() => setLoginOpen(true)}
                >
                  <Plus data-icon="inline-start" />
                  <span>{t("failover.signInAnotherAndContinue")}</span>
                </Button>
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  disabled={busyKey !== null}
                  onClick={() => void handleRefreshLogin()}
                >
                  {busyKey === "refresh" ? (
                    <OrbitSpinner size={11} />
                  ) : (
                    <RefreshCw data-icon="inline-start" />
                  )}
                  <span>{t("failover.refreshLogin")}</span>
                </Button>
              </>
            )}

            {(failover.status === "offer_available" ||
              (failover.status === "all_exhausted" && effectiveCandidates.length > 0)) &&
              !isReloginDetected && (
              <Button
                type="button"
                size="xs"
                variant="ghost"
                disabled={busyKey !== null}
                onClick={() => setLoginOpen(true)}
              >
                <Plus data-icon="inline-start" />
                <span>{t("failover.addAccount")}</span>
              </Button>
            )}

            {failover.status === "delivery_uncertain" && (
              <>
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  disabled={busyKey !== null}
                  onClick={() => void handleReconcile("check_if_delivered")}
                >
                  {t("failover.reconcileCheck")}
                </Button>
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  disabled={busyKey !== null}
                  onClick={() => void handleReconcile("manual_resend")}
                >
                  {t("failover.reconcileResend")}
                </Button>
                <Button
                  type="button"
                  size="xs"
                  variant="ghost"
                  disabled={busyKey !== null}
                  onClick={() => void handleReconcile("cancel_pending")}
                >
                  {t("failover.reconcileCancel")}
                </Button>
              </>
            )}
          </div>
        </div>
      </div>

      <AccountLoginDialog
        open={loginOpen}
        onOpenChange={setLoginOpen}
        hostId={hostId}
        provider={failover.provider}
        autoSwitchAgentId={agentId}
        resumePartialTurn={isPausedPartial}
      />
    </>
  );
});
