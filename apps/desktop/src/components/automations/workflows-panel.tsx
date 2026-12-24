import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Check,
  CheckCircle2,
  GitBranch,
  Layers,
  Play,
  Plus,
  Square,
  Trash2,
  Trophy,
  Workflow,
  XCircle,
} from "lucide-react";
import {
  formatProviderLabel,
  type BestOfNCandidateSpec,
  type DagStepSpec,
  type ProviderKind,
  type SessionMode,
  type WorkflowKind,
  type WorkflowRunRecord,
  type WorkflowStepRecord,
  type WorkflowStepStatus,
} from "@/lib/orbit-ipc";
import {
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  ToggleSwitch,
  type SettingSelectOption,
} from "@/components/settings/settings-primitives";
import {
  AutomationSection,
  OpenAgentButton,
  PERMISSION_OPTIONS,
  PROVIDER_OPTIONS,
  buildProjectOptions,
  shortWorkspaceName,
  toDefaultSimpleMode,
  type ProjectChoice,
  type SimpleSessionMode,
} from "@/components/automations/automation-primitives";
import { Button } from "@/components/ui/button";
import { prettifyModelSlug } from "@/lib/model-metadata";
import { Tabs, TabsList, TabsTrigger } from "@/components/ui/dialog-tabs";
import { Field, FieldGroup, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SimpleTooltip } from "@/components/ui/overlays";
import { Textarea } from "@/components/ui/textarea";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { cn, splitCommaList } from "@/lib/utils";

type LauncherMode = "best_of_n" | "batch_csv" | "dag";
const COLLAPSED_STEP_LIMIT = 12;

interface CandidateDraft {
  id: string;
  label: string;
  provider: ProviderKind;
  model: string;
  effort: string;
}

interface DagStepDraft {
  id: string;
  stepId: string;
  name: string;
  dependsOn: string;
  promptTemplate: string;
}

const EFFORT_OPTIONS: SettingSelectOption<string>[] = [
  { value: "", label: "Default" },
  { value: "low", label: "Low" },
  { value: "medium", label: "Medium" },
  { value: "high", label: "High" },
  { value: "xhigh", label: "Extra High" },
];

const KIND_LABELS: Record<WorkflowKind, string> = {
  best_of_n: "Arena",
  batch_csv: "Batch CSV",
  dag: "DAG",
};

const STEP_STATUS_META: Record<WorkflowStepStatus, { dot: string; label: string }> = {
  pending: { dot: "bg-muted-foreground/35", label: "Pending" },
  running: { dot: "bg-emerald-500 animate-pulse", label: "Running" },
  verifying: { dot: "bg-sky-500 animate-pulse", label: "Verifying" },
  succeeded: { dot: "bg-emerald-500", label: "Done" },
  failed: { dot: "bg-rose-500", label: "Failed" },
  canceled: { dot: "bg-zinc-400", label: "Canceled" },
  skipped: { dot: "bg-amber-400/75", label: "Skipped" },
};

export interface WorkflowsPanelProps {
  hostId: string | null;
  defaultProvider: ProviderKind;
  defaultCwd: string;
  projectChoices: ProjectChoice[];
  runs: WorkflowRunRecord[];
}

export const WorkflowsPanel = memo(function WorkflowsPanel({
  hostId,
  defaultProvider,
  defaultCwd,
  projectChoices,
  runs,
}: WorkflowsPanelProps) {
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const [launcherMode, setLauncherMode] = useState<LauncherMode>("best_of_n");
  const [cwd, setCwd] = useState(defaultCwd || projectChoices[0]?.path || "");
  const [runName, setRunName] = useState("");
  const [mode, setMode] = useState<SimpleSessionMode>(() => toDefaultSimpleMode(draftMode));
  const [launching, setLaunching] = useState(false);

  const [arenaPrompt, setArenaPrompt] = useState("");
  const [verifyCommand, setVerifyCommand] = useState("");
  const [candidates, setCandidates] = useState<CandidateDraft[]>(() => [
    { id: "c1", label: "Claude", provider: "claude_code", model: "", effort: "" },
    { id: "c2", label: "Codex", provider: "codex", model: "", effort: "" },
  ]);

  const [batchProvider, setBatchProvider] = useState<ProviderKind>(defaultProvider);
  const [batchCsv, setBatchCsv] = useState("target,task\nsrc/lib.rs,Audit error paths");
  const [batchTemplate, setBatchTemplate] = useState("Inspect {{target}} and {{task}}.");
  const [batchConcurrency, setBatchConcurrency] = useState("3");
  const [batchWorktree, setBatchWorktree] = useState(false);

  const [dagProvider, setDagProvider] = useState<ProviderKind>(defaultProvider);
  const [dagConcurrency, setDagConcurrency] = useState("3");
  const [dagSteps, setDagSteps] = useState<DagStepDraft[]>(() => [
    { id: "d1", stepId: "analyze", name: "Analyze", dependsOn: "", promptTemplate: "Analyze the target area and list concrete changes." },
    { id: "d2", stepId: "implement", name: "Implement", dependsOn: "analyze", promptTemplate: "Implement the changes from analysis:\n{{step.analyze.output}}" },
  ]);

  const [applyingKey, setApplyingKey] = useState<string | null>(null);
  const [cancelingId, setCancelingId] = useState<string | null>(null);
  const [expandedRunIds, setExpandedRunIds] = useState<Record<string, boolean>>({});

  const hostIdRef = useRef<string | null>(hostId);
  const hostEpochRef = useRef(0);
  useEffect(() => {
    if (hostIdRef.current !== hostId) {
      hostIdRef.current = hostId;
      hostEpochRef.current += 1;
      setLaunching(false);
      setApplyingKey(null);
      setCancelingId(null);
      setExpandedRunIds({});
    }
  }, [hostId]);

  useEffect(() => {
    const allowed = new Set(projectChoices.map((p) => p.path));
    if (cwd && allowed.has(cwd)) return;
    setCwd(defaultCwd && allowed.has(defaultCwd) ? defaultCwd : (projectChoices[0]?.path ?? ""));
  }, [hostId, cwd, defaultCwd, projectChoices]);

  const hasActiveWorkflowRun = useMemo(
    () => runs.some((r) => r.status === "pending" || r.status === "running"),
    [runs],
  );

  useAutoRevalidate({
    scopeKey: hostId ?? "",
    enabled: Boolean(hostId),
    focusCooldownMs: 15_000,
    pollIntervalMs: hasActiveWorkflowRun ? 5_000 : 0,
    onRevalidate: () => orbitActions.refreshWorkflowRuns(hostId!),
  });

  const projectOptions = useMemo(() => buildProjectOptions(projectChoices), [projectChoices]);

  const patchCandidate = (id: string, patch: Partial<CandidateDraft>) =>
    setCandidates((prev) => prev.map((c) => (c.id === id ? { ...c, ...patch } : c)));

  const patchDagStep = (id: string, patch: Partial<DagStepDraft>) =>
    setDagSteps((prev) => prev.map((s) => (s.id === id ? { ...s, ...patch } : s)));

  const addCandidate = useCallback(() => {
    setCandidates((prev) => {
      if (prev.length >= 5) return prev;
      const n = prev.length + 1;
      const provider: ProviderKind = n === 3 ? "antigravity" : n === 4 ? "gemini_cli" : "claude_code";
      return [...prev, { id: `c_${Date.now()}_${n}`, label: `Candidate ${n}`, provider, model: "", effort: "" }];
    });
  }, []);

  const addDagStep = useCallback(() => {
    setDagSteps((prev) => {
      if (prev.length >= 64) return prev;
      const idx = prev.length + 1;
      const prevId = prev[prev.length - 1]?.stepId ?? "";
      return [
        ...prev,
        {
          id: `d_${Date.now()}_${idx}`,
          stepId: `step_${idx}`,
          name: `Step ${idx}`,
          dependsOn: prevId,
          promptTemplate: prevId ? `Continue from {{step.${prevId}.output}}` : "",
        },
      ];
    });
  }, []);

  const handleLaunch = useCallback(async () => {
    if (!hostId || launching) return;
    const targetCwd = cwd.trim();
    if (!targetCwd) return orbitActions.showToast("Select a workspace first");

    const activeEpoch = hostEpochRef.current;
    const targetHostId = hostId;
    setLaunching(true);
    try {
      if (launcherMode === "best_of_n") {
        const prompt = arenaPrompt.trim();
        if (!prompt) return orbitActions.showToast("Enter a task prompt for Arena candidates");
        const specs: BestOfNCandidateSpec[] = candidates.map((c) => ({
          label: c.label.trim() || formatProviderLabel(c.provider),
          provider: c.provider,
          model: c.model.trim() || null,
          effort: c.effort.trim() || null,
        }));
        const created = await orbitActions.startBestOfN({
          hostId: targetHostId,
          name: runName.trim(),
          cwd: targetCwd,
          prompt,
          candidates: specs,
          mode: mode as SessionMode,
          verifyCommand: verifyCommand.trim() || null,
        });
        if (created && hostEpochRef.current === activeEpoch) {
          setRunName("");
          setArenaPrompt("");
        }
      } else if (launcherMode === "batch_csv") {
        if (!batchCsv.trim() || !batchTemplate.trim()) {
          return orbitActions.showToast("Provide CSV rows and a prompt template");
        }
        const created = await orbitActions.startBatchFanout({
          hostId: targetHostId,
          name: runName.trim(),
          cwd: targetCwd,
          csvContent: batchCsv,
          promptTemplate: batchTemplate,
          provider: batchProvider,
          mode: mode as SessionMode,
          maxConcurrency: Math.min(8, Math.max(1, Math.floor(Number(batchConcurrency) || 3))),
          isolatedWorktree: batchWorktree,
        });
        if (created && hostEpochRef.current === activeEpoch) setRunName("");
      } else {
        const steps: DagStepSpec[] = dagSteps.map((s) => ({
          step_id: s.stepId.trim(),
          name: s.name.trim() || s.stepId.trim(),
          depends_on: splitCommaList(s.dependsOn),
          prompt_template: s.promptTemplate,
          provider: null,
          model: null,
          isolated_worktree: false,
          retry_count: 0,
          timeout_secs: 1800,
        }));
        const created = await orbitActions.startDagWorkflow({
          hostId: targetHostId,
          name: runName.trim(),
          cwd: targetCwd,
          steps,
          defaultProvider: dagProvider,
          defaultMode: mode as SessionMode,
          maxConcurrency: Math.min(8, Math.max(1, Math.floor(Number(dagConcurrency) || 3))),
        });
        if (created && hostEpochRef.current === activeEpoch) setRunName("");
      }
    } finally {
      if (hostEpochRef.current === activeEpoch) setLaunching(false);
    }
  }, [hostId, launching, cwd, launcherMode, arenaPrompt, candidates, runName, mode, verifyCommand, batchCsv, batchTemplate, batchConcurrency, batchProvider, batchWorktree, dagSteps, dagConcurrency, dagProvider]);

  const handleCancelRun = useCallback((targetHostId: string, runId: string) => {
    const activeEpoch = hostEpochRef.current;
    setCancelingId(runId);
    void orbitActions.cancelWorkflowRun(targetHostId, runId).finally(() => {
      if (hostEpochRef.current === activeEpoch) setCancelingId((cur) => (cur === runId ? null : cur));
    });
  }, []);

  const handleApplyWinner = useCallback((targetHostId: string, runId: string, stepId: string) => {
    const activeEpoch = hostEpochRef.current;
    const key = `${runId}:${stepId}`;
    setApplyingKey(key);
    void orbitActions.selectBestOfNWinner(targetHostId, runId, stepId, true).finally(() => {
      if (hostEpochRef.current === activeEpoch) setApplyingKey((cur) => (cur === key ? null : cur));
    });
  }, []);

  return (
    <div className="flex flex-col gap-6">
      {/* Restrained Segmented Launcher */}
      <div className="border-border/80 bg-elevated/35 flex flex-col gap-4 rounded-xl border p-4">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <Tabs value={launcherMode} onValueChange={(v) => setLauncherMode(v as LauncherMode)}>
            <TabsList>
              {(
                [
                  { id: "best_of_n", label: "Best-of-N Arena", icon: Trophy },
                  { id: "batch_csv", label: "Batch CSV", icon: Layers },
                  { id: "dag", label: "DAG Pipeline", icon: Workflow },
                ] as const
              ).map(({ id, label, icon: Icon }) => (
                <TabsTrigger key={id} value={id} className="gap-1.5 text-[12px]">
                  <Icon className="size-3.5 stroke-[1.75]" />
                  <span>{label}</span>
                </TabsTrigger>
              ))}
            </TabsList>
          </Tabs>

          <Button type="button" size="sm" disabled={!hostId || launching || !cwd} onClick={() => void handleLaunch()}>
            <Play className="size-3 fill-current" />
            <span>{launching ? "Starting…" : "Run"}</span>
          </Button>
        </div>

        {/* Shared compact metadata row */}
        <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-3">
          <SettingSelectField label="Workspace" value={cwd} onChange={setCwd} options={projectOptions} placeholder="Select project" />
          <SettingTextField id="workflow-run-name" label="Run Name" value={runName} onChange={setRunName} placeholder="Optional title" />
          <SettingSelectField label="Permissions" value={mode} onChange={setMode} options={PERMISSION_OPTIONS} />
        </div>

        {launcherMode === "best_of_n" && (
          <FieldGroup className="gap-3">
            <SettingTextareaField
              id="workflow-arena-prompt"
              label="Shared Prompt"
              rows={3}
              value={arenaPrompt}
              onChange={setArenaPrompt}
              placeholder="Task solved in parallel across isolated candidate worktrees…"
            />

            <div className="flex flex-col gap-2">
              <div className="flex items-center justify-between">
                <FieldLabel className="text-[11.5px]">Candidates ({candidates.length}/5)</FieldLabel>
                {candidates.length < 5 && (
                  <Button type="button" variant="ghost" size="xs" onClick={addCandidate}>
                    <Plus className="size-3" />
                    <span>Add candidate</span>
                  </Button>
                )}
              </div>
              <div className="flex flex-col gap-1.5">
                {candidates.map((cand, idx) => (
                  <div key={cand.id} className="grid grid-cols-[1fr_140px_1fr_104px_26px] items-center gap-1.5">
                    <Input
                      value={cand.label}
                      onChange={(e) => patchCandidate(cand.id, { label: e.target.value })}
                      placeholder={`Candidate ${idx + 1}`}
                      className="h-[30px] px-2 text-[12px]"
                    />
                    <SettingSelect
                      value={cand.provider}
                      onChange={(provider) => patchCandidate(cand.id, { provider })}
                      options={PROVIDER_OPTIONS}
                    />
                    <Input
                      value={cand.model}
                      onChange={(e) => patchCandidate(cand.id, { model: e.target.value })}
                      placeholder="Model (default)"
                      className="h-[30px] px-2 font-mono text-[11.5px]"
                    />
                    <SettingSelect
                      value={cand.effort}
                      onChange={(effort) => patchCandidate(cand.id, { effort })}
                      options={EFFORT_OPTIONS}
                    />
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon"
                      disabled={candidates.length <= 2}
                      onClick={() => setCandidates((prev) => (prev.length <= 2 ? prev : prev.filter((c) => c.id !== cand.id)))}
                      aria-label="Remove candidate"
                      className="text-muted-foreground size-[26px] hover:text-rose-500"
                    >
                      <Trash2 className="size-3.5" />
                    </Button>
                  </div>
                ))}
              </div>
            </div>

            <SettingTextField
              id="workflow-verify-cmd"
              label={<>Verify Command <span className="text-muted-foreground/60 font-normal">(optional)</span></>}
              value={verifyCommand}
              onChange={setVerifyCommand}
              placeholder="e.g. cargo test --quiet"
              mono
              inputClassName="h-[30px]"
            />
          </FieldGroup>
        )}

        {launcherMode === "batch_csv" && (
          <FieldGroup className="gap-3">
            <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-3">
              <SettingSelectField label="Provider" value={batchProvider} onChange={setBatchProvider} options={PROVIDER_OPTIONS} />
              <SettingTextField
                id="workflow-batch-concurrency"
                label="Concurrency (1–8)"
                type="number"
                value={batchConcurrency}
                onChange={setBatchConcurrency}
                mono
              />
              <Field orientation="horizontal" className="items-end pb-1">
                <FieldLabel>Isolated worktree</FieldLabel>
                <ToggleSwitch checked={batchWorktree} onChange={setBatchWorktree} />
              </Field>
            </div>
            <SettingTextareaField
              id="workflow-batch-csv"
              label="CSV Rows (max 200)"
              rows={4}
              value={batchCsv}
              onChange={setBatchCsv}
              placeholder={"col_a,col_b\nval_1,val_2"}
              mono
              textareaClassName="resize-y text-[11.5px]"
            />
            <SettingTextareaField
              id="workflow-batch-template"
              label={<>Prompt Template <span className="text-muted-foreground/60 font-mono font-normal">{"{{column}}"}</span></>}
              rows={2}
              value={batchTemplate}
              onChange={setBatchTemplate}
              textareaClassName="min-h-[60px]"
            />
          </FieldGroup>
        )}

        {launcherMode === "dag" && (
          <FieldGroup className="gap-3">
            <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2">
              <SettingSelectField label="Default Provider" value={dagProvider} onChange={setDagProvider} options={PROVIDER_OPTIONS} />
              <SettingTextField
                id="workflow-dag-concurrency"
                label="Concurrency (1–8)"
                type="number"
                value={dagConcurrency}
                onChange={setDagConcurrency}
                mono
              />
            </div>
            <div className="flex flex-col gap-2">
              <div className="flex items-center justify-between">
                <FieldLabel className="text-[11.5px]">Steps ({dagSteps.length}/64)</FieldLabel>
                <Button type="button" variant="ghost" size="xs" onClick={addDagStep}>
                  <Plus className="size-3" />
                  <span>Add step</span>
                </Button>
              </div>
              <div className="flex flex-col gap-2">
                {dagSteps.map((st) => (
                  <div key={st.id} className="border-border/70 bg-canvas/70 flex flex-col gap-2 rounded-lg border p-2.5">
                    <div className="grid grid-cols-[110px_1fr_130px_26px] items-center gap-1.5">
                      <Input
                        value={st.stepId}
                        onChange={(e) => patchDagStep(st.id, { stepId: e.target.value })}
                        placeholder="step_id"
                        className="h-[28px] px-2 font-mono text-[11.5px]"
                      />
                      <Input
                        value={st.name}
                        onChange={(e) => patchDagStep(st.id, { name: e.target.value })}
                        placeholder="Step label"
                        className="h-[28px] px-2 text-[12px]"
                      />
                      <Input
                        value={st.dependsOn}
                        onChange={(e) => patchDagStep(st.id, { dependsOn: e.target.value })}
                        placeholder="depends_on (csv)"
                        className="h-[28px] px-2 font-mono text-[11px]"
                      />
                      <Button
                        type="button"
                        variant="ghost"
                        size="icon"
                        disabled={dagSteps.length <= 1}
                        onClick={() => setDagSteps((prev) => (prev.length <= 1 ? prev : prev.filter((s) => s.id !== st.id)))}
                        aria-label="Remove step"
                        className="text-muted-foreground size-[26px] hover:text-rose-500"
                      >
                        <Trash2 className="size-3.5" />
                      </Button>
                    </div>
                    <Textarea
                      rows={2}
                      value={st.promptTemplate}
                      onChange={(e) => patchDagStep(st.id, { promptTemplate: e.target.value })}
                      placeholder="Prompt (supports {{step.<id>.output}})"
                      className="min-h-[54px] resize-none px-2.5 py-1.5 text-[12px]"
                    />
                  </div>
                ))}
              </div>
            </div>
          </FieldGroup>
        )}
      </div>

      {/* Live Workflow Runs */}
      <AutomationSection
        title="Workflow Runs"
        count={runs.length}
        empty={runs.length === 0}
        emptyMessage="No workflow runs yet. Launch a Best-of-N Arena, Batch CSV, or DAG Pipeline above."
      >
        <div className="flex flex-col gap-3">
          {runs.map((run) => {
            const isActive = run.status === "pending" || run.status === "running";
            const completedCount = run.steps.filter((s) => s.status === "succeeded").length;
            const isExpanded = Boolean(expandedRunIds[run.run_id]);
            const hasHiddenSteps = run.steps.length > COLLAPSED_STEP_LIMIT;
            const visibleSteps = hasHiddenSteps && !isExpanded ? run.steps.slice(0, COLLAPSED_STEP_LIMIT) : run.steps;

            return (
              <div key={run.run_id} className="border-border/80 bg-elevated/35 overflow-hidden rounded-xl border">
                <div className="border-border/70 flex items-center justify-between gap-3 border-b px-4 py-2.5">
                  <div className="flex min-w-0 items-center gap-2">
                    <span
                      className={cn(
                        "size-1.5 shrink-0 rounded-full",
                        isActive
                          ? "bg-emerald-500 animate-pulse"
                          : run.status === "succeeded"
                            ? "bg-emerald-500"
                            : run.status === "partial_failure"
                              ? "bg-amber-500"
                              : run.status === "failed"
                                ? "bg-rose-500"
                                : "bg-zinc-400",
                      )}
                    />
                    <span className="bg-muted text-muted-foreground shrink-0 rounded px-1.5 py-0.5 text-[10.5px] font-medium">
                      {KIND_LABELS[run.kind]}
                    </span>
                    <span className="text-foreground truncate text-[13px] font-medium">{run.name}</span>
                    <span className="text-muted-foreground/70 tabular-nums shrink-0 font-mono text-[11px]">
                      {completedCount}/{run.steps.length}
                    </span>
                    <span className="text-muted-foreground/65 hidden truncate font-mono text-[11px] sm:inline">
                      · {shortWorkspaceName(run.workspace_cwd)}
                    </span>
                  </div>

                  {isActive && hostId && (
                    <button
                      type="button"
                      disabled={cancelingId === run.run_id}
                      onClick={() => handleCancelRun(hostId, run.run_id)}
                      className="text-muted-foreground hover:bg-accent inline-flex h-[26px] cursor-pointer items-center gap-1 rounded-md px-2 text-[11.5px] font-medium transition-colors hover:text-rose-500 disabled:opacity-40"
                    >
                      <Square className="size-3 stroke-[2]" />
                      <span>Cancel</span>
                    </button>
                  )}
                </div>

                <div className="divide-border/60 divide-y">
                  {visibleSteps.map((step: WorkflowStepRecord) => {
                    const hasDiff = step.diff_files > 0 || step.diff_additions > 0 || step.diff_deletions > 0;
                    const canApplyWinner =
                      run.kind === "best_of_n" && Boolean(step.worktree_cwd) && step.status === "succeeded" && !run.winner_step_id;
                    const applyKey = `${run.run_id}:${step.step_id}`;
                    const statusMeta = STEP_STATUS_META[step.status];

                    return (
                      <div
                        key={step.step_id}
                        className="flex flex-wrap items-center justify-between gap-2 px-4 py-2 text-[12px] transition-colors hover:bg-black/[0.015] dark:hover:bg-white/[0.02]"
                      >
                        <div className="flex min-w-0 flex-1 items-center gap-2">
                          <span className={cn("size-1.5 shrink-0 rounded-full", statusMeta.dot)} />
                          <span className="text-foreground truncate font-medium">{step.name}</span>
                          <span
                            title={`${formatProviderLabel(step.provider)}${step.model ? ` · ${prettifyModelSlug(step.model, step.provider)}` : ""}`}
                            className="text-muted-foreground/75 max-w-[45%] shrink-0 truncate text-[11px]"
                          >
                            {formatProviderLabel(step.provider)}{step.model ? ` · ${prettifyModelSlug(step.model, step.provider)}` : ""}
                          </span>
                          <span className="bg-muted/80 text-muted-foreground shrink-0 rounded px-1.5 py-0.5 text-[10.5px]">
                            {statusMeta.label}
                          </span>
                          {step.is_winner && (
                            <span className="inline-flex shrink-0 items-center gap-1 rounded bg-emerald-500/15 px-1.5 py-0.5 text-[10.5px] font-medium text-emerald-600 dark:text-emerald-400">
                              <Trophy className="size-2.5" />
                              <span>Winner</span>
                            </span>
                          )}
                          {step.worktree_cwd && <GitBranch className="text-muted-foreground/55 size-3 shrink-0" />}
                        </div>

                        <div className="flex shrink-0 items-center gap-2">
                          {hasDiff && (
                            <span className="tabular-nums font-mono text-[11px]">
                              <span className="text-emerald-600 dark:text-emerald-400">+{step.diff_additions}</span>
                              <span className="text-muted-foreground/50 mx-0.5">/</span>
                              <span className="text-rose-600 dark:text-rose-400">-{step.diff_deletions}</span>
                            </span>
                          )}
                          {step.verify_passed != null && (
                            <SimpleTooltip
                              label={
                                step.verify_output
                                  ? step.verify_output.slice(-240)
                                  : step.verify_passed
                                    ? "Verification passed"
                                    : "Verification failed"
                              }
                            >
                              <span
                                className={cn(
                                  "inline-flex items-center gap-0.5 rounded px-1.5 py-0.5 text-[10.5px] font-medium",
                                  step.verify_passed
                                    ? "bg-emerald-500/12 text-emerald-600 dark:text-emerald-400"
                                    : "bg-rose-500/12 text-rose-600 dark:text-rose-400",
                                )}
                              >
                                {step.verify_passed ? <CheckCircle2 className="size-3" /> : <XCircle className="size-3" />}
                                <span>{step.verify_passed ? "Pass" : "Fail"}</span>
                              </span>
                            </SimpleTooltip>
                          )}
                          {step.error && (
                            <SimpleTooltip label={step.error}>
                              <span className="max-w-36 truncate text-[11px] text-rose-500">{step.error}</span>
                            </SimpleTooltip>
                          )}
                          {hostId && step.agent_id && <OpenAgentButton hostId={hostId} agentId={step.agent_id} compact />}
                          {hostId && canApplyWinner && (
                            <button
                              type="button"
                              disabled={applyingKey !== null}
                              onClick={() => handleApplyWinner(hostId, run.run_id, step.step_id)}
                              className="bg-foreground text-background hover:opacity-90 inline-flex h-[24px] cursor-pointer items-center gap-1 rounded-md px-2 text-[11px] font-medium transition-opacity disabled:opacity-40"
                            >
                              <Check className="size-3" />
                              <span>{applyingKey === applyKey ? "Applying…" : "Apply Winner"}</span>
                            </button>
                          )}
                        </div>
                      </div>
                    );
                  })}

                  {hasHiddenSteps && (
                    <div className="px-4 py-2 text-center">
                      <button
                        type="button"
                        onClick={() => setExpandedRunIds((prev) => ({ ...prev, [run.run_id]: !prev[run.run_id] }))}
                        className="text-muted-foreground hover:text-foreground cursor-pointer text-[11.5px] font-medium transition-colors"
                      >
                        {isExpanded ? "Show fewer steps" : `Show all ${run.steps.length} steps`}
                      </button>
                    </div>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      </AutomationSection>
    </div>
  );
});
