import {
  ConditionalTimerRecordDto,
  GoalRunRecordDto,
  MonitorWatchRecordDto,
  ScheduleSpecDto,
  WorkflowRunRecordDto
} from './OrbitAutomationsDto';
import {
  AgentCardDto,
  ProviderQuotaDto,
  ProviderSubagentDescriptorDto,
  WorkspaceDto
} from './OrbitCommonDto';
import { ModelsByProviderDto, ProviderModelCatalogDto } from './OrbitComposerDto';
import {
  AccountFailoverPolicyDto,
  AccountLoginSessionDto,
  AcpAgentAvailabilityDto,
  AgentProfileDto,
  ArtifactSummaryDto,
  ConnectedHostSummaryDto,
  ConversationFailoverStateDto,
  EffectiveTaskRouteDto,
  KeepAwakeStatusDto,
  ManagedSkillRecordDto,
  OrchestrationConfigDto,
  OrchestrationSkillInfoDto,
  ProviderAccountSlotDto,
  ProviderMultiAccountCapabilityDto,
  TaskRoutingPolicyDto
} from './OrbitSettingsDto';
import { PendingPermissionSummaryDto } from './OrbitStageDto';
import {
  GitReposInspectionDto,
  TerminalSummaryDto,
  WorkspaceBoardSnapshotDto,
  WorkspaceEventRecordDto,
  WorkspaceOrganizeEventDto,
  WorkspaceScriptInfoDto
} from './OrbitWorkspaceDto';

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
  supports_cli_install?: boolean;
  supports_command_kernel_v2?: boolean;
  is_local?: boolean;
  mesh_participate?: boolean;
}

export interface LocalBootstrapStatusDto {
  stage: string;
  error?: string | null;
  opted_out?: boolean;
}

export interface FleetOverviewDto {
  revision: number;
  total_pending_approvals: number;
  hosts: HostCardDto[];
  projects: ClientProjectDto[];
  project_order?: string[];
  local_bootstrap?: LocalBootstrapStatusDto;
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
  deleted_projects?: Record<string, number>;
  project_order: string[];
  project_sort_mode?: string | null;
  updated_at_ms: number;
}

export interface ProviderReadinessInfoDto {
  kind: string;
  display_name: string;
  installed: boolean;
  executable_path?: string | null;
  auth_status: string;
  install_hint: string;
  login_hint: string;
}

export interface CliHarnessInstallJobDto {
  job_id: string;
  harness_id: string;
  display_name: string;
  stage: string;
  progress_pct?: number | null;
  bytes_downloaded?: number;
  bytes_total?: number | null;
  stage_detail?: string | null;
  installed_version?: string | null;
  executable_path?: string | null;
  user_bin_link?: string | null;
  can_guided_login?: boolean;
  error?: string | null;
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
  provider_readiness?: ProviderReadinessInfoDto[];
  cli_install_jobs?: CliHarnessInstallJobDto[];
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
