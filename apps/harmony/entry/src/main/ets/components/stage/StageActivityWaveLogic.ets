import {
  AgentCardDto,
  AgentWaitingSummaryDto,
  SessionBackgroundTaskDto,
  SessionSubagentEntryDto
} from '../../model/OrbitTypes';
import {
  isAgentBackgroundWaiting,
  isAgentForegroundRunning
} from '../composer/ComposerDispatchLogic';

/**
 * Compact feather dissolve overhang above `bottomDockInsetVp` (`SPACE_SM = 8vp`).
 * Combined with the floating dock's own `SPACE_SM (8vp)` top padding (`OmniComposer`,
 * `StickyDecisionDock`, `PlanReviewCard`), scrolled content dissolves smoothly across `16vp`
 * directly above the topmost floating card border while resting rows remain 100% crisp.
 */
export const STAGE_BOTTOM_FEATHER_OVERHANG_VP: number = 8;
export const STAGE_BOTTOM_DOCK_TOP_PAD_VP: number = 8;
export const STAGE_FOOTER_SPACER_NO_DOCK_VP: number = 20;
export const STAGE_FOOTER_SPACER_MIN_VP: number = 24;

export interface StageBottomFeatherStops {
  readonly tail22: number;
  readonly mid56: number;
  readonly edge84: number;
  readonly body96: number;
}

/**
 * Computes the trailing List spacer height beneath the final row / `StageActivityWaveRow`.
 *
 * `bottomDockInsetVp` already measures the full floating bottom dock including its `8vp` top
 * padding above the topmost card border. Adding `STAGE_BOTTOM_FEATHER_OVERHANG_VP` (`8vp`)
 * leaves a clean `16vp` resting gap above the Composer card border (100% clear of the `16vp`
 * feather veil, aligned with Desktop's `16-24px` rhythm, and adapting cleanly when the soft
 * keyboard opens without an inflated hardcoded floor).
 */
export function resolveStageFooterSpacerHeightVp(bottomDockInsetVp: number): number {
  if (!Number.isFinite(bottomDockInsetVp) || bottomDockInsetVp <= 0) {
    return STAGE_FOOTER_SPACER_NO_DOCK_VP;
  }
  return Math.max(
    STAGE_FOOTER_SPACER_MIN_VP,
    bottomDockInsetVp + STAGE_BOTTOM_FEATHER_OVERHANG_VP
  );
}

/**
 * Computes total bottom feather veil height aligned strictly to `bottomDockInsetVp + 8vp`
 * so scrolled messages fade over the `16vp` strip immediately above the Composer card edge.
 */
export function resolveStageBottomFeatherHeightVp(bottomDockInsetVp: number): number {
  if (!Number.isFinite(bottomDockInsetVp) || bottomDockInsetVp <= 0) {
    return 0;
  }
  return bottomDockInsetVp + STAGE_BOTTOM_FEATHER_OVERHANG_VP;
}

/**
 * Computes monotonic vertical gradient stops for the bottom feather veil from transparent
 * (`y = 0`, `16vp` above the floating card edge) to opaque `ORBIT_COLOR.canvas` (`1.0`).
 */
export function resolveStageBottomFeatherStops(bottomDockInsetVp: number): StageBottomFeatherStops {
  const totalH = resolveStageBottomFeatherHeightVp(bottomDockInsetVp);
  if (totalH <= 0) {
    return {
      tail22: 0.08,
      mid56: 0.16,
      edge84: 0.26,
      body96: 0.48
    };
  }
  const taper = STAGE_BOTTOM_FEATHER_OVERHANG_VP + STAGE_BOTTOM_DOCK_TOP_PAD_VP; // 16vp above card border
  const tail22 = Math.max(0.02, Math.min(0.22, 5 / totalH));
  const mid56 = Math.max(tail22 + 0.02, Math.min(0.38, 10 / totalH));
  const edge84 = Math.max(mid56 + 0.03, Math.min(0.56, (taper - 1) / totalH));
  const body96 = Math.max(edge84 + 0.05, Math.min(0.86, (taper + 8) / totalH));
  return {
    tail22: tail22,
    mid56: mid56,
    edge84: edge84,
    body96: body96
  };
}

export type StageActivityWavePartKind =
  | 'awaiting_subagents'
  | 'running_subagents'
  | 'background_tasks'
  | 'timers'
  | 'goal';

export type StageActivityWavePrimarySection = 'subagents' | 'tasks' | 'goals';

export interface StageActivityWavePartModel {
  readonly key: string;
  readonly kind: StageActivityWavePartKind;
  readonly count: number;
  readonly isWarning: boolean;
}

export interface StageActivityWaveModel {
  readonly hasContent: boolean;
  readonly signature: string;
  readonly isWarning: boolean;
  readonly hasNormalPart: boolean;
  readonly openSubagents: boolean;
  readonly primarySection: StageActivityWavePrimarySection;
  readonly awaitingSubagentCount: number;
  readonly runningSubagentCount: number;
  readonly backgroundTaskCount: number;
  readonly armedTimerCount: number;
  readonly hasGoal: boolean;
  readonly soleActiveSubagent: SessionSubagentEntryDto | null;
  readonly firstActiveSubagent: SessionSubagentEntryDto | null;
  readonly firstAwaitingSubagent: SessionSubagentEntryDto | null;
  readonly parts: StageActivityWavePartModel[];
  readonly secondaryHint: string | null;
}

export interface StageActivityWaveInput {
  readonly subagents: SessionSubagentEntryDto[];
  readonly backgroundTasks: SessionBackgroundTaskDto[];
  readonly armedConditionalTimersCount: number;
  readonly hasStandaloneActiveGoal: boolean;
  readonly isForegroundRunning: boolean;
  readonly agentCard?: AgentCardDto | null;
}

export interface StageActiveSubagentSummary {
  readonly runningCount: number;
  readonly awaitingCount: number;
  readonly soleActive: SessionSubagentEntryDto | null;
  readonly firstAwaiting: SessionSubagentEntryDto | null;
  readonly firstActive: SessionSubagentEntryDto | null;
}

export const EMPTY_STAGE_ACTIVITY_WAVE_MODEL: StageActivityWaveModel = {
  hasContent: false,
  signature: '',
  isWarning: false,
  hasNormalPart: false,
  openSubagents: false,
  primarySection: 'goals',
  awaitingSubagentCount: 0,
  runningSubagentCount: 0,
  backgroundTaskCount: 0,
  armedTimerCount: 0,
  hasGoal: false,
  soleActiveSubagent: null,
  firstActiveSubagent: null,
  firstAwaitingSubagent: null,
  parts: [],
  secondaryHint: null
};

const MAX_SECONDARY_HINT_CHARS: number = 60;
const TIMER_WAKEUP_EN_RE: RegExp = /\btimers?\b/i;
const TIMER_WAKEUP_CJK_RE: RegExp = /定时器|タイマー/;
const TIMER_WAKEUP_COUNT_EN_RE: RegExp = /\b(\d+)\s+timers?\b/i;
const TIMER_WAKEUP_COUNT_ZH_RE: RegExp = /(\d+)\s*个?定时器/;
const TIMER_WAKEUP_COUNT_JA_RE: RegExp = /タイマー\s*(\d+)/;
const WHITESPACE_COLLAPSE_RE: RegExp = /\s+/g;

/**
 * Canonical foreground-running check matching Desktop `isAgentForegroundRunning`
 * (`apps/desktop/src/lib/agent-status.ts`) and Rust `AgentActivityState::is_foreground_running`:
 * prefers `agent.activity_state` first so passive waiting states (`waiting_for_subagent`,
 * `waiting_for_background_task`, `waiting_for_timer`, `waiting_for_goal`) NEVER suppress
 * `StageActivityWaveRow`, while preserving full fallback compatibility with older daemons.
 */
export function isAgentCardForegroundRunning(agent: AgentCardDto | null | undefined): boolean {
  if (agent === null || agent === undefined) {
    return false;
  }
  if (
    agent.archived_at_rfc3339 !== undefined &&
    agent.archived_at_rfc3339 !== null &&
    agent.archived_at_rfc3339.trim().length > 0
  ) {
    return false;
  }
  const act = (agent.activity_state ?? '').trim().toLowerCase();
  if (act.length > 0) {
    return act === 'initializing' || act === 'thinking' || act === 'working';
  }
  if (agent.is_awaiting_permission || agent.status.state === 'awaiting_permission') {
    return false;
  }
  const st = agent.status.state;
  if (st === 'closed' || st === 'error' || st === 'idle' || st === 'waiting') {
    return false;
  }
  if (
    st === 'autonomous_wakeup' &&
    typeof agent.status.source === 'string' &&
    agent.status.source.trim().startsWith('waiting:')
  ) {
    return false;
  }
  if (agent.is_background_waiting === true) {
    return false;
  }
  if (typeof agent.is_foreground_running === 'boolean') {
    return agent.is_foreground_running || st === 'initializing';
  }
  if (st === 'initializing') {
    return true;
  }
  if (isAgentForegroundRunning(agent.is_running, agent.has_background_tasks, agent.status_label)) {
    return true;
  }
  if (isAgentBackgroundWaiting(agent.has_background_tasks, agent.status_label)) {
    return false;
  }
  return false;
}

/**
 * Merges top-level `agent.waiting_on` with `agent.status.waiting_on` using per-field `max`,
 * mirroring Rust `AgentWaitingSummary::merge_max` (`crates/orbit-protocol/src/lib.rs`).
 */
export function resolveEffectiveWaitingSummary(
  agent: AgentCardDto | null | undefined
): AgentWaitingSummaryDto {
  const top = agent !== null && agent !== undefined && agent.waiting_on !== undefined && agent.waiting_on !== null
    ? agent.waiting_on
    : null;
  const nested = agent !== null && agent !== undefined && agent.status.waiting_on !== undefined
    ? agent.status.waiting_on
    : null;
  const safeCount = (v: number | undefined): number =>
    typeof v === 'number' && Number.isFinite(v) && v > 0 ? Math.floor(v) : 0;
  return {
    timers: Math.max(safeCount(top?.timers), safeCount(nested?.timers)),
    subagents: Math.max(safeCount(top?.subagents), safeCount(nested?.subagents)),
    background_tasks: Math.max(safeCount(top?.background_tasks), safeCount(nested?.background_tasks)),
    goals: Math.max(safeCount(top?.goals), safeCount(nested?.goals))
  };
}

function formatConciseTaskHint(task: SessionBackgroundTaskDto | null): string | null {
  if (task === null) {
    return null;
  }
  const title = task.title !== undefined && task.title !== null ? task.title.trim() : '';
  const cmd = task.command !== undefined && task.command !== null ? task.command.trim() : '';
  const chosen = title.length > 0 ? title : cmd;
  const normalized = chosen.replace(WHITESPACE_COLLAPSE_RE, ' ').trim();
  if (normalized.length === 0) {
    return null;
  }
  if (normalized.length <= MAX_SECONDARY_HINT_CHARS) {
    return normalized;
  }
  return `${normalized.slice(0, MAX_SECONDARY_HINT_CHARS - 1).trimEnd()}…`;
}

function isSyntheticTimerWakeupTask(task: SessionBackgroundTaskDto): boolean {
  if ((task.kind ?? '').trim().toLowerCase() !== 'wakeup') {
    return false;
  }
  const title = task.title !== undefined && task.title !== null ? task.title.trim() : '';
  return TIMER_WAKEUP_EN_RE.test(title) || TIMER_WAKEUP_CJK_RE.test(title);
}

function parseSyntheticTimerWakeupCount(task: SessionBackgroundTaskDto): number {
  const title = task.title !== undefined && task.title !== null ? task.title.trim() : '';
  const match =
    TIMER_WAKEUP_COUNT_EN_RE.exec(title) ??
    TIMER_WAKEUP_COUNT_ZH_RE.exec(title) ??
    TIMER_WAKEUP_COUNT_JA_RE.exec(title);
  if (match !== null && match.length > 1) {
    const parsed = Number.parseInt(match[1], 10);
    if (Number.isFinite(parsed) && parsed > 0) {
      return parsed;
    }
  }
  return 1;
}

/**
 * Counts live (`running` / `awaiting_permission`) subagents in one pass, matching Desktop
 * `summarizeActiveSubagents` (`apps/desktop/src/components/stage/stage-activity-wave-model.ts`).
 */
export function summarizeStageActiveSubagents(
  subagents: SessionSubagentEntryDto[]
): StageActiveSubagentSummary {
  let runningCount = 0;
  let awaitingCount = 0;
  let soleActive: SessionSubagentEntryDto | null = null;
  let firstAwaiting: SessionSubagentEntryDto | null = null;
  let firstRunning: SessionSubagentEntryDto | null = null;

  for (let i = 0; i < subagents.length; i += 1) {
    const sub = subagents[i];
    const st = sub.status.trim().toLowerCase();
    if (st === 'awaiting_permission') {
      awaitingCount += 1;
      if (firstAwaiting === null) {
        firstAwaiting = sub;
      }
      soleActive = runningCount + awaitingCount === 1 ? sub : null;
    } else if (st === 'running') {
      runningCount += 1;
      if (firstRunning === null) {
        firstRunning = sub;
      }
      soleActive = runningCount + awaitingCount === 1 ? sub : null;
    }
  }

  return {
    runningCount: runningCount,
    awaitingCount: awaitingCount,
    soleActive: soleActive,
    firstAwaiting: firstAwaiting,
    firstActive: firstAwaiting !== null ? firstAwaiting : firstRunning
  };
}

/**
 * Pure projection of live async activity (`StageActivityWaveRow`) aligned 1:1 with Desktop
 * `summarizeStageLiveActivity` (`apps/desktop/src/components/stage/stage-activity-wave-model.ts`)
 * and iOS `OrbitStageActivityWaveLogic`:
 *
 * - Blocking `awaiting_permission` subagents ALWAYS surface immediately in warning tone even
 *   while the foreground turn is streaming.
 * - Non-blocking background categories (`running_subagents`, `background_tasks`, `timers`,
 *   standalone `goal`) are suppressed while `isForegroundRunning` is true and combined in a
 *   single calm status line once the foreground turn settles into idle / waiting.
 * - Reads structured `subagents` (`running` / `awaiting_permission`) and `insights.background_tasks`
 *   (`status === 'running'`), separating concrete provider timers (`kind === 'timer'`, deduplicated
 *   by `id`) and synthetic timer wakeups (`kind === 'wakeup'` matching timer labels) from non-timer
 *   background tasks, summed with Orbit `conditional_timers` (`armedConditionalTimersCount`) with
 *   zero `waiting_on` double-counting or stale flag inflation.
 */
export function summarizeStageActivityWave(input: StageActivityWaveInput): StageActivityWaveModel {
  const isForegroundRunning = input.isForegroundRunning;
  const subSummary = summarizeStageActiveSubagents(input.subagents);
  const awaitingSubagents = subSummary.awaitingCount;
  const runningSubagents = isForegroundRunning ? 0 : subSummary.runningCount;

  const seenConcreteTimerIds: Set<string> = new Set<string>();
  const concreteTimerTasks: SessionBackgroundTaskDto[] = [];
  const wakeupTimerTasks: SessionBackgroundTaskDto[] = [];
  const nonTimerBgTasks: SessionBackgroundTaskDto[] = [];

  if (!isForegroundRunning) {
    for (let i = 0; i < input.backgroundTasks.length; i += 1) {
      const task = input.backgroundTasks[i];
      if ((task.status ?? '').trim().toLowerCase() !== 'running') {
        continue;
      }
      const kind = (task.kind ?? '').trim().toLowerCase();
      if (kind === 'timer') {
        if (!seenConcreteTimerIds.has(task.id)) {
          seenConcreteTimerIds.add(task.id);
          concreteTimerTasks.push(task);
        }
      } else if (isSyntheticTimerWakeupTask(task)) {
        wakeupTimerTasks.push(task);
      } else {
        nonTimerBgTasks.push(task);
      }
    }
  }

  const bgCount = nonTimerBgTasks.length;
  const conditionalTimers = isForegroundRunning
    ? 0
    : Math.max(0, Math.floor(input.armedConditionalTimersCount));
  let providerTimerCount = 0;
  if (!isForegroundRunning) {
    if (concreteTimerTasks.length > 0) {
      providerTimerCount = concreteTimerTasks.length;
    } else {
      for (let i = 0; i < wakeupTimerTasks.length; i += 1) {
        providerTimerCount += parseSyntheticTimerWakeupCount(wakeupTimerTasks[i]);
      }
    }
  }
  const armedTimers = conditionalTimers + providerTimerCount;

  const showGoal =
    !isForegroundRunning &&
    input.hasStandaloneActiveGoal &&
    awaitingSubagents === 0 &&
    runningSubagents === 0 &&
    bgCount === 0 &&
    armedTimers === 0;

  const parts: StageActivityWavePartModel[] = [];
  if (awaitingSubagents > 0) {
    parts.push({
      key: `awaiting_subagents:${awaitingSubagents}`,
      kind: 'awaiting_subagents',
      count: awaitingSubagents,
      isWarning: true
    });
  }
  if (runningSubagents > 0) {
    parts.push({
      key: `running_subagents:${runningSubagents}`,
      kind: 'running_subagents',
      count: runningSubagents,
      isWarning: false
    });
  }
  if (bgCount > 0) {
    parts.push({
      key: `background_tasks:${bgCount}`,
      kind: 'background_tasks',
      count: bgCount,
      isWarning: false
    });
  }
  if (armedTimers > 0) {
    parts.push({
      key: `timers:${armedTimers}`,
      kind: 'timers',
      count: armedTimers,
      isWarning: false
    });
  }
  if (showGoal) {
    parts.push({
      key: 'goal:1',
      kind: 'goal',
      count: 1,
      isWarning: false
    });
  }

  if (parts.length === 0) {
    return EMPTY_STAGE_ACTIVITY_WAVE_MODEL;
  }

  const soleConcreteTimer: SessionBackgroundTaskDto | null =
    bgCount === 0 &&
    runningSubagents === 0 &&
    awaitingSubagents === 0 &&
    armedTimers === 1 &&
    concreteTimerTasks.length === 1
      ? concreteTimerTasks[0]
      : null;
  const secondaryHint: string | null =
    bgCount === 1 &&
    runningSubagents === 0 &&
    awaitingSubagents === 0 &&
    armedTimers === 0
      ? formatConciseTaskHint(nonTimerBgTasks[0])
      : formatConciseTaskHint(soleConcreteTimer);

  const primarySection: StageActivityWavePrimarySection =
    awaitingSubagents > 0 || runningSubagents > 0
      ? 'subagents'
      : bgCount > 0
        ? 'tasks'
        : conditionalTimers > 0
          ? 'goals'
          : concreteTimerTasks.length > 0 || wakeupTimerTasks.length > 0
            ? 'tasks'
            : 'goals';

  let hasNormalPart = false;
  const sigParts: string[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    sigParts.push(parts[i].key);
    if (!parts[i].isWarning) {
      hasNormalPart = true;
    }
  }
  const signature = `${sigParts.join('|')}#${secondaryHint ?? ''}`;

  return {
    hasContent: true,
    signature: signature,
    isWarning: awaitingSubagents > 0,
    hasNormalPart: hasNormalPart,
    openSubagents: awaitingSubagents > 0 || runningSubagents > 0,
    primarySection: primarySection,
    awaitingSubagentCount: awaitingSubagents,
    runningSubagentCount: runningSubagents,
    backgroundTaskCount: bgCount,
    armedTimerCount: armedTimers,
    hasGoal: showGoal,
    soleActiveSubagent: subSummary.soleActive,
    firstActiveSubagent: subSummary.firstActive,
    firstAwaitingSubagent: subSummary.firstAwaiting,
    parts: parts,
    secondaryHint: secondaryHint
  };
}
