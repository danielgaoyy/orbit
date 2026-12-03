import { LengthMetrics } from '@kit.ArkUI';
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
  formatTimerConditionLabel,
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
  OrbitTokens,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitIcon,
  OrbitSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource
} from '../common/OrbitCommonControls';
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
  OrbitAutomationProjectedRow,
  OrbitAutomationTemplateSpec,
  OrbitAutomationTimerPresetSpec,
  OrbitAutomationViewMode,
  OrbitAutomationsProjection,
  countCompletedWorkflowSteps,
  countPassedCriteria,
  defaultFormKindForFilter,
  filterBadgeCount,
  formatCompactCountdown,
  formatCronHumanResource,
  isGoalActiveStatus,
  isMonitorActiveStatus,
  isTimerArmed,
  isWorkflowActiveStatus,
  matchCronPresetExpr,
  projectAutomationsView,
  resolveMonitorTargetText
} from './OrbitAutomationsModel';

const HISTORY_PAGE_SIZE: number = 20;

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

/**
 * Standalone Full-Screen Automations Page (mirroring `OrbitSettingsRoot` chrome & navigation).
 * - Presented via full-screen `bindContentCover` (`kind: 'automations'`), completely separated from
 *   the multi-tab workspace Side Panel drawer so no unrelated session tabs appear above it.
 * - Unified "All" landing view: surfaces live/armed work first, Apple Shortcuts–style schedule rows with
 *   1-tap Toggle switches, quick templates, and folded history so 80+ historical records stay calm.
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
  @Local private loading: boolean = false;
  @Local private manualRefreshing: boolean = false;
  @Local private historyExpanded: boolean = false;
  @Local private historyVisibleLimit: number = HISTORY_PAGE_SIZE;
  @Local private detailScheduleRuns: ScheduleRunRecordDto[] = [];
  @Local private clockNowMs: number = Date.now();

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

  private draftsByTargetKey: Map<string, OrbitAutomationDraftSnapshot> =
    new Map<string, OrbitAutomationDraftSnapshot>();
  private lastTargetKey: string = '';
  private loadSeq: number = 0;
  private scheduleEditVersion: number = 0;
  private timerEditVersion: number = 0;
  private goalEditVersion: number = 0;
  private monitorEditVersion: number = 0;
  private workflowEditVersion: number = 0;
  private clockTimerId: number = -1;
  private disposed: boolean = false;

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private readonly subpageBackHandler: () => boolean = (): boolean => {
    if (this.viewMode !== 'list') {
      dismissHarmonyKeyboard(this.getUIContext());
      this.returnToList();
      return true;
    }
    return false;
  };

  @Computed
  get resolvedHostId(): string {
    if (this.targetHostId.trim().length > 0) {
      for (let i = 0; i < this.store.hosts.length; i++) {
        if (this.store.hosts[i].host_id === this.targetHostId) {
          return this.targetHostId;
        }
      }
      return this.targetHostId.trim();
    }
    if (this.initialHostId.trim().length > 0) {
      return this.initialHostId.trim();
    }
    if (this.store.selectedHostId.trim().length > 0) {
      return this.store.selectedHostId.trim();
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
      return this.initialCwd.trim();
    }
    if (
      this.resolvedHostId === this.store.selectedHostId.trim() &&
      this.store.activeCwd.trim().length > 0
    ) {
      return this.store.activeCwd.trim();
    }
    return null;
  }

  private currentTargetKey(): string {
    return encodeSidePanelKeyTuple([
      'automations_page',
      this.resolvedHostId,
      this.resolvedAgentId ?? '',
      this.resolvedCwd ?? ''
    ]);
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
    this.draftsByTargetKey.set(this.currentTargetKey(), this.captureDraftSnapshot());
  }

  private switchTargetState(prevKey: string, nextKey: string): void {
    if (prevKey.length > 0) {
      this.draftsByTargetKey.set(prevKey, this.captureDraftSnapshot());
    }
    this.lastTargetKey = nextKey;
    this.loadSeq += 1;
    this.data = emptyAutomationsData();
    this.loading = false;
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
    this.syncCountdownClock();
  }

  private syncCountdownClock(): void {
    let hasArmed = false;
    for (let i = 0; i < this.data.timers.length; i++) {
      if (isTimerArmed(this.data.timers[i])) {
        hasArmed = true;
        break;
      }
    }
    if (hasArmed && !this.disposed) {
      if (this.clockTimerId === -1) {
        this.clockNowMs = Date.now();
        this.clockTimerId = setInterval(() => {
          if (this.disposed) {
            this.stopCountdownClock();
            return;
          }
          this.clockNowMs = Date.now();
        }, 1000);
      }
    } else {
      this.stopCountdownClock();
    }
  }

  private stopCountdownClock(): void {
    if (this.clockTimerId !== -1) {
      clearInterval(this.clockTimerId);
      this.clockTimerId = -1;
    }
  }

  aboutToAppear(): void {
    this.disposed = false;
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
    void this.refresh();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.stopCountdownClock();
    this.store.shellStore.clearFullScreenSubpageBackHandler(this.subpageBackHandler);
    this.scheduleEditVersion += 1;
    this.timerEditVersion += 1;
    this.goalEditVersion += 1;
    this.monitorEditVersion += 1;
    this.workflowEditVersion += 1;
  }

  @Monitor('targetHostId', 'initialHostId', 'store.panelDataRevision', 'store.automationSubmitRevision', 'fleetStore.hostDetailRevision')
  onScopeOrDataChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.switchTargetState(this.lastTargetKey, nextKey);
      void this.refresh();
      return;
    }
    this.syncSubmittingFlagsForCurrentTarget();
    void this.refresh();
  }

  private async refresh(isManual: boolean = false): Promise<void> {
    const host = this.resolvedHostId;
    const targetKey = this.currentTargetKey();
    this.loadSeq += 1;
    const seq = this.loadSeq;
    if (host.length === 0) {
      this.data = emptyAutomationsData();
      this.loading = false;
      this.manualRefreshing = false;
      this.syncCountdownClock();
      return;
    }
    this.loading = true;
    if (isManual) {
      this.manualRefreshing = true;
    }
    const loaded = await this.store.loadScopedAutomations(host, isManual);
    if (!this.disposed && seq === this.loadSeq && targetKey === this.currentTargetKey()) {
      this.data = loaded;
      this.loading = false;
      this.manualRefreshing = false;
      this.clockNowMs = Date.now();
      this.syncCountdownClock();
      if (this.viewMode === 'detail' && this.detailRef !== null && this.detailRef.kind === 'schedule') {
        this.detailScheduleRuns = this.store.loadScopedScheduleRuns(this.resolvedHostId, this.detailRef.id);
      }
    }
  }

  @Computed
  get projection(): OrbitAutomationsProjection {
    return projectAutomationsView(this.data, this.activeFilter);
  }

  @Computed
  get hasSessionContext(): boolean {
    return this.resolvedAgentId !== null && this.resolvedAgentId.trim().length > 0;
  }

  private returnToList(): void {
    dismissHarmonyKeyboard(this.getUIContext());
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
    if (kind === 'schedule') {
      this.detailScheduleRuns = this.store.loadScopedScheduleRuns(this.resolvedHostId, id);
    } else {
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

  private findDetailSchedule(): ScheduleSpecDto | null {
    if (this.detailRef === null || this.detailRef.kind !== 'schedule') {
      return null;
    }
    for (let i = 0; i < this.data.schedules.length; i++) {
      if (this.data.schedules[i].schedule_id === this.detailRef.id) {
        return this.data.schedules[i];
      }
    }
    return null;
  }

  private findDetailTimer(): ConditionalTimerRecordDto | null {
    if (this.detailRef === null || this.detailRef.kind !== 'timer') {
      return null;
    }
    for (let i = 0; i < this.data.timers.length; i++) {
      if (this.data.timers[i].timer_id === this.detailRef.id) {
        return this.data.timers[i];
      }
    }
    return null;
  }

  private findDetailGoal(): GoalRunRecordDto | null {
    if (this.detailRef === null || this.detailRef.kind !== 'goal') {
      return null;
    }
    for (let i = 0; i < this.data.goals.length; i++) {
      if (this.data.goals[i].goal_id === this.detailRef.id) {
        return this.data.goals[i];
      }
    }
    return null;
  }

  private findDetailMonitor(): MonitorWatchRecordDto | null {
    if (this.detailRef === null || this.detailRef.kind !== 'monitor') {
      return null;
    }
    for (let i = 0; i < this.data.monitors.length; i++) {
      if (this.data.monitors[i].monitor_id === this.detailRef.id) {
        return this.data.monitors[i];
      }
    }
    return null;
  }

  private findDetailWorkflow(): WorkflowRunRecordDto | null {
    if (this.detailRef === null || this.detailRef.kind !== 'workflow') {
      return null;
    }
    for (let i = 0; i < this.data.workflows.length; i++) {
      if (this.data.workflows[i].run_id === this.detailRef.id) {
        return this.data.workflows[i];
      }
    }
    return null;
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
        void this.refresh();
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
        void this.refresh();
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
        void this.refresh();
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
        void this.refresh();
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
        void this.refresh();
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

  private statusDotColor(status: string): ResourceColor {
    const clean = status.trim().toLowerCase();
    if (clean === 'running' || clean === 'verifying' || clean === 'active' || clean === 'succeeded' || clean === 'fired' || clean === 'triggered') {
      return this.store.palette.statusDirect;
    }
    if (clean === 'armed' || clean === 'paused' || clean === 'partial_failure' || clean === 'pending') {
      return this.store.palette.statusWarning;
    }
    if (clean === 'failed' || clean === 'error') {
      return this.store.palette.statusDanger;
    }
    return this.store.palette.fgFaint;
  }

  private statusTextColor(status: string): ResourceColor {
    const clean = status.trim().toLowerCase();
    if (clean === 'running' || clean === 'verifying' || clean === 'active' || clean === 'succeeded' || clean === 'fired' || clean === 'triggered') {
      return this.store.palette.statusDirect;
    }
    if (clean === 'armed' || clean === 'paused' || clean === 'partial_failure') {
      return this.store.palette.statusWarning;
    }
    if (clean === 'failed' || clean === 'error') {
      return this.store.palette.statusDanger;
    }
    return this.store.palette.fgMuted;
  }

  private statusLabelResource(raw: string): ResourceStr {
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

  private monitorKindIcon(mon: MonitorWatchRecordDto): Resource {
    if (mon.kind.kind === 'http_health') {
      return $r('app.media.ic_lucide_globe');
    }
    if (mon.kind.kind === 'log_file_tail') {
      return $r('app.media.ic_lucide_scroll_text');
    }
    return $r('app.media.ic_lucide_terminal');
  }

  private monitorKindLabel(kindSlug: string): ResourceStr {
    if (kindSlug === 'http_health') {
      return 'HTTP';
    }
    if (kindSlug === 'log_file_tail') {
      return $r('app.string.automations_monitor_kind_log');
    }
    return $r('app.string.automations_monitor_kind_cmd');
  }

  private timerConditionLabel(timer: ConditionalTimerRecordDto): ResourceStr {
    const kind = timer.condition.kind.trim().toLowerCase();
    if (kind === 'never') {
      return $r('app.string.automations_timer_unconditional');
    }
    if (kind === 'any_message') {
      return $r('app.string.automations_timer_cancel_on_reply');
    }
    return formatTimerConditionLabel(timer.condition);
  }

  private timerResolvedReasonLabel(raw: string): ResourceStr {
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

  private formatDurationHuman(totalSeconds: number): ResourceStr {
    const clean = Math.max(0, Math.round(totalSeconds));
    if (clean >= 60 && clean % 60 === 0) {
      return $r('app.string.automations_duration_mins', Math.floor(clean / 60));
    }
    return $r('app.string.automations_duration_secs', clean);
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
        fontColor: this.store.palette.fgSecondary,
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.action_delete'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
          this.store.deleteScopedSchedule(hostId, schedId);
          if (this.viewMode === 'detail' && this.detailRef !== null && this.detailRef.id === schedId) {
            this.returnToList();
          }
          void this.refresh();
        }
      }
    });
  }

  private visibleHistorySlice(): OrbitAutomationProjectedRow[] {
    const allHist = this.projection.historyItems;
    if (allHist.length <= this.historyVisibleLimit) {
      return allHist;
    }
    return allHist.slice(0, this.historyVisibleLimit);
  }

  // ---------------------------------------------------------------------------
  // Shared Quiet Primitives (Grouped Inset Row Dividers & Subpage Header)
  // ---------------------------------------------------------------------------

  @Builder
  private renderInsetDivider(indentLeft: number = 48) {
    Row()
      .width('100%')
      .height(OrbitTokens.HAIRLINE)
      .backgroundColor(this.store.palette.hairline)
      .margin({ left: indentLeft })
  }

  @Builder
  private renderSubpageHeader(titleRes: ResourceStr, trailingStatus?: string) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_chevron_left'),
          iconSize: 18,
          iconColor: this.store.palette.iconPrimary
        })
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(this.store.palette.listCard)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .accessibilityText($r('app.string.automations_detail_back'))
      .onClick(() => {
        this.returnToList();
      })

      Text(titleRes)
        .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary))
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
            .backgroundColor(this.statusDotColor(trailingStatus))
          Text(this.statusLabelResource(trailingStatus))
            .attributeModifier(orbitTextMeta(this.statusTextColor(trailingStatus), FontWeight.Medium))
        }
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_chevron_left'),
          iconSize: 18,
          iconColor: this.store.palette.iconPrimary
        })
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(this.store.palette.listCard)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .accessibilityText($r('app.string.action_close'))
      .onClick(() => {
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.triggerHaptic('selection');
        this.onClose();
      })

      Column({ space: 2 }) {
        Text($r('app.string.automations_title'))
          .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Row({ space: 6 }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(
              this.projection.totalActiveCount > 0
                ? this.store.palette.statusDirect
                : (this.projection.activeScheduleCount > 0
                  ? this.store.palette.fgSecondary
                  : this.store.palette.fgFaint)
            )

          if (this.projection.totalActiveCount > 0) {
            Text($r('app.string.automations_live_summary', this.projection.totalActiveCount))
              .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else if (this.projection.activeScheduleCount > 0) {
            Text($r('app.string.automations_idle_with_schedules', this.projection.activeScheduleCount))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text($r('app.string.automations_idle_summary'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(VerticalAlign.Center)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.manualRefreshing || (this.loading && this.projection.totalConfiguredCount === 0)) {
        OrbitSpinner({
          spinnerSize: 14,
          tone: 'muted'
        })
      }

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_refresh_cw'),
          iconSize: 15,
          iconColor: this.store.palette.iconSecondary
        })
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.automations_refresh_a11y'))
      .onClick(() => {
        this.store.triggerHapticPreset('selection');
        void this.refresh(true);
      })

      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: 5 }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_plus'),
            iconSize: 13,
            iconColor: this.store.palette.onAccent
          })
          Text($r('app.string.automations_action_new'))
            .attributeModifier(orbitTextMeta(this.store.palette.onAccent, FontWeight.Medium))
        }
        .alignItems(VerticalAlign.Center)
      }
      .height(OrbitTokens.CONTROL_SM)
      .padding({ left: 12, right: 14 })
      .backgroundColor(this.store.palette.accentPrimaryFill)
      .onClick(() => {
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

  @Builder
  private renderHostScopeSelector() {
    if (this.store.hosts.length > 1) {
      Stack({ alignContent: Alignment.End }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              this.store.hosts,
              (host: HostCardDto) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text(host.display_name)
                    .attributeModifier(
                      orbitTextMeta(
                        this.resolvedHostId === host.host_id
                          ? this.store.palette.fgPrimary
                          : this.store.palette.fgMuted,
                        this.resolvedHostId === host.host_id ? FontWeight.Medium : FontWeight.Regular
                      )
                    )
                }
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .backgroundColor(
                  this.resolvedHostId === host.host_id
                    ? this.store.palette.accentPrimarySoft
                    : this.store.palette.listCard
                )
                .border({
                  width: this.resolvedHostId === host.host_id ? 1 : OrbitTokens.HAIRLINE,
                  color: this.resolvedHostId === host.host_id
                    ? this.store.palette.borderStrong
                    : this.store.palette.hairline
                })
                .accessibilityText(host.display_name)
                .onClick(() => {
                  if (this.resolvedHostId !== host.host_id) {
                    this.targetHostId = host.host_id;
                    this.store.triggerHapticPreset('selection');
                  }
                })
              },
              (host: HostCardDto): string => `auhost_${host.host_id}_${this.resolvedHostId === host.host_id ? 1 : 0}`
            )
          }
          .padding({
            left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
            right: OrbitTokens.SPACE_XL + this.store.safeRightVp
          })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        Row()
          .width(24)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            angle: 90,
            colors: [
              [$r('app.color.orbit_surface_grouped_transparent'), 0.0],
              [this.store.palette.groupedCanvas, 1.0]
            ]
          })
      }
      .width('100%')
      .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
    }
  }

  @Builder
  private renderFilterStrip() {
    Stack({ alignContent: Alignment.End }) {
      Scroll() {
        Row({ space: 6 }) {
          ForEach(
            ORBIT_AUTOMATION_FILTERS,
            (fSpec: OrbitAutomationFilterSpec) => {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: 5 }) {
                  Text(fSpec.label)
                    .attributeModifier(
                      orbitTextMeta(
                        this.activeFilter === fSpec.id
                          ? this.store.palette.fgPrimary
                          : this.store.palette.fgMuted,
                        this.activeFilter === fSpec.id ? FontWeight.Medium : FontWeight.Regular
                      )
                    )
                  if (filterBadgeCount(this.projection, fSpec.id) > 0) {
                    Text(`${filterBadgeCount(this.projection, fSpec.id)}`)
                      .attributeModifier(
                        orbitTextMono(
                          this.activeFilter === fSpec.id
                            ? this.store.palette.fgSecondary
                            : this.store.palette.fgMuted,
                          FontWeight.Medium
                        )
                      )
                  }
                }
                .alignItems(VerticalAlign.Center)
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({ left: 12, right: 12 })
              .backgroundColor(
                this.activeFilter === fSpec.id
                  ? this.store.palette.listCard
                  : Color.Transparent
              )
              .border({
                width: this.activeFilter === fSpec.id ? OrbitTokens.HAIRLINE : 0,
                color: this.store.palette.hairline
              })
              .onClick(() => {
                if (this.activeFilter !== fSpec.id) {
                  this.activeFilter = fSpec.id;
                  this.historyExpanded = false;
                  this.historyVisibleLimit = HISTORY_PAGE_SIZE;
                  this.store.triggerHapticPreset('selection');
                }
              })
            },
            (fSpec: OrbitAutomationFilterSpec): string =>
              `af_${fSpec.id}_${this.activeFilter === fSpec.id ? 1 : 0}_${filterBadgeCount(this.projection, fSpec.id)}`
          )
        }
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_XL })
      }
      .align(Alignment.Start)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      Row()
        .width(24)
        .height(OrbitTokens.CONTROL_PILL_MD)
        .hitTestBehavior(HitTestMode.None)
        .linearGradient({
          angle: 90,
          colors: [
            [$r('app.color.orbit_surface_grouped_transparent'), 0.0],
            [this.store.palette.groupedCanvas, 1.0]
          ]
        })
    }
    .width('100%')
    .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_SM })
  }

  // ---------------------------------------------------------------------------
  // LIST MODE — Strict 2-Line Grouped Inset Rows
  // ---------------------------------------------------------------------------

  @Builder
  private renderProjectedRow(item: OrbitAutomationProjectedRow, dimmed: boolean) {
    if (item.kind === 'goal' && item.goal !== undefined) {
      this.renderGoalRow(item.goal, dimmed)
    } else if (item.kind === 'timer' && item.timer !== undefined) {
      this.renderTimerRow(item.timer, dimmed)
    } else if (item.kind === 'monitor' && item.monitor !== undefined) {
      this.renderMonitorRow(item.monitor, dimmed)
    } else if (item.kind === 'workflow' && item.workflow !== undefined) {
      this.renderWorkflowRow(item.workflow, dimmed)
    }
  }

  @Builder
  private renderGoalRow(goal: GoalRunRecordDto, dimmed: boolean) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        if (goal.status === 'running' || goal.status === 'verifying') {
          OrbitSpinner({
            spinnerSize: 15,
            tone: 'primary'
          })
        } else {
          Row()
            .width(OrbitTokens.DOT_SIZE_LG)
            .height(OrbitTokens.DOT_SIZE_LG)
            .borderRadius(4)
            .backgroundColor(this.statusDotColor(goal.status))
        }
      }
      .width(20)
      .height(20)
      .flexShrink(0)

      Column({ space: 2 }) {
        Text(goal.objective)
          .attributeModifier(
            orbitTextSubhead(
              dimmed ? this.store.palette.fgSecondary : this.store.palette.fgPrimary,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Row({ space: 5 }) {
          Text($r('app.string.automations_detail_goal'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Text('·')
            .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
          Text(this.statusLabelResource(goal.status))
            .attributeModifier(orbitTextMeta(this.statusTextColor(goal.status), FontWeight.Medium))
          if (goal.criteria.length > 0) {
            Text('·')
              .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
            Text($r('app.string.automations_criteria_progress', countPassedCriteria(goal), goal.criteria.length))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: 6 }) {
        Text(`${goal.current_iteration}/${goal.max_iterations}`)
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))
        OrbitIcon({
          icon: $r('app.media.ic_lucide_chevron_right'),
          iconSize: 15,
          iconColor: this.store.palette.fgFaint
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
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openDetail('goal', goal.goal_id);
    })
  }

  @Builder
  private renderTimerRow(timer: ConditionalTimerRecordDto, dimmed: boolean) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_timer'),
          iconSize: 17,
          iconColor: isTimerArmed(timer)
            ? this.store.palette.statusWarning
            : this.store.palette.fgFaint
        })
      }
      .width(20)
      .height(20)
      .flexShrink(0)

      Column({ space: 2 }) {
        Text(timer.prompt.trim().length > 0 ? timer.prompt : this.timerConditionLabel(timer))
          .attributeModifier(
            orbitTextSubhead(
              dimmed ? this.store.palette.fgSecondary : this.store.palette.fgPrimary,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Row({ space: 5 }) {
          Text($r('app.string.automations_detail_timer'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Text('·')
            .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
          if (isTimerArmed(timer)) {
            Text(this.timerConditionLabel(timer))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text(this.statusLabelResource(timer.state))
              .attributeModifier(orbitTextMeta(this.statusTextColor(timer.state), FontWeight.Medium))
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: 6 }) {
        if (isTimerArmed(timer)) {
          Text(formatCompactCountdown(timer.fire_at_ms, this.clockNowMs))
            .attributeModifier(orbitTextMono(this.store.palette.statusWarning, FontWeight.Medium))
            .padding({ left: 7, right: 7, top: 3, bottom: 3 })
            .backgroundColor(this.store.palette.statusWarningSoft)
            .borderRadius(OrbitTokens.RADIUS_XS)
        }
        OrbitIcon({
          icon: $r('app.media.ic_lucide_chevron_right'),
          iconSize: 15,
          iconColor: this.store.palette.fgFaint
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
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openDetail('timer', timer.timer_id);
    })
  }

  @Builder
  private renderMonitorRow(mon: MonitorWatchRecordDto, dimmed: boolean) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: this.monitorKindIcon(mon),
          iconSize: 17,
          iconColor: dimmed ? this.store.palette.fgFaint : this.store.palette.iconPrimary
        })
      }
      .width(20)
      .height(20)
      .flexShrink(0)

      Column({ space: 2 }) {
        Text(mon.name)
          .attributeModifier(
            orbitTextSubhead(
              dimmed ? this.store.palette.fgSecondary : this.store.palette.fgPrimary,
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
            .backgroundColor(this.statusDotColor(mon.status))
          Text(this.statusLabelResource(mon.status))
            .attributeModifier(orbitTextMeta(this.statusTextColor(mon.status), FontWeight.Medium))
          if (mon.match_count > 0) {
            Text('·')
              .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
            Text($r('app.string.automations_matches_count', mon.match_count))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
        iconColor: this.store.palette.fgFaint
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
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openDetail('monitor', mon.monitor_id);
    })
  }

  @Builder
  private renderWorkflowRow(run: WorkflowRunRecordDto, dimmed: boolean) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Stack({ alignContent: Alignment.Center }) {
        if (run.status === 'running') {
          OrbitSpinner({
            spinnerSize: 15,
            tone: 'primary'
          })
        } else {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_workflow'),
            iconSize: 17,
            iconColor: dimmed ? this.store.palette.fgFaint : this.store.palette.iconPrimary
          })
        }
      }
      .width(20)
      .height(20)
      .flexShrink(0)

      Column({ space: 2 }) {
        Text(run.name)
          .attributeModifier(
            orbitTextSubhead(
              dimmed ? this.store.palette.fgSecondary : this.store.palette.fgPrimary,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Row({ space: 5 }) {
          Text(formatWorkflowKindLabel(run.kind))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Text('·')
            .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
          Text(this.statusLabelResource(run.status))
            .attributeModifier(orbitTextMeta(this.statusTextColor(run.status), FontWeight.Medium))
          if (run.steps.length > 0) {
            Text('·')
              .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
            Text($r('app.string.automations_steps_progress', countCompletedWorkflowSteps(run), run.steps.length))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
        iconColor: this.store.palette.fgFaint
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
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openDetail('workflow', run.run_id);
    })
  }

  @Builder
  private renderScheduleRow(sched: ScheduleSpecDto) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      // Tap area for opening detail (strictly separate from trailing Toggle switch)
      Row({ space: OrbitTokens.SPACE_MD }) {
        Stack({ alignContent: Alignment.Center }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_clock'),
            iconSize: 17,
            iconColor: sched.status === 'active'
              ? this.store.palette.iconPrimary
              : this.store.palette.fgFaint
          })
        }
        .width(20)
        .height(20)
        .flexShrink(0)

        Column({ space: 2 }) {
          Text(sched.name)
            .attributeModifier(
              orbitTextSubhead(
                sched.status === 'active'
                  ? this.store.palette.fgPrimary
                  : this.store.palette.fgMuted,
                FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Row({ space: 5 }) {
            Text(formatCronHumanResource(sched.cron_expr))
              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (sched.status === 'paused') {
              Text('·')
                .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
              Text($r('app.string.automations_status_paused'))
                .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Medium))
            } else if (sched.run_count > 0) {
              Text('·')
                .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
              Text($r('app.string.automations_run_count_meta', sched.run_count))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.openDetail('schedule', sched.schedule_id);
      })

      Row() {
        Toggle({ type: ToggleType.Switch, isOn: sched.status === 'active' })
          .selectedColor(this.store.palette.accentPrimaryFill)
          .onChange((nextOn: boolean) => {
            const currentlyActive = sched.status === 'active';
            if (nextOn === currentlyActive) {
              return;
            }
            if (nextOn) {
              this.store.resumeScopedSchedule(this.resolvedHostId, sched.schedule_id);
            } else {
              this.store.pauseScopedSchedule(this.resolvedHostId, sched.schedule_id);
            }
            void this.refresh();
          })
      }
      .padding({ right: OrbitTokens.SPACE_MD })
      .alignItems(VerticalAlign.Center)
      .flexShrink(0)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderEmptyCard(iconRes: Resource, titleRes: ResourceStr, subtitleRes: ResourceStr) {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: iconRes,
          iconSize: 20,
          iconColor: this.store.palette.fgMuted
        })
      }
      .width(44)
      .height(44)
      .borderRadius(22)
      .backgroundColor(this.store.palette.subtleSurface)

      Text(titleRes)
        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
        .textAlign(TextAlign.Center)

      Text(subtitleRes)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
    .backgroundColor(this.store.palette.listCard)
    .borderRadius(OrbitTokens.RADIUS_LG)
    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private renderQuickTemplatesSection(isFirstSection: boolean) {
    Column({ space: 0 }) {
      OrbitSectionHeader({
        title: $r('app.string.automations_section_templates'),
        isFirst: isFirstSection
      })

      Column({ space: 0 }) {
        ForEach(
          ORBIT_AUTOMATION_TEMPLATES,
          (tpl: OrbitAutomationTemplateSpec, idx: number) => {
            Column({ space: 0 }) {
              if (idx > 0) {
                this.renderInsetDivider(48)
              }
              Row({ space: OrbitTokens.SPACE_MD }) {
                Stack({ alignContent: Alignment.Center }) {
                  OrbitIcon({
                    icon: tpl.icon,
                    iconSize: 17,
                    iconColor: this.store.palette.iconSecondary
                  })
                }
                .width(20)
                .height(20)
                .flexShrink(0)

                Column({ space: 2 }) {
                  Text(tpl.title)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Row({ space: 5 }) {
                    Text(formatCronHumanResource(tpl.cron))
                      .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                    Text('·')
                      .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
                    Text(tpl.desc)
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
                  iconColor: this.store.palette.fgFaint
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
              .alignItems(VerticalAlign.Center)
              .onClick(() => {
                this.applyScheduleTemplate(tpl);
              })
            }
          },
          (tpl: OrbitAutomationTemplateSpec): string => `tpl_${tpl.id}`
        )
      }
      .width('100%')
      .backgroundColor(this.store.palette.listCard)
      .borderRadius(OrbitTokens.RADIUS_LG)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .clip(true)
    }
    .width('100%')
  }

  @Builder
  private renderListBody() {
    List({ space: 0 }) {
      // 1. Active / Armed runtime work (Goals, Armed Timers, Active Monitors, Running Workflows)
      if (this.projection.activeItems.length > 0) {
        ListItem() {
          Column({ space: 0 }) {
            OrbitSectionHeader({
              title: $r('app.string.automations_section_active'),
              isFirst: true
            })

            Column({ space: 0 }) {
              ForEach(
                this.projection.activeItems,
                (item: OrbitAutomationProjectedRow, idx: number) => {
                  Column({ space: 0 }) {
                    if (idx > 0) {
                      this.renderInsetDivider(48)
                    }
                    this.renderProjectedRow(item, false)
                  }
                },
                (item: OrbitAutomationProjectedRow): string =>
                  item.kind === 'timer'
                    ? `${item.rowKey}_${Math.floor(this.clockNowMs / 1000)}`
                    : item.rowKey
              )
            }
            .width('100%')
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .clip(true)
          }
          .width('100%')
        }
      }

      // 2. Recurring Schedules (Apple Shortcuts / ChatGPT Tasks grouped card)
      if (this.projection.schedules.length > 0) {
        ListItem() {
          Column({ space: 0 }) {
            OrbitSectionHeader({
              title: $r('app.string.automations_schedules'),
              isFirst: this.projection.activeItems.length === 0
            })

            Column({ space: 0 }) {
              ForEach(
                this.projection.schedules,
                (sched: ScheduleSpecDto, idx: number) => {
                  Column({ space: 0 }) {
                    if (idx > 0) {
                      this.renderInsetDivider(48)
                    }
                    this.renderScheduleRow(sched)
                  }
                },
                (sched: ScheduleSpecDto): string => `sc_${sched.schedule_id}_${sched.status}_${sched.run_count}`
              )
            }
            .width('100%')
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .clip(true)
          }
          .width('100%')
        }
      }

      // 3. Calm Empty State + Quick Templates when primary surface has no live/scheduled entries
      if (this.projection.activeItems.length === 0 && this.projection.schedules.length === 0) {
        if (this.activeFilter === 'all' || this.activeFilter === 'schedules') {
          if (this.projection.historyItems.length === 0) {
            ListItem() {
              Column() {
                this.renderEmptyCard(
                  $r('app.media.ic_lucide_clock'),
                  this.activeFilter === 'schedules'
                    ? $r('app.string.automations_empty_schedules_title')
                    : $r('app.string.automations_empty_all_title'),
                  this.activeFilter === 'schedules'
                    ? $r('app.string.automations_empty_schedules_sub')
                    : $r('app.string.automations_empty_all_sub')
                )
              }
              .width('100%')
              .padding({ top: OrbitTokens.SPACE_SM })
            }
          }
          ListItem() {
            this.renderQuickTemplatesSection(this.projection.historyItems.length > 0)
          }
        } else if (this.projection.historyItems.length === 0) {
          ListItem() {
            Column() {
              if (this.activeFilter === 'goals') {
                this.renderEmptyCard(
                  $r('app.media.ic_lucide_target'),
                  $r('app.string.automations_empty_goals_title'),
                  $r('app.string.automations_empty_goals_sub')
                )
              } else if (this.activeFilter === 'timers') {
                this.renderEmptyCard(
                  $r('app.media.ic_lucide_timer'),
                  $r('app.string.automations_empty_timers_title'),
                  $r('app.string.automations_empty_timers_sub')
                )
              } else if (this.activeFilter === 'monitors') {
                this.renderEmptyCard(
                  $r('app.media.ic_lucide_zap'),
                  $r('app.string.automations_empty_monitors_title'),
                  $r('app.string.automations_empty_monitors_sub')
                )
              } else {
                this.renderEmptyCard(
                  $r('app.media.ic_lucide_workflow'),
                  $r('app.string.automations_empty_workflows_title'),
                  $r('app.string.automations_empty_workflows_sub')
                )
              }
            }
            .width('100%')
            .padding({ top: OrbitTokens.SPACE_SM })
          }
        }
      }

      // 4. Collapsible History Ledger (keeps 85+ finished timers/goals calm and silent until tapped)
      if (this.projection.historyItems.length > 0) {
        ListItem() {
          Column({ space: 0 }) {
            Column({ space: 0 }) {
              Row({ space: OrbitTokens.SPACE_MD }) {
                Stack({ alignContent: Alignment.Center }) {
                  OrbitIcon({
                    icon: $r('app.media.ic_lucide_scroll_text'),
                    iconSize: 16,
                    iconColor: this.store.palette.fgMuted
                  })
                }
                .width(20)
                .height(20)
                .flexShrink(0)

                Text($r('app.string.automations_section_history'))
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgSecondary, FontWeight.Medium))
                  .layoutWeight(1)

                Text($r('app.string.automations_history_count', this.projection.historyItems.length))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))

                OrbitIcon({
                  icon: this.historyExpanded
                    ? $r('app.media.ic_lucide_chevron_up')
                    : $r('app.media.ic_lucide_chevron_down'),
                  iconSize: 15,
                  iconColor: this.store.palette.fgFaint
                })
              }
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .padding({
                left: OrbitTokens.SPACE_LG,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_SM,
                bottom: OrbitTokens.SPACE_SM
              })
              .alignItems(VerticalAlign.Center)
              .onClick(() => {
                this.store.triggerHapticPreset('selection');
                OrbitTheme.animateDisclosure(
                  this.getUIContext(),
                  this.store.shellStore.reducedMotion,
                  () => {
                    this.historyExpanded = !this.historyExpanded;
                    if (!this.historyExpanded) {
                      this.historyVisibleLimit = HISTORY_PAGE_SIZE;
                    }
                  }
                );
              })

              if (this.historyExpanded) {
                ForEach(
                  this.visibleHistorySlice(),
                  (histItem: OrbitAutomationProjectedRow) => {
                    Column({ space: 0 }) {
                      this.renderInsetDivider(48)
                      this.renderProjectedRow(histItem, true)
                    }
                  },
                  (histItem: OrbitAutomationProjectedRow): string => `h_${histItem.rowKey}`
                )

                if (this.projection.historyItems.length > this.historyVisibleLimit) {
                  Column({ space: 0 }) {
                    this.renderInsetDivider(0)
                    Row() {
                      Text(
                        $r(
                          'app.string.automations_show_more_history',
                          this.projection.historyItems.length - this.historyVisibleLimit
                        )
                      )
                        .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                    }
                    .width('100%')
                    .height(OrbitTokens.HIT_COMPACT)
                    .justifyContent(FlexAlign.Center)
                    .alignItems(VerticalAlign.Center)
                    .onClick(() => {
                      this.historyVisibleLimit += HISTORY_PAGE_SIZE;
                    })
                  }
                }
              }
            }
            .width('100%')
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .clip(true)
          }
          .width('100%')
          .padding({ top: OrbitTokens.SPACE_SECTION })
        }
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({
      left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
      right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
      bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
    })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .onWillScroll(
      (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
        if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      }
    )
  }

  // ---------------------------------------------------------------------------
  // DETAIL INSPECTOR MODE (Clean In-Panel Subpage — Zero Button Walls on List)
  // ---------------------------------------------------------------------------

  @Builder
  private renderDestructiveCard(labelRes: ResourceStr, onAction: () => void) {
    Column() {
      Button(labelRes, { type: ButtonType.Normal, stateEffect: true })
        .fontSize(OrbitTokens.FONT_SUBHEAD)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.store.palette.statusDanger)
        .backgroundColor(Color.Transparent)
        .width('100%')
        .height(OrbitTokens.HIT_MIN)
        .onClick(() => {
          onAction();
        })
    }
    .width('100%')
    .backgroundColor(this.store.palette.listCard)
    .borderRadius(OrbitTokens.RADIUS_LG)
    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
    .clip(true)
  }

  @Builder
  private renderKeyValueRow(labelRes: ResourceStr, valText: ResourceStr, mono: boolean = false) {
    Row({ space: OrbitTokens.SPACE_MD }) {
      Text(labelRes)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        .flexShrink(0)
      Blank()
      Text(valText)
        .attributeModifier(
          mono
            ? orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium)
            : orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium)
        )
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
                  .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
                  .width('100%')
                Text(formatCronHumanResource(sched.cron_expr))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                  .width('100%')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: sched.status === 'active' })
                .selectedColor(this.store.palette.accentPrimaryFill)
                .onChange((nextOn: boolean) => {
                  const currentlyActive = sched.status === 'active';
                  if (nextOn === currentlyActive) {
                    return;
                  }
                  if (nextOn) {
                    this.store.resumeScopedSchedule(this.resolvedHostId, sched.schedule_id);
                  } else {
                    this.store.pauseScopedSchedule(this.resolvedHostId, sched.schedule_id);
                  }
                  void this.refresh();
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
              $r('app.string.automations_run_count_meta', sched.run_count)
            )
          }
          .width('100%')
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .clip(true)

          // Instructions card
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.automations_field_prompt'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
              .width('100%')
            Text(sched.prompt)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(HorizontalAlign.Start)

          // Run now primary action
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_play'),
                iconSize: 14,
                iconColor: this.store.palette.onAccent
              })
              Text($r('app.string.automations_action_run_now'))
                .attributeModifier(orbitTextSubhead(this.store.palette.onAccent, FontWeight.Medium))
            }
          }
          .width('100%')
          .height(44)
          .backgroundColor(this.store.palette.accentPrimaryFill)
          .onClick(() => {
            this.store.runScopedScheduleOnce(this.resolvedHostId, sched.schedule_id);
            void this.refresh();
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
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  .width('100%')
                  .padding(OrbitTokens.SPACE_LG)
              } else {
                ForEach(
                  this.detailScheduleRuns,
                  (runRec: ScheduleRunRecordDto, idx: number) => {
                    Column({ space: 0 }) {
                      if (idx > 0) {
                        this.renderInsetDivider(16)
                      }
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        Row()
                          .width(OrbitTokens.DOT_SIZE)
                          .height(OrbitTokens.DOT_SIZE)
                          .borderRadius(3)
                          .backgroundColor(this.statusDotColor(runRec.status))
                        Column({ space: 2 }) {
                          Text(this.statusLabelResource(runRec.status))
                            .attributeModifier(orbitTextMeta(this.statusTextColor(runRec.status), FontWeight.Medium))
                          Text(runRec.summary ?? runRec.error ?? runRec.started_at)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                            .maxLines(2)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 10, bottom: 10 })
                      .alignItems(VerticalAlign.Center)
                    }
                  },
                  (runRec: ScheduleRunRecordDto): string => `det_sr_${runRec.run_id}_${runRec.status}`
                )
              }
            }
            .width('100%')
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .clip(true)
          }
          .width('100%')

          // Quiet Settings-style destructive row at bottom
          this.renderDestructiveCard($r('app.string.automations_action_delete_schedule'), () => {
            this.confirmDeleteSchedule(sched);
          })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )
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
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')

            Column({ space: 6 }) {
              Row() {
                Text($r('app.string.automations_goal_iteration', goal.current_iteration, goal.max_iterations))
                  .attributeModifier(orbitTextMono(this.store.palette.fgSecondary, FontWeight.Medium))
                Blank()
                if (goal.last_verify_exit_code !== undefined && goal.last_verify_exit_code !== null) {
                  Text($r('app.string.automations_exit_code', goal.last_verify_exit_code))
                    .attributeModifier(
                      orbitTextMono(
                        goal.last_verify_exit_code === 0
                          ? this.store.palette.statusDirect
                          : this.store.palette.statusDanger,
                        FontWeight.Medium
                      )
                    )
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
                .color(this.statusDotColor(goal.status))
                .backgroundColor(this.store.palette.subtleSurface)
            }
            .width('100%')

            if (goal.verify_command !== undefined && goal.verify_command !== null && goal.verify_command.trim().length > 0) {
              Text(`$ ${goal.verify_command}`)
                .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .backgroundColor(this.store.palette.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
            }

            if (goal.pause_reason !== undefined && goal.pause_reason !== null && goal.pause_reason.trim().length > 0) {
              Text(goal.pause_reason)
                .attributeModifier(orbitTextMeta(this.store.palette.statusWarning))
                .width('100%')
            }
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(HorizontalAlign.Start)

          // Exit Criteria Checklist
          if (goal.criteria.length > 0) {
            Column({ space: 0 }) {
              OrbitSectionHeader({
                title: $r('app.string.automations_field_criteria'),
                isFirst: true
              })
              Column({ space: 0 }) {
                ForEach(
                  goal.criteria,
                  (crit: GoalCriterionDto, idx: number) => {
                    Column({ space: 0 }) {
                      if (idx > 0) {
                        this.renderInsetDivider(44)
                      }
                      Row({ space: OrbitTokens.SPACE_MD }) {
                        OrbitIcon({
                          icon: crit.passed
                            ? $r('app.media.ic_lucide_circle_check')
                            : $r('app.media.ic_lucide_circle'),
                          iconSize: 15,
                          iconColor: crit.passed
                            ? this.store.palette.statusDirect
                            : this.store.palette.fgFaint
                        })
                        Text(crit.label)
                          .attributeModifier(
                            orbitTextSubhead(
                              crit.passed ? this.store.palette.fgMuted : this.store.palette.fgPrimary
                            )
                          )
                          .layoutWeight(1)
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: 11, bottom: 11 })
                      .alignItems(VerticalAlign.Center)
                    }
                  },
                  (crit: GoalCriterionDto): string => `det_gc_${goal.goal_id}_${crit.id}_${crit.passed ? 1 : 0}`
                )
              }
              .width('100%')
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                      orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                    )
                    .height(44)
                    .layoutWeight(1)
                    .onClick(() => {
                      this.store.controlScopedGoalRun(this.resolvedHostId, goal.goal_id, 'verify_now').then(() => {
                        void this.refresh();
                      });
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
                      goal.status === 'paused' ? this.store.palette.onAccent : this.store.palette.fgPrimary,
                      goal.status === 'paused' ? this.store.palette.accentPrimaryFill : this.store.palette.listCard
                    )
                  )
                  .border({
                    width: goal.status === 'paused' ? 0 : OrbitTokens.HAIRLINE,
                    color: this.store.palette.hairline
                  })
                  .height(44)
                  .layoutWeight(1)
                  .onClick(() => {
                    this.store.controlScopedGoalRun(
                      this.resolvedHostId,
                      goal.goal_id,
                      goal.status === 'paused' ? 'resume' : 'pause'
                    ).then(() => {
                      void this.refresh();
                    });
                  })
              }
              .width('100%')

              this.renderDestructiveCard($r('app.string.automations_action_stop'), () => {
                this.store.controlScopedGoalRun(this.resolvedHostId, goal.goal_id, 'cancel').then(() => {
                  void this.refresh();
                });
              })
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )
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
                Text(formatCompactCountdown(timer.fire_at_ms, this.clockNowMs))
                  .fontSize(OrbitTokens.FONT_TITLE)
                  .fontFamily(OrbitTokens.FAMILY_MONO)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.store.palette.statusWarning)
                Text(this.timerConditionLabel(timer))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
              }
              .width('100%')
              .padding({ top: OrbitTokens.SPACE_XL, bottom: OrbitTokens.SPACE_LG })
              .alignItems(HorizontalAlign.Center)

              this.renderInsetDivider(16)
            } else {
              this.renderKeyValueRow(
                $r('app.string.automations_field_condition'),
                this.timerConditionLabel(timer)
              )
              this.renderInsetDivider(16)
            }

            this.renderKeyValueRow(
              $r('app.string.automations_field_duration'),
              this.formatDurationHuman(timer.duration_seconds)
            )

            if (timer.resolved_reason !== undefined && timer.resolved_reason !== null && timer.resolved_reason.trim().length > 0) {
              this.renderInsetDivider(16)
              this.renderKeyValueRow(
                $r('app.string.automations_field_status'),
                this.timerResolvedReasonLabel(timer.resolved_reason)
              )
            }
          }
          .width('100%')
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .clip(true)

          // Prompt Card
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.automations_field_prompt'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
              .width('100%')
            Text(timer.prompt)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_HEADING_SM)
              .width('100%')
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .alignItems(HorizontalAlign.Start)

          if (isTimerArmed(timer)) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Button($r('app.string.automations_action_fire_now'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
                )
                .width('100%')
                .height(44)
                .onClick(() => {
                  this.store.fireScopedConditionalTimerNow(this.resolvedHostId, timer.timer_id).then(() => {
                    void this.refresh();
                  });
                })

              this.renderDestructiveCard($r('app.string.action_cancel'), () => {
                this.store.cancelScopedConditionalTimer(this.resolvedHostId, timer.timer_id).then(() => {
                  void this.refresh();
                });
              })
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )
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
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
                .width('100%')
              Text($r('app.string.automations_matches_count', mon.match_count))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .alignItems(HorizontalAlign.Start)

            this.renderInsetDivider(16)
            this.renderKeyValueRow($r('app.string.automations_field_monitor_kind'), this.monitorKindLabel(mon.kind.kind))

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
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .clip(true)

          if (mon.last_event_preview !== undefined && mon.last_event_preview !== null && mon.last_event_preview.length > 0) {
            Column({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.automations_field_last_event'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                .width('100%')
              Text(mon.last_event_preview)
                .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                .width('100%')
                .padding(OrbitTokens.SPACE_MD)
                .backgroundColor(this.store.palette.recessed)
                .borderRadius(OrbitTokens.RADIUS_SM)
            }
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
            .backgroundColor(this.store.palette.listCard)
            .borderRadius(OrbitTokens.RADIUS_LG)
            .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
            .alignItems(HorizontalAlign.Start)
          }

          if (isMonitorActiveStatus(mon.status)) {
            this.renderDestructiveCard($r('app.string.automations_action_stop'), () => {
              this.store.stopScopedMonitorWatch(this.resolvedHostId, mon.monitor_id).then(() => {
                void this.refresh();
              });
            })
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )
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
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
                .width('100%')
              Text(formatWorkflowKindLabel(run.kind))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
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
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
          .clip(true)

          if (run.steps.length > 0) {
            Column({ space: 0 }) {
              OrbitSectionHeader({
                title: $r('app.string.automations_field_steps'),
                isFirst: true
              })
              Column({ space: 0 }) {
                ForEach(
                  run.steps,
                  (step: WorkflowStepRecordDto, idx: number) => {
                    Column({ space: 0 }) {
                      if (idx > 0) {
                        this.renderInsetDivider(36)
                      }
                      Row({ space: OrbitTokens.SPACE_MD }) {
                        Row()
                          .width(OrbitTokens.DOT_SIZE_LG)
                          .height(OrbitTokens.DOT_SIZE_LG)
                          .borderRadius(4)
                          .backgroundColor(this.statusDotColor(step.status))
                        Column({ space: 2 }) {
                          Row({ space: 6 }) {
                            Text(step.name)
                              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                            if (step.is_winner) {
                              Text($r('app.string.automations_winner_badge'))
                                .attributeModifier(orbitTextMeta(this.store.palette.statusDirect, FontWeight.Medium))
                            }
                          }
                          .width('100%')

                          Row({ space: 5 }) {
                            Text(formatProviderLabel(step.provider))
                              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            Text('·')
                              .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
                            Text(this.statusLabelResource(step.status))
                              .attributeModifier(orbitTextMeta(this.statusTextColor(step.status)))
                          }
                          .width('100%')

                          if (step.error !== undefined && step.error !== null && step.error.trim().length > 0) {
                            Text(step.error)
                              .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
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
                      .alignItems(VerticalAlign.Center)
                    }
                  },
                  (step: WorkflowStepRecordDto): string => `det_wfs_${run.run_id}_${step.step_id}_${step.status}`
                )
              }
              .width('100%')
              .backgroundColor(this.store.palette.listCard)
              .borderRadius(OrbitTokens.RADIUS_LG)
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
              .clip(true)
            }
            .width('100%')
          }

          if (isWorkflowActiveStatus(run.status)) {
            this.renderDestructiveCard($r('app.string.automations_action_cancel_run'), () => {
              this.store.cancelScopedWorkflowRun(this.resolvedHostId, run.run_id).then(() => {
                void this.refresh();
              });
            })
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
          top: OrbitTokens.SPACE_XS,
          bottom: Math.max(OrbitTokens.SPACE_XL, this.store.safeBottomVp + OrbitTokens.SPACE_MD)
        })
      }
      .align(Alignment.TopStart)
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll(
        (_xOffset: number, yOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private renderDetailView() {
    if (this.findDetailSchedule() !== null) {
      this.renderScheduleDetail(this.findDetailSchedule() as ScheduleSpecDto)
    } else if (this.findDetailGoal() !== null) {
      this.renderGoalDetail(this.findDetailGoal() as GoalRunRecordDto)
    } else if (this.findDetailTimer() !== null) {
      this.renderTimerDetail(this.findDetailTimer() as ConditionalTimerRecordDto)
    } else if (this.findDetailMonitor() !== null) {
      this.renderMonitorDetail(this.findDetailMonitor() as MonitorWatchRecordDto)
    } else if (this.findDetailWorkflow() !== null) {
      this.renderWorkflowDetail(this.findDetailWorkflow() as WorkflowRunRecordDto)
    } else {
      Column() {
        this.renderSubpageHeader($r('app.string.automations_title'))
        Column() {
          this.renderEmptyCard(
            $r('app.media.ic_lucide_clock'),
            $r('app.string.automations_empty_all_title'),
            $r('app.string.automations_empty_all_sub')
          )
        }
        .padding(OrbitTokens.SPACE_LG)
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
      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_XS, bottom: 6 })
  }

  @Builder
  private renderSessionRequiredNotice() {
    if (!this.hasSessionContext) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_info'),
          iconSize: 15,
          iconColor: this.store.palette.statusWarning
        })
        Text($r('app.string.automations_requires_session_hint'))
          .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
          .layoutWeight(1)
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(this.store.palette.statusWarningSoft)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private renderScheduleCreateForm() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      // Quick template chips for effortless 1-tap start
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_section_templates'))
        Stack({ alignContent: Alignment.End }) {
          Scroll() {
            Row({ space: OrbitTokens.SPACE_SM }) {
              ForEach(
                ORBIT_AUTOMATION_TEMPLATES,
                (tpl: OrbitAutomationTemplateSpec) => {
                  Button({ type: ButtonType.Capsule, stateEffect: true }) {
                    Row({ space: 6 }) {
                      OrbitIcon({
                        icon: tpl.icon,
                        iconSize: 13,
                        iconColor: this.store.palette.iconSecondary
                      })
                      Text(tpl.title)
                        .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
                    }
                  }
                  .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
                  .padding({ left: 12, right: 12 })
                  .backgroundColor(this.store.palette.listCard)
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .onClick(() => {
                    this.draftSchedName = this.store.resolveResourceText(tpl.title, '');
                    this.draftSchedCron = tpl.cron;
                    this.draftSchedCustomCronMode = matchCronPresetExpr(tpl.cron) === ORBIT_AUTOMATION_CUSTOM_CRON;
                    this.draftSchedPrompt = this.store.resolveResourceText(tpl.prompt, '');
                    this.markFormEdited('schedule');
                    this.store.triggerHapticPreset('selection');
                  })
                },
                (tpl: OrbitAutomationTemplateSpec): string => `cr_tpl_${tpl.id}`
              )
            }
            .padding({ right: OrbitTokens.SPACE_XL })
          }
          .align(Alignment.Start)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')

          Row()
            .width(24)
            .height(OrbitTokens.CONTROL_SM)
            .hitTestBehavior(HitTestMode.None)
            .linearGradient({
              angle: 90,
              colors: [
                [$r('app.color.orbit_surface_grouped_transparent'), 0.0],
                [this.store.palette.groupedCanvas, 1.0]
              ]
            })
        }
        .width('100%')
      }
      .width('100%')

      // Name + Instructions grouped card
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_name'))
        Column({ space: 0 }) {
          TextInput({ placeholder: $r('app.string.automations_ph_schedule_name'), text: this.draftSchedName })
            .attributeModifier(
              orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, Color.Transparent)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftSchedName = v;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      // Human-readable cadence presets + optional custom Cron
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_cadence'))
        Column({ space: OrbitTokens.SPACE_MD }) {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(
              ORBIT_AUTOMATION_CRON_PRESETS,
              (preset: OrbitAutomationCronPresetSpec) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text(preset.label)
                    .attributeModifier(
                      orbitTextMeta(
                        (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON
                          ? this.draftSchedCustomCronMode
                          : (!this.draftSchedCustomCronMode && this.draftSchedCron.trim() === preset.expr))
                          ? this.store.palette.fgPrimary
                          : this.store.palette.fgSecondary,
                        (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON
                          ? this.draftSchedCustomCronMode
                          : (!this.draftSchedCustomCronMode && this.draftSchedCron.trim() === preset.expr))
                          ? FontWeight.Medium
                          : FontWeight.Regular
                      )
                    )
                }
                .backgroundColor(
                  (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON
                    ? this.draftSchedCustomCronMode
                    : (!this.draftSchedCustomCronMode && this.draftSchedCron.trim() === preset.expr))
                    ? this.store.palette.accentPrimarySoft
                    : this.store.palette.subtleSurface
                )
                .border({
                  width: (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON
                    ? this.draftSchedCustomCronMode
                    : (!this.draftSchedCustomCronMode && this.draftSchedCron.trim() === preset.expr))
                    ? 1
                    : OrbitTokens.HAIRLINE,
                  color: (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON
                    ? this.draftSchedCustomCronMode
                    : (!this.draftSchedCustomCronMode && this.draftSchedCron.trim() === preset.expr))
                    ? this.store.palette.borderStrong
                    : Color.Transparent
                })
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({ left: 12, right: 12 })
                .onClick(() => {
                  if (preset.expr === ORBIT_AUTOMATION_CUSTOM_CRON) {
                    this.draftSchedCustomCronMode = true;
                  } else {
                    this.draftSchedCustomCronMode = false;
                    this.draftSchedCron = preset.expr;
                  }
                  this.markFormEdited('schedule');
                  this.store.triggerHapticPreset('selection');
                })
              },
              (preset: OrbitAutomationCronPresetSpec): string =>
                `cr_pre_${preset.expr}_${this.draftSchedCustomCronMode ? 1 : 0}_${this.draftSchedCron}`
            )
          }
          .width('100%')

          if (this.draftSchedCustomCronMode) {
            Column({ space: 6 }) {
              TextInput({ placeholder: $r('app.string.automations_ph_cron'), text: this.draftSchedCron })
                .attributeModifier(
                  orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
                )
                .height(OrbitTokens.HIT_COMPACT)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .width('100%')
                .onFocus(() => {
                  this.store.shellStore.setTextInputFocused(true);
                })
                .onBlur(() => {
                  this.store.shellStore.setTextInputFocused(false);
                })
                .onChange((v: string) => {
                  this.draftSchedCron = v;
                  this.markFormEdited('schedule');
                })

              if (this.draftSchedCron.trim().length > 0) {
                Text(formatCronHumanResource(this.draftSchedCron))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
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
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      // Instructions textarea
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_prompt'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_trigger_prompt'), text: this.draftSchedPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 160 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftSchedPrompt = v;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      // Options card
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_options'))
        Row({ space: OrbitTokens.SPACE_MD }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_git_branch'),
            iconSize: 16,
            iconColor: this.store.palette.iconSecondary
          })
          Text($r('app.string.automations_run_in_worktree'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.draftSchedWorktree })
            .selectedColor(this.store.palette.accentPrimaryFill)
            .onChange((on: boolean) => {
              this.draftSchedWorktree = on;
              this.markFormEdited('schedule');
            })
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
            ForEach(
              ORBIT_AUTOMATION_TIMER_PRESETS,
              (preset: OrbitAutomationTimerPresetSpec) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text(preset.label)
                    .attributeModifier(
                      orbitTextMeta(
                        (preset.seconds === 0
                          ? this.draftTimerCustomMode
                          : (!this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${preset.seconds}`))
                          ? this.store.palette.fgPrimary
                          : this.store.palette.fgSecondary,
                        (preset.seconds === 0
                          ? this.draftTimerCustomMode
                          : (!this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${preset.seconds}`))
                          ? FontWeight.Medium
                          : FontWeight.Regular
                      )
                    )
                }
                .backgroundColor(
                  (preset.seconds === 0
                    ? this.draftTimerCustomMode
                    : (!this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${preset.seconds}`))
                    ? this.store.palette.accentPrimarySoft
                    : this.store.palette.subtleSurface
                )
                .border({
                  width: (preset.seconds === 0
                    ? this.draftTimerCustomMode
                    : (!this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${preset.seconds}`))
                    ? 1
                    : OrbitTokens.HAIRLINE,
                  color: (preset.seconds === 0
                    ? this.draftTimerCustomMode
                    : (!this.draftTimerCustomMode && this.draftTimerSecs.trim() === `${preset.seconds}`))
                    ? this.store.palette.borderStrong
                    : Color.Transparent
                })
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({ left: 12, right: 12 })
                .onClick(() => {
                  if (preset.seconds === 0) {
                    this.draftTimerCustomMode = true;
                  } else {
                    this.draftTimerCustomMode = false;
                    this.draftTimerSecs = `${preset.seconds}`;
                  }
                  this.markFormEdited('timer');
                  this.store.triggerHapticPreset('selection');
                })
              },
              (preset: OrbitAutomationTimerPresetSpec): string =>
                `tm_pre_${preset.seconds}_${this.draftTimerCustomMode ? 1 : 0}_${this.draftTimerSecs}`
            )
          }
          .width('100%')

          if (this.draftTimerCustomMode) {
            TextInput({ placeholder: $r('app.string.automations_ph_seconds_example'), text: this.draftTimerSecs })
              .type(InputType.Number)
              .attributeModifier(
                orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .width('100%')
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string) => {
                this.draftTimerSecs = v;
                this.markFormEdited('timer');
              })
          }
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_LG)
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                  this.draftTimerCond === 'never' ? this.store.palette.fgPrimary : this.store.palette.fgSecondary,
                  this.draftTimerCond === 'never' ? FontWeight.Medium : FontWeight.Regular
                )
              )
          }
          .backgroundColor(
            this.draftTimerCond === 'never' ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
          )
          .border({
            width: this.draftTimerCond === 'never' ? 1 : OrbitTokens.HAIRLINE,
            color: this.draftTimerCond === 'never' ? this.store.palette.borderStrong : Color.Transparent
          })
          .height(OrbitTokens.CONTROL_PILL_MD)
          .layoutWeight(1)
          .onClick(() => {
            this.draftTimerCond = 'never';
            this.markFormEdited('timer');
          })
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Text($r('app.string.automations_timer_cancel_on_reply'))
              .attributeModifier(
                orbitTextMeta(
                  this.draftTimerCond !== 'never' ? this.store.palette.fgPrimary : this.store.palette.fgSecondary,
                  this.draftTimerCond !== 'never' ? FontWeight.Medium : FontWeight.Regular
                )
              )
          }
          .backgroundColor(
            this.draftTimerCond !== 'never' ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
          )
          .border({
            width: this.draftTimerCond !== 'never' ? 1 : OrbitTokens.HAIRLINE,
            color: this.draftTimerCond !== 'never' ? this.store.palette.borderStrong : Color.Transparent
          })
          .height(OrbitTokens.CONTROL_PILL_MD)
          .layoutWeight(1)
          .onClick(() => {
            this.draftTimerCond = 'any_message';
            this.markFormEdited('timer');
          })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_MD)
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      // Follow-up prompt
      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_prompt'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_timer_prompt'), text: this.draftTimerPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 150 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftTimerPrompt = v;
              this.markFormEdited('timer');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 88, maxHeight: 160 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftGoalObjective = v;
              this.markFormEdited('goal');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_verify'))
        Column({ space: 0 }) {
          TextInput({ placeholder: $r('app.string.automations_ph_verify_cmd'), text: this.draftGoalVerifyCmd })
            .attributeModifier(
              orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, Color.Transparent)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftGoalVerifyCmd = v;
              this.markFormEdited('goal');
            })

          this.renderInsetDivider(16)

          Row({ space: OrbitTokens.SPACE_MD }) {
            Text($r('app.string.automations_field_max_iter'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgSecondary))
              .layoutWeight(1)
            TextInput({ placeholder: $r('app.string.automations_ph_max'), text: this.draftGoalMaxIter })
              .type(InputType.Number)
              .attributeModifier(
                orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .textAlign(TextAlign.Center)
              .height(OrbitTokens.CONTROL_SM)
              .borderRadius(OrbitTokens.RADIUS_SM)
              .width(72)
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string) => {
                this.draftGoalMaxIter = v;
                this.markFormEdited('goal');
              })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_MD })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
            .attributeModifier(
              orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, Color.Transparent)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftMonitorName = v;
              this.markFormEdited('monitor');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
                    this.draftMonitorKind === 'command_stream' ? this.store.palette.fgPrimary : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'command_stream' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
            }
            .backgroundColor(
              this.draftMonitorKind === 'command_stream' ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'command_stream' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'command_stream' ? this.store.palette.borderStrong : Color.Transparent
            })
            .height(OrbitTokens.CONTROL_PILL_MD)
            .layoutWeight(1)
            .onClick(() => {
              this.draftMonitorKind = 'command_stream';
              this.markFormEdited('monitor');
            })
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text($r('app.string.automations_monitor_kind_log'))
                .attributeModifier(
                  orbitTextMeta(
                    this.draftMonitorKind === 'log_file_tail' ? this.store.palette.fgPrimary : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'log_file_tail' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
            }
            .backgroundColor(
              this.draftMonitorKind === 'log_file_tail' ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'log_file_tail' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'log_file_tail' ? this.store.palette.borderStrong : Color.Transparent
            })
            .height(OrbitTokens.CONTROL_PILL_MD)
            .layoutWeight(1)
            .onClick(() => {
              this.draftMonitorKind = 'log_file_tail';
              this.markFormEdited('monitor');
            })
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Text('HTTP') // i18n-ignore
                .attributeModifier(
                  orbitTextMeta(
                    this.draftMonitorKind === 'http_health' ? this.store.palette.fgPrimary : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'http_health' ? FontWeight.Medium : FontWeight.Regular
                  )
                )
            }
            .backgroundColor(
              this.draftMonitorKind === 'http_health' ? this.store.palette.accentPrimarySoft : this.store.palette.subtleSurface
            )
            .border({
              width: this.draftMonitorKind === 'http_health' ? 1 : OrbitTokens.HAIRLINE,
              color: this.draftMonitorKind === 'http_health' ? this.store.palette.borderStrong : Color.Transparent
            })
            .height(OrbitTokens.CONTROL_PILL_MD)
            .layoutWeight(1)
            .onClick(() => {
              this.draftMonitorKind = 'http_health';
              this.markFormEdited('monitor');
            })
          }
          .width('100%')

          TextInput({
            placeholder: this.draftMonitorKind === 'http_health'
              ? 'https://service.local/health'
              : (this.draftMonitorKind === 'log_file_tail' ? '/var/log/app.log' : 'tail -f build.log'),
            text: this.draftMonitorTarget
          })
            .attributeModifier(
              orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
            )
            .height(OrbitTokens.HIT_COMPACT)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftMonitorTarget = v;
              this.markFormEdited('monitor');
            })

          if (this.draftMonitorKind !== 'http_health') {
            TextInput({ placeholder: $r('app.string.automations_ph_regex'), text: this.draftMonitorPattern })
              .attributeModifier(
                orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
              .width('100%')
              .onFocus(() => {
                this.store.shellStore.setTextInputFocused(true);
              })
              .onBlur(() => {
                this.store.shellStore.setTextInputFocused(false);
              })
              .onChange((v: string) => {
                this.draftMonitorPattern = v;
                this.markFormEdited('monitor');
              })
          }
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_LG)
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
            .attributeModifier(
              orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, Color.Transparent)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftWorkflowName = v;
              this.markFormEdited('workflow');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      }
      .width('100%')

      Column({ space: 0 }) {
        this.renderFormFieldLabel($r('app.string.automations_field_steps'))
        Column() {
          TextArea({ placeholder: $r('app.string.automations_ph_workflow_steps'), text: this.draftWorkflowPrompt })
            .fontSize(OrbitTokens.FONT_SUBHEAD)
            .fontColor(this.store.palette.fgPrimary)
            .placeholderColor(this.store.palette.fgMuted)
            .backgroundColor(Color.Transparent)
            .constraintSize({ minHeight: 100, maxHeight: 180 })
            .padding(OrbitTokens.SPACE_MD)
            .width('100%')
            .onFocus(() => {
              this.store.shellStore.setTextInputFocused(true);
            })
            .onBlur(() => {
              this.store.shellStore.setTextInputFocused(false);
            })
            .onChange((v: string) => {
              this.draftWorkflowPrompt = v;
              this.markFormEdited('workflow');
            })
        }
        .width('100%')
        .backgroundColor(this.store.palette.listCard)
        .borderRadius(OrbitTokens.RADIUS_LG)
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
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
      Stack({ alignContent: Alignment.End }) {
        Scroll() {
          Row({ space: 6 }) {
            ForEach(
              ORBIT_AUTOMATION_KIND_OPTIONS,
              (opt: OrbitAutomationKindOption) => {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Row({ space: 5 }) {
                    OrbitIcon({
                      icon: opt.icon,
                      iconSize: 13,
                      iconColor: this.createKind === opt.kind
                        ? this.store.palette.iconPrimary
                        : this.store.palette.fgMuted
                    })
                    Text(opt.label)
                      .attributeModifier(
                        orbitTextMeta(
                          this.createKind === opt.kind
                            ? this.store.palette.fgPrimary
                            : this.store.palette.fgMuted,
                          this.createKind === opt.kind ? FontWeight.Medium : FontWeight.Regular
                        )
                      )
                  }
                  .alignItems(VerticalAlign.Center)
                }
                .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
                .padding({ left: 12, right: 12 })
                .backgroundColor(
                  this.createKind === opt.kind ? this.store.palette.listCard : Color.Transparent
                )
                .border({
                  width: this.createKind === opt.kind ? OrbitTokens.HAIRLINE : 0,
                  color: this.store.palette.hairline
                })
                .onClick(() => {
                  if (this.createKind !== opt.kind) {
                    this.createKind = opt.kind;
                    this.store.triggerHapticPreset('selection');
                  }
                })
              },
              (opt: OrbitAutomationKindOption): string =>
                `cr_kind_${opt.kind}_${this.createKind === opt.kind ? 1 : 0}`
            )
          }
          .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_XL })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        Row()
          .width(24)
          .height(OrbitTokens.CONTROL_PILL_MD)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            angle: 90,
            colors: [
              [$r('app.color.orbit_surface_grouped_transparent'), 0.0],
              [this.store.palette.groupedCanvas, 1.0]
            ]
          })
      }
      .width('100%')
      .padding({ bottom: OrbitTokens.SPACE_SM })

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
          left: OrbitTokens.SPACE_LG,
          right: OrbitTokens.SPACE_LG,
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
          if (isUserInitiatedScrollSource(scrollSource) && Math.abs(yOffset) > 1) {
            dismissHarmonyKeyboard(this.getUIContext());
          }
        }
      )

      // Anchored clean bottom submit bar (single monochrome focal CTA)
      Column() {
        Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(
            orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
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
      .backgroundColor(this.store.palette.groupedCanvas)
      .border({ width: { top: OrbitTokens.HAIRLINE }, color: this.store.palette.hairline })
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
        .backgroundColor(this.store.palette.groupedCanvas)

      Column({ space: 0 }) {
        if (this.viewMode === 'detail') {
          this.renderDetailView()
        } else if (this.viewMode === 'create') {
          this.renderCreateView()
        } else {
          this.renderFullScreenHeader()
          this.renderHostScopeSelector()
          this.renderFilterStrip()
          this.renderListBody()
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
      .layoutWeight(1)

      // Synchronized keyboard avoidance spacer matching OrbitSettingsRoot
      Column()
        .width('100%')
        .height(this.store.keyboardHeightVp)
        .backgroundColor(this.store.palette.groupedCanvas)
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.store.palette.groupedCanvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
