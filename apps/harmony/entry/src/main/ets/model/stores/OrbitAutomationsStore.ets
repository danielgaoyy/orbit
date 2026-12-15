/**
 * Scoped Automations (Schedules, Conditional Timers, Goal Runs, Monitors, DAG Workflows)
 * and store-backed submission lock coordinator.
 *
 * Extracted from `OrbitHarmonyStore.ets`.
 */

import { OrbitCoreBridge } from '../OrbitCoreBridge';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import { orbitLogWarn } from '../OrbitLogger';
import {
  CancelWorkflowRunRequestDto,
  ConditionalTimerRecordDto,
  ControlGoalRunRequestDto,
  CreateSchedulePayloadDto,
  DagStepSpecDto,
  GoalRunRecordDto,
  HostDetailDto,
  MonitorWatchRecordDto,
  nonBlankPath,
  ScheduleRunRecordDto,
  StartDagWorkflowRequestDto,
  StartGoalRunRequestDto,
  StartMonitorWatchRequestDto,
  StopMonitorWatchRequestDto,
  TimerConditionDto,
  WorkflowRunRecordDto
} from '../OrbitTypes';
import { encodeSidePanelKeyTuple } from './OrbitSidePanelStore';
import { isScopeKeyForHost } from './OrbitStoreCacheEviction';
import { OrbitScopedAutomationsData } from './OrbitStoreContracts';

export interface OrbitAutomationsHost {
  getBridge(): OrbitCoreBridge | null;
  getScopedHostDetail(hostId: string): HostDetailDto | null;
  ensureScopedHostDetailAsync(hostId: string): void;
  reloadHostAsync(hostId: string, force?: boolean): void;
  resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null];
  resolveInheritedNonPlanMode(): string;
  showToast(message: string, isError: boolean): void;
  showToastResource(res: Resource, isError: boolean, detail?: string): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
  onAutomationSubmitRevisionBumped(rev: number): void;
}

@ObservedV2
export class OrbitAutomationsStore {
  @Trace public automationSubmitRevision: number = 0;

  public readonly inFlightAutomationOps: Set<string> = new Set<string>();
  private readonly automationSubmitTokenByKey: Map<string, number> = new Map<string, number>();
  private automationSubmitSeq: number = 0;
  private readonly host: OrbitAutomationsHost;

  constructor(host: OrbitAutomationsHost) {
    this.host = host;
  }

  public evictHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const opPrefix = `${cleanHost}::`;
    const opsToDelete: string[] = [];
    this.inFlightAutomationOps.forEach((opKey: string): void => {
      if (opKey.startsWith(opPrefix)) {
        opsToDelete.push(opKey);
      }
    });
    for (let i = 0; i < opsToDelete.length; i += 1) {
      this.inFlightAutomationOps.delete(opsToDelete[i]);
    }
    const tokensToDelete: string[] = [];
    this.automationSubmitTokenByKey.forEach((_token: number, lockKey: string): void => {
      if (isScopeKeyForHost(lockKey, cleanHost)) {
        tokensToDelete.push(lockKey);
      }
    });
    if (tokensToDelete.length > 0) {
      for (let i = 0; i < tokensToDelete.length; i += 1) {
        this.automationSubmitTokenByKey.delete(tokensToDelete[i]);
      }
      this.automationSubmitRevision += 1; this.host.onAutomationSubmitRevisionBumped(this.automationSubmitRevision);
    }
  }

  public async settleAutomationJson(promise: Promise<string>, label: string): Promise<string | null> {
    try {
      return await promise;
    } catch (err) {
      orbitLogWarn('OrbitStore', `${label} failed`, err as Object);
      return null;
    }
  }

  public async loadScopedAutomations(
    hostId: string,
    refreshHostDetail: boolean = false
  ): Promise<OrbitScopedAutomationsData> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const empty: OrbitScopedAutomationsData = {
      schedules: [],
      timers: [],
      goals: [],
      monitors: [],
      workflows: []
    };
    if (bridge === null || cleanHost.length === 0) {
      return empty;
    }
    try {
      const existingDetail = this.host.getScopedHostDetail(cleanHost);
      if (refreshHostDetail) {
        try {
          bridge.refreshHost(cleanHost);
        } catch (err) {
          orbitLogWarn('OrbitStore', 'loadScopedAutomations refreshHost failed', err as Object);
        }
        this.host.reloadHostAsync(cleanHost, false);
      } else if (existingDetail === null) {
        this.host.ensureScopedHostDetailAsync(cleanHost);
      }
      const settled: (string | null)[] = await Promise.all<string | null>([
        this.settleAutomationJson(
          bridge.listConditionalTimersJson(cleanHost, null, true),
          'scoped.listConditionalTimersJson'
        ),
        this.settleAutomationJson(
          bridge.listGoalRunsJson(cleanHost, null),
          'scoped.listGoalRunsJson'
        ),
        this.settleAutomationJson(
          bridge.listMonitorWatchesJson(cleanHost, null),
          'scoped.listMonitorWatchesJson'
        ),
        this.settleAutomationJson(
          bridge.listWorkflowRunsJson(cleanHost, true),
          'scoped.listWorkflowRunsJson'
        )
      ]);
      const detail = this.host.getScopedHostDetail(cleanHost) ?? existingDetail;
      return {
        schedules: detail !== null && detail.schedules !== undefined ? detail.schedules : [],
        timers: settled[0] !== null
          ? (JSON.parse(settled[0]) as ConditionalTimerRecordDto[])
          : (detail !== null && detail.conditional_timers !== undefined ? detail.conditional_timers : []),
        goals: settled[1] !== null
          ? (JSON.parse(settled[1]) as GoalRunRecordDto[])
          : (detail !== null && detail.goal_runs !== undefined ? detail.goal_runs : []),
        monitors: settled[2] !== null
          ? (JSON.parse(settled[2]) as MonitorWatchRecordDto[])
          : (detail !== null && detail.monitor_watches !== undefined ? detail.monitor_watches : []),
        workflows: settled[3] !== null
          ? (JSON.parse(settled[3]) as WorkflowRunRecordDto[])
          : (detail !== null && detail.workflow_runs !== undefined ? detail.workflow_runs : [])
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedAutomations failed', err as Object);
      return empty;
    }
  }

  public async createScopedSchedule(
    hostId: string,
    cwd: string,
    name: string,
    cronExpr: string,
    prompt: string,
    useWorktree: boolean
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanName = name.trim();
    const cleanCron = cronExpr.trim();
    const cleanPrompt = prompt.trim();
    if (bridge === null || cleanHost.length === 0 || cleanName.length === 0 || cleanCron.length === 0 || cleanPrompt.length === 0) {
      this.host.showToastResource($r('app.string.automations_toast_schedule_required'), true);
      return false;
    }
    const modelSnap = this.host.resolveModelSnapshotForScope(cleanHost, null);
    const payload: CreateSchedulePayloadDto = {
      host_id: cleanHost,
      name: cleanName,
      cron_expr: cleanCron,
      prompt: cleanPrompt,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: modelSnap[0],
      model: modelSnap[1],
      effort: null,
      mode: this.host.resolveInheritedNonPlanMode(),
      worktree: useWorktree,
      archive_on_finish: true,
      max_runs: null
    };
    try {
      await bridge.createScheduleConfirmedJson(JSON.stringify(payload));
      bridge.refreshHost(cleanHost);
      this.host.reloadHostAsync(cleanHost);
      this.host.showToastResource($r('app.string.automations_toast_schedule_created', cleanName), false);
      this.host.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createScopedSchedule failed', err as Object);
      this.host.showToast((err as Error).message || 'Failed to create schedule', true);
      return false;
    }
  }

  public pauseScopedSchedule(hostId: string, scheduleId: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      bridge.pauseSchedule(cleanHost, scheduleId);
      this.host.reloadHostAsync(cleanHost);
      this.host.showToastResource($r('app.string.automations_toast_schedule_paused'), false);
      this.host.triggerHapticPreset('selection');
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to pause schedule', true);
    }
  }

  public resumeScopedSchedule(hostId: string, scheduleId: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      bridge.resumeSchedule(cleanHost, scheduleId);
      this.host.reloadHostAsync(cleanHost);
      this.host.showToastResource($r('app.string.automations_toast_schedule_resumed'), false);
      this.host.triggerHapticPreset('selection');
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to resume schedule', true);
    }
  }

  public runScopedScheduleOnce(hostId: string, scheduleId: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      bridge.runScheduleOnce(cleanHost, scheduleId);
      this.host.showToastResource($r('app.string.automations_toast_schedule_triggered'), false);
      this.host.triggerHapticPreset('action');
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to trigger schedule', true);
    }
  }

  public deleteScopedSchedule(hostId: string, scheduleId: string): void {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      bridge.deleteSchedule(cleanHost, scheduleId);
      this.host.reloadHostAsync(cleanHost);
      this.host.showToastResource($r('app.string.automations_toast_schedule_deleted'), false);
      this.host.triggerHapticPreset('warning');
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to delete schedule', true);
    }
  }

  public loadScopedScheduleRuns(
    hostId: string,
    scheduleId: string,
    fetchRemote: boolean = true
  ): ScheduleRunRecordDto[] {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return [];
    }
    try {
      if (fetchRemote) {
        bridge.fetchScheduleRuns(cleanHost, scheduleId, 10);
      }
      const raw = bridge.scheduleRunsJson(cleanHost, scheduleId);
      return JSON.parse(raw) as ScheduleRunRecordDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedScheduleRuns failed', err as Object);
      return [];
    }
  }

  public async createScopedConditionalTimer(
    hostId: string,
    agentId: string | null,
    durationSeconds: number,
    prompt: string,
    conditionKind: string
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanPrompt = prompt.trim();
    if (bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanPrompt.length === 0) {
      this.host.showToastResource($r('app.string.automations_toast_timer_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_timer::${cleanAgent}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const condObj: TimerConditionDto = { kind: conditionKind };
      await bridge.createTimerJson(
        cleanHost,
        cleanAgent,
        Math.max(10, Math.round(durationSeconds)),
        cleanPrompt,
        JSON.stringify(condObj)
      );
      this.host.showToastResource($r('app.string.automations_toast_timer_armed'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to arm timer', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async cancelScopedConditionalTimer(hostId: string, timerId: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || timerId.length === 0) {
      return false;
    }
    try {
      await bridge.cancelConditionalTimerJson(cleanHost, timerId);
      this.host.showToastResource($r('app.string.automations_toast_timer_canceled'), false);
      this.host.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to cancel timer', true);
      return false;
    }
  }

  public async fireScopedConditionalTimerNow(hostId: string, timerId: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || timerId.length === 0) {
      return false;
    }
    try {
      await bridge.fireConditionalTimerNowJson(cleanHost, timerId);
      this.host.showToastResource($r('app.string.automations_toast_timer_fired'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to fire timer', true);
      return false;
    }
  }

  public async startScopedGoalRun(
    hostId: string,
    agentId: string | null,
    objective: string,
    verifyCmd: string | null,
    maxIterations: number
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanObj = objective.trim();
    if (bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanObj.length === 0) {
      this.host.showToastResource($r('app.string.automations_toast_goal_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_goal::${cleanAgent}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: StartGoalRunRequestDto = {
        host_id: cleanHost,
        agent_id: cleanAgent,
        objective: cleanObj,
        criteria: [],
        verify_command: verifyCmd !== null && verifyCmd.trim().length > 0 ? verifyCmd.trim() : null,
        max_iterations: Math.max(1, maxIterations),
        max_duration_secs: 7200
      };
      await bridge.startGoalJson(JSON.stringify(req));
      this.host.showToastResource($r('app.string.automations_toast_goal_started'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to start goal', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async controlScopedGoalRun(hostId: string, goalId: string, action: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || goalId.length === 0) {
      return false;
    }
    const opKey = `${cleanHost}::scoped_goal_ctrl::${goalId}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: ControlGoalRunRequestDto = {
        host_id: cleanHost,
        goal_id: goalId,
        action: action
      };
      await bridge.controlGoalRunJson(JSON.stringify(req));
      const labelRes: Resource = action === 'pause'
        ? $r('app.string.automations_toast_goal_paused')
        : (action === 'resume'
          ? $r('app.string.automations_toast_goal_resumed')
          : (action === 'cancel'
            ? $r('app.string.automations_toast_goal_stopped')
            : $r('app.string.automations_toast_goal_verifying')));
      this.host.showToastResource(labelRes, false);
      this.host.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to update goal', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async createScopedMonitorWatch(
    hostId: string,
    agentId: string | null,
    name: string,
    kind: string,
    target: string,
    pattern: string | null
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanName = name.trim();
    const cleanTarget = kind === 'log_file_tail' ? nonBlankPath(target) : target.trim();
    if (kind === 'log_file_tail' && (pattern === null || pattern.trim().length === 0)) {
      this.host.showToastResource($r('app.string.automations_ph_log_regex'), true);
      return false;
    }
    if (
      bridge === null ||
      cleanHost.length === 0 ||
      cleanAgent.length === 0 ||
      cleanName.length === 0 ||
      cleanTarget.length === 0
    ) {
      this.host.showToastResource($r('app.string.automations_toast_monitor_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_monitor::${cleanAgent}::${cleanName}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: StartMonitorWatchRequestDto = {
        host_id: cleanHost,
        agent_id: cleanAgent,
        name: cleanName,
        kind: kind === 'http_health'
          ? { kind: 'http_health', url: cleanTarget }
          : (kind === 'log_file_tail'
            ? { kind: 'log_file_tail', path: cleanTarget, pattern: pattern }
            : { kind: 'command_stream', command: cleanTarget, pattern: pattern }),
        parse_command_line: kind === 'command_stream',
        expires_in_secs: 3600
      };
      await bridge.createMonitorJson(JSON.stringify(req));
      this.host.showToastResource($r('app.string.automations_toast_monitor_started'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to start monitor', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async stopScopedMonitorWatch(hostId: string, monitorId: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || monitorId.length === 0) {
      return false;
    }
    try {
      const req: StopMonitorWatchRequestDto = {
        host_id: cleanHost,
        monitor_id: monitorId
      };
      await bridge.stopMonitorWatchJson(JSON.stringify(req));
      this.host.showToastResource($r('app.string.automations_toast_monitor_stopped'), false);
      this.host.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to stop monitor', true);
      return false;
    }
  }

  public async startScopedDagWorkflow(
    hostId: string,
    cwd: string,
    name: string,
    stepPrompt: string
  ): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    const cleanName = name.trim();
    const cleanPrompt = stepPrompt.trim();
    if (bridge === null || cleanHost.length === 0 || cleanName.length === 0 || cleanPrompt.length === 0) {
      this.host.showToastResource($r('app.string.automations_toast_workflow_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_workflow::${cleanName}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const modelSnap = this.host.resolveModelSnapshotForScope(cleanHost, null);
      const step: DagStepSpecDto = {
        step_id: 'step_1',
        name: cleanName,
        prompt_template: cleanPrompt,
        depends_on: []
      };
      const req: StartDagWorkflowRequestDto = {
        host_id: cleanHost,
        name: cleanName,
        cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
        steps: [step],
        default_provider: modelSnap[0],
        default_mode: this.host.resolveInheritedNonPlanMode(),
        max_concurrency: 2
      };
      await bridge.startWorkflowJson(JSON.stringify(req));
      this.host.showToastResource($r('app.string.automations_toast_workflow_started'), false);
      this.host.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to start workflow', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async cancelScopedWorkflowRun(hostId: string, runId: string): Promise<boolean> {
    const bridge = this.host.getBridge();
    const cleanHost = hostId.trim();
    if (bridge === null || cleanHost.length === 0 || runId.length === 0) {
      return false;
    }
    try {
      const req: CancelWorkflowRunRequestDto = {
        host_id: cleanHost,
        run_id: runId
      };
      await bridge.cancelWorkflowRunJson(JSON.stringify(req));
      this.host.showToastResource($r('app.string.automations_toast_workflow_canceled'), false);
      this.host.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.host.showToast((err as Error).message || 'Failed to cancel workflow', true);
      return false;
    }
  }

  // --- Store-backed Automations In-Flight Submission Locks ---

  public automationSubmitLockKey(
    scopeKey: string,
    tabId: string,
    hostId: string,
    agentId: string | null,
    cwd: string | null,
    formKind: string
  ): string {
    return encodeSidePanelKeyTuple([
      'auto_submit',
      scopeKey.trim(),
      tabId.trim(),
      hostId.trim(),
      agentId !== null ? agentId.trim() : '',
      nonBlankPath(cwd),
      formKind.trim()
    ]);
  }

  public isAutomationFormSubmitting(lockKey: string): boolean {
    return lockKey.length > 0 && this.automationSubmitTokenByKey.has(lockKey);
  }

  public acquireAutomationSubmitToken(lockKey: string): number {
    if (lockKey.length === 0 || this.automationSubmitTokenByKey.has(lockKey)) {
      return 0;
    }
    this.automationSubmitSeq += 1;
    const token = this.automationSubmitSeq;
    this.automationSubmitTokenByKey.set(lockKey, token);
    this.automationSubmitRevision += 1; this.host.onAutomationSubmitRevisionBumped(this.automationSubmitRevision);
    return token;
  }

  public releaseAutomationSubmitToken(lockKey: string, token: number): boolean {
    if (lockKey.length === 0 || token <= 0) {
      return false;
    }
    if (this.automationSubmitTokenByKey.get(lockKey) !== token) {
      return false;
    }
    this.automationSubmitTokenByKey.delete(lockKey);
    this.automationSubmitRevision += 1; this.host.onAutomationSubmitRevisionBumped(this.automationSubmitRevision);
    return true;
  }
}
