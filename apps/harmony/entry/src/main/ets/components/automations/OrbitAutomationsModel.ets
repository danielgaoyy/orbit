import {
  ConditionalTimerRecordDto,
  GoalCriterionDto,
  GoalRunRecordDto,
  HostDetailDto,
  MonitorWatchRecordDto,
  ScheduleSpecDto,
  WorkflowRunRecordDto,
  WorkflowStepRecordDto,
  formatTimerConditionLabel
} from '../../model/OrbitTypes';
import { OrbitScopedAutomationsData } from '../../model/OrbitHarmonyStore';
import { ORBIT_COLOR, OrbitTokens } from '../../theme/OrbitTokens';

export type OrbitAutomationFilterId = 'all' | 'schedules' | 'goals' | 'timers' | 'monitors' | 'workflows';
export type OrbitAutomationFormKind = 'schedule' | 'timer' | 'goal' | 'monitor' | 'workflow';
export type OrbitAutomationViewMode = 'list' | 'detail' | 'create';
export type OrbitAutomationCardPosition = 'single' | 'first' | 'middle' | 'last';
export type OrbitAutomationListRowKind =
  | 'section_header'
  | 'goal_row'
  | 'timer_row'
  | 'monitor_row'
  | 'workflow_row'
  | 'schedule_row'
  | 'empty_card'
  | 'template_row'
  | 'history_toggle'
  | 'history_more';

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
  cadenceLabel: ResourceStr;
  title: Resource;
  desc: Resource;
  prompt: Resource;
}

export interface OrbitAutomationProjectedRow {
  rowKey: string;
  kind: OrbitAutomationFormKind;
  id: string;
  sortTimestampMs: number;
  passedCriteriaCount?: number;
  completedStepsCount?: number;
  monitorTargetText?: string;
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

export interface OrbitAutomationListRow {
  listKey: string;
  kind: OrbitAutomationListRowKind;
  cardPosition: OrbitAutomationCardPosition;
  showTopDivider: boolean;
  dividerIndent: number;
  dimmed: boolean;
  passedCriteriaCount: number;
  completedStepsCount: number;
  cadenceLabel: ResourceStr;
  sectionTitle?: ResourceStr;
  isFirstSection: boolean;
  emptyIcon?: Resource;
  emptyTitle?: ResourceStr;
  emptySubtitle?: ResourceStr;
  historyCount: number;
  historyExpanded: boolean;
  hasTopGap: boolean;
  remainingCount: number;
  goal?: GoalRunRecordDto;
  timer?: ConditionalTimerRecordDto;
  monitor?: MonitorWatchRecordDto;
  workflow?: WorkflowRunRecordDto;
  schedule?: ScheduleSpecDto;
  template?: OrbitAutomationTemplateSpec;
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
    cadenceLabel: $r('app.string.automations_cron_weekdays_time', '09:00'),
    title: $r('app.string.automations_tpl_daily_brief_title'),
    desc: $r('app.string.automations_tpl_daily_brief_desc'),
    prompt: $r('app.string.automations_tpl_daily_brief_prompt')
  },
  {
    id: 'diff-audit',
    icon: $r('app.media.ic_lucide_git_compare_arrows'),
    cron: '0 * * * *',
    cadenceLabel: $r('app.string.automations_cron_hourly'),
    title: $r('app.string.automations_tpl_diff_audit_title'),
    desc: $r('app.string.automations_tpl_diff_audit_desc'),
    prompt: $r('app.string.automations_tpl_diff_audit_prompt')
  },
  {
    id: 'quality-gate',
    icon: $r('app.media.ic_lucide_shield_check'),
    cron: '0 9 * * *',
    cadenceLabel: $r('app.string.automations_cron_daily_time', '09:00'),
    title: $r('app.string.automations_tpl_quality_gate_title'),
    desc: $r('app.string.automations_tpl_quality_gate_desc'),
    prompt: $r('app.string.automations_tpl_quality_gate_prompt')
  }
];

const CARD_RADIUS_SINGLE: BorderRadiuses = {
  topLeft: OrbitTokens.RADIUS_LG,
  topRight: OrbitTokens.RADIUS_LG,
  bottomLeft: OrbitTokens.RADIUS_LG,
  bottomRight: OrbitTokens.RADIUS_LG
};

const CARD_RADIUS_FIRST: BorderRadiuses = {
  topLeft: OrbitTokens.RADIUS_LG,
  topRight: OrbitTokens.RADIUS_LG,
  bottomLeft: 0,
  bottomRight: 0
};

const CARD_RADIUS_MIDDLE: BorderRadiuses = {
  topLeft: 0,
  topRight: 0,
  bottomLeft: 0,
  bottomRight: 0
};

const CARD_RADIUS_LAST: BorderRadiuses = {
  topLeft: 0,
  topRight: 0,
  bottomLeft: OrbitTokens.RADIUS_LG,
  bottomRight: OrbitTokens.RADIUS_LG
};

const CARD_BORDER_SINGLE: BorderOptions = {
  width: {
    top: OrbitTokens.HAIRLINE,
    bottom: OrbitTokens.HAIRLINE,
    left: OrbitTokens.HAIRLINE,
    right: OrbitTokens.HAIRLINE
  },
  color: ORBIT_COLOR.hairline
};

const CARD_BORDER_FIRST: BorderOptions = {
  width: {
    top: OrbitTokens.HAIRLINE,
    bottom: 0,
    left: OrbitTokens.HAIRLINE,
    right: OrbitTokens.HAIRLINE
  },
  color: ORBIT_COLOR.hairline
};

const CARD_BORDER_MIDDLE: BorderOptions = {
  width: {
    top: 0,
    bottom: 0,
    left: OrbitTokens.HAIRLINE,
    right: OrbitTokens.HAIRLINE
  },
  color: ORBIT_COLOR.hairline
};

const CARD_BORDER_LAST: BorderOptions = {
  width: {
    top: 0,
    bottom: OrbitTokens.HAIRLINE,
    left: OrbitTokens.HAIRLINE,
    right: OrbitTokens.HAIRLINE
  },
  color: ORBIT_COLOR.hairline
};

export function resolveAutomationCardRadius(pos: OrbitAutomationCardPosition): BorderRadiuses {
  if (pos === 'single') {
    return CARD_RADIUS_SINGLE;
  }
  if (pos === 'first') {
    return CARD_RADIUS_FIRST;
  }
  if (pos === 'last') {
    return CARD_RADIUS_LAST;
  }
  return CARD_RADIUS_MIDDLE;
}

export function resolveAutomationCardBorder(pos: OrbitAutomationCardPosition): BorderOptions {
  if (pos === 'single') {
    return CARD_BORDER_SINGLE;
  }
  if (pos === 'first') {
    return CARD_BORDER_FIRST;
  }
  if (pos === 'last') {
    return CARD_BORDER_LAST;
  }
  return CARD_BORDER_MIDDLE;
}

export function resolveCardPosition(index: number, total: number): OrbitAutomationCardPosition {
  if (total <= 1) {
    return 'single';
  }
  if (index <= 0) {
    return 'first';
  }
  if (index >= total - 1) {
    return 'last';
  }
  return 'middle';
}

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

export function resolveAutomationStatusDotColor(status: string): ResourceColor {
  const clean = status.trim().toLowerCase();
  if (
    clean === 'running' ||
    clean === 'verifying' ||
    clean === 'active' ||
    clean === 'succeeded' ||
    clean === 'fired' ||
    clean === 'triggered'
  ) {
    return ORBIT_COLOR.statusDirect;
  }
  if (clean === 'armed' || clean === 'paused' || clean === 'partial_failure' || clean === 'pending') {
    return ORBIT_COLOR.statusWarning;
  }
  if (clean === 'failed' || clean === 'error') {
    return ORBIT_COLOR.statusDanger;
  }
  return ORBIT_COLOR.fgFaint;
}

export function resolveAutomationStatusTextColor(status: string): ResourceColor {
  const clean = status.trim().toLowerCase();
  if (
    clean === 'running' ||
    clean === 'verifying' ||
    clean === 'active' ||
    clean === 'succeeded' ||
    clean === 'fired' ||
    clean === 'triggered'
  ) {
    return ORBIT_COLOR.statusDirect;
  }
  if (clean === 'armed' || clean === 'paused' || clean === 'partial_failure') {
    return ORBIT_COLOR.statusWarning;
  }
  if (clean === 'failed' || clean === 'error') {
    return ORBIT_COLOR.statusDanger;
  }
  return ORBIT_COLOR.fgMuted;
}

export function resolveAutomationStatusLabel(raw: string): ResourceStr {
  const clean = raw.trim().toLowerCase();
  if (clean === 'active') {
    return $r('app.string.automations_status_active');
  }
  if (clean === 'paused') {
    return $r('app.string.automations_status_paused');
  }
  if (clean === 'running') {
    return $r('app.string.automations_status_running');
  }
  if (clean === 'verifying') {
    return $r('app.string.automations_status_verifying');
  }
  if (clean === 'armed') {
    return $r('app.string.automations_status_armed');
  }
  if (clean === 'succeeded') {
    return $r('app.string.automations_status_succeeded');
  }
  if (clean === 'fired' || clean === 'triggered') {
    return $r('app.string.automations_status_triggered');
  }
  if (clean === 'failed' || clean === 'error') {
    return $r('app.string.automations_status_failed');
  }
  if (clean === 'canceled' || clean === 'cancelled' || clean === 'canceled_early' || clean === 'canceled_manual') {
    return $r('app.string.automations_status_canceled');
  }
  if (clean === 'pending') {
    return $r('app.string.automations_status_pending');
  }
  if (clean === 'stopped') {
    return $r('app.string.automations_status_stopped');
  }
  return $r('app.string.automations_status_unknown');
}

export function resolveMonitorKindIcon(mon: MonitorWatchRecordDto): Resource {
  if (mon.kind.kind === 'http_health') {
    return $r('app.media.ic_lucide_globe');
  }
  if (mon.kind.kind === 'log_file_tail') {
    return $r('app.media.ic_lucide_scroll_text');
  }
  return $r('app.media.ic_lucide_terminal');
}

export function resolveMonitorKindLabel(kindSlug: string): ResourceStr {
  if (kindSlug === 'http_health') {
    return 'HTTP';
  }
  if (kindSlug === 'log_file_tail') {
    return $r('app.string.automations_monitor_kind_log');
  }
  return $r('app.string.automations_monitor_kind_cmd');
}

export function resolveTimerConditionLabel(timer: ConditionalTimerRecordDto): ResourceStr {
  const kind = timer.condition.kind.trim().toLowerCase();
  if (kind === 'never') {
    return $r('app.string.automations_timer_unconditional');
  }
  if (kind === 'any_message') {
    return $r('app.string.automations_timer_cancel_on_reply');
  }
  return formatTimerConditionLabel(timer.condition);
}

export function resolveTimerResolvedReasonLabel(raw: string): ResourceStr {
  const lower = raw.trim().toLowerCase();
  if (lower === 'timer elapsed' || lower === 'elapsed' || lower === 'fired') {
    return $r('app.string.automations_timer_reason_elapsed');
  }
  if (lower.includes('manual') || lower.includes('user')) {
    return $r('app.string.automations_timer_reason_manual');
  }
  if (lower.includes('message') || lower.includes('reply')) {
    return $r('app.string.automations_timer_reason_message');
  }
  return raw;
}

export function formatAutomationDurationHuman(totalSeconds: number): ResourceStr {
  const clean = Math.max(0, Math.round(totalSeconds));
  if (clean >= 60 && clean % 60 === 0) {
    return $r('app.string.automations_duration_mins', Math.floor(clean / 60));
  }
  return $r('app.string.automations_duration_secs', clean);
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

export function extractAutomationsFromHostDetail(detail: HostDetailDto | null): OrbitScopedAutomationsData {
  if (detail === null) {
    return {
      schedules: [],
      timers: [],
      goals: [],
      monitors: [],
      workflows: []
    };
  }
  return {
    schedules: detail.schedules !== undefined ? detail.schedules : [],
    timers: detail.conditional_timers !== undefined ? detail.conditional_timers : [],
    goals: detail.goal_runs !== undefined ? detail.goal_runs : [],
    monitors: detail.monitor_watches !== undefined ? detail.monitor_watches : [],
    workflows: detail.workflow_runs !== undefined ? detail.workflow_runs : []
  };
}

/**
 * Lightweight, allocation-minimal content fingerprint for `OrbitScopedAutomationsData`.
 * Prevents unrelated `HostChanged` events (e.g. active agent streaming or quota polls)
 * from triggering redundant `projectAutomationsView` recomputation and ArkUI list redraws.
 */
export function computeAutomationsDataFingerprint(data: OrbitScopedAutomationsData): string {
  const parts: string[] = [
    `s:${data.schedules.length}`,
    `t:${data.timers.length}`,
    `g:${data.goals.length}`,
    `m:${data.monitors.length}`,
    `w:${data.workflows.length}`
  ];
  for (let i = 0; i < data.schedules.length; i++) {
    const s = data.schedules[i];
    parts.push(`S|${s.schedule_id}|${s.status}|${s.run_count}|${s.updated_at}|${s.cron_expr}|${s.name.length}`);
  }
  for (let i = 0; i < data.timers.length; i++) {
    const t = data.timers[i];
    parts.push(`T|${t.timer_id}|${t.state}|${t.fire_at_ms}|${t.resolved_at_ms ?? 0}|${t.prompt.length}`);
  }
  for (let i = 0; i < data.goals.length; i++) {
    const g = data.goals[i];
    parts.push(`G|${g.goal_id}|${g.status}|${g.current_iteration}|${g.updated_at_ms}|${countPassedCriteria(g)}/${g.criteria.length}`);
  }
  for (let i = 0; i < data.monitors.length; i++) {
    const m = data.monitors[i];
    parts.push(`M|${m.monitor_id}|${m.status}|${m.match_count}|${m.last_triggered_at_ms ?? 0}|${m.name.length}`);
  }
  for (let i = 0; i < data.workflows.length; i++) {
    const w = data.workflows[i];
    parts.push(`W|${w.run_id}|${w.status}|${w.updated_at_ms}|${countCompletedWorkflowSteps(w)}/${w.steps.length}`);
  }
  return parts.join(';');
}

/**
 * Non-reactive shared 1Hz ticker for leaf `OrbitAutomationCountdownText` components.
 * Starts a single interval only while unpaused and at least one visible, non-expired countdown
 * is subscribed, updating only the leaf text node without mutating parent page state.
 */
export class OrbitAutomationSecondClock {
  private readonly listeners: Map<number, (nowMs: number) => void> = new Map<number, (nowMs: number) => void>();
  private nextId: number = 0;
  private timerId: number = -1;
  private paused: boolean = false;

  public subscribe(listener: (nowMs: number) => void): () => void {
    this.nextId += 1;
    const listenerId = this.nextId;
    this.listeners.set(listenerId, listener);
    if (!this.paused) {
      this.ensureRunning();
    }
    return (): void => {
      this.listeners.delete(listenerId);
      if (this.listeners.size === 0) {
        this.stop();
      }
    };
  }

  public pause(): void {
    this.setPaused(true);
  }

  public resume(): void {
    this.setPaused(false);
  }

  public setPaused(paused: boolean): void {
    if (this.paused === paused) {
      return;
    }
    this.paused = paused;
    if (this.paused) {
      this.stop();
      return;
    }
    if (this.listeners.size > 0) {
      this.broadcast(Date.now());
      if (!this.paused && this.listeners.size > 0) {
        this.ensureRunning();
      }
    }
  }

  public get isPaused(): boolean {
    return this.paused;
  }

  public get activeSubscriberCount(): number {
    return this.listeners.size;
  }

  private ensureRunning(): void {
    if (this.timerId !== -1 || this.paused || this.listeners.size === 0) {
      return;
    }
    this.timerId = setInterval((): void => {
      if (this.paused || this.listeners.size === 0) {
        this.stop();
        return;
      }
      this.broadcast(Date.now());
      if (this.paused || this.listeners.size === 0) {
        this.stop();
      }
    }, 1000);
  }

  private broadcast(nowMs: number): void {
    const ids: number[] = [];
    this.listeners.forEach((_cb: (nowMs: number) => void, id: number): void => {
      ids.push(id);
    });
    for (let i = 0; i < ids.length; i++) {
      const cb = this.listeners.get(ids[i]);
      if (cb !== undefined) {
        cb(nowMs);
      }
    }
  }

  private stop(): void {
    if (this.timerId !== -1) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }
}

export const orbitAutomationSecondClock: OrbitAutomationSecondClock = new OrbitAutomationSecondClock();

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
        passedCriteriaCount: countPassedCriteria(g),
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
      const armed = isTimerArmed(t);
      const row: OrbitAutomationProjectedRow = {
        rowKey: `timer_${t.timer_id}_${t.state}`,
        kind: 'timer',
        id: t.timer_id,
        sortTimestampMs: armed
          ? t.fire_at_ms
          : (t.resolved_at_ms !== undefined && t.resolved_at_ms !== null && t.resolved_at_ms > 0
            ? t.resolved_at_ms
            : t.created_at_ms),
        timer: t
      };
      if (armed) {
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
        monitorTargetText: resolveMonitorTargetText(m),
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
        completedStepsCount: countCompletedWorkflowSteps(w),
        workflow: w
      };
      if (isWorkflowActiveStatus(w.status)) {
        activeItems.push(row);
      } else {
        historyItems.push(row);
      }
    }
  }

  // Strict weak ordering: active goals/monitors/workflows newest-first, followed by armed timers soonest-first.
  activeItems.sort((a: OrbitAutomationProjectedRow, b: OrbitAutomationProjectedRow): number => {
    const aIsTimer = a.kind === 'timer';
    const bIsTimer = b.kind === 'timer';
    if (aIsTimer !== bIsTimer) {
      return aIsTimer ? 1 : -1;
    }
    if (aIsTimer) {
      if (a.sortTimestampMs !== b.sortTimestampMs) {
        return a.sortTimestampMs - b.sortTimestampMs;
      }
      return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
    }
    if (a.sortTimestampMs !== b.sortTimestampMs) {
      return b.sortTimestampMs - a.sortTimestampMs;
    }
    return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
  });

  // Sort history items newest first with deterministic ID tie-breaker.
  historyItems.sort((a: OrbitAutomationProjectedRow, b: OrbitAutomationProjectedRow): number => {
    if (a.sortTimestampMs !== b.sortTimestampMs) {
      return b.sortTimestampMs - a.sortTimestampMs;
    }
    return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
  });

  // Schedules: active before paused/completed, then newest updated_at first (fast ASCII ISO-8601 comparison).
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
      if (a.updated_at !== b.updated_at) {
        return b.updated_at > a.updated_at ? 1 : -1;
      }
      return a.schedule_id < b.schedule_id ? -1 : (a.schedule_id > b.schedule_id ? 1 : 0);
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

function buildProjectedListRow(
  item: OrbitAutomationProjectedRow,
  keyPrefix: string,
  dimmed: boolean,
  cardPosition: OrbitAutomationCardPosition,
  showTopDivider: boolean
): OrbitAutomationListRow {
  const rowKind: OrbitAutomationListRowKind =
    item.kind === 'goal'
      ? 'goal_row'
      : (item.kind === 'timer'
        ? 'timer_row'
        : (item.kind === 'monitor' ? 'monitor_row' : 'workflow_row'));
  return {
    listKey: `${keyPrefix}:${item.kind}:${item.id}`,
    kind: rowKind,
    cardPosition: cardPosition,
    showTopDivider: showTopDivider,
    dividerIndent: 48,
    dimmed: dimmed,
    passedCriteriaCount: item.passedCriteriaCount ?? 0,
    completedStepsCount: item.completedStepsCount ?? 0,
    cadenceLabel: '',
    isFirstSection: false,
    historyCount: 0,
    historyExpanded: false,
    hasTopGap: false,
    remainingCount: 0,
    goal: item.goal,
    timer: item.timer,
    monitor: item.monitor,
    workflow: item.workflow
  };
}

/**
 * Flattens all visible Automations sections into a virtualizable 1-row-per-ListItem array
 * with stable entity identity keys and pre-computed grouped-card geometry & cadence labels.
 */
export function buildAutomationListRows(
  proj: OrbitAutomationsProjection,
  activeFilter: OrbitAutomationFilterId,
  historyExpanded: boolean,
  historyVisibleLimit: number
): OrbitAutomationListRow[] {
  const rows: OrbitAutomationListRow[] = [];

  // 1. Active / Armed runtime work
  if (proj.activeItems.length > 0) {
    rows.push({
      listKey: 'hdr:active',
      kind: 'section_header',
      cardPosition: 'single',
      showTopDivider: false,
      dividerIndent: 0,
      dimmed: false,
      passedCriteriaCount: 0,
      completedStepsCount: 0,
      cadenceLabel: '',
      sectionTitle: $r('app.string.automations_section_active'),
      isFirstSection: true,
      historyCount: 0,
      historyExpanded: false,
      hasTopGap: false,
      remainingCount: 0
    });
    const activeTotal = proj.activeItems.length;
    for (let i = 0; i < activeTotal; i++) {
      rows.push(
        buildProjectedListRow(
          proj.activeItems[i],
          'act',
          false,
          resolveCardPosition(i, activeTotal),
          i > 0
        )
      );
    }
  }

  // 2. Recurring Schedules
  if (proj.schedules.length > 0) {
    rows.push({
      listKey: 'hdr:schedules',
      kind: 'section_header',
      cardPosition: 'single',
      showTopDivider: false,
      dividerIndent: 0,
      dimmed: false,
      passedCriteriaCount: 0,
      completedStepsCount: 0,
      cadenceLabel: '',
      sectionTitle: $r('app.string.automations_schedules'),
      isFirstSection: proj.activeItems.length === 0,
      historyCount: 0,
      historyExpanded: false,
      hasTopGap: false,
      remainingCount: 0
    });
    const schedTotal = proj.schedules.length;
    for (let i = 0; i < schedTotal; i++) {
      const sched = proj.schedules[i];
      rows.push({
        listKey: `sched:${sched.schedule_id}`,
        kind: 'schedule_row',
        cardPosition: resolveCardPosition(i, schedTotal),
        showTopDivider: i > 0,
        dividerIndent: 48,
        dimmed: false,
        passedCriteriaCount: 0,
        completedStepsCount: 0,
        cadenceLabel: formatCronHumanResource(sched.cron_expr),
        isFirstSection: false,
        historyCount: 0,
        historyExpanded: false,
        hasTopGap: false,
        remainingCount: 0,
        schedule: sched
      });
    }
  }

  // 3. Calm Empty State + Quick Templates when primary surface has no live/scheduled entries
  if (proj.activeItems.length === 0 && proj.schedules.length === 0) {
    if (activeFilter === 'all' || activeFilter === 'schedules') {
      if (proj.historyItems.length === 0) {
        rows.push({
          listKey: `empty:${activeFilter}`,
          kind: 'empty_card',
          cardPosition: 'single',
          showTopDivider: false,
          dividerIndent: 0,
          dimmed: false,
          passedCriteriaCount: 0,
          completedStepsCount: 0,
          cadenceLabel: '',
          isFirstSection: false,
          emptyIcon: $r('app.media.ic_lucide_clock'),
          emptyTitle: activeFilter === 'schedules'
            ? $r('app.string.automations_empty_schedules_title')
            : $r('app.string.automations_empty_all_title'),
          emptySubtitle: activeFilter === 'schedules'
            ? $r('app.string.automations_empty_schedules_sub')
            : $r('app.string.automations_empty_all_sub'),
          historyCount: 0,
          historyExpanded: false,
          hasTopGap: false,
          remainingCount: 0
        });
      }
      rows.push({
        listKey: 'hdr:templates',
        kind: 'section_header',
        cardPosition: 'single',
        showTopDivider: false,
        dividerIndent: 0,
        dimmed: false,
        passedCriteriaCount: 0,
        completedStepsCount: 0,
        cadenceLabel: '',
        sectionTitle: $r('app.string.automations_section_templates'),
        isFirstSection: proj.historyItems.length > 0,
        historyCount: 0,
        historyExpanded: false,
        hasTopGap: false,
        remainingCount: 0
      });
      const tplTotal = ORBIT_AUTOMATION_TEMPLATES.length;
      for (let i = 0; i < tplTotal; i++) {
        const tpl = ORBIT_AUTOMATION_TEMPLATES[i];
        rows.push({
          listKey: `tpl:${tpl.id}`,
          kind: 'template_row',
          cardPosition: resolveCardPosition(i, tplTotal),
          showTopDivider: i > 0,
          dividerIndent: 48,
          dimmed: false,
          passedCriteriaCount: 0,
          completedStepsCount: 0,
          cadenceLabel: tpl.cadenceLabel,
          isFirstSection: false,
          historyCount: 0,
          historyExpanded: false,
          hasTopGap: false,
          remainingCount: 0,
          template: tpl
        });
      }
    } else if (proj.historyItems.length === 0) {
      let emptyIcon: Resource = $r('app.media.ic_lucide_workflow');
      let emptyTitle: ResourceStr = $r('app.string.automations_empty_workflows_title');
      let emptySubtitle: ResourceStr = $r('app.string.automations_empty_workflows_sub');
      if (activeFilter === 'goals') {
        emptyIcon = $r('app.media.ic_lucide_target');
        emptyTitle = $r('app.string.automations_empty_goals_title');
        emptySubtitle = $r('app.string.automations_empty_goals_sub');
      } else if (activeFilter === 'timers') {
        emptyIcon = $r('app.media.ic_lucide_timer');
        emptyTitle = $r('app.string.automations_empty_timers_title');
        emptySubtitle = $r('app.string.automations_empty_timers_sub');
      } else if (activeFilter === 'monitors') {
        emptyIcon = $r('app.media.ic_lucide_zap');
        emptyTitle = $r('app.string.automations_empty_monitors_title');
        emptySubtitle = $r('app.string.automations_empty_monitors_sub');
      }
      rows.push({
        listKey: `empty:${activeFilter}`,
        kind: 'empty_card',
        cardPosition: 'single',
        showTopDivider: false,
        dividerIndent: 0,
        dimmed: false,
        passedCriteriaCount: 0,
        completedStepsCount: 0,
        cadenceLabel: '',
        isFirstSection: false,
        emptyIcon: emptyIcon,
        emptyTitle: emptyTitle,
        emptySubtitle: emptySubtitle,
        historyCount: 0,
        historyExpanded: false,
        hasTopGap: false,
        remainingCount: 0
      });
    }
  }

  // 4. Collapsible History Ledger (virtualized 1 ListItem per visible record when expanded)
  if (proj.historyItems.length > 0) {
    const visibleHistCount = historyExpanded
      ? Math.min(proj.historyItems.length, historyVisibleLimit)
      : 0;
    const remainingCount = historyExpanded
      ? Math.max(0, proj.historyItems.length - visibleHistCount)
      : 0;
    const hasExpandedChildren = historyExpanded && visibleHistCount > 0;

    rows.push({
      listKey: 'hist:toggle',
      kind: 'history_toggle',
      cardPosition: hasExpandedChildren ? 'first' : 'single',
      showTopDivider: false,
      dividerIndent: 0,
      dimmed: false,
      passedCriteriaCount: 0,
      completedStepsCount: 0,
      cadenceLabel: '',
      isFirstSection: false,
      historyCount: proj.historyItems.length,
      historyExpanded: historyExpanded,
      hasTopGap: rows.length > 0,
      remainingCount: 0
    });

    if (hasExpandedChildren) {
      for (let i = 0; i < visibleHistCount; i++) {
        const isLastCardRow = i === visibleHistCount - 1 && remainingCount === 0;
        rows.push(
          buildProjectedListRow(
            proj.historyItems[i],
            'hist',
            true,
            isLastCardRow ? 'last' : 'middle',
            true
          )
        );
      }
      if (remainingCount > 0) {
        rows.push({
          listKey: 'hist:more',
          kind: 'history_more',
          cardPosition: 'last',
          showTopDivider: true,
          dividerIndent: 0,
          dimmed: false,
          passedCriteriaCount: 0,
          completedStepsCount: 0,
          cadenceLabel: '',
          isFirstSection: false,
          historyCount: proj.historyItems.length,
          historyExpanded: true,
          hasTopGap: false,
          remainingCount: remainingCount
        });
      }
    }
  }

  return rows;
}
