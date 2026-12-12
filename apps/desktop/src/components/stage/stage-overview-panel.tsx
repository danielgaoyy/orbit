import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type RefObject,
} from "react";
import {
  ArrowUpRight,
  File,
  FileDiff,
  FileText,
  Square,
  SquareTerminal,
} from "lucide-react";
import { StageRailShell } from "@/components/stage/stage-rail-shell";
import {
  ArmedTimerRow,
  OverviewArtifactRow,
  OverviewBackgroundTaskRow,
  OverviewExpandFooter,
  OverviewGoalRow,
  OverviewLinkRow,
  OverviewPullRequestRow,
  OverviewSection,
  OverviewSideQuestionRow,
} from "@/components/stage/stage-overview-sections";
import {
  SubagentCrewList,
  archiveSettledSubagentsList,
} from "@/components/stage/subagent-crew-dock";
import { Badge } from "@/components/ui/badge";
import { DiffStat } from "@/components/ui/diff-stat";
import { ListRow } from "@/components/ui/list-row";
import { SimpleTooltip } from "@/components/ui/overlays";
import {
  StageRailHeader,
  StageRailScrollBody,
} from "@/components/ui/stage-rail-primitives";
import { cancelHoverPrefetch, makePrefetchTriggerProps } from "@/lib/file-prefetch";
import { useI18n } from "@/lib/i18n";
import { useActionShortcutDisplay } from "@/lib/keybindings";
import {
  type AgentCardView,
  type ArtifactSummary,
  type ConditionalTimerRecord,
  type DiffFileView,
  type HostCardView,
  type HostDetailView,
  type SessionInsightsView,
  type SessionPullRequestView,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  orbitIpc,
} from "@/lib/orbit-ipc";
import {
  buildOverviewLinkItems,
  doesTouchedFileMatchOpenPath,
  doesUrlMatchOpenBrowserUrl,
  findGitReviewForCwd,
  formatTouchedFilesForOverview,
  hasArmedTimersForAgent,
  hasCrossHostChildAgents,
  hasLocalSubagentRecords,
  mergeSessionPullRequests,
  selectActiveGoalForAgent,
  selectScopedTerminalCount,
  selectSessionSubagents,
  selectWorkspaceArtifactsList,
  selectWorkspaceToolSummary,
  splitFormattedTouchedFiles,
} from "@/state/selectors/session-selectors";
import {
  type SideQuestionEntry,
  collectSideQuestionsForBaseScope,
  orbitActions,
  sideQuestionTabId,
  useOrbitSelector,
} from "@/state/orbit-store";
import { cn } from "@/lib/utils";

const EMPTY_HOST_DETAILS: Record<string, HostDetailView> = Object.freeze({});
const EMPTY_FLEET_HOSTS: readonly HostCardView[] = Object.freeze([]);
const EMPTY_TIMERS: readonly ConditionalTimerRecord[] = Object.freeze([]);
const EMPTY_ARTIFACTS: readonly ArtifactSummary[] = Object.freeze([]);
interface StageOverviewSideQuestionItem {
  entry: SideQuestionEntry;
  threadKey: string | null;
  stateScope: string;
}
const EMPTY_SIDE_QUESTIONS: readonly StageOverviewSideQuestionItem[] = Object.freeze([]);
const EMPTY_PRS: readonly SessionPullRequestView[] = Object.freeze([]);

const DEFAULT_VISIBLE_TOUCHED_FILES = 8;
const DEFAULT_VISIBLE_LIST_ITEMS = 3;

interface StageOverviewContentProps {
  hostId: string;
  agentId: string;
  cwd: string;
  insights: SessionInsightsView;
  sessionTurnDiffs: readonly DiffFileView[];
  agentWorkspaceId: string | null;
  agentParentId: string | null;
  agentBackgroundWaiting: boolean;
  agentForegroundRunning: boolean;
}

const StageOverviewBody = memo(function StageOverviewBody({
  hostId,
  agentId,
  cwd,
  insights,
  sessionTurnDiffs,
  agentWorkspaceId,
  agentParentId,
  agentBackgroundWaiting,
  agentForegroundRunning,
}: StageOverviewContentProps) {
  const { t } = useI18n();
  const overviewShortcut = useActionShortcutDisplay("toggle_overview_hud");
  const reviewShortcut = useActionShortcutDisplay("toggle_diff");
  const terminalShortcut = useActionShortcutDisplay("toggle_terminal");
  const sessionScopeKey = `${hostId}::${agentId}`;

  const collapsedSections = useOrbitSelector((s) => s.overviewCollapsedSections);
  const resolvedWorkspaceId = useOrbitSelector(
    (s) =>
      agentWorkspaceId ??
      s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.workspace_id ??
      null,
  );
  const resolvedParentId = useOrbitSelector(
    (s) =>
      agentParentId ??
      s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.parent_agent_id ??
      null,
  );
  const hostArtifacts = useOrbitSelector((s) => {
    const list = s.hostDetails[hostId]?.artifacts;
    return list && list.length > 0 ? list : EMPTY_ARTIFACTS;
  });
  const sideQuestionsRef = useRef<readonly StageOverviewSideQuestionItem[]>(EMPTY_SIDE_QUESTIONS);
  const orderedSideQuestions = useOrbitSelector((s) => {
    const next = collectSideQuestionsForBaseScope(s.sideQuestionsByScope, sessionScopeKey);
    if (next.length === 0) {
      sideQuestionsRef.current = EMPTY_SIDE_QUESTIONS;
      return EMPTY_SIDE_QUESTIONS;
    }
    const prev = sideQuestionsRef.current;
    if (
      prev.length === next.length &&
      prev.every((p, i) => {
        const n = next[i];
        return (
          p.threadKey === n.threadKey &&
          p.entry.id === n.entry.id &&
          p.entry.status === n.entry.status &&
          p.entry.question === n.entry.question &&
          p.entry.createdAtMs === n.entry.createdAtMs
        );
      })
    ) {
      return prev;
    }
    sideQuestionsRef.current = next;
    return next;
  });
  const createdPrs = useOrbitSelector(
    (s) => s.sessionCreatedPrs[sessionScopeKey] ?? EMPTY_PRS,
  );
  const groupBoardRevision = useOrbitSelector((s) => {
    const detail = s.hostDetails[hostId];
    if (!detail || !resolvedWorkspaceId) return 0;
    const ws = detail.workspaces.find((w) => w.workspace_id === resolvedWorkspaceId);
    return detail.workspace_boards?.[resolvedWorkspaceId]?.revision ?? ws?.board_revision ?? 0;
  });
  const showGroupNotes = useOrbitSelector((s) => {
    if (!resolvedWorkspaceId || resolvedParentId) return false;
    const detail = s.hostDetails[hostId];
    if (!detail) return false;
    const ws = detail.workspaces.find((w) => w.workspace_id === resolvedWorkspaceId);
    const rev = detail.workspace_boards?.[resolvedWorkspaceId]?.revision ?? ws?.board_revision ?? 0;
    return Boolean(ws?.is_curated || rev > 0);
  });
  const groupTitle = useOrbitSelector((s) => {
    if (!resolvedWorkspaceId) return null;
    return (
      s.hostDetails[hostId]?.workspaces.find((w) => w.workspace_id === resolvedWorkspaceId)?.title ??
      null
    );
  });
  const activeGoal = useOrbitSelector((s) =>
    selectActiveGoalForAgent(s.hostDetails[hostId], agentId),
  );
  const hostTimersForAgent = useOrbitSelector((s) =>
    hasArmedTimersForAgent(s.hostDetails[hostId], agentId)
      ? (s.hostDetails[hostId]?.conditional_timers ?? EMPTY_TIMERS)
      : EMPTY_TIMERS,
  );
  const subagentSummaryRef = useRef<ReturnType<typeof selectSessionSubagents> | null>(null);
  const subagentSummary = useOrbitSelector((s) => {
    const hasCrossHost = hasCrossHostChildAgents(s.hostDetails, hostId, agentId, insights.subagents);
    const localDetail = s.hostDetails[hostId];
    const hasLocal =
      !hasCrossHost && hasLocalSubagentRecords(localDetail, hostId, agentId, insights.subagents);
    const scopedHostDetails = hasCrossHost
      ? s.hostDetails
      : hasLocal && localDetail
        ? { [hostId]: localDetail }
        : EMPTY_HOST_DETAILS;
    const next = selectSessionSubagents(
      {
        hostDetails: scopedHostDetails,
        fleet: {
          revision: 0,
          total_pending_approvals: 0,
          hosts: (hasCrossHost ? s.fleet.hosts : EMPTY_FLEET_HOSTS) as HostCardView[],
          projects: [],
        },
        archivedSubagents: s.archivedSubagents,
        archivedThreads: s.archivedThreads,
      },
      hostId,
      agentId,
      insights.subagents,
    );
    const prev = subagentSummaryRef.current;
    if (
      prev &&
      prev.activeCount === next.activeCount &&
      prev.awaitingCount === next.awaitingCount &&
      prev.settledCount === next.settledCount &&
      prev.all.length === next.all.length &&
      prev.visible.length === next.visible.length &&
      prev.all.every((a, i) => {
        const b = next.all[i];
        return (
          a.key === b.key &&
          a.callId === b.callId &&
          a.handle === b.handle &&
          a.status === b.status &&
          a.title === b.title &&
          a.promptPreview === b.promptPreview &&
          a.childAgentId === b.childAgentId &&
          a.providerSubagentId === b.providerSubagentId &&
          a.childHostId === b.childHostId &&
          a.remoteHostName === b.remoteHostName &&
          a.character.id === b.character.id &&
          a.isManaged === b.isManaged &&
          a.childProvider === b.childProvider &&
          a.childAcpAgentId === b.childAcpAgentId &&
          a.childModel === b.childModel &&
          a.childEffort === b.childEffort &&
          a.agentLabel === b.agentLabel &&
          a.modelLabel === b.modelLabel &&
          a.childWorktreeBranch === b.childWorktreeBranch &&
          a.createdAtMs === b.createdAtMs &&
          a.activeStartedAtMs === b.activeStartedAtMs &&
          a.sortOrder === b.sortOrder &&
          a.depth === b.depth
        );
      }) &&
      prev.visible.every((a, i) => a.key === next.visible[i].key)
    ) {
      return prev;
    }
    subagentSummaryRef.current = next;
    return next;
  });
  const gitReview = useOrbitSelector((s) => findGitReviewForCwd(s.gitReviews, hostId, cwd));
  const terminalCount = useOrbitSelector((s) =>
    selectScopedTerminalCount(s.terminalTabs, s.hostDetails[hostId]?.terminals, hostId, cwd),
  );
  const selectedDiffPath = useOrbitSelector((s) => s.selectedDiffPath);
  const activeSideTab = useOrbitSelector((s) =>
    s.sidePanelOpen
      ? (s.sidePanelTabs.find((tab) => tab.id === s.activeSidePanelTabId) ?? null)
      : null,
  );

  const [expandedTasks, setExpandedTasks] = useState<Record<string, boolean>>({});
  const [stoppingBg, setStoppingBg] = useState(false);
  const [expandedLists, setExpandedLists] = useState<Record<string, boolean>>({});
  const paginate = <T,>(key: string, items: readonly T[], limit: number) => {
    const expanded = Boolean(expandedLists[key]);
    const visible = expanded ? items : items.slice(0, limit);
    const hiddenCount = Math.max(0, items.length - visible.length);
    const footer =
      items.length > limit ? (
        <OverviewExpandFooter
          expanded={expanded}
          hiddenCount={hiddenCount}
          onToggle={() => setExpandedLists((prev) => ({ ...prev, [key]: !prev[key] }))}
        />
      ) : undefined;
    return { visible, footer };
  };

  const workspaceArtifacts = useMemo(
    () => selectWorkspaceArtifactsList(hostArtifacts, resolvedWorkspaceId, agentId),
    [hostArtifacts, resolvedWorkspaceId, agentId],
  );

  const toolSummary = useMemo(
    () =>
      selectWorkspaceToolSummary(
        { hostDetails: EMPTY_HOST_DETAILS },
        hostId,
        agentId,
        cwd,
        sessionTurnDiffs,
        null,
        insights.touched_files,
        {
          gitReview,
          terminalCount,
          artifactCount: workspaceArtifacts.length,
          showGroupNotes,
          groupBoardRevision,
          groupTitle,
          workspaceId: resolvedWorkspaceId,
        },
      ),
    [
      hostId,
      agentId,
      cwd,
      sessionTurnDiffs,
      insights.touched_files,
      gitReview,
      terminalCount,
      workspaceArtifacts.length,
      showGroupNotes,
      groupBoardRevision,
      groupTitle,
      resolvedWorkspaceId,
    ],
  );

  const pullRequests = useMemo(
    () => mergeSessionPullRequests(insights.pull_requests, createdPrs),
    [insights.pull_requests, createdPrs],
  );
  const prsPage = paginate("prs", pullRequests, DEFAULT_VISIBLE_LIST_ITEMS);

  const hasStreamingSideQuestion = useMemo(
    () => orderedSideQuestions.some((item) => item.entry.status === "streaming"),
    [orderedSideQuestions],
  );
  const sideQuestionsPage = paginate("sideQuestions", orderedSideQuestions, DEFAULT_VISIBLE_LIST_ITEMS);
  const artifactsPage = paginate("artifacts", workspaceArtifacts, DEFAULT_VISIBLE_LIST_ITEMS);

  const overviewLinks = useMemo(
    () => buildOverviewLinkItems(insights.detected_local_urls, insights.detected_links),
    [insights.detected_local_urls, insights.detected_links],
  );
  const linksPage = paginate("links", overviewLinks, DEFAULT_VISIBLE_LIST_ITEMS);

  const armedTimers = useMemo(
    () =>
      hostTimersForAgent.length === 0
        ? EMPTY_TIMERS
        : hostTimersForAgent.filter((timer) => timer.agent_id === agentId && timer.state === "armed"),
    [hostTimersForAgent, agentId],
  );

  const backgroundTasks = insights.background_tasks;
  const orderedTasks = useMemo(() => {
    const running = backgroundTasks.filter((task) => task.status === "running");
    const rest = backgroundTasks.filter((task) => task.status !== "running");
    return [...running, ...rest];
  }, [backgroundTasks]);

  const runningTaskCount = useMemo(
    () => orderedTasks.filter((task) => task.status === "running").length,
    [orderedTasks],
  );
  const hasRunningBgTask = runningTaskCount > 0;
  const hasOnlyRunningTimers = useMemo(
    () =>
      hasRunningBgTask &&
      orderedTasks.every((task) => task.status !== "running" || task.kind === "timer"),
    [hasRunningBgTask, orderedTasks],
  );
  const canStopBackground =
    hasRunningBgTask && agentBackgroundWaiting && !agentForegroundRunning;
  const handleStopBackgroundTasks = useCallback(() => {
    if (stoppingBg) return;
    setStoppingBg(true);
    void orbitIpc.interruptAgent(hostId, agentId).then(
      () => orbitActions.showToast(t("overview.stoppedBackgroundTasksToast")),
      (err) => {
        setStoppingBg(false);
        orbitActions.showToast(
          t("overview.stopBackgroundTasksFailedToast", {
            error: String(err),
          }),
        );
      },
    );
  }, [stoppingBg, hostId, agentId, t]);

  useEffect(() => {
    setStoppingBg(false);
  }, [agentId, runningTaskCount]);

  useEffect(() => {
    setExpandedLists({});
    setExpandedTasks({});
  }, [agentId]);

  const toggleOrOpenSideTab = useCallback((isCurrentlyActive: boolean, openFn: () => void) => {
    if (isCurrentlyActive) {
      orbitActions.toggleSidePanel(false);
      orbitActions.setOverviewPopoverOpen(false);
      return;
    }
    openFn();
  }, []);

  const handleToggleTaskExpand = useCallback((taskId: string) => {
    setExpandedTasks((prev) => ({ ...prev, [taskId]: !prev[taskId] }));
  }, []);

  const hasArmedTimers = armedTimers.length > 0;
  const defaultVisibleTaskCount =
    runningTaskCount > 0 ? Math.min(Math.max(runningTaskCount, 2), 3) : 2;
  const tasksPage = paginate("tasks", orderedTasks, defaultVisibleTaskCount);

  const settledSubagents = useMemo(
    () =>
      subagentSummary.visible.filter(
        (sa) => sa.status !== "running" && sa.status !== "awaiting_permission",
      ),
    [subagentSummary.visible],
  );
  const subagentsPage = paginate("subagents", subagentSummary.visible, Math.max(subagentSummary.activeCount, 5));

  const formattedTouchedFiles = useMemo(
    () => formatTouchedFilesForOverview(toolSummary.touchedFiles),
    [toolSummary.touchedFiles],
  );
  const { modified: modifiedFiles, read: readFiles } = useMemo(
    () => splitFormattedTouchedFiles(formattedTouchedFiles),
    [formattedTouchedFiles],
  );
  const hasModifiedFiles = modifiedFiles.length > 0;
  const activeFileList = hasModifiedFiles ? modifiedFiles : readFiles;
  const touchedFilesPage = paginate("touchedFiles", activeFileList, DEFAULT_VISIBLE_TOUCHED_FILES);

  const hasGoalOrTimers = Boolean(activeGoal) || hasArmedTimers;
  const goalSectionLabel =
    activeGoal && hasArmedTimers
      ? t("overview.goalAndTimers")
      : activeGoal
        ? t("overview.activeGoal")
        : t("overview.armedTimers");
  const goalSectionCount = (activeGoal ? 1 : 0) + armedTimers.length;
  const goalIsActive = Boolean(activeGoal && activeGoal.status !== "paused");
  const goalIsPaused = Boolean(activeGoal && activeGoal.status === "paused");

  const hasSecondarySections =
    pullRequests.length > 0 ||
    subagentSummary.visible.length > 0 ||
    orderedSideQuestions.length > 0 ||
    hasGoalOrTimers ||
    backgroundTasks.length > 0 ||
    workspaceArtifacts.length > 0 ||
    overviewLinks.length > 0 ||
    formattedTouchedFiles.length > 0;

  const isReviewActive = activeSideTab?.kind === "review";
  const isFilesActive = activeSideTab?.kind === "files";
  const isTerminalActive = activeSideTab?.kind === "terminal";
  const isSideQuestionActive = activeSideTab?.kind === "side_question";
  const isBoardActive =
    activeSideTab?.kind === "board" && activeSideTab.workspaceId === toolSummary.workspaceId;

  return (
    <>
      {/* 1. Fixed Top Workspace Quick Bar */}
      <StageRailHeader
        title={t("overview.title")}
        closeTooltip={t("topbar.hideOverview")}
        closeShortcut={overviewShortcut}
        onClose={() => orbitActions.toggleOverviewPanel()}
      >
        <div className="flex flex-col gap-0.5">
          <SimpleTooltip label={t("overview.review")} shortcut={reviewShortcut} side="left">
            <ListRow
              density="compact"
              selected={isReviewActive}
              leading={<FileDiff className="size-[14px] stroke-[1.7]" />}
              onClick={() =>
                toggleOrOpenSideTab(isReviewActive, () =>
                  orbitActions.openReviewTab({ path: null, scope: toolSummary.reviewScope }),
                )
              }
              trailing={
                toolSummary.reviewCount > 0 ? (
                  toolSummary.reviewAdditions > 0 || toolSummary.reviewDeletions > 0 ? (
                    <DiffStat
                      additions={toolSummary.reviewAdditions}
                      deletions={toolSummary.reviewDeletions}
                    />
                  ) : (
                    <Badge variant="secondary" className="h-[18px] rounded-full px-1.5 font-mono tabular-nums">
                      {toolSummary.reviewCount}
                    </Badge>
                  )
                ) : undefined
              }
            >
              {t("overview.review")}
            </ListRow>
          </SimpleTooltip>

          <ListRow
            density="compact"
            selected={isFilesActive}
            leading={<File className="size-[14px] stroke-[1.7]" />}
            onClick={() =>
              toggleOrOpenSideTab(isFilesActive, () => orbitActions.openFilesExplorerTab())
            }
          >
            {t("overview.files")}
          </ListRow>

          <SimpleTooltip label={t("overview.terminal")} shortcut={terminalShortcut} side="left">
            <ListRow
              density="compact"
              selected={isTerminalActive}
              leading={<SquareTerminal className="size-[14px] stroke-[1.7]" />}
              onClick={() =>
                toggleOrOpenSideTab(isTerminalActive, () => orbitActions.openTerminalTab())
              }
              trailing={
                toolSummary.terminalCount > 0 ? (
                  <Badge variant="secondary" className="h-[18px] rounded-full px-1.5 font-mono tabular-nums">
                    {toolSummary.terminalCount}
                  </Badge>
                ) : undefined
              }
            >
              {t("overview.terminal")}
            </ListRow>
          </SimpleTooltip>

          {toolSummary.showGroupNotes && toolSummary.workspaceId && (
            <ListRow
              density="compact"
              selected={isBoardActive}
              leading={<FileText className="size-[14px] stroke-[1.7]" />}
              onClick={() =>
                toggleOrOpenSideTab(isBoardActive, () =>
                  orbitActions.openWorkspaceBoardTab(
                    hostId,
                    toolSummary.workspaceId!,
                    toolSummary.groupTitle ?? undefined,
                  ),
                )
              }
              trailing={
                toolSummary.groupBoardRevision > 0 ? (
                  <span className="text-ink-muted font-mono text-[11px] tabular-nums">
                    v{toolSummary.groupBoardRevision}
                  </span>
                ) : undefined
              }
            >
              {t("overview.groupNotes")}
            </ListRow>
          )}
        </div>
      </StageRailHeader>

      {/* Shared Scrollable Body with pinned 1px top divider (Pure Flexbox, zero JS measurement) */}
      {hasSecondarySections && (
        <StageRailScrollBody>
          {/* === Tier 1: Live Runtime (Subagents -> Goal & Timers -> Background Tasks) === */}

          {/* 1. Subagent crew, first for live work and approvals */}
          {subagentSummary.visible.length > 0 && (
            <OverviewSection
              id="subagents"
              label={t("overview.subagents")}
              count={subagentSummary.visible.length}
              collapsed={collapsedSections.subagents}
              isRunning={subagentSummary.activeCount > 0}
              hasAlert={subagentSummary.awaitingCount > 0}
              headerActionVisibility="hover"
              headerAction={
                settledSubagents.length > 0 ? (
                  <button
                    type="button"
                    onClick={() => archiveSettledSubagentsList(hostId, agentId, settledSubagents)}
                    className="text-ink-tertiary hover:text-ink-primary cursor-pointer rounded-[6px] px-1.5 py-0.5 text-[11px] font-medium transition-colors"
                  >
                    {t("overview.archiveDone")}
                  </button>
                ) : undefined
              }
              footer={subagentsPage.footer}
            >
              <SubagentCrewList
                hostId={hostId}
                agentId={agentId}
                subagents={subagentsPage.visible}
              />
            </OverviewSection>
          )}

          {/* 2. Active Goal & Armed Timers */}
          {hasGoalOrTimers && (
            <OverviewSection
              id="goals"
              label={goalSectionLabel}
              count={goalSectionCount}
              collapsed={collapsedSections.goals}
              isRunning={goalIsActive || hasArmedTimers}
              hasAlert={goalIsPaused}
              runningTone={goalIsActive ? "emerald" : "timer"}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {activeGoal && <OverviewGoalRow hostId={hostId} goal={activeGoal} />}

                {armedTimers.slice(0, 3).map((timer) => (
                  <ArmedTimerRow key={timer.timer_id} hostId={hostId} timer={timer} />
                ))}

                {armedTimers.length > 3 && (
                  <button
                    type="button"
                    onClick={() => orbitActions.openAutomations()}
                    className="text-ink-tertiary hover:text-ink-primary hover:bg-accent/70 flex h-[24px] w-full cursor-pointer items-center justify-between rounded-[6px] px-2 text-[11px] font-medium transition-colors"
                  >
                    <span>{t("overview.moreTimers", { count: armedTimers.length - 3 })}</span>
                    <ArrowUpRight className="size-3 shrink-0" />
                  </button>
                )}
              </div>
            </OverviewSection>
          )}

          {/* 3. Background Tasks */}
          {backgroundTasks.length > 0 && (
            <OverviewSection
              id="tasks"
              label={t("overview.backgroundTasks")}
              count={backgroundTasks.length}
              collapsed={collapsedSections.tasks}
              isRunning={hasRunningBgTask}
              runningTone={hasOnlyRunningTimers ? "timer" : "emerald"}
              headerActionVisibility="always"
              headerAction={
                canStopBackground ? (
                  <SimpleTooltip label={t("overview.stopBackgroundTasksTooltip")} side="top">
                    <button
                      type="button"
                      disabled={stoppingBg}
                      onClick={handleStopBackgroundTasks}
                      className="text-signal-danger/85 hover:text-signal-danger hover:bg-signal-danger-bg inline-flex cursor-pointer items-center gap-1 rounded-[6px] px-1.5 py-0.5 text-[11px] font-medium transition-colors disabled:pointer-events-none disabled:opacity-45"
                    >
                      <Square className="size-[8px] fill-current" />
                      <span>{t("overview.stopTasks")}</span>
                    </button>
                  </SimpleTooltip>
                ) : undefined
              }
              footer={tasksPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {tasksPage.visible.map((task) => (
                  <OverviewBackgroundTaskRow
                    key={task.id}
                    hostId={hostId}
                    cwd={cwd}
                    task={task}
                    isExpanded={Boolean(expandedTasks[task.id])}
                    onToggleExpand={handleToggleTaskExpand}
                  />
                ))}
              </div>
            </OverviewSection>
          )}

          {/* === Tier 2: Session Deliverables (Pull Requests -> Artifacts -> Links) === */}

          {/* 4. Pull Requests */}
          {pullRequests.length > 0 && (
            <OverviewSection
              id="pull_requests"
              label={t("overview.pullRequests")}
              count={pullRequests.length}
              collapsed={collapsedSections.pull_requests}
              footer={prsPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {prsPage.visible.map((pr) => (
                  <OverviewPullRequestRow key={pr.url} pr={pr} />
                ))}
              </div>
            </OverviewSection>
          )}

          {/* 5. Artifacts (Direct-access item list for active session) */}
          {workspaceArtifacts.length > 0 && (
            <OverviewSection
              id="artifacts"
              label={t("overview.artifacts")}
              count={workspaceArtifacts.length}
              collapsed={collapsedSections.artifacts}
              footer={artifactsPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {artifactsPage.visible.map((artifact) => (
                  <OverviewArtifactRow
                    key={artifact.artifact_id}
                    hostId={hostId}
                    artifact={artifact}
                    selected={
                      activeSideTab?.kind === "artifacts" &&
                      activeSideTab.artifactId === artifact.artifact_id
                    }
                  />
                ))}
              </div>
            </OverviewSection>
          )}

          {/* 6. Links (Local preview URLs -> built-in Browser, external links -> system browser) */}
          {overviewLinks.length > 0 && (
            <OverviewSection
              id="links"
              label={t("overview.links")}
              count={overviewLinks.length}
              collapsed={collapsedSections.links}
              footer={linksPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {linksPage.visible.map((item) => (
                  <OverviewLinkRow
                    key={`${item.kind}:${item.url}`}
                    item={item}
                    selected={
                      item.kind === "local" &&
                      activeSideTab?.kind === "browser" &&
                      doesUrlMatchOpenBrowserUrl(activeSideTab.url, item.url)
                    }
                  />
                ))}
              </div>
            </OverviewSection>
          )}

          {/* === Tier 3: Secondary Context (Side Questions -> Modified Files) === */}

          {/* 7. Side Questions (/btw) */}
          {orderedSideQuestions.length > 0 && (
            <OverviewSection
              id="side_questions"
              label={t("overview.sideQuestions")}
              count={orderedSideQuestions.length}
              collapsed={collapsedSections.side_questions}
              isRunning={hasStreamingSideQuestion}
              footer={sideQuestionsPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {sideQuestionsPage.visible.map((item) => (
                  <OverviewSideQuestionRow
                    key={item.entry.id}
                    entry={item.entry}
                    threadKey={item.threadKey}
                    selected={
                      isSideQuestionActive &&
                      activeSideTab?.id === sideQuestionTabId(item.threadKey) &&
                      activeSideTab?.sideQuestionEntryId === item.entry.id
                    }
                  />
                ))}
              </div>
            </OverviewSection>
          )}

          {/* 8. Modified Files (or Touched Files for read-only research sessions; collapsed by default) */}
          {formattedTouchedFiles.length > 0 && (
            <OverviewSection
              id="touched_files"
              label={hasModifiedFiles ? t("overview.modifiedFiles") : t("overview.touchedFiles")}
              count={activeFileList.length}
              collapsed={collapsedSections.touched_files}
              trailingMeta={
                toolSummary.touchedAdditions > 0 || toolSummary.touchedDeletions > 0 ? (
                  <DiffStat
                    size="xs"
                    additions={toolSummary.touchedAdditions}
                    deletions={toolSummary.touchedDeletions}
                  />
                ) : undefined
              }
              footer={touchedFilesPage.footer}
            >
              <div className="flex flex-col gap-0.5 pb-1">
                {touchedFilesPage.visible.map(({ file, basename, dirHint }) => {
                  const isModified = file.action === "created" || file.action === "edited";
                  const actionLabel =
                    file.action === "created"
                      ? t("overview.fileActionCreated")
                      : file.action === "edited"
                        ? t("overview.fileActionEdited")
                        : t("overview.fileActionRead");

                  return (
                    <ListRow
                      key={file.path}
                      density="compact"
                      selected={
                        activeSideTab?.kind === "review" && isModified
                          ? doesTouchedFileMatchOpenPath(selectedDiffPath, file, cwd)
                          : activeSideTab?.kind === "file" &&
                            doesTouchedFileMatchOpenPath(activeSideTab.filePath, file, cwd)
                      }
                      title={`${actionLabel} · ${file.display_path}`}
                      {...makePrefetchTriggerProps(
                        !isModified
                          ? (intent) => orbitActions.prefetchWorkspaceFile(file.path, { hostId, cwd, intent })
                          : null,
                      )}
                      onClick={() => {
                        cancelHoverPrefetch();
                        if (isModified) {
                          orbitActions.openReviewTab({
                            path: file.path,
                            scope: toolSummary.reviewScope,
                          });
                        } else {
                          orbitActions.openFileInSidePanel(file.path, { hostId, cwd });
                        }
                      }}
                      leading={
                        <span
                          className={cn(
                            "size-[6px] rounded-full",
                            file.action === "created"
                              ? "bg-signal-success"
                              : file.action === "edited"
                                ? "bg-signal-info"
                                : "bg-ink-muted/60",
                          )}
                        />
                      }
                      trailing={
                        file.additions > 0 || file.deletions > 0 ? (
                          <DiffStat
                            size="xs"
                            additions={file.additions}
                            deletions={file.deletions}
                          />
                        ) : undefined
                      }
                    >
                      <span className="flex min-w-0 items-baseline gap-1.5">
                        <span className="min-w-0 truncate font-mono text-[13px]">{basename}</span>
                        {dirHint && (
                          <span className="text-ink-faint max-w-[44%] shrink-0 truncate font-mono text-[11px] font-normal">
                            {dirHint}
                          </span>
                        )}
                      </span>
                    </ListRow>
                  );
                })}
              </div>
            </OverviewSection>
          )}
        </StageRailScrollBody>
      )}
    </>
  );
});

interface StageOverviewPanelProps {
  canDock: boolean;
  hostId: string;
  agentId: string;
  cwd: string;
  insights: SessionInsightsView;
  sessionTurnDiffs: readonly DiffFileView[];
  currentAgent: AgentCardView | null;
  stageContainerRef?: RefObject<HTMLDivElement | null>;
}

function areStageOverviewPanelPropsEqual(
  prev: StageOverviewPanelProps,
  next: StageOverviewPanelProps,
): boolean {
  return (
    prev.canDock === next.canDock &&
    prev.hostId === next.hostId &&
    prev.agentId === next.agentId &&
    prev.cwd === next.cwd &&
    prev.insights === next.insights &&
    prev.sessionTurnDiffs === next.sessionTurnDiffs &&
    prev.stageContainerRef === next.stageContainerRef &&
    (prev.currentAgent?.workspace_id ?? null) === (next.currentAgent?.workspace_id ?? null) &&
    (prev.currentAgent?.parent_agent_id ?? null) === (next.currentAgent?.parent_agent_id ?? null) &&
    isAgentBackgroundWaiting(prev.currentAgent) === isAgentBackgroundWaiting(next.currentAgent) &&
    isAgentForegroundRunning(prev.currentAgent) === isAgentForegroundRunning(next.currentAgent)
  );
}

/**
 * Antigravity-inspired 304px Session Overview HUD:
 * - Spacious stage (`canDock = true`): docks cleanly at top-right (left of scrollbar).
 * - Compact/split stage (`canDock = false`): opens on demand via TopBar Overview toggle (`⌘⌥O`),
 *   while TopBar relays living Subagent avatars whenever Overview is hidden.
 */
export const StageOverviewPanel = memo(function StageOverviewPanel({
  canDock,
  hostId,
  agentId,
  cwd,
  insights,
  sessionTurnDiffs,
  currentAgent,
  stageContainerRef,
}: StageOverviewPanelProps) {
  const { t } = useI18n();
  const overviewAriaLabel = t("overview.ariaLabel");

  const agentWorkspaceId = currentAgent?.workspace_id ?? null;
  const agentParentId = currentAgent?.parent_agent_id ?? null;
  const agentBackgroundWaiting = isAgentBackgroundWaiting(currentAgent);
  const agentForegroundRunning = isAgentForegroundRunning(currentAgent);

  const bodyNode = useMemo(
    () => (
      <StageOverviewBody
        hostId={hostId}
        agentId={agentId}
        cwd={cwd}
        insights={insights}
        sessionTurnDiffs={sessionTurnDiffs}
        agentWorkspaceId={agentWorkspaceId}
        agentParentId={agentParentId}
        agentBackgroundWaiting={agentBackgroundWaiting}
        agentForegroundRunning={agentForegroundRunning}
      />
    ),
    [
      hostId,
      agentId,
      cwd,
      insights,
      sessionTurnDiffs,
      agentWorkspaceId,
      agentParentId,
      agentBackgroundWaiting,
      agentForegroundRunning,
    ],
  );

  return (
    <StageRailShell
      canDock={canDock}
      ariaLabel={overviewAriaLabel}
      stageContainerRef={stageContainerRef}
    >
      {bodyNode}
    </StageRailShell>
  );
}, areStageOverviewPanelPropsEqual);
