import {
  AgentCardDto,
  GuardianAssessmentDto,
  PlanApprovalPayloadDto,
  RouterRecommendationDto
} from './OrbitCommonDto';
import {
  DiffFileDto,
  PromptBadgeDto,
  QuestionItemDto,
  RichBlockDto
} from './OrbitRichContentDto';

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
  human_only?: boolean;
  batch_eligible?: boolean;
  safety_risk_level?: string | null;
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

export interface WorkSummaryClauseDto {
  kind: string;
  count: number;
  target?: string | null;
  failed?: boolean;
}

export interface WorkSummaryResultDto {
  counts: TurnWorkCountsDto;
  clauses?: WorkSummaryClauseDto[];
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
  work_summary_clauses?: WorkSummaryClauseDto[];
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
