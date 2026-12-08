import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Archive,
  ArrowLeftRight,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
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
  RotateCcw,
  Search,
} from "lucide-react";
import {
  type HostCardView,
  type HostDetailView,
  type SessionBackgroundTaskView,
  type SessionSubagentEntryView,
  formatProviderShortLabel,
  isAgentBackgroundWaiting,
  isMacDesktop,
  isSubagentCard,
} from "@/lib/orbit-ipc";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import { isAgentInGitRepo } from "@/lib/projects";
import { useActionShortcutDisplay } from "@/lib/keybindings";
import {
  type WorkspaceDirectoryMember,
  buildSessionTooltip,
  createHorizontalSwipeTrackerState,
  evaluateTitlebarHorizontalSwipe,
  hasDistinctCustomTitle,
  resolveAdjacentWorkspaceMember,
  resolveWorkspaceDirectoryModel,
} from "@/lib/workspace-navigation";
import { buildRunningParentThreadKeys } from "@/components/sidebar/sidebar-model";
import { useWorkspaceMotion } from "@/components/layout/workspace-motion";
import { WorkspaceSessionDirectoryContent } from "@/components/layout/workspace-session-directory";
import { usePersonalAgentBriefing } from "@/components/personal-agent/use-personal-agent-briefing";
import {
  isDefaultPersonalAgentTitle,
  selectIsSelectedAgentPersonalAgent,
} from "@/state/selectors/personal-agent-selectors";
import { IconButton } from "@/components/ui/icon-button";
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
import { cn } from "@/lib/utils";

const EMPTY_INSIGHT_SUBAGENTS: readonly SessionSubagentEntryView[] = Object.freeze([]);
const EMPTY_INSIGHT_BG_TASKS: readonly SessionBackgroundTaskView[] = Object.freeze([]);
const EMPTY_HOST_DETAILS: Record<string, HostDetailView> = Object.freeze({});
const EMPTY_FLEET_HOSTS: readonly HostCardView[] = Object.freeze([]);

const ORBIT_DOTS_MAX_MEMBERS = 7;

const TopBarOrbitDots = memo(function TopBarOrbitDots({
  members,
  activeIndex,
  onSelectMember,
  onOpenDirectory,
}: {
  members: readonly WorkspaceDirectoryMember[];
  activeIndex: number;
  onSelectMember: (member: WorkspaceDirectoryMember, index: number) => void;
  onOpenDirectory: () => void;
}) {
  const { t } = useI18n();
  if (members.length < 2) return null;

  if (members.length > ORBIT_DOTS_MAX_MEMBERS) {
    return (
      <SimpleTooltip label={t("nav.openDirectoryHint", { count: members.length })} side="bottom">
        <button
          type="button"
          data-slot="topbar-session-counter"
          onClick={onOpenDirectory}
          className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex h-[22px] shrink-0 cursor-pointer items-center rounded-[6px] px-1.5 font-mono text-[11px] leading-none tabular-nums transition-colors"
        >
          {activeIndex >= 0 ? activeIndex + 1 : 1}/{members.length}
        </button>
      </SimpleTooltip>
    );
  }

  return (
    <div
      data-slot="topbar-orbit-dots"
      role="tablist"
      aria-label={t("nav.workspaceDirectory")}
      className="hidden shrink-0 items-center @[420px]:flex"
    >
      {members.map((member, idx) => {
        const isActive = idx === activeIndex;
        const tooltip = buildSessionTooltip({
          title: member.effectiveTitle,
          providerLabel: formatProviderShortLabel(member.agent.provider),
          summary:
            member.signal === "awaiting_permission" && member.pendingPermissionTitle
              ? `${t("sidebar.waitingForApproval")}: ${member.pendingPermissionTitle}`
              : member.agent.task_summary ?? null,
        });
        return (
          <SimpleTooltip key={member.agent.agent_id} label={tooltip} side="bottom">
            <button
              type="button"
              role="tab"
              data-slot="topbar-orbit-dot"
              aria-selected={isActive}
              aria-label={member.effectiveTitle}
              onClick={() => {
                if (!isActive) onSelectMember(member, idx);
              }}
              className="group/dot inline-flex h-[24px] min-w-[14px] cursor-pointer items-center justify-center rounded-sm px-[2px] focus-visible:outline-1 focus-visible:outline-ink-secondary"
            >
              <span
                className={cn(
                  "block rounded-full transition-[width,background-color,opacity,transform] duration-150 ease-[var(--ease-out-expo)] motion-reduce:transition-none",
                  isActive
                    ? "bg-ink-primary h-[5.5px] w-[14px]"
                    : member.signal === "awaiting_permission"
                      ? "bg-signal-warning size-[6px] group-hover/dot:scale-125"
                      : member.signal === "error"
                        ? "bg-signal-danger size-[6px] group-hover/dot:scale-125"
                        : member.signal === "running"
                          ? "bg-ink-secondary size-[6px] motion-safe:animate-pulse group-hover/dot:scale-125 [.orbit-window-hidden_&]:[animation-play-state:paused]"
                          : member.signal === "manual_unread" || member.signal === "unread"
                            ? "bg-signal-info size-[6px] group-hover/dot:scale-125"
                            : "bg-ink-faint/60 group-hover/dot:bg-ink-secondary size-[5.5px] group-hover/dot:scale-125",
                )}
              />
            </button>
          </SimpleTooltip>
        );
      })}
    </div>
  );
});

/**
 * Precision Unified 40px Stage Header (Absorbs WorkspacePeerStrip + Removes SubagentCrewMiniDock):
 * - Left/Center: Single-line workspace context + flippable session title directory trigger
 *   (`‹  Title ▾  ›` + Orbit Dots `≤7` or `2/12` counter `>7` + title-zone horizontal swipe)
 *   + quiet worktree branch chip when space allows.
 * - Right (strict icon budget, zero visual duplication):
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
  const hostDetails = useOrbitSelector((s) => s.hostDetails);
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
  const [swipePreviewDir, setSwipePreviewDir] = useState<-1 | 0 | 1>(0);

  const renameInputRef = useRef<HTMLInputElement | null>(null);
  const swipeStateRef = useRef(createHorizontalSwipeTrackerState());
  const swipePreviewTimerRef = useRef<number | null>(null);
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

  const prevMember = useMemo(
    () =>
      directoryModel && hasMultiplePeers
        ? resolveAdjacentWorkspaceMember(directoryModel.members, selectedAgentId, -1)
        : null,
    [directoryModel, hasMultiplePeers, selectedAgentId],
  );

  const nextMember = useMemo(
    () =>
      directoryModel && hasMultiplePeers
        ? resolveAdjacentWorkspaceMember(directoryModel.members, selectedAgentId, 1)
        : null,
    [directoryModel, hasMultiplePeers, selectedAgentId],
  );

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
    setSwipePreviewDir(0);
  }, [selectedHostId, selectedAgentId]);

  useEffect(() => {
    if (!editingTitle) return;
    const raf = window.requestAnimationFrame(() => {
      renameInputRef.current?.focus();
      renameInputRef.current?.select();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [editingTitle]);

  useEffect(() => {
    return () => {
      if (swipePreviewTimerRef.current !== null) {
        window.clearTimeout(swipePreviewTimerRef.current);
      }
    };
  }, []);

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

  const overviewShortcut = useActionShortcutDisplay("toggle_overview_hud");
  const directoryShortcut = useActionShortcutDisplay("open_workspace_directory");
  const prevShortcut = useActionShortcutDisplay("prev_workspace_session");
  const nextShortcut = useActionShortcutDisplay("next_workspace_session");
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
    : briefingNeedsYouCount > 0 || overviewIndicatorReason === "approval"
      ? t("topbar.showOverviewApproval")
      : overviewIndicatorReason === "subagent" ||
          (isPersonalAgentSession && briefingRunningCount > 0)
        ? t("topbar.showOverviewSubagent")
        : overviewIndicatorReason === "background_task"
          ? t("topbar.showOverviewBackground")
          : overviewIndicatorReason === "goal"
            ? t("topbar.showOverviewGoal")
            : overviewIndicatorReason === "timer"
              ? t("topbar.showOverviewTimer")
              : isPersonalAgentSession
                ? t("briefing.showBriefing")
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

  // Title-zone-only horizontal trackpad swipe & Shift+Wheel (zero collision with stage scroll)
  const handleTitleZoneWheel = useCallback(
    (e: React.WheelEvent<HTMLDivElement>) => {
      if (!hasMultiplePeers || editingTitle || directoryOpen) return;
      const decision = evaluateTitlebarHorizontalSwipe(swipeStateRef.current, {
        deltaX: e.deltaX,
        deltaY: e.deltaY,
        shiftKey: e.shiftKey,
        nowMs: performance.now(),
      });
      swipeStateRef.current = decision.nextState;
      if (!decision.consumed) return;
      e.preventDefault();
      if (decision.step !== 0) {
        setSwipePreviewDir(0);
        if (swipePreviewTimerRef.current !== null) {
          window.clearTimeout(swipePreviewTimerRef.current);
          swipePreviewTimerRef.current = null;
        }
        orbitActions.stepWorkspaceSession(decision.step);
      } else if (decision.previewDirection !== 0) {
        const canMove =
          decision.previewDirection < 0 ? prevMember !== null : nextMember !== null;
        if (canMove) {
          setSwipePreviewDir(decision.previewDirection);
          if (swipePreviewTimerRef.current !== null) {
            window.clearTimeout(swipePreviewTimerRef.current);
          }
          swipePreviewTimerRef.current = window.setTimeout(() => {
            setSwipePreviewDir(0);
            swipePreviewTimerRef.current = null;
          }, 280);
        }
      }
    },
    [hasMultiplePeers, editingTitle, directoryOpen, prevMember, nextMember],
  );

  const showWorkspaceBreadcrumb = Boolean(
    showWorkspaceControls &&
      directoryModel?.workspace?.title &&
      directoryModel.workspace.title !== headerTitle &&
      (!sidebarOpen || !hasMultiplePeers),
  );

  const previewTarget =
    swipePreviewDir < 0 ? prevMember : swipePreviewDir > 0 ? nextMember : null;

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
        topbarUseOpenLeftPad ? "pl-[16px]" : isMac ? "pl-(--orbit-traffic-pad)" : "pl-[48px]",
        topbarReserveRightToggle ? "pr-[42px]" : "pr-[12px]",
      )}
    >
      {/* Left/Center: Unified Single-Row Session Switcher + Orbit Dots + Worktree Branch */}
      <div
        className="flex min-w-0 flex-1 items-center gap-1.5 overflow-hidden"
        data-tauri-drag-region
        style={{
          transform:
            topbarTitleOffsetPx !== 0 ? `translate3d(${topbarTitleOffsetPx}px, 0, 0)` : undefined,
          transition: topbarTitleTransition,
          willChange: isAnimating ? "transform" : undefined,
        }}
      >
        {editingTitle ? (
          <div className="flex min-w-0 max-w-[360px] flex-1 items-center gap-1">
            <input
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
              className="bg-surface-recessed text-ink-primary ring-border-strong h-[24px] min-w-0 flex-1 rounded-[6px] px-2 text-[13px] font-medium ring-1 outline-none"
            />
            {hasCustomTitle && selectedHostId && selectedAgentId && (
              <SimpleTooltip label={t("nav.resetAutoTitle")} side="bottom">
                <button
                  type="button"
                  aria-label={t("nav.resetAutoTitle")}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => {
                    orbitActions.renameThread(selectedHostId, selectedAgentId, "", {
                      resetToAuto: true,
                    });
                    setEditingTitle(false);
                  }}
                  className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex size-[22px] shrink-0 cursor-pointer items-center justify-center rounded-[5px]"
                >
                  <RotateCcw className="size-[12px]" />
                </button>
              </SimpleTooltip>
            )}
          </div>
        ) : showWorkspaceControls && directoryModel ? (
          <div
            data-slot="topbar-session-switcher"
            onWheel={handleTitleZoneWheel}
            className="flex min-w-0 max-w-full items-center gap-1 overflow-hidden"
          >
            {showWorkspaceBreadcrumb && directoryModel.workspace && (
              <button
                type="button"
                onClick={() => setDirectoryOpen(true)}
                title={directoryModel.workspace.title}
                className="text-ink-tertiary hover:text-ink-primary hidden max-w-[120px] shrink-0 cursor-pointer items-center gap-1 rounded-[5px] px-1 py-0.5 text-[11px] font-medium transition-colors hover:bg-accent @[500px]:inline-flex"
              >
                <Layers className="size-[11px] shrink-0 opacity-75" />
                <span className="truncate">{directoryModel.workspace.title}</span>
                <ChevronRight className="text-ink-faint size-[10.5px] shrink-0" />
              </button>
            )}

            {hasMultiplePeers && (
              <SimpleTooltip
                label={
                  prevMember
                    ? t("nav.previousSession", { title: prevMember.effectiveTitle })
                    : t("nav.firstSession")
                }
                shortcut={prevMember ? prevShortcut : undefined}
                side="bottom"
              >
                <button
                  type="button"
                  data-slot="topbar-prev-session"
                  disabled={!prevMember}
                  aria-label={
                    prevMember
                      ? t("nav.previousSession", { title: prevMember.effectiveTitle })
                      : t("nav.firstSession")
                  }
                  onClick={() => orbitActions.stepWorkspaceSession(-1)}
                  className={cn(
                    "inline-flex size-[22px] shrink-0 items-center justify-center rounded-[6px] transition-colors",
                    prevMember
                      ? "text-ink-muted hover:text-ink-primary hover:bg-accent cursor-pointer"
                      : "text-ink-faint/45 cursor-default",
                  )}
                >
                  <ChevronLeft className="size-[13.5px] stroke-[1.9]" />
                </button>
              </SimpleTooltip>
            )}

            <Popover open={directoryOpen} onOpenChange={setDirectoryOpen}>
              <SimpleTooltip
                label={
                  hasMultiplePeers
                    ? `${t("nav.openDirectoryHint", { count: directoryModel.totalCount })} · ${t("nav.swipeTitleHint")}`
                    : t("nav.workspaceDirectory")
                }
                shortcut={directoryShortcut}
                side="bottom"
              >
                <PopoverTrigger asChild>
                  <button
                    type="button"
                    data-slot="topbar-directory-trigger"
                    onDoubleClick={(e) => {
                      e.stopPropagation();
                      startInlineRename();
                    }}
                    onKeyDown={(e) => {
                      if (!hasMultiplePeers) return;
                      if (e.key === "ArrowLeft") {
                        e.preventDefault();
                        orbitActions.stepWorkspaceSession(-1);
                      } else if (e.key === "ArrowRight") {
                        e.preventDefault();
                        orbitActions.stepWorkspaceSession(1);
                      }
                    }}
                    className={cn(
                      "text-ink-primary hover:bg-accent inline-flex h-[26px] min-w-0 max-w-[340px] cursor-pointer items-center gap-1 rounded-[7px] px-1.5 text-[13px] leading-[20px] font-medium transition-colors",
                      directoryOpen && "bg-accent",
                    )}
                  >
                    {directoryModel.hasConflict && (
                      <span
                        aria-hidden="true"
                        className="bg-signal-warning size-[6px] shrink-0 rounded-full"
                      />
                    )}
                    <span className="min-w-0 truncate">{headerTitle}</span>
                    <ChevronDown
                      className={cn(
                        "text-ink-faint size-[12px] shrink-0 transition-transform duration-150",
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
                <WorkspaceSessionDirectoryContent
                  model={directoryModel}
                  open={directoryOpen}
                  onClose={() => setDirectoryOpen(false)}
                />
              </PopoverContent>
            </Popover>

            {hasMultiplePeers && (
              <SimpleTooltip
                label={
                  nextMember
                    ? t("nav.nextSession", { title: nextMember.effectiveTitle })
                    : t("nav.lastSession")
                }
                shortcut={nextMember ? nextShortcut : undefined}
                side="bottom"
              >
                <button
                  type="button"
                  data-slot="topbar-next-session"
                  disabled={!nextMember}
                  aria-label={
                    nextMember
                      ? t("nav.nextSession", { title: nextMember.effectiveTitle })
                      : t("nav.lastSession")
                  }
                  onClick={() => orbitActions.stepWorkspaceSession(1)}
                  className={cn(
                    "inline-flex size-[22px] shrink-0 items-center justify-center rounded-[6px] transition-colors",
                    nextMember
                      ? "text-ink-muted hover:text-ink-primary hover:bg-accent cursor-pointer"
                      : "text-ink-faint/45 cursor-default",
                  )}
                >
                  <ChevronRight className="size-[13.5px] stroke-[1.9]" />
                </button>
              </SimpleTooltip>
            )}

            {hasMultiplePeers && (
              <TopBarOrbitDots
                members={directoryModel.members}
                activeIndex={directoryModel.activeIndex}
                onSelectMember={handleSelectDirectoryMember}
                onOpenDirectory={() => setDirectoryOpen(true)}
              />
            )}

            {previewTarget && (
              <span className="bg-surface-raised text-ink-secondary border-border-subtle orbit-pill-enter hidden max-w-[140px] shrink-0 items-center gap-1 truncate rounded-full border px-2 py-0.5 text-[11px] @[560px]:inline-flex">
                <span>{swipePreviewDir < 0 ? "‹" : "›"}</span>
                <span className="truncate">{previewTarget.effectiveTitle}</span>
              </span>
            )}
          </div>
        ) : (
          <span
            data-tauri-drag-region
            title={
              hasActiveSession && !isPersonalAgentSession
                ? `${headerTitle}\n${t("nav.doubleClickToRenameSession")}`
                : headerTitle
            }
            onDoubleClick={hasActiveSession && !isPersonalAgentSession ? startInlineRename : undefined}
            className={cn(
              "block min-w-0 truncate text-[13px] leading-[20px] font-medium",
              workspacePanel === "conversation" && isDraft
                ? "text-ink-tertiary"
                : "text-ink-primary",
              hasActiveSession && !isPersonalAgentSession && "cursor-text",
            )}
          >
            {headerTitle}
          </span>
        )}

        {activeWorktreeWorkspace?.git_branch && (
          <span
            data-tauri-drag-region
            title={`Worktree branch: ${activeWorktreeWorkspace.git_branch}`}
            className="text-ink-muted hidden max-w-[144px] shrink-0 items-center gap-1 font-mono text-[11px] leading-none @[640px]:inline-flex"
          >
            <GitBranch className="size-3 shrink-0 opacity-70" />
            <span className="truncate">{activeWorktreeWorkspace.git_branch}</span>
          </span>
        )}

        {/* Native window drag handle occupying remaining horizontal whitespace */}
        <div data-tauri-drag-region className="h-full min-w-[12px] flex-1" />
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
                    <DropdownMenuShortcut>{isMac ? "⌘F" : "Ctrl+F"}</DropdownMenuShortcut>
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
