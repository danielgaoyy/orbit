import { OrbitGlyph, OrbitSymbolSource } from '../theme/OrbitSymbolFont';

export interface CoreNotificationDto {
  kind: string;
  revision: number;
  host_id?: string;
  agent_id?: string;
  cwd?: string;
  slot?: number;
  scope_key?: string;
}

export const ORBIT_COMPOSER_DRAFT_NEW_SESSION_SCOPE: string = '__draft__';

export interface ComposerDraftConfigDto {
  provider?: string | null;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: string | null;
  fast_mode?: boolean | null;
  mode?: string | null;
}

export interface SyncedComposerDraftDto {
  scope_key: string;
  text: string;
  config?: ComposerDraftConfigDto | null;
  revision: number;
  updated_at_ms: number;
  origin_client_id?: string | null;
}

export interface SyncComposerDraftRequestDto {
  host_id: string;
  scope_key: string;
  text: string;
  config?: ComposerDraftConfigDto | null;
  immediate: boolean;
}

export interface ClientProjectDto {
  project_id: string;
  host_id: string;
  name: string;
  directories: string[];
  updated_at_ms: number;
}

export interface DirectoryEntryDto {
  name: string;
  path: string;
  is_git_repo: boolean;
}

export interface DirectoryListingDto {
  current_path: string;
  parent_path: string | null;
  entries: DirectoryEntryDto[];
}

export interface DiscoveredProjectDto {
  path: string;
  name: string;
  git_branch: string | null;
  is_git_repo: boolean;
  last_modified_unix: number;
}

export interface LaunchpadProjectDto {
  id: string;
  host_id?: string;
  name: string;
  path: string;
  branch: string | null;
}

export interface HostCardDto {
  host_id: string;
  display_name: string;
  hostname: string;
  custom_name: string | null;
  ssh_alias: string | null;
  route_mode: string;
  remote_daemon_port: number;
  custom_direct_endpoint: string | null;
  via_ssh_tunnel: boolean;
  last_ping_ms: number | null;
  daemon_version: string | null;
  daemon_protocol_version?: number | null;
  client_protocol_version?: number;
  os_arch: string | null;
  daemon_pubkey_b64: string;
  direct_endpoints: string[];
  relay_url: string | null;
  connection_state: string;
  last_error: string | null;
  available_providers: string[];
  workspace_count: number;
  agent_count: number;
  pending_approval_count: number;
  supports_server_queue?: boolean;
  supports_safe_queue_flush?: boolean;
  board_cas_supported?: boolean;
  composer_draft_sync_supported?: boolean;
  supports_rich_side_sessions?: boolean;
  is_local?: boolean;
  mesh_participate?: boolean;
}

export interface FleetOverviewDto {
  revision: number;
  total_pending_approvals: number;
  hosts: HostCardDto[];
  projects: ClientProjectDto[];
  project_order?: string[];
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
  activity_state?: string;
  foreground_phase?: string | null;
  status_label: string;
  is_running: boolean;
  is_foreground_running?: boolean;
  is_background_waiting?: boolean;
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

export interface ThinkingOptionSpecDto {
  effort: string;
  label: string;
  description?: string | null;
  is_default: boolean;
}

export interface ProviderModelSpecDto {
  id: string;
  label: string;
  description: string;
  is_default: boolean;
  default_effort: string | null;
  thinking_options: ThinkingOptionSpecDto[];
  supports_fast_mode?: boolean;
}

export interface ProviderModelCatalogDto {
  provider: string;
  models: ProviderModelSpecDto[];
  configured_default_model: string | null;
  configured_default_effort: string | null;
}

export interface ModelOptionDto {
  id: string;
  label: string;
  description: string | null;
  is_default: boolean;
}

export interface ModelsByProviderDto {
  antigravity?: ModelOptionDto[];
  codex?: ModelOptionDto[];
  claude_code?: ModelOptionDto[];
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
}

export interface ProviderQuotaDto {
  provider: string;
  account_slot_id?: string | null;
  account_label: string | null;
  windows: QuotaWindowDto[];
  credits_remaining: number | null;
  error: string | null;
  updated_at: string;
}

export interface TerminalSummaryDto {
  terminal_id: string;
  cwd: string;
  title: string;
  cols: number;
  rows: number;
  created_at: string;
}

export interface ScheduleNewAgentConfigDto {
  cwd: string;
  workspace_id?: string | null;
  provider: string;
  model?: string | null;
  effort?: string | null;
  fast_mode?: boolean;
  mode: string | CustomSessionModeDto;
  worktree?: boolean;
  archive_on_finish?: boolean;
  background?: boolean;
}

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

export interface WorkspaceBoardSnapshotDto {
  workspace_id: string;
  content: string;
  revision: number;
  updated_by?: string | null;
  updated_at: string;
  board_path?: string | null;
}

export interface WorkspaceEventRecordDto {
  seq: number;
  workspace_id: string;
  agent_id?: string | null;
  agent_handle?: string | null;
  kind: string;
  summary: string;
  file_path?: string | null;
  created_at: string;
}

export interface SpawnWorkspacePeerRequestDto {
  host_id: string;
  workspace_id: string;
  cwd: string;
  provider: string;
  model: string | null;
  effort: string | null;
  mode: string;
  initial_prompt: string;
  handle: string | null;
}

export interface CreateSessionRequestDto {
  host_id: string;
  cwd: string;
  extra_dirs: string[];
  provider: string;
  acp_agent_id: string | null;
  model: string | null;
  effort: string | null;
  fast_mode: boolean;
  mode: string;
  initial_prompt: string;
  initial_display_prompt: string | null;
  initial_badges: PromptBadgeDto[];
  worktree_branch: string | null;
  workspace_id: string | null;
  handle: string | null;
  auto_cluster: boolean | null;
}

export interface ForkTargetDto {
  kind: string; // 'same_directory' | 'new_worktree'
  branch?: string | null;
  base_ref?: string | null;
}

export interface ForkAgentRequestDto {
  host_id: string;
  source_agent_id: string;
  up_to_seq: number | null;
  target: ForkTargetDto;
  title: string | null;
  initial_prompt: string | null;
}

export interface ForkAgentResultDto {
  agent: AgentCardDto;
  workspace?: WorkspaceDto | null;
}

export interface ExportOptionsDto {
  format: string; // 'markdown' | 'json' | 'html'
  include_thinking: boolean;
  include_tool_calls: boolean;
  include_timestamps: boolean;
}

export interface ExportedTranscriptDto {
  suggested_filename: string;
  mime_type: string;
  content: string;
  turn_count: number;
  byte_len: number;
}

export interface CloudSyncStatusDto {
  state: string; // 'signed_out' | 'locked' | 'ready' | 'syncing' | 'error'
  provider: string;
  github_oauth_configured: boolean;
  github_client_id_override: string | null;
  account_login: string | null;
  account_name: string | null;
  account_avatar_url: string | null;
  gist_id: string | null;
  gist_html_url: string | null;
  remote_vault_exists: boolean;
  auto_sync_enabled: boolean;
  instant_unlock_enabled?: boolean;
  last_synced_at_ms: number | null;
  last_vault_revision: number;
  synced_host_count: number;
  synced_project_count: number;
  last_error: string | null;
}

export interface GithubDeviceFlowStartDto {
  device_code: string;
  user_code: string;
  verification_uri: string;
  expires_in: number;
  interval: number;
}

export interface GithubDeviceFlowPollDto {
  status: string; // 'pending' | 'slow_down' | 'expired' | 'denied' | 'authorized'
  interval_secs?: number;
  cloud_status?: CloudSyncStatusDto | null;
}

export interface CloudSyncResultDto {
  hosts_added: number;
  hosts_updated: number;
  hosts_removed: number;
  projects_added: number;
  projects_updated: number;
  projects_removed: number;
  preferences_updated: number;
  pushed_remote: boolean;
  vault_revision: number;
  synced_at_ms: number;
  gist_html_url: string | null;
}

export interface McpToolPolicyDto {
  enabled: boolean;
  disabled_tools: string[];
  enabled_packs?: string[] | null;
  disabled_packs?: string[];
}

export interface AgentProfileDto {
  profile_id: string;
  name: string;
  provider: string;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: string | null;
  fast_mode: boolean;
  mode: string | CustomSessionModeDto;
  when_to_use: string;
  system_prompt_append?: string | null;
  mcp_policy: McpToolPolicyDto;
  created_at: string;
  updated_at: string;
}

export interface OrchestrationConfigDto {
  mcp_inject_enabled: boolean;
  idle_cleanup_enabled: boolean;
  idle_timeout_secs: number;
  resume_on_startup: boolean;
  resume_prompt: string;
  installed_skills: string[];
  auto_cluster_enabled: boolean;
  keep_awake_while_running: boolean;
  max_concurrent_subagents?: number;
  max_subagent_depth?: number;
}

export interface OrchestrationSkillInfoDto {
  id: string;
  name: string;
  slash_command: string;
  description: string;
  installed: boolean;
  installed_targets: string[];
  outdated: boolean;
}

export interface ManagedSkillRecordDto {
  id: string;
  slug: string;
  name: string;
  description: string;
  source: string;
  path: string;
  enabled: boolean;
  editable: boolean;
  triggers: string[];
  allowed_tools: string[];
  has_scripts: boolean;
  has_references: boolean;
  approx_tokens: number;
  updated_at_ms: number;
  argument_hint?: string | null;
  is_command: boolean;
}

export interface KeepAwakeStatusDto {
  enabled: boolean;
  active: boolean;
  active_agents: number;
  backend: string;
}

export interface WorkspaceScriptInfoDto {
  workspace_id: string;
  name: string;
  command: string;
  kind: string;
  status: string;
  terminal_id?: string | null;
  port?: number | null;
  proxy_url?: string | null;
  last_error?: string | null;
}

export type OrbitWorkspaceScriptInfoDto = WorkspaceScriptInfoDto;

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

export interface PendingPermissionSummaryDto {
  agent_id: string;
  agent_title: string;
  workspace_id: string;
  request_id: string;
  title: string;
  detail: ToolCallDetailDto;
  allowed_decisions: string[];
  guardian_assessment?: GuardianAssessmentDto | null;
  plan_approval?: PlanApprovalPayloadDto | null;
  human_only: boolean;
  router_recommendation?: RouterRecommendationDto | null;
  created_at: string;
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

export interface NestedGitRepoDto {
  path: string;
  relative_path: string;
  name: string;
  git_branch?: string | null;
}

export interface GitReposInspectionDto {
  path: string;
  is_git_repo: boolean;
  git_branch?: string | null;
  nested_git_repos: NestedGitRepoDto[];
}

export interface WorkspaceOrganizeEventDto {
  request_id?: string | null;
  project_root: string;
  phase: string;
  message: string;
  created_workspaces: number;
  grouped_agents: number;
  summarized_agents: number;
}

export interface HostProjectEntryDto {
  project_id: string;
  name: string;
  directories: string[];
  sort_order: number;
  hidden: boolean;
  updated_at_ms: number;
}

export interface HostSyncStateDto {
  projects: HostProjectEntryDto[];
  project_order: string[];
  project_sort_mode?: string | null;
  updated_at_ms: number;
}

export interface AcpAgentSpecDto {
  id: string;
  name: string;
  description: string;
  command: string;
  args: string[];
  env: Record<string, string>;
  install_hint?: string | null;
  homepage?: string | null;
  version?: string | null;
  source: string;
  enabled: boolean;
}

export interface AcpAgentAvailabilityDto {
  spec: AcpAgentSpecDto;
  installed: boolean;
  resolved_path?: string | null;
  available_models?: ProviderModelSpecDto[];
}

export interface ArtifactSummaryDto {
  artifact_id: string;
  workspace_id: string;
  agent_id?: string | null;
  title: string;
  kind: string;
  language?: string | null;
  mime_type?: string | null;
  resource_uri?: string | null;
  mcp_server_name?: string | null;
  version: number;
  byte_len: number;
  created_at: string;
  updated_at: string;
}

export interface HostDetailDto {
  revision: number;
  host: HostCardDto;
  discovered_projects: DiscoveredProjectDto[];
  directory_listing: DirectoryListingDto | null;
  models_by_provider: ModelsByProviderDto;
  workspaces: WorkspaceDto[];
  agents: AgentCardDto[];
  last_created_agent_id: string | null;
  replaced_optimistic_agents?: Record<string, string>;
  quotas: ProviderQuotaDto[];
  provider_catalogs: ProviderModelCatalogDto[];
  terminals: TerminalSummaryDto[];
  active_terminal_id: string | null;
  active_terminal_slot: number;
  profiles?: AgentProfileDto[];
  schedules?: ScheduleSpecDto[];
  conditional_timers?: ConditionalTimerRecordDto[];
  connected_hosts?: ConnectedHostSummaryDto[];
  orchestration_config?: OrchestrationConfigDto;
  orchestration_skills?: OrchestrationSkillInfoDto[];
  managed_skills?: ManagedSkillRecordDto[];
  keep_awake_status?: KeepAwakeStatusDto | null;
  workspace_scripts?: Record<string, WorkspaceScriptInfoDto[]>;
  pending_permissions?: PendingPermissionSummaryDto[];
  provider_subagents?: Record<string, ProviderSubagentDescriptorDto[]>;
  git_repos_by_cwd?: Record<string, GitReposInspectionDto>;
  workspace_boards?: Record<string, WorkspaceBoardSnapshotDto>;
  workspace_events?: Record<string, WorkspaceEventRecordDto[]>;
  workspace_organize_status?: Record<string, WorkspaceOrganizeEventDto>;
  host_sync_state?: HostSyncStateDto;
  acp_agents?: AcpAgentAvailabilityDto[];
  artifacts?: ArtifactSummaryDto[];
  goal_runs?: GoalRunRecordDto[];
  monitor_watches?: MonitorWatchRecordDto[];
  workflow_runs?: WorkflowRunRecordDto[];
  task_routing_policy?: TaskRoutingPolicyDto | null;
  effective_task_routes?: EffectiveTaskRouteDto[];
  routing_ready_provider_count?: number;
  routing_distinct_family_count?: number;
  account_slots?: ProviderAccountSlotDto[];
  account_capabilities?: ProviderMultiAccountCapabilityDto[];
  account_failover_policy?: AccountFailoverPolicyDto;
  active_failovers?: ConversationFailoverStateDto[];
  active_account_logins?: AccountLoginSessionDto[];
}

export interface PromptBadgeDto {
  kind: string;
  label: string;
  path?: string | null;
}

export interface InlineSpanDto {
  text: string;
  bold: boolean;
  italic: boolean;
  strikethrough: boolean;
  inline_code: boolean;
  link_url: string | null;
  math_ml?: string | null;
  math_unicode?: string | null;
  math_complex?: boolean;
}

export interface HighlightedTokenDto {
  text: string;
  fg_hex: string;
  light_fg_hex?: string;
  bold: boolean;
  italic: boolean;
}

export interface HighlightedLineDto {
  line_number: number;
  tokens: HighlightedTokenDto[];
}

export interface HighlightedCodeDto {
  language: string;
  lines: HighlightedLineDto[];
  total_lines: number;
  total_lines_exact?: boolean;
  truncated: boolean;
}

export type HighlightedCodeViewDto = HighlightedCodeDto;

export interface TableCellDto {
  spans: InlineSpanDto[];
}

export interface TableRowDto {
  cells: TableCellDto[];
}

export interface RichBlockDto {
  kind: string;
  level?: number;
  spans?: InlineSpanDto[];
  language?: string;
  raw_code?: string;
  lines?: HighlightedLineDto[];
  diagram_kind?: string | null;
  ordered?: boolean;
  index?: number;
  checked?: boolean | null;
  depth?: number;
  alignments?: string[];
  headers?: (string | TableCellDto)[];
  rows?: (string[] | TableRowDto)[];
  tex?: string;
  math_ml?: string;
  unicode_fallback?: string | null;
  url?: string;
  alt?: string;
  media_kind?: string;
  content_hash?: string;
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

export interface DiffLineDto {
  kind: string;
  old_line: number | null;
  new_line: number | null;
  content: string;
}

export interface DiffFileDto {
  path: string;
  additions: number;
  deletions: number;
  lines: DiffLineDto[];
}

export interface ToolCallDetailDto {
  kind: string;
  command?: string;
  cwd?: string | null;
  exit_code?: number | null;
  output_preview?: string | null;
  path?: string;
  start_line?: number | null;
  end_line?: number | null;
  unified_diff?: string | null;
  query?: string;
  scope?: string | null;
  child_agent_id?: string | null;
  role?: string;
  prompt_preview?: string;
  tool_name?: string;
  arguments_json?: string;
}

export interface ToolStepDescriptorDto {
  kind: string;
  icon_kind?: string;
  verb: string;
  target: string;
  secondary_meta: string | null;
  open_path: string | null;
  additions: number;
  deletions: number;
  exit_code: number | null;
  is_running: boolean;
  is_failed: boolean;
  is_denied: boolean;
  has_expandable_detail: boolean;
}

export interface QuestionItemDto {
  id: string;
  header: string | null;
  question: string;
  options: string[];
  is_multi_select: boolean;
}

export interface BackgroundTaskInfoDto {
  task_id?: string | null;
  label?: string | null;
  log_path?: string | null;
}

export interface PermissionCheckpointRefDto {
  agent_id: string;
  host_id?: string | null;
  request_id: string;
  title: string;
  detail: ToolCallDetailDto;
  allowed_decisions: string[];
}

export interface RetryNoticeDto {
  attempt: number;
  max_attempts?: number | null;
  merged_count: number;
  recovered: boolean;
  summary: string;
  detail: string;
}

export interface TimelineItemDto {
  item_type: string;
  seq: number;
  turn_id?: string | null;
  timestamp_ms?: number | null;
  message_id?: string;
  item_id?: string;
  text?: string;
  display_text?: string;
  slash_directive?: string | null;
  badges?: PromptBadgeDto[];
  inferred_badges?: PromptBadgeDto[];
  streaming?: boolean;
  blocks?: RichBlockDto[];
  call_id?: string;
  status?: string;
  summary_title?: string;
  detail?: ToolCallDetailDto;
  background_task?: BackgroundTaskInfoDto | null;
  step_descriptor?: ToolStepDescriptorDto | null;
  diff_files?: DiffFileDto[];
  request_id?: string;
  title?: string;
  allowed_decisions?: string[];
  resolved_decision?: string | null;
  guardian_assessment?: GuardianAssessmentDto | null;
  plan_approval?: PlanApprovalPayloadDto | null;
  questions?: QuestionItemDto[];
  resolved_answers?: string[][] | null;
  level?: string;
  message?: string;
  retry?: RetryNoticeDto | null;
  kind?: string;
  source_agent_id?: string | null;
  source_host_id?: string | null;
  source_title?: string | null;
  event?: string | null;
  display_source_agent_id?: string | null;
  display_source_host_id?: string | null;
  display_source_title?: string | null;
  display_event?: string | null;
  permission_context?: PermissionCheckpointRefDto | null;
  delivery_status?: 'queued' | 'dispatched' | 'settled' | 'dropped' | null;
  delivery_turn_id?: string | null;
  blocking_turn_id?: string | null;
  queued_at_ms?: number | null;
  dispatched_at_ms?: number | null;
  settled_at_ms?: number | null;
  visibility?: 'hidden' | 'direct_prompt_bubble' | 'inline_card';
  clean_text?: string | null;
}

export interface TurnFoldHintDto {
  threshold: number;
  recent_visible: number;
  hidden_count: number;
  is_worked_only_foldable: boolean;
  trailing_failure_start?: number | null;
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

export interface SendPromptWithBehaviorRequestDto {
  host_id: string;
  agent_id: string;
  prompt: string;
  display_prompt?: string | null;
  badges_json?: string | null;
  behavior: 'steer' | 'queue' | 'interrupt';
  message_id?: string | null;
}

export interface UpdateAgentRequestDto {
  host_id: string;
  agent_id: string;
  title?: string | null;
  model?: string | null;
  effort?: string | null;
  fast_mode?: boolean | null;
  mode?: string | null;
  labels?: Record<string, string> | null;
  handle?: string | null;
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

export interface TurnFileDiffSummaryDto {
  path: string;
  additions: number;
  deletions: number;
}

export interface TurnWorkCountsDto {
  edited_file_count: number;
  created_file_count: number;
  command_count: number;
  read_file_count: number;
  search_count: number;
  subagent_count: number;
  mcp_server_count: number;
  other_tool_count: number;
  thought_count: number;
  narration_count: number;
  action_steps: number;
  total_steps: number;
  failed_count: number;
  denied_count: number;
  unrecovered_failure_count: number;
  additions: number;
  deletions: number;
}

export interface WorkSummaryResultDto {
  counts: TurnWorkCountsDto;
  label: string;
  live_label: string;
  live_detail?: string | null;
  label_includes_failure: boolean;
}

export interface TurnCompactionItemDto {
  seq: number;
  label: string;
}

export type TurnLiveSegmentKind =
  | 'step_group'
  | 'assistant_message'
  | 'agent_message'
  | 'notice'
  | 'compaction'
  | 'wakeup';

export interface TurnLiveSegmentDto {
  kind: TurnLiveSegmentKind | string;
  key: string;
  first_seq?: number;
  items?: TimelineItemDto[];
  summary?: WorkSummaryResultDto;
  thought_duration_ms?: number | null;
  work_duration_ms?: number | null;
  started_at_ms?: number | null;
  latest_activity_ms?: number | null;
  has_following_content?: boolean;
  has_running_step?: boolean;
  work_ordinal?: number;
  fold_hint?: TurnFoldHintDto | null;
  item?: TimelineItemDto;
  label?: string;
}

export interface StageTurnDto {
  key: string;
  turn_index: number;
  anchor_seq: number;
  user_prompt: TimelineItemDto | null;
  agent_message?: TimelineItemDto | null;
  is_compaction_command: boolean;
  folded_steps: TimelineItemDto[];
  work_counts: TurnWorkCountsDto;
  work_summary_label: string;
  work_summary_live_label: string;
  work_summary_live_detail?: string | null;
  work_summary_includes_failure: boolean;
  thought_duration_ms: number | null;
  work_duration_ms?: number | null;
  turn_duration_ms: number | null;
  terminal_reply: TimelineItemDto | null;
  last_assistant_reply?: TimelineItemDto | null;
  notices: TimelineItemDto[];
  compactions?: TurnCompactionItemDto[];
  live_segments: TurnLiveSegmentDto[];
  display_segments?: TurnLiveSegmentDto[] | null;
  turn_diffs: TurnFileDiffSummaryDto[];
  has_error: boolean;
  has_unrecovered_error: boolean;
  has_active_item: boolean;
  started_at_ms: number | null;
  completed_at_ms: number | null;
  latest_activity_ms?: number | null;
  latest_visible_progress_ms?: number | null;
  trailing_activity_started_at_ms?: number | null;
  fold_hint?: TurnFoldHintDto | null;
  has_visible_body?: boolean;
  fork_up_to_seq?: number | null;
  footer_reply_text?: string | null;
  effective_work_duration_ms?: number | null;
}

export interface SessionPlanStepDto {
  id: string;
  title: string;
  status: string; // 'pending' | 'in_progress' | 'completed' | 'skipped' | 'failed'
  active_form?: string | null;
  updated_seq: number;
}

export interface SessionOutlinePromptDto {
  seq: number;
  preview: string;
}

export interface SubagentLineageStepDto {
  host_id: string;
  agent_id: string;
  role: string;
}

export interface SessionSubagentEntryDto {
  id: string;
  role: string;
  prompt_preview: string;
  status: string;
  child_agent_id: string | null;
  provider_subagent_id?: string | null;
  last_seq: number;
  host_id?: string | null;
  host_name?: string | null;
  parent_agent_id?: string | null;
  parent_host_id?: string | null;
  depth?: number;
  lineage?: SubagentLineageStepDto[];
  avatar_slug?: string | null;
  provider?: string | null;
  model?: string | null;
  updated_at_ms?: number | null;
}

export function isSubagentSettledStatus(status: string): boolean {
  const s = status.trim().toLowerCase();
  return (
    s === 'completed' ||
    s === 'done' ||
    s === 'succeeded' ||
    s === 'failed' ||
    s === 'error' ||
    s === 'denied' ||
    s === 'canceled' ||
    s === 'cancelled' ||
    s === 'closed' ||
    s === 'idle'
  );
}

export function isSubagentActiveStatus(status: string): boolean {
  return !isSubagentSettledStatus(status);
}

export function resolveSubagentActualHostId(
  sub: SessionSubagentEntryDto,
  fallbackRootHostId: string
): string {
  if (sub.host_id !== undefined && sub.host_id !== null && sub.host_id.trim().length > 0) {
    return sub.host_id.trim();
  }
  return fallbackRootHostId.trim();
}

export function resolveSubagentDirectParentHostId(
  sub: SessionSubagentEntryDto,
  fallbackRootHostId: string
): string {
  if (
    sub.parent_host_id !== undefined &&
    sub.parent_host_id !== null &&
    sub.parent_host_id.trim().length > 0
  ) {
    return sub.parent_host_id.trim();
  }
  return fallbackRootHostId.trim();
}

export function resolveSubagentDirectParentAgentId(
  sub: SessionSubagentEntryDto,
  fallbackRootAgentId: string
): string {
  if (
    sub.parent_agent_id !== undefined &&
    sub.parent_agent_id !== null &&
    sub.parent_agent_id.trim().length > 0
  ) {
    return sub.parent_agent_id.trim();
  }
  return fallbackRootAgentId.trim();
}

export interface SessionBackgroundTaskDto {
  id: string;
  kind: string;
  title: string;
  subtitle: string;
  status: string;
  started_at_ms?: number | null;
  command?: string | null;
  output_preview?: string | null;
  log_path?: string | null;
}

export interface SessionInsightsDto {
  outline_prompts?: SessionOutlinePromptDto[];
  plan_steps?: SessionPlanStepDto[];
  background_tasks?: SessionBackgroundTaskDto[];
  subagents?: SessionSubagentEntryDto[];
  detected_local_urls?: string[];
}

export interface PendingPlanApprovalDto {
  seq: number;
  request_id: string;
  title: string;
  plan_markdown: string;
  plan_title?: string | null;
  plan_file_path?: string | null;
  summary?: string | null;
  allowed_prompts?: string[];
  source?: string | null;
  blocks?: RichBlockDto[];
  timestamp_ms?: number | null;
}

export interface AgentStageDto {
  revision: number;
  host_id: string;
  agent: AgentCardDto | null;
  turns: StageTurnDto[];
  pending_permissions: TimelineItemDto[];
  pending_questions: TimelineItemDto[];
  pending_plan_approval?: PendingPlanApprovalDto | null;
  session_turn_diffs: DiffFileDto[];
  insights?: SessionInsightsDto;
  latest_seq: number;
}

export interface AgentStageDeltaDto {
  revision: number;
  host_id: string;
  agent: AgentCardDto | null;
  replace_from_turn_index: number;
  window_start_turn_index?: number;
  changed_turns: StageTurnDto[];
  total_turn_count: number;
  pending_permissions: TimelineItemDto[];
  pending_questions: TimelineItemDto[];
  pending_plan_approval?: PendingPlanApprovalDto | null;
  session_turn_diffs: DiffFileDto[];
  insights?: SessionInsightsDto;
  latest_seq: number;
  reset: boolean;
  aux_revision?: number;
  aux_unchanged?: boolean;
  has_older_turns?: boolean;
  has_older_history?: boolean;
  oldest_loaded_seq?: number;
  active_turn_key?: string | null;
}

export interface FleetSidebarRequestDto {
  sort: string;
  filter: string;
  use_persisted_prefs?: boolean;
  query: string;
  active_host_id: string | null;
  active_agent_id: string | null;
  active_cwd: string | null;
}

export interface SidebarConversationDto {
  host_id: string;
  agent: AgentCardDto;
  is_worktree: boolean;
  is_pinned: boolean;
  is_unread: boolean;
  seen_seq: number;
}

export interface SidebarWorkspaceGroupDto {
  workspace_id: string;
  title: string;
  mission_goal?: string | null;
  cwd: string;
  git_branch: string | null;
  is_worktree: boolean;
  board_revision?: number;
  has_conflict?: boolean;
  peer_count: number;
  running_count: number;
  unread_count: number;
  is_multi_agent: boolean;
  is_curated?: boolean;
  scope_key?: string;
  is_collapsed?: boolean;
  conversations: SidebarConversationDto[];
}

export interface SidebarProjectGroupDto {
  id: string;
  host_id: string;
  name: string;
  primary_cwd: string;
  directories: string[];
  git_branch: string | null;
  pinned_project_id: string | null;
  is_home_workspace: boolean;
  sort_weight_ms: number;
  scope_key?: string;
  is_collapsed?: boolean;
  conversations: SidebarConversationDto[];
  workspaces?: SidebarWorkspaceGroupDto[];
  workspace_ids?: string[];
}

export interface FleetSidebarDto {
  revision: number;
  sort?: string;
  filter?: string;
  projects: SidebarProjectGroupDto[];
  launchpad_projects: LaunchpadProjectDto[];
  needs_attention: SidebarConversationDto[];
  pinned_conversations: SidebarConversationDto[];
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

export interface ModelSelectionRequestDto {
  host_id: string | null;
  provider: string;
  desired_model: string | null;
  desired_effort: string | null;
}

export interface ResolvedModelSelectionDto {
  provider: string;
  catalog: ProviderModelCatalogDto;
  selected_model_id: string | null;
  selected_model_label: string;
  selected_effort: string | null;
  selected_effort_label: string | null;
  thinking_options: ThinkingOptionSpecDto[];
  supports_fast_mode?: boolean;
}

/**
 * Desktop-parity Fast Mode capability gate (`apps/desktop/src/lib/model-catalog.ts:63-71`).
 * Unconditionally disables Fast Mode for providers that do not expose it in Orbit's UI
 * (`antigravity` / Gemini, `acp`, `gemini_cli`, `pi`, etc.), and requires explicit
 * `supports_fast_mode === true` on the active model spec for all other providers.
 */
export function modelSupportsFastMode(
  provider: string,
  spec: ProviderModelSpecDto | null | undefined,
  resolvedSupportsFastMode?: boolean
): boolean {
  const cleanProvider = provider.trim().toLowerCase();
  if (
    cleanProvider === 'antigravity' ||
    cleanProvider === 'acp' ||
    cleanProvider === 'gemini_cli' ||
    cleanProvider === 'pi' ||
    cleanProvider === 'opencode' ||
    cleanProvider === 'cursor_agent' ||
    cleanProvider === 'copilot' ||
    cleanProvider === 'goose' ||
    cleanProvider === 'kimi' ||
    cleanProvider === 'cline' ||
    cleanProvider === 'mistral_vibe' ||
    cleanProvider === 'augment'
  ) {
    return false;
  }
  if (spec !== null && spec !== undefined && spec.supports_fast_mode !== undefined) {
    return spec.supports_fast_mode === true;
  }
  return resolvedSupportsFastMode === true;
}

export interface SlashCommandDto {
  id: string;
  command: string;
  label: string;
  description: string;
  shortcut_key: string | null;
  icon_key: string;
  keywords: string[];
  desktop_only: boolean;
}

export interface MentionRankRequestDto {
  host_id: string;
  cwd: string;
  query: string;
  limit: number;
}

export interface MentionCandidateDto {
  key: string;
  kind: string; // 'git_diff' | 'staged' | 'terminal' | 'file'
  token_label: string;
  title: string;
  subtitle: string;
  file_path: string;
  git_status: string;
  score: number;
}

export interface ComposerContextInputDto {
  kind: string; // 'image' | 'staged_file' | 'workspace_file' | 'git_diff' | 'terminal_output' | 'assistant_quote'
  path?: string;
  filename?: string;
  staged?: boolean;
  label?: string;
  diff_text?: string | null;
  content?: string;
}

export interface ComposerQuoteInputDto {
  path: string;
  line_number: number | null;
  code: string;
}

export interface ComposerPasteInputDto {
  label: string;
  filename: string | null;
  content: string;
}

export interface ComposePromptRequestDto {
  provider: string;
  raw_text: string;
  explicit_directive: string | null;
  host_id: string | null;
  cwd: string | null;
  contexts: ComposerContextInputDto[];
  quotes: ComposerQuoteInputDto[];
  pastes: ComposerPasteInputDto[];
}

export interface ComposedPromptDto {
  wire_prompt: string;
  display_prompt: string;
  badges: PromptBadgeDto[];
  effective_directive: string | null;
  is_compact: boolean;
  is_btw: boolean;
  btw_question: string | null;
  is_empty: boolean;
}

export interface RewindAgentResultDto {
  agent: AgentCardDto;
  restored_files: number;
  restored_prompt: string | null;
  notice: string | null;
}

export interface WorkspaceFileViewDto {
  host_id: string;
  cwd: string;
  path: string;
  resolved_path: string;
  language: string;
  content_kind: string;
  mime_type: string | null;
  content: string;
  size_bytes: number;
  truncated: boolean;
  etag?: string | null;
  mtime_unix_ms?: number | null;
  writable?: boolean;
  line_ending?: string | null;
  offset_bytes?: number;
  next_offset_bytes?: number;
  etag_mismatch?: boolean;
  highlight_truncated?: boolean;
  highlighted_lines: HighlightedLineDto[];
  markdown_blocks: RichBlockDto[];
}

export interface ReadWorkspaceFileRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  offset_bytes?: number | null;
  max_bytes?: number | null;
  expected_etag?: string | null;
}

export interface UpdateWorkspaceBoardCasRequestDto {
  host_id: string;
  workspace_id: string;
  content: string;
  section?: string | null;
  updated_by?: string | null;
  expected_revision?: number | null;
}

export interface WorkspaceBoardCasResultDto {
  ok: boolean;
  conflict: boolean;
  board: WorkspaceBoardSnapshotDto;
}

export interface OrbitWorkspaceBoardDraft {
  content: string;
  baseRevision: number;
}

export interface OrbitTerminalSlotViewState {
  screen: TerminalScreenDto | null;
  revision: number;
  lastRequestedRevision: number;
  lineInput: string;
  rawMode: boolean;
  ctrlSticky: boolean;
  altSticky: boolean;
}

export interface OrbitScopedActionOutcome<T> {
  ok: boolean;
  data: T | null;
  errorDetail: string;
}

export interface OrbitHandoffGuardState {
  hasConflicts: boolean;
  hasHardBlocker: boolean;
  hasUntrackedConflict: boolean;
  canOfferThreeWay: boolean;
  canExecute: boolean;
}

export interface WorkspaceFileConflictDto {
  current_etag: string;
  current_content?: string | null;
  current_size_bytes: number;
  current_mtime_unix_ms?: number | null;
}

export interface WorkspaceFileWriteResultDto {
  host_id: string;
  cwd: string;
  path: string;
  etag: string;
  size_bytes: number;
  mtime_unix_ms?: number | null;
  conflict?: WorkspaceFileConflictDto | null;
}

export function isWorkspaceFileEditable(view: WorkspaceFileViewDto | null): boolean {
  if (view === null) {
    return false;
  }
  return view.content_kind === 'text' && !view.truncated && view.writable === true;
}

export function orbitTextHashSig(text: string): string {
  let hash = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) {
    hash ^= text.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  return `${text.length}:${hash.toString(16)}`;
}

export interface SideQuestionStepDto {
  step_id: string;
  kind?: string;
  label: string;
  path?: string | null;
  command?: string | null;
  detail?: string | null;
  status: string;
}

export interface SideQuestionWriteBlockDto {
  tool_name: string;
  reason: string;
}

export interface SideQuestionEntryDto {
  entry_id: string;
  seq: number;
  question: string;
  answer: string;
  thinking?: string | null;
  steps?: SideQuestionStepDto[];
  write_blocks?: SideQuestionWriteBlockDto[];
  status: string;
  error?: string | null;
  provider: string;
  acp_agent_id?: string | null;
  provider_label: string;
  model?: string | null;
  strategy?: string;
  synced_parent_seq?: number;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface SideQuestionThreadDto {
  side_thread_id: string;
  scope_key: string;
  parent_agent_id?: string | null;
  cwd: string;
  provider: string;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: string | null;
  strategy?: string;
  synced_parent_seq?: number;
  parent_latest_seq?: number;
  warm?: boolean;
  entries: SideQuestionEntryDto[];
  updated_at_ms: number;
}

export interface WarmSideSessionRequestDto {
  host_id: string;
  agent_id: string | null;
  cwd: string;
  provider: string;
  acp_agent_id?: string | null;
  model: string | null;
  effort?: string | null;
  fast_mode?: boolean | null;
}

export interface PromoteSideQuestionRequestDto {
  host_id: string;
  agent_id: string | null;
  cwd: string;
  target: ForkTargetDto;
  title?: string | null;
  initial_prompt?: string | null;
}

export interface AskSideQuestionRequestDto {
  host_id: string;
  agent_id: string | null;
  cwd: string;
  provider: string;
  acp_agent_id?: string | null;
  model: string | null;
  effort?: string | null;
  fast_mode?: boolean | null;
  question: string;
  context_summary: string | null;
  force_fresh_fork?: boolean;
  entry_id?: string | null;
}

export interface SideQuestionEventDto {
  kind?: string;
  request_id?: string;
  text_delta?: string;
  full_text?: string;
  error?: string | null;
  cancelled?: boolean;
  strategy?: string;
  step?: SideQuestionStepDto;
  notice?: SideQuestionWriteBlockDto;
}

export interface RenderDiagramRequestDto {
  kind: string; // 'mermaid' | 'svg' | 'graphviz'
  source: string;
  theme: string; // 'light' | 'dark'
}

export interface RenderDiagramViewDto {
  kind: string;
  theme: string;
  svg: string | null;
  width: number;
  height: number;
  error: string | null;
  diagram_type_label: string | null;
}

export interface GitFileEntryDto {
  path: string;
  status: string;
  staged: boolean;
  untracked: boolean;
}

export interface GitStatusSnapshotDto {
  cwd: string;
  is_git_repo: boolean;
  branch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  files: GitFileEntryDto[];
  repo_prefix?: string | null;
  repo_root?: string | null;
}

export interface GitReviewDto {
  revision: number;
  host_id: string;
  cwd: string;
  status: GitStatusSnapshotDto | null;
  selected_path: string | null;
  staged: boolean;
  diff_revision: number;
  diff_in_flight?: boolean;
  status_revision?: number;
  status_identity_epoch?: number;
  status_reverify_pending?: boolean;
  cwd_identity_epoch?: number;
  last_diff_error_revision?: number;
  last_diff_error_status_revision?: number;
  raw_diff: string;
  diff_files: DiffFileDto[];
}

export interface TerminalSpanDto {
  text: string;
  fg_hex: string;
  bg_hex: string | null;
  bold: boolean;
  underline: boolean;
  inverse: boolean;
}

export interface TerminalRowDto {
  row_index: number;
  spans: TerminalSpanDto[];
}

export interface TerminalScreenDto {
  cols: number;
  rows: number;
  cursor_row: number;
  cursor_col: number;
  rows_data: TerminalRowDto[];
  scrollback_lines?: string[];
}

export interface TerminalScreenDeltaDto {
  revision: number;
  slot: number;
  reset: boolean;
  cols: number;
  rows: number;
  cursor_row: number;
  cursor_col: number;
  changed_rows: TerminalRowDto[];
  scrollback_lines?: string[];
}

export interface OrbitTerminalDeltaApplyResult {
  screen: TerminalScreenDto;
  revision: number;
  updatedRowCount: number;
}

export interface GitPushRequestDto {
  host_id: string;
  cwd: string;
  remote?: string | null;
  branch?: string | null;
  set_upstream: boolean;
}

export interface GitPushResultDto {
  remote: string;
  branch: string;
  output: string;
}

export interface GitDiscardFilesRequestDto {
  host_id: string;
  cwd: string;
  paths: string[];
  include_untracked: boolean;
}

export interface HighlightWorkspaceCodeRequestDto {
  language: string;
  code: string;
  max_lines?: number;
  plain_line_numbers?: number[];
}

export interface CreateWorkspaceV2RequestDto {
  host_id: string;
  source_cwd: string;
  title?: string | null;
  isolation?: string | null;
  worktree_mode?: string | null;
  worktree_branch?: string | null;
  base_ref?: string | null;
  pr_number?: number | null;
}

export interface HandoffFileChangeDto {
  path: string;
  status: string;
  insertions: number;
  deletions: number;
  is_untracked?: boolean;
  has_conflict?: boolean;
}

export interface WorktreeHandoffPreviewDto {
  direction: string;
  source_cwd: string;
  target_cwd: string;
  source_branch?: string | null;
  target_branch?: string | null;
  commit_count: number;
  files: HandoffFileChangeDto[];
  total_insertions: number;
  total_deletions: number;
  target_dirty: boolean;
  conflicts: string[];
  can_apply_cleanly: boolean;
  warning?: string | null;
}

export interface WorktreeHandoffOutcomeDto {
  direction: string;
  mode: string;
  applied_files: number;
  backup_ref?: string | null;
  target_workspace?: WorkspaceDto | null;
  target_cwd: string;
  had_conflicts: boolean;
  conflict_files: string[];
  summary: string;
}

export interface PreviewWorktreeHandoffRequestDto {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: string;
  target_workspace_id?: string | null;
  include_committed: boolean;
}

export interface ExecuteWorktreeHandoffRequestDto {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: string;
  mode: string;
  target_workspace_id?: string | null;
  include_committed: boolean;
  branch?: string | null;
  allow_three_way_conflicts: boolean;
}

export interface StagedAttachmentDto {
  path: string;
  filename: string;
  size_bytes: number;
}

export interface ComposerAttachmentItem {
  id: string;
  path: string;
  filename: string;
  sizeBytes: number;
  isImage: boolean;
  localUri: string;
}

export interface InlineMentionRegistration {
  token: string;
  kind: string;
  path: string;
  staged: boolean;
  label: string;
}

export interface QuotedDiffSnippet {
  id: string;
  path: string;
  lineLabel: string;
  content: string;
  kind: string;
}

export interface SlashCommandItem {
  command: string;
  title: string;
  description: string;
  modeOverride: string;
}

export interface QueuedPromptItem {
  id: string;
  messageId?: string;
  hostKey: string;
  rawText: string;
  displayPrompt: string;
  wirePrompt: string;
  badgesJson: string | null;
  badges: PromptBadgeDto[];
  quotedSnippets: QuotedDiffSnippet[];
  stagedAttachments: ComposerAttachmentItem[];
  inlineMentions: InlineMentionRegistration[];
  createdAtMs: number;
}

export interface DevKeyItem {
  id: string;
  label: string;
  sequence: string;
  isModifier: boolean;
  a11yLabel: string;
}

export interface FlatDiffRowDto {
  key: string;
  rowKind: string;
  filePath: string;
  additions: number;
  deletions: number;
  isCollapsed: boolean;
  isAutoGenerated: boolean;
  totalLineCount: number;
  hiddenLineCount: number;
  line: DiffLineDto | null;
}

// Pure English UI Formatting Helpers matching Orbit Desktop

export function formatProviderLabel(provider: string): string {
  const clean = provider.trim().toLowerCase();
  if (clean === 'antigravity' || clean === 'agy') {
    return 'Antigravity';
  }
  if (clean === 'codex' || clean === 'openai') {
    return 'Codex';
  }
  if (clean === 'claude_code' || clean === 'claude-code' || clean === 'claude') {
    return 'Claude Code';
  }
  if (clean === 'opencode' || clean === 'open_code' || clean === 'open-code') {
    return 'OpenCode';
  }
  if (clean === 'gemini_cli' || clean === 'gemini-cli' || clean === 'gemini') {
    return 'Gemini CLI';
  }
  if (clean === 'cursor_agent' || clean === 'cursor-agent' || clean === 'cursor') {
    return 'Cursor Agent';
  }
  if (clean === 'copilot' || clean === 'github_copilot' || clean === 'github-copilot' || clean === 'gh-copilot') {
    return 'GitHub Copilot';
  }
  if (clean === 'goose') {
    return 'Goose';
  }
  if (clean === 'pi' || clean === 'pi-coding-agent' || clean === 'pi_coding_agent') {
    return 'Pi';
  }
  if (clean === 'kimi' || clean === 'kimi_cli' || clean === 'kimi-cli') {
    return 'Kimi CLI';
  }
  if (clean === 'cline') {
    return 'Cline';
  }
  if (clean === 'mistral_vibe' || clean === 'mistral-vibe' || clean === 'vibe' || clean === 'vibe_acp' || clean === 'vibe-acp') {
    return 'Mistral Vibe';
  }
  if (clean === 'augment' || clean === 'auggie' || clean === 'augment_code' || clean === 'augment-code') {
    return 'Augment';
  }
  if (clean === 'acp') {
    return 'ACP Agent';
  }
  if (clean.startsWith('acp:')) {
    const rawName = provider.trim().slice(4).trim();
    if (rawName.length > 0) {
      return rawName
        .split(/[-_]+/)
        .filter((seg: string): boolean => seg.length > 0)
        .map((seg: string): string => seg.charAt(0).toUpperCase() + seg.slice(1))
        .join(' ');
    }
    return 'ACP Agent';
  }
  if (clean.length === 0) {
    return 'Antigravity';
  }
  return provider
    .trim()
    .split(/[-_]+/)
    .filter((seg: string): boolean => seg.length > 0)
    .map((seg: string): string => seg.charAt(0).toUpperCase() + seg.slice(1))
    .join(' ');
}

export function formatProviderShortLabel(provider: string): string {
  const clean = provider.trim().toLowerCase();
  if (clean === 'antigravity' || clean === 'agy') {
    return 'AGY';
  }
  if (clean === 'codex' || clean === 'openai') {
    return 'Codex';
  }
  if (clean === 'claude_code' || clean === 'claude-code' || clean === 'claude') {
    return 'Claude';
  }
  if (clean === 'opencode' || clean === 'open_code' || clean === 'open-code') {
    return 'OpenCode';
  }
  if (clean === 'gemini_cli' || clean === 'gemini-cli' || clean === 'gemini') {
    return 'Gemini';
  }
  if (clean === 'cursor_agent' || clean === 'cursor-agent' || clean === 'cursor') {
    return 'Cursor';
  }
  if (clean === 'copilot' || clean === 'github_copilot' || clean === 'github-copilot' || clean === 'gh-copilot') {
    return 'Copilot';
  }
  if (clean === 'goose') {
    return 'Goose';
  }
  if (clean === 'pi' || clean === 'pi-coding-agent' || clean === 'pi_coding_agent') {
    return 'Pi';
  }
  if (clean === 'kimi' || clean === 'kimi_cli' || clean === 'kimi-cli') {
    return 'Kimi';
  }
  if (clean === 'cline') {
    return 'Cline';
  }
  if (clean === 'mistral_vibe' || clean === 'mistral-vibe' || clean === 'vibe' || clean === 'vibe_acp' || clean === 'vibe-acp') {
    return 'Vibe';
  }
  if (clean === 'augment' || clean === 'auggie' || clean === 'augment_code' || clean === 'augment-code') {
    return 'Augment';
  }
  if (clean === 'acp' || clean.startsWith('acp:')) {
    return 'ACP';
  }
  if (clean.length === 0) {
    return 'AGY';
  }
  return formatProviderLabel(provider);
}

export function formatEffortLabel(effort: string | null | undefined): string {
  if (effort === null || effort === undefined || effort.length === 0) {
    return '';
  }
  const clean = effort.trim().toLowerCase();
  if (clean === 'off') {
    return 'Off';
  }
  if (clean === 'low') {
    return 'Low';
  }
  if (clean === 'medium') {
    return 'Medium';
  }
  if (clean === 'xhigh' || clean === 'extra_high') {
    return 'Extra High';
  }
  if (clean === 'max') {
    return 'Max';
  }
  if (clean === 'ultra') {
    return 'Ultra';
  }
  if (clean === 'high') {
    return 'High';
  }
  return effort;
}

export function formatShortEffortLabel(effort: string | null | undefined): string {
  if (effort === null || effort === undefined || effort.length === 0) {
    return '';
  }
  const clean = effort.trim().toLowerCase();
  if (clean === 'off') {
    return 'Off';
  }
  if (clean === 'low') {
    return 'Low';
  }
  if (clean === 'medium') {
    return 'Med';
  }
  if (clean === 'xhigh' || clean === 'extra_high') {
    return 'XHigh';
  }
  if (clean === 'max') {
    return 'Max';
  }
  if (clean === 'ultra') {
    return 'Ultra';
  }
  if (clean === 'high') {
    return 'High';
  }
  return effort;
}

export function normalizeModeSlug(raw: string | CustomSessionModeDto | null | undefined): string {
  if (raw === null || raw === undefined) {
    return 'accept_edits';
  }
  if (typeof raw === 'string') {
    if (raw === 'plan' || raw.length === 0) {
      return 'default';
    }
    return raw;
  }
  if (raw.custom !== undefined && raw.custom.length > 0) {
    return raw.custom;
  }
  return 'default';
}

export function formatModeLabel(modeSlug: string): string {
  if (modeSlug === 'default' || modeSlug === 'plan') {
    return 'Always Ask';
  }
  if (modeSlug === 'auto') {
    return 'Auto';
  }
  if (modeSlug === 'accept_edits') {
    return 'Accept Edits';
  }
  if (modeSlug === 'full_access') {
    return 'Full Access';
  }
  return modeSlug;
}

export function formatTimerConditionLabel(cond: TimerConditionDto): string {
  if (cond.kind === 'any_message') {
    return 'until any message';
  }
  if (cond.kind === 'all_subagents_settled') {
    return 'until subagents settle';
  }
  if (cond.kind === 'all_peers_settled') {
    return 'until workspace peers settle';
  }
  if (cond.kind === 'sender' && cond.sender_id !== undefined && cond.sender_id.length > 0) {
    return `until ${cond.sender_id}`;
  }
  if (cond.kind === 'file_changed' && cond.path !== undefined && cond.path.length > 0) {
    return `until ${basenameOfPath(cond.path)} changes`;
  }
  return 'fixed timer';
}

export function formatWorkflowKindLabel(kind: string): string {
  if (kind === 'batch_csv') {
    return 'Batch CSV';
  }
  if (kind === 'best_of_n') {
    return 'Best-of-N';
  }
  return 'DAG';
}

export function formatAgentStatusLabel(agent: AgentCardDto): string {
  if (agent.is_awaiting_permission || agent.status.state === 'awaiting_permission') {
    return 'Needs Approval';
  }
  if (agent.status.state === 'initializing') {
    return 'Starting';
  }
  if (agent.activity_state === 'thinking') {
    return 'Thinking';
  }
  if (agent.status.state === 'running') {
    return 'Working';
  }
  if (agent.status.state === 'waiting') {
    return agent.status_label.trim().length > 0 ? agent.status_label : 'Waiting';
  }
  if (agent.status.state === 'autonomous_wakeup') {
    return 'Background';
  }
  if (agent.status.state === 'error') {
    return 'Error';
  }
  if (agent.status.state === 'closed') {
    return 'Archived';
  }
  return 'Ready';
}

export function isHostConnectionOnline(state: string | null | undefined): boolean {
  if (typeof state !== 'string') {
    return false;
  }
  const clean = state.trim().toLowerCase();
  return clean === 'online_direct' || clean === 'online_relay';
}

export function isHostConnectionConnecting(state: string | null | undefined): boolean {
  if (typeof state !== 'string') {
    return false;
  }
  const clean = state.trim().toLowerCase();
  return clean === 'connecting_direct' || clean === 'connecting_relay' || clean === 'connecting';
}

/**
 * Passive refresh actions (pull-to-refresh, host switching) should only initiate
 * `connectHost` when the host is disconnected/offline. Online or already-connecting
 * hosts preserve their live session so in-band refresh requests run immediately
 * without flashing offline or forcing a new Noise/Relay handshake.
 */
export function shouldConnectHostOnRefresh(state: string | null | undefined): boolean {
  return !isHostConnectionOnline(state) && !isHostConnectionConnecting(state);
}

export function formatConnectionStateLabel(state: string, viaSsh: boolean): string {
  if (state === 'online_direct') {
    return viaSsh ? 'SSH Tunnel' : 'LAN Direct';
  }
  if (state === 'online_relay') {
    return 'E2EE Relay';
  }
  if (state === 'connecting_direct') {
    return 'Connecting…';
  }
  if (state === 'connecting_relay') {
    return 'Relaying…';
  }
  return 'Offline';
}

export function formatCompactTopBarConnectionLabel(state: string, viaSsh: boolean): string {
  if (state === 'online_direct') {
    return viaSsh ? 'SSH' : 'Direct';
  }
  if (state === 'online_relay') {
    return 'Relay';
  }
  if (state === 'connecting_direct' || state === 'connecting_relay') {
    return 'Connecting';
  }
  return 'Offline';
}

export function formatRouteModeLabel(routeMode: string): string {
  if (routeMode === 'direct_only') {
    return 'Direct Only';
  }
  if (routeMode === 'ssh_tunnel') {
    return 'SSH Tunnel';
  }
  if (routeMode === 'relay_only') {
    return 'Relay Only';
  }
  return 'Auto';
}

export function formatPermissionDecisionLabel(decision: string): string {
  const lower = decision.trim().toLowerCase();
  if (lower === 'allow_always' || lower === 'allow_session' || lower === 'always') {
    return 'Allow for Session';
  }
  if (lower === 'deny' || lower === 'reject' || lower === 'decline') {
    return 'Decline';
  }
  if (lower === 'allow' || lower === 'approve' || lower === 'accept') {
    return 'Allow Once';
  }
  return decision;
}

function stripWindowsVerbatimPrefix(rawPath: string): string {
  if (rawPath.startsWith('\\\\?\\UNC\\') || rawPath.startsWith('\\\\?\\unc\\')) {
    return `\\\\${rawPath.substring(8)}`;
  }
  if (rawPath.startsWith('\\\\?\\')) {
    return rawPath.substring(4);
  }
  return rawPath;
}

export function basenameOfPath(rawPath: string): string {
  if (rawPath.trim().length === 0) {
    return '~';
  }
  const unprefixed = stripWindowsVerbatimPrefix(rawPath);
  if (unprefixed === '~' || unprefixed === '/' || unprefixed === '\\') {
    return unprefixed;
  }
  if (/^[A-Za-z]:[\\/]*$/.test(unprefixed)) {
    return unprefixed.length >= 3 ? unprefixed.substring(0, 3) : unprefixed;
  }
  let normalized = unprefixed.replace(/\\/g, '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  const idx = normalized.lastIndexOf('/');
  if (idx >= 0 && idx < normalized.length - 1) {
    return normalized.substring(idx + 1);
  }
  return normalized;
}

export function shortPath(rawPath: string): string {
  return basenameOfPath(rawPath);
}

export function compactPath(rawPath: string): string {
  if (rawPath.trim().length === 0 || rawPath.trim() === '~') {
    return '~';
  }
  const unprefixed = stripWindowsVerbatimPrefix(rawPath);
  if (unprefixed === '/' || unprefixed === '\\') {
    return unprefixed;
  }
  let clean = unprefixed.replace(/\\/g, '/');
  while (clean.length > 1 && clean.endsWith('/')) {
    clean = clean.substring(0, clean.length - 1);
  }
  if (/^[A-Za-z]:$/.test(clean)) {
    return `${clean}/`;
  }
  const winHomeMatch = /^[A-Za-z]:\/users\/[^/]+(?:\/(.*))?$/i.exec(clean);
  if (winHomeMatch !== null) {
    const rest = winHomeMatch[1] ?? '';
    return rest.length === 0 ? '~' : `~/${rest}`;
  }
  const posixHomeMatch = /^\/(?:Users|home)\/[^/]+(?:\/(.*))?$/.exec(clean);
  if (posixHomeMatch !== null) {
    const rest = posixHomeMatch[1] ?? '';
    return rest.length === 0 ? '~' : `~/${rest}`;
  }
  return clean;
}

/**
 * Returns `rawPath` verbatim when it contains at least one non-whitespace character, or `''`
 * when blank/nullish. Preserves legal trailing/leading spaces in POSIX directory & file names
 * (`repo `, `report.txt `) while still rejecting whitespace-only inputs (R14-P1-3).
 */
export function nonBlankPath(rawPath: string | null | undefined): string {
  if (rawPath === undefined || rawPath === null || rawPath.trim().length === 0) {
    return '';
  }
  return rawPath;
}

/**
 * Resolves the effective working directory for a scoped `(hostId, cwd)` operation without
 * ever mixing a foreign host ID with the currently selected host's global `activeCwd`.
 */
export function resolveScopedCwd(
  hostId: string | null | undefined,
  cwd: string | null | undefined,
  selectedHostId: string | null | undefined,
  activeCwd: string | null | undefined
): string {
  const cleanCwd = nonBlankPath(cwd);
  if (cleanCwd.length > 0) {
    return cleanCwd;
  }
  const cleanHost = (hostId ?? '').trim();
  const cleanSelected = (selectedHostId ?? '').trim();
  if (cleanHost.length === 0 || cleanHost === cleanSelected) {
    return nonBlankPath(activeCwd);
  }
  return '';
}

/**
 * Resolves the exact file path for a Git diff row action (Stage / Unstage / line quote).
 * Always uses the parsed literal `rowPath` when non-empty — NEVER substitutes `selectedPath`
 * based on filtered row count, because `selectedPath` may be a directory pathspec (e.g. `d`
 * containing `d/one` and `d/two`). Falls back to `selectedPath` only when `rowPath` is empty
 * (R14-P1-2).
 */
export function resolveGitDiffRowActionPath(rowPath: string, selectedPath: string | null): string {
  if (rowPath.length > 0) {
    return rowPath;
  }
  if (selectedPath !== null && selectedPath.length > 0) {
    return selectedPath;
  }
  return rowPath;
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

interface NormalizedAbsoluteHostPath {
  cleanPath: string;
  matchKey: string;
}

interface CrossHostBestMatch {
  target: OrbitCrossHostFileTarget;
  matchKeyLen: number;
}

function isAsciiAlphaChar(ch: string): boolean {
  return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
}

function normalizeAbsoluteHostPathForCrossHost(raw: string): NormalizedAbsoluteHostPath | null {
  const trimmed = raw.trim();
  if (trimmed.length === 0 || trimmed.startsWith('~')) {
    return null;
  }
  const slash = trimmed.split('\\').join('/');
  const isWinDrive =
    slash.length >= 3 &&
    isAsciiAlphaChar(slash.charAt(0)) &&
    slash.charAt(1) === ':' &&
    slash.charAt(2) === '/';
  const isUnc = slash.length > 2 && slash.startsWith('//');
  const isPosix = slash.startsWith('/') && !isUnc;
  if (!isWinDrive && !isUnc && !isPosix) {
    return null;
  }

  const rawParts = slash.split('/');
  const segments: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const seg = rawParts[i];
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    if (seg === '..') {
      return null;
    }
    segments.push(seg);
  }
  if (segments.length < 2) {
    return null;
  }

  const cleanPath = isWinDrive
    ? segments.join('/')
    : (isUnc ? `//${segments.join('/')}` : `/${segments.join('/')}`);
  const matchKey = isWinDrive || isUnc ? cleanPath.toLowerCase() : cleanPath;
  return {
    cleanPath: cleanPath,
    matchKey: matchKey
  };
}

/**
 * Resolves an absolute path against known workspaces/projects/agents across all hosts when a
 * markdown link omits or mismatches the owning host. Returns a target only when strictly one
 * distinct host matches so ambiguous paths (e.g. `/tmp/foo.txt`) never misroute.
 */
export function resolveUniqueCrossHostFileTarget(
  rawPath: string,
  hostEntries: OrbitHostRootEntry[],
  excludeHostId?: string
): OrbitCrossHostFileTarget | null {
  const target = normalizeAbsoluteHostPathForCrossHost(rawPath);
  if (target === null) {
    return null;
  }
  const cleanExclude = excludeHostId !== undefined ? excludeHostId.trim() : '';
  const matchesByHost: Map<string, CrossHostBestMatch> = new Map<string, CrossHostBestMatch>();

  for (let i = 0; i < hostEntries.length; i++) {
    const entry = hostEntries[i];
    const entryHostId = entry.hostId.trim();
    if (entryHostId.length === 0 || (cleanExclude.length > 0 && entryHostId === cleanExclude)) {
      continue;
    }
    for (let j = 0; j < entry.roots.length; j++) {
      const root = normalizeAbsoluteHostPathForCrossHost(entry.roots[j]);
      if (root === null) {
        continue;
      }
      if (
        target.matchKey !== root.matchKey &&
        !target.matchKey.startsWith(`${root.matchKey}/`)
      ) {
        continue;
      }
      const prev = matchesByHost.get(entryHostId);
      if (prev === undefined || root.matchKey.length > prev.matchKeyLen) {
        matchesByHost.set(entryHostId, {
          target: {
            hostId: entryHostId,
            cwd: root.cleanPath,
            path: target.cleanPath
          },
          matchKeyLen: root.matchKey.length
        });
      }
    }
  }

  if (matchesByHost.size !== 1) {
    return null;
  }
  let matched: OrbitCrossHostFileTarget | null = null;
  matchesByHost.forEach((item: CrossHostBestMatch): void => {
    matched = item.target;
  });
  return matched;
}

function normalizeGitRelPathSegments(rawPath: string): string {
  if (rawPath.length === 0) {
    return '';
  }
  const parts = rawPath.split('/');
  const out: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const seg = parts[i];
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    out.push(seg);
  }
  return out.join('/');
}

/**
 * Pure mirror of Rust `orbit-client-core`'s post-mutation slot matching (`R17-P1-3` / `R17-P1-4` /
 * `R17-P1-5`): determines whether a visible Review slot `(focusPath, staged)` that was just
 * invalidated (`diff_revision === 0`) may still have a real diff in `status` and should trigger a
 * single targeted re-fetch.
 * - Returns `false` when `status` is absent, clean (`files.length === 0`), or has zero entries in
 *   the requested `staged` mode (0 unnecessary re-fetches on clean repos or `AM -> A ` U slots).
 * - Returns `true` for whole-repo view (`focusPath === null`) whenever the target mode has entries.
 * - Returns `true` conservatively when `status.repo_prefix` is absent (`undefined`/`null`, legacy
 *   daemon) and the target `staged` mode still has entries (`R17-P1-5`).
 * - Otherwise converts `focusPath` via `status.repo_prefix` to the exact repo-root-relative path
 *   and matches ONLY exact files, untracked directory summaries (`bucket/`), or directory-scope
 *   queries (`d` -> `d/g`) in the matching `staged` mode, preserving legal trailing spaces.
 */
export function gitStatusMayHaveDiffForSlot(
  status: GitStatusSnapshotDto | null | undefined,
  focusPath: string | null,
  staged: boolean
): boolean {
  if (status === undefined || status === null || status.files.length === 0) {
    return false;
  }
  let hasAnyInMode = false;
  for (let i = 0; i < status.files.length; i++) {
    if (status.files[i].staged === staged) {
      hasAnyInMode = true;
      break;
    }
  }
  if (!hasAnyInMode) {
    return false;
  }
  if (focusPath === null) {
    return true;
  }
  const normReq = normalizeGitRelPathSegments(focusPath);
  if (normReq.length === 0) {
    return true;
  }
  if (status.repo_prefix === undefined || status.repo_prefix === null) {
    return true;
  }
  const normPrefix = normalizeGitRelPathSegments(status.repo_prefix);
  const repoRel = normPrefix.length === 0 ? normReq : `${normPrefix}/${normReq}`;
  for (let i = 0; i < status.files.length; i++) {
    const entry = status.files[i];
    if (entry.staged !== staged) {
      continue;
    }
    const isDirSummary = entry.path.endsWith('/');
    const rem = normalizeGitRelPathSegments(entry.path);
    if (rem.length === 0) {
      continue;
    }
    if (rem === repoRel) {
      return true;
    }
    if (isDirSummary && repoRel.length > rem.length && repoRel.startsWith(`${rem}/`)) {
      return true;
    }
    if (rem.length > repoRel.length && rem.startsWith(`${repoRel}/`)) {
      return true;
    }
  }
  return false;
}

/**
 * Normalizes a POSIX workspace path for exact per-host comparison without ever stripping
 * `/home/<user>`, `/Users/<user>`, `/root` prefixes, or legal trailing spaces (R3-P0-1 /
 * R3-P1-6 / R14-P1-3).
 * Expands leading `~` or `~/...` ONLY when an explicit absolute `hostHomeDir` is supplied.
 */
export function normalizeAbsoluteCwd(rawPath: string, hostHomeDir?: string | null): string {
  let clean = nonBlankPath(rawPath);
  if (clean.length === 0) {
    return '';
  }
  const cleanHome = nonBlankPath(hostHomeDir);
  if (cleanHome.length > 0 && cleanHome.startsWith('/')) {
    let normHome = cleanHome.replace(/\/+/g, '/');
    while (normHome.length > 1 && normHome.endsWith('/')) {
      normHome = normHome.substring(0, normHome.length - 1);
    }
    if (clean === '~') {
      clean = normHome;
    } else if (clean.startsWith('~/')) {
      clean = `${normHome}/${clean.substring(2)}`;
    }
  }
  clean = clean.replace(/\/+/g, '/');
  const isAbs = clean.startsWith('/');
  const rawParts = clean.split('/');
  const normParts: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const part = rawParts[i];
    if (part.length === 0 || part === '.') {
      continue;
    }
    normParts.push(part);
  }
  if (isAbs) {
    return normParts.length === 0 ? '/' : `/${normParts.join('/')}`;
  }
  return normParts.join('/');
}

export function cwdPathsEquivalent(
  pathA: string,
  pathB: string,
  hostHomeDir?: string | null
): boolean {
  const a = normalizeAbsoluteCwd(pathA, hostHomeDir);
  const b = normalizeAbsoluteCwd(pathB, hostHomeDir);
  if (a.length === 0 || b.length === 0) {
    return false;
  }
  return a === b;
}

/**
 * Normalizes a workspace-relative file path for exact receipt/target matching (R3-P1-1 / R14-P1-3).
 * Strips a matching `cwd/` prefix if present; preserves leading `/` for paths outside `cwd` and
 * preserves trailing spaces in filenames/cwds.
 */
export function normalizeWorkspaceRelPath(rawPath: string, cwd?: string | null): string {
  let clean = nonBlankPath(rawPath).replace(/\/+/g, '/');
  if (clean.length === 0) {
    return '';
  }
  if (cwd !== undefined && cwd !== null && cwd.trim().length > 0) {
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (normCwd.length > 1 && clean.startsWith(`${normCwd}/`)) {
      clean = clean.substring(normCwd.length + 1);
    } else if (normCwd === '/' && clean.startsWith('/')) {
      clean = clean.substring(1);
    }
  }
  const isAbs = clean.startsWith('/');
  const rawParts = clean.split('/');
  const normParts: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const part = rawParts[i];
    if (part.length === 0 || part === '.') {
      continue;
    }
    normParts.push(part);
  }
  if (isAbs) {
    return normParts.length === 0 ? '/' : `/${normParts.join('/')}`;
  }
  return normParts.join('/');
}

export function formatCompactDuration(ms: number | null | undefined): string {
  if (ms === null || ms === undefined || ms <= 0) {
    return '';
  }
  const totalSec = Math.max(1, Math.round(ms / 1000));
  if (totalSec < 60) {
    return `${totalSec}s`;
  }
  const mins = Math.floor(totalSec / 60);
  const secs = totalSec % 60;
  if (mins >= 60) {
    const hrs = Math.floor(mins / 60);
    const remMins = mins % 60;
    return remMins > 0 ? `${hrs}h ${remMins}m` : `${hrs}h`;
  }
  return secs > 0 ? `${mins}m ${secs}s` : `${mins}m`;
}

export function formatQuotaResetCountdown(resetsAt: string | null | undefined): string {
  if (resetsAt === null || resetsAt === undefined) {
    return '';
  }
  const clean = resetsAt.trim();
  if (clean.length === 0) {
    return '';
  }
  let targetMs: number = NaN;
  if (/^\d+$/.test(clean)) {
    const num = Number(clean);
    targetMs = num < 100000000000 ? num * 1000 : num;
  } else {
    targetMs = Date.parse(clean);
  }
  if (Number.isNaN(targetMs)) {
    return clean.toLowerCase().startsWith('reset') ? clean : `Resets ${clean}`;
  }
  const diffMs = targetMs - Date.now();
  if (diffMs <= 0) {
    return 'Resets soon';
  }
  const totalMins = Math.max(1, Math.floor(diffMs / 60000));
  if (totalMins < 60) {
    return `Resets in ${totalMins}m`;
  }
  const hrs = Math.floor(totalMins / 60);
  const mins = totalMins % 60;
  if (hrs < 24) {
    return mins > 0 ? `Resets in ${hrs}h ${mins}m` : `Resets in ${hrs}h`;
  }
  const days = Math.floor(hrs / 24);
  const remHrs = hrs % 24;
  return remHrs > 0 ? `Resets in ${days}d ${remHrs}h` : `Resets in ${days}d`;
}

export function isAutoCollapsedDiffPath(rawPath: string): boolean {
  const clean = rawPath.trim();
  if (clean.length === 0) {
    return false;
  }
  const lower = clean.toLowerCase();
  const base = basenameOfPath(clean).toLowerCase();
  if (
    base === 'cargo.lock' ||
    base === 'package-lock.json' ||
    base === 'pnpm-lock.yaml' ||
    base === 'yarn.lock' ||
    base === 'podfile.lock' ||
    base === 'oh-package-lock.json5'
  ) {
    return true;
  }
  if (lower.indexOf('uniffi') >= 0) {
    return true;
  }
  if (lower.startsWith('generated/') || lower.indexOf('/generated/') >= 0) {
    return true;
  }
  if (base.endsWith('.pbxproj')) {
    return true;
  }
  return false;
}

export function slashCommandSymbol(id: string): OrbitSymbolSource {
  if (id === 'plan') {
    return $r('sys.symbol.list_checkmark');
  }
  if (id === 'review') {
    return $r('sys.symbol.doc_text_badge_magnifyingglass');
  }
  if (id === 'verify') {
    return $r('sys.symbol.checkmark_shield');
  }
  if (id === 'diff') {
    return OrbitGlyph.GIT_COMPARE;
  }
  if (id === 'compact') {
    return OrbitGlyph.FOLD_VERTICAL;
  }
  if (id === 'ask' || id === 'supervised') {
    return $r('sys.symbol.security_shield');
  }
  if (id === 'auto') {
    return $r('sys.symbol.checkmark_shield');
  }
  if (id === 'edits') {
    return $r('sys.symbol.doc_plaintext_and_pencil');
  }
  if (id === 'full') {
    return $r('sys.symbol.key_shield_slash');
  }
  if (id === 'terminal') {
    return OrbitGlyph.TERMINAL_SQUARE;
  }
  if (id === 'fork') {
    return OrbitGlyph.GIT_FORK;
  }
  if (id === 'btw') {
    return $r('sys.symbol.questionmark_circle');
  }
  if (id === 'goal') {
    return $r('sys.symbol.dart_target');
  }
  if (id === 'files') {
    return $r('sys.symbol.folder');
  }
  if (id === 'browser') {
    return $r('sys.symbol.website');
  }
  if (id === 'export') {
    return $r('sys.symbol.arrow_down_to_line');
  }
  if (id === 'copy') {
    return $r('sys.symbol.doc_text_on_doc_text');
  }
  if (id === 'fast') {
    return $r('sys.symbol.bolt');
  }
  if (id === 'orbit') {
    return $r('sys.symbol.square_stack_3d');
  }
  if (id === 'orbit-handoff') {
    return $r('sys.symbol.arrow_up_circle');
  }
  if (id === 'orbit-committee') {
    return $r('sys.symbol.person_2');
  }
  if (id === 'orbit-advisor' || id.startsWith('skill:')) {
    return $r('sys.symbol.wand_and_stars');
  }
  if (id === 'new') {
    return $r('sys.symbol.notepad_badge_plus');
  }
  if (id === 'settings') {
    return $r('sys.symbol.gearshape');
  }
  return OrbitGlyph.TERMINAL;
}

export function formatRelativeTimeLabel(unixSecs: number): string {
  if (unixSecs <= 0) {
    return '';
  }
  const nowSecs = Math.floor(Date.now() / 1000);
  const delta = Math.max(0, nowSecs - unixSecs);
  if (delta < 60) {
    return 'just now';
  }
  if (delta < 3600) {
    return `${Math.floor(delta / 60)}m ago`;
  }
  if (delta < 86400) {
    return `${Math.floor(delta / 3600)}h ago`;
  }
  return `${Math.floor(delta / 86400)}d ago`;
}

export function stripWorkspacePrefix(path: string, cwd: string): string {
  const cleanPath = nonBlankPath(path);
  let cleanCwd = nonBlankPath(cwd);
  while (cleanCwd.length > 1 && cleanCwd.endsWith('/')) {
    cleanCwd = cleanCwd.substring(0, cleanCwd.length - 1);
  }
  if (cleanPath.length === 0 || cleanCwd.length === 0 || cleanCwd === '~') {
    return cleanPath;
  }
  if (cleanPath === cleanCwd) {
    return '.';
  }
  if (cleanPath.startsWith(`${cleanCwd}/`)) {
    return cleanPath.substring(cleanCwd.length + 1);
  }
  return cleanPath;
}

export function parseRfc3339Ms(rfc3339: string): number {
  const trimmed = rfc3339.trim();
  if (trimmed.length === 0) {
    return 0;
  }
  const ms = Date.parse(trimmed);
  return Number.isFinite(ms) ? ms : 0;
}

export function formatCompactRelativeTime(rfc3339: string): string {
  const ms = parseRfc3339Ms(rfc3339);
  if (ms <= 0) {
    return '';
  }
  const deltaSecs = Math.max(0, Math.floor((Date.now() - ms) / 1000));
  if (deltaSecs < 60) {
    return 'now';
  }
  if (deltaSecs < 3600) {
    return `${Math.floor(deltaSecs / 60)}m`;
  }
  if (deltaSecs < 86400) {
    return `${Math.floor(deltaSecs / 3600)}h`;
  }
  if (deltaSecs < 604800) {
    return `${Math.floor(deltaSecs / 86400)}d`;
  }
  return `${Math.floor(deltaSecs / 604800)}w`;
}

// --- M2-Core & Full Feature Parity DTOs ---

export interface RegisterPushDeviceRequestDto {
  device_id: string;
  platform: string; // 'harmony_push_kit'
  device_name: string;
  device_token: string;
  live_activity_token: string | null;
  sandbox: boolean;
}

export interface PushPreferencesDto {
  enabled: boolean;
  notify_permission_required: boolean;
  notify_turn_completed: boolean;
  notify_agent_error: boolean;
  notify_goal_finished: boolean;
  notify_timer_fired: boolean;
  include_message_preview: boolean;
}

export interface PushRegistrationStatusDto {
  platform: string;
  token_registered: boolean;
  token_preview: string | null;
  relay_sync_supported: boolean;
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

export interface OverviewPendingApprovalItem {
  key: string;
  host_id: string;
  host_name: string;
  agent_id: string;
  agent_title: string;
  request_id: string;
  title: string;
  target_preview: string;
  is_low_risk: boolean;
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

export interface WriteWorkspaceFileRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  content: string;
  expected_etag: string | null;
  force: boolean;
}

export interface CreateWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  is_dir: boolean;
  initial_content: string | null;
}

export interface RenameWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  old_path: string;
  new_path: string;
}

export interface DeleteWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  path: string;
}

export interface GitCommitResultDto {
  commit_sha: string;
  short_sha: string;
  summary: string;
  branch?: string | null;
}

export interface GitGeneratedCommitMessageDto {
  message?: string;
  subject?: string;
  body?: string | null;
}

export interface GitPrCheckItemDto {
  name: string;
  status: string;
  conclusion?: string | null;
}

export interface GitPrStatusDto {
  availability: string;
  reason?: string | null;
  number?: number | null;
  title?: string | null;
  url?: string | null;
  state?: string | null;
  is_draft?: boolean;
  head_ref?: string | null;
  base_ref?: string | null;
  passing_checks?: number;
  failing_checks?: number;
  checks?: GitPrCheckItemDto[];
}

export interface GitCreatePrResultDto {
  url: string;
  number?: number | null;
  title: string;
}

export interface GitStashEntryDto {
  stash_ref: string;
  oid?: string | null;
  message: string;
  branch?: string | null;
}

export interface GitConflictEntryDto {
  path: string;
  sha256?: string | null;
  block_count?: number;
}

export interface GitRebaseStatusDto {
  in_progress: boolean;
  current_step?: number | null;
  total_steps?: number | null;
  onto_ref?: string | null;
}

export interface RouterHostCapabilitiesDto {
  host_id: string;
  host_name: string;
  is_local: boolean;
  online: boolean;
  hermes_installed: boolean;
  hermes_version?: string | null;
  hermes_has_existing_memory: boolean;
  hermes_acp_ready: boolean;
  hermes_gateway_running: boolean;
  available_providers: string[];
  active_router_agent_id?: string | null;
  router_enabled: boolean;
  recommended_score: number;
  recommendation_reason?: string | null;
}

export interface PersonalRouterConfigDto {
  enabled: boolean;
  router_agent_id?: string | null;
  provider: string;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: string | null;
  cwd?: string | null;
  scope: string; // 'global_fleet' | 'local_host_only'
  pre_review_mode: string; // 'disabled' | 'medium_risk_only' | 'assist_only'
  share_host_hermes_memory: boolean;
  soul_prompt_override?: string | null;
  external_webhook_url?: string | null;
  has_external_webhook_secret: boolean;
}

export interface RouterStatusSnapshotDto {
  config: PersonalRouterConfigDto;
  host_capabilities: RouterHostCapabilitiesDto;
  managed_workers_count: number;
  pending_approvals_count: number;
}

export interface PrimaryRouterSelectionDto {
  host_id: string;
  agent_id?: string | null;
  updated_at_ms: number;
}

export interface ConnectedHostSummaryDto {
  registration_id: string;
  host_id?: string | null;
  label: string;
  daemon_pubkey_b64: string;
  direct_endpoints?: string[];
  relay_url?: string | null;
  enabled: boolean;
  status: string;
  last_error?: string | null;
  hostname?: string | null;
  daemon_version?: string | null;
}

export interface OrbitMeshPeerRow {
  owner_host_id: string;
  owner_host_name: string;
  peer: ConnectedHostSummaryDto;
}

export interface SessionUsageDto {
  input_tokens?: number;
  output_tokens?: number;
  cache_read_tokens?: number;
  total_cost_usd?: number | null;
  context_percent?: number | null;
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
  host_id: string;
  agent_id: string;
  name: string;
  kind: MonitorKindDto;
  expires_in_secs: number | null;
}

export interface DagStepSpecDto {
  step_id: string;
  name: string;
  prompt: string;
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

export interface ProviderSubagentTimelineDto {
  subagent_id: string;
  items: TimelineItemDto[];
}

export interface ProviderSubagentEventDto {
  seq: number;
  parent_agent_id?: string;
  subagent_id?: string;
  timestamp?: string;
  payload?: Record<string, Object | null | undefined>;
}

function readOptionalStringField(
  obj: Record<string, Object | null | undefined>,
  key: string
): string {
  const val = obj[key];
  return typeof val === 'string' ? val : '';
}

/**
 * Parses `providerSubagentTimelineJson` payloads returned by `orbit-ffi-ohos`.
 * Rust serializes `Vec<ProviderSubagentEvent>` (JSON array where each element holds
 * `{ seq, parent_agent_id, subagent_id, timestamp, payload: { type, ... } }`).
 * Also tolerates legacy `{ items: TimelineItemDto[] }` objects if supplied by mocks.
 */
export function parseProviderSubagentTimelineJson(rawJson: string): TimelineItemDto[] {
  if (rawJson.trim().length === 0) {
    return [];
  }
  let parsed: Object;
  try {
    parsed = JSON.parse(rawJson) as Object;
  } catch (_parseErr) {
    return [];
  }
  if (parsed === null || parsed === undefined || typeof parsed !== 'object') {
    return [];
  }
  if (!Array.isArray(parsed)) {
    const legacy = parsed as ProviderSubagentTimelineDto;
    return Array.isArray(legacy.items) ? legacy.items : [];
  }
  const events = parsed as ProviderSubagentEventDto[];
  const out: TimelineItemDto[] = [];
  for (let i = 0; i < events.length; i++) {
    const ev = events[i];
    if (ev === null || ev === undefined || typeof ev !== 'object') {
      continue;
    }
    const seq = typeof ev.seq === 'number' && Number.isFinite(ev.seq) ? ev.seq : i + 1;
    const payload = ev.payload;
    if (payload === undefined || payload === null || typeof payload !== 'object') {
      continue;
    }
    const rawType = readOptionalStringField(payload, 'type');
    if (rawType.length === 0) {
      continue;
    }
    const text = readOptionalStringField(payload, 'text');
    const message = readOptionalStringField(payload, 'message');
    const title = readOptionalStringField(payload, 'title');
    const status = readOptionalStringField(payload, 'status');
    const rawDetail = payload['detail'];
    let detailObj: ToolCallDetailDto | undefined = undefined;
    let summaryTitle: string = title;

    if (rawDetail !== undefined && rawDetail !== null && typeof rawDetail === 'object' && !Array.isArray(rawDetail)) {
      const dRec = rawDetail as Record<string, Object | null | undefined>;
      const kind = readOptionalStringField(dRec, 'kind');
      const command = readOptionalStringField(dRec, 'command');
      const path = readOptionalStringField(dRec, 'path');
      const toolName = readOptionalStringField(dRec, 'tool_name');
      const query = readOptionalStringField(dRec, 'query');
      const role = readOptionalStringField(dRec, 'role');
      const output = readOptionalStringField(dRec, 'output_preview');
      detailObj = {
        kind: kind.length > 0 ? kind : 'generic',
        command: command.length > 0 ? command : undefined,
        path: path.length > 0 ? path : undefined,
        tool_name: toolName.length > 0 ? toolName : undefined,
        query: query.length > 0 ? query : undefined,
        role: role.length > 0 ? role : undefined,
        output_preview: output.length > 0 ? output : undefined
      };
      if (summaryTitle.length === 0) {
        if (command.length > 0) {
          summaryTitle = `$ ${command}`;
        } else if (path.length > 0) {
          summaryTitle = path;
        } else if (toolName.length > 0) {
          summaryTitle = toolName;
        } else if (query.length > 0) {
          summaryTitle = query;
        } else if (role.length > 0) {
          summaryTitle = role;
        }
      }
    }

    const effectiveText = text.length > 0 ? text : message;
    out.push({
      item_type: rawType,
      seq: seq,
      text: effectiveText.length > 0 ? effectiveText : undefined,
      title: title.length > 0 ? title : undefined,
      summary_title: summaryTitle.length > 0 ? summaryTitle : undefined,
      status: status.length > 0 ? status : undefined,
      detail: detailObj
    });
  }
  return out;
}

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

export interface AgentStageDeltaRequestDto {
  host_id: string;
  agent_id: string;
  since_revision: number;
  since_aux_revision?: number | null;
  turn_limit?: number | null;
  since_window_start_turn_index?: number | null;
}

export interface AgentStagePrependRequestDto {
  host_id: string;
  agent_id: string;
  since_revision: number;
  since_aux_revision?: number | null;
  known_first_turn_key: string;
  known_second_turn_key: string;
  known_tail_turn_key: string;
  known_turn_count: number;
  known_latest_seq?: number | null;
  omit_session_diffs?: boolean;
}

export interface AgentStagePrependDeltaDto {
  revision: number;
  host_id: string;
  agent: AgentCardDto | null;
  fallback_full: boolean;
  replace_head_count: number;
  prepended_turns: StageTurnDto[];
  tail_replace_from_turn_index: number;
  tail_changed_turns: StageTurnDto[];
  total_turn_count: number;
  window_start_turn_index: number;
  has_older_turns: boolean;
  has_older_history: boolean;
  oldest_loaded_seq: number;
  latest_seq: number;
  aux_revision: number;
  aux_unchanged: boolean;
  pending_permissions: TimelineItemDto[];
  pending_questions: TimelineItemDto[];
  pending_plan_approval?: PendingPlanApprovalDto | null;
  session_turn_diffs: DiffFileDto[];
  insights?: SessionInsightsDto;
  active_turn_key?: string | null;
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

export interface PersistedPastedAttachmentDto {
  id: string;
  label: string;
  filename?: string;
  lineCount: number;
  content: string;
}

export interface PersistedDiffQuoteDto {
  id: string;
  path: string;
  lineNumber: number | null;
  code: string;
}

export interface PersistedContextItemDto {
  id: string;
  kind: string;
  path?: string;
  filename?: string;
  previewUrl?: string;
  sizeBytes?: number;
  stagedHostId?: string;
  mediaKind?: string;
  mimeType?: string;
  pdfPageCount?: number | null;
  staged?: boolean;
  label?: string;
  lineCount?: number;
  content?: string;
  startLine?: number;
  endLine?: number;
  symbolName?: string;
  symbolKind?: string;
  signature?: string | null;
  container?: string | null;
  language?: string;
  snippet?: string | null;
  slug?: string;
  description?: string;
  url?: string;
  fileCount?: number;
  treeSummary?: string | null;
  number?: number;
  title?: string;
  state?: string | null;
  headRef?: string | null;
  baseRef?: string | null;
  summary?: string | null;
}

export interface PersistedInlineMentionDto {
  token: string;
  kind: string;
  path?: string;
  staged?: boolean;
  label?: string;
  lineCount?: number;
  content?: string;
  startLine?: number;
  endLine?: number;
  symbolName?: string;
  symbolKind?: string;
  signature?: string | null;
  container?: string | null;
  language?: string;
  fileCount?: number;
  number?: number;
  title?: string;
  url?: string | null;
  state?: string | null;
  headRef?: string | null;
  baseRef?: string | null;
  summary?: string | null;
}

export interface PersistedScopeDraftDto {
  updatedAt: number;
  text?: string;
  pastedAttachments?: PersistedPastedAttachmentDto[];
  diffQuotes?: PersistedDiffQuoteDto[];
  contextItems?: PersistedContextItemDto[];
  inlineMentions?: PersistedInlineMentionDto[];
  slashDirective?: string;
  sideQuestionDraft?: string;
}

export interface PersistedDraftPayloadV1Dto {
  version: number;
  drafts: Record<string, PersistedScopeDraftDto>;
}

/**
 * Applies an incremental `TerminalScreenDeltaDto` onto an existing per-slot `TerminalScreenDto`.
 * - Full reset (`delta.reset === true`, missing prior screen, or dimension mismatch): rebuilds rows 0..rows-1.
 * - Incremental (`!delta.reset`): clones row slots and patches ONLY `delta.changed_rows` by `row_index`.
 */
export function applyTerminalScreenDelta(
  prev: TerminalScreenDto | null,
  prevRevision: number,
  delta: TerminalScreenDeltaDto
): OrbitTerminalDeltaApplyResult {
  const rowCount = Math.max(0, Math.floor(delta.rows));
  const dimsMatch = prev !== null && prev.cols === delta.cols && prev.rows === delta.rows && prev.rows_data.length === rowCount;
  if (delta.reset || !dimsMatch || prev === null) {
    const nextRows: TerminalRowDto[] = [];
    for (let r = 0; r < rowCount; r++) {
      nextRows.push({ row_index: r, spans: [] });
    }
    for (let i = 0; i < delta.changed_rows.length; i++) {
      const ch = delta.changed_rows[i];
      if (ch.row_index >= 0 && ch.row_index < nextRows.length) {
        nextRows[ch.row_index] = ch;
      }
    }
    return {
      screen: {
        cols: delta.cols,
        rows: delta.rows,
        cursor_row: delta.cursor_row,
        cursor_col: delta.cursor_col,
        rows_data: nextRows,
        scrollback_lines: delta.scrollback_lines !== undefined ? delta.scrollback_lines : []
      },
      revision: delta.revision,
      updatedRowCount: delta.changed_rows.length
    };
  }

  if (delta.revision === prevRevision && delta.changed_rows.length === 0) {
    if (
      prev.cursor_row === delta.cursor_row &&
      prev.cursor_col === delta.cursor_col &&
      delta.scrollback_lines === undefined
    ) {
      return {
        screen: prev,
        revision: prevRevision,
        updatedRowCount: 0
      };
    }
    return {
      screen: {
        cols: delta.cols,
        rows: delta.rows,
        cursor_row: delta.cursor_row,
        cursor_col: delta.cursor_col,
        rows_data: prev.rows_data,
        scrollback_lines: delta.scrollback_lines !== undefined
          ? delta.scrollback_lines
          : (prev.scrollback_lines ?? [])
      },
      revision: delta.revision,
      updatedRowCount: 0
    };
  }

  const patchedRows: TerminalRowDto[] = prev.rows_data.slice();
  let updated = 0;
  for (let i = 0; i < delta.changed_rows.length; i++) {
    const ch = delta.changed_rows[i];
    if (ch.row_index >= 0 && ch.row_index < patchedRows.length) {
      patchedRows[ch.row_index] = ch;
      updated += 1;
    }
  }
  return {
    screen: {
      cols: delta.cols,
      rows: delta.rows,
      cursor_row: delta.cursor_row,
      cursor_col: delta.cursor_col,
      rows_data: patchedRows,
      scrollback_lines: delta.scrollback_lines !== undefined
        ? delta.scrollback_lines
        : (prev.scrollback_lines ?? [])
    },
    revision: delta.revision,
    updatedRowCount: updated
  };
}

/**
 * Strict confirmation gate for destructive `git discard` actions:
 * requires typing either the exact target path or its exact basename (preserving literal trailing spaces).
 */
export function matchesGitDiscardConfirmation(targetPath: string, userInput: string): boolean {
  if (targetPath.length === 0 || userInput.length === 0 || targetPath.trim().length === 0) {
    return false;
  }
  if (userInput === targetPath) {
    return true;
  }
  const base = basenameOfPath(targetPath);
  return base.length > 0 && userInput === base;
}

/**
 * Extracts historical peer `@handle` aliases from `agent.labels['orbit.handle_aliases']`,
 * normalized without leading `@`, deduplicated, and excluding the agent's current active handle.
 */
export function parsePeerHandleAliases(agent: AgentCardDto): string[] {
  const labels = agent.labels;
  if (labels === undefined || labels === null) {
    return [];
  }
  const raw = labels['orbit.handle_aliases'];
  if (typeof raw !== 'string' || raw.trim().length === 0) {
    return [];
  }
  const currentLower = (agent.handle ?? '').trim().replace(/^@+/, '').toLowerCase();
  const seen = new Set<string>();
  const aliases: string[] = [];
  const parts = raw.split(',');
  for (let i = 0; i < parts.length; i++) {
    const clean = parts[i].trim().replace(/^@+/, '');
    const lower = clean.toLowerCase();
    if (clean.length === 0 || lower === currentLower || seen.has(lower)) {
      continue;
    }
    seen.add(lower);
    aliases.push(clean);
  }
  return aliases;
}

export function hasBoardCasConflict(editBaseRevision: number, liveRevision: number): boolean {
  return editBaseRevision >= 0 && liveRevision >= 0 && liveRevision !== editBaseRevision;
}

export function mergeBoardCasDraft(remoteContent: string, localDraft: string): string {
  if (remoteContent === localDraft) {
    return remoteContent;
  }
  return `<<<<<<< Local Draft\n${localDraft}\n=======\n${remoteContent}\n>>>>>>> Remote BOARD.md`;
}

/**
 * Exact parity with Desktop `worktree-handoff-modal.tsx`:
 * - Hard blocker (`!can_apply_cleanly && conflicts.length === 0`) always blocks execution.
 * - Untracked file conflict (`files.some(f => f.is_untracked && f.has_conflict)`) cannot be resolved by 3-way merge.
 * - Only tracked conflicts with no hard blocker can opt into `allowThreeWay`.
 */
export function evaluateWorktreeHandoffGuards(
  preview: WorktreeHandoffPreviewDto | null,
  handoffDirection: string,
  targetWorkspaceId: string | null,
  allowThreeWay: boolean,
  loadingPreview: boolean,
  executing: boolean
): OrbitHandoffGuardState {
  if (preview === null) {
    return {
      hasConflicts: false,
      hasHardBlocker: false,
      hasUntrackedConflict: false,
      canOfferThreeWay: false,
      canExecute: false
    };
  }
  const hasConflicts = preview.conflicts.length > 0;
  const hasHardBlocker = !preview.can_apply_cleanly && preview.conflicts.length === 0;
  let hasUntrackedConflict = false;
  for (let i = 0; i < preview.files.length; i++) {
    if (preview.files[i].is_untracked === true && preview.files[i].has_conflict === true) {
      hasUntrackedConflict = true;
      break;
    }
  }
  const canOfferThreeWay = hasConflicts && !hasUntrackedConflict && !hasHardBlocker;
  const creatingNewWorktree = handoffDirection === 'local_to_worktree' &&
    (targetWorkspaceId === null || targetWorkspaceId.trim().length === 0);
  const hasTransferableWork = preview.files.length > 0 || creatingNewWorktree;
  const canExecute = !loadingPreview &&
    !executing &&
    !hasHardBlocker &&
    !hasUntrackedConflict &&
    hasTransferableWork &&
    (!hasConflicts || (canOfferThreeWay && allowThreeWay));
  return {
    hasConflicts: hasConflicts,
    hasHardBlocker: hasHardBlocker,
    hasUntrackedConflict: hasUntrackedConflict,
    canOfferThreeWay: canOfferThreeWay,
    canExecute: canExecute
  };
}

/**
 * Formats a concise status/endpoint/error/command summary strictly from `WorkspaceScriptInfoDto`
 * fields (`last_error`, `proxy_url`, `port`, `command`). Note: `WorkspaceScriptInfoDto` carries
 * script runtime metadata rather than raw stdout logs.
 */
export function formatWorkspaceScriptStatusSummary(script: WorkspaceScriptInfoDto): string {
  const err = (script.last_error ?? '').trim();
  if (err.length > 0) {
    return err;
  }
  const url = (script.proxy_url ?? '').trim();
  if (url.length > 0) {
    return url;
  }
  if (script.port !== undefined && script.port !== null && script.port > 0) {
    return `:${script.port} · ${script.command}`;
  }
  return script.command;
}

export function formatWorkspaceScriptSummary(script: WorkspaceScriptInfoDto): string {
  return formatWorkspaceScriptStatusSummary(script);
}

/**
 * Result of strictly validating and merging a chunked continuation into an existing
 * `WorkspaceFileViewDto` (R2-P0-C).
 * Any non-text chunk (binary tail), ETag mismatch, zero/backward byte progress, or offset
 * discontinuity locks the file read-only (`truncated: true`, `writable: false`) so editing
 * can NEVER unlock on a partial/binary file and truncate source bytes on disk.
 */
export interface OrbitFileChunkMergeResult {
  ok: boolean;
  etagMismatch: boolean;
  binaryTail: boolean;
  readOnlyLocked: boolean;
  mergedView: WorkspaceFileViewDto;
  nextLoadedRawBytes: number;
}

function lockWorkspaceFileReadOnly(view: WorkspaceFileViewDto, loadedRawBytes: number): WorkspaceFileViewDto {
  return {
    host_id: view.host_id,
    cwd: view.cwd,
    path: view.path,
    resolved_path: view.resolved_path,
    language: view.language,
    content_kind: view.content_kind,
    mime_type: view.mime_type,
    content: view.content,
    size_bytes: view.size_bytes,
    truncated: true,
    etag: view.etag,
    mtime_unix_ms: view.mtime_unix_ms,
    writable: false,
    line_ending: view.line_ending,
    offset_bytes: 0,
    next_offset_bytes: loadedRawBytes,
    etag_mismatch: view.etag_mismatch,
    highlight_truncated: view.highlight_truncated,
    highlighted_lines: view.highlighted_lines,
    markdown_blocks: view.markdown_blocks
  };
}

export function mergeWorkspaceFileChunk(
  current: WorkspaceFileViewDto,
  currentLoadedRawBytes: number,
  chunk: WorkspaceFileViewDto,
  expectedHostId: string,
  expectedCwd: string,
  expectedPath: string,
  expectedEtag: string
): OrbitFileChunkMergeResult {
  const cleanExpectedEtag = expectedEtag.trim();
  const cleanChunkEtag = (chunk.etag ?? '').trim();
  if (chunk.etag_mismatch === true) {
    return {
      ok: false,
      etagMismatch: true,
      binaryTail: false,
      readOnlyLocked: true,
      mergedView: lockWorkspaceFileReadOnly(current, currentLoadedRawBytes),
      nextLoadedRawBytes: currentLoadedRawBytes
    };
  }
  const sameTarget =
    chunk.host_id === expectedHostId &&
    chunk.cwd === expectedCwd &&
    chunk.path === expectedPath;
  const sameEtag = cleanExpectedEtag.length > 0 && cleanChunkEtag === cleanExpectedEtag;
  const isText = chunk.content_kind === 'text';
  const chunkOffset = typeof chunk.offset_bytes === 'number' ? chunk.offset_bytes : -1;
  const chunkNextOffset = typeof chunk.next_offset_bytes === 'number' ? chunk.next_offset_bytes : -1;
  const totalSourceBytes = chunk.size_bytes > 0 ? chunk.size_bytes : current.size_bytes;
  const strictForwardProgress =
    chunkOffset === currentLoadedRawBytes &&
    chunkNextOffset > currentLoadedRawBytes &&
    chunkNextOffset <= totalSourceBytes;

  if (!sameTarget || !sameEtag || !isText || !strictForwardProgress) {
    return {
      ok: false,
      etagMismatch: !sameEtag && cleanExpectedEtag.length > 0 && cleanChunkEtag.length > 0,
      binaryTail: !isText,
      readOnlyLocked: true,
      mergedView: lockWorkspaceFileReadOnly(current, currentLoadedRawBytes),
      nextLoadedRawBytes: currentLoadedRawBytes
    };
  }

  const nextLoadedRawBytes = chunkNextOffset;
  const isCompleteText = chunk.truncated !== true && nextLoadedRawBytes === totalSourceBytes;
  const mergedView: WorkspaceFileViewDto = {
    host_id: current.host_id,
    cwd: current.cwd,
    path: current.path,
    resolved_path: current.resolved_path,
    language: current.language,
    content_kind: 'text',
    mime_type: current.mime_type,
    content: current.content + chunk.content,
    size_bytes: totalSourceBytes,
    truncated: !isCompleteText,
    etag: chunk.etag ?? current.etag,
    mtime_unix_ms: chunk.mtime_unix_ms ?? current.mtime_unix_ms,
    writable: current.writable !== false && chunk.writable !== false,
    line_ending: current.line_ending,
    offset_bytes: 0,
    next_offset_bytes: nextLoadedRawBytes,
    etag_mismatch: false,
    highlight_truncated: current.highlight_truncated,
    highlighted_lines: current.highlighted_lines,
    markdown_blocks: current.markdown_blocks
  };
  return {
    ok: true,
    etagMismatch: false,
    binaryTail: false,
    readOnlyLocked: false,
    mergedView: mergedView,
    nextLoadedRawBytes: nextLoadedRawBytes
  };
}

/**
 * Result of pre-clipping oversized source strings on safe UTF-16 surrogate boundaries BEFORE
 * JSON serialization across N-API (R2-P1-3), keeping 16 MiB single-line sync highlight `< 5 ms`.
 */
export interface OrbitSyncHighlightClipResult {
  clippedCode: string;
  preTruncated: boolean;
  totalLines: number;
  totalLinesExact: boolean;
  plainLineNumbers: number[];
}

const ORBIT_SYNC_HIGHLIGHT_LINE_UNITS_CAP: number = 4096;
const ORBIT_SYNC_HIGHLIGHT_TOTAL_UNITS_CAP: number = 128 * 1024;
const ORBIT_SYNC_HIGHLIGHT_MAX_SCAN_UNITS: number = 512 * 1024;

function sliceUtf16Safe(text: string, start: number, maxUnits: number): string {
  let end = Math.min(text.length, start + maxUnits);
  if (end > start && end < text.length) {
    const codeUnit = text.charCodeAt(end - 1);
    if (codeUnit >= 0xD800 && codeUnit <= 0xDBFF) {
      end -= 1;
    }
  }
  return text.slice(start, end);
}

export function clipCodeForSyncHighlightPreview(
  code: string,
  maxLines: number = 250
): OrbitSyncHighlightClipResult {
  if (code.length === 0) {
    return {
      clippedCode: '',
      preTruncated: false,
      totalLines: 0,
      totalLinesExact: true,
      plainLineNumbers: []
    };
  }
  const effectiveMaxLines = Math.max(1, Math.min(250, Math.floor(maxLines)));
  if (code.length <= ORBIT_SYNC_HIGHLIGHT_TOTAL_UNITS_CAP) {
    return {
      clippedCode: code,
      preTruncated: false,
      totalLines: -1,
      totalLinesExact: true,
      plainLineNumbers: []
    };
  }

  // R3-P1-3 / R4-P1-2 / R5-P1: Scan strictly within the bounded 512 KiB synchronous prefix
  // window (never scanning a full 16 MiB string):
  // - 16 MiB single-line bundles (no `\n` anywhere in 512 KiB) immediately degrade in O(1) to a
  //   single 4,096 B plain-text span (`totalLinesExact = false`), staying well under 5 ms.
  // - Multi-line files with any oversized line (including >= 65,536 chars on line 1 or mid-file)
  //   find its real `\n` terminator inside the 512 KiB scan budget, emit that line as a 4,096 B
  //   plain-text span, and continue extracting & syntax-highlighting subsequent lines up to 250.
  const maxScanEnd = Math.min(code.length, ORBIT_SYNC_HIGHLIGHT_MAX_SCAN_UNITS);
  let scannedComplete = maxScanEnd >= code.length;
  // R6-P1: Always slice the bounded scan window on a valid UTF-16 boundary so a surrogate pair
  // (e.g. `🚀`) straddling the 512 Ki boundary can never leave a lone high surrogate (`U+D83D`).
  const scanWindow = scannedComplete ? code : sliceUtf16Safe(code, 0, maxScanEnd);
  if (scanWindow.indexOf('\n') < 0) {
    return {
      clippedCode: sliceUtf16Safe(scanWindow, 0, ORBIT_SYNC_HIGHLIGHT_LINE_UNITS_CAP),
      preTruncated: true,
      totalLines: 1,
      totalLinesExact: scannedComplete,
      plainLineNumbers: [1]
    };
  }

  const parts: string[] = [];
  const plainLineNumbers: number[] = [];
  let pos = 0;
  let lineCount = 0;
  let capturedUnits = 0;
  let preTruncated = false;
  let budgetExhausted = false;

  while (pos < scanWindow.length) {
    if (!budgetExhausted && lineCount < effectiveMaxLines) {
      const remainingTotal = ORBIT_SYNC_HIGHLIGHT_TOTAL_UNITS_CAP - capturedUnits;
      if (remainingTotal <= 0) {
        budgetExhausted = true;
        preTruncated = true;
        continue;
      }
      const takeLimit = Math.min(ORBIT_SYNC_HIGHLIGHT_LINE_UNITS_CAP, remainingTotal);
      // R7-Nit: Keep even the internal newline-search probe strictly UTF-16 surrogate-safe so
      // zero intermediate slices anywhere in `clipCodeForSyncHighlightPreview` can ever be ill-formed.
      const probe = sliceUtf16Safe(scanWindow, pos, takeLimit + 2);
      const probeEnd = pos + probe.length;
      const relNl = probe.indexOf('\n');
      lineCount += 1;

      if (relNl >= 0) {
        const rawLineEnd = pos + relNl;
        const contentEnd = rawLineEnd > pos && scanWindow.charCodeAt(rawLineEnd - 1) === 13
          ? rawLineEnd - 1
          : rawLineEnd;
        const lineLen = contentEnd - pos;
        if (lineLen > takeLimit) {
          parts.push(sliceUtf16Safe(scanWindow, pos, takeLimit));
          plainLineNumbers.push(lineCount);
          preTruncated = true;
        } else {
          parts.push(scanWindow.slice(pos, contentEnd));
        }
        capturedUnits += parts[parts.length - 1].length;
        // R5-Nit-1: Always preserve the source `\n` terminator for every extracted line
        // (including when line 250 itself is an empty line `""`) so `render.rs` never drops
        // a trailing empty line at the 250-line preview boundary.
        parts.push('\n');
        capturedUnits += 1;
        pos = rawLineEnd + 1;
      } else if (probeEnd >= scanWindow.length) {
        const contentEnd = scanWindow.length > pos && scanWindow.charCodeAt(scanWindow.length - 1) === 13
          ? scanWindow.length - 1
          : scanWindow.length;
        const lineLen = contentEnd - pos;
        if (lineLen > takeLimit) {
          parts.push(sliceUtf16Safe(scanWindow, pos, takeLimit));
          plainLineNumbers.push(lineCount);
          preTruncated = true;
        } else {
          parts.push(scanWindow.slice(pos, contentEnd));
        }
        capturedUnits += parts[parts.length - 1].length;
        pos = scanWindow.length;
      } else {
        // Oversized line (> takeLimit without a newline in the 4 KiB probe): clip to plain text
        // and continue searching within the full 512 KiB `scanWindow` budget for its `\n` boundary.
        parts.push(sliceUtf16Safe(scanWindow, pos, takeLimit));
        plainLineNumbers.push(lineCount);
        preTruncated = true;
        capturedUnits += parts[parts.length - 1].length;
        const nextNl = scanWindow.indexOf('\n', probeEnd);
        if (nextNl < 0) {
          if (scanWindow.length < code.length) {
            scannedComplete = false;
          }
          pos = scanWindow.length;
          break;
        }
        parts.push('\n');
        capturedUnits += 1;
        pos = nextNl + 1;
      }
    } else {
      preTruncated = true;
      const nextNl = scanWindow.indexOf('\n', pos);
      lineCount += 1;
      if (nextNl < 0) {
        pos = scanWindow.length;
        break;
      }
      pos = nextNl + 1;
    }
  }

  if (!scannedComplete) {
    preTruncated = true;
  }

  return {
    clippedCode: parts.join(''),
    preTruncated: preTruncated,
    totalLines: lineCount,
    totalLinesExact: scannedComplete,
    plainLineNumbers: plainLineNumbers
  };
}

export interface OrbitProjectDirectoryGroupInput {
  id: string;
  primaryCwd: string;
  directories: string[];
}

function collectNormalizedGroupDirs(group: OrbitProjectDirectoryGroupInput): string[] {
  const dirs: string[] = [];
  const pushDir = (raw: string): void => {
    const clean = nonBlankPath(raw);
    if (clean.length === 0) {
      return;
    }
    const norm = normalizeAbsoluteCwd(clean);
    if (norm.length > 0 && dirs.indexOf(norm) < 0) {
      dirs.push(norm);
    }
  };
  pushDir(group.primaryCwd);
  for (let i = 0; i < group.directories.length; i++) {
    pushDir(group.directories[i]);
  }
  return dirs;
}

function isBareHomeProjectDir(normPath: string): boolean {
  if (normPath === '~' || normPath === '/' || normPath === '/root') {
    return true;
  }
  if (normPath.startsWith('/Users/')) {
    const rest = normPath.slice('/Users/'.length);
    return rest.length > 0 && rest.indexOf('/') < 0;
  }
  if (normPath.startsWith('/home/')) {
    const rest = normPath.slice('/home/'.length);
    return rest.length > 0 && rest.indexOf('/') < 0;
  }
  return false;
}

/**
 * Exact parity with `crates/orbit-client-core/src/sidebar.rs::matches_project_directory` (line 177):
 * matches exact/equivalent paths AND legacy `/worktrees/<repoBase>-` worktree naming.
 */
function matchesSidebarProjectDirectory(groupDirs: string[], candidateNorm: string): boolean {
  if (candidateNorm.length === 0) {
    return false;
  }
  for (let i = 0; i < groupDirs.length; i++) {
    const dir = groupDirs[i];
    if (dir === candidateNorm || cwdPathsEquivalent(dir, candidateNorm, null)) {
      return true;
    }
    const repoBase = basenameOfPath(dir);
    if (
      repoBase.length > 0 &&
      repoBase !== '~' &&
      repoBase !== '/' &&
      candidateNorm.indexOf(`/worktrees/${repoBase}-`) >= 0
    ) {
      return true;
    }
  }
  return false;
}

function pathIsInsideNormDirectory(normDir: string, normPath: string): boolean {
  if (normDir.length === 0 || normPath.length === 0 || isBareHomeProjectDir(normDir)) {
    return false;
  }
  if (normPath === normDir || cwdPathsEquivalent(normDir, normPath, null)) {
    return true;
  }
  return normPath.startsWith(`${normDir}/`);
}

/**
 * Compare two strings in Unicode scalar value (`codePointAt`) order, which is mathematically
 * identical to Rust `str::cmp` (UTF-8 lexicographical byte order) — avoiding UTF-16 surrogate
 * inversions such as `🚀` (`0xD83D < 0xFF21` in UTF-16, but `U+1F680 > U+FF21` in UTF-8) (`R5-Nit-2`).
 */
export function compareUnicodeCodePoints(a: string, b: string): number {
  let i = 0;
  let j = 0;
  const lenA = a.length;
  const lenB = b.length;
  while (i < lenA && j < lenB) {
    const cpA = a.codePointAt(i) ?? 0;
    const cpB = b.codePointAt(j) ?? 0;
    if (cpA !== cpB) {
      return cpA < cpB ? -1 : 1;
    }
    i += cpA > 0xFFFF ? 2 : 1;
    j += cpB > 0xFFFF ? 2 : 1;
  }
  if (i < lenA) {
    return 1;
  }
  if (j < lenB) {
    return -1;
  }
  return 0;
}

function isCanonicalGroupKeyLess(
  candPrimary: string,
  candId: string,
  bestPrimary: string,
  bestId: string
): boolean {
  const primaryCmp = compareUnicodeCodePoints(candPrimary, bestPrimary);
  if (primaryCmp !== 0) {
    return primaryCmp < 0;
  }
  return compareUnicodeCodePoints(candId, bestId) < 0;
}

/**
 * Authoritative single-owner project-to-workspace matcher mirroring
 * `crates/orbit-client-core/src/sidebar.rs::resolve_workspace_project_group_index` verbatim (R3-P1-2 / R4-Nit):
 * 1. Computes each workspace's single authoritative root (`project_root ?? source_cwd ?? cwd`).
 * 2. Matches `matchesSidebarProjectDirectory` on `wsRoot` first, then falls back to
 *    `matchesSidebarProjectDirectory` on `ws.cwd`, then longest enclosing directory prefix on `wsRoot`.
 * 3. Breaks any equal-score tie deterministically by lexicographically smallest
 *    `(normalizeAbsoluteCwd(primaryCwd), id)`, completely independent of UI display sort order.
 * 4. Assigns every workspace (active or archived) to AT MOST ONE project group.
 */
export function resolveAuthoritativeProjectWorkspaces(
  workspaces: WorkspaceDto[],
  hostGroups: OrbitProjectDirectoryGroupInput[],
  targetGroupId: string
): WorkspaceDto[] {
  if (workspaces.length === 0 || hostGroups.length === 0 || targetGroupId.trim().length === 0) {
    return [];
  }
  const groupDirsList: string[][] = [];
  const groupPrimaryList: string[] = [];
  let targetIndex = -1;
  for (let g = 0; g < hostGroups.length; g++) {
    groupDirsList.push(collectNormalizedGroupDirs(hostGroups[g]));
    groupPrimaryList.push(normalizeAbsoluteCwd(nonBlankPath(hostGroups[g].primaryCwd)));
    if (hostGroups[g].id === targetGroupId) {
      targetIndex = g;
    }
  }
  if (targetIndex < 0) {
    return [];
  }

  const out: WorkspaceDto[] = [];
  for (let i = 0; i < workspaces.length; i++) {
    const ws = workspaces[i];
    const explicitProjectRoot = nonBlankPath(ws.project_root);
    const sourceCwd = nonBlankPath(ws.source_cwd);
    const wsCwd = nonBlankPath(ws.cwd);
    const rawRoot = explicitProjectRoot.length > 0
      ? explicitProjectRoot
      : (sourceCwd.length > 0 ? sourceCwd : wsCwd);
    const normRoot = normalizeAbsoluteCwd(rawRoot);
    const normCwd = normalizeAbsoluteCwd(wsCwd);
    if (normRoot.length === 0 && normCwd.length === 0) {
      continue;
    }

    let winnerIdx = -1;
    // Pass 1: `matches_project_directory` on authoritative `ws_root` (canonical tie-break)
    if (normRoot.length > 0) {
      for (let g = 0; g < groupDirsList.length; g++) {
        if (matchesSidebarProjectDirectory(groupDirsList[g], normRoot)) {
          if (
            winnerIdx < 0 ||
            isCanonicalGroupKeyLess(
              groupPrimaryList[g],
              hostGroups[g].id,
              groupPrimaryList[winnerIdx],
              hostGroups[winnerIdx].id
            )
          ) {
            winnerIdx = g;
          }
        }
      }
    }
    // Pass 2: `matches_project_directory` on `ws.cwd` (canonical tie-break)
    if (winnerIdx < 0 && normCwd.length > 0) {
      for (let g = 0; g < groupDirsList.length; g++) {
        if (matchesSidebarProjectDirectory(groupDirsList[g], normCwd)) {
          if (
            winnerIdx < 0 ||
            isCanonicalGroupKeyLess(
              groupPrimaryList[g],
              hostGroups[g].id,
              groupPrimaryList[winnerIdx],
              hostGroups[winnerIdx].id
            )
          ) {
            winnerIdx = g;
          }
        }
      }
    }
    // Pass 3: longest enclosing directory prefix on `ws_root` (canonical tie-break on equal len)
    if (winnerIdx < 0 && normRoot.length > 0) {
      let bestLen = -1;
      for (let g = 0; g < groupDirsList.length; g++) {
        const dirs = groupDirsList[g];
        let groupBestLen = -1;
        for (let d = 0; d < dirs.length; d++) {
          const dir = dirs[d];
          if (pathIsInsideNormDirectory(dir, normRoot) && dir.length > groupBestLen) {
            groupBestLen = dir.length;
          }
        }
        if (groupBestLen >= 0) {
          if (
            groupBestLen > bestLen ||
            (groupBestLen === bestLen &&
              (winnerIdx < 0 ||
                isCanonicalGroupKeyLess(
                  groupPrimaryList[g],
                  hostGroups[g].id,
                  groupPrimaryList[winnerIdx],
                  hostGroups[winnerIdx].id
                )))
          ) {
            bestLen = groupBestLen;
            winnerIdx = g;
          }
        }
      }
    }

    if (winnerIdx === targetIndex) {
      out.push(ws);
    }
  }
  return out;
}

// --- PR-6 Settings & Tier-2 Extensions DTOs ---

export interface UsageDailyPointDto {
  date: string;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens?: number;
  cost_usd: number;
  turns: number;
}

export interface UsageModelBreakdownDto {
  provider: string;
  model: string;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens?: number;
  cost_usd: number;
  turns: number;
}

export interface UsageProjectBreakdownDto {
  workspace_cwd: string;
  cost_usd: number;
  total_tokens: number;
  turns: number;
}

export interface QuotaDepletionForecastDto {
  provider: string;
  account_slot_id?: string | null;
  window_label: string;
  remaining_percent: number;
  burn_rate_pct_per_hour: number;
  estimated_depletion_secs?: number | null;
  resets_in_secs?: number | null;
  likely_to_exhaust_before_reset: boolean;
}

export interface UsageInsightsSnapshotDto {
  days: number;
  total_cost_usd: number;
  total_cache_savings_usd: number;
  total_input_tokens: number;
  total_output_tokens: number;
  total_cache_read_tokens: number;
  total_cache_write_tokens?: number;
  total_turns: number;
  daily: UsageDailyPointDto[];
  by_model: UsageModelBreakdownDto[];
  by_project: UsageProjectBreakdownDto[];
  forecasts: QuotaDepletionForecastDto[];
}

export interface McpTransportKindDto {
  kind: string; // 'stdio' | 'streamable_http'
  command?: string;
  args?: string[];
  url?: string;
  header_keys?: string[];
}

export interface McpToolSummaryDto {
  name: string;
  description: string;
}

export interface McpProbeResultDto {
  ok: boolean;
  server_name?: string | null;
  server_version?: string | null;
  protocol_version?: string | null;
  tools: McpToolSummaryDto[];
  latency_ms: number;
  error?: string | null;
  probed_at_ms: number;
}

export interface ExternalMcpServerRecordDto {
  id: string;
  name: string;
  scope: string;
  transport: McpTransportKindDto;
  env_keys: string[];
  masked_env: Record<string, string>;
  masked_headers: Record<string, string>;
  enabled: boolean;
  editable: boolean;
  source_path: string;
  last_probe?: McpProbeResultDto | null;
}

export interface ProjectMemoryItemDto {
  id: string;
  workspace_root: string;
  title: string;
  content: string;
  category: string; // 'architecture' | 'convention' | 'debugging' | 'workflow' | 'decision' | 'preference'
  status: string; // 'hypothesis' | 'confirmed' | 'needs_revalidation'
  confidence: number;
  file_paths: string[];
  tags: string[];
  source_provider?: string | null;
  source_agent_id?: string | null;
  source_path?: string | null;
  access_count: number;
  created_at_ms: number;
  updated_at_ms: number;
  last_accessed_ms: number;
}

export interface OrbitPluginCapabilitiesDto {
  fs_read_globs: string[];
  http_domains: string[];
  hook_events: string[];
  max_fuel?: number | null;
  max_memory_bytes?: number | null;
}

export interface OrbitPluginMcpOpDto {
  name: string;
  description: string;
}

export interface OrbitPluginUiSlotDeclDto {
  slot: string;
  title: string;
}

export interface OrbitPluginManifestDto {
  id: string;
  name: string;
  version: string;
  description: string;
  author?: string | null;
  wasm_entry: string;
  capabilities: OrbitPluginCapabilitiesDto;
  mcp_ops: OrbitPluginMcpOpDto[];
  ui_slots: OrbitPluginUiSlotDeclDto[];
}

export interface InstalledPluginDto {
  manifest: OrbitPluginManifestDto;
  enabled: boolean;
}

export interface SandboxPolicyDto {
  mode: string; // 'off' | 'workspace_write' | 'strict_read_only'
  writable_roots: string[];
  denied_read_paths: string[];
  allow_network: boolean;
  allowed_domains: string[];
  denied_domains: string[];
}

export interface GuardianPolicyConfigDto {
  enabled: boolean;
  auto_approve_max_risk: string; // 'low' | 'medium' | 'high' | 'critical'
  use_ai_classifier_for_medium: boolean;
  classifier_timeout_ms: number;
  allow_read_only_tools: boolean;
  allow_workspace_tests: boolean;
  blocked_command_patterns: string[];
  trusted_command_prefixes: string[];
  llm_tier2_enabled: boolean;
  llm_provider?: string | null;
  llm_model?: string | null;
  llm_timeout_ms: number;
}

export interface PermissionRuleRecordDto {
  id: string;
  scope_kind: string; // 'host' | 'project'
  project_cwd?: string | null;
  provider?: string | null;
  tool_kind: string; // 'any' | 'shell_command' | 'file_write' | 'mcp_tool' | 'network' | 'subagent'
  pattern_kind: string; // 'prefix' | 'exact' | 'glob' | 'regex'
  pattern: string;
  decision: string; // 'allow' | 'deny' | 'ask'
  source: string;
  note?: string | null;
  created_at: string;
  last_matched_at?: string | null;
  match_count: number;
}

export interface UpsertPermissionRuleInputDto {
  id?: string | null;
  scope_kind: string;
  project_cwd?: string | null;
  provider?: string | null;
  tool_kind: string;
  pattern_kind: string;
  pattern: string;
  decision: string;
  source: string;
  note?: string | null;
}

export interface AcpAgentTestResultDto {
  agent_id: string;
  ok: boolean;
  latency_ms?: number | null;
  protocol_version?: string | null;
  server_name?: string | null;
  server_version?: string | null;
  error?: string | null;
}

export interface TaskRoleRuleDto {
  role: string;
  enabled: boolean;
  preferred_providers: string[];
  preferred_models: string[];
  effort?: string | null;
  mode?: string | null;
  prefer_distinct_family: boolean;
  fan_out: number;
  fallback_to_parent: boolean;
}

export interface ProjectRoutePinDto {
  workspace_cwd: string;
  role?: string | null;
  provider: string;
  model?: string | null;
  account_slot_id?: string | null;
  strictness: string;
}

export interface ModelRouteOverrideDto {
  provider: string;
  model?: string | null;
  effort?: string | null;
}

export interface TaskRoutingPolicyDto {
  version: number;
  enabled: boolean;
  preset: string;
  orchestrator_model?: ModelRouteOverrideDto | null;
  executor_model?: ModelRouteOverrideDto | null;
  role_rules: TaskRoleRuleDto[];
  project_pins: ProjectRoutePinDto[];
}

export interface EffectiveTaskRouteDto {
  role: string;
  role_label: string;
  resolved_provider?: string | null;
  resolved_model?: string | null;
  effort?: string | null;
  mode?: string | null;
  account_slot_id?: string | null;
  fan_out_count: number;
  prefer_distinct_family: boolean;
  reason: string;
  reason_detail: string;
}

export interface RecommendedRoutingSourceInfoDto {
  source: string;
  revision: string;
  manifest_updated_at?: string | null;
  fetched_at?: string | null;
  source_url?: string | null;
  notes?: string | null;
}

export interface TaskRoutingPolicySnapshotDto {
  policy: TaskRoutingPolicyDto;
  effective_routes: EffectiveTaskRouteDto[];
  ready_provider_count: number;
  distinct_family_count: number;
  recommended_source?: RecommendedRoutingSourceInfoDto | null;
}

export interface CliHarnessStatusDto {
  harness_id: string;
  provider?: string | null;
  acp_agent_id?: string | null;
  display_name: string;
  binary_name: string;
  installed: boolean;
  executable_path?: string | null;
  installed_version?: string | null;
  update_method: string;
  can_update: boolean;
  update_command_preview?: string | null;
  install_hint?: string | null;
}

export interface CliHarnessUpdateItemResultDto {
  harness_id: string;
  provider?: string | null;
  acp_agent_id?: string | null;
  display_name: string;
  status: string;
  previous_version?: string | null;
  new_version?: string | null;
  command_preview?: string | null;
  summary?: string | null;
  error?: string | null;
  duration_ms: number;
}

export interface CliHarnessUpdateReportDto {
  results: CliHarnessUpdateItemResultDto[];
  upgraded_count: number;
  up_to_date_count: number;
  failed_count: number;
  skipped_count: number;
  models_refreshed: boolean;
}

export interface ProviderAccountSlotDto {
  slot_id: string;
  provider: string;
  label: string;
  isolation_kind: string;
  principal_hash?: string | null;
  account_email?: string | null;
  is_system_default?: boolean;
  is_default: boolean;
  auth_state: string;
  cooldown_until?: string | null;
  created_at: string;
  last_used_at?: string | null;
}

export interface ProviderMultiAccountCapabilityDto {
  provider: string;
  supported: boolean;
  max_slots: number;
  isolation_kind: string;
  supported_isolation_kinds?: string[];
  reason?: string | null;
  alternatives: string[];
}

export interface AccountFailoverPolicyDto {
  mode: string;
  opt_in_confirmed: boolean;
  max_burst_retries: number;
  spare_probe_interval_secs: number;
}

export interface FailoverCandidateSummaryDto {
  slot_id: string;
  label: string;
  remaining_percent?: number | null;
  resets_at?: string | null;
}

export interface ConversationFailoverStateDto {
  agent_id: string;
  provider: string;
  current_slot_id?: string | null;
  status: string;
  epoch: number;
  generation: number;
  burst_retries: number;
  pending_msg_id?: string | null;
  candidates: FailoverCandidateSummaryDto[];
  earliest_reset_at?: string | null;
  partial_turn_summary?: string | null;
  detail?: string | null;
  default_credential_changed?: boolean;
  detected_default_account?: string | null;
  updated_at: string;
}

export interface AccountLoginSessionDto {
  session_id: string;
  provider: string;
  slot_id: string;
  label: string;
  isolation_kind: string;
  status: string;
  auth_url?: string | null;
  device_code?: string | null;
  expects_code_input?: boolean;
  account_email?: string | null;
  duplicate_of_slot_id?: string | null;
  detail?: string | null;
  updated_at: string;
}

export const WORKSPACE_CONFLICT_IDLE_DECAY_MS: number = 30 * 60 * 1000;

function isAsciiLetter(code: number): boolean {
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function hasWindowsDrivePrefix(path: string): boolean {
  return path.length >= 2 && isAsciiLetter(path.charCodeAt(0)) && path.charAt(1) === ':';
}

export function normalizeConflictFilePath(raw: string): string {
  let trimmed = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const lowerPrefix = trimmed.slice(0, 8).toLowerCase();
  if (lowerPrefix === '\\\\?\\unc\\') {
    trimmed = '\\\\' + trimmed.slice(8);
  } else if (trimmed.startsWith('\\\\?\\')) {
    trimmed = trimmed.slice(4);
  }
  const isUnc = trimmed.startsWith('\\\\') || trimmed.startsWith('//');
  let norm = trimmed.replace(/\\/g, '/');
  while (norm.indexOf('//') >= 0) {
    norm = norm.replace(/\/\//g, '/');
  }
  if (isUnc && norm.startsWith('/')) {
    norm = '/' + norm;
  }
  while (norm.startsWith('./')) {
    norm = norm.slice(2);
  }
  while (norm.length > 1 && norm.endsWith('/')) {
    const isDriveRoot = norm.length === 3 && hasWindowsDrivePrefix(norm) && norm.charAt(2) === '/';
    if (isDriveRoot || norm === '//') {
      break;
    }
    norm = norm.slice(0, norm.length - 1);
  }
  return norm;
}

export function conflictFilePathKey(raw: string, caseInsensitive: boolean = false): string {
  const norm = normalizeConflictFilePath(raw);
  if (norm.length === 0) {
    return '';
  }
  const isWinAbs = norm.startsWith('//') || hasWindowsDrivePrefix(norm);
  return (caseInsensitive || isWinAbs) ? norm.toLowerCase() : norm;
}

export function shortConflictFileLabel(path: string, rootCwd: string): string {
  const normPath = normalizeConflictFilePath(path);
  if (normPath.length === 0) {
    return '';
  }
  const normRoot = normalizeConflictFilePath(rootCwd);
  if (normRoot.length > 0) {
    const caseFold = (hasWindowsDrivePrefix(normPath) || normPath.startsWith('//')) &&
      (hasWindowsDrivePrefix(normRoot) || normRoot.startsWith('//'));
    if (normPath === normRoot || (caseFold && normPath.toLowerCase() === normRoot.toLowerCase())) {
      return '.';
    }
    const prefix = normRoot === '/' || normRoot.endsWith('/') ? normRoot : `${normRoot}/`;
    if (caseFold) {
      if (normPath.toLowerCase().startsWith(prefix.toLowerCase())) {
        const rel = normPath.slice(prefix.length);
        return rel.length > 0 ? rel : '.';
      }
    } else if (normPath.startsWith(prefix)) {
      const rel = normPath.slice(prefix.length);
      return rel.length > 0 ? rel : '.';
    }
  }
  return normPath;
}

export function computeActiveWorkspaceConflicts(
  events: WorkspaceEventRecordDto[],
  boardResetSeq: number = 0,
  nowMs?: number,
  allPeersIdle: boolean = false
): WorkspaceEventRecordDto[] {
  if (events.length === 0) {
    return [];
  }
  let effectiveResetSeq = boardResetSeq;
  let globalResolvedSeq = 0;
  const resolvedByPath: Map<string, number> = new Map<string, number>();

  for (let i = 0; i < events.length; i++) {
    const ev = events[i];
    if (ev.kind === 'board_updated' && ev.summary.startsWith('Reset Shared Board') && ev.seq > effectiveResetSeq) {
      effectiveResetSeq = ev.seq;
    }
  }

  for (let i = 0; i < events.length; i++) {
    const ev = events[i];
    if (ev.seq <= effectiveResetSeq || ev.kind !== 'conflict_resolved') {
      continue;
    }
    const rawPath = ev.file_path !== undefined && ev.file_path !== null ? ev.file_path : '';
    const key = conflictFilePathKey(rawPath, false);
    if (key.length === 0) {
      if (ev.seq > globalResolvedSeq) {
        globalResolvedSeq = ev.seq;
      }
    } else {
      const prev = resolvedByPath.get(key) ?? 0;
      if (ev.seq > prev) {
        resolvedByPath.set(key, ev.seq);
      }
    }
  }

  const cutoffSeq = Math.max(effectiveResetSeq, globalResolvedSeq);
  const effectiveNowMs = nowMs !== undefined ? nowMs : Date.now();
  const hasIdleCutoff = allPeersIdle && effectiveNowMs > 0;
  const idleCutoffMs = hasIdleCutoff ? Math.max(0, effectiveNowMs - WORKSPACE_CONFLICT_IDLE_DECAY_MS) : 0;

  const latestByKey: Map<string, WorkspaceEventRecordDto> = new Map<string, WorkspaceEventRecordDto>();
  for (let i = 0; i < events.length; i++) {
    const ev = events[i];
    if (ev.kind !== 'conflict_warning' || ev.seq <= cutoffSeq) {
      continue;
    }
    if (hasIdleCutoff) {
      const evMs = Date.parse(ev.created_at);
      if (!Number.isNaN(evMs) && evMs < idleCutoffMs) {
        continue;
      }
    }
    const rawPath = ev.file_path !== undefined && ev.file_path !== null ? ev.file_path : '';
    const pathKey = conflictFilePathKey(rawPath, false);
    if (pathKey.length > 0) {
      const resolvedSeq = resolvedByPath.get(pathKey);
      if (resolvedSeq !== undefined && resolvedSeq > ev.seq) {
        continue;
      }
    }
    const dedupKey = pathKey.length > 0 ? pathKey : `__seq_${ev.seq}`;
    const existing = latestByKey.get(dedupKey);
    if (existing === undefined || ev.seq > existing.seq) {
      latestByKey.set(dedupKey, ev);
    }
  }

  const result: WorkspaceEventRecordDto[] = [];
  latestByKey.forEach((value: WorkspaceEventRecordDto): void => {
    result.push(value);
  });
  result.sort((a: WorkspaceEventRecordDto, b: WorkspaceEventRecordDto): number => b.seq - a.seq);
  return result;
}

export interface HarmonyPlanShelfState {
  visible: boolean;
  done: number;
  skipped: number;
  total: number;
  allSettled: boolean;
  hasFailed: boolean;
  hasRunning: boolean;
  canDismiss: boolean;
  isFromPreviousTurn: boolean;
  versionKey: string;
}

export function evaluatePlanShelfState(
  steps: SessionPlanStepDto[],
  latestTurnAnchorSeq: number | null,
  isTurnBusy: boolean,
  dismissedVersionKey: string,
  hasPendingDecisions: boolean
): HarmonyPlanShelfState {
  const total = steps.length;
  if (total === 0) {
    return {
      visible: false,
      done: 0,
      skipped: 0,
      total: 0,
      allSettled: false,
      hasFailed: false,
      hasRunning: false,
      canDismiss: true,
      isFromPreviousTurn: false,
      versionKey: ''
    };
  }

  let completed = 0;
  let skipped = 0;
  let hasFailed = false;
  let hasInProgress = false;
  let latestSeq = steps[0].updated_seq;
  const keyParts: string[] = [];

  for (let i = 0; i < total; i++) {
    const step = steps[i];
    if (step.updated_seq > latestSeq) {
      latestSeq = step.updated_seq;
    }
    if (step.status === 'completed') {
      completed += 1;
    } else if (step.status === 'skipped') {
      skipped += 1;
    } else if (step.status === 'failed') {
      hasFailed = true;
    } else if (step.status === 'in_progress') {
      hasInProgress = true;
    }
    keyParts.push(`${step.id}:${step.status}:${step.updated_seq}`);
  }

  const done = completed + skipped;
  const allSettled = done === total;
  const isFromPreviousTurn =
    latestTurnAnchorSeq !== null &&
    (latestTurnAnchorSeq === 0 ? latestSeq > 0 : latestSeq < latestTurnAnchorSeq);
  const canDismiss = allSettled || !isTurnBusy || isFromPreviousTurn;
  const versionKey = keyParts.join('|');
  const retiredByNextTurn = allSettled && isFromPreviousTurn;
  const keptDismissed =
    dismissedVersionKey.length > 0 &&
    dismissedVersionKey === versionKey &&
    (canDismiss || allSettled);
  const visible = !hasPendingDecisions && !retiredByNextTurn && !keptDismissed;
  const hasRunning = hasInProgress && isTurnBusy && !isFromPreviousTurn;

  return {
    visible: visible,
    done: done,
    skipped: skipped,
    total: total,
    allSettled: allSettled,
    hasFailed: hasFailed,
    hasRunning: hasRunning,
    canDismiss: canDismiss,
    isFromPreviousTurn: isFromPreviousTurn,
    versionKey: versionKey
  };
}
