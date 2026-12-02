import {
  ConditionalTimerRecordDto,
  GoalCriterionDto,
  GoalRunRecordDto,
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
import {
  OrbitSidePanelTab,
  encodeSidePanelKeyTuple
} from '../../model/stores/OrbitSidePanelStore';
import {
  ORBIT_SHEET_NESTED_SCROLL,
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitInputMono,
  orbitInputSubhead,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { OrbitIcon, OrbitSpinner, dismissHarmonyKeyboard } from '../common/OrbitCommonControls';

interface ScopedAutomationTabSpec {
  idx: number;
  label: Resource;
}

const SCOPED_CRON_PRESETS: string[] = ['*/15 * * * *', '0 * * * *', '0 9 * * *'];
const SCOPED_AUTOMATION_TABS: ScopedAutomationTabSpec[] = [
  { idx: 0, label: $r('app.string.automations_schedules') },
  { idx: 1, label: $r('app.string.automations_timers') },
  { idx: 2, label: $r('app.string.automations_goals') },
  { idx: 3, label: $r('app.string.automations_monitors') },
  { idx: 4, label: $r('app.string.automations_workflows') }
];

type OrbitAutomationFormKind = 'schedule' | 'timer' | 'goal' | 'monitor' | 'workflow';

interface OrbitAutomationDraftSnapshot {
  scheduleEditVersion: number;
  timerEditVersion: number;
  goalEditVersion: number;
  monitorEditVersion: number;
  workflowEditVersion: number;
  showScheduleForm: boolean;
  draftSchedName: string;
  draftSchedCron: string;
  draftSchedPrompt: string;
  draftSchedWorktree: boolean;
  showTimerForm: boolean;
  draftTimerSecs: string;
  draftTimerCond: string;
  draftTimerPrompt: string;
  showGoalForm: boolean;
  draftGoalObjective: string;
  draftGoalVerifyCmd: string;
  draftGoalMaxIter: string;
  showMonitorForm: boolean;
  draftMonitorName: string;
  draftMonitorKind: string;
  draftMonitorTarget: string;
  draftMonitorPattern: string;
  showWorkflowForm: boolean;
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
    showScheduleForm: false,
    draftSchedName: '',
    draftSchedCron: '0 9 * * *',
    draftSchedPrompt: '',
    draftSchedWorktree: false,
    showTimerForm: false,
    draftTimerSecs: '300',
    draftTimerCond: 'never',
    draftTimerPrompt: '',
    showGoalForm: false,
    draftGoalObjective: '',
    draftGoalVerifyCmd: '',
    draftGoalMaxIter: '6',
    showMonitorForm: false,
    draftMonitorName: '',
    draftMonitorKind: 'command_stream',
    draftMonitorTarget: '',
    draftMonitorPattern: '',
    showWorkflowForm: false,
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
 * Scoped Automations tab (`kind === 'automations'`).
 * - Strictly bound to `(tab.hostId, tab.agentId, tab.cwd)` — never reads global host/agent/cwd.
 * - P1-1: Increments `loadSeq` and clears stale data/forms BEFORE returning on empty host or tab switch.
 * - P1-8: Restores full 5-category management (Schedules, Timers, Goals, Monitors, Workflows)
 *   including creation forms, control actions, schedule run history, and per-tab empty states.
 */
@ComponentV2
export struct OrbitScopedAutomationsTabView {
  @Param @Require tab: OrbitSidePanelTab;
  @Param scopeKey: string = '';

  @Local private activeTabIndex: number = 0;
  @Local private data: OrbitScopedAutomationsData = emptyAutomationsData();
  @Local private loading: boolean = false;
  @Local private expandedScheduleRunsId: string = '';
  @Local private expandedScheduleRuns: ScheduleRunRecordDto[] = [];

  // Schedule create form
  @Local private showScheduleForm: boolean = false;
  @Local private draftSchedName: string = '';
  @Local private draftSchedCron: string = '0 9 * * *';
  @Local private draftSchedPrompt: string = '';
  @Local private draftSchedWorktree: boolean = false;

  // Timer create form
  @Local private showTimerForm: boolean = false;
  @Local private draftTimerSecs: string = '300';
  @Local private draftTimerCond: string = 'never';
  @Local private draftTimerPrompt: string = '';

  // Goal create form
  @Local private showGoalForm: boolean = false;
  @Local private draftGoalObjective: string = '';
  @Local private draftGoalVerifyCmd: string = '';
  @Local private draftGoalMaxIter: string = '6';

  // Monitor create form
  @Local private showMonitorForm: boolean = false;
  @Local private draftMonitorName: string = '';
  @Local private draftMonitorKind: string = 'command_stream';
  @Local private draftMonitorTarget: string = '';
  @Local private draftMonitorPattern: string = '';

  // Workflow create form
  @Local private showWorkflowForm: boolean = false;
  @Local private draftWorkflowName: string = '';
  @Local private draftWorkflowPrompt: string = '';

  // Per-form submitting flags bound to the currently active target (R3-P1-10)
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
  private disposed: boolean = false;
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;

  private effectiveScopeKey(): string {
    const clean = this.scopeKey.trim();
    return clean.length > 0 ? clean : this.store.sidePanelStore.activeScopeKey;
  }

  private currentTargetKey(): string {
    return encodeSidePanelKeyTuple([
      'automations',
      this.effectiveScopeKey(),
      this.tab.tabId,
      this.tab.hostId,
      this.tab.agentId ?? '',
      this.tab.cwd ?? ''
    ]);
  }

  private submitLockKey(kind: OrbitAutomationFormKind): string {
    return this.store.automationSubmitLockKey(
      this.effectiveScopeKey(),
      this.tab.tabId,
      this.tab.hostId,
      this.tab.agentId,
      this.tab.cwd,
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
      showScheduleForm: this.showScheduleForm,
      draftSchedName: this.draftSchedName,
      draftSchedCron: this.draftSchedCron,
      draftSchedPrompt: this.draftSchedPrompt,
      draftSchedWorktree: this.draftSchedWorktree,
      showTimerForm: this.showTimerForm,
      draftTimerSecs: this.draftTimerSecs,
      draftTimerCond: this.draftTimerCond,
      draftTimerPrompt: this.draftTimerPrompt,
      showGoalForm: this.showGoalForm,
      draftGoalObjective: this.draftGoalObjective,
      draftGoalVerifyCmd: this.draftGoalVerifyCmd,
      draftGoalMaxIter: this.draftGoalMaxIter,
      showMonitorForm: this.showMonitorForm,
      draftMonitorName: this.draftMonitorName,
      draftMonitorKind: this.draftMonitorKind,
      draftMonitorTarget: this.draftMonitorTarget,
      draftMonitorPattern: this.draftMonitorPattern,
      showWorkflowForm: this.showWorkflowForm,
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
    this.showScheduleForm = snap.showScheduleForm;
    this.draftSchedName = snap.draftSchedName;
    this.draftSchedCron = snap.draftSchedCron;
    this.draftSchedPrompt = snap.draftSchedPrompt;
    this.draftSchedWorktree = snap.draftSchedWorktree;
    this.showTimerForm = snap.showTimerForm;
    this.draftTimerSecs = snap.draftTimerSecs;
    this.draftTimerCond = snap.draftTimerCond;
    this.draftTimerPrompt = snap.draftTimerPrompt;
    this.showGoalForm = snap.showGoalForm;
    this.draftGoalObjective = snap.draftGoalObjective;
    this.draftGoalVerifyCmd = snap.draftGoalVerifyCmd;
    this.draftGoalMaxIter = snap.draftGoalMaxIter;
    this.showMonitorForm = snap.showMonitorForm;
    this.draftMonitorName = snap.draftMonitorName;
    this.draftMonitorKind = snap.draftMonitorKind;
    this.draftMonitorTarget = snap.draftMonitorTarget;
    this.draftMonitorPattern = snap.draftMonitorPattern;
    this.showWorkflowForm = snap.showWorkflowForm;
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
    const key = this.currentTargetKey();
    this.draftsByTargetKey.set(key, this.captureDraftSnapshot());
  }

  private switchTargetState(prevKey: string, nextKey: string): void {
    // Save outgoing target's drafts & independent per-kind edit versions under its own key so
    // drafts and parallel submissions NEVER cross hosts/agents or interfere across forms (R2-P0-3 + R3-P1-10).
    if (prevKey.length > 0) {
      this.draftsByTargetKey.set(prevKey, this.captureDraftSnapshot());
    }
    this.lastTargetKey = nextKey;
    this.loadSeq += 1;
    this.data = emptyAutomationsData();
    this.loading = false;
    this.expandedScheduleRunsId = '';
    this.expandedScheduleRuns = [];
    const saved = this.draftsByTargetKey.get(nextKey);
    if (saved !== undefined) {
      this.applyDraftSnapshot(saved);
    } else {
      this.applyDraftSnapshot(defaultAutomationDraftSnapshot());
    }
    this.syncSubmittingFlagsForCurrentTarget();
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lastTargetKey = this.currentTargetKey();
    const saved = this.draftsByTargetKey.get(this.lastTargetKey);
    if (saved !== undefined) {
      this.applyDraftSnapshot(saved);
    } else {
      this.applyDraftSnapshot(defaultAutomationDraftSnapshot());
    }
    this.syncSubmittingFlagsForCurrentTarget();
    void this.refresh();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.loadSeq += 1;
    this.scheduleEditVersion += 1;
    this.timerEditVersion += 1;
    this.goalEditVersion += 1;
    this.monitorEditVersion += 1;
    this.workflowEditVersion += 1;
  }

  @Monitor('tab', 'scopeKey', 'store.panelDataRevision', 'store.automationSubmitRevision', 'fleetStore.hostDetailRevision')
  onTabOrDataChanged(_mon: IMonitor): void {
    const nextKey = this.currentTargetKey();
    if (nextKey !== this.lastTargetKey) {
      this.switchTargetState(this.lastTargetKey, nextKey);
      void this.refresh();
      return;
    }
    this.syncSubmittingFlagsForCurrentTarget();
    void this.refresh();
  }

  private async refresh(): Promise<void> {
    const host = this.tab.hostId.trim();
    const targetKey = this.currentTargetKey();
    this.loadSeq += 1;
    const seq = this.loadSeq;
    if (host.length === 0) {
      this.data = emptyAutomationsData();
      this.loading = false;
      return;
    }
    this.loading = true;
    const loaded = await this.store.loadScopedAutomations(host);
    if (!this.disposed && seq === this.loadSeq && targetKey === this.currentTargetKey()) {
      this.data = loaded;
      this.loading = false;
    }
  }

  private submitScheduleCreate(): void {
    const targetKey = this.currentTargetKey();
    const lockKey = this.submitLockKey('schedule');
    const token = this.store.acquireAutomationSubmitToken(lockKey);
    if (token === 0) {
      return;
    }
    const hostId = this.tab.hostId;
    const cwd = this.tab.cwd ?? '~';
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
        this.showScheduleForm = false;
        this.markFormEdited('schedule');
        void this.refresh();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.scheduleEditVersion === submitVersion) {
          saved.draftSchedName = '';
          saved.draftSchedPrompt = '';
          saved.showScheduleForm = false;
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
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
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
        this.showTimerForm = false;
        this.markFormEdited('timer');
        void this.refresh();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.timerEditVersion === submitVersion) {
          saved.draftTimerPrompt = '';
          saved.showTimerForm = false;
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
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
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
        this.showGoalForm = false;
        this.markFormEdited('goal');
        void this.refresh();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.goalEditVersion === submitVersion) {
          saved.draftGoalObjective = '';
          saved.draftGoalVerifyCmd = '';
          saved.showGoalForm = false;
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
    const hostId = this.tab.hostId;
    const agentId = this.tab.agentId;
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
        this.showMonitorForm = false;
        this.markFormEdited('monitor');
        void this.refresh();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.monitorEditVersion === submitVersion) {
          saved.draftMonitorName = '';
          saved.draftMonitorTarget = '';
          saved.draftMonitorPattern = '';
          saved.showMonitorForm = false;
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
    const hostId = this.tab.hostId;
    const cwd = this.tab.cwd ?? '~';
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
        this.showWorkflowForm = false;
        this.markFormEdited('workflow');
        void this.refresh();
      } else {
        const saved = this.draftsByTargetKey.get(targetKey);
        if (saved !== undefined && saved.workflowEditVersion === submitVersion) {
          saved.draftWorkflowName = '';
          saved.draftWorkflowPrompt = '';
          saved.showWorkflowForm = false;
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

  private statusColor(status: string): ResourceColor {
    if (status === 'running' || status === 'verifying' || status === 'armed' || status === 'active') {
      return this.store.palette.accentPrimary;
    }
    if (status === 'succeeded' || status === 'fired' || status === 'triggered') {
      return this.store.palette.statusDirect;
    }
    if (status === 'paused' || status === 'partial_failure') {
      return this.store.palette.statusWarning;
    }
    if (status === 'failed' || status === 'error') {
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
    if (clean === 'canceled' || clean === 'cancelled') {
      return $r('app.string.automations_status_canceled');
    }
    if (clean === 'pending') {
      return $r('app.string.automations_status_pending');
    }
    if (clean === 'stopped') {
      return $r('app.string.automations_status_stopped');
    }
    if (clean.length === 0) {
      return $r('app.string.automations_status_unknown');
    }
    return raw.replace(/_/g, ' ').replace(/\b\w/g, (c: string): string => c.toUpperCase());
  }

  private formatRemainingTimer(timer: ConditionalTimerRecordDto): ResourceStr {
    if (timer.state !== 'armed') {
      return this.statusLabelResource(timer.state);
    }
    const remSec = Math.max(0, Math.round((timer.fire_at_ms - Date.now()) / 1000));
    if (remSec < 60) {
      return $r('app.string.automations_timer_secs_left', remSec);
    }
    const mins = Math.floor(remSec / 60);
    const secs = remSec % 60;
    return secs > 0
      ? $r('app.string.automations_timer_mins_secs_left', mins, secs)
      : $r('app.string.automations_timer_mins_left', mins);
  }

  private confirmDeleteSchedule(sched: ScheduleSpecDto): void {
    const hostId = this.tab.hostId;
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
          void this.refresh();
        }
      }
    });
  }

  @Computed
  get armedTimers(): ConditionalTimerRecordDto[] {
    return this.data.timers.filter((t: ConditionalTimerRecordDto): boolean => t.state === 'armed');
  }

  @Builder
  private renderEmpty(title: ResourceStr, subtitle: ResourceStr) {
    Column({ space: OrbitTokens.SPACE_XS }) {
      Text(title)
        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
      Text(subtitle)
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding(OrbitTokens.SPACE_LG)
    .backgroundColor(this.store.palette.listCard)
    .borderRadius(OrbitTokens.RADIUS_MD)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private renderSchedulesSection() {
    List({ space: OrbitTokens.SPACE_SM }) {
      ListItem() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_schedules_count', this.data.schedules.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Blank()
          Button(this.showScheduleForm ? $r('app.string.action_close') : $r('app.string.automations_new_schedule'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(
                this.showScheduleForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showScheduleForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.showScheduleForm = !this.showScheduleForm;
            })
        }
        .width('100%')
      }

      if (this.showScheduleForm) {
        ListItem() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextInput({ placeholder: $r('app.string.automations_ph_schedule_name'), text: this.draftSchedName })
              .attributeModifier(
                orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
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

            TextInput({ placeholder: $r('app.string.automations_ph_cron'), text: this.draftSchedCron })
              .attributeModifier(
                orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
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

            Scroll() {
              Row({ space: OrbitTokens.SPACE_XS }) {
                ForEach(
                  SCOPED_CRON_PRESETS,
                  (preset: string) => {
                    Button(preset, { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(
                          this.draftSchedCron === preset
                            ? this.store.palette.accentPrimary
                            : this.store.palette.fgSecondary,
                          this.store.palette.subtleSurface
                        )
                      )
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10 })
                      .onClick(() => {
                        this.draftSchedCron = preset;
                        this.markFormEdited('schedule');
                      })
                  },
                  (preset: string): string => `sc_pre_${preset}`
                )
              }
            }
            .align(Alignment.Start)
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')

            TextArea({ placeholder: $r('app.string.automations_ph_trigger_prompt'), text: this.draftSchedPrompt })
              .fontSize(OrbitTokens.FONT_META)
              .fontColor(this.store.palette.fgPrimary)
              .placeholderColor(this.store.palette.fgMuted)
              .backgroundColor(this.store.palette.recessed)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .constraintSize({ minHeight: 56, maxHeight: 110 })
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

            Row() {
              Text($r('app.string.automations_run_in_worktree'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.draftSchedWorktree })
                .onChange((on: boolean) => {
                  this.draftSchedWorktree = on;
                  this.markFormEdited('schedule');
                })
            }
            .width('100%')

            Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .width('100%')
              .height(OrbitTokens.HIT_COMPACT)
              .enabled(!this.submittingSchedule)
              .onClick(() => {
                this.submitScheduleCreate();
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }
      }

      if (this.data.schedules.length === 0) {
        ListItem() {
          this.renderEmpty(
            $r('app.string.automations_empty_schedules_title'),
            $r('app.string.automations_empty_schedules_sub')
          )
        }
      } else {
        ForEach(
          this.data.schedules,
          (sched: ScheduleSpecDto) => {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(sched.name)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(sched.cron_expr)
                    .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(OrbitTokens.RADIUS_SM)
                    .backgroundColor(this.store.palette.subtleSurface)
                }
                .width('100%')

                Text(sched.prompt)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')

                Row({ space: 4 }) {
                  Text(this.statusLabelResource(sched.status))
                    .attributeModifier(orbitTextMeta(this.statusColor(sched.status), FontWeight.Medium))
                  Text($r('app.string.automations_schedule_runs_suffix', sched.run_count))
                    .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                }
                .width('100%')

                Row({ space: OrbitTokens.SPACE_XS }) {
                  if (sched.status === 'paused') {
                    Button($r('app.string.automations_action_resume'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.subtleSurface))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10 })
                      .onClick(() => {
                        this.store.resumeScopedSchedule(this.tab.hostId, sched.schedule_id);
                        void this.refresh();
                      })
                  } else if (sched.status === 'active') {
                    Button($r('app.string.automations_action_pause'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10 })
                      .onClick(() => {
                        this.store.pauseScopedSchedule(this.tab.hostId, sched.schedule_id);
                        void this.refresh();
                      })
                  }

                  Button($r('app.string.automations_action_run'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: 10, right: 10 })
                    .onClick(() => {
                      this.store.runScopedScheduleOnce(this.tab.hostId, sched.schedule_id);
                    })

                  Button($r('app.string.automations_action_runs'), { type: ButtonType.Capsule, stateEffect: true })
                    .attributeModifier(orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface))
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                    .padding({ left: 10, right: 10 })
                    .onClick(() => {
                      OrbitTheme.animateDisclosure(
                        this.getUIContext(),
                        this.store.shellStore.reducedMotion,
                        () => {
                          if (this.expandedScheduleRunsId === sched.schedule_id) {
                            this.expandedScheduleRunsId = '';
                            this.expandedScheduleRuns = [];
                          } else {
                            this.expandedScheduleRunsId = sched.schedule_id;
                            this.expandedScheduleRuns = this.store.loadScopedScheduleRuns(this.tab.hostId, sched.schedule_id);
                          }
                        }
                      );
                    })

                  Blank()

                  Button({ type: ButtonType.Circle, stateEffect: true }) {
                    OrbitIcon({
                      icon: $r('app.media.ic_lucide_trash_2'),
                      iconSize: 15,
                      iconColor: this.store.palette.statusDanger
                    })
                  }
                  .width(OrbitTokens.HIT_COMPACT)
                  .height(OrbitTokens.HIT_COMPACT)
                  .padding(0)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.action_delete'))
                  .onClick(() => {
                    this.confirmDeleteSchedule(sched);
                  })
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

                if (this.expandedScheduleRunsId === sched.schedule_id) {
                  Column({ space: 4 }) {
                    if (this.expandedScheduleRuns.length === 0) {
                      Text($r('app.string.automations_no_run_history'))
                        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                    } else {
                      ForEach(
                        this.expandedScheduleRuns,
                        (runRec: ScheduleRunRecordDto) => {
                          Row({ space: OrbitTokens.SPACE_XS }) {
                            Text(this.statusLabelResource(runRec.status))
                              .attributeModifier(orbitTextMeta(this.statusColor(runRec.status), FontWeight.Medium))
                            Text(runRec.summary ?? runRec.error ?? runRec.started_at)
                              .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                          }
                          .width('100%')
                        },
                        (runRec: ScheduleRunRecordDto): string => `sc_run_${runRec.run_id}_${runRec.status}`
                      )
                    }
                  }
                  .width('100%')
                  .padding(OrbitTokens.SPACE_SM)
                  .backgroundColor(this.store.palette.recessed)
                  .borderRadius(OrbitTokens.RADIUS_SM)
                  .transition(OrbitTheme.disclosureTransition(this.store.shellStore.reducedMotion))
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              .alignItems(HorizontalAlign.Start)
            }
          },
          (sched: ScheduleSpecDto): string => `sa_sc_${sched.schedule_id}_${sched.status}_${sched.run_count}`
        )
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp) })
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }

  @Builder
  private renderTimersSection() {
    List({ space: OrbitTokens.SPACE_SM }) {
      ListItem() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_timers_count', this.armedTimers.length, this.data.timers.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Blank()
          Button(this.showTimerForm ? $r('app.string.action_close') : $r('app.string.automations_new_timer'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(
                this.showTimerForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showTimerForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.showTimerForm = !this.showTimerForm;
            })
        }
        .width('100%')
      }

      if (this.showTimerForm) {
        ListItem() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            Row({ space: OrbitTokens.SPACE_XS }) {
              TextInput({ placeholder: $r('app.string.automations_ph_seconds'), text: this.draftTimerSecs })
                .type(InputType.Number)
                .attributeModifier(
                  orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
                )
                .height(OrbitTokens.HIT_COMPACT)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .width(100)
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
              Button(
                this.draftTimerCond === 'never'
                  ? $r('app.string.automations_timer_unconditional')
                  : $r('app.string.automations_timer_cancel_on_reply'),
                {
                  type: ButtonType.Capsule,
                  stateEffect: true
                }
              )
                .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                .height(OrbitTokens.HIT_COMPACT)
                .layoutWeight(1)
                .onClick(() => {
                  this.draftTimerCond = this.draftTimerCond === 'never' ? 'any_message' : 'never';
                  this.markFormEdited('timer');
                })
            }
            .width('100%')

            TextArea({ placeholder: $r('app.string.automations_ph_timer_prompt'), text: this.draftTimerPrompt })
              .fontSize(OrbitTokens.FONT_META)
              .fontColor(this.store.palette.fgPrimary)
              .placeholderColor(this.store.palette.fgMuted)
              .backgroundColor(this.store.palette.recessed)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .constraintSize({ minHeight: 54, maxHeight: 100 })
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

            Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .width('100%')
              .height(OrbitTokens.HIT_COMPACT)
              .enabled(!this.submittingTimer)
              .onClick(() => {
                void this.submitTimerCreate();
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }
      }

      if (this.data.timers.length === 0) {
        ListItem() {
          this.renderEmpty(
            $r('app.string.automations_empty_timers_title'),
            $r('app.string.automations_empty_timers_sub')
          )
        }
      } else {
        ForEach(
          this.data.timers,
          (timer: ConditionalTimerRecordDto) => {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(formatTimerConditionLabel(timer.condition))
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(this.formatRemainingTimer(timer))
                    .attributeModifier(orbitTextMono(this.statusColor(timer.state), FontWeight.Medium))
                }
                .width('100%')

                Text(timer.prompt)
                  .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')

                if (timer.state === 'armed') {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Blank()
                    Button($r('app.string.automations_action_fire_now'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.fireScopedConditionalTimerNow(this.tab.hostId, timer.timer_id).then(() => {
                          void this.refresh();
                        });
                      })
                    Button($r('app.string.action_cancel'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.cancelScopedConditionalTimer(this.tab.hostId, timer.timer_id).then(() => {
                          void this.refresh();
                        });
                      })
                  }
                  .width('100%')
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              .alignItems(HorizontalAlign.Start)
            }
          },
          (timer: ConditionalTimerRecordDto): string => `sa_tm_${timer.timer_id}_${timer.state}`
        )
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp) })
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }

  @Builder
  private renderGoalsSection() {
    List({ space: OrbitTokens.SPACE_SM }) {
      ListItem() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_goals_count', this.data.goals.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Blank()
          Button(this.showGoalForm ? $r('app.string.action_close') : $r('app.string.automations_new_goal'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(
                this.showGoalForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showGoalForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.showGoalForm = !this.showGoalForm;
            })
        }
        .width('100%')
      }

      if (this.showGoalForm) {
        ListItem() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextArea({ placeholder: $r('app.string.automations_ph_goal_objective'), text: this.draftGoalObjective })
              .fontSize(OrbitTokens.FONT_META)
              .fontColor(this.store.palette.fgPrimary)
              .placeholderColor(this.store.palette.fgMuted)
              .backgroundColor(this.store.palette.recessed)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .constraintSize({ minHeight: 54, maxHeight: 100 })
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

            Row({ space: OrbitTokens.SPACE_XS }) {
              TextInput({ placeholder: $r('app.string.automations_ph_verify_cmd'), text: this.draftGoalVerifyCmd })
                .attributeModifier(
                  orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
                )
                .height(OrbitTokens.HIT_COMPACT)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .layoutWeight(1)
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
              TextInput({ placeholder: $r('app.string.automations_ph_max'), text: this.draftGoalMaxIter })
                .type(InputType.Number)
                .attributeModifier(
                  orbitInputMono(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
                )
                .height(OrbitTokens.HIT_COMPACT)
                .borderRadius(OrbitTokens.RADIUS_MD)
                .width(64)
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

            Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .width('100%')
              .height(OrbitTokens.HIT_COMPACT)
              .enabled(!this.submittingGoal)
              .onClick(() => {
                void this.submitGoalCreate();
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }
      }

      if (this.data.goals.length === 0) {
        ListItem() {
          this.renderEmpty(
            $r('app.string.automations_empty_goals_title'),
            $r('app.string.automations_empty_goals_sub')
          )
        }
      } else {
        ForEach(
          this.data.goals,
          (goal: GoalRunRecordDto) => {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(goal.objective)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(this.statusLabelResource(goal.status))
                    .attributeModifier(orbitTextMeta(this.statusColor(goal.status), FontWeight.Medium))
                    .flexShrink(0)
                }
                .width('100%')

                Text($r('app.string.automations_goal_iteration', goal.current_iteration, goal.max_iterations))
                  .attributeModifier(orbitTextMono(this.store.palette.fgMuted))

                if (goal.criteria.length > 0) {
                  Column({ space: 3 }) {
                    ForEach(
                      goal.criteria,
                      (crit: GoalCriterionDto) => {
                        Row({ space: 6 }) {
                          OrbitIcon({
                            icon: crit.passed
                              ? $r('app.media.ic_lucide_circle_check')
                              : $r('app.media.ic_lucide_circle'),
                            iconSize: 12,
                            iconColor: crit.passed
                              ? this.store.palette.statusDirect
                              : this.store.palette.fgMuted
                          })
                          Text(crit.label)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)
                        }
                        .width('100%')
                      },
                      (crit: GoalCriterionDto): string => `sc_cr_${goal.goal_id}_${crit.id}_${crit.passed ? 1 : 0}`
                    )
                  }
                  .width('100%')
                }

                if (goal.status === 'running' || goal.status === 'verifying' || goal.status === 'paused') {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    Blank()
                    if (goal.status === 'running') {
                      Button($r('app.string.automations_verify_now'), { type: ButtonType.Capsule, stateEffect: true })
                        .attributeModifier(orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft))
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({ left: 10, right: 10 })
                        .onClick(() => {
                          this.store.controlScopedGoalRun(this.tab.hostId, goal.goal_id, 'verify_now').then(() => {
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
                      .attributeModifier(orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10 })
                      .onClick(() => {
                        this.store.controlScopedGoalRun(
                          this.tab.hostId,
                          goal.goal_id,
                          goal.status === 'paused' ? 'resume' : 'pause'
                        ).then(() => {
                          void this.refresh();
                        });
                      })
                    Button($r('app.string.automations_action_stop'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 10, right: 10 })
                      .onClick(() => {
                        this.store.controlScopedGoalRun(this.tab.hostId, goal.goal_id, 'cancel').then(() => {
                          void this.refresh();
                        });
                      })
                  }
                  .width('100%')
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              .alignItems(HorizontalAlign.Start)
            }
          },
          (goal: GoalRunRecordDto): string => `sa_gl_${goal.goal_id}_${goal.status}_${goal.current_iteration}`
        )
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp) })
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }

  @Builder
  private renderMonitorsSection() {
    List({ space: OrbitTokens.SPACE_SM }) {
      ListItem() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_monitors_count', this.data.monitors.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Blank()
          Button(this.showMonitorForm ? $r('app.string.action_close') : $r('app.string.automations_new_monitor'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(
                this.showMonitorForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showMonitorForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.showMonitorForm = !this.showMonitorForm;
            })
        }
        .width('100%')
      }

      if (this.showMonitorForm) {
        ListItem() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextInput({ placeholder: $r('app.string.automations_ph_monitor_name'), text: this.draftMonitorName })
              .attributeModifier(
                orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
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

            Row({ space: OrbitTokens.SPACE_XS }) {
              Button($r('app.string.automations_monitor_kind_cmd'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.draftMonitorKind === 'command_stream' ? this.store.palette.onAccent : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'command_stream' ? this.store.palette.accentPrimaryFill : this.store.palette.subtleSurface
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .layoutWeight(1)
                .onClick(() => {
                  this.draftMonitorKind = 'command_stream';
                  this.markFormEdited('monitor');
                })
              Button($r('app.string.automations_monitor_kind_log'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.draftMonitorKind === 'log_file_tail' ? this.store.palette.onAccent : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'log_file_tail' ? this.store.palette.accentPrimaryFill : this.store.palette.subtleSurface
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .layoutWeight(1)
                .onClick(() => {
                  this.draftMonitorKind = 'log_file_tail';
                  this.markFormEdited('monitor');
                })
              Button('HTTP', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(
                    this.draftMonitorKind === 'http_health' ? this.store.palette.onAccent : this.store.palette.fgSecondary,
                    this.draftMonitorKind === 'http_health' ? this.store.palette.accentPrimaryFill : this.store.palette.subtleSurface
                  )
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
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

            Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .width('100%')
              .height(OrbitTokens.HIT_COMPACT)
              .enabled(!this.submittingMonitor)
              .onClick(() => {
                void this.submitMonitorCreate();
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }
      }

      if (this.data.monitors.length === 0) {
        ListItem() {
          this.renderEmpty(
            $r('app.string.automations_empty_monitors_title'),
            $r('app.string.automations_empty_monitors_sub')
          )
        }
      } else {
        ForEach(
          this.data.monitors,
          (mon: MonitorWatchRecordDto) => {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(mon.name)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Row({ space: 4 }) {
                    Text(this.statusLabelResource(mon.status))
                      .attributeModifier(orbitTextMeta(this.statusColor(mon.status), FontWeight.Medium))
                    Text(`· ${mon.match_count}`)
                      .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                  }
                  .flexShrink(0)
                }
                .width('100%')

                if (mon.last_event_preview !== undefined && mon.last_event_preview !== null && mon.last_event_preview.length > 0) {
                  Text(mon.last_event_preview)
                    .attributeModifier(orbitTextMono(this.store.palette.fgMuted))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }

                if (mon.status === 'active' || mon.status === 'triggered' || mon.status === 'paused') {
                  Row() {
                    Blank()
                    Button($r('app.string.automations_action_stop'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.stopScopedMonitorWatch(this.tab.hostId, mon.monitor_id).then(() => {
                          void this.refresh();
                        });
                      })
                  }
                  .width('100%')
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              .alignItems(HorizontalAlign.Start)
            }
          },
          (mon: MonitorWatchRecordDto): string => `sa_mon_${mon.monitor_id}_${mon.status}_${mon.match_count}`
        )
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp) })
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }

  @Builder
  private renderWorkflowsSection() {
    List({ space: OrbitTokens.SPACE_SM }) {
      ListItem() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.automations_workflows_count', this.data.workflows.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          Blank()
          Button(this.showWorkflowForm ? $r('app.string.action_close') : $r('app.string.automations_new_workflow'), {
            type: ButtonType.Capsule,
            stateEffect: true
          })
            .attributeModifier(
              orbitButtonMeta(
                this.showWorkflowForm ? this.store.palette.fgPrimary : this.store.palette.onAccent,
                this.showWorkflowForm ? this.store.palette.subtleSurface : this.store.palette.accentPrimaryFill
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.showWorkflowForm = !this.showWorkflowForm;
            })
        }
        .width('100%')
      }

      if (this.showWorkflowForm) {
        ListItem() {
          Column({ space: OrbitTokens.SPACE_XS }) {
            TextInput({ placeholder: $r('app.string.automations_ph_workflow_name'), text: this.draftWorkflowName })
              .attributeModifier(
                orbitInputSubhead(this.store.palette.fgPrimary, this.store.palette.fgMuted, this.store.palette.recessed)
              )
              .height(OrbitTokens.HIT_COMPACT)
              .borderRadius(OrbitTokens.RADIUS_MD)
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

            TextArea({ placeholder: $r('app.string.automations_ph_workflow_steps'), text: this.draftWorkflowPrompt })
              .fontSize(OrbitTokens.FONT_META)
              .fontColor(this.store.palette.fgPrimary)
              .placeholderColor(this.store.palette.fgMuted)
              .backgroundColor(this.store.palette.recessed)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .constraintSize({ minHeight: 54, maxHeight: 100 })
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

            Button($r('app.string.action_create'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill))
              .width('100%')
              .height(OrbitTokens.HIT_COMPACT)
              .enabled(!this.submittingWorkflow)
              .onClick(() => {
                void this.submitWorkflowCreate();
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_MD)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
        }
      }

      if (this.data.workflows.length === 0) {
        ListItem() {
          this.renderEmpty(
            $r('app.string.automations_empty_workflows_title'),
            $r('app.string.automations_empty_workflows_sub')
          )
        }
      } else {
        ForEach(
          this.data.workflows,
          (run: WorkflowRunRecordDto) => {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_XS }) {
                Row({ space: OrbitTokens.SPACE_XS }) {
                  Text(run.name)
                    .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(formatWorkflowKindLabel(run.kind))
                    .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary))
                    .flexShrink(0)
                  Text(this.statusLabelResource(run.status))
                    .attributeModifier(orbitTextMeta(this.statusColor(run.status), FontWeight.Medium))
                    .flexShrink(0)
                }
                .width('100%')

                if (run.steps.length > 0) {
                  Column({ space: 4 }) {
                    ForEach(
                      run.steps,
                      (step: WorkflowStepRecordDto) => {
                        Row({ space: OrbitTokens.SPACE_XS }) {
                          Row()
                            .width(6)
                            .height(6)
                            .borderRadius(3)
                            .backgroundColor(this.statusColor(step.status))
                          Text(step.name)
                            .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary))
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .layoutWeight(1)
                          Text(formatProviderLabel(step.provider))
                            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                            .flexShrink(0)
                        }
                        .width('100%')
                      },
                      (step: WorkflowStepRecordDto): string => `sa_wfs_${run.run_id}_${step.step_id}_${step.status}`
                    )
                  }
                  .width('100%')
                }

                if (run.status === 'running' || run.status === 'pending') {
                  Row() {
                    Blank()
                    Button($r('app.string.automations_action_cancel_run'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(orbitButtonMeta(this.store.palette.statusDanger, this.store.palette.statusDangerSoft))
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                      .padding({ left: 12, right: 12 })
                      .onClick(() => {
                        this.store.cancelScopedWorkflowRun(this.tab.hostId, run.run_id).then(() => {
                          void this.refresh();
                        });
                      })
                  }
                  .width('100%')
                }
              }
              .width('100%')
              .padding(OrbitTokens.SPACE_MD)
              .borderRadius(OrbitTokens.RADIUS_MD)
              .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
              .alignItems(HorizontalAlign.Start)
            }
          },
          (run: WorkflowRunRecordDto): string => `sa_wf_${run.run_id}_${run.status}_${run.updated_at_ms}`
        )
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, bottom: Math.max(OrbitTokens.SPACE_MD, this.store.safeBottomVp) })
    .edgeEffect(EdgeEffect.None)
    .nestedScroll(ORBIT_SHEET_NESTED_SCROLL)
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text($r('app.string.automations_title'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
          Text(
            $r(
              'app.string.automations_summary_counts',
              this.data.schedules.length,
              this.data.timers.length,
              this.data.goals.length,
              this.data.monitors.length,
              this.data.workflows.length
            )
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.loading) {
          OrbitSpinner({
            spinnerSize: 14,
            tone: 'secondary'
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_refresh_cw'),
            iconSize: 15,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.automations_refresh_a11y'))
        .onClick(() => {
          void this.refresh();
        })
      }
      .width('100%')
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_SM })
      .alignItems(VerticalAlign.Center)

      Stack({ alignContent: Alignment.End }) {
        Scroll() {
          Row({ space: OrbitTokens.SPACE_XS }) {
            ForEach(
              SCOPED_AUTOMATION_TABS,
              (tSpec: ScopedAutomationTabSpec) => {
                Button(tSpec.label, { type: ButtonType.Capsule, stateEffect: true })
                  .attributeModifier(
                    orbitButtonMeta(
                      this.activeTabIndex === tSpec.idx
                        ? this.store.palette.onAccent
                        : this.store.palette.fgSecondary,
                      this.activeTabIndex === tSpec.idx
                        ? this.store.palette.accentPrimaryFill
                        : this.store.palette.listCard
                    )
                  )
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({ left: 12, right: 12 })
                  .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                  .onClick(() => {
                    this.activeTabIndex = tSpec.idx;
                    this.store.triggerHapticPreset('selection');
                  })
              },
              (tSpec: ScopedAutomationTabSpec): string => `sa_tab_${tSpec.idx}`
            )
          }
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XL })
        }
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        Row()
          .width(24)
          .height(OrbitTokens.HIT_COMPACT)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            angle: 90,
            colors: [
              [$r('app.color.orbit_surface_base_transparent'), 0.0],
              [this.store.palette.canvas, 1.0]
            ]
          })
      }
      .width('100%')

      if (this.activeTabIndex === 0) {
        this.renderSchedulesSection()
      } else if (this.activeTabIndex === 1) {
        this.renderTimersSection()
      } else if (this.activeTabIndex === 2) {
        this.renderGoalsSection()
      } else if (this.activeTabIndex === 3) {
        this.renderMonitorsSection()
      } else {
        this.renderWorkflowsSection()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}
