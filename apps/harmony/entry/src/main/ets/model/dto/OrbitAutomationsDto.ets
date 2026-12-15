export interface ScheduleTargetDto {
  type: string; // 'new_agent' | 'existing_agent'
  cwd?: string;
  provider?: string;
  agent_id?: string;
}

export interface ScheduleSpecDto {
  schedule_id: string;
  kind: string; // 'cron' | 'heartbeat'
  name: string;
  cron_expr: string;
  timezone?: string | null;
  prompt: string;
  status: string; // 'active' | 'paused' | 'completed'
  target: ScheduleTargetDto;
  max_runs?: number | null;
  run_count: number;
  last_run_at?: string | null;
  next_run_at?: string | null;
  created_at: string;
  updated_at: string;
}

export interface ScheduleRunRecordDto {
  run_id: string;
  schedule_id: string;
  agent_id?: string | null;
  workspace_id?: string | null;
  status: string; // 'running' | 'succeeded' | 'failed' | 'skipped'
  summary?: string | null;
  error?: string | null;
  started_at: string;
  finished_at?: string | null;
}

export interface CreateSchedulePayloadDto {
  host_id: string;
  name: string;
  cron_expr: string;
  prompt: string;
  cwd: string;
  provider: string;
  model: string | null;
  effort: string | null;
  mode: string;
  worktree: boolean;
  archive_on_finish: boolean;
  max_runs: number | null;
}

export interface TimerConditionDto {
  kind: string; // 'never' | 'any_message' | 'sender' | 'all_subagents_settled' | 'file_changed'
  sender_id?: string;
  path?: string;
}

export interface ConditionalTimerRecordDto {
  timer_id: string;
  agent_id: string;
  workspace_id: string;
  prompt: string;
  duration_seconds: number;
  condition: TimerConditionDto;
  state: string; // 'armed' | 'fired' | 'canceled_early' | 'canceled_manual'
  created_at_ms: number;
  fire_at_ms: number;
  resolved_at_ms?: number | null;
  resolved_reason?: string | null;
}

export interface GoalCriterionDto {
  id: string;
  label: string;
  passed: boolean;
}

export interface GoalRunRecordDto {
  goal_id: string;
  agent_id: string;
  workspace_id: string;
  objective: string;
  criteria: GoalCriterionDto[];
  verify_command?: string | null;
  max_iterations: number;
  current_iteration: number;
  max_duration_secs: number;
  status: string; // 'running' | 'verifying' | 'paused' | 'succeeded' | 'failed' | 'canceled'
  last_verify_exit_code?: number | null;
  last_verify_output?: string | null;
  pause_reason?: string | null;
  paused_by_user?: boolean;
  active_duration_secs?: number;
  started_at_ms: number;
  updated_at_ms: number;
  finished_at_ms?: number | null;
}

export interface ControlGoalRunRequestDto {
  host_id: string;
  goal_id: string;
  action: string; // 'pause' | 'resume' | 'cancel' | 'verify_now'
}

export interface UpdateGoalRunRequestDto {
  host_id: string;
  goal_id: string;
  objective?: string | null;
  criteria?: string[] | null;
  verify_command?: string | null;
  max_iterations?: number | null;
  max_duration_secs?: number | null;
}

export interface MonitorKindDto {
  kind: string; // 'command_stream' | 'log_file_tail' | 'http_health'
  command?: string;
  path?: string;
  pattern?: string | null;
  url?: string;
}

export interface MonitorWatchRecordDto {
  monitor_id: string;
  agent_id: string;
  name: string;
  kind: MonitorKindDto;
  status: string; // 'active' | 'paused' | 'triggered' | 'stopped' | 'error'
  match_count: number;
  last_event_preview?: string | null;
  last_triggered_at_ms?: number | null;
  created_at_ms: number;
}

export interface StopMonitorWatchRequestDto {
  host_id: string;
  monitor_id: string;
}

export interface WorkflowStepRecordDto {
  run_id: string;
  step_id: string;
  name: string;
  status: string;
  agent_id?: string | null;
  provider: string;
  model?: string | null;
  output_preview?: string | null;
  diff_additions: number;
  diff_deletions: number;
  diff_files: number;
  verify_passed?: boolean | null;
  error?: string | null;
  is_winner: boolean;
}

export interface WorkflowRunRecordDto {
  run_id: string;
  name: string;
  kind: string; // 'batch_csv' | 'dag' | 'best_of_n'
  workspace_cwd: string;
  owner_agent_id?: string | null;
  status: string; // 'pending' | 'running' | 'succeeded' | 'partial_failure' | 'failed' | 'canceled'
  max_concurrency: number;
  verify_command?: string | null;
  winner_step_id?: string | null;
  steps: WorkflowStepRecordDto[];
  created_at_ms: number;
  updated_at_ms: number;
  finished_at_ms?: number | null;
}

export interface CancelWorkflowRunRequestDto {
  host_id: string;
  run_id: string;
}

export interface StartGoalRunRequestDto {
  host_id: string;
  agent_id: string;
  objective: string;
  criteria: string[];
  verify_command: string | null;
  max_iterations: number | null;
  max_duration_secs: number | null;
  replace_existing?: boolean;
  dispatch_initial_prompt?: boolean | null;
}

export interface StartMonitorWatchRequestDto {
  parse_command_line?: boolean;
  host_id: string;
  agent_id: string;
  name: string;
  kind: MonitorKindDto;
  expires_in_secs: number | null;
}

export interface DagStepSpecDto {
  step_id: string;
  name: string;
  prompt_template: string;
  depends_on: string[];
}

export interface StartDagWorkflowRequestDto {
  host_id: string;
  name: string;
  cwd: string;
  steps: DagStepSpecDto[];
  default_provider: string;
  default_mode: string;
  max_concurrency: number | null;
}
