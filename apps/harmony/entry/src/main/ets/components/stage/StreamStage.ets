import { FrameCallback, curves } from '@kit.ArkUI';
import {
  HostCardDto,
  LaunchpadProjectDto,
  basenameOfPath,
  cwdPathsEquivalent,
  formatCompactTopBarConnectionLabel,
  isHostConnectionOnline,
  isSubagentActiveStatus
} from '../../model/OrbitTypes';
import {
  OrbitStageRow,
  computeOlderPrefetchThresholdRows
} from '../../model/viewmodels/OrbitStageRows';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonSubhead,
  orbitCompactMenu,
  orbitInputMono,
  orbitMenuCustomItem,
  orbitMenuHeaderItem,
  orbitSurface,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import {
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitMenuSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource,
  resolveHostStatusColor,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from './StageFoldLogic';
import {
  StageAgentMessageRow,
  StageMarkdownCodeRow,
  StageMarkdownMediaRow,
  StageMarkdownPlainRow,
  StageMarkdownRichRow,
  StageMarkdownTableRow,
  StageNoticeDividerRow,
  StagePromptRow,
  StageStepGroupRow,
  StageTurnMetaRow
} from './StageRowViews';

class OlderAnchorFrameCallback extends FrameCallback {
  private readonly runner: () => void;

  constructor(runner: () => void) {
    super();
    this.runner = runner;
  }

  onFrame(_frameTimeInNano: number): void {
    this.runner();
  }
}

interface StageActivityWaveSummary {
  hasContent: boolean;
  isWarning: boolean;
  openSubagents: boolean;
  label: ResourceStr;
}

@ComponentV2
export struct StreamStage {
  @Param bottomDockInsetVp: number = 0;

  @Local private showJumpToLatestBtn: boolean = false;
  @Local private showLoadOlderBar: boolean = false;
  @Local manualPairUri: string = '';
  @Local private waveShimmerOpacity: number = 0.95;
  @Local private waveShimmerRunning: boolean = false;

  // Non-reactive scroll tracking fields — updated in scroll callbacks without triggering `build()`!
  private firstVisibleIndex: number = 0;
  private lastVisibleIndex: number = 0;
  private atBottomEdge: boolean = true;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private listScroller: Scroller = new Scroller();
  private isAutoAnchoringResize: boolean = false;
  private pendingOlderHostId: string = '';
  private pendingOlderAgentId: string = '';
  private pendingOlderAnchorKey: string = '';
  private pendingOlderAnchorRowIdx: number = -1;
  private pendingOlderPrevFirstKey: string = '';
  private pendingOlderPrevRowCount: number = 0;
  private pendingOlderPrevOldestSeq: number = 0;
  private pendingOlderOffsetY: number = 0;
  private pendingOlderDriftY: number = 0;
  private pendingOlderRestoreActive: boolean = false;
  private pendingOlderGen: number = 0;
  private consecutiveNoProgressOlderLoads: number = 0;
  private olderLoadArmedByUserDrag: boolean = false;
  private isUserDraggingList: boolean = false;
  private initialBottomScrollPending: boolean = true;
  private initialBottomTimerId: number = -1;
  private resizeTimerId: number = -1;

  aboutToAppear(): void {
    this.syncWaveShimmer();
    this.syncActiveTurnKeyToSession();
  }

  aboutToDisappear(): void {
    this.waveShimmerRunning = false;
    this.clearPendingOlderAnchor();
    if (this.initialBottomTimerId !== -1) {
      clearTimeout(this.initialBottomTimerId);
      this.initialBottomTimerId = -1;
    }
    if (this.resizeTimerId !== -1) {
      clearTimeout(this.resizeTimerId);
      this.resizeTimerId = -1;
    }
  }

  @Computed
  get activeSessionListKey(): string {
    return `${this.fleetStore.selectedHostId}::${this.store.selectedAgentId}`;
  }

  @Computed
  get activeSessionListKeys(): string[] {
    return [this.activeSessionListKey];
  }

  @Computed
  get isGeneratingActive(): boolean {
    const _rev = this.stageStore.activeRevision + this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    return this.store.isActiveAgentForegroundRunning();
  }

  @Computed
  get canForkWorktreeSession(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0 || this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0) {
      return false;
    }
    return this.store.canForkCurrentSessionInWorktree();
  }

  private syncJumpToLatestVisibility(): void {
    const rowCount = this.store.stageRows.length;
    const nextShow = rowCount > 0 && (
      this.lastVisibleIndex < this.lastRealRowListIndex() || !this.atBottomEdge
    );
    if (this.showJumpToLatestBtn !== nextShow) {
      this.showJumpToLatestBtn = nextShow;
    }
  }

  private syncLoadOlderBarVisibility(): void {
    const hasOlder = this.store.stageHasOlderHistory && this.store.stageRows.length > 0;
    if (!hasOlder) {
      if (this.showLoadOlderBar) {
        this.showLoadOlderBar = false;
      }
      return;
    }
    if (this.store.stageLoadingOlder) {
      if (!this.showLoadOlderBar) {
        this.showLoadOlderBar = true;
      }
      return;
    }
    if (this.pendingOlderRestoreActive || this.firstVisibleIndex > 0) {
      if (this.showLoadOlderBar) {
        this.showLoadOlderBar = false;
      }
      return;
    }
    let atTop = false;
    try {
      const rect0 = this.listScroller.getItemRect(0);
      if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
        atTop = rect0.y >= 12;
      } else {
        const off = this.listScroller.currentOffset();
        atTop = off !== undefined && Number.isFinite(off.yOffset) && off.yOffset <= 12;
      }
    } catch (_err) {
      atTop = true;
    }
    if (this.showLoadOlderBar !== atTop) {
      this.showLoadOlderBar = atTop;
    }
  }

  @Computed
  get activityWaveSummary(): StageActivityWaveSummary {
    const _rev =
      this.stageStore.activeRevision +
      this.store.panelDataRevision +
      this.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length +
      this.store.stageSubagents.length +
      this.store.conditionalTimers.length +
      this.store.goalRuns.length;
    if (_rev < 0 || this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0) {
      return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
    }
    let awaitingSubagents = 0;
    let runningSubagents = 0;
    const subs = this.store.getScopedSubagentsForSession(
      this.store.selectedHostId,
      this.store.selectedAgentId
    );
    for (let i = 0; i < subs.length; i++) {
      const st = subs[i].status.toLowerCase();
      if (st === 'awaiting_permission') {
        awaitingSubagents += 1;
      } else if (isSubagentActiveStatus(st)) {
        runningSubagents += 1;
      }
    }
    // Desktop foreground suppression rule: awaiting-permission subagents ALWAYS surface immediately;
    // all other background activity suppresses while the foreground turn is actively running.
    if (awaitingSubagents > 0) {
      return {
        hasContent: true,
        isWarning: true,
        openSubagents: true,
        label: $r('app.string.stage_activity_awaiting_subagents', awaitingSubagents)
      };
    }
    if (this.isGeneratingActive) {
      return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
    }
    if (runningSubagents > 0) {
      return {
        hasContent: true,
        isWarning: false,
        openSubagents: true,
        label: $r('app.string.stage_activity_running_subagents', runningSubagents)
      };
    }
    let armedTimers = 0;
    const timers = this.store.conditionalTimers;
    for (let i = 0; i < timers.length; i++) {
      if (
        timers[i].agent_id === this.store.selectedAgentId &&
        timers[i].state.toLowerCase() === 'armed'
      ) {
        armedTimers += 1;
      }
    }
    if (armedTimers > 0) {
      return {
        hasContent: true,
        isWarning: false,
        openSubagents: false,
        label: $r('app.string.stage_activity_timers', armedTimers)
      };
    }
    const goals = this.store.goalRuns;
    for (let i = 0; i < goals.length; i++) {
      const g = goals[i];
      if (
        g.agent_id === this.store.selectedAgentId &&
        (g.status === 'running' || g.status === 'active')
      ) {
        return {
          hasContent: true,
          isWarning: false,
          openSubagents: false,
          label: $r('app.string.stage_activity_goal')
        };
      }
    }
    return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
  }

  @Monitor('activityWaveSummary', 'shellStore.reducedMotion')
  onWaveShimmerChanged(_mon: IMonitor): void {
    this.syncWaveShimmer();
  }

  private syncWaveShimmer(): void {
    const shouldShimmer =
      this.activityWaveSummary.hasContent &&
      !this.activityWaveSummary.isWarning &&
      !this.shellStore.reducedMotion;
    if (!shouldShimmer) {
      this.waveShimmerRunning = false;
      this.waveShimmerOpacity = 0.95;
    }
  }

  @Computed
  get activeHostCard(): HostCardDto | null {
    const resolved = resolveSelectedHost(this.store);
    if (resolved !== null) {
      return resolved;
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0] : null;
  }

  @Computed
  get launchpadProjects(): LaunchpadProjectDto[] {
    return this.store.launchpadProjects();
  }

  @Computed
  get activeProjectLabel(): string {
    const projects = this.launchpadProjects;
    for (let i = 0; i < projects.length; i++) {
      if (cwdPathsEquivalent(projects[i].path, this.store.activeCwd)) {
        return projects[i].name;
      }
    }
    if (this.store.activeCwd.trim().length > 0 && this.store.activeCwd !== '~') {
      return basenameOfPath(this.store.activeCwd);
    }
    const host = this.activeHostCard;
    if (host !== null && host.display_name.trim().length > 0) {
      return host.display_name.trim();
    }
    return 'Orbit';
  }

  private olderPrefetchThresholdRows(): number {
    // Prefetch ~1 screen of flattened rows ahead of the top edge so history loads cleanly
    // just before reaching the top without triggering 3–4 screens early.
    return computeOlderPrefetchThresholdRows(this.firstVisibleIndex, this.lastVisibleIndex);
  }

  private lastRealRowListIndex(): number {
    // `LazyForEach` over `stageRowsDataSource` starts directly at List index 0 (no static header ListItem).
    return Math.max(0, this.store.stageRows.length - 1);
  }

  private lastListItemIndex(): number {
    // Trailing ActivityWave + resting bottom cushion ListItem sits directly after all stage rows.
    return this.store.stageRows.length;
  }

  private effectiveFooterSpacerHeightVp(): number {
    // Reserve full floating bottom dock height (OmniComposer + optional Plan/Goal/Decision cards)
    // plus generous 24vp breathing room so the final lines and Copy/Fork/Timestamp footer are
    // never buried behind the composer at rest (BUG-004).
    if (this.bottomDockInsetVp > 0) {
      return Math.max(
        132,
        this.bottomDockInsetVp + OrbitTokens.SPACE_XL
      );
    }
    return OrbitTokens.SPACE_SECTION;
  }

  private scrollToBottomSafely(animated: boolean = false): void {
    const totalRows = this.store.stageRows.length;
    if (totalRows === 0) {
      return;
    }
    const lastIdx = this.lastListItemIndex();
    this.atBottomEdge = true;
    this.lastVisibleIndex = lastIdx;
    this.syncJumpToLatestVisibility();
    try {
      this.listScroller.scrollToIndex(lastIdx, animated, ScrollAlign.END);
    } catch (_err) {
      // Fallback handled by scrollEdge below.
    }
    if (!animated) {
      const expectedKey = this.activeSessionListKey;
      const snapToEdge = (): void => {
        if (
          this.activeSessionListKey !== expectedKey ||
          this.hasUserScrolledUp ||
          !this.atBottomEdge ||
          this.store.stageRows.length === 0
        ) {
          return;
        }
        try {
          this.listScroller.scrollEdge(Edge.Bottom);
        } catch (_err) {
          // Ignore if scroller detached during unmount.
        }
        this.lastVisibleIndex = this.lastListItemIndex();
        this.atBottomEdge = true;
        this.syncJumpToLatestVisibility();
      };
      try {
        this.getUIContext().postFrameCallback(new OlderAnchorFrameCallback(snapToEdge));
      } catch (_err) {
        snapToEdge();
      }
    }
  }

  private scheduleInitialScrollToBottom(): void {
    if (this.initialBottomTimerId !== -1) {
      clearTimeout(this.initialBottomTimerId);
      this.initialBottomTimerId = -1;
    }
    if (this.hasUserScrolledUp || this.store.stageRows.length === 0) {
      return;
    }
    this.initialBottomScrollPending = false;
    this.scrollToBottomSafely(false);
    const expectedKey = this.activeSessionListKey;
    this.initialBottomTimerId = setTimeout(() => {
      this.initialBottomTimerId = -1;
      if (
        this.activeSessionListKey === expectedKey &&
        !this.hasUserScrolledUp &&
        this.atBottomEdge &&
        this.store.stageRows.length > 0
      ) {
        this.scrollToBottomSafely(false);
      }
    }, 90);
  }

  private bottomFeatherHeightVp(): number {
    return this.bottomDockInsetVp > 0 ? this.bottomDockInsetVp + OrbitTokens.SPACE_XL : 0;
  }

  private bottomFeatherColors(): Array<[ResourceColor, number]> {
    const totalH = this.bottomFeatherHeightVp();
    const dockTopStop = totalH > 0 ? Math.min(0.45, OrbitTokens.SPACE_XL / totalH) : 0.2;
    const midCardStop = totalH > 0 ? Math.min(0.82, (OrbitTokens.SPACE_XL + 36) / totalH) : 0.65;
    if (this.store.palette.isDark) {
      // Exact `--surface-base` dark RGB (#17181E) across all alpha stops (zero muddy grey banding)
      return [
        ['#0017181E', 0.0],
        ['#8C17181E', dockTopStop],
        ['#EB17181E', midCardStop],
        ['#FF17181E', 1.0]
      ];
    }
    // Exact `--surface-base` light RGB (#FCFCFE) across all alpha stops (seamless with canvas)
    return [
      ['#00FCFCFE', 0.0],
      ['#8CFCFCFE', dockTopStop],
      ['#EBFCFCFE', midCardStop],
      ['#FFFCFCFE', 1.0]
    ];
  }

  @Monitor('bottomDockInsetVp')
  onBottomDockInsetChanged(_mon: IMonitor): void {
    if (this.atBottomEdge && this.store.stageRows.length > 0 && !this.isApplyingOlderAnchor) {
      if (this.isAutoAnchoringResize) {
        return;
      }
      this.isAutoAnchoringResize = true;
      this.scrollToBottomSafely(false);
      if (this.resizeTimerId !== -1) {
        clearTimeout(this.resizeTimerId);
      }
      this.resizeTimerId = setTimeout(() => {
        if (this.atBottomEdge && !this.hasUserScrolledUp && this.store.stageRows.length > 0) {
          this.scrollToBottomSafely(false);
        }
        this.isAutoAnchoringResize = false;
        this.resizeTimerId = -1;
      }, 60);
    }
  }

  @Computed
  get resolvedActiveTurnKey(): string {
    const _rev = this.stageStore.activeRevision + this.fleetStore.hostDetailRevision;
    if (_rev < 0 || this.store.isNewSessionDraft) {
      return '';
    }
    const turns = this.store.stageTurns;
    if (turns.length === 0) {
      return '';
    }
    const lastTurn = turns[turns.length - 1];
    const session = this.stageStore.activeSession;
    const agent = this.store.currentAgent ?? (session !== null ? session.agent : null);
    let agentInput: ActiveTurnAgentStatusInput | null = null;
    if (agent !== null) {
      agentInput = {
        isRunning: agent.is_running,
        statusState: agent.status.state,
        statusLabel: agent.status_label,
        hasBackgroundTasks: agent.has_background_tasks,
        isAwaitingPermission: agent.is_awaiting_permission,
        hasPendingPermissions: session !== null && session.pendingPermissions.length > 0,
        hasPendingQuestions: session !== null && session.pendingQuestions.length > 0
      };
    }
    return resolveActiveTurnKeyFromState(
      lastTurn.turnKey,
      agentInput,
      lastTurn.hasActiveItem,
      hasStreamingAssistantMessage(lastTurn)
    );
  }

  @Monitor('resolvedActiveTurnKey')
  onResolvedActiveTurnKeyChanged(_mon: IMonitor): void {
    this.syncActiveTurnKeyToSession();
  }

  private syncActiveTurnKeyToSession(): void {
    const session = this.stageStore.activeSession;
    if (session !== null) {
      session.updateActiveTurnKeyFromAgent(this.resolvedActiveTurnKey, !this.isDraftSession());
    }
  }

  private isApplyingOlderAnchor: boolean = false;
  private hasUserScrolledUp: boolean = false;
  private lastOlderTriggerAtMs: number = 0;
  private lastKnownRowCount: number = 0;

  private clearPendingOlderAnchor(): void {
    this.pendingOlderGen += 1;
    this.pendingOlderHostId = '';
    this.pendingOlderAgentId = '';
    this.pendingOlderAnchorKey = '';
    this.pendingOlderAnchorRowIdx = -1;
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderPrevRowCount = 0;
    this.pendingOlderPrevOldestSeq = 0;
    this.pendingOlderOffsetY = 0;
    this.pendingOlderDriftY = 0;
    this.pendingOlderRestoreActive = false;
  }

  private pickBestVisibleAnchorRowIndex(rows: OrbitStageRow[]): number {
    const startIdx = Math.max(0, Math.min(this.firstVisibleIndex, rows.length - 1));
    const endIdx = Math.max(startIdx, Math.min(this.lastVisibleIndex, rows.length - 1));
    let fallbackStableIdx = -1;
    // Prefer the first fully on-screen (`rect.y >= 0`) stable row so upward flings carry it
    // deeper into the viewport rather than clipping it off the top edge (`curH === 0`).
    for (let i = startIdx; i <= endIdx; i++) {
      if (rows[i].rowKey.startsWith('turn-init-')) {
        continue;
      }
      if (fallbackStableIdx < 0) {
        fallbackStableIdx = i;
      }
      try {
        const r = this.listScroller.getItemRect(i);
        if (r !== undefined && Number.isFinite(r.y) && r.height > 0 && r.y >= 0) {
          return i;
        }
      } catch (_err) {
        // Continue scanning visible rows.
      }
    }
    return fallbackStableIdx >= 0 ? fallbackStableIdx : startIdx;
  }

  private captureFirstVisibleAnchor(): void {
    const rows = this.store.stageRows;
    if (rows.length === 0) {
      this.clearPendingOlderAnchor();
      return;
    }
    const safeRowIdx = this.pickBestVisibleAnchorRowIndex(rows);
    this.pendingOlderGen += 1;
    this.pendingOlderHostId = this.store.selectedHostId;
    this.pendingOlderAgentId = this.store.selectedAgentId;
    this.pendingOlderAnchorKey = rows[safeRowIdx].rowKey;
    this.pendingOlderAnchorRowIdx = safeRowIdx;
    this.pendingOlderPrevFirstKey = rows[0].rowKey;
    this.pendingOlderPrevRowCount = rows.length;
    this.pendingOlderPrevOldestSeq = this.store.stageOldestLoadedSeq;
    this.pendingOlderDriftY = 0;
    this.pendingOlderRestoreActive = false;
    let offsetY = this.store.stageHasOlderHistory && safeRowIdx === 0 ? OrbitTokens.HIT_MIN : 0;
    try {
      const rect = this.listScroller.getItemRect(safeRowIdx);
      if (rect !== undefined && Number.isFinite(rect.y) && rect.height > 0) {
        offsetY = rect.y;
      }
    } catch (_err) {
      // Keep fallback offsetY.
    }
    this.pendingOlderOffsetY = offsetY;
  }

  private refreshPendingOlderAnchorWhileLoading(): void {
    if (
      !this.store.stageLoadingOlder ||
      this.isApplyingOlderAnchor ||
      this.pendingOlderRestoreActive ||
      this.pendingOlderAnchorKey.length === 0 ||
      this.pendingOlderHostId !== this.store.selectedHostId ||
      this.pendingOlderAgentId !== this.store.selectedAgentId
    ) {
      return;
    }
    const rows = this.store.stageRows;
    if (rows.length === 0 || rows[0].rowKey !== this.pendingOlderPrevFirstKey) {
      // Head already changed — never overwrite anchor with newly prepended row 0.
      return;
    }
    const safeRowIdx = this.pickBestVisibleAnchorRowIndex(rows);
    this.pendingOlderAnchorKey = rows[safeRowIdx].rowKey;
    this.pendingOlderAnchorRowIdx = safeRowIdx;
    try {
      const rect = this.listScroller.getItemRect(safeRowIdx);
      if (rect !== undefined && Number.isFinite(rect.y) && rect.height > 0) {
        this.pendingOlderOffsetY = rect.y;
      }
    } catch (_err) {
      // Ignore transient rect errors while scrolling.
    }
  }

  private restoreCapturedOlderAnchor(forceApply: boolean): boolean {
    const anchorKey = this.pendingOlderAnchorKey;
    if (anchorKey.length === 0) {
      return false;
    }
    if (
      this.pendingOlderHostId !== this.store.selectedHostId ||
      this.pendingOlderAgentId !== this.store.selectedAgentId
    ) {
      this.clearPendingOlderAnchor();
      return false;
    }
    const rows = this.store.stageRows;
    if (rows.length === 0) {
      this.clearPendingOlderAnchor();
      return false;
    }
    let anchorRowIdx = -1;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].rowKey === anchorKey) {
        anchorRowIdx = i;
        break;
      }
    }
    const headChanged = rows[0].rowKey !== this.pendingOlderPrevFirstKey;
    const anchorShifted = anchorRowIdx >= 0 && anchorRowIdx !== this.pendingOlderAnchorRowIdx;
    const rowCountGrew = rows.length > this.pendingOlderPrevRowCount;
    const curOldestSeq = this.store.stageOldestLoadedSeq;
    const oldestSeqAdvanced =
      this.pendingOlderPrevOldestSeq > 0 &&
      curOldestSeq > 0 &&
      curOldestSeq < this.pendingOlderPrevOldestSeq;
    if (!forceApply && !headChanged && !anchorShifted && !rowCountGrew && !oldestSeqAdvanced) {
      return false;
    }

    // If an older history page merged exclusively into Turn 0's collapsed step group (advancing
    // `oldestLoadedSeq` without prepending visible rows) OR no rows shifted above a visible anchor
    // (`anchorRowIdx === pendingOlderAnchorRowIdx > 0`), leave the active scroll/fling untouched!
    if (
      (!forceApply && oldestSeqAdvanced && !headChanged && !anchorShifted && !rowCountGrew) ||
      (anchorRowIdx >= 0 && !anchorShifted && this.pendingOlderAnchorRowIdx > 0)
    ) {
      this.consecutiveNoProgressOlderLoads = 0;
      this.olderLoadArmedByUserDrag = false;
      this.clearPendingOlderAnchor();
      this.syncLoadOlderBarVisibility();
      return true;
    }

    const offsetY = this.pendingOlderOffsetY;
    const expectedHost = this.pendingOlderHostId;
    const expectedAgent = this.pendingOlderAgentId;
    const restoreGen = this.pendingOlderGen + 1;
    this.pendingOlderGen = restoreGen;
    this.pendingOlderHostId = '';
    this.pendingOlderAgentId = '';
    this.pendingOlderAnchorKey = '';
    this.pendingOlderAnchorRowIdx = -1;
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderPrevRowCount = 0;
    this.pendingOlderPrevOldestSeq = 0;
    this.pendingOlderOffsetY = 0;
    this.pendingOlderDriftY = 0;
    if (anchorRowIdx < 0) {
      this.pendingOlderRestoreActive = false;
      this.syncLoadOlderBarVisibility();
      return false;
    }
    this.pendingOlderRestoreActive = true;
    if (this.showLoadOlderBar) {
      this.showLoadOlderBar = false;
    }

    const findFreshIdx = (): number => {
      const liveRows = this.store.stageRows;
      for (let i = 0; i < liveRows.length; i++) {
        if (liveRows[i].rowKey === anchorKey) {
          return i;
        }
      }
      return -1;
    };

    const finishRestore = (): void => {
      if (this.pendingOlderGen === restoreGen) {
        this.pendingOlderRestoreActive = false;
        this.pendingOlderDriftY = 0;
        this.syncJumpToLatestVisibility();
        this.syncLoadOlderBarVisibility();
      }
    };

    const runPostLayoutVerify = (attempt: number): void => {
      if (
        this.pendingOlderGen !== restoreGen ||
        this.store.selectedHostId !== expectedHost ||
        this.store.selectedAgentId !== expectedAgent
      ) {
        finishRestore();
        return;
      }
      const freshListIdx = findFreshIdx();
      if (freshListIdx < 0) {
        finishRestore();
        return;
      }
      const targetY = offsetY - this.pendingOlderDriftY;
      let postY = Number.NaN;
      let postH = 0;
      try {
        const postRect = this.listScroller.getItemRect(freshListIdx);
        if (
          postRect !== undefined &&
          Number.isFinite(postRect.y) &&
          Number.isFinite(postRect.height)
        ) {
          postY = postRect.y;
          postH = postRect.height;
        }
      } catch (_err) {
        postY = Number.NaN;
      }
      if (postH <= 0 || !Number.isFinite(postY)) {
        if (attempt < 2) {
          this.isApplyingOlderAnchor = true;
          try {
            this.listScroller.scrollToIndex(freshListIdx, false, ScrollAlign.START);
          } catch (_err) {
            // Ignore detached scroller.
          } finally {
            this.isApplyingOlderAnchor = false;
          }
          try {
            this.getUIContext().postFrameCallback(
              new OlderAnchorFrameCallback((): void => {
                runPostLayoutVerify(attempt + 1);
              })
            );
            return;
          } catch (_err) {
            // Fall through to finishRestore.
          }
        }
        finishRestore();
        return;
      }
      const errY = postY - targetY;
      if (Math.abs(errY) > 1.5) {
        this.isApplyingOlderAnchor = true;
        try {
          // Sign-proof pixel-exact adjustment: newItemY = postY - dy == targetY => dy = postY - targetY.
          this.listScroller.scrollBy(0, errY);
        } catch (_err) {
          // Ignore detached scroller.
        } finally {
          this.isApplyingOlderAnchor = false;
        }
      }
      finishRestore();
    };

    const applyScroll = (): void => {
      if (
        this.pendingOlderGen !== restoreGen ||
        this.store.selectedHostId !== expectedHost ||
        this.store.selectedAgentId !== expectedAgent
      ) {
        finishRestore();
        return;
      }
      const freshListIdx = findFreshIdx();
      if (freshListIdx < 0) {
        finishRestore();
        return;
      }
      const targetY = offsetY - this.pendingOlderDriftY;
      let curAnchorY = Number.NaN;
      let curAnchorH = 0;
      try {
        const curRect = this.listScroller.getItemRect(freshListIdx);
        if (
          curRect !== undefined &&
          Number.isFinite(curRect.y) &&
          Number.isFinite(curRect.height)
        ) {
          curAnchorY = curRect.y;
          curAnchorH = curRect.height;
        }
      } catch (_err) {
        curAnchorY = Number.NaN;
      }
      this.consecutiveNoProgressOlderLoads = 0;
      // Strictly stay disarmed after restoring anchor so resting at offset 0 NEVER chains
      // another page automatically without a fresh user upward drag gesture (BUG-002).
      this.olderLoadArmedByUserDrag = false;

      if (curAnchorH > 0 && Number.isFinite(curAnchorY) && Math.abs(curAnchorY - targetY) <= 4.0) {
        finishRestore();
        return;
      }

      this.isApplyingOlderAnchor = true;
      try {
        if (curAnchorH > 0 && Number.isFinite(curAnchorY)) {
          // Anchor item is already visible on screen — exact single-frame pixel correction!
          this.listScroller.scrollBy(0, curAnchorY - targetY);
        } else {
          // Anchor item was pushed offscreen — bring it to viewport start, then fine-tune in Stage 2.
          this.listScroller.scrollToIndex(freshListIdx, false, ScrollAlign.START);
        }
      } catch (_err) {
        // Ignore detached scroller.
      } finally {
        this.isApplyingOlderAnchor = false;
      }
      try {
        this.getUIContext().postFrameCallback(
          new OlderAnchorFrameCallback((): void => {
            runPostLayoutVerify(1);
          })
        );
      } catch (_err) {
        finishRestore();
      }
    };
    try {
      this.getUIContext().postFrameCallback(new OlderAnchorFrameCallback(applyScroll));
    } catch (_err) {
      applyScroll();
    }
    return true;
  }

  private triggerLoadOlderPreservingAnchor(manualTap: boolean = false): void {
    if (
      !this.store.stageHasOlderHistory ||
      this.store.stageLoadingOlder ||
      this.pendingOlderRestoreActive ||
      this.store.stageRows.length === 0
    ) {
      return;
    }
    if (!manualTap) {
      if (!this.olderLoadArmedByUserDrag || this.consecutiveNoProgressOlderLoads >= 2) {
        return;
      }
    } else {
      this.consecutiveNoProgressOlderLoads = 0;
      this.hasUserScrolledUp = true;
      this.atBottomEdge = false;
    }
    const nowMs = Date.now();
    if (!manualTap && nowMs - this.lastOlderTriggerAtMs < 400) {
      return;
    }
    // Disarm immediately so each user upward drag triggers AT MOST ONE page load (BUG-002).
    this.olderLoadArmedByUserDrag = false;
    this.lastOlderTriggerAtMs = nowMs;
    this.captureFirstVisibleAnchor();
    const capturedGen = this.pendingOlderGen;
    void this.runLoadOlderPreservingAnchorAsync(capturedGen);
  }

  private async runLoadOlderPreservingAnchorAsync(capturedGen: number): Promise<void> {
    const inserted = await this.store.loadOlderHistoryAsync();
    if (inserted > 0) {
      this.consecutiveNoProgressOlderLoads = 0;
      if (this.pendingOlderGen === capturedGen && this.pendingOlderAnchorKey.length > 0) {
        this.restoreCapturedOlderAnchor(true);
      }
    } else if (
      !this.store.stageLoadingOlder &&
      !this.pendingOlderRestoreActive &&
      this.pendingOlderGen === capturedGen &&
      this.pendingOlderAnchorKey.length > 0
    ) {
      // Only treat as no-progress if `onStageUpdated` did NOT already consume this anchor
      // while `loadOlderAgentTimelineAsync` was resolving (prevents killing an active restore!).
      this.consecutiveNoProgressOlderLoads += 1;
      this.clearPendingOlderAnchor();
      this.syncLoadOlderBarVisibility();
    }
  }

  private maybeAutoLoadOlder(firstListIdx: number): void {
    if (
      !this.olderLoadArmedByUserDrag ||
      !this.store.stageHasOlderHistory ||
      this.store.stageLoadingOlder ||
      this.isApplyingOlderAnchor ||
      this.pendingOlderRestoreActive ||
      this.isAutoAnchoringResize ||
      this.consecutiveNoProgressOlderLoads >= 2 ||
      this.store.stageRows.length === 0
    ) {
      return;
    }
    if (!this.hasUserScrolledUp && this.atBottomEdge) {
      return;
    }
    const firstRowIdx = Math.max(0, firstListIdx);
    const triggerThreshold = this.olderPrefetchThresholdRows();
    if (firstRowIdx <= triggerThreshold) {
      this.triggerLoadOlderPreservingAnchor(false);
    }
  }

  @Monitor('stageStore.activeRevision', 'stageStore.activeCommitRevision')
  onStageUpdated(_mon: IMonitor): void {
    if (this.pendingOlderAnchorKey.length > 0 && !this.store.stageLoadingOlder) {
      if (this.restoreCapturedOlderAnchor(false)) {
        this.lastKnownRowCount = this.store.stageRows.length;
        this.syncJumpToLatestVisibility();
        return;
      }
    }
    const totalRows = this.store.stageRows.length;
    const wasEmpty = this.lastKnownRowCount === 0 && totalRows > 0;
    const rowsAppended = totalRows > this.lastKnownRowCount && !this.store.stageLoadingOlder;
    this.lastKnownRowCount = totalRows;
    if (wasEmpty && !this.hasUserScrolledUp) {
      this.scheduleInitialScrollToBottom();
      return;
    }
    if (
      this.atBottomEdge &&
      totalRows > 0 &&
      !this.store.stageLoadingOlder &&
      !this.pendingOlderRestoreActive
    ) {
      if (
        this.initialBottomScrollPending ||
        this.resolvedActiveTurnKey.length > 0 ||
        rowsAppended ||
        this.listScroller.isAtEnd()
      ) {
        this.initialBottomScrollPending = false;
        this.scrollToBottomSafely(false);
      } else {
        this.atBottomEdge = false;
      }
    }
    this.syncJumpToLatestVisibility();
    this.syncLoadOlderBarVisibility();
  }

  @Monitor('store.selectedAgentId', 'fleetStore.selectedHostId')
  onSelectedAgentChanged(_mon: IMonitor): void {
    this.clearPendingOlderAnchor();
    this.hasUserScrolledUp = false;
    this.olderLoadArmedByUserDrag = false;
    this.isUserDraggingList = false;
    this.showLoadOlderBar = false;
    this.initialBottomScrollPending = true;
    this.lastOlderTriggerAtMs = 0;
    this.consecutiveNoProgressOlderLoads = 0;
    this.lastKnownRowCount = this.store.stageRows.length;
    this.firstVisibleIndex = 0;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.atBottomEdge = true;
    this.syncJumpToLatestVisibility();
    if (this.store.stageRows.length > 0) {
      this.scheduleInitialScrollToBottom();
    }
  }

  @Monitor('store.decisionFocusRevision')
  onDecisionFocusRequested(_mon: IMonitor): void {
    this.clearPendingOlderAnchor();
    this.hasUserScrolledUp = false;
    this.olderLoadArmedByUserDrag = false;
    this.atBottomEdge = true;
    this.scrollToBottomSafely(false);
  }

  private isHostOnline(host: HostCardDto): boolean {
    return isHostConnectionOnline(host.connection_state);
  }

  private hostSubtitle(host: HostCardDto): string {
    const route = formatCompactTopBarConnectionLabel(host.connection_state, host.via_ssh_tunnel);
    if (host.last_ping_ms !== null && host.last_ping_ms !== undefined) {
      return `${route} · ${host.last_ping_ms}ms`;
    }
    return route;
  }

  private isDraftSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  private reconnectingPillTransition(): TransitionEffect {
    if (this.shellStore.reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .animation({ duration: 160, curve: Curve.EaseOut })
        .combine(
          TransitionEffect.translate({ y: -8 })
            .animation({ duration: 200, curve: curves.springMotion(0.32, 0.86) })
        ),
      TransitionEffect.OPACITY
        .animation({ duration: 130, curve: Curve.EaseIn })
        .combine(
          TransitionEffect.translate({ y: -6 })
            .animation({ duration: 140, curve: Curve.EaseIn })
        )
    );
  }

  /**
   * Floating neutral reconnecting pill overlaid above the conversation stream
   * (zero layout shift, zero red alert styling, single loading spinner + concise title).
   */
  @Builder
  private renderReconnectingPill(host: HostCardDto) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      OrbitSpinner({
        spinnerSize: 13,
        tone: 'muted'
      })
      Text($r('app.string.stage_reconnecting_banner'))
        .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .borderRadius(999)
    .attributeModifier(
      orbitSurface(
        this.store.palette.listCard,
        this.store.palette.borderDefault,
        OrbitTokens.HAIRLINE,
        this.store.palette.isDark
          ? { radius: 10, color: '#38000000', offsetX: 0, offsetY: 2 }
          : { radius: 8, color: '#1214161D', offsetX: 0, offsetY: 2 }
      )
    )
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.store.reconnectHost(host.host_id);
      this.store.triggerHaptic('selection');
    })
  }

  @Builder
  private renderPairHostWelcome() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      Blank()

      Column({ space: OrbitTokens.SPACE_SM }) {
        Text($r('app.string.stage_pair_first_host_title'))
          .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary, FontWeight.Bold))
        Text($r('app.string.stage_pair_first_host_body'))
          .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          .textAlign(TextAlign.Center)
      }
      .alignItems(HorizontalAlign.Center)
      .width('100%')

      Column({ space: OrbitTokens.SPACE_MD }) {
        Button($r('app.string.settings_scan_qr_code'))
          .attributeModifier(
            orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
          )
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .accessibilityText($r('app.string.settings_scan_qr_code'))
          .onClick(() => {
            this.store.scanQrAndPair(this.getUIContext().getHostContext());
          })

        Row({ space: OrbitTokens.SPACE_SM }) {
          TextInput({ placeholder: $r('app.string.stage_pair_uri_placeholder'), text: this.manualPairUri })
            .attributeModifier(
              orbitInputMono(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.code
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({
              width: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline
            })
            .layoutWeight(1)
            .accessibilityText($r('app.string.settings_pairing_uri_input_a11y'))
            .onChange((val: string) => {
              this.manualPairUri = val;
            })

          Button($r('app.string.settings_pair_host_submit'))
            .attributeModifier(
              orbitButtonSubhead(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .accessibilityText($r('app.string.settings_pair_host_submit'))
            .borderRadius(OrbitTokens.RADIUS_MD)
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              if (this.manualPairUri.trim().length > 0) {
                this.store.pairHost(this.manualPairUri.trim());
                this.manualPairUri = '';
              }
            })
        }
        .width('100%')

        Button($r('app.string.stage_discover_local_daemon'))
          .attributeModifier(orbitButtonSubhead(this.store.palette.fgSecondary, Color.Transparent))
          .height(OrbitTokens.HIT_MIN)
          .onClick(() => {
            this.store.discoverAndPairLocalDaemon();
          })
      }
      .constraintSize({ maxWidth: 460 })
      .width('100%')

      if (this.store.lastError.length > 0) {
        Text(this.store.lastError)
          .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
          .textAlign(TextAlign.Center)
      } else if (this.store.statusNote.length > 0) {
        Text(this.store.statusNote)
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          .textAlign(TextAlign.Center)
      }

      Blank()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_XL,
      right: OrbitTokens.SPACE_XL,
      bottom: OrbitTokens.SPACE_XL
    })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
    })
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = true): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderProjectPickerMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.sidebar_projects'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        ForEach(
          this.launchpadProjects,
          (proj: LaunchpadProjectDto) => {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_folder'),
                iconColor: this.store.palette.iconPrimary,
                label: proj.name,
                labelInfo: (proj.branch ?? '').length > 0 ? (proj.branch ?? undefined) : undefined,
                selected: cwdPathsEquivalent(proj.path, this.store.activeCwd)
              });
            })
              .attributeModifier(orbitMenuCustomItem(false))
              .onClick(() => {
                this.store.setActiveCwd(proj.path);
              })
          },
          (proj: LaunchpadProjectDto) => proj.id
        )
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_folder_plus'),
            iconColor: this.store.palette.accentPrimary,
            label: $r('app.string.stage_browse_directories'),
            labelColor: this.store.palette.accentPrimary
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.browseDirectory(
              this.store.activeCwd === '~' ? null : this.store.activeCwd
            );
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderHostPickerMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.briefing_hostsTitle'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        ForEach(
          this.store.hosts,
          (host: HostCardDto) => {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_circle_dot'),
                iconColor: resolveHostStatusColor(host, this.store),
                iconSize: OrbitTokens.MENU_END_ICON_SIZE,
                label: host.display_name,
                labelInfo: this.hostSubtitle(host),
                selected: host.host_id === this.store.selectedHostId
              });
            })
              .attributeModifier(orbitMenuCustomItem(false))
              .onClick(() => {
                if (this.isDraftSession()) {
                  this.store.startNewSessionDraft(undefined, host.host_id);
                } else {
                  this.store.selectHost(host.host_id);
                  this.store.triggerHapticPreset('selection');
                }
              })
          },
          (host: HostCardDto) => `stage_host_${host.host_id}`
        )
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderExecutionModeMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.stage_exec_env_header'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_laptop'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.common_local'),
            labelInfo: $r('app.string.stage_exec_env_local_hint'),
            selected: !this.store.draftUseWorktree
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setDraftUseWorktree(false);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_git_branch'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.handoff_capsule'),
            labelInfo: $r('app.string.stage_exec_env_worktree_hint'),
            selected: this.store.draftUseWorktree
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .onClick(() => {
            this.store.setDraftUseWorktree(true);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderNewSessionWelcome() {
    Column({ space: 0 }) {
      Blank()

      Text($r('app.string.stage_welcome_prompt'))
        .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary, FontWeight.Bold))
        .textAlign(TextAlign.Center)
        .maxLines(2)
        .width('100%')

      Flex({
        wrap: FlexWrap.Wrap,
        justifyContent: FlexAlign.Center,
        alignItems: ItemAlign.Center
      }) {
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_folder'),
              iconSize: 14,
              iconColor: this.store.palette.iconSecondary
            })
            Text(this.activeProjectLabel)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: 160 })
            OrbitIcon({
              icon: $r('app.media.ic_lucide_chevron_down'),
              iconSize: 12,
              iconColor: this.store.palette.fgMuted
            })
          }
          .alignItems(VerticalAlign.Center)
        }
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .margin(OrbitTokens.SPACE_XS)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.a11y_stage_project', this.activeProjectLabel))
        .bindMenu(this.renderProjectPickerMenu())

        if (this.store.hosts.length > 1 && this.activeHostCard !== null) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Row()
                .width(OrbitTokens.DOT_SIZE_LG)
                .height(OrbitTokens.DOT_SIZE_LG)
                .borderRadius(4)
                .backgroundColor(resolveHostStatusColor(this.activeHostCard, this.store))
              Text(this.activeHostCard.display_name)
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 140 })
              OrbitIcon({
                icon: $r('app.media.ic_lucide_chevron_down'),
                iconSize: 12,
                iconColor: this.store.palette.fgMuted
              })
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .margin(OrbitTokens.SPACE_XS)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.a11y_stage_host', this.activeHostCard.display_name))
          .bindMenu(this.renderHostPickerMenu())
        }

        if (this.isDraftSession()) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              OrbitIcon({
                icon: this.store.draftUseWorktree
                  ? $r('app.media.ic_lucide_git_branch')
                  : $r('app.media.ic_lucide_laptop'),
                iconSize: 14,
                iconColor: this.store.palette.iconSecondary
              })
              Text(
                this.store.draftUseWorktree
                  ? $r('app.string.handoff_capsule')
                  : $r('app.string.common_local')
              )
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                .maxLines(1)
              OrbitIcon({
                icon: $r('app.media.ic_lucide_chevron_down'),
                iconSize: 12,
                iconColor: this.store.palette.fgMuted
              })
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .margin(OrbitTokens.SPACE_XS)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText(
            this.store.draftUseWorktree
              ? $r('app.string.a11y_exec_env_worktree')
              : $r('app.string.a11y_exec_env_local')
          )
          .bindMenu(this.renderExecutionModeMenu())
        }
      }
      .width('100%')
      .margin({ top: OrbitTokens.SPACE_MD })

      if (this.activeHostCard !== null && !this.isHostOnline(this.activeHostCard)) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(resolveHostStatusColor(this.activeHostCard, this.store))
          Text(
            `${formatCompactTopBarConnectionLabel(
              this.activeHostCard.connection_state,
              this.activeHostCard.via_ssh_tunnel
            )} · ${this.activeHostCard.display_name}`
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      } else if (this.store.activeGitBranch().length > 0) {
        Row({ space: 4 }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_git_branch'),
            iconSize: 12,
            iconColor: this.store.palette.fgMuted
          })
          Text(
            this.store.draftUseWorktree
              ? $r('app.string.stage_worktree_from_branch', this.store.activeGitBranch())
              : this.store.activeGitBranch()
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      }

      if (this.store.lastError.length > 0) {
        Text(this.store.lastError)
          .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
          .textAlign(TextAlign.Center)
          .margin({ top: OrbitTokens.SPACE_MD })
      }

      Blank()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      bottom: this.bottomDockInsetVp + OrbitTokens.SPACE_XL
    })
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * Desktop-parity scroll-to-latest floating button (`stage-viewport-chrome.tsx:168-187`):
   * - Crisp 32vp circular surface (`--surface-raised` + hairline `--border-default` + subtle lift).
   * - Zero badge dot; during active streaming, a hairline orbital ring hugs the inside edge
   *   (`28vp` inside `32vp` = ~1.5vp concentric inset, matching Desktop `30px` SVG in `32px`).
   * - Full 48×48vp invisible touch response region for effortless mobile tapping without visual bloat.
   */
  @Builder
  private renderJumpToLatestButton(): void {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.isGeneratingActive) {
          OrbitSpinner({
            spinnerSize: 28,
            strokeWidth: 1.8,
            tone: 'muted',
            ringOpacity: 0.75
          })
            .transition(
              this.shellStore.reducedMotion
                ? TransitionEffect.IDENTITY
                : TransitionEffect.OPACITY.animation({ duration: 160, curve: Curve.EaseOut })
            )
        }

        OrbitIcon({
          icon: $r('app.media.ic_lucide_arrow_down'),
          iconSize: 16,
          iconColor: this.store.palette.fgMuted
        })
      }
      .width('100%')
      .height('100%')
    }
    .width(OrbitTokens.CONTROL_PILL_MD)
    .height(OrbitTokens.CONTROL_PILL_MD)
    .padding(0)
    .responseRegion({
      x: -OrbitTokens.SPACE_SM,
      y: -OrbitTokens.SPACE_SM,
      width: OrbitTokens.HIT_MIN,
      height: OrbitTokens.HIT_MIN
    })
    .attributeModifier(
      orbitSurface(
        this.store.palette.listCard,
        this.store.palette.borderDefault,
        OrbitTokens.HAIRLINE,
        this.store.palette.isDark
          ? { radius: 10, color: '#38000000', offsetX: 0, offsetY: 2 }
          : { radius: 8, color: '#1214161D', offsetX: 0, offsetY: 2 }
      )
    )
    .accessibilityText(
      this.isGeneratingActive
        ? $r('app.string.a11y_scroll_latest_streaming')
        : $r('app.string.a11y_scroll_latest_message')
    )
    .onClick(() => {
      this.clearPendingOlderAnchor();
      this.hasUserScrolledUp = false;
      this.olderLoadArmedByUserDrag = false;
      this.scrollToBottomSafely(false);
      this.store.triggerHaptic('selection');
    })
  }

  private jumpToLatestTransition(): TransitionEffect {
    if (this.shellStore.reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 12 }))
        .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
        .animation({ duration: 180, curve: curves.cubicBezierCurve(0.16, 1, 0.3, 1) }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 8 }))
        .combine(TransitionEffect.scale({ x: 0.95, y: 0.95 }))
        .animation({ duration: 130, curve: curves.cubicBezierCurve(0.2, 0, 0, 1) })
    );
  }

  @Builder
  private renderActivityWaveRow() {
    if (this.activityWaveSummary.hasContent) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Text(this.activityWaveSummary.label)
          .attributeModifier(
            orbitTextMeta(
              this.activityWaveSummary.isWarning
                ? this.store.palette.statusWarning
                : this.store.palette.fgMuted,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .opacity(
            !this.activityWaveSummary.isWarning && !this.shellStore.reducedMotion
              ? this.waveShimmerOpacity
              : 1.0
          )
          .animation(
            this.waveShimmerRunning && !this.shellStore.reducedMotion
              ? {
                  duration: 1800,
                  curve: Curve.EaseInOut,
                  iterations: -1,
                  playMode: PlayMode.Alternate
                }
              : { duration: 0, curve: Curve.Linear }
          )
          .onAppear(() => {
            if (!this.activityWaveSummary.isWarning && !this.shellStore.reducedMotion) {
              this.waveShimmerRunning = true;
              this.waveShimmerOpacity = 0.5;
            }
          })
          .onDisAppear(() => {
            this.waveShimmerRunning = false;
            this.waveShimmerOpacity = 0.95;
          })
      }
      .width('100%')
      .constraintSize({
        maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH,
        minHeight: OrbitTokens.CONTROL_PILL_SM
      })
      .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        if (this.activityWaveSummary.openSubagents) {
          this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
        } else {
          this.store.openAutomationsSheet();
        }
        this.store.triggerHapticPreset('selection');
      })
    }
  }

  build() {
    if (this.store.hosts.length === 0) {
      this.renderPairHostWelcome()
    } else if (this.store.stageRows.length === 0) {
      this.renderNewSessionWelcome()
    } else {
      Stack({ alignContent: Alignment.Bottom }) {
        Column({ space: 0 }) {
          // Key List per active session so switching sessions tears down the previous List and
          // every RenderNode cleanly, eliminating cross-session RSNode burn-in (BUG-001) and stale
          // scroll offsets (BUG-015). Use `LazyForEach` + `OrbitStageRowsDataSource` emitting exact
          // `DataOperationType.ADD` / `DELETE` operations so ArkUI C++ `ListLayoutAlgorithm`
          // `maintainVisibleContentPosition(true)` holds viewport & fling momentum natively in 0ms
          // when older history prepends above the viewport.
          ForEach(
            this.activeSessionListKeys,
            (_sessionListKey: string) => {
              List({
                space: 0,
                initialIndex: this.lastListItemIndex(),
                scroller: this.listScroller
              }) {
                LazyForEach(
                  this.store.stageRowsDataSource,
                  (row: OrbitStageRow) => {
                    ListItem() {
                      if (row.kind === 'user_prompt') {
                        StagePromptRow({ row: row })
                      } else if (row.kind === 'agent_msg') {
                        StageAgentMessageRow({ row: row })
                      } else if (row.kind === 'step_group') {
                        StageStepGroupRow({ row: row })
                      } else if (row.kind === 'md_rich') {
                        StageMarkdownRichRow({ row: row })
                      } else if (row.kind === 'md_code') {
                        StageMarkdownCodeRow({ row: row })
                      } else if (row.kind === 'md_table') {
                        StageMarkdownTableRow({ row: row })
                      } else if (row.kind === 'md_media') {
                        StageMarkdownMediaRow({ row: row })
                      } else if (row.kind === 'notice_divider') {
                        StageNoticeDividerRow({ row: row })
                      } else if (row.kind === 'turn_meta') {
                        StageTurnMetaRow({
                          row: row,
                          canForkWorktree: this.canForkWorktreeSession
                        })
                      } else {
                        StageMarkdownPlainRow({ row: row })
                      }
                    }
                    .backgroundColor(this.store.palette.canvas)
                  },
                  (r: OrbitStageRow): string => `${r.rowKey}#${r.kind}`
                )

                // Trailing ActivityWave + resting bottom cushion above docked Composer
                ListItem() {
                  Column({ space: 0 }) {
                    this.renderActivityWaveRow()
                    Column()
                      .width('100%')
                      .height(this.effectiveFooterSpacerHeightVp())
                      .hitTestBehavior(HitTestMode.None)
                  }
                  .width('100%')
                  .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                  .alignItems(HorizontalAlign.Center)
                }
              }
              .contentStartOffset(this.store.stageHasOlderHistory ? OrbitTokens.HIT_MIN : 0)
              .cachedCount(6)
              .maintainVisibleContentPosition(true)
              .width('100%')
              .height('100%')
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
              .onAppear(() => {
                this.scheduleInitialScrollToBottom();
                this.syncLoadOlderBarVisibility();
              })
              .onReachStart(() => {
                this.syncLoadOlderBarVisibility();
                if (
                  !this.isApplyingOlderAnchor &&
                  this.olderLoadArmedByUserDrag &&
                  this.hasUserScrolledUp
                ) {
                  this.triggerLoadOlderPreservingAnchor(false);
                }
              })
              .onWillScroll(
                (scrollOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
                  this.isUserDraggingList =
                    isUserInitiatedScrollSource(scrollSource) && scrollState === ScrollState.Scroll;
                  if (
                    this.pendingOlderRestoreActive &&
                    !this.isApplyingOlderAnchor &&
                    Math.abs(scrollOffset) > 0.1
                  ) {
                    this.pendingOlderDriftY += scrollOffset;
                  }
                  if (
                    isUserInitiatedScrollSource(scrollSource) &&
                    Math.abs(scrollOffset) > 1
                  ) {
                    if (
                      !this.isApplyingOlderAnchor &&
                      !this.store.stageLoadingOlder &&
                      !this.pendingOlderRestoreActive
                    ) {
                      this.clearPendingOlderAnchor();
                    }
                    if (scrollOffset > 4 && scrollState === ScrollState.Scroll) {
                      // Only reset no-progress circuit breaker when the user explicitly scrolls back down
                      this.consecutiveNoProgressOlderLoads = 0;
                    }
                    if (scrollOffset < -2) {
                      this.hasUserScrolledUp = true;
                      this.atBottomEdge = false;
                      // Arm older-history load ONLY during an active user upward drag (never idle / spring settle).
                      if (scrollState === ScrollState.Scroll) {
                        this.olderLoadArmedByUserDrag = true;
                        this.maybeAutoLoadOlder(this.firstVisibleIndex);
                      }
                    }
                    if (this.store.keyboardHeightVp > 0) {
                      dismissHarmonyKeyboard(this.getUIContext());
                    }
                  }
                }
              )
              .onDidScroll((_scrollOffset: number, _scrollState: ScrollState): void => {
                if (this.store.stageLoadingOlder) {
                  this.refreshPendingOlderAnchorWhileLoading();
                }
                if (this.firstVisibleIndex === 0 || this.showLoadOlderBar) {
                  this.syncLoadOlderBarVisibility();
                }
              })
              .onScrollStop(() => {
                this.isUserDraggingList = false;
                if (
                  this.olderLoadArmedByUserDrag &&
                  this.hasUserScrolledUp &&
                  this.store.stageHasOlderHistory &&
                  !this.store.stageLoadingOlder &&
                  !this.pendingOlderRestoreActive &&
                  this.consecutiveNoProgressOlderLoads < 2
                ) {
                  this.maybeAutoLoadOlder(this.firstVisibleIndex);
                }
                // Always disarm once scroll settles so resting at offset 0 triggers 0 loads forever.
                this.olderLoadArmedByUserDrag = false;
                this.syncLoadOlderBarVisibility();
              })
              .onScrollIndex((firstIndex: number, endIndex: number) => {
                const lastRowIdx = this.lastRealRowListIndex();
                this.firstVisibleIndex = firstIndex;
                this.lastVisibleIndex = endIndex;
                if (
                  !this.isAutoAnchoringResize &&
                  !this.isApplyingOlderAnchor &&
                  !this.pendingOlderRestoreActive &&
                  !this.store.stageLoadingOlder &&
                  this.store.stageRows.length > 0
                ) {
                  if (endIndex < lastRowIdx) {
                    this.atBottomEdge = false;
                  } else if (this.listScroller.isAtEnd() || endIndex >= this.lastListItemIndex()) {
                    this.atBottomEdge = true;
                  }
                }
                this.syncJumpToLatestVisibility();
                this.syncLoadOlderBarVisibility();
                if (this.store.stageLoadingOlder) {
                  this.refreshPendingOlderAnchorWhileLoading();
                } else if (this.olderLoadArmedByUserDrag) {
                  this.maybeAutoLoadOlder(firstIndex);
                }
              })
              .onReachEnd(() => {
                this.atBottomEdge = true;
                this.lastVisibleIndex = this.lastListItemIndex();
                this.syncJumpToLatestVisibility();
              })
            },
            (sessionListKey: string): string => sessionListKey
          )
        }
        .width('100%')
        .height('100%')
        .zIndex(0)

        // Seamless canvas-colored feather veil matching Desktop (`from-surface-base via-surface-base/75
        // to-transparent`): exact same RGB as main canvas (`#FCFCFE` / `#17181E`) so resting state is
        // 100% invisible (zero dark shadow bar / zero dock background seam) while scrolled messages
        // dissolve softly behind the floating transparent Composer.
        if (this.bottomDockInsetVp > 0) {
          Column()
            .width('100%')
            .height(this.bottomFeatherHeightVp())
            .hitTestBehavior(HitTestMode.None)
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: this.bottomFeatherColors()
            })
            .zIndex(1)
        }

        if (this.activeHostCard !== null && !this.isHostOnline(this.activeHostCard)) {
          Column() {
            this.renderReconnectingPill(this.activeHostCard)
          }
          .align(Alignment.Top)
          .position({ x: 0, y: 0 })
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_SM, left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
          .alignItems(HorizontalAlign.Center)
          .hitTestBehavior(HitTestMode.Transparent)
          .transition(this.reconnectingPillTransition())
          .zIndex(2)
        } else if (this.showLoadOlderBar && this.store.stageHasOlderHistory) {
          // Top "Load earlier history" overlay sits inside `List.contentStartOffset(48)` instead
          // of occupying List index 0, so `Repeat` begins at index 0 and ArkUI
          // `maintainVisibleContentPosition(true)` + post-layout anchoring keep visible rows
          // completely motionless while older turns prepend above.
          Row() {
            if (this.store.stageLoadingOlder) {
              OrbitSpinner({
                spinnerSize: 13,
                tone: 'muted'
              })
            } else {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Text($r('app.string.stage_load_older'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.stage_load_older'))
              .onClick(() => {
                this.triggerLoadOlderPreservingAnchor(true);
                this.store.triggerHaptic('selection');
              })
            }
          }
          .position({ x: 0, y: 0 })
          .width('100%')
          .height(OrbitTokens.HIT_MIN)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .hitTestBehavior(HitTestMode.Transparent)
          .zIndex(2)
        }

        if (this.showJumpToLatestBtn && !this.store.composerOverlayVisible) {
          Column() {
            this.renderJumpToLatestButton()
          }
          .width(OrbitTokens.HIT_MIN)
          .height(OrbitTokens.HIT_MIN)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .margin({ bottom: this.bottomDockInsetVp + OrbitTokens.SPACE_XS })
          .transition(this.jumpToLatestTransition())
          .zIndex(2)
        }

        // Topmost native ScrollBar cleanly bounded above the floating Composer dock
        ScrollBar({
          scroller: this.listScroller,
          direction: ScrollBarDirection.Vertical,
          state: BarState.Auto
        })
          .height('100%')
          .padding({ bottom: this.bottomDockInsetVp })
          .position({ right: 0, top: 0 })
          .zIndex(3)
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldArea: Area, newArea: Area) => {
        const prevH = Number(oldArea.height);
        const nextH = Number(newArea.height);
        if (
          prevH > 0 &&
          nextH > 0 &&
          nextH < prevH - 4 &&
          this.atBottomEdge &&
          this.store.stageRows.length > 0
        ) {
          const lastIdx = this.lastListItemIndex();
          this.isAutoAnchoringResize = true;
          this.lastVisibleIndex = lastIdx;
          this.listScroller.scrollToIndex(lastIdx, !this.shellStore.reducedMotion, ScrollAlign.END);
          if (this.resizeTimerId !== -1) {
            clearTimeout(this.resizeTimerId);
          }
          this.resizeTimerId = setTimeout(() => {
            if (this.atBottomEdge && this.store.stageRows.length > 0) {
              this.listScroller.scrollEdge(Edge.Bottom);
            }
            this.isAutoAnchoringResize = false;
            this.resizeTimerId = -1;
          }, 260);
        }
      })
    }
  }
}
