import { memo, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import {
  AlertTriangle,
  ArrowUpRight,
  Bot,
  Check,
  ChevronRight,
  Copy,
  HeartPulse,
  MessageSquareText,
  Target,
} from "lucide-react";
import {
  type RichBlockView,
  type TimelineItemView,
  orbitIpc,
} from "@/lib/orbit-ipc";
import {
  extractCleanAgentMessageBody,
  extractDirectAgentMessagePresentation,
  formatCleanAgentMessagePreview,
} from "@/lib/agent-message-clean";
import { useI18n } from "@/lib/i18n";
import type { ResolvedSubagentItem } from "@/lib/subagents";
import type { SubagentCharacterSpec } from "@/lib/subagent-avatar";
import { MarkdownBlocksView, useClipboardCopy } from "@/components/markdown-blocks";
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible";
import {
  isDirectAgentPromptBubble,
  isTimelineAgentMessageHidden,
  peerFinishStatus,
  type CoalescedFinishStatus,
} from "@/lib/turn-delegation-split";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { personalAgentMatchRank } from "@/state/selectors/personal-agent-selectors";
import { openSubagent, SubagentPanelAction } from "./subagent-crew-dock";
import { holdNearestViewport } from "@/components/conversation/conversation-viewport";
import type { PromptSourceMeta, ViewportAnchorHoldFn } from "./stage-helpers";
import { cn } from "@/lib/utils";

export { extractCleanAgentMessageBody };

const MAX_PARSED_MESSAGE_CACHE = 96;
const parsedMessageBlocksCache = new Map<string, RichBlockView[]>();

function cacheParsedMessageBlocks(text: string, blocks: RichBlockView[]) {
  if (parsedMessageBlocksCache.has(text)) {
    parsedMessageBlocksCache.delete(text);
  } else if (parsedMessageBlocksCache.size >= MAX_PARSED_MESSAGE_CACHE) {
    const oldest = parsedMessageBlocksCache.keys().next().value;
    if (oldest !== undefined) parsedMessageBlocksCache.delete(oldest);
  }
  parsedMessageBlocksCache.set(text, blocks);
}

/**
 * Renders cleaned peer/subagent message text as full Orbit Markdown blocks when expanded.
 * Reuses precomputed blocks when unchanged, otherwise lazily parses via Rust `parseMarkdownPreview`
 * with a small in-memory cache so collapsed rows pay zero parsing cost.
 */
export const LazyMarkdownMessageBody = memo(function LazyMarkdownMessageBody({
  text,
  precomputedBlocks,
}: {
  text: string;
  precomputedBlocks?: readonly RichBlockView[] | null;
}) {
  const cached = parsedMessageBlocksCache.get(text) ?? null;
  const [parsedBlocks, setParsedBlocks] = useState<readonly RichBlockView[] | null>(
    () => (precomputedBlocks && precomputedBlocks.length > 0 ? precomputedBlocks : cached),
  );

  useEffect(() => {
    if (precomputedBlocks && precomputedBlocks.length > 0) {
      setParsedBlocks(precomputedBlocks);
      return;
    }
    const hit = parsedMessageBlocksCache.get(text);
    if (hit) {
      setParsedBlocks(hit);
      return;
    }
    let cancelled = false;
    setParsedBlocks(null);
    void orbitIpc
      .parseMarkdownPreview(text, false)
      .then((blocks) => {
        if (cancelled) return;
        if (Array.isArray(blocks) && blocks.length > 0) {
          cacheParsedMessageBlocks(text, blocks);
          setParsedBlocks(blocks);
        }
      })
      .catch(() => {
        // Keep plain text fallback when running without native bridge
      });
    return () => {
      cancelled = true;
    };
  }, [text, precomputedBlocks]);

  if (parsedBlocks && parsedBlocks.length > 0) {
    return <MarkdownBlocksView blocks={parsedBlocks as RichBlockView[]} compact />;
  }
  return (
    <p className="selectable-text text-ink-secondary font-(family-name:--orbit-font-content) text-(length:--orbit-read-compact) leading-(--orbit-read-compact-leading) whitespace-pre-wrap break-words">
      {text}
    </p>
  );
});

type SubagentMaybeWithAvatar = ResolvedSubagentItem & {
  readonly character?: SubagentCharacterSpec;
};

/**
 * Single source of truth for timeline peer/subagent message row geometry.
 * Negative-bleed hover pill (`-mx-[6px]` / `-mx-[7px]` with 1px border) keeps every avatar
 * strictly aligned to `x = 0px` alongside Trace icons and assistant prose.
 */
const SUBAGENT_ROW_BASE = "flex min-h-[28px] min-w-0 items-center transition-colors";
const SUBAGENT_ROW_TONE = {
  normal: "-mx-[6px] rounded-[8px] pl-[6px] pr-[3px] hover:bg-accent/55",
  danger:
    "-mx-[7px] rounded-[8px] border border-signal-danger-border bg-signal-danger-bg/45 pl-[6px] pr-[3px]",
} as const;

const instantPanelClass = "h-auto duration-0 data-[starting-style]:h-auto data-[starting-style]:opacity-100";
const disclosureRevealInnerClass =
  "my-1 ml-[9px] border-l border-border-default pl-3 text-[13px] transition-[opacity,transform] duration-[130ms] ease-[var(--ease-out-quart)] starting:opacity-0 starting:-translate-y-[3px] motion-reduce:transition-none";

function useAnchoredOpenChange(onChange?: (open: boolean) => void, holdViewport = holdNearestViewport) {
  const triggerRef = useRef<HTMLButtonElement>(null);
  const onOpenChange = (open: boolean) => {
    if (!onChange) return;
    holdViewport(triggerRef.current, () => onChange(open), "top", { intent: open ? "expand" : "collapse" });
  };
  return { triggerRef, onOpenChange };
}

/** Shared collapsible disclosure for incoming reports and outgoing messages. Opening the peer is a separate action. */
export function PeerMessageRow({
  open = false, onOpenChange, holdViewport, avatar, label, statusLabel, badges, preview, failed = false, action, children,
}: {
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
  holdViewport?: ViewportAnchorHoldFn;
  avatar: ReactNode;
  label: string;
  statusLabel?: string;
  badges?: ReactNode;
  preview: string;
  failed?: boolean;
  action?: ReactNode;
  children?: ReactNode;
}) {
  const anchored = useAnchoredOpenChange(onOpenChange, holdViewport);
  const canExpand = Boolean(children && onOpenChange);
  return (
    <Collapsible open={open} onOpenChange={anchored.onOpenChange} className="min-w-0 w-full">
      <div
        className={cn(
          "group/msgrow gap-1",
          SUBAGENT_ROW_BASE,
          failed ? SUBAGENT_ROW_TONE.danger : SUBAGENT_ROW_TONE.normal,
        )}
      >
        <CollapsibleTrigger
          ref={anchored.triggerRef}
          disabled={!canExpand}
          title={preview ? `${label} · ${preview}` : label}
          className="flex min-h-[28px] min-w-0 flex-1 cursor-pointer items-center gap-1.5 rounded-[6px] px-0 pr-1 text-left text-[13px] leading-[18px] outline-none focus-visible:ring-2 focus-visible:ring-ring/50 disabled:cursor-default"
        >
          {avatar}
          <span className="shrink-0 max-w-[62%] truncate font-medium text-ink-primary">{label}</span>
          {statusLabel && (
            <span className={cn("shrink-0 text-[11px]", failed ? "text-signal-danger" : "text-ink-tertiary")}>
              {statusLabel}
            </span>
          )}
          {badges}
          {!open && preview && (
            <>
              <span aria-hidden="true" className="shrink-0 text-ink-muted">·</span>
              <span className="min-w-0 flex-1 truncate text-ink-tertiary">{preview}</span>
            </>
          )}
          {canExpand && (
            <ChevronRight aria-hidden="true" className={cn(
              "ml-auto size-3 shrink-0 text-ink-muted transition-transform duration-[150ms] ease-[var(--ease-panel)] motion-reduce:transition-none",
              open && "rotate-90",
            )} />
          )}
        </CollapsibleTrigger>
        {action}
      </div>
      {canExpand && (
        <CollapsibleContent className={instantPanelClass}>
          <div className={disclosureRevealInnerClass}>{children}</div>
        </CollapsibleContent>
      )}
    </Collapsible>
  );
}

/**
 * Unified timeline row for `agent_message` events (subagent finish reports, inline permission
 * checkpoints, direct agent-to-agent messages, and heartbeat dividers).
 * Shares the exact same visual language and animal avatar as `DelegationMilestoneRow`.
 */
export const AgentMessageCard = memo(function AgentMessageCard({
  hostId,
  agentId = null,
  item,
  inline = false,
  coalescedFinishStatus,
  holdViewport,
  sessionSubagents,
}: {
  hostId: string;
  agentId?: string | null;
  item: Extract<TimelineItemView, { item_type: "agent_message" }>;
  inline?: boolean;
  coalescedFinishStatus?: CoalescedFinishStatus;
  holdViewport?: ViewportAnchorHoldFn;
  sessionSubagents?: readonly SubagentMaybeWithAvatar[];
}) {
  const { t } = useI18n();
  const [expanded, setExpanded] = useState(false);
  const heartbeat = useAnchoredOpenChange(setExpanded, holdViewport);

  const cleanBody = useMemo(
    () => (item.clean_text != null ? item.clean_text : extractCleanAgentMessageBody(item.text)),
    [item.clean_text, item.text],
  );
  const cleanPreview = useMemo(() => formatCleanAgentMessagePreview(cleanBody), [cleanBody]);

  const perm = item.permission_context;
  const senderId = perm?.child_agent_id || item.display_source_agent_id || item.source_agent_id;
  const senderHostId = perm?.child_host_id || item.display_source_host_id || item.source_host_id;
  const effectiveSourceTitle = item.display_source_title || item.source_title;
  const sender = useMemo(() => {
    if (senderId) {
      return sessionSubagents?.find((sa) =>
        (!senderHostId || sa.childHostId === senderHostId) &&
        (sa.childAgentId === senderId || sa.providerSubagentId === senderId || sa.callId === senderId),
      );
    }
    const title = effectiveSourceTitle?.trim().toLowerCase();
    if (!title) return undefined;
    const matches = sessionSubagents?.filter((sa) =>
      (!senderHostId || sa.childHostId === senderHostId) && sa.title.trim().toLowerCase() === title,
    );
    return matches?.length === 1 ? matches[0] : undefined;
  }, [sessionSubagents, senderId, senderHostId, effectiveSourceTitle]);
  const senderLabel = effectiveSourceTitle || sender?.title || senderId || t("approval.subagent");
  const targetHost = perm?.child_host_id || sender?.childHostId || item.display_source_host_id || item.source_host_id || hostId;
  const isStillPending = useOrbitSelector((s) => {
    if (!perm) return false;
    const pending = s.hostDetails[targetHost]?.pending_permissions;
    if (pending) {
      return pending.some((p) => p.agent_id === perm.child_agent_id && p.request_id === perm.permission_request_id);
    }
    return s.stages[`${targetHost}::${perm.child_agent_id}`]?.pending_permissions.some((p) =>
      p.item_type === "permission_request" && p.request_id === perm.permission_request_id && p.resolved_decision === null,
    ) ?? false;
  });

  const openSender = () => openSubagent(agentId ?? undefined, {
    callId: sender?.callId || item.message_id || `am_${item.seq}`,
    title: sender?.title || senderLabel,
    promptPreview: perm?.title || sender?.promptPreview || cleanPreview,
    childAgentId: perm?.child_agent_id || (sender ? sender.childAgentId : senderId ?? null),
    childHostId: targetHost,
    providerSubagentId: sender?.providerSubagentId ?? null,
  });

  const wrapperClass = cn("min-w-0", !inline && "px-[10px]");
  const body = item.kind === "heartbeat" ? cleanBody || item.text.trim() : cleanBody;
  const precomputedBlocks =
    body && item.blocks.length > 0 && body === item.text.trim() ? item.blocks : null;
  const detail = body ? (
    <LazyMarkdownMessageBody text={body} precomputedBlocks={precomputedBlocks} />
  ) : undefined;

  if (isTimelineAgentMessageHidden(item) || isDirectAgentPromptBubble(item)) {
    return null;
  }

  if (item.kind === "heartbeat" && !perm) {
    const isGoalWakeup = Boolean(item.source_title && /^Goal\b/i.test(item.source_title));
    return (
      <Collapsible open={expanded} onOpenChange={heartbeat.onOpenChange} className={wrapperClass}>
        <CollapsibleTrigger
          ref={heartbeat.triggerRef}
          disabled={!body}
          className="-mx-[6px] inline-flex min-h-[28px] max-w-[calc(100%+12px)] cursor-pointer items-center gap-1.5 rounded-[8px] px-[6px] text-left text-[13px] leading-[18px] text-ink-tertiary outline-none transition-colors hover:bg-accent/55 focus-visible:ring-2 focus-visible:ring-ring/50 disabled:cursor-default"
        >
          {isGoalWakeup ? (
            <Target className="text-ink-tertiary size-3.5 shrink-0" />
          ) : (
            <HeartPulse className="text-signal-danger/80 size-3.5 shrink-0" />
          )}
          <span className="truncate">{item.source_title && item.source_title !== "Heartbeat wakeup" ? item.source_title : t("stage.heartbeat")}</span>
          {body && <ChevronRight aria-hidden="true" className={cn("size-3 shrink-0 transition-transform duration-[150ms] ease-[var(--ease-panel)] motion-reduce:transition-none", expanded && "rotate-90")} />}
        </CollapsibleTrigger>
        {body && (
          <CollapsibleContent className={instantPanelClass}>
            <div className={disclosureRevealInnerClass}>{detail}</div>
          </CollapsibleContent>
        )}
      </Collapsible>
    );
  }

  if (perm) {
    if (!isStillPending) {
      return null;
    }
    return (
      <div className={wrapperClass}>
        <div
          data-status="awaiting_permission"
          className="group/msgrow -mx-[7px] flex min-h-[32px] flex-wrap items-start gap-x-2 gap-y-1 rounded-[8px] border border-signal-warning-border bg-signal-warning-bg/55 px-[6px] py-1.5 text-[13px] leading-[18px]"
        >
          <span aria-hidden="true" className="inline-flex h-[18px] w-4 shrink-0 items-center justify-center">
            <AlertTriangle className="size-3.5 text-signal-warning" />
          </span>
          <div className="min-w-0 flex-1 basis-32">
            <div className="text-ink-primary truncate font-medium">
              {t("stage.approvalRequested", { name: senderLabel })}
            </div>
            <div className="text-ink-secondary break-words">{perm.title}</div>
          </div>
          <div className="flex min-h-[18px] shrink-0 items-center gap-2">
            <span className="text-signal-warning text-[11px]">{t("stage.awaitingDecision")}</span>
            <SubagentPanelAction name={senderLabel} inspect alwaysVisible onClick={openSender} />
          </div>
        </div>
      </div>
    );
  }

  const finish = coalescedFinishStatus ?? peerFinishStatus(item, cleanBody);
  const preview = cleanPreview;
  const statusLabel = finish === "failed" ? t("stage.failed")
    : finish === "canceled" ? t("stage.stopped")
    : finish === "completed" ? t("stage.finished")
    : !preview ? t("stage.message") : undefined;

  const rowAction =
    sender || senderId ? (
      <div className="flex shrink-0 items-center gap-1">
        <SubagentPanelAction name={senderLabel} onClick={openSender} />
      </div>
    ) : undefined;

  const leadingIcon = (
    <span
      aria-hidden="true"
      data-status={finish ?? "completed"}
      className="inline-flex size-4 shrink-0 items-center justify-center"
    >
      {finish === "failed" ? (
        <AlertTriangle className="size-3.5 text-signal-danger" />
      ) : (
        <MessageSquareText className="size-3.5 text-ink-tertiary" />
      )}
    </span>
  );

  return (
    <div className={wrapperClass}>
      <PeerMessageRow
        open={expanded}
        onOpenChange={setExpanded}
        holdViewport={holdViewport}
        label={senderLabel}
        statusLabel={statusLabel}
        failed={finish === "failed"}
        preview={preview}
        avatar={leadingIcon}
        action={rowAction}
      >
        {detail}
      </PeerMessageRow>
    </div>
  );
});

const DIRECTIVE_COLLAPSE_CHAR_THRESHOLD = 240;
const DIRECTIVE_COLLAPSE_LINE_THRESHOLD = 4;

/**
 * Non-intrusive left-aligned hairline directive surface for incoming inter-agent / Personal Agent
 * direct messages (`kind === "direct_message"`). Never renders inside a right-aligned human
 * `<UserPromptBubble>`, keeping user turns visually distinct from agent-to-agent coordination.
 */
export const DelegatedDirectiveCard = memo(function DelegatedDirectiveCard({
  hostId,
  agentId,
  item,
  holdViewport,
  onSelectSource,
}: {
  hostId: string;
  agentId: string;
  item: Extract<TimelineItemView, { item_type: "agent_message" }>;
  holdViewport?: ViewportAnchorHoldFn;
  onSelectSource?: (targetHostId: string, targetAgentId: string) => void;
}) {
  const { t } = useI18n();
  const [expanded, setExpanded] = useState(false);
  const anchored = useAnchoredOpenChange(setExpanded, holdViewport);

  const presentation = useMemo(() => {
    if (item.visibility !== undefined && item.clean_text != null) {
      const sourceAgentId = item.display_source_agent_id ?? item.source_agent_id ?? null;
      const sourceHostId = item.display_source_host_id ?? item.source_host_id ?? null;
      const sourceTitle = item.display_source_title ?? item.source_title ?? null;
      const effectiveSource: PromptSourceMeta | null =
        sourceAgentId || sourceTitle || sourceHostId
          ? { agentId: sourceAgentId, hostId: sourceHostId, title: sourceTitle }
          : null;
      return {
        cleanText: item.clean_text,
        isSystemNoise: item.visibility === "hidden" || item.clean_text.length === 0,
        effectiveSource,
      };
    }
    const parsed = extractDirectAgentMessagePresentation(item.text, item);
    const effectiveSource: PromptSourceMeta | null =
      parsed.sourceAgentId || parsed.sourceTitle || parsed.sourceHostId
        ? { agentId: parsed.sourceAgentId, hostId: parsed.sourceHostId, title: parsed.sourceTitle }
        : null;
    return {
      cleanText: parsed.cleanText,
      isSystemNoise: parsed.isSystemNoise,
      effectiveSource,
    };
  }, [item]);

  const { cleanText, isSystemNoise, effectiveSource } = presentation;
  const sourceAgentId = effectiveSource?.agentId ?? null;
  const preferredSourceHostId = effectiveSource?.hostId ?? hostId;

  const resolvedSourceAgent = useOrbitSelector((s) => {
    if (!sourceAgentId) return null;
    const hostDetails = s.hostDetails ?? {};
    const preferred = hostDetails[preferredSourceHostId]?.agents?.find(
      (a) => a.agent_id === sourceAgentId,
    );
    if (preferred) return preferred;
    for (const detail of Object.values(hostDetails)) {
      const found = detail?.agents?.find((a) => a.agent_id === sourceAgentId);
      if (found) return found;
    }
    return null;
  });

  const resolvedSourceHostId = useOrbitSelector((s) => {
    if (!sourceAgentId) return null;
    const hostDetails = s.hostDetails ?? {};
    if (hostDetails[preferredSourceHostId]?.agents?.some((a) => a.agent_id === sourceAgentId)) {
      return preferredSourceHostId;
    }
    for (const [hid, detail] of Object.entries(hostDetails)) {
      if (detail?.agents?.some((a) => a.agent_id === sourceAgentId)) return hid;
    }
    return preferredSourceHostId;
  });

  const isSourceLocallyArchived = useOrbitSelector((s) =>
    sourceAgentId && resolvedSourceHostId
      ? Boolean(s.archivedThreads?.[`${resolvedSourceHostId}::${sourceAgentId}`])
      : false,
  );

  const isPersonalSource = Boolean(
    effectiveSource &&
      (effectiveSource.isPersonalAgent ||
        (resolvedSourceAgent && personalAgentMatchRank(resolvedSourceAgent) !== null) ||
        effectiveSource.handle?.trim().toLowerCase() === "router" ||
        (effectiveSource.title &&
          /^(?:personal\s+(?:router|agent)|@?router|个人代理|パーソナルエージェント)$/i.test(
            effectiveSource.title.trim(),
          ))),
  );

  const sourceDisplayName = useMemo(() => {
    if (!effectiveSource) return "";
    if (isPersonalSource) return t("sidebar.personalRouter");
    const liveHandle = resolvedSourceAgent?.handle?.trim();
    if (liveHandle) return `@${liveHandle.replace(/^@+/, "")}`;
    const metaHandle = effectiveSource.handle?.trim();
    if (metaHandle) return `@${metaHandle.replace(/^@+/, "")}`;
    const metaTitle = effectiveSource.title?.trim();
    if (metaTitle) return metaTitle;
    const liveTitle = resolvedSourceAgent?.title?.trim();
    if (liveTitle) return liveTitle;
    if (sourceAgentId) {
      return sourceAgentId.length > 14 ? `${sourceAgentId.slice(0, 12)}…` : sourceAgentId;
    }
    return "";
  }, [effectiveSource, isPersonalSource, resolvedSourceAgent, sourceAgentId, t]);

  const sourceLabel = sourceDisplayName
    ? t("stage.fromSource", { source: sourceDisplayName })
    : t("stage.delegatedDirective");

  const canJumpToSource = Boolean(
    sourceAgentId &&
      resolvedSourceHostId &&
      sourceAgentId !== agentId &&
      !resolvedSourceAgent?.archived_at_rfc3339 &&
      !isSourceLocallyArchived,
  );

  const handleJumpToSource = () => {
    if (!sourceAgentId || !resolvedSourceHostId) return;
    if (onSelectSource) {
      onSelectSource(resolvedSourceHostId, sourceAgentId);
    } else {
      orbitActions.selectAgent(resolvedSourceHostId, sourceAgentId);
    }
  };

  const { copied, copy } = useClipboardCopy(cleanText);

  const canRenderPrecomputedBlocks = useMemo(() => {
    if (!item.blocks || item.blocks.length === 0) return false;
    if (cleanText !== item.text.trim()) return false;
    const firstBlock = item.blocks[0];
    if (firstBlock?.kind === "paragraph") {
      const firstSpanText = firstBlock.spans[0]?.text?.trimStart() ?? "";
      if (/^<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(firstSpanText)) {
        return false;
      }
    }
    return true;
  }, [cleanText, item.blocks, item.text]);

  if (isSystemNoise || !cleanText) {
    return null;
  }

  const lineCount = cleanText.split("\n").length;
  const isLong =
    cleanText.length > DIRECTIVE_COLLAPSE_CHAR_THRESHOLD ||
    lineCount > DIRECTIVE_COLLAPSE_LINE_THRESHOLD;
  const SourceIcon = isPersonalSource ? Bot : MessageSquareText;

  const cardInner = (
    <div
      data-slot="delegated-directive-card"
      className="flex min-w-0 w-full flex-col gap-1.5 rounded-[8px] border border-border-default bg-[var(--surface-recessed)] px-3 py-2 text-left"
    >
      <div className="flex min-w-0 items-center justify-between gap-2 text-[11px] leading-tight text-ink-tertiary select-none">
        <div className="flex min-w-0 flex-1 items-center gap-1.5">
          <SourceIcon aria-hidden="true" className="size-3.5 shrink-0 text-ink-tertiary" />
          {canJumpToSource ? (
            <button
              type="button"
              data-slot="prompt-source"
              title={t("stage.openSourceSession", { source: sourceDisplayName })}
              onClick={handleJumpToSource}
              className="group/src text-ink-secondary hover:text-ink-primary inline-flex min-w-0 cursor-pointer items-center gap-1 rounded-[6px] px-1 py-0.5 font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring/50"
            >
              <span className="truncate">{sourceLabel}</span>
              <ArrowUpRight className="size-2.5 shrink-0 opacity-60 transition-transform duration-150 group-hover/src:translate-x-[0.5px] group-hover/src:-translate-y-[0.5px] group-hover/src:opacity-100" />
            </button>
          ) : (
            <span
              data-slot="prompt-source"
              className="text-ink-secondary truncate font-medium"
            >
              {sourceLabel}
            </span>
          )}
        </div>
        <div className="flex shrink-0 items-center gap-1">
          <button
            type="button"
            aria-label={copied ? t("common.copied") : t("common.copy")}
            title={copied ? t("common.copied") : t("common.copy")}
            onClick={copy}
            className="text-ink-tertiary hover:text-ink-primary inline-flex size-6 cursor-pointer items-center justify-center rounded-[6px] transition-colors hover:bg-accent/55 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring/50"
          >
            {copied ? (
              <Check className="size-3 text-signal-success" />
            ) : (
              <Copy className="size-3" />
            )}
          </button>
          {isLong && (
            <CollapsibleTrigger
              ref={anchored.triggerRef}
              aria-label={expanded ? t("stage.hideFullDirective") : t("stage.showFullDirective")}
              title={expanded ? t("stage.hideFullDirective") : t("stage.showFullDirective")}
              className="text-ink-tertiary hover:text-ink-primary inline-flex size-6 cursor-pointer items-center justify-center rounded-[6px] transition-colors hover:bg-accent/55 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring/50"
            >
              <ChevronRight
                aria-hidden="true"
                className={cn(
                  "size-3 transition-transform duration-[150ms] ease-[var(--ease-panel)] motion-reduce:transition-none",
                  expanded && "rotate-90",
                )}
              />
            </CollapsibleTrigger>
          )}
        </div>
      </div>

      {isLong ? (
        <>
          {!expanded && (
            <p className="line-clamp-2 text-[13px] leading-[18px] text-ink-secondary break-words">
              {cleanText}
            </p>
          )}
          <CollapsibleContent className={instantPanelClass}>
            {canRenderPrecomputedBlocks ? (
              <MarkdownBlocksView blocks={item.blocks} compact />
            ) : (
              <p className="selectable-text text-[13px] leading-[18px] text-ink-secondary whitespace-pre-wrap break-words">
                {cleanText}
              </p>
            )}
          </CollapsibleContent>
        </>
      ) : canRenderPrecomputedBlocks ? (
        <MarkdownBlocksView blocks={item.blocks} compact />
      ) : (
        <p className="selectable-text text-[13px] leading-[18px] text-ink-secondary whitespace-pre-wrap break-words">
          {cleanText}
        </p>
      )}
    </div>
  );

  if (!isLong) {
    return cardInner;
  }

  return (
    <Collapsible open={expanded} onOpenChange={anchored.onOpenChange} className="min-w-0 w-full">
      {cardInner}
    </Collapsible>
  );
});
