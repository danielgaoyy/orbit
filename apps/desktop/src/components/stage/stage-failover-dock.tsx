import { Suspense, lazy, memo } from "react";
import type { ProviderKind } from "@/lib/orbit-ipc";
import { useOrbitSelector } from "@/state/orbit-store";

const QuotaFailoverStrip = lazy(() =>
  import("./quota-failover-strip").then((m) => ({ default: m.QuotaFailoverStrip })),
);

export interface StageFailoverDockProps {
  hostId: string | null | undefined;
  agentId: string | null | undefined;
  provider?: ProviderKind | null;
  compact?: boolean;
}

export const StageFailoverDock = memo(function StageFailoverDock({
  hostId,
  agentId,
  provider,
  compact = false,
}: StageFailoverDockProps) {
  const activeFailover = useOrbitSelector((s) =>
    hostId && agentId
      ? (s.hostDetails[hostId]?.active_failovers?.find((f) => f.agent_id === agentId) ?? null)
      : null,
  );
  const providerSlotCount = useOrbitSelector((s) => {
    if (!hostId || !provider) return 0;
    const slots = s.hostDetails[hostId]?.account_slots;
    if (!slots) return 0;
    let count = 0;
    for (const sl of slots) {
      if (sl.provider === provider && sl.auth_state !== "unauthenticated") count += 1;
    }
    return count;
  });

  if (!hostId || !agentId || !activeFailover) return null;

  return (
    <Suspense fallback={null}>
      <QuotaFailoverStrip
        hostId={hostId}
        agentId={agentId}
        failover={activeFailover}
        slotCountForProvider={providerSlotCount}
        compact={compact}
      />
    </Suspense>
  );
});
