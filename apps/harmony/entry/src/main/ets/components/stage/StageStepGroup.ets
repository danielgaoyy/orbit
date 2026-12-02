import { ToolStepDescriptorDto, TurnFoldHintDto, stripWorkspacePrefix } from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitDisclosureChevron } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import {
  StepFoldSliceResult,
  countTrailingUnrecoveredFailures,
  formatElapsedDurationSec,
  isThoughtOnlyStepGroup,
  resolveStepFoldSlice,
  resolveStepGroupEffectiveExpanded
} from './StageFoldLogic';
import { StageThinkingRow } from './StageThinkingRow';
import { StageToolRow } from './StageToolRow';

function resolveLiveToolSymbol(desc: ToolStepDescriptorDto | null): Resource {
  if (desc === null) {
    return $r('sys.symbol.wrench_and_screwdriver');
  }
  if (desc.kind === 'shell') {
    return $r('sys.symbol.code');
  }
  if (desc.kind === 'edit' || desc.kind === 'create' || desc.kind === 'file_edit') {
    return $r('sys.symbol.square_and_pencil');
  }
  if (desc.kind === 'read' || desc.kind === 'file_read') {
    return $r('sys.symbol.doc_text');
  }
  if (desc.kind === 'search') {
    return $r('sys.symbol.magnifyingglass');
  }
  if (desc.kind === 'subagent') {
    return $r('sys.symbol.person_2');
  }
  if (desc.kind === 'timer') {
    return $r('sys.symbol.clock');
  }
  return $r('sys.symbol.wrench_and_screwdriver');
}

/**
 * Desktop-parity unified step disclosure (`TurnWorkedDisclosure` + `TurnActivityDisclosure`
 * from `apps/desktop/src/components/stage/stage-step-group.tsx`).
 *
 * - Flat borderless Trace header directly on `--bg-canvas` (zero outer card/border).
 * - Defaults to collapsed (both live and settled) unless `autoOpenForError` triggers
 *   for a trailing unrecovered failure; explicit user toggles always take precedence.
 * - Completed tool groups render iconless (showing `AlertTriangle` only on unrecovered
 *   failure); thought-only disclosures show static thinking icon; active groups show the
 *   running tool/thinking icon + smooth shimmer + live elapsed timer.
 */
@ComponentV2
export struct StageStepGroup {
  @Param items: OrbitTimelineItemModel[] = [];
  @Param foldHint: TurnFoldHintDto | null = null;
  @Param earlierStepsRevealed: boolean = false;
  @Param disclosureMode: string = 'activity'; // 'worked' | 'activity'
  @Param userExpandState: number = 0; // 0 = auto, 1 = user expanded, -1 = user collapsed
  @Param autoOpenForError: boolean = false;
  @Param showSummaryHeader: boolean = true;
  @Param isActive: boolean = false;
  @Param workSummaryLabel: string = '';
  @Param workSummaryLiveLabel: string = '';
  @Param workSummaryIncludesFailure: boolean = false;
  @Param unrecoveredFailureCount: number = 0;
  @Param workDurationMs: number = 0;
  @Param thoughtDurationMs: number = 0;
  @Param startedAtMs: number = 0;
  @Param turnIndex: number = 0;
  @Param onToggleStepsExpanded: (nextExpanded: boolean) => void = (_next: boolean) => {};
  @Param onRevealEarlier: () => void = () => {};

  @Local private shimmerOpacity: number = 1.0;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;

  aboutToAppear(): void {
    this.syncShimmerAnimation();
  }

  @Monitor('isActive', 'shellStore.reducedMotion')
  onShimmerInputChanged(_mon: IMonitor): void {
    this.syncShimmerAnimation();
  }

  private syncShimmerAnimation(): void {
    if (this.isActive && !this.shellStore.reducedMotion) {
      this.shimmerOpacity = 0.96;
      this.getUIContext().animateTo(
        {
          duration: 1800,
          curve: Curve.EaseInOut,
          iterations: -1,
          playMode: PlayMode.Alternate
        },
        () => {
          this.shimmerOpacity = 0.48;
        }
      );
    } else {
      this.shimmerOpacity = 1.0;
    }
  }

  @Computed
  get foldSlice(): StepFoldSliceResult {
    return resolveStepFoldSlice(this.items, this.foldHint, this.earlierStepsRevealed);
  }

  @Computed
  get effectiveExpanded(): boolean {
    if (!this.showSummaryHeader) {
      return true;
    }
    return resolveStepGroupEffectiveExpanded(this.userExpandState, this.autoOpenForError);
  }

  @Computed
  get isThoughtOnly(): boolean {
    return this.disclosureMode !== 'worked' && isThoughtOnlyStepGroup(this.items);
  }

  @Computed
  get effectiveUnrecoveredCount(): number {
    if (this.unrecoveredFailureCount > 0) {
      return this.unrecoveredFailureCount;
    }
    return countTrailingUnrecoveredFailures(this.items);
  }

  @Computed
  get hasUnrecoveredFailure(): boolean {
    return (
      !this.isActive &&
      (this.effectiveUnrecoveredCount > 0 ||
        this.workSummaryIncludesFailure ||
        this.foldSlice.trailingFailureStart !== null)
    );
  }

  @Computed
  get activeLiveToolItem(): OrbitTimelineItemModel | null {
    if (!this.isActive || this.items.length === 0) {
      return null;
    }
    for (let i = this.items.length - 1; i >= 0; i--) {
      const it = this.items[i];
      if (
        it.itemType === 'tool_call' &&
        (it.status === 'running' || (it.stepDescriptor !== null && it.stepDescriptor.is_running))
      ) {
        return it;
      }
    }
    const last = this.items[this.items.length - 1];
    if (last.itemType === 'tool_call') {
      return last;
    }
    return null;
  }

  @Computed
  get liveElapsedLabel(): string {
    if (!this.isActive) {
      return '';
    }
    const liveTool = this.activeLiveToolItem;
    const startMs =
      liveTool !== null && liveTool.startedAtMs > 0
        ? liveTool.startedAtMs
        : this.startedAtMs;
    if (startMs <= 0) {
      return '';
    }
    const elapsedSec = Math.max(0, this.store.liveClockSec - Math.floor(startMs / 1000));
    return elapsedSec >= 1 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Computed
  get activeHeaderTitle(): ResourceStr {
    const liveTool = this.activeLiveToolItem;
    if (this.workSummaryLiveLabel.trim().length > 0) {
      return this.workSummaryLiveLabel.trim();
    }
    if (liveTool !== null && liveTool.stepDescriptor !== null) {
      const desc = liveTool.stepDescriptor;
      const target = desc.target.length > 0
        ? stripWorkspacePrefix(desc.target, this.store.activeCwd)
        : '';
      return target.length > 0 ? `${desc.verb} ${target}` : desc.verb;
    }
    if (this.items.length > 0 && this.items[this.items.length - 1].itemType === 'assistant_thinking') {
      return $r('app.string.stage_thinking_active');
    }
    return $r('app.string.stage_working');
  }

  @Computed
  get settledHeaderTitle(): ResourceStr {
    if (this.disclosureMode === 'worked') {
      if (this.workDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.workDurationMs / 1000));
        return $r('app.string.stage_worked_for', dur);
      }
      if (this.workSummaryLabel.trim().length > 0) {
        return this.workSummaryLabel.trim();
      }
      return $r('app.string.stage_worked');
    }
    if (this.isThoughtOnly) {
      if (this.thoughtDurationMs >= 1000) {
        const dur = formatElapsedDurationSec(Math.round(this.thoughtDurationMs / 1000));
        return $r('app.string.stage_thought_for', dur);
      }
      return this.items.length > 1
        ? $r('app.string.stage_thought_process')
        : $r('app.string.stage_thought_about_it');
    }
    if (this.workSummaryLabel.trim().length > 0) {
      return this.workSummaryLabel.trim();
    }
    return $r('app.string.stage_worked');
  }

  @Computed
  get showFailureSuffix(): boolean {
    return (
      !this.isActive &&
      this.effectiveUnrecoveredCount > 0 &&
      (this.disclosureMode === 'worked' || !this.workSummaryIncludesFailure)
    );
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
      Column({ space: 0 }) {
        if (this.showSummaryHeader) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.isActive) {
              if (this.activeLiveToolItem !== null) {
                SymbolGlyph(resolveLiveToolSymbol(this.activeLiveToolItem.stepDescriptor))
                  .fontSize(13)
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .fontColor([this.store.palette.iconSecondary])
                  .opacity(!this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)
              } else {
                Image($r('app.media.orbit_thinking'))
                  .width(14)
                  .height(14)
                  .objectFit(ImageFit.Contain)
                  .fillColor($r('app.color.icon_tertiary'))
                  .opacity(!this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)
                  .draggable(false)
              }
            } else if (this.isThoughtOnly) {
              Image($r('app.media.orbit_thinking'))
                .width(14)
                .height(14)
                .objectFit(ImageFit.Contain)
                .fillColor($r('app.color.icon_tertiary'))
                .draggable(false)
            } else if (this.hasUnrecoveredFailure) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
                .fontSize(13)
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .fontColor([this.store.palette.statusDanger])
            }

            Text(this.isActive ? this.activeHeaderTitle : this.settledHeaderTitle)
              .attributeModifier(
                orbitTextMeta(
                  this.hasUnrecoveredFailure
                    ? this.store.palette.statusDanger
                    : (this.isActive ? this.store.palette.fgPrimary : this.store.palette.fgMuted),
                  FontWeight.Medium
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
              .opacity(this.isActive && !this.shellStore.reducedMotion ? this.shimmerOpacity : 1.0)

            if (this.isActive && this.liveElapsedLabel.length > 0) {
              Text(this.liveElapsedLabel)
                .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                .flexShrink(0)
            }

            if (this.showFailureSuffix) {
              Text('·') // i18n-ignore
                .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
                .flexShrink(0)
              Text($r('app.string.stage_failed_count_suffix', this.effectiveUnrecoveredCount))
                .attributeModifier(orbitTextMeta(this.store.palette.statusDanger, FontWeight.Medium))
                .maxLines(1)
                .flexShrink(0)
            }

            OrbitDisclosureChevron({
              expanded: this.effectiveExpanded,
              iconSize: 12,
              slotSize: 16,
              iconColor: this.hasUnrecoveredFailure
                ? this.store.palette.statusDanger
                : this.store.palette.fgMuted
            })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
          .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.onToggleStepsExpanded(!this.effectiveExpanded);
          })
        }

        if (this.effectiveExpanded) {
          Column({ space: OrbitTokens.SPACE_MICRO }) {
            if (this.foldSlice.hiddenCount > 0 && !this.earlierStepsRevealed) {
              Row({ space: OrbitTokens.SPACE_XS }) {
                SymbolGlyph($r('sys.symbol.chevron_up_2'))
                  .fontSize(12)
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  .fontColor([this.store.palette.fgMuted])
                Text(
                  this.foldSlice.hiddenCount === 1
                    ? $r('app.string.stage_show_earlier_step')
                    : $r('app.string.stage_show_earlier_steps', this.foldSlice.hiddenCount)
                )
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                  .maxLines(1)
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
              .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_XS })
              .alignItems(VerticalAlign.Center)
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
          .padding(
            this.showSummaryHeader
              ? { left: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS }
              : { left: 0 }
          )
          .margin(this.showSummaryHeader ? { left: 6 } : { left: 0 })
          .border(
            this.showSummaryHeader
              ? { width: { left: 1 }, color: this.store.palette.hairline }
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
