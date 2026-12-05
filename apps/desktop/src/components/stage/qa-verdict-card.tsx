import { memo, useCallback, useState } from "react";
import { ChevronRight, RefreshCw, ShieldCheck, Wrench } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import {
  type QaArtifactEvidence,
  type QaFinding,
  type QaStagePhase,
  type QaVerificationMode,
  type QaVerdictRecord,
  type QaVerdictStatus,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export interface QaVerdictCardProps {
  hostId: string;
  agentId: string;
  cwd: string;
  verdict: QaVerdictRecord;
  compact?: boolean;
}

function resolveModeTitleKey(mode: QaVerificationMode) {
  switch (mode) {
    case "distinct_family":
      return "qa.modeDistinctFamily" as const;
    case "same_family":
      return "qa.modeSameFamily" as const;
    case "self_check":
      return "qa.modeSelfCheck" as const;
    case "deterministic_only":
      return "qa.modeDeterministicOnly" as const;
  }
}

function resolveStatusBadgeVariant(
  status: QaVerdictStatus,
): "success" | "destructive" | "warning" {
  switch (status) {
    case "pass":
      return "success";
    case "fail":
      return "destructive";
    case "inconclusive":
    case "stale":
      return "warning";
  }
}

function resolveStatusLabelKey(status: QaVerdictStatus) {
  switch (status) {
    case "pass":
      return "qa.statusPass" as const;
    case "fail":
      return "qa.statusFail" as const;
    case "inconclusive":
      return "qa.statusInconclusive" as const;
    case "stale":
      return "qa.statusStale" as const;
  }
}

function resolvePhaseLabelKey(phase: QaStagePhase) {
  switch (phase) {
    case "reading_diff":
      return "qa.phaseReadingDiff" as const;
    case "deriving_checks":
      return "qa.phaseDerivingChecks" as const;
    case "running_checks":
      return "qa.phaseRunningChecks" as const;
    case "rendering_verdict":
      return "qa.phaseRenderingVerdict" as const;
    case "completed":
      return "qa.phaseCompleted" as const;
  }
}

export const QaVerdictCard = memo(function QaVerdictCard({
  hostId,
  agentId,
  cwd,
  verdict,
  compact = false,
}: QaVerdictCardProps) {
  const { t } = useI18n();
  const [rerunning, setRerunning] = useState(false);
  const [sendingFixIdx, setSendingFixIdx] = useState<number | null>(null);
  const [evidenceOpen, setEvidenceOpen] = useState(verdict.status === "fail");

  const running = verdict.phase !== "completed";

  const handleReverify = useCallback(async () => {
    if (rerunning || !hostId || !agentId || !cwd) return;
    setRerunning(true);
    try {
      await orbitIpc.runQaVerification(hostId, agentId, cwd);
    } catch (err) {
      orbitActions.showToast(String(err));
    } finally {
      setRerunning(false);
    }
  }, [agentId, cwd, hostId, rerunning]);

  const handleAskFix = useCallback(
    async (finding: QaFinding, index: number) => {
      if (sendingFixIdx !== null || !hostId || !agentId) return;
      setSendingFixIdx(index);
      const loc = finding.file_path
        ? finding.line
          ? `${finding.file_path}:${finding.line}`
          : finding.file_path
        : finding.criterion_id;
      const fixLine = finding.suggested_fix ? `\nSuggested fix: ${finding.suggested_fix}` : "";
      const prompt = `QA check [${finding.severity}] failed at \`${loc}\`: ${finding.message}${fixLine}\nPlease investigate, fix the root cause, and re-run the failing check.`;
      try {
        await orbitIpc.sendPrompt(hostId, agentId, prompt);
        orbitActions.showToast(t("qa.fixPromptSent"));
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setSendingFixIdx(null);
      }
    },
    [agentId, hostId, sendingFixIdx, t],
  );

  const artifactsById = new Map<string, QaArtifactEvidence>();
  for (const art of verdict.artifacts) {
    artifactsById.set(art.artifact_id, art);
  }

  return (
    <div className={cn("pb-2", compact ? "px-3" : "px-[24px]")}>
      <div className="composer-queue-surface mx-auto w-full max-w-[var(--orbit-stage-max-w,740px)] overflow-hidden rounded-2xl">
        {/* Header Bar */}
        <div className="border-border-subtle flex flex-wrap items-center justify-between gap-2 border-b px-4 py-2.5">
          <div className="flex min-w-0 flex-1 items-center gap-2">
            {running ? (
              <OrbitSpinner size={13} className="shrink-0" />
            ) : (
              <ShieldCheck
                className="text-ink-tertiary size-3.5 shrink-0 stroke-[1.75]"
                aria-hidden="true"
              />
            )}
            <span className="text-ink-primary truncate text-[13px] font-medium">
              {t(resolveModeTitleKey(verdict.authoritative_mode))}
            </span>
            <Badge variant={resolveStatusBadgeVariant(verdict.status)}>
              {t(resolveStatusLabelKey(verdict.status))}
            </Badge>
            {verdict.verifier_model && (
              <span className="text-ink-faint hidden truncate font-mono text-[11px] sm:inline">
                {verdict.verifier_model}
              </span>
            )}
          </div>

          <div className="flex shrink-0 items-center gap-2">
            <span className="text-ink-muted font-mono text-[11px] tabular-nums">
              {verdict.revision.slice(0, 7)} · {verdict.tool_calls_used}/{verdict.budget.max_tool_calls}
            </span>
            <Button
              type="button"
              size="xs"
              variant="outline"
              disabled={rerunning || running || !cwd}
              onClick={() => void handleReverify()}
            >
              {rerunning ? <OrbitSpinner size={11} /> : <RefreshCw data-icon="inline-start" />}
              {t("qa.reverify")}
            </Button>
          </div>
        </div>

        {/* Body */}
        <div className="flex flex-col gap-2.5 px-4 py-3 text-[13px]">
          {running && (
            <div className="text-ink-secondary flex items-center gap-2 text-[12px]">
              <span>{t(resolvePhaseLabelKey(verdict.phase))}</span>
            </div>
          )}

          {verdict.status === "stale" && (
            <div className="text-signal-warning text-[12px]">
              {t("qa.staleNotice")}
            </div>
          )}

          {verdict.inconclusive_reason && (
            <div className="text-ink-secondary text-[12px]">
              {verdict.inconclusive_reason}
            </div>
          )}

          {/* Findings */}
          {verdict.findings.length > 0 && (
            <div className="flex flex-col gap-2">
              {verdict.findings.map((finding, idx) => (
                <div
                  key={`${finding.criterion_id}-${idx}`}
                  className="border-border-subtle bg-surface-recessed flex flex-wrap items-start justify-between gap-2 rounded-lg border px-3 py-2"
                >
                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <Badge variant="destructive">{finding.severity}</Badge>
                      {finding.file_path && (
                        <span className="text-ink-secondary font-mono text-[11px] tabular-nums">
                          {finding.file_path}
                          {finding.line !== null ? `:${finding.line}` : ""}
                        </span>
                      )}
                    </div>
                    <p className="text-ink-primary mt-1 text-[13px] leading-[1.45]">
                      {finding.message}
                    </p>
                    {finding.suggested_fix && (
                      <p className="text-ink-muted mt-0.5 text-[11px]">
                        {finding.suggested_fix}
                      </p>
                    )}
                  </div>
                  <Button
                    type="button"
                    size="xs"
                    variant="outline"
                    disabled={sendingFixIdx !== null}
                    onClick={() => void handleAskFix(finding, idx)}
                  >
                    <Wrench data-icon="inline-start" />
                    {t("qa.askAgentToFix")}
                  </Button>
                </div>
              ))}
            </div>
          )}

          {/* Checks & Artifact Receipts */}
          {(verdict.checks.length > 0 || verdict.artifacts.length > 0) && (
            <Collapsible open={evidenceOpen} onOpenChange={setEvidenceOpen}>
              <CollapsibleTrigger className="text-ink-secondary hover:text-ink-primary flex cursor-pointer items-center gap-1.5 text-[11px] font-medium">
                <ChevronRight
                  className={cn(
                    "size-3.5 transition-transform duration-150",
                    evidenceOpen && "rotate-90",
                  )}
                />
                <span>
                  {t("qa.evidenceSummary", {
                    checks: String(verdict.checks.length),
                    artifacts: String(verdict.artifacts.length),
                  })}
                </span>
              </CollapsibleTrigger>
              <CollapsibleContent className="mt-2 flex flex-col gap-1.5">
                {verdict.checks.map((chk) => {
                  const art = artifactsById.get(chk.artifact_id);
                  return (
                    <div
                      key={`${chk.criterion_id}-${chk.artifact_id}`}
                      className="border-border-subtle bg-surface-recessed rounded-lg border px-3 py-2"
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-ink-primary text-[12px] font-medium">
                          {chk.summary || chk.criterion_id}
                        </span>
                        <span className="text-ink-muted font-mono text-[11px] tabular-nums">
                          {chk.status.toUpperCase()}
                          {art ? ` · exit ${art.exit_code}` : ""}
                        </span>
                      </div>
                      {art && (
                        <div className="mt-1 flex flex-col gap-1 font-mono text-[11px]">
                          <div className="text-ink-secondary truncate">$ {art.command}</div>
                          {(art.stdout_excerpt || art.stderr_excerpt) && (
                            <pre className="text-ink-muted max-h-[120px] overflow-auto whitespace-pre-wrap break-words rounded bg-black/5 px-2 py-1 dark:bg-white/5">
                              {[art.stdout_excerpt, art.stderr_excerpt].filter(Boolean).join("\n")}
                            </pre>
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </CollapsibleContent>
            </Collapsible>
          )}
        </div>
      </div>
    </div>
  );
});
