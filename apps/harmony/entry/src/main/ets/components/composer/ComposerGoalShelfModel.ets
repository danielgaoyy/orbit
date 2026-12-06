import { GoalRunRecordDto } from '../../model/OrbitTypes';

/**
 * Duration (ms) a freshly-completed goal stays visible in the composer shelf
 * before auto-collapsing (unified across all 4 clients with Rust `GOAL_SUCCEEDED_AUTO_DISMISS_MS`: 4.0 s).
 */
export const GOAL_SUCCEEDED_AUTO_DISMISS_MS: number = 4000;

/**
 * Maximum age (ms) for a goal that transitioned to `succeeded` before the shelf
 * first observed it to still qualify for the fresh-completion banner.
 */
export const GOAL_SUCCEEDED_FRESH_HANDOFF_MS: number = 10_000;

export const GOAL_DISMISSED_MAX_IDS: number = 64;

export interface GoalShelfState {
  visibleGoal: GoalRunRecordDto | null;
  seenLiveActiveGoalId: string | null;
  pendingSucceededSinceMs: number | null;
  expanded: boolean;
}

export interface GoalShelfReconcileInput {
  goal: GoalRunRecordDto | null;
  nowMs: number;
  dismissedGoalIds: Set<string>;
  newTurnStarted: boolean;
}

export interface GoalShelfReconcileResult {
  state: GoalShelfState;
  autoDismissGoalId: string | null;
}

export interface GoalCriteriaCounts {
  passed: number;
  total: number;
}

export function createInitialGoalShelfState(): GoalShelfState {
  return {
    visibleGoal: null,
    seenLiveActiveGoalId: null,
    pendingSucceededSinceMs: null,
    expanded: false
  };
}

export function isGoalActiveOrPaused(status: string): boolean {
  return status === 'running' || status === 'verifying' || status === 'paused';
}

export function shouldConfirmGoalDismiss(status: string): boolean {
  return isGoalActiveOrPaused(status);
}

export function hasVisibleGoalPauseReason(goal: GoalRunRecordDto): boolean {
  return (
    goal.status === 'paused' &&
    goal.pause_reason !== undefined &&
    goal.pause_reason !== null &&
    goal.pause_reason.trim().length > 0
  );
}

export function hasGoalVerifyExitCode(goal: GoalRunRecordDto): boolean {
  return goal.last_verify_exit_code !== undefined && goal.last_verify_exit_code !== null;
}

export function countGoalCriteria(goal: GoalRunRecordDto): GoalCriteriaCounts {
  let passed = 0;
  for (let i = 0; i < goal.criteria.length; i++) {
    if (goal.criteria[i].passed) {
      passed += 1;
    }
  }
  return { passed: passed, total: goal.criteria.length };
}

export function formatGoalDuration(totalSecs: number): string {
  const safe = Math.max(0, Math.floor(totalSecs));
  if (safe < 60) {
    return `${safe}s`;
  }
  const mins = Math.floor(safe / 60);
  const remSecs = safe % 60;
  if (mins < 60) {
    return remSecs > 0 ? `${mins}m ${remSecs}s` : `${mins}m`;
  }
  const hours = Math.floor(mins / 60);
  const remMins = mins % 60;
  if (hours < 24) {
    return remMins > 0 ? `${hours}h ${remMins}m` : `${hours}h`;
  }
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 ? `${days}d ${remHours}h` : `${days}d`;
}

/**
 * Computes active elapsed seconds verbatim with desktop `apps/desktop/src/lib/goal-format.ts:31-46`:
 * - While `running` or `verifying`, adds live elapsed delta since `updated_at_ms` on top of
 *   `active_duration_secs` (or falls back to `started_at_ms` when `active_duration_secs == 0`).
 * - While paused or finished, freezes cleanly at `active_duration_secs` (or `finished_at_ms - started_at_ms`).
 */
export function resolveGoalElapsedSecs(goal: GoalRunRecordDto, nowMs: number): number {
  const recorded =
    goal.active_duration_secs !== undefined && goal.active_duration_secs !== null
      ? Math.max(0, Math.floor(goal.active_duration_secs))
      : 0;
  if (goal.status === 'running' || goal.status === 'verifying') {
    if (recorded > 0) {
      const delta = Math.max(0, Math.floor((nowMs - goal.updated_at_ms) / 1000));
      return recorded + delta;
    }
    const anchor =
      goal.updated_at_ms > goal.started_at_ms ? goal.started_at_ms : goal.updated_at_ms;
    return Math.max(0, Math.floor((nowMs - anchor) / 1000));
  }
  if (recorded > 0) {
    return recorded;
  }
  const endMs =
    goal.finished_at_ms !== undefined && goal.finished_at_ms !== null && goal.finished_at_ms > 0
      ? goal.finished_at_ms
      : goal.updated_at_ms;
  return Math.max(0, Math.floor((endMs - goal.started_at_ms) / 1000));
}

export interface GoalTailTurnSnapshot {
  scopeKey: string;
  tailTurnKey: string;
  totalTurnCount: number;
}

/**
 * Determines whether a genuine NEW turn was appended at the tail for the SAME session scope.
 * Loading older history prepends turns at index 0 while leaving `tailTurnKey` unchanged,
 * so it NEVER triggers a false `newTurnStarted` auto-dismiss!
 */
export function detectNewTurnAppendedForScope(
  prev: GoalTailTurnSnapshot | null,
  scopeKey: string,
  tailTurnKey: string,
  totalTurnCount: number
): boolean {
  if (prev === null || prev.scopeKey !== scopeKey || tailTurnKey.length === 0) {
    return false;
  }
  if (prev.tailTurnKey.length === 0) {
    return false;
  }
  return tailTurnKey !== prev.tailTurnKey && totalTurnCount >= prev.totalTurnCount;
}

/**
 * Pure state machine ported from `apps/desktop/src/components/composer/composer-goal-shelf-model.ts`.
 *
 * Rules:
 * - `running` / `verifying` / `paused`: always visible (unless manually dismissed by user).
 * - `succeeded`: shown only when observed transitioning from an active state or finished
 *   within `GOAL_SUCCEEDED_FRESH_HANDOFF_MS`; auto-collapses after `GOAL_SUCCEEDED_AUTO_DISMISS_MS`
 *   (2.8 s) when collapsed, or immediately when a new turn starts.
 * - `failed` / `canceled` / stale `succeeded`: hidden.
 * - A different `goal_id` resets `expanded` and reappears even if a previous goal was dismissed.
 */
export function reconcileGoalShelf(
  prev: GoalShelfState,
  input: GoalShelfReconcileInput
): GoalShelfReconcileResult {
  const goal = input.goal;
  if (goal === null) {
    return {
      state: {
        visibleGoal: null,
        seenLiveActiveGoalId: null,
        pendingSucceededSinceMs: null,
        expanded: false
      },
      autoDismissGoalId: null
    };
  }

  const prevVisibleId = prev.visibleGoal !== null ? prev.visibleGoal.goal_id : null;
  const isSameGoal = prevVisibleId === goal.goal_id;
  const nextExpanded = isSameGoal ? prev.expanded : false;

  if (input.dismissedGoalIds.has(goal.goal_id)) {
    return {
      state: {
        visibleGoal: null,
        seenLiveActiveGoalId: prev.seenLiveActiveGoalId === goal.goal_id ? null : prev.seenLiveActiveGoalId,
        pendingSucceededSinceMs: null,
        expanded: false
      },
      autoDismissGoalId: null
    };
  }

  if (isGoalActiveOrPaused(goal.status)) {
    return {
      state: {
        visibleGoal: goal,
        seenLiveActiveGoalId: goal.goal_id,
        pendingSucceededSinceMs: null,
        expanded: nextExpanded
      },
      autoDismissGoalId: null
    };
  }

  if (goal.status === 'succeeded') {
    const wasObservedLive = prev.seenLiveActiveGoalId === goal.goal_id;
    const alreadyShowingThis = isSameGoal && prev.visibleGoal !== null;
    const finishedMs =
      goal.finished_at_ms !== undefined && goal.finished_at_ms !== null && goal.finished_at_ms > 0
        ? goal.finished_at_ms
        : goal.updated_at_ms;
    const isFreshHandoff =
      finishedMs > 0 &&
      input.nowMs >= finishedMs &&
      (input.nowMs - finishedMs) <= GOAL_SUCCEEDED_FRESH_HANDOFF_MS;

    if (!wasObservedLive && !alreadyShowingThis && !isFreshHandoff) {
      return {
        state: {
          visibleGoal: null,
          seenLiveActiveGoalId: prev.seenLiveActiveGoalId,
          pendingSucceededSinceMs: null,
          expanded: false
        },
        autoDismissGoalId: null
      };
    }

    if (input.newTurnStarted) {
      return {
        state: {
          visibleGoal: null,
          seenLiveActiveGoalId: null,
          pendingSucceededSinceMs: null,
          expanded: false
        },
        autoDismissGoalId: goal.goal_id
      };
    }

    const sinceMs = (isSameGoal && prev.pendingSucceededSinceMs !== null)
      ? prev.pendingSucceededSinceMs
      : input.nowMs;

    if (!nextExpanded && (input.nowMs - sinceMs) >= GOAL_SUCCEEDED_AUTO_DISMISS_MS) {
      return {
        state: {
          visibleGoal: null,
          seenLiveActiveGoalId: null,
          pendingSucceededSinceMs: null,
          expanded: false
        },
        autoDismissGoalId: goal.goal_id
      };
    }

    return {
      state: {
        visibleGoal: goal,
        seenLiveActiveGoalId: goal.goal_id,
        pendingSucceededSinceMs: sinceMs,
        expanded: nextExpanded
      },
      autoDismissGoalId: null
    };
  }

  // `failed` | `canceled` | unknown terminal state
  return {
    state: {
      visibleGoal: null,
      seenLiveActiveGoalId: prev.seenLiveActiveGoalId === goal.goal_id ? null : prev.seenLiveActiveGoalId,
      pendingSucceededSinceMs: null,
      expanded: false
    },
    autoDismissGoalId: null
  };
}

export function addDismissedGoalId(existing: string[], goalId: string): string[] {
  const clean = goalId.trim();
  if (clean.length === 0) {
    return existing.slice();
  }
  const out: string[] = [];
  for (let i = 0; i < existing.length; i++) {
    if (existing[i] !== clean) {
      out.push(existing[i]);
    }
  }
  out.push(clean);
  if (out.length > GOAL_DISMISSED_MAX_IDS) {
    return out.slice(out.length - GOAL_DISMISSED_MAX_IDS);
  }
  return out;
}

export function selectSessionGoalRun(
  goals: GoalRunRecordDto[],
  agentId: string
): GoalRunRecordDto | null {
  if (agentId.length === 0 || goals.length === 0) {
    return null;
  }
  let activeMatch: GoalRunRecordDto | null = null;
  let latestMatch: GoalRunRecordDto | null = null;
  for (let i = 0; i < goals.length; i++) {
    const g = goals[i];
    if (g.agent_id !== agentId) {
      continue;
    }
    if (isGoalActiveOrPaused(g.status)) {
      if (activeMatch === null || g.updated_at_ms >= activeMatch.updated_at_ms) {
        activeMatch = g;
      }
    }
    if (latestMatch === null || g.updated_at_ms >= latestMatch.updated_at_ms) {
      latestMatch = g;
    }
  }
  return activeMatch !== null ? activeMatch : latestMatch;
}

export interface GoalReadStartSnapshot {
  writeVersions: Map<string, number>;
  committedVersions: Map<string, number>;
  readSeq?: number;
}

export interface PendingServerGoalCandidate {
  present: boolean;
  goal: GoalRunRecordDto | null;
  readStartCommitted: number;
  readSeq: number;
}

let fallbackGoalReadSeq: number = 0;

export function recordAppliedGoalListReadSeq(
  lastAppliedReadSeqByHost: Map<string, number> | undefined,
  hostId: string,
  readSeq: number
): void {
  if (lastAppliedReadSeqByHost === undefined || hostId.length === 0 || readSeq <= 0) {
    return;
  }
  const prev = lastAppliedReadSeqByHost.get(hostId) ?? 0;
  if (readSeq > prev) {
    lastAppliedReadSeqByHost.set(hostId, readSeq);
  }
}

/**
 * Pure Goal list merge helper preserving ONLY confirmed newer edits (`committedVersions`) and
 * in-flight updates (`inFlightWritesByKey`) — NEVER blocking an authoritative server snapshot due
 * to an uncommitted or failed write attempt (`writeVersion`), stashing BOTH present goals AND
 * explicit absence (`present: false`) received while a write is in-flight into
 * `pendingServerCandidates` ordered by monotonic `readSeq`, AND enforcing a shared per-host
 * `lastAppliedReadSeqByHost` watermark across `HostDetail` and `automations` reads so an older
 * complete list arriving late can NEVER resurrect a Goal already removed by a newer complete
 * list (R3-05 / R4-05 / R5-04 / R6-05 / R7-06).
 */
export function mergeGoalRunsPreservingNewerWrites(
  hostId: string,
  existingGoals: GoalRunRecordDto[],
  incomingGoals: GoalRunRecordDto[],
  _currentWriteVersions: Map<string, number>,
  currentCommittedVersions: Map<string, number>,
  readStartSnapshot: GoalReadStartSnapshot | null,
  inFlightWritesByKey: Map<string, number>,
  pendingServerCandidates?: Map<string, PendingServerGoalCandidate>,
  lastAppliedReadSeqByHost?: Map<string, number>
): GoalRunRecordDto[] {
  fallbackGoalReadSeq += 1;
  const hasExplicitReadSeq = readStartSnapshot !== null && readStartSnapshot.readSeq !== undefined;
  const incomingReadSeq = hasExplicitReadSeq
    ? (readStartSnapshot as GoalReadStartSnapshot).readSeq as number
    : fallbackGoalReadSeq;
  if (lastAppliedReadSeqByHost !== undefined && hasExplicitReadSeq) {
    const lastApplied = lastAppliedReadSeqByHost.get(hostId) ?? 0;
    if (incomingReadSeq < lastApplied) {
      // A newer complete list from `HostDetail` or `automations` was already applied for this host:
      // drop this older out-of-order snapshot so it cannot overwrite newer state or resurrect a
      // deleted Goal (R7-06).
      return existingGoals;
    }
    recordAppliedGoalListReadSeq(lastAppliedReadSeqByHost, hostId, incomingReadSeq);
  }
  const existingById: Map<string, GoalRunRecordDto> = new Map<string, GoalRunRecordDto>();
  for (let i = 0; i < existingGoals.length; i++) {
    existingById.set(existingGoals[i].goal_id, existingGoals[i]);
  }
  const merged: GoalRunRecordDto[] = [];
  const seenIds: Set<string> = new Set<string>();
  for (let i = 0; i < incomingGoals.length; i++) {
    const incoming = incomingGoals[i];
    const key = `${hostId}::${incoming.goal_id}`;
    seenIds.add(incoming.goal_id);
    const curCommitted = currentCommittedVersions.get(key) ?? 0;
    const inFlight = inFlightWritesByKey.get(key) ?? 0;
    const readStartCommitted = readStartSnapshot !== null
      ? (readStartSnapshot.committedVersions.get(key) ?? 0)
      : curCommitted;
    const localExisting = existingById.get(incoming.goal_id);
    if (localExisting !== undefined && curCommitted > readStartCommitted) {
      // A confirmed write already committed AFTER this list read started: discard stale read.
      merged.push(localExisting);
    } else if (localExisting !== undefined && inFlight > 0) {
      // A write is currently in flight: keep local UI stable for now, AND stash the latest
      // authoritative server candidate (respecting monotonic `readSeq`) so if the in-flight
      // write fails we replay it immediately (R5-04 / R6-05).
      if (pendingServerCandidates !== undefined) {
        const prev = pendingServerCandidates.get(key);
        if (prev === undefined || incomingReadSeq >= prev.readSeq) {
          pendingServerCandidates.set(key, {
            present: true,
            goal: incoming,
            readStartCommitted: readStartCommitted,
            readSeq: incomingReadSeq
          });
        }
      }
      merged.push(localExisting);
    } else {
      if (pendingServerCandidates !== undefined) {
        pendingServerCandidates.delete(key);
      }
      merged.push(incoming);
    }
  }
  // Retain any newly confirmed or in-flight goal not present in this complete list snapshot;
  // for in-flight goals that disappeared from the complete server list, record explicit absence
  // (`present: false`) so write failure removes the goal instead of resurrecting stale state (R6-05).
  const recordedAbsenceKeys: Set<string> = new Set<string>();
  for (let i = 0; i < existingGoals.length; i++) {
    const ex = existingGoals[i];
    if (seenIds.has(ex.goal_id)) {
      continue;
    }
    const key = `${hostId}::${ex.goal_id}`;
    const curCommitted = currentCommittedVersions.get(key) ?? 0;
    const inFlight = inFlightWritesByKey.get(key) ?? 0;
    const readStartCommitted = readStartSnapshot !== null
      ? (readStartSnapshot.committedVersions.get(key) ?? 0)
      : curCommitted;
    if (curCommitted > readStartCommitted) {
      merged.push(ex);
    } else if (inFlight > 0) {
      if (pendingServerCandidates !== undefined) {
        const prev = pendingServerCandidates.get(key);
        if (prev === undefined || incomingReadSeq >= prev.readSeq) {
          pendingServerCandidates.set(key, {
            present: false,
            goal: null,
            readStartCommitted: readStartCommitted,
            readSeq: incomingReadSeq
          });
        }
        recordedAbsenceKeys.add(key);
      }
      merged.push(ex);
    }
  }
  if (pendingServerCandidates !== undefined) {
    const hostPrefix = `${hostId}::`;
    inFlightWritesByKey.forEach((count: number, key: string): void => {
      if (count <= 0 || !key.startsWith(hostPrefix) || recordedAbsenceKeys.has(key)) {
        return;
      }
      const gid = key.substring(hostPrefix.length);
      if (seenIds.has(gid)) {
        return;
      }
      const curCommitted = currentCommittedVersions.get(key) ?? 0;
      const readStartCommitted = readStartSnapshot !== null
        ? (readStartSnapshot.committedVersions.get(key) ?? 0)
        : curCommitted;
      if (curCommitted > readStartCommitted) {
        return;
      }
      const prev = pendingServerCandidates.get(key);
      if (prev === undefined || incomingReadSeq >= prev.readSeq) {
        pendingServerCandidates.set(key, {
          present: false,
          goal: null,
          readStartCommitted: readStartCommitted,
          readSeq: incomingReadSeq
        });
      }
    });
  }
  return merged;
}

/**
 * Replays a stashed authoritative server Goal candidate (either updated Goal or explicit absence)
 * when an in-flight Goal write fails and no other writes remain in flight (and no newer write
 * committed in the meantime), advancing `lastAppliedReadSeqByHost` so an older complete list
 * from another read entry (`HostDetail` vs `automations`) can never resurrect a removed Goal
 * (R5-04 / R6-05 / R7-06).
 */
export function applyPendingServerGoalOnWriteFailure(
  hostId: string,
  goalId: string,
  currentGoals: GoalRunRecordDto[],
  currentCommittedVersions: Map<string, number>,
  inFlightWritesByKey: Map<string, number>,
  pendingServerCandidates: Map<string, PendingServerGoalCandidate>,
  lastAppliedReadSeqByHost?: Map<string, number>
): GoalRunRecordDto[] {
  const key = `${hostId}::${goalId}`;
  if ((inFlightWritesByKey.get(key) ?? 0) > 0) {
    return currentGoals;
  }
  const candidate = pendingServerCandidates.get(key);
  if (candidate === undefined) {
    return currentGoals;
  }
  pendingServerCandidates.delete(key);
  const curCommitted = currentCommittedVersions.get(key) ?? 0;
  if (curCommitted > candidate.readStartCommitted) {
    return currentGoals;
  }
  recordAppliedGoalListReadSeq(lastAppliedReadSeqByHost, hostId, candidate.readSeq);
  if (!candidate.present || candidate.goal === null) {
    const filtered: GoalRunRecordDto[] = [];
    for (let i = 0; i < currentGoals.length; i++) {
      if (currentGoals[i].goal_id !== goalId) {
        filtered.push(currentGoals[i]);
      }
    }
    return filtered;
  }
  const next: GoalRunRecordDto[] = [];
  let replaced = false;
  for (let i = 0; i < currentGoals.length; i++) {
    if (currentGoals[i].goal_id === candidate.goal.goal_id) {
      next.push(candidate.goal);
      replaced = true;
    } else {
      next.push(currentGoals[i]);
    }
  }
  if (!replaced) {
    next.push(candidate.goal);
  }
  return next;
}
