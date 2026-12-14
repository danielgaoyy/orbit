/**
 * Shared domain interfaces and pure equivalence predicates for HarmonyOS stores.
 *
 * Extracted from `OrbitHarmonyStore.ets` so sub-stores (`OrbitGitReviewStore`,
 * `OrbitSideQuestionStore`, `OrbitWorkspaceToolsStore`, `OrbitAutomationsStore`,
 * `OrbitSubagentCrewStore`, etc.) can share contracts without circular dependencies.
 */

import {
  AgentCardDto,
  DiffFileDto,
  GitConflictEntryDto,
  GitPrStatusDto,
  GitRebaseStatusDto,
  GitReviewDto,
  GitStashEntryDto,
  GitStatusSnapshotDto,
  GoalRunRecordDto,
  MonitorWatchRecordDto,
  ScheduleSpecDto,
  SessionBackgroundTaskDto,
  SessionPlanStepDto,
  SessionSubagentEntryDto,
  SideQuestionStepDto,
  SideQuestionWriteBlockDto,
  ConditionalTimerRecordDto,
  WorkflowRunRecordDto,
  WorkspaceDto,
  WorkspaceEventRecordDto,
  ComposedPromptDto,
  PromptBadgeDto,
  QuotedDiffSnippet,
  ComposerAttachmentItem,
  InlineMentionRegistration
} from '../OrbitTypes';
import { OrbitStageTurnModel, OrbitTimelineItemModel } from '../viewmodels/OrbitStageModels';
import { OrbitStageRow, OrbitStageRowsDataSource } from '../viewmodels/OrbitStageRows';

export const EMPTY_STAGE_TURNS: OrbitStageTurnModel[] = [];
export const EMPTY_STAGE_ROWS: OrbitStageRow[] = [];
export const EMPTY_STAGE_ROWS_DATA_SOURCE: OrbitStageRowsDataSource =
  new OrbitStageRowsDataSource(EMPTY_STAGE_ROWS);
export const EMPTY_TIMELINE_MODELS: OrbitTimelineItemModel[] = [];
export const EMPTY_DIFF_FILES: DiffFileDto[] = [];
export const EMPTY_PLAN_STEPS: SessionPlanStepDto[] = [];
export const EMPTY_SUBAGENTS: SessionSubagentEntryDto[] = [];
export const EMPTY_BACKGROUND_TASKS: SessionBackgroundTaskDto[] = [];

export function agentCardsEquivalent(a: AgentCardDto | null, b: AgentCardDto | null): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.agent_id === b.agent_id &&
    a.workspace_id === b.workspace_id &&
    a.cwd === b.cwd &&
    a.title === b.title &&
    a.provider === b.provider &&
    a.model === b.model &&
    a.effort === b.effort &&
    a.fast_mode === b.fast_mode &&
    a.mode === b.mode &&
    a.status.state === b.status.state &&
    (a.status.source ?? '') === (b.status.source ?? '') &&
    (a.activity_state ?? '') === (b.activity_state ?? '') &&
    (a.foreground_phase ?? '') === (b.foreground_phase ?? '') &&
    a.status_label === b.status_label &&
    a.latest_seq === b.latest_seq &&
    a.is_running === b.is_running &&
    a.is_foreground_running === b.is_foreground_running &&
    a.is_background_waiting === b.is_background_waiting &&
    a.has_background_tasks === b.has_background_tasks &&
    a.has_armed_timers === b.has_armed_timers &&
    a.has_running_subagents === b.has_running_subagents &&
    a.has_pending_async_work === b.has_pending_async_work &&
    (a.waiting_on?.timers ?? 0) === (b.waiting_on?.timers ?? 0) &&
    (a.waiting_on?.subagents ?? 0) === (b.waiting_on?.subagents ?? 0) &&
    (a.waiting_on?.background_tasks ?? 0) === (b.waiting_on?.background_tasks ?? 0) &&
    (a.waiting_on?.goals ?? 0) === (b.waiting_on?.goals ?? 0) &&
    (a.foreground_started_at_ms ?? 0) === (b.foreground_started_at_ms ?? 0) &&
    a.attention === b.attention &&
    a.is_awaiting_permission === b.is_awaiting_permission &&
    a.archived_at_rfc3339 === b.archived_at_rfc3339 &&
    a.is_pinned === b.is_pinned &&
    a.is_unread === b.is_unread &&
    (a.queued_prompts?.length ?? 0) === (b.queued_prompts?.length ?? 0)
  );
}

export interface ScopedSubtreeParentNode {
  hostId: string;
  agentId: string;
  depth: number;
}

export interface DraftModelSelection {
  model: string;
  effort: string;
}

export interface SideQuestionDeltaBody {
  request_id?: string;
  text_delta?: string;
}

export interface SideQuestionDoneBody {
  request_id?: string;
  full_text?: string;
  error?: string | null;
  cancelled?: boolean;
}

export interface SideQuestionEnvelopeDto {
  kind?: string;
  request_id?: string;
  Delta?: SideQuestionDeltaBody;
  Done?: SideQuestionDoneBody;
  text_delta?: string;
  full_text?: string;
  error?: string | null;
  cancelled?: boolean;
  strategy?: string;
  step?: SideQuestionStepDto;
  notice?: SideQuestionWriteBlockDto;
}

export interface OrbitSideQuestionEntryItem {
  id: string;
  question: string;
  answer: string;
  thinking: string;
  error: string;
  streaming: boolean;
  cancelled: boolean;
  strategy: string;
  provider: string;
  model: string | null;
  steps: SideQuestionStepDto[];
  writeBlocks: string[];
  attachments: ComposerAttachmentItem[];
}

export interface OrbitScopedBoardData {
  workspace: WorkspaceDto | null;
  workspaceId: string;
  workspaceVerified: boolean;
  snapshotLoaded: boolean;
  content: string;
  revision: number;
  updatedBy: string;
  boardPath: string;
  peers: AgentCardDto[];
  events: WorkspaceEventRecordDto[];
}

export interface OrbitScopedAutomationsData {
  schedules: ScheduleSpecDto[];
  timers: ConditionalTimerRecordDto[];
  goals: GoalRunRecordDto[];
  monitors: MonitorWatchRecordDto[];
  workflows: WorkflowRunRecordDto[];
}

export interface OrbitWorkspaceFileWriteOutcome {
  ok: boolean;
  conflict: boolean;
  etag: string;
  currentContent: string | null;
  errorMessage: string;
}

export interface OrbitScopedBoardSaveOutcome {
  ok: boolean;
  conflict: boolean;
  currentRevision: number;
  currentContent: string;
  errorMessage: string;
  errorCode: string;
}

export interface OrbitWorktreeHandoffContext {
  hostId: string;
  workspaceId: string;
  sourceAgentId: string | null;
  cwd: string;
  branch: string;
  isWorktree: boolean;
  title: string;
}

export interface OrbitScopedGitCollabData {
  prStatus: GitPrStatusDto | null;
  stashes: GitStashEntryDto[];
  conflicts: GitConflictEntryDto[];
  rebaseStatus: GitRebaseStatusDto | null;
}

export interface OrbitScopedSideQuestionState {
  scopeKey: string;
  hostId: string;
  agentId: string | null;
  cwd: string;
  provider: string;
  model: string | null;
  effort: string;
  fastMode: boolean;
  hasModelOverride: boolean;
  draft: string;
  stagedAttachments: ComposerAttachmentItem[];
  isStagingAttachment: boolean;
  attachmentGeneration: number;
  prompt: string;
  answer: string;
  error: string;
  streaming: boolean;
  cancelled: boolean;
  strategy: string;
  entries: OrbitSideQuestionEntryItem[];
  requestId: string;
  requestToken: number;
  generation: number;
}

export interface OrbitSubagentBatchArchiveOutcome {
  archivedCount: number;
  queuedCount: number;
  dismissedCount: number;
  failedCount: number;
}

export interface OrbitHydratedRootResult {
  status: 'resolved' | 'failed';
  hostId: string;
  rootAgentId: string;
  unresolvedHostId: string | null;
}

export interface ArchivedSessionEntryDto {
  readonly hostId: string;
  readonly hostName: string;
  readonly agent: AgentCardDto;
}

export interface ArchivedSessionDeleteTarget {
  readonly hostId: string;
  readonly agentId: string;
}

export type OrbitGitDiffModeState = 'idle' | 'loading' | 'confirmed' | 'unverified';

export const ORBIT_MAX_GIT_DIFF_TRACKERS: number = 16;

export interface OrbitGitDiffModeTracker {
  hostId: string;
  normCwd: string;
  rawCwd: string;
  focusPath: string | null;
  staged: boolean;
  requestSeq: number;
  modeState: OrbitGitDiffModeState;
  baselineDiffRevision: number;
  confirmedDiffRevision: number;
  dirtyWhileHidden: boolean;
  lastStatus: GitStatusSnapshotDto | null;
  cachedSnapshot: GitReviewDto | null;
  settleTimerId: number;
  lastTouchedAt: number;
  nonErrorLoadingRecoveryBudget: number;
  lastObservedIdentityEpoch: number;
  lastObservedStatusRevision: number;
  lastHandledErrorRevision: number;
  pendingErrorRecovery: boolean;
  errorObservedStatusRevision: number;
}

export interface OrbitTimelinePrewarmTarget {
  readonly hostId: string;
  readonly agentId: string;
  readonly fetchRemote: boolean;
}

export interface FrozenAttachmentScope {
  hostId: string;
  agentId: string;
  cwd: string;
  attachmentGen: number;
}

export interface ComposedPromptWithActionsDto extends ComposedPromptDto {
  is_fork?: boolean;
  fork_worktree?: boolean;
  fork_branch?: string | null;
  fork_prompt?: string | null;
  fast_mode_action?: string | null;
}

export interface ComposerDraftExtras {
  badges: PromptBadgeDto[];
  quotedSnippets: QuotedDiffSnippet[];
  stagedAttachments: ComposerAttachmentItem[];
  inlineMentions: InlineMentionRegistration[];
  worktreeBranch: string;
}

export interface PendingIdleDraftSnapshot {
  hostId: string;
  agentId: string;
  rawText: string;
  slashDirective: string;
  badges: PromptBadgeDto[];
  quotedSnippets: QuotedDiffSnippet[];
  stagedAttachments: ComposerAttachmentItem[];
  inlineMentions: InlineMentionRegistration[];
  worktreeBranch: string;
}

export interface ScopedSubagentCacheEntry {
  sig: string;
  entries: SessionSubagentEntryDto[];
}
