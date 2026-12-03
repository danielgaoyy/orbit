import {
  ConditionalTimerRecordDto,
  GoalCriterionDto,
  GoalRunRecordDto,
  MonitorWatchRecordDto,
  ScheduleSpecDto,
  WorkflowRunRecordDto,
  WorkflowStepRecordDto
} from '../../model/OrbitTypes';
import { OrbitScopedAutomationsData } from '../../model/OrbitHarmonyStore';

export type OrbitAutomationFilterId = 'all' | 'schedules' | 'goals' | 'timers' | 'monitors' | 'workflows';
export type OrbitAutomationFormKind = 'schedule' | 'timer' | 'goal' | 'monitor' | 'workflow';
export type OrbitAutomationViewMode = 'list' | 'detail' | 'create';

export interface OrbitAutomationDetailRef {
  kind: OrbitAutomationFormKind;
  id: string;
}

export interface OrbitAutomationFilterSpec {
  id: OrbitAutomationFilterId;
  label: Resource;
}

export interface OrbitAutomationKindOption {
  kind: OrbitAutomationFormKind;
  icon: Resource;
  label: Resource;
}

export interface OrbitAutomationCronPresetSpec {
  expr: string;
  label: Resource;
}

export interface OrbitAutomationTimerPresetSpec {
  seconds: number;
  label: Resource;
}

export interface OrbitAutomationTemplateSpec {
  id: string;
  icon: Resource;
  cron: string;
  title: Resource;
  desc: Resource;
  prompt: Resource;
}

export interface OrbitAutomationProjectedRow {
  rowKey: string;
  kind: OrbitAutomationFormKind;
  id: string;
  sortTimestampMs: number;
  goal?: GoalRunRecordDto;
  timer?: ConditionalTimerRecordDto;
  monitor?: MonitorWatchRecordDto;
  workflow?: WorkflowRunRecordDto;
}

export interface OrbitAutomationsProjection {
  activeItems: OrbitAutomationProjectedRow[];
  schedules: ScheduleSpecDto[];
  historyItems: OrbitAutomationProjectedRow[];
  totalActiveCount: number;
  activeScheduleCount: number;
  totalConfiguredCount: number;
  badgeAll: number;
  badgeSchedules: number;
  badgeGoals: number;
  badgeTimers: number;
  badgeMonitors: number;
  badgeWorkflows: number;
}

export const ORBIT_AUTOMATION_CUSTOM_CRON: string = '__custom__';

export const ORBIT_AUTOMATION_FILTERS: OrbitAutomationFilterSpec[] = [
  { id: 'all', label: $r('app.string.automations_filter_all') },
  { id: 'schedules', label: $r('app.string.automations_filter_schedules') },
  { id: 'goals', label: $r('app.string.automations_filter_goals') },
  { id: 'timers', label: $r('app.string.automations_filter_timers') },
  { id: 'monitors', label: $r('app.string.automations_filter_monitors') },
  { id: 'workflows', label: $r('app.string.automations_filter_workflows') }
];

export const ORBIT_AUTOMATION_KIND_OPTIONS: OrbitAutomationKindOption[] = [
  { kind: 'schedule', icon: $r('app.media.ic_lucide_clock'), label: $r('app.string.automations_filter_schedules') },
  { kind: 'goal', icon: $r('app.media.ic_lucide_target'), label: $r('app.string.automations_filter_goals') },
  { kind: 'timer', icon: $r('app.media.ic_lucide_timer'), label: $r('app.string.automations_filter_timers') },
  { kind: 'monitor', icon: $r('app.media.ic_lucide_zap'), label: $r('app.string.automations_filter_monitors') },
  { kind: 'workflow', icon: $r('app.media.ic_lucide_workflow'), label: $r('app.string.automations_filter_workflows') }
];

export const ORBIT_AUTOMATION_CRON_PRESETS: OrbitAutomationCronPresetSpec[] = [
  { expr: '0 9 * * *', label: $r('app.string.automations_cron_daily_time', '09:00') },
  { expr: '0 9 * * 1-5', label: $r('app.string.automations_cron_weekdays_time', '09:00') },
  { expr: '0 * * * *', label: $r('app.string.automations_cron_hourly') },
  { expr: '*/15 * * * *', label: $r('app.string.automations_cron_every_15m') },
  { expr: ORBIT_AUTOMATION_CUSTOM_CRON, label: $r('app.string.automations_cron_custom') }
];

export const ORBIT_AUTOMATION_TIMER_PRESETS: OrbitAutomationTimerPresetSpec[] = [
  { seconds: 60, label: $r('app.string.automations_timer_preset_1m') },
  { seconds: 300, label: $r('app.string.automations_timer_preset_5m') },
  { seconds: 900, label: $r('app.string.automations_timer_preset_15m') },
  { seconds: 1800, label: $r('app.string.automations_timer_preset_30m') },
  { seconds: 0, label: $r('app.string.automations_timer_preset_custom') }
];

export const ORBIT_AUTOMATION_TEMPLATES: OrbitAutomationTemplateSpec[] = [
  {
    id: 'daily-brief',
    icon: $r('app.media.ic_lucide_file_text'),
    cron: '0 9 * * 1-5',
    title: $r('app.string.automations_tpl_daily_brief_title'),
    desc: $r('app.string.automations_tpl_daily_brief_desc'),
    prompt: $r('app.string.automations_tpl_daily_brief_prompt')
  },
  {
    id: 'diff-audit',
    icon: $r('app.media.ic_lucide_git_compare_arrows'),
    cron: '0 * * * *',
    title: $r('app.string.automations_tpl_diff_audit_title'),
    desc: $r('app.string.automations_tpl_diff_audit_desc'),
    prompt: $r('app.string.automations_tpl_diff_audit_prompt')
  },
  {
    id: 'quality-gate',
    icon: $r('app.media.ic_lucide_shield_check'),
    cron: '0 9 * * *',
    title: $r('app.string.automations_tpl_quality_gate_title'),
    desc: $r('app.string.automations_tpl_quality_gate_desc'),
    prompt: $r('app.string.automations_tpl_quality_gate_prompt')
  }
];

export function isGoalActiveStatus(status: string): boolean {
  const clean = status.trim().toLowerCase();
  return clean === 'running' || clean === 'verifying' || clean === 'paused';
}

export function isTimerArmed(timer: ConditionalTimerRecordDto): boolean {
  return timer.state.trim().toLowerCase() === 'armed';
}

export function isMonitorActiveStatus(status: string): boolean {
  const clean = status.trim().toLowerCase();
  return clean === 'active' || clean === 'triggered' || clean === 'paused';
}

export function isWorkflowActiveStatus(status: string): boolean {
  const clean = status.trim().toLowerCase();
  return clean === 'running' || clean === 'pending';
}

export function countPassedCriteria(goal: GoalRunRecordDto): number {
  let passed = 0;
  for (let i = 0; i < goal.criteria.length; i++) {
    const crit: GoalCriterionDto = goal.criteria[i];
    if (crit.passed) {
      passed += 1;
    }
  }
  return passed;
}

export function countCompletedWorkflowSteps(run: WorkflowRunRecordDto): number {
  let done = 0;
  for (let i = 0; i < run.steps.length; i++) {
    const step: WorkflowStepRecordDto = run.steps[i];
    const st = step.status.trim().toLowerCase();
    if (st === 'succeeded' || st === 'completed' || st === 'passed') {
      done += 1;
    }
  }
  return done;
}

export function resolveMonitorTargetText(mon: MonitorWatchRecordDto): string {
  const kind = mon.kind;
  if (kind.kind === 'http_health') {
    return kind.url ?? '';
  }
  if (kind.kind === 'log_file_tail') {
    return kind.path ?? '';
  }
  return kind.command ?? '';
}

function padTwoDigits(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

export function parsePositiveIntField(raw: string, minVal: number, maxVal: number): number {
  if (!/^\d+$/.test(raw)) {
    return -1;
  }
  const parsed = Number(raw);
  if (!Number.isInteger(parsed) || parsed < minVal || parsed > maxVal) {
    return -1;
  }
  return parsed;
}

export function formatCronHumanResource(cronExpr: string): ResourceStr {
  const clean = cronExpr.trim().replace(/\s+/g, ' ');
  if (clean.length === 0) {
    return '';
  }
  if (clean === '*/15 * * * *') {
    return $r('app.string.automations_cron_every_15m');
  }
  if (clean === '*/30 * * * *') {
    return $r('app.string.automations_cron_every_30m');
  }
  if (clean === '0 * * * *') {
    return $r('app.string.automations_cron_hourly');
  }
  const parts: string[] = clean.split(' ');
  if (parts.length !== 5) {
    return clean;
  }
  const minPart = parts[0];
  const hourPart = parts[1];
  const domPart = parts[2];
  const monPart = parts[3];
  const dowPart = parts[4];

  if (minPart.startsWith('*/') && hourPart === '*' && domPart === '*' && monPart === '*' && dowPart === '*') {
    const stepMin = parsePositiveIntField(minPart.substring(2), 1, 59);
    if (stepMin > 0) {
      return $r('app.string.automations_cron_every_n_min', stepMin);
    }
  }
  if (minPart === '0' && hourPart.startsWith('*/') && domPart === '*' && monPart === '*' && dowPart === '*') {
    const stepHr = parsePositiveIntField(hourPart.substring(2), 1, 23);
    if (stepHr > 0) {
      return $r('app.string.automations_cron_every_n_hr', stepHr);
    }
  }

  const minute = parsePositiveIntField(minPart, 0, 59);
  const hour = parsePositiveIntField(hourPart, 0, 23);
  if (minute >= 0 && hour >= 0 && domPart === '*' && monPart === '*') {
    const hhmm = `${padTwoDigits(hour)}:${padTwoDigits(minute)}`;
    if (dowPart === '*') {
      return $r('app.string.automations_cron_daily_time', hhmm);
    }
    if (dowPart === '1-5') {
      return $r('app.string.automations_cron_weekdays_time', hhmm);
    }
    if (dowPart === '1') {
      return $r('app.string.automations_cron_weekly_mon_time', hhmm);
    }
  }
  return clean;
}

export function matchCronPresetExpr(cronExpr: string): string {
  const clean = cronExpr.trim().replace(/\s+/g, ' ');
  for (let i = 0; i < ORBIT_AUTOMATION_CRON_PRESETS.length; i++) {
    const preset = ORBIT_AUTOMATION_CRON_PRESETS[i];
    if (preset.expr !== ORBIT_AUTOMATION_CUSTOM_CRON && preset.expr === clean) {
      return preset.expr;
    }
  }
  return ORBIT_AUTOMATION_CUSTOM_CRON;
}

export function formatCompactCountdown(fireAtMs: number, nowMs: number): string {
  const remSec = Math.max(0, Math.round((fireAtMs - nowMs) / 1000));
  const hrs = Math.floor(remSec / 3600);
  const mins = Math.floor((remSec % 3600) / 60);
  const secs = remSec % 60;
  if (hrs > 0) {
    return `${hrs}:${padTwoDigits(mins)}:${padTwoDigits(secs)}`;
  }
  return `${padTwoDigits(mins)}:${padTwoDigits(secs)}`;
}

export function defaultFormKindForFilter(filter: OrbitAutomationFilterId): OrbitAutomationFormKind {
  if (filter === 'goals') {
    return 'goal';
  }
  if (filter === 'timers') {
    return 'timer';
  }
  if (filter === 'monitors') {
    return 'monitor';
  }
  if (filter === 'workflows') {
    return 'workflow';
  }
  return 'schedule';
}

export function filterBadgeCount(proj: OrbitAutomationsProjection, filter: OrbitAutomationFilterId): number {
  if (filter === 'all') {
    return proj.badgeAll;
  }
  if (filter === 'schedules') {
    return proj.badgeSchedules;
  }
  if (filter === 'goals') {
    return proj.badgeGoals;
  }
  if (filter === 'timers') {
    return proj.badgeTimers;
  }
  if (filter === 'monitors') {
    return proj.badgeMonitors;
  }
  return proj.badgeWorkflows;
}

export function projectAutomationsView(
  data: OrbitScopedAutomationsData,
  filter: OrbitAutomationFilterId
): OrbitAutomationsProjection {
  let activeGoalsCount = 0;
  let armedTimersCount = 0;
  let activeMonitorsCount = 0;
  let activeWorkflowsCount = 0;
  let activeSchedulesCount = 0;

  for (let i = 0; i < data.schedules.length; i++) {
    if (data.schedules[i].status === 'active') {
      activeSchedulesCount += 1;
    }
  }
  for (let i = 0; i < data.goals.length; i++) {
    if (isGoalActiveStatus(data.goals[i].status)) {
      activeGoalsCount += 1;
    }
  }
  for (let i = 0; i < data.timers.length; i++) {
    if (isTimerArmed(data.timers[i])) {
      armedTimersCount += 1;
    }
  }
  for (let i = 0; i < data.monitors.length; i++) {
    if (isMonitorActiveStatus(data.monitors[i].status)) {
      activeMonitorsCount += 1;
    }
  }
  for (let i = 0; i < data.workflows.length; i++) {
    if (isWorkflowActiveStatus(data.workflows[i].status)) {
      activeWorkflowsCount += 1;
    }
  }

  const activeItems: OrbitAutomationProjectedRow[] = [];
  const historyItems: OrbitAutomationProjectedRow[] = [];

  if (filter === 'all' || filter === 'goals') {
    for (let i = 0; i < data.goals.length; i++) {
      const g = data.goals[i];
      const row: OrbitAutomationProjectedRow = {
        rowKey: `goal_${g.goal_id}_${g.status}_${g.current_iteration}`,
        kind: 'goal',
        id: g.goal_id,
        sortTimestampMs: g.updated_at_ms > 0 ? g.updated_at_ms : g.started_at_ms,
        goal: g
      };
      if (isGoalActiveStatus(g.status)) {
        activeItems.push(row);
      } else {
        historyItems.push(row);
      }
    }
  }

  if (filter === 'all' || filter === 'timers') {
    for (let i = 0; i < data.timers.length; i++) {
      const t = data.timers[i];
      const row: OrbitAutomationProjectedRow = {
        rowKey: `timer_${t.timer_id}_${t.state}`,
        kind: 'timer',
        id: t.timer_id,
        sortTimestampMs: isTimerArmed(t)
          ? t.fire_at_ms
          : (t.resolved_at_ms !== undefined && t.resolved_at_ms !== null && t.resolved_at_ms > 0
            ? t.resolved_at_ms
            : t.created_at_ms),
        timer: t
      };
      if (isTimerArmed(t)) {
        activeItems.push(row);
      } else {
        historyItems.push(row);
      }
    }
  }

  if (filter === 'all' || filter === 'monitors') {
    for (let i = 0; i < data.monitors.length; i++) {
      const m = data.monitors[i];
      const row: OrbitAutomationProjectedRow = {
        rowKey: `mon_${m.monitor_id}_${m.status}_${m.match_count}`,
        kind: 'monitor',
        id: m.monitor_id,
        sortTimestampMs: m.last_triggered_at_ms !== undefined && m.last_triggered_at_ms !== null && m.last_triggered_at_ms > 0
          ? m.last_triggered_at_ms
          : m.created_at_ms,
        monitor: m
      };
      if (isMonitorActiveStatus(m.status)) {
        activeItems.push(row);
      } else {
        historyItems.push(row);
      }
    }
  }

  if (filter === 'all' || filter === 'workflows') {
    for (let i = 0; i < data.workflows.length; i++) {
      const w = data.workflows[i];
      const row: OrbitAutomationProjectedRow = {
        rowKey: `wf_${w.run_id}_${w.status}_${w.updated_at_ms}`,
        kind: 'workflow',
        id: w.run_id,
        sortTimestampMs: w.updated_at_ms > 0 ? w.updated_at_ms : w.created_at_ms,
        workflow: w
      };
      if (isWorkflowActiveStatus(w.status)) {
        activeItems.push(row);
      } else {
        historyItems.push(row);
      }
    }
  }

  // Sort active items: most recently updated first (armed timers keep natural soonest-first order among timers)
  activeItems.sort((a: OrbitAutomationProjectedRow, b: OrbitAutomationProjectedRow): number => {
    if (a.kind === 'timer' && b.kind === 'timer') {
      return a.sortTimestampMs - b.sortTimestampMs;
    }
    return b.sortTimestampMs - a.sortTimestampMs;
  });

  // Sort history items newest first
  historyItems.sort((a: OrbitAutomationProjectedRow, b: OrbitAutomationProjectedRow): number => {
    return b.sortTimestampMs - a.sortTimestampMs;
  });

  // Schedules: active before paused/completed
  const schedules: ScheduleSpecDto[] = [];
  if (filter === 'all' || filter === 'schedules') {
    for (let i = 0; i < data.schedules.length; i++) {
      schedules.push(data.schedules[i]);
    }
    schedules.sort((a: ScheduleSpecDto, b: ScheduleSpecDto): number => {
      const aScore = a.status === 'active' ? 0 : 1;
      const bScore = b.status === 'active' ? 0 : 1;
      if (aScore !== bScore) {
        return aScore - bScore;
      }
      return b.updated_at.localeCompare(a.updated_at);
    });
  }

  const totalActiveCount = activeGoalsCount + armedTimersCount + activeMonitorsCount + activeWorkflowsCount;
  const totalConfiguredCount =
    data.schedules.length +
    data.goals.length +
    data.timers.length +
    data.monitors.length +
    data.workflows.length;

  return {
    activeItems: activeItems,
    schedules: schedules,
    historyItems: historyItems,
    totalActiveCount: totalActiveCount,
    activeScheduleCount: activeSchedulesCount,
    totalConfiguredCount: totalConfiguredCount,
    badgeAll: totalActiveCount,
    badgeSchedules: activeSchedulesCount,
    badgeGoals: activeGoalsCount,
    badgeTimers: armedTimersCount,
    badgeMonitors: activeMonitorsCount,
    badgeWorkflows: activeWorkflowsCount
  };
}
