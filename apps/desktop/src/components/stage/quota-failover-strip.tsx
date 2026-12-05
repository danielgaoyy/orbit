import { memo, useCallback, useState } from "react";
import { AlertTriangle, ArrowRightLeft } from "lucide-react";
import { Button } from "@/components/ui/button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import {
  type ConversationFailoverState,
  type FailoverReconcileAction,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export interface QuotaFailoverStripProps {
  hostId: string;
  agentId: string;
  failover: ConversationFailoverState | null;
  slotCountForProvider: number;
  compact?: boolean;
}

function formatResetClock(iso: string | null): string | null {
  if (!iso) return null;
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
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

  const handleSwitch = useCallback(
    async (targetSlotId: string | null, resumePartialTurn: boolean) => {
      if (busyKey || !hostId || !agentId) return;
      const key = `switch:${targetSlotId ?? "auto"}`;
      setBusyKey(key);
      try {
        await orbitIpc.switchConversationAccount(
          hostId,
          agentId,
          targetSlotId,
          resumePartialTurn,
        );
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setBusyKey(null);
      }
    },
    [agentId, busyKey, hostId],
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

  if (!failover || failover.status === "idle") {
    return null;
  }
  if (slotCountForProvider <= 1 && failover.status === "offer_available") {
    return null;
  }

  const providerLabel = formatProviderLabel(failover.provider);
  const resetClock = formatResetClock(failover.earliest_reset_at);
  const isDanger = failover.status === "all_exhausted" || failover.status === "delivery_uncertain";

  return (
    <div className={cn("pb-2", compact ? "px-3" : "px-[24px]")}>
      <div className="border-border-default bg-surface-raised mx-auto flex w-full max-w-[var(--orbit-stage-max-w,740px)] flex-wrap items-center justify-between gap-2.5 rounded-xl border px-3.5 py-2.5">
        <div className="flex min-w-0 flex-1 items-center gap-2 text-[13px]">
          {failover.status === "switching" ? (
            <OrbitSpinner size={13} className="shrink-0" />
          ) : (
            <AlertTriangle
              className={cn(
                "size-3.5 shrink-0",
                isDanger ? "text-signal-danger" : "text-signal-warning",
              )}
              aria-hidden="true"
            />
          )}
          <div className="min-w-0 flex-1">
            <span className="text-ink-primary font-medium">
              {failover.status === "burst_backoff" &&
                t("failover.burstBackoff", { count: String(failover.burst_retries) })}
              {failover.status === "offer_available" &&
                t("failover.offerAvailable", { provider: providerLabel })}
              {failover.status === "switching" && t("failover.switching")}
              {failover.status === "paused_partial_turn" &&
                (failover.partial_turn_summary || t("failover.pausedPartialTurn"))}
              {failover.status === "delivery_uncertain" && t("failover.deliveryUncertain")}
              {failover.status === "all_exhausted" &&
                (resetClock
                  ? t("failover.allExhaustedAt", { provider: providerLabel, time: resetClock })
                  : t("failover.allExhausted", { provider: providerLabel }))}
            </span>
            {failover.detail &&
              failover.status !== "paused_partial_turn" &&
              failover.status !== "offer_available" && (
                <p className="text-ink-muted truncate text-[11px]">{failover.detail}</p>
              )}
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          {failover.status === "offer_available" &&
            failover.candidates.map((cand) => (
              <Button
                key={cand.slot_id}
                type="button"
                size="xs"
                variant="outline"
                disabled={busyKey !== null}
                onClick={() => void handleSwitch(cand.slot_id, false)}
              >
                <ArrowRightLeft data-icon="inline-start" />
                <span>{cand.label}</span>
                {cand.remaining_percent !== null && (
                  <span className="text-ink-muted font-mono text-[11px] tabular-nums">
                    {Math.round(cand.remaining_percent)}%
                  </span>
                )}
              </Button>
            ))}

          {failover.status === "paused_partial_turn" && failover.candidates.length > 0 && (
            <Button
              type="button"
              size="xs"
              variant="outline"
              disabled={busyKey !== null}
              onClick={() => void handleSwitch(failover.candidates[0]?.slot_id ?? null, true)}
            >
              <ArrowRightLeft data-icon="inline-start" />
              {t("failover.switchAndResume", {
                label: failover.candidates[0]?.label ?? "",
              })}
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
  );
});
