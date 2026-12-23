import { CustomSessionModeDto } from './OrbitCommonDto';
import { ProviderModelSpecDto } from './OrbitComposerDto';

export interface CloudSyncStatusDto {
  state: string; // 'signed_out' | 'locked' | 'ready' | 'syncing' | 'error'
  provider: string;
  server_configured: boolean;
  server_url_override: string | null;
  effective_server_url: string | null;
  auth_provider: string | null;
  account_id: string | null;
  account_login: string | null;
  account_name: string | null;
  account_avatar_url: string | null;
  remote_vault_exists: boolean;
  auto_sync_enabled: boolean;
  instant_unlock_enabled?: boolean;
  last_synced_at_ms: number | null;
  last_vault_revision: number;
  synced_host_count: number;
  synced_project_count: number;
  last_error: string | null;
  last_error_kind?: string | null;
  retry_after_unix_ms?: number | null;
}

export interface CloudAuthFlowStartDto {
  flow_id: string;
  poll_secret: string;
  provider: string; // 'github' | 'google'
  authorize_url: string;
  expires_in_secs: number;
  interval_secs: number;
}

export interface CloudAuthFlowPollDto {
  status: string; // 'pending' | 'slow_down' | 'expired' | 'denied' | 'authorized'
  interval_secs?: number | null;
  error?: string | null;
  sync_status?: CloudSyncStatusDto | null;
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
  subagent_stall_warn_secs?: number;
  subagent_stall_pause_secs?: number;
  subagent_loop_warn_threshold?: number;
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

export type PushPreferenceField = 'enabled' | 'permissions' | 'turns' | 'errors' | 'goals' | 'timers' | 'preview';

export interface HostPushPreferencesDto extends PushPreferencesDto {
  quiet_hours_enabled: boolean;
  quiet_start_hour: number;
  quiet_end_hour: number;
  push_gateway_url?: string;
  has_gateway_auth_token: boolean;
}

export interface PushTestResultDto {
  attempted: number;
  delivered: number;
  detail: string;
}

export interface PushDevicesSnapshotDto {
  preferences: HostPushPreferencesDto;
}

export interface UpdatePushPreferencesRequestDto {
  preferences: HostPushPreferencesDto;
  keep_existing_gateway_token: boolean;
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
  auth_status?: string | null;
  can_guided_login?: boolean;
  login_hint?: string | null;
  can_install?: boolean;
  install_method?: string;
  install_preview?: string | null;
  requires_runtime_bootstrap?: boolean;
  managed_by_orbit?: boolean;
  can_uninstall?: boolean;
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

export interface ProviderLoginMethodOptionDto {
  id: string;
  label: string;
  isolation_kind: string;
  accepts_code_input?: boolean;
  requires_plugin?: string | null;
  is_custom?: boolean;
}

export interface ProviderMultiAccountCapabilityDto {
  provider: string;
  supported: boolean;
  max_slots: number;
  isolation_kind: string;
  supported_isolation_kinds?: string[];
  reason?: string | null;
  alternatives: string[];
  login_methods?: ProviderLoginMethodOptionDto[];
}

export interface AccountFailoverPolicyDto {
  mode: string;
  opt_in_confirmed: boolean;
  max_burst_retries: number;
  spare_probe_interval_secs: number;
  new_session_strategy?: string;
  slot_roles?: Record<string, string>;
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
  pending_switch_slot_id?: string | null;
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
