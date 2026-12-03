import { memo, useMemo, useRef, useState, type PointerEvent, type ReactNode } from "react";
import {
  AlertTriangle,
  ArrowUpRight,
  Brain,
  Check,
  FilePenLine,
  FilePlus2,
  FileSearch,
  FileSymlink,
  FileText,
  GitBranch,
  Globe,
  MessageCircleQuestion,
  MessageSquareText,
  Search,
  Terminal as TerminalIcon,
  Timer,
  Wrench,
  type LucideIcon,
} from "lucide-react";
import { MarkdownBlocksView } from "@/components/markdown-blocks";
import { DiffStat } from "@/components/ui/diff-stat";
import { ScrollArea } from "@/components/ui/scroll-area";
import {
  TraceCollapsible,
  TraceCollapsibleContent,
  TraceCollapsibleTrigger,
  TraceDescription,
  TraceIcon,
  TraceLine,
  TraceTitle,
} from "@/components/ui/trace";
import { useLiveSecondClock } from "@/lib/live-clock";
import {
  cancelHoverPrefetch,
  scheduleHoverPrefetch,
  shouldPrefetchOnPointerDown,
} from "@/lib/file-prefetch";
import {
  type DiffLineView,
  type TimelineItemView,
  formatTimerConditionLabel,
} from "@/lib/orbit-ipc";
import {
  type ResolvedSubagentItem,
  classifyGenericSubagentTool,
  extractSubagentMessageCall,
  resolveToolCallSubagent,
} from "@/lib/subagents";
import {
  classifySearchTool,
  describeToolStep,
  formatDurationCompact,
  formatThoughtSummaryLabel,
  parseTimerToolCall,
} from "@/lib/timeline-coalesce";
import { useI18n } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";
import {
  EMPTY_SUBAGENTS,
  type ViewportAnchorHoldFn,
  formatJsonPreview,
  parseUnifiedDiffFallback,
} from "./stage-helpers";
import { StageCopyButton } from "./stage-prompt-controls";

const quickActionClass =
  "text-ink-muted hover:text-ink-primary inline-flex shrink-0 cursor-pointer rounded p-0.5 opacity-0 transition-opacity duration-150 group-hover/tool:opacity-100 group-focus-within/tool:opacity-100 [@media(hover:none)]:opacity-100 motion-reduce:transition-none";

/** Shared restrained monochrome thinking glyph used by both top-level and inner thought rows. */
export function ThinkingGlyph({ active = false }: { active?: boolean }) {
  return (
    <Brain
      className={cn(
        "size-[13px]",
        active &&
          "animate-pulse motion-reduce:animate-none [.orbit-window-hidden_&]:[animation-play-state:paused]",
      )}
      strokeWidth={1.75}
    />
  );
}

function StepOutput({
  text,
  children,
  className = "rounded-lg border bg-surface-recessed",
  viewportClassName = "max-h-44 py-2 pl-3",
}: {
  text: string;
  children?: ReactNode;
  className?: string;
  viewportClassName?: string;
}) {
  return (
    <div className={cn("border-border-subtle relative min-w-0 overflow-hidden", className)}>
      <ScrollArea
        className="w-full min-w-0"
        viewportClassName={cn("overscroll-contain pr-9 [overflow-wrap:anywhere]", viewportClassName)}
      >
        {children ?? (
          <pre className="selectable-text text-ink-secondary font-mono text-[13px] leading-[1.5] whitespace-pre-wrap">
            {text}
          </pre>
        )}
      </ScrollArea>
      <StageCopyButton text={text} className="absolute top-1 right-1.5 z-10" />
    </div>
  );
}

function thinkingInline(text: string): ReactNode {
  const parts = text.split(/(`[^`]+`|\*\*[^*]+\*\*)/g);
  return parts.map((part, i) => {
    if (i % 2 === 0) return part;
    if (part.startsWith("**")) return <strong key={i}>{thinkingInline(part.slice(2, -2))}</strong>;
    return (
      <code key={i} className="bg-surface-recessed rounded px-1 font-mono text-[0.88em]">
        {part.slice(1, -1)}
      </code>
    );
  });
}

/** Thinking items have text only. Keep code literal and format prose without interpreting HTML. */
const ThinkingMarkdown = memo(function ThinkingMarkdown({ text }: { text: string }) {
  const blocks = useMemo(() => {
    const lines = text.split(/\r?\n/);
    const out: ReactNode[] = [];
    const listMarker = /^\s*(?:([-*+])|(\d+)\.)\s+(.+)$/;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (!line.trim()) continue;
      if (/^\s*```/.test(line)) {
        const start = i + 1;
        i = start;
        while (i < lines.length && !/^\s*```\s*$/.test(lines[i])) i++;
        out.push(
          <pre key={start - 1} className="bg-surface-recessed rounded p-2 font-mono whitespace-pre-wrap">
            {lines.slice(start, i).join("\n")}
          </pre>,
        );
        continue;
      }
      const first = line.match(listMarker);
      if (first) {
        const start = i;
        const items = [<li key={i}>{thinkingInline(first[3])}</li>];
        let next = lines[i + 1]?.match(listMarker);
        while (next && Boolean(next[2]) === Boolean(first[2])) {
          i++;
          items.push(
            <li key={i} value={next[2] ? Number(next[2]) : undefined}>
              {thinkingInline(next[3])}
            </li>,
          );
          next = lines[i + 1]?.match(listMarker);
        }
        out.push(first[2] ? (
          <ol key={start} start={Number(first[2])} className="list-decimal pl-5">{items}</ol>
        ) : (
          <ul key={start} className="list-disc pl-5">{items}</ul>
        ));
        continue;
      }
      const heading = line.match(/^\s*(#{1,6})\s+(.+)$/);
      out.push(heading ? (
        <div key={i} role="heading" aria-level={heading[1].length} className="text-ink-primary font-semibold">
          {thinkingInline(heading[2])}
        </div>
      ) : <p key={i}>{thinkingInline(line)}</p>);
    }
    return out;
  }, [text]);
  return (
    <div className="selectable-text text-ink-secondary flex flex-col gap-1 text-[13px] leading-[1.55] whitespace-pre-wrap">
      {blocks}
    </div>
  );
});

/** Inline compact diff preview used when expanding an `Edited` / `Created` step inside a turn. */
export const InlineStepDiffPreview = memo(function InlineStepDiffPreview({
  lines,
  onOpenDiffReview,
}: {
  lines: DiffLineView[];
  onOpenDiffReview?: () => void;
}) {
  const { t } = useI18n();
  const capped = lines.slice(0, 80);
  const remaining = lines.length - capped.length;
  const remainingLabel = t(remaining === 1 ? "stage.moreDiffLine" : "stage.moreDiffLines", { count: remaining });
  return (
    <ScrollArea
      orientation="both"
      className="border-border-subtle bg-surface-recessed rounded-lg border"
      viewportClassName="selectable-text max-h-56 overscroll-contain py-1.5 font-mono text-[13px] leading-[1.5]"
    >
      {capped.map((ln, idx) => {
        if (ln.kind === "meta") return null;
        return (
          <div
            key={idx}
            className={cn(
              "flex min-w-fit px-3 whitespace-pre",
              ln.kind === "added" &&
                "bg-signal-success-bg text-signal-success",
              ln.kind === "removed" &&
                "bg-signal-danger-bg text-signal-danger",
              ln.kind === "hunk_header" &&
                "text-muted-foreground/75 py-0.5 text-[11px] select-none",
              ln.kind === "context" && "text-foreground/80",
            )}
          >
            <span className="w-4 shrink-0 opacity-55 select-none">
              {ln.kind === "added" ? "+" : ln.kind === "removed" ? "-" : " "}
            </span>
            <span>{ln.content}</span>
          </div>
        );
      })}
      {remaining > 0 && (
        <div className="text-ink-muted px-3 py-1 font-sans text-[11px]">
          {onOpenDiffReview ? (
            <button
              type="button"
              onClick={onOpenDiffReview}
              className="hover:text-ink-primary cursor-pointer rounded-sm hover:underline"
            >
              {remainingLabel} · {t("stage.openDiffReview")}
            </button>
          ) : (
            remainingLabel
          )}
        </div>
      )}
    </ScrollArea>
  );
});

export function resolveToolStepIcon(
  item: Extract<TimelineItemView, { item_type: "tool_call" }>,
  descriptorKind: ReturnType<typeof describeToolStep>["kind"],
): LucideIcon {
  switch (descriptorKind) {
    case "file_read":
      return FileText;
    case "file_create":
      return FilePlus2;
    case "file_edit":
      return FilePenLine;
    case "search": {
      if (item.detail.kind === "search") {
        const sub = classifySearchTool(item.detail.query, item.summary_title);
        if (sub === "web") return Globe;
        if (sub === "glob") return FileSearch;
      }
      return Search;
    }
    case "shell":
      return TerminalIcon;
    case "subagent":
      return GitBranch;
    case "timer":
      return Timer;
    case "generic": {
      if (item.detail.kind === "generic") {
        if (parseTimerToolCall(item.detail.tool_name, item.detail.arguments_json)) return Timer;
        const subagentKind = classifyGenericSubagentTool(item.detail.tool_name);
        if (subagentKind === "dispatch") return GitBranch;
        if (subagentKind === "message") return MessageSquareText;
      }
      return Wrench;
    }
  }
}

export function resolveLiveToolCallIcon(
  item: Extract<TimelineItemView, { item_type: "tool_call" }>,
): LucideIcon {
  switch (item.detail.kind) {
    case "file_read":
      return FileText;
    case "file_edit": {
      const isCreate =
        /^(?:create|created|write|wrote)\b/i.test(item.summary_title.trim()) ||
        Boolean(item.detail.unified_diff && /---\s+\/dev\/null/.test(item.detail.unified_diff));
      return isCreate ? FilePlus2 : FilePenLine;
    }
    case "search":
      return resolveToolStepIcon(item, "search");
    case "shell":
      return TerminalIcon;
    case "subagent":
      return GitBranch;
    case "generic": {
      if (parseTimerToolCall(item.detail.tool_name, item.detail.arguments_json)) return Timer;
      const subagentKind = classifyGenericSubagentTool(item.detail.tool_name);
      if (subagentKind === "dispatch") return GitBranch;
      if (subagentKind === "message") return MessageSquareText;
      return Wrench;
    }
  }
}

export const SILENT_STALL_THRESHOLD_MS = 90_000;
export const THINKING_STALL_THRESHOLD_MS = 90_000;
export const QUEUED_NO_PROGRESS_THRESHOLD_MS = 30_000;

export function computeLiveStallState({
  nowMs,
  startedAtMs,
  lastActivityMs,
  lastVisibleProgressMs,
  isNetworkOffline = false,
  stallLabel,
  queuedNotificationCount = 0,
}: {
  nowMs: number;
  startedAtMs: number;
  lastActivityMs?: number | null;
  lastVisibleProgressMs?: number | null;
  isNetworkOffline?: boolean;
  stallLabel?: string | null;
  queuedNotificationCount?: number;
}) {
  const elapsedMs = Math.max(0, nowMs - startedAtMs);
  const effectiveActivityMs = lastActivityMs ?? startedAtMs;
  const effectiveVisibleProgressMs = lastVisibleProgressMs ?? effectiveActivityMs;
  const silentMs = Math.max(0, nowMs - effectiveActivityMs);
  const noProgressMs = Math.max(0, nowMs - effectiveVisibleProgressMs);

  const isSilentStall =
    !isNetworkOffline && stallLabel !== null && silentMs >= SILENT_STALL_THRESHOLD_MS;
  const isThinkingStall =
    !isNetworkOffline &&
    stallLabel !== null &&
    !isSilentStall &&
    typeof lastVisibleProgressMs === "number" &&
    effectiveActivityMs > lastVisibleProgressMs &&
    noProgressMs >= THINKING_STALL_THRESHOLD_MS;
  // "Interrupt & continue" only makes sense when queued follow-up messages are waiting to run.
  // With an empty queue, long silence shows the calm elapsed / waiting hint without prompting
  // the user to falsely interrupt an active tool-argument or deep-thinking turn.
  const showInterruptContinue =
    !isNetworkOffline &&
    queuedNotificationCount > 0 &&
    (isSilentStall ||
      isThinkingStall ||
      noProgressMs >= QUEUED_NO_PROGRESS_THRESHOLD_MS);

  return {
    elapsedMs,
    isSilentStall,
    isThinkingStall,
    showInterruptContinue,
  };
}

/** Isolated 1-second live elapsed ticker (quiet duration only). */
export const InlineLiveElapsed = memo(function InlineLiveElapsed({
  startedAtMs,
}: {
  startedAtMs: number;
}) {
  const { locale } = useI18n();
  const nowMs = useLiveSecondClock(true);
  const elapsedMs = Math.max(0, nowMs - startedAtMs);

  if (elapsedMs < 1000) return null;

  return (
    <TraceDescription>
      {formatDurationCompact(elapsedMs, locale)}
    </TraceDescription>
  );
});

const ToolStepDetail = memo(function ToolStepDetail({
  item,
  onOpenDiffReview,
}: {
  item: Extract<TimelineItemView, { item_type: "tool_call" }>;
  onOpenDiffReview?: () => void;
}) {
  const { t, locale } = useI18n();
  const { detail } = item;
  const diffLines = useMemo<DiffLineView[]>(() => {
    if (detail.kind !== "file_edit") return [];
    if (item.diff_files[0]?.lines && item.diff_files[0].lines.length > 0) {
      return item.diff_files[0].lines;
    }
    return detail.unified_diff ? parseUnifiedDiffFallback(detail.unified_diff) : [];
  }, [detail, item.diff_files]);
  const genericArgsPreview = useMemo(
    () => (detail.kind === "generic" ? formatJsonPreview(detail.arguments_json) : ""),
    [detail],
  );
  switch (detail.kind) {
    case "shell":
      return (
        <StepOutput
          text={detail.output_preview || detail.command}
          className={cn(
            "rounded-lg border",
            item.status === "failed" || item.status === "denied"
              ? "border-signal-danger-border bg-signal-danger-bg"
              : "bg-surface-recessed",
          )}
          viewportClassName="max-h-56 py-2 pl-3"
        >
          <pre className="selectable-text font-mono text-[13px] leading-[1.5] whitespace-pre-wrap">
            <span className="text-ink-muted select-none">$ </span>
            <span className="text-ink-primary">{detail.command}</span>
            {detail.output_preview ? (
              <span className="text-ink-secondary">{`\n\n${detail.output_preview}`}</span>
            ) : item.status !== "running" && (
              <span className="text-ink-muted select-none">{"\n\n"}{t("stage.noOutput")}</span>
            )}
          </pre>
        </StepOutput>
      );
    case "file_edit":
      return <InlineStepDiffPreview lines={diffLines} onOpenDiffReview={onOpenDiffReview} />;
    case "subagent":
      return <StepOutput text={detail.prompt_preview} />;
    case "generic": {
      const parsedTimer = parseTimerToolCall(detail.tool_name, detail.arguments_json);
      if (parsedTimer) {
        const metaParts: string[] = [];
        if (parsedTimer.durationSeconds !== null) {
          metaParts.push(formatDurationCompact(parsedTimer.durationSeconds * 1000, locale));
        }
        if (parsedTimer.cronExpression) {
          metaParts.push(parsedTimer.cronExpression);
        }
        if (parsedTimer.condition) {
          const condLower = parsedTimer.condition.toLowerCase();
          if (condLower === "any" || condLower === "any_message") {
            metaParts.push(formatTimerConditionLabel({ kind: "any_message" }));
          } else if (condLower === "all_subagents" || condLower === "all_subagents_settled") {
            metaParts.push(formatTimerConditionLabel({ kind: "all_subagents_settled" }));
          } else if (condLower === "all_peers" || condLower === "all_peers_settled") {
            metaParts.push(formatTimerConditionLabel({ kind: "all_peers_settled" }));
          } else if (condLower.startsWith("sender:")) {
            metaParts.push(
              formatTimerConditionLabel({
                kind: "sender",
                sender_id: parsedTimer.condition.slice("sender:".length).trim(),
              }),
            );
          } else if (condLower.startsWith("file:")) {
            metaParts.push(
              formatTimerConditionLabel({
                kind: "file_changed",
                path: parsedTimer.condition.slice("file:".length).trim(),
              }),
            );
          } else {
            metaParts.push(parsedTimer.condition);
          }
        }
        if (parsedTimer.timerId) {
          metaParts.push(parsedTimer.timerId);
        }
        const metaLine = metaParts.join(" · ");
        if (parsedTimer.prompt || metaLine) {
          const copyText = parsedTimer.prompt ?? metaLine;
          return (
            <StepOutput text={copyText} viewportClassName="max-h-60 py-2 pl-3">
              <div className="flex flex-col gap-1">
                {metaLine && (
                  <div className="text-ink-tertiary font-mono text-[11px] leading-[1.4]">
                    {metaLine}
                  </div>
                )}
                {parsedTimer.prompt && (
                  <p className="selectable-text text-ink-secondary text-[13px] leading-[1.5] whitespace-pre-wrap">
                    {parsedTimer.prompt}
                  </p>
                )}
              </div>
            </StepOutput>
          );
        }
      }
      const message = extractSubagentMessageCall(item)?.message;
      if (!message) return <StepOutput text={genericArgsPreview} />;
      return (
        <StepOutput text={message} viewportClassName="max-h-60 py-2 pl-3">
          <p className="selectable-text text-ink-secondary text-[13px] leading-[1.5] whitespace-pre-wrap">{message}</p>
        </StepOutput>
      );
    }
    default:
      return null;
  }
});
export const StepItemRow = memo(function StepItemRow({
  item,
  hostId,
  agentId,
  cwd,
  holdViewport,
  followBottomOnExpand = false,
  isActivelyThinking = false,
  thoughtDurationMs = null,
  autoExpandError = false,
  sessionSubagents,
  onOpenSubagent,
}: {
  item: TimelineItemView;
  hostId?: string;
  agentId?: string;
  cwd: string;
  holdViewport: ViewportAnchorHoldFn;
  followBottomOnExpand?: boolean;
  isActivelyThinking?: boolean;
  thoughtDurationMs?: number | null;
  autoExpandError?: boolean;
  sessionSubagents?: readonly ResolvedSubagentItem[];
  onOpenSubagent?: (subagent: ResolvedSubagentItem) => void;
}) {
  const { t, locale } = useI18n();
  const defaultOpen =
    autoExpandError &&
    item.item_type === "tool_call" &&
    (item.status === "failed" || item.status === "denied");
  const [expanded, setExpanded] = useState(defaultOpen);
  const [hasOpened, setHasOpened] = useState(defaultOpen);
  if (expanded && !hasOpened) {
    setHasOpened(true);
  }
  const triggerRef = useRef<HTMLButtonElement | null>(null);

  function renderStep(
    line: ReactNode,
    detail?: (() => ReactNode) | false | null,
    actions?: ReactNode,
    triggerLabel?: string,
    preserveSummaryWidth = false,
  ) {
    const hasDetail = Boolean(detail);
    const summary = hasDetail ? (
      <TraceCollapsibleTrigger
        ref={triggerRef}
        aria-label={triggerLabel}
        className={preserveSummaryWidth ? "shrink-0" : undefined}
      >
        {line}
      </TraceCollapsibleTrigger>
    ) : line;
    const header = actions ? (
      <div className="group/tool flex min-w-0 items-center gap-2">
        {summary}
        {actions}
      </div>
    ) : summary;

    if (!hasDetail || !detail) return header;
    return (
      <TraceCollapsible
        open={expanded}
        onOpenChange={(open) => holdViewport(triggerRef.current, () => setExpanded(open), "top", {
          intent: open ? "expand" : "collapse",
          followBottom: followBottomOnExpand,
        })}
      >
        {header}
        <TraceCollapsibleContent>{hasOpened ? detail() : null}</TraceCollapsibleContent>
      </TraceCollapsible>
    );
  }

  if (item.item_type === "assistant_thinking") {
    const trimmed = item.text.trim();
    const label = isActivelyThinking
      ? t("stage.thinkingPending")
      : formatThoughtSummaryLabel(thoughtDurationMs, 1, locale);
    return renderStep(
      <TraceLine status={isActivelyThinking ? "running" : undefined}>
        <TraceIcon>
          <ThinkingGlyph active={isActivelyThinking} />
        </TraceIcon>
        <TraceTitle>{label}</TraceTitle>
      </TraceLine>,
      trimmed.length > 0 && (() => (
        <StepOutput text={item.text} className="bg-transparent" viewportClassName="max-h-56">
          <ThinkingMarkdown text={trimmed} />
        </StepOutput>
      )),
    );
  }

  if (item.item_type === "assistant_message") {
    const trimmed = item.text.trim();
    if (!trimmed) return null;
    const preview = trimmed.replace(/\s+/g, " ");
    const compact = !trimmed.includes("\n") && preview.length <= 120;
    if (compact && item.blocks.length > 0) {
      return (
        <TraceLine render={<div />} className="items-start">
          <TraceIcon><MessageSquareText /></TraceIcon>
          <TraceTitle render={<div />} className="overflow-visible whitespace-normal">
            <MarkdownBlocksView blocks={item.blocks} streaming={item.streaming} compact />
          </TraceTitle>
        </TraceLine>
      );
    }
    return renderStep(
      <TraceLine>
        <TraceIcon><MessageSquareText /></TraceIcon>
        <TraceTitle className={compact ? "selectable-text whitespace-normal" : undefined}>{preview}</TraceTitle>
      </TraceLine>,
      !compact && (() => (
        <StepOutput text={item.text} className="bg-transparent" viewportClassName="pl-0">
          {item.blocks.length ? (
            <MarkdownBlocksView blocks={item.blocks} streaming={item.streaming} />
          ) : (
            <p className="selectable-text whitespace-pre-wrap">{trimmed}</p>
          )}
        </StepOutput>
      )),
    );
  }

  if (item.item_type === "permission_request") {
    const decision = item.resolved_decision;
    if (decision == null) return null;
    const denied = /deny|denied|reject|decline|cancel/i.test(decision);
    let decisionLabel = decision.replace(/_/g, " ") || t("stage.resolved");
    if (denied) decisionLabel = t("stage.permissionDenied");
    else if (decision === "allow_always" || decision === "always") decisionLabel = t("stage.permissionAlwaysAllowed");
    else if (decision === "allow" || decision === "allow_once" || decision === "accept") decisionLabel = t("stage.permissionAllowed");
    return (
      <TraceLine status={denied ? "error" : undefined}>
        <TraceIcon>{denied ? <AlertTriangle /> : <Check className="text-signal-success" />}</TraceIcon>
        <TraceTitle>{item.title} · {decisionLabel}</TraceTitle>
      </TraceLine>
    );
  }

  if (item.item_type === "question_request") {
    if (!item.resolved_answers) return null;
    return (
      <TraceLine>
        <TraceIcon><Check className="text-signal-info" /></TraceIcon>
        <TraceTitle>
          {t(item.questions.length === 1 ? "stage.answeredQuestion" : "stage.answeredQuestions", { count: item.questions.length })}
        </TraceTitle>
      </TraceLine>
    );
  }

  if (item.item_type !== "tool_call") {
    return null;
  }

  const desc = describeToolStep(item, cwd, locale);
  const isError = desc.isFailed || desc.isDenied;
  const IconComp = resolveToolStepIcon(item, desc.kind);

  const hasFileEditDiff =
    (item.diff_files[0]?.lines?.length ?? 0) > 0 ||
    (item.detail.kind === "file_edit" && Boolean(item.detail.unified_diff?.trim()));

  const hasExpandableDetail =
    desc.hasExpandableDetail &&
    (item.detail.kind !== "file_edit" || hasFileEditDiff);
  const openFilePath = desc.openPath;
  const canOpenFileInDiff =
    Boolean(openFilePath) && (desc.kind === "file_edit" || desc.kind === "file_create");
  const canOpenFileDirect = Boolean(openFilePath) && desc.kind === "file_read";
  const resolvedSubagentMatch = resolveToolCallSubagent(
    item,
    sessionSubagents ?? EMPTY_SUBAGENTS,
    hostId,
  );
  const handleOpenResolvedSubagent = () => {
    if (!resolvedSubagentMatch) return;
    if (onOpenSubagent) {
      onOpenSubagent(resolvedSubagentMatch.subagent);
      return;
    }
    const sa = resolvedSubagentMatch.subagent;
    orbitActions.openSubagentTab({
      callId: sa.callId,
      role: sa.title,
      promptPreview: sa.promptPreview,
      childAgentId: sa.childAgentId,
      childHostId: sa.childHostId || undefined,
      providerSubagentId: sa.providerSubagentId,
      parentAgentId: agentId || undefined,
    });
  };
  const displayTarget =
    desc.target || (resolvedSubagentMatch ? resolvedSubagentMatch.subagent.title : "");
  const readStartLine = item.detail.kind === "file_read" ? item.detail.start_line : null;
  const readEndLine = item.detail.kind === "file_read" ? item.detail.end_line : null;
  const canOpenTargetDirectly = Boolean(
    openFilePath && ((canOpenFileInDiff && !hasExpandableDetail) || canOpenFileDirect),
  );
  const handleOpenTargetFile = () => {
    if (!openFilePath) return;
    if (canOpenFileInDiff) {
      orbitActions.openInspectorForFile(openFilePath, "session_turns");
      return;
    }
    if (canOpenFileDirect) {
      orbitActions.openFileInSidePanel(openFilePath, {
        hostId,
        cwd,
        focusLine: readStartLine,
        focusEndLine: readEndLine,
      });
    }
  };

  const openTarget = resolvedSubagentMatch
    ? handleOpenResolvedSubagent
    : canOpenTargetDirectly ? handleOpenTargetFile : undefined;
  const targetTitle = resolvedSubagentMatch
    ? t("stage.openSubagentDetails")
    : t(canOpenFileInDiff ? "stage.openTargetDiff" : "stage.openTargetInPanel", { target: displayTarget });
  const hasExternalTarget = Boolean(displayTarget && openTarget);
  const hasInlineTarget = Boolean(displayTarget && !openTarget);
  const line = (
    <TraceLine
      status={isError ? "error" : desc.isRunning ? "running" : undefined}
      className={hasExternalTarget ? "shrink-0" : undefined}
    >
      <TraceIcon>{isError ? <AlertTriangle /> : <IconComp />}</TraceIcon>
      <TraceTitle className={!hasInlineTarget ? "shrink-0" : undefined}>
        {desc.verb}
        {hasInlineTarget && <> <span className="font-mono">{displayTarget}</span></>}
      </TraceTitle>
      {desc.secondaryMeta && !canOpenFileDirect && (
        <TraceDescription className="min-w-0 shrink truncate">{desc.secondaryMeta}</TraceDescription>
      )}
      {(desc.additions > 0 || desc.deletions > 0) && (
        <TraceDescription><DiffStat size="xs" additions={desc.additions} deletions={desc.deletions} /></TraceDescription>
      )}
      {desc.kind === "shell" && !desc.isRunning && desc.exitCode !== null && desc.exitCode !== 0 && (
        <TraceDescription className="text-destructive">{t("stage.exitCode", { code: desc.exitCode })}</TraceDescription>
      )}
    </TraceLine>
  );

  const handlePrefetchTargetHover =
    canOpenFileDirect && !canOpenFileInDiff && openFilePath
      ? () =>
          scheduleHoverPrefetch(() =>
            orbitActions.prefetchWorkspaceFile(openFilePath, { hostId, cwd, intent: "hover" }),
          )
      : undefined;
  const handlePrefetchTargetLeave =
    canOpenFileDirect && !canOpenFileInDiff && openFilePath ? cancelHoverPrefetch : undefined;
  const handlePrefetchTargetPointerDown =
    canOpenFileDirect && !canOpenFileInDiff && openFilePath
      ? (e: PointerEvent) => {
          if (shouldPrefetchOnPointerDown(e)) {
            cancelHoverPrefetch();
            orbitActions.prefetchWorkspaceFile(openFilePath, { hostId, cwd, intent: "press" });
          }
        }
      : undefined;

  const handleAskAboutFailure = isError
    ? () => {
        let detailContent = item.summary_title;
        if (item.detail.kind === "shell") {
          const exitPart =
            item.detail.exit_code !== null ? ` (exit ${item.detail.exit_code})` : "";
          const outPart = item.detail.output_preview
            ? `\n\n${item.detail.output_preview.slice(0, 3200)}`
            : "";
          detailContent = `$ ${item.detail.command}${exitPart}${outPart}`;
        } else if (item.detail.kind === "generic") {
          detailContent = `${item.detail.tool_name}\n${item.detail.arguments_json.slice(0, 2000)}`;
        } else if (item.detail.kind === "file_edit") {
          detailContent = `${item.detail.path}\n${(item.detail.unified_diff ?? "").slice(0, 2000)}`;
        }
        orbitActions.askSideQuestionWithQuote({
          label: `${desc.verb}${displayTarget ? ` ${displayTarget}` : ""}`,
          path: openFilePath ?? null,
          content: detailContent,
        });
      }
    : undefined;

  const actions = (openTarget || canOpenFileInDiff || canOpenFileDirect || handleAskAboutFailure) && (
    <>
      {displayTarget && openTarget && (
        <button
          type="button"
          title={targetTitle}
          onMouseEnter={!resolvedSubagentMatch ? handlePrefetchTargetHover : undefined}
          onMouseLeave={!resolvedSubagentMatch ? handlePrefetchTargetLeave : undefined}
          onPointerDown={!resolvedSubagentMatch ? handlePrefetchTargetPointerDown : undefined}
          onClick={openTarget}
          className={cn(
            "min-w-0 cursor-pointer truncate rounded-sm text-left text-[13px] leading-[18px] hover:underline",
            resolvedSubagentMatch ? "font-medium" : "font-mono",
            desc.isRunning ? "shimmer" : "text-ink-secondary hover:text-ink-primary",
          )}
        >
          {displayTarget}
        </button>
      )}
      {canOpenFileDirect && desc.secondaryMeta && (
        <button
          type="button"
          title={t("stage.jumpToFileLine", { target: desc.target || openFilePath || "", range: desc.secondaryMeta })}
          onMouseEnter={handlePrefetchTargetHover}
          onMouseLeave={handlePrefetchTargetLeave}
          onPointerDown={handlePrefetchTargetPointerDown}
          onClick={handleOpenTargetFile}
          className="text-ink-muted hover:text-ink-primary shrink-0 cursor-pointer font-mono text-[11px] hover:underline"
        >
          {desc.secondaryMeta}
        </button>
      )}
      {(canOpenFileInDiff || canOpenFileDirect) && (
        <button
          type="button"
          aria-label={t(canOpenFileInDiff ? "stage.openDiffReview" : "stage.openFileInPanel")}
          title={t(canOpenFileInDiff ? "stage.openDiffReview" : "stage.openFileInPanel")}
          onMouseEnter={handlePrefetchTargetHover}
          onMouseLeave={handlePrefetchTargetLeave}
          onPointerDown={handlePrefetchTargetPointerDown}
          onClick={handleOpenTargetFile}
          className={quickActionClass}
        >
          <FileSymlink className="size-3.5" />
        </button>
      )}
      {handleAskAboutFailure && (
        <button
          type="button"
          aria-label={t("sideQuestion.askAboutFailure")}
          title={t("sideQuestion.askAboutFailure")}
          onClick={handleAskAboutFailure}
          className={quickActionClass}
        >
          <MessageCircleQuestion className="size-3.5" />
        </button>
      )}
      {resolvedSubagentMatch && (
        <button
          type="button"
          aria-label={t("stage.openSubagentDetails")}
          title={t("stage.openSubagentDetails")}
          onClick={handleOpenResolvedSubagent}
          className={quickActionClass}
        >
          <ArrowUpRight className="size-3.5" />
        </button>
      )}
    </>
  );

  return renderStep(
    line,
    hasExpandableDetail && (() => (
      <ToolStepDetail item={item} onOpenDiffReview={canOpenFileInDiff ? handleOpenTargetFile : undefined} />
    )),
    actions,
    hasExternalTarget ? `${desc.verb} ${displayTarget}` : undefined,
    hasExternalTarget,
  );
});
