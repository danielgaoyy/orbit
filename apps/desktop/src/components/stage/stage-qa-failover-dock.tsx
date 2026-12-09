import { Suspense, lazy, memo, useCallback, useState } from "react";
import { ShieldCheck } from "lucide-react";
import { Button } from "@/components/ui/button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import { type ProviderKind, orbitIpc } from "@/lib/orbit-ipc";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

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
  showVerifyPrompt?: boolean;
  compact?: boolean;
}

export const StageQaFailoverDock = memo(function StageQaFailoverDock({
  hostId,
  agentId,
  cwd,
  provider,
  showVerifyPrompt = false,
  compact = false,
}: StageQaFailoverDockProps) {
  const { t } = useI18n();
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
      if (sl.provider === provider) count += 1;
    }
    return count;
  });

  const [runningQa, setRunningQa] = useState(false);
  const handleRunVerifyChanges = useCallback(async () => {
    if (runningQa || !hostId || !agentId || !cwd) return;
    setRunningQa(true);
    try {
      await orbitIpc.runQaVerification(hostId, agentId, cwd);
    } catch (err) {
      orbitActions.showToast(String(err));
    } finally {
      setRunningQa(false);
    }
  }, [agentId, cwd, hostId, runningQa]);

  if (!hostId || !agentId) return null;
  const shouldShowButton = Boolean(showVerifyPrompt && cwd && !qaVerdict);
  if (!activeFailover && !qaVerdict && !shouldShowButton) return null;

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
      {shouldShowButton && (
        <div className={compact ? "flex justify-end px-3 pb-2" : "flex justify-end px-[24px] pb-2"}>
          <Button
            type="button"
            size="xs"
            variant="outline"
            disabled={runningQa}
            onClick={() => void handleRunVerifyChanges()}
          >
            {runningQa ? (
              <OrbitSpinner size={11} />
            ) : (
              <ShieldCheck data-icon="inline-start" />
            )}
            {t("qa.verifyChanges")}
          </Button>
        </div>
      )}
    </>
  );
});
