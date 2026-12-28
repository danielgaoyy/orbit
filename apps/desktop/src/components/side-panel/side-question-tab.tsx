import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  AlertTriangle,
  ArrowUpRight,
  BookMarked,
  Check,
  ChevronDown,
  FileCode2,
  FileText,
  FolderGit2,
  Globe,
  Paperclip,
  Plus,
  Quote,
  Search,
  ShieldAlert,
  Sparkles,
  Terminal,
  Trash2,
  Wrench,
  X,
} from "lucide-react";
import { ConversationComposer } from "@/components/conversation/conversation-composer";
import {
  ConversationMessageFooter,
  ConversationUserBubble,
  ConversationViewport,
} from "@/components/conversation/conversation-viewport";
import { MarkdownBlocksView } from "@/components/markdown-blocks";
import { SidePanelHeader } from "@/components/side-panel/side-panel-primitives";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { ProviderIcon } from "@/components/ui/provider-icons";
import {
  Trace,
  TraceCollapsible,
  TraceCollapsibleContent,
  TraceCollapsibleTrigger,
  TraceDescription,
  TraceIcon,
  TraceLine,
  TraceTitle,
} from "@/components/ui/trace";
import { useI18n } from "@/lib/i18n";
import {
  formatCatalogModelLabel,
  getCatalogForProvider,
  prettifyModelSlug,
} from "@/lib/model-catalog";
import {
  formatProviderLabel,
  isAgentForegroundRunning,
  orbitIpc,
  type ProviderKind,
  type ProviderModelCatalog,
  type SideQuestionAttachment,
  type SideQuestionQuote,
  type SideQuestionStepKind,
  type SideQuestionStepRecord,
} from "@/lib/orbit-ipc";
import { dispatchSlashCommandDialog } from "@/lib/slash-dialog-events";
import { cn } from "@/lib/utils";
import {
  orbitActions,
  sidePanelTabScopeKey,
  sideQuestionTabStateKey,
  useOrbitSelector,
  type SidePanelTab,
  type SideQuestionEntry,
} from "@/state/orbit-store";

const EMPTY_ENTRIES: readonly SideQuestionEntry[] = [];
const EMPTY_QUOTES: readonly SideQuestionQuote[] = [];
const EMPTY_ATTACHMENTS: readonly SideQuestionAttachment[] = [];
const EMPTY_CATALOGS: readonly ProviderModelCatalog[] = [];
const EMPTY_PROVIDERS: readonly ProviderKind[] = [];
const EMPTY_FILES: readonly string[] = [];

function stepKindIcon(kind: SideQuestionStepKind) {
  switch (kind) {
    case "read":
      return FileText;
    case "search":
      return Search;
    case "shell":
      return Terminal;
    case "web":
      return Globe;
    case "thinking":
      return Sparkles;
    case "mcp":
    case "tool":
    default:
      return Wrench;
  }
}

function SideAttachmentChips({
  quotes,
  attachments,
  onRemoveQuote,
  onRemoveAttachment,
  removeLabel,
  className,
}: {
  quotes?: readonly SideQuestionQuote[];
  attachments?: readonly SideQuestionAttachment[];
  onRemoveQuote?: (idx: number) => void;
  onRemoveAttachment?: (idx: number) => void;
  removeLabel?: string;
  className?: string;
}) {
  if (!quotes?.length && !attachments?.length) return null;
  const chipClass = cn(
    "border-border-subtle bg-surface-recessed text-ink-secondary inline-flex items-center gap-1 border py-0.5",
    onRemoveQuote || onRemoveAttachment ? "rounded-[7px] pr-1 pl-2 text-[11.5px]" : "rounded-[6px] px-2 text-[11px]",
  );
  return (
    <div className={cn("flex flex-wrap items-center gap-1.5", className)}>
      {quotes?.map((q, idx) => (
        <span key={`q-${idx}`} title={q.content.slice(0, 240)} className={cn(chipClass, "max-w-[240px]")}>
          <FileCode2 className="size-3 shrink-0 text-ink-tertiary" />
          <span className="truncate font-mono">{q.label}</span>
          {onRemoveQuote && (
            <button
              type="button"
              aria-label={removeLabel}
              onClick={() => onRemoveQuote(idx)}
              className="text-ink-muted hover:text-ink-primary inline-flex size-4 shrink-0 cursor-pointer items-center justify-center rounded"
            >
              <X className="size-3" />
            </button>
          )}
        </span>
      ))}
      {attachments?.map((att, idx) => (
        <span key={`a-${idx}`} title={att.path} className={cn(chipClass, "max-w-[220px]")}>
          <Paperclip className="size-3 shrink-0 text-ink-tertiary" />
          <span className="truncate">{att.display_name || att.path}</span>
          {onRemoveAttachment && (
            <button
              type="button"
              aria-label={removeLabel}
              onClick={() => onRemoveAttachment(idx)}
              className="text-ink-muted hover:text-ink-primary inline-flex size-4 shrink-0 cursor-pointer items-center justify-center rounded"
            >
              <X className="size-3" />
            </button>
          )}
        </span>
      ))}
    </div>
  );
}

const SideEntryTrace = memo(function SideEntryTrace({
  entry,
  hostId,
  cwd,
}: {
  entry: SideQuestionEntry;
  hostId: string | null;
  cwd: string;
}) {
  const { t } = useI18n();
  const steps = entry.steps ?? [];
  const thinking = (entry.thinking ?? "").trim();
  const isStreaming = entry.status === "streaming";
  const hasAnswer = entry.answer.trim().length > 0;
  const activeStep = steps.find((s) => s.status === "running") ?? null;
  const hasStepsOrThinking = steps.length > 0 || thinking.length > 0;
  const [manualOpen, setManualOpen] = useState<boolean | null>(null);

  if (!hasStepsOrThinking) return null;

  const autoOpen = isStreaming && !hasAnswer;
  const open = manualOpen !== null ? manualOpen : autoOpen;
  const hasError = steps.some((s) => s.status === "failed");
  const summaryLabel =
    isStreaming && activeStep
      ? activeStep.label
      : isStreaming && !hasAnswer && thinking
        ? t("sideQuestion.thinkingLabel")
        : steps.length > 0
          ? t(steps.length === 1 ? "sideQuestion.stepCountOne" : "sideQuestion.stepCountMany", {
              count: steps.length,
            })
          : t("sideQuestion.thoughtLabel");

  return (
    <Trace className="gap-1">
      <TraceCollapsible open={open} onOpenChange={(next) => setManualOpen(next)}>
        <TraceCollapsibleTrigger>
          <TraceLine
            status={
              isStreaming && !hasAnswer
                ? "running"
                : hasError
                  ? "error"
                  : undefined
            }
          >
            <TraceIcon>
              {isStreaming && !hasAnswer ? (
                <OrbitSpinner size={12} />
              ) : hasError ? (
                <AlertTriangle className="size-[13px]" strokeWidth={1.75} />
              ) : (
                <Search className="size-[13px]" strokeWidth={1.75} />
              )}
            </TraceIcon>
            <TraceTitle>{summaryLabel}</TraceTitle>
            {steps.length > 0 && isStreaming && activeStep && (
              <TraceDescription>· {steps.length}</TraceDescription>
            )}
          </TraceLine>
        </TraceCollapsibleTrigger>
        <TraceCollapsibleContent>
          <div className="flex flex-col gap-1.5">
            {thinking && (
              <p className="selectable-text text-ink-tertiary whitespace-pre-wrap break-words text-[12px] leading-[1.5]">
                {thinking.length > 1200 ? `${thinking.slice(0, 1200)}…` : thinking}
              </p>
            )}
            {steps.map((step: SideQuestionStepRecord) => {
              const Icon = stepKindIcon(step.kind);
              const clickablePath = Boolean(step.path && hostId);
              // An interrupted turn can retain a step without a final update.
              const running = isStreaming && step.status === "running";
              const lineStatus = running ? "running" : step.status === "failed" ? "error" : undefined;
              const inner = (
                <TraceLine status={lineStatus} className="min-h-[22px] text-[12px]">
                  <TraceIcon>
                    {running ? (
                      <OrbitSpinner size={11} />
                    ) : step.status === "blocked" ? (
                      <ShieldAlert className="text-signal-warning size-[12px]" />
                    ) : step.status === "failed" ? (
                      <AlertTriangle className="text-signal-danger size-[12px]" />
                    ) : (
                      <Icon className="size-[12px]" strokeWidth={1.75} />
                    )}
                  </TraceIcon>
                  <TraceTitle>{step.label}</TraceTitle>
                  {step.detail && (
                    <TraceDescription className="max-w-[140px] truncate text-[11px]">
                      {step.detail}
                    </TraceDescription>
                  )}
                </TraceLine>
              );

              if (clickablePath && step.path && hostId) {
                return (
                  <button
                    key={step.step_id}
                    type="button"
                    onClick={() =>
                      orbitActions.openFileInSidePanel(step.path!, { hostId, cwd })
                    }
                    className="hover:text-ink-primary flex w-fit max-w-full cursor-pointer items-center text-left"
                  >
                    {inner}
                  </button>
                );
              }
              return <div key={step.step_id}>{inner}</div>;
            })}
          </div>
        </TraceCollapsibleContent>
      </TraceCollapsible>
    </Trace>
  );
});

export const SideQuestionTab = memo(function SideQuestionTab({ tab }: { tab: SidePanelTab }) {
  const { t } = useI18n();
  const baseScope = sidePanelTabScopeKey(tab);
  const threadKey = tab.sideQuestionThreadKey ?? null;
  const scope = sideQuestionTabStateKey(tab);
  const hostId = tab.hostId ?? null;
  const tabAgentId = tab.agentId ?? null;
  const cwd = tab.cwd ?? "~";

  const enterToSend = useOrbitSelector((s) => s.enterToSend);
  const entries = useOrbitSelector((s) => s.sideQuestionsByScope[scope] ?? EMPTY_ENTRIES);
  const draft = useOrbitSelector((s) => s.sideQuestionDrafts[scope] ?? "");
  const scopeMeta = useOrbitSelector((s) => s.sideQuestionMetaByScope[scope] ?? null);
  const modelOverride = useOrbitSelector(
    (s) => s.sideQuestionModelOverrideByScope[scope] ?? null,
  );
  const stagedQuotes = useOrbitSelector(
    (s) => s.sideQuestionQuotesByScope[scope] ?? EMPTY_QUOTES,
  );
  const stagedAttachments = useOrbitSelector(
    (s) => s.sideQuestionAttachmentsByScope[scope] ?? EMPTY_ATTACHMENTS,
  );
  const focusNonce = useOrbitSelector((s) => s.sideQuestionFocusNonce);
  const targetEntryId = tab.sideQuestionEntryId ?? null;

  const hostCard = useOrbitSelector((s) =>
    hostId
      ? (s.fleet.hosts.find((h) => h.host_id === hostId) ??
        s.hostDetails[hostId]?.host ??
        null)
      : null,
  );
  const providerCatalogs = useOrbitSelector((s) =>
    hostId ? (s.hostDetails[hostId]?.provider_catalogs ?? EMPTY_CATALOGS) : EMPTY_CATALOGS,
  );
  const availableProviders = useOrbitSelector((s) =>
    hostId
      ? (s.hostDetails[hostId]?.host.available_providers ?? EMPTY_PROVIDERS)
      : EMPTY_PROVIDERS,
  );
  const workspaceFiles = useOrbitSelector((s) =>
    hostId ? (s.workspaceFilesCache[`${hostId}::${cwd}`] ?? EMPTY_FILES) : EMPTY_FILES,
  );
  const gitDirtyCount = useOrbitSelector((s) => {
    if (!hostId) return 0;
    const rev = s.gitReviews[`${hostId}::${cwd}`];
    return rev?.diff_files?.length ?? 0;
  });
  const activeAgent = useOrbitSelector((s) => {
    if (!hostId || !tabAgentId) return null;
    return (
      s.hostDetails[hostId]?.agents.find((a) => a.agent_id === tabAgentId) ??
      s.stages[`${hostId}::${tabAgentId}`]?.agent ??
      null
    );
  });
  const draftProvider = useOrbitSelector((s) => s.draftProvider);
  const draftAcpAgentId = useOrbitSelector((s) => s.draftAcpAgentId);
  const draftModels = useOrbitSelector((s) => s.draftModels);

  const rootRef = useRef<HTMLDivElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const [promoting, setPromoting] = useState(false);
  const [uploadingFiles, setUploadingFiles] = useState(false);

  const inheritedProvider: ProviderKind = activeAgent?.provider ?? draftProvider;
  const inheritedAcpId = activeAgent?.acp_agent_id ?? draftAcpAgentId ?? null;
  const inheritedModel = activeAgent?.model ?? draftModels[inheritedProvider] ?? null;

  const effectiveProvider: ProviderKind =
    modelOverride?.provider ?? scopeMeta?.provider ?? inheritedProvider;
  const effectiveAcpId = modelOverride
    ? (modelOverride.acpAgentId ?? null)
    : (scopeMeta?.acpAgentId ?? inheritedAcpId);
  const effectiveModel = modelOverride
    ? modelOverride.model
    : (scopeMeta?.model ?? inheritedModel);

  const effectiveProviderLabel = useMemo(() => {
    if (!modelOverride && activeAgent?.provider_label) return activeAgent.provider_label;
    if (effectiveProvider === "acp") {
      return effectiveAcpId ?? formatProviderLabel("acp");
    }
    return formatProviderLabel(effectiveProvider);
  }, [modelOverride, activeAgent?.provider_label, effectiveProvider, effectiveAcpId]);

  const effectiveCatalog = useMemo(
    () => getCatalogForProvider(providerCatalogs, effectiveProvider),
    [providerCatalogs, effectiveProvider],
  );
  const inheritedCatalog = useMemo(
    () => getCatalogForProvider(providerCatalogs, inheritedProvider),
    [providerCatalogs, inheritedProvider],
  );

  const effectiveModelLabel = useMemo(() => {
    if (!effectiveModel) return effectiveProviderLabel;
    return formatCatalogModelLabel(effectiveCatalog, effectiveModel);
  }, [effectiveModel, effectiveCatalog, effectiveProviderLabel]);

  const entriesRef = useRef(entries);
  entriesRef.current = entries;
  const scopeMetaRef = useRef(scopeMeta);
  scopeMetaRef.current = scopeMeta;

  // Hydrate persisted SQLite side thread & trigger 0-token predictive pre-warm on scope open/change.
  useEffect(() => {
    if (!hostId) return;
    const isStreamingEntry = entriesRef.current.some((e) => e.status === "streaming");
    if (!isStreamingEntry && !scopeMetaRef.current?.hydrated) {
      void orbitActions.hydrateSideQuestionThread(scope, {
        hostId,
        agentId: tabAgentId,
        cwd,
        threadKey,
      });
    }
    if (!isStreamingEntry) {
      void orbitActions.warmSideQuestionSession(scope, {
        hostId,
        agentId: tabAgentId,
        cwd,
        threadKey,
      });
    }
  }, [scope, hostId, tabAgentId, cwd, threadKey]);

  useEffect(() => {
    if (!targetEntryId || !rootRef.current) return;
    const el = rootRef.current.querySelector<HTMLElement>(
      `[data-side-question-id="${CSS.escape(targetEntryId)}"]`,
    );
    el?.scrollIntoView({ behavior: "smooth", block: "start" });
  }, [targetEntryId, focusNonce]);

  const isStreaming = entries.some((e) => e.status === "streaming");
  const promptHistory = useMemo(() => entries.map((e) => e.question), [entries]);
  const lastEntry = entries[entries.length - 1];
  const contentVersion = `${entries.length}:${lastEntry?.id ?? ""}:${lastEntry?.answer.length ?? 0}:${lastEntry?.steps?.length ?? 0}:${lastEntry?.thinking?.length ?? 0}:${lastEntry?.status ?? ""}`;

  // Detect new main-thread activity since last side-thread sync.
  const parentLatestSeq = Math.max(
    activeAgent?.latest_seq ?? 0,
    scopeMeta?.parentLatestSeq ?? 0,
  );
  const syncedParentSeq = scopeMeta?.syncedParentSeq ?? 0;
  const behindEvents =
    Boolean(tabAgentId) &&
    syncedParentSeq > 0 &&
    parentLatestSeq > syncedParentSeq
      ? parentLatestSeq - syncedParentSeq
      : 0;

  // Context-aware empty-state suggestions.
  const quickPrompts = useMemo(() => {
    if (activeAgent && isAgentForegroundRunning(activeAgent)) {
      return [
        t("sideQuestion.promptRunningNow"),
        t("sideQuestion.promptRisksSoFar"),
        t("sideQuestion.promptSummarizeChanges"),
      ];
    }
    const statusLower = activeAgent?.status_label?.toLowerCase() ?? "";
    if (statusLower.includes("error") || statusLower.includes("fail")) {
      return [
        t("sideQuestion.promptDiagnoseFailure"),
        t("sideQuestion.promptExplainOutput"),
        t("sideQuestion.promptCheckEdgeCases"),
      ];
    }
    if (gitDirtyCount > 0) {
      return [
        t("sideQuestion.promptReviewDiff"),
        t("sideQuestion.promptCheckEdgeCases"),
        t("sideQuestion.promptSummarizeChanges"),
      ];
    }
    return [
      t("sideQuestion.promptSummarizeChanges"),
      t("sideQuestion.promptExplainOutput"),
      t("sideQuestion.promptCheckEdgeCases"),
    ];
  }, [activeAgent, gitDirtyCount, t]);

  const submitForScope = useCallback(
    (question: string, opts?: { forceFreshFork?: boolean }) => {
      if (!hostId) {
        void orbitActions.submitSideQuestion(question);
        return;
      }
      void orbitActions.submitSideQuestion(question, {
        hostId,
        scopeKey: scope,
        threadKey,
        isDraftNewSession: !tabAgentId,
        agentId: tabAgentId,
        workspaceCwd: cwd,
        forceFreshFork: opts?.forceFreshFork,
      });
    },
    [hostId, scope, threadKey, tabAgentId, cwd],
  );

  const handleSubmit = useCallback(() => {
    if (isStreaming) return;
    const trimmed = draft.trim();
    if (!trimmed && stagedQuotes.length === 0 && stagedAttachments.length === 0) return;
    submitForScope(trimmed);
  }, [draft, isStreaming, stagedQuotes.length, stagedAttachments.length, submitForScope]);

  const handlePromote = useCallback(
    async (worktree: boolean, initialPrompt?: string | null) => {
      if (!hostId || promoting) return;
      setPromoting(true);
      try {
        await orbitActions.promoteSideQuestionToSession({
          scopeOverride: scope,
          hostId,
          agentId: tabAgentId,
          cwd,
          threadKey,
          worktree,
          initialPrompt: initialPrompt ?? null,
        });
      } finally {
        setPromoting(false);
      }
    },
    [hostId, promoting, scope, threadKey, tabAgentId, cwd],
  );

  const handleRefreshSnapshot = useCallback(() => {
    if (!hostId) return;
    void orbitActions.resetSideQuestionThread(false, scope, {
      hostId,
      agentId: tabAgentId,
      cwd,
      threadKey,
    });
  }, [hostId, scope, threadKey, tabAgentId, cwd]);

  const lastAutoSyncedSeqRef = useRef<string | null>(null);
  useEffect(() => {
    if (
      entries.length !== 0 ||
      behindEvents <= 0 ||
      isStreaming ||
      !hostId ||
      !hostCard?.supports_rich_side_sessions
    ) {
      return;
    }
    const marker = `${scope}:${parentLatestSeq}`;
    if (lastAutoSyncedSeqRef.current === marker) return;
    lastAutoSyncedSeqRef.current = marker;
    handleRefreshSnapshot();
  }, [
    entries.length,
    behindEvents,
    isStreaming,
    hostId,
    hostCard?.supports_rich_side_sessions,
    scope,
    parentLatestSeq,
    handleRefreshSnapshot,
  ]);

  const handleClear = useCallback(() => {
    if (!hostId) {
      orbitActions.clearSideQuestions(scope);
      return;
    }
    void orbitActions.resetSideQuestionThread(true, scope, {
      hostId,
      agentId: tabAgentId,
      cwd,
      threadKey,
    });
  }, [hostId, scope, threadKey, tabAgentId, cwd]);

  const handleStageFiles = useCallback(
    async (files: FileList | null) => {
      if (!files || files.length === 0 || !hostId) return;
      setUploadingFiles(true);
      try {
        for (const file of Array.from(files)) {
          const bytes = new Uint8Array(await file.arrayBuffer());
          const staged = await orbitIpc.stageHostAttachmentBytes(hostId, file.name, bytes);
          orbitActions.addSideQuestionAttachment(
            {
              path: staged.path,
              display_name: staged.filename || file.name,
              mime_type: file.type || null,
            },
            scope,
          );
        }
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setUploadingFiles(false);
      }
    },
    [hostId, scope],
  );

  const handleAttachWorkspaceFile = useCallback(
    (relPath: string) => {
      const fullPath =
        relPath.startsWith("/") || cwd === "~" ? relPath : `${cwd.replace(/\/+$/, "")}/${relPath}`;
      orbitActions.addSideQuestionAttachment(
        {
          path: fullPath,
          display_name: relPath,
          mime_type: null,
        },
        scope,
      );
    },
    [cwd, scope],
  );

  const syncTooltip = useMemo(() => {
    if (behindEvents > 0) {
      return t("sideQuestion.behindTooltip");
    }
    if (scopeMeta?.strategy === "native_fork") {
      return t("sideQuestion.nativeForkTooltip");
    }
    if (scopeMeta?.warm) {
      return t("sideQuestion.warmSnapshotTooltip");
    }
    if (hostCard?.supports_rich_side_sessions) {
      return t("sideQuestion.readyTooltip");
    }
    return t("sideQuestion.legacyTooltip");
  }, [behindEvents, scopeMeta?.strategy, scopeMeta?.warm, hostCard?.supports_rich_side_sessions, t]);

  const canPromote = Boolean(
    hostId &&
      hostCard?.supports_rich_side_sessions &&
      (entries.length > 0 || Boolean(tabAgentId)),
  );
  const topFiles = useMemo(() => workspaceFiles.slice(0, 8), [workspaceFiles]);
  const otherProviders = useMemo(
    () =>
      availableProviders.filter(
        (p) => p !== inheritedProvider && p !== "acp",
      ),
    [availableProviders, inheritedProvider],
  );

  return (
    <div ref={rootRef} className="orbit-stage-enter flex min-h-0 flex-1 flex-col overflow-hidden">
      {/* Hidden file picker for side-question attachments */}
      <input
        ref={fileInputRef}
        type="file"
        multiple
        className="hidden"
        onChange={(e) => {
          void handleStageFiles(e.target.files);
          e.target.value = "";
        }}
      />

      {/* 32px Semantic Context Header aligned with SubagentTab */}
      <SidePanelHeader height={32} className="border-border-subtle text-[11.5px]">
        <div className="flex min-w-0 flex-1 items-center gap-1.5 overflow-hidden">
          <ProviderIcon provider={effectiveProvider} className="size-[13px] shrink-0 opacity-85" />
          <span
            title={effectiveModel ?? effectiveProviderLabel}
            className="text-ink-primary min-w-0 truncate font-medium"
          >
            {effectiveModelLabel}
          </span>

          {entries.length > 0 && behindEvents > 0 ? (
            <SimpleTooltip label={syncTooltip} side="bottom">
              <button
                type="button"
                onClick={handleRefreshSnapshot}
                className="text-signal-warning hover:bg-signal-warning-bg inline-flex shrink-0 cursor-pointer items-center gap-1 rounded-[5px] px-1.5 py-0.5 text-[11px] font-medium transition-colors"
              >
                <span aria-hidden="true" className="bg-signal-warning size-[5px] rounded-full" />
                <span>{t("sideQuestion.newActivityBadge")}</span>
              </button>
            </SimpleTooltip>
          ) : (
            <SimpleTooltip label={syncTooltip} side="bottom">
              <span className="inline-flex shrink-0 items-center gap-1 text-[11px] text-ink-muted">
                <span
                  aria-hidden="true"
                  className={cn(
                    "size-[5.5px] rounded-full",
                    scopeMeta?.strategy === "native_fork"
                      ? "bg-signal-success"
                      : scopeMeta?.warm
                        ? "bg-ink-tertiary"
                        : "bg-ink-faint",
                  )}
                />
                {scopeMeta?.strategy === "native_fork" && (
                  <span className="hidden sm:inline">{t("sideQuestion.cachedShort")}</span>
                )}
              </span>
            </SimpleTooltip>
          )}
        </div>

        <div className="flex shrink-0 items-center gap-1">
          {canPromote && (
            <div className="border-border-subtle bg-surface-recessed/65 inline-flex items-center overflow-hidden rounded-[6px] border">
              <SimpleTooltip label={t("sideQuestion.promoteSameDirTooltip")} side="bottom">
                <button
                  type="button"
                  disabled={promoting}
                  onClick={() => void handlePromote(false)}
                  className="text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex h-[22px] cursor-pointer items-center gap-1 px-2 text-[11px] font-medium transition-colors disabled:opacity-50"
                >
                  {promoting ? (
                    <OrbitSpinner size={10} />
                  ) : (
                    <ArrowUpRight className="size-[11.5px]" />
                  )}
                  <span>{t("sideQuestion.promoteAction")}</span>
                </button>
              </SimpleTooltip>
              <DropdownMenu>
                <DropdownMenuTrigger asChild>
                  <button
                    type="button"
                    disabled={promoting}
                    aria-label={t("sideQuestion.promoteOptionsAria")}
                    className="border-border-subtle text-ink-tertiary hover:text-ink-primary hover:bg-accent inline-flex h-[22px] w-[18px] cursor-pointer items-center justify-center border-l transition-colors disabled:opacity-50"
                  >
                    <ChevronDown className="size-[11px]" />
                  </button>
                </DropdownMenuTrigger>
                <DropdownMenuContent align="end" sideOffset={4}>
                  <DropdownMenuItem onSelect={() => void handlePromote(false)}>
                    <span className="flex items-center gap-2">
                      <ArrowUpRight className="size-3.5 text-ink-tertiary" />
                      <span>{t("sideQuestion.promoteSameDir")}</span>
                    </span>
                  </DropdownMenuItem>
                  <DropdownMenuItem onSelect={() => void handlePromote(true)}>
                    <span className="flex items-center gap-2">
                      <FolderGit2 className="size-3.5 text-ink-tertiary" />
                      <span>{t("sideQuestion.promoteNewWorktree")}</span>
                    </span>
                  </DropdownMenuItem>
                </DropdownMenuContent>
              </DropdownMenu>
            </div>
          )}

          {entries.length > 0 && (
            <IconButton
              size="xs"
              tone="subtle"
              tooltip={t("sideQuestion.clearThreadTooltip")}
              onClick={handleClear}
            >
              <Trash2 className="size-[12.5px]" />
            </IconButton>
          )}
        </div>
      </SidePanelHeader>

      {/* Shared Conversation Viewport matching main StreamStage prose & bubbles */}
      <ConversationViewport
        hostId={hostId}
        cwd={cwd}
        resetKey={scope}
        contentVersion={contentVersion}
        viewportClassName="px-5 py-5"
        contentClassName={entries.length === 0 ? "flex min-h-full flex-col" : undefined}
      >
        {entries.length === 0 ? (
          <div className="flex flex-1 flex-col items-center justify-center px-4 py-8 text-center">
            <div className="flex max-w-[310px] flex-col gap-5">
              <div className="flex flex-col gap-1.5">
                <h3 className="text-foreground text-[15px] font-medium tracking-[-0.015em]">
                  {t("sideQuestion.title")}
                </h3>
                <p className="text-muted-foreground text-[13px] leading-[1.55]">
                  {t("sideQuestion.emptyDescription")}
                </p>
              </div>

              <div className="flex flex-col items-center gap-1.5">
                {quickPrompts.map((prompt) => (
                  <button
                    key={prompt}
                    type="button"
                    onClick={() => submitForScope(prompt)}
                    className="border-border/80 bg-elevated/45 text-foreground/80 hover:border-foreground/20 hover:bg-accent/70 hover:text-foreground inline-flex max-w-full cursor-pointer items-center rounded-full border px-3 py-1 text-[13px] leading-[18px] transition-colors"
                  >
                    <span className="truncate">{prompt}</span>
                  </button>
                ))}
              </div>
            </div>
          </div>
        ) : (
          <div className="flex flex-col gap-7">
            {entries.map((entry) => {
              const entryCacheRead = entry.usage?.cache_read_tokens ?? 0;
              const entryMetaLabel = [
                entry.model ? prettifyModelSlug(entry.model) : entry.providerLabel,
                entryCacheRead > 0 || entry.strategy === "native_fork"
                  ? t("sideQuestion.cachedShort")
                  : null,
              ]
                .filter(Boolean)
                .join(" · ");

              return (
                <div
                  key={entry.id}
                  data-side-question-id={entry.id}
                  className="orbit-bubble-enter flex flex-col gap-3.5"
                >
                  {/* Attached quote / file chips on user prompt */}
                  <SideAttachmentChips
                    quotes={entry.quotes}
                    attachments={entry.attachments}
                    className="justify-end"
                  />

                  <ConversationUserBubble text={entry.question} />

                  {/* Assistant Side Answer (full primary conversation typography) */}
                  <div className="flex flex-col gap-2">
                    <SideEntryTrace entry={entry} hostId={hostId} cwd={cwd} />

                    {entry.status === "streaming" &&
                    !entry.answer &&
                    !(entry.steps?.length) &&
                    !(entry.thinking?.trim()) ? (
                      <div className="text-ink-tertiary flex items-center gap-2 py-1 text-[13px]">
                        <OrbitSpinner size={13} className="shrink-0" />
                        <span className="agent-text-shimmer">
                          {t("sideQuestion.thinkingWith", { provider: entry.providerLabel })}
                        </span>
                      </div>
                    ) : (
                      <>
                        {entry.answer && (
                          <div className="min-w-0 font-(family-name:--orbit-font-content) text-(length:--orbit-read-body) leading-(--orbit-read-leading)">
                            {entry.blocks.length > 0 ? (
                              <MarkdownBlocksView
                                blocks={entry.blocks}
                                streaming={entry.status === "streaming"}
                              />
                            ) : (
                              <div className="selectable-text text-foreground/92 leading-(--orbit-read-leading) whitespace-pre-wrap">
                                {entry.answer}
                              </div>
                            )}
                          </div>
                        )}

                        {entry.writeBlocks && entry.writeBlocks.length > 0 && (
                          <div className="border-signal-warning-border bg-signal-warning-bg text-ink-primary flex flex-col gap-2 rounded-xl border px-3 py-2.5 text-[12.5px] leading-[1.45]">
                            <div className="flex items-start gap-2">
                              <ShieldAlert className="text-signal-warning mt-0.5 size-3.5 shrink-0" />
                              <div className="flex min-w-0 flex-1 flex-col gap-0.5">
                                <span className="font-medium">
                                  {t("sideQuestion.writeBlockedTitle")}
                                </span>
                                <span className="text-ink-secondary text-[12px]">
                                  {entry.writeBlocks
                                    .map((w) => `${w.tool_name}: ${w.reason}`)
                                    .join(" · ")}
                                </span>
                              </div>
                            </div>
                            {canPromote && (
                              <div className="flex items-center gap-1.5 pl-5.5">
                                <button
                                  type="button"
                                  disabled={promoting}
                                  onClick={() =>
                                    void handlePromote(
                                      false,
                                      `Continue from the side investigation and apply the needed edits for: ${entry.question}`,
                                    )
                                  }
                                  className="border-border-subtle bg-surface-base text-ink-primary hover:bg-accent inline-flex cursor-pointer items-center gap-1 rounded-[6px] border px-2 py-1 text-[11.5px] font-medium transition-colors"
                                >
                                  <ArrowUpRight className="size-3" />
                                  <span>{t("sideQuestion.promoteToEdit")}</span>
                                </button>
                              </div>
                            )}
                          </div>
                        )}

                        {entry.status === "cancelled" && (
                          <div className="text-ink-muted text-[11.5px]">
                            {t("sideQuestion.stoppedLabel")}
                          </div>
                        )}

                        {entry.error && (
                          <div className="border-signal-danger-border bg-signal-danger-bg text-ink-primary flex items-start gap-2 rounded-xl border px-3 py-2 text-[13px] leading-[1.45]">
                            <AlertTriangle className="text-signal-danger mt-0.5 size-3.5 shrink-0" />
                            <span className="selectable-text break-words">{entry.error}</span>
                          </div>
                        )}
                      </>
                    )}

                    {(entry.status === "done" || entry.status === "cancelled") &&
                      entry.answer.trim() && (
                        <ConversationMessageFooter
                          copyText={entry.answer}
                          metaLabel={entryMetaLabel}
                          rightSlot={
                            <div className="flex items-center gap-1">
                              <SimpleTooltip label="Quote answer into main composer" side="top">
                                <button
                                  type="button"
                                  onClick={() =>
                                    orbitActions.quoteDiffLineToComposer(
                                      "Side question (/btw)",
                                      null,
                                      entry.answer.trim().slice(0, 1600),
                                    )
                                  }
                                  className="text-ink-tertiary hover:text-ink-primary hover:bg-accent inline-flex cursor-pointer items-center gap-1 rounded-[6px] px-1.5 py-0.5 text-[11px] transition-colors"
                                >
                                  <Quote className="size-3" />
                                  <span>Quote</span>
                                </button>
                              </SimpleTooltip>
                              {hostId && (
                                <SimpleTooltip label="Distill into a reviewed project rule (/learn)" side="top">
                                  <button
                                    type="button"
                                    onClick={() =>
                                      dispatchSlashCommandDialog({
                                        kind: "learn",
                                        hostId,
                                        cwd,
                                        initialMarkdown: entry.answer.trim(),
                                      })
                                    }
                                    className="text-ink-tertiary hover:text-ink-primary hover:bg-accent inline-flex cursor-pointer items-center gap-1 rounded-[6px] px-1.5 py-0.5 text-[11px] transition-colors"
                                  >
                                    <BookMarked className="size-3" />
                                    <span>Rule</span>
                                  </button>
                                </SimpleTooltip>
                              )}
                              <SimpleTooltip
                                label={t("sideQuestion.sendToMainTooltip")}
                                side="top"
                              >
                                <button
                                  type="button"
                                  onClick={(e) =>
                                    orbitActions.sendSideQuestionToMainChat(
                                      `Regarding "${entry.question}":\n${entry.answer}`,
                                      {
                                        sendImmediately: e.shiftKey,
                                        scopeOverride: baseScope,
                                      },
                                    )
                                  }
                                  className="text-ink-tertiary hover:text-ink-primary hover:bg-accent inline-flex cursor-pointer items-center gap-1 rounded-[6px] px-1.5 py-0.5 text-[11px] transition-colors"
                                >
                                  <span>{t("sideQuestion.sendToMain")}</span>
                                  <ArrowUpRight className="size-3" />
                                </button>
                              </SimpleTooltip>
                            </div>
                          }
                        />
                      )}
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </ConversationViewport>

      {/* Upgraded ConversationComposer: active + attachments, active model picker, Esc return, zero dead controls */}
      <ConversationComposer
        variant="docked"
        value={draft}
        onChange={(next) => orbitActions.setSideQuestionDraft(next, scope)}
        onSubmit={handleSubmit}
        onInterrupt={isStreaming ? () => orbitActions.cancelSideQuestion(scope) : undefined}
        onEscapeWhenIdle={() => orbitActions.focusComposer()}
        onPasteFiles={(files) => void handleStageFiles(files)}
        allowSubmitWhenEmpty={stagedQuotes.length > 0 || stagedAttachments.length > 0}
        isBusy={isStreaming}
        enterToSend={enterToSend}
        focusNonce={focusNonce}
        promptHistory={promptHistory}
        placeholder={t("sideQuestion.placeholder", { provider: effectiveProviderLabel })}
        topSlot={
          stagedQuotes.length > 0 || stagedAttachments.length > 0 ? (
            <SideAttachmentChips
              quotes={stagedQuotes}
              attachments={stagedAttachments}
              removeLabel={t("sideQuestion.removeAttachment")}
              onRemoveQuote={(idx) => orbitActions.removeSideQuestionQuote(idx, scope)}
              onRemoveAttachment={(idx) => orbitActions.removeSideQuestionAttachment(idx, scope)}
              className="mb-1.5 px-1"
            />
          ) : undefined
        }
        leftControlsSlot={
          <>
            <DropdownMenu
              onOpenChange={(open) => {
                if (open && hostId && workspaceFiles.length === 0) {
                  void orbitActions.ensureWorkspaceFiles(hostId, cwd);
                }
              }}
            >
              <DropdownMenuTrigger asChild>
                <button
                  type="button"
                  disabled={!hostId || uploadingFiles}
                  aria-label={t("sideQuestion.attachMenuAria")}
                  title={t("sideQuestion.attachMenuAria")}
                  className="text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex size-8.5 shrink-0 cursor-pointer items-center justify-center rounded-full transition-colors disabled:pointer-events-none disabled:opacity-45"
                >
                  {uploadingFiles ? (
                    <OrbitSpinner size={14} />
                  ) : (
                    <Plus className="size-[18px] stroke-[1.75]" />
                  )}
                </button>
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" side="top" sideOffset={6}>
                <DropdownMenuItem onSelect={() => fileInputRef.current?.click()}>
                  <span className="flex items-center gap-2">
                    <Paperclip className="size-3.5 text-ink-tertiary" />
                    <span>{t("sideQuestion.attachFileOrImage")}</span>
                  </span>
                </DropdownMenuItem>
                {topFiles.length > 0 && (
                  <>
                    <DropdownMenuSeparator />
                    <DropdownMenuLabel>{t("sideQuestion.workspaceFilesLabel")}</DropdownMenuLabel>
                    {topFiles.map((file) => (
                      <DropdownMenuItem
                        key={file}
                        onSelect={() => handleAttachWorkspaceFile(file)}
                      >
                        <span className="flex max-w-[240px] items-center gap-2">
                          <FileText className="size-3.5 shrink-0 text-ink-tertiary" />
                          <span className="truncate font-mono text-[12px]">{file}</span>
                        </span>
                      </DropdownMenuItem>
                    ))}
                  </>
                )}
              </DropdownMenuContent>
            </DropdownMenu>

            <DropdownMenu>
              <DropdownMenuTrigger asChild>
                <button
                  type="button"
                  className="text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex h-[30px] max-w-[200px] cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[12.5px] font-medium transition-colors"
                >
                  <ProviderIcon provider={effectiveProvider} className="size-3.5 shrink-0" />
                  <span className="truncate">{effectiveModelLabel}</span>
                  <ChevronDown className="size-3 shrink-0 opacity-65" />
                </button>
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" side="top" sideOffset={6} className="max-h-[320px] overflow-y-auto">
                <DropdownMenuItem
                  onSelect={() => orbitActions.setSideQuestionModelOverride(null, scope)}
                >
                  <span className="flex flex-col">
                    <span className="font-medium">{t("sideQuestion.inheritSessionModel")}</span>
                    <span className="text-ink-muted text-[11px]">
                      {t("sideQuestion.inheritSessionHint")}
                    </span>
                  </span>
                  {!modelOverride && <Check className="size-3.5 shrink-0" />}
                </DropdownMenuItem>

                {inheritedCatalog.models.length > 0 && (
                  <>
                    <DropdownMenuSeparator />
                    <DropdownMenuLabel>{formatProviderLabel(inheritedProvider)}</DropdownMenuLabel>
                    {inheritedCatalog.models.slice(0, 10).map((spec) => {
                      const selected =
                        modelOverride?.provider === inheritedProvider &&
                        modelOverride?.model === spec.id;
                      return (
                        <DropdownMenuItem
                          key={`${inheritedProvider}:${spec.id}`}
                          onSelect={() =>
                            orbitActions.setSideQuestionModelOverride(
                              {
                                provider: inheritedProvider,
                                acpAgentId: inheritedAcpId,
                                model: spec.id,
                                effort: null,
                                fastMode: null,
                              },
                              scope,
                            )
                          }
                        >
                          <span className="truncate">
                            {spec.label || prettifyModelSlug(spec.id)}
                          </span>
                          {selected && <Check className="size-3.5 shrink-0" />}
                        </DropdownMenuItem>
                      );
                    })}
                  </>
                )}

                {otherProviders.length > 0 && (
                  <>
                    <DropdownMenuSeparator />
                    <DropdownMenuLabel>{t("sideQuestion.otherProvidersLabel")}</DropdownMenuLabel>
                    {otherProviders.map((prov) => {
                      const cat = getCatalogForProvider(providerCatalogs, prov);
                      const defaultModel = cat.configured_default_model ?? cat.models[0]?.id ?? null;
                      const selected = modelOverride?.provider === prov;
                      return (
                        <DropdownMenuItem
                          key={`prov:${prov}`}
                          onSelect={() =>
                            orbitActions.setSideQuestionModelOverride(
                              {
                                provider: prov,
                                acpAgentId: null,
                                model: defaultModel,
                                effort: null,
                                fastMode: null,
                              },
                              scope,
                            )
                          }
                        >
                          <span className="flex items-center gap-2">
                            <ProviderIcon provider={prov} className="size-3.5 shrink-0" />
                            <span>{formatProviderLabel(prov)}</span>
                          </span>
                          {selected && <Check className="size-3.5 shrink-0" />}
                        </DropdownMenuItem>
                      );
                    })}
                  </>
                )}
              </DropdownMenuContent>
            </DropdownMenu>
          </>
        }
      />
    </div>
  );
});
