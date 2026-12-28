import type { InvokeArgs, InvokeOptions } from "@tauri-apps/api/core";

export type { ParsedVoiceRpcError } from "../voice-audio-pcm.ts";
export type { SessionTier } from "../session-tier.ts";
export type { PromptDispatchMode } from "../agent-status.ts";

export type ForegroundTurnPhase = "thinking" | "working" | "responding" | "compacting";

export type AgentActivityState =
  | "idle"
  | "initializing"
  | "thinking"
  | "working"
  | "awaiting_permission"
  | "waiting_for_subagent"
  | "waiting_for_background_task"
  | "waiting_for_timer"
  | "waiting_for_goal"
  | "error"
  | "closed";

export type AgentStatus =
  | { state: "initializing" }
  | { state: "idle" }
  | { state: "running"; turn_id?: string }
  | { state: "autonomous_wakeup"; turn_id?: string; source?: string }
  | { state: "waiting"; turn_id?: string | null; waiting_on?: AgentWaitingSummary }
  | { state: "awaiting_permission"; turn_id?: string; request_id?: string }
  | { state: "error"; message?: string; recoverable?: boolean }
  | { state: "closed" };

export interface BriefingGoalSnapshot {
  host_id: string;
  host_name: string;
  agent_id: string;
  goal_id: string;
  status: string;
  objective: string;
  updated_at_ms: number;
}

export type ProviderKind =
  | "antigravity"
  | "codex"
  | "claude_code"
  | "opencode"
  | "gemini_cli"
  | "cursor_agent"
  | "copilot"
  | "goose"
  | "pi"
  | "kimi"
  | "cline"
  | "mistral_vibe"
  | "augment"
  | "dsh"
  | "acp";

export interface ProviderMeta {
  readonly id: ProviderKind;
  readonly label: string;
  readonly shortLabel: string;
  readonly bin: string;
}

export type AcpAgentSource = "builtin_catalog" | "remote_registry" | "custom";

export interface SystemAudioInputDevice {
  name: string;
  is_default: boolean;
  transport?: string | null;
}

export type ZoomSource = "startup" | "menu" | "shortcut" | "settings";

export interface UiZoomState {
  zoom_percent: number;
  min_percent: number;
  max_percent: number;
  step_percent: number;
}

export interface UiZoomChangedPayload extends UiZoomState {
  source: ZoomSource;
}

export interface AcpAgentSpec {
  id: string;
  name: string;
  description: string;
  command: string;
  args: string[];
  env: Record<string, string>;
  install_hint?: string | null;
  homepage?: string | null;
  version?: string | null;
  source: AcpAgentSource;
  enabled: boolean;
}

export interface AcpAgentAvailability {
  spec: AcpAgentSpec;
  installed: boolean;
  resolved_path?: string | null;
  available_models?: ProviderModelSpec[];
}

export interface AcpRegistryRefreshView {
  agents: AcpAgentAvailability[];
  warning?: string | null;
}

export interface AcpProbeResult {
  agent_id: string;
  ok: boolean;
  protocol_version?: string | null;
  server_name?: string | null;
  server_version?: string | null;
  capabilities_summary: string[];
  auth_methods: string[];
  latency_ms: number;
  error?: string | null;
}

export type McpTransportKind =
  | {
      kind: "stdio";
      command: string;
      args: string[];
    }
  | {
      kind: "streamable_http";
      url: string;
      header_keys: string[];
    };

export type McpServerScope =
  | "orbit_user"
  | "project_dot_mcp"
  | "claude_user"
  | "codex_user"
  | "antigravity_user";

export type McpWriteScope = "user" | "project";

export interface McpToolSummary {
  name: string;
  description: string;
}

export interface McpPromptSummary {
  name: string;
  description: string;
  argument_hint?: string | null;
}

export interface McpProbeResult {
  ok: boolean;
  server_name?: string | null;
  server_version?: string | null;
  protocol_version?: string | null;
  tools: McpToolSummary[];
  prompts?: McpPromptSummary[];
  latency_ms: number;
  error?: string | null;
  probed_at_ms: number;
}

export interface ExternalMcpServerRecord {
  id: string;
  name: string;
  scope: McpServerScope;
  transport: McpTransportKind;
  env_keys: string[];
  masked_env: Record<string, string>;
  masked_headers?: Record<string, string>;
  enabled: boolean;
  editable: boolean;
  source_path: string;
  last_probe?: McpProbeResult | null;
}

export interface UpsertExternalMcpServerRequest {
  host_id: string;
  scope: McpWriteScope;
  cwd?: string | null;
  name: string;
  transport: McpTransportKind;
  env: Record<string, string>;
  headers: Record<string, string>;
  keep_existing_secrets: boolean;
  enabled: boolean;
  /** Create-only: the daemon rejects the write if this name already exists in the target scope. */
  create_only?: boolean;
}

export type ArtifactKind = "markdown" | "html" | "code" | "svg" | "mermaid" | "mcp_app";

export interface ArtifactSummary {
  artifact_id: string;
  workspace_id: string;
  agent_id?: string | null;
  title: string;
  kind: ArtifactKind;
  language?: string | null;
  mime_type?: string | null;
  resource_uri?: string | null;
  mcp_server_name?: string | null;
  version: number;
  byte_len: number;
  created_at: string;
  updated_at: string;
}

export interface ArtifactRevisionMeta {
  version: number;
  created_at: string;
  summary_note?: string | null;
  byte_len: number;
}

export interface ArtifactDetail {
  summary: ArtifactSummary;
  content: string;
  revisions: ArtifactRevisionMeta[];
}

export interface McpResourceContent {
  uri: string;
  mime_type?: string | null;
  text?: string | null;
  blob_base64?: string | null;
}

export interface McpToolCallOutcome {
  ok: boolean;
  is_error: boolean;
  content: unknown[];
  structured_content?: unknown;
  error?: string | null;
}

export type ReasoningEffort =
  | "off"
  | "low"
  | "medium"
  | "high"
  | "xhigh"
  | "max"
  | "ultra";

export type SessionMode =
  | "default"
  | "auto"
  | "plan"
  | "accept_edits"
  | "full_access"
  | { custom: string };

export type GuardianRiskLevel = "low" | "medium" | "high" | "critical";

export type GuardianDecision = "auto_allow" | "require_human" | "auto_deny";

export interface GuardianPolicyConfig {
  enabled: boolean;
  auto_approve_max_risk: GuardianRiskLevel;
  use_ai_classifier_for_medium: boolean;
  classifier_timeout_ms: number;
  allow_read_only_tools: boolean;
  allow_workspace_tests: boolean;
  blocked_command_patterns: string[];
  trusted_command_prefixes: string[];
  llm_tier2_enabled?: boolean;
  llm_provider?: ProviderKind | null;
  llm_model?: string | null;
  llm_timeout_ms?: number;
}

export interface GuardianAssessment {
  risk_level: GuardianRiskLevel;
  decision: GuardianDecision;
  confidence: number;
  classifier_tier:
    | "deterministic_tier1"
    | "deterministic"
    | "llm_tier2"
    | "heuristic_fallback"
    | "fail_closed"
    | string;
  reason: string;
  signals: string[];
  latency_ms: number;
}

export interface GuardianAuditEntry {
  id: string;
  agent_id: string;
  request_id: string;
  tool_name: string;
  target_summary: string;
  assessment: GuardianAssessment;
  decided_at_ms: number;
}

export interface GuardianConfigSnapshotView {
  config: GuardianPolicyConfig;
  recent_audits: GuardianAuditEntry[];
}

export type PermissionRuleScopeKind = "host" | "project";

export type PermissionRuleToolKind =
  | "shell"
  | "file_write"
  | "file_read"
  | "mcp_tool"
  | "network"
  | "any";

export type PermissionRulePatternKind =
  | "command_prefix"
  | "exact_command"
  | "path_glob"
  | "tool_name";

export type PermissionRuleDecision = "allow" | "deny";

export type PermissionRuleSource = "manual" | "always_allow_grant";

export interface PermissionRuleRecord {
  id: string;
  scope_kind: PermissionRuleScopeKind;
  project_cwd?: string | null;
  provider?: ProviderKind | null;
  tool_kind: PermissionRuleToolKind;
  pattern_kind: PermissionRulePatternKind;
  pattern: string;
  decision: PermissionRuleDecision;
  source: PermissionRuleSource;
  note?: string | null;
  created_at: string;
  last_matched_at?: string | null;
  match_count: number;
}

export interface UpsertPermissionRuleInput {
  id?: string | null;
  scope_kind: PermissionRuleScopeKind;
  project_cwd?: string | null;
  provider?: ProviderKind | null;
  tool_kind: PermissionRuleToolKind;
  pattern_kind: PermissionRulePatternKind;
  pattern: string;
  decision: PermissionRuleDecision;
  source?: PermissionRuleSource;
  note?: string | null;
}

export interface BatchPermissionSkipReason {
  agent_id: string;
  permission_request_id: string;
  reason: string;
}

export interface ResolvePermissionsBatchResult {
  resolved_count: number;
  skipped_count: number;
  skipped_reasons: BatchPermissionSkipReason[];
}

export type ImPlatform = "lark" | "telegram" | "slack" | "discord";

export type ImTransportMode = "long_connection" | "webhook";

export type ImConnectionStatus =
  | "disconnected"
  | "connecting"
  | "reconnecting"
  | "connected"
  | "error";

export type ImRoutingMode = "per_thread_agent" | "personal_router";

export type RouterScope = "global_fleet" | "local_host_only";

export type RouterPreReviewMode = "disabled" | "medium_risk_only" | "assist_only";

export type RouterImMirrorPolicy = "reply_origin_only" | "milestones_and_approvals" | "mirror_all";

export interface PersonalRouterConfig {
  enabled: boolean;
  router_agent_id?: string | null;
  provider: ProviderKind;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: ReasoningEffort | null;
  cwd?: string | null;
  scope: RouterScope;
  pre_review_mode: RouterPreReviewMode;
  share_host_hermes_memory: boolean;
  soul_prompt_override?: string | null;
  external_webhook_url?: string | null;
  has_external_webhook_secret: boolean;
}

export interface RouterHostCapabilities {
  host_id: string;
  host_name: string;
  is_local: boolean;
  online: boolean;
  hermes_installed: boolean;
  hermes_version?: string | null;
  hermes_has_existing_memory: boolean;
  hermes_acp_ready: boolean;
  hermes_gateway_running: boolean;
  available_providers: ProviderKind[];
  active_router_agent_id?: string | null;
  active_router_status?: unknown;
  router_enabled: boolean;
  recommended_score: number;
  recommendation_reason?: string | null;
}

export interface RouterStatusSnapshot {
  config: PersonalRouterConfig;
  host_capabilities: RouterHostCapabilities;
  router_agent?: AgentCardView | null;
  managed_workers_count: number;
  pending_approvals_count: number;
}

export interface HermesBridgeBundle {
  host_id: string;
  host_name: string;
  mcp_http_url: string;
  mcp_yaml_snippet: string;
  acp_toolset_yaml_snippet: string;
  soul_md_template: string;
  skill_md_template: string;
}

export interface PrimaryRouterSelection {
  host_id: string;
  agent_id?: string | null;
  updated_at_ms: number;
}

export interface RouterRecommendation {
  decision: "allow" | "deny";
  reason: string;
  created_at: string;
}

export interface PersonalAgentActivityEntry {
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

export interface BriefingAgentRef {
  host_id: string;
  host_name: string;
  agent_id: string;
  title: string;
  provider: ProviderKind;
  status_label: string;
  is_busy: boolean;
  is_awaiting: boolean;
}

export type BriefingDecisionKind = "plan" | "permission" | "awaiting" | "error";

export interface BriefingDecision {
  key: string;
  kind: BriefingDecisionKind;
  host_id: string;
  host_name: string;
  agent_id: string;
  agent_title: string;
  request_id: string | null;
  summary: string;
  risk_level: string | null;
  human_only: boolean;
  batch_eligible: boolean;
  router_recommendation: RouterRecommendation | null;
  dispatched_by_personal_agent: boolean;
  updated_at_ms: number;
}

export type BriefingWorkerState = "running" | "awaiting" | "error" | "done" | "idle";

export interface BriefingWorker {
  host_id: string;
  host_name: string;
  agent_id: string;
  title: string;
  provider: ProviderKind;
  state: BriefingWorkerState;
  step_preview: string;
  worktree_branch: string | null;
  updated_at_ms: number;
}

export type BriefingMissionState = "running" | "awaiting" | "error" | "done";

export interface BriefingMission {
  key: string;
  root: BriefingWorker;
  workers: BriefingWorker[];
  host_names: string[];
  done: number;
  total: number;
  state: BriefingMissionState;
  updated_at_ms: number;
}

export type BriefingWaitKind = "timer" | "goal" | "background";

export interface BriefingWaitItem {
  key: string;
  kind: BriefingWaitKind;
  host_id: string;
  agent_id: string;
  title: string;
  detail: string;
  due_at_ms: number | null;
}

export interface BriefingHost {
  host_id: string;
  name: string;
  online: boolean;
  is_personal_agent_host: boolean;
}

export interface BriefingCounts {
  needs_you: number;
  running: number;
  done_recent: number;
  hosts_online: number;
  hosts_total: number;
}

export interface BriefingSinceLastVisit {
  completed: number;
  auto_handled: number;
}

export interface PersonalAgentBriefingView {
  personal_agent: BriefingAgentRef | null;
  needs_you: BriefingDecision[];
  missions: BriefingMission[];
  other_active: BriefingWorker[];
  waiting: BriefingWaitItem[];
  hosts: BriefingHost[];
  counts: BriefingCounts;
  since_last_visit: BriefingSinceLastVisit;
  goal_snapshots?: BriefingGoalSnapshot[];
}

export interface ImChannelRecord {
  channel_id: string;
  name: string;
  platform: ImPlatform;
  enabled: boolean;
  transport_mode?: ImTransportMode;
  status: ImConnectionStatus;
  status_message?: string | null;
  webhook_path: string;
  app_id?: string | null;
  has_primary_secret: boolean;
  has_signing_secret: boolean;
  has_app_token?: boolean;
  masked_primary_secret?: string | null;
  masked_signing_secret?: string | null;
  masked_app_token?: string | null;
  public_key?: string | null;
  allowed_chat_ids: string[];
  allowed_user_ids: string[];
  default_workspace_cwd: string;
  default_provider: ProviderKind;
  default_mode: SessionMode;
  forward_approvals: boolean;
  routing_mode?: ImRoutingMode;
  router_mirror_policy?: RouterImMirrorPolicy;
  message_count: number;
  last_activity_at_ms?: number | null;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface ImThreadBinding {
  channel_id: string;
  external_chat_id: string;
  external_thread_id: string;
  agent_id: string;
  updated_at_ms: number;
}

export interface ImChannelsSnapshotView {
  channels: ImChannelRecord[];
  bindings: ImThreadBinding[];
  base_webhook_url: string;
}

export interface ImChannelTestResultView {
  ok: boolean;
  detail: string;
}

export type PushPlatform = "apns" | "fcm" | "harmony_push_kit";

export interface PushPreferences {
  enabled: boolean;
  notify_permission_required: boolean;
  notify_turn_completed: boolean;
  notify_agent_error: boolean;
  notify_goal_finished: boolean;
  notify_timer_fired: boolean;
  include_message_preview: boolean;
  quiet_hours_enabled: boolean;
  quiet_start_hour: number;
  quiet_end_hour: number;
  push_gateway_url?: string | null;
  has_gateway_auth_token: boolean;
}

export interface PushDeviceRecord {
  device_id: string;
  platform: PushPlatform;
  device_name: string;
  masked_token: string;
  sandbox: boolean;
  enabled: boolean;
  last_delivered_at_ms?: number | null;
  last_error?: string | null;
  registered_at_ms: number;
  updated_at_ms: number;
}

export interface PushDevicesSnapshotView {
  devices: PushDeviceRecord[];
  preferences: PushPreferences;
}

export interface PushTestResultView {
  attempted: number;
  delivered: number;
  detail: string;
}

export interface UpdatePushPreferencesRequest {
  preferences: PushPreferences;
  gateway_auth_token?: string | null;
  keep_existing_gateway_token: boolean;
}

export interface UpsertImChannelRequest {
  channel_id?: string | null;
  name: string;
  platform: ImPlatform;
  enabled: boolean;
  transport_mode?: ImTransportMode;
  app_id?: string | null;
  primary_secret?: string | null;
  signing_secret?: string | null;
  app_token?: string | null;
  public_key?: string | null;
  keep_existing_secrets: boolean;
  allowed_chat_ids: string[];
  allowed_user_ids: string[];
  default_workspace_cwd: string;
  default_provider: ProviderKind;
  default_mode: SessionMode;
  forward_approvals: boolean;
  routing_mode?: ImRoutingMode;
  router_mirror_policy?: RouterImMirrorPolicy;
}

export type HostConnectionState =
  | "disconnected"
  | "connecting_direct"
  | "connecting_relay"
  | "online_direct"
  | "online_relay";

export type ExternalEditorKind =
  | "cursor"
  | "zed"
  | "vs_code"
  | "terminal"
  | "file_manager";

export interface ExternalEditorInfo {
  kind: ExternalEditorKind;
  label: string;
  installed: boolean;
}

export type ProviderAuthStatus = "authenticated" | "unauthenticated" | "unknown";

export interface ProviderReadinessInfo {
  kind: ProviderKind;
  display_name: string;
  installed: boolean;
  executable_path: string | null;
  auth_status: ProviderAuthStatus;
  install_hint: string;
  login_hint: string;
}

export type HostRouteMode = "auto" | "ssh_tunnel" | "direct_only" | "relay_only";

export interface ReleaseUpdateInfo {
  current_version: string;
  tag_name: string;
  latest_version: string;
  html_url: string;
  notes: string;
  has_newer_version: boolean;
  macos_dmg_url: string | null;
  linux_arm64_deb_url: string | null;
  linux_x64_deb_url: string | null;
  windows_nsis_url?: string | null;
  windows_msi_url?: string | null;
}

export interface AppUpdateProgress {
  progress: number;
  status: string;
  done: boolean;
}

export interface LocalDaemonSyncResult {
  status: "updated" | "restarted" | "skipped_dev" | string;
  daemon_version: string | null;
  source: "bundled" | "github" | "existing" | "dev" | string;
}

export type CloudSyncState = "signed_out" | "locked" | "ready" | "syncing" | "error";

export type CloudAuthProvider = "github" | "google";

export type CloudSyncDevicePollStatus =
  | "pending"
  | "slow_down"
  | "authorized"
  | "expired"
  | "denied";

export type CloudSyncErrorKind =
  | "auth_expired"
  | "rate_limited"
  | "network"
  | "vault_locked"
  | "other";

export interface CloudSyncStatusView {
  state: CloudSyncState;
  provider: string;
  server_configured: boolean;
  server_url_override: string | null;
  effective_server_url: string | null;
  auth_provider: CloudAuthProvider | string | null;
  account_id: string | null;
  account_login: string | null;
  account_name: string | null;
  account_avatar_url: string | null;
  remote_vault_exists: boolean;
  auto_sync_enabled: boolean;
  instant_unlock_enabled: boolean;
  last_synced_at_ms: number | null;
  last_vault_revision: number;
  synced_host_count: number;
  synced_project_count: number;
  last_error: string | null;
  last_error_kind?: CloudSyncErrorKind | null;
  retry_after_unix_ms?: number | null;
}

export interface CloudAuthFlowStartView {
  flow_id: string;
  poll_secret: string;
  provider: CloudAuthProvider;
  authorize_url: string;
  expires_in_secs: number;
  interval_secs: number;
}

export interface CloudSyncDevicePollView {
  status: CloudSyncDevicePollStatus;
  interval_secs: number | null;
  error: string | null;
  sync_status: CloudSyncStatusView | null;
}

export interface CloudSyncResultView {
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

export interface ClientProjectView {
  project_id: string;
  host_id: string;
  name: string;
  directories: string[];
  updated_at_ms: number;
}

export interface DirectoryEntry {
  name: string;
  path: string;
  is_git_repo: boolean;
}

export interface DirectoryListingView {
  current_path: string;
  parent_path: string | null;
  entries: DirectoryEntry[];
}

export interface ModelOption {
  id: string;
  label: string;
  description: string | null;
  is_default: boolean;
}

export interface HostCardView {
  host_id: string;
  display_name: string;
  hostname: string;
  custom_name: string | null;
  is_local?: boolean;
  ssh_alias: string | null;
  route_mode: HostRouteMode;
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
  connection_state: HostConnectionState;
  last_error: string | null;
  available_providers: ProviderKind[];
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
  mesh_participate?: boolean;
}

export type LocalBootstrapStage =
  | "idle"
  | "installing_runtime"
  | "starting_daemon"
  | "connecting"
  | "ready"
  | "failed";

export interface LocalBootstrapStatusView {
  stage: LocalBootstrapStage | string;
  error?: string | null;
  opted_out?: boolean;
}

export interface FleetOverviewView {
  revision: number;
  total_pending_approvals: number;
  hosts: HostCardView[];
  projects?: ClientProjectView[];
  project_order?: string[];
  local_bootstrap?: LocalBootstrapStatusView;
}

export interface ConversationSearchHit {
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
  is_remote?: boolean;
  is_unloaded?: boolean;
}

export interface SearchMessagesRemoteRequest {
  query: string;
  hostId?: string | null;
  agentId?: string | null;
  limit?: number;
}

export interface SearchMessagesRemoteResponse {
  hits: ConversationSearchHit[];
  remote_hosts_queried: number;
  remote_hosts_failed: number;
}

export type ExportFormat = "markdown" | "json" | "html";

export interface ExportOptions {
  format: ExportFormat;
  include_thinking: boolean;
  include_tool_calls: boolean;
  include_timestamps: boolean;
}

export interface ExportedTranscript {
  suggested_filename: string;
  mime_type: string;
  content: string;
  turn_count: number;
  byte_len: number;
}

export interface ExtractedCodeBlock {
  index: number;
  turn_index: number;
  language: string;
  preview: string;
  line_count: number;
  code: string;
}

export type ActiveTurnBehavior = "steer" | "queue" | "interrupt";

export type AttentionState = "none" | "finished" | "error" | "permission" | "manual_unread";

export type WorkspaceIsolation = "local" | "worktree";

export type WorkspaceSetupStatus = "none" | "idle" | "running" | "succeeded" | "failed";

export type AgentMessageKind = "direct_message" | "finish_notification" | "heartbeat";

export type AgentMessageDeliveryStatus = "queued" | "dispatched" | "settled" | "dropped";

export type ProviderSubagentStatus = "running" | "completed" | "failed" | "stopped" | "canceled";

export type ScheduleKind = "schedule" | "heartbeat";

export type ScheduleStatus = "active" | "paused" | "completed";

export type ScheduleRunStatus = "running" | "succeeded" | "failed" | "skipped";

export type ConnectedHostStatus = "disabled" | "connecting" | "online" | "error";

export type WorkspaceScriptKind = "command" | "setup" | "teardown" | "service" | "task";

export type WorkspaceScriptStatus = "stopped" | "running" | "failed";

export interface NestedGitRepo {
  path: string;
  relative_path: string;
  name: string;
  git_branch?: string | null;
}

export interface GitReposInspectionView {
  path: string;
  is_git_repo: boolean;
  git_branch?: string | null;
  nested_git_repos: NestedGitRepo[];
}

export interface HostProjectEntry {
  project_id: string;
  name: string;
  directories: string[];
  sort_order: number;
  hidden: boolean;
  updated_at_ms: number;
}

export interface HostSyncState {
  projects: HostProjectEntry[];
  deleted_projects?: Record<string, number>;
  project_order: string[];
  project_sort_mode?: string | null;
  updated_at_ms: number;
}

export interface WorkspaceClusterSuggestion {
  target_workspace_id: string;
  target_workspace_title: string;
  confidence: number;
  reason: string;
  auto_applied: boolean;
  previous_workspace_id?: string | null;
}

export interface WorkspaceBoardSnapshot {
  workspace_id: string;
  content: string;
  revision: number;
  updated_by?: string | null;
  updated_at: string;
  board_path?: string | null;
}

export type WorkspaceEventKind =
  | "peer_joined"
  | "peer_finished"
  | "board_updated"
  | "peer_message"
  | "file_edited"
  | "conflict_warning"
  | "conflict_resolved"
  | "workspace_merged";

export interface WorkspaceEventRecord {
  seq: number;
  workspace_id: string;
  agent_id?: string | null;
  agent_handle?: string | null;
  kind: WorkspaceEventKind;
  summary: string;
  file_path?: string | null;
  created_at: string;
}

export type WorkspaceOrganizePhase = "running" | "completed" | "failed";

export interface WorkspaceOrganizeEvent {
  request_id?: string | null;
  project_root: string;
  phase: WorkspaceOrganizePhase;
  message: string;
  created_workspaces: number;
  grouped_agents: number;
  summarized_agents: number;
}

export interface SpawnWorkspacePeerRequest {
  host_id: string;
  workspace_id: string;
  cwd: string;
  extra_dirs?: string[];
  provider: ProviderKind;
  model?: string | null;
  effort?: ReasoningEffort | null;
  fast_mode?: boolean;
  mode: SessionMode;
  initial_prompt: string;
  worktree_branch?: string | null;
  handle?: string | null;
  profile_id?: string | null;
}

export interface PermissionCheckpointRef {
  child_agent_id: string;
  child_host_id?: string | null;
  permission_request_id: string;
  title: string;
  allowed_decisions: string[];
}

export interface PlanApprovalPayload {
  plan_markdown: string;
  plan_title?: string | null;
  plan_file_path?: string | null;
  summary?: string | null;
  plan_file_backed?: boolean;
  allowed_prompts?: string[];
  source?: string | null;
}

export type PlanApprovalAction = "approve_and_build" | "request_changes" | "dismiss";

export interface PendingPlanApprovalView {
  seq: number;
  request_id: string;
  title: string;
  plan_markdown: string;
  plan_title?: string | null;
  plan_file_path?: string | null;
  summary?: string | null;
  allowed_prompts?: string[];
  source?: string | null;
  blocks: RichBlockView[];
  timestamp_ms?: number | null;
}

export interface PendingPermissionSummary {
  agent_id: string;
  agent_title: string;
  request_id: string;
  title: string;
  detail: ToolCallDetail;
  allowed_decisions: string[];
  guardian_assessment?: GuardianAssessment | null;
  plan_approval?: PlanApprovalPayload | null;
  human_only?: boolean;
  router_recommendation?: RouterRecommendation | null;
  created_at: string;
}

export interface McpToolPolicy {
  enabled: boolean;
  disabled_tools: string[];
  enabled_packs?: string[] | null;
  disabled_packs?: string[];
}

export interface AgentProfile {
  profile_id: string;
  name: string;
  provider: ProviderKind;
  acp_agent_id?: string | null;
  model: string | null;
  effort: ReasoningEffort | null;
  fast_mode?: boolean;
  mode: SessionMode;
  when_to_use: string;
  system_prompt_append: string | null;
  mcp_policy: McpToolPolicy;
  created_at: string;
  updated_at: string;
}

export interface OrchestrationConfig {
  mcp_inject_enabled: boolean;
  idle_cleanup_enabled: boolean;
  idle_timeout_secs: number;
  resume_on_startup: boolean;
  resume_prompt: string;
  installed_skills: string[];
  auto_cluster_enabled?: boolean;
  keep_awake_while_running?: boolean;
  default_session_mode?: SessionMode | null;
  default_session_mode_updated_at_ms?: number;
  max_concurrent_subagents?: number;
  max_subagent_depth?: number;
  subagent_stall_warn_secs?: number;
  subagent_stall_pause_secs?: number;
  subagent_loop_warn_threshold?: number;
}

export interface KeepAwakeStatus {
  enabled: boolean;
  active: boolean;
  active_agents: number;
  backend: string;
}

export interface OrchestrationSkillInfo {
  id: string;
  name: string;
  slash_command: string;
  description: string;
  installed: boolean;
  installed_targets: string[];
  outdated: boolean;
}

export type SkillSource =
  | "orbit_user"
  | "orbit_project"
  | "claude_user"
  | "claude_project"
  | "codex_user"
  | "antigravity_user"
  | "builtin";

export type SkillWriteScope = "user" | "project";

export interface ManagedSkillRecord {
  id: string;
  slug: string;
  name: string;
  description: string;
  source: SkillSource;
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
  is_command?: boolean;
}

export interface ManagedSkillContentView {
  skill_id: string;
  content: string;
  etag: string;
}

export interface ScheduleNewAgentConfig {
  cwd: string;
  workspace_id?: string | null;
  provider: ProviderKind;
  model?: string | null;
  effort?: ReasoningEffort | null;
  fast_mode?: boolean;
  profile_id?: string | null;
  mode: SessionMode;
  worktree: boolean;
  base_ref?: string | null;
  background?: boolean;
  archive_on_finish: boolean;
}

export type ScheduleTarget =
  | { type: "new_agent" } & ScheduleNewAgentConfig
  | { type: "existing_agent"; agent_id: string };

export interface ScheduleSpec {
  schedule_id: string;
  kind: ScheduleKind;
  name: string;
  cron_expr: string;
  timezone: string | null;
  prompt: string;
  status: ScheduleStatus;
  target: ScheduleTarget;
  max_runs: number | null;
  run_count: number;
  expires_at: string | null;
  last_run_at: string | null;
  next_run_at: string | null;
  created_by_agent: string | null;
  created_at: string;
  updated_at: string;
}

export interface ScheduleRunRecord {
  run_id: string;
  schedule_id: string;
  agent_id: string | null;
  workspace_id: string | null;
  status: ScheduleRunStatus;
  summary: string | null;
  error: string | null;
  started_at: string;
  finished_at: string | null;
}

export interface ConnectedHostSummary {
  registration_id: string;
  host_id: string | null;
  label: string;
  daemon_pubkey_b64: string;
  direct_endpoints: string[];
  relay_url: string | null;
  enabled: boolean;
  status: ConnectedHostStatus;
  last_error: string | null;
  hostname: string | null;
  available_providers: ProviderKind[];
  updated_at: string;
}

export interface WorkspaceScriptInfo {
  workspace_id: string;
  name: string;
  command: string;
  kind: WorkspaceScriptKind;
  status: WorkspaceScriptStatus;
  terminal_id: string | null;
  port: number | null;
  proxy_url: string | null;
  last_error?: string | null;
}

export interface ProviderSubagentDescriptor {
  parent_agent_id: string;
  subagent_id: string;
  parent_subagent_id: string | null;
  title: string;
  subtitle: string | null;
  model?: string | null;
  status: ProviderSubagentStatus;
  created_at: string;
  updated_at: string;
}

export interface WorkspaceSummary {
  workspace_id: string;
  title: string;
  cwd: string;
  git_branch: string | null;
  is_worktree: boolean;
  base_ref?: string | null;
  parent_workspace_id?: string | null;
  source_cwd?: string | null;
  setup_status?: WorkspaceSetupStatus;
  background?: boolean;
  archived_at?: string | null;
  mission_goal?: string | null;
  project_root?: string | null;
  board_revision?: number;
  title_locked?: boolean;
  auto_clustered?: boolean;
  is_curated?: boolean;
  updated_at: string;
}

export type WorktreeHandoffDirection = "worktree_to_local" | "local_to_worktree";

export type WorktreeHandoffMode = "apply" | "move";

export interface HandoffFileChange {
  path: string;
  status: string;
  insertions: number;
  deletions: number;
  is_untracked: boolean;
  has_conflict: boolean;
}

export interface WorktreeHandoffPreview {
  direction: WorktreeHandoffDirection;
  source_cwd: string;
  target_cwd: string;
  source_branch?: string | null;
  target_branch?: string | null;
  commit_count: number;
  files: HandoffFileChange[];
  total_insertions: number;
  total_deletions: number;
  target_dirty: boolean;
  conflicts: string[];
  can_apply_cleanly: boolean;
  warning?: string | null;
}

export interface WorktreeHandoffOutcome {
  direction: WorktreeHandoffDirection;
  mode: WorktreeHandoffMode;
  applied_files: number;
  backup_ref?: string | null;
  target_workspace?: WorkspaceSummary | null;
  target_cwd: string;
  had_conflicts: boolean;
  conflict_files: string[];
  summary: string;
}

export interface PreviewWorktreeHandoffRequest {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: WorktreeHandoffDirection;
  target_workspace_id?: string | null;
  include_committed: boolean;
}

export interface ExecuteWorktreeHandoffRequest {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: WorktreeHandoffDirection;
  mode: WorktreeHandoffMode;
  target_workspace_id?: string | null;
  include_committed: boolean;
  branch?: string | null;
  allow_three_way_conflicts: boolean;
}

export interface QueuedPromptView {
  queue_id: string;
  display_text: string;
  badges?: PromptBadge[];
  created_at: string;
  is_optimistic?: boolean;
}

export interface AgentWaitingSummary {
  timers: number;
  subagents: number;
  background_tasks: number;
  goals: number;
}

export interface AgentCardView {
  agent_id: string;
  workspace_id: string;
  cwd: string;
  title: string;
  provider: ProviderKind;
  provider_label: string;
  acp_agent_id?: string | null;
  model: string | null;
  effort: ReasoningEffort | null;
  fast_mode?: boolean;
  mode: SessionMode;
  status?: AgentStatus;
  session_tier?: "conversation" | "subagent" | "personal_router" | "automation";
  activity_state?: AgentActivityState;
  foreground_phase?: ForegroundTurnPhase | null;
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
  waiting_on?: AgentWaitingSummary | null;
  foreground_started_at_ms?: number | null;
  is_awaiting_permission: boolean;
  parent_agent_id: string | null;
  parent_host_id?: string | null;
  profile_id?: string | null;
  background?: boolean;
  auto_archive?: boolean;
  attention?: AttentionState;
  archived_at_rfc3339?: string | null;
  labels?: Record<string, string>;
  latest_seq: number;
  read_seq?: number;
  handle?: string | null;
  cluster_suggestion?: WorkspaceClusterSuggestion | null;
  worktree_branch?: string | null;
  task_summary?: string | null;
  forked_from_agent_id?: string | null;
  forked_at_seq?: number | null;
  created_at_rfc3339?: string | null;
  last_human_prompt_at_rfc3339?: string | null;
  updated_at_rfc3339: string;
  is_pinned: boolean;
  seen_seq: number;
  is_unread: boolean;
  queued_prompts?: QueuedPromptView[];
  rejected_queue_ids?: string[];
}

export interface QuotaWindow {
  label: string;
  used_percent: number;
  resets_at: string | null;
  unknown?: boolean;
}

export type QuotaProbeStatus = "ready" | "unauthenticated" | "unsupported_auth" | "error";

export interface ProviderQuotaSnapshot {
  provider: ProviderKind;
  status?: QuotaProbeStatus | null;
  account_slot_id?: string | null;
  account_label: string | null;
  windows: QuotaWindow[];
  credits_remaining: number | null;
  error: string | null;
  updated_at: string;
}

export interface TerminalSummary {
  terminal_id: string;
  cwd: string;
  title: string;
  cols: number;
  rows: number;
  created_at: string;
}

export interface DiscoveredProject {
  path: string;
  name: string;
  git_branch: string | null;
  is_git_repo: boolean;
  nested_git_repos?: NestedGitRepo[];
  last_modified_unix: number;
}

export interface ThinkingOptionSpec {
  effort: ReasoningEffort;
  label: string;
  description?: string | null;
  is_default?: boolean;
}

export interface ProviderModelSpec {
  id: string;
  label: string;
  description: string;
  is_default: boolean;
  default_effort: ReasoningEffort | null;
  thinking_options: ThinkingOptionSpec[];
  supports_fast_mode?: boolean;
}

export interface ProviderModelCatalog {
  provider: ProviderKind;
  models: ProviderModelSpec[];
  configured_default_model: string | null;
  configured_default_effort: ReasoningEffort | null;
}

export type TimerCondition =
  | { kind: "never" }
  | { kind: "any_message" }
  | { kind: "sender"; sender_id: string }
  | { kind: "all_subagents_settled" }
  | { kind: "all_peers_settled" }
  | { kind: "file_changed"; path: string };

export type ConditionalTimerState =
  | "armed"
  | "fired"
  | "canceled_early"
  | "canceled_manual";

export interface ConditionalTimerRecord {
  timer_id: string;
  agent_id: string;
  workspace_id: string;
  prompt: string;
  duration_seconds: number;
  condition: TimerCondition;
  state: ConditionalTimerState;
  created_at_ms: number;
  fire_at_ms: number;
  resolved_at_ms?: number | null;
  resolved_reason?: string | null;
}

export interface HostDetailView {
  revision: number;
  host: HostCardView;
  discovered_projects: DiscoveredProject[];
  directory_listing: DirectoryListingView | null;
  models_by_provider: Partial<Record<ProviderKind, ModelOption[]>>;
  workspaces: WorkspaceSummary[];
  agents: AgentCardView[];
  last_created_agent_id: string | null;
  replaced_optimistic_agents: Record<string, string>;
  quotas: ProviderQuotaSnapshot[];
  provider_catalogs?: ProviderModelCatalog[];
  terminals: TerminalSummary[];
  active_terminal_id: string | null;
  active_terminal_slot: number;
  profiles?: AgentProfile[];
  schedules?: ScheduleSpec[];
  conditional_timers?: ConditionalTimerRecord[];
  connected_hosts?: ConnectedHostSummary[];
  orchestration_config?: OrchestrationConfig;
  orchestration_skills?: OrchestrationSkillInfo[];
  managed_skills?: ManagedSkillRecord[];
  keep_awake_status?: KeepAwakeStatus | null;
  workspace_scripts?: Record<string, WorkspaceScriptInfo[]>;
  pending_permissions?: PendingPermissionSummary[];
  provider_subagents?: Record<string, ProviderSubagentDescriptor[]>;
  git_repos_by_cwd?: Record<string, GitReposInspectionView>;
  workspace_boards?: Record<string, WorkspaceBoardSnapshot>;
  workspace_events?: Record<string, WorkspaceEventRecord[]>;
  workspace_organize_status?: Record<string, WorkspaceOrganizeEvent>;
  host_sync_state?: HostSyncState | null;
  acp_agents?: AcpAgentAvailability[];
  artifacts?: ArtifactSummary[];
  goal_runs?: GoalRunRecord[];
  monitor_watches?: MonitorWatchRecord[];
  workflow_runs?: WorkflowRunRecord[];
  task_routing_policy?: TaskRoutingPolicy | null;
  effective_task_routes?: EffectiveTaskRouteView[];
  routing_ready_provider_count?: number;
  routing_distinct_family_count?: number;
  account_slots?: ProviderAccountSlot[];
  account_capabilities?: ProviderMultiAccountCapability[];
  account_failover_policy?: AccountFailoverPolicy;
  active_failovers?: ConversationFailoverState[];
  active_account_logins?: AccountLoginSession[];
  provider_readiness?: ProviderReadinessInfo[];
  cli_install_jobs?: CliHarnessInstallJob[];
}

export type CanonicalTaskRole =
  | "architecture"
  | "coding"
  | "debug"
  | "qa_verify"
  | "ui_design"
  | "research"
  | "writing"
  | "proofread"
  | "frontier"
  | "quick";

export type TaskRole = CanonicalTaskRole | string;

export type PinStrictness = "soft_pin" | "strict_pin";

export type TaskRoutingPreset =
  | "auto_zero_config"
  | "quality_first"
  | "cost_saver"
  | "custom";

export interface TaskRoleRule {
  role: TaskRole;
  enabled: boolean;
  preferred_providers: ProviderKind[];
  preferred_models: string[];
  effort: ReasoningEffort | null;
  mode: SessionMode | null;
  prefer_distinct_family: boolean;
  fan_out: number;
  fallback_to_parent: boolean;
}

export interface ProjectRoutePin {
  workspace_cwd: string;
  role: TaskRole | null;
  provider: ProviderKind;
  model: string | null;
  account_slot_id: string | null;
  strictness: PinStrictness;
}

export interface ModelRouteOverride {
  provider: ProviderKind;
  model: string | null;
  effort: ReasoningEffort | null;
}

export interface TaskRoutingPolicy {
  version: number;
  enabled: boolean;
  preset: TaskRoutingPreset;
  orchestrator_model?: ModelRouteOverride | null;
  executor_model?: ModelRouteOverride | null;
  role_rules: TaskRoleRule[];
  project_pins: ProjectRoutePin[];
}

export type TaskRouteReason =
  | "matched_multi_sub_rule"
  | "single_sub_model_tiering"
  | "distinct_family_selected"
  | "fallback_same_family"
  | "fallback_parent_self"
  | "fallback_unknown_role"
  | "project_pin_applied"
  | "strict_pin_blocked"
  | "soft_pin_degraded"
  | "explicit_override";

export interface EffectiveTaskRouteView {
  role: TaskRole;
  role_label: string;
  resolved_provider: ProviderKind | null;
  resolved_model: string | null;
  effort: ReasoningEffort | null;
  mode: SessionMode | null;
  account_slot_id: string | null;
  fan_out_count: number;
  prefer_distinct_family: boolean;
  reason: TaskRouteReason;
  reason_detail: string;
}

export interface RecommendedRoutingSourceInfo {
  source: string;
  revision: string;
  manifest_updated_at?: string | null;
  fetched_at?: string | null;
  source_url?: string | null;
  notes?: string | null;
}

export interface TaskRoutingPolicySnapshotView {
  policy: TaskRoutingPolicy;
  effective_routes: EffectiveTaskRouteView[];
  ready_provider_count: number;
  distinct_family_count: number;
  recommended_source?: RecommendedRoutingSourceInfo | null;
}

export type CliUpdateMethod =
  | "self_update"
  | "npm"
  | "homebrew"
  | "uv_tool"
  | "unsupported";

export type CliUpdateOutcomeStatus =
  | "upgraded"
  | "already_up_to_date"
  | "failed"
  | "unsupported"
  | "skipped_not_installed";

export type CliInstallMethod =
  | "native_binary"
  | "acp_registry_archive"
  | "npm_user_prefix"
  | "uv_tool"
  | "unsupported";

export type CliInstallStage =
  | "pending"
  | "resolving"
  | "bootstrapping_runtime"
  | "downloading"
  | "verifying"
  | "extracting"
  | "installing"
  | "probing"
  | "completed"
  | "failed"
  | "cancelled";

export interface CliHarnessInstallJob {
  job_id: string;
  harness_id: string;
  display_name: string;
  stage: CliInstallStage;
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

export interface CliHarnessInstallStartedView {
  job_id: string;
  harness_id: string;
}

export interface HostCapabilitiesSnapshotView {
  available_providers: ProviderKind[];
  readiness: ProviderReadinessInfo[];
}

export interface CliHarnessStatus {
  harness_id: string;
  provider?: ProviderKind | null;
  acp_agent_id?: string | null;
  display_name: string;
  binary_name: string;
  installed: boolean;
  executable_path?: string | null;
  installed_version?: string | null;
  update_method: CliUpdateMethod;
  can_update: boolean;
  update_command_preview?: string | null;
  install_hint?: string | null;
  auth_status?: "authenticated" | "unauthenticated" | "unknown" | null;
  can_guided_login?: boolean;
  login_hint?: string | null;
  can_install?: boolean;
  install_method?: CliInstallMethod;
  install_preview?: string | null;
  requires_runtime_bootstrap?: boolean;
  managed_by_orbit?: boolean;
  can_uninstall?: boolean;
}

export interface CliHarnessUpdateItemResult {
  harness_id: string;
  provider?: ProviderKind | null;
  acp_agent_id?: string | null;
  display_name: string;
  status: CliUpdateOutcomeStatus;
  previous_version?: string | null;
  new_version?: string | null;
  command_preview?: string | null;
  summary?: string | null;
  error?: string | null;
  duration_ms: number;
}

export interface CliHarnessUpdateReport {
  results: CliHarnessUpdateItemResult[];
  upgraded_count: number;
  up_to_date_count: number;
  failed_count: number;
  skipped_count: number;
  models_refreshed: boolean;
}

export type AccountIsolationKind =
  | "env_dir"
  | "gcp_adc"
  | "api_key"
  | "single_host_unsupported"
  | "wrapper_pinned_unsupported";

export type AccountSlotAuthState =
  | "ready"
  | "unauthenticated"
  | "auth_required"
  | "cooldown"
  | "exhausted"
  | "unknown";

export interface ProviderAccountSlot {
  slot_id: string;
  provider: ProviderKind;
  label: string;
  isolation_kind: AccountIsolationKind;
  account_email?: string | null;
  is_system_default?: boolean;
  principal_hash: string | null;
  is_default: boolean;
  auth_state: AccountSlotAuthState;
  cooldown_until: string | null;
  created_at: string;
  last_used_at: string | null;
}

export interface ProviderLoginMethodOption {
  id: string;
  label: string;
  isolation_kind: AccountIsolationKind;
  accepts_code_input?: boolean;
  requires_plugin?: string | null;
  is_custom?: boolean;
}

export interface ProviderMultiAccountCapability {
  provider: ProviderKind;
  supported: boolean;
  max_slots: number;
  isolation_kind: AccountIsolationKind;
  supported_isolation_kinds?: AccountIsolationKind[];
  reason: string | null;
  alternatives: string[];
  login_methods?: ProviderLoginMethodOption[];
}

export type AccountFailoverMode = "manual" | "auto_after_opt_in";

export type AccountSwitchMigrationScope = "new_only" | "blocked_and_idle" | "all";

export type AccountSelectionStrategy = "default_slot" | "least_used_weekly" | "soonest_reset";

export type AccountSlotSchedulingRole = "auto" | "standby" | "paused";

export interface AccountFailoverPolicy {
  mode: AccountFailoverMode;
  opt_in_confirmed: boolean;
  max_burst_retries: number;
  spare_probe_interval_secs: number;
  new_session_strategy?: AccountSelectionStrategy;
  slot_roles?: Record<string, AccountSlotSchedulingRole>;
}

export type ConversationFailoverStatus =
  | "idle"
  | "burst_backoff"
  | "offer_available"
  | "switching"
  | "paused_partial_turn"
  | "delivery_uncertain"
  | "all_exhausted";

export interface FailoverCandidateSummary {
  slot_id: string;
  label: string;
  remaining_percent: number | null;
  resets_at: string | null;
}

export type AccountSwitchTiming = "defer_if_busy" | "interrupt_now" | "cancel_pending";

export interface ConversationFailoverState {
  agent_id: string;
  provider: ProviderKind;
  current_slot_id: string | null;
  status: ConversationFailoverStatus;
  epoch: number;
  generation: number;
  burst_retries: number;
  pending_msg_id: string | null;
  pending_switch_slot_id?: string | null;
  candidates: FailoverCandidateSummary[];
  earliest_reset_at: string | null;
  partial_turn_summary: string | null;
  detail: string | null;
  default_credential_changed?: boolean;
  detected_default_account?: string | null;
  updated_at: string;
}

export type AccountLoginSessionStatus =
  | "starting"
  | "waiting_for_browser"
  | "completed"
  | "duplicate_account"
  | "failed"
  | "cancelled";

export interface AccountLoginSession {
  session_id: string;
  provider: ProviderKind;
  slot_id: string;
  status: AccountLoginSessionStatus;
  auth_url: string | null;
  device_code: string | null;
  needs_code_input: boolean;
  account_email: string | null;
  duplicate_of_slot_id: string | null;
  detail: string | null;
  error: string | null;
  updated_at: string;
}

export type FailoverReconcileAction =
  | "check_if_delivered"
  | "manual_resend"
  | "cancel_pending";

export interface AccountSlotsSnapshotView {
  slots: ProviderAccountSlot[];
  capabilities: ProviderMultiAccountCapability[];
  policy: AccountFailoverPolicy;
  active_failovers: ConversationFailoverState[];
}

export interface AccountSlotCreatedView {
  slot: ProviderAccountSlot;
  login_command: string | null;
  login_hint: string;
}

export interface ConversationAccountSwitchedView {
  agent_id: string;
  from_slot_id: string | null;
  to_slot_id: string;
  generation: number;
  transfer_tier: string;
  deferred?: boolean;
  state: ConversationFailoverState;
}

export type WorkflowKind = "batch_csv" | "dag" | "best_of_n";

export type WorkflowRunStatus =
  | "pending"
  | "running"
  | "succeeded"
  | "partial_failure"
  | "failed"
  | "canceled";

export type WorkflowStepStatus =
  | "pending"
  | "running"
  | "verifying"
  | "succeeded"
  | "failed"
  | "canceled"
  | "skipped";

export interface DagStepSpec {
  step_id: string;
  name: string;
  depends_on: string[];
  prompt_template: string;
  provider?: ProviderKind | null;
  model?: string | null;
  isolated_worktree: boolean;
  retry_count: number;
  timeout_secs: number;
}

export interface BestOfNCandidateSpec {
  label: string;
  provider: ProviderKind;
  model?: string | null;
  effort?: string | null;
}

export interface WorkflowStepRecord {
  run_id: string;
  step_id: string;
  name: string;
  status: WorkflowStepStatus;
  depends_on: string[];
  agent_id?: string | null;
  worktree_cwd?: string | null;
  provider: ProviderKind;
  model?: string | null;
  output_preview?: string | null;
  diff_additions: number;
  diff_deletions: number;
  diff_files: number;
  verify_passed?: boolean | null;
  verify_output?: string | null;
  error?: string | null;
  is_winner: boolean;
  started_at_ms?: number | null;
  finished_at_ms?: number | null;
}

export interface WorkflowRunRecord {
  run_id: string;
  name: string;
  kind: WorkflowKind;
  workspace_cwd: string;
  owner_agent_id?: string | null;
  status: WorkflowRunStatus;
  max_concurrency: number;
  verify_command?: string | null;
  winner_step_id?: string | null;
  steps: WorkflowStepRecord[];
  created_at_ms: number;
  updated_at_ms: number;
  finished_at_ms?: number | null;
}

export type GoalStatus =
  | "running"
  | "verifying"
  | "paused"
  | "succeeded"
  | "failed"
  | "canceled";

export type GoalControlAction = "pause" | "resume" | "cancel" | "verify_now";

export interface GoalCriterion {
  id: string;
  label: string;
  passed: boolean;
}

export interface GoalRunRecord {
  goal_id: string;
  agent_id: string;
  workspace_id: string;
  objective: string;
  criteria: GoalCriterion[];
  verify_command?: string | null;
  max_iterations: number;
  current_iteration: number;
  max_duration_secs: number;
  status: GoalStatus;
  last_verify_exit_code?: number | null;
  last_verify_output?: string | null;
  consecutive_identical_failures: number;
  pause_reason?: string | null;
  paused_by_user?: boolean;
  active_duration_secs?: number;
  started_at_ms: number;
  updated_at_ms: number;
  finished_at_ms?: number | null;
}

export type MonitorKind =
  | {
      kind: "command_stream";
      command: string;
      args: string[];
      pattern?: string | null;
    }
  | {
      kind: "log_file_tail";
      path: string;
      pattern: string;
    }
  | {
      kind: "http_health";
      url: string;
      expect_status: number;
      interval_secs: number;
    };

export type MonitorStatus = "active" | "paused" | "triggered" | "stopped" | "error";

export interface MonitorWatchRecord {
  monitor_id: string;
  agent_id: string;
  name: string;
  kind: MonitorKind;
  status: MonitorStatus;
  match_count: number;
  last_event_preview?: string | null;
  last_triggered_at_ms?: number | null;
  expires_at_ms?: number | null;
  created_at_ms: number;
}

export interface BrowserPolicyConfig {
  enabled: boolean;
  headless: boolean;
  allow_localhost: boolean;
  allowed_domains: string[];
  blocked_domains: string[];
  block_password_inputs: boolean;
  max_sessions: number;
}

export interface BrowserElementRef {
  ref_id: string;
  role: string;
  name: string;
  tag: string;
  input_type?: string | null;
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface BrowserActionAudit {
  id: string;
  action: string;
  target: string;
  ok: boolean;
  detail: string;
  timestamp_ms: number;
}

export interface BrowserSessionSummary {
  session_id: string;
  agent_id?: string | null;
  url: string;
  title: string;
  viewport_width: number;
  viewport_height: number;
  headless: boolean;
  element_count: number;
  console_errors: string[];
  recent_actions: BrowserActionAudit[];
  last_screenshot_base64?: string | null;
  updated_at_ms: number;
}

export interface PickedElementBox {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface PickedElementInfo {
  selector: string;
  tag: string;
  text_preview: string;
  attributes: Record<string, string>;
  computed_box?: PickedElementBox | null;
  outer_html_excerpt: string;
  page_url: string;
}

export type BrowserActionRequest =
  | { kind: "navigate"; url: string }
  | { kind: "snapshot" }
  | { kind: "screenshot"; full_page?: boolean }
  | { kind: "click"; ref_id?: string | null; x?: number | null; y?: number | null }
  | { kind: "type"; ref_id?: string | null; text: string; submit?: boolean }
  | { kind: "scroll"; delta_x: number; delta_y: number }
  | { kind: "back" }
  | { kind: "reload" }
  | { kind: "press_key"; key: string; modifiers?: string[]; ref_id?: string | null }
  | {
      kind: "select_option";
      ref_id?: string | null;
      selector?: string | null;
      value?: string | null;
      label?: string | null;
      index?: number | null;
    }
  | {
      kind: "upload_file";
      ref_id?: string | null;
      selector?: string | null;
      files: string[];
    }
  | {
      kind: "pick_element";
      x?: number | null;
      y?: number | null;
      selector?: string | null;
      ref_id?: string | null;
      interactive?: boolean;
    };

export interface BrowserSessionsSnapshotView {
  host_id: string;
  sessions: BrowserSessionSummary[];
  policy: BrowserPolicyConfig;
  chrome_binary?: string | null;
}

export interface BrowserActionResponseView {
  host_id: string;
  session: BrowserSessionSummary;
  elements: BrowserElementRef[];
  screenshot_base64?: string | null;
  text_excerpt?: string | null;
  captcha_detected?: boolean;
  picked_element?: PickedElementInfo | null;
}

export interface RemotePreviewTunnelView {
  host_id: string;
  target_port: number;
  proxy_host?: string | null;
  local_port: number;
  local_url: string;
  is_tunneled: boolean;
}

export interface InlineSpanView {
  text: string;
  bold: boolean;
  italic: boolean;
  strikethrough: boolean;
  inline_code: boolean;
  link_url: string | null;
  math_ml?: string | null;
}

export interface HighlightedTokenView {
  text: string;
  fg_hex: string;
  light_fg_hex?: string;
  bold: boolean;
  italic: boolean;
}

export interface HighlightedLineView {
  line_number: number;
  tokens: HighlightedTokenView[];
}

export type TableAlignmentView = "none" | "left" | "center" | "right";

export interface TableCellView {
  spans: InlineSpanView[];
}

export interface TableRowView {
  cells: TableCellView[];
}

export type RichBlockView =
  | { kind: "heading"; level: number; spans: InlineSpanView[]; content_hash?: string }
  | { kind: "paragraph"; spans: InlineSpanView[]; content_hash?: string }
  | {
      kind: "code_block";
      language: string;
      raw_code: string;
      lines: HighlightedLineView[];
      diagram_kind?: DiagramKind | string | null;
      content_hash?: string;
    }
  | {
      kind: "list_item";
      ordered: boolean;
      index: number;
      checked: boolean | null;
      depth?: number;
      spans: InlineSpanView[];
      content_hash?: string;
    }
  | { kind: "block_quote"; spans: InlineSpanView[]; content_hash?: string }
  | {
      kind: "table";
      alignments: TableAlignmentView[];
      headers: TableCellView[];
      rows: TableRowView[];
      content_hash?: string;
    }
  | {
      kind: "math_block";
      tex: string;
      math_ml: string;
      unicode_fallback?: string;
      content_hash?: string;
    }
  | {
      kind: "media";
      url: string;
      alt?: string;
      media_kind: "image" | "video" | "audio" | string;
      content_hash?: string;
    }
  | { kind: "horizontal_rule" };

export type DiffLineKind = "meta" | "hunk_header" | "context" | "added" | "removed";

export interface InlineDiffSpan {
  start: number;
  end: number;
}

export interface DiffLineView {
  kind: DiffLineKind;
  old_line: number | null;
  new_line: number | null;
  content: string;
  tokens?: HighlightedTokenView[];
  inline_changes?: InlineDiffSpan[];
}

export interface DiffFileView {
  path: string;
  additions: number;
  deletions: number;
  lines: DiffLineView[];
}

export type ToolCallDetail =
  | {
      kind: "shell";
      command: string;
      cwd: string | null;
      exit_code: number | null;
      output_preview: string | null;
    }
  | {
      kind: "file_read";
      path: string;
      start_line: number | null;
      end_line: number | null;
    }
  | {
      kind: "file_edit";
      path: string;
      unified_diff: string | null;
    }
  | {
      kind: "search";
      query: string;
      scope: string | null;
    }
  | {
      kind: "subagent";
      child_agent_id: string | null;
      role: string;
      prompt_preview: string;
    }
  | {
      kind: "generic";
      tool_name: string;
      arguments_json: string;
    };

export interface QuestionItem {
  id: string;
  header: string | null;
  question: string;
  options: string[];
  is_multi_select: boolean;
}

export interface PromptBadge {
  kind: "slash" | "file" | "git_diff" | "terminal" | "image" | "quote" | "paste" | string;
  label: string;
  path?: string | null;
}

export interface BackgroundTaskInfo {
  task_id?: string | null;
  label?: string | null;
  log_path?: string | null;
}

export interface RetryNoticeView {
  attempt: number;
  max_attempts?: number | null;
  merged_count: number;
  recovered: boolean;
  summary: string;
  detail: string;
}

export type ToolIconKindView =
  | "shell"
  | "file_read"
  | "file_create"
  | "file_edit"
  | "search_text"
  | "search_files"
  | "web"
  | "subagent"
  | "timer"
  | "message"
  | "plan"
  | "mcp"
  | "generic";

export type AgentMessageVisibility = "hidden" | "direct_prompt_bubble" | "inline_card";

export interface TurnFoldHintView {
  threshold: number;
  recent_visible: number;
  hidden_count: number;
  is_worked_only_foldable: boolean;
  trailing_failure_start?: number | null;
}

export type TimelineItemView =
  | {
      item_type: "user_prompt";
      seq: number;
      turn_id?: string | null;
      message_id: string;
      text: string;
      display_text?: string;
      slash_directive?: string | null;
      badges?: PromptBadge[];
      inferred_badges?: PromptBadge[];
      blocks: RichBlockView[];
      timestamp_ms?: number | null;
    }
  | {
      item_type: "assistant_thinking";
      seq: number;
      turn_id?: string | null;
      item_id: string;
      text: string;
      timestamp_ms?: number | null;
    }
  | {
      item_type: "assistant_message";
      seq: number;
      turn_id?: string | null;
      item_id: string;
      text: string;
      streaming: boolean;
      blocks: RichBlockView[];
      timestamp_ms?: number | null;
    }
  | {
      item_type: "tool_call";
      seq: number;
      turn_id?: string | null;
      call_id: string;
      status: "running" | "completed" | "failed" | "denied";
      summary_title: string;
      detail: ToolCallDetail;
      background_task?: BackgroundTaskInfo | null;
      step_descriptor?: ToolStepDescriptorView | null;
      diff_files: DiffFileView[];
      timestamp_ms?: number | null;
    }
  | {
      item_type: "permission_request";
      seq: number;
      turn_id?: string | null;
      request_id: string;
      title: string;
      detail: ToolCallDetail;
      allowed_decisions: string[];
      resolved_decision: string | null;
      guardian_assessment?: GuardianAssessment | null;
      human_only?: boolean;
      batch_eligible?: boolean;
      safety_risk_level?: "low" | "medium" | "high" | "critical" | null;
      plan_approval?: PlanApprovalPayload | null;
      diff_files?: DiffFileView[];
      timestamp_ms?: number | null;
    }
  | {
      item_type: "question_request";
      seq: number;
      turn_id?: string | null;
      request_id: string;
      questions: QuestionItem[];
      resolved_answers: string[][] | null;
      timestamp_ms?: number | null;
    }
  | {
      item_type: "notice";
      seq: number;
      turn_id?: string | null;
      level: string;
      message: string;
      retry?: RetryNoticeView | null;
      timestamp_ms?: number | null;
    }
  | {
      item_type: "agent_message";
      seq: number;
      turn_id?: string | null;
      message_id: string;
      kind: AgentMessageKind;
      source_agent_id?: string | null;
      source_host_id?: string | null;
      source_title?: string | null;
      event?: string | null;
      display_source_agent_id?: string | null;
      display_source_host_id?: string | null;
      display_source_title?: string | null;
      display_event?: string | null;
      text: string;
      permission_context?: PermissionCheckpointRef | null;
      delivery_status?: AgentMessageDeliveryStatus | null;
      delivery_turn_id?: string | null;
      blocking_turn_id?: string | null;
      queued_at_ms?: number | null;
      dispatched_at_ms?: number | null;
      settled_at_ms?: number | null;
      visibility?: AgentMessageVisibility;
      clean_text?: string | null;
      blocks: RichBlockView[];
      timestamp_ms?: number | null;
    };

export interface AgentTimelineView {
  revision: number;
  host_id: string;
  agent: AgentCardView | null;
  items: TimelineItemView[];
}

export interface RewindAgentResultView {
  agent: AgentCardView;
  restored_files: number;
  restored_prompt: string | null;
  notice: string | null;
}

export type ForkTarget =
  | { kind: "same_directory" }
  | { kind: "new_worktree"; branch?: string | null; base_ref?: string | null };

export interface ForkAgentRequest {
  host_id: string;
  source_agent_id: string;
  up_to_seq?: number | null;
  target?: ForkTarget;
  title?: string | null;
  initial_prompt?: string | null;
}

export interface ForkAgentResultView {
  agent: AgentCardView;
  workspace?: WorkspaceSummary | null;
}

export interface GitFileEntry {
  path: string;
  status: string;
  staged: boolean;
  untracked: boolean;
}

export interface GitStatusSnapshot {
  cwd: string;
  is_git_repo: boolean;
  branch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  files: GitFileEntry[];
  nested_git_repos?: NestedGitRepo[];
}

export interface GitReviewView {
  revision: number;
  host_id: string;
  cwd: string;
  status: GitStatusSnapshot | null;
  selected_path: string | null;
  staged?: boolean;
  diff_revision?: number;
  diff_in_flight?: boolean;
  status_revision?: number;
  status_identity_epoch?: number;
  status_reverify_pending?: boolean;
  cwd_identity_epoch?: number;
  last_diff_error_revision?: number;
  last_diff_error_status_revision?: number;
  raw_diff: string;
  diff_files: DiffFileView[];
}

export interface GitCommitResult {
  commit_sha: string;
  short_sha: string;
  summary: string;
  branch: string | null;
}

export interface GitPushResult {
  remote: string;
  branch: string;
  output: string;
}

export interface GitCreatePrResult {
  url: string;
  number: number | null;
  title: string;
}

export interface GitStashEntry {
  stash_ref: string;
  index: number;
  branch?: string | null;
  message: string;
  oid?: string | null;
  short_sha?: string | null;
  created_at?: string | null;
}

export interface GitStashListResult {
  entries: GitStashEntry[];
}

export interface GitStashMutationResult {
  action: "push" | "apply" | "pop" | "drop" | string;
  stash_ref?: string | null;
  summary: string;
  had_conflicts: boolean;
}

export type GitRebaseKind = "none" | "merge" | "apply";

export interface GitRebaseStatus {
  in_progress: boolean;
  kind: GitRebaseKind;
  current_step?: number | null;
  total_steps?: number | null;
  head_name?: string | null;
  onto?: string | null;
  stopped_message?: string | null;
  conflicted_files: string[];
  merge_in_progress: boolean;
  cherry_pick_in_progress: boolean;
}

export interface GitRebaseActionResult {
  action: "start" | "continue" | "abort" | "skip" | string;
  status: GitRebaseStatus;
  summary: string;
}

export interface GitConflictBlock {
  index: number;
  start_line: number;
  end_line: number;
  ours_label: string;
  base_label?: string | null;
  theirs_label: string;
  ours: string;
  base?: string | null;
  theirs: string;
  context_before: string[];
  context_after: string[];
}

export interface GitConflictFile {
  path: string;
  blocks: GitConflictBlock[];
  is_binary: boolean;
  unmerged_in_index: boolean;
  total_blocks: number;
  content_sha256?: string | null;
}

export interface GitConflictListResult {
  files: GitConflictFile[];
}

export type GitConflictResolution =
  | { strategy: "ours" }
  | { strategy: "theirs" }
  | { strategy: "both" }
  | { strategy: "manual_content"; content: string };

export interface GitResolveConflictResult {
  path: string;
  remaining_blocks: number;
  staged: boolean;
  summary: string;
}

export type GitPrAvailability = "available" | "no_pull_request" | "unavailable";

export type GitCiCheckState = "passing" | "failing" | "pending" | "neutral";

export interface GitPrCheckItem {
  name: string;
  state: GitCiCheckState;
  workflow?: string | null;
  raw_status?: string | null;
  raw_conclusion?: string | null;
  details_url?: string | null;
}

export interface GitPrReviewComment {
  id: string;
  author: string;
  body: string;
  path?: string | null;
  line?: number | null;
  start_line?: number | null;
  url?: string | null;
  created_at?: string | null;
  is_resolved: boolean;
  is_outdated: boolean;
  kind: "review_thread" | "review_summary" | "issue_comment" | string;
}

export interface GitPrStatus {
  availability: GitPrAvailability;
  reason?: string | null;
  number?: number | null;
  title?: string | null;
  url?: string | null;
  state?: string | null;
  is_draft: boolean;
  mergeable?: string | null;
  review_decision?: string | null;
  head_ref?: string | null;
  base_ref?: string | null;
  checks: GitPrCheckItem[];
  passing_checks: number;
  failing_checks: number;
  pending_checks: number;
  review_comments: GitPrReviewComment[];
  unresolved_comment_count: number;
}

export interface GitGeneratedCommitMessage {
  message: string;
  subject: string;
  body?: string | null;
  commit_type: string;
  scope?: string | null;
  diff_source: "staged" | "working_tree" | string;
  files_analyzed: number;
  generator: string;
}

export interface GitBranchInfo {
  name: string;
  is_current: boolean;
  is_remote: boolean;
  upstream?: string | null;
  commit_sha?: string | null;
  committer_date?: string | null;
  checked_out_worktree_path?: string | null;
}

export interface GitBranchListResult {
  current_branch?: string | null;
  detached_head: boolean;
  is_worktree: boolean;
  branches: GitBranchInfo[];
}

export interface GitCheckoutBranchResult {
  branch: string;
  created: boolean;
  previous_branch?: string | null;
}

export type GitMutationOutcome =
  | { kind: "files_staged"; paths: string[]; all: boolean }
  | { kind: "files_unstaged"; paths: string[]; all: boolean }
  | { kind: "hunk_applied"; reverse: boolean; cached: boolean }
  | { kind: "files_discarded"; paths: string[]; include_untracked: boolean }
  | ({ kind: "committed" } & GitCommitResult)
  | ({ kind: "pushed" } & GitPushResult)
  | ({ kind: "pr_created" } & GitCreatePrResult)
  | ({ kind: "stash_mutated" } & GitStashMutationResult)
  | ({ kind: "rebase_action" } & GitRebaseActionResult)
  | ({ kind: "conflict_resolved" } & GitResolveConflictResult);

export interface AgentStagePrependRequest {
  host_id: string;
  agent_id: string;
  since_revision: number;
  since_aux_revision?: number | null;
  known_first_turn_key: string;
  known_second_turn_key?: string;
  known_tail_turn_key?: string;
  known_turn_count: number;
  known_latest_seq?: number | null;
  omit_session_diffs?: boolean;
}

export interface AgentStagePrependDeltaView {
  revision: number;
  host_id: string;
  agent: AgentCardView | null;
  fallback_full: boolean;
  replace_head_count: number;
  prepended_turns: StageTurnView[];
  tail_replace_from_turn_index: number;
  tail_changed_turns: StageTurnView[];
  total_turn_count: number;
  window_start_turn_index: number;
  has_older_turns: boolean;
  has_older_history: boolean;
  oldest_loaded_seq: number;
  latest_seq: number;
  aux_revision: number;
  aux_unchanged: boolean;
  pending_permissions: TimelineItemView[];
  pending_questions: TimelineItemView[];
  pending_plan_approval?: PendingPlanApprovalView | null;
  session_turn_diffs: DiffFileView[];
  insights: SessionInsightsView;
  active_turn_key?: string | null;
}

export interface MediaUrlView {
  url: string;
  modality: "image" | "video" | "audio" | "pdf" | "unknown" | string;
  mime_type: string;
  filename: string;
}

export interface WorkspaceFileView {
  host_id: string;
  cwd: string;
  path: string;
  resolved_path: string;
  language: string;
  content_kind: "text" | "image" | "pdf" | "audio" | "video" | "binary" | string;
  mime_type: string | null;
  content: string;
  size_bytes: number;
  truncated: boolean;
  etag?: string | null;
  mtime_unix_ms?: number | null;
  writable?: boolean;
  line_ending?: "lf" | "crlf" | "mixed" | string | null;
  highlighted_lines: HighlightedLineView[];
  markdown_blocks: RichBlockView[];
}

export interface WorkspaceFileConflict {
  current_etag: string;
  current_content?: string | null;
  current_size_bytes: number;
  current_mtime_unix_ms?: number | null;
}

export interface WorkspaceFileWriteResult {
  host_id: string;
  cwd: string;
  path: string;
  etag: string;
  size_bytes: number;
  mtime_unix_ms?: number | null;
  conflict?: WorkspaceFileConflict | null;
}

export interface WorkspaceEntryMutationResult {
  host_id: string;
  cwd: string;
  path: string;
  new_path?: string | null;
  action: "created_file" | "created_dir" | "renamed" | "deleted" | string;
}

export type InstructionScope =
  | "global_user"
  | "repo_root"
  | "ancestor_dir"
  | "workspace_dir"
  | "local_override";

export interface InstructionFileEntry {
  id: string;
  path: string;
  relative_path: string;
  filename: string;
  scope: InstructionScope;
  provider_hint?: string | null;
  precedence_order: number;
  exists: boolean;
  size_bytes: number;
  approx_tokens: number;
  etag?: string | null;
  preview: string;
  imports: string[];
}

export interface InstructionFilesSnapshotView {
  host_id: string;
  cwd: string;
  files: InstructionFileEntry[];
  total_tokens: number;
  merged_preview: string;
}

export interface InstructionFileContentView {
  host_id: string;
  cwd: string;
  path: string;
  content: string;
  etag?: string | null;
  exists: boolean;
}

export interface InstructionFileSavedView {
  host_id: string;
  cwd: string;
  path: string;
  etag: string;
  size_bytes: number;
  approx_tokens: number;
}

export type RuleTriggerMode = "always" | "glob_auto_attach" | "agent_decided" | "manual";

export type RuleScope =
  | "user_global"
  | "project_orbit"
  | "project_claude"
  | "project_cursor";

export interface PathScopedRule {
  id: string;
  name: string;
  description: string;
  scope: RuleScope;
  path: string;
  relative_path: string;
  trigger_mode: RuleTriggerMode;
  globs: string[];
  enabled: boolean;
  body: string;
  approx_tokens: number;
  etag: string;
}

export interface MatchedRuleSummary {
  id: string;
  name: string;
  trigger_mode: RuleTriggerMode;
  matched_globs: string[];
  approx_tokens: number;
}

export interface PathRulesSnapshotView {
  host_id: string;
  cwd: string;
  rules: PathScopedRule[];
  total_always_tokens: number;
  token_budget_warning: boolean;
}

export interface UpsertPathRuleParams {
  hostId: string;
  cwd: string;
  scope: RuleScope;
  name: string;
  description: string;
  triggerMode: RuleTriggerMode;
  globs: string[];
  enabled: boolean;
  body: string;
  expectedEtag?: string | null;
}

export interface MatchedPathRulesView {
  host_id: string;
  cwd: string;
  matched: MatchedRuleSummary[];
  injected_markdown: string;
  total_tokens: number;
}

export type DiagramKind = "mermaid" | "svg" | "graphviz";

export type DiagramTheme = "light" | "dark";

export interface RenderDiagramRequest {
  kind: DiagramKind;
  source: string;
  theme: DiagramTheme;
}

export interface RenderDiagramView {
  kind: DiagramKind;
  theme: DiagramTheme;
  svg: string | null;
  width: number;
  height: number;
  error: string | null;
  diagram_type_label: string | null;
}

export type SideQuestionContextStrategy =
  | "native_fork"
  | "context_snapshot"
  | "workspace_only";

export type SideQuestionStepKind =
  | "tool"
  | "read"
  | "search"
  | "shell"
  | "web"
  | "mcp"
  | "thinking";

export type SideQuestionStepStatus = "running" | "completed" | "failed" | "blocked";

export interface SideQuestionStepRecord {
  step_id: string;
  kind: SideQuestionStepKind;
  label: string;
  path?: string | null;
  command?: string | null;
  detail?: string | null;
  status: SideQuestionStepStatus;
}

export interface SideQuestionAttachment {
  path: string;
  display_name?: string | null;
  mime_type?: string | null;
}

export interface SideQuestionQuote {
  label: string;
  content: string;
  path?: string | null;
  start_line?: number | null;
  end_line?: number | null;
}

export interface SideQuestionWriteBlockNotice {
  tool_name: string;
  reason: string;
}

export interface SideQuestionUsage {
  input_tokens?: number | null;
  output_tokens?: number | null;
  cache_read_tokens?: number | null;
  cache_creation_tokens?: number | null;
}

export type SideQuestionEntryStatus = "streaming" | "done" | "error" | "cancelled";

export interface SideQuestionEntryView {
  entry_id: string;
  seq: number;
  question: string;
  attachments?: SideQuestionAttachment[];
  quotes?: SideQuestionQuote[];
  answer: string;
  blocks?: RichBlockView[];
  thinking?: string | null;
  steps?: SideQuestionStepRecord[];
  write_blocks?: SideQuestionWriteBlockNotice[];
  status: SideQuestionEntryStatus;
  error?: string | null;
  provider: ProviderKind;
  acp_agent_id?: string | null;
  provider_label: string;
  model?: string | null;
  strategy: SideQuestionContextStrategy;
  synced_parent_seq: number;
  usage?: SideQuestionUsage | null;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface SideQuestionThreadView {
  side_thread_id: string;
  scope_key: string;
  parent_agent_id?: string | null;
  cwd: string;
  provider: ProviderKind;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: ReasoningEffort | null;
  strategy: SideQuestionContextStrategy;
  synced_parent_seq: number;
  parent_latest_seq: number;
  warm: boolean;
  entries: SideQuestionEntryView[];
  updated_at_ms: number;
}

export interface WarmSideSessionResultView {
  scope_key: string;
  strategy: SideQuestionContextStrategy;
  synced_parent_seq: number;
  warm: boolean;
}

export type SideQuestionStreamEvent =
  | {
      kind: "session_meta";
      request_id: string;
      scope_key: string;
      side_thread_id: string;
      entry_id: string;
      strategy: SideQuestionContextStrategy;
      synced_parent_seq: number;
      parent_latest_seq: number;
      cache_eligible: boolean;
      effective_provider: ProviderKind;
      effective_acp_agent_id?: string | null;
      effective_model?: string | null;
      warm_reused?: boolean;
    }
  | {
      kind: "thinking_delta";
      request_id: string;
      text_delta: string;
    }
  | {
      kind: "step_started";
      request_id: string;
      step: SideQuestionStepRecord;
    }
  | {
      kind: "step_updated";
      request_id: string;
      step: SideQuestionStepRecord;
    }
  | {
      kind: "write_blocked";
      request_id: string;
      notice: SideQuestionWriteBlockNotice;
    }
  | {
      kind: "blocks";
      request_id: string;
      blocks: RichBlockView[];
    }
  | {
      kind: "delta";
      request_id: string;
      text_delta: string;
    }
  | {
      kind: "done";
      request_id: string;
      full_text: string;
      error: string | null;
      cancelled?: boolean;
      usage?: SideQuestionUsage | null;
      blocks?: RichBlockView[];
    };

export interface SshHostItem {
  alias: string;
  host_name: string;
  user: string | null;
  port: number | null;
  display_target: string;
}

export interface LocalMachineInfo {
  hostname: string;
  host_id: string | null;
  os_arch: string;
}

export interface StagedAttachmentInfo {
  path: string;
  filename: string;
  size_bytes: number;
}

export interface ClipboardImagePayload {
  filename: string;
  mime_type: string;
  data_b64: string;
}

export type ToolStepKind =
  | "file_read"
  | "file_create"
  | "file_edit"
  | "search"
  | "shell"
  | "subagent"
  | "generic";

export interface ToolStepDescriptorView {
  kind: ToolStepKind;
  icon_kind?: ToolIconKindView;
  verb_key?: string;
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

export interface TurnFileDiffSummaryView {
  path: string;
  additions: number;
  deletions: number;
}

export interface TurnWorkCountsView {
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

export type WorkSummaryClauseKind =
  | "edited_files"
  | "created_files"
  | "read_files"
  | "searched_files"
  | "looked_for_files"
  | "searched_web"
  | "ran_commands"
  | "ran_agents"
  | "used_integration"
  | "used_tools"
  | "updated_plan"
  | "thought"
  | "asked_question"
  | "checked_permissions"
  | "notes"
  | "declined"
  | "completed_steps";

export interface WorkSummaryClauseView {
  kind: WorkSummaryClauseKind;
  count: number;
  target?: string | null;
  failed?: boolean;
}

export interface WorkSummaryResultView {
  counts: TurnWorkCountsView;
  clauses?: WorkSummaryClauseView[];
  label: string;
  live_label: string;
  live_detail?: string | null;
  label_includes_failure: boolean;
}

export interface TurnCompactionItemView {
  seq: number;
  label: string;
}

export type TurnLiveSegmentView =
  | {
      kind: "step_group";
      key: string;
      first_seq: number;
      items: TimelineItemView[];
      summary: WorkSummaryResultView;
      thought_duration_ms?: number | null;
      work_duration_ms?: number | null;
      started_at_ms?: number | null;
      latest_activity_ms?: number | null;
      has_following_content: boolean;
      has_running_step: boolean;
      work_ordinal?: number;
      fold_hint?: TurnFoldHintView | null;
    }
  | {
      kind: "assistant_message";
      key: string;
      item: TimelineItemView;
    }
  | {
      kind: "agent_message";
      key: string;
      item: TimelineItemView;
    }
  | {
      kind: "notice";
      key: string;
      item: TimelineItemView;
    }
  | {
      kind: "compaction";
      key: string;
      label: string;
    }
  | {
      kind: "wakeup";
      key: string;
      label: string;
    };

export interface StageTurnView {
  key: string;
  turn_index: number;
  anchor_seq: number;
  user_prompt: TimelineItemView | null;
  agent_message?: TimelineItemView | null;
  is_compaction_command: boolean;
  folded_steps: TimelineItemView[];
  work_counts: TurnWorkCountsView;
  work_summary_clauses?: WorkSummaryClauseView[];
  work_summary_label: string;
  work_summary_live_label: string;
  work_summary_live_detail?: string | null;
  work_summary_includes_failure: boolean;
  thought_duration_ms: number | null;
  work_duration_ms?: number | null;
  turn_duration_ms: number | null;
  terminal_reply: TimelineItemView | null;
  last_assistant_reply?: TimelineItemView | null;
  notices: TimelineItemView[];
  compactions: TurnCompactionItemView[];
  live_segments: TurnLiveSegmentView[];
  turn_diffs: TurnFileDiffSummaryView[];
  has_error: boolean;
  has_unrecovered_error: boolean;
  has_active_item: boolean;
  started_at_ms: number | null;
  completed_at_ms: number | null;
  latest_activity_ms?: number | null;
  latest_visible_progress_ms?: number | null;
  trailing_activity_started_at_ms?: number | null;
  fold_hint?: TurnFoldHintView | null;
  display_segments?: TurnLiveSegmentView[] | null;
  has_visible_body?: boolean;
  fork_up_to_seq?: number | null;
  footer_reply_text?: string | null;
  effective_work_duration_ms?: number | null;
}

export type SessionTouchedFileAction = "created" | "edited" | "read";

export interface SessionTouchedFileView {
  path: string;
  display_path: string;
  short_label?: string;
  action: SessionTouchedFileAction;
  additions: number;
  deletions: number;
  last_seq: number;
}

export type StageActivityWavePartKind =
  | "awaiting_subagents"
  | "running_subagents"
  | "background_tasks"
  | "timers"
  | "goal";

export type StageActivityWaveTone = "normal" | "warning";

export type StageActivityWavePrimarySection = "subagents" | "tasks" | "goals";

export interface StageActivityBackgroundTaskInput {
  id: string;
  kind: SessionBackgroundTaskKind;
  title?: string | null;
  command?: string | null;
}

export interface StageActivityWaveInput {
  running_subagents_count: number;
  awaiting_subagents_count: number;
  running_background_tasks: StageActivityBackgroundTaskInput[];
  armed_timers_count: number;
  has_active_goal: boolean;
  is_foreground_running: boolean;
}

export interface StageActivityWavePartView {
  kind: StageActivityWavePartKind;
  count: number;
  tone: StageActivityWaveTone;
}

export interface StageActivityWaveView {
  parts: StageActivityWavePartView[];
  secondary_hint?: string | null;
  tone: StageActivityWaveTone;
  primary_section: StageActivityWavePrimarySection;
  awaiting_subagent_count: number;
  running_subagent_count: number;
  background_task_count: number;
  armed_timer_count: number;
  has_goal: boolean;
}

export interface OverviewSideQuestionItemInput {
  id: string;
  question: string;
  is_streaming?: boolean;
}

export interface OverviewSideQuestionThreadInput {
  storage_key: string;
  thread_key: string;
  is_streaming?: boolean;
  entries: OverviewSideQuestionItemInput[];
}

export interface OverviewSideQuestionEntryView {
  id: string;
  storage_key: string;
  thread_key: string;
  thread_label?: string | null;
  text: string;
  is_streaming: boolean;
}

export interface OverviewSideQuestionSummaryView {
  entries: OverviewSideQuestionEntryView[];
  any_streaming: boolean;
}

export type SessionBackgroundTaskKind = "shell" | "wakeup" | "queued" | "timer";

export type SessionBackgroundTaskStatus = "running" | "queued";

export interface SessionBackgroundTaskView {
  id: string;
  kind: SessionBackgroundTaskKind;
  title: string;
  subtitle: string;
  status: SessionBackgroundTaskStatus;
  started_at_ms: number | null;
  command: string | null;
  output_preview: string | null;
  log_path?: string | null;
}

export interface SubagentLineageStepView {
  host_id: string;
  host_name?: string | null;
  agent_id: string;
  title: string;
}

export interface SessionSubagentEntryView {
  id: string;
  role: string;
  prompt_preview: string;
  status: "running" | "completed" | "failed" | "denied";
  child_agent_id: string | null;
  provider_subagent_id?: string | null;
  last_seq: number;
  host_id?: string | null;
  host_name?: string | null;
  parent_agent_id?: string | null;
  parent_host_id?: string | null;
  depth?: number;
  lineage?: SubagentLineageStepView[];
  avatar_slug?: string | null;
  provider?: ProviderKind | null;
  model?: string | null;
  updated_at_ms?: number | null;
}

export type RewindCheckpointKind = "git_tree" | "recorded_diffs" | "none";

export interface RewindPreviewFileView {
  path: string;
  action: "modify" | "delete" | "restore" | string;
  additions: number;
  deletions: number;
  reverse_unified_diff: string;
  has_external_conflict: boolean;
  diff_file?: DiffFileView | null;
}

export interface RewindSafetyWarnings {
  shared_cwd_peer_handles?: string[];
  shell_command_count: number;
  active_child_subagent_count: number;
}

export interface RewindPreviewView {
  agent_id: string;
  to_seq: number;
  checkpoint_kind: RewindCheckpointKind;
  files: RewindPreviewFileView[];
  external_conflicts: string[];
  safety_warnings?: RewindSafetyWarnings | null;
}

export interface NativeApprovalNotificationRequest {
  host_id: string;
  agent_id: string;
  permission_request_id?: string | null;
  title: string;
  body: string;
  is_plan_approval?: boolean;
  human_only?: boolean;
  risk_level?: string | null;
  allow_decision?: string | null;
  deny_decision?: string | null;
}

export interface NativeNotificationDispatchResult {
  delivered: boolean;
  interactive: boolean;
  actions_mode: "approve_deny_open" | "open_to_review_only" | string;
  backend: string;
}

export interface NativeNotificationOpenPayload {
  host_id: string;
  agent_id: string;
  permission_request_id?: string | null;
}

export interface NativeNotificationResolvedPayload {
  host_id: string;
  agent_id: string;
  permission_request_id: string;
  decision: string;
}

export interface SessionPullRequestView {
  url: string;
  number: number;
  repo: string;
  title?: string | null;
  last_seq: number;
}

export interface SessionLinkView {
  url: string;
  label: string;
  host: string;
  last_seq: number;
}

export type SessionPlanStepStatus = "pending" | "in_progress" | "completed" | "skipped" | "failed";

export interface SessionPlanStepView {
  id: string;
  title: string;
  status: SessionPlanStepStatus;
  active_form?: string;
  updated_seq: number;
}

export interface SessionOutlinePromptView {
  seq: number;
  preview: string;
}

export interface SessionInsightsView {
  outline_prompts?: SessionOutlinePromptView[];
  plan_steps?: SessionPlanStepView[];
  touched_files: SessionTouchedFileView[];
  background_tasks: SessionBackgroundTaskView[];
  subagents: SessionSubagentEntryView[];
  ancestor_lineage?: SubagentLineageStepView[];
  detected_local_urls: string[];
  pull_requests?: SessionPullRequestView[];
  detected_links?: SessionLinkView[];
}

export interface AgentStageView {
  revision: number;
  host_id: string;
  agent: AgentCardView | null;
  turns: StageTurnView[];
  window_start_turn_index?: number;
  total_turn_count?: number;
  has_older_turns?: boolean;
  has_older_history?: boolean;
  oldest_loaded_seq?: number;
  pending_permissions: TimelineItemView[];
  pending_questions: TimelineItemView[];
  pending_plan_approval?: PendingPlanApprovalView | null;
  session_turn_diffs: DiffFileView[];
  insights: SessionInsightsView;
  latest_seq: number;
  aux_revision?: number;
  active_turn_key?: string | null;
}

export interface AgentStageDeltaView {
  revision: number;
  host_id: string;
  agent: AgentCardView | null;
  replace_from_turn_index: number;
  window_start_turn_index?: number;
  changed_turns: StageTurnView[];
  total_turn_count: number;
  has_older_turns?: boolean;
  has_older_history?: boolean;
  oldest_loaded_seq?: number;
  pending_permissions: TimelineItemView[];
  pending_questions: TimelineItemView[];
  pending_plan_approval?: PendingPlanApprovalView | null;
  session_turn_diffs: DiffFileView[];
  insights: SessionInsightsView;
  latest_seq: number;
  reset: boolean;
  aux_revision?: number;
  aux_unchanged?: boolean;
  active_turn_key?: string | null;
}

export type SidebarProjectSort = "recent" | "alphabetical" | "manual";

export type SidebarThreadFilter = "all" | "active_unread";

export interface SidebarConversationView {
  host_id: string;
  agent: AgentCardView;
  is_worktree: boolean;
  is_pinned: boolean;
  is_unread: boolean;
  seen_seq: number;
}

export interface SidebarWorkspaceGroupView {
  workspace_id: string;
  title: string;
  mission_goal?: string | null;
  cwd: string;
  git_branch?: string | null;
  is_worktree: boolean;
  board_revision: number;
  has_conflict: boolean;
  peer_count: number;
  running_count: number;
  awaiting_count?: number;
  unread_count: number;
  is_multi_agent: boolean;
  is_curated?: boolean;
  scope_key?: string;
  is_collapsed?: boolean;
  conversations: SidebarConversationView[];
}

export interface SidebarProjectGroupView {
  id: string;
  host_id: string;
  name: string;
  primary_cwd: string;
  directories: string[];
  git_branch: string | null;
  is_git_repo?: boolean;
  nested_git_repos?: NestedGitRepo[];
  pinned_project_id: string | null;
  is_home_workspace: boolean;
  sort_weight_ms: number;
  sort_order_key?: string;
  scope_key?: string;
  is_collapsed?: boolean;
  conversations: SidebarConversationView[];
  workspaces?: SidebarWorkspaceGroupView[];
  workspace_ids?: string[];
  unclassified_conversations?: SidebarConversationView[];
}

export interface LaunchpadProjectView {
  id: string;
  host_id: string;
  name: string;
  path: string;
  branch: string | null;
  is_git_repo?: boolean;
  nested_git_repos?: NestedGitRepo[];
}

export interface FleetSidebarView {
  revision: number;
  sort?: SidebarProjectSort;
  filter?: SidebarThreadFilter;
  projects: SidebarProjectGroupView[];
  launchpad_projects: LaunchpadProjectView[];
  needs_attention: SidebarConversationView[];
  pinned_conversations: SidebarConversationView[];
}

export type StepDisplayMode = "always_collapsed" | "expand_active" | "always_expanded";

export interface ClientUiPreferencesView {
  revision: number;
  updated_at_ms: number;
  sidebar_sort_mode: SidebarProjectSort;
  sidebar_filter_mode: SidebarThreadFilter;
  collapsed_project_ids: string[];
  collapsed_workspace_ids: string[];
  hidden_project_keys: string[];
  thread_manual_order: Record<string, string[]>;
  active_turn_send_behavior: "queue" | "steer";
  step_display_mode?: StepDisplayMode;
  coalesce_exploration: boolean;
  default_session_mode: SessionMode;
  default_provider?: ProviderKind | null;
  default_model_by_provider: Record<string, string>;
  default_effort_by_provider: Record<string, ReasoningEffort>;
  default_fast_mode_by_provider: Record<string, boolean>;
  project_account_slots?: Record<string, string>;
  default_use_worktree: boolean;
  worktree_branch_prefix: string;
  theme_mode: "system" | "light" | "dark";
  locale: "system" | "en" | "zh-CN" | "ja";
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

export interface ClientUiPreferencesPatch {
  sidebar_sort_mode?: SidebarProjectSort;
  sidebar_filter_mode?: SidebarThreadFilter;
  collapsed_project_ids?: Record<string, boolean>;
  collapsed_workspace_ids?: Record<string, boolean>;
  hidden_project_keys?: Record<string, boolean>;
  thread_manual_order?: Record<string, string[]>;
  active_turn_send_behavior?: "queue" | "steer";
  step_display_mode?: StepDisplayMode;
  coalesce_exploration?: boolean;
  default_session_mode?: string;
  default_provider?: string;
  default_model_by_provider?: Record<string, string | null>;
  default_effort_by_provider?: Record<string, string | null>;
  default_fast_mode_by_provider?: Record<string, boolean>;
  project_account_slots?: Record<string, string | null>;
  default_use_worktree?: boolean;
  worktree_branch_prefix?: string;
  theme_mode?: string;
  locale?: string;
  enter_to_send?: boolean;
  notify_on_approval?: boolean;
  notify_on_turn_complete?: boolean;
  notify_on_agent_error?: boolean;
  notify_on_goal_finished?: boolean;
  notify_sound_enabled?: boolean;
  notify_quiet_hours_enabled?: boolean;
  notify_quiet_start_hour?: number;
  notify_quiet_end_hour?: number;
  pa_last_visit_ms?: Record<string, number>;
  dismissed_goal_ids_add?: string[];
  custom_keybindings?: Record<string, string>;
}

export interface ClientThreadPrefSeed {
  host_id: string;
  agent_id: string;
  seen_seq: number;
  is_pinned: boolean;
  pinned_order: number;
  updated_at_ms: number;
}

export interface FleetSidebarRequest {
  sort: SidebarProjectSort;
  filter: SidebarThreadFilter;
  query: string;
  active_host_id: string | null;
  active_agent_id: string | null;
  active_cwd: string | null;
}

export interface ModelSelectionRequest {
  host_id: string | null;
  provider: ProviderKind;
  desired_model: string | null;
  desired_effort: ReasoningEffort | null;
}

export interface ResolvedModelSelectionView {
  provider: ProviderKind;
  catalog: ProviderModelCatalog;
  selected_model_id: string | null;
  selected_model_label: string;
  selected_effort: ReasoningEffort | null;
  selected_effort_label: string | null;
  thinking_options: ThinkingOptionSpec[];
  supports_fast_mode?: boolean;
  context_window_label?: string | null;
}

export type ExternalLinkClassification =
  | "unsupported"
  | "public_web"
  | "local_or_private_web"
  | "non_web_scheme";

export type OrbitLinkTargetView =
  | { kind: "anchor"; fragment: string }
  | { kind: "external"; url: string }
  | { kind: "browser"; url: string }
  | {
      kind: "file";
      raw_path: string;
      start_line?: number | null;
      end_line?: number | null;
      column?: number | null;
    };

export interface InlineArtifactDirectiveView {
  id?: string | null;
  title?: string | null;
  resource_uri?: string | null;
  index: number;
}

export type ComposerPromptDispatchAction =
  | "send_idle"
  | "steer"
  | "enqueue_server"
  | "enqueue_local";

export interface ComposerPromptDispatchInput {
  has_active_agent: boolean;
  is_foreground_running: boolean;
  is_awaiting_permission: boolean;
  has_pending_permissions?: boolean;
  has_pending_questions?: boolean;
  supports_server_queue: boolean;
  wants_steer: boolean;
  is_voice?: boolean;
}

export interface SanitizedComposerDraftView {
  text: string;
  original_bytes: number;
  sanitized_bytes: number;
  truncated: boolean;
}

export type ClientPlatform = "desktop" | "ios" | "android" | "harmony" | "web";

export type SlashDirective =
  | "plan"
  | "goal"
  | "review"
  | "compact"
  | "orbit"
  | "orbit-handoff"
  | "orbit-committee"
  | "orbit-advisor";

export interface SlashCommandView {
  id: string;
  command: string;
  label: string;
  description: string;
  shortcut_key: string | null;
  icon_key: string;
  keywords: string[];
  desktop_only: boolean;
  argument_hint?: string | null;
  skill_id?: string;
}

export type ReviewDiffScope =
  | { kind: "smart" }
  | { kind: "uncommitted" }
  | { kind: "staged" }
  | { kind: "base_branch"; base_ref?: string | null }
  | { kind: "commit"; sha: string };

export interface SlashCommandInvocation {
  command_skill_id?: string | null;
  command_args?: string;
  skill_ids?: string[];
  review_scope?: ReviewDiffScope | null;
}

export interface RuntimeMcpPromptInput {
  server_name: string;
  prompt_name: string;
  description?: string;
  argument_hint?: string | null;
}

export interface RuntimeProviderCommandInput {
  name: string;
  description?: string;
  argument_hint?: string | null;
}

export interface CommandCatalogQuery {
  host_id?: string | null;
  cwd?: string | null;
  agent_id?: string | null;
  acp_agent_id?: string | null;
  query?: string;
  platform?: ClientPlatform;
  is_draft_session?: boolean;
  provider?: ProviderKind | null;
  model?: string | null;
  active_mode?: SessionMode | null;
  fast_mode_enabled?: boolean;
  has_active_goal?: boolean;
  active_loop_count?: number;
  supports_command_kernel_v2?: boolean;
  managed_skills?: ManagedSkillRecord[];
  mcp_prompts?: RuntimeMcpPromptInput[];
  provider_commands?: RuntimeProviderCommandInput[];
}

export interface SlashCommandDescriptorView {
  id: string;
  command: string;
  insert_text: string;
  label: string;
  description: string;
  argument_hint?: string | null;
  category: string;
  tier: "primary" | "secondary" | string;
  source: "builtin" | "custom_command" | "skill" | "mcp_prompt" | "provider" | string;
  source_badge?: string | null;
  action_kind: string;
  icon_key: string;
  shortcut_key?: string | null;
  keywords: string[];
  aliases: string[];
  is_active: boolean;
  available_in_draft: boolean;
  disabled_reason?: string | null;
  skill_id?: string | null;
}

export interface ResolveSlashInputRequest {
  host_id?: string | null;
  cwd?: string | null;
  agent_id?: string | null;
  acp_agent_id?: string | null;
  raw_text: string;
  contexts?: ComposerContextInput[];
  quotes?: ComposerQuoteInput[];
  pastes?: ComposerPasteInput[];
  platform?: ClientPlatform;
  is_draft_session?: boolean;
  is_from_human?: boolean;
  provider?: ProviderKind | null;
  active_mode?: SessionMode | null;
  fast_mode_enabled?: boolean;
  supports_command_kernel_v2?: boolean;
  managed_skills?: ManagedSkillRecord[];
}

export interface ResolvedSlashPlanView {
  kind:
    | "not_slash"
    | "send_prompt"
    | "open_goal_panel"
    | "set_mode"
    | "set_model"
    | "set_effort"
    | "set_fast_mode"
    | "ask_btw"
    | "compact"
    | "fork"
    | "rewind"
    | "new_session"
    | "loop_action"
    | "monitor_action"
    | "open_panel"
    | "copy_last_reply"
    | "error"
    | string;
  leading_command?: string | null;
  subaction?: string | null;
  wire_prompt: string;
  display_prompt: string;
  badges: PromptBadge[];
  command_invocation?: SlashCommandInvocation | null;
  effective_mode_override?: SessionMode | null;
  force_queue_if_busy_non_plan: boolean;
  target_mode?: SessionMode | null;
  target_model?: string | null;
  target_effort?: ReasoningEffort | null;
  fast_mode_enabled?: boolean | null;
  argument_text: string;
  focus?: string | null;
  follow_up_prompt?: string | null;
  fork_worktree: boolean;
  fork_branch?: string | null;
  rewind_steps?: number | null;
  cron_expr?: string | null;
  loop_prompt?: string | null;
  max_runs?: number | null;
  interval_label?: string | null;
  duration_secs?: number | null;
  monitor_note?: string | null;
  panel?: string | null;
  terminal_command?: string | null;
  browser_url?: string | null;
  diff_staged: boolean;
  error_message?: string | null;
}

export type ComposerContextInput =
  | { kind: "image"; path: string; filename: string }
  | { kind: "pdf"; path: string; filename: string }
  | { kind: "audio"; path: string; filename: string }
  | { kind: "video"; path: string; filename: string }
  | { kind: "staged_file"; path: string; filename: string }
  | { kind: "workspace_file"; path: string }
  | { kind: "git_diff"; staged: boolean; label: string; diff_text?: string | null }
  | { kind: "terminal_output"; label: string; content: string }
  | { kind: "assistant_quote"; label: string; content: string }
  | { kind: "workspace_peer"; handle: string; summary: string }
  | {
      kind: "code_symbol";
      name: string;
      symbol_kind: string;
      path: string;
      start_line: number;
      end_line: number;
      signature?: string | null;
      container?: string | null;
      language: string;
      snippet?: string | null;
    }
  | {
      kind: "dom_element";
      selector: string;
      tag: string;
      text_preview: string;
      attributes: Record<string, string>;
      computed_box?: PickedElementBox | null;
      outer_html_excerpt: string;
      page_url: string;
    }
  | {
      kind: "workspace_folder";
      path: string;
      file_count: number;
      tree_summary?: string | null;
    }
  | {
      kind: "pull_request";
      number: number;
      title: string;
      url?: string | null;
      state?: string | null;
      head_ref?: string | null;
      base_ref?: string | null;
      summary?: string | null;
    }
  | {
      kind: "web_url";
      url: string;
      label?: string | null;
    };

export interface ComposerQuoteInput {
  path: string;
  line_number: number | null;
  code: string;
}

export interface ComposerPasteInput {
  label: string;
  filename: string | null;
  content: string;
}

export interface ComposePromptRequest {
  provider: ProviderKind;
  raw_text: string;
  explicit_directive: SlashDirective | null;
  host_id: string | null;
  cwd: string | null;
  contexts: ComposerContextInput[];
  quotes: ComposerQuoteInput[];
  pastes: ComposerPasteInput[];
}

export type FastModeSlashAction = "toggle" | "enable" | "disable";

export interface ComposedPromptView {
  wire_prompt: string;
  display_prompt: string;
  badges: PromptBadge[];
  effective_directive: SlashDirective | null;
  is_compact: boolean;
  is_btw: boolean;
  btw_question: string | null;
  is_fork?: boolean;
  fork_worktree?: boolean;
  fork_branch?: string | null;
  fork_prompt?: string | null;
  fast_mode_action?: FastModeSlashAction | null;
  is_empty: boolean;
}

export interface UsageDailyPoint {
  date: string;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens?: number;
  cost_usd: number;
  turns: number;
}

export interface UsageModelBreakdown {
  provider: string;
  model: string;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens?: number;
  cost_usd: number;
  turns: number;
}

export interface UsageProjectBreakdown {
  workspace_cwd: string;
  cost_usd: number;
  total_tokens: number;
  turns: number;
}

export interface QuotaDepletionForecast {
  provider: string;
  account_slot_id?: string | null;
  window_label: string;
  remaining_percent: number;
  burn_rate_pct_per_hour: number;
  estimated_depletion_secs?: number | null;
  resets_in_secs?: number | null;
  likely_to_exhaust_before_reset: boolean;
}

export interface ContextSegment {
  category: string;
  label: string;
  tokens: number;
  percent: number;
}

export type ContextOccupancyLevel = "normal" | "warning" | "critical";

export interface ContextConsumerItem {
  label: string;
  category: string;
  tokens: number;
  detail?: string | null;
}

export interface ContextOccupancyBreakdown {
  agent_id: string;
  model: string;
  context_window_tokens: number;
  total_used_tokens: number;
  occupancy_percent: number;
  level?: ContextOccupancyLevel;
  segments: ContextSegment[];
  top_consumers?: ContextConsumerItem[];
}

export interface SessionUsage {
  agent_id: string;
  turns: number;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens: number;
  estimated_cost_usd: number;
  cache_savings_usd: number;
}

export interface TurnTelemetry {
  output_tps?: number | null;
  ttft_ms?: number | null;
  active_generation_ms: number;
  timed_output_tokens?: number;
  total_duration_ms: number;
  steps?: number;
  model_duration_ms?: number;
  tool_duration_ms?: number;
  ttft_sum_ms?: number;
  ttft_samples?: number;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens: number;
  estimated_cost_usd: number;
  cost_is_official?: boolean;
  is_streaming: boolean;
  is_estimated: boolean;
  model?: string | null;
  updated_at_ms: number;
}

export interface SessionTelemetryStats {
  turns: number;
  steps: number;
  model_duration_ms: number;
  tool_duration_ms: number;
  active_generation_ms: number;
  ttft_sum_ms: number;
  ttft_samples: number;
  output_tps?: number | null;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens: number;
  cost_usd: number;
  cache_savings_usd: number;
  cost_is_official: boolean;
}

export interface SessionTelemetrySnapshot {
  agent_id: string;
  last_turn?: TurnTelemetry | null;
  session_usage: SessionUsage;
  session_stats?: SessionTelemetryStats;
}

export interface UsageInsightsSnapshot {
  days: number;
  total_cost_usd: number;
  total_cache_savings_usd: number;
  total_input_tokens: number;
  total_output_tokens: number;
  total_cache_read_tokens: number;
  total_cache_write_tokens?: number;
  total_turns: number;
  daily: UsageDailyPoint[];
  by_model: UsageModelBreakdown[];
  by_project: UsageProjectBreakdown[];
  forecasts: QuotaDepletionForecast[];
}

export interface WorkspaceSymbolEntry {
  name: string;
  kind: string;
  path: string;
  start_line: number;
  end_line: number;
  signature?: string | null;
  container?: string | null;
  language: string;
}

export interface WorkspaceSymbolsView {
  host_id: string;
  cwd: string;
  symbols: WorkspaceSymbolEntry[];
  truncated: boolean;
}

export interface MentionCandidateView {
  key: string;
  kind: string;
  token_label: string;
  title: string;
  subtitle: string;
  file_path: string;
  git_status: string;
  score: number;
  symbol_kind?: string;
  start_line?: number;
  end_line?: number;
  signature?: string | null;
  container?: string | null;
  language?: string;
}

export type LspConfigSource = "builtin" | "project_json" | "user_config";

export type LspServerState = "stopped" | "starting" | "ready" | "error" | "unavailable";

export type LspDiagnosticSeverity = "error" | "warning" | "info" | "hint";

export interface LspServerStatus {
  id: string;
  name: string;
  state: LspServerState;
  workspace_cwd: string;
  binary_path?: string | null;
  diagnostics_count: number;
  error?: string | null;
  language_ids: string[];
  file_extensions: string[];
  source: LspConfigSource;
}

export interface LspDiagnostic {
  path: string;
  line: number;
  col: number;
  end_line: number;
  end_col: number;
  severity: LspDiagnosticSeverity;
  message: string;
  source?: string | null;
  code?: string | null;
}

export interface LspLocation {
  path: string;
  line: number;
  col: number;
  end_line: number;
  preview?: string | null;
}

export interface LspRange {
  line: number;
  col: number;
  end_line: number;
  end_col: number;
}

export interface LspHoverInfo {
  contents: string;
  format: "markdown" | "plaintext" | string;
  range?: LspRange | null;
}

export interface LspReferenceLocation {
  path: string;
  line: number;
  character: number;
  end_line: number;
  end_character: number;
  preview_line?: string | null;
}

export interface LspCompletionItem {
  label: string;
  kind: string;
  detail?: string | null;
  documentation?: string | null;
  insert_text?: string | null;
  sort_text?: string | null;
  filter_text?: string | null;
}

export interface LspTextEdit {
  line: number;
  col: number;
  end_line: number;
  end_col: number;
  new_text: string;
}

export interface LspFileTextEdits {
  path: string;
  edits: LspTextEdit[];
}

export interface LspWorkspaceEdit {
  file_edits: LspFileTextEdits[];
}

export interface LspCommand {
  title: string;
  command: string;
  arguments?: unknown[];
}

export interface LspCodeAction {
  title: string;
  kind?: string | null;
  is_preferred: boolean;
  edit?: LspWorkspaceEdit | null;
  command?: LspCommand | null;
}

export interface LspWorkspaceEditResult {
  applied: boolean;
  modified_files: string[];
  total_edits: number;
}

export interface MentionRankRequest {
  host_id: string;
  cwd: string;
  query: string;
  limit: number;
  workspace_id?: string | null;
  active_agent_id?: string | null;
}

export type FimMode = "off" | "subtle" | "eager";

export interface FimConfig {
  mode: FimMode;
  endpoint_url: string | null;
  model: string | null;
  api_key_env: string | null;
  max_tokens: number;
  timeout_ms: number;
  allow_fast_cli_fallback: boolean;
}

export interface InlineEditInput {
  cwd: string;
  file_path: string;
  language: string | null;
  prefix: string;
  suffix: string;
  cursor_line: number;
  cursor_col: number;
}

export interface InlineEditResult {
  request_id: string;
  completion: string;
  latency_ms: number;
  source: string;
}

export type PrPatrolSeverity = "P0" | "P1" | "P2";

export type PrPatrolCategory =
  | "security"
  | "correctness"
  | "concurrency"
  | "performance"
  | "maintainability";

export interface PrPatrolFinding {
  id: string;
  severity: PrPatrolSeverity;
  category: PrPatrolCategory;
  file_path: string;
  start_line: number;
  end_line: number;
  title: string;
  summary: string;
  evidence: string;
  suggested_fix: string;
  verified_by_stage2: boolean;
  confidence: number;
}

export interface PrPatrolReport {
  repo_root: string;
  base_ref: string;
  head_ref: string;
  pr_number: number | null;
  files_reviewed: number;
  candidates_found: number;
  findings: PrPatrolFinding[];
  dropped_false_positives: number;
  summary: string;
  duration_ms: number;
}

export interface ComposerDraftConfig {
  provider?: ProviderKind | null;
  acp_agent_id?: string | null;
  model?: string | null;
  effort?: ReasoningEffort | null;
  fast_mode?: boolean | null;
  mode?: SessionMode | null;
}

export interface ComposerDraftState {
  scope_key: string;
  text: string;
  config?: ComposerDraftConfig | null;
  revision: number;
  updated_at_ms: number;
  origin_client_id?: string | null;
}

export type CoreNotification =
  | { kind: "fleet_changed"; revision: number }
  | { kind: "host_changed"; revision: number; host_id: string }
  | { kind: "timeline_changed"; revision: number; host_id: string; agent_id: string }
  | { kind: "git_changed"; revision: number; host_id: string; cwd: string }
  | {
      kind: "terminal_changed";
      revision: number;
      host_id: string;
      slot: number;
      raw_bytes: number[];
    }
  | {
      kind: "composer_draft_changed";
      revision: number;
      host_id: string;
      scope_key: string;
    }
  | {
      kind: "ui_preferences_changed";
      revision: number;
    };

export type HookEventKind =
  | "session_start"
  | "pre_prompt_submit"
  | "pre_tool_use"
  | "post_tool_use"
  | "post_file_edit"
  | "notification"
  | "turn_stop"
  | "session_end";

export type HookScope = "user_global" | "project_orbit";

export type HookDecision = "allow" | "block" | "modify";

export type HookAction =
  | {
      type: "command";
      command: string;
      args: string[];
      env: Record<string, string>;
    }
  | {
      type: "http_webhook";
      url: string;
      headers: Record<string, string>;
    };

export interface LifecycleHookRule {
  id: string;
  name: string;
  scope: HookScope;
  event: HookEventKind;
  matcher?: string | null;
  action: HookAction;
  timeout_ms: number;
  enabled: boolean;
  trusted: boolean;
  description?: string | null;
}

export interface HookExecutionRecord {
  id: string;
  hook_id: string;
  hook_name: string;
  event: HookEventKind;
  matched_target?: string | null;
  decision: HookDecision;
  reason?: string | null;
  exit_code?: number | null;
  duration_ms: number;
  stdout_preview: string;
  stderr_preview: string;
  executed_at_ms: number;
}

export interface LifecycleHooksSnapshotView {
  hooks: LifecycleHookRule[];
  recent_executions: HookExecutionRecord[];
  project_hooks_trusted: boolean;
}

export type TriggerSourceKind = "github" | "slack" | "linear" | "generic_webhook";

export type TriggerDispatchTarget =
  | {
      type: "existing_agent";
      agent_id: string;
    }
  | {
      type: "spawn_workspace_agent";
      cwd: string;
      provider: ProviderKind;
      model?: string | null;
      mode: SessionMode;
    };

export interface GitHubPollConfig {
  repo: string;
  poll_interval_secs: number;
  watch_prs: boolean;
  watch_issues: boolean;
  watch_ci_failures: boolean;
  has_token: boolean;
}

export interface EventTriggerRecord {
  trigger_id: string;
  name: string;
  source: TriggerSourceKind;
  event_filters: string[];
  prompt_template: string;
  target: TriggerDispatchTarget;
  webhook_path: string;
  has_secret: boolean;
  masked_secret?: string | null;
  github_poll?: GitHubPollConfig | null;
  enabled: boolean;
  trigger_count: number;
  last_triggered_at_ms?: number | null;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface EventTriggerDelivery {
  delivery_id: string;
  trigger_id: string;
  source: TriggerSourceKind;
  event_type: string;
  status:
    | "dispatched"
    | "filtered"
    | "rejected_signature"
    | "rate_limited"
    | "duplicate"
    | "error"
    | string;
  summary: string;
  dispatched_agent_id?: string | null;
  received_at_ms: number;
}

export interface EventTriggersSnapshotView {
  triggers: EventTriggerRecord[];
  recent_deliveries: EventTriggerDelivery[];
  base_webhook_url: string;
}

export interface UpsertEventTriggerRequest {
  host_id: string;
  trigger_id?: string | null;
  name: string;
  source: TriggerSourceKind;
  event_filters: string[];
  prompt_template: string;
  target: TriggerDispatchTarget;
  secret?: string | null;
  keep_existing_secret: boolean;
  github_poll?: GitHubPollConfig | null;
  github_token?: string | null;
  keep_existing_token: boolean;
  enabled: boolean;
}

export interface ReattachTerminalEvent {
  request_id?: string | null;
  host_id: string;
  terminal_id: string;
  title: string;
  cwd: string;
  slot?: number | null;
}

export interface OrbitTransportBackend {
  invoke<T>(command: string, args?: InvokeArgs, options?: InvokeOptions): Promise<T>;
  subscribe(handler: (event: CoreNotification) => void): Promise<void>;
}

// --- M3 Security, Audit Chain, Diagnostics & External IDE Migration ---

export type SandboxMode = "off" | "workspace_write" | "strict_read_only";

export interface SandboxPolicy {
  mode: SandboxMode;
  writable_roots: string[];
  denied_read_paths: string[];
  allow_network: boolean;
  allowed_domains: string[];
  denied_domains: string[];
}

export interface AuditChainVerification {
  verified_entries: number;
  broken_seq: number | null;
  signed_checkpoints: number;
}

export interface AuditChainExportView {
  jsonl: string;
  next_after_seq: number | null;
}

export type MigrationConflict = "skip" | "overwrite" | "rename";

export type ExternalIdeSource = "claude" | "codex" | "antigravity" | "cursor" | "vscode";

export interface ExternalIdeMigrationItem {
  source: string;
  kind: string;
  name: string;
  destination: string;
  decision: string;
}

// --- M4 Project Memory ---

export type MemoryStatus = "hypothesis" | "confirmed" | "needs_revalidation";

export type MemoryCategory =
  | "architecture"
  | "convention"
  | "debugging"
  | "workflow"
  | "decision"
  | "preference";

export interface ProjectMemoryItem {
  id: string;
  workspace_root: string;
  title: string;
  content: string;
  category: MemoryCategory;
  status: MemoryStatus;
  confidence: number;
  file_paths: string[];
  tags: string[];
  source_provider: string | null;
  source_agent_id: string | null;
  source_path: string | null;
  access_count: number;
  created_at_ms: number;
  updated_at_ms: number;
  last_accessed_ms: number;
}

export interface ProjectMemorySearchHit {
  item: ProjectMemoryItem;
  score: number;
  fts_rank: number | null;
  vector_rank: number | null;
}

export interface UpsertProjectMemoryRequest {
  host_id: string;
  cwd: string;
  id?: string | null;
  title: string;
  content: string;
  category: MemoryCategory;
  status?: MemoryStatus | null;
  file_paths?: string[];
  tags?: string[];
}

// --- M5 WASM Plugins ---

export type OrbitPluginUiSlot = "side_panel_tab" | "stage_card" | "settings_panel";

export type OrbitPluginDirection = "horizontal" | "vertical";

export type OrbitPluginTone = "neutral" | "info" | "success" | "warning" | "danger";

export type OrbitPluginButtonVariant = "secondary" | "primary";

export interface OrbitPluginCapabilities {
  fs_read_globs: string[];
  http_domains: string[];
  hook_events: string[];
  max_fuel: number | null;
  max_memory_bytes: number | null;
}

export interface OrbitPluginMcpOp {
  name: string;
  description: string;
}

export interface OrbitPluginUiSlotDecl {
  slot: OrbitPluginUiSlot;
  title: string;
}

export interface OrbitPluginManifest {
  id: string;
  name: string;
  version: string;
  description: string;
  author: string | null;
  wasm_entry: string;
  capabilities: OrbitPluginCapabilities;
  mcp_ops: OrbitPluginMcpOp[];
  ui_slots: OrbitPluginUiSlotDecl[];
}

export interface InstalledPluginView {
  manifest: OrbitPluginManifest;
  enabled: boolean;
}

export type OrbitPluginUiNode =
  | {
      type: "stack";
      direction: OrbitPluginDirection;
      gap?: number;
      children: OrbitPluginUiNode[];
    }
  | {
      type: "card";
      title: string;
      subtitle?: string | null;
      children: OrbitPluginUiNode[];
    }
  | {
      type: "key_value";
      label: string;
      value: string;
      tone?: OrbitPluginTone;
    }
  | {
      type: "badge";
      text: string;
      tone?: OrbitPluginTone;
    }
  | {
      type: "table";
      columns: string[];
      rows: string[][];
    }
  | {
      type: "markdown";
      content: string;
    }
  | {
      type: "button";
      label: string;
      action_id: string;
      variant?: OrbitPluginButtonVariant;
      payload?: unknown;
    }
  | {
      type: "form_input";
      field_id: string;
      label: string;
      placeholder?: string | null;
      value?: string | null;
    };

export interface OrbitPluginUiSpec {
  root: OrbitPluginUiNode;
}

// --- M6 Voice Control Plane ---

export type VoiceSttBackend =
  | "local_whisper"
  | "local_sense_voice"
  | "open_ai_compatible"
  | "system_client_fallback";

export type VoiceTtsBackend =
  | "local_kokoro"
  | "open_ai_compatible"
  | "system_native"
  | "disabled";

export interface VoiceConfig {
  enabled: boolean;
  stt_backend: VoiceSttBackend;
  tts_backend: VoiceTtsBackend;
  language: string | null;
  vad_threshold: number;
  preroll_ms: number;
  silence_hangover_ms: number;
  auto_speak_responses: boolean;
  voice_id: string | null;
  openai_endpoint_url: string | null;
  openai_api_key_env: string | null;
  stt_model_id: string;
  tts_model_id: string;
}

export type VoiceModelKind = "vad" | "stt" | "tts";

export interface VoiceModelDescriptor {
  id: string;
  kind: VoiceModelKind;
  name: string;
  size_bytes: number;
  sha256: string;
  download_url: string;
  installed: boolean;
  local_path: string | null;
}

export interface VoiceHostCapabilities {
  local_whisper: boolean;
  local_sense_voice: boolean;
  local_kokoro: boolean;
  system_native_tts: boolean;
  system_client_fallback: boolean;
}

export interface VoiceConfigState {
  config: VoiceConfig;
  models: VoiceModelDescriptor[];
  capabilities: VoiceHostCapabilities;
}

export type VoiceIntent =
  | { kind: "send_prompt"; text: string }
  | { kind: "switch_agent"; query: string }
  | { kind: "read_last_reply" }
  | { kind: "queue_status" }
  | { kind: "approve_permission"; request_id: string; confirmed: boolean }
  | { kind: "deny_permission"; request_id: string }
  | { kind: "cancel" };

export type VoiceApprovalSafety =
  | "allowed"
  | "requires_spoken_confirmation"
  | "requires_visual_confirmation";

export interface VoiceTranscriptionResult {
  text: string;
  language: string | null;
  duration_ms: number;
  backend_used: VoiceSttBackend;
  parsed_intent: VoiceIntent | null;
  approval_safety?: VoiceApprovalSafety | null;
}

export interface VoiceSpeechResult {
  audio_wav_base64: string;
  mime_type: string;
  duration_ms: number;
  backend_used: VoiceTtsBackend;
}

export interface GitBranchValidationView {
  valid: boolean;
  normalized: string | null;
  error: string | null;
}

export interface ParsedHunkHeaderView {
  old_start: number;
  old_count: number;
  new_start: number;
  new_count: number;
  section_heading: string;
}

export interface DiffHunkInput {
  header?: string | null;
  old_start?: number | null;
  old_count?: number | null;
  new_start?: number | null;
  new_count?: number | null;
  section_heading?: string | null;
  lines: DiffLineView[];
  is_new_file?: boolean;
  is_deleted_file?: boolean;
  truncated?: boolean;
}

export interface IndexedDiffHunkView {
  hunk_index: number;
  header_line_index: number;
  header: string;
  old_start: number;
  old_count: number;
  new_start: number;
  new_count: number;
  section_heading: string | null;
  lines: DiffLineView[];
  is_new_file: boolean;
  is_deleted_file: boolean;
  truncated: boolean;
}

export type BoardSectionKind = "decisions" | "tasks" | "findings" | "custom";

export interface ParsedBoardSectionView {
  key: string;
  raw_heading: string;
  display_title: string;
  kind: BoardSectionKind;
  markdown: string;
}

export interface ParsedWorkspaceBoardView {
  extracted_goal: string | null;
  sections: ParsedBoardSectionView[];
  open_task_count: number;
  done_task_count: number;
  is_empty_or_boilerplate: boolean;
}

export type CronExprKind = "cron5" | "every_interval";

export interface CronValidationView {
  valid: boolean;
  normalized: string | null;
  kind: CronExprKind | null;
  description: string | null;
  error: string | null;
}

export interface MathUnicodeFallbackView {
  text: string;
  complex: boolean;
}
