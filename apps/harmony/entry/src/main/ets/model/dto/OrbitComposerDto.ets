import { AgentCardDto, WorkspaceDto } from './OrbitCommonDto';
import { PromptBadgeDto } from './OrbitRichContentDto';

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
  account_slot_id?: string | null;
  command_invocation?: Object | null;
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

export interface SendPromptWithBehaviorRequestDto {
  host_id: string;
  agent_id: string;
  prompt: string;
  display_prompt?: string | null;
  badges_json?: string | null;
  behavior: 'steer' | 'queue' | 'interrupt';
  message_id?: string | null;
  command_invocation?: Object | null;
}

export interface CommandCatalogQueryDto {
  host_id?: string | null;
  query?: string;
  platform?: string;
  is_draft_session?: boolean;
  provider?: string | null;
  model?: string | null;
  active_mode?: string | null;
  fast_mode_enabled?: boolean;
  supports_command_kernel_v2?: boolean;
  managed_skills?: Object[];
}

export interface SlashCommandDescriptorDto {
  id: string;
  command: string;
  insert_text: string;
  label: string;
  description: string;
  argument_hint: string | null;
  category: string;
  tier: string;
  source: string;
  source_badge: string | null;
  action_kind: string;
  icon_key: string;
  shortcut_key: string | null;
  keywords: string[];
  aliases: string[];
  is_active: boolean;
  available_in_draft: boolean;
  disabled_reason: string | null;
  skill_id: string | null;
}

export interface ResolveSlashInputRequestDto {
  host_id?: string | null;
  cwd?: string | null;
  raw_text: string;
  contexts?: ComposerContextInputDto[];
  quotes?: ComposerQuoteInputDto[];
  pastes?: Object[];
  platform?: string;
  is_draft_session?: boolean;
  is_from_human?: boolean;
  provider?: string | null;
  active_mode?: string | null;
  fast_mode_enabled?: boolean;
  supports_command_kernel_v2?: boolean;
  managed_skills?: Object[];
}

export interface ResolvedSlashPlanDto {
  kind: string;
  leading_command?: string | null;
  subaction?: string | null;
  wire_prompt: string;
  display_prompt: string;
  badges: PromptBadgeDto[];
  command_invocation?: Object | null;
  effective_mode_override?: string | null;
  force_queue_if_busy_non_plan?: boolean;
  target_mode?: string | null;
  target_model?: string | null;
  target_effort?: string | null;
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
  diff_staged?: boolean;
  error_message?: string | null;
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
  context_window_label?: string | null;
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
    cleanProvider === 'augment' ||
    cleanProvider === 'dsh'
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

export interface SideQuestionStepDto {
  step_id: string;
  kind?: string;
  label: string;
  path?: string | null;
  command?: string | null;
  detail?: string | null;
  status: string;
}

export interface SideQuestionAttachmentDto {
  path: string;
  display_name?: string | null;
  mime_type?: string | null;
}

export interface SideQuestionQuoteDto {
  label: string;
  content: string;
  path?: string | null;
  start_line?: number | null;
  end_line?: number | null;
}

export interface SideQuestionWriteBlockDto {
  tool_name: string;
  reason: string;
}

export interface SideQuestionEntryDto {
  entry_id: string;
  seq: number;
  question: string;
  attachments?: SideQuestionAttachmentDto[];
  quotes?: SideQuestionQuoteDto[];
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
  attachments?: SideQuestionAttachmentDto[];
  quotes?: SideQuestionQuoteDto[];
  force_fresh_fork?: boolean;
  entry_id?: string | null;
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
  commandInvocationJson?: string | null;
  createdAtMs: number;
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
