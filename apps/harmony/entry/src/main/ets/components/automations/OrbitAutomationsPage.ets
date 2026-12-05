import { common } from '@kit.AbilityKit';
import { LengthMetrics, window } from '@kit.ArkUI';
import {
  ConditionalTimerRecordDto,
  GoalCriterionDto,
  GoalRunRecordDto,
  HostCardDto,
  MonitorWatchRecordDto,
  ScheduleRunRecordDto,
  ScheduleSpecDto,
  WorkflowRunRecordDto,
  WorkflowStepRecordDto,
  formatProviderLabel,
  formatWorkflowKindLabel
} from '../../model/OrbitTypes';
import {
  OrbitHarmonyStore,
  OrbitScopedAutomationsData
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { encodeSidePanelKeyTuple } from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_COLOR,
  OrbitInputModifier,
  OrbitTextModifier,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitInteractiveRowBg,
  orbitSwitchPointColor,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitHeaderIconButton,
  OrbitIcon,
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
import { formatCompactSidebarHostLabel } from '../shell/TopBarDisplayModel';
import { OrbitPullRefreshController } from '../settings/OrbitSettingsNavModel';
import {
  ORBIT_AUTOMATION_CRON_PRESETS,
  ORBIT_AUTOMATION_CUSTOM_CRON,
  ORBIT_AUTOMATION_FILTERS,
  ORBIT_AUTOMATION_KIND_OPTIONS,
  ORBIT_AUTOMATION_TEMPLATES,
  ORBIT_AUTOMATION_TIMER_PRESETS,
  OrbitAutomationCronPresetSpec,
  OrbitAutomationDetailRef,
  OrbitAutomationFilterId,
  OrbitAutomationFilterSpec,
  OrbitAutomationFormKind,
  OrbitAutomationKindOption,
  OrbitAutomationListRow,
  OrbitAutomationTemplateSpec,
  OrbitAutomationTimerPresetSpec,
  OrbitAutomationViewMode,
  OrbitAutomationsProjection,
  buildAutomationListRows,
  computeAutomationsDataFingerprint,
  defaultFormKindForFilter,
  extractAutomationsFromHostDetail,
  filterBadgeCount,
  formatAutomationDurationHuman,
  formatCompactCountdown,
  formatCronHumanResource,
  isGoalActiveStatus,
  isMonitorActiveStatus,
  isTimerArmed,
  isWorkflowActiveStatus,
  matchCronPresetExpr,
  orbitAutomationSecondClock,
  projectAutomationsView,
  resolveAutomationCardBorder,
  resolveAutomationCardRadius,
  resolveAutomationStatusDotColor,
  resolveAutomationStatusLabel,
  resolveAutomationStatusTextColor,
  resolveMonitorKindIcon,
  resolveMonitorKindLabel,
  resolveMonitorTargetText,
  resolveTimerConditionLabel,
  resolveTimerResolvedReasonLabel
} from './OrbitAutomationsModel';

const HISTORY_PAGE_SIZE: number = 20;
const PULL_REFRESH_TIMEOUT_MS: number = 10_000;
const MIN_PULL_REFRESH_MS: number = 260;
const COUNTDOWN_VISIBLE_AREA_RATIOS: number[] = [0.0, 0.01];
const STRIP_FADING_EDGE_VP: number = 20;

// Cached chrome-capped mono modifiers (1.45x maxFontScale) for compact badges, row counters, and KV rows.
const MONO_CHROME_WARNING_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusWarning,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const MONO_CHROME_MUTED_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const MONO_CHROME_SECONDARY_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgSecondary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const MONO_CHROME_PRIMARY_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgPrimary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const MONO_CHROME_DIRECT_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDirect,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const MONO_CHROME_DANGER_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDanger,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

interface OrbitAutomationDraftSnapshot {
  scheduleEditVersion: number;
  timerEditVersion: number;
  goalEditVersion: number;
  monitorEditVersion: number;
  workflowEditVersion: number;
  createKind: OrbitAutomationFormKind;
  draftSchedName: string;
  draftSchedCron: string;
  draftSchedCustomCronMode: boolean;
  draftSchedPrompt: string;
  draftSchedWorktree: boolean;
  draftTimerSecs: string;
  draftTimerCustomMode: boolean;
  draftTimerCond: string;
  draftTimerPrompt: string;
  draftGoalObjective: string;
  draftGoalVerifyCmd: string;
  draftGoalMaxIter: string;
  draftMonitorName: string;
  draftMonitorKind: string;
  draftMonitorTarget: string;
  draftMonitorPattern: string;
  draftWorkflowName: string;
  draftWorkflowPrompt: string;
}

interface OrbitAutomationResolvedDetail {
  detailKind: OrbitAutomationFormKind | 'none';
  schedule: ScheduleSpecDto | null;
  goal: GoalRunRecordDto | null;
  timer: ConditionalTimerRecordDto | null;
  monitor: MonitorWatchRecordDto | null;
  workflow: WorkflowRunRecordDto | null;
}

const EMPTY_RESOLVED_DETAIL: OrbitAutomationResolvedDetail = {
  detailKind: 'none',
  schedule: null,
  goal: null,
  timer: null,
  monitor: null,
  workflow: null
};

function defaultAutomationDraftSnapshot(): OrbitAutomationDraftSnapshot {
  return {
    scheduleEditVersion: 0,
    timerEditVersion: 0,
    goalEditVersion: 0,
    monitorEditVersion: 0,
    workflowEditVersion: 0,
    createKind: 'schedule',
    draftSchedName: '',
    draftSchedCron: '0 9 * * *',
    draftSchedCustomCronMode: false,
    draftSchedPrompt: '',
    draftSchedWorktree: false,
    draftTimerSecs: '300',
    draftTimerCustomMode: false,
    draftTimerCond: 'never',
    draftTimerPrompt: '',
    draftGoalObjective: '',
    draftGoalVerifyCmd: '',
    draftGoalMaxIter: '6',
    draftMonitorName: '',
    draftMonitorKind: 'command_stream',
    draftMonitorTarget: '',
    draftMonitorPattern: '',
    draftWorkflowName: '',
    draftWorkflowPrompt: ''
  };
}

function emptyAutomationsData(): OrbitScopedAutomationsData {
  return {
    schedules: [],
    timers: [],
    goals: [],
    monitors: [],
    workflows: []
  };
}

// ---------------------------------------------------------------------------
// Leaf @ComponentV2 Primitives (Zero @Trace store.palette bindings, stable keys)
// ---------------------------------------------------------------------------

/**
 * Isolated 1Hz countdown text node subscribed to the shared non-reactive `orbitAutomationSecondClock`.
 * Only this leaf `Text` repaints once per second while mounted, eliminating root-page re-renders
 * and list-row teardown/recreation during scrolling and pull-to-refresh.
 */
@ComponentV2
struct OrbitAutomationCountdownText {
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
struct OrbitAutomationEmptyCard {
  @Param @Require emptyIcon: Resource;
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
struct OrbitAutomationGoalRow {
  @Param @Require goal: GoalRunRecordDto;
  @Param @Require row: OrbitAutomationListRow;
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
          Text(this.goal.objective)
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
            icon: $r('app.media.ic_lucide_chevron_right'),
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
struct OrbitAutomationTimerRow {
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
            icon: $r('app.media.ic_lucide_timer'),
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
            icon: $r('app.media.ic_lucide_chevron_right'),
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
struct OrbitAutomationMonitorRow {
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
          icon: $r('app.media.ic_lucide_chevron_right'),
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
struct OrbitAutomationWorkflowRow {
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
              icon: $r('app.media.ic_lucide_workflow'),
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
          icon: $r('app.media.ic_lucide_chevron_right'),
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
struct OrbitAutomationScheduleRow {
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
              icon: $r('app.media.ic_lucide_clock'),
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
struct OrbitAutomationTemplateRow {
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
          icon: $r('app.media.ic_lucide_chevron_right'),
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
struct OrbitAutomationHistoryToggleRow {
  @Param @Require row: OrbitAutomationListRow;
  @Param reducedMotion: boolean = false;
  @Event onToggleExpand: () => void = (): void => {};

  build() {
    Column({ space: 0 }) {
      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_scroll_text'),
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
struct OrbitAutomationHistoryMoreRow {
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
struct OrbitAutomationHostChip {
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
struct OrbitAutomationFilterChip {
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
struct OrbitAutomationKindChip {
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
struct OrbitAutomationPresetChip {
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

/**
 * Standalone Full-Screen Automations Page (mirroring `OrbitSettingsRoot` chrome & navigation).
 * - Presented via full-screen `bindContentCover` (`kind: 'automations'`), completely separated from
 *   the multi-tab workspace Side Panel drawer so no unrelated session tabs appear above it.
 * - Unified "All" landing view: surfaces live/armed work first, Apple Shortcuts–style schedule rows with
 *   1-tap Toggle switches, quick templates, and virtualized folded history (`Repeat.virtualScroll`).
 * - Reliable pull-to-refresh via `OrbitPullRefreshController` decoupled from `HostDetailDto` push cache
 *   syncs (eliminating the `HostChanged` -> `hostDetailRevision` -> `loadScopedAutomations` infinite loop).
 * - Full-screen in-page navigation (`list` -> `detail` / `create`) with native System Back unwind
 *   via `shellStore.setFullScreenSubpageBackHandler`.
 */
@ComponentV2
export struct OrbitAutomationsPage {
  @Param initialHostId: string = '';
  @Param initialAgentId: string | null = null;
  @Param initialCwd: string | null = null;
  @Event onClose: () => void = () => {};

  @Local private targetHostId: string = '';
  @Local private activeFilter: OrbitAutomationFilterId = 'all';
  @Local private viewMode: OrbitAutomationViewMode = 'list';
  @Local private detailRef: OrbitAutomationDetailRef | null = null;
  @Local private createKind: OrbitAutomationFormKind = 'schedule';
  @Local private data: OrbitScopedAutomationsData = emptyAutomationsData();
  @Local private pullRefreshing: boolean = false;
  @Local private historyExpanded: boolean = false;
  @Local private historyVisibleLimit: number = HISTORY_PAGE_SIZE;
  @Local private detailScheduleRuns: ScheduleRunRecordDto[] = [];

  // Schedule create draft
  @Local private draftSchedName: string = '';
  @Local private draftSchedCron: string = '0 9 * * *';
  @Local private draftSchedCustomCronMode: boolean = false;
  @Local private draftSchedPrompt: string = '';
  @Local private draftSchedWorktree: boolean = false;

  // Timer create draft
  @Local private draftTimerSecs: string = '300';
  @Local private draftTimerCustomMode: boolean = false;
  @Local private draftTimerCond: string = 'never';
  @Local private draftTimerPrompt: string = '';

  // Goal create draft
  @Local private draftGoalObjective: string = '';
  @Local private draftGoalVerifyCmd: string = '';
  @Local private draftGoalMaxIter: string = '6';

  // Monitor create draft
  @Local private draftMonitorName: string = '';
  @Local private draftMonitorKind: string = 'command_stream';
  @Local private draftMonitorTarget: string = '';
  @Local private draftMonitorPattern: string = '';

  // Workflow create draft
  @Local private draftWorkflowName: string = '';
  @Local private draftWorkflowPrompt: string = '';

  // Per-form submitting locks bound to active target (R3-P1-10)
  @Local private submittingSchedule: boolean = false;
  @Local private submittingTimer: boolean = false;
  @Local private submittingGoal: boolean = false;
  @Local private submittingMonitor: boolean = false;
  @Local private submittingWorkflow: boolean = false;
  @Local private detailActionRevision: number = 0;

  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  private pullRefreshSafetyTimerId: number = -1;
  private pullRefreshMinTimerId: number = -1;
  private pullRefreshCancelWait: (() => void) | null = null;
  private pullRefreshRunSeq: number = 0;
  private readonly activeDetailActions: Set<string> = new Set<string>();
  private boundWindow: window.Window | null = null;
  private readonly inputSubheadTransparent: OrbitInputModifier =
    orbitInputSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted, Color.Transparent);
  private readonly inputMonoTransparent: OrbitInputModifier =
    orbitInputMono(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted, Color.Transparent);
  private readonly inputMonoRecessed: OrbitInputModifier =
    orbitInputMono(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.fgMuted, ORBIT_COLOR.recessed);
  private draftsByTargetKey: Map<string, OrbitAutomationDraftSnapshot> =
    new Map<string, OrbitAutomationDraftSnapshot>();
  private lastTargetKey: string = '';
  private lastSyncedHostDetailRev: number = -1;
  private lastDataFingerprint: string = '';
  private rpcInFlightCount: number = 0;
  private pendingScheduleRunsSync: boolean = false;
  private loadSeq: number = 0;
  private scheduleEditVersion: number = 0;
  private timerEditVersion: number = 0;
  private goalEditVersion: number = 0;
  private monitorEditVersion: number = 0;
  private workflowEditVersion: number = 0;
  private disposed: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private readonly handleWindowEvent: (eventType: window.WindowEventType) => void = (
    eventType: window.WindowEventType
  ): void => {
    if (this.disposed) {
      return;
    }
    if (
      eventType === window.WindowEventType.WINDOW_HIDDEN ||
      eventType === window.WindowEventType.WINDOW_DESTROYED
    ) {
      orbitAutomationSecondClock.pause();
    } else if (
      eventType === window.WindowEventType.WINDOW_SHOWN ||
      (eventType === window.WindowEventType.WINDOW_ACTIVE && !this.store.isInBackgroundMode())
    ) {
      orbitAutomationSecondClock.resume();
    }
  };

  private readonly subpageBackHandler: () => boolean = (): boolean => {
    if (this.viewMode !== 'list') {
      dismissHarmonyKeyboard(this.getUIContext());
      this.returnToList();
      return true;
    }
    return false;
  };

  private readonly handleOpenGoalDetail: (goalId: string) => void = (goalId: string): void => {
    this.openDetail('goal', goalId);
  };

  private readonly handleOpenTimerDetail: (timerId: string) => void = (timerId: string): void => {
    this.openDetail('timer', timerId);
  };

  private readonly handleOpenMonitorDetail: (monitorId: string) => void = (monitorId: string): void => {
    this.openDetail('monitor', monitorId);
  };

  private readonly handleOpenWorkflowDetail: (runId: string) => void = (runId: string): void => {
    this.openDetail('workflow', runId);
  };

  private readonly handleOpenScheduleDetail: (scheduleId: string) => void = (scheduleId: string): void => {
    this.openDetail('schedule', scheduleId);
  };

  private readonly handleToggleSchedule: (scheduleId: string, nextActive: boolean) => void = (
    scheduleId: string,
    nextActive: boolean
  ): void => {
    if (nextActive) {
      this.store.resumeScopedSchedule(this.resolvedHostId, scheduleId);
    } else {
      this.store.pauseScopedSchedule(this.resolvedHostId, scheduleId);
    }
  };

  private readonly handleApplyTemplate: (tpl: OrbitAutomationTemplateSpec) => void = (
    tpl: OrbitAutomationTemplateSpec
  ): void => {
    this.applyScheduleTemplate(tpl);
  };

  private readonly handleToggleHistory: () => void = (): void => {
    this.store.triggerHapticPreset('selection');
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.shellStore.reducedMotion,
      (): void => {
        this.historyExpanded = !this.historyExpanded;
        if (!this.historyExpanded) {
          this.historyVisibleLimit = HISTORY_PAGE_SIZE;
        }
      }
    );
  };

  private readonly handleLoadMoreHistory: () => void = (): void => {
    this.store.triggerHapticPreset('selection');
    this.historyVisibleLimit += HISTORY_PAGE_SIZE;
  };

  private readonly handleSelectCronPreset: (presetExpr: string) => void = (
    presetExpr: string
  ): void => {
    if (presetExpr === ORBIT_AUTOMATION_CUSTOM_CRON) {
      this.draftSchedCustomCronMode = true;
    } else {
      this.draftSchedCustomCronMode = false;
      this.draftSchedCron = presetExpr;
    }
    this.markFormEdited('schedule');
    this.store.triggerHapticPreset('selection');
  };

  private readonly handleSelectTimerPreset: (presetSecondsText: string) => void = (
    presetSecondsText: string
  ): void => {
    if (presetSecondsText === '0') {
      this.draftTimerCustomMode = true;
    } else {
      this.draftTimerCustomMode = false;
      this.draftTimerSecs = presetSecondsText;
    }
    this.markFormEdited('timer');
    this.store.triggerHapticPreset('selection');
  };

  private readonly handleSelectHost: (hostId: string) => void = (hostId: string): void => {
    if (this.resolvedHostId !== hostId) {
      this.targetHostId = hostId;
      this.store.triggerHapticPreset('selection');
    }
  };

  private readonly handleSelectFilter: (filterId: OrbitAutomationFilterId) => void = (
    filterId: OrbitAutomationFilterId
  ): void => {
    if (this.activeFilter !== filterId) {
      this.activeFilter = filterId;
      this.historyExpanded = false;
      this.historyVisibleLimit = HISTORY_PAGE_SIZE;
      this.store.triggerHapticPreset('selection');
    }
  };

  private readonly handleSelectCreateKind: (kind: OrbitAutomationFormKind) => void = (
    kind: OrbitAutomationFormKind
  ): void => {
    if (this.createKind !== kind) {
      this.createKind = kind;
      this.store.triggerHapticPreset('selection');
    }
  };

  @Computed
  get resolvedHostId(): string {
    if (this.targetHostId.trim().length > 0) {
      const cleanTarget = this.targetHostId.trim();
      if (this.store.hosts.length === 0) {
        return cleanTarget;
      }
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === cleanTarget) {
          return cleanTarget;
        }
      }
    }
    if (this.initialHostId.trim().length > 0) {
      const cleanInit = this.initialHostId.trim();
      if (this.store.hosts.length === 0) {
        return cleanInit;
      }
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === cleanInit) {
          return cleanInit;
        }
      }
    }
    if (this.store.selectedHostId.trim().length > 0) {
      const cleanSel = this.store.selectedHostId.trim();
      if (this.store.hosts.length === 0) {
        return cleanSel;
      }
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === cleanSel) {
          return cleanSel;
        }
      }
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0].host_id : '';
  }

  private get resolvedAgentId(): string | null {
    const cleanInitHost = this.initialHostId.trim();
    if (cleanInitHost.length > 0 && this.resolvedHostId !== cleanInitHost) {
      return null;
    }
    if (this.initialAgentId !== null && this.initialAgentId.trim().length > 0) {
      return this.initialAgentId.trim();
    }
    if (
      this.resolvedHostId === this.store.selectedHostId.trim() &&
      this.store.selectedAgentId.trim().length > 0
    ) {
      return this.store.selectedAgentId.trim();
    }
    return null;
  }

  private get resolvedCwd(): string | null {
    const cleanInitHost = this.initialHostId.trim();
    if (cleanInitHost.length > 0 && this.resolvedHostId !== cleanInitHost) {
      return null;
    }
    if (this.initialCwd !== null && this.initialCwd.trim().length > 0) {
      return this.initialCwd;
    }
    if (
      this.resolvedHostId === this.store.selectedHostId.trim() &&
      this.store.activeCwd.trim().length > 0
    ) {
      return this.store.activeCwd;
    }
    return null;
  }

  @Computed
  get targetKey(): string {
    return encodeSidePanelKeyTuple([
      'automations_page',
      this.resolvedHostId,
      this.resolvedAgentId ?? '',
      this.resolvedCwd ?? ''
    ]);
  }

  private currentTargetKey(): string {
    return this.targetKey;
  }

  private submitLockKey(kind: OrbitAutomationFormKind): string {
    return this.store.automationSubmitLockKey(
      `automations_page:${this.resolvedHostId}`,
      'automations:page',
      this.resolvedHostId,
      this.resolvedAgentId,
      this.resolvedCwd,
      kind
    );
  }

  private syncSubmittingFlagsForCurrentTarget(): void {
    this.submittingSchedule = this.store.isAutomationFormSubmitting(this.submitLockKey('schedule'));
    this.submittingTimer = this.store.isAutomationFormSubmitting(this.submitLockKey('timer'));
    this.submittingGoal = this.store.isAutomationFormSubmitting(this.submitLockKey('goal'));
    this.submittingMonitor = this.store.isAutomationFormSubmitting(this.submitLockKey('monitor'));
    this.submittingWorkflow = this.store.isAutomationFormSubmitting(this.submitLockKey('workflow'));
  }

  private applyAutomationsData(nextData: OrbitScopedAutomationsData): void {
    const nextFp = computeAutomationsDataFingerprint(nextData);
    if (nextFp === this.lastDataFingerprint) {
      return;
    }
    this.lastDataFingerprint = nextFp;
    this.data = nextData;
  }

  private hydrateFromHostDetailCache(hostId: string): void {
    if (hostId.length === 0) {
      this.lastSyncedHostDetailRev = -1;
      this.applyAutomationsData(emptyAutomationsData());
      return;
    }
    this.lastSyncedHostDetailRev = this.fleetStore.getHostDetailRevision(hostId);
    const cached = this.store.getScopedHostDetail(hostId);
    if (cached !== null) {
      this.applyAutomationsData(extractAutomationsFromHostDetail(cached));
    }
  }

  private clearPullRefreshTimers(): void {
    if (this.pullRefreshSafetyTimerId !== -1) {
      clearTimeout(this.pullRefreshSafetyTimerId);
      this.pullRefreshSafetyTimerId = -1;
    }
    if (this.pullRefreshMinTimerId !== -1) {
      clearTimeout(this.pullRefreshMinTimerId);
      this.pullRefreshMinTimerId = -1;
    }
    if (this.pullRefreshCancelWait !== null) {
      const cancel = this.pullRefreshCancelWait;
      this.pullRefreshCancelWait = null;
      cancel();
    }
  }

  private cancelActivePullRefresh(nextScopeKey?: string): void {
    this.pullRefreshRunSeq += 1;
    this.clearPullRefreshTimers();
    const scope = nextScopeKey !== undefined ? nextScopeKey : this.currentTargetKey();
    this.pullRefreshCtrl.onScopeChanged(scope);
    if (this.pullRefreshing) {
      this.pullRefreshing = false;
    }
  }

  private waitBoundedPullRefreshWork(work: Promise<void>): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      let settled = false;
      const finish = (): void => {
        if (settled) {
          return;
        }
        settled = true;
        if (this.pullRefreshSafetyTimerId !== -1) {
          clearTimeout(this.pullRefreshSafetyTimerId);
          this.pullRefreshSafetyTimerId = -1;
        }
        if (this.pullRefreshCancelWait === finish) {
          this.pullRefreshCancelWait = null;
        }
        resolve();
      };
      this.pullRefreshCancelWait = finish;
      this.pullRefreshSafetyTimerId = setTimeout((): void => {
        this.pullRefreshSafetyTimerId = -1;
        finish();
      }, PULL_REFRESH_TIMEOUT_MS);
      work.then(
        (): void => {
          finish();
        },
        (): void => {
          finish();
        }
      );
    });
  }

  private waitRemainingMinRefreshMs(startedAtMs: number): Promise<void> {
    const elapsed = Date.now() - startedAtMs;
    const remaining = MIN_PULL_REFRESH_MS - elapsed;
    if (remaining <= 0 || this.disposed) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void): void => {
      let settled = false;
      const finish = (): void => {
        if (settled) {
          return;
        }
        settled = true;
        if (this.pullRefreshMinTimerId !== -1) {
          clearTimeout(this.pullRefreshMinTimerId);
          this.pullRefreshMinTimerId = -1;
        }
        if (this.pullRefreshCancelWait === finish) {
          this.pullRefreshCancelWait = null;
        }
        resolve();
      };
      this.pullRefreshCancelWait = finish;
      this.pullRefreshMinTimerId = setTimeout((): void => {
        this.pullRefreshMinTimerId = -1;
        finish();
      }, remaining);
    });
  }

  private handlePullRefresh(): void {
    const host = this.resolvedHostId;
    const targetKey = this.currentTargetKey();
    this.store.triggerHapticPreset('selection');
    if (this.pullRefreshCtrl.isRefreshing && targetKey === this.lastTargetKey) {
      // Active run for this scope is already in flight and owns settling `pullRefreshing = false`.
      return;
    }
    this.pullRefreshRunSeq += 1;
    const runSeq = this.pullRefreshRunSeq;
    const startedAtMs = Date.now();
    void this.pullRefreshCtrl.run(
      targetKey,
      async (): Promise<void> => {
        if (host.length === 0) {
          this.applyAutomationsData(emptyAutomationsData());
        } else {
          // Trigger HostDetail reload in parallel so Schedules also refresh alongside the 4 RPC lists.
          this.store.reloadHostAsync(host, false);
          await this.waitBoundedPullRefreshWork(this.refreshFromRpc(true));
        }
        if (
          !this.disposed &&
          runSeq === this.pullRefreshRunSeq &&
          this.pullRefreshCtrl.isRefreshing &&
          targetKey === this.currentTargetKey()
        ) {
          await this.waitRemainingMinRefreshMs(startedAtMs);
        }
      },
      (refreshing: boolean): void => {
        if (!this.disposed) {
          this.pullRefreshing = refreshing;
        }
      }
    );
  }

  private captureDraftSnapshot(): OrbitAutomationDraftSnapshot {
    return {
      scheduleEditVersion: this.scheduleEditVersion,
      timerEditVersion: this.timerEditVersion,
      goalEditVersion: this.goalEditVersion,
      monitorEditVersion: this.monitorEditVersion,
      workflowEditVersion: this.workflowEditVersion,
      createKind: this.createKind,
      draftSchedName: this.draftSchedName,
      draftSchedCron: this.draftSchedCron,
      draftSchedCustomCronMode: this.draftSchedCustomCronMode,
      draftSchedPrompt: this.draftSchedPrompt,
      draftSchedWorktree: this.draftSchedWorktree,
      draftTimerSecs: this.draftTimerSecs,
      draftTimerCustomMode: this.draftTimerCustomMode,
      draftTimerCond: this.draftTimerCond,
      draftTimerPrompt: this.draftTimerPrompt,
      draftGoalObjective: this.draftGoalObjective,
      draftGoalVerifyCmd: this.draftGoalVerifyCmd,
      draftGoalMaxIter: this.draftGoalMaxIter,
      draftMonitorName: this.draftMonitorName,
      draftMonitorKind: this.draftMonitorKind,
      draftMonitorTarget: this.draftMonitorTarget,
      draftMonitorPattern: this.draftMonitorPattern,
      draftWorkflowName: this.draftWorkflowName,
      draftWorkflowPrompt: this.draftWorkflowPrompt
    };
  }

  private applyDraftSnapshot(snap: OrbitAutomationDraftSnapshot): void {
    this.scheduleEditVersion = snap.scheduleEditVersion;
    this.timerEditVersion = snap.timerEditVersion;
    this.goalEditVersion = snap.goalEditVersion;
    this.monitorEditVersion = snap.monitorEditVersion;
    this.workflowEditVersion = snap.workflowEditVersion;
    this.createKind = snap.createKind;
    this.draftSchedName = snap.draftSchedName;
    this.draftSchedCron = snap.draftSchedCron;
    this.draftSchedCustomCronMode = snap.draftSchedCustomCronMode;
    this.draftSchedPrompt = snap.draftSchedPrompt;
    this.draftSchedWorktree = snap.draftSchedWorktree;
    this.draftTimerSecs = snap.draftTimerSecs;
    this.draftTimerCustomMode = snap.draftTimerCustomMode;
    this.draftTimerCond = snap.draftTimerCond;
    this.draftTimerPrompt = snap.draftTimerPrompt;
    this.draftGoalObjective = snap.draftGoalObjective;
    this.draftGoalVerifyCmd = snap.draftGoalVerifyCmd;
    this.draftGoalMaxIter = snap.draftGoalMaxIter;
    this.draftMonitorName = snap.draftMonitorName;
    this.draftMonitorKind = snap.draftMonitorKind;
    this.draftMonitorTarget = snap.draftMonitorTarget;
    this.draftMonitorPattern = snap.draftMonitorPattern;
    this.draftWorkflowName = snap.draftWorkflowName;
    this.draftWorkflowPrompt = snap.draftWorkflowPrompt;
  }

  private markFormEdited(kind: OrbitAutomationFormKind): void {
    if (kind === 'schedule') {
      this.scheduleEditVersion += 1;
    } else if (kind === 'timer') {
      this.timerEditVersion += 1;
    } else if (kind === 'goal') {
      this.goalEditVersion += 1;
    } else if (kind === 'monitor') {
      this.monitorEditVersion += 1;
    } else {
      this.workflowEditVersion += 1;
    }
  }

  private switchTargetState(prevKey: string, nextKey: string): void {
    if (prevKey.length > 0) {
      this.draftsByTargetKey.set(prevKey, this.captureDraftSnapshot());
    }
    this.lastTargetKey = nextKey;
    this.loadSeq += 1;
    this.rpcInFlightCount = 0;
    this.pendingScheduleRunsSync = false;
    this.lastSyncedHostDetailRev = -1;
    this.lastDataFingerprint = '';
    this.cancelActivePullRefresh(nextKey);
    this.data = emptyAutomationsData();
    this.viewMode = 'list';
    this.detailRef = null;
    this.detailScheduleRuns = [];
    this.historyExpanded = false;
    this.historyVisibleLimit = HISTORY_PAGE_SIZE;
    const saved = this.draftsByTargetKey.get(nextKey);
    if (saved !== undefined) {
      this.applyDraftSnapshot(saved);
    } else {
      this.applyDraftSnapshot(defaultAutomationDraftSnapshot());
    }
    this.syncSubmittingFlagsForCurrentTarget();
  }

  private attachWindowLifecycleObserver(): void {
    try {
      const hostCtx = this.getUIContext().getHostContext();
      if (hostCtx === undefined) {
        return;
      }
      window.getLastWindow(hostCtx as common.BaseContext).then(
        (win: window.Window): void => {
          if (this.disposed) {
            return;
          }
          this.detachWindowLifecycleObserver();
          this.boundWindow = win;
          try {
            win.on('windowEvent', this.handleWindowEvent);
            orbitAutomationSecondClock.setPaused(this.store.isInBackgroundMode());
          } catch (_err) {
            this.boundWindow = null;
          }
        },
        (): void => {
          // Ignore unavailable host window.
        }
      );
    } catch (_err) {
      // Ignore host context lookup failures outside an active window.
    }
  }

  private detachWindowLifecycleObserver(): void {
    if (this.boundWindow !== null) {
      try {
        this.boundWindow.off('windowEvent', this.handleWindowEvent);
      } catch (_err) {
        // Ignore teardown errors when the host window is already destroyed.
      }
      this.boundWindow = null;
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
    orbitAutomationSecondClock.setPaused(this.store.isInBackgroundMode());
    this.attachWindowLifecycleObserver();
    this.targetHostId = this.initialHostId.trim().length > 0
      ? this.initialHostId.trim()
      : this.store.selectedHostId.trim();
    if (this.targetHostId.length === 0 && this.store.hosts.length > 0) {
      this.targetHostId = this.store.hosts[0].host_id;
    }
    this.lastTargetKey = this.currentTargetKey();
    const saved = this.draftsByTargetKey.get(this.lastTargetKey);
    if (saved !== undefined) {
      this.applyDraftSnapshot(saved);
    } else {
      this.applyDraftSnapshot(defaultAutomationDraftSnapshot());
    }
    this.syncSubmittingFlagsForCurrentTarget();
    this.store.shellStore.setFullScreenSubpageBackHandler(this.subpageBackHandler);
    this.hydrateFromHostDetailCache(this.resolvedHostId);
    void this.refreshFromRpc(false);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.pullRefreshRunSeq += 1;
    this.loadSeq += 1;
    this.rpcInFlightCount = 0;
    this.pendingScheduleRunsSync = false;
    this.detachWindowLifecycleObserver();
    orbitAutomationSecondClock.setPaused(false);
    this.clearPullRefreshTimers();
    this.pullRefreshCtrl.unmount();
    this.pullRefreshing = false;
    this.store.shellStore.clearFullScreenSubpageBackHandler(this.subpageBackHandler);
    this.scheduleEditVersion += 1;
    this.timerEditVersion += 1;
    this.goalEditVersion += 1;
    this.monitorEditVersion += 1;
    this.workflowEditVersion += 1;
  }

  @Monitor('targetKey')
  onTargetHostChanged(_mon: IMonitor): void {
    const nextKey = this.targetKey;
    if (nextKey === this.lastTargetKey) {
      return;
    }
    this.switchTargetState(this.lastTargetKey, nextKey);
    this.hydrateFromHostDetailCache(this.resolvedHostId);
    void this.refreshFromRpc(false);
  }

  @Monitor('store.automationSubmitRevision')
  onAutomationSubmitRevisionChanged(_mon: IMonitor): void {
    this.syncSubmittingFlagsForCurrentTarget();
  }

  /**
   * Syncs live automation pushes (`SchedulesSnapshot`, `ScheduleUpdated`, `ConditionalTimerEvent`,
   * `GoalRunEvent`, `MonitorWatchEvent`, `WorkflowRunEvent`) directly from the cached `HostDetailDto`
   * WITHOUT issuing new `loadScopedAutomations` RPCs — breaking the self-triggering `HostChanged`
   * feedback loop that previously starved `loadSeq` and trapped pull-to-refresh permanently.
   */
  @Monitor('fleetStore.hostDetailRevision')
  onHostDetailRevisionChanged(_mon: IMonitor): void {
    if (this.disposed) {
      return;
    }
    const host = this.resolvedHostId;
    if (host.length === 0) {
      return;
    }
    const hostRev = this.fleetStore.getHostDetailRevision(host);
    if (hostRev === this.lastSyncedHostDetailRev) {
      return;
    }
    this.lastSyncedHostDetailRev = hostRev;
    const detail = this.store.getScopedHostDetail(host);
    if (detail === null) {
      return;
    }
    if (this.rpcInFlightCount > 0) {
      // While our own RPC batch is still resolving, only merge authoritative schedules from HostDetail
      // so intermediate HostChanged snapshots never flash stale partial arrays.
      const nextSchedules: ScheduleSpecDto[] = detail.schedules !== undefined ? detail.schedules : [];
      this.applyAutomationsData({
        schedules: nextSchedules,
        timers: this.data.timers,
        goals: this.data.goals,
        monitors: this.data.monitors,
        workflows: this.data.workflows
      });
    } else {
      this.applyAutomationsData(extractAutomationsFromHostDetail(detail));
    }
    if (
      this.pendingScheduleRunsSync &&
      this.viewMode === 'detail' &&
      this.detailRef !== null &&
      this.detailRef.kind === 'schedule'
    ) {
      // Strictly one-shot follow-up read so ScheduleRunsSnapshot cannot trigger a fetch loop.
      this.pendingScheduleRunsSync = false;
      this.detailScheduleRuns = this.store.loadScopedScheduleRuns(host, this.detailRef.id, false);
    }
  }

  private async refreshFromRpc(refreshHostDetail: boolean): Promise<void> {
    const host = this.resolvedHostId;
    const targetKey = this.currentTargetKey();
    this.loadSeq += 1;
    const seq = this.loadSeq;
    if (host.length === 0) {
      this.applyAutomationsData(emptyAutomationsData());
      return;
    }
    this.rpcInFlightCount += 1;
    try {
      const loaded = await this.store.loadScopedAutomations(host, refreshHostDetail);
      if (!this.disposed && seq === this.loadSeq && targetKey === this.currentTargetKey()) {
        const latestDetail = this.store.getScopedHostDetail(host);
        const schedules: ScheduleSpecDto[] =
          latestDetail !== null && latestDetail.schedules !== undefined
            ? latestDetail.schedules
            : loaded.schedules;
        this.applyAutomationsData({
          schedules: schedules,
          timers: loaded.timers,
          goals: loaded.goals,
          monitors: loaded.monitors,
          workflows: loaded.workflows
        });
        this.lastSyncedHostDetailRev = this.fleetStore.getHostDetailRevision(host);
      }
    } catch (_err) {
      // Errors are logged by OrbitHarmonyStore; retain existing cached snapshot.
    } finally {
      if (this.rpcInFlightCount > 0) {
        this.rpcInFlightCount -= 1;
      }
    }
  }

  @Computed
  get projection(): OrbitAutomationsProjection {
    return projectAutomationsView(this.data, this.activeFilter);
  }

  @Computed
  get listRows(): OrbitAutomationListRow[] {
    return buildAutomationListRows(
      this.projection,
      this.activeFilter,
      this.historyExpanded,
      this.historyVisibleLimit
    );
  }

  @Computed
  get activeDetail(): OrbitAutomationResolvedDetail {
    if (this.detailRef === null) {
      return EMPTY_RESOLVED_DETAIL;
    }
    const kind = this.detailRef.kind;
    const targetId = this.detailRef.id;
    if (kind === 'schedule') {
      for (let i = 0; i < this.data.schedules.length; i++) {
        if (this.data.schedules[i].schedule_id === targetId) {
          return {
            detailKind: 'schedule',
            schedule: this.data.schedules[i],
            goal: null,
            timer: null,
            monitor: null,
            workflow: null
          };
        }
      }
      return EMPTY_RESOLVED_DETAIL;
    }
    if (kind === 'goal') {
      for (let i = 0; i < this.data.goals.length; i++) {
        if (this.data.goals[i].goal_id === targetId) {
          return {
            detailKind: 'goal',
            schedule: null,
            goal: this.data.goals[i],
            timer: null,
            monitor: null,
            workflow: null
          };
        }
      }
      return EMPTY_RESOLVED_DETAIL;
    }
    if (kind === 'timer') {
      for (let i = 0; i < this.data.timers.length; i++) {
        if (this.data.timers[i].timer_id === targetId) {
          return {
            detailKind: 'timer',
            schedule: null,
            goal: null,
            timer: this.data.timers[i],
            monitor: null,
            workflow: null
          };
        }
      }
      return EMPTY_RESOLVED_DETAIL;
    }
    if (kind === 'monitor') {
      for (let i = 0; i < this.data.monitors.length; i++) {
        if (this.data.monitors[i].monitor_id === targetId) {
          return {
            detailKind: 'monitor',
            schedule: null,
            goal: null,
            timer: null,
            monitor: this.data.monitors[i],
            workflow: null
          };
        }
      }
      return EMPTY_RESOLVED_DETAIL;
    }
    for (let i = 0; i < this.data.workflows.length; i++) {
      if (this.data.workflows[i].run_id === targetId) {
        return {
          detailKind: 'workflow',
          schedule: null,
          goal: null,
          timer: null,
          monitor: null,
          workflow: this.data.workflows[i]
        };
      }
    }
    return EMPTY_RESOLVED_DETAIL;
  }

  @Computed
  get hasSessionContext(): boolean {
    return this.resolvedAgentId !== null && this.resolvedAgentId.trim().length > 0;
  }

  @Computed
  get compactHostLabelMap(): Map<string, string> {
    const labels: Map<string, string> = new Map<string, string>();
    const hosts = this.store.hosts;
    const peerNames: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      peerNames.push(hosts[i].display_name);
    }
    for (let i = 0; i < hosts.length; i += 1) {
      const host = hosts[i];
      const compact = formatCompactSidebarHostLabel(host.display_name, peerNames);
      labels.set(host.host_id, compact.length > 0 ? compact : host.display_name);
    }
    return labels;
  }

  @Computed
  get activeDetailScheduleCadence(): ResourceStr {
    if (this.activeDetail.detailKind === 'schedule' && this.activeDetail.schedule !== null) {
      return formatCronHumanResource(this.activeDetail.schedule.cron_expr);
    }
    return '';
  }

  @Computed
  get draftSchedCronPreview(): ResourceStr {
    if (!this.draftSchedCustomCronMode || this.draftSchedCron.trim().length === 0) {
      return '';
    }
    return formatCronHumanResource(this.draftSchedCron);
  }

  private detailActionLockKey(scopeId: string): string {
    return `${this.currentTargetKey()}|${scopeId}`;
  }

  private isDetailActionPending(scopeId: string): boolean {
    const rev = this.detailActionRevision;
    return rev >= 0 && this.activeDetailActions.has(this.detailActionLockKey(scopeId));
  }

  private async runScopedDetailAction(
    scopeId: string,
    execute: (originHostId: string) => Promise<boolean>
  ): Promise<void> {
    const originHostId = this.resolvedHostId;
    const originTargetKey = this.currentTargetKey();
    const lockKey = `${originTargetKey}|${scopeId}`;
    if (originHostId.length === 0 || this.activeDetailActions.has(lockKey)) {
      return;
    }
    this.activeDetailActions.add(lockKey);
    this.detailActionRevision += 1;
    try {
      const ok = await execute(originHostId);
      if (ok && !this.disposed && this.currentTargetKey() === originTargetKey) {
        void this.refreshFromRpc(false);
      }
    } catch (_err) {
      // Errors are logged and toasted by OrbitHarmonyStore.
    } finally {
      this.activeDetailActions.delete(lockKey);
      if (!this.disposed) {
        this.detailActionRevision += 1;
      }
    }
  }

  private detailScrollPadding(): Padding {
    return {
      left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
      right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
      top: OrbitTokens.SPACE_XS,
      bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
    };
  }

  private returnToList(): void {
    dismissHarmonyKeyboard(this.getUIContext());
    this.pendingScheduleRunsSync = false;
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.shellStore.reducedMotion,
      () => {
        this.viewMode = 'list';
        this.detailRef = null;
      }
    );
  }

  private openDetail(kind: OrbitAutomationFormKind, id: string): void {
    dismissHarmonyKeyboard(this.getUIContext());
    this.cancelActivePullRefresh();
    if (kind === 'schedule') {
      this.pendingScheduleRunsSync = true;
      this.detailScheduleRuns = this.store.loadScopedScheduleRuns(this.resolvedHostId, id);
    } else {
      this.pendingScheduleRunsSync = false;
      this.detailScheduleRuns = [];
    }
    this.store.triggerHapticPreset('selection');
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.shellStore.reducedMotion,
      () => {
        this.detailRef = { kind: kind, id: id };
        this.viewMode = 'detail';
      }
    );
  }

  private openCreate(preferredKind?: OrbitAutomationFormKind): void {
    dismissHarmonyKeyboard(this.getUIContext());
    this.cancelActivePullRefresh();
    const targetKind: OrbitAutomationFormKind = preferredKind !== undefined
      ? preferredKind
      : defaultFormKindForFilter(this.activeFilter);
    this.store.triggerHapticPreset('selection');
    OrbitTheme.animateDisclosure(
      this.getUIContext(),
      this.store.shellStore.reducedMotion,
      () => {
        this.createKind = targetKind;
        this.viewMode = 'create';
      }
    );
  }

  private applyScheduleTemplateInline(tpl: OrbitAutomationTemplateSpec): void {
    this.draftSchedName = this.store.resolveResourceText(tpl.title, '');
    this.draftSchedCron = tpl.cron;
    this.draftSchedCustomCronMode = matchCronPresetExpr(tpl.cron) === ORBIT_AUTOMATION_CUSTOM_CRON;
    this.draftSchedPrompt = this.store.resolveResourceText(tpl.prompt, '');
    this.markFormEdited('schedule');
    this.store.triggerHapticPreset('selection');
  }

  private applyScheduleTemplate(tpl: OrbitAutomationTemplateSpec): void {
    const resolvedName = this.store.resolveResourceText(tpl.title, '');
    const resolvedPrompt = this.store.resolveResourceText(tpl.prompt, '');
    this.draftSchedName = resolvedName;
    this.draftSchedCron = tpl.cron;
    this.draftSchedCustomCronMode = matchCronPresetExpr(tpl.cron) === ORBIT_AUTOMATION_CUSTOM_CRON;
    this.draftSchedPrompt = resolvedPrompt;
    this.markFormEdited('schedule');
    this.openCreate('schedule');
  }

  private submitScheduleCreate(): void {
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('schedule');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.resolvedHostId;
    const cwd = this.resolvedCwd ?? '~';
    const submitVersion = this.scheduleEditVersion;
    const name = this.draftSchedName;
    const cron = this.draftSchedCron;
    const prompt = this.draftSchedPrompt;
    const worktree = this.draftSchedWorktree;
    this.syncSubmittingFlagsForCurrentTarget();
    try {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = this.store.createScopedSchedule(hostId, cwd, name, cron, prompt, worktree);
      if (!ok) {
        return;
      }
      if (!this.disposed && targetKey === this.currentTargetKey() && submitVersion === this.scheduleEditVersion) {
        this.draftSchedName = '';
        this.draftSchedPrompt = '';
        this.draftSchedCustomCronMode = false;
        this.markFormEdited('schedule');
        this.returnToList();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.scheduleEditVersion === submitVersion) {
          saved.draftSchedName = '';
          saved.draftSchedPrompt = '';
          saved.draftSchedCustomCronMode = false;
          saved.scheduleEditVersion += 1;
        }
      }
    } finally {
      this.store.releaseAutomationSubmitToken(lockKey, token);
      if (!this.disposed) {
        this.syncSubmittingFlagsForCurrentTarget();
      }
    }
  }

  private async submitTimerCreate(): Promise<void> {
    const secs = Number(this.draftTimerSecs.trim());
    if (!Number.isFinite(secs) || secs < 10) {
      this.store.showToastResource($r('app.string.automations_timer_min_seconds_toast'), true);
      return;
    }
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('timer');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.resolvedHostId;
    const agentId = this.resolvedAgentId;
    const submitVersion = this.timerEditVersion;
    const prompt = this.draftTimerPrompt;
    const cond = this.draftTimerCond;
    this.syncSubmittingFlagsForCurrentTarget();
    try {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = await this.store.createScopedConditionalTimer(
        hostId,
        agentId,
        Math.round(secs),
        prompt,
        cond
      );
      if (!ok) {
        return;
      }
      if (!this.disposed && targetKey === this.currentTargetKey() && submitVersion === this.timerEditVersion) {
        this.draftTimerPrompt = '';
        this.markFormEdited('timer');
        this.returnToList();
        void this.refreshFromRpc(false);
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.timerEditVersion === submitVersion) {
          saved.draftTimerPrompt = '';
          saved.timerEditVersion += 1;
        }
      }
    } finally {
      this.store.releaseAutomationSubmitToken(lockKey, token);
      if (!this.disposed) {
        this.syncSubmittingFlagsForCurrentTarget();
      }
    }
  }

  private async submitGoalCreate(): Promise<void> {
    const maxIt = Number(this.draftGoalMaxIter.trim());
    if (!Number.isFinite(maxIt) || maxIt < 1) {
      this.store.showToastResource($r('app.string.automations_goal_min_iter_toast'), true);
      return;
    }
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('goal');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.resolvedHostId;
    const agentId = this.resolvedAgentId;
    const submitVersion = this.goalEditVersion;
    const objective = this.draftGoalObjective;
    const verifyCmd = this.draftGoalVerifyCmd.trim().length > 0 ? this.draftGoalVerifyCmd.trim() : null;
    this.syncSubmittingFlagsForCurrentTarget();
    try {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = await this.store.startScopedGoalRun(
        hostId,
        agentId,
        objective,
        verifyCmd,
        Math.round(maxIt)
      );
      if (!ok) {
        return;
      }
      if (!this.disposed && targetKey === this.currentTargetKey() && submitVersion === this.goalEditVersion) {
        this.draftGoalObjective = '';
        this.draftGoalVerifyCmd = '';
        this.markFormEdited('goal');
        this.returnToList();
        void this.refreshFromRpc(false);
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.goalEditVersion === submitVersion) {
          saved.draftGoalObjective = '';
          saved.draftGoalVerifyCmd = '';
          saved.goalEditVersion += 1;
        }
      }
    } finally {
      this.store.releaseAutomationSubmitToken(lockKey, token);
      if (!this.disposed) {
        this.syncSubmittingFlagsForCurrentTarget();
      }
    }
  }

  private async submitMonitorCreate(): Promise<void> {
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('monitor');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.resolvedHostId;
    const agentId = this.resolvedAgentId;
    const submitVersion = this.monitorEditVersion;
    const name = this.draftMonitorName;
    const kind = this.draftMonitorKind;
    const target = this.draftMonitorTarget;
    const pattern = this.draftMonitorPattern.trim().length > 0 ? this.draftMonitorPattern.trim() : null;
    this.syncSubmittingFlagsForCurrentTarget();
    try {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = await this.store.createScopedMonitorWatch(hostId, agentId, name, kind, target, pattern);
      if (!ok) {
        return;
      }
      if (!this.disposed && targetKey === this.currentTargetKey() && submitVersion === this.monitorEditVersion) {
        this.draftMonitorName = '';
        this.draftMonitorTarget = '';
        this.draftMonitorPattern = '';
        this.markFormEdited('monitor');
        this.returnToList();
        void this.refreshFromRpc(false);
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.monitorEditVersion === submitVersion) {
          saved.draftMonitorName = '';
          saved.draftMonitorTarget = '';
          saved.draftMonitorPattern = '';
          saved.monitorEditVersion += 1;
        }
      }
    } finally {
      this.store.releaseAutomationSubmitToken(lockKey, token);
      if (!this.disposed) {
        this.syncSubmittingFlagsForCurrentTarget();
      }
    }
  }

  private async submitWorkflowCreate(): Promise<void> {
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('workflow');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.resolvedHostId;
    const cwd = this.resolvedCwd ?? '~';
    const submitVersion = this.workflowEditVersion;
    const name = this.draftWorkflowName;
    const prompt = this.draftWorkflowPrompt;
    this.syncSubmittingFlagsForCurrentTarget();
    try {
      dismissHarmonyKeyboard(this.getUIContext());
      const ok = await this.store.startScopedDagWorkflow(hostId, cwd, name, prompt);
      if (!ok) {
        return;
      }
      if (!this.disposed && targetKey === this.currentTargetKey() && submitVersion === this.workflowEditVersion) {
        this.draftWorkflowName = '';
        this.draftWorkflowPrompt = '';
        this.markFormEdited('workflow');
        this.returnToList();
        void this.refreshFromRpc(false);
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.workflowEditVersion === submitVersion) {
          saved.draftWorkflowName = '';
          saved.draftWorkflowPrompt = '';
          saved.workflowEditVersion += 1;
        }
      }
    } finally {
      this.store.releaseAutomationSubmitToken(lockKey, token);
      if (!this.disposed) {
        this.syncSubmittingFlagsForCurrentTarget();
      }
    }
  }

  private submitActiveCreateForm(): void {
    if (this.createKind === 'schedule') {
      this.submitScheduleCreate();
    } else if (this.createKind === 'timer') {
      void this.submitTimerCreate();
    } else if (this.createKind === 'goal') {
      void this.submitGoalCreate();
    } else if (this.createKind === 'monitor') {
      void this.submitMonitorCreate();
    } else {
      void this.submitWorkflowCreate();
    }
  }

  private isActiveCreateSubmitting(): boolean {
    if (this.createKind === 'schedule') {
      return this.submittingSchedule;
    }
    if (this.createKind === 'timer') {
      return this.submittingTimer;
    }
    if (this.createKind === 'goal') {
      return this.submittingGoal;
    }
    if (this.createKind === 'monitor') {
      return this.submittingMonitor;
    }
    return this.submittingWorkflow;
  }

  private isCronPresetSelected(presetExpr: string): boolean {
    if (presetExpr === ORBIT_AUTOMATION_CUSTOM_CRON) {
      return this.draftSchedCustomCronMode;
    }
    return !this.draftSchedCustomCronMode && this.draftSchedCron.trim() === presetExpr;
  }

  private isTimerPresetSelected(presetSeconds: number): boolean {
    if (presetSeconds === 0) {
      return this.draftTimerCustomMode;
    }
    return !this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${presetSeconds}`;
  }

  private confirmDeleteSchedule(sched: ScheduleSpecDto): void {
    const hostId = this.resolvedHostId;
    const schedId = sched.schedule_id;
    const schedName = sched.name;
    this.getUIContext().showAlertDialog({
      title: $r('app.string.automations_delete_schedule_title', schedName),
      message: $r('app.string.automations_delete_schedule_message'),
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.action_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.store.deleteScopedSchedule(hostId, schedId);
          if (
            !this.disposed &&
            this.resolvedHostId === hostId &&
            this.viewMode === 'detail' &&
            this.detailRef !== null &&
            this.detailRef.id === schedId
          ) {
            this.returnToList();
          }
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Shared Quiet Primitives (Grouped Inset Row Dividers & Subpage Header)
  // ---------------------------------------------------------------------------

  @Builder
  private renderInsetDivider(indentLeft: number = 48) {
    Row() {
      Row()
        .layoutWeight(1)
        .height(OrbitTokens.HAIRLINE)
        .backgroundColor(ORBIT_COLOR.hairline)
    }
    .width('100%')
    .padding({ left: indentLeft })
    .accessibilityLevel('no')
  }

  @Builder
  private renderSubpageHeader(titleRes: ResourceStr, trailingStatus?: string) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      OrbitHeaderIconButton({
        symbol: $r('sys.symbol.chevron_backward'),
        accessibilityLabel: $r('app.string.automations_detail_back'),
        onAction: (): void => {
          this.returnToList();
        }
      })

      Text(titleRes)
        .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (trailingStatus !== undefined && trailingStatus.length > 0) {
        Row({ space: 6 }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(resolveAutomationStatusDotColor(trailingStatus))
            .accessibilityLevel('no')
          Text(resolveAutomationStatusLabel(trailingStatus))
            .attributeModifier(
              orbitTextMeta(resolveAutomationStatusTextColor(trailingStatus), FontWeight.Medium)
            )
            .maxLines(1)
        }
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .flexShrink(0)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.TOP_BAR_HEIGHT })
    .padding({
      left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
      right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .alignItems(VerticalAlign.Center)
  }

  // ---------------------------------------------------------------------------
  // LIST MODE — Full-Screen Settings-Style Top Bar + Multi-Host Scope + Filter Strip
  // ---------------------------------------------------------------------------

  @Builder
  private renderFullScreenHeader() {
    Row({ space: OrbitTokens.SPACE_MD }) {
      OrbitHeaderIconButton({
        symbol: $r('sys.symbol.chevron_backward'),
        accessibilityLabel: $r('app.string.action_close'),
        onAction: (): void => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.onClose();
        }
      })

      Text($r('app.string.automations_title'))
        .attributeModifier(orbitTextTitle(ORBIT_COLOR.fgPrimary))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: 5 }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_plus'),
            iconSize: 13,
            iconColor: ORBIT_COLOR.onAccent
          })
          Text($r('app.string.automations_action_new'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.onAccent, FontWeight.Medium))
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
      }
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({ left: 12, right: 14, top: 6, bottom: 6 })
      .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
      .onClick((): void => {
        this.openCreate();
      })
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.TOP_BAR_HEIGHT })
    .padding({
      left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
      right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
    .alignItems(VerticalAlign.Center)
  }

  private compactHostChipLabel(host: HostCardDto): string {
    return this.compactHostLabelMap.get(host.host_id) ?? host.display_name;
  }

  @Builder
  private renderHostScopeSelector() {
    if (this.store.hosts.length > 1) {
      Row() {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            Repeat<HostCardDto>(this.store.hosts)
              .each((ri: RepeatItem<HostCardDto>): void => {
                OrbitAutomationHostChip({
                  hostCard: ri.item,
                  displayLabel: this.compactHostChipLabel(ri.item),
                  isSelected: this.resolvedHostId === ri.item.host_id,
                  onSelect: this.handleSelectHost
                })
              })
              .key((host: HostCardDto): string => `auhost_${host.host_id}`)
          }
          .padding({
            left: OrbitTokens.SPACE_LG,
            right: OrbitTokens.SPACE_LG
          })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
        .clip(true)
        .width('100%')
      }
      .width('100%')
      .padding({
        left: this.store.safeLeftVp,
        right: this.store.safeRightVp,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
    }
  }

  @Builder
  private renderFilterStrip() {
    Row() {
      Scroll() {
        Row({ space: 6 }) {
          Repeat<OrbitAutomationFilterSpec>(ORBIT_AUTOMATION_FILTERS)
            .each((ri: RepeatItem<OrbitAutomationFilterSpec>): void => {
              OrbitAutomationFilterChip({
                spec: ri.item,
                isSelected: this.activeFilter === ri.item.id,
                badgeCount: filterBadgeCount(this.projection, ri.item.id),
                onSelect: this.handleSelectFilter
              })
            })
            .key((fSpec: OrbitAutomationFilterSpec): string => `af_${fSpec.id}`)
        }
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
      .clip(true)
      .width('100%')
    }
    .width('100%')
    .padding({
      left: this.store.safeLeftVp,
      right: this.store.safeRightVp,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_SM
    })
  }

  // ---------------------------------------------------------------------------
  // LIST MODE — True Virtualized Flat List (`Repeat.virtualScroll` + `.cachedCount(6)`)
  // ---------------------------------------------------------------------------

  @Builder
  private renderListBody() {
    List({ space: 0 }) {
      Repeat<OrbitAutomationListRow>(this.listRows)
        .key((row: OrbitAutomationListRow): string => row.listKey)
        .templateId((row: OrbitAutomationListRow): string => row.kind)
        .template('section_header', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            OrbitSectionHeader({
              title: ri.item.sectionTitle ?? '',
              isFirst: ri.item.isFirstSection
            })
          }
        })
        .template('goal_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.goal !== undefined) {
              OrbitAutomationGoalRow({
                goal: ri.item.goal,
                row: ri.item,
                onSelect: this.handleOpenGoalDetail
              })
            }
          }
        })
        .template('timer_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.timer !== undefined) {
              OrbitAutomationTimerRow({
                timer: ri.item.timer,
                row: ri.item,
                onSelect: this.handleOpenTimerDetail
              })
            }
          }
        })
        .template('monitor_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.monitor !== undefined) {
              OrbitAutomationMonitorRow({
                monitor: ri.item.monitor,
                row: ri.item,
                onSelect: this.handleOpenMonitorDetail
              })
            }
          }
        })
        .template('workflow_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.workflow !== undefined) {
              OrbitAutomationWorkflowRow({
                workflow: ri.item.workflow,
                row: ri.item,
                onSelect: this.handleOpenWorkflowDetail
              })
            }
          }
        })
        .template('schedule_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.schedule !== undefined) {
              OrbitAutomationScheduleRow({
                schedule: ri.item.schedule,
                row: ri.item,
                onSelect: this.handleOpenScheduleDetail,
                onToggle: this.handleToggleSchedule
              })
            }
          }
        })
        .template('empty_card', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            OrbitAutomationEmptyCard({
              emptyIcon: ri.item.emptyIcon ?? $r('app.media.ic_lucide_clock'),
              emptyTitle: ri.item.emptyTitle ?? '',
              emptySubtitle: ri.item.emptySubtitle ?? ''
            })
          }
          .padding({ top: OrbitTokens.SPACE_SM })
        })
        .template('template_row', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            if (ri.item.template !== undefined) {
              OrbitAutomationTemplateRow({
                templateSpec: ri.item.template,
                row: ri.item,
                onApply: this.handleApplyTemplate
              })
            }
          }
        })
        .template('history_toggle', (ri: RepeatItem<OrbitAutomationListRow>): void => {
          ListItem() {
            OrbitAutomationHistoryToggleRow({
              row: ri.item,
              reducedMotion: this.store.shellStore.reducedMotion,
              onToggleExpand: this.handleToggleHistory
            })
          }
        })
        .template('history_more', (ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {
            OrbitAutomationHistoryMoreRow({
              row: ri.item,
              onLoadMore: this.handleLoadMoreHistory
            })
          }
        })
        .each((_ri: RepeatItem<OrbitAutomationListRow>) => {
          ListItem() {}
        })
        .virtualScroll({ totalCount: this.listRows.length })
    }
    .cachedCount(6)
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
      right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
      bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
    })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ---------------------------------------------------------------------------
  // DETAIL INSPECTOR MODE (Clean In-Panel Subpage — Zero Button Walls on List)
  // ---------------------------------------------------------------------------

  @Builder
  private renderDestructiveCard(labelRes: ResourceStr, onAction: () => void, isDisabled: boolean = false) {
    Column() {
      Button(labelRes, { type: ButtonType.Normal, stateEffect: true })
        .fontSize(OrbitTokens.FONT_SUBHEAD)
        .fontWeight(FontWeight.Medium)
        .fontColor(ORBIT_COLOR.statusDanger)
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .backgroundColor(Color.Transparent)
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
        .enabled(!isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
        .onClick((): void => {
          onAction();
        })
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.listCard)
    .borderRadius(OrbitTokens.RADIUS_LG)
    .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
    .clip(true)
  }

  @Builder
  private renderKeyValueRow(
    labelRes: ResourceStr,
    valText: ResourceStr,
    mono: boolean = false,
    tabularNums: boolean = false
  ) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Text(labelRes)
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
        .flexShrink(0)
      Blank()
      Text(valText)
        .attributeModifier(
          mono
            ? MONO_CHROME_PRIMARY_MOD
            : orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium)
        )
        .fontFeature(tabularNums ? '"tnum" 1' : 'normal')
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.End)
        .constraintSize({ maxWidth: '68%' })
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderScheduleDetail(sched: ScheduleSpecDto) {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_detail_schedule'), sched.status)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          // Summary & Switch card
          Column({ space: 0 }) {
            Row({ space: OrbitTokens.SPACE_MD }) {
              Column({ space: 4 }) {
                Text(sched.name)
                  .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                  .width('100%')
                Text(this.activeDetailScheduleCadence)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                  .width('100%')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: sched.status === 'active' })
                .selectedColor(ORBIT_COLOR.accentPrimaryFill)
                .switchPointColor(orbitSwitchPointColor(sched.status === 'active'))
                .accessibilityText(sched.name)
                .onChange((nextOn: boolean): void => {
                  const currentlyActive = sched.status === 'active';
                  if (nextOn === currentlyActive) {
                    return;
                  }
                  if (nextOn) {
                    this.store.resumeScopedSchedule(this.resolvedHostId, sched.schedule_id);
                  } else {
                    this.store.pauseScopedSchedule(this.resolvedHostId, sched.schedule_id);
                  }
                })
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .alignItems(VerticalAlign.Center)

            this.renderInsetDivider(16)
            this.renderKeyValueRow($r('app.string.automations_field_cron'), sched.cron_expr, true)

            if (sched.target.cwd !== undefined && sched.target.cwd.length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow($r('app.string.automations_field_target_dir'), sched.target.cwd, true)
            }

            this.renderInsetDivider(16)
            this.renderKeyValueRow(
              $r('app.string.automations_field_run_count'),
              $r('app.string.automations_run_count_meta', sched.run_count),
              false,
              true
            )
          }
          .width('100%')
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)

          // Instructions card
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.automations_field_prompt'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              .width('100%')
            Text(sched.prompt)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)
          .alignItems(HorizontalAlign.Start)

          // Run now primary action
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_play'),
                iconSize: 14,
                iconColor: ORBIT_COLOR.onAccent
              })
              Text($r('app.string.automations_action_run_now'))
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.onAccent, FontWeight.Medium))
            }
          }
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
          .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
          .onClick((): void => {
            this.pendingScheduleRunsSync = true;
            this.store.runScopedScheduleOnce(this.resolvedHostId, sched.schedule_id);
          })

          // Run History card
          Column({ space: 0 }) {
            OrbitSectionHeader({
              title: $r('app.string.automations_field_runs'),
              isFirst: true
            })

            Column({ space: 0 }) {
              if (this.detailScheduleRuns.length === 0) {
                Text($r('app.string.automations_no_run_history'))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
              } else {
                Repeat<ScheduleRunRecordDto>(this.detailScheduleRuns)
                  .each((ri: RepeatItem<ScheduleRunRecordDto>): void => {
                    Column({ space: 0 }) {
                      if (ri.index > 0) {
                        this.renderInsetDivider(30)
                      }
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Stack({ alignContent: Alignment.Center }) {
                          Row()
                            .width(OrbitTokens.DOT_SIZE)
                            .height(OrbitTokens.DOT_SIZE)
                            .borderRadius(3)
                            .backgroundColor(resolveAutomationStatusDotColor(ri.item.status))
                        }
                        .width(OrbitTokens.DOT_SIZE)
                        .height(OrbitTokens.LINE_HEIGHT_META)
                        .flexShrink(0)
                        .accessibilityLevel('no')

                        Column({ space: 2 }) {
                          Text(resolveAutomationStatusLabel(ri.item.status))
                            .attributeModifier(
                              orbitTextMeta(resolveAutomationStatusTextColor(ri.item.status), FontWeight.Medium)
                            )
                            .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                          Text(ri.item.summary ?? ri.item.error ?? ri.item.started_at)
                            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
                            .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 10, bottom: 10 })
                      .alignItems(VerticalAlign.Top)
                    }
                  })
                  .key((runRec: ScheduleRunRecordDto): string => `det_sr_${runRec.run_id}`)
              }
            }
            .width('100%')
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .clip(true)
          }
          .width('100%')

          // Quiet Settings-style destructive row at bottom
          this.renderDestructiveCard($r('app.string.automations_action_delete_schedule'), (): void => {
            this.confirmDeleteSchedule(sched);
          })
        }
        .width('100%')
        .padding(this.detailScrollPadding())
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderGoalDetail(goal: GoalRunRecordDto) {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_detail_goal'), goal.status)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          // Objective + iteration progress bar
          Column({ space: OrbitTokens.SPACE_MD }) {
            Text(goal.objective)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')

            Column({ space: 6 }) {
              Row() {
                Text($r('app.string.automations_goal_iteration', goal.current_iteration, goal.max_iterations))
                  .attributeModifier(MONO_CHROME_SECONDARY_MOD)
                  .fontFeature('"tnum" 1')
                  .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                Blank()
                if (goal.last_verify_exit_code !== undefined && goal.last_verify_exit_code !== null) {
                  Text($r('app.string.automations_exit_code', goal.last_verify_exit_code))
                    .attributeModifier(
                      goal.last_verify_exit_code === 0
                        ? MONO_CHROME_DIRECT_MOD
                        : MONO_CHROME_DANGER_MOD
                    )
                    .fontFeature('"tnum" 1')
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                }
              }
              .width('100%')

              Progress({
                value: Math.min(goal.current_iteration, Math.max(1, goal.max_iterations)),
                total: Math.max(1, goal.max_iterations),
                type: ProgressType.Linear
              })
                .width('100%')
                .height(4)
                .color(resolveAutomationStatusDotColor(goal.status))
                .backgroundColor(ORBIT_COLOR.subtleSurface)
            }
            .width('100%')

            if (goal.verify_command !== undefined && goal.verify_command !== null && goal.verify_command.trim().length > 0) {
              Text(`$ ${goal.verify_command}`)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
            }

            if (goal.pause_reason !== undefined && goal.pause_reason !== null && goal.pause_reason.trim().length > 0) {
              Text(goal.pause_reason)
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning))
                .width('100%')
            }
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)
          .alignItems(HorizontalAlign.Start)

          // Exit Criteria Checklist
          if (goal.criteria.length > 0) {
            Column({ space: 0 }) {
              OrbitSectionHeader({
                title: $r('app.string.automations_field_criteria'),
                isFirst: true
              })
              Column({ space: 0 }) {
                Repeat<GoalCriterionDto>(goal.criteria)
                  .each((ri: RepeatItem<GoalCriterionDto>): void => {
                    Column({ space: 0 }) {
                      if (ri.index > 0) {
                        this.renderInsetDivider(44)
                      }
                      Row({ space: OrbitTokens.SPACE_MD }) {
                        Stack({ alignContent: Alignment.Center }) {
                          OrbitIcon({
                            icon: ri.item.passed
                              ? $r('app.media.ic_lucide_circle_check')
                              : $r('app.media.ic_lucide_circle'),
                            iconSize: 15,
                            iconColor: ri.item.passed
                              ? ORBIT_COLOR.statusDirect
                              : ORBIT_COLOR.fgFaint
                          })
                        }
                        .width(16)
                        .height(OrbitTokens.LINE_HEIGHT_HEADING_SM)
                        .flexShrink(0)
                        .accessibilityLevel('no')

                        Text(ri.item.label)
                          .attributeModifier(
                            orbitTextSubhead(
                              ri.item.passed ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary
                            )
                          )
                          .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
                          .layoutWeight(1)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 11, bottom: 11 })
                      .alignItems(VerticalAlign.Top)
                    }
                  })
                  .key((crit: GoalCriterionDto): string => `det_gc_${goal.goal_id}_${crit.id}`)
              }
              .width('100%')
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .clip(true)
            }
            .width('100%')
          }

          // Action Controls (only while active)
          if (isGoalActiveStatus(goal.status)) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                if (goal.status === 'running') {
                  Button($r('app.string.automations_verify_now'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(
                      orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                    )
                    .constraintSize({ minHeight: 44 })
                    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                    .layoutWeight(1)
                    .enabled(!this.isDetailActionPending(`goal:${goal.goal_id}`))
                    .opacity(this.isDetailActionPending(`goal:${goal.goal_id}`) ? 0.55 : 1)
                    .onClick((): void => {
                      void this.runScopedDetailAction(
                        `goal:${goal.goal_id}`,
                        (originHostId: string): Promise<boolean> =>
                          this.store.controlScopedGoalRun(originHostId, goal.goal_id, 'verify_now')
                      );
                    })
                }
                Button(
                  goal.status === 'paused'
                    ? $r('app.string.automations_action_resume')
                    : $r('app.string.automations_action_pause'),
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .attributeModifier(
                    orbitButtonSubhead(
                      goal.status === 'paused' ? ORBIT_COLOR.onAccent : ORBIT_COLOR.fgPrimary,
                      goal.status === 'paused' ? ORBIT_COLOR.accentPrimaryFill : ORBIT_COLOR.listCard
                    )
                  )
                  .border({
                    width: goal.status === 'paused' ? 0 : OrbitTokens.HAIRLINE,
                    color: ORBIT_COLOR.hairline
                  })
                  .constraintSize({ minHeight: 44 })
                  .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
                  .layoutWeight(1)
                  .enabled(!this.isDetailActionPending(`goal:${goal.goal_id}`))
                  .opacity(this.isDetailActionPending(`goal:${goal.goal_id}`) ? 0.55 : 1)
                  .onClick((): void => {
                    const action = goal.status === 'paused' ? 'resume' : 'pause';
                    void this.runScopedDetailAction(
                      `goal:${goal.goal_id}`,
                      (originHostId: string): Promise<boolean> =>
                        this.store.controlScopedGoalRun(originHostId, goal.goal_id, action)
                    );
                  })
              }
              .width('100%')

              this.renderDestructiveCard(
                $r('app.string.automations_action_stop'),
                (): void => {
                  void this.runScopedDetailAction(
                    `goal:${goal.goal_id}`,
                    (originHostId: string): Promise<boolean> =>
                      this.store.controlScopedGoalRun(originHostId, goal.goal_id, 'cancel')
                  );
                },
                this.isDetailActionPending(`goal:${goal.goal_id}`)
              )
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(this.detailScrollPadding())
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderTimerDetail(timer: ConditionalTimerRecordDto) {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_detail_timer'), timer.state)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          // Live Countdown / Metadata Card
          Column({ space: 0 }) {
            if (isTimerArmed(timer)) {
              Column({ space: 4 }) {
                OrbitAutomationCountdownText({
                  fireAtMs: timer.fire_at_ms,
                  isHero: true
                })
                Text(resolveTimerConditionLabel(timer))
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
              }
              .width('100%')
              .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_LG })
              .alignItems(HorizontalAlign.Center)

              this.renderInsetDivider(16)
            } else {
              this.renderKeyValueRow(
                $r('app.string.automations_field_condition'),
                resolveTimerConditionLabel(timer)
              )
              this.renderInsetDivider(16)
            }

            this.renderKeyValueRow(
              $r('app.string.automations_field_duration'),
              formatAutomationDurationHuman(timer.duration_seconds),
              false,
              true
            )

            if (timer.resolved_reason !== undefined && timer.resolved_reason !== null && timer.resolved_reason.trim().length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow(
                $r('app.string.automations_field_status'),
                resolveTimerResolvedReasonLabel(timer.resolved_reason)
              )
            }
          }
          .width('100%')
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)

          // Prompt Card
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.automations_field_prompt'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
              .width('100%')
            Text(timer.prompt)
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)
          .alignItems(HorizontalAlign.Start)

          if (isTimerArmed(timer)) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Button($r('app.string.automations_action_fire_now'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
                )
                .width('100%')
                .constraintSize({ minHeight: 44 })
                .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 8, bottom: 8 })
                .enabled(!this.isDetailActionPending(`timer:${timer.timer_id}`))
                .opacity(this.isDetailActionPending(`timer:${timer.timer_id}`) ? 0.55 : 1)
                .onClick((): void => {
                  void this.runScopedDetailAction(
                    `timer:${timer.timer_id}`,
                    (originHostId: string): Promise<boolean> =>
                      this.store.fireScopedConditionalTimerNow(originHostId, timer.timer_id)
                  );
                })

              this.renderDestructiveCard(
                $r('app.string.action_cancel'),
                (): void => {
                  void this.runScopedDetailAction(
                    `timer:${timer.timer_id}`,
                    (originHostId: string): Promise<boolean> =>
                      this.store.cancelScopedConditionalTimer(originHostId, timer.timer_id)
                  );
                },
                this.isDetailActionPending(`timer:${timer.timer_id}`)
              )
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(this.detailScrollPadding())
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderMonitorDetail(mon: MonitorWatchRecordDto) {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_detail_monitor'), mon.status)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          Column({ space: 0 }) {
            Column({ space: 4 }) {
              Text(mon.name)
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                .width('100%')
              Text($r('app.string.automations_matches_count', mon.match_count))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .alignItems(HorizontalAlign.Start)

            this.renderInsetDivider(16)
            this.renderKeyValueRow($r('app.string.automations_field_monitor_kind'), resolveMonitorKindLabel(mon.kind.kind))

            if (resolveMonitorTargetText(mon).length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow($r('app.string.automations_field_monitor_target'), resolveMonitorTargetText(mon), true)
            }

            if (mon.kind.pattern !== undefined && mon.kind.pattern !== null && mon.kind.pattern.trim().length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow($r('app.string.automations_field_pattern'), mon.kind.pattern, true)
            }
          }
          .width('100%')
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)

          if (mon.last_event_preview !== undefined && mon.last_event_preview !== null && mon.last_event_preview.length > 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.automations_field_last_event'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
                .width('100%')
              Text(mon.last_event_preview)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .backgroundColor(ORBIT_COLOR.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .backgroundColor(ORBIT_COLOR.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .clip(true)
            .alignItems(HorizontalAlign.Start)
          }

          if (isMonitorActiveStatus(mon.status)) {
            this.renderDestructiveCard(
              $r('app.string.automations_action_stop'),
              (): void => {
                void this.runScopedDetailAction(
                  `monitor:${mon.monitor_id}`,
                  (originHostId: string): Promise<boolean> =>
                    this.store.stopScopedMonitorWatch(originHostId, mon.monitor_id)
                );
              },
              this.isDetailActionPending(`monitor:${mon.monitor_id}`)
            )
          }
        }
        .width('100%')
        .padding(this.detailScrollPadding())
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderWorkflowDetail(run: WorkflowRunRecordDto) {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_detail_workflow'), run.status)

      Scroll() {
        Column({ space: OrbitTokens.SPACE_MD }) {
          Column({ space: 0 }) {
            Column({ space: 4 }) {
              Text(run.name)
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                .width('100%')
              Text(formatWorkflowKindLabel(run.kind))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .alignItems(HorizontalAlign.Start)

            if (run.workspace_cwd.length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow($r('app.string.automations_field_target_dir'), run.workspace_cwd, true)
            }

            if (run.verify_command !== undefined && run.verify_command !== null && run.verify_command.trim().length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow($r('app.string.automations_field_verify'), run.verify_command, true)
            }
          }
          .width('100%')
          .backgroundColor(ORBIT_COLOR.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .clip(true)

          if (run.steps.length > 0) {
            Column({ space: 0 }) {
              OrbitSectionHeader({
                title: $r('app.string.automations_field_steps'),
                isFirst: true
              })
              Column({ space: 0 }) {
                Repeat<WorkflowStepRecordDto>(run.steps)
                  .each((ri: RepeatItem<WorkflowStepRecordDto>): void => {
                    Column({ space: 0 }) {
                      if (ri.index > 0) {
                        this.renderInsetDivider(36)
                      }
                      Row({ space: OrbitTokens.SPACE_MD }) {
                        Stack({ alignContent: Alignment.Center }) {
                          Row()
                            .width(OrbitTokens.DOT_SIZE_LG)
                            .height(OrbitTokens.DOT_SIZE_LG)
                            .borderRadius(4)
                            .backgroundColor(resolveAutomationStatusDotColor(ri.item.status))
                        }
                        .width(OrbitTokens.DOT_SIZE_LG)
                        .height(OrbitTokens.LINE_HEIGHT_HEADING_SM)
                        .flexShrink(0)
                        .accessibilityLevel('no')

                        Column({ space: 2 }) {
                          Row({ space: 6 }) {
                            Text(ri.item.name)
                              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                            if (ri.item.is_winner) {
                              Text($r('app.string.automations_winner_badge'))
                                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDirect, FontWeight.Medium))
                                .maxLines(1)
                                .flexShrink(0)
                            }
                          }
                          .width('100%')
                          .alignItems(VerticalAlign.Center)

                          Row({ space: 5 }) {
                            Text(formatProviderLabel(ri.item.provider))
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                              .maxLines(1)
                              .flexShrink(0)
                            Text('·')
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgFaint))
                              .flexShrink(0)
                              .accessibilityLevel('no')
                            Text(resolveAutomationStatusLabel(ri.item.status))
                              .attributeModifier(orbitTextMeta(resolveAutomationStatusTextColor(ri.item.status)))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                          }
                          .width('100%')
                          .alignItems(VerticalAlign.Center)

                          if (ri.item.error !== undefined && ri.item.error !== null && ri.item.error.trim().length > 0) {
                            Text(ri.item.error)
                              .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusDanger))
                              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                              .maxLines(2)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .width('100%')
                          }
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 12, bottom: 12 })
                      .alignItems(VerticalAlign.Top)
                    }
                  })
                  .key((step: WorkflowStepRecordDto): string => `det_wfs_${run.run_id}_${step.step_id}`)
              }
              .width('100%')
              .backgroundColor(ORBIT_COLOR.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .clip(true)
            }
            .width('100%')
          }

          if (isWorkflowActiveStatus(run.status)) {
            this.renderDestructiveCard(
              $r('app.string.automations_action_cancel_run'),
              (): void => {
                void this.runScopedDetailAction(
                  `workflow:${run.run_id}`,
                  (originHostId: string): Promise<boolean> =>
                    this.store.cancelScopedWorkflowRun(originHostId, run.run_id)
                );
              },
              this.isDetailActionPending(`workflow:${run.run_id}`)
            )
          }
        }
        .width('100%')
        .padding(this.detailScrollPadding())
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderDetailView() {
    if (this.activeDetail.detailKind === 'schedule' && this.activeDetail.schedule !== null) {
      this.renderScheduleDetail(this.activeDetail.schedule as ScheduleSpecDto)
    } else if (this.activeDetail.detailKind === 'goal' && this.activeDetail.goal !== null) {
      this.renderGoalDetail(this.activeDetail.goal as GoalRunRecordDto)
    } else if (this.activeDetail.detailKind === 'timer' && this.activeDetail.timer !== null) {
      this.renderTimerDetail(this.activeDetail.timer as ConditionalTimerRecordDto)
    } else if (this.activeDetail.detailKind === 'monitor' && this.activeDetail.monitor !== null) {
      this.renderMonitorDetail(this.activeDetail.monitor as MonitorWatchRecordDto)
    } else if (this.activeDetail.detailKind === 'workflow' && this.activeDetail.workflow !== null) {
      this.renderWorkflowDetail(this.activeDetail.workflow as WorkflowRunRecordDto)
    } else {
      Column() {
        this.renderSubpageHeader($r('app.string.automations_title'))
        Column() {
          OrbitAutomationEmptyCard({
            emptyIcon: $r('app.media.ic_lucide_clock'),
            emptyTitle: $r('app.string.automations_empty_all_title'),
            emptySubtitle: $r('app.string.automations_empty_all_sub')
          })
        }
        .padding({
          left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_LG,
          bottom: OrbitTokens.SPACE_LG
        })
      }
      .width('100%')
      .height('100%')
    }
  }

  // ---------------------------------------------------------------------------
  // CREATE VIEW MODE (Dedicated Calm Form Canvas — Zero Inline List Sprawl)
  // ---------------------------------------------------------------------------

  @Builder
  private renderFormFieldLabel(labelRes: ResourceStr) {
    Text(labelRes)
      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_XS, bottom: 6 })
  }

  @Builder
  private renderSessionRequiredNotice() {
    if (!this.hasSessionContext) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_info'),
            iconSize: 15,
            iconColor: ORBIT_COLOR.statusWarning
          })
        }
        .width(16)
        .height(OrbitTokens.LINE_HEIGHT_META)
        .flexShrink(0)
        .accessibilityLevel('no')

        Text($r('app.string.automations_requires_session_hint'))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
          .lineHeight(OrbitTokens.LINE_HEIGHT_META)
          .layoutWeight(1)
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(ORBIT_COLOR.statusWarningSoft)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .alignItems(VerticalAlign.Top)
    }
  }

  @Builder
  private renderScheduleCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      // Quick template chips for effortless 1-tap start
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_section_templates'))
        Scroll() {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Repeat<OrbitAutomationTemplateSpec>(ORBIT_AUTOMATION_TEMPLATES)
              .each((ri: RepeatItem<OrbitAutomationTemplateSpec>): void => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row({ space: 6 }) {
                    OrbitIcon({
                      icon: ri.item.icon,
                      iconSize: 13,
                      iconColor: ORBIT_COLOR.iconSecondary
                    })
                    Text(ri.item.title)
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(VerticalAlign.Center)
                }
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(ORBIT_COLOR.listCard)
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .onClick((): void => {
                  this.applyScheduleTemplateInline(ri.item);
                })
              })
              .key((tpl: OrbitAutomationTemplateSpec): string => `cr_tpl_${tpl.id}`)
          }
          .padding({ right: OrbitTokens.SPACE_MD })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
        .clip(true)
        .width('100%')
      }
      .width('100%')

      // Name + Instructions grouped card
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_name'))
        Column({ space: 0 }) {
          TextInput({ placeholder: $r('app.string.automations_ph_schedule_name'), text: this.draftSchedName })
            .attributeModifier(this.inputSubheadTransparent)
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftSchedName = v;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')

      // Human-readable cadence presets + optional custom Cron
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_cadence'))
        Column({ space: OrbitTokens.SPACE_MD }) {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            Repeat<OrbitAutomationCronPresetSpec>(ORBIT_AUTOMATION_CRON_PRESETS)
              .each((ri: RepeatItem<OrbitAutomationCronPresetSpec>): void => {
                OrbitAutomationPresetChip({
                  chipLabel: ri.item.label,
                  presetValue: ri.item.expr,
                  isSelected: this.isCronPresetSelected(ri.item.expr),
                  onSelect: this.handleSelectCronPreset
                })
              })
              .key((preset: OrbitAutomationCronPresetSpec): string => `cr_pre_${preset.expr}`)
          }
          .width('100%')

          if (this.draftSchedCustomCronMode) {
            Column({ space: 6 }) {
              TextInput({ placeholder: $r('app.string.automations_ph_cron'), text: this.draftSchedCron })
                .attributeModifier(this.inputMonoRecessed)
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .borderRadius(OrbitTokens.RADIUS_MD)
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .width('100%')
                .onFocus((): void => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur((): void => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((v: string): void => {
                  this.draftSchedCron = v;
                  this.markFormEdited('schedule');
                })

              if (this.draftSchedCron.trim().length > 0) {
                Text(this.draftSchedCronPreview)
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                  .padding({ left: OrbitTokens.SPACE_XS })
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_LG)
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      }
      .width('100%')

      // Instructions textarea
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_prompt'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_trigger_prompt'), text: this.draftSchedPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 160 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftSchedPrompt = v;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')

      // Options card
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_options'))
        Row({ space: OrbitTokens.SPACE_MD }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_git_branch'),
            iconSize: 16,
            iconColor: ORBIT_COLOR.iconSecondary
          })
          Text($r('app.string.automations_run_in_worktree'))
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.draftSchedWorktree })
            .selectedColor(ORBIT_COLOR.accentPrimaryFill)
            .switchPointColor(orbitSwitchPointColor(this.draftSchedWorktree))
            .accessibilityText($r('app.string.automations_run_in_worktree'))
            .onChange((on: boolean): void => {
              this.draftSchedWorktree = on;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  private renderTimerCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      this.renderSessionRequiredNotice()

      // Duration presets + custom seconds
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_duration'))
        Column({ space: OrbitTokens.SPACE_MD }) {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            Repeat<OrbitAutomationTimerPresetSpec>(ORBIT_AUTOMATION_TIMER_PRESETS)
              .each((ri: RepeatItem<OrbitAutomationTimerPresetSpec>): void => {
                OrbitAutomationPresetChip({
                  chipLabel: ri.item.label,
                  presetValue: `${ri.item.seconds}`,
                  isSelected: this.isTimerPresetSelected(ri.item.seconds),
                  onSelect: this.handleSelectTimerPreset
                })
              })
              .key((preset: OrbitAutomationTimerPresetSpec): string => `tm_pre_${preset.seconds}`)
          }
          .width('100%')

          if (this.draftTimerCustomMode) {
            TextInput({ placeholder: $r('app.string.automations_ph_seconds_example'), text: this.draftTimerSecs })
              .type(InputType.Number)
              .attributeModifier(this.inputMonoRecessed)
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .width('100%')
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string): void => {
                this.draftTimerSecs = v;
                this.markFormEdited('timer');
              })
          }
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_LG)
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      }
      .width('100%')

      // Trigger rule segmented pair
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_condition'))
        Row({ space: OrbitTokens.SPACE_SM }) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Text($r('app.string.automations_timer_unconditional'))
              .attributeModifier(
                orbitTextMeta(
                  this.draftTimerCond === 'never' ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
                  this.draftTimerCond === 'never' ? FontWeight.Medium : FontWeight.Regular
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .backgroundColor(
            this.draftTimerCond === 'never' ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
          )
          .border({
            width: this.draftTimerCond === 'never' ? 1 : OrbitTokens.HAIRLINE,
            color: this.draftTimerCond === 'never' ? ORBIT_COLOR.borderStrong : Color.Transparent
          })
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .layoutWeight(1)
          .accessibilitySelected(this.draftTimerCond === 'never')
          .onClick((): void => {
            if (this.draftTimerCond !== 'never') {
              this.draftTimerCond = 'never';
              this.markFormEdited('timer');
              this.store.triggerHapticPreset('selection');
            }
          })
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Text($r('app.string.automations_timer_cancel_on_reply'))
              .attributeModifier(
                orbitTextMeta(
                  this.draftTimerCond !== 'never' ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
                  this.draftTimerCond !== 'never' ? FontWeight.Medium : FontWeight.Regular
                )
              )
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .backgroundColor(
            this.draftTimerCond !== 'never' ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
          )
          .border({
            width: this.draftTimerCond !== 'never' ? 1 : OrbitTokens.HAIRLINE,
            color: this.draftTimerCond !== 'never' ? ORBIT_COLOR.borderStrong : Color.Transparent
          })
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .layoutWeight(1)
          .accessibilitySelected(this.draftTimerCond !== 'never')
          .onClick((): void => {
            if (this.draftTimerCond !== 'any_message') {
              this.draftTimerCond = 'any_message';
              this.markFormEdited('timer');
              this.store.triggerHapticPreset('selection');
            }
          })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_MD)
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      }
      .width('100%')

      // Follow-up prompt
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_prompt'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_timer_prompt'), text: this.draftTimerPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 150 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftTimerPrompt = v;
              this.markFormEdited('timer');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  private renderGoalCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      this.renderSessionRequiredNotice()

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_objective'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_goal_objective'), text: this.draftGoalObjective })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 160 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftGoalObjective = v;
              this.markFormEdited('goal');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_verify'))
        Column({ space: 0 }) {
          TextInput({ placeholder: $r('app.string.automations_ph_verify_cmd'), text: this.draftGoalVerifyCmd })
            .attributeModifier(this.inputMonoTransparent)
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftGoalVerifyCmd = v;
              this.markFormEdited('goal');
            })

          this.renderInsetDivider(16)

          Row({ space: OrbitTokens.SPACE_MD }) {
            Text($r('app.string.automations_field_max_iter'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgSecondary))
              .layoutWeight(1)
            TextInput({ placeholder: $r('app.string.automations_ph_max'), text: this.draftGoalMaxIter })
              .type(InputType.Number)
              .attributeModifier(this.inputMonoRecessed)
              .textAlign(TextAlign.Center)
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .borderRadius(OrbitTokens.RADIUS_SM)
              .width(72)
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string): void => {
                this.draftGoalMaxIter = v;
                this.markFormEdited('goal');
              })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD, top: 6, bottom: 6 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  private renderMonitorCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      this.renderSessionRequiredNotice()

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_name'))
        Column() {
          TextInput({ placeholder: $r('app.string.automations_ph_monitor_name'), text: this.draftMonitorName })
            .attributeModifier(this.inputSubheadTransparent)
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftMonitorName = v;
              this.markFormEdited('monitor');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_monitor_kind'))
        Column({ space: OrbitTokens.SPACE_MD }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text($r('app.string.automations_monitor_kind_cmd'))
                .attributeModifier(
                  orbitTextMeta(
                    this.draftMonitorKind === 'command_stream' ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
                    this.draftMonitorKind === 'command_stream' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .backgroundColor(
              this.draftMonitorKind === 'command_stream' ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'command_stream' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'command_stream' ? ORBIT_COLOR.borderStrong : Color.Transparent
            })
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .layoutWeight(1)
            .accessibilitySelected(this.draftMonitorKind === 'command_stream')
            .onClick((): void => {
              if (this.draftMonitorKind !== 'command_stream') {
                this.draftMonitorKind = 'command_stream';
                this.markFormEdited('monitor');
                this.store.triggerHapticPreset('selection');
              }
            })
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text($r('app.string.automations_monitor_kind_log'))
                .attributeModifier(
                  orbitTextMeta(
                    this.draftMonitorKind === 'log_file_tail' ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
                    this.draftMonitorKind === 'log_file_tail' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .backgroundColor(
              this.draftMonitorKind === 'log_file_tail' ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'log_file_tail' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'log_file_tail' ? ORBIT_COLOR.borderStrong : Color.Transparent
            })
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .layoutWeight(1)
            .accessibilitySelected(this.draftMonitorKind === 'log_file_tail')
            .onClick((): void => {
              if (this.draftMonitorKind !== 'log_file_tail') {
                this.draftMonitorKind = 'log_file_tail';
                this.markFormEdited('monitor');
                this.store.triggerHapticPreset('selection');
              }
            })
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text('HTTP') // i18n-ignore
                .attributeModifier(
                  orbitTextMeta(
                    this.draftMonitorKind === 'http_health' ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgSecondary,
                    this.draftMonitorKind === 'http_health' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .backgroundColor(
              this.draftMonitorKind === 'http_health' ? ORBIT_COLOR.accentPrimarySoft : ORBIT_COLOR.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'http_health' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'http_health' ? ORBIT_COLOR.borderStrong : Color.Transparent
            })
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .layoutWeight(1)
            .accessibilitySelected(this.draftMonitorKind === 'http_health')
            .onClick((): void => {
              if (this.draftMonitorKind !== 'http_health') {
                this.draftMonitorKind = 'http_health';
                this.markFormEdited('monitor');
                this.store.triggerHapticPreset('selection');
              }
            })
          }
          .width('100%')

          TextInput({
            placeholder: this.draftMonitorKind === 'http_health'
              ? 'https://service.local/health'
              : (this.draftMonitorKind === 'log_file_tail' ? '/var/log/app.log' : 'tail -f build.log'),
            text: this.draftMonitorTarget
          })
            .attributeModifier(this.inputMonoRecessed)
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftMonitorTarget = v;
              this.markFormEdited('monitor');
            })

          if (this.draftMonitorKind !== 'http_health') {
            TextInput({ placeholder: $r('app.string.automations_ph_regex'), text: this.draftMonitorPattern })
              .attributeModifier(this.inputMonoRecessed)
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .width('100%')
              .onFocus((): void => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur((): void => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string): void => {
                this.draftMonitorPattern = v;
                this.markFormEdited('monitor');
              })
          }
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_LG)
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  private renderWorkflowCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_name'))
        Column() {
          TextInput({ placeholder: $r('app.string.automations_ph_workflow_name'), text: this.draftWorkflowName })
            .attributeModifier(this.inputSubheadTransparent)
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftWorkflowName = v;
              this.markFormEdited('workflow');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_steps'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_workflow_steps'), text: this.draftWorkflowPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(ORBIT_COLOR.fgPrimary)
            .placeholderColor(ORBIT_COLOR.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 100, maxHeight: 180 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus((): void => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur((): void => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string): void => {
              this.draftWorkflowPrompt = v;
              this.markFormEdited('workflow');
            })
        }
        .width('100%')
        .backgroundColor(ORBIT_COLOR.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .clip(true)
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  private renderCreateView() {
    Column({ space: 0 }) {
      this.renderSubpageHeader($r('app.string.automations_create_title'))

      // Clean 5-kind horizontal selector
      Row() {
        Scroll() {
          Row({ space: 6 }) {
            Repeat<OrbitAutomationKindOption>(ORBIT_AUTOMATION_KIND_OPTIONS)
              .each((ri: RepeatItem<OrbitAutomationKindOption>): void => {
                OrbitAutomationKindChip({
                  kindOption: ri.item,
                  isSelected: this.createKind === ri.item.kind,
                  onSelect: this.handleSelectCreateKind
                })
              })
              .key((opt: OrbitAutomationKindOption): string => `cr_kind_${opt.kind}`)
          }
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(STRIP_FADING_EDGE_VP) })
        .clip(true)
        .width('100%')
      }
      .width('100%')
      .padding({
        left: this.store.safeLeftVp,
        right: this.store.safeRightVp,
        bottom: OrbitTokens.SPACE_SM
      })

      Scroll() {
        Column({ space: OrbitTokens.SPACE_LG }) {
          if (this.createKind === 'schedule') {
            this.renderScheduleCreateForm()
          } else if (this.createKind === 'timer') {
            this.renderTimerCreateForm()
          } else if (this.createKind === 'goal') {
            this.renderGoalCreateForm()
          } else if (this.createKind === 'monitor') {
            this.renderMonitorCreateForm()
          } else {
            this.renderWorkflowCreateForm()
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_XL
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (
            (this.store.keyboardHeightVp > 0 || this.store.shellStore.isTextInputFocused) &&
            isUserInitiatedScrollSource(scrollSource) &&
            Math.abs(yOffset) > 1
          ) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )

      // Anchored clean bottom submit bar (single monochrome focal CTA)
      Column() {
        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
          )
          .width('100%')
          .height(44)
          .enabled(!this.isActiveCreateSubmitting())
          .opacity(this.isActiveCreateSubmitting() ? 0.55 : 1)
          .onClick(() => {
            this.submitActiveCreateForm();
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
        top: OrbitTokens.SPACE_MD,
        bottom: this.store.keyboardHeightVp > 0
          ? OrbitTokens.SPACE_MD
          : Math.max(OrbitTokens.SPACE_LG, this.store.safeBottomVp)
      })
      .backgroundColor(ORBIT_COLOR.groupedCanvas)
      .border({ width: { top: OrbitTokens.HAIRLINE }, color: ORBIT_COLOR.hairline })
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Column({ space: 0 }) {
      // Status-bar / cutout clearance identical to OrbitSettingsRoot
      Column()
        .width('100%')
        .height(this.store.safeTopVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)

      Column({ space: 0 }) {
        if (this.viewMode === 'detail') {
          this.renderDetailView()
        } else if (this.viewMode === 'create') {
          this.renderCreateView()
        } else {
          this.renderFullScreenHeader()
          this.renderHostScopeSelector()
          this.renderFilterStrip()
          Refresh({ refreshing: $$this.pullRefreshing }) {
            this.renderListBody()
          }
          .pullToRefresh(true)
          .onRefreshing(() => {
            this.handlePullRefresh();
          })
          .width('100%')
          .layoutWeight(1)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .layoutWeight(1)

      // Synchronized keyboard avoidance spacer matching OrbitSettingsRoot
      Column()
        .width('100%')
        .height(this.store.keyboardHeightVp)
        .backgroundColor(ORBIT_COLOR.groupedCanvas)
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ORBIT_COLOR.groupedCanvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
