import { Suspense, lazy, memo } from "react";
import { type ProviderKind } from "@/lib/orbit-ipc";
import { useOrbitSelector } from "@/state/orbit-store";

const QaVerdictCard = lazy(() =>
  import("./qa-verdict-card").then((m) => ({ default: m.QaVerdictCard })),
);
const QuotaFailoverStrip = lazy(() =>
  import("./quota-failover-strip").then((m) => ({ default: m.QuotaFailoverStrip })),
);

export interface StageQaFailoverDockProps {
  hostId: string | null | undefined;
  agentId: string | null | undefined;
  cwd: string;
  provider?: ProviderKind | null;
  compact?: boolean;
}

export const StageQaFailoverDock = memo(function StageQaFailoverDock({
  hostId,
  agentId,
  cwd,
  provider,
  compact = false,
}: StageQaFailoverDockProps) {
  const qaVerdict = useOrbitSelector((s) =>
    hostId && agentId
      ? (s.hostDetails[hostId]?.qa_verdicts_by_agent?.[agentId] ?? null)
      : null,
  );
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

  if (!hostId || !agentId) return null;
  if (!activeFailover && !qaVerdict) return null;

  return (
    <>
      {activeFailover && (
        <Suspense fallback={null}>
          <QuotaFailoverStrip
            hostId={hostId}
            agentId={agentId}
            failover={activeFailover}
            slotCountForProvider={providerSlotCount}
            compact={compact}
          />
        </Suspense>
      )}
      {qaVerdict && (
        <Suspense fallback={null}>
          <QaVerdictCard
            hostId={hostId}
            agentId={agentId}
            cwd={cwd}
            verdict={qaVerdict}
            compact={compact}
          />
        </Suspense>
      )}
    </>
  );
});
