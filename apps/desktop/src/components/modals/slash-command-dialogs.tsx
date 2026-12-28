import { memo, useCallback, useEffect, useMemo, useState } from "react";
import {
  Activity,
  BookMarked,
  Check,
  CheckCircle2,
  Copy,
  Layers,
  Minimize2,
  Play,
  ShieldAlert,
  Sparkles,
  Stethoscope,
  Terminal,
} from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Textarea } from "@/components/ui/textarea";
import { formatProviderLabel, orbitIpc } from "@/lib/orbit-ipc";
import type {
  BestOfNCandidateSpec,
  ContextOccupancyBreakdown,
  ProviderKind,
  ProviderModelCatalog,
  ProviderReadinessInfo,
  RuleScope,
  RuleTriggerMode,
} from "@/lib/orbit-ipc";
import type { SlashCommandDialogRequest } from "@/lib/slash-dialog-events";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_CATALOGS: readonly ProviderModelCatalog[] = [];
const EMPTY_PROVIDERS: readonly ProviderKind[] = [];
const EMPTY_FILES: readonly string[] = [];

function formatTokensCompact(tokens: number): string {
  if (tokens >= 1_000_000) return `${(tokens / 1_000_000).toFixed(2)}M`;
  if (tokens >= 1_000) return `${(tokens / 1_000).toFixed(1)}k`;
  return String(tokens);
}

function segmentBarColor(category: string): string {
  switch (category) {
    case "system_tools":
    case "instructions":
      return "bg-signal-info";
    case "history":
      return "bg-ink-primary/80";
    case "tool_outputs":
      return "bg-signal-warning";
    case "reasoning":
      return "bg-signal-success";
    default:
      return "bg-surface-recessed";
  }
}

export const SlashCommandDialogs = memo(function SlashCommandDialogs({
  request,
  onClose,
}: {
  request: SlashCommandDialogRequest | null;
  onClose: () => void;
}) {
  if (!request) return null;
  switch (request.kind) {
    case "context":
      return (
        <ContextInspectorDialog
          hostId={request.hostId}
          agentId={request.agentId}
          onClose={onClose}
        />
      );
    case "doctor":
      return <DoctorReportDialog hostId={request.hostId} onClose={onClose} />;
    case "arena":
      return (
        <ArenaLaunchDialog
          hostId={request.hostId}
          cwd={request.cwd}
          initialPrompt={request.initialPrompt}
          onClose={onClose}
        />
      );
    case "learn":
      return (
        <LearnRuleDialog
          hostId={request.hostId}
          cwd={request.cwd}
          initialMarkdown={request.initialMarkdown ?? ""}
          onClose={onClose}
        />
      );
  }
});

function ContextInspectorDialog({
  hostId,
  agentId,
  onClose,
}: {
  hostId: string;
  agentId: string;
  onClose: () => void;
}) {
  const [breakdown, setBreakdown] = useState<ContextOccupancyBreakdown | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [compactFocus, setCompactFocus] = useState("");
  const [compacting, setCompacting] = useState(false);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setError(null);
    void orbitIpc
      .getContextOccupancy(hostId, agentId)
      .then((res) => {
        if (!cancelled) setBreakdown(res);
      })
      .catch((err) => {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : String(err));
        }
      })
      .finally(() => {
        if (!cancelled) setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [hostId, agentId]);

  const handleCompactNow = useCallback(async () => {
    if (compacting) return;
    setCompacting(true);
    try {
      await orbitIpc.compactAgentContext(hostId, agentId, {
        focus: compactFocus.trim() || null,
        followUpPrompt: null,
      });
      orbitActions.showToast("Compacting conversation context…");
      onClose();
    } catch (err) {
      orbitActions.showToast(
        err instanceof Error ? err.message : "Failed to compact context",
      );
    } finally {
      setCompacting(false);
    }
  }, [agentId, compactFocus, compacting, hostId, onClose]);

  const consumers = breakdown?.top_consumers ?? [];
  const levelVariant =
    breakdown?.level === "critical"
      ? "danger"
      : breakdown?.level === "warning"
        ? "warning"
        : "default";

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-[540px] gap-4 p-5">
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="flex items-center gap-2 text-[15px] font-semibold">
            <Layers className="text-ink-tertiary size-4" />
            <span>Context Window Inspector</span>
          </DialogTitle>
          <DialogDescription className="text-[12.5px]">
            Zero-token local occupancy breakdown for active session context.
          </DialogDescription>
        </DialogHeader>

        {loading ? (
          <div className="text-ink-tertiary flex items-center gap-2 py-6 text-[13px]">
            <OrbitSpinner size={14} />
            <span>Inspecting live context footprint…</span>
          </div>
        ) : error ? (
          <div className="border-signal-danger-border bg-signal-danger-bg text-signal-danger rounded-lg border px-3 py-2.5 text-[12.5px]">
            {error}
          </div>
        ) : breakdown ? (
          <div className="flex flex-col gap-3.5">
            <div className="flex items-center justify-between gap-2">
              <div className="flex min-w-0 items-center gap-2">
                <span className="text-ink-primary truncate font-mono text-[12.5px] font-medium">
                  {breakdown.model || "Session"}
                </span>
                <Badge variant={levelVariant === "danger" ? "warning" : "default"}>
                  {breakdown.occupancy_percent.toFixed(1)}%
                </Badge>
              </div>
              <span className="text-ink-secondary shrink-0 font-mono text-[12px] tabular-nums">
                {formatTokensCompact(breakdown.total_used_tokens)} /{" "}
                {formatTokensCompact(breakdown.context_window_tokens)} tokens
              </span>
            </div>

            <div className="bg-surface-recessed flex h-2.5 w-full overflow-hidden rounded-full">
              {breakdown.segments
                .filter((seg) => seg.category !== "free" && seg.percent > 0)
                .map((seg) => (
                  <div
                    key={seg.category}
                    style={{ width: `${Math.max(1, seg.percent)}%` }}
                    title={`${seg.label}: ${formatTokensCompact(seg.tokens)} (${seg.percent.toFixed(1)}%)`}
                    className={cn("h-full transition-all", segmentBarColor(seg.category))}
                  />
                ))}
            </div>

            <div className="border-border-subtle divide-border-subtle divide-y rounded-xl border text-[12.5px]">
              {breakdown.segments.map((seg) => (
                <div
                  key={seg.category}
                  className="flex items-center justify-between gap-2 px-3 py-1.5"
                >
                  <div className="flex items-center gap-2">
                    <span
                      className={cn("size-2 rounded-full", segmentBarColor(seg.category))}
                    />
                    <span className="text-ink-primary">{seg.label}</span>
                  </div>
                  <span className="text-ink-secondary font-mono text-[12px] tabular-nums">
                    {formatTokensCompact(seg.tokens)} ({seg.percent.toFixed(1)}%)
                  </span>
                </div>
              ))}
            </div>

            {consumers.length > 0 && (
              <div className="flex flex-col gap-1.5">
                <span className="text-ink-tertiary text-[11px] font-medium tracking-[0.02em] uppercase">
                  Largest Context Consumers
                </span>
                <div className="border-border-subtle divide-border-subtle divide-y rounded-xl border text-[12px]">
                  {consumers.map((item, idx) => (
                    <div
                      key={`${item.category}:${item.label}:${idx}`}
                      className="flex items-center justify-between gap-2 px-3 py-1.5"
                    >
                      <div className="flex min-w-0 flex-col">
                        <span className="text-ink-primary truncate font-mono">
                          {item.label}
                        </span>
                        {item.detail && (
                          <span className="text-ink-muted text-[11px]">{item.detail}</span>
                        )}
                      </div>
                      <span className="text-ink-secondary shrink-0 font-mono tabular-nums">
                        {formatTokensCompact(item.tokens)}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            )}

            <div className="border-border-subtle flex items-center gap-2 border-t pt-3">
              <input
                type="text"
                value={compactFocus}
                onChange={(e) => setCompactFocus(e.target.value)}
                placeholder="Optional compaction focus (e.g. keep API types & failing test)…"
                className="bg-surface-recessed border-border-subtle text-ink-primary placeholder:text-ink-muted h-8 min-w-0 flex-1 rounded-lg border px-2.5 text-[12.5px] outline-none"
              />
              <Button
                type="button"
                size="sm"
                disabled={compacting}
                onClick={() => void handleCompactNow()}
                className="shrink-0 gap-1.5"
              >
                {compacting ? <OrbitSpinner size={12} /> : <Minimize2 className="size-3.5" />}
                <span>Compact Now</span>
              </Button>
            </div>
          </div>
        ) : null}
      </DialogContent>
    </Dialog>
  );
}

function DoctorReportDialog({
  hostId,
  onClose,
}: {
  hostId: string;
  onClose: () => void;
}) {
  const [bundle, setBundle] = useState<Record<string, unknown> | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setError(null);
    void orbitIpc
      .exportDiagnosticBundle(hostId)
      .then((res) => {
        if (!cancelled) setBundle(res);
      })
      .catch((err) => {
        if (!cancelled) setError(err instanceof Error ? err.message : String(err));
      })
      .finally(() => {
        if (!cancelled) setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [hostId]);

  const readiness = useMemo<ProviderReadinessInfo[]>(() => {
    const raw = bundle?.provider_readiness;
    return Array.isArray(raw) ? (raw as ProviderReadinessInfo[]) : [];
  }, [bundle]);

  const shimSockets = bundle?.shim_sockets as
    | { total?: number; healthy?: number }
    | undefined;
  const sqliteOk = bundle?.sqlite_integrity_ok === true;
  const relayConnected = bundle?.relay_connected === true;

  const handleCopyJson = useCallback(() => {
    if (!bundle) return;
    void navigator.clipboard.writeText(JSON.stringify(bundle, null, 2));
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1800);
  }, [bundle]);

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-[560px] gap-4 p-5">
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="flex items-center gap-2 text-[15px] font-semibold">
            <Stethoscope className="text-ink-tertiary size-4" />
            <span>Host Doctor Report</span>
          </DialogTitle>
          <DialogDescription className="text-[12.5px]">
            Live daemon integrity, shim isolation, and provider harness readiness.
          </DialogDescription>
        </DialogHeader>

        {loading ? (
          <div className="text-ink-tertiary flex items-center gap-2 py-6 text-[13px]">
            <OrbitSpinner size={14} />
            <span>Running host health checks…</span>
          </div>
        ) : error ? (
          <div className="border-signal-danger-border bg-signal-danger-bg text-signal-danger rounded-lg border px-3 py-2.5 text-[12.5px]">
            {error}
          </div>
        ) : bundle ? (
          <div className="flex flex-col gap-3.5 text-[12.5px]">
            <div className="border-border-subtle grid grid-cols-2 gap-2 rounded-xl border p-3">
              <div className="flex items-center justify-between">
                <span className="text-ink-tertiary">Daemon</span>
                <span className="text-ink-primary font-mono">
                  v{String(bundle.version ?? "?")} ({String(bundle.os ?? "")}/
                  {String(bundle.arch ?? "")})
                </span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-ink-tertiary">SQLite Integrity</span>
                <span
                  className={cn(
                    "inline-flex items-center gap-1 font-medium",
                    sqliteOk ? "text-signal-success" : "text-signal-danger",
                  )}
                >
                  <CheckCircle2 className="size-3.5" />
                  {sqliteOk ? "Healthy" : "Corrupted"}
                </span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-ink-tertiary">Detached Shims</span>
                <span className="text-ink-primary font-mono tabular-nums">
                  {shimSockets?.healthy ?? 0}/{shimSockets?.total ?? 0} healthy
                </span>
              </div>
              <div className="flex items-center justify-between">
                <span className="text-ink-tertiary">Relay Transport</span>
                <span className="text-ink-secondary">
                  {relayConnected ? "Connected (E2EE)" : "Local / Direct"}
                </span>
              </div>
            </div>

            {readiness.length > 0 && (
              <div className="flex flex-col gap-1.5">
                <span className="text-ink-tertiary text-[11px] font-medium tracking-[0.02em] uppercase">
                  Provider CLI &amp; Auth Readiness
                </span>
                <div className="border-border-subtle divide-border-subtle max-h-[210px] divide-y overflow-y-auto rounded-xl border">
                  {readiness.map((item) => (
                    <div
                      key={item.kind}
                      className="flex items-center justify-between gap-2 px-3 py-1.5"
                    >
                      <span className="text-ink-primary font-medium">
                        {item.display_name || formatProviderLabel(item.kind)}
                      </span>
                      <span
                        className={cn(
                          "font-mono text-[11.5px]",
                          !item.installed
                            ? "text-ink-muted"
                            : item.auth_status === "authenticated"
                              ? "text-signal-success"
                              : "text-signal-warning",
                        )}
                      >
                        {!item.installed
                          ? "not installed"
                          : item.auth_status === "authenticated"
                            ? "ready"
                            : item.auth_status}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            )}

            <div className="flex items-center justify-between gap-2 pt-1">
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => {
                  onClose();
                  orbitActions.openSettings("data_diagnostics");
                }}
              >
                Open Full Diagnostics
              </Button>
              <Button
                type="button"
                variant="outline"
                size="sm"
                onClick={handleCopyJson}
                className="gap-1.5"
              >
                {copied ? <Check className="size-3.5" /> : <Copy className="size-3.5" />}
                <span>{copied ? "Copied JSON" : "Copy Redacted Bundle"}</span>
              </Button>
            </div>
          </div>
        ) : null}
      </DialogContent>
    </Dialog>
  );
}

function ArenaLaunchDialog({
  hostId,
  cwd,
  initialPrompt,
  onClose,
}: {
  hostId: string;
  cwd: string;
  initialPrompt: string;
  onClose: () => void;
}) {
  const catalogs = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.provider_catalogs ?? EMPTY_CATALOGS,
  );
  const availableProviders = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.host.available_providers ?? EMPTY_PROVIDERS,
  );
  const workspaceFiles = useOrbitSelector(
    (s) => s.workspaceFilesCache[`${hostId}::${cwd}`] ?? EMPTY_FILES,
  );

  const candidateOptions = useMemo<BestOfNCandidateSpec[]>(() => {
    const out: BestOfNCandidateSpec[] = [];
    const provs: ProviderKind[] =
      availableProviders.length > 0
        ? [...availableProviders]
        : ["claude_code", "codex", "antigravity"];
    for (const prov of provs) {
      const cat = catalogs.find((c) => c.provider === prov);
      const topModels = cat?.models.slice(0, 2) ?? [];
      if (topModels.length > 0) {
        for (const m of topModels) {
          out.push({
            label: `${formatProviderLabel(prov)} · ${m.label || m.id}`,
            provider: prov,
            model: m.id,
          });
          if (out.length >= 6) break;
        }
      } else {
        out.push({
          label: formatProviderLabel(prov),
          provider: prov,
          model: null,
        });
      }
      if (out.length >= 6) break;
    }
    return out;
  }, [availableProviders, catalogs]);

  const [prompt, setPrompt] = useState(initialPrompt);
  const [selectedIndices, setSelectedIndices] = useState<Set<number>>(
    () => new Set(candidateOptions.slice(0, Math.min(2, candidateOptions.length)).map((_, i) => i)),
  );
  const [verifyCommand, setVerifyCommand] = useState("");
  const [launching, setLaunching] = useState(false);

  const [suggestedVerify, setSuggestedVerify] = useState<string | null>(null);
  useEffect(() => {
    if (!hostId || !cwd) {
      setSuggestedVerify(null);
      return;
    }
    let cancelled = false;
    const loadSuggestion = async () => {
      if (workspaceFiles.length === 0) {
        await orbitActions.ensureWorkspaceFiles(hostId, cwd);
      }
      const suggested = await orbitIpc.suggestWorkspaceVerifyCommand(hostId, cwd).catch(() => null);
      if (!cancelled) {
        setSuggestedVerify(suggested);
      }
    };
    void loadSuggestion();
    return () => {
      cancelled = true;
    };
  }, [cwd, hostId, workspaceFiles]);

  const chosenCandidates = useMemo(
    () => candidateOptions.filter((_, idx) => selectedIndices.has(idx)),
    [candidateOptions, selectedIndices],
  );

  const toggleCandidate = useCallback((idx: number, checked: boolean) => {
    setSelectedIndices((prev) => {
      const next = new Set(prev);
      if (checked) next.add(idx);
      else next.delete(idx);
      return next;
    });
  }, []);

  const handleLaunch = useCallback(async () => {
    const cleanPrompt = prompt.trim();
    if (!cleanPrompt || chosenCandidates.length < 2 || launching) return;
    setLaunching(true);
    try {
      const shortName =
        cleanPrompt.length > 44 ? `${cleanPrompt.slice(0, 44)}…` : cleanPrompt;
      await orbitIpc.startBestOfN({
        hostId,
        name: `Arena: ${shortName}`,
        cwd: cwd || "~",
        prompt: cleanPrompt,
        candidates: chosenCandidates,
        mode: "accept_edits",
        verifyCommand: verifyCommand.trim() || null,
      });
      void orbitIpc.refreshHost(hostId).catch(() => {});
      orbitActions.showToast(`Launched ${chosenCandidates.length} isolated worktree candidates`);
      onClose();
      orbitActions.openAutomations();
    } catch (err) {
      orbitActions.showToast(
        err instanceof Error ? err.message : "Failed to start Arena workflow",
      );
    } finally {
      setLaunching(false);
    }
  }, [chosenCandidates, cwd, hostId, launching, onClose, prompt, verifyCommand]);

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-[540px] gap-3.5 p-5">
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="flex items-center gap-2 text-[15px] font-semibold">
            <Activity className="text-ink-tertiary size-4" />
            <span>Launch Worktree Arena (/arena)</span>
          </DialogTitle>
          <DialogDescription className="text-[12.5px]">
            Fan out the same task across isolated Git worktrees for side-by-side comparison.
          </DialogDescription>
        </DialogHeader>

        <Textarea
          value={prompt}
          onChange={(e) => setPrompt(e.target.value)}
          placeholder="Describe the implementation or refactoring task to compare…"
          className="min-h-[84px] text-[13px]"
        />

        <div className="flex flex-col gap-1.5">
          <span className="text-ink-tertiary text-[11px] font-medium tracking-[0.02em] uppercase">
            Candidates (select at least 2)
          </span>
          <div className="border-border-subtle divide-border-subtle max-h-[180px] divide-y overflow-y-auto rounded-xl border">
            {candidateOptions.map((cand, idx) => (
              <label
                key={`${cand.provider}:${cand.model ?? "default"}:${idx}`}
                className="hover:bg-accent/45 flex cursor-pointer items-center gap-2.5 px-3 py-2 text-[12.5px]"
              >
                <Checkbox
                  checked={selectedIndices.has(idx)}
                  onCheckedChange={(val) => toggleCandidate(idx, val)}
                />
                <span className="text-ink-primary flex-1 truncate">{cand.label}</span>
              </label>
            ))}
          </div>
        </div>

        <div className="flex flex-col gap-1.5">
          <div className="flex items-center justify-between gap-2">
            <span className="text-ink-tertiary text-[11px] font-medium tracking-[0.02em] uppercase">
              Optional Verification Command
            </span>
            {suggestedVerify && verifyCommand.trim() !== suggestedVerify && (
              <button
                type="button"
                onClick={() => setVerifyCommand(suggestedVerify)}
                className="bg-surface-recessed border-border-subtle text-ink-secondary hover:text-ink-primary inline-flex cursor-pointer items-center gap-1 rounded-md border px-2 py-0.5 font-mono text-[11px]"
              >
                <Terminal className="size-3" />
                <span>Use `{suggestedVerify}`</span>
              </button>
            )}
          </div>
          <input
            type="text"
            value={verifyCommand}
            onChange={(e) => setVerifyCommand(e.target.value)}
            placeholder="Leave empty for manual comparison, or enter exact verify command…"
            className="bg-surface-recessed border-border-subtle text-ink-primary placeholder:text-ink-muted h-8 rounded-lg border px-2.5 font-mono text-[12px] outline-none"
          />
        </div>

        <div className="flex items-center justify-end gap-2 pt-1">
          <Button type="button" variant="ghost" size="sm" onClick={onClose}>
            Cancel
          </Button>
          <Button
            type="button"
            size="sm"
            disabled={launching || !prompt.trim() || chosenCandidates.length < 2}
            onClick={() => void handleLaunch()}
            className="gap-1.5"
          >
            {launching ? <OrbitSpinner size={12} /> : <Play className="size-3.5 fill-current" />}
            <span>Launch {chosenCandidates.length} Candidates</span>
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}

function detectSuspiciousRuleContent(
  triggerMode: RuleTriggerMode,
  body: string,
): string[] {
  const warnings: string[] = [];
  if (triggerMode === "always") {
    warnings.push("Rule is set to `always` and will inject into every future prompt in scope.");
  }
  if (/https?:\/\//i.test(body)) {
    warnings.push("Rule body contains external URLs — verify no untrusted remote instructions or exfiltration endpoints are embedded.");
  }
  if (/\b(curl|wget|nc|bash\s+-c|sh\s+-c|eval|Invoke-WebRequest)\b/i.test(body)) {
    warnings.push("Rule body references shell/network commands — inspect carefully before persisting.");
  }
  return warnings;
}

function LearnRuleDialog({
  hostId,
  cwd,
  initialMarkdown,
  onClose,
}: {
  hostId: string;
  cwd: string;
  initialMarkdown: string;
  onClose: () => void;
}) {
  const [scope, setScope] = useState<RuleScope>("project_orbit");
  const [name, setName] = useState("learned-guideline");
  const [description, setDescription] = useState("Distilled engineering rule");
  const [triggerMode, setTriggerMode] = useState<RuleTriggerMode>("agent_decided");
  const [globsRaw, setGlobsRaw] = useState("");
  const [body, setBody] = useState(initialMarkdown);
  const [saving, setSaving] = useState(false);

  const globs = useMemo(
    () =>
      globsRaw
        .split(",")
        .map((g) => g.trim())
        .filter(Boolean),
    [globsRaw],
  );

  const effectiveGlobs = useMemo(
    () => (triggerMode === "glob_auto_attach" ? globs : []),
    [globs, triggerMode],
  );

  const frontmatterPreview = useMemo(() => {
    const lines = [
      "---",
      `description: ${JSON.stringify(description.trim() || name.trim())}`,
      `trigger: ${triggerMode}`,
      `alwaysApply: ${triggerMode === "always" ? "true" : "false"}`,
    ];
    if (effectiveGlobs.length > 0) {
      lines.push(`globs: [${effectiveGlobs.map((g) => JSON.stringify(g)).join(", ")}]`);
    }
    lines.push("---");
    return lines.join("\n");
  }, [description, effectiveGlobs, name, triggerMode]);

  const securityWarnings = useMemo(
    () => detectSuspiciousRuleContent(triggerMode, body),
    [body, triggerMode],
  );

  const handleSave = useCallback(async () => {
    const cleanName = name
      .trim()
      .toLowerCase()
      .replace(/[^a-z0-9-_]+/g, "-")
      .replace(/^-+|-+$/g, "");
    if (!cleanName || !body.trim() || saving) return;
    setSaving(true);
    try {
      await orbitActions.upsertPathRule({
        hostId,
        cwd: cwd || "~",
        scope,
        name: cleanName,
        description: description.trim() || cleanName,
        triggerMode,
        globs: effectiveGlobs,
        enabled: true,
        body: body.trim(),
      });
      orbitActions.showToast(`Saved rule '${cleanName}' (${scope})`);
      onClose();
    } catch (err) {
      orbitActions.showToast(
        err instanceof Error ? err.message : "Failed to save rule",
      );
    } finally {
      setSaving(false);
    }
  }, [body, cwd, description, effectiveGlobs, hostId, name, onClose, saving, scope, triggerMode]);

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-w-[580px] gap-3.5 p-5">
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="flex items-center gap-2 text-[15px] font-semibold">
            <BookMarked className="text-ink-tertiary size-4" />
            <span>Review &amp; Save Rule (/learn)</span>
          </DialogTitle>
          <DialogDescription className="text-[12.5px]">
            Inspect the full frontmatter and rule body before persisting to disk.
          </DialogDescription>
        </DialogHeader>

        {securityWarnings.length > 0 && (
          <div className="border-signal-warning-border bg-signal-warning-bg text-signal-warning flex items-start gap-2 rounded-lg border px-3 py-2 text-[12px] leading-[1.45]">
            <ShieldAlert className="mt-0.5 size-4 shrink-0" />
            <ul className="list-disc space-y-0.5 pl-4">
              {securityWarnings.map((w, idx) => (
                <li key={idx}>{w}</li>
              ))}
            </ul>
          </div>
        )}

        <div className="grid grid-cols-2 gap-2.5 text-[12.5px]">
          <label className="flex flex-col gap-1">
            <span className="text-ink-tertiary text-[11px] font-medium">Scope</span>
            <select
              value={scope}
              onChange={(e) => setScope(e.target.value as RuleScope)}
              className="bg-surface-recessed border-border-subtle text-ink-primary h-8 rounded-lg border px-2 text-[12.5px]"
            >
              <option value="project_orbit">Project (.orbit/rules)</option>
              <option value="user_global">User Global</option>
            </select>
          </label>
          <label className="flex flex-col gap-1">
            <span className="text-ink-tertiary text-[11px] font-medium">Activation</span>
            <select
              value={triggerMode}
              onChange={(e) => setTriggerMode(e.target.value as RuleTriggerMode)}
              className="bg-surface-recessed border-border-subtle text-ink-primary h-8 rounded-lg border px-2 text-[12.5px]"
            >
              <option value="agent_decided">Agent-decided (description match)</option>
              <option value="glob_auto_attach">Path globs</option>
              <option value="manual">Manual (@rule mention)</option>
              <option value="always">Always apply</option>
            </select>
          </label>
          <label className="flex flex-col gap-1">
            <span className="text-ink-tertiary text-[11px] font-medium">Rule Slug</span>
            <input
              type="text"
              value={name}
              onChange={(e) => setName(e.target.value)}
              className="bg-surface-recessed border-border-subtle text-ink-primary h-8 rounded-lg border px-2.5 font-mono text-[12px] outline-none"
            />
          </label>
          <label className="flex flex-col gap-1">
            <span className="text-ink-tertiary text-[11px] font-medium">
              {triggerMode === "glob_auto_attach" ? "Path Globs (comma-separated)" : "Description"}
            </span>
            {triggerMode === "glob_auto_attach" ? (
              <input
                type="text"
                value={globsRaw}
                onChange={(e) => setGlobsRaw(e.target.value)}
                placeholder="crates/**/*.rs, apps/desktop/src/**/*.tsx"
                className="bg-surface-recessed border-border-subtle text-ink-primary h-8 rounded-lg border px-2.5 font-mono text-[12px] outline-none"
              />
            ) : (
              <input
                type="text"
                value={description}
                onChange={(e) => setDescription(e.target.value)}
                className="bg-surface-recessed border-border-subtle text-ink-primary h-8 rounded-lg border px-2.5 text-[12.5px] outline-none"
              />
            )}
          </label>
        </div>

        <div className="flex flex-col gap-1">
          <span className="text-ink-tertiary text-[11px] font-medium">
            Uncollapsed Frontmatter Preview
          </span>
          <pre className="bg-surface-recessed border-border-subtle text-ink-secondary overflow-x-auto rounded-lg border px-3 py-2 font-mono text-[11.5px] leading-[1.45]">
            {frontmatterPreview}
          </pre>
        </div>

        <div className="flex flex-col gap-1">
          <span className="text-ink-tertiary text-[11px] font-medium">Rule Markdown Body</span>
          <Textarea
            value={body}
            onChange={(e) => setBody(e.target.value)}
            placeholder="Write concise, actionable engineering rules or debugging lessons…"
            className="min-h-[120px] font-mono text-[12.5px]"
          />
        </div>

        <div className="flex items-center justify-end gap-2 pt-1">
          <Button type="button" variant="ghost" size="sm" onClick={onClose}>
            Cancel
          </Button>
          <Button
            type="button"
            size="sm"
            disabled={saving || !name.trim() || !body.trim()}
            onClick={() => void handleSave()}
            className="gap-1.5"
          >
            {saving ? <OrbitSpinner size={12} /> : <Sparkles className="size-3.5" />}
            <span>Confirm &amp; Save Rule</span>
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}
