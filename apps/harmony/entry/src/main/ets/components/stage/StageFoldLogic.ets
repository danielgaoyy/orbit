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
  const mins = Math.floor(safe / 60);
  const rem = safe % 60;
  return rem > 0 ? `${mins}m ${rem}s` : `${mins}m`;
}
