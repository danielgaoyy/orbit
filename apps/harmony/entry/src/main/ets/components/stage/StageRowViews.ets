import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { LengthMetrics, UIUtils } from '@kit.ArkUI';
import { InlineSpanDto, resolveScopedCwd } from '../../model/OrbitTypes';
import { OrbitInlineSpanModel } from '../../model/viewmodels/OrbitStageModels';
import {
  EMPTY_WORK_SUMMARY_CLAUSES,
  OrbitStageRow
} from '../../model/viewmodels/OrbitStageRows';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { resolveJumpToLatestTransition } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  ORBIT_SHEET_CONTAINED_SCROLL,
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitNativeMenuOptions,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import {
  OrbitBottomScrollSettler,
  OrbitCopyIconButton,
  OrbitDisclosureChevron,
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
  formatElapsedDurationSec,
  formatRelativeTimestampParts,
  resolveStepGroupEffectiveExpanded,
  shouldRenderUserPromptAsDelegatedDirective
} from './StageFoldLogic';
import { StagePromptBubble } from './StagePromptBubble';
import {
  STEP_ROW_PRESS_BG_MOD,
  StageStepGroup,
  localizeWorkSummary
} from './StageStepGroup';
import {
  STAGE_ALERT_ICON_SPEC,
  StageToolStepGlyph,
  TRACE_HEADER_ROW_MIN_HEIGHT_VP,
  TRACE_ICON_SLOT_VP
} from './StageToolRow';
import {
  EMPTY_STAGE_ACTIVITY_WAVE_MODEL,
  StageActivityWaveModel,
  isAgentCardForegroundRunning,
  summarizeStageActivityWave
} from './StageActivityWaveLogic';
import { StageActivityWaveRow } from './StageActivityWaveRow';

// Copy & Fork are 36vp (`CONTROL_SM`) separated by 4vp (`SPACE_XS`) => 40vp center-to-center.
// Symmetric `[-2, 38]` and `[38, 78]` regions expose full 40x40vp hit targets with zero overlap.
const FOOTER_ACTION_HIT_REGION: Rectangle = {
  x: -2,
  y: -2,
  width: OrbitTokens.HIT_COMPACT,
  height: OrbitTokens.HIT_COMPACT
};
const FOOTER_ACTION_OPTICAL_OUTDENT_VP: number = -(OrbitTokens.CONTROL_SM - 14) / 2;

const EMPTY_TABLE_HEADER_SPANS: OrbitInlineSpanModel[][] = [];

export function resolvePlainRowReuseId(row: OrbitStageRow): string {
  const blk = row.block;
  if (blk === null) {
    return 'md_plain:fallback';
  }
  if (blk.kind === 'list_item') {
    if (blk.checked !== null) {
      return 'md_plain:task';
    }
    return blk.ordered ? 'md_plain:ol' : 'md_plain:ul';
  }
  return `md_plain:${blk.kind}`;
}

export function resolveRichRowReuseId(row: OrbitStageRow): string {
  const blk = row.block;
  if (blk === null) {
    return 'md_rich:paragraph';
  }
  if (blk.kind === 'list_item') {
    if (blk.checked !== null) {
      return 'md_rich:task';
    }
    return blk.ordered ? 'md_rich:ol' : 'md_rich:ul';
  }
  return `md_rich:${blk.kind}`;
}

export function resolveStepGroupReuseId(row: OrbitStageRow): string {
  if (row.stepItems.length === 0 || !row.stepCanExpandCollapsed) {
    return 'step_group:static';
  }
  if (row.stepIsActive) {
    return 'step_group:active';
  }
  const seg = row.segment;
  const userExpand: number = seg !== null ? seg.userStepsExpandState : row.turn.userStepsExpandState;
  const stepMode = OrbitHarmonyStore.getInstance().stepDisplayMode;
  const expanded: boolean = resolveStepGroupEffectiveExpanded(
    userExpand,
    row.stepAutoOpenForError,
    stepMode,
    false,
    false
  );
  if (!expanded) {
    return 'step_group:collapsed';
  }
  return row.stepIsThoughtOnly && row.stepItems.length === 1
    ? 'step_group:expanded_thought'
    : 'step_group:expanded_list';
}

export function resolveTurnMetaReuseId(row: OrbitStageRow): string {
  return `turn_meta:${row.showChangesBar ? 1 : 0}:${row.showFooter ? 1 : 0}`;
}

@ReusableV2
@ComponentV2
export struct StagePromptRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param allowRewind: boolean = true;
  @Param isProviderSubagent: boolean = false;
  @Param delegatedParentHostId: string = '';
  @Param delegatedParentAgentId: string = '';
  @Event onBeforeCollapse: () => void = (): void => {};

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private get effectiveHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    return this.agentId.trim().length > 0 ? this.agentId.trim() : this.store.selectedAgentId;
  }

  @Computed
  get historicalParentAgentId(): string {
    if (this.isProviderSubagent) {
      return this.delegatedParentAgentId.trim();
    }
    if (this.row.turn.plainTurnIndex !== 0) {
      return '';
    }
    const _rev = this.store.fleetStore.hostDetailRevision;
    const hid = this.effectiveHostId;
    const aid = this.effectiveAgentId;
    if (_rev < 0 || hid.length === 0 || aid.length === 0) {
      return '';
    }
    const card = this.store.findAgentCardOnHost(hid, aid);
    return card !== null && card.parent_agent_id !== null ? card.parent_agent_id.trim() : '';
  }

  @Computed
  get historicalParentHostId(): string {
    if (this.isProviderSubagent) {
      const explicit = this.delegatedParentHostId.trim();
      return explicit.length > 0 ? explicit : this.effectiveHostId;
    }
    const parentId = this.historicalParentAgentId;
    if (parentId.length === 0) {
      return '';
    }
    const hid = this.effectiveHostId;
    const card = this.store.findAgentCardOnHost(hid, this.effectiveAgentId);
    const parentHost =
      card !== null && card.parent_host_id !== undefined && card.parent_host_id !== null
        ? card.parent_host_id.trim()
        : '';
    return parentHost.length > 0 ? parentHost : hid;
  }

  @Computed
  get shouldRenderAsDirective(): boolean {
    const item = this.row.item;
    if (item === null) {
      return false;
    }
    const badgeCount = item.badges.length > 0 ? item.badges.length : item.inferredBadges.length;
    const directiveText = item.displayText.trim().length > 0 ? item.displayText.trim() : item.rawText.trim();
    if (directiveText.length === 0) {
      return false;
    }
    return shouldRenderUserPromptAsDelegatedDirective(
      this.isProviderSubagent,
      this.row.turn.plainTurnIndex,
      this.historicalParentAgentId.length > 0,
      badgeCount
    );
  }

  build() {
    Column() {
      if (this.row.item !== null) {
        if (this.shouldRenderAsDirective) {
          StageDelegatedDirectiveCard({
            itemModel: this.row.item,
            bodyText: this.row.item.displayText.trim().length > 0
              ? this.row.item.displayText
              : this.row.item.rawText,
            sourceAgentId: this.historicalParentAgentId,
            sourceHostId: this.historicalParentHostId,
            timestampMs: this.row.item.startedAtMs,
            hostId: this.effectiveHostId,
            agentId: this.effectiveAgentId,
            cwd: resolveScopedCwd(this.hostId, this.cwd, this.store.selectedHostId, this.store.activeCwd),
            onBeforeCollapse: (): void => {
              this.onBeforeCollapse();
            }
          })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        } else {
          StagePromptBubble({
            itemModel: this.row.item,
            displayText: this.row.item.displayText,
            slashDirective: this.row.item.slashDirective,
            badges: this.row.item.badges,
            inferredBadges: this.row.item.inferredBadges,
            hostId: this.effectiveHostId,
            agentId: this.effectiveAgentId,
            cwd: resolveScopedCwd(this.hostId, this.cwd, this.store.selectedHostId, this.store.activeCwd),
            promptSeq: this.row.item.seq,
            timestampMs: this.row.item.startedAtMs,
            showActions: true,
            canRewind: this.allowRewind && this.row.item.seq > 0 && !this.row.isTurnActive,
            onBeforeCollapse: (): void => {
              this.onBeforeCollapse();
            }
          })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        }
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ComponentV2
export struct StageAgentMessageRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';

  build() {
    Column() {
      if (this.row.item !== null) {
        StageAgentMessageCard({
          item: this.row.item,
          turnIndex: this.row.turn.plainTurnIndex,
          hostId: this.hostId,
          agentId: this.agentId,
          cwd: this.cwd
        })
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageStepGroupRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  // Retains mounted `StageStepGroup` across an active trailing group's `active -> settled`
  // 300ms auto-collapse cooldown without forcing historical collapsed rows off the fast path.
  @Local private stickyFullGroupKey: string = '';

  aboutToAppear(): void {
    if (this.row.stepIsActive) {
      this.stickyFullGroupKey = this.row.rowKey;
    }
  }

  aboutToReuse(): void {
    this.stickyFullGroupKey = this.row.stepIsActive ? this.row.rowKey : '';
  }

  aboutToRecycle(): void {
    if (this.stickyFullGroupKey.length > 0) {
      this.stickyFullGroupKey = '';
    }
  }

  @Computed
  get shouldMountFullStepGroup(): boolean {
    if (this.row.stepIsActive || this.stickyFullGroupKey === this.row.rowKey) {
      return true;
    }
    const seg = this.row.segment;
    const userExpand = seg !== null ? seg.userStepsExpandState : this.row.turn.userStepsExpandState;
    if (userExpand > 0) {
      return true;
    }
    if (userExpand < 0) {
      return false;
    }
    return this.store.stepDisplayMode === 'always_expanded' || this.row.stepAutoOpenForError;
  }

  @Computed
  get collapsedHeaderTitle(): ResourceStr {
    const clauses = this.row.stepWorkSummaryClausesVersion >= 0
      ? this.row.stepWorkSummaryClauses
      : EMPTY_WORK_SUMMARY_CLAUSES;
    if (this.row.stepDisclosureMode === 'worked') {
      if (this.row.stepWorkDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.row.stepWorkDurationMs / 1000));
        return $r('app.string.stage_worked_for', dur);
      }
      if (this.row.stepWorkSummaryLabel.trim().length > 0 || clauses.length > 0) {
        return localizeWorkSummary(
          clauses,
          this.row.stepWorkSummaryLabel,
          this.store.appLanguage,
          this.row.stepWorkSummaryIncludesFailure
        );
      }
      return $r('app.string.stage_worked');
    }
    if (this.row.stepIsThoughtOnly) {
      if (this.row.stepThoughtDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.row.stepThoughtDurationMs / 1000));
        return $r('app.string.stage_thought_for', dur);
      }
      return this.row.stepItemsVersion >= 0 && this.row.stepItems.length > 1
        ? $r('app.string.stage_thought_process')
        : $r('app.string.stage_thought_about_it');
    }
    if (this.row.stepWorkSummaryLabel.trim().length > 0 || clauses.length > 0) {
      return localizeWorkSummary(
        clauses,
        this.row.stepWorkSummaryLabel,
        this.store.appLanguage,
        this.row.stepWorkSummaryIncludesFailure
      );
    }
    return $r('app.string.stage_worked');
  }

  @Computed
  get collapsedShowFailureSuffix(): boolean {
    return (
      this.row.stepUnrecoveredFailureCount > 0 &&
      (this.row.stepDisclosureMode === 'worked' || !this.row.stepWorkSummaryIncludesFailure)
    );
  }

  @Builder
  private renderCollapsedHeaderContent(): void {
    if (this.row.stepIsThoughtOnly) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: OrbitGlyph.BRAIN,
          iconSize: 13,
          iconColor: ORBIT_COLOR.fgMuted
        })
          .accessibilityLevel('no')
      }
      .width(TRACE_ICON_SLOT_VP)
      .height(TRACE_ICON_SLOT_VP)
      .flexShrink(0)
      .accessibilityLevel('no')
    } else if (this.row.stepHasUnrecoveredFailure) {
      StageToolStepGlyph({
        spec: STAGE_ALERT_ICON_SPEC,
        iconSize: 13,
        iconColor: ORBIT_COLOR.statusDanger,
        slotSize: TRACE_ICON_SLOT_VP
      })
        .accessibilityLevel('no')
    }

    Text(this.collapsedHeaderTitle)
      .attributeModifier(
        orbitTextMeta(
          this.row.stepHasUnrecoveredFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgMuted,
          FontWeight.Medium
        )
      )
      .fontFeature('"tnum" 1')
      .maxLines(1)
      .wordBreak(WordBreak.BREAK_ALL)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .flexShrink(1)

    if (this.collapsedShowFailureSuffix) {
      Text('·') // i18n-ignore
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
        .flexShrink(0)
        .accessibilityLevel('no')
      Text($r('app.string.stage_failed_count_suffix', this.row.stepUnrecoveredFailureCount))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger, FontWeight.Medium))
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }

    if (this.row.stepCanExpandCollapsed) {
      OrbitDisclosureChevron({
        expanded: false,
        iconSize: 12,
        slotSize: TRACE_ICON_SLOT_VP,
        iconColor: this.row.stepHasUnrecoveredFailure
          ? ORBIT_COLOR.statusDanger
          : ORBIT_COLOR.fgMuted
      })
        .accessibilityLevel('no')
    }
  }

  private handleToggleExpanded(nextExpanded: boolean): void {
    const nextState = nextExpanded ? 1 : -1;
    const seg = this.row.segment;
    // Apply disclosure state directly without wrapping inside UIContext.animateTo:
    // animated ListItem height changes inside List.maintainVisibleContentPosition(true)
    // can cause ArkUI List to jump the scroll viewport backward by multiple screens.
    if (seg !== null) {
      seg.userStepsExpandState = nextState;
      seg.stepsExpanded = nextExpanded;
    } else {
      this.row.turn.userStepsExpandState = nextState;
      this.row.turn.stepsExpanded = nextExpanded;
    }
    this.store.triggerHapticPreset('selection');
  }

  private handleRevealEarlier(): void {
    const seg = this.row.segment;
    if (seg !== null) {
      seg.earlierStepsRevealed = true;
      seg.earlierStepsAnchorSeq = this.row.turn.anchorSeq;
    } else {
      this.row.turn.earlierStepsRevealed = true;
      this.row.turn.earlierStepsAnchorSeq = this.row.turn.anchorSeq;
    }
  }

  private handleHideEarlier(): void {
    const seg = this.row.segment;
    if (seg !== null) {
      seg.earlierStepsRevealed = false;
      seg.earlierStepsAnchorSeq = -1;
    } else {
      this.row.turn.earlierStepsRevealed = false;
      this.row.turn.earlierStepsAnchorSeq = -1;
    }
  }

  build() {
    Column() {
      if (this.shouldMountFullStepGroup) {
        StageStepGroup({
          items: this.row.stepItemsVersion >= 0 ? this.row.stepItems : [],
          foldHint: this.row.stepFoldHint,
          earlierStepsRevealed: this.row.segment !== null
            ? this.row.segment.earlierStepsRevealed
            : this.row.turn.earlierStepsRevealed,
          groupKey: this.row.rowKey,
          disclosureMode: this.row.stepDisclosureMode,
          stepDisplayMode: this.store.stepDisplayMode,
          userExpandState: this.row.segment !== null
            ? this.row.segment.userStepsExpandState
            : this.row.turn.userStepsExpandState,
          autoOpenForError: this.row.stepAutoOpenForError,
          showSummaryHeader: true,
          isActive: this.row.stepIsActive,
          isTrailingLatest: this.row.stepIsTrailingLatest,
          workSummaryLabel: this.row.stepWorkSummaryLabel,
          workSummaryClauses: this.row.stepWorkSummaryClausesVersion >= 0
            ? this.row.stepWorkSummaryClauses
            : EMPTY_WORK_SUMMARY_CLAUSES,
          workSummaryLiveLabel: this.row.stepWorkSummaryLiveLabel,
          workSummaryIncludesFailure: this.row.stepWorkSummaryIncludesFailure,
          unrecoveredFailureCount: this.row.stepUnrecoveredFailureCount,
          workDurationMs: this.row.stepWorkDurationMs,
          thoughtDurationMs: this.row.stepThoughtDurationMs,
          startedAtMs: this.row.stepStartedAtMs,
          turnIndex: this.row.turn.plainTurnIndex,
          hostId: this.hostId,
          agentId: this.agentId,
          cwd: this.cwd,
          crewHostId: this.crewHostId,
          crewAgentId: this.crewAgentId,
          onToggleStepsExpanded: (nextExpanded: boolean): void => {
            this.handleToggleExpanded(nextExpanded);
          },
          onRevealEarlier: (): void => {
            this.handleRevealEarlier();
          },
          onHideEarlier: (): void => {
            this.handleHideEarlier();
          }
        })
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      } else if (this.row.stepItemsVersion >= 0 && this.row.stepItems.length > 0) {
        // Ultra-fast settled collapsed fast path: renders the exact same single-line trace header
        // with zero child `StageStepGroup` instantiation, zero 27-param sync, and zero item-array
        // fold/thought/failure scans during 90/120Hz scrolling & recycle.
        Column() {
          if (this.row.stepCanExpandCollapsed) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderCollapsedHeaderContent()
            }
            .width('100%')
            .constraintSize({ minHeight: TRACE_HEADER_ROW_MIN_HEIGHT_VP })
            .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .attributeModifier(STEP_ROW_PRESS_BG_MOD)
            .hoverEffect(HoverEffect.Highlight)
            .alignItems(VerticalAlign.Center)
            .accessibilityGroup(true)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityStateDescription($r('app.string.a11y_state_collapsed'))
            .onClick((): void => {
              guardClickAgainstDrawerSwipe((): void => {
                this.handleToggleExpanded(true);
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          } else {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderCollapsedHeaderContent()
            }
            .width('100%')
            .constraintSize({ minHeight: TRACE_HEADER_ROW_MIN_HEIGHT_VP })
            .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .backgroundColor(Color.Transparent)
            .hoverEffect(HoverEffect.None)
            .hitTestBehavior(HitTestMode.None)
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageMarkdownPlainRow {
  @Param @Require row: OrbitStageRow;

  build() {
    Column() {
      Column() {
        if (this.row.block !== null) {
          if (this.row.block.kind === 'heading') {
            OrbitPlainQuotableText({
              text: this.row.block.renderedPlainText,
              colorKind: 'primary',
              headingLevel: this.row.block.level > 0 ? this.row.block.level : 2,
              turnIndex: this.row.turn.plainTurnIndex
            })
          } else if (this.row.block.kind === 'list_item') {
            if (this.row.block.checked !== null) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Stack({ alignContent: Alignment.Center }) {
                  // Zero-width prose-line spacer keeps the checkbox vertically centered against
                  // the first line of text at every font scale (1.0x–2.0x) without top-margin drift.
                  Text(' ') // i18n-ignore
                    .fontSize(OrbitTokens.FONT_BODY)
                    .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .width(0)
                    .accessibilityLevel('no')

                  SymbolGlyph(
                    this.row.block.checked === true
                      ? $r('sys.symbol.checkmark_square_fill')
                      : $r('sys.symbol.square')
                  )
                    .fontSize(16)
                    .minFontScale(1)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .fontColor([
                      this.row.block.checked === true
                        ? ORBIT_COLOR.statusDirect
                        : ORBIT_COLOR.fgMuted
                    ])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .accessibilityLevel('no')
                }
                .flexShrink(0)
                .accessibilityLevel('no')

                OrbitPlainQuotableText({
                  text: this.row.block.renderedPlainText,
                  colorKind: this.row.block.checked === true ? 'muted' : 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
              .accessibilityChecked(this.row.block.checked === true)
            } else if (this.row.block.ordered) {
              Row({ space: 6 }) {
                Text(`${this.row.block.listIndex}.`)
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .fontFeature('"tnum" 1')
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 24 })
                  .textAlign(TextAlign.End)
                  .flexShrink(0)

                OrbitPlainQuotableText({
                  text: this.row.block.renderedPlainText,
                  colorKind: 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
            } else {
              Row({ space: 6 }) {
                Text('•') // i18n-ignore
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 12 })
                  .textAlign(TextAlign.Center)
                  .flexShrink(0)
                  .accessibilityLevel('no')

                OrbitPlainQuotableText({
                  text: this.row.block.renderedPlainText,
                  colorKind: 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
            }
          } else if (this.row.block.kind === 'block_quote') {
            Row() {
              OrbitPlainQuotableText({
                text: this.row.block.renderedPlainText,
                colorKind: 'secondary',
                headingLevel: 0,
                turnIndex: this.row.turn.plainTurnIndex
              })
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, top: 2, bottom: 2 })
            .border({
              width: { left: 2.5 },
              color: $r('app.color.orbit_blockquote_bar')
            })
          } else {
            OrbitPlainQuotableText({
              text: this.row.block.renderedPlainText,
              colorKind: 'primary',
              headingLevel: 0,
              turnIndex: this.row.turn.plainTurnIndex
            })
          }
        } else if (this.row.fallbackText.length > 0) {
          OrbitPlainQuotableText({
            text: this.row.fallbackText,
            colorKind: 'primary',
            headingLevel: 0,
            turnIndex: this.row.turn.plainTurnIndex
          })
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageMarkdownRichRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Computed
  get isRowStreaming(): boolean {
    return this.row.isTurnActive && this.row.item !== null && this.row.item.streaming === true;
  }

  build() {
    Column() {
      Column() {
        if (this.row.block !== null) {
          if (this.row.block.kind === 'heading') {
            OrbitQuotableSpanText({
              rowKey: this.row.rowKey,
              spans: this.row.block.spans,
              contentKey: this.row.block.contentSig,
              blockVersion: this.row.block.blockVersion,
              renderedPlainText: this.row.block.renderedPlainText,
              quoteMappings: this.row.block.renderedQuoteMappings,
              colorKind: 'primary',
              headingLevel: this.row.block.level > 0 ? this.row.block.level : 2,
              turnIndex: this.row.turn.plainTurnIndex,
              hostId: this.hostId,
              cwd: this.cwd,
              isStreaming: this.isRowStreaming
            })
          } else if (this.row.block.kind === 'list_item') {
            if (this.row.block.checked !== null) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Stack({ alignContent: Alignment.Center }) {
                  // Zero-width prose-line spacer keeps the checkbox vertically centered against
                  // the first line of text at every font scale (1.0x–2.0x) without top-margin drift.
                  Text(' ') // i18n-ignore
                    .fontSize(OrbitTokens.FONT_BODY)
                    .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .width(0)
                    .accessibilityLevel('no')

                  SymbolGlyph(
                    this.row.block.checked === true
                      ? $r('sys.symbol.checkmark_square_fill')
                      : $r('sys.symbol.square')
                  )
                    .fontSize(16)
                    .minFontScale(1)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .fontColor([
                      this.row.block.checked === true
                        ? ORBIT_COLOR.statusDirect
                        : ORBIT_COLOR.fgMuted
                    ])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .accessibilityLevel('no')
                }
                .flexShrink(0)
                .accessibilityLevel('no')

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
                  colorKind: this.row.block.checked === true ? 'muted' : 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex,
                  hostId: this.hostId,
                  cwd: this.cwd,
                  isStreaming: this.isRowStreaming
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
              .accessibilityChecked(this.row.block.checked === true)
            } else if (this.row.block.ordered) {
              Row({ space: 6 }) {
                Text(`${this.row.block.listIndex}.`)
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .fontFeature('"tnum" 1')
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 24 })
                  .textAlign(TextAlign.End)
                  .flexShrink(0)

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
                  colorKind: 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex,
                  hostId: this.hostId,
                  cwd: this.cwd,
                  isStreaming: this.isRowStreaming
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
            } else {
              Row({ space: 6 }) {
                Text('•') // i18n-ignore
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 12 })
                  .textAlign(TextAlign.Center)
                  .flexShrink(0)
                  .accessibilityLevel('no')

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
                  colorKind: 'primary',
                  headingLevel: 0,
                  turnIndex: this.row.turn.plainTurnIndex,
                  hostId: this.hostId,
                  cwd: this.cwd,
                  isStreaming: this.isRowStreaming
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
            }
          } else if (this.row.block.kind === 'block_quote') {
            Row() {
              OrbitQuotableSpanText({
                rowKey: this.row.rowKey,
                spans: this.row.block.spans,
                contentKey: this.row.block.contentSig,
                blockVersion: this.row.block.blockVersion,
                renderedPlainText: this.row.block.renderedPlainText,
                quoteMappings: this.row.block.renderedQuoteMappings,
                colorKind: 'secondary',
                headingLevel: 0,
                turnIndex: this.row.turn.plainTurnIndex,
                hostId: this.hostId,
                cwd: this.cwd,
                isStreaming: this.isRowStreaming
              })
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, top: 2, bottom: 2 })
            .border({
              width: { left: 2.5 },
              color: $r('app.color.orbit_blockquote_bar')
            })
          } else {
            OrbitQuotableSpanText({
              rowKey: this.row.rowKey,
              spans: this.row.block.spans,
              contentKey: this.row.block.contentSig,
              blockVersion: this.row.block.blockVersion,
              renderedPlainText: this.row.block.renderedPlainText,
              quoteMappings: this.row.block.renderedQuoteMappings,
              colorKind: 'primary',
              headingLevel: 0,
              turnIndex: this.row.turn.plainTurnIndex,
              hostId: this.hostId,
              cwd: this.cwd,
              isStreaming: this.isRowStreaming
            })
          }
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageMarkdownCodeRow {
  @Param @Require row: OrbitStageRow;

  build() {
    Column() {
      if (this.row.block !== null) {
        CodeHighlightBox({
          blockId: this.row.rowKey,
          language: this.row.block.language,
          rawCode: this.row.block.rawCode,
          rawCodeLines: this.row.block.rawCodeLines,
          lines: this.row.block.codeLines,
          contentKey: this.row.block.contentSig,
          blockVersion: this.row.block.blockVersion,
          isStreaming: this.row.isTurnActive && this.row.item !== null && this.row.item.streaming === true
        })
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageMarkdownTableRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param inSheet: boolean = false;

  @Computed
  get richHeaderSpans(): OrbitInlineSpanModel[][] {
    const blk = this.row.block;
    if (blk === null || blk.tableContentVersion < 0) {
      return EMPTY_TABLE_HEADER_SPANS;
    }
    return extractRichHeaderSpans(blk.tableHeaderSpans);
  }

  build() {
    Column() {
      if (this.row.block !== null) {
        MarkdownTableBox({
          blockId: this.row.rowKey,
          blockModel: this.row.block,
          headers: this.row.block.tableHeaderTexts,
          headerSpans: this.richHeaderSpans,
          rows: this.row.block.tableRowTexts,
          rowModels: this.row.block.tableRowModels,
          contentVersion: this.row.block.tableContentVersion,
          alignments: this.row.block.tableAlignments,
          hostId: this.hostId,
          cwd: this.cwd,
          inSheet: this.inSheet
        })
          .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ComponentV2
export struct StageMarkdownMediaRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param inSheet: boolean = false;

  build() {
    Column() {
      if (this.row.block !== null) {
        if (this.row.block.kind === 'code_block' && this.row.block.diagramKind.length > 0) {
          DiagramBlockView({
            diagramKind: this.row.block.diagramKind,
            diagramLanguage: this.row.block.language,
            diagramSource: this.row.block.rawCode,
            diagramRawCodeLines: this.row.block.blockVersion >= 0 ? this.row.block.rawCodeLines : [],
            diagramLines: this.row.block.blockVersion >= 0 ? this.row.block.codeLines : [],
            diagramContentKey: this.row.block.contentSig,
            diagramBlockId: this.row.rowKey,
            isStreaming: this.row.isTurnActive && this.row.item !== null && this.row.item.streaming === true
          })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        } else if (this.row.block.kind === 'math_block') {
          OrbitMathBlockCard({ block: this.row.block })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        } else if (this.row.block.kind === 'media') {
          OrbitInlineMediaCard({
            block: this.row.block,
            hostId: this.hostId,
            cwd: this.cwd
          })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        } else if (this.row.block.kind === 'horizontal_rule') {
          Divider()
            .color(ORBIT_COLOR.hairline)
            .strokeWidth(OrbitTokens.HAIRLINE)
            .margin({ bottom: OrbitTokens.SPACE_XS })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        }
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

@ReusableV2
@ComponentV2
export struct StageNoticeDividerRow {
  @Param @Require row: OrbitStageRow;

  build() {
    Column() {
      Column() {
        if (this.row.dividerSubKind === 'notice') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Stack({ alignContent: Alignment.Center }) {
              Text(' ') // i18n-ignore
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .width(0)
                .accessibilityLevel('no')

              OrbitIcon({
                icon: this.row.noticeLevel === 'error' || this.row.noticeLevel === 'warning'
                  ? $r('sys.symbol.exclamationmark_triangle')
                  : $r('sys.symbol.exclamationmark_circle'),
                iconSize: 14,
                iconColor: this.row.noticeLevel === 'error'
                  ? ORBIT_COLOR.statusDanger
                  : this.row.noticeLevel === 'warning'
                    ? ORBIT_COLOR.statusWarning
                    : ORBIT_COLOR.fgMuted
              })
                .accessibilityLevel('no')
            }
            .flexShrink(0)
            .accessibilityLevel('no')

            Text(this.row.noticeMessage)
              .attributeModifier(
                orbitTextMeta(
                  this.row.noticeLevel === 'error'
                    ? ORBIT_COLOR.statusDanger
                    : ORBIT_COLOR.fgSecondary
                )
              )
              .wordBreak(WordBreak.BREAK_WORD)
              .copyOption(CopyOptions.LocalDevice)
              .layoutWeight(1)
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .backgroundColor(
            this.row.noticeLevel === 'error'
              ? ORBIT_COLOR.statusDangerSoft
              : this.row.noticeLevel === 'warning'
                ? ORBIT_COLOR.statusWarningSoft
                : ORBIT_COLOR.recessed
          )
          .borderRadius(OrbitTokens.RADIUS_SM)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .alignItems(VerticalAlign.Top)
        } else if (this.row.dividerSubKind === 'compaction') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Divider()
              .color(ORBIT_COLOR.hairline)
              .strokeWidth(OrbitTokens.HAIRLINE)
              .constraintSize({ minWidth: OrbitTokens.SPACE_MD })
              .layoutWeight(1)
            Row({ space: OrbitTokens.SPACE_XS }) {
              OrbitIcon({
                icon: OrbitGlyph.FOLD_VERTICAL,
                iconSize: 12,
                iconColor: ORBIT_COLOR.fgMuted
              })
                .flexShrink(0)
                .accessibilityLevel('no')
              if (
                this.row.dividerLabel.length > 0 &&
                this.row.dividerLabel.toLowerCase() !== 'context compacted automatically' &&
                this.row.dividerLabel.toLowerCase() !== 'context compacted'
              ) {
                Text(this.row.dividerLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              } else {
                Text($r('app.string.stage_context_compacted'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              }
            }
            .flexShrink(1)
            .alignItems(VerticalAlign.Center)
            Divider()
              .color(ORBIT_COLOR.hairline)
              .strokeWidth(OrbitTokens.HAIRLINE)
              .constraintSize({ minWidth: OrbitTokens.SPACE_MD })
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
        } else if (this.row.dividerSubKind === 'wakeup') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Divider()
              .color(ORBIT_COLOR.hairline)
              .strokeWidth(OrbitTokens.HAIRLINE)
              .constraintSize({ minWidth: OrbitTokens.SPACE_MD })
              .layoutWeight(1)
            Row({ space: OrbitTokens.SPACE_XS }) {
              OrbitIcon({
                icon: $r('sys.symbol.arrow_clockwise'),
                iconSize: 11,
                iconColor: ORBIT_COLOR.accentPrimary
              })
                .flexShrink(0)
                .accessibilityLevel('no')
              if (
                this.row.dividerLabel.length > 0 &&
                this.row.dividerLabel.toLowerCase() !== 'resumed from background task'
              ) {
                Text(this.row.dividerLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              } else {
                Text($r('app.string.stage_resumed_background'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              }
            }
            .flexShrink(1)
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_MICRO,
              bottom: OrbitTokens.SPACE_MICRO
            })
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .borderRadius(999)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .alignItems(VerticalAlign.Center)
            Divider()
              .color(ORBIT_COLOR.hairline)
              .strokeWidth(OrbitTokens.HAIRLINE)
              .constraintSize({ minWidth: OrbitTokens.SPACE_MD })
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
        } else if (this.row.dividerSubKind === 'working') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: OrbitGlyph.BRAIN,
              iconSize: 13,
              iconColor: ORBIT_COLOR.fgMuted
            })
              .flexShrink(0)
              .accessibilityLevel('no')
            if (this.row.dividerLabel.length > 0) {
              Text(this.row.dividerLabel)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
            } else {
              Text($r('app.string.stage_working'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
            }
          }
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
        } else if (this.row.dividerSubKind === 'compacting') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: OrbitGlyph.FOLD_VERTICAL,
              iconSize: 13,
              iconColor: ORBIT_COLOR.fgMuted
            })
              .flexShrink(0)
              .accessibilityLevel('no')
            Text($r('app.string.context_compacting_toast'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
          }
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

/**
 * Settled turn footer (`StageChangesBar` + Copy / Fork / Relative Timestamp).
 * Decoupled from 1 Hz `liveClockSec` (subscribes only to 1/60 Hz `liveClockMin`, and skips clock
 * reads entirely for turns older than 7 days), and receives session-hoisted `canForkWorktree`.
 */
@ReusableV2
@ComponentV2
export struct StageTurnMetaRow {
  @Param @Require row: OrbitStageRow;
  @Param canForkWorktree: boolean = false;
  @Param allowFork: boolean = true;
  @Param hostId: string = '';
  @Param cwd: string = '';

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get footerTimestamp(): RelativeTimestampParts {
    const completedAtMs = this.row.footerCompletedAtMs;
    if (!this.row.showFooter || completedAtMs <= 0) {
      return { kind: 'none', value: 0, dateText: '' };
    }
    // Turns older than 7 days render a static M/D date — zero clock subscription needed!
    const approxAgeSec = Math.floor((Date.now() - completedAtMs) / 1000);
    if (approxAgeSec >= 7 * 86400) {
      return formatRelativeTimestampParts(completedAtMs, Math.floor(Date.now() / 1000));
    }
    const nowSec = Math.max(Math.floor(Date.now() / 1000), this.store.liveClockMin * 60);
    return formatRelativeTimestampParts(completedAtMs, nowSec);
  }

  private resolveEffectiveForkSeq(): number | null {
    if (this.row.isLastTurn) {
      return null;
    }
    if (this.row.footerForkUpToSeq !== null && this.row.footerForkUpToSeq > 0) {
      return this.row.footerForkUpToSeq;
    }
    return this.row.turn.anchorSeq > 0 ? this.row.turn.anchorSeq : null;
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
  private renderForkMenu() {
    Menu() {
      MenuItem((): void => {
        this.renderMenuAction({
          icon: OrbitGlyph.GIT_FORK,
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.topbar_forkConversation')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .enabled(!this.store.isForkingSession)
        .onClick((): void => {
          if (this.store.isForkingSession) {
            return;
          }
          this.store.triggerHapticPreset('selection');
          void this.store.forkCurrentSessionAtSeq(this.resolveEffectiveForkSeq(), false);
        })

      MenuItem((): void => {
        this.renderMenuAction({
          icon: OrbitGlyph.GIT_BRANCH,
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.topbar_forkInWorktree')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .enabled(!this.store.isForkingSession)
        .onClick((): void => {
          if (this.store.isForkingSession) {
            return;
          }
          this.store.triggerHapticPreset('selection');
          void this.store.forkCurrentSessionAtSeq(this.resolveEffectiveForkSeq(), true);
        })
    }
    .attributeModifier(orbitCompactMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  @Builder
  private renderRelativeTimestamp() {
    if (this.footerTimestamp.kind === 'just_now') {
      Text($r('app.string.time_justNow'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.footerTimestamp.kind === 'mins') {
      Text($r('app.string.stage_time_mins_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.footerTimestamp.kind === 'hours') {
      Text($r('app.string.stage_time_hours_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.footerTimestamp.kind === 'days') {
      Text($r('app.string.stage_time_days_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    } else if (this.footerTimestamp.kind === 'date' && this.footerTimestamp.dateText.length > 0) {
      Text(this.footerTimestamp.dateText)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .fontFeature('"tnum" 1')
    }
  }

  build() {
    Column() {
      Column({ space: OrbitTokens.SPACE_SM }) {
        if (this.row.showChangesBar) {
          StageChangesBar({
            turn: this.row.turn,
            hostId: this.hostId,
            cwd: this.cwd
          })
        }

        if (
          this.row.showFooter &&
          (
            this.row.footerReplyText.length > 0 ||
            (this.allowFork && this.row.footerShowFork) ||
            this.footerTimestamp.kind !== 'none'
          )
        ) {
          Row({ space: 0 }) {
            if (this.row.footerReplyText.length > 0 || (this.allowFork && this.row.footerShowFork)) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                if (this.row.footerReplyText.length > 0) {
                  OrbitCopyIconButton({
                    content: this.row.footerReplyText,
                    toastLabel: $r('app.string.stage_copied_reply'),
                    accessibilityLabel: $r('app.string.action_copy'),
                    buttonSize: OrbitTokens.CONTROL_SM,
                    minHitSize: OrbitTokens.HIT_COMPACT,
                    hitRegion: FOOTER_ACTION_HIT_REGION,
                    iconSize: 14,
                    iconColor: ORBIT_COLOR.fgMuted
                  })
                    .responseRegion(FOOTER_ACTION_HIT_REGION)
                }

                if (this.allowFork && this.row.footerShowFork) {
                  if (this.canForkWorktree) {
                    Button({ type: ButtonType.Capsule, stateEffect: !this.store.isForkingSession }) {
                      if (this.store.isForkingSession) {
                        OrbitSpinner({
                          spinnerSize: 13,
                          tone: 'muted'
                        })
                      } else {
                        Row({ space: 2 }) {
                          OrbitIcon({
                            icon: OrbitGlyph.GIT_FORK,
                            iconSize: 14,
                            iconColor: ORBIT_COLOR.fgMuted
                          })
                            .accessibilityLevel('no')
                          SymbolGlyph($r('sys.symbol.chevron_down'))
                            .fontSize(9)
                            .minFontScale(1)
                            .maxFontScale(1)
                            .fontColor([ORBIT_COLOR.fgMuted])
                            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                            .accessibilityLevel('no')
                        }
                        .alignItems(VerticalAlign.Center)
                      }
                    }
                    .constraintSize({ minWidth: OrbitTokens.CONTROL_SM })
                    .height(OrbitTokens.CONTROL_SM)
                    .responseRegion(FOOTER_ACTION_HIT_REGION)
                    .padding({ left: 5, right: 4 })
                    .backgroundColor(Color.Transparent)
                    .enabled(!this.store.isForkingSession)
                    .opacity(this.store.isForkingSession ? 0.55 : 1.0)
                    .hoverEffect(this.store.isForkingSession ? HoverEffect.None : HoverEffect.Highlight)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .accessibilityDescription($r('app.string.a11y_fork_menu_hint'))
                    .bindMenu(this.renderForkMenu(), orbitNativeMenuOptions(Placement.BottomLeft))
                  } else {
                    Button({ type: ButtonType.Circle, stateEffect: !this.store.isForkingSession }) {
                      if (this.store.isForkingSession) {
                        OrbitSpinner({
                          spinnerSize: 13,
                          tone: 'muted'
                        })
                      } else {
                        OrbitIcon({
                          icon: OrbitGlyph.GIT_FORK,
                          iconSize: 14,
                          iconColor: ORBIT_COLOR.fgMuted
                        })
                          .accessibilityLevel('no')
                      }
                    }
                    .width(OrbitTokens.CONTROL_SM)
                    .height(OrbitTokens.CONTROL_SM)
                    .responseRegion(FOOTER_ACTION_HIT_REGION)
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .enabled(!this.store.isForkingSession)
                    .opacity(this.store.isForkingSession ? 0.55 : 1.0)
                    .hoverEffect(this.store.isForkingSession ? HoverEffect.None : HoverEffect.Highlight)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .onClick((): void => {
                      if (this.store.isForkingSession || shouldSuppressDrawerSwipeClick()) {
                        return;
                      }
                      this.store.triggerHapticPreset('selection');
                      void this.store.forkCurrentSessionAtSeq(this.resolveEffectiveForkSeq(), false);
                    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                  }
                }
              }
              .alignItems(VerticalAlign.Center)
            }

            if (this.footerTimestamp.kind !== 'none') {
              Row() {
                this.renderRelativeTimestamp()
              }
              .padding({
                left: this.row.footerReplyText.length > 0 || (this.allowFork && this.row.footerShowFork)
                  ? OrbitTokens.SPACE_SM
                  : 0
              })
            }
          }
          .margin({
            left: this.row.footerReplyText.length > 0 || (this.allowFork && this.row.footerShowFork)
              ? FOOTER_ACTION_OPTICAL_OUTDENT_VP
              : 0
          })
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      top: this.row.topMarginVp
    })
    .alignItems(HorizontalAlign.Center)
  }
}

/**
 * Single canonical row renderer shared by the main `StreamStage` and secondary conversation
 * viewports (`OrbitScopedSubagentTabView`, `OrbitScopedPeerTabView`, `SubagentTimelineSheet`).
 */
@ComponentV2
export struct StageRowItemView {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param allowRewind: boolean = true;
  @Param allowFork: boolean = true;
  @Param canForkWorktree: boolean = false;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';
  @Param inSheet: boolean = false;
  @Param isProviderSubagent: boolean = false;
  @Param delegatedParentHostId: string = '';
  @Param delegatedParentAgentId: string = '';
  @Event onBeforeCollapse: () => void = (): void => {};

  build() {
    if (this.row.kind === 'user_prompt') {
      StagePromptRow({
        row: this.row,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd,
        allowRewind: this.allowRewind,
        isProviderSubagent: this.isProviderSubagent,
        delegatedParentHostId: this.delegatedParentHostId,
        delegatedParentAgentId: this.delegatedParentAgentId,
        onBeforeCollapse: (): void => {
          this.onBeforeCollapse();
        }
      })
        .reuse({ reuseId: (): string => this.isProviderSubagent ? 'user_prompt_directive' : 'user_prompt' })
    } else if (this.row.kind === 'agent_msg') {
      StageAgentMessageRow({
        row: this.row,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd
      })
    } else if (this.row.kind === 'step_group') {
      StageStepGroupRow({
        row: this.row,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd,
        crewHostId: this.crewHostId,
        crewAgentId: this.crewAgentId
      })
        .reuse({ reuseId: (): string => resolveStepGroupReuseId(this.row) })
    } else if (this.row.kind === 'md_rich') {
      StageMarkdownRichRow({
        row: this.row,
        hostId: this.hostId,
        cwd: this.cwd
      })
        .reuse({ reuseId: (): string => resolveRichRowReuseId(this.row) })
    } else if (this.row.kind === 'md_code') {
      StageMarkdownCodeRow({ row: this.row })
        .reuse({ reuseId: (): string => 'md_code' })
    } else if (this.row.kind === 'md_table') {
      StageMarkdownTableRow({
        row: this.row,
        hostId: this.hostId,
        cwd: this.cwd,
        inSheet: this.inSheet
      })
        .reuse({ reuseId: (): string => 'md_table' })
    } else if (this.row.kind === 'md_media') {
      StageMarkdownMediaRow({
        row: this.row,
        hostId: this.hostId,
        cwd: this.cwd,
        inSheet: this.inSheet
      })
    } else if (this.row.kind === 'notice_divider') {
      StageNoticeDividerRow({
        row: this.row
      })
        .reuse({ reuseId: (): string => `notice_divider:${this.row.dividerSubKind}` })
    } else if (this.row.kind === 'turn_meta') {
      StageTurnMetaRow({
        row: this.row,
        canForkWorktree: this.canForkWorktree,
        allowFork: this.allowFork,
        hostId: this.hostId,
        cwd: this.cwd
      })
        .reuse({ reuseId: (): string => resolveTurnMetaReuseId(this.row) })
    } else {
      StageMarkdownPlainRow({ row: this.row })
        .reuse({ reuseId: (): string => resolvePlainRowReuseId(this.row) })
    }
  }
}

/**
 * Shared virtualized conversation viewport for subagent & sibling peer panels, directly reusing
 * `OrbitStageSession.stageRowsDataSource` + `StageRowItemView` for 100% visual & interaction
 * parity with the main `StreamStage` (matching Desktop `SidePanelTurnList` / `SubagentTab`).
 */
