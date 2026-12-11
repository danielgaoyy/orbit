import { StepDisplayMode, TurnFoldHintDto } from '../../model/OrbitTypes';
import {
  OrbitLiveSegmentModel,
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from '../../model/viewmodels/OrbitStageModels';
import {
  isAgentBackgroundWaiting,
  isAgentForegroundRunning
} from '../composer/ComposerDispatchLogic';

export const STAGE_LONG_STEP_LIST_THRESHOLD: number = 12;
export const STAGE_RECENT_VISIBLE_STEP_COUNT: number = 8;
export const STEP_GROUP_AUTO_COLLAPSE_DELAY_MS: number = 300;

export type AgentVisibilityKind = 'hidden' | 'direct_prompt_bubble' | 'inline_card';

export interface StepFoldSliceResult {
  totalSteps: number;
  threshold: number;
  recentVisible: number;
  hiddenCount: number;
  startIndex: number;
  isCollapsible: boolean;
  trailingFailureStart: number | null;
}

export interface StepItemSummaryInput {
  itemType: string;
  status: string;
}

export function findTrailingUnrecoveredFailureStartFromSummaries(
  items: StepItemSummaryInput[]
): number | null {
  let failureStart: number | null = null;
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    if (item.itemType !== 'tool_call') {
      continue;
    }
    if (item.status === 'failed' || item.status === 'denied') {
      if (failureStart === null) {
        failureStart = i;
      }
    } else if (item.status === 'completed') {
      failureStart = null;
    }
  }
  return failureStart;
}

export function findTrailingUnrecoveredFailureStart(
  items: OrbitTimelineItemModel[]
): number | null {
  let failureStart: number | null = null;
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    if (item.itemType !== 'tool_call') {
      continue;
    }
    if (item.status === 'failed' || item.status === 'denied') {
      if (failureStart === null) {
        failureStart = i;
      }
    } else if (item.status === 'completed') {
      failureStart = null;
    }
  }
  return failureStart;
}

export function resolveStepFoldSlice(
  items: OrbitTimelineItemModel[],
  foldHint: TurnFoldHintDto | null,
  earlierStepsRevealed: boolean
): StepFoldSliceResult {
  const threshold = foldHint !== null && foldHint.threshold > 0
    ? foldHint.threshold
    : STAGE_LONG_STEP_LIST_THRESHOLD;
  const recentVisible = foldHint !== null && foldHint.recent_visible > 0
    ? foldHint.recent_visible
    : STAGE_RECENT_VISIBLE_STEP_COUNT;
  const totalSteps = items.length;
  const rawHidden = foldHint !== null
    ? Math.max(0, Math.min(foldHint.hidden_count, totalSteps))
    : (totalSteps > threshold ? Math.max(0, totalSteps - recentVisible) : 0);
  const isCollapsible = rawHidden > 0;
  const hiddenCount = earlierStepsRevealed ? 0 : rawHidden;
  const startIndex = earlierStepsRevealed ? 0 : rawHidden;
  const trailingFailureStart = foldHint !== null
    ? (foldHint.trailing_failure_start !== undefined ? foldHint.trailing_failure_start : null)
    : findTrailingUnrecoveredFailureStart(items);
  return {
    totalSteps: totalSteps,
    threshold: threshold,
    recentVisible: recentVisible,
    hiddenCount: hiddenCount,
    startIndex: startIndex,
    isCollapsible: isCollapsible,
    trailingFailureStart: trailingFailureStart
  };
}

export function resolveStepFoldCounts(
  totalSteps: number,
  foldHint: TurnFoldHintDto | null,
  earlierStepsRevealed: boolean
): StepFoldSliceResult {
  const threshold = foldHint !== null && foldHint.threshold > 0
    ? foldHint.threshold
    : STAGE_LONG_STEP_LIST_THRESHOLD;
  const recentVisible = foldHint !== null && foldHint.recent_visible > 0
    ? foldHint.recent_visible
    : STAGE_RECENT_VISIBLE_STEP_COUNT;
  const isCollapsible = totalSteps > threshold;
  const rawHidden = isCollapsible ? Math.max(0, totalSteps - recentVisible) : 0;
  const hiddenCount = earlierStepsRevealed ? 0 : rawHidden;
  const startIndex = earlierStepsRevealed ? 0 : rawHidden;
  const trailingFailureStart =
    foldHint !== null && foldHint.trailing_failure_start !== undefined
      ? foldHint.trailing_failure_start
      : null;
  return {
    totalSteps: totalSteps,
    threshold: threshold,
    recentVisible: recentVisible,
    hiddenCount: hiddenCount,
    startIndex: startIndex,
    isCollapsible: isCollapsible,
    trailingFailureStart: trailingFailureStart
  };
}

export function shouldAutoExpandToolRow(
  originalIndex: number,
  itemType: string,
  status: string,
  trailingFailureStart: number | null
): boolean {
  if (trailingFailureStart === null || originalIndex < trailingFailureStart) {
    return false;
  }
  return itemType === 'tool_call' && (status === 'failed' || status === 'denied');
}

export function isLiveCompactionSegment(segKey: string, label: string): boolean {
  if (segKey.startsWith('compact-live-')) {
    return true;
  }
  return /compacting|compaction requested/i.test(label);
}

/**
 * Optimistic turn confirmation transitions `anchorSeq: 0 -> >0`, which must keep
 * the user's explicit `earlierStepsRevealed` expansion intact. A rewind or different
 * committed anchor resets the reveal state back to collapsed.
 */
export function reconcileEarlierStepsRevealOnAnchorChange(
  prevAnchorSeq: number,
  nextAnchorSeq: number,
  prevRevealed: boolean
): boolean {
  if (!prevRevealed) {
    return false;
  }
  if (prevAnchorSeq === 0 && nextAnchorSeq > 0) {
    return true;
  }
  if (prevAnchorSeq === nextAnchorSeq) {
    return true;
  }
  return false;
}

export function resolveAgentVisibility(rawVisibility: string): AgentVisibilityKind {
  if (rawVisibility === 'hidden') {
    return 'hidden';
  }
  if (rawVisibility === 'direct_prompt_bubble') {
    return 'direct_prompt_bubble';
  }
  return 'inline_card';
}

export function isAgentMessageVisible(rawVisibility: string): boolean {
  return resolveAgentVisibility(rawVisibility) !== 'hidden';
}

export const DIRECTIVE_COLLAPSE_CHAR_THRESHOLD: number = 240;
export const DIRECTIVE_COLLAPSE_LINE_THRESHOLD: number = 4;

/**
 * Canonical 4-client threshold: collapse delegated directives over 240 chars or 4 lines.
 */
export function isDelegatedDirectiveLong(text: string): boolean {
  const trimmed = text.trim();
  if (trimmed.length === 0) {
    return false;
  }
  return (
    trimmed.length > DIRECTIVE_COLLAPSE_CHAR_THRESHOLD ||
    trimmed.split('\n').length > DIRECTIVE_COLLAPSE_LINE_THRESHOLD
  );
}

/**
 * Scheme A1 cross-client rule distinguishing delegated task directives (left-aligned recessed card)
 * from human-authored prompts (right-aligned elevated bubble):
 * - All prompts inside provider-native subagents are parent-delegated directives.
 * - Legacy managed child opening prompts (`turnIndex === 0`, no attachment badges) without
 *   `initial_prompt_source` also render as delegated directives.
 * - Subsequent (`turnIndex > 0` or badge-bearing) prompts in managed subagents remain human bubbles.
 */
export function shouldRenderUserPromptAsDelegatedDirective(
  isProviderSubagent: boolean,
  turnIndex: number,
  hasParentAgent: boolean,
  badgeCount: number
): boolean {
  if (isProviderSubagent) {
    return true;
  }
  return turnIndex === 0 && hasParentAgent && badgeCount === 0;
}

/**
 * "Silent when normal" delivery status filter: hide routine `dispatched` / `settled` states and
 * surface only non-normal `queued`, `dropped`, or `failed` indicators.
 */
export function visibleAgentMessageDeliveryStatus(rawStatus: string): string {
  if (rawStatus === 'queued' || rawStatus === 'dropped' || rawStatus === 'failed') {
    return rawStatus;
  }
  return '';
}

export function formatElapsedDurationSec(totalSec: number): string {
  const safe = Math.max(0, Math.floor(totalSec));
  if (safe < 60) {
    return `${safe}s`;
  }
  if (safe < 3600) {
    const mins = Math.floor(safe / 60);
    const rem = safe % 60;
    return rem > 0 ? `${mins}m ${rem}s` : `${mins}m`;
  }
  const hours = Math.floor(safe / 3600);
  const remMins = Math.floor((safe % 3600) / 60);
  return remMins > 0 ? `${hours}h ${remMins}m` : `${hours}h`;
}

/**
 * Cross-client tri-state outer step-group disclosure rule:
 * - Explicit user toggle (`userExpandState`: 1 = expanded, -1 = collapsed) ALWAYS wins.
 * - `always_expanded`: outer step groups default to expanded (inner earlier-step fold & tool details stay closed).
 * - Trailing unrecovered failures (`autoOpenForError`) remain expanded when settled.
 * - `expand_active` (default): only the latest actively running trailing outer group expands automatically,
 *   holding briefly (`STEP_GROUP_AUTO_COLLAPSE_DELAY_MS = 300ms`) on `active -> settled` transitions.
 * - `always_collapsed`: collapsed unless `autoOpenForError` is true.
 */
export function resolveStepGroupEffectiveExpanded(
  userExpandState: number,
  autoOpenForError: boolean,
  stepDisplayMode: StepDisplayMode = 'always_collapsed',
  isAutoExpandCandidate: boolean = false,
  holdingAutoCollapse: boolean = false
): boolean {
  if (userExpandState > 0) {
    return true;
  }
  if (userExpandState < 0) {
    return false;
  }
  if (stepDisplayMode === 'always_expanded') {
    return true;
  }
  if (autoOpenForError) {
    return true;
  }
  if (stepDisplayMode === 'expand_active') {
    return isAutoExpandCandidate || holdingAutoCollapse;
  }
  return false;
}

export function isThoughtOnlyStepGroup(items: OrbitTimelineItemModel[]): boolean {
  if (items.length === 0) {
    return false;
  }
  for (let i = 0; i < items.length; i++) {
    if (items[i].itemType !== 'assistant_thinking') {
      return false;
    }
  }
  return true;
}

export function countTrailingUnrecoveredFailures(items: OrbitTimelineItemModel[]): number {
  const start = findTrailingUnrecoveredFailureStart(items);
  if (start === null) {
    return 0;
  }
  let count = 0;
  for (let i = start; i < items.length; i++) {
    const item = items[i];
    if (item.itemType === 'tool_call' && (item.status === 'failed' || item.status === 'denied')) {
      count += 1;
    }
  }
  return count;
}

export function resolveEffectiveWorkDurationMs(
  workDurationMs: number,
  turnDurationMs: number,
  startedAtMs: number,
  completedAtMs: number
): number {
  if (workDurationMs >= 1000) {
    return workDurationMs;
  }
  if (turnDurationMs >= 1000) {
    return turnDurationMs;
  }
  if (startedAtMs > 0 && completedAtMs > startedAtMs) {
    const span = completedAtMs - startedAtMs;
    if (span >= 1000) {
      return span;
    }
  }
  return 0;
}

export interface RelativeTimestampParts {
  kind: 'none' | 'just_now' | 'mins' | 'hours' | 'days' | 'date';
  value: number;
  dateText: string;
}

export function formatRelativeTimestampParts(
  timestampMs: number,
  nowSec: number
): RelativeTimestampParts {
  if (!Number.isFinite(timestampMs) || timestampMs <= 0) {
    return { kind: 'none', value: 0, dateText: '' };
  }
  const diffSec = Math.max(0, Math.floor(nowSec - timestampMs / 1000));
  if (diffSec < 60) {
    return { kind: 'just_now', value: 0, dateText: '' };
  }
  const mins = Math.floor(diffSec / 60);
  if (mins < 60) {
    return { kind: 'mins', value: mins, dateText: '' };
  }
  const hours = Math.floor(mins / 60);
  if (hours < 24) {
    return { kind: 'hours', value: hours, dateText: '' };
  }
  const days = Math.floor(hours / 24);
  if (days < 7) {
    return { kind: 'days', value: days, dateText: '' };
  }
  const d = new Date(timestampMs);
  const month = d.getMonth() + 1;
  const day = d.getDate();
  return { kind: 'date', value: days, dateText: `${month}/${day}` };
}

export interface ActiveTurnAgentStatusInput {
  isRunning: boolean;
  statusState: string;
  activityState?: string;
  statusLabel?: string;
  hasBackgroundTasks?: boolean | null;
  isAwaitingPermission?: boolean;
  hasPendingPermissions?: boolean;
  hasPendingQuestions?: boolean;
}

/**
 * Exact HarmonyOS port of Desktop `isHiddenWakeupLabel`
 * (`apps/desktop/src/components/stage/stage-helpers.ts:975-982`).
 */
export function isHiddenWakeupLabel(label: string | null | undefined): boolean {
  if (typeof label !== 'string') {
    return true;
  }
  const trimmed = label.trim();
  if (trimmed.length === 0) {
    return true;
  }
  return (
    /^waiting for\b/i.test(trimmed) ||
    /^resumed from background task\b/i.test(trimmed) ||
    trimmed.startsWith('已从后台任务恢复') ||
    trimmed.startsWith('バックグラウンドタスクから再開')
  );
}

/**
 * Exact HarmonyOS port of Desktop segment wakeup filtering & deduplication
 * (`apps/desktop/src/components/stage/stage-turn-card.tsx:421-430`):
 * suppresses empty / `Waiting for ...` / `Resumed from background task` wakeup dividers
 * and collapses consecutive duplicate wakeup dividers with the same label.
 */
export function filterVisibleDisplaySegments(
  rawSegments: OrbitLiveSegmentModel[]
): OrbitLiveSegmentModel[] {
  const out: OrbitLiveSegmentModel[] = [];
  for (let i = 0; i < rawSegments.length; i++) {
    const seg = rawSegments[i];
    if (seg.kind === 'wakeup') {
      if (isHiddenWakeupLabel(seg.label)) {
        continue;
      }
      const prev = out.length > 0 ? out[out.length - 1] : null;
      if (
        prev !== null &&
        prev.kind === 'wakeup' &&
        prev.label.trim().toLowerCase() === seg.label.trim().toLowerCase()
      ) {
        continue;
      }
    }
    out.push(seg);
  }
  return out;
}

/**
 * Exact HarmonyOS port of Desktop `isCompactionMarkerTurn`
 * (`apps/desktop/src/components/stage/stage-helpers.ts:1236-1241`).
 */
export function isCompactionMarkerTurn(turn: OrbitStageTurnModel): boolean {
  if (
    !turn.isCompactionCommand ||
    turn.foldedSteps.length > 0 ||
    turn.terminalReply !== null ||
    turn.lastAssistantReply !== null
  ) {
    return false;
  }
  const segs = turn.displaySegments.length > 0 ? turn.displaySegments : turn.liveSegments;
  for (let i = 0; i < segs.length; i++) {
    if (segs[i].kind === 'step_group' || segs[i].kind === 'assistant_message') {
      return false;
    }
  }
  return true;
}

/**
 * Exact HarmonyOS port of Desktop `resolveTurnForkSeq`
 * (`apps/desktop/src/components/stage/stage-helpers.ts:948-969`).
 * Computes the inclusive maximum timeline `seq` across the entire turn so forking
 * a historical turn preserves that turn's assistant reply and tool outputs.
 */
export function resolveTurnForkUpToSeq(turn: OrbitStageTurnModel): number | null {
  if (turn.forkUpToSeq !== null && turn.forkUpToSeq > 0) {
    return turn.forkUpToSeq;
  }
  let maxSeq = 0;
  const record = (seq: number | null | undefined): void => {
    if (typeof seq === 'number' && seq > maxSeq) {
      maxSeq = seq;
    }
  };
  record(turn.anchorSeq);
  record(turn.userPrompt !== null ? turn.userPrompt.seq : 0);
  record(turn.agentMessage !== null ? turn.agentMessage.seq : 0);
  record(turn.terminalReply !== null ? turn.terminalReply.seq : 0);
  record(turn.lastAssistantReply !== null ? turn.lastAssistantReply.seq : 0);
  for (let i = 0; i < turn.foldedSteps.length; i++) {
    record(turn.foldedSteps[i].seq);
  }
  for (let i = 0; i < turn.notices.length; i++) {
    record(turn.notices[i].seq);
  }
  for (let i = 0; i < turn.compactions.length; i++) {
    record(turn.compactions[i].seq);
  }
  const scanSegments = (segs: OrbitLiveSegmentModel[]): void => {
    for (let i = 0; i < segs.length; i++) {
      const seg = segs[i];
      if (seg.kind === 'step_group') {
        for (let j = 0; j < seg.items.length; j++) {
          record(seg.items[j].seq);
        }
      } else if (seg.item !== null) {
        record(seg.item.seq);
      }
    }
  };
  scanSegments(turn.liveSegments);
  scanSegments(turn.displaySegments);
  return maxSeq > 0 ? maxSeq : null;
}

export function hasStreamingAssistantMessage(turn: OrbitStageTurnModel): boolean {
  if (turn.terminalReply !== null && turn.terminalReply.streaming) {
    return true;
  }
  if (turn.lastAssistantReply !== null && turn.lastAssistantReply.streaming) {
    return true;
  }
  const checkSegs = (segs: OrbitLiveSegmentModel[]): boolean => {
    for (let i = segs.length - 1; i >= 0; i--) {
      const seg = segs[i];
      if (seg.kind === 'assistant_message' && seg.item !== null && seg.item.streaming) {
        return true;
      }
    }
    return false;
  };
  return checkSegs(turn.displaySegments) || checkSegs(turn.liveSegments);
}

function segmentContributesVisibleTurnBody(seg: OrbitLiveSegmentModel): boolean {
  if (seg.kind === 'wakeup') {
    return !isHiddenWakeupLabel(seg.label);
  }
  if (seg.kind === 'agent_message') {
    if (seg.item === null) {
      return false;
    }
    const vis = resolveAgentVisibility(seg.item.agentVisibility);
    return vis === 'inline_card';
  }
  return true;
}

/**
 * Exact HarmonyOS port of Desktop `hasBody` in `getTurnFooter`
 * (`apps/desktop/src/components/stage/stage-helpers.ts:1264-1274`):
 * A turn made up solely of a user prompt, hidden wakeups, hidden inter-agent callbacks,
 * direct prompt bubbles, or a compaction marker has no assistant footer toolbar.
 */
export function hasVisibleTurnBody(turn: OrbitStageTurnModel): boolean {
  if (turn.hasVisibleBodyKnown) {
    return turn.hasVisibleBody;
  }
  if (isCompactionMarkerTurn(turn)) {
    return false;
  }
  const segs = turn.liveSegments.length > 0 ? turn.liveSegments : turn.displaySegments;
  if (segs.length > 0) {
    for (let i = 0; i < segs.length; i++) {
      if (segmentContributesVisibleTurnBody(segs[i])) {
        return true;
      }
    }
    return false;
  }
  return (
    turn.foldedSteps.length > 0 ||
    turn.terminalReply !== null ||
    turn.lastAssistantReply !== null ||
    turn.notices.length > 0
  );
}

/**
 * Authoritative active-turn key resolution aligned with Desktop (`stream-stage.tsx:979-985`)
 * and iOS (`StreamStageView.swift:41-46`, `OrbitIosStore.swift:1239-1248`).
 *
 * Uses agent foreground-running status + awaiting permission/question gates instead of
 * per-item `hasActiveItem` alone so `TurnFooter`, `StageChangesBar`, and step disclosures
 * NEVER flicker in the gaps between tool calls or intermediate assistant replies.
 */
export function resolveActiveTurnKeyFromState(
  lastTurnKey: string,
  agent: ActiveTurnAgentStatusInput | null,
  lastTurnHasActiveItem: boolean,
  lastTurnHasStreamingReply: boolean = false
): string {
  if (lastTurnKey.length === 0) {
    return '';
  }
  if (agent !== null) {
    const isPassiveWaiting =
      agent.statusState === 'waiting' ||
      agent.activityState === 'waiting_for_subagent' ||
      agent.activityState === 'waiting_for_background_task' ||
      agent.activityState === 'waiting_for_timer' ||
      agent.activityState === 'waiting_for_goal';
    const foregroundRunning =
      !isPassiveWaiting &&
      (agent.activityState === 'initializing' ||
        agent.activityState === 'thinking' ||
        agent.activityState === 'working' ||
        isAgentForegroundRunning(
          agent.isRunning,
          agent.hasBackgroundTasks,
          agent.statusLabel
        ));
    const awaitingGate =
      agent.activityState === 'awaiting_permission' ||
      agent.isAwaitingPermission === true ||
      agent.statusState === 'awaiting_permission' ||
      agent.hasPendingPermissions === true ||
      agent.hasPendingQuestions === true;
    const initializing = agent.statusState === 'initializing';
    if (foregroundRunning || awaitingGate || initializing) {
      return lastTurnKey;
    }
    const backgroundWaiting =
      isPassiveWaiting ||
      isAgentBackgroundWaiting(
        agent.hasBackgroundTasks,
        agent.statusLabel
      );
    if (
      !backgroundWaiting &&
      agent.statusState !== 'closed' &&
      agent.statusState !== 'error' &&
      lastTurnHasStreamingReply
    ) {
      return lastTurnKey;
    }
    return '';
  }
  return lastTurnHasActiveItem || lastTurnHasStreamingReply ? lastTurnKey : '';
}

export interface ResolveTurnFooterOptions {
  isActive: boolean;
  isLastTurn: boolean;
  canFork: boolean;
}

export interface ResolvedTurnFooterModel {
  replyText: string;
  forkUpToSeq: number | null;
  showFork: boolean;
  completedAtMs: number;
}

function resolveTurnFooterReplyText(turn: OrbitStageTurnModel): string {
  if (turn.footerReplyText.length > 0) {
    return turn.footerReplyText;
  }
  if (turn.lastAssistantReply !== null && turn.lastAssistantReply.rawText.trim().length > 0) {
    return turn.lastAssistantReply.rawText.trim();
  }
  if (turn.terminalReply !== null && turn.terminalReply.rawText.trim().length > 0) {
    return turn.terminalReply.rawText.trim();
  }
  const segs = turn.displaySegments.length > 0 ? turn.displaySegments : turn.liveSegments;
  for (let i = segs.length - 1; i >= 0; i--) {
    const seg = segs[i];
    if (seg.kind === 'assistant_message' && seg.item !== null && seg.item.rawText.trim().length > 0) {
      return seg.item.rawText.trim();
    }
  }
  return '';
}

/**
 * Exact HarmonyOS port of Desktop `getTurnFooter`
 * (`apps/desktop/src/components/stage/stage-helpers.ts:1250-1287`).
 * - Always hidden while `options.isActive` is true (zero mid-turn flicker).
 * - Hidden on compaction markers and bodyless / prompt-only / hidden-wakeup turns.
 * - Uses `completedAtMs` only (never falls back to `startedAtMs`).
 * - Resolves `forkUpToSeq` to the turn's inclusive maximum `seq`.
 */
export function resolveTurnFooterModel(
  turn: OrbitStageTurnModel,
  options: ResolveTurnFooterOptions
): ResolvedTurnFooterModel | null {
  if (options.isActive) {
    return null;
  }
  if (!hasVisibleTurnBody(turn)) {
    return null;
  }
  const replyText = resolveTurnFooterReplyText(turn);
  const forkUpToSeq = resolveTurnForkUpToSeq(turn);
  const completedAtMs = turn.completedAtMs > 0 ? turn.completedAtMs : 0;
  const showFork = options.canFork && (options.isLastTurn || forkUpToSeq !== null);
  if (replyText.length === 0 && !showFork && completedAtMs <= 0) {
    return null;
  }
  return {
    replyText: replyText,
    forkUpToSeq: forkUpToSeq,
    showFork: showFork,
    completedAtMs: completedAtMs
  };
}
