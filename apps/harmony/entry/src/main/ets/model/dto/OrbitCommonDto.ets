import { DiffFileDto, PromptBadgeDto } from './OrbitRichContentDto';

export interface CoreNotificationDto {
  kind: string;
  revision: number;
  host_id?: string;
  agent_id?: string;
  cwd?: string;
  slot?: number;
  scope_key?: string;
}

export interface CustomSessionModeDto {
  custom?: string;
}

export interface AgentStatusDto {
  state: string;
  turn_id?: string | null;
  source?: string;
  waiting_on?: AgentWaitingSummaryDto;
  request_id?: string;
  message?: string;
  recoverable?: boolean;
}

export interface QueuedPromptDto {
  queue_id: string;
  display_text: string;
  badges?: PromptBadgeDto[];
  created_at?: string;
  is_optimistic?: boolean;
}

export interface AgentWaitingSummaryDto {
  timers: number;
  subagents: number;
  background_tasks: number;
  goals: number;
}

export interface AgentCardDto {
  agent_id: string;
  workspace_id: string;
  cwd: string;
  title: string;
  provider: string;
  provider_label: string;
  model: string | null;
  effort: string | null;
  fast_mode?: boolean;
  mode: string | CustomSessionModeDto;
  status: AgentStatusDto;
  session_tier?: string;
  activity_state?: string;
  foreground_phase?: string | null;
  status_label: string;
  is_running: boolean;
  is_foreground_running?: boolean;
  is_background_waiting?: boolean;
  is_timer_waiting?: boolean;
  is_async_work_running?: boolean;
  is_session_in_flight?: boolean;
  supports_fast_mode?: boolean;
  has_background_tasks?: boolean;
  has_armed_timers?: boolean;
  has_running_subagents?: boolean;
  has_pending_async_work?: boolean;
  waiting_on?: AgentWaitingSummaryDto | null;
  foreground_started_at_ms?: number | null;
  is_awaiting_permission: boolean;
  parent_agent_id: string | null;
  parent_host_id?: string | null;
  acp_agent_id?: string | null;
  attention?: string;
  archived_at_rfc3339?: string | null;
  labels?: Record<string, string>;
  handle?: string | null;
  worktree_branch?: string | null;
  latest_seq: number;
  created_at_rfc3339?: string | null;
  last_human_prompt_at_rfc3339?: string | null;
  updated_at_rfc3339: string;
  is_pinned?: boolean;
  seen_seq?: number;
  is_unread?: boolean;
  queued_prompts?: QueuedPromptDto[];
  rejected_queue_ids?: string[];
}

export interface WorkspaceDto {
  workspace_id: string;
  title: string;
  cwd: string;
  git_branch: string | null;
  is_worktree: boolean;
  updated_at?: string;
  source_cwd?: string | null;
  project_root?: string | null;
  archived_at?: string | null;
  mission_goal?: string | null;
  board_revision?: number;
}

export interface QuotaWindowDto {
  label: string;
  used_percent: number;
  resets_at: string | null;
  unknown?: boolean;
}

export interface ProviderQuotaDto {
  provider: string;
  status?: string | null;
  account_slot_id?: string | null;
  account_label: string | null;
  windows: QuotaWindowDto[];
  credits_remaining: number | null;
  error: string | null;
  updated_at: string;
}

export interface RouterRecommendationDto {
  decision: string;
  reason: string;
  created_at: string;
}

export interface GuardianAssessmentDto {
  risk_level: string;
  decision: string;
  confidence: number;
  classifier_tier: string;
  reason: string;
  signals: string[];
  latency_ms: number;
}

export interface PlanApprovalPayloadDto {
  plan_markdown: string;
  plan_title?: string | null;
  plan_file_path?: string | null;
  summary?: string | null;
  plan_file_backed?: boolean;
  allowed_prompts?: string[];
  source?: string | null;
}

export interface ProviderSubagentDescriptorDto {
  subagent_id: string;
  parent_agent_id: string;
  parent_subagent_id?: string | null;
  title: string;
  subtitle?: string | null;
  model?: string | null;
  status: string;
  created_at: string;
  updated_at: string;
}

export interface MediaUrlDto {
  url: string;
  modality: string;
  mime_type: string;
  filename: string;
}

export type OrbitMediaModality = '' | 'image' | 'video' | 'audio' | 'pdf';

export function inferMediaModalityFromPath(rawPath: string): OrbitMediaModality {
  const trimmed = rawPath.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const hashIdx = trimmed.indexOf('#');
  const withoutHash = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
  const qIdx = withoutHash.indexOf('?');
  const clean = qIdx >= 0 ? withoutHash.substring(0, qIdx) : withoutHash;
  const dot = clean.lastIndexOf('.');
  if (dot < 0 || dot === clean.length - 1) {
    return '';
  }
  const ext = clean.substring(dot + 1).toLowerCase();
  if (
    ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'webp' ||
    ext === 'gif' || ext === 'bmp' || ext === 'ico' || ext === 'avif' ||
    ext === 'heic' || ext === 'heif'
  ) {
    return 'image';
  }
  if (
    ext === 'mp4' || ext === 'm4v' || ext === 'mov' || ext === 'webm' ||
    ext === 'mkv' || ext === 'ogv' || ext === '3gp'
  ) {
    return 'video';
  }
  if (
    ext === 'mp3' || ext === 'm4a' || ext === 'wav' || ext === 'ogg' ||
    ext === 'oga' || ext === 'opus' || ext === 'flac' || ext === 'aac'
  ) {
    return 'audio';
  }
  if (ext === 'pdf') {
    return 'pdf';
  }
  return '';
}

export interface ContextOccupancySegmentDto {
  category: string;
  label: string;
  tokens: number;
  percent: number;
}

export type ContextOccupancyLevelDto = 'normal' | 'warning' | 'critical';

export interface ContextOccupancyBreakdownDto {
  agent_id: string;
  model: string;
  context_window_tokens: number;
  total_used_tokens: number;
  occupancy_percent: number;
  level?: ContextOccupancyLevelDto;
  segments: ContextOccupancySegmentDto[];
}

export interface RewindPreviewFileDto {
  path: string;
  action: string;
  additions: number;
  deletions: number;
  reverse_unified_diff: string;
  has_external_conflict: boolean;
  diff_file?: DiffFileDto | null;
}

export interface RewindPreviewDto {
  agent_id: string;
  to_seq: number;
  checkpoint_kind: string;
  files: RewindPreviewFileDto[];
  external_conflicts: string[];
}

export interface ControlOperationItemDto {
  item_index: number;
  method: string;
  field: string;
  target_value: string;
  rpc_id: string;
  rpc_id_num: number;
  status: string;
  error?: string | null;
  resolved_at_shim_seq: number;
}

export interface ControlOperationStatusDto {
  found: boolean;
  op_id: string;
  agent_id?: string | null;
  aggregate_status: string;
  error?: string | null;
  items: ControlOperationItemDto[];
}

export type StepDisplayMode = 'always_collapsed' | 'expand_active' | 'always_expanded';

export function normalizeStepDisplayMode(raw: string | null | undefined): StepDisplayMode | null {
  if (raw === undefined || raw === null) {
    return null;
  }
  const clean = raw.trim().toLowerCase();
  if (clean === 'always_collapsed' || clean === 'alwayscollapsed' || clean === 'collapsed') {
    return 'always_collapsed';
  }
  if (clean === 'expand_active' || clean === 'expandactive' || clean === 'active' || clean === 'auto') {
    return 'expand_active';
  }
  if (clean === 'always_expanded' || clean === 'alwaysexpanded' || clean === 'expanded') {
    return 'always_expanded';
  }
  return null;
}

export function stepDisplayModeCoalesces(mode: StepDisplayMode): boolean {
  return mode !== 'always_expanded';
}

export interface ClientUiPreferencesDto {
  revision: number;
  updated_at_ms: number;
  sidebar_sort_mode: string;
  sidebar_filter_mode: string;
  collapsed_project_ids: string[];
  collapsed_workspace_ids: string[];
  hidden_project_keys: string[];
  thread_manual_order: Record<string, string[]>;
  active_turn_send_behavior: string;
  step_display_mode?: string;
  coalesce_exploration: boolean;
  default_session_mode: string;
  default_provider?: string | null;
  default_model_by_provider: Record<string, string>;
  default_effort_by_provider: Record<string, string>;
  default_fast_mode_by_provider: Record<string, boolean>;
  project_account_slots?: Record<string, string>;
  default_use_worktree: boolean;
  worktree_branch_prefix: string;
  theme_mode: string;
  locale: string;
  enter_to_send: boolean;
  notify_on_approval: boolean;
  notify_on_turn_complete: boolean;
  notify_on_agent_error: boolean;
  notify_on_goal_finished: boolean;
  notify_sound_enabled: boolean;
  notify_quiet_hours_enabled: boolean;
  notify_quiet_start_hour: number;
  notify_quiet_end_hour: number;
  pa_last_visit_ms: Record<string, number>;
  dismissed_goal_ids: string[];
  custom_keybindings: Record<string, string>;
}

export interface ThreadPrefSeedDto {
  host_id: string;
  agent_id: string;
  seen_seq: number;
  is_pinned: boolean;
  pinned_order: number;
  updated_at_ms: number;
}

export interface RewindAgentResultDto {
  agent: AgentCardDto;
  restored_files: number;
  restored_prompt: string | null;
  notice: string | null;
}

export interface OrbitScopedActionOutcome<T> {
  ok: boolean;
  data: T | null;
  errorDetail: string;
}

export function orbitTextHashSig(text: string): string {
  let hash = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) {
    hash ^= text.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  return `${text.length}:${hash.toString(16)}`;
}

export interface DevKeyItem {
  id: string;
  label: string;
  sequence: string;
  isModifier: boolean;
  a11yLabel: string;
}

export interface OrbitHostRootEntry {
  hostId: string;
  roots: string[];
}

export interface OrbitCrossHostFileTarget {
  hostId: string;
  cwd: string;
  path: string;
}

export interface PermissionBatchItemDto {
  agent_id: string;
  permission_request_id: string;
}

export interface BatchPermissionSkipReasonDto {
  agent_id: string;
  permission_request_id: string;
  reason: string;
}

export interface ResolvePermissionsBatchResultDto {
  resolved_count: number;
  skipped_count: number;
  skipped_reasons?: BatchPermissionSkipReasonDto[];
}

export interface ConversationSearchHitDto {
  host_id: string;
  host_name: string;
  agent_id: string;
  seq: number;
  turn_id?: string | null;
  role: string;
  title: string;
  project_name: string;
  snippet: string;
  updated_at_rfc3339: string;
  is_remote: boolean;
  is_unloaded: boolean;
}

export interface SearchMessagesRequestDto {
  query: string;
  host_id: string | null;
  agent_id: string | null;
  limit: number | null;
}

export interface SearchMessagesResponseDto {
  hits: ConversationSearchHitDto[];
  remote_hosts_queried: number;
  remote_hosts_failed: number;
}

export interface SessionUsageDto {
  input_tokens?: number;
  output_tokens?: number;
  cache_read_tokens?: number;
  total_cost_usd?: number | null;
  context_percent?: number | null;
}
