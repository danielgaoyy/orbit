import { OrbitStageRow } from '../../model/viewmodels/OrbitStageRows';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import {
  OrbitCopyIconButton,
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow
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

@ComponentV2
export struct StagePromptRow {
  @Param @Require row: OrbitStageRow;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  build() {
    Column() {
      if (this.row.item !== null) {
        StagePromptBubble({
          displayText: this.row.item.displayText,
          slashDirective: this.row.item.slashDirective,
          badges: this.row.item.badges,
          inferredBadges: this.row.item.inferredBadges,
          hostId: this.store.selectedHostId,
          agentId: this.store.selectedAgentId,
          cwd: this.store.activeCwd,
          promptSeq: this.row.item.seq,
          timestampMs: this.row.item.startedAtMs,
          showActions: true,
          canRewind: this.row.item.seq > 0 && !this.row.isTurnActive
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

  build() {
    Column() {
      if (this.row.item !== null) {
        StageAgentMessageCard({
          item: this.row.item,
          turnIndex: this.row.turn.plainTurnIndex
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

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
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

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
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

                OrbitQuotableSpanText({
                  rowKey: this.row.rowKey,
                  spans: this.row.block.spans,
                  contentKey: this.row.block.contentSig,
                  blockVersion: this.row.block.blockVersion,
                  renderedPlainText: this.row.block.renderedPlainText,
                  quoteMappings: this.row.block.renderedQuoteMappings,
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
              OrbitQuotableSpanText({
                rowKey: this.row.rowKey,
                spans: this.row.block.spans,
                contentKey: this.row.block.contentSig,
                blockVersion: this.row.block.blockVersion,
                renderedPlainText: this.row.block.renderedPlainText,
                quoteMappings: this.row.block.renderedQuoteMappings,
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
            OrbitQuotableSpanText({
              rowKey: this.row.rowKey,
              spans: this.row.block.spans,
              contentKey: this.row.block.contentSig,
              blockVersion: this.row.block.blockVersion,
              renderedPlainText: this.row.block.renderedPlainText,
              quoteMappings: this.row.block.renderedQuoteMappings,
              colorKind: 'primary',
              headingLevel: 0,
              turnIndex: this.row.turn.plainTurnIndex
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

  build() {
    Column() {
      if (this.row.block !== null) {
        MarkdownTableBox({
          headers: this.row.block.tableHeaderTexts,
          rows: this.row.block.tableRowTexts,
          rowModels: this.row.block.tableRowModels,
          contentVersion: this.row.block.tableContentVersion,
          alignments: this.row.block.tableAlignments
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

@ComponentV2
export struct StageNoticeDividerRow {
  @Param @Require row: OrbitStageRow;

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
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_triangle_alert'),
              iconSize: 13,
              iconColor: ORBIT_COLOR.statusWarning
            })
            Text($r('app.string.stage_stalled_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
              )
              .height(OrbitTokens.CONTROL_PILL_SM)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault })
              .onClick(() => {
                this.store.interruptAndContinueCurrentAgent();
              })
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
 * Settled turn footer (`StageChangesBar` + Copy / Fork / Relative Timestamp).
 * Decoupled from 1 Hz `liveClockSec` (subscribes only to 1/60 Hz `liveClockMin`, and skips clock
 * reads entirely for turns older than 7 days), and receives session-hoisted `canForkWorktree`.
 */
@ComponentV2
export struct StageTurnMetaRow {
  @Param @Require row: OrbitStageRow;
  @Param canForkWorktree: boolean = false;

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
        .onClick(() => {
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
        .onClick(() => {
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
    } else if (this.footerTimestamp.kind === 'mins') {
      Text($r('app.string.stage_time_mins_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.footerTimestamp.kind === 'hours') {
      Text($r('app.string.stage_time_hours_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.footerTimestamp.kind === 'days') {
      Text($r('app.string.stage_time_days_ago', this.footerTimestamp.value))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    } else if (this.footerTimestamp.kind === 'date' && this.footerTimestamp.dateText.length > 0) {
      Text(this.footerTimestamp.dateText)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
    }
  }

  build() {
    Column() {
      Column({ space: OrbitTokens.SPACE_SM }) {
        if (this.row.showChangesBar) {
          StageChangesBar({ turn: this.row.turn })
        }

        if (this.row.showFooter) {
          Row({ space: 0 }) {
            if (this.row.footerReplyText.length > 0 || this.row.footerShowFork) {
              Row({ space: 0 }) {
                if (this.row.footerReplyText.length > 0) {
                  OrbitCopyIconButton({
                    content: this.row.footerReplyText,
                    toastLabel: $r('app.string.stage_copied_reply'),
                    accessibilityLabel: $r('app.string.action_copy'),
                    buttonSize: 24,
                    iconSize: 14,
                    iconColor: ORBIT_COLOR.fgMuted
                  })
                    .responseRegion({ x: -8, y: -8, width: 40, height: 40 })
                }

                if (this.row.footerShowFork) {
                  if (this.canForkWorktree) {
                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_git_fork'),
                        iconSize: 14,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                    }
                    .width(24)
                    .height(24)
                    .responseRegion({ x: -8, y: -8, width: 40, height: 40 })
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .bindMenu(this.renderForkMenu())
                  } else {
                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      OrbitIcon({
                        icon: $r('app.media.ic_lucide_git_fork'),
                        iconSize: 14,
                        iconColor: ORBIT_COLOR.fgMuted
                      })
                    }
                    .width(24)
                    .height(24)
                    .responseRegion({ x: -8, y: -8, width: 40, height: 40 })
                    .padding(0)
                    .backgroundColor(Color.Transparent)
                    .accessibilityText($r('app.string.topbar_forkConversation'))
                    .onClick(() => {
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
                left: this.row.footerReplyText.length > 0 || this.row.footerShowFork
                  ? OrbitTokens.SPACE_SM
                  : 0
              })
            }
          }
          .margin({
            left: this.row.footerReplyText.length > 0 || this.row.footerShowFork ? -5 : 0
          })
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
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
