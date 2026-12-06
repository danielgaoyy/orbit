import { memo } from "react";
import { type ProviderKind } from "@/lib/orbit-ipc";
import { useOrbitSelector } from "@/state/orbit-store";
import { QuotaFailoverStrip } from "./quota-failover-strip";

export interface StageQaFailoverDockProps {
  hostId: string | null | undefined;
  agentId: string | null | undefined;
  cwd: string;
  provider?: ProviderKind | null;
  showVerifyPrompt?: boolean;
  compact?: boolean;
}

export const StageQaFailoverDock = memo(function StageQaFailoverDock({
  hostId,
  agentId,
  provider,
  compact = false,
}: StageQaFailoverDockProps) {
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
      if (sl.provider === provider) count += 1;
    }
    return count;
  });

  if (!hostId || !agentId || !activeFailover) return null;

  return (
    <QuotaFailoverStrip
      hostId={hostId}
      agentId={agentId}
      failover={activeFailover}
      slotCountForProvider={providerSlotCount}
      compact={compact}
    />
  );
});
