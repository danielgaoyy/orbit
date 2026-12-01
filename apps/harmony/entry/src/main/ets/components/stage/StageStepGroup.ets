import { TurnFoldHintDto } from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTokens, orbitButtonMeta, orbitTextMeta } from '../../theme/OrbitTokens';
import { RichMarkdownView } from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import { StepFoldSliceResult, resolveStepFoldSlice } from './StageFoldLogic';
import { StageThinkingRow } from './StageThinkingRow';
import { StageToolRow } from './StageToolRow';

@ComponentV2
export struct StageStepGroup {
  @Param items: OrbitTimelineItemModel[] = [];
  @Param foldHint: TurnFoldHintDto | null = null;
  @Param earlierStepsRevealed: boolean = false;
  @Param stepsExpanded: boolean = true;
  @Param showSummaryHeader: boolean = false;
  @Param isActive: boolean = false;
  @Param workSummaryLabel: string = '';
  @Param workSummaryLiveLabel: string = '';
  @Param workSummaryIncludesFailure: boolean = false;
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;
  @Param turnIndex: number = 0;
  @Param onToggleStepsExpanded: () => void = () => {};
  @Param onRevealEarlier: () => void = () => {};

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get foldSlice(): StepFoldSliceResult {
    return resolveStepFoldSlice(this.items, this.foldHint, this.earlierStepsRevealed);
  }

  @Computed
  get summaryText(): string {
    if (this.isActive) {
      return this.workSummaryLiveLabel.length > 0 ? this.workSummaryLiveLabel : 'Working…';
    }
    return this.workSummaryLabel.length > 0
      ? this.workSummaryLabel
      : `Worked · ${this.items.length} steps`;
  }

  @Computed
  get visibleItems(): OrbitTimelineItemModel[] {
    const startIdx = this.foldSlice.startIndex;
    if (startIdx <= 0) {
      return this.items;
    }
    return this.items.slice(startIdx);
  }

  build() {
    if (this.items.length > 0) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        if (this.showSummaryHeader) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.isActive) {
              LoadingProgress()
                .width(13)
                .height(13)
                .color(this.store.palette.accentPrimary)
            } else if (
              this.workSummaryIncludesFailure ||
              this.foldSlice.trailingFailureStart !== null
            ) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
                .fontSize(12)
                .fontColor([this.store.palette.statusDanger])
            } else {
              SymbolGlyph($r('sys.symbol.checkmark_circle'))
                .fontSize(12)
                .fontColor([this.store.palette.fgMuted])
            }

            Text(this.summaryText)
              .attributeModifier(
                orbitTextMeta(
                  this.workSummaryIncludesFailure ||
                    this.foldSlice.trailingFailureStart !== null
                    ? this.store.palette.statusDanger
                    : this.store.palette.fgSecondary,
                  FontWeight.Medium
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            SymbolGlyph(
              this.stepsExpanded
                ? $r('sys.symbol.chevron_down')
                : $r('sys.symbol.chevron_right')
            )
              .fontSize(12)
              .fontColor([this.store.palette.fgMuted])
          }
          .width('100%')
          .constraintSize({ minHeight: 34 })
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
          .backgroundColor(this.store.palette.recessed)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.onToggleStepsExpanded();
          })
        }

        if (!this.showSummaryHeader || this.stepsExpanded) {
          Column({ space: OrbitTokens.SPACE_XS }) {
            if (this.foldSlice.hiddenCount > 0 && !this.earlierStepsRevealed) {
              Button(
                `Show ${this.foldSlice.hiddenCount} earlier steps`,
                { type: ButtonType.Capsule, stateEffect: true }
              )
                .attributeModifier(
                  orbitButtonMeta(
                    this.store.palette.fgSecondary,
                    this.store.palette.subtleSurface
                  )
                )
                .height(32)
                .padding({ left: 12, right: 12 })
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                .onClick(() => {
                  this.onRevealEarlier();
                  this.store.triggerHapticPreset('selection');
                })
            }

            ForEach(
              this.visibleItems,
              (item: OrbitTimelineItemModel) => {
                if (item.itemType === 'assistant_thinking') {
                  StageThinkingRow({
                    item: item,
                    thoughtDurationMs: this.thoughtDurationMs,
                    startedAtMs: this.startedAtMs
                  })
                } else if (item.itemType === 'tool_call') {
                  StageToolRow({
                    item: item
                  })
                } else if (item.itemType === 'assistant_message') {
                  if (item.blocks.length > 0 || item.rawText.trim().length > 0) {
                    RichMarkdownView({
                      modelBlocks: item.blocks,
                      fallbackText: item.rawText,
                      turnIndex: this.turnIndex
                    })
                  }
                } else if (item.itemType === 'agent_message') {
                  StageAgentMessageCard({
                    item: item,
                    turnIndex: this.turnIndex
                  })
                }
              },
              (item: OrbitTimelineItemModel): string => item.itemKey
            )
          }
          .width('100%')
          .padding({ left: this.showSummaryHeader ? OrbitTokens.SPACE_SM : 0 })
          .border(
            this.showSummaryHeader
              ? { width: { left: 2 }, color: this.store.palette.hairline }
              : { width: 0 }
          )
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }
}
