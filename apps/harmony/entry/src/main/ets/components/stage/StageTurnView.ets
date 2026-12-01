import {
  OrbitCompactionModel,
  OrbitLiveSegmentModel,
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import { StageChangesBar } from './StageChangesBar';
import { isTurnStalled } from './StageFoldLogic';
import { StagePromptBubble } from './StagePromptBubble';
import { StageStepGroup } from './StageStepGroup';

@ComponentV2
export struct StageTurnView {
  @Param turn: OrbitStageTurnModel = new OrbitStageTurnModel({
    key: 'empty',
    turn_index: 0,
    anchor_seq: 0,
    user_prompt: null,
    is_compaction_command: false,
    folded_steps: [],
    work_counts: {
      edited_file_count: 0,
      created_file_count: 0,
      command_count: 0,
      read_file_count: 0,
      search_count: 0,
      subagent_count: 0,
      mcp_server_count: 0,
      other_tool_count: 0,
      thought_count: 0,
      narration_count: 0,
      action_steps: 0,
      total_steps: 0,
      failed_count: 0,
      denied_count: 0,
      unrecovered_failure_count: 0,
      additions: 0,
      deletions: 0
    },
    work_summary_label: '',
    work_summary_live_label: '',
    work_summary_includes_failure: false,
    thought_duration_ms: null,
    turn_duration_ms: null,
    terminal_reply: null,
    notices: [],
    live_segments: [],
    turn_diffs: [],
    has_error: false,
    has_unrecovered_error: false,
    has_active_item: false,
    started_at_ms: null,
    completed_at_ms: null
  });
  @Param isTurnActive: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    this.turn.syncActiveTurnFlags(this.isTurnActive);
  }

  @Monitor('isTurnActive', 'turn')
  onTurnActiveChanged(_mon: IMonitor): void {
    this.turn.syncActiveTurnFlags(this.isTurnActive);
  }

  @Computed
  get showTurnLevelStallBanner(): boolean {
    if (
      !isTurnStalled(
        this.isTurnActive,
        this.turn.latestActivityMs > 0 ? this.turn.latestActivityMs : null,
        this.turn.latestVisibleProgressMs > 0 ? this.turn.latestVisibleProgressMs : null
      )
    ) {
      return false;
    }
    // If the final displayed step is a running tool_call, StageToolRow renders the inline stall banner.
    const segs = this.turn.displaySegments;
    for (let i = segs.length - 1; i >= 0; i--) {
      const seg = segs[i];
      if (seg.kind === 'step_group' && seg.items.length > 0) {
        const last = seg.items[seg.items.length - 1];
        if (
          last.itemType === 'tool_call' &&
          (last.status === 'running' || (last.stepDescriptor !== null && last.stepDescriptor.is_running))
        ) {
          return false;
        }
        break;
      }
    }
    return true;
  }

  @Computed
  get isWorkedOnlyFoldableSettled(): boolean {
    if (this.isTurnActive) {
      return false;
    }
    if (this.turn.foldHint !== null) {
      return this.turn.foldHint.is_worked_only_foldable;
    }
    return false;
  }

  private isTerminalAssistantSegment(seg: OrbitLiveSegmentModel): boolean {
    if (this.isTurnActive || seg.kind !== 'assistant_message' || seg.item === null) {
      return false;
    }
    if (this.turn.terminalReply !== null) {
      return seg.item.itemKey === this.turn.terminalReply.itemKey;
    }
    const segs = this.turn.displaySegments;
    for (let i = segs.length - 1; i >= 0; i--) {
      if (segs[i].kind === 'assistant_message') {
        return segs[i].segKey === seg.segKey;
      }
    }
    return false;
  }

  private toggleSegmentStepsExpanded(seg: OrbitLiveSegmentModel): void {
    const duration = this.store.reducedMotion ? 0 : 180;
    if (duration > 0) {
      this.getUIContext().animateTo({ duration: duration, curve: Curve.EaseInOut }, () => {
        seg.stepsExpanded = !seg.stepsExpanded;
      });
    } else {
      seg.stepsExpanded = !seg.stepsExpanded;
    }
    this.store.triggerHapticPreset('selection');
  }

  private revealSegmentEarlierSteps(seg: OrbitLiveSegmentModel): void {
    seg.earlierStepsRevealed = true;
    seg.earlierStepsAnchorSeq = this.turn.anchorSeq;
  }

  private toggleTurnStepsExpanded(): void {
    const duration = this.store.reducedMotion ? 0 : 180;
    if (duration > 0) {
      this.getUIContext().animateTo({ duration: duration, curve: Curve.EaseInOut }, () => {
        this.turn.stepsExpanded = !this.turn.stepsExpanded;
      });
    } else {
      this.turn.stepsExpanded = !this.turn.stepsExpanded;
    }
    this.store.triggerHapticPreset('selection');
  }

  private revealTurnEarlierSteps(): void {
    this.turn.earlierStepsRevealed = true;
    this.turn.earlierStepsAnchorSeq = this.turn.anchorSeq;
  }

  @Builder
  private renderNoticeRow(notice: OrbitTimelineItemModel) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      SymbolGlyph(
        notice.level === 'error'
          ? $r('sys.symbol.exclamationmark_triangle_fill')
          : notice.level === 'warning'
            ? $r('sys.symbol.exclamationmark_triangle')
            : $r('sys.symbol.info_circle')
      )
        .fontSize(13)
        .fontColor([
          notice.level === 'error'
            ? this.store.palette.statusDanger
            : notice.level === 'warning'
              ? this.store.palette.statusWarning
              : this.store.palette.fgMuted
        ])
        .margin({ top: 2 })

      Text(notice.rawText)
        .attributeModifier(
          orbitTextMeta(
            notice.level === 'error'
              ? this.store.palette.statusDanger
              : this.store.palette.fgSecondary
          )
        )
        .copyOption(CopyOptions.LocalDevice)
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
    .backgroundColor(
      notice.level === 'error'
        ? this.store.palette.statusDangerSoft
        : notice.level === 'warning'
          ? this.store.palette.statusWarningSoft
          : this.store.palette.recessed
    )
    .borderRadius(OrbitTokens.RADIUS_SM)
    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  private renderCompactionDivider(label: string) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Divider().color(this.store.palette.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
      Text(label.length > 0 ? label : 'Context compacted')
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
      Divider().color(this.store.palette.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
    }
    .width('100%')
    .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderWakeupDivider(label: string) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Divider().color(this.store.palette.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
      Row({ space: 4 }) {
        SymbolGlyph($r('sys.symbol.clock'))
          .fontSize(11)
          .fontColor([this.store.palette.accentPrimary])
        Text(label.length > 0 ? label : 'Resumed from background task')
          .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
      }
      .padding({ left: 8, right: 8, top: 2, bottom: 2 })
      .backgroundColor(this.store.palette.subtleSurface)
      .borderRadius(999)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .alignItems(VerticalAlign.Center)
      Divider().color(this.store.palette.hairline).strokeWidth(OrbitTokens.HAIRLINE).layoutWeight(1)
    }
    .width('100%')
    .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderAssistantReply(item: OrbitTimelineItemModel, showActions: boolean) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      RichMarkdownView({
        modelBlocks: item.blocks,
        fallbackText: item.rawText,
        turnIndex: this.turn.turnIndex
      })

      if (showActions && item.rawText.trim().length > 0) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          OrbitCopyIconButton({
            content: item.rawText,
            toastLabel: 'Copied reply',
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
          if (this.turn.turnDurationMs >= 1000) {
            Text(`${Math.round(this.turn.turnDurationMs / 1000)}s`)
              .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
          }
        }
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderDisplaySegmentsBody() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      ForEach(
        this.turn.displaySegments,
        (seg: OrbitLiveSegmentModel) => {
          if (seg.kind === 'step_group') {
            StageStepGroup({
              items: seg.items,
              foldHint: seg.foldHint ?? this.turn.foldHint,
              earlierStepsRevealed: seg.earlierStepsRevealed,
              stepsExpanded: this.isWorkedOnlyFoldableSettled ? seg.stepsExpanded : true,
              showSummaryHeader: this.isWorkedOnlyFoldableSettled,
              isActive: seg.isRunning || (this.isTurnActive && !seg.hasFollowingContent),
              workSummaryLabel:
                seg.summary.length > 0 ? seg.summary : this.turn.workSummaryLabel,
              workSummaryLiveLabel:
                seg.liveSummaryLabel.length > 0
                  ? seg.liveSummaryLabel
                  : this.turn.workSummaryLiveLabel,
              workSummaryIncludesFailure:
                seg.summaryIncludesFailure || this.turn.workSummaryIncludesFailure,
              thoughtDurationMs:
                seg.thoughtDurationMs > 0 ? seg.thoughtDurationMs : this.turn.thoughtDurationMs,
              startedAtMs: seg.startedAtMs > 0 ? seg.startedAtMs : this.turn.startedAtMs,
              turnIndex: this.turn.turnIndex,
              onToggleStepsExpanded: () => {
                this.toggleSegmentStepsExpanded(seg);
              },
              onRevealEarlier: () => {
                this.revealSegmentEarlierSteps(seg);
              }
            })
          } else if (seg.kind === 'assistant_message' && seg.item !== null) {
            this.renderAssistantReply(seg.item, this.isTerminalAssistantSegment(seg))
          } else if (seg.kind === 'agent_message' && seg.item !== null) {
            StageAgentMessageCard({
              item: seg.item,
              turnIndex: this.turn.turnIndex
            })
          } else if (seg.kind === 'notice' && seg.item !== null) {
            this.renderNoticeRow(seg.item)
          } else if (seg.kind === 'compaction') {
            this.renderCompactionDivider(seg.label)
          } else if (seg.kind === 'wakeup') {
            this.renderWakeupDivider(seg.label)
          }
        },
        (seg: OrbitLiveSegmentModel): string => seg.segKey
      )

      if (this.turn.displaySegments.length === 0 && this.isTurnActive) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(this.store.palette.accentPrimary)
          Text(
            this.turn.workSummaryLiveLabel.length > 0
              ? this.turn.workSummaryLiveLabel
              : 'Working…'
          )
            .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted))
        }
        .alignItems(VerticalAlign.Center)
      }

      if (this.showTurnLevelStallBanner) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(13)
            .fontColor([this.store.palette.statusWarning])
          Text($r('app.string.stage_stalled_hint'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Button('Interrupt & Continue', { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard)
            )
            .height(28)
            .padding({ left: 10, right: 10 })
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
            .onClick(() => {
              this.store.interruptAndContinueCurrentAgent();
            })
        }
        .width('100%')
        .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: 6, bottom: 6 })
        .backgroundColor(this.store.palette.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderLegacyFallbackBody() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.turn.foldedSteps.length > 0) {
        StageStepGroup({
          items: this.turn.foldedSteps,
          foldHint: this.turn.foldHint,
          earlierStepsRevealed: this.turn.earlierStepsRevealed,
          stepsExpanded: this.turn.stepsExpanded,
          showSummaryHeader: this.isWorkedOnlyFoldableSettled,
          isActive: false,
          workSummaryLabel: this.turn.workSummaryLabel,
          workSummaryLiveLabel: this.turn.workSummaryLiveLabel,
          workSummaryIncludesFailure: this.turn.workSummaryIncludesFailure,
          thoughtDurationMs: this.turn.thoughtDurationMs,
          startedAtMs: this.turn.startedAtMs,
          turnIndex: this.turn.turnIndex,
          onToggleStepsExpanded: () => {
            this.toggleTurnStepsExpanded();
          },
          onRevealEarlier: () => {
            this.revealTurnEarlierSteps();
          }
        })
      }

      if (this.turn.compactions.length > 0) {
        ForEach(
          this.turn.compactions,
          (comp: OrbitCompactionModel) => {
            this.renderCompactionDivider(comp.label)
          },
          (comp: OrbitCompactionModel): string => comp.compactionKey
        )
      }

      if (this.turn.terminalReply !== null) {
        this.renderAssistantReply(this.turn.terminalReply, true)
      }

      if (this.turn.notices.length > 0) {
        ForEach(
          this.turn.notices,
          (notice: OrbitTimelineItemModel) => {
            this.renderNoticeRow(notice)
          },
          (notice: OrbitTimelineItemModel): string => notice.itemKey
        )
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: OrbitTokens.SPACE_MD }) {
      if (this.turn.userPrompt !== null) {
        StagePromptBubble({
          displayText: this.turn.userPrompt.displayText,
          slashDirective: this.turn.userPrompt.slashDirective,
          badges: this.turn.userPrompt.badges,
          inferredBadges: this.turn.userPrompt.inferredBadges
        })
      } else if (this.turn.agentMessage !== null) {
        StageAgentMessageCard({
          item: this.turn.agentMessage,
          turnIndex: this.turn.turnIndex
        })
      }

      if (this.turn.displaySegments.length > 0 || this.isTurnActive) {
        this.renderDisplaySegmentsBody()
      } else {
        this.renderLegacyFallbackBody()
      }

      StageChangesBar({ turn: this.turn })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
