import { FrameCallback, UIUtils } from '@kit.ArkUI';
import {
  HostCardDto,
  LaunchpadProjectDto,
  SessionSubagentEntryDto,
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
import { OrbitTheme, resolveJumpToLatestTransition } from '../../theme/OrbitTheme';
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
  StageMarkdownCodeRow,
  StageMarkdownPlainRow,
  StageMarkdownRichRow,
  StageMarkdownTableRow,
  StageNoticeDividerRow,
  StagePromptRow,
  StageRowItemView,
  StageStepGroupRow,
  StageTurnMetaRow,
  resolvePlainRowReuseId,
  resolveRichRowReuseId,
  resolveStepGroupReuseId,
  resolveTurnMetaReuseId
} from './StageRowViews';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';

const USER_UPWARD_BREAK_VP: number = 8;
const JUMP_BTN_SHOW_DISTANCE_VP: number = 64;
const JUMP_BTN_HIDE_DISTANCE_VP: number = 24;
const HEADER_SCROLL_ENTER_OFFSET_VP: number = 8;
const HEADER_SCROLL_EXIT_OFFSET_VP: number = 2;
const WAVE_VISIBLE_AREA_RATIOS: number[] = [0.0, 0.01];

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
  awaitingSubagentCount: number;
  firstAwaitingSubagent: SessionSubagentEntryDto | null;
  leadingSymbol: Resource | null;
  label: Resource | null;
  extraLabels: Resource[];
}

const EMPTY_ACTIVITY_WAVE_SUMMARY: StageActivityWaveSummary = {
  hasContent: false,
  isWarning: false,
  openSubagents: false,
  awaitingSubagentCount: 0,
  firstAwaitingSubagent: null,
  leadingSymbol: null,
  label: null,
  extraLabels: []
};

@ComponentV2
struct StageActivityWaveRow {
  @Param @Require label: Resource;
  @Param extraLabels: Resource[] = [];
  @Param @Require leadingSymbol: Resource;
  @Param isWarning: boolean = false;
  @Param shouldShimmer: boolean = false;
  @Param appBackgroundSeq: number = 0;
  @Param isModalOpen: boolean = false;
  @Event onAction: () => void = (): void => {};

  @Local private shimmerOpacity: number = 0.95;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private isAttached: boolean = false;
  private isVisibleOnScreen: boolean = true;
  private shimmerRunning: boolean = false;
  private shimmerTimerId: number = -1;
  private pausedByBackgroundSeq: number = -1;

  aboutToAppear(): void {
    this.isAttached = true;
    this.scheduleShimmerSync();
  }

  aboutToDisappear(): void {
    this.isAttached = false;
    this.stopShimmerDirect();
  }

  @Monitor('shouldShimmer', 'isModalOpen')
  onShimmerGateChanged(_mon: IMonitor): void {
    if (this.shouldShimmer && !this.isModalOpen && !this.store.isInBackgroundMode()) {
      this.pausedByBackgroundSeq = -1;
    }
    this.scheduleShimmerSync();
  }

  @Monitor('appBackgroundSeq')
  onAppBackgroundSeqChanged(_mon: IMonitor): void {
    this.pausedByBackgroundSeq = this.appBackgroundSeq;
    this.stopShimmerDirect();
  }

  private clearShimmerTimer(): void {
    if (this.shimmerTimerId !== -1) {
      clearTimeout(this.shimmerTimerId);
      this.shimmerTimerId = -1;
    }
  }

  private isShimmerEligible(): boolean {
    return (
      this.isAttached &&
      this.isVisibleOnScreen &&
      this.shouldShimmer &&
      !this.isWarning &&
      !this.isModalOpen &&
      !this.store.isInBackgroundMode() &&
      this.pausedByBackgroundSeq !== this.appBackgroundSeq
    );
  }

  private stopShimmerDirect(): void {
    this.clearShimmerTimer();
    this.shimmerRunning = false;
    if (this.shimmerOpacity !== 0.95) {
      this.shimmerOpacity = 0.95;
    }
  }

  private scheduleShimmerSync(): void {
    this.clearShimmerTimer();
    if (!this.isShimmerEligible()) {
      this.stopShimmerDirect();
      return;
    }
    if (this.shimmerRunning) {
      return;
    }
    // Always defer starting implicit animation out of `@Monitor` / `onAppear` / Measure passes.
    this.shimmerTimerId = setTimeout((): void => {
      this.shimmerTimerId = -1;
      this.startShimmerDeferred();
    }, 0);
  }

  private startShimmerDeferred(): void {
    if (!this.isShimmerEligible() || this.shimmerRunning) {
      return;
    }
    this.shimmerRunning = true;
    this.shimmerOpacity = 0.95;
    try {
      const uiCtx: UIContext = this.getUIContext();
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
              this.shimmerOpacity = 0.5;
            });
          } catch (_syncErr) {
            this.shimmerOpacity = 0.5;
          }
        }
      );
    } catch (_err) {
      this.shimmerRunning = false;
      this.shimmerOpacity = 0.95;
    }
  }

  private effectiveContentOpacity(): number {
    return !this.isWarning && this.shouldShimmer && !this.isModalOpen
      ? this.shimmerOpacity
      : 1.0;
  }

  private extraSpanParts(): ResourceStr[] {
    const parts: ResourceStr[] = [];
    for (let i = 0; i < this.extraLabels.length; i++) {
      parts.push(' · ');
      parts.push(this.extraLabels[i]);
    }
    return parts;
  }

  build() {
    Row({ space: OrbitTokens.SPACE_XS }) {
      SymbolGlyph(this.leadingSymbol)
        .fontSize(13)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([
          this.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted
        ])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .opacity(this.effectiveContentOpacity())
        .flexShrink(0)
        .accessibilityLevel('no')

      Text() {
        Span(this.label)
        ForEach(
          this.extraSpanParts(),
          (part: ResourceStr): void => {
            Span(part)
              .fontColor(ORBIT_COLOR.fgMuted)
          },
          (_part: ResourceStr, idx: number): string => `wave_extra_${this.extraLabels.length}_${idx}`
        )
      }
        .attributeModifier(
          orbitTextMeta(
            this.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted,
            FontWeight.Medium
          )
        )
        .fontFeature('"tnum" 1')
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .opacity(this.effectiveContentOpacity())
        .layoutWeight(1)

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(11)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([
          this.isWarning ? ORBIT_COLOR.statusWarning : ORBIT_COLOR.fgMuted
        ])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .opacity(this.isWarning ? 0.9 : 0.72)
        .flexShrink(0)
        .accessibilityLevel('no')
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
    .accessibilityText(this.label)
    .onAppear((): void => {
      this.isAttached = true;
      if (!this.store.isInBackgroundMode()) {
        this.pausedByBackgroundSeq = -1;
      }
      this.scheduleShimmerSync();
    })
    .onDisAppear((): void => {
      this.isAttached = false;
      this.stopShimmerDirect();
    })
    .onVisibleAreaChange(
      WAVE_VISIBLE_AREA_RATIOS,
      (isExpanding: boolean, currentRatio: number): void => {
        const visible = currentRatio > 0;
        this.isVisibleOnScreen = visible;
        if (!visible) {
          this.stopShimmerDirect();
          return;
        }
        if (isExpanding && !this.store.isInBackgroundMode()) {
          this.pausedByBackgroundSeq = -1;
        }
        this.scheduleShimmerSync();
      }
    )
    .onClick((): void => {
      guardClickAgainstDrawerSwipe((): void => {
        this.onAction();
      });
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
  }
}

const STAGE_LOADING_SPINNER_DELAY_MS: number = 120;
const STAGE_INITIAL_CATCHUP_TIMEOUT_MS: number = 2500;
let cachedStageRevealTransition: TransitionEffect | null = null;

function resolveStageRevealTransition(animate: boolean): TransitionEffect {
  if (!animate) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedStageRevealTransition === null) {
    cachedStageRevealTransition = TransitionEffect.asymmetric(
      TransitionEffect.OPACITY.animation({
        duration: 120,
        curve: Curve.EaseOut
      }),
      TransitionEffect.IDENTITY
    );
  }
  return cachedStageRevealTransition;
}

@ComponentV2
export struct StreamStage {
  @Param topHeaderInsetVp: number = 0;
  @Param bottomDockInsetVp: number = 0;
  @Param listScroller: Scroller = new Scroller();
  @Event onScrolledFromTopChange: (scrolled: boolean, immediate?: boolean) => void = (
    _scrolled: boolean,
    _immediate?: boolean
  ): void => {};

  @Local private showJumpToLatestBtn: boolean = false;
  @Local private awaitingInitialCatchup: boolean = false;
  @Local private showDeferredLoadingSpinner: boolean = false;
  @Local private shouldAnimateContentReveal: boolean = false;
  private loadingSpinnerTimerId: number = -1;
  private initialCatchupTimerId: number = -1;
  private stageHydrationSeq: number = 0;
  @Local private isScrolledAwayFromBottom: boolean = false;
  @Local private isScrollBarScrubbing: boolean = false;
  @Local private showLoadOlderBar: boolean = false;
  @Local private loadOlderBarAtTopBand: boolean = false;
  @Local private projectMenuOpen: boolean = false;
  @Local private hostMenuOpen: boolean = false;
  @Local private execMenuOpen: boolean = false;
  @Local manualPairUri: string = '';

  // Non-reactive scroll & motion tracking fields — updated in callbacks without triggering `build()`!
  private readonly pairWelcomeScroller: Scroller = new Scroller();
  private readonly draftWelcomeScroller: Scroller = new Scroller();
  private firstVisibleIndex: number = 0;
  private lastVisibleIndex: number = 0;
  private viewportHeightVp: number = 0;
  private atBottomEdge: boolean = true;
  private lastReportedScrolledFromTop: boolean = false;
  private pendingInitialHeaderVeilSnap: boolean = true;
  private isUserDraggingUpward: boolean = false;
  private userDragAccumY: number = 0;
  private mountedListKey: string = '';
  private lastWasGeneratingActive: boolean = false;
  private lastKnownActiveTurnKey: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private isAutoAnchoringDockResize: boolean = false;
  private isAutoAnchoringViewportResize: boolean = false;
  private dockResizeTimerId: number = -1;
  private viewportResizeTimerId: number = -1;
  private pendingOlderHostId: string = '';
  private pendingOlderAgentId: string = '';
  private pendingOlderAnchorKey: string = '';
  private pendingOlderAnchorRowIdx: number = -1;
  private pendingOlderAnchorTopMarginVp: number = 0;
  private pendingOlderPrevFirstKey: string = '';
  private pendingOlderPrevOldestSeq: number = 0;
  private pendingOlderOffsetY: number = 0;
  private pendingOlderDriftY: number = 0;
  private pendingOlderRestoreActive: boolean = false;
  private pendingOlderSawLoading: boolean = false;
  private pendingOlderGen: number = 0;
  private consecutiveNoProgressOlderLoads: number = 0;
  private olderLoadArmedByUserDrag: boolean = false;
  private isUserDraggingList: boolean = false;
  private initialBottomScrollPending: boolean = true;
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
      if (this.hasUserScrolledUp || this.isUserDraggingUpward) {
        this.setAtBottomEdge(false);
      } else if (atBottom) {
        this.setAtBottomEdge(true);
        this.lastVisibleIndex = this.lastListItemIndex();
      } else if (this.isGeneratingActive || this.resolvedActiveTurnKey.length > 0) {
        // Streaming content or async layout grew past target during settle — preserve follow intent
        // while the user has not explicitly scrolled up.
        this.setAtBottomEdge(true);
      } else {
        this.setAtBottomEdge(false);
      }
      const snapNow = this.pendingInitialHeaderVeilSnap;
      this.syncScrolledFromTopState(snapNow);
      this.pendingInitialHeaderVeilSnap = false;
      this.syncJumpToLatestVisibility();
      this.syncLoadOlderBarVisibility();
    },
    onCancelled: (): void => {
      if (!this.isAlive || this.activeSessionListKey !== this.bottomJumpExpectedKey) {
        return;
      }
      this.pendingInitialHeaderVeilSnap = false;
      if (this.hasUserScrolledUp || this.isUserDraggingUpward) {
        this.setAtBottomEdge(false);
      }
      this.syncJumpToLatestVisibility();
    }
  });

  aboutToAppear(): void {
    this.isAlive = true;
    this.lastWasGeneratingActive = this.isGeneratingActive;
    this.lastKnownActiveTurnKey = this.resolvedActiveTurnKey;
    this.syncActiveTurnKeyToSession();
    this.syncStageHydrationState(true);
  }

  private clearStageHydrationTimers(resetWait: boolean): void {
    if (this.loadingSpinnerTimerId !== -1) {
      clearTimeout(this.loadingSpinnerTimerId);
      this.loadingSpinnerTimerId = -1;
    }
    if (this.initialCatchupTimerId !== -1) {
      clearTimeout(this.initialCatchupTimerId);
      this.initialCatchupTimerId = -1;
    }
    if (resetWait && this.awaitingInitialCatchup) {
      this.awaitingInitialCatchup = false;
    }
    if (this.showDeferredLoadingSpinner) {
      this.showDeferredLoadingSpinner = false;
    }
  }

  private resolveExpectedActiveLatestSeq(): number {
    const hostId = this.fleetStore.selectedHostId;
    const agentId = this.store.selectedAgentId;
    const session = this.stageStore.activeSession;
    let expected = session !== null ? session.latestSeq : 0;
    const cur = this.store.currentAgent;
    if (cur !== null && cur.agent_id === agentId && cur.latest_seq > expected) {
      expected = cur.latest_seq;
    }
    if (session !== null && session.agent !== null && session.agent.latest_seq > expected) {
      expected = session.agent.latest_seq;
    }
    if (expected === 0 && hostId.length > 0 && agentId.length > 0) {
      const card = this.store.findAgentCardOnHost(hostId, agentId);
      if (card !== null && card.latest_seq > expected) {
        expected = card.latest_seq;
      }
    }
    return expected;
  }

  private armDeferredLoadingSpinner(expectedSeq: number): void {
    if (this.showDeferredLoadingSpinner || this.loadingSpinnerTimerId !== -1) {
      return;
    }
    this.loadingSpinnerTimerId = setTimeout((): void => {
      this.loadingSpinnerTimerId = -1;
      if (
        this.isAlive &&
        this.stageHydrationSeq === expectedSeq &&
        this.store.stageRows.length === 0 &&
        this.isNonDraftSessionLoading
      ) {
        this.showDeferredLoadingSpinner = true;
      }
    }, STAGE_LOADING_SPINNER_DELAY_MS);
  }

  private syncStageHydrationState(isNewSession: boolean): void {
    if (isNewSession) {
      this.stageHydrationSeq += 1;
      this.shouldAnimateContentReveal = false;
      this.clearStageHydrationTimers(true);
    }
    if (!this.isAlive || !this.hasHosts || this.isDraftSession()) {
      this.shouldAnimateContentReveal = false;
      this.clearStageHydrationTimers(true);
      return;
    }
    if (this.store.stageRows.length > 0) {
      this.clearStageHydrationTimers(true);
      return;
    }
    const session = this.stageStore.activeSession;
    const hostId = this.fleetStore.selectedHostId;
    const agentId = this.store.selectedAgentId;
    const isOnline = hostId.length > 0 && this.store.isHostOnlineForHydration(hostId);
    const expectedSeq = this.resolveExpectedActiveLatestSeq();
    const needsBaseLoad =
      session === null ||
      session.loadingOlder ||
      session.totalTurnCount > 0 ||
      (session.revision === 0 && session.commitRevision === 0 && session.agent === null);
    // Rust `ensure_stage_fresh_and_read` returns `revision = 1, turns = []` with `latest_seq`
    // falling back to `card.latest_seq` before daemon `TimelineCatchup` returns; hold the loading
    // state (bounded by `STAGE_INITIAL_CATCHUP_TIMEOUT_MS`) instead of flashing `stage_session_empty`.
    const expectsRemoteCatchup = isOnline && agentId.length > 0 && expectedSeq > 0;
    const seq = this.stageHydrationSeq;

    if (isNewSession) {
      if (needsBaseLoad || expectsRemoteCatchup) {
        this.awaitingInitialCatchup = true;
        this.shouldAnimateContentReveal = true;
        this.armDeferredLoadingSpinner(seq);
        this.initialCatchupTimerId = setTimeout((): void => {
          this.initialCatchupTimerId = -1;
          if (!this.isAlive || this.stageHydrationSeq !== seq) {
            return;
          }
          this.awaitingInitialCatchup = false;
          if (!this.isNonDraftSessionLoading && this.showDeferredLoadingSpinner) {
            this.showDeferredLoadingSpinner = false;
          }
        }, STAGE_INITIAL_CATCHUP_TIMEOUT_MS);
      }
      return;
    }

    if (this.awaitingInitialCatchup && !needsBaseLoad && !expectsRemoteCatchup) {
      this.clearStageHydrationTimers(true);
      return;
    }
    if (needsBaseLoad || this.awaitingInitialCatchup) {
      this.shouldAnimateContentReveal = true;
      this.armDeferredLoadingSpinner(seq);
    } else if (this.showDeferredLoadingSpinner || this.loadingSpinnerTimerId !== -1) {
      this.clearStageHydrationTimers(false);
    }
  }

  private clearResizeTimers(): void {
    if (this.dockResizeTimerId !== -1) {
      clearTimeout(this.dockResizeTimerId);
      this.dockResizeTimerId = -1;
    }
    if (this.viewportResizeTimerId !== -1) {
      clearTimeout(this.viewportResizeTimerId);
      this.viewportResizeTimerId = -1;
    }
    this.isAutoAnchoringDockResize = false;
    this.isAutoAnchoringViewportResize = false;
  }

  private isAutoAnchoringResize(): boolean {
    return this.isAutoAnchoringDockResize || this.isAutoAnchoringViewportResize;
  }

  private setAtBottomEdge(next: boolean): void {
    this.atBottomEdge = next;
    const away = !next && this.store.stageRows.length > 0;
    if (this.isScrolledAwayFromBottom !== away) {
      this.isScrolledAwayFromBottom = away;
    }
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.mountedListKey = '';
    this.isScrollBarScrubbing = false;
    this.bottomSettler.cancel();
    this.projectMenuOpen = false;
    this.hostMenuOpen = false;
    this.execMenuOpen = false;
    this.isUserDraggingUpward = false;
    this.isUserDraggingList = false;
    this.userDragAccumY = 0;
    this.clearResizeTimers();
    this.clearStageHydrationTimers(true);
    this.clearPendingOlderAnchor();
    this.reportScrolledFromTop(false, true);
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

  @Computed
  get isNonDraftSessionLoading(): boolean {
    if (this.isDraftSession()) {
      return false;
    }
    const _rev =
      this.stageStore.activeRevision +
      this.stageStore.activeCommitRevision +
      this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    if (this.awaitingInitialCatchup) {
      return true;
    }
    const session = this.stageStore.activeSession;
    if (session === null) {
      return true;
    }
    if (session.loadingOlder || session.totalTurnCount > 0) {
      return true;
    }
    return session.revision === 0 && session.commitRevision === 0 && session.agent === null;
  }

  private effectiveTopStartOffsetVp(): number {
    return Math.max(0, this.topHeaderInsetVp) + (this.store.stageHasOlderHistory ? OrbitTokens.HIT_MIN : 0);
  }

  private reportScrolledFromTop(scrolled: boolean, immediate: boolean = false): void {
    if (scrolled !== this.lastReportedScrolledFromTop) {
      this.lastReportedScrolledFromTop = scrolled;
      this.onScrolledFromTopChange(scrolled, immediate);
    }
  }

  private syncWelcomeScrollFromTop(scroller: Scroller, immediate: boolean = false): void {
    let scrolled = false;
    try {
      const off = scroller.currentOffset();
      if (off !== undefined && Number.isFinite(off.yOffset)) {
        scrolled = this.lastReportedScrolledFromTop
          ? off.yOffset > HEADER_SCROLL_EXIT_OFFSET_VP
          : off.yOffset >= HEADER_SCROLL_ENTER_OFFSET_VP;
      }
    } catch (_err) {
      scrolled = false;
    }
    this.reportScrolledFromTop(scrolled, immediate);
  }

  private syncScrolledFromTopState(immediate: boolean = false): void {
    const rowCount = this.store.stageRows.length;
    let scrolled = false;
    if (rowCount > 0 && !this.isDraftSession()) {
      if (this.firstVisibleIndex > 0) {
        scrolled = true;
      } else {
        try {
          // Compare row 0 against `topHeaderInsetVp` (NOT `+ HIT_MIN`) so the header blur veil
          // activates only once real content reaches the header edge, with `-8/-2vp` hysteresis.
          const headerBottomY = Math.max(0, this.topHeaderInsetVp);
          const rect0 = this.listScroller.getItemRect(0);
          if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
            scrolled = this.lastReportedScrolledFromTop
              ? rect0.y < headerBottomY - HEADER_SCROLL_EXIT_OFFSET_VP
              : rect0.y <= headerBottomY - HEADER_SCROLL_ENTER_OFFSET_VP;
          } else {
            const offset = this.listScroller.currentOffset();
            if (offset !== undefined && Number.isFinite(offset.yOffset)) {
              const reservedTop = this.store.stageHasOlderHistory ? OrbitTokens.HIT_MIN : 0;
              const enterY = reservedTop + HEADER_SCROLL_ENTER_OFFSET_VP;
              const exitY = reservedTop + HEADER_SCROLL_EXIT_OFFSET_VP;
              scrolled = this.lastReportedScrolledFromTop
                ? offset.yOffset > exitY
                : offset.yOffset >= enterY;
            }
          }
        } catch (_err) {
          scrolled = false;
        }
      }
    }
    this.reportScrolledFromTop(scrolled, immediate);
  }

  private computeDistanceFromBottomVp(): number {
    const count = this.store.stageRowsDataSource.totalCount();
    if (count === 0) {
      return 0;
    }
    if (this.isListAtBottomSafely()) {
      return 0;
    }
    if (this.lastVisibleIndex < count - 1) {
      return Number.POSITIVE_INFINITY;
    }
    if (this.viewportHeightVp <= 0) {
      return Number.POSITIVE_INFINITY;
    }
    try {
      const footerRect = this.listScroller.getItemRect(count);
      if (
        footerRect !== undefined &&
        Number.isFinite(footerRect.y) &&
        Number.isFinite(footerRect.height) &&
        footerRect.height > 0
      ) {
        return Math.max(0, (footerRect.y + footerRect.height) - this.viewportHeightVp);
      }
    } catch (_err) {
      // Fallback to measuring last real row below.
    }
    try {
      const lastRowRect = this.listScroller.getItemRect(count - 1);
      if (
        lastRowRect !== undefined &&
        Number.isFinite(lastRowRect.y) &&
        Number.isFinite(lastRowRect.height) &&
        lastRowRect.height > 0
      ) {
        return Math.max(
          0,
          (lastRowRect.y + lastRowRect.height + this.effectiveFooterSpacerHeightVp()) -
            this.viewportHeightVp
        );
      }
    } catch (_err) {
      // Fall through to offscreen distance.
    }
    return Number.POSITIVE_INFINITY;
  }

  private syncJumpToLatestVisibility(): void {
    const rowCount = this.store.stageRows.length;
    const away = rowCount > 0 && !this.atBottomEdge;
    if (this.isScrolledAwayFromBottom !== away) {
      this.isScrolledAwayFromBottom = away;
    }
    if (rowCount === 0 || this.bottomSettler.isActive()) {
      if (this.showJumpToLatestBtn) {
        this.showJumpToLatestBtn = false;
      }
      return;
    }
    if (
      this.atBottomEdge &&
      !this.hasUserScrolledUp &&
      (this.lastVisibleIndex >= this.lastRealRowListIndex() ||
        this.isGeneratingActive ||
        this.initialBottomScrollPending ||
        this.isAutoAnchoringResize())
    ) {
      if (this.showJumpToLatestBtn) {
        this.showJumpToLatestBtn = false;
      }
      return;
    }
    // Keep auto-follow break responsive (~8vp), while gating Jump-to-latest button visibility
    // with `64vp` show / `24vp` hide hysteresis so micro-drags never flash the floating button.
    const distVp = this.computeDistanceFromBottomVp();
    const nextShow = this.showJumpToLatestBtn
      ? distVp > JUMP_BTN_HIDE_DISTANCE_VP
      : distVp >= JUMP_BTN_SHOW_DISTANCE_VP;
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
    if (this.initialBottomScrollPending && !this.hasUserScrolledUp) {
      return false;
    }
    try {
      const rect0 = this.listScroller.getItemRect(0);
      if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
        // Aligned with `HEADER_SCROLL_ENTER_OFFSET_VP` (8vp) so top-band "Load earlier" never
        // overlaps with the header blur veil (`rect0.y <= topHeaderInsetVp - 8`).
        return rect0.y >= this.effectiveTopStartOffsetVp() - HEADER_SCROLL_ENTER_OFFSET_VP;
      }
      // Item 0 is not yet laid out in the viewport (e.g., initial bottom mount).
      return false;
    } catch (_err) {
      return false;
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
      // Hide floating top spinner pill if user explicitly jumped back to the bottom (clearing
      // pendingOlderAnchorKey) while a remote older-history request is still winding down.
      const shouldShowLoading =
        atTop ||
        this.pendingOlderAnchorKey.length > 0 ||
        this.hasUserScrolledUp ||
        !this.atBottomEdge;
      if (this.showLoadOlderBar !== shouldShowLoading) {
        this.showLoadOlderBar = shouldShowLoading;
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
      this.stageStore.activeAuxRevision +
      this.store.panelDataRevision +
      this.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length +
      this.store.stageSubagents.length +
      this.store.conditionalTimers.length +
      this.store.goalRuns.length +
      this.store.dismissedGoalIds.length;
    if (_rev < 0 || this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0) {
      return EMPTY_ACTIVITY_WAVE_SUMMARY;
    }
    let awaitingSubagents = 0;
    let firstAwaiting: SessionSubagentEntryDto | null = null;
    let runningSubagents = 0;
    const subs = this.store.getScopedSubagentsForSession(
      this.store.selectedHostId,
      this.store.selectedAgentId
    );
    for (let i = 0; i < subs.length; i++) {
      const st = subs[i].status.toLowerCase();
      if (st === 'awaiting_permission') {
        if (firstAwaiting === null) {
          firstAwaiting = subs[i];
        }
        awaitingSubagents += 1;
      } else if (isSubagentActiveStatus(st)) {
        runningSubagents += 1;
      }
    }
    // Desktop foreground suppression rule: awaiting-permission subagents ALWAYS surface immediately;
    // when foreground is idle, combine ALL active background categories (running subagents,
    // background tasks, armed timers, standalone goal) instead of early-returning only one.
    const labels: Resource[] = [];
    let leadingSymbol: Resource | null = null;
    let isWarning = false;
    let openSubagents = false;

    if (awaitingSubagents > 0) {
      isWarning = true;
      openSubagents = true;
      leadingSymbol = $r('sys.symbol.exclamationmark_triangle');
      labels.push(
        awaitingSubagents === 1
          ? $r('app.string.stage_activity_awaiting_subagents', awaitingSubagents)
          : $r('app.string.stage_activity_awaiting_subagents_plural', awaitingSubagents)
      );
    }

    if (!this.isGeneratingActive) {
      if (runningSubagents > 0) {
        if (leadingSymbol === null) {
          leadingSymbol = $r('sys.symbol.person_2');
          openSubagents = true;
        }
        labels.push(
          runningSubagents === 1
            ? $r('app.string.stage_activity_running_subagents', runningSubagents)
            : $r('app.string.stage_activity_running_subagents_plural', runningSubagents)
        );
      }

      const activeCard = this.store.currentAgent;
      const bgTasks = activeCard !== null && activeCard.waiting_on !== undefined && activeCard.waiting_on !== null
        ? activeCard.waiting_on.background_tasks
        : 0;
      if (bgTasks > 0) {
        if (leadingSymbol === null) {
          leadingSymbol = $r('sys.symbol.clock');
        }
        labels.push(
          bgTasks === 1
            ? $r('app.string.stage_activity_background_tasks', bgTasks)
            : $r('app.string.stage_activity_background_tasks_plural', bgTasks)
        );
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
        if (leadingSymbol === null) {
          leadingSymbol = $r('sys.symbol.clock');
        }
        labels.push(
          armedTimers === 1
            ? $r('app.string.stage_activity_timers', armedTimers)
            : $r('app.string.stage_activity_timers_plural', armedTimers)
        );
      }

      // Suppress duplicate goal row while `ComposerGoalShelf` is actively displaying that goal.
      const activeShelfGoal = this.store.activeSessionGoal();
      let visibleShelfGoalId = '';
      if (
        activeShelfGoal !== null &&
        (activeShelfGoal.status === 'running' || activeShelfGoal.status === 'verifying')
      ) {
        let isDismissed = false;
        for (let d = 0; d < this.store.dismissedGoalIds.length; d++) {
          if (this.store.dismissedGoalIds[d] === activeShelfGoal.goal_id) {
            isDismissed = true;
            break;
          }
        }
        if (!isDismissed) {
          visibleShelfGoalId = activeShelfGoal.goal_id;
        }
      }
      const goals = this.store.goalRuns;
      for (let i = 0; i < goals.length; i++) {
        const g = goals[i];
        if (
          g.agent_id === this.store.selectedAgentId &&
          (g.status === 'running' || g.status === 'verifying') &&
          g.goal_id !== visibleShelfGoalId
        ) {
          if (leadingSymbol === null) {
            leadingSymbol = $r('sys.symbol.dart_target');
          }
          labels.push($r('app.string.stage_activity_goal'));
          break;
        }
      }
    }

    if (labels.length === 0 || leadingSymbol === null) {
      return EMPTY_ACTIVITY_WAVE_SUMMARY;
    }
    return {
      hasContent: true,
      isWarning: isWarning,
      openSubagents: openSubagents,
      awaitingSubagentCount: awaitingSubagents,
      firstAwaitingSubagent: firstAwaiting,
      leadingSymbol: leadingSymbol,
      label: labels[0],
      extraLabels: labels.slice(1)
    };
  }

  @Computed
  get activityWaveShouldShimmer(): boolean {
    const _rev =
      this.store.appBackgroundSeq +
      this.fleetStore.hostDetailRevision +
      this.stageStore.activeAuxRevision;
    if (_rev < 0) {
      return false;
    }
    const summary = this.activityWaveSummary;
    return (
      summary.hasContent &&
      !summary.isWarning &&
      !this.shellStore.reducedMotion &&
      this.shellStore.modalRoute === null &&
      !this.store.isInBackgroundMode()
    );
  }

  private openAwaitingSubagentApproval(): void {
    const summary = this.activityWaveSummary;
    if (summary.awaitingSubagentCount === 1 && summary.firstAwaitingSubagent !== null) {
      this.store.inspectSubagent(summary.firstAwaitingSubagent);
    } else {
      this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
    }
    this.store.triggerHapticPreset('selection');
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
    // PLUS strictly more than `bottomFeatherHeightVp()` (32vp) so the bottom gradient veil and
    // Jump-to-Latest FAB NEVER obscure StageActivityWaveRow or the final turn row at rest.
    if (this.bottomDockInsetVp > 0) {
      return Math.max(
        148,
        this.bottomDockInsetVp + OrbitTokens.HEADER_FEATHER_TAIL_VP + OrbitTokens.SPACE_LG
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
      this.userDragAccumY = 0;
    }
    this.setAtBottomEdge(true);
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
    if (this.hasUserScrolledUp || this.store.stageRowsDataSource.totalCount() === 0) {
      return;
    }
    this.initialBottomScrollPending = false;
    this.scrollToBottomSafely(false, true);
  }

  private bottomFeatherHeightVp(): number {
    return this.bottomDockInsetVp > 0
      ? this.bottomDockInsetVp + OrbitTokens.HEADER_FEATHER_TAIL_VP
      : 0;
  }

  @Computed
  get bottomFeatherColorStops(): Array<[ResourceColor, number]> {
    const taper = OrbitTokens.HEADER_FEATHER_TAIL_VP; // 32vp smooth taper matching topHeaderVeilColors
    const totalH = this.bottomDockInsetVp > 0 ? this.bottomDockInsetVp + taper : 0;
    if (totalH <= 0) {
      return [
        [ORBIT_COLOR.canvasTransparent, 0.0],
        [ORBIT_COLOR.headerVeil22, 0.08],
        [ORBIT_COLOR.headerVeil56, 0.16],
        [ORBIT_COLOR.headerVeil84, 0.26],
        [ORBIT_COLOR.headerVeil96, 0.48],
        [ORBIT_COLOR.canvas, 1.0]
      ];
    }
    const tail22Stop = Math.max(0.03, Math.min(0.20, 9 / totalH));
    const mid56Stop = Math.max(tail22Stop + 0.03, Math.min(0.36, 18 / totalH));
    const edge84Stop = Math.max(mid56Stop + 0.04, Math.min(0.54, (taper - 2) / totalH));
    const body96Stop = Math.max(edge84Stop + 0.06, Math.min(0.86, (taper + 22) / totalH));
    return [
      [ORBIT_COLOR.canvasTransparent, 0.0],
      [ORBIT_COLOR.headerVeil22, tail22Stop],
      [ORBIT_COLOR.headerVeil56, mid56Stop],
      [ORBIT_COLOR.headerVeil84, edge84Stop],
      [ORBIT_COLOR.headerVeil96, body96Stop],
      [ORBIT_COLOR.canvas, 1.0]
    ];
  }

  @Monitor('bottomDockInsetVp')
  onBottomDockInsetChanged(_mon: IMonitor): void {
    if (
      (this.atBottomEdge || this.isGeneratingActive) &&
      !this.hasUserScrolledUp &&
      !this.isUserDraggingUpward &&
      this.store.stageRows.length > 0 &&
      this.pendingOlderAnchorKey.length === 0 &&
      !this.isApplyingOlderAnchor &&
      !this.pendingOlderRestoreActive
    ) {
      if (this.isAutoAnchoringDockResize) {
        return;
      }
      this.setAtBottomEdge(true);
      this.isAutoAnchoringDockResize = true;
      this.scrollToBottomSafely(false);
      if (this.dockResizeTimerId !== -1) {
        clearTimeout(this.dockResizeTimerId);
      }
      const expectedKey = this.activeSessionListKey;
      this.dockResizeTimerId = setTimeout((): void => {
        this.dockResizeTimerId = -1;
        this.isAutoAnchoringDockResize = false;
        if (
          this.isAlive &&
          this.activeSessionListKey === expectedKey &&
          this.atBottomEdge &&
          !this.hasUserScrolledUp &&
          !this.isUserDraggingUpward &&
          this.pendingOlderAnchorKey.length === 0 &&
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
        activityState: agent.activity_state,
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
    this.pendingOlderAnchorTopMarginVp = 0;
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderPrevOldestSeq = 0;
    this.pendingOlderOffsetY = 0;
    this.pendingOlderDriftY = 0;
    this.pendingOlderRestoreActive = false;
    this.pendingOlderSawLoading = false;
  }

  private pickBestVisibleAnchorRowIndex(rows: OrbitStageRow[]): number {
    const startIdx = Math.max(0, Math.min(this.firstVisibleIndex, rows.length - 1));
    const endIdx = Math.max(startIdx, Math.min(this.lastVisibleIndex, rows.length - 1));
    const minVisibleY = Math.max(0, this.topHeaderInsetVp);
    let visibleZeroIdx = -1;
    let fallbackNonZeroIdx = -1;
    let fallbackStableIdx = -1;
    // Prefer the first fully on-screen stable row with `i > 0` so prepending older turns does
    // not shift its `turnListIndex === 0` topMarginVp, and upward flings keep it in viewport.
    for (let i = startIdx; i <= endIdx; i++) {
      if (rows[i].rowKey.startsWith('turn-init-')) {
        continue;
      }
      if (fallbackStableIdx < 0) {
        fallbackStableIdx = i;
      }
      if (i > 0 && fallbackNonZeroIdx < 0) {
        fallbackNonZeroIdx = i;
      }
      try {
        const r = this.listScroller.getItemRect(i);
        if (r !== undefined && Number.isFinite(r.y) && r.height > 0 && r.y >= minVisibleY) {
          if (i > 0) {
            return i;
          }
          if (visibleZeroIdx < 0) {
            visibleZeroIdx = i;
          }
        }
      } catch (_err) {
        // Continue scanning visible rows.
      }
    }
    if (visibleZeroIdx >= 0) {
      return visibleZeroIdx;
    }
    if (fallbackNonZeroIdx >= 0) {
      return fallbackNonZeroIdx;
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
    this.pendingOlderAnchorTopMarginVp = rows[safeRowIdx].topMarginVp;
    this.pendingOlderPrevFirstKey = rows[0].rowKey;
    this.pendingOlderPrevOldestSeq = this.store.stageOldestLoadedSeq;
    this.pendingOlderDriftY = 0;
    this.pendingOlderRestoreActive = false;
    this.pendingOlderSawLoading = false;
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
    this.pendingOlderAnchorTopMarginVp = rows[safeRowIdx].topMarginVp;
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
    const curOldestSeq = this.store.stageOldestLoadedSeq;
    const oldestSeqAdvanced =
      this.pendingOlderPrevOldestSeq > 0 &&
      curOldestSeq > 0 &&
      curOldestSeq < this.pendingOlderPrevOldestSeq;
    // Never treat bare row-count growth (tail streaming appends) as older-history prepend.
    if (!forceApply && !headChanged && !anchorShifted && !oldestSeqAdvanced) {
      return false;
    }

    // If an older history page merged exclusively into Turn 0's collapsed step group (advancing
    // `oldestLoadedSeq` without prepending visible rows) OR no rows shifted above a visible anchor
    // (`anchorRowIdx === pendingOlderAnchorRowIdx > 0`), leave the active scroll/fling untouched!
    if (
      (!forceApply && oldestSeqAdvanced && !headChanged && !anchorShifted) ||
      (anchorRowIdx >= 0 && !anchorShifted && this.pendingOlderAnchorRowIdx > 0)
    ) {
      this.consecutiveNoProgressOlderLoads = 0;
      this.olderLoadArmedByUserDrag = false;
      this.clearPendingOlderAnchor();
      this.syncLoadOlderBarVisibility();
      return true;
    }

    const offsetY = this.pendingOlderOffsetY;
    const capturedTopMarginVp = this.pendingOlderAnchorTopMarginVp;
    const expectedHost = this.pendingOlderHostId;
    const expectedAgent = this.pendingOlderAgentId;
    const restoreGen = this.pendingOlderGen + 1;
    this.pendingOlderGen = restoreGen;
    this.pendingOlderHostId = '';
    this.pendingOlderAgentId = '';
    this.pendingOlderAnchorKey = '';
    this.pendingOlderAnchorRowIdx = -1;
    this.pendingOlderAnchorTopMarginVp = 0;
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderPrevOldestSeq = 0;
    this.pendingOlderOffsetY = 0;
    this.pendingOlderDriftY = 0;
    this.pendingOlderSawLoading = false;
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

    const computeTargetY = (freshIdx: number): number => {
      const liveRows = this.store.stageRows;
      const curTopMarginVp =
        freshIdx >= 0 && freshIdx < liveRows.length
          ? liveRows[freshIdx].topMarginVp
          : capturedTopMarginVp;
      const marginDeltaVp = curTopMarginVp - capturedTopMarginVp;
      return offsetY - this.pendingOlderDriftY - marginDeltaVp;
    };

    const finishRestore = (): void => {
      if (this.pendingOlderGen === restoreGen) {
        this.pendingOlderRestoreActive = false;
        this.pendingOlderDriftY = 0;
        this.syncJumpToLatestVisibility();
        this.syncLoadOlderBarVisibility();
        this.syncScrolledFromTopState();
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
      const targetY = computeTargetY(freshListIdx);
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
      const targetY = computeTargetY(freshListIdx);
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
      this.setAtBottomEdge(false);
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
    const loadPromise = this.store.loadOlderHistoryAsync();
    if (this.pendingOlderGen === capturedGen && this.store.stageLoadingOlder) {
      this.pendingOlderSawLoading = true;
    }
    this.syncLoadOlderBarVisibility();
    const inserted = await loadPromise;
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
      this.isAutoAnchoringResize() ||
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

  private anchorPromptRowBeforeCollapse(rowKey: string): void {
    if (rowKey.length === 0 || !this.isAlive) {
      return;
    }
    const rows = this.store.stageRows;
    let rowIdx = -1;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].rowKey === rowKey) {
        rowIdx = i;
        break;
      }
    }
    if (rowIdx < 0) {
      return;
    }
    const headerBottomY = Math.max(0, this.topHeaderInsetVp);
    const targetTopY = headerBottomY + OrbitTokens.SPACE_XS;
    let needsScroll = rowIdx < this.firstVisibleIndex;
    if (!needsScroll) {
      try {
        const rect = this.listScroller.getItemRect(rowIdx);
        if (rect !== undefined && Number.isFinite(rect.y) && rect.height > 0) {
          needsScroll = rect.y < headerBottomY;
        }
      } catch (_err) {
        needsScroll = false;
      }
    }
    if (!needsScroll) {
      return;
    }
    const expectedKey = this.activeSessionListKey;
    this.bottomSettler.cancel();
    const snapPromptToTop = (): void => {
      if (!this.isAlive || this.activeSessionListKey !== expectedKey) {
        return;
      }
      const liveRows = this.store.stageRows;
      let freshIdx = -1;
      for (let i = 0; i < liveRows.length; i++) {
        if (liveRows[i].rowKey === rowKey) {
          freshIdx = i;
          break;
        }
      }
      if (freshIdx < 0) {
        return;
      }
      try {
        const curRect = this.listScroller.getItemRect(freshIdx);
        if (curRect !== undefined && Number.isFinite(curRect.y) && curRect.height > 0) {
          const deltaY = curRect.y - targetTopY;
          if (deltaY < -1.5) {
            this.listScroller.scrollBy(0, deltaY);
          }
        } else {
          this.listScroller.scrollToIndex(freshIdx, false, ScrollAlign.START);
        }
      } catch (_err) {
        try {
          this.listScroller.scrollToIndex(freshIdx, false, ScrollAlign.START);
        } catch (_fallbackErr) {
          // Ignore detached scroller.
        }
      }
      this.syncScrolledFromTopState();
      this.syncJumpToLatestVisibility();
      this.syncLoadOlderBarVisibility();
    };
    snapPromptToTop();
    try {
      this.getUIContext().postFrameCallback(new OlderAnchorFrameCallback(snapPromptToTop));
    } catch (_err) {
      // Immediate snap above already applied.
    }
  }

  @Monitor('stageStore.activeRevision', 'stageStore.activeCommitRevision')
  onStageUpdated(_mon: IMonitor): void {
    if (this.pendingOlderAnchorKey.length > 0 && !this.store.stageLoadingOlder) {
      if (this.restoreCapturedOlderAnchor(false)) {
        this.lastKnownRowCount = this.store.stageRows.length;
        this.lastWasGeneratingActive = this.isGeneratingActive;
        this.lastKnownActiveTurnKey = this.resolvedActiveTurnKey;
        this.syncJumpToLatestVisibility();
        return;
      }
      // Watchdog / remote timeout cleared `stageLoadingOlder` with no head change, anchor shift,
      // or oldestLoadedSeq advance: trip circuit breaker and clear stale anchor so later streaming
      // updates never yank the viewport back to the old top.
      if (
        !this.pendingOlderRestoreActive &&
        this.pendingOlderSawLoading &&
        this.pendingOlderAnchorKey.length > 0
      ) {
        this.consecutiveNoProgressOlderLoads += 1;
        this.olderLoadArmedByUserDrag = false;
        this.clearPendingOlderAnchor();
        this.syncLoadOlderBarVisibility();
      }
    }
    const prevWasGenerating = this.lastWasGeneratingActive;
    const nowGenerating = this.isGeneratingActive;
    const curActiveTurnKey = this.resolvedActiveTurnKey;
    const turnJustCompleted =
      (prevWasGenerating && !nowGenerating) ||
      (this.lastKnownActiveTurnKey.length > 0 && curActiveTurnKey.length === 0);
    this.lastWasGeneratingActive = nowGenerating;
    this.lastKnownActiveTurnKey = curActiveTurnKey;

    const totalRows = this.store.stageRows.length;
    this.syncStageHydrationState(false);
    if (totalRows === 0) {
      this.lastKnownRowCount = 0;
      this.hasUserScrolledUp = false;
      this.isUserDraggingUpward = false;
      this.userDragAccumY = 0;
      this.pendingInitialHeaderVeilSnap = false;
      this.setAtBottomEdge(true);
      this.syncScrolledFromTopState(true);
      this.syncJumpToLatestVisibility();
      this.syncLoadOlderBarVisibility();
      return;
    }

    const wasEmpty = this.lastKnownRowCount === 0 && totalRows > 0;
    const rowsAppended =
      totalRows > this.lastKnownRowCount &&
      this.pendingOlderAnchorKey.length === 0 &&
      !this.pendingOlderRestoreActive;
    this.lastKnownRowCount = totalRows;
    if (wasEmpty && !this.hasUserScrolledUp) {
      this.pendingInitialHeaderVeilSnap = true;
      if (this.mountedListKey === this.activeSessionListKey) {
        this.scheduleInitialScrollToBottom();
      } else {
        this.initialBottomScrollPending = true;
      }
      return;
    }
    // P1-01 & P1-02: allow auto-follow whenever `atBottomEdge && !hasUserScrolledUp` and no
    // older-history anchor is pending (even if a stale remote loadOlder flag was unwinding),
    // including turn completion footer expansion.
    if (
      this.atBottomEdge &&
      !this.hasUserScrolledUp &&
      !this.isUserDraggingUpward &&
      this.pendingOlderAnchorKey.length === 0 &&
      !this.pendingOlderRestoreActive
    ) {
      if (
        this.initialBottomScrollPending ||
        nowGenerating ||
        curActiveTurnKey.length > 0 ||
        turnJustCompleted ||
        rowsAppended ||
        this.lastVisibleIndex >= this.lastRealRowListIndex() ||
        this.isListAtBottomSafely()
      ) {
        this.initialBottomScrollPending = false;
        this.scrollToBottomSafely(false);
      }
    }
    this.syncJumpToLatestVisibility();
    this.syncLoadOlderBarVisibility();
  }

  @Monitor('store.selectedAgentId', 'fleetStore.selectedHostId')
  onSelectedAgentChanged(_mon: IMonitor): void {
    this.bottomSettler.cancel();
    this.clearResizeTimers();
    this.mountedListKey = '';
    this.projectMenuOpen = false;
    this.hostMenuOpen = false;
    this.execMenuOpen = false;
    this.clearPendingOlderAnchor();
    this.hasUserScrolledUp = false;
    this.isUserDraggingUpward = false;
    this.userDragAccumY = 0;
    this.olderLoadArmedByUserDrag = false;
    this.isUserDraggingList = false;
    this.isScrollBarScrubbing = false;
    this.showLoadOlderBar = false;
    this.loadOlderBarAtTopBand = false;
    this.initialBottomScrollPending = true;
    this.pendingInitialHeaderVeilSnap = true;
    this.lastOlderTriggerAtMs = 0;
    this.consecutiveNoProgressOlderLoads = 0;
    this.lastKnownRowCount = this.store.stageRows.length;
    this.lastWasGeneratingActive = this.isGeneratingActive;
    this.lastKnownActiveTurnKey = this.resolvedActiveTurnKey;
    this.firstVisibleIndex = 0;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.setAtBottomEdge(true);
    this.reportScrolledFromTop(false, true);
    this.syncJumpToLatestVisibility();
    this.syncStageHydrationState(true);
    // Initial scroll-to-bottom runs once inside the newly mounted session `List.onAppear`.
  }

  @Monitor('store.isNewSessionDraft')
  onDraftSessionStateChanged(_mon: IMonitor): void {
    this.pendingInitialHeaderVeilSnap = !this.isDraftSession();
    this.reportScrolledFromTop(false, true);
    this.syncStageHydrationState(!this.isDraftSession());
  }

  @Monitor('store.decisionFocusRevision')
  onDecisionFocusRequested(_mon: IMonitor): void {
    this.clearPendingOlderAnchor();
    this.isScrollBarScrubbing = false;
    this.hasUserScrolledUp = false;
    this.isUserDraggingUpward = false;
    this.isUserDraggingList = false;
    this.userDragAccumY = 0;
    this.olderLoadArmedByUserDrag = false;
    this.setAtBottomEdge(true);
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
    Scroll(this.pairWelcomeScroller) {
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
              guardClickAgainstDrawerSwipe((): void => {
                this.store.scanQrAndPair(this.getUIContext().getHostContext());
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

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
                guardClickAgainstDrawerSwipe((): void => {
                  dismissHarmonyKeyboard(this.getUIContext());
                  if (this.manualPairUri.trim().length > 0) {
                    this.store.pairHost(this.manualPairUri.trim());
                    this.manualPairUri = '';
                  }
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          }
          .width('100%')

          Button($r('app.string.stage_discover_local_daemon'))
            .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.fgSecondary, Color.Transparent))
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .onClick((): void => {
              guardClickAgainstDrawerSwipe((): void => {
                this.store.discoverAndPairLocalDaemon();
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
    .onAppear((): void => {
      this.syncWelcomeScrollFromTop(this.pairWelcomeScroller, true);
    })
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
    .onDidScroll((_xOffset: number, _yOffset: number, _scrollState: ScrollState): void => {
      this.syncWelcomeScrollFromTop(this.pairWelcomeScroller, false);
    })
    .onScrollStop((): void => {
      this.syncWelcomeScrollFromTop(this.pairWelcomeScroller, false);
    })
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
    Scroll(this.draftWelcomeScroller) {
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
    .onAppear((): void => {
      this.syncWelcomeScrollFromTop(this.draftWelcomeScroller, true);
    })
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
    .onDidScroll((_xOffset: number, _yOffset: number, _scrollState: ScrollState): void => {
      this.syncWelcomeScrollFromTop(this.draftWelcomeScroller, false);
    })
    .onScrollStop((): void => {
      this.syncWelcomeScrollFromTop(this.draftWelcomeScroller, false);
    })
  }

  @Builder
  private renderNonDraftEmptyState() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.isNonDraftSessionLoading) {
        if (this.showDeferredLoadingSpinner) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            OrbitSpinner({ spinnerSize: 16, tone: 'muted' })
            Text($r('app.string.stage_session_loading'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .textAlign(TextAlign.Center)
          }
          .alignItems(HorizontalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityText($r('app.string.stage_session_loading'))
        }
      } else {
        Text($r('app.string.stage_session_empty'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .textAlign(TextAlign.Center)
      }

      if (this.store.lastError.length > 0) {
        Text(this.store.lastError)
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
          .textAlign(TextAlign.Center)
          .margin({ top: OrbitTokens.SPACE_XS })
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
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
    .onAppear((): void => {
      this.reportScrolledFromTop(false, true);
    })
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
        this.isScrollBarScrubbing = false;
        this.hasUserScrolledUp = false;
        this.isUserDraggingUpward = false;
        this.isUserDraggingList = false;
        this.userDragAccumY = 0;
        this.olderLoadArmedByUserDrag = false;
        this.scrollToBottomSafely(false, true);
        this.syncLoadOlderBarVisibility();
      }
    })
  }

  private resolvedFloatingPillShadow(): ShadowOptions {
    const isDark: boolean = this.store.palette.isDark;
    return {
      radius: OrbitTheme.shadowPx(
        isDark ? OrbitTokens.SHADOW_FAB_RADIUS_DARK_VP : OrbitTokens.SHADOW_FAB_RADIUS_LIGHT_VP
      ),
      color: ORBIT_COLOR.shadowFab,
      offsetX: 0,
      offsetY: OrbitTheme.shadowPx(
        isDark ? OrbitTokens.SHADOW_FAB_OFFSET_Y_DARK_VP : OrbitTokens.SHADOW_FAB_OFFSET_Y_LIGHT_VP
      )
    };
  }

  @Builder
  private renderFloatingAwaitingSubagentPill(): void {
    if (this.activityWaveSummary.awaitingSubagentCount > 0 && this.activityWaveSummary.label !== null) {
      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(13)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.statusWarning])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
            .accessibilityLevel('no')

          Text(this.activityWaveSummary.label as Resource)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)

          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(11)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.statusWarning])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .opacity(0.9)
            .flexShrink(0)
            .accessibilityLevel('no')
        }
        .alignItems(VerticalAlign.Center)
      }
      .constraintSize({
        minHeight: OrbitTokens.CONTROL_PILL_MD,
        maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH
      })
      .responseRegion({
        x: 0,
        y: -Math.max(0, (OrbitTokens.HIT_MIN - OrbitTokens.CONTROL_PILL_MD) / 2),
        width: '100%',
        height: OrbitTokens.HIT_MIN
      })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.overlay)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: ORBIT_COLOR.statusWarning
      })
      .shadow(this.resolvedFloatingPillShadow())
      .accessibilityText(this.activityWaveSummary.label as Resource)
      .transition(resolveJumpToLatestTransition(this.shellStore.reducedMotion))
      .onClick((): void => {
        guardClickAgainstDrawerSwipe((): void => {
          this.openAwaitingSubagentApproval();
        });
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    }
  }

  @Builder
  private renderActivityWaveRow() {
    if (
      this.activityWaveSummary.hasContent &&
      this.activityWaveSummary.label !== null &&
      this.activityWaveSummary.leadingSymbol !== null
    ) {
      StageActivityWaveRow({
        label: this.activityWaveSummary.label as Resource,
        extraLabels: this.activityWaveSummary.extraLabels,
        leadingSymbol: this.activityWaveSummary.leadingSymbol as Resource,
        isWarning: this.activityWaveSummary.isWarning,
        shouldShimmer: this.activityWaveShouldShimmer,
        appBackgroundSeq: this.store.appBackgroundSeq,
        isModalOpen: this.shellStore.modalRoute !== null,
        onAction: (): void => {
          if (this.activityWaveSummary.isWarning) {
            this.openAwaitingSubagentApproval();
          } else if (this.activityWaveSummary.openSubagents) {
            this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
            this.store.triggerHapticPreset('selection');
          } else {
            this.store.openAutomationsSheet();
            this.store.triggerHapticPreset('selection');
          }
        }
      })
    }
  }

  build() {
    if (!this.hasHosts) {
      this.renderPairHostWelcome()
    } else if (!this.hasStageRows) {
      if (this.isDraftSession()) {
        this.renderNewSessionWelcome()
      } else {
        this.renderNonDraftEmptyState()
      }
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
            (sessionListKey: string): void => {
              List({
                space: 0,
                initialIndex: this.initialListBottomIndex(),
                scroller: this.listScroller
              }) {
                LazyForEach(
                  this.store.stageRowsDataSource,
                  (row: OrbitStageRow): void => {
                    ListItem() {
                      // Direct `@ReusableV2` dispatch inside `StreamStage` so all recycled rows
                      // live in `StreamStage`'s persistent RecycleManager pool (wrapping inside a
                      // non-reusable `StageRowItemView` destroys its private pool on every unmount).
                      if (row.kind === 'md_rich') {
                        StageMarkdownRichRow({
                          row: row,
                          hostId: this.store.selectedHostId,
                          cwd: this.store.activeCwd
                        })
                          .reuse({ reuseId: (): string => resolveRichRowReuseId(row) })
                      } else if (row.kind === 'md_plain') {
                        StageMarkdownPlainRow({ row: row })
                          .reuse({ reuseId: (): string => resolvePlainRowReuseId(row) })
                      } else if (row.kind === 'step_group') {
                        StageStepGroupRow({
                          row: row,
                          hostId: this.store.selectedHostId,
                          agentId: this.store.selectedAgentId,
                          cwd: this.store.activeCwd
                        })
                          .reuse({ reuseId: (): string => resolveStepGroupReuseId(row) })
                      } else if (row.kind === 'md_code') {
                        StageMarkdownCodeRow({ row: row })
                          .reuse({ reuseId: (): string => 'md_code' })
                      } else if (row.kind === 'md_table') {
                        StageMarkdownTableRow({
                          row: row,
                          hostId: this.store.selectedHostId,
                          cwd: this.store.activeCwd,
                          inSheet: false
                        })
                          .reuse({ reuseId: (): string => 'md_table' })
                      } else if (row.kind === 'user_prompt') {
                        StagePromptRow({
                          row: row,
                          hostId: this.store.selectedHostId,
                          agentId: this.store.selectedAgentId,
                          cwd: this.store.activeCwd,
                          allowRewind: true,
                          onBeforeCollapse: (): void => {
                            this.anchorPromptRowBeforeCollapse(row.rowKey);
                          }
                        })
                          .reuse({ reuseId: (): string => 'user_prompt' })
                      } else if (row.kind === 'notice_divider') {
                        StageNoticeDividerRow({
                          row: row
                        })
                          .reuse({ reuseId: (): string => `notice_divider:${row.dividerSubKind}` })
                      } else if (row.kind === 'turn_meta') {
                        StageTurnMetaRow({
                          row: row,
                          canForkWorktree: this.canForkWorktreeSession,
                          allowFork: true,
                          hostId: this.store.selectedHostId,
                          cwd: this.store.activeCwd
                        })
                          .reuse({ reuseId: (): string => resolveTurnMetaReuseId(row) })
                      } else {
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
              // Keep rich 8-row offscreen preloading during normal scroll/fling/idle, but shed
              // throwaway offscreen builds while fast-scrubbing the ScrollBar thumb.
              .cachedCount(this.isScrollBarScrubbing ? 1 : 8)
              .maintainVisibleContentPosition(true)
              .width('100%')
              .height('100%')
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: false })
              .onAppear((): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                this.mountedListKey = sessionListKey;
                this.scheduleInitialScrollToBottom();
                this.syncLoadOlderBarVisibility();
                this.syncScrolledFromTopState(this.pendingInitialHeaderVeilSnap);
                if (this.lastReportedScrolledFromTop) {
                  this.pendingInitialHeaderVeilSnap = false;
                }
              })
              .onDisAppear((): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                if (this.mountedListKey === sessionListKey) {
                  this.mountedListKey = '';
                }
                this.isScrollBarScrubbing = false;
                this.isUserDraggingUpward = false;
                this.isUserDraggingList = false;
                this.userDragAccumY = 0;
              })
              .onReachStart((): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                this.syncLoadOlderBarVisibility();
                if (
                  !this.isApplyingOlderAnchor &&
                  !this.isScrollBarScrubbing &&
                  this.olderLoadArmedByUserDrag &&
                  this.hasUserScrolledUp
                ) {
                  this.triggerLoadOlderPreservingAnchor(false);
                }
              })
              .onWillScroll(
                (scrollOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
                  if (sessionListKey !== this.activeSessionListKey) {
                    return;
                  }
                  const isUserScroll = isUserInitiatedScrollSource(scrollSource);
                  const isBarScrub =
                    scrollSource === ScrollSource.SCROLL_BAR && scrollState === ScrollState.Scroll;
                  const isBarRelatedSource =
                    scrollSource === ScrollSource.SCROLL_BAR ||
                    scrollSource === ScrollSource.SCROLL_BAR_FLING ||
                    scrollSource === ScrollSource.EDGE_EFFECT;
                  if (isBarScrub) {
                    if (!this.isScrollBarScrubbing) {
                      this.isScrollBarScrubbing = true;
                    }
                  } else if (
                    this.isScrollBarScrubbing &&
                    (scrollState === ScrollState.Idle || !isBarRelatedSource)
                  ) {
                    this.isScrollBarScrubbing = false;
                  }
                  this.isUserDraggingList = isUserScroll && scrollState === ScrollState.Scroll;
                  if (scrollState === ScrollState.Idle) {
                    this.userDragAccumY = 0;
                    this.isUserDraggingUpward = false;
                  } else if (isUserScroll && scrollOffset !== 0) {
                    if (Math.abs(scrollOffset) > 0.1) {
                      this.pendingInitialHeaderVeilSnap = false;
                    }
                    if (
                      (this.userDragAccumY < 0 && scrollOffset > 0) ||
                      (this.userDragAccumY > 0 && scrollOffset < 0)
                    ) {
                      this.userDragAccumY = scrollOffset;
                    } else {
                      this.userDragAccumY += scrollOffset;
                    }
                  }
                  if (
                    isUserScroll &&
                    (scrollOffset < -1 || this.userDragAccumY <= -2) &&
                    (scrollState === ScrollState.Scroll ||
                      scrollSource === ScrollSource.OTHER_USER_INPUT ||
                      !this.bottomSettler.isActive())
                  ) {
                    this.isUserDraggingUpward = true;
                  } else if (isUserScroll && (scrollOffset > 1 || this.userDragAccumY >= 2)) {
                    this.isUserDraggingUpward = false;
                  }
                  const hasSignificantUserScroll =
                    isUserScroll &&
                    (Math.abs(scrollOffset) > 1 ||
                      Math.abs(this.userDragAccumY) >= USER_UPWARD_BREAK_VP);
                  if (hasSignificantUserScroll) {
                    if (
                      this.pendingOlderAnchorKey.length > 0 &&
                      !this.isApplyingOlderAnchor &&
                      !this.store.stageLoadingOlder &&
                      !this.pendingOlderRestoreActive
                    ) {
                      const liveRows = this.store.stageRows;
                      if (
                        liveRows.length === 0 ||
                        liveRows[0].rowKey === this.pendingOlderPrevFirstKey
                      ) {
                        this.clearPendingOlderAnchor();
                      }
                    }
                    if (
                      (scrollOffset > 4 || this.userDragAccumY >= USER_UPWARD_BREAK_VP) &&
                      (scrollState === ScrollState.Scroll ||
                        scrollSource === ScrollSource.OTHER_USER_INPUT)
                    ) {
                      // Reset no-progress circuit breaker and disarm older-load on explicit downward drag.
                      this.consecutiveNoProgressOlderLoads = 0;
                      this.olderLoadArmedByUserDrag = false;
                    }
                    if (this.userDragAccumY <= -USER_UPWARD_BREAK_VP) {
                      if (
                        scrollState === ScrollState.Scroll ||
                        scrollSource === ScrollSource.OTHER_USER_INPUT
                      ) {
                        // Active finger/scrollbar/wheel upward drag always cancels programmatic bottom settle.
                        this.bottomSettler.cancel();
                        this.hasUserScrolledUp = true;
                        if (this.atBottomEdge) {
                          this.setAtBottomEdge(false);
                        }
                        this.syncJumpToLatestVisibility();
                        // Arm older-history load ONLY during an active user upward drag (never idle / spring settle).
                        // Defer the actual fetch until release while fast-scrubbing the ScrollBar thumb so
                        // prepending pages + anchor measurement never hitches thumb tracking.
                        this.olderLoadArmedByUserDrag = true;
                        if (!isBarScrub) {
                          this.maybeAutoLoadOlder(this.firstVisibleIndex);
                        }
                      } else if (!this.bottomSettler.isActive()) {
                        this.hasUserScrolledUp = true;
                        if (this.atBottomEdge) {
                          this.setAtBottomEdge(false);
                        }
                        this.syncJumpToLatestVisibility();
                      }
                    }
                    if (this.store.keyboardHeightVp > 0) {
                      dismissHarmonyKeyboard(this.getUIContext());
                    }
                  }
                }
              )
              .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                if (scrollState === ScrollState.Idle) {
                  if (this.isScrollBarScrubbing) {
                    this.isScrollBarScrubbing = false;
                  }
                  this.isUserDraggingUpward = false;
                  this.userDragAccumY = 0;
                }
                // Accumulate actual applied scroll delta (post edge/bounce clamping) while restoring older anchor.
                if (
                  this.pendingOlderRestoreActive &&
                  !this.isApplyingOlderAnchor &&
                  Math.abs(scrollOffset) > 0.1
                ) {
                  this.pendingOlderDriftY += scrollOffset;
                }
                if (this.store.stageLoadingOlder) {
                  this.refreshPendingOlderAnchorWhileLoading();
                }
                if (this.firstVisibleIndex === 0 || this.showLoadOlderBar) {
                  this.syncLoadOlderBarVisibility();
                }
                if (!this.atBottomEdge || this.showJumpToLatestBtn || this.hasUserScrolledUp) {
                  this.syncJumpToLatestVisibility();
                }
                if (!this.isScrollBarScrubbing || this.firstVisibleIndex === 0 || !this.lastReportedScrolledFromTop) {
                  this.syncScrolledFromTopState();
                }
              })
              .onScrollStop((): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                if (this.isScrollBarScrubbing) {
                  this.isScrollBarScrubbing = false;
                }
                this.isUserDraggingList = false;
                this.isUserDraggingUpward = false;
                this.userDragAccumY = 0;
                this.syncScrolledFromTopState();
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
                  !this.isAutoAnchoringResize() &&
                  !this.isApplyingOlderAnchor &&
                  !this.pendingOlderRestoreActive &&
                  this.pendingOlderAnchorKey.length === 0 &&
                  this.store.stageRows.length > 0 &&
                  this.isListAtBottomSafely()
                ) {
                  this.setAtBottomEdge(true);
                  this.hasUserScrolledUp = false;
                  this.lastVisibleIndex = this.lastListItemIndex();
                }
                this.syncJumpToLatestVisibility();
                this.syncLoadOlderBarVisibility();
              })
              .onScrollIndex((firstIndex: number, endIndex: number): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                const lastRowIdx = this.lastRealRowListIndex();
                this.firstVisibleIndex = firstIndex;
                this.lastVisibleIndex = endIndex;
                if (
                  !this.isAutoAnchoringResize() &&
                  !this.isApplyingOlderAnchor &&
                  !this.pendingOlderRestoreActive &&
                  this.pendingOlderAnchorKey.length === 0 &&
                  this.store.stageRows.length > 0
                ) {
                  if (
                    endIndex >= lastRowIdx &&
                    !this.isScrollBarScrubbing &&
                    !this.isUserDraggingUpward &&
                    this.isListAtBottomSafely()
                  ) {
                    this.setAtBottomEdge(true);
                    this.hasUserScrolledUp = false;
                  } else if (
                    !this.bottomSettler.isActive() &&
                    (this.hasUserScrolledUp || this.isUserDraggingUpward)
                  ) {
                    this.setAtBottomEdge(false);
                  }
                }
                this.syncJumpToLatestVisibility();
                if (!this.isScrollBarScrubbing || firstIndex === 0 || this.showLoadOlderBar) {
                  this.syncLoadOlderBarVisibility();
                }
                if (!this.isScrollBarScrubbing || firstIndex === 0 || !this.lastReportedScrolledFromTop) {
                  const snapNow = this.pendingInitialHeaderVeilSnap;
                  this.syncScrolledFromTopState(snapNow);
                  if (
                    snapNow &&
                    (this.lastReportedScrolledFromTop ||
                      (!this.bottomSettler.isActive() && !this.initialBottomScrollPending))
                  ) {
                    this.pendingInitialHeaderVeilSnap = false;
                  }
                }
                if (this.store.stageLoadingOlder) {
                  this.refreshPendingOlderAnchorWhileLoading();
                } else if (this.olderLoadArmedByUserDrag && !this.isScrollBarScrubbing) {
                  this.maybeAutoLoadOlder(firstIndex);
                }
              })
              .onReachEnd((): void => {
                if (sessionListKey !== this.activeSessionListKey) {
                  return;
                }
                if (
                  this.isUserDraggingUpward ||
                  this.isScrollBarScrubbing ||
                  this.isApplyingOlderAnchor ||
                  this.pendingOlderRestoreActive
                ) {
                  return;
                }
                this.setAtBottomEdge(true);
                this.hasUserScrolledUp = false;
                this.userDragAccumY = 0;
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
            .animation(
              OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
            )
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
                guardClickAgainstDrawerSwipe((): void => {
                  this.triggerLoadOlderPreservingAnchor(true);
                  this.store.triggerHapticPreset('selection');
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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

        // Keep lightweight bottom-floating container mounted so enter/exit transitions on
        // the awaiting-permission subagent pill and Jump-to-latest button never clip, while
        // preserving horizontal margins clear of the right `16vp` `OrbitInsetScrollBar` gutter.
        Column({ space: OrbitTokens.SPACE_SM }) {
          if (
            !this.store.composerOverlayVisible &&
            this.isScrolledAwayFromBottom &&
            this.activityWaveSummary.awaitingSubagentCount > 0
          ) {
            this.renderFloatingAwaitingSubagentPill()
          }
          if (this.showJumpToLatestBtn && !this.store.composerOverlayVisible) {
            Column() {
              this.renderJumpToLatestButton()
            }
            .width(OrbitTokens.HIT_MIN)
            .height(OrbitTokens.HIT_MIN)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .transition(resolveJumpToLatestTransition(this.shellStore.reducedMotion))
          }
        }
        .alignItems(HorizontalAlign.Center)
        .margin({
          left: OrbitTokens.SPACE_XXL,
          right: OrbitTokens.SPACE_XXL,
          bottom: this.bottomDockInsetVp + OrbitTokens.SPACE_XS
        })
        .animation(
          OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
        )
        .hitTestBehavior(
          !this.store.composerOverlayVisible &&
          (this.showJumpToLatestBtn ||
            (this.isScrolledAwayFromBottom && this.activityWaveSummary.awaitingSubagentCount > 0))
            ? HitTestMode.Transparent
            : HitTestMode.None
        )
        .zIndex(2)
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldArea: Area, newArea: Area): void => {
        const prevH = Number(oldArea.height);
        const nextH = Number(newArea.height);
        if (Number.isFinite(nextH) && nextH > 0) {
          this.viewportHeightVp = nextH;
        }
        if (
          !Number.isFinite(prevH) ||
          !Number.isFinite(nextH) ||
          prevH <= 0 ||
          nextH <= 0
        ) {
          return;
        }
        if (
          nextH < prevH - 4 &&
          (this.atBottomEdge || this.isGeneratingActive) &&
          !this.hasUserScrolledUp &&
          !this.isUserDraggingUpward &&
          this.pendingOlderAnchorKey.length === 0 &&
          !this.isApplyingOlderAnchor &&
          !this.pendingOlderRestoreActive &&
          this.store.stageRows.length > 0
        ) {
          this.setAtBottomEdge(true);
          this.isAutoAnchoringViewportResize = true;
          this.scrollToBottomSafely(false);
          if (this.viewportResizeTimerId !== -1) {
            clearTimeout(this.viewportResizeTimerId);
          }
          const expectedKey = this.activeSessionListKey;
          this.viewportResizeTimerId = setTimeout((): void => {
            this.viewportResizeTimerId = -1;
            this.isAutoAnchoringViewportResize = false;
            if (
              this.isAlive &&
              this.activeSessionListKey === expectedKey &&
              this.atBottomEdge &&
              !this.hasUserScrolledUp &&
              !this.isUserDraggingUpward &&
              this.pendingOlderAnchorKey.length === 0 &&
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
            if (this.isAlive && this.activeSessionListKey === expectedKey) {
              this.syncJumpToLatestVisibility();
              this.syncScrolledFromTopState();
            }
          }, 260);
        } else if (nextH > prevH + 4) {
          if (
            this.store.stageRows.length > 0 &&
            !this.isUserDraggingUpward &&
            !this.isScrollBarScrubbing &&
            !this.isApplyingOlderAnchor &&
            !this.pendingOlderRestoreActive &&
            this.isListAtBottomSafely()
          ) {
            this.setAtBottomEdge(true);
            this.hasUserScrolledUp = false;
            this.userDragAccumY = 0;
            this.lastVisibleIndex = this.lastListItemIndex();
          } else if (
            !this.bottomSettler.isActive() &&
            (this.hasUserScrolledUp || this.isUserDraggingUpward)
          ) {
            this.setAtBottomEdge(false);
          }
          this.syncJumpToLatestVisibility();
          this.syncLoadOlderBarVisibility();
          this.syncScrolledFromTopState();
        }
      })
      .transition(
        resolveStageRevealTransition(
          this.shouldAnimateContentReveal && !this.store.shellStore.reducedMotion
        )
      )
    }
  }
}
