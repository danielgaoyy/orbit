import { UIUtils } from '@kit.ArkUI';
import { resolveScopedCwd } from '../../model/OrbitTypes';
import { OrbitStageRow } from '../../model/viewmodels/OrbitStageRows';
import { OrbitStageSession } from '../../model/stores/OrbitStageStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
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
  OrbitIcon,
  OrbitJumpToBottomButton,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  dismissHarmonyKeyboard,
  isScrollerTrulyAtBottom,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { DiagramBlockView } from './DiagramBlockView';
import {
  CodeHighlightBox,
  MarkdownTableBox,
  OrbitMathBlockCard,
  OrbitPlainQuotableText,
  OrbitQuotableSpanText
} from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import { StageChangesBar } from './StageChangesBar';
import {
  RelativeTimestampParts,
  formatRelativeTimestampParts
} from './StageFoldLogic';
import { StagePromptBubble } from './StagePromptBubble';
import { StageStepGroup } from './StageStepGroup';

// Copy & Fork are 36vp (`CONTROL_SM`) separated by 4vp (`SPACE_XS`) => 40vp center-to-center.
// Symmetric `[-2, 38]` and `[38, 78]` regions expose full 40x40vp hit targets with zero overlap.
const FOOTER_ACTION_HIT_REGION: Rectangle = {
  x: -2,
  y: -2,
  width: OrbitTokens.HIT_COMPACT,
  height: OrbitTokens.HIT_COMPACT
};
const FOOTER_ACTION_OPTICAL_OUTDENT_VP: number = -(OrbitTokens.CONTROL_SM - 14) / 2;

// Expands 36vp (`CONTROL_SM`) stall action capsule vertically to >=40vp while preserving full
// 100% bounds when text wraps taller at 1.45x chrome font scale.
const STALL_ACTION_HIT_REGIONS: Array<Rectangle> = [
  { x: 0, y: 0, width: '100%', height: '100%' },
  { x: 0, y: -2, width: '100%', height: OrbitTokens.HIT_COMPACT }
];

let cachedJumpLatestTransition: TransitionEffect | null = null;

function resolveJumpLatestTransition(reducedMotion: boolean): TransitionEffect {
  const motion = OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, reducedMotion);
  if (motion.duration <= 0) {
    return TransitionEffect.IDENTITY;
  }
  if (cachedJumpLatestTransition === null) {
    cachedJumpLatestTransition = TransitionEffect.OPACITY.animation({
      duration: motion.duration,
      curve: motion.curve
    });
  }
  return cachedJumpLatestTransition;
}

function resolvePlainRowReuseId(row: OrbitStageRow): string {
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

function resolveTurnMetaReuseId(row: OrbitStageRow): string {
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

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Column() {
      if (this.row.item !== null) {
        StagePromptBubble({
          displayText: this.row.item.displayText,
          slashDirective: this.row.item.slashDirective,
          badges: this.row.item.badges,
          inferredBadges: this.row.item.inferredBadges,
          hostId: this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId,
          agentId: this.agentId.trim().length > 0 ? this.agentId.trim() : this.store.selectedAgentId,
          cwd: resolveScopedCwd(this.hostId, this.cwd, this.store.selectedHostId, this.store.activeCwd),
          promptSeq: this.row.item.seq,
          timestampMs: this.row.item.startedAtMs,
          showActions: true,
          canRewind: this.allowRewind && this.row.item.seq > 0 && !this.row.isTurnActive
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

@ComponentV2
export struct StageStepGroupRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param allowInterrupt: boolean = true;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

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

  build() {
    Column() {
      StageStepGroup({
        items: this.row.stepItems,
        foldHint: this.row.stepFoldHint,
        earlierStepsRevealed: this.row.segment !== null
          ? this.row.segment.earlierStepsRevealed
          : this.row.turn.earlierStepsRevealed,
        disclosureMode: this.row.stepDisclosureMode,
        userExpandState: this.row.segment !== null
          ? this.row.segment.userStepsExpandState
          : this.row.turn.userStepsExpandState,
        autoOpenForError: this.row.stepAutoOpenForError,
        showSummaryHeader: true,
        isActive: this.row.stepIsActive,
        workSummaryLabel: this.row.stepWorkSummaryLabel,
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
        allowInterrupt: this.allowInterrupt,
        crewHostId: this.crewHostId,
        crewAgentId: this.crewAgentId,
        onToggleStepsExpanded: (nextExpanded: boolean) => {
          this.handleToggleExpanded(nextExpanded);
        },
        onRevealEarlier: () => {
          this.handleRevealEarlier();
        }
      })
        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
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
                OrbitIcon({
                  icon: this.row.block.checked === true
                    ? $r('app.media.ic_lucide_square_check')
                    : $r('app.media.ic_lucide_square'),
                  iconSize: 15,
                  iconColor: this.row.block.checked === true
                    ? ORBIT_COLOR.statusDirect
                    : ORBIT_COLOR.fgMuted
                })
                  .margin({ top: 4 })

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
            } else if (this.row.block.ordered) {
              Row({ space: 6 }) {
                Text(`${this.row.block.listIndex}.`)
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 18 })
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
                  .width(12)
                  .textAlign(TextAlign.Center)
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
              color: ORBIT_COLOR.borderStrong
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

@ComponentV2
export struct StageMarkdownRichRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param cwd: string = '';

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
              cwd: this.cwd
            })
          } else if (this.row.block.kind === 'list_item') {
            if (this.row.block.checked !== null) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                OrbitIcon({
                  icon: this.row.block.checked === true
                    ? $r('app.media.ic_lucide_square_check')
                    : $r('app.media.ic_lucide_square'),
                  iconSize: 15,
                  iconColor: this.row.block.checked === true
                    ? ORBIT_COLOR.statusDirect
                    : ORBIT_COLOR.fgMuted
                })
                  .margin({ top: 4 })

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
                  cwd: this.cwd
                })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Math.min(4, Math.max(0, this.row.block.depth)) * OrbitTokens.SPACE_LG })
              .alignItems(VerticalAlign.Top)
            } else if (this.row.block.ordered) {
              Row({ space: 6 }) {
                Text(`${this.row.block.listIndex}.`)
                  .fontSize(OrbitTokens.FONT_BODY)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(ORBIT_COLOR.fgMuted)
                  .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                  .constraintSize({ minWidth: 18 })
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
                  cwd: this.cwd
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
                  .width(12)
                  .textAlign(TextAlign.Center)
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
                  cwd: this.cwd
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
                cwd: this.cwd
              })
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_MD, top: 2, bottom: 2 })
            .border({
              width: { left: 2.5 },
              color: ORBIT_COLOR.borderStrong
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
              cwd: this.cwd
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
          blockVersion: this.row.block.blockVersion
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
export struct StageMarkdownTableRow {
  @Param @Require row: OrbitStageRow;
  @Param hostId: string = '';
  @Param cwd: string = '';

  build() {
    Column() {
      if (this.row.block !== null) {
        MarkdownTableBox({
          headers: this.row.block.tableHeaderTexts,
          rows: this.row.block.tableRowTexts,
          rowModels: this.row.block.tableRowModels,
          contentVersion: this.row.block.tableContentVersion,
          alignments: this.row.block.tableAlignments,
          hostId: this.hostId,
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

@ComponentV2
export struct StageMarkdownMediaRow {
  @Param @Require row: OrbitStageRow;

  build() {
    Column() {
      if (this.row.block !== null) {
        if (this.row.block.kind === 'code_block' && this.row.block.diagramKind.length > 0) {
          DiagramBlockView({
            diagramKind: this.row.block.diagramKind,
            diagramLanguage: this.row.block.language,
            diagramSource: this.row.block.rawCode,
            diagramRawCodeLines: this.row.block.rawCodeLines,
            diagramLines: this.row.block.codeLines,
            diagramContentKey: this.row.block.contentSig
          })
            .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
        } else if (this.row.block.kind === 'math_block') {
          OrbitMathBlockCard({ block: this.row.block })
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
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param allowInterrupt: boolean = true;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Column() {
      Column() {
        if (this.row.dividerSubKind === 'notice') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: this.row.noticeLevel === 'error' || this.row.noticeLevel === 'warning'
                ? $r('app.media.ic_lucide_triangle_alert')
                : $r('app.media.ic_lucide_info'),
              iconSize: 14,
              iconColor: this.row.noticeLevel === 'error'
                ? ORBIT_COLOR.statusDanger
                : this.row.noticeLevel === 'warning'
                  ? ORBIT_COLOR.statusWarning
                  : ORBIT_COLOR.fgMuted
            })
              .margin({ top: 2 })

            Text(this.row.noticeMessage)
              .attributeModifier(
                orbitTextMeta(
                  this.row.noticeLevel === 'error'
                    ? ORBIT_COLOR.statusDanger
                    : ORBIT_COLOR.fgSecondary
                )
              )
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
            Divider().color(ORBIT_COLOR.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
            Row({ space: OrbitTokens.SPACE_XS }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_fold_vertical'),
                iconSize: 12,
                iconColor: ORBIT_COLOR.fgMuted
              })
              if (
                this.row.dividerLabel.length > 0 &&
                this.row.dividerLabel.toLowerCase() !== 'context compacted automatically' &&
                this.row.dividerLabel.toLowerCase() !== 'context compacted'
              ) {
                Text(this.row.dividerLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              } else {
                Text($r('app.string.stage_context_compacted'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              }
            }
            .alignItems(VerticalAlign.Center)
            Divider().color(ORBIT_COLOR.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
        } else if (this.row.dividerSubKind === 'wakeup') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Divider().color(ORBIT_COLOR.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
            Row({ space: OrbitTokens.SPACE_XS }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_rotate_cw'),
                iconSize: 11,
                iconColor: ORBIT_COLOR.accentPrimary
              })
              if (
                this.row.dividerLabel.length > 0 &&
                this.row.dividerLabel.toLowerCase() !== 'resumed from background task'
              ) {
                Text(this.row.dividerLabel)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              } else {
                Text($r('app.string.stage_resumed_background'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              }
            }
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
            Divider().color(ORBIT_COLOR.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
        } else if (this.row.dividerSubKind === 'working') {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_brain'),
              iconSize: 13,
              iconColor: $r('app.color.icon_tertiary')
            })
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
        } else if (this.row.dividerSubKind === 'stall') {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Stack({ alignContent: Alignment.Center }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_triangle_alert'),
                  iconSize: 13,
                  iconColor: ORBIT_COLOR.statusWarning
                })
              }
              .width(14)
              .height(OrbitTokens.LINE_HEIGHT_META)
              .flexShrink(0)

              Text($r('app.string.stage_stalled_hint'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)

            if (this.allowInterrupt) {
              Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
                )
                .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .responseRegion(STALL_ACTION_HIT_REGIONS)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault })
                .hoverEffect(HoverEffect.Highlight)
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.store.interruptAndContinueCurrentAgent(
                    this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
                    this.agentId.trim().length > 0 ? this.agentId.trim() : undefined
                  );
                })
            }
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .backgroundColor(ORBIT_COLOR.statusWarningSoft)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .alignItems(HorizontalAlign.Start)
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
      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_git_fork'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.topbar_forkConversation')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .onClick((): void => {
          this.store.triggerHapticPreset('selection');
          void this.store.forkCurrentSessionAtSeq(this.resolveEffectiveForkSeq(), false);
        })

      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_git_branch'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.topbar_forkInWorktree')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .onClick((): void => {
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
                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_git_fork'),
                        iconSize: 14,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                    }
                    .width(OrbitTokens.CONTROL_SM)
                    .height(OrbitTokens.CONTROL_SM)
                    .responseRegion(FOOTER_ACTION_HIT_REGION)
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .bindMenu(this.renderForkMenu(), orbitNativeMenuOptions(Placement.BottomLeft))
                  } else {
                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_git_fork'),
                        iconSize: 14,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                    }
                    .width(OrbitTokens.CONTROL_SM)
                    .height(OrbitTokens.CONTROL_SM)
                    .responseRegion(FOOTER_ACTION_HIT_REGION)
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .hoverEffect(HoverEffect.Highlight)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .onClick((): void => {
                      this.store.triggerHapticPreset('selection');
                      void this.store.forkCurrentSessionAtSeq(this.resolveEffectiveForkSeq(), false);
                    })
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
  @Param allowInterrupt: boolean = true;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  build() {
    if (this.row.kind === 'user_prompt') {
      StagePromptRow({
        row: this.row,
        hostId: this.hostId,
        agentId: this.agentId,
        cwd: this.cwd,
        allowRewind: this.allowRewind
      })
        .reuse({ reuseId: (): string => 'user_prompt' })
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
        allowInterrupt: this.allowInterrupt,
        crewHostId: this.crewHostId,
        crewAgentId: this.crewAgentId
      })
    } else if (this.row.kind === 'md_rich') {
      StageMarkdownRichRow({
        row: this.row,
        hostId: this.hostId,
        cwd: this.cwd
      })
    } else if (this.row.kind === 'md_code') {
      StageMarkdownCodeRow({ row: this.row })
    } else if (this.row.kind === 'md_table') {
      StageMarkdownTableRow({
        row: this.row,
        hostId: this.hostId,
        cwd: this.cwd
      })
    } else if (this.row.kind === 'md_media') {
      StageMarkdownMediaRow({ row: this.row })
    } else if (this.row.kind === 'notice_divider') {
      StageNoticeDividerRow({
        row: this.row,
        hostId: this.hostId,
        agentId: this.agentId,
        allowInterrupt: this.allowInterrupt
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
@ComponentV2
export struct StageScopedRowsList {
  @Param @Require session: OrbitStageSession;
  @Param scopeKey: string = '';
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param isGenerating: boolean = false;
  @Param bottomInsetVp: number = OrbitTokens.SPACE_MD;
  @Param allowInterrupt: boolean = true;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  @Local private showJumpToLatestBtn: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  private listScroller: Scroller = new Scroller();
  private isAlive: boolean = false;
  private atBottomEdge: boolean = true;
  private hasUserScrolledUp: boolean = false;
  private lastVisibleIndex: number = 0;
  private lastViewportHeightVp: number = 0;
  private bottomJumpExpectedScope: string = '';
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

  aboutToAppear(): void {
    this.isAlive = true;
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.bottomSettler.cancel();
  }

  @Computed
  get listIdentityKeys(): string[] {
    return [`${this.scopeKey}::${this.session.key}`];
  }

  @Monitor('session', 'scopeKey')
  onScopeChanged(_mon: IMonitor): void {
    this.bottomSettler.cancel();
    this.atBottomEdge = true;
    this.hasUserScrolledUp = false;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.showJumpToLatestBtn = false;
  }

  @Monitor('session.commitRevision')
  onSessionCommitted(_mon: IMonitor): void {
    if (!this.hasUserScrolledUp && this.atBottomEdge && this.session.stageRows.length > 0) {
      this.scrollToBottomSafely(false);
    } else {
      this.syncJumpToLatestVisibility();
    }
  }

  private lastListItemIndex(): number {
    return this.session.stageRowsDataSource.totalCount();
  }

  private initialListBottomIndex(): number {
    // Untracked snapshot for one-shot `List({ initialIndex })` so splicing `stageRows` never
    // subscribes `build()` to `@Trace stageRows` mutations.
    return UIUtils.getTarget<OrbitStageRow[]>(this.session.stageRows).length;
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
    this.atBottomEdge = true;
    this.hasUserScrolledUp = false;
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
                  if (row.kind === 'md_plain') {
                    StageMarkdownPlainRow({ row: row })
                      .reuse({ reuseId: (): string => resolvePlainRowReuseId(row) })
                  } else if (row.kind === 'user_prompt') {
                    StagePromptRow({
                      row: row,
                      hostId: this.hostId,
                      agentId: this.agentId,
                      cwd: this.cwd,
                      allowRewind: false
                    })
                      .reuse({ reuseId: (): string => 'user_prompt' })
                  } else if (row.kind === 'notice_divider') {
                    StageNoticeDividerRow({
                      row: row,
                      hostId: this.hostId,
                      agentId: this.agentId,
                      allowInterrupt: this.allowInterrupt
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
                      allowInterrupt: this.allowInterrupt,
                      crewHostId: this.crewHostId,
                      crewAgentId: this.crewAgentId
                    })
                  }
                }
                .backgroundColor(ORBIT_COLOR.canvas)
              },
              (r: OrbitStageRow): string => `${r.rowKey}#${r.kind}`
            )

            ListItem() {
              Column()
                .width('100%')
                .height(Math.max(OrbitTokens.SPACE_LG, this.bottomInsetVp))
                .hitTestBehavior(HitTestMode.None)
            }
          }
          .cachedCount(6)
          .maintainVisibleContentPosition(true)
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.None)
          .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
          .onAppear(() => {
            this.scrollToBottomSafely(false, true);
          })
          .onAreaChange((_oldArea: Area, newArea: Area) => {
            const nextH = Number(newArea.height);
            if (!isNaN(nextH) && nextH > 0) {
              if (
                this.lastViewportHeightVp > 0 &&
                nextH < this.lastViewportHeightVp - 12 &&
                !this.hasUserScrolledUp &&
                this.atBottomEdge &&
                this.session.stageRows.length > 0
              ) {
                this.scrollToBottomSafely(false);
              }
              this.lastViewportHeightVp = nextH;
            }
          })
          .onWillScroll(
            (scrollOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): void => {
              if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
                if (scrollOffset < -2) {
                  if (scrollState === ScrollState.Scroll) {
                    // Active user upward drag always cancels programmatic bottom settle.
                    this.bottomSettler.cancel();
                    this.hasUserScrolledUp = true;
                    this.atBottomEdge = false;
                    this.syncJumpToLatestVisibility();
                  } else if (!this.bottomSettler.isActive()) {
                    this.hasUserScrolledUp = true;
                    this.atBottomEdge = false;
                    this.syncJumpToLatestVisibility();
                  }
                }
                if (this.store.keyboardHeightVp > 0) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              }
            }
          )
          .onScrollIndex((_firstIndex: number, endIndex: number) => {
            this.lastVisibleIndex = endIndex;
            const totalRows = this.session.stageRowsDataSource.totalCount();
            const lastRowIdx = Math.max(0, totalRows - 1);
            if (isScrollerTrulyAtBottom(this.listScroller, totalRows)) {
              this.atBottomEdge = true;
              this.hasUserScrolledUp = false;
            } else if (!this.bottomSettler.isActive() && (this.hasUserScrolledUp || endIndex < lastRowIdx)) {
              this.atBottomEdge = false;
            }
            this.syncJumpToLatestVisibility();
          })
          .onReachEnd(() => {
            this.atBottomEdge = true;
            this.hasUserScrolledUp = false;
            this.lastVisibleIndex = this.lastListItemIndex();
            this.syncJumpToLatestVisibility();
          })
        },
        (listKey: string): string => listKey
      )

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
              this.hasUserScrolledUp = false;
              this.scrollToBottomSafely(false, true);
            }
          })
        }
        .width(OrbitTokens.HIT_MIN)
        .height(OrbitTokens.HIT_MIN)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .margin({ bottom: OrbitTokens.SPACE_SM })
        .transition(resolveJumpLatestTransition(this.shellStore.reducedMotion))
        .zIndex(2)
      }
    }
    .width('100%')
    .height('100%')
  }
}
