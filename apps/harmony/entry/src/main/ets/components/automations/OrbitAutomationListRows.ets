import {
  ConditionalTimerRecordDto,
  GoalRunRecordDto,
  HostCardDto,
  MonitorWatchRecordDto,
  ScheduleSpecDto,
  WorkflowRunRecordDto,
  formatWorkflowKindLabel
} from '../../model/OrbitTypes';
import {
  ORBIT_COLOR,
  OrbitTextModifier,
  OrbitTokens,
  orbitInteractiveRowBg,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitGlyph,
  OrbitSymbolSource
} from '../../theme/OrbitSymbolFont';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitIcon,
  OrbitSpinner
} from '../common/OrbitCommonControls';
import {
  OrbitAutomationFilterId,
  OrbitAutomationFilterSpec,
  OrbitAutomationFormKind,
  OrbitAutomationKindOption,
  OrbitAutomationListRow,
  OrbitAutomationTemplateSpec,
  formatCompactCountdown,
  isTimerArmed,
  orbitAutomationSecondClock,
  resolveAutomationCardBorder,
  resolveAutomationCardRadius,
  resolveAutomationStatusDotColor,
  resolveAutomationStatusLabel,
  resolveAutomationStatusTextColor,
  resolveMonitorKindIcon,
  resolveTimerConditionLabel
} from './OrbitAutomationsModel';

const COUNTDOWN_VISIBLE_AREA_RATIOS: number[] = [0.0, 0.01];

// Cached chrome-capped mono modifiers (1.45x maxFontScale) for compact badges, row counters, and KV rows.
export const MONO_CHROME_WARNING_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusWarning,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
export const MONO_CHROME_MUTED_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
export const MONO_CHROME_SECONDARY_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgSecondary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
export const MONO_CHROME_PRIMARY_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgPrimary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
export const MONO_CHROME_DIRECT_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDirect,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
export const MONO_CHROME_DANGER_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDanger,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

// ---------------------------------------------------------------------------
// Leaf @ComponentV2 Primitives (Zero @Trace store.palette bindings, stable keys)
// ---------------------------------------------------------------------------

/**
 * Isolated 1Hz countdown text node subscribed to the shared non-reactive `orbitAutomationSecondClock`.
 * Only this leaf `Text` repaints once per second while mounted, eliminating root-page re-renders
 * and list-row teardown/recreation during scrolling and pull-to-refresh.
 */
@ComponentV2
export struct OrbitAutomationCountdownText {
  @Param @Require fireAtMs: number;
  @Param isHero: boolean = false;

  @Local private countdownText: string = '00:00';
  private isMounted: boolean = false;
  private isVisible: boolean = true;
  private unsubscribeClock: (() => void) | null = null;

  private detachClock(): void {
    if (this.unsubscribeClock !== null) {
      this.unsubscribeClock();
      this.unsubscribeClock = null;
    }
  }

  private syncClockAndText(nowMs: number): void {
    const next = formatCompactCountdown(this.fireAtMs, nowMs);
    if (next !== this.countdownText) {
      this.countdownText = next;
    }
    const shouldSubscribe = this.isMounted && this.isVisible && this.fireAtMs > nowMs;
    if (!shouldSubscribe) {
      this.detachClock();
      return;
    }
    if (this.unsubscribeClock === null) {
      this.unsubscribeClock = orbitAutomationSecondClock.subscribe((tickNowMs: number): void => {
        this.syncClockAndText(tickNowMs);
      });
    }
  }

  private handleVisibleAreaChange(isExpanding: boolean, currentRatio: number): void {
    const nextVisible = currentRatio > 0 || isExpanding;
    if (nextVisible !== this.isVisible) {
      this.isVisible = nextVisible;
      this.syncClockAndText(Date.now());
    }
  }

  aboutToAppear(): void {
    this.detachClock();
    this.isMounted = true;
    this.isVisible = true;
    this.syncClockAndText(Date.now());
  }

  aboutToRecycle(): void {
    this.isMounted = false;
    this.isVisible = false;
    this.detachClock();
  }

  aboutToReuse(): void {
    this.detachClock();
    this.isMounted = true;
    this.isVisible = true;
    this.syncClockAndText(Date.now());
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.isVisible = false;
    this.detachClock();
  }

  @Monitor('fireAtMs')
  onFireAtChanged(_mon: IMonitor): void {
    this.syncClockAndText(Date.now());
  }

  build() {
    if (this.isHero) {
      Text(this.countdownText)
        .fontSize(OrbitTokens.FONT_TITLE)
        .fontFamily(OrbitTokens.FAMILY_MONO)
        .fontWeight(FontWeight.Bold)
        .fontColor(ORBIT_COLOR.statusWarning)
        .fontFeature('"tnum" 1')
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .onVisibleAreaChange(
          COUNTDOWN_VISIBLE_AREA_RATIOS,
          (isExpanding: boolean, currentRatio: number): void => {
            this.handleVisibleAreaChange(isExpanding, currentRatio);
          }
        )
    } else {
      Text(this.countdownText)
        .attributeModifier(MONO_CHROME_WARNING_MOD)
        .fontFeature('"tnum" 1')
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .padding({ left: 7, right: 7, top: 3, bottom: 3 })
        .backgroundColor(ORBIT_COLOR.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_XS)
        .onVisibleAreaChange(
          COUNTDOWN_VISIBLE_AREA_RATIOS,
          (isExpanding: boolean, currentRatio: number): void => {
            this.handleVisibleAreaChange(isExpanding, currentRatio);
          }
        )
    }
  }
}

@ComponentV2
export struct OrbitAutomationEmptyCard {
  @Param @Require emptyIcon: OrbitSymbolSource;
  @Param @Require emptyTitle: ResourceStr;
  @Param @Require emptySubtitle: ResourceStr;

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: this.emptyIcon,
          iconSize: 20,
          iconColor: ORBIT_COLOR.fgMuted
        })
      }
      .width(44)
      .height(44)
      .borderRadius(22)
      .backgroundColor(ORBIT_COLOR.subtleSurface)

      Text(this.emptyTitle)
        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
        .textAlign(TextAlign.Center)

      Text(this.emptySubtitle)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .textAlign(TextAlign.Center)
        .lineHeight(OrbitTokens.LINE_HEIGHT_META)
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_XL,
      right: OrbitTokens.SPACE_XL,
      top: OrbitTokens.SPACE_XL,
      bottom: OrbitTokens.SPACE_XL
    })
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(OrbitTokens.RADIUS_LG)
    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
    .clip(true)
    .alignItems(HorizontalAlign.Center)
  }
}

@ComponentV2
export struct OrbitAutomationGoalRow {
  @Param @Require goal: GoalRunRecordDto;
  @Param @Require row: OrbitAutomationListRow;
  @Param displayTitle: string = '';
  @Event onSelect: (goalId: string) => void = (_goalId: string): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.goal.status === 'running' || this.goal.status === 'verifying') {
            OrbitSpinner({
              spinnerSize: 15,
              tone: 'primary'
            })
          } else {
            Row()
              .width(OrbitTokens.DOT_SIZE_LG)
              .height(OrbitTokens.DOT_SIZE_LG)
              .borderRadius(4)
              .backgroundColor(resolveAutomationStatusDotColor(this.goal.status))
          }
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Column({ space: 2 }) {
          Text(this.displayTitle.trim().length > 0 ? this.displayTitle.trim() : this.goal.objective)
            .attributeModifier(
              orbitTextSubhead(
                this.row.dimmed ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgPrimary,
                FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Row({ space: 5 }) {
            Text($r('app.string.automations_detail_goal'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .flexShrink(0)
            Text('·')
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
              .flexShrink(0)
              .accessibilityLevel('no')
            Text(resolveAutomationStatusLabel(this.goal.status))
              .attributeModifier(
                orbitTextMeta(resolveAutomationStatusTextColor(this.goal.status), FontWeight.Medium)
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(this.goal.criteria.length > 0 ? 0 : 1)
            if (this.goal.criteria.length > 0) {
              Text('·')
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                .flexShrink(0)
                .accessibilityLevel('no')
              Text(
                $r(
                  'app.string.automations_criteria_progress',
                  this.row.passedCriteriaCount,
                  this.goal.criteria.length
                )
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Row({ space: 6 }) {
          Text(`${this.goal.current_iteration}/${this.goal.max_iterations}`)
            .attributeModifier(MONO_CHROME_MUTED_MOD)
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          OrbitIcon({
            icon: $r('sys.symbol.chevron_right'),
            iconSize: 15,
            iconColor: ORBIT_COLOR.fgFaint
          })
        }
        .flexShrink(0)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onSelect(this.goal.goal_id);
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationTimerRow {
  @Param @Require timer: ConditionalTimerRecordDto;
  @Param @Require row: OrbitAutomationListRow;
  @Event onSelect: (timerId: string) => void = (_timerId: string): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('sys.symbol.timer'),
            iconSize: 17,
            iconColor: isTimerArmed(this.timer)
              ? ORBIT_COLOR.statusWarning
              : ORBIT_COLOR.fgFaint
          })
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Column({ space: 2 }) {
          Text(
            this.timer.prompt.trim().length > 0
              ? this.timer.prompt
              : resolveTimerConditionLabel(this.timer)
          )
            .attributeModifier(
              orbitTextSubhead(
                this.row.dimmed ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgPrimary,
                FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Row({ space: 5 }) {
            Text($r('app.string.automations_detail_timer'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .flexShrink(0)
            Text('·')
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
              .flexShrink(0)
              .accessibilityLevel('no')
            if (isTimerArmed(this.timer)) {
              Text(resolveTimerConditionLabel(this.timer))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            } else {
              Text(resolveAutomationStatusLabel(this.timer.state))
                .attributeModifier(
                  orbitTextMeta(resolveAutomationStatusTextColor(this.timer.state), FontWeight.Medium)
                )
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Row({ space: 6 }) {
          if (isTimerArmed(this.timer)) {
            OrbitAutomationCountdownText({
              fireAtMs: this.timer.fire_at_ms,
              isHero: false
            })
          }
          OrbitIcon({
            icon: $r('sys.symbol.chevron_right'),
            iconSize: 15,
            iconColor: ORBIT_COLOR.fgFaint
          })
        }
        .flexShrink(0)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onSelect(this.timer.timer_id);
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationMonitorRow {
  @Param @Require monitor: MonitorWatchRecordDto;
  @Param @Require row: OrbitAutomationListRow;
  @Event onSelect: (monitorId: string) => void = (_monitorId: string): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: resolveMonitorKindIcon(this.monitor),
            iconSize: 17,
            iconColor: this.row.dimmed ? ORBIT_COLOR.fgFaint : ORBIT_COLOR.iconPrimary
          })
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Column({ space: 2 }) {
          Text(this.monitor.name)
            .attributeModifier(
              orbitTextSubhead(
                this.row.dimmed ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgPrimary,
                FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Row({ space: 5 }) {
            Row()
              .width(OrbitTokens.DOT_SIZE)
              .height(OrbitTokens.DOT_SIZE)
              .borderRadius(3)
              .backgroundColor(resolveAutomationStatusDotColor(this.monitor.status))
              .flexShrink(0)
              .accessibilityLevel('no')
            Text(resolveAutomationStatusLabel(this.monitor.status))
              .attributeModifier(
                orbitTextMeta(resolveAutomationStatusTextColor(this.monitor.status), FontWeight.Medium)
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(this.monitor.match_count > 0 ? 0 : 1)
            if (this.monitor.match_count > 0) {
              Text('·')
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                .flexShrink(0)
                .accessibilityLevel('no')
              Text($r('app.string.automations_matches_count', this.monitor.match_count))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        OrbitIcon({
          icon: $r('sys.symbol.chevron_right'),
          iconSize: 15,
          iconColor: ORBIT_COLOR.fgFaint
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onSelect(this.monitor.monitor_id);
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationWorkflowRow {
  @Param @Require workflow: WorkflowRunRecordDto;
  @Param @Require row: OrbitAutomationListRow;
  @Event onSelect: (runId: string) => void = (_runId: string): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.workflow.status === 'running') {
            OrbitSpinner({
              spinnerSize: 15,
              tone: 'primary'
            })
          } else {
            OrbitIcon({
              icon: OrbitGlyph.WORKFLOW,
              iconSize: 17,
              iconColor: this.row.dimmed ? ORBIT_COLOR.fgFaint : ORBIT_COLOR.iconPrimary
            })
          }
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Column({ space: 2 }) {
          Text(this.workflow.name)
            .attributeModifier(
              orbitTextSubhead(
                this.row.dimmed ? ORBIT_COLOR.fgSecondary : ORBIT_COLOR.fgPrimary,
                FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Row({ space: 5 }) {
            Text(formatWorkflowKindLabel(this.workflow.kind))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .flexShrink(0)
            Text('·')
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
              .flexShrink(0)
              .accessibilityLevel('no')
            Text(resolveAutomationStatusLabel(this.workflow.status))
              .attributeModifier(
                orbitTextMeta(resolveAutomationStatusTextColor(this.workflow.status), FontWeight.Medium)
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(this.workflow.steps.length > 0 ? 0 : 1)
            if (this.workflow.steps.length > 0) {
              Text('·')
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                .flexShrink(0)
                .accessibilityLevel('no')
              Text(
                $r(
                  'app.string.automations_steps_progress',
                  this.row.completedStepsCount,
                  this.workflow.steps.length
                )
              )
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        OrbitIcon({
          icon: $r('sys.symbol.chevron_right'),
          iconSize: 15,
          iconColor: ORBIT_COLOR.fgFaint
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onSelect(this.workflow.run_id);
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationScheduleRow {
  @Param @Require schedule: ScheduleSpecDto;
  @Param @Require row: OrbitAutomationListRow;
  @Event onSelect: (scheduleId: string) => void = (_scheduleId: string): void => {};
  @Event onToggle: (scheduleId: string, nextActive: boolean) => void = (
    _scheduleId: string,
    _nextActive: boolean
  ): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_SM }) {
        // Tap area for opening detail (strictly separate from trailing Toggle switch)
        Row({ space: OrbitTokens.SPACE_MD }) {
          Stack({ alignContent: Alignment.Center }) {
            OrbitIcon({
              icon: $r('sys.symbol.clock'),
              iconSize: 17,
              iconColor: this.schedule.status === 'active'
                ? ORBIT_COLOR.iconPrimary
                : ORBIT_COLOR.fgFaint
            })
          }
          .width(20)
          .height(20)
          .flexShrink(0)
          .accessibilityLevel('no')

          Column({ space: 2 }) {
            Text(this.schedule.name)
              .attributeModifier(
                orbitTextSubhead(
                  this.schedule.status === 'active'
                    ? ORBIT_COLOR.fgPrimary
                    : ORBIT_COLOR.fgMuted,
                  FontWeight.Medium
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')

            Row({ space: 5 }) {
              Text(this.row.cadenceLabel)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              if (this.schedule.status === 'paused') {
                Text('·')
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                  .flexShrink(0)
                  .accessibilityLevel('no')
                Text($r('app.string.automations_status_paused'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
                  .maxLines(1)
                  .flexShrink(0)
              } else if (this.schedule.run_count > 0) {
                Text('·')
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                  .flexShrink(0)
                  .accessibilityLevel('no')
                Text($r('app.string.automations_run_count_meta', this.schedule.run_count))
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
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MD,
          bottom: OrbitTokens.SPACE_MD
        })
        .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
        .hoverEffect(HoverEffect.Highlight)
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .onClick((): void => {
          this.onSelect(this.schedule.schedule_id);
        })

        Row() {
          Toggle({ type: ToggleType.Switch, isOn: this.schedule.status === 'active' })
            .selectedColor(ORBIT_COLOR.accentPrimaryFill)
            .switchPointColor(orbitSwitchPointColor(this.schedule.status === 'active'))
            .accessibilityText(this.schedule.name)
            .onChange((nextOn: boolean): void => {
              const currentlyActive = this.schedule.status === 'active';
              if (nextOn === currentlyActive) {
                return;
              }
              this.onToggle(this.schedule.schedule_id, nextOn);
            })
        }
        .padding({ right: OrbitTokens.SPACE_MD })
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationTemplateRow {
  @Param @Require templateSpec: OrbitAutomationTemplateSpec;
  @Param @Require row: OrbitAutomationListRow;
  @Event onApply: (tpl: OrbitAutomationTemplateSpec) => void = (_tpl: OrbitAutomationTemplateSpec): void => {};

  build() {
    Column({ space: 0 }) {
      if (this.row.showTopDivider) {
        Row() {
          Row()
            .layoutWeight(1)
            .height(OrbitTokens.HAIRLINE)
            .backgroundColor(ORBIT_COLOR.hairline)
        }
        .width('100%')
        .padding({ left: this.row.dividerIndent })
        .accessibilityLevel('no')
      }

      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: this.templateSpec.icon,
            iconSize: 17,
            iconColor: ORBIT_COLOR.iconSecondary
          })
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Column({ space: 2 }) {
          Text(this.templateSpec.title)
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Row({ space: 5 }) {
            Text(this.row.cadenceLabel)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
              .maxLines(1)
              .flexShrink(0)
            Text('·')
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
              .flexShrink(0)
              .accessibilityLevel('no')
            Text(this.templateSpec.desc)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        OrbitIcon({
          icon: $r('sys.symbol.chevron_right'),
          iconSize: 15,
          iconColor: ORBIT_COLOR.fgFaint
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.LIST_ROW_TWO_LINE_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_MD,
        bottom: OrbitTokens.SPACE_MD
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onApply(this.templateSpec);
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationHistoryToggleRow {
  @Param @Require row: OrbitAutomationListRow;
  @Param reducedMotion: boolean = false;
  @Event onToggleExpand: () => void = (): void => {};

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('sys.symbol.doc_text'),
            iconSize: 16,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width(20)
        .height(20)
        .flexShrink(0)
        .accessibilityLevel('no')

        Text($r('app.string.automations_section_history'))
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Text($r('app.string.automations_history_count', this.row.historyCount))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .fontFeature('"tnum" 1')
          .flexShrink(0)

        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(OrbitTokens.MENU_END_ICON_SIZE)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.fgFaint])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .flexShrink(0)
          .rotate({ angle: this.row.historyExpanded ? 180 : 0 })
          .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.reducedMotion))
          .accessibilityLevel('no')
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .attributeModifier(orbitInteractiveRowBg(ORBIT_COLOR.listCard, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
      .border(resolveAutomationCardBorder(this.row.cardPosition))
      .clip(true)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilitySelected(this.row.historyExpanded)
      .onClick((): void => {
        this.onToggleExpand();
      })
    }
    .width('100%')
    .padding({ top: this.row.hasTopGap ? OrbitTokens.SPACE_SECTION : OrbitTokens.SPACE_SM })
  }
}

@ComponentV2
export struct OrbitAutomationHistoryMoreRow {
  @Param @Require row: OrbitAutomationListRow;
  @Event onLoadMore: () => void = (): void => {};

  build() {
    Column({ space: 0 }) {
      Row() {
        Row()
          .layoutWeight(1)
          .height(OrbitTokens.HAIRLINE)
          .backgroundColor(ORBIT_COLOR.hairline)
      }
      .width('100%')
      .accessibilityLevel('no')

      Row() {
        Text($r('app.string.automations_show_more_history', this.row.remainingCount))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
      .hoverEffect(HoverEffect.Highlight)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .onClick((): void => {
        this.onLoadMore();
      })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(resolveAutomationCardRadius(this.row.cardPosition))
    .border(resolveAutomationCardBorder(this.row.cardPosition))
    .clip(true)
  }
}

@ComponentV2
export struct OrbitAutomationHostChip {
  @Param @Require hostCard: HostCardDto;
  @Param displayLabel: string = '';
  @Param isSelected: boolean = false;
  @Event onSelect: (hostId: string) => void = (_hostId: string): void => {};

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Text(this.displayLabel.length > 0 ? this.displayLabel : this.hostCard.display_name)
        .attributeModifier(
          orbitTextMeta(
            this.isSelected ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
            this.isSelected ? FontWeight.Medium : FontWeight.Regular
          )
        )
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .ellipsisMode(EllipsisMode.CENTER)
        .constraintSize({ maxWidth: 180 })
    }
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
    .backgroundColor(this.isSelected ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.listCard)
    .border({
      width: this.isSelected ? 1 : OrbitTokens.HAIRLINE,
      color: this.isSelected ? ORBIT_COLOR.borderStrong : ORBIT_COLOR.hairline
    })
    .accessibilityText(this.hostCard.display_name)
    .accessibilitySelected(this.isSelected)
    .onClick((): void => {
      this.onSelect(this.hostCard.host_id);
    })
  }
}

@ComponentV2
export struct OrbitAutomationFilterChip {
  @Param @Require spec: OrbitAutomationFilterSpec;
  @Param isSelected: boolean = false;
  @Param badgeCount: number = 0;
  @Event onSelect: (filterId: OrbitAutomationFilterId) => void = (_filterId: OrbitAutomationFilterId): void => {};

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: 5 }) {
        Text(this.spec.label)
          .attributeModifier(
            orbitTextMeta(
              this.isSelected ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
              this.isSelected ? FontWeight.Medium : FontWeight.Regular
            )
          )
          .maxLines(1)
        if (this.badgeCount > 0) {
          Text(`${this.badgeCount}`)
            .attributeModifier(this.isSelected ? MONO_CHROME_SECONDARY_MOD : MONO_CHROME_MUTED_MOD)
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        }
      }
      .alignItems(VerticalAlign.Center)
    }
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(this.isSelected ? ORBIT_COLOR.listCard : Color.Transparent)
    .border({
      width: this.isSelected ? OrbitTokens.HAIRLINE : 0,
      color: ORBIT_COLOR.hairline
    })
    .accessibilitySelected(this.isSelected)
    .onClick((): void => {
      this.onSelect(this.spec.id);
    })
  }
}

@ComponentV2
export struct OrbitAutomationKindChip {
  @Param @Require kindOption: OrbitAutomationKindOption;
  @Param isSelected: boolean = false;
  @Event onSelect: (kind: OrbitAutomationFormKind) => void = (_kind: OrbitAutomationFormKind): void => {};

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: 5 }) {
        OrbitIcon({
          icon: this.kindOption.icon,
          iconSize: 13,
          iconColor: this.isSelected ? ORBIT_COLOR.iconPrimary : ORBIT_COLOR.fgMuted
        })
        Text(this.kindOption.label)
          .attributeModifier(
            orbitTextMeta(
              this.isSelected ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted,
              this.isSelected ? FontWeight.Medium : FontWeight.Regular
            )
          )
          .maxLines(1)
      }
      .alignItems(VerticalAlign.Center)
    }
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(this.isSelected ? ORBIT_COLOR.listCard : Color.Transparent)
    .border({
      width: this.isSelected ? OrbitTokens.HAIRLINE : 0,
      color: ORBIT_COLOR.hairline
    })
    .accessibilitySelected(this.isSelected)
    .onClick((): void => {
      this.onSelect(this.kindOption.kind);
    })
  }
}

@ComponentV2
export struct OrbitAutomationPresetChip {
  @Param @Require chipLabel: ResourceStr;
  @Param presetValue: string = '';
  @Param isSelected: boolean = false;
  @Event onSelect: (presetValue: string) => void = (_presetValue: string): void => {};

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Text(this.chipLabel)
        .attributeModifier(
          orbitTextMeta(
            this.isSelected ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
            this.isSelected ? FontWeight.Medium : FontWeight.Regular
          )
        )
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .backgroundColor(this.isSelected ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface)
    .border({
      width: this.isSelected ? 1 : OrbitTokens.HAIRLINE,
      color: this.isSelected ? ORBIT_COLOR.borderStrong : Color.Transparent
    })
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .accessibilitySelected(this.isSelected)
    .onClick((): void => {
      this.onSelect(this.presetValue);
    })
  }
}
