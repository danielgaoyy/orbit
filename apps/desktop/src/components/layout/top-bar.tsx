import { Suspense, lazy, memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Archive,
  ArrowLeftRight,
  ChevronDown,
  Copy,
  Download,
  GitBranch,
  GitFork,
  Layers,
  LayoutList,
  MoreHorizontal,
  Pencil,
  Pin,
  PinOff,
  Plus,
  RotateCcw,
  Search,
  X,
} from "lucide-react";
import {
  type HostCardView,
  type HostDetailView,
  type SessionBackgroundTaskView,
  type SessionSubagentEntryView,
  formatProviderShortLabel,
  isAgentBackgroundWaiting,
  isGenericHarnessHandle,
  isMacDesktop,
  isSubagentCard,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import { isAgentInGitRepo } from "@/lib/projects";
import { useActionShortcutDisplay } from "@/lib/keybindings";
import {
  type WorkspaceDirectoryMember,
  buildSessionTooltip,
  hasDistinctCustomTitle,
  resolveWorkspaceDirectoryModel,
} from "@/lib/workspace-navigation";
import { buildRunningParentThreadKeys } from "@/components/sidebar/sidebar-model";
import { useWorkspaceMotion } from "@/components/layout/workspace-motion";
import { OrbitUpdateButton } from "./orbit-update-button";
import { DirectorySignalGlyph } from "@/components/layout/directory-signal-glyph";

const LazyWorkspaceSessionDirectoryContent = lazy(() =>
  import("@/components/layout/workspace-session-directory").then((m) => ({
    default: m.WorkspaceSessionDirectoryContent,
  })),
);
import { usePersonalAgentBriefing } from "@/components/personal-agent/use-personal-agent-briefing";
import {
  isDefaultPersonalAgentTitle,
  selectIsSelectedAgentPersonalAgent,
} from "@/state/selectors/personal-agent-selectors";
import { IconButton } from "@/components/ui/icon-button";
import { InlineRenameInput } from "@/components/ui/inline-rename-input";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuShortcut,
  DropdownMenuTrigger,
  Popover,
  PopoverContent,
  PopoverTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { Separator } from "@/components/ui/separator";
import {
  hasArmedTimersForAgent,
  hasCrossHostChildAgents,
  hasLocalSubagentRecords,
  selectActiveGoalForAgent,
  selectSessionRuntimeActivity,
  selectSessionSubagents,
} from "@/state/selectors/session-selectors";
import { orbitActions, threadScopeKey, useOrbitSelector } from "@/state/orbit-store";
import { areSidebarHostDetailsEqual } from "@/state/store-helpers";
import { cn } from "@/lib/utils";

const EMPTY_INSIGHT_SUBAGENTS: readonly SessionSubagentEntryView[] = Object.freeze([]);
const EMPTY_INSIGHT_BG_TASKS: readonly SessionBackgroundTaskView[] = Object.freeze([]);
const EMPTY_HOST_DETAILS: Record<string, HostDetailView> = Object.freeze({});
const EMPTY_FLEET_HOSTS: readonly HostCardView[] = Object.freeze([]);

const TopBarSessionTabs = memo(function TopBarSessionTabs({
  members,
  activeIndex,
  editingTitle,
  titleDraft,
  hasCustomTitle,
  isMac,
  renameInputRef,
  ime,
  onTitleDraftChange,
  onCommitRename,
  onCancelRename,
  onResetAutoTitle,
  onStartRename,
  onSelectMember,
  onSplitMember,
  onArchiveMember,
}: {
  members: readonly WorkspaceDirectoryMember[];
  activeIndex: number;
  editingTitle: boolean;
  titleDraft: string;
  hasCustomTitle: boolean;
  isMac: boolean;
  renameInputRef: React.RefObject<HTMLInputElement | null>;
  ime: ReturnType<typeof useImeCompositionGuard>;
  onTitleDraftChange: (value: string) => void;
  onCommitRename: () => void;
  onCancelRename: () => void;
  onResetAutoTitle: () => void;
  onStartRename: () => void;
  onSelectMember: (member: WorkspaceDirectoryMember, index: number) => void;
  onSplitMember: (member: WorkspaceDirectoryMember) => void;
  onArchiveMember: (member: WorkspaceDirectoryMember) => void;
}) {
  const { t } = useI18n();
  const stripRef = useRef<HTMLDivElement | null>(null);
  const tabRefs = useRef<Map<string, HTMLElement>>(new Map());
  const [hoveredIdx, setHoveredIdx] = useState<number | null>(null);
  const [scrollEdges, setScrollEdges] = useState<{ left: boolean; right: boolean }>({
    left: false,
    right: false,
  });

  const activeAgentId = activeIndex >= 0 ? (members[activeIndex]?.agent.agent_id ?? null) : null;

  const updateScrollEdges = useCallback(() => {
    const el = stripRef.current;
    if (!el) return;
    const left = el.scrollLeft > 2;
    const right = el.scrollLeft + el.clientWidth < el.scrollWidth - 2;
    setScrollEdges((prev) => (prev.left === left && prev.right === right ? prev : { left, right }));
  }, []);

  useEffect(() => {
    const el = stripRef.current;
    if (!el) return;
    updateScrollEdges();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(updateScrollEdges);
    observer.observe(el);
    return () => observer.disconnect();
  }, [updateScrollEdges, members.length]);

  useEffect(() => {
    if (!activeAgentId) return;
    const activeEl = tabRefs.current.get(activeAgentId);
    if (!activeEl) return;
    const raf = window.requestAnimationFrame(() => {
      activeEl.scrollIntoView({ behavior: "smooth", block: "nearest", inline: "nearest" });
      updateScrollEdges();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [activeAgentId, members.length, updateScrollEdges]);

  if (members.length === 0) return null;
  const isSingleTab = members.length === 1;

  const maskClass =
    scrollEdges.left && scrollEdges.right
      ? "[mask-image:linear-gradient(to_right,transparent,black_12px,black_calc(100%-12px),transparent)]"
      : scrollEdges.left
        ? "[mask-image:linear-gradient(to_right,transparent,black_12px,black)]"
        : scrollEdges.right
          ? "[mask-image:linear-gradient(to_right,black_calc(100%-12px),transparent)]"
          : "";

  return (
    <div
      ref={stripRef}
      data-slot="topbar-session-tabs"
      role="tablist"
      aria-label={t("nav.workspaceDirectory")}
      onScroll={updateScrollEdges}
      onWheel={(e) => {
        const el = stripRef.current;
        if (!el || el.scrollWidth <= el.clientWidth) return;
        if (Math.abs(e.deltaY) > Math.abs(e.deltaX)) {
          el.scrollLeft += e.deltaY;
        }
      }}
      className={cn(
        "flex h-full min-w-0 flex-initial items-center overflow-x-auto [scrollbar-width:none] [&::-webkit-scrollbar]:hidden",
        maskClass,
      )}
    >
      {members.map((member, idx) => {
        const ag = member.agent;
        const isActive = idx === activeIndex;
        const isAwaiting = member.signal === "awaiting_permission";
        const showDivider =
          idx > 0 &&
          !isActive &&
          idx - 1 !== activeIndex &&
          hoveredIdx !== idx &&
          hoveredIdx !== idx - 1;

        const semanticHandle =
          ag.handle && !isGenericHarnessHandle(ag.handle)
            ? ag.handle.replace(/^@+/, "")
            : null;
        const tooltip = buildSessionTooltip({
          title: member.effectiveTitle,
          providerLabel: formatProviderShortLabel(ag.provider),
          modelLabel: ag.model ?? null,
          handle: semanticHandle,
          summary:
            isAwaiting && member.pendingPermissionTitle
              ? `${t("sidebar.waitingForApproval")}: ${member.pendingPermissionTitle}`
              : (ag.task_summary ?? null),
          secondaryHint: isActive
            ? t("nav.doubleClickToRenameSession")
            : t("peerStrip.clickToSwitchOrSplit", { mod: isMac ? "⌘" : "Ctrl" }),
        });

        return (
          <div
            key={ag.agent_id}
            ref={(el) => {
              if (el) tabRefs.current.set(ag.agent_id, el);
              else tabRefs.current.delete(ag.agent_id);
            }}
            className={cn(
              "flex h-full items-center",
              isSingleTab
                ? isActive && editingTitle
                  ? "w-[228px] min-w-[168px] max-w-[260px] flex-[0_1_228px]"
                  : "w-[228px] min-w-[128px] max-w-[260px] flex-[0_1_228px]"
                : isActive && editingTitle
                  ? "w-[220px] min-w-[168px] max-w-[260px] flex-[0_1_220px]"
                  : "w-[196px] min-w-[112px] max-w-[196px] flex-[0_1_196px]",
            )}
          >
            {idx > 0 && (
              <span
                aria-hidden="true"
                className={cn(
                  "mx-[1px] h-[12px] w-px shrink-0 transition-opacity duration-150",
                  showDivider ? "bg-border-subtle opacity-100" : "opacity-0",
                )}
              />
            )}

            {isActive && editingTitle ? (
              <div
                data-slot="topbar-session-tab"
                className="bg-accent flex h-[28px] min-w-0 flex-1 items-center rounded-[7px] pr-1 pl-2"
              >
                <span className="inline-flex size-[14px] shrink-0 items-center justify-center">
                  <DirectorySignalGlyph
                    signal={member.signal}
                    provider={ag.provider}
                    isSelected={true}
                  />
                </span>
                <InlineRenameInput
                  ref={renameInputRef}
                  value={titleDraft}
                  onChange={(e) => onTitleDraftChange(e.target.value)}
                  onBlur={onCommitRename}
                  {...ime.compositionProps}
                  onKeyDown={(e) => {
                    e.stopPropagation();
                    if (ime.shouldIgnoreKeyDown(e)) return;
                    if (e.key === "Enter") {
                      e.preventDefault();
                      onCommitRename();
                    } else if (e.key === "Escape") {
                      e.preventDefault();
                      onCancelRename();
                    }
                  }}
                  size="tab"
                  surface="base"
                  className="ml-[1px]"
                />
                {hasCustomTitle && (
                  <SimpleTooltip label={t("nav.resetAutoTitle")} side="bottom">
                    <button
                      type="button"
                      aria-label={t("nav.resetAutoTitle")}
                      onMouseDown={(e) => e.preventDefault()}
                      onClick={onResetAutoTitle}
                      className="text-ink-muted hover:text-ink-primary hover:bg-accent ml-1 inline-flex size-[20px] shrink-0 cursor-pointer items-center justify-center rounded-[5px]"
                    >
                      <RotateCcw className="size-[11.5px]" />
                    </button>
                  </SimpleTooltip>
                )}
              </div>
            ) : (
              <div
                role="tab"
                tabIndex={0}
                data-slot="topbar-session-tab"
                data-active={isActive ? "true" : "false"}
                aria-selected={isActive}
                onMouseEnter={() => setHoveredIdx(idx)}
                onMouseLeave={() => setHoveredIdx((prev) => (prev === idx ? null : prev))}
                onMouseDown={(e) => {
                  if (e.button === 1) {
                    e.preventDefault();
                    onArchiveMember(member);
                  }
                }}
                onClick={(e) => {
                  if (e.metaKey || e.ctrlKey) {
                    onSplitMember(member);
                    return;
                  }
                  if (!isActive) {
                    onSelectMember(member, idx);
                  }
                }}
                onDoubleClick={(e) => {
                  if (!isActive) return;
                  e.stopPropagation();
                  onStartRename();
                }}
                onKeyDown={(e) => {
                  if (e.key === "Enter" || e.key === " ") {
                    e.preventDefault();
                    if (!isActive) onSelectMember(member, idx);
                  } else if (e.key === "ArrowLeft") {
                    e.preventDefault();
                    orbitActions.stepWorkspaceSession(-1);
                  } else if (e.key === "ArrowRight") {
                    e.preventDefault();
                    orbitActions.stepWorkspaceSession(1);
                  }
                }}
                className={cn(
                  "group/tab inline-flex h-[28px] min-w-0 flex-1 cursor-pointer items-center gap-1 rounded-[7px] pr-1 pl-2 text-left text-[12.5px] leading-none transition-colors focus-visible:outline-1 focus-visible:outline-ink-secondary",
                  isActive
                    ? "bg-accent text-ink-primary font-medium"
                    : isAwaiting
                      ? "bg-signal-warning-bg/60 text-ink-primary hover:bg-signal-warning-bg font-medium"
                      : "text-ink-tertiary hover:bg-accent/55 hover:text-ink-primary font-normal",
                )}
              >
                <SimpleTooltip label={tooltip} side="bottom">
                  <span className="flex h-full min-w-0 flex-1 items-center gap-1.5">
                    <span className="inline-flex size-[14px] shrink-0 items-center justify-center">
                      <DirectorySignalGlyph
                        signal={member.signal}
                        provider={ag.provider}
                        isSelected={isActive}
                      />
                    </span>
                    <span className="min-w-0 flex-1 truncate">{member.effectiveTitle}</span>
                  </span>
                </SimpleTooltip>
                <SimpleTooltip label={t("sidebar.archiveConversation")} side="bottom">
                  <button
                    type="button"
                    data-slot="topbar-session-tab-close"
                    aria-label={`${t("sidebar.archiveConversation")}: ${member.effectiveTitle}`}
                    onMouseDown={(e) => e.stopPropagation()}
                    onDoubleClick={(e) => e.stopPropagation()}
                    onClick={(e) => {
                      e.stopPropagation();
                      onArchiveMember(member);
                    }}
                    className={cn(
                      "text-ink-tertiary hover:text-ink-primary hover:bg-ink-primary/10 inline-flex size-[17px] shrink-0 cursor-pointer items-center justify-center rounded-[4px] transition-opacity focus-visible:opacity-100 focus-visible:outline-1 focus-visible:outline-ink-secondary",
                      isActive
                        ? "opacity-75 hover:opacity-100"
                        : "opacity-0 group-hover/tab:opacity-80 hover:!opacity-100",
                    )}
                  >
                    <X className="size-[11px] stroke-[2]" />
                  </button>
                </SimpleTooltip>
              </div>
            )}
          </div>
        );
      })}
    </div>
  );
});

/**
 * Precision Unified 40px Stage Header (Absorbs WorkspacePeerStrip + Removes SubagentCrewMiniDock):
 * - Left/Center: Compact Workspace directory trigger (`[≡ N ▾]`, `⌘E`) + restrained single-row
 *   Chrome-style session tabs (`TopBarSessionTabs`) + quick new-session (`+`), staying strictly
 *   one 40px row with smooth horizontal overflow scrolling and zero double-header clutter.
 * - Right (strict icon budget, zero visual duplication):
 *   0. Conditional Orbit update shortcut
 *   1. Conversation actions (`MoreHorizontal`)
 *   2. 1px hairline divider
 *   3. View toggle: Overview (`⌘⌥O`) carrying a quiet semantic dot when hidden and activity/approval exists
 */
export const TopBar = memo(function TopBar() {
  const { t } = useI18n();
  const ime = useImeCompositionGuard();

  const workspacePanel = useOrbitSelector((s) => s.workspacePanel);
  const overviewVisible = useOrbitSelector((s) =>
    s.stageCanDockOverview ? s.overviewDesktopOpenPref : s.overviewPopoverOpen,
  );
  const sidebarOpen = useOrbitSelector((s) => s.sidebarOpen);
  const isPersonalAgentSession = useOrbitSelector(selectIsSelectedAgentPersonalAgent);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const isDraft = useOrbitSelector((s) => s.isDraftNewSession);
  const workspaceDirectoryOpenNonce = useOrbitSelector((s) => s.workspaceDirectoryOpenNonce);
  const hostDetailsCacheRef = useRef<Record<string, HostDetailView>>(EMPTY_HOST_DETAILS);
  const hostDetails = useOrbitSelector((s) => {
    if (areSidebarHostDetailsEqual(hostDetailsCacheRef.current, s.hostDetails)) {
      return hostDetailsCacheRef.current;
    }
    hostDetailsCacheRef.current = s.hostDetails;
    return s.hostDetails;
  });
  const sidebarView = useOrbitSelector((s) => s.sidebarView);
  const archivedThreads = useOrbitSelector((s) => s.archivedThreads);
  const threadCustomTitles = useOrbitSelector((s) => s.threadCustomTitles);
  const sidebarProjectSort = useOrbitSelector((s) => s.sidebarProjectSort);
  const threadManualOrder = useOrbitSelector((s) => s.threadManualOrder);
  const stageRunningSubagentMeta = useOrbitSelector((s) => s.stageRunningSubagentMeta);

  const hasActiveSession =
    workspacePanel === "conversation" &&
    !isDraft &&
    Boolean(selectedHostId) &&
    Boolean(selectedAgentId);

  const [directoryOpen, setDirectoryOpen] = useState(false);
  const [editingTitle, setEditingTitle] = useState(false);
  const [titleDraft, setTitleDraft] = useState("");

  const renameInputRef = useRef<HTMLInputElement | null>(null);
  const lastDirNonceRef = useRef(workspaceDirectoryOpenNonce);

  const activeHostDetail = selectedHostId ? (hostDetails[selectedHostId] ?? null) : null;
  const activeAgent = useMemo(() => {
    if (!hasActiveSession || !activeHostDetail || !selectedAgentId) return null;
    return activeHostDetail.agents.find((a) => a.agent_id === selectedAgentId) ?? null;
  }, [hasActiveSession, activeHostDetail, selectedAgentId]);

  const activeWorkspace = useMemo(() => {
    if (!activeHostDetail || !activeAgent?.workspace_id) return null;
    return (
      activeHostDetail.workspaces.find((w) => w.workspace_id === activeAgent.workspace_id) ?? null
    );
  }, [activeHostDetail, activeAgent?.workspace_id]);

  const activeWorktreeWorkspace = useMemo(() => {
    if (!activeWorkspace?.is_worktree) return null;
    return {
      workspace_id: activeWorkspace.workspace_id,
      git_branch: activeWorkspace.git_branch ?? null,
      cwd: activeWorkspace.cwd,
    };
  }, [activeWorkspace]);

  const canForkWorktree = useMemo(() => {
    if (!hasActiveSession || !selectedHostId || !activeAgent) return false;
    return isAgentInGitRepo(selectedHostId, activeAgent, activeHostDetail, sidebarView);
  }, [hasActiveSession, selectedHostId, activeAgent, activeHostDetail, sidebarView]);

  const isPinned = useOrbitSelector((s) =>
    hasActiveSession && s.selectedHostId && s.selectedAgentId
      ? Boolean(
          s.sidebarView?.pinned_conversations?.some(
            (c) => c.host_id === s.selectedHostId && c.agent.agent_id === s.selectedAgentId,
          ),
        )
      : false,
  );

  // Full undeduplicated Workspace Directory Model (only computed for non-subagent active sessions)
  const runningParentThreadKeys = useMemo(
    () =>
      hasActiveSession && activeAgent && !isSubagentCard(activeAgent)
        ? buildRunningParentThreadKeys(hostDetails, archivedThreads, stageRunningSubagentMeta)
        : new Set<string>(),
    [hasActiveSession, activeAgent, hostDetails, archivedThreads, stageRunningSubagentMeta],
  );

  const sidebarHostConversations = useMemo(() => {
    if (!selectedHostId || !sidebarView) return undefined;
    return sidebarView.projects
      .filter((p) => p.host_id === selectedHostId)
      .flatMap((p) => p.conversations);
  }, [selectedHostId, sidebarView]);

  const directoryModel = useMemo(() => {
    if (
      !hasActiveSession ||
      !selectedHostId ||
      !activeAgent?.workspace_id ||
      isSubagentCard(activeAgent) ||
      isPersonalAgentSession
    ) {
      return null;
    }
    return resolveWorkspaceDirectoryModel({
      hostId: selectedHostId,
      workspaceId: activeAgent.workspace_id,
      hostDetail: activeHostDetail,
      sidebarConversations: sidebarHostConversations,
      archivedThreads,
      threadCustomTitles,
      sidebarProjectSort,
      threadManualOrder,
      runningParentThreadKeys,
      workspacePanel,
      isDraftNewSession: isDraft,
      selectedHostId,
      selectedAgentId,
      fallbackTitle: t("common.newConversation"),
    });
  }, [
    hasActiveSession,
    selectedHostId,
    activeAgent,
    isPersonalAgentSession,
    activeHostDetail,
    sidebarHostConversations,
    archivedThreads,
    threadCustomTitles,
    sidebarProjectSort,
    threadManualOrder,
    runningParentThreadKeys,
    workspacePanel,
    isDraft,
    selectedAgentId,
    t,
  ]);

  const showWorkspaceControls = Boolean(
    directoryModel && (directoryModel.isCurated || directoryModel.totalCount > 1 || directoryModel.hasConflict),
  );
  const hasMultiplePeers = Boolean(directoryModel && directoryModel.totalCount > 1);

  // Open directory popover on global `⌘E` (`orbitActions.openWorkspaceDirectory()`)
  useEffect(() => {
    if (workspaceDirectoryOpenNonce === lastDirNonceRef.current) return;
    lastDirNonceRef.current = workspaceDirectoryOpenNonce;
    if (directoryModel) {
      setDirectoryOpen((prev) => !prev);
    }
  }, [workspaceDirectoryOpenNonce, directoryModel]);

  useEffect(() => {
    setEditingTitle(false);
  }, [selectedHostId, selectedAgentId]);

  useEffect(() => {
    if (!editingTitle) return;
    const raf = window.requestAnimationFrame(() => {
      renameInputRef.current?.focus();
      renameInputRef.current?.select();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [editingTitle]);

  // Overview indicator activity (computed ONLY while Overview is hidden)
  const needsTopBarActivity = hasActiveSession && !overviewVisible;
  const { briefing: personalAgentBriefing } = usePersonalAgentBriefing({
    enabled: isPersonalAgentSession && needsTopBarActivity,
    includeActivity: false,
  });

  const insightSubagents = useOrbitSelector((s) =>
    needsTopBarActivity && s.selectedHostId && s.selectedAgentId
      ? (s.stages[`${s.selectedHostId}::${s.selectedAgentId}`]?.insights?.subagents ??
        EMPTY_INSIGHT_SUBAGENTS)
      : EMPTY_INSIGHT_SUBAGENTS,
  );
  const currentHostDetail = useOrbitSelector((s) => {
    if (!needsTopBarActivity || !s.selectedHostId || !s.selectedAgentId) return null;
    const detail = s.hostDetails[s.selectedHostId];
    if (!detail) return null;
    const ag = detail.agents.find((a) => a.agent_id === s.selectedAgentId);
    if (
      hasLocalSubagentRecords(detail, s.selectedHostId, s.selectedAgentId, insightSubagents) ||
      selectActiveGoalForAgent(detail, s.selectedAgentId) !== null ||
      hasArmedTimersForAgent(detail, s.selectedAgentId) ||
      isAgentBackgroundWaiting(ag)
    ) {
      return detail;
    }
    return null;
  });
  const crossHostDetails = useOrbitSelector((s) =>
    needsTopBarActivity &&
    hasCrossHostChildAgents(s.hostDetails, s.selectedHostId, s.selectedAgentId, insightSubagents)
      ? s.hostDetails
      : EMPTY_HOST_DETAILS,
  );
  const crossHostFleetHosts = useOrbitSelector((s) =>
    needsTopBarActivity &&
    hasCrossHostChildAgents(s.hostDetails, s.selectedHostId, s.selectedAgentId, insightSubagents)
      ? s.fleet.hosts
      : EMPTY_FLEET_HOSTS,
  );
  const archivedSubagents = useOrbitSelector((s) => s.archivedSubagents);
  const insightBackgroundTasks = useOrbitSelector((s) =>
    needsTopBarActivity && s.selectedHostId && s.selectedAgentId
      ? (s.stages[`${s.selectedHostId}::${s.selectedAgentId}`]?.insights?.background_tasks ??
        EMPTY_INSIGHT_BG_TASKS)
      : EMPTY_INSIGHT_BG_TASKS,
  );

  const scopedHostDetails = useMemo(
    () =>
      crossHostDetails !== EMPTY_HOST_DETAILS
        ? crossHostDetails
        : selectedHostId && currentHostDetail
          ? { [selectedHostId]: currentHostDetail }
          : EMPTY_HOST_DETAILS,
    [crossHostDetails, selectedHostId, currentHostDetail],
  );

  const selectorState = useMemo(
    () => ({
      hostDetails: scopedHostDetails,
      fleet: {
        revision: 0,
        total_pending_approvals: 0,
        hosts: crossHostFleetHosts as HostCardView[],
        projects: [],
      },
      archivedSubagents,
      archivedThreads,
    }),
    [scopedHostDetails, crossHostFleetHosts, archivedSubagents, archivedThreads],
  );

  const subagentSummary = useMemo(
    () =>
      needsTopBarActivity
        ? selectSessionSubagents(selectorState, selectedHostId, selectedAgentId, insightSubagents)
        : null,
    [needsTopBarActivity, selectorState, selectedHostId, selectedAgentId, insightSubagents],
  );

  const runtimeActivity = useMemo(
    () =>
      needsTopBarActivity
        ? selectSessionRuntimeActivity(selectorState, selectedHostId, selectedAgentId, {
            subagents: subagentSummary ?? undefined,
            backgroundTasks: insightBackgroundTasks,
          })
        : null,
    [
      needsTopBarActivity,
      selectorState,
      selectedHostId,
      selectedAgentId,
      subagentSummary,
      insightBackgroundTasks,
    ],
  );

  const overviewIndicatorTone = runtimeActivity?.overviewIndicatorTone ?? "none";
  const overviewIndicatorReason = runtimeActivity?.overviewIndicatorReason ?? "none";

  const {
    topbarUseOpenLeftPad,
    topbarReserveRightToggle,
    topbarPaddingTransition,
    topbarTitleOffsetPx,
    topbarTitleTransition,
    topbarRightOffsetPx,
    topbarRightTransition,
    isAnimating,
  } = useWorkspaceMotion();

  const rawHeaderTitle = useOrbitSelector((s) => {
    if (s.workspacePanel === "automations") return "__AUTOMATIONS__";
    if (s.workspacePanel === "overview") return "__OVERVIEW__";
    if (s.isDraftNewSession || !s.selectedHostId || !s.selectedAgentId) {
      return "__NEW_CONVERSATION__";
    }
    const custom =
      s.threadCustomTitles[threadScopeKey(s.selectedHostId, s.selectedAgentId)];
    if (custom) return custom;
    const detail = s.hostDetails[s.selectedHostId];
    const ag =
      detail?.agents.find((a) => a.agent_id === s.selectedAgentId) ??
      s.stages[`${s.selectedHostId}::${s.selectedAgentId}`]?.agent;
    if (
      selectIsSelectedAgentPersonalAgent(s) &&
      isDefaultPersonalAgentTitle(ag?.title)
    ) {
      return "__PERSONAL_AGENT__";
    }
    return ag?.title || "__NEW_CONVERSATION__";
  });

  const headerTitle =
    rawHeaderTitle === "__AUTOMATIONS__"
      ? t("common.automations")
      : rawHeaderTitle === "__OVERVIEW__" || rawHeaderTitle === "__PERSONAL_AGENT__"
        ? t("sidebar.personalRouter")
        : rawHeaderTitle === "__NEW_CONVERSATION__"
          ? t("common.newConversation")
          : rawHeaderTitle;

  const hasCustomTitle = Boolean(
    hasActiveSession &&
      selectedHostId &&
      selectedAgentId &&
      activeAgent &&
      hasDistinctCustomTitle(
        activeAgent,
        threadCustomTitles[threadScopeKey(selectedHostId, selectedAgentId)],
      ),
  );

  const findShortcut = useActionShortcutDisplay("find");
  const overviewShortcut = useActionShortcutDisplay("toggle_overview_hud");
  const directoryShortcut = useActionShortcutDisplay("open_workspace_directory");
  const isMac = isMacDesktop();

  const showBottomBorder =
    workspacePanel === "automations" ||
    workspacePanel === "overview" ||
    (!isDraft && Boolean(selectedAgentId));

  const briefingNeedsYouCount = isPersonalAgentSession
    ? (personalAgentBriefing?.counts.needs_you ?? 0)
    : 0;
  const briefingRunningCount = isPersonalAgentSession
    ? (personalAgentBriefing?.counts.running ?? 0)
    : 0;

  const indicatorDotTone = overviewVisible
    ? "none"
    : briefingNeedsYouCount > 0 || overviewIndicatorTone === "approval"
      ? "warning"
      : overviewIndicatorTone === "running" || briefingRunningCount > 0
        ? "success"
        : overviewIndicatorTone === "goal"
          ? "info"
          : "none";

  const overviewTooltip = overviewVisible
    ? isPersonalAgentSession
      ? t("briefing.hideBriefing")
      : t("topbar.hideOverview")
    : isPersonalAgentSession
      ? briefingNeedsYouCount > 0
        ? t("briefing.showBriefingNeedsYou", { count: briefingNeedsYouCount })
        : briefingRunningCount > 0
          ? t("briefing.showBriefingRunning", { count: briefingRunningCount })
          : t("briefing.showBriefing")
      : overviewIndicatorReason === "approval"
        ? t("topbar.showOverviewApproval")
        : overviewIndicatorReason === "subagent"
          ? t("topbar.showOverviewSubagent")
          : overviewIndicatorReason === "background_task"
            ? t("topbar.showOverviewBackground")
            : overviewIndicatorReason === "goal"
              ? t("topbar.showOverviewGoal")
              : overviewIndicatorReason === "timer"
                ? t("topbar.showOverviewTimer")
                : t("topbar.showOverview");

  const startInlineRename = useCallback(() => {
    if (!hasActiveSession || isPersonalAgentSession) return;
    setDirectoryOpen(false);
    setTitleDraft(headerTitle);
    setEditingTitle(true);
  }, [hasActiveSession, isPersonalAgentSession, headerTitle]);

  const commitInlineRename = useCallback(() => {
    setEditingTitle(false);
    if (!selectedHostId || !selectedAgentId) return;
    const clean = titleDraft.trim();
    if (clean && clean !== headerTitle) {
      orbitActions.renameThread(selectedHostId, selectedAgentId, clean);
    }
  }, [selectedHostId, selectedAgentId, titleDraft, headerTitle]);

  const handleSelectDirectoryMember = useCallback(
    (member: WorkspaceDirectoryMember, index: number) => {
      const currentIdx = directoryModel?.activeIndex ?? -1;
      const dir = currentIdx >= 0 ? (index > currentIdx ? "next" : "prev") : null;
      orbitActions.selectAgent(member.hostId, member.agent.agent_id, null, dir);
    },
    [directoryModel?.activeIndex],
  );

  const handleSplitDirectoryMember = useCallback((member: WorkspaceDirectoryMember) => {
    orbitActions.openPeerSplitTab(member.hostId, member.agent.agent_id, member.effectiveTitle);
  }, []);

  const handleArchiveDirectoryMember = useCallback((member: WorkspaceDirectoryMember) => {
    orbitActions.archiveThread(member.hostId, member.agent.agent_id);
  }, []);

  const handleResetAutoTitle = useCallback(() => {
    if (!selectedHostId || !selectedAgentId) return;
    orbitActions.renameThread(selectedHostId, selectedAgentId, "", {
      resetToAuto: true,
    });
    setEditingTitle(false);
  }, [selectedHostId, selectedAgentId]);

  const handleNewWorkspaceSession = useCallback(() => {
    if (!directoryModel) return;
    orbitActions.startNewThreadDraft(
      directoryModel.hostId,
      directoryModel.workspace?.cwd || activeAgent?.cwd || undefined,
      undefined,
      undefined,
      directoryModel.workspaceId,
    );
  }, [directoryModel, activeAgent?.cwd]);

  const showWorkspaceTabs = Boolean(
    showWorkspaceControls && directoryModel && directoryModel.members.length > 0,
  );

  const hasDirectoryAlert = Boolean(
    directoryModel && (directoryModel.hasConflict || directoryModel.awaitingCount > 0),
  );

  return (
    <header
      data-tauri-drag-region
      style={
        topbarPaddingTransition !== "none"
          ? { transition: topbarPaddingTransition }
          : undefined
      }
      className={cn(
        "@container bg-surface-base flex h-(--orbit-titlebar-h) min-w-0 shrink-0 items-center justify-between gap-2 overflow-hidden select-none @[460px]:gap-3",
        showBottomBorder && "border-border-subtle border-b",
        topbarUseOpenLeftPad
          ? "pl-[8px]"
          : isMac
            ? "pl-[calc(var(--orbit-traffic-pad)-8px)]"
            : "pl-[40px]",
        topbarReserveRightToggle ? "pr-[42px]" : "pr-[12px]",
      )}
    >
      {/* Left/Center: Unified Single-Row Chrome-Style Workspace Session Tabs + Directory Trigger */}
      <div
        className="flex h-full min-w-0 flex-1 items-center gap-1.5 overflow-hidden"
        data-tauri-drag-region
        style={{
          transform:
            topbarTitleOffsetPx !== 0 ? `translate3d(${topbarTitleOffsetPx}px, 0, 0)` : undefined,
          transition: topbarTitleTransition,
          willChange: isAnimating ? "transform" : undefined,
        }}
      >
        {editingTitle && !showWorkspaceTabs ? (
          <div className="flex min-w-0 max-w-[360px] flex-1 items-center gap-1">
            <InlineRenameInput
              ref={renameInputRef}
              value={titleDraft}
              onChange={(e) => setTitleDraft(e.target.value)}
              onBlur={commitInlineRename}
              {...ime.compositionProps}
              onKeyDown={(e) => {
                e.stopPropagation();
                if (ime.shouldIgnoreKeyDown(e)) return;
                if (e.key === "Enter") {
                  e.preventDefault();
                  commitInlineRename();
                } else if (e.key === "Escape") {
                  e.preventDefault();
                  setEditingTitle(false);
                }
              }}
              size="header"
              surface="recessed"
            />
            {hasCustomTitle && (
              <SimpleTooltip label={t("nav.resetAutoTitle")} side="bottom">
                <button
                  type="button"
                  aria-label={t("nav.resetAutoTitle")}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={handleResetAutoTitle}
                  className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex size-[22px] shrink-0 cursor-pointer items-center justify-center rounded-[5px]"
                >
                  <RotateCcw className="size-[12px]" />
                </button>
              </SimpleTooltip>
            )}
          </div>
        ) : showWorkspaceTabs && directoryModel ? (
          <div
            data-slot="topbar-session-switcher"
            className="flex h-full min-w-0 max-w-full flex-1 items-center gap-1 overflow-hidden pl-[8px]"
          >
            <Popover open={directoryOpen} onOpenChange={setDirectoryOpen}>
              <SimpleTooltip
                label={t("nav.openDirectoryHint", { count: directoryModel.totalCount })}
                shortcut={directoryShortcut}
                side="bottom"
              >
                <PopoverTrigger asChild>
                  <button
                    type="button"
                    data-slot="topbar-directory-trigger"
                    aria-label={t("nav.openDirectoryHint", { count: directoryModel.totalCount })}
                    className={cn(
                      "text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex h-[26px] shrink-0 cursor-pointer items-center gap-1.5 rounded-[7px] px-1.5 text-[12px] font-medium transition-colors",
                      directoryOpen && "bg-accent text-ink-primary",
                    )}
                  >
                    {hasDirectoryAlert ? (
                      <span
                        aria-hidden="true"
                        className="bg-signal-warning size-[6px] shrink-0 rounded-full"
                      />
                    ) : (
                      <Layers className="text-ink-muted size-[12.5px] shrink-0 stroke-[1.8]" />
                    )}
                    {!sidebarOpen && directoryModel.workspace?.title && (
                      <span className="hidden max-w-[112px] truncate @[520px]:inline">
                        {directoryModel.workspace.title}
                      </span>
                    )}
                    <span className="text-ink-muted font-mono text-[11px] leading-none tabular-nums">
                      {directoryModel.totalCount}
                    </span>
                    <ChevronDown
                      className={cn(
                        "text-ink-faint size-[11px] shrink-0 transition-transform duration-150",
                        directoryOpen && "rotate-180",
                      )}
                    />
                  </button>
                </PopoverTrigger>
              </SimpleTooltip>
              <PopoverContent
                align="start"
                side="bottom"
                sideOffset={6}
                collisionPadding={12}
                className="floating-surface border-border-default w-[360px] overflow-hidden rounded-xl border p-0"
              >
                {directoryOpen && (
                  <Suspense fallback={null}>
                    <LazyWorkspaceSessionDirectoryContent
                      model={directoryModel}
                      open={directoryOpen}
                      onClose={() => setDirectoryOpen(false)}
                    />
                  </Suspense>
                )}
              </PopoverContent>
            </Popover>

            <Separator orientation="vertical" className="h-[14px] shrink-0" />
            <TopBarSessionTabs
              members={directoryModel.members}
              activeIndex={directoryModel.activeIndex}
              editingTitle={editingTitle}
              titleDraft={titleDraft}
              hasCustomTitle={hasCustomTitle}
              isMac={isMac}
              renameInputRef={renameInputRef}
              ime={ime}
              onTitleDraftChange={setTitleDraft}
              onCommitRename={commitInlineRename}
              onCancelRename={() => setEditingTitle(false)}
              onResetAutoTitle={handleResetAutoTitle}
              onStartRename={startInlineRename}
              onSelectMember={handleSelectDirectoryMember}
              onSplitMember={handleSplitDirectoryMember}
              onArchiveMember={handleArchiveDirectoryMember}
            />

            <SimpleTooltip label={t("sidebar.groupNewConversation")} side="bottom">
              <button
                type="button"
                data-slot="topbar-new-session"
                aria-label={t("sidebar.groupNewConversation")}
                onClick={handleNewWorkspaceSession}
                className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex size-[24px] shrink-0 cursor-pointer items-center justify-center rounded-[6px] transition-colors"
              >
                <Plus className="size-[13.5px] stroke-[1.9]" />
              </button>
            </SimpleTooltip>

            {/* Native window drag handle occupying remaining horizontal whitespace after tabs */}
            <div data-tauri-drag-region className="h-full min-w-[12px] flex-1" />
          </div>
        ) : (
          <span
            data-slot="topbar-title"
            data-tauri-drag-region={hasActiveSession && !isPersonalAgentSession ? undefined : true}
            title={
              hasActiveSession && !isPersonalAgentSession
                ? `${headerTitle}\n${t("nav.doubleClickToRenameSession")}`
                : headerTitle
            }
            onDoubleClick={hasActiveSession && !isPersonalAgentSession ? startInlineRename : undefined}
            className={cn(
              "inline-flex h-[24px] min-w-0 max-w-full items-center rounded-[6px] border border-transparent px-[7px] text-[13px] leading-[22px] font-medium",
              workspacePanel === "conversation" && isDraft
                ? "text-ink-tertiary"
                : "text-ink-primary",
              hasActiveSession && !isPersonalAgentSession && "cursor-text",
            )}
          >
            <span data-tauri-drag-region={hasActiveSession && !isPersonalAgentSession ? undefined : true} className="min-w-0 truncate">
              {headerTitle}
            </span>
          </span>
        )}

        {activeWorktreeWorkspace?.git_branch && (
          <span
            data-tauri-drag-region
            title={`Worktree branch: ${activeWorktreeWorkspace.git_branch}`}
            className={cn(
              "text-ink-muted hidden max-w-[144px] shrink-0 items-center gap-1 font-mono text-[11px] leading-none",
              hasMultiplePeers ? "@[960px]:inline-flex" : "@[640px]:inline-flex",
            )}
          >
            <GitBranch className="size-3 shrink-0 opacity-70" />
            <span className="truncate">{activeWorktreeWorkspace.git_branch}</span>
          </span>
        )}

        {!showWorkspaceTabs && (
          <div data-tauri-drag-region className="h-full min-w-[12px] flex-1" />
        )}
      </div>

      {/* Right: Quiet Conversation Actions | Hairline | Overview Toggle (Zero MiniDock Clutter) */}
      <div
        style={{
          transform:
            topbarRightOffsetPx !== 0
              ? `translate3d(${topbarRightOffsetPx}px, ${isMac ? "1px" : "0px"}, 0)`
              : isMac
                ? "translate3d(0, 1px, 0)"
                : undefined,
          transition: topbarRightTransition,
          willChange: isAnimating ? "transform" : undefined,
        }}
        className="flex shrink-0 items-center gap-1"
      >
        <OrbitUpdateButton />
        {hasActiveSession && selectedHostId && selectedAgentId && (
          <>
            <DropdownMenu>
              <SimpleTooltip label={t("topbar.conversationActions")}>
                <DropdownMenuTrigger asChild>
                  <IconButton
                    size="md"
                    aria-label={t("topbar.conversationActions")}
                  >
                    <MoreHorizontal className="size-[15px] stroke-[1.75]" />
                  </IconButton>
                </DropdownMenuTrigger>
              </SimpleTooltip>
              <DropdownMenuContent align="end" sideOffset={6} className="min-w-[204px]">
                <DropdownMenuGroup>
                  {!isPersonalAgentSession && (
                    <DropdownMenuItem onSelect={startInlineRename}>
                      <span className="flex items-center gap-2 whitespace-nowrap">
                        <Pencil className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                        <span>{t("common.rename")}</span>
                      </span>
                    </DropdownMenuItem>
                  )}
                  <DropdownMenuItem
                    onSelect={() => {
                      window.requestAnimationFrame(() => orbitActions.openStageFind());
                    }}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <Search className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("stage.findInConversation")}</span>
                    </span>
                    <DropdownMenuShortcut>{findShortcut}</DropdownMenuShortcut>
                  </DropdownMenuItem>
                </DropdownMenuGroup>
                <DropdownMenuSeparator />
                <DropdownMenuGroup>
                  <DropdownMenuItem
                    onSelect={() => {
                      void orbitActions.forkAgent({
                        hostId: selectedHostId,
                        sourceAgentId: selectedAgentId,
                      });
                    }}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <GitFork className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("topbar.forkConversation")}</span>
                    </span>
                  </DropdownMenuItem>
                  {canForkWorktree && (
                    <DropdownMenuItem
                      onSelect={() => {
                        void orbitActions.forkAgent({
                          hostId: selectedHostId,
                          sourceAgentId: selectedAgentId,
                          worktree: true,
                        });
                      }}
                    >
                      <span className="flex items-center gap-2 whitespace-nowrap">
                        <GitBranch className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                        <span>{t("topbar.forkInWorktree")}</span>
                      </span>
                    </DropdownMenuItem>
                  )}
                  {activeWorktreeWorkspace && (
                    <DropdownMenuItem
                      onSelect={() =>
                        orbitActions.openWorktreeHandoffDialog({
                          hostId: selectedHostId,
                          workspaceId: activeWorktreeWorkspace.workspace_id,
                          direction: "worktree_to_local",
                          defaultMode: "apply",
                          sourceCwd: activeWorktreeWorkspace.cwd,
                        })
                      }
                    >
                      <span className="flex items-center gap-2 whitespace-nowrap">
                        <ArrowLeftRight className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                        <span>{t("topbar.applyToLocal")}</span>
                      </span>
                    </DropdownMenuItem>
                  )}
                </DropdownMenuGroup>
                <DropdownMenuSeparator />
                <DropdownMenuGroup>
                  <DropdownMenuItem
                    onSelect={() => {
                      void orbitActions.copyThread(selectedHostId, selectedAgentId);
                    }}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <Copy className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("topbar.copyTranscript")}</span>
                    </span>
                  </DropdownMenuItem>
                  <DropdownMenuItem
                    onSelect={() => orbitActions.openExportDialog(selectedHostId, selectedAgentId)}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <Download className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("topbar.export")}</span>
                    </span>
                  </DropdownMenuItem>
                  <DropdownMenuItem
                    onSelect={() => {
                      void orbitIpc
                        .restartAgentRuntime(selectedHostId, selectedAgentId)
                        .then(() => orbitActions.showToast(t("composer.toastRuntimeRestarted")))
                        .catch((err: unknown) => orbitActions.showToast(String(err)));
                    }}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <RotateCcw className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("topbar.restartRuntime")}</span>
                    </span>
                  </DropdownMenuItem>
                </DropdownMenuGroup>
                <DropdownMenuSeparator />
                <DropdownMenuGroup>
                  <DropdownMenuItem
                    onSelect={() => orbitActions.togglePinThread(selectedHostId, selectedAgentId)}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      {isPinned ? (
                        <PinOff className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      ) : (
                        <Pin className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      )}
                      <span>{isPinned ? t("sidebar.unpin") : t("sidebar.pin")}</span>
                    </span>
                  </DropdownMenuItem>
                  <DropdownMenuItem
                    onSelect={() => orbitActions.archiveThread(selectedHostId, selectedAgentId)}
                  >
                    <span className="flex items-center gap-2 whitespace-nowrap">
                      <Archive className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                      <span>{t("common.archive")}</span>
                    </span>
                  </DropdownMenuItem>
                </DropdownMenuGroup>
              </DropdownMenuContent>
            </DropdownMenu>

            <Separator orientation="vertical" className="mx-0.5 h-[14px]" />

            <IconButton
              size="md"
              data-overview-trigger
              active={overviewVisible}
              indicatorTone={indicatorDotTone}
              tooltip={overviewTooltip}
              shortcut={overviewShortcut}
              aria-label={
                isPersonalAgentSession
                  ? overviewVisible
                    ? t("briefing.hideBriefing")
                    : t("briefing.showBriefing")
                  : overviewVisible
                    ? t("topbar.hideOverview")
                    : t("topbar.showOverview")
              }
              onClick={() => orbitActions.toggleOverviewPanel()}
            >
              <LayoutList className="size-[15px] stroke-[1.75]" />
            </IconButton>
          </>
        )}
      </div>
    </header>
  );
});
