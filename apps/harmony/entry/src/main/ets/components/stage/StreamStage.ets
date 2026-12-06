import { FrameCallback, UIUtils, curves } from '@kit.ArkUI';
import {
  HostCardDto,
  LaunchpadProjectDto,
  basenameOfPath,
  cwdPathsEquivalent,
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
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonSubhead,
  orbitCompactMenu,
  orbitInputMono,
  orbitInteractiveRowBg,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitSurface,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import {
  formatCompactSidebarHostLabel,
  resolveConnectionStateResource
} from '../shell/TopBarDisplayModel';
import {
  OrbitBottomScrollSettler,
  OrbitHostStatusDot,
  OrbitIcon,
  OrbitInsetScrollBar,
  OrbitJumpToBottomButton,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitMenuSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isScrollerTrulyAtBottom,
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
  StageRowItemView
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
  label: Resource | null;
}

@ComponentV2
export struct StreamStage {
  @Param topHeaderInsetVp: number = 0;
  @Param bottomDockInsetVp: number = 0;
  @Param scrollBarBottomInsetVp: number = 0;
  @Event onScrolledFromTopChange: (scrolled: boolean) => void = (_scrolled: boolean): void => {};

  @Local private showJumpToLatestBtn: boolean = false;
  @Local private showLoadOlderBar: boolean = false;
  @Local private loadOlderBarAtTopBand: boolean = false;
  @Local private projectMenuOpen: boolean = false;
  @Local private hostMenuOpen: boolean = false;
  @Local private execMenuOpen: boolean = false;
  @Local manualPairUri: string = '';
  @Local private waveShimmerOpacity: number = 0.95;

  // Non-reactive scroll & motion tracking fields — updated in callbacks without triggering `build()`!
  private firstVisibleIndex: number = 0;
  private lastVisibleIndex: number = 0;
  private atBottomEdge: boolean = true;
  private lastReportedScrolledFromTop: boolean = false;
  private waveShimmerRunning: boolean = false;
  private isWaveRowAttached: boolean = false;
  private isUserDraggingUpward: boolean = false;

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
  private isAlive: boolean = false;
  private bottomJumpExpectedKey: string = '';
  private readonly bottomSettler: OrbitBottomScrollSettler = new OrbitBottomScrollSettler({
    getUIContext: (): UIContext | null => {
      try {
        return this.getUIContext();
      } catch (_err) {
        return null;
      }
    },
    getScroller: (): Scroller => this.listScroller,
    getTargetIndex: (): number => {
      const count = this.store.stageRowsDataSource.totalCount();
      return count > 0 ? count : -1;
    },
    isStillValid: (): boolean => {
      return (
        this.isAlive &&
        this.activeSessionListKey === this.bottomJumpExpectedKey &&
        !this.hasUserScrolledUp &&
        !this.isUserDraggingUpward &&
        !this.isApplyingOlderAnchor &&
        !this.pendingOlderRestoreActive &&
        this.store.stageRowsDataSource.totalCount() > 0
      );
    },
    onSettled: (atBottom: boolean): void => {
      if (!this.isAlive || this.activeSessionListKey !== this.bottomJumpExpectedKey) {
        return;
      }
      if (this.hasUserScrolledUp) {
        this.atBottomEdge = false;
      } else {
        this.atBottomEdge = atBottom;
        if (atBottom) {
          this.lastVisibleIndex = this.lastListItemIndex();
        }
      }
      this.syncJumpToLatestVisibility();
    }
  });

  aboutToAppear(): void {
    this.isAlive = true;
    this.syncWaveShimmer();
    this.syncActiveTurnKeyToSession();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.bottomSettler.cancel();
    this.isWaveRowAttached = false;
    this.stopWaveShimmer(false);
    this.projectMenuOpen = false;
    this.hostMenuOpen = false;
    this.execMenuOpen = false;
    this.isUserDraggingUpward = false;
    this.isAutoAnchoringResize = false;
    this.clearPendingOlderAnchor();
    if (this.lastReportedScrolledFromTop) {
      this.lastReportedScrolledFromTop = false;
      this.onScrolledFromTopChange(false);
    }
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
  get hasHosts(): boolean {
    return this.store.hosts.length > 0;
  }

  @Computed
  get hasStageRows(): boolean {
    return this.store.stageRows.length > 0;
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

  private effectiveTopStartOffsetVp(): number {
    return Math.max(0, this.topHeaderInsetVp) + (this.store.stageHasOlderHistory ? OrbitTokens.HIT_MIN : 0);
  }

  private syncScrolledFromTopState(): void {
    const rowCount = this.store.stageRows.length;
    let scrolled = false;
    if (rowCount > 0 && !this.isDraftSession()) {
      if (this.firstVisibleIndex > 0) {
        scrolled = true;
      } else {
        try {
          const expectedTopY = this.effectiveTopStartOffsetVp();
          const rect0 = this.listScroller.getItemRect(0);
          if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
            scrolled = rect0.y < expectedTopY - 4;
          } else {
            const offset = this.listScroller.currentOffset();
            if (offset !== undefined && Number.isFinite(offset.yOffset) && offset.yOffset > 4) {
              scrolled = true;
            }
          }
        } catch (_err) {
          scrolled = false;
        }
      }
    }
    if (scrolled !== this.lastReportedScrolledFromTop) {
      this.lastReportedScrolledFromTop = scrolled;
      this.onScrolledFromTopChange(scrolled);
    }
  }

  private syncJumpToLatestVisibility(): void {
    const rowCount = this.store.stageRows.length;
    const nextShow = rowCount > 0 && !this.bottomSettler.isActive() && (
      this.lastVisibleIndex < this.lastRealRowListIndex() || !this.atBottomEdge
    );
    if (this.showJumpToLatestBtn !== nextShow) {
      this.showJumpToLatestBtn = nextShow;
    }
  }

  private isListAtBottomSafely(): boolean {
    const count = this.store.stageRowsDataSource.totalCount();
    if (count === 0) {
      return true;
    }
    return isScrollerTrulyAtBottom(this.listScroller, count);
  }

  private isAtReservedLoadOlderBand(): boolean {
    if (this.firstVisibleIndex > 0) {
      return false;
    }
    try {
      const rect0 = this.listScroller.getItemRect(0);
      if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
        return rect0.y >= Math.max(0, this.topHeaderInsetVp) + OrbitTokens.HIT_MIN - OrbitTokens.SPACE_SM;
      }
      const off = this.listScroller.currentOffset();
      return off !== undefined && Number.isFinite(off.yOffset) && off.yOffset <= OrbitTokens.SPACE_SM;
    } catch (_err) {
      return true;
    }
  }

  private syncLoadOlderBarVisibility(): void {
    const hasOlder = this.store.stageHasOlderHistory && this.store.stageRows.length > 0;
    if (!hasOlder) {
      if (this.showLoadOlderBar) {
        this.showLoadOlderBar = false;
      }
      if (this.loadOlderBarAtTopBand) {
        this.loadOlderBarAtTopBand = false;
      }
      return;
    }
    const atTop = !this.pendingOlderRestoreActive && this.isAtReservedLoadOlderBand();
    if (this.loadOlderBarAtTopBand !== atTop) {
      this.loadOlderBarAtTopBand = atTop;
    }
    if (this.store.stageLoadingOlder) {
      if (!this.showLoadOlderBar) {
        this.showLoadOlderBar = true;
      }
      return;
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
      return { hasContent: false, isWarning: false, openSubagents: false, label: null };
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
      return { hasContent: false, isWarning: false, openSubagents: false, label: null };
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
    return { hasContent: false, isWarning: false, openSubagents: false, label: null };
  }

  @Monitor('activityWaveSummary', 'shellStore.reducedMotion')
  onWaveShimmerChanged(_mon: IMonitor): void {
    this.syncWaveShimmer();
  }

  private stopWaveShimmer(allowFlush: boolean = true): void {
    const wasActive = this.waveShimmerRunning || this.waveShimmerOpacity !== 0.95;
    this.waveShimmerRunning = false;
    if (!wasActive) {
      return;
    }
    if (!allowFlush) {
      this.waveShimmerOpacity = 0.95;
      return;
    }
    try {
      const uiCtx: UIContext = this.getUIContext();
      try {
        UIUtils.flushUIUpdates();
      } catch (_flushErr) {
        // Ignore outside normal flush context.
      }
      uiCtx.animateTo(OrbitTheme.MOTION_ZERO, (): void => {
        try {
          UIUtils.applySync((): void => {
            this.waveShimmerOpacity = 0.95;
          });
        } catch (_syncErr) {
          this.waveShimmerOpacity = 0.95;
        }
      });
    } catch (_err) {
      this.waveShimmerOpacity = 0.95;
    }
  }

  private startWaveShimmer(): void {
    if (!this.isWaveRowAttached) {
      return;
    }
    this.stopWaveShimmer();
    this.waveShimmerRunning = true;
    try {
      const uiCtx: UIContext = this.getUIContext();
      try {
        UIUtils.flushUIUpdates();
      } catch (_flushErr) {
        // Ignore outside normal flush context.
      }
      uiCtx.animateTo(
        {
          duration: 1800,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        (): void => {
          try {
            UIUtils.applySync((): void => {
              this.waveShimmerOpacity = 0.5;
            });
          } catch (_syncErr) {
            this.waveShimmerOpacity = 0.5;
          }
        }
      );
    } catch (_err) {
      this.waveShimmerRunning = false;
      this.waveShimmerOpacity = 0.95;
    }
  }

  private syncWaveShimmer(): void {
    const shouldShimmer =
      this.isWaveRowAttached &&
      this.activityWaveSummary.hasContent &&
      !this.activityWaveSummary.isWarning &&
      !this.shellStore.reducedMotion;
    if (!shouldShimmer) {
      if (this.waveShimmerRunning || this.waveShimmerOpacity !== 0.95) {
        this.stopWaveShimmer();
      }
      return;
    }
    if (!this.waveShimmerRunning) {
      this.startWaveShimmer();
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
    return Math.max(0, this.store.stageRowsDataSource.totalCount() - 1);
  }

  private lastListItemIndex(): number {
    // Trailing ActivityWave + resting bottom cushion ListItem sits directly after all stage rows.
    return this.store.stageRowsDataSource.totalCount();
  }

  private initialListBottomIndex(): number {
    // Untracked read for one-shot `List({ initialIndex })` so splicing `stageRows` never re-runs creation updaters.
    return UIUtils.getTarget<OrbitStageRow[]>(this.store.stageRows).length;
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

  private scrollToBottomSafely(animated: boolean = false, explicitUserJump: boolean = false): void {
    const totalRows = this.store.stageRowsDataSource.totalCount();
    if (totalRows === 0) {
      this.bottomSettler.cancel();
      return;
    }
    const lastIdx = totalRows;
    if (explicitUserJump) {
      this.hasUserScrolledUp = false;
      this.isUserDraggingUpward = false;
    }
    this.atBottomEdge = true;
    this.lastVisibleIndex = lastIdx;
    this.syncJumpToLatestVisibility();
    if (animated) {
      this.bottomSettler.cancel();
      try {
        this.listScroller.scrollToIndex(lastIdx, true, ScrollAlign.END);
      } catch (_err) {
        try {
          this.listScroller.scrollEdge(Edge.Bottom);
        } catch (_edgeErr) {
          // Ignore if scroller detached during unmount.
        }
      }
      return;
    }
    this.bottomJumpExpectedKey = this.activeSessionListKey;
    this.bottomSettler.start(explicitUserJump);
  }

  private scheduleInitialScrollToBottom(): void {
    if (this.initialBottomTimerId !== -1) {
      clearTimeout(this.initialBottomTimerId);
      this.initialBottomTimerId = -1;
    }
    if (this.hasUserScrolledUp || this.store.stageRowsDataSource.totalCount() === 0) {
      return;
    }
    this.initialBottomScrollPending = false;
    this.scrollToBottomSafely(false, true);
  }

  private bottomFeatherHeightVp(): number {
    return this.bottomDockInsetVp > 0 ? this.bottomDockInsetVp + OrbitTokens.SPACE_XL : 0;
  }

  @Computed
  get bottomFeatherColorStops(): Array<[ResourceColor, number]> {
    const totalH = this.bottomDockInsetVp > 0 ? this.bottomDockInsetVp + OrbitTokens.SPACE_XL : 0;
    const dockTopStop = totalH > 0 ? Math.min(0.45, OrbitTokens.SPACE_XL / totalH) : 0.2;
    const midCardStop = totalH > 0 ? Math.min(0.82, (OrbitTokens.SPACE_XL + 36) / totalH) : 0.65;
    return [
      [ORBIT_COLOR.canvasTransparent, 0.0],
      [ORBIT_COLOR.headerVeil56, dockTopStop],
      [ORBIT_COLOR.headerVeil84, midCardStop],
      [ORBIT_COLOR.canvas, 1.0]
    ];
  }

  @Monitor('bottomDockInsetVp')
  onBottomDockInsetChanged(_mon: IMonitor): void {
    if (
      this.atBottomEdge &&
      !this.hasUserScrolledUp &&
      this.store.stageRows.length > 0 &&
      !this.isApplyingOlderAnchor &&
      !this.pendingOlderRestoreActive
    ) {
      if (this.isAutoAnchoringResize) {
        return;
      }
      this.isAutoAnchoringResize = true;
      this.scrollToBottomSafely(false);
      if (this.resizeTimerId !== -1) {
        clearTimeout(this.resizeTimerId);
      }
      const expectedKey = this.activeSessionListKey;
      this.resizeTimerId = setTimeout((): void => {
        this.resizeTimerId = -1;
        this.isAutoAnchoringResize = false;
        if (
          this.activeSessionListKey === expectedKey &&
          this.atBottomEdge &&
          !this.hasUserScrolledUp &&
          !this.isApplyingOlderAnchor &&
          !this.pendingOlderRestoreActive &&
          this.store.stageRows.length > 0
        ) {
          this.scrollToBottomSafely(false);
        }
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
        if (r !== undefined && Number.isFinite(r.y) && r.height > 0 && r.y >= Math.max(0, this.topHeaderInsetVp)) {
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
    let offsetY = safeRowIdx === 0
      ? this.effectiveTopStartOffsetVp()
      : Math.max(0, this.topHeaderInsetVp);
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
    this.bottomSettler.cancel();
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
        this.isListAtBottomSafely()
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
    this.bottomSettler.cancel();
    if (this.initialBottomTimerId !== -1) {
      clearTimeout(this.initialBottomTimerId);
      this.initialBottomTimerId = -1;
    }
    if (this.resizeTimerId !== -1) {
      clearTimeout(this.resizeTimerId);
      this.resizeTimerId = -1;
    }
    this.isAutoAnchoringResize = false;
    this.projectMenuOpen = false;
    this.hostMenuOpen = false;
    this.execMenuOpen = false;
    this.clearPendingOlderAnchor();
    this.hasUserScrolledUp = false;
    this.isUserDraggingUpward = false;
    this.olderLoadArmedByUserDrag = false;
    this.isUserDraggingList = false;
    this.showLoadOlderBar = false;
    this.loadOlderBarAtTopBand = false;
    this.initialBottomScrollPending = true;
    this.lastOlderTriggerAtMs = 0;
    this.consecutiveNoProgressOlderLoads = 0;
    this.lastKnownRowCount = this.store.stageRows.length;
    this.firstVisibleIndex = 0;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.atBottomEdge = true;
    if (this.lastReportedScrolledFromTop) {
      this.lastReportedScrolledFromTop = false;
      this.onScrolledFromTopChange(false);
    }
    this.syncJumpToLatestVisibility();
    if (this.store.stageRows.length > 0) {
      this.scheduleInitialScrollToBottom();
    }
  }

  @Monitor('store.isNewSessionDraft')
  onDraftSessionStateChanged(_mon: IMonitor): void {
    if (this.lastReportedScrolledFromTop) {
      this.lastReportedScrolledFromTop = false;
      this.onScrolledFromTopChange(false);
    }
  }

  @Monitor('store.decisionFocusRevision')
  onDecisionFocusRequested(_mon: IMonitor): void {
    this.clearPendingOlderAnchor();
    this.hasUserScrolledUp = false;
    this.isUserDraggingUpward = false;
    this.olderLoadArmedByUserDrag = false;
    this.atBottomEdge = true;
    this.scrollToBottomSafely(false, true);
  }

  private isHostOnline(host: HostCardDto): boolean {
    return isHostConnectionOnline(host.connection_state);
  }

  private launchpadMenuOptions(onOpen: () => void, onClose: () => void): MenuOptions {
    const opts: MenuOptions = orbitNativeMenuOptions(
      Placement.Bottom,
      HapticFeedbackMode.AUTO,
      onClose
    );
    opts.aboutToAppear = onOpen;
    return opts;
  }

  private isDraftSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  @Builder
  private renderPairHostWelcome() {
    Scroll() {
      Column({ space: OrbitTokens.SPACE_LG }) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.stage_pair_first_host_title'))
            .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
          Text($r('app.string.stage_pair_first_host_body'))
            .attributeModifier(orbitTextBody(ORBIT_COLOR.fgSecondary))
            .textAlign(TextAlign.Center)
        }
        .alignItems(HorizontalAlign.Center)
        .width('100%')

        Column({ space: OrbitTokens.SPACE_MD }) {
          Button($r('app.string.settings_scan_qr_code'))
            .attributeModifier(
              orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
            )
            .width('100%')
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .accessibilityText($r('app.string.settings_scan_qr_code'))
            .onClick((): void => {
              this.store.scanQrAndPair(this.getUIContext().getHostContext());
            })

          Row({ space: OrbitTokens.SPACE_SM }) {
            TextInput({ placeholder: $r('app.string.stage_pair_uri_placeholder'), text: this.manualPairUri })
              .attributeModifier(
                orbitInputMono(
                  ORBIT_COLOR.fgPrimary,
                  ORBIT_COLOR.fgMuted,
                  ORBIT_COLOR.code
                )
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .border({
                width: OrbitTokens.HAIRLINE,
                color: ORBIT_COLOR.hairline
              })
              .layoutWeight(1)
              .accessibilityText($r('app.string.settings_pairing_uri_input_a11y'))
              .onChange((val: string): void => {
                this.manualPairUri = val;
              })

            Button($r('app.string.settings_pair_host_submit'))
              .attributeModifier(
                orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .accessibilityText($r('app.string.settings_pair_host_submit'))
              .borderRadius(OrbitTokens.RADIUS_MD)
              .onClick((): void => {
                dismissHarmonyKeyboard(this.getUIContext());
                if (this.manualPairUri.trim().length > 0) {
                  this.store.pairHost(this.manualPairUri.trim());
                  this.manualPairUri = '';
                }
              })
          }
          .width('100%')

          Button($r('app.string.stage_discover_local_daemon'))
            .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.fgSecondary, Color.Transparent))
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .onClick((): void => {
              this.store.discoverAndPairLocalDaemon();
            })
        }
        .constraintSize({ maxWidth: 460 })
        .width('100%')

        if (this.store.lastError.length > 0) {
          Text(this.store.lastError)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
            .textAlign(TextAlign.Center)
        } else if (this.store.statusNote.length > 0) {
          Text(this.store.statusNote)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .textAlign(TextAlign.Center)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Center)
      .padding({
        top: Math.max(0, this.topHeaderInsetVp) + OrbitTokens.SPACE_MD,
        left: OrbitTokens.SPACE_XL,
        right: OrbitTokens.SPACE_XL,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp)
      })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
    .onWillScroll(
      (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
        if (
          isUserInitiatedScrollSource(scrollSource) &&
          Math.abs(yOffset) > 1 &&
          this.store.keyboardHeightVp > 0
        ) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      }
    )
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight ?? FontWeight.Normal,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ??
        (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE),
      minRowHeight: params.minRowHeight ?? OrbitTokens.HEADER_MENU_ITEM_HEIGHT
    })
  }

  @Builder
  private renderHostMenuAction(host: HostCardDto): void {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.smallcircle_filled_circle'))
          .fontSize(OrbitTokens.MENU_END_ICON_SIZE)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([resolveHostStatusColor(host)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
      .flexShrink(0)

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Text(this.compactHostDisplayLabel(host.display_name))
          .attributeModifier(
            orbitTextSubhead(
              ORBIT_COLOR.fgPrimary,
              host.host_id === this.store.selectedHostId ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .width('100%')

        Row({ space: 0 }) {
          Text(resolveConnectionStateResource(host.connection_state, host.via_ssh_tunnel))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)

          if (host.last_ping_ms !== null && host.last_ping_ms !== undefined) {
            Text(` · ${host.last_ping_ms}ms`)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (host.host_id === this.store.selectedHostId) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(OrbitTokens.MENU_END_ICON_SIZE + 2)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Medium)
          .fontColor([ORBIT_COLOR.accentPrimary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HEADER_MENU_ITEM_HEIGHT })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.MENU_ITEM_TWO_LINE_PAD_Y,
      bottom: OrbitTokens.MENU_ITEM_TWO_LINE_PAD_Y
    })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = true): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderProjectPickerMenu() {
    Menu() {
      if (this.launchpadProjects.length > 0) {
        MenuItemGroup({
          header: (): void => {
            this.renderMenuHeader($r('app.string.sidebar_projects'), true);
          }
        }) {
          ForEach(
            this.launchpadProjects,
            (proj: LaunchpadProjectDto): void => {
              MenuItem((): void => {
                this.renderMenuAction({
                  symbol: $r('sys.symbol.folder'),
                  iconColor: ORBIT_COLOR.iconPrimary,
                  label: proj.name,
                  labelInfo: (proj.branch ?? '').length > 0 ? (proj.branch ?? undefined) : undefined,
                  selected: cwdPathsEquivalent(proj.path, this.store.activeCwd)
                });
              })
                .attributeModifier(orbitMenuCustomItem(false))
                .accessibilitySelected(cwdPathsEquivalent(proj.path, this.store.activeCwd))
                .onClick((): void => {
                  this.store.setActiveCwd(proj.path);
                  this.store.triggerHapticPreset('selection');
                })
            },
            (proj: LaunchpadProjectDto): string => proj.id
          )
        }
      }

      MenuItemGroup() {
        MenuItem((): void => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.folder_badge_plus'),
            iconColor: ORBIT_COLOR.accentPrimary,
            label: $r('app.string.stage_browse_directories'),
            labelColor: ORBIT_COLOR.accentPrimary
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick((): void => {
            this.store.browseDirectory(
              this.store.activeCwd === '~' ? null : this.store.activeCwd
            );
            this.store.triggerHapticPreset('selection');
          })
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  private compactHostDisplayLabel(rawHostName: string): string {
    const peers: string[] = [];
    for (let i = 0; i < this.store.hosts.length; i += 1) {
      peers.push(this.store.hosts[i].display_name);
    }
    const compact = formatCompactSidebarHostLabel(rawHostName, peers);
    return compact.length > 0 ? compact : rawHostName;
  }

  @Builder
  private renderHostPickerMenu() {
    Menu() {
      MenuItemGroup({
        header: (): void => {
          this.renderMenuHeader($r('app.string.briefing_hostsTitle'), true);
        }
      }) {
        ForEach(
          this.store.hosts,
          (host: HostCardDto): void => {
            MenuItem((): void => {
              this.renderHostMenuAction(host);
            })
              .attributeModifier(orbitMenuCustomItem(false))
              .accessibilitySelected(host.host_id === this.store.selectedHostId)
              .onClick((): void => {
                if (this.isDraftSession()) {
                  this.store.startNewSessionDraft(undefined, host.host_id);
                } else {
                  this.store.selectHost(host.host_id);
                  this.store.triggerHapticPreset('selection');
                }
              })
          },
          (host: HostCardDto): string => `stage_host_${host.host_id}`
        )
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderExecutionModeMenu() {
    Menu() {
      MenuItemGroup({
        header: (): void => {
          this.renderMenuHeader($r('app.string.stage_exec_env_header'), true);
        }
      }) {
        MenuItem((): void => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.matebook'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.common_local'),
            labelInfo: $r('app.string.stage_exec_env_local_hint'),
            selected: !this.store.draftUseWorktree
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(!this.store.draftUseWorktree)
          .onClick((): void => {
            this.store.setDraftUseWorktree(false);
          })

        MenuItem((): void => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_git_branch'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.handoff_capsule'),
            labelInfo: $r('app.string.stage_exec_env_worktree_hint'),
            selected: this.store.draftUseWorktree
          });
        })
          .attributeModifier(orbitMenuCustomItem(false))
          .accessibilitySelected(this.store.draftUseWorktree)
          .onClick((): void => {
            this.store.setDraftUseWorktree(true);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderNewSessionWelcome() {
    Scroll() {
      Column({ space: 0 }) {
        Text($r('app.string.stage_welcome_prompt'))
          .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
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
              SymbolGlyph($r('sys.symbol.folder'))
                .fontSize(15)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.iconSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text(this.activeProjectLabel)
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 160 })
              SymbolGlyph($r('sys.symbol.chevron_down'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.fgMuted])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .rotate({ angle: this.projectMenuOpen ? 180 : 0 })
                .animation(
                  OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
                )
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .margin(OrbitTokens.SPACE_XS)
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .accessibilityText($r('app.string.a11y_stage_project', this.activeProjectLabel))
          .bindMenu(
            this.renderProjectPickerMenu(),
            this.launchpadMenuOptions(
              (): void => {
                this.projectMenuOpen = true;
              },
              (): void => {
                this.projectMenuOpen = false;
              }
            )
          )

          if (this.store.hosts.length > 1 && this.activeHostCard !== null) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitHostStatusDot({
                  host: this.activeHostCard,
                  dotSize: OrbitTokens.DOT_SIZE_LG
                })
                Text(this.compactHostDisplayLabel(this.activeHostCard.display_name))
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .ellipsisMode(EllipsisMode.CENTER)
                  .constraintSize({ maxWidth: 160 })
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(12)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .rotate({ angle: this.hostMenuOpen ? 180 : 0 })
                  .animation(
                    OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
                  )
              }
              .alignItems(VerticalAlign.Center)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .margin(OrbitTokens.SPACE_XS)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .accessibilityText($r('app.string.a11y_stage_host', this.activeHostCard.display_name))
            .bindMenu(
              this.renderHostPickerMenu(),
              this.launchpadMenuOptions(
                (): void => {
                  this.hostMenuOpen = true;
                },
                (): void => {
                  this.hostMenuOpen = false;
                }
              )
            )
          }

          if (this.isDraftSession()) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                if (this.store.draftUseWorktree) {
                  OrbitIcon({
                    icon: $r('app.media.ic_lucide_git_branch'),
                    iconSize: 14,
                    iconColor: ORBIT_COLOR.iconSecondary
                  })
                } else {
                  SymbolGlyph($r('sys.symbol.matebook'))
                    .fontSize(15)
                    .minFontScale(1)
                    .maxFontScale(1)
                    .fontColor([ORBIT_COLOR.iconSecondary])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                Text(
                  this.store.draftUseWorktree
                    ? $r('app.string.handoff_capsule')
                    : $r('app.string.common_local')
                )
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                  .maxLines(1)
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(12)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([ORBIT_COLOR.fgMuted])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .rotate({ angle: this.execMenuOpen ? 180 : 0 })
                  .animation(
                    OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
                  )
              }
              .alignItems(VerticalAlign.Center)
            }
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .margin(OrbitTokens.SPACE_XS)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .accessibilityText(
              this.store.draftUseWorktree
                ? $r('app.string.a11y_exec_env_worktree')
                : $r('app.string.a11y_exec_env_local')
            )
            .bindMenu(
              this.renderExecutionModeMenu(),
              this.launchpadMenuOptions(
                (): void => {
                  this.execMenuOpen = true;
                },
                (): void => {
                  this.execMenuOpen = false;
                }
              )
            )
          }
        }
        .width('100%')
        .margin({ top: OrbitTokens.SPACE_MD })

        if (this.activeHostCard !== null && !this.isHostOnline(this.activeHostCard)) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitHostStatusDot({
              host: this.activeHostCard,
              dotSize: OrbitTokens.DOT_SIZE
            })
            Row({ space: 0 }) {
              Text(
                resolveConnectionStateResource(
                  this.activeHostCard.connection_state,
                  this.activeHostCard.via_ssh_tunnel
                )
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
                .flexShrink(0)
              Text(' · ')
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
                .flexShrink(0)
              Text(this.activeHostCard.display_name)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .ellipsisMode(EllipsisMode.CENTER)
                .flexShrink(1)
            }
            .alignItems(VerticalAlign.Center)
            .flexShrink(1)
          }
          .constraintSize({ maxWidth: '100%' })
          .accessibilityGroup(true)
          .margin({ top: OrbitTokens.SPACE_SM })
          .alignItems(VerticalAlign.Center)
        } else if (this.store.activeGitBranch().length > 0) {
          Row({ space: 4 }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_git_branch'),
              iconSize: 12,
              iconColor: ORBIT_COLOR.fgMuted
            })
            Text(
              this.store.draftUseWorktree
                ? $r('app.string.stage_worktree_from_branch', this.store.activeGitBranch())
                : this.store.activeGitBranch()
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .accessibilityGroup(true)
          .margin({ top: OrbitTokens.SPACE_SM })
          .alignItems(VerticalAlign.Center)
        }

        if (this.store.lastError.length > 0) {
          Text(this.store.lastError)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
            .textAlign(TextAlign.Center)
            .margin({ top: OrbitTokens.SPACE_MD })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Center)
      .padding({
        top: Math.max(0, this.topHeaderInsetVp) + OrbitTokens.SPACE_MD,
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        bottom: this.bottomDockInsetVp > 0
          ? this.bottomDockInsetVp + OrbitTokens.SPACE_XL
          : (this.store.keyboardHeightVp > 0
            ? OrbitTokens.SPACE_MD
            : Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp))
      })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
    .onWillScroll(
      (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
        if (
          isUserInitiatedScrollSource(scrollSource) &&
          Math.abs(yOffset) > 1 &&
          this.store.keyboardHeightVp > 0
        ) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      }
    )
  }

  /**
   * High-legibility floating scroll-to-latest button (`OrbitJumpToBottomButton`):
   * shared with `StageScopedRowsList` so both main stage and subagent/peer panels render an opaque
   * elevated circle with crisp hairline rim, soft drop shadow, and high-contrast `iconPrimary` arrow.
   */
  @Builder
  private renderJumpToLatestButton(): void {
    OrbitJumpToBottomButton({
      isGenerating: this.isGeneratingActive,
      accessibilityLabel: this.isGeneratingActive
        ? $r('app.string.a11y_scroll_latest_streaming')
        : $r('app.string.a11y_scroll_latest_message'),
      buttonSize: OrbitTokens.HIT_COMPACT,
      triggerHaptic: true,
      onAction: (): void => {
        this.clearPendingOlderAnchor();
        this.hasUserScrolledUp = false;
        this.isUserDraggingUpward = false;
        this.isUserDraggingList = false;
        this.olderLoadArmedByUserDrag = false;
        this.scrollToBottomSafely(false, true);
      }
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
    if (this.activityWaveSummary.hasContent && this.activityWaveSummary.label !== null) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Text(this.activityWaveSummary.label as Resource)
          .attributeModifier(
            orbitTextMeta(
              this.activityWaveSummary.isWarning
                ? ORBIT_COLOR.statusWarning
                : ORBIT_COLOR.fgMuted,
              FontWeight.Medium
            )
          )
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .opacity(
            !this.activityWaveSummary.isWarning && !this.shellStore.reducedMotion
              ? this.waveShimmerOpacity
              : 1.0
          )
          .onAppear((): void => {
            this.isWaveRowAttached = true;
            this.syncWaveShimmer();
          })
          .onDisAppear((): void => {
            this.isWaveRowAttached = false;
            this.stopWaveShimmer(false);
          })
      }
      .width('100%')
      .constraintSize({
        maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH,
        minHeight: OrbitTokens.HIT_COMPACT
      })
      .padding({
        left: OrbitTokens.SPACE_XS,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .borderRadius(OrbitTokens.RADIUS_SM)
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText(this.activityWaveSummary.label as Resource)
      .onClick((): void => {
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
    if (!this.hasHosts) {
      this.renderPairHostWelcome()
    } else if (!this.hasStageRows) {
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
            (_sessionListKey: string): void => {
              List({
                space: 0,
                initialIndex: this.initialListBottomIndex(),
                scroller: this.listScroller
              }) {
                LazyForEach(
                  this.store.stageRowsDataSource,
                  (row: OrbitStageRow): void => {
                    ListItem() {
                      StageRowItemView({
                        row: row,
                        hostId: this.store.selectedHostId,
                        agentId: this.store.selectedAgentId,
                        cwd: this.store.activeCwd,
                        allowRewind: true,
                        allowFork: true,
                        canForkWorktree: this.canForkWorktreeSession
                      })
                    }
                    .backgroundColor(ORBIT_COLOR.canvas)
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
              .contentStartOffset(this.effectiveTopStartOffsetVp())
              .cachedCount(8)
              .maintainVisibleContentPosition(true)
              .width('100%')
              .height('100%')
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
              .onAppear((): void => {
                this.scheduleInitialScrollToBottom();
                this.syncLoadOlderBarVisibility();
                this.syncScrolledFromTopState();
              })
              .onReachStart((): void => {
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
                  const isUserScroll = isUserInitiatedScrollSource(scrollSource);
                  this.isUserDraggingList = isUserScroll && scrollState === ScrollState.Scroll;
                  if (
                    isUserScroll &&
                    scrollOffset < -1 &&
                    (scrollState === ScrollState.Scroll || !this.bottomSettler.isActive())
                  ) {
                    this.isUserDraggingUpward = true;
                  } else if (scrollOffset > 1) {
                    this.isUserDraggingUpward = false;
                  }
                  if (
                    this.pendingOlderRestoreActive &&
                    !this.isApplyingOlderAnchor &&
                    Math.abs(scrollOffset) > 0.1
                  ) {
                    this.pendingOlderDriftY += scrollOffset;
                  }
                  if (
                    isUserScroll &&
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
                      if (scrollState === ScrollState.Scroll) {
                        // Active finger/scrollbar upward drag always cancels programmatic bottom settle.
                        this.bottomSettler.cancel();
                        this.hasUserScrolledUp = true;
                        if (this.atBottomEdge) {
                          this.atBottomEdge = false;
                          this.syncJumpToLatestVisibility();
                        }
                        // Arm older-history load ONLY during an active user upward drag (never idle / spring settle).
                        this.olderLoadArmedByUserDrag = true;
                        this.maybeAutoLoadOlder(this.firstVisibleIndex);
                      } else if (!this.bottomSettler.isActive()) {
                        this.hasUserScrolledUp = true;
                        if (this.atBottomEdge) {
                          this.atBottomEdge = false;
                          this.syncJumpToLatestVisibility();
                        }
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
                this.syncScrolledFromTopState();
              })
              .onScrollStop((): void => {
                this.isUserDraggingList = false;
                this.isUserDraggingUpward = false;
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
                if (
                  !this.isAutoAnchoringResize &&
                  !this.isApplyingOlderAnchor &&
                  !this.pendingOlderRestoreActive &&
                  !this.store.stageLoadingOlder &&
                  this.store.stageRows.length > 0 &&
                  this.isListAtBottomSafely()
                ) {
                  this.atBottomEdge = true;
                  this.hasUserScrolledUp = false;
                  this.lastVisibleIndex = this.lastListItemIndex();
                  this.syncJumpToLatestVisibility();
                }
                this.syncLoadOlderBarVisibility();
              })
              .onScrollIndex((firstIndex: number, endIndex: number): void => {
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
                    if (!this.bottomSettler.isActive()) {
                      this.atBottomEdge = false;
                    }
                  } else if (!this.isUserDraggingUpward && this.isListAtBottomSafely()) {
                    this.atBottomEdge = true;
                    this.hasUserScrolledUp = false;
                  }
                }
                this.syncJumpToLatestVisibility();
                this.syncLoadOlderBarVisibility();
                this.syncScrolledFromTopState();
                if (this.store.stageLoadingOlder) {
                  this.refreshPendingOlderAnchorWhileLoading();
                } else if (this.olderLoadArmedByUserDrag) {
                  this.maybeAutoLoadOlder(firstIndex);
                }
              })
              .onReachEnd((): void => {
                if (
                  this.isUserDraggingUpward ||
                  this.isApplyingOlderAnchor ||
                  this.pendingOlderRestoreActive
                ) {
                  return;
                }
                this.atBottomEdge = true;
                this.hasUserScrolledUp = false;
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

        // Seamless canvas-colored feather veil backed by dual-mode `ORBIT_COLOR` resources so
        // Light/Dark switches atomically with zero flash while scrolled messages dissolve softly
        // behind the floating transparent Composer.
        if (this.bottomDockInsetVp > 0) {
          Column()
            .width('100%')
            .height(this.bottomFeatherHeightVp())
            .hitTestBehavior(HitTestMode.None)
            .linearGradient({
              direction: GradientDirection.Bottom,
              colors: this.bottomFeatherColorStops
            })
            .zIndex(1)
        }

        if (this.showLoadOlderBar && this.store.stageHasOlderHistory) {
          // Top "Load earlier history" overlay sits inside `List.contentStartOffset(48)` instead
          // of occupying List index 0, so `LazyForEach` begins at index 0 and ArkUI
          // `maintainVisibleContentPosition(true)` + post-layout anchoring keep visible rows
          // completely motionless while older turns prepend above.
          // Offline / reconnecting state is now surfaced cleanly in AdaptiveWorkspace Header Line 2
          // without blocking Load Earlier History.
          Row() {
            if (this.store.stageLoadingOlder) {
              if (this.loadOlderBarAtTopBand) {
                OrbitSpinner({
                  spinnerSize: 13,
                  tone: 'muted',
                  accessibilityLabel: $r('app.string.stage_loading_older')
                })
              } else {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  OrbitSpinner({
                    spinnerSize: 12,
                    tone: 'muted'
                  })
                  Text($r('app.string.stage_loading_older'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                    .maxLines(1)
                }
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .borderRadius(999)
                .attributeModifier(
                  orbitSurface(
                    ORBIT_COLOR.overlay,
                    ORBIT_COLOR.hairline,
                    OrbitTokens.HAIRLINE,
                    ShadowStyle.OUTER_DEFAULT_XS
                  )
                )
                .alignItems(VerticalAlign.Center)
                .accessibilityGroup(true)
                .accessibilityText($r('app.string.stage_loading_older'))
                .hitTestBehavior(HitTestMode.None)
              }
            } else if (this.loadOlderBarAtTopBand) {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Text($r('app.string.stage_load_older'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              }
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.stage_load_older'))
              .onClick((): void => {
                this.triggerLoadOlderPreservingAnchor(true);
                this.store.triggerHapticPreset('selection');
              })
            }
          }
          .position({
            x: 0,
            y: this.store.stageLoadingOlder && !this.loadOlderBarAtTopBand
              ? Math.max(0, this.topHeaderInsetVp) + OrbitTokens.HEADER_FEATHER_TAIL_VP + OrbitTokens.SPACE_XS
              : Math.max(0, this.topHeaderInsetVp)
          })
          .width('100%')
          .constraintSize({
            minHeight: this.store.stageLoadingOlder && !this.loadOlderBarAtTopBand
              ? OrbitTokens.CONTROL_PILL_SM
              : OrbitTokens.HIT_MIN
          })
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .hitTestBehavior(this.store.stageLoadingOlder ? HitTestMode.None : HitTestMode.Transparent)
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

        // Topmost native ScrollBar strictly bounded below the floating Header and above the
        // OmniComposer input card (still gliding cleanly in the right gutter past auxiliary
        // shelves such as Plan Progress / Goal / Decision cards).
        OrbitInsetScrollBar({
          scroller: this.listScroller,
          state: BarState.Auto,
          topInsetVp: Math.max(0, this.topHeaderInsetVp) + OrbitTokens.SPACE_XS,
          bottomInsetVp: Math.max(OrbitTokens.SPACE_XS, this.scrollBarBottomInsetVp)
        })
          .position({ right: 0, top: 0 })
          .zIndex(3)
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldArea: Area, newArea: Area): void => {
        const prevH = Number(oldArea.height);
        const nextH = Number(newArea.height);
        if (
          Number.isFinite(prevH) &&
          Number.isFinite(nextH) &&
          prevH > 0 &&
          nextH > 0 &&
          nextH < prevH - 4 &&
          this.atBottomEdge &&
          !this.hasUserScrolledUp &&
          !this.isApplyingOlderAnchor &&
          !this.pendingOlderRestoreActive &&
          this.store.stageRows.length > 0
        ) {
          this.isAutoAnchoringResize = true;
          this.scrollToBottomSafely(false);
          if (this.resizeTimerId !== -1) {
            clearTimeout(this.resizeTimerId);
          }
          const expectedKey = this.activeSessionListKey;
          this.resizeTimerId = setTimeout((): void => {
            this.resizeTimerId = -1;
            this.isAutoAnchoringResize = false;
            if (
              this.activeSessionListKey === expectedKey &&
              this.atBottomEdge &&
              !this.hasUserScrolledUp &&
              !this.isApplyingOlderAnchor &&
              !this.pendingOlderRestoreActive &&
              this.store.stageRows.length > 0
            ) {
              try {
                this.listScroller.scrollEdge(Edge.Bottom);
              } catch (_err) {
                // Ignore detached scroller during rapid session teardown.
              }
            }
          }, 260);
        }
      })
    }
  }
}
