import { RouterRecommendationDto } from './OrbitCommonDto';

export interface BriefingAgentRefDto {
  host_id: string;
  host_name: string;
  agent_id: string;
  title: string;
  provider: string;
  status_label: string;
  is_busy: boolean;
  is_awaiting: boolean;
}

export interface BriefingDecisionDto {
  key: string;
  kind: string; // 'plan' | 'permission' | 'awaiting' | 'error'
  host_id: string;
  host_name: string;
  agent_id: string;
  agent_title: string;
  request_id: string | null;
  summary: string;
  risk_level: string | null;
  human_only: boolean;
  batch_eligible: boolean;
  router_recommendation: RouterRecommendationDto | null;
  dispatched_by_personal_agent: boolean;
  updated_at_ms: number;
}

export interface BriefingWorkerDto {
  host_id: string;
  host_name: string;
  agent_id: string;
  title: string;
  provider: string;
  state: string; // 'running' | 'awaiting' | 'error' | 'done' | 'idle'
  step_preview: string;
  worktree_branch: string | null;
  updated_at_ms: number;
}

export interface BriefingMissionDto {
  key: string;
  root: BriefingWorkerDto;
  workers: BriefingWorkerDto[];
  host_names: string[];
  done: number;
  total: number;
  state: string; // 'running' | 'awaiting' | 'error' | 'done'
  updated_at_ms: number;
}

export interface BriefingWaitItemDto {
  key: string;
  kind: string; // 'timer' | 'goal' | 'background'
  host_id: string;
  agent_id: string;
  title: string;
  detail: string;
  due_at_ms: number | null;
}

export interface BriefingHostDto {
  host_id: string;
  name: string;
  online: boolean;
  is_personal_agent_host: boolean;
}

export interface BriefingCountsDto {
  needs_you: number;
  running: number;
  done_recent: number;
  hosts_online: number;
  hosts_total: number;
}

export interface BriefingSinceLastVisitDto {
  completed: number;
  auto_handled: number;
}

export interface BriefingGoalSnapshotDto {
  host_id: string;
  host_name: string;
  agent_id: string;
  goal_id: string;
  status: string;
  objective: string;
  updated_at_ms: number;
}

export interface PersonalAgentBriefingDto {
  personal_agent: BriefingAgentRefDto | null;
  needs_you: BriefingDecisionDto[];
  missions: BriefingMissionDto[];
  other_active: BriefingWorkerDto[];
  waiting: BriefingWaitItemDto[];
  hosts: BriefingHostDto[];
  counts: BriefingCountsDto;
  since_last_visit: BriefingSinceLastVisitDto;
  goal_snapshots?: BriefingGoalSnapshotDto[];
}

export interface PersonalAgentActivityEntryDto {
  seq: number;
  timestamp_ms: number;
  actor: string;
  decision: string;
  host_id?: string | null;
  agent_id?: string | null;
  agent_title: string;
  summary: string;
  risk_level?: string | null;
  reason: string;
  request_id?: string | null;
}
