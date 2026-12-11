import { memo, useCallback, useEffect, useRef, useState } from "react";
import { Archive, MoreHorizontal } from "lucide-react";
import {
  type AgentCardView,
  type HostCardView,
  isAgentAsyncWorkRunning,
  isAgentForegroundRunning,
  isGenericHarnessHandle,
} from "@/lib/orbit-ipc";
import { useImeCompositionGuard } from "@/lib/ime";
import { useI18n } from "@/lib/i18n";
import { splitHighlightSegments } from "@/lib/fuzzy-match";
import type { MenuAnchorBox } from "@/components/sidebar/sidebar-menus";
import {
  ConversationStatusGlyph,
  SidebarRelativeTime,
} from "@/components/sidebar/sidebar-primitives";
import type { PinnedDragSource, ThreadDragSource } from "@/components/sidebar/use-sidebar-drag";
import { DropIndicatorLine } from "@/components/ui/drag-feedback";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { IconButton } from "@/components/ui/icon-button";
import { InlineRenameInput } from "@/components/ui/inline-rename-input";
import { orbitActions, useHasThreadDraft } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

const DRAFT_BADGE_CLASS = "text-ink-muted text-[11px] font-medium leading-none";

export function canQuickArchiveThread(
  agent: Pick<
    AgentCardView,
    | "is_running"
    | "has_background_tasks"
    | "has_armed_timers"
    | "has_running_subagents"
    | "has_pending_async_work"
    | "status_label"
    | "is_awaiting_permission"
  >,
  hasRunningSubagents = false,
): boolean {
  return (
    !isAgentForegroundRunning(agent) &&
    !isAgentAsyncWorkRunning(agent, hasRunningSubagents) &&
    !agent.is_awaiting_permission
  );
}

export interface SidebarConversationRowProps {
  threadKey: string;
  navId: string;
  host: HostCardView;
  agent: AgentCardView;
  projectName: string;
  effectiveTitle: string;
  /** Optional subtle project context tag (used in Attention & multi-project Pinned rows) */
  contextLabel?: string;
  isWorktree: boolean;
  isPinned: boolean;
  isUnread: boolean;
  hasRunningSubagents?: boolean;
  selected: boolean;
  keyboardFocused?: boolean;
  highlightIndices?: readonly number[];
  isChild: boolean;
  /** True when rendered inside a Group's own vertical-rail container (compact gutter, no duplicate border-l) */
  inGroupRail?: boolean;
  peerHandle?: string | null;
  menuOpen: boolean;
  isRenaming: boolean;
  /** Drag metadata primitives (kept flat so React.memo stays intact across renders) */
  dragProjectId?: string;
  dragScopeKey?: string;
  dragWorkspaceId?: string | null;
  isDragging?: boolean;
  /** True when the dragged row is lifted in a portal and this in-flow row acts as the vacated slot */
  isDragPlaceholder?: boolean;
  /** True when this row itself is actively lifted inline (e.g. Pinned section) */
  isDragLiftedInline?: boolean;
  isDragSettling?: boolean;
  /** True when any sibling in this row's scope is currently sorting */
  isDragSorting?: boolean;
  /** Live vertical displacement offset (px) while a sibling is dragged past this row */
  dragOffsetY?: number;
  dropIndicator?: "before" | "after" | null;
  onRegisterNavRow?: (navId: string, el: HTMLElement | null) => void;
  onRegisterThreadRow?: (
    refKey: string,
    entry: {
      hostId: string;
      projectId: string;
      agentId: string;
      scopeKey: string;
      workspaceId: string | null;
    } | null,
    el: HTMLDivElement | null,
  ) => void;
  onStartThreadDrag?: (e: React.PointerEvent<HTMLDivElement>, source: ThreadDragSource) => void;
  onRegisterPinnedRow?: (threadKey: string, el: HTMLDivElement | null) => void;
  onStartPinnedDrag?: (e: React.PointerEvent<HTMLDivElement>, source: PinnedDragSource) => void;
  shouldSuppressClick?: () => boolean;
  onOpenMenu: (
    threadKey: string,
    host: HostCardView,
    agent: AgentCardView,
    isPinned: boolean,
    isUnread: boolean,
    anchor: MenuAnchorBox,
  ) => void;
  onStartRename: (threadKey: string) => void;
  onFinishRename: () => void;
}

function areHighlightIndicesEqual(
  a?: readonly number[],
  b?: readonly number[],
): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function areSidebarConversationRowPropsEqual(
  prev: SidebarConversationRowProps,
  next: SidebarConversationRowProps,
): boolean {
  if (
    prev.threadKey !== next.threadKey ||
    prev.navId !== next.navId ||
    prev.projectName !== next.projectName ||
    prev.effectiveTitle !== next.effectiveTitle ||
    prev.contextLabel !== next.contextLabel ||
    prev.isWorktree !== next.isWorktree ||
    prev.isPinned !== next.isPinned ||
    prev.isUnread !== next.isUnread ||
    prev.hasRunningSubagents !== next.hasRunningSubagents ||
    prev.selected !== next.selected ||
    prev.keyboardFocused !== next.keyboardFocused ||
    prev.isChild !== next.isChild ||
    prev.inGroupRail !== next.inGroupRail ||
    prev.peerHandle !== next.peerHandle ||
    prev.menuOpen !== next.menuOpen ||
    prev.isRenaming !== next.isRenaming ||
    prev.dragProjectId !== next.dragProjectId ||
    prev.dragScopeKey !== next.dragScopeKey ||
    prev.dragWorkspaceId !== next.dragWorkspaceId ||
    prev.isDragging !== next.isDragging ||
    prev.isDragPlaceholder !== next.isDragPlaceholder ||
    prev.isDragLiftedInline !== next.isDragLiftedInline ||
    prev.isDragSettling !== next.isDragSettling ||
    prev.isDragSorting !== next.isDragSorting ||
    prev.dragOffsetY !== next.dragOffsetY ||
    prev.dropIndicator !== next.dropIndicator ||
    prev.onRegisterNavRow !== next.onRegisterNavRow ||
    prev.onRegisterThreadRow !== next.onRegisterThreadRow ||
    prev.onStartThreadDrag !== next.onStartThreadDrag ||
    prev.onRegisterPinnedRow !== next.onRegisterPinnedRow ||
    prev.onStartPinnedDrag !== next.onStartPinnedDrag ||
    prev.shouldSuppressClick !== next.shouldSuppressClick ||
    prev.onOpenMenu !== next.onOpenMenu ||
    prev.onStartRename !== next.onStartRename ||
    prev.onFinishRename !== next.onFinishRename
  ) {
    return false;
  }
  if (
    prev.host !== next.host &&
    (prev.host.host_id !== next.host.host_id ||
      prev.host.connection_state !== next.host.connection_state)
  ) {
    return false;
  }
  if (
    prev.agent !== next.agent &&
    (prev.agent.agent_id !== next.agent.agent_id ||
      prev.agent.status_label !== next.agent.status_label ||
      prev.agent.is_running !== next.agent.is_running ||
      prev.agent.is_awaiting_permission !== next.agent.is_awaiting_permission ||
      prev.agent.has_background_tasks !== next.agent.has_background_tasks ||
      prev.agent.has_armed_timers !== next.agent.has_armed_timers ||
      prev.agent.has_running_subagents !== next.agent.has_running_subagents ||
      prev.agent.has_pending_async_work !== next.agent.has_pending_async_work ||
      prev.agent.attention !== next.agent.attention ||
      prev.agent.updated_at_rfc3339 !== next.agent.updated_at_rfc3339 ||
      prev.agent.task_summary !== next.agent.task_summary ||
      prev.agent.worktree_branch !== next.agent.worktree_branch)
  ) {
    return false;
  }
  return areHighlightIndicesEqual(prev.highlightIndices, next.highlightIndices);
}

export const SidebarConversationRow = memo(function SidebarConversationRow({
  threadKey,
  navId,
  host,
  agent,
  projectName,
  effectiveTitle,
  contextLabel,
  isWorktree,
  isPinned,
  isUnread,
  hasRunningSubagents = false,
  selected,
  keyboardFocused = false,
  highlightIndices,
  isChild,
  inGroupRail = false,
  peerHandle,
  menuOpen,
  isRenaming,
  dragProjectId,
  dragScopeKey,
  dragWorkspaceId = null,
  isDragging = false,
  isDragPlaceholder = false,
  isDragLiftedInline = false,
  isDragSettling = false,
  isDragSorting = false,
  dragOffsetY = 0,
  dropIndicator = null,
  onRegisterNavRow,
  onRegisterThreadRow,
  onStartThreadDrag,
  onRegisterPinnedRow,
  onStartPinnedDrag,
  shouldSuppressClick,
  onOpenMenu,
  onStartRename,
  onFinishRename,
}: SidebarConversationRowProps) {
  const [renameDraft, setRenameDraft] = useState(effectiveTitle);
  const renameInputRef = useRef<HTMLInputElement | null>(null);
  const renameCancelledRef = useRef(false);
  const renameCommittedRef = useRef(false);
  const ime = useImeCompositionGuard();
  const { t } = useI18n();

  const isForegroundRunning = isAgentForegroundRunning(agent);
  const isRunning = isForegroundRunning || isAgentAsyncWorkRunning(agent, hasRunningSubagents);
  const allowQuickArchive = canQuickArchiveThread(agent, hasRunningSubagents);
  const hasUnsentDraft = useHasThreadDraft(threadKey, !selected);

  useEffect(() => {
    if (!isRenaming) return;
    renameCancelledRef.current = false;
    renameCommittedRef.current = false;
    setRenameDraft(effectiveTitle);
    const raf = window.requestAnimationFrame(() => {
      renameInputRef.current?.focus();
      renameInputRef.current?.select();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [isRenaming, effectiveTitle]);

  const setCombinedRef = useCallback(
    (el: HTMLDivElement | null) => {
      onRegisterNavRow?.(navId, el);
      if (onRegisterThreadRow && dragProjectId && dragScopeKey) {
        const refKey = `${host.host_id}::${agent.agent_id}`;
        onRegisterThreadRow(
          refKey,
          {
            hostId: host.host_id,
            projectId: dragProjectId,
            agentId: agent.agent_id,
            scopeKey: dragScopeKey,
            workspaceId: dragWorkspaceId,
          },
          el,
        );
      }
      if (onRegisterPinnedRow) {
        onRegisterPinnedRow(threadKey, el);
      }
    },
    [
      onRegisterNavRow,
      navId,
      onRegisterThreadRow,
      onRegisterPinnedRow,
      threadKey,
      dragProjectId,
      dragScopeKey,
      dragWorkspaceId,
      host.host_id,
      agent.agent_id,
    ],
  );

  const handlePointerDown = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      if (isRenaming) return;
      if (onStartThreadDrag && dragProjectId && dragScopeKey) {
        onStartThreadDrag(e, {
          hostId: host.host_id,
          projectId: dragProjectId,
          agentId: agent.agent_id,
          title: effectiveTitle,
          scopeKey: dragScopeKey,
          workspaceId: dragWorkspaceId,
        });
        return;
      }
      if (onStartPinnedDrag) {
        onStartPinnedDrag(e, {
          threadKey,
          title: effectiveTitle,
        });
      }
    },
    [
      isRenaming,
      onStartThreadDrag,
      onStartPinnedDrag,
      threadKey,
      dragProjectId,
      dragScopeKey,
      dragWorkspaceId,
      host.host_id,
      agent.agent_id,
      effectiveTitle,
    ],
  );

  const commitRename = () => {
    if (renameCommittedRef.current) return;
    renameCommittedRef.current = true;
    if (renameCancelledRef.current) {
      renameCancelledRef.current = false;
      onFinishRename();
      return;
    }
    orbitActions.renameThread(host.host_id, agent.agent_id, renameDraft);
    onFinishRename();
  };

  const semanticHandleLabel =
    peerHandle && !isGenericHarnessHandle(peerHandle) ? `@${peerHandle}` : null;
  const hoverTooltip = [
    isPinned || contextLabel ? `${effectiveTitle} · ${projectName}` : effectiveTitle,
    semanticHandleLabel,
    hasUnsentDraft ? t("sidebar.unsentDraft") : null,
    agent.task_summary ? agent.task_summary : null,
  ]
    .filter(Boolean)
    .join("\n");

  const inlineShiftStyle =
    !isDragLiftedInline && isDragSorting
      ? { transform: `translate3d(0, ${dragOffsetY}px, 0)` }
      : undefined;

  return (
    <div
      ref={setCombinedRef}
      role="button"
      tabIndex={isRenaming || isDragPlaceholder ? -1 : 0}
      aria-current={selected ? "page" : undefined}
      onPointerDown={onStartThreadDrag || onStartPinnedDrag ? handlePointerDown : undefined}
      onDragStart={(e) => e.preventDefault()}
      title={hoverTooltip}
      style={inlineShiftStyle}
      onClick={(e) => {
        if (shouldSuppressClick?.()) return;
        if (!isRenaming) {
          if (e.metaKey || e.ctrlKey) {
            orbitActions.openPeerSplitTab(host.host_id, agent.agent_id, effectiveTitle);
          } else {
            orbitActions.selectAgent(host.host_id, agent.agent_id);
          }
        }
      }}
      onKeyDown={(e) => {
        if (isRenaming || e.target !== e.currentTarget) return;
        if (e.key === "Enter" || e.key === " ") {
          e.preventDefault();
          if (e.metaKey || e.ctrlKey) {
            orbitActions.openPeerSplitTab(host.host_id, agent.agent_id, effectiveTitle);
          } else {
            orbitActions.selectAgent(host.host_id, agent.agent_id);
          }
        }
      }}
      onContextMenu={(e) => {
        if (isRenaming) return;
        e.preventDefault();
        onOpenMenu(threadKey, host, agent, isPinned, isUnread, {
          left: e.clientX,
          top: e.clientY,
          width: 1,
          height: 1,
        });
      }}
      className={cn(
        "group/item focus-visible:ring-border-strong relative flex h-[30px] cursor-pointer items-center justify-between gap-2 rounded-[8px] px-2 outline-none focus-visible:ring-1 focus-visible:ring-inset [-webkit-user-drag:none]",
        isChild && !inGroupRail && "border-border-subtle ml-[24px] border-l pl-2.5",
        isDragLiftedInline
          ? cn("drag-lifted-surface text-ink-primary z-20", !isDragSettling && "cursor-grabbing")
          : isDragPlaceholder
            ? "pointer-events-none"
            : cn(
                isDragSorting
                  ? "transition-transform duration-150 ease-[var(--ease-out-expo)] motion-reduce:transition-none"
                  : "transition-[background-color,color,opacity] duration-150",
                isDragging && "opacity-45",
                selected
                  ? "bg-accent text-ink-primary font-medium"
                  : isUnread
                    ? "text-ink-primary hover:bg-accent/55 font-medium"
                    : isRunning ||
                        agent.is_awaiting_permission ||
                        agent.status_label === "Error"
                      ? "text-ink-primary hover:bg-accent/55"
                      : "text-ink-secondary hover:bg-accent/55 hover:text-ink-primary",
                keyboardFocused && "bg-accent text-ink-primary ring-border-strong ring-1 ring-inset",
              ),
      )}
    >
      {dropIndicator && <DropIndicatorLine orientation="horizontal" edge={dropIndicator} />}

      <div
        className={cn(
          "flex min-w-0 flex-1 items-center",
          isRenaming
            ? inGroupRail || isChild
              ? "gap-[1px]"
              : "gap-[4px]"
            : inGroupRail || isChild
              ? "gap-1.5"
              : "gap-2.5",
          isDragPlaceholder && "opacity-0",
        )}
      >
        <span className="inline-flex size-4 shrink-0 items-center justify-center">
          <ConversationStatusGlyph agent={agent} isWorktree={isWorktree} isUnread={isUnread} />
        </span>

        {isRenaming ? (
          <InlineRenameInput
            ref={renameInputRef}
            value={renameDraft}
            onClick={(e) => e.stopPropagation()}
            onChange={(e) => setRenameDraft(e.target.value)}
            onBlur={commitRename}
            {...ime.compositionProps}
            onKeyDown={(e) => {
              e.stopPropagation();
              if (ime.shouldIgnoreKeyDown(e)) return;
              if (e.key === "Enter") {
                e.preventDefault();
                commitRename();
              } else if (e.key === "Escape") {
                e.preventDefault();
                renameCancelledRef.current = true;
                onFinishRename();
              }
            }}
            size={inGroupRail || isChild ? "tab" : "row"}
            surface="base"
            className={cn(
              "w-full text-[13px]",
              selected || isUnread ? "font-medium" : "font-normal",
            )}
          />
        ) : (
          <span
            onDoubleClick={(e) => {
              e.stopPropagation();
              onStartRename(threadKey);
            }}
            className="min-w-0 flex-1 truncate text-[13px]"
          >
            {highlightIndices && highlightIndices.length > 0
              ? splitHighlightSegments(effectiveTitle, highlightIndices).map((seg, idx) =>
                  seg.matched ? (
                    <mark
                      key={idx}
                      className="text-ink-primary bg-ink-primary/10 rounded-[2px] font-semibold"
                    >
                      {seg.text}
                    </mark>
                  ) : (
                    <span key={idx}>{seg.text}</span>
                  ),
                )
              : effectiveTitle}
          </span>
        )}
      </div>

      {!isRenaming && !isDragPlaceholder && (
        <div
          className={cn(
            "grid shrink-0 items-center justify-items-end",
            isDragLiftedInline && "pointer-events-none",
          )}
        >
          <div
            className={cn(
              "col-start-1 row-start-1 flex items-center gap-1.5 transition-opacity duration-150 ease-[var(--ease-out-quart)]",
              menuOpen
                ? "pointer-events-none opacity-0"
                : "opacity-100 group-hover/item:pointer-events-none group-hover/item:opacity-0 group-focus-within/item:pointer-events-none group-focus-within/item:opacity-0 [@media(hover:none)]:pointer-events-none [@media(hover:none)]:opacity-0",
            )}
          >
            {contextLabel && (
              <span className="text-ink-faint max-w-[74px] truncate text-[11px] leading-none">
                {contextLabel}
              </span>
            )}
            {isRunning ? (
              <span
                className="text-ink-secondary inline-flex"
                role="img"
                aria-label={isForegroundRunning ? t("sidebar.running") : t("sidebar.subagentRunning")}
              >
                <OrbitSpinner size={13} />
              </span>
            ) : hasUnsentDraft ? (
              <span data-draft-indicator="true" className={DRAFT_BADGE_CLASS}>
                {t("sidebar.draft")}
              </span>
            ) : (
              <SidebarRelativeTime
                rfc3339={agent.updated_at_rfc3339}
                className="text-ink-faint tabular-nums text-[11.5px] leading-none"
              />
            )}
          </div>

          <div
            data-thread-action="true"
            className={cn(
              "col-start-1 row-start-1 flex items-center gap-0.5 transition-opacity duration-150 ease-[var(--ease-out-quart)]",
              menuOpen
                ? "pointer-events-auto opacity-100"
                : "pointer-events-none opacity-0 group-hover/item:pointer-events-auto group-hover/item:opacity-100 group-focus-within/item:pointer-events-auto group-focus-within/item:opacity-100 [@media(hover:none)]:pointer-events-auto [@media(hover:none)]:opacity-100",
            )}
            onClick={(e) => e.stopPropagation()}
          >
            {allowQuickArchive && (
              <IconButton
                size="xs"
                tooltip={t("sidebar.archiveConversation")}
                onClick={() => orbitActions.archiveThread(host.host_id, agent.agent_id)}
              >
                <Archive className="size-[13px] stroke-[1.75]" />
              </IconButton>
            )}

            <IconButton
              size="xs"
              aria-label={t("sidebar.conversationOptions")}
              onClick={(e) => {
                const r = e.currentTarget.getBoundingClientRect();
                onOpenMenu(threadKey, host, agent, isPinned, isUnread, {
                  left: r.left,
                  top: r.top,
                  width: r.width,
                  height: r.height,
                });
              }}
            >
              <MoreHorizontal className="size-[13.5px]" />
            </IconButton>
          </div>
        </div>
      )}
    </div>
  );
}, areSidebarConversationRowPropsEqual);
