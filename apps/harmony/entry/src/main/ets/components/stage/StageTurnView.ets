import {
  OrbitCompactionModel,
  OrbitLiveSegmentModel,
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitCompactMenu,
  orbitMenuItem,
  orbitMenuSymbol,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import { RichMarkdownView } from './RichMarkdownView';
import { StageAgentMessageCard } from './StageAgentMessageCard';
import { StageChangesBar } from './StageChangesBar';
import {
  RelativeTimestampParts,
  countTrailingUnrecoveredFailures,
  formatRelativeTimestampParts,
  isTurnStalled,
  resolveEffectiveWorkDurationMs
} from './StageFoldLogic';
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
  @Param isLastTurn: boolean = false;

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

  /**
   * Desktop `resolveCompletedTurnWorkFold` parity (`apps/desktop/src/lib/turn-delegation-split.ts:186-264`):
   * Collapses all pre-final `step_group` segments into ONE single `TurnWorkedDisclosure`
   * directly above the final assistant reply when the turn is settled, ends in a non-empty
   * assistant reply, and contains at least one action step.
   */
  @Computed
  get isWorkedOnlyFoldableSettled(): boolean {
    if (this.isTurnActive) {
      return false;
    }
    if (this.turn.foldHint !== null) {
      return this.turn.foldHint.is_worked_only_foldable;
    }
    const segs = this.turn.displaySegments;
    if (segs.length < 2) {
      return false;
    }
    const lastSeg = segs[segs.length - 1];
    if (
      lastSeg.kind !== 'assistant_message' ||
      lastSeg.item === null ||
      lastSeg.item.rawText.trim().length === 0
    ) {
      return false;
    }
    let totalActions = 0;
    for (let i = 0; i < segs.length - 1; i++) {
      if (segs[i].kind !== 'step_group') {
        return false;
      }
      totalActions += segs[i].actionSteps;
    }
    return totalActions > 0;
  }

  @Computed
  get combinedWorkedSteps(): OrbitTimelineItemModel[] {
    if (this.turn.foldedSteps.length > 0) {
      return this.turn.foldedSteps;
    }
    const segs = this.turn.displaySegments;
    const combined: OrbitTimelineItemModel[] = [];
    for (let i = 0; i < segs.length - 1; i++) {
      if (segs[i].kind === 'step_group') {
        const items = segs[i].items;
        for (let j = 0; j < items.length; j++) {
          combined.push(items[j]);
        }
      }
    }
    return combined;
  }

  @Computed
  get workedFinalReplyItem(): OrbitTimelineItemModel | null {
    if (this.turn.terminalReply !== null) {
      return this.turn.terminalReply;
    }
    const segs = this.turn.displaySegments;
    for (let i = segs.length - 1; i >= 0; i--) {
      if (segs[i].kind === 'assistant_message' && segs[i].item !== null) {
        return segs[i].item;
      }
    }
    return null;
  }

  @Computed
  get effectiveWorkedDurationMs(): number {
    let segWorkSum = 0;
    const segs = this.turn.displaySegments;
    for (let i = 0; i < segs.length; i++) {
      if (segs[i].kind === 'step_group') {
        segWorkSum += segs[i].workDurationMs;
      }
    }
    const base = resolveEffectiveWorkDurationMs(
      this.turn.workDurationMs,
      this.turn.turnDurationMs,
      this.turn.startedAtMs,
      this.turn.completedAtMs
    );
    if (base >= 1000) {
      return base;
    }
    return segWorkSum >= 1000 ? segWorkSum : 0;
  }

  @Computed
  get footerReplyText(): string {
    if (this.turn.terminalReply !== null && this.turn.terminalReply.rawText.trim().length > 0) {
      return this.turn.terminalReply.rawText;
    }
    const segs = this.turn.displaySegments;
    for (let i = segs.length - 1; i >= 0; i--) {
      const seg = segs[i];
      if (seg.kind === 'assistant_message' && seg.item !== null && seg.item.rawText.trim().length > 0) {
        return seg.item.rawText;
      }
    }
    return '';
  }

  @Computed
  get footerTimestamp(): RelativeTimestampParts {
    const ts = this.turn.completedAtMs > 0 ? this.turn.completedAtMs : this.turn.startedAtMs;
    return formatRelativeTimestampParts(ts, this.store.liveClockSec);
  }

  @Computed
  get canShowTurnFooter(): boolean {
    if (this.isTurnActive || this.turn.isCompactionCommand) {
      return false;
    }
    const hasReply = this.footerReplyText.trim().length > 0;
    const hasTime = this.footerTimestamp.kind !== 'none';
    const hasFork = this.canForkTurn;
    return hasReply || hasTime || hasFork;
  }

  @Computed
  get canForkTurn(): boolean {
    if (
      this.isTurnActive ||
      this.store.isNewSessionDraft ||
      this.store.selectedAgentId.length === 0
    ) {
      return false;
    }
    return this.isLastTurn || this.turn.anchorSeq > 0;
  }

  private setSegmentStepsExpanded(seg: OrbitLiveSegmentModel, nextExpanded: boolean): void {
    const nextState = nextExpanded ? 1 : -1;
    const motion = OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, this.store.reducedMotion);
    if (motion.duration > 0) {
      this.getUIContext().animateTo(motion, () => {
        seg.userStepsExpandState = nextState;
        seg.stepsExpanded = nextExpanded;
      });
    } else {
      seg.userStepsExpandState = nextState;
      seg.stepsExpanded = nextExpanded;
    }
    this.store.triggerHapticPreset('selection');
  }

  private revealSegmentEarlierSteps(seg: OrbitLiveSegmentModel): void {
    seg.earlierStepsRevealed = true;
    seg.earlierStepsAnchorSeq = this.turn.anchorSeq;
  }

  private setTurnStepsExpanded(nextExpanded: boolean): void {
    const nextState = nextExpanded ? 1 : -1;
    const motion = OrbitTheme.resolveMotion(OrbitTheme.MOTION_UI, this.store.reducedMotion);
    if (motion.duration > 0) {
      this.getUIContext().animateTo(motion, () => {
        this.turn.userStepsExpandState = nextState;
        this.turn.stepsExpanded = nextExpanded;
      });
    } else {
      this.turn.userStepsExpandState = nextState;
      this.turn.stepsExpanded = nextExpanded;
    }
    this.store.triggerHapticPreset('selection');
  }

  private revealTurnEarlierSteps(): void {
    this.turn.earlierStepsRevealed = true;
    this.turn.earlierStepsAnchorSeq = this.turn.anchorSeq;
  }

  @Builder
  private renderForkMenu() {
    Menu() {
      MenuItem({
        symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
        content: $r('app.string.topbar_forkConversation')
      })
        .attributeModifier(orbitMenuItem(this.store.palette))
        .onClick(() => {
          const seq = this.isLastTurn ? null : (this.turn.anchorSeq > 0 ? this.turn.anchorSeq : null);
          void this.store.forkCurrentSessionAtSeq(seq, false);
        })

      MenuItem({
        symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
        content: $r('app.string.topbar_forkInWorktree')
      })
        .attributeModifier(orbitMenuItem(this.store.palette))
        .onClick(() => {
          const seq = this.isLastTurn ? null : (this.turn.anchorSeq > 0 ? this.turn.anchorSeq : null);
          void this.store.forkCurrentSessionAtSeq(seq, true);
        })
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  @Builder
  private renderRelativeTimestamp(parts: RelativeTimestampParts) {
    if (parts.kind === 'just_now') {
      Text($r('app.string.time_justNow'))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
    } else if (parts.kind === 'mins') {
      Text($r('app.string.stage_time_mins_ago', parts.value))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
    } else if (parts.kind === 'hours') {
      Text($r('app.string.stage_time_hours_ago', parts.value))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
    } else if (parts.kind === 'days') {
      Text($r('app.string.stage_time_days_ago', parts.value))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
    } else if (parts.kind === 'date' && parts.dateText.length > 0) {
      Text(parts.dateText)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
    }
  }

  @Builder
  private renderTurnFooter() {
    if (this.canShowTurnFooter) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        if (this.footerReplyText.trim().length > 0) {
          OrbitCopyIconButton({
            content: this.footerReplyText,
            toastLabel: 'Copied reply',
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.CONTROL_PILL_MD
          })
        }

        if (this.canForkTurn) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.arrow_triangle_divide'))
              .fontSize(14)
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .fontColor([this.store.palette.fgMuted])
          }
          .width(OrbitTokens.CONTROL_PILL_MD)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.topbar_forkConversation'))
          .bindMenu(this.renderForkMenu())
        }

        if (this.footerTimestamp.kind !== 'none') {
          Row() {
            this.renderRelativeTimestamp(this.footerTimestamp)
          }
          .padding({ left: OrbitTokens.SPACE_XS })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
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
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_SM
    })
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
      if (label.length > 0 && label.toLowerCase() !== 'context compacted automatically' && label.toLowerCase() !== 'context compacted') {
        Text(label)
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
      } else {
        Text($r('app.string.stage_context_compacted'))
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
      }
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
      Row({ space: OrbitTokens.SPACE_XS }) {
        SymbolGlyph($r('sys.symbol.clock'))
          .fontSize(11)
          .fontColor([this.store.palette.accentPrimary])
        if (label.length > 0 && label.toLowerCase() !== 'resumed from background task') {
          Text(label)
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
        } else {
          Text($r('app.string.stage_resumed_background'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
        }
      }
      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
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
  private renderAssistantReply(item: OrbitTimelineItemModel) {
    Column({ space: 0 }) {
      RichMarkdownView({
        modelBlocks: item.blocks,
        fallbackText: item.rawText,
        turnIndex: this.turn.turnIndex
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderDisplaySegmentsBody() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.isWorkedOnlyFoldableSettled && this.combinedWorkedSteps.length > 0 && this.workedFinalReplyItem !== null) {
        // Desktop single-fold `TurnWorkedDisclosure` + final reply
        StageStepGroup({
          items: this.combinedWorkedSteps,
          foldHint: this.turn.foldHint,
          earlierStepsRevealed: this.turn.earlierStepsRevealed,
          disclosureMode: 'worked',
          userExpandState: this.turn.userStepsExpandState,
          autoOpenForError:
            this.turn.hasUnrecoveredError && countTrailingUnrecoveredFailures(this.combinedWorkedSteps) > 0,
          showSummaryHeader: true,
          isActive: false,
          workSummaryLabel: this.turn.workSummaryLabel,
          workSummaryLiveLabel: this.turn.workSummaryLiveLabel,
          workSummaryIncludesFailure: this.turn.workSummaryIncludesFailure,
          unrecoveredFailureCount: countTrailingUnrecoveredFailures(this.combinedWorkedSteps),
          workDurationMs: this.effectiveWorkedDurationMs,
          thoughtDurationMs: this.turn.thoughtDurationMs,
          startedAtMs: this.turn.startedAtMs,
          turnIndex: this.turn.turnIndex,
          onToggleStepsExpanded: (nextExpanded: boolean) => {
            this.setTurnStepsExpanded(nextExpanded);
          },
          onRevealEarlier: () => {
            this.revealTurnEarlierSteps();
          }
        })

        this.renderAssistantReply(this.workedFinalReplyItem)
      } else {
        ForEach(
          this.turn.displaySegments,
          (seg: OrbitLiveSegmentModel) => {
            if (seg.kind === 'step_group') {
              StageStepGroup({
                items: seg.items,
                foldHint: seg.foldHint ?? this.turn.foldHint,
                earlierStepsRevealed: seg.earlierStepsRevealed,
                disclosureMode: 'activity',
                userExpandState: seg.userStepsExpandState,
                autoOpenForError:
                  !(seg.isRunning || (this.isTurnActive && !seg.hasFollowingContent)) &&
                  !seg.hasFollowingContent &&
                  (seg.unrecoveredFailureCount > 0 || countTrailingUnrecoveredFailures(seg.items) > 0),
                showSummaryHeader: true,
                isActive: seg.isRunning || (this.isTurnActive && !seg.hasFollowingContent),
                workSummaryLabel:
                  seg.summary.length > 0 ? seg.summary : this.turn.workSummaryLabel,
                workSummaryLiveLabel:
                  seg.liveSummaryLabel.length > 0
                    ? seg.liveSummaryLabel
                    : this.turn.workSummaryLiveLabel,
                workSummaryIncludesFailure:
                  seg.summaryIncludesFailure || this.turn.workSummaryIncludesFailure,
                unrecoveredFailureCount:
                  seg.unrecoveredFailureCount > 0
                    ? seg.unrecoveredFailureCount
                    : countTrailingUnrecoveredFailures(seg.items),
                workDurationMs:
                  seg.workDurationMs > 0 ? seg.workDurationMs : this.effectiveWorkedDurationMs,
                thoughtDurationMs:
                  seg.thoughtDurationMs > 0 ? seg.thoughtDurationMs : this.turn.thoughtDurationMs,
                startedAtMs: seg.startedAtMs > 0 ? seg.startedAtMs : this.turn.startedAtMs,
                turnIndex: this.turn.turnIndex,
                onToggleStepsExpanded: (nextExpanded: boolean) => {
                  this.setSegmentStepsExpanded(seg, nextExpanded);
                },
                onRevealEarlier: () => {
                  this.revealSegmentEarlierSteps(seg);
                }
              })
            } else if (seg.kind === 'assistant_message' && seg.item !== null) {
              this.renderAssistantReply(seg.item)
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
      }

      if (this.turn.displaySegments.length === 0 && this.isTurnActive) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Image($r('app.media.orbit_thinking'))
            .width(14)
            .height(14)
            .objectFit(ImageFit.Contain)
            .fillColor($r('app.color.icon_tertiary'))
            .draggable(false)
          if (this.turn.workSummaryLiveLabel.length > 0) {
            Text(this.turn.workSummaryLiveLabel)
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          } else {
            Text($r('app.string.stage_working'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          }
        }
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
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
          Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard)
            )
            .height(OrbitTokens.CONTROL_PILL_SM)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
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
          disclosureMode: this.isWorkedOnlyFoldableSettled ? 'worked' : 'activity',
          userExpandState: this.turn.userStepsExpandState,
          autoOpenForError:
            this.turn.hasUnrecoveredError && countTrailingUnrecoveredFailures(this.turn.foldedSteps) > 0,
          showSummaryHeader: true,
          isActive: false,
          workSummaryLabel: this.turn.workSummaryLabel,
          workSummaryLiveLabel: this.turn.workSummaryLiveLabel,
          workSummaryIncludesFailure: this.turn.workSummaryIncludesFailure,
          unrecoveredFailureCount: countTrailingUnrecoveredFailures(this.turn.foldedSteps),
          workDurationMs: this.effectiveWorkedDurationMs,
          thoughtDurationMs: this.turn.thoughtDurationMs,
          startedAtMs: this.turn.startedAtMs,
          turnIndex: this.turn.turnIndex,
          onToggleStepsExpanded: (nextExpanded: boolean) => {
            this.setTurnStepsExpanded(nextExpanded);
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
        this.renderAssistantReply(this.turn.terminalReply)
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

      if (!this.isTurnActive && this.turn.turnDiffs.length > 0) {
        StageChangesBar({ turn: this.turn })
      }

      this.renderTurnFooter()
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
