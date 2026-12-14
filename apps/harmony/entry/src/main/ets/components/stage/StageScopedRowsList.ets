import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { LengthMetrics, UIUtils } from '@kit.ArkUI';
import { InlineSpanDto, resolveScopedCwd } from '../../model/OrbitTypes';
import { OrbitInlineSpanModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitStageRow } from '../../model/viewmodels/OrbitStageRows';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { resolveJumpToLatestTransition } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_CONTAINED_SCROLL,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitSurfaceModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitSurface,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import {
  OrbitBottomScrollSettler,
  OrbitCopyIconButton,
  OrbitIcon,
  OrbitInsetScrollBar,
  OrbitJumpToBottomButton,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isListScrollerTrulyAtTop,
  isScrollerTrulyAtBottom,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe,
  shouldSuppressDrawerSwipeClick
} from '../shell/DrawerGestureLogic';
import { DiagramBlockView } from './DiagramBlockView';
import {
  CodeHighlightBox,
  extractRichHeaderSpans,
  MarkdownTableBox,
  OrbitInlineMediaCard,
  OrbitMathBlockCard,
  OrbitPlainQuotableText,
  OrbitQuotableSpanText
} from './RichMarkdownView';
import { StageAgentMessageCard, StageDelegatedDirectiveCard } from './StageAgentMessageCard';
import { StageChangesBar } from './StageChangesBar';
import {
  RelativeTimestampParts,
  StepFoldSliceResult,
  formatRelativeTimestampParts,
  isThoughtOnlyStepGroup,
  resolveStepFoldSlice,
  resolveStepGroupEffectiveExpanded,
  shouldRenderUserPromptAsDelegatedDirective
} from './StageFoldLogic';
import { StagePromptBubble } from './StagePromptBubble';
import { StageStepGroup } from './StageStepGroup';
import {
  EMPTY_STAGE_ACTIVITY_WAVE_MODEL,
  StageActivityWaveModel,
  isAgentCardForegroundRunning,
  summarizeStageActivityWave
} from './StageActivityWaveLogic';
import { StageActivityWaveRow } from './StageActivityWaveRow';

// Copy & Fork are 36vp (`CONTROL_SM`) separated by 4vp (`SPACE_XS`) => 40vp center-to-center.
// Symmetric `[-2, 38]` and `[38, 78]` regions expose full 40x40vp hit targets with zero overlap.
import {
  LOAD_OLDER_PILL_SURFACE_MOD,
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

@ComponentV2
export struct StageScopedRowsList {
  @Param @Require session: OrbitStageSession;
  @Param scopeKey: string = '';
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param isGenerating: boolean = false;
  @Param bottomInsetVp: number = OrbitTokens.SPACE_MD;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';
  @Param inSheet: boolean = false;
  @Param isProviderSubagent: boolean = false;
  @Param delegatedParentHostId: string = '';
  @Param delegatedParentAgentId: string = '';
  @Param jumpButtonBottomOffsetVp: number = 0;

  @Local private showJumpToLatestBtn: boolean = false;
  @Local private isScrollBarScrubbing: boolean = false;
  @Local private showLoadOlderBar: boolean = false;
  @Local private loadOlderBarAtTopBand: boolean = false;
  @Local private allowSheetPullDismiss: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private listScroller: Scroller = new Scroller();
  private isAlive: boolean = false;
  private atBottomEdge: boolean = true;
  private hasUserScrolledUp: boolean = false;
  private isUserDraggingUpward: boolean = false;
  private isAutoAnchoringResize: boolean = false;
  private resizeTimerId: number = -1;
  private firstVisibleIndex: number = 0;
  private lastVisibleIndex: number = 0;
  private lastViewportHeightVp: number = 0;
  private bottomJumpExpectedScope: string = '';
  private olderLoadArmedByUserDrag: boolean = false;
  private lastOlderTriggerAtMs: number = 0;
  private consecutiveNoProgressOlderLoads: number = 0;
  private activeScrollDeferralKey: string = '';
  private loadOlderGen: number = 0;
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
      const count = this.session.stageRowsDataSource.totalCount();
      return count > 0 ? count : -1;
    },
    isStillValid: (): boolean => {
      return (
        this.isAlive &&
        `${this.scopeKey}::${this.session.key}` === this.bottomJumpExpectedScope &&
        !this.hasUserScrolledUp &&
        !this.isUserDraggingUpward &&
        this.session.stageRowsDataSource.totalCount() > 0
      );
    },
    onSettled: (atBottom: boolean): void => {
      if (!this.isAlive || `${this.scopeKey}::${this.session.key}` !== this.bottomJumpExpectedScope) {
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

  private clearResizeTimer(): void {
    if (this.resizeTimerId !== -1) {
      clearTimeout(this.resizeTimerId);
      this.resizeTimerId = -1;
    }
  }

  aboutToAppear(): void {
    this.isAlive = true;
  }

  private syncScopedScrollDeferral(scrolling: boolean): void {
    const key = this.session.key;
    const shouldDefer = scrolling && !this.atBottomEdge && this.hasUserScrolledUp && key.length > 0;
    if (shouldDefer) {
      if (this.activeScrollDeferralKey !== key) {
        if (this.activeScrollDeferralKey.length > 0) {
          this.store.stageStore.setActiveScrollDeferral(this.activeScrollDeferralKey, false);
        }
        this.activeScrollDeferralKey = key;
        this.store.stageStore.setActiveScrollDeferral(key, true);
      }
    } else if (this.activeScrollDeferralKey.length > 0) {
      const prev = this.activeScrollDeferralKey;
      this.activeScrollDeferralKey = '';
      this.store.stageStore.setActiveScrollDeferral(prev, false);
    }
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.isScrollBarScrubbing = false;
    this.isUserDraggingUpward = false;
    this.syncScopedScrollDeferral(false);
    this.isAutoAnchoringResize = false;
    this.olderLoadArmedByUserDrag = false;
    this.loadOlderGen += 1;
    this.clearResizeTimer();
    this.bottomSettler.cancel();
  }

  @Computed
  get listIdentityKeys(): string[] {
    return [`${this.scopeKey}::${this.session.key}`];
  }

  @Monitor('session', 'scopeKey')
  onScopeChanged(_mon: IMonitor): void {
    this.syncScopedScrollDeferral(false);
    this.bottomSettler.cancel();
    this.clearResizeTimer();
    this.isAutoAnchoringResize = false;
    this.isScrollBarScrubbing = false;
    this.isUserDraggingUpward = false;
    this.olderLoadArmedByUserDrag = false;
    this.lastOlderTriggerAtMs = 0;
    this.consecutiveNoProgressOlderLoads = 0;
    this.loadOlderGen += 1;
    this.atBottomEdge = true;
    this.hasUserScrolledUp = false;
    this.firstVisibleIndex = 0;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.lastViewportHeightVp = 0;
    this.showJumpToLatestBtn = false;
    this.showLoadOlderBar = false;
    this.loadOlderBarAtTopBand = false;
  }

  @Monitor('session.commitRevision')
  onSessionCommitted(_mon: IMonitor): void {
    if (
      !this.hasUserScrolledUp &&
      this.atBottomEdge &&
      !this.session.loadingOlder &&
      this.session.stageRows.length > 0
    ) {
      this.scrollToBottomSafely(false);
    } else {
      this.syncJumpToLatestVisibility();
    }
    this.syncLoadOlderBarVisibility();
  }

  @Monitor('session.hasOlderHistory', 'session.loadingOlder')
  onOlderHistoryStateChanged(_mon: IMonitor): void {
    this.syncLoadOlderBarVisibility();
  }

  @Computed
  get scopedActivityWave(): StageActivityWaveModel {
    if (this.isProviderSubagent || this.hostId.trim().length === 0 || this.agentId.trim().length === 0) {
      return EMPTY_STAGE_ACTIVITY_WAVE_MODEL;
    }
    const _rev =
      this.session.revision +
      this.session.auxRevision +
      this.store.fleetStore.hostDetailRevision +
      this.store.providerSubagentRevision +
      this.store.panelDataRevision +
      this.store.archivedSubagentKeys.length +
      this.store.conditionalTimers.length +
      this.store.goalRuns.length;
    if (_rev < 0) {
      return EMPTY_STAGE_ACTIVITY_WAVE_MODEL;
    }
    const cleanHost = this.hostId.trim();
    const cleanAgent = this.agentId.trim();
    const card = this.store.findAgentCardOnHost(cleanHost, cleanAgent) ?? this.session.agent;
    const isForeground = card !== null ? isAgentCardForegroundRunning(card) : this.isGenerating;
    const subs = this.store.getScopedSubagentsForSession(cleanHost, cleanAgent);
    const bgTasks = this.session.insights?.background_tasks ?? [];
    const armedTimers = this.store.getScopedArmedConditionalTimerCount(cleanHost, cleanAgent);
    const hasGoal = this.store.hasScopedStandaloneActiveGoal(cleanHost, cleanAgent, false);
    return summarizeStageActivityWave({
      subagents: subs,
      backgroundTasks: bgTasks,
      armedConditionalTimersCount: armedTimers,
      hasStandaloneActiveGoal: hasGoal,
      isForegroundRunning: isForeground,
      agentCard: card
    });
  }

  @Computed
  get scopedActivityWaveSignature(): string {
    return this.scopedActivityWave.signature;
  }

  @Computed
  get scopedActivityWaveShouldShimmer(): boolean {
    const _rev =
      this.store.appBackgroundSeq +
      this.store.fleetStore.hostDetailRevision +
      this.session.auxRevision;
    if (_rev < 0) {
      return false;
    }
    const summary = this.scopedActivityWave;
    return (
      summary.hasContent &&
      summary.hasNormalPart &&
      !this.shellStore.reducedMotion &&
      this.shellStore.modalRoute === null &&
      !this.store.isInBackgroundMode()
    );
  }

  @Monitor('scopedActivityWaveSignature')
  onScopedActivityWaveChanged(_mon: IMonitor): void {
    if (
      this.scopedActivityWave.hasContent &&
      this.atBottomEdge &&
      !this.hasUserScrolledUp &&
      !this.isUserDraggingUpward &&
      !this.session.loadingOlder &&
      this.session.stageRows.length > 0
    ) {
      this.scrollToBottomSafely(false);
    }
  }

  private handleScopedActivityWaveAction(): void {
    const summary = this.scopedActivityWave;
    const cleanHost = this.hostId.trim();
    const cleanAgent = this.agentId.trim();
    if (summary.soleActiveSubagent !== null) {
      this.store.inspectSubagent(summary.soleActiveSubagent);
    } else if (summary.isWarning && summary.firstAwaitingSubagent !== null) {
      this.store.inspectSubagent(summary.firstAwaitingSubagent);
    } else if (summary.openSubagents && cleanHost.length > 0 && cleanAgent.length > 0) {
      this.store.openSubagentCrewPanel(cleanHost, cleanAgent);
    } else {
      this.store.openAutomationsSheet(cleanHost.length > 0 ? cleanHost : undefined);
    }
    this.store.triggerHapticPreset('selection');
  }

  private lastListItemIndex(): number {
    return this.session.stageRowsDataSource.totalCount();
  }

  private initialListBottomIndex(): number {
    // Untracked snapshot for one-shot `List({ initialIndex })` so splicing `stageRows` never
    // subscribes `build()` to `@Trace stageRows` mutations.
    return UIUtils.getTarget<OrbitStageRow[]>(this.session.stageRows).length;
  }

  private resolvedJumpButtonBottomMarginVp(): number {
    if (this.jumpButtonBottomOffsetVp > 0) {
      return this.jumpButtonBottomOffsetVp;
    }
    if (this.bottomInsetVp > OrbitTokens.SPACE_LG) {
      return this.bottomInsetVp + OrbitTokens.SPACE_XS;
    }
    return OrbitTokens.SPACE_SM;
  }

  private isAtReservedLoadOlderBand(): boolean {
    if (this.firstVisibleIndex > 0) {
      return false;
    }
    try {
      const rect0 = this.listScroller.getItemRect(0);
      if (rect0 !== undefined && Number.isFinite(rect0.y) && rect0.height > 0) {
        return rect0.y >= OrbitTokens.HIT_MIN - OrbitTokens.SPACE_SM;
      }
      const off = this.listScroller.currentOffset();
      return off !== undefined && Number.isFinite(off.yOffset) && off.yOffset <= OrbitTokens.SPACE_SM;
    } catch (_err) {
      return true;
    }
  }

  private syncLoadOlderBarVisibility(): void {
    const hasOlder = this.session.hasOlderHistory && this.session.stageRows.length > 0;
    if (!hasOlder) {
      if (this.showLoadOlderBar) {
        this.showLoadOlderBar = false;
      }
      if (this.loadOlderBarAtTopBand) {
        this.loadOlderBarAtTopBand = false;
      }
      return;
    }
    const atTop = this.isAtReservedLoadOlderBand();
    if (this.loadOlderBarAtTopBand !== atTop) {
      this.loadOlderBarAtTopBand = atTop;
    }
    const nextShow = this.session.loadingOlder || atTop;
    if (this.showLoadOlderBar !== nextShow) {
      this.showLoadOlderBar = nextShow;
    }
  }

  private triggerLoadOlder(manualTap: boolean): void {
    if (
      !this.session.hasOlderHistory ||
      this.session.loadingOlder ||
      this.session.stageRows.length === 0
    ) {
      return;
    }
    this.bottomSettler.cancel();
    const nowMs = Date.now();
    if (!manualTap) {
      if (
        !this.olderLoadArmedByUserDrag ||
        this.consecutiveNoProgressOlderLoads >= 2 ||
        nowMs - this.lastOlderTriggerAtMs < 400
      ) {
        return;
      }
    } else {
      this.consecutiveNoProgressOlderLoads = 0;
      this.hasUserScrolledUp = true;
      this.atBottomEdge = false;
    }
    // Disarm immediately so each user upward drag triggers at most one older-history fetch.
    this.olderLoadArmedByUserDrag = false;
    this.lastOlderTriggerAtMs = nowMs;
    this.loadOlderGen += 1;
    const capturedGen = this.loadOlderGen;
    void this.runLoadOlderAsync(this.session, capturedGen);
  }

  private async runLoadOlderAsync(
    targetSession: OrbitStageSession,
    capturedGen: number
  ): Promise<void> {
    this.syncLoadOlderBarVisibility();
    const inserted = await this.store.stageStore.loadOlderAsync(targetSession);
    if (!this.isAlive || this.loadOlderGen !== capturedGen || this.session !== targetSession) {
      return;
    }
    if (inserted > 0) {
      this.consecutiveNoProgressOlderLoads = 0;
    } else if (!targetSession.loadingOlder) {
      this.consecutiveNoProgressOlderLoads += 1;
    }
    this.syncLoadOlderBarVisibility();
    this.syncJumpToLatestVisibility();
  }

  private syncSheetPullDismissState(): void {
    if (!this.inSheet) {
      return;
    }
    const startOffset = this.session.hasOlderHistory ? OrbitTokens.HIT_MIN : 0;
    const next =
      this.session.stageRows.length === 0 ||
      isListScrollerTrulyAtTop(this.listScroller, this.firstVisibleIndex, startOffset);
    if (this.allowSheetPullDismiss !== next) {
      this.allowSheetPullDismiss = next;
    }
  }

  private syncJumpToLatestVisibility(): void {
    const rowCount = this.session.stageRows.length;
    const nextShow = rowCount > 0 && !this.bottomSettler.isActive() && (
      this.hasUserScrolledUp ||
      this.lastVisibleIndex < Math.max(0, rowCount - 1) ||
      !this.atBottomEdge
    );
    if (this.showJumpToLatestBtn !== nextShow) {
      this.showJumpToLatestBtn = nextShow;
    }
  }

  private scrollToBottomSafely(animated: boolean, explicitUserJump: boolean = false): void {
    const rowCount = this.session.stageRowsDataSource.totalCount();
    if (rowCount === 0) {
      this.bottomSettler.cancel();
      return;
    }
    const lastIdx = rowCount;
    if (explicitUserJump) {
      this.hasUserScrolledUp = false;
      this.isUserDraggingUpward = false;
      this.olderLoadArmedByUserDrag = false;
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
          // Ignore if detached during panel transition.
        }
      }
      return;
    }
    this.bottomJumpExpectedScope = `${this.scopeKey}::${this.session.key}`;
    this.bottomSettler.start(explicitUserJump);
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      ForEach(
        this.listIdentityKeys,
        (_listKey: string): void => {
          List({
            space: 0,
            initialIndex: this.initialListBottomIndex(),
            scroller: this.listScroller
          }) {
            LazyForEach(
              this.session.stageRowsDataSource,
              (row: OrbitStageRow): void => {
                ListItem() {
                  if (row.kind === 'md_rich') {
                    StageMarkdownRichRow({
                      row: row,
                      hostId: this.hostId,
                      cwd: this.cwd
                    })
                      .reuse({ reuseId: (): string => resolveRichRowReuseId(row) })
                  } else if (row.kind === 'md_plain') {
                    StageMarkdownPlainRow({ row: row })
                      .reuse({ reuseId: (): string => resolvePlainRowReuseId(row) })
                  } else if (row.kind === 'step_group') {
                    StageStepGroupRow({
                      row: row,
                      hostId: this.hostId,
                      agentId: this.agentId,
                      cwd: this.cwd,
                      crewHostId: this.crewHostId,
                      crewAgentId: this.crewAgentId
                    })
                      .reuse({ reuseId: (): string => resolveStepGroupReuseId(row) })
                  } else if (row.kind === 'md_code') {
                    StageMarkdownCodeRow({ row: row })
                      .reuse({ reuseId: (): string => 'md_code' })
                  } else if (row.kind === 'md_table') {
                    StageMarkdownTableRow({
                      row: row,
                      hostId: this.hostId,
                      cwd: this.cwd,
                      inSheet: this.inSheet
                    })
                      .reuse({ reuseId: (): string => 'md_table' })
                  } else if (row.kind === 'user_prompt') {
                    StagePromptRow({
                      row: row,
                      hostId: this.hostId,
                      agentId: this.agentId,
                      cwd: this.cwd,
                      allowRewind: false,
                      isProviderSubagent: this.isProviderSubagent,
                      delegatedParentHostId: this.delegatedParentHostId,
                      delegatedParentAgentId: this.delegatedParentAgentId
                    })
                      .reuse({ reuseId: (): string => this.isProviderSubagent ? 'user_prompt_directive' : 'user_prompt' })
                  } else if (row.kind === 'notice_divider') {
                    StageNoticeDividerRow({
                      row: row
                    })
                      .reuse({ reuseId: (): string => `notice_divider:${row.dividerSubKind}` })
                  } else if (row.kind === 'turn_meta') {
                    StageTurnMetaRow({
                      row: row,
                      canForkWorktree: false,
                      allowFork: false,
                      hostId: this.hostId,
                      cwd: this.cwd
                    })
                      .reuse({ reuseId: (): string => resolveTurnMetaReuseId(row) })
                  } else {
                    StageRowItemView({
                      row: row,
                      hostId: this.hostId,
                      agentId: this.agentId,
                      cwd: this.cwd,
                      allowRewind: false,
                      allowFork: false,
                      canForkWorktree: false,
                      crewHostId: this.crewHostId,
                      crewAgentId: this.crewAgentId,
                      inSheet: this.inSheet,
                      isProviderSubagent: this.isProviderSubagent,
                      delegatedParentHostId: this.delegatedParentHostId,
                      delegatedParentAgentId: this.delegatedParentAgentId
                    })
                  }
                }
                .backgroundColor(ORBIT_COLOR.canvas)
              },
              (r: OrbitStageRow): string => `${r.rowKey}#${r.kind}`
            )

            ListItem() {
              Column({ space: 0 }) {
                if (this.scopedActivityWave.hasContent && this.scopedActivityWave.parts.length > 0) {
                  StageActivityWaveRow({
                    summary: this.scopedActivityWave,
                    shouldShimmer: this.scopedActivityWaveShouldShimmer,
                    appBackgroundSeq: this.store.appBackgroundSeq,
                    isModalOpen: this.shellStore.modalRoute !== null,
                    onAction: (): void => {
                      this.handleScopedActivityWaveAction();
                    }
                  })
                }
                Column()
                  .width('100%')
                  .height(Math.max(OrbitTokens.SPACE_XL, this.bottomInsetVp + OrbitTokens.SPACE_MD))
                  .hitTestBehavior(HitTestMode.None)
              }
              .width('100%')
              .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
              .alignItems(HorizontalAlign.Center)
            }
          }
          .contentStartOffset(this.session.hasOlderHistory ? OrbitTokens.HIT_MIN : 0)
          .cachedCount(this.isScrollBarScrubbing ? 1 : 6)
          .maintainVisibleContentPosition(true)
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(this.inSheet && this.allowSheetPullDismiss ? EdgeEffect.None : EdgeEffect.Spring)
          .nestedScroll(
            this.inSheet && this.allowSheetPullDismiss
              ? ORBIT_SHEET_NESTED_SCROLL
              : ORBIT_SHEET_CONTAINED_SCROLL
          )
          .onTouch((ev: TouchEvent): void => {
            if (ev.type === TouchType.Down) {
              this.syncSheetPullDismissState();
            }
          })
          .onAppear((): void => {
            this.scrollToBottomSafely(false, true);
            this.syncLoadOlderBarVisibility();
            this.syncSheetPullDismissState();
          })
          .onDisAppear((): void => {
            this.isScrollBarScrubbing = false;
            this.isUserDraggingUpward = false;
            this.syncScopedScrollDeferral(false);
          })
          .onReachStart((): void => {
            this.syncLoadOlderBarVisibility();
            if (
              !this.isScrollBarScrubbing &&
              this.olderLoadArmedByUserDrag &&
              this.hasUserScrolledUp
            ) {
              this.triggerLoadOlder(false);
            }
          })
          .onAreaChange((_oldArea: Area, newArea: Area): void => {
            const nextH = Number(newArea.height);
            if (!Number.isFinite(nextH) || nextH <= 0) {
              return;
            }
            const prevH = this.lastViewportHeightVp;
            this.lastViewportHeightVp = nextH;
            if (prevH <= 0) {
              return;
            }
            if (
              nextH < prevH - 4 &&
              !this.hasUserScrolledUp &&
              this.atBottomEdge &&
              !this.session.loadingOlder &&
              this.session.stageRows.length > 0
            ) {
              this.isAutoAnchoringResize = true;
              this.scrollToBottomSafely(false);
              this.clearResizeTimer();
              const expectedScope = `${this.scopeKey}::${this.session.key}`;
              this.resizeTimerId = setTimeout((): void => {
                this.resizeTimerId = -1;
                this.isAutoAnchoringResize = false;
                if (
                  this.isAlive &&
                  `${this.scopeKey}::${this.session.key}` === expectedScope &&
                  this.atBottomEdge &&
                  !this.hasUserScrolledUp &&
                  !this.isUserDraggingUpward &&
                  !this.session.loadingOlder &&
                  this.session.stageRows.length > 0
                ) {
                  try {
                    this.listScroller.scrollEdge(Edge.Bottom);
                  } catch (_err) {
                    // Ignore detached scroller during rapid panel teardown.
                  }
                }
              }, 260);
            } else if (nextH > prevH + 4) {
              const totalRows = this.session.stageRowsDataSource.totalCount();
              if (
                totalRows > 0 &&
                !this.isUserDraggingUpward &&
                !this.isScrollBarScrubbing &&
                isScrollerTrulyAtBottom(this.listScroller, totalRows)
              ) {
                this.atBottomEdge = true;
                this.hasUserScrolledUp = false;
                this.lastVisibleIndex = totalRows;
              } else if (!this.bottomSettler.isActive() && this.hasUserScrolledUp) {
                this.atBottomEdge = false;
              }
              this.syncJumpToLatestVisibility();
              this.syncLoadOlderBarVisibility();
            }
          })
          .onWillScroll(
            (scrollOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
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
              if (
                isUserScroll &&
                scrollOffset < -1 &&
                (scrollState === ScrollState.Scroll || !this.bottomSettler.isActive())
              ) {
                this.isUserDraggingUpward = true;
              } else if (scrollOffset > 1 || scrollState === ScrollState.Idle) {
                this.isUserDraggingUpward = false;
              }
              if (isUserScroll && Math.abs(scrollOffset) > 1) {
                if (scrollOffset > 4 && scrollState === ScrollState.Scroll) {
                  this.consecutiveNoProgressOlderLoads = 0;
                }
                if (scrollOffset < -2) {
                  if (scrollState === ScrollState.Scroll) {
                    // Active user upward drag always cancels programmatic bottom settle.
                    this.bottomSettler.cancel();
                    this.hasUserScrolledUp = true;
                    if (this.atBottomEdge) {
                      this.atBottomEdge = false;
                      this.syncJumpToLatestVisibility();
                    }
                    this.olderLoadArmedByUserDrag = true;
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
          .onDidScroll((_scrollOffset: number, scrollState: ScrollState): void => {
            if (scrollState === ScrollState.Idle) {
              if (this.isScrollBarScrubbing) {
                this.isScrollBarScrubbing = false;
              }
              this.syncScopedScrollDeferral(false);
            } else {
              this.syncScopedScrollDeferral(true);
            }
            if (this.firstVisibleIndex === 0 || this.showLoadOlderBar) {
              this.syncLoadOlderBarVisibility();
            }
          })
          .onScrollStop((): void => {
            if (this.isScrollBarScrubbing) {
              this.isScrollBarScrubbing = false;
            }
            this.isUserDraggingUpward = false;
            this.syncScopedScrollDeferral(false);
            if (
              this.olderLoadArmedByUserDrag &&
              this.hasUserScrolledUp &&
              this.session.hasOlderHistory &&
              !this.session.loadingOlder &&
              this.consecutiveNoProgressOlderLoads < 2 &&
              this.isAtReservedLoadOlderBand()
            ) {
              this.triggerLoadOlder(false);
            }
            this.olderLoadArmedByUserDrag = false;
            const totalRows = this.session.stageRowsDataSource.totalCount();
            if (
              !this.isAutoAnchoringResize &&
              !this.session.loadingOlder &&
              totalRows > 0 &&
              isScrollerTrulyAtBottom(this.listScroller, totalRows)
            ) {
              this.atBottomEdge = true;
              this.hasUserScrolledUp = false;
              this.lastVisibleIndex = totalRows;
              this.syncJumpToLatestVisibility();
            }
            this.syncLoadOlderBarVisibility();
            this.syncSheetPullDismissState();
          })
          .onScrollIndex((firstIndex: number, endIndex: number): void => {
            this.firstVisibleIndex = firstIndex;
            this.lastVisibleIndex = endIndex;
            if (firstIndex > 0 && this.allowSheetPullDismiss) {
              this.allowSheetPullDismiss = false;
            }
            const totalRows = this.session.stageRowsDataSource.totalCount();
            if (
              !this.isAutoAnchoringResize &&
              !this.session.loadingOlder &&
              totalRows > 0
            ) {
              if (
                endIndex >= Math.max(0, totalRows - 1) &&
                !this.isUserDraggingUpward &&
                !this.isScrollBarScrubbing &&
                isScrollerTrulyAtBottom(this.listScroller, totalRows)
              ) {
                this.atBottomEdge = true;
                this.hasUserScrolledUp = false;
              } else if (
                !this.bottomSettler.isActive() &&
                (this.hasUserScrolledUp || this.isUserDraggingUpward)
              ) {
                this.atBottomEdge = false;
              }
            }
            this.syncJumpToLatestVisibility();
            if (!this.isScrollBarScrubbing || firstIndex === 0 || this.showLoadOlderBar) {
              this.syncLoadOlderBarVisibility();
            }
          })
          .onReachEnd((): void => {
            if (this.isUserDraggingUpward || this.isScrollBarScrubbing) {
              return;
            }
            this.atBottomEdge = true;
            this.hasUserScrolledUp = false;
            this.lastVisibleIndex = this.lastListItemIndex();
            this.syncJumpToLatestVisibility();
          })
        },
        (listKey: string): string => listKey
      )

      OrbitInsetScrollBar({
        scroller: this.listScroller,
        state: BarState.Auto,
        topInsetVp: OrbitTokens.SPACE_XS,
        bottomInsetVp: Math.max(OrbitTokens.SPACE_XS, this.bottomInsetVp)
      })
        .position({ end: LengthMetrics.vp(0), top: LengthMetrics.vp(0) })
        .zIndex(2)

      if (this.showLoadOlderBar && this.session.hasOlderHistory) {
        Row() {
          if (this.session.loadingOlder) {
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
              .attributeModifier(LOAD_OLDER_PILL_SURFACE_MOD)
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
                this.triggerLoadOlder(true);
                this.store.triggerHapticPreset('selection');
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          }
        }
        .position({
          x: 0,
          y: this.session.loadingOlder && !this.loadOlderBarAtTopBand
            ? OrbitTokens.SPACE_XS
            : 0
        })
        .width('100%')
        .constraintSize({
          minHeight: this.session.loadingOlder && !this.loadOlderBarAtTopBand
            ? OrbitTokens.CONTROL_PILL_SM
            : OrbitTokens.HIT_MIN
        })
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .hitTestBehavior(this.session.loadingOlder ? HitTestMode.None : HitTestMode.Transparent)
        .zIndex(2)
      }

      if (this.showJumpToLatestBtn) {
        Column() {
          OrbitJumpToBottomButton({
            isGenerating: this.isGenerating,
            accessibilityLabel: this.isGenerating
              ? $r('app.string.a11y_scroll_latest_streaming')
              : $r('app.string.a11y_scroll_latest_message'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            triggerHaptic: true,
            onAction: (): void => {
              this.isScrollBarScrubbing = false;
              this.isUserDraggingUpward = false;
              this.olderLoadArmedByUserDrag = false;
              this.hasUserScrolledUp = false;
              this.scrollToBottomSafely(false, true);
            }
          })
        }
        .width(OrbitTokens.HIT_MIN)
        .height(OrbitTokens.HIT_MIN)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .margin({ bottom: this.resolvedJumpButtonBottomMarginVp() })
        .transition(resolveJumpToLatestTransition(this.shellStore.reducedMotion))
        .zIndex(2)
      }
    }
    .width('100%')
    .height('100%')
  }
}
