import { TurnFoldHintDto } from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';

export const STAGE_LONG_STEP_LIST_THRESHOLD: number = 12;
export const STAGE_RECENT_VISIBLE_STEP_COUNT: number = 8;
export const STAGE_STALL_THRESHOLD_MS: number = 120_000;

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

export function isTurnStalled(
  hasActiveItem: boolean,
  latestActivityMs: number | null,
  latestVisibleProgressMs: number | null
): boolean {
  if (!hasActiveItem || latestActivityMs === null || latestVisibleProgressMs === null) {
    return false;
  }
  return (latestActivityMs - latestVisibleProgressMs) > STAGE_STALL_THRESHOLD_MS;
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
 * Desktop-parity step-group disclosure rule (`apps/desktop/src/components/stage/stage-step-group.tsx`):
 * Groups default to collapsed (both live and settled) unless `autoOpenForError` is true;
 * explicit user toggle (`userExpandState`: 1 = expanded, -1 = collapsed) always wins.
 */
export function resolveStepGroupEffectiveExpanded(
  userExpandState: number,
  autoOpenForError: boolean
): boolean {
  if (userExpandState > 0) {
    return true;
  }
  if (userExpandState < 0) {
    return false;
  }
  return autoOpenForError;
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
