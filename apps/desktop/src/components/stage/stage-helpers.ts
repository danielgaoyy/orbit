import { isAbsoluteHostPath, hostPathKey, normalizeHostPath } from "../../lib/host-path.ts";
import {
  createSingletonClock,
  recentRelativeClock,
  slowRelativeClock,
  useSingletonClock,
} from "../../lib/live-clock.ts";
import { DEFAULT_LOCALE, translate, type OrbitLocale } from "../../lib/i18n/index.ts";
import { extractInlineArtifactDirectives } from "../artifacts/inline-artifact-directives.ts";
import type {
  ArtifactSummary,
  DiffFileView,
  DiffLineView,
  GuardianAssessment,
  InlineSpanView,
  PromptBadge,
  RichBlockView,
  SessionInsightsView,
  StageTurnView,
  TimelineItemView,
  ToolCallDetail,
  WorkSummaryResultView,
} from "@/lib/orbit-ipc";
import {
  areResolvedSubagentsEqual,
  classifyGenericSubagentTool,
  type ResolvedSubagentItem,
  type SubagentNameMatcher,
} from "../../lib/subagents.ts";
import {
  extractDirectAgentMessagePresentation,
} from "../../lib/agent-message-clean.ts";
import {
  isDirectAgentPromptBubble,
  isTimelineAgentMessageHidden,
} from "../../lib/turn-delegation-split.ts";
import {
  selectPendingDecisions,
  selectSessionSubagents,
  type SessionSubagentWithAvatar,
  type UnifiedPendingDecisions,
} from "../../state/selectors/session-selectors.ts";
import type { OrbitUiState } from "../../state/store-types.ts";

export const USER_PROMPT_PREVIEW_MAX_PX = 124;

/**
 * Fast-path heuristic: a short single-line user prompt with no attachment badges
 * cannot exceed `USER_PROMPT_PREVIEW_MAX_PX + 10` (~5+ lines), so bubbles can skip
 * synchronous `scrollHeight` layout reads and ResizeObserver registration entirely.
 */
export function mayUserPromptOverflow(text: string, badgeCount = 0): boolean {
  if (badgeCount > 0) return true;
  if (text.length > 72) return true;
  return text.includes("\n");
}

// Shared singleton ResizeObserver with rAF coalescing for user prompt bubbles
// so N mounted bubbles never allocate N independent ResizeObserver instances.
let sharedBubbleResizeObserver: ResizeObserver | null = null;
const bubbleResizeCallbacks = new Map<Element, () => void>();
const pendingBubbleResizeElements = new Set<Element>();
let bubbleResizeRafId = 0;

function flushBubbleResizes() {
  bubbleResizeRafId = 0;
  if (pendingBubbleResizeElements.size === 0) return;
  const targets = Array.from(pendingBubbleResizeElements);
  pendingBubbleResizeElements.clear();
  for (let i = 0; i < targets.length; i += 1) {
    bubbleResizeCallbacks.get(targets[i])?.();
  }
}

export function observeSharedBubbleResize(el: Element, onResize: () => void): () => void {
  if (typeof ResizeObserver === "undefined") return () => {};
  if (!sharedBubbleResizeObserver) {
    sharedBubbleResizeObserver = new ResizeObserver((entries) => {
      for (let i = 0; i < entries.length; i += 1) {
        pendingBubbleResizeElements.add(entries[i].target);
      }
      if (!bubbleResizeRafId && typeof window !== "undefined") {
        bubbleResizeRafId = window.requestAnimationFrame(flushBubbleResizes);
      }
    });
  }
  bubbleResizeCallbacks.set(el, onResize);
  sharedBubbleResizeObserver.observe(el);
  return () => {
    bubbleResizeCallbacks.delete(el);
    pendingBubbleResizeElements.delete(el);
    sharedBubbleResizeObserver?.unobserve(el);
  };
}

export interface TurnTimingRecord {
  startedAtMs: number;
  completedAtMs: number | null;
  durationMs: number | null;
  workDurationMs: number | null;
}

export interface ViewportAnchorHoldOptions {
  intent?: "expand" | "collapse";
  /**
   * When true (for the trailing latest disclosure at the bottom of the conversation),
   * expanding tracks the bottom of the viewport across the height transition and keeps
   * `stickToBottom` active so subsequent streaming tool calls continue auto-scrolling.
   */
  followBottom?: boolean;
}

export type ViewportAnchorHoldFn = (
  triggerEl: HTMLElement | null,
  apply: () => void,
  edge?: "top" | "bottom",
  options?: ViewportAnchorHoldOptions,
) => void;

export const STAGE_OCCLUSION_THRESHOLD_PX = 22;
export const STAGE_JUMP_LATEST_THRESHOLD_PX = 72;
export const STAGE_STICKY_REENGAGE_THRESHOLD_PX = 20;

export function computeStageScrollState({
  currentTop, previousTop, distanceFromBottom, stickToBottom,
  holdActive = false, isShellLayoutMoving = false, hasTurns = true,
}: {
  currentTop: number;
  previousTop: number;
  distanceFromBottom: number;
  stickToBottom: boolean;
  holdActive?: boolean;
  isShellLayoutMoving?: boolean;
  hasTurns?: boolean;
}) {
  // Chrome clamps scrollTop when content shrinks. Only movement within the new
  // scroll range can be a user scrolling up from the previously observed top.
  const reachablePreviousTop = Math.min(previousTop, currentTop + Math.max(0, distanceFromBottom));
  if (!holdActive) {
    if (currentTop < reachablePreviousTop - 1.5 && !isShellLayoutMoving) {
      stickToBottom = false;
    } else if (currentTop > previousTop && distanceFromBottom <= STAGE_STICKY_REENGAGE_THRESHOLD_PX) {
      stickToBottom = true;
    }
  }
  return {
    stickToBottom,
    isOccludingText: hasTurns && !stickToBottom && distanceFromBottom > STAGE_OCCLUSION_THRESHOLD_PX,
    showJumpLatest: hasTurns && !stickToBottom && distanceFromBottom > STAGE_JUMP_LATEST_THRESHOLD_PX,
  };
}

export function shouldFollowBottomOnDisclosureExpand({
  followBottom = false,
  intent,
  wasPinnedBottom,
  beforeGap,
}: {
  followBottom?: boolean;
  intent?: ViewportAnchorHoldOptions["intent"];
  wasPinnedBottom?: boolean;
  beforeGap: number;
}): boolean {
  if (!followBottom || intent !== "expand") return false;
  return wasPinnedBottom === true || beforeGap <= STAGE_STICKY_REENGAGE_THRESHOLD_PX;
}

export function computeDisclosureRevealDelta({
  intent, beforeContainerHeight, containerRect, scrollerRect, triggerRect, triggerIsContainer = false,
}: {
  intent?: ViewportAnchorHoldOptions["intent"];
  beforeContainerHeight: number;
  containerRect: Pick<DOMRect, "bottom" | "height">;
  scrollerRect: Pick<DOMRect, "top" | "bottom" | "height">;
  triggerRect: Pick<DOMRect, "top" | "bottom">;
  triggerIsContainer?: boolean;
}): number {
  if (intent === "collapse" || (!intent && containerRect.height < beforeContainerHeight - 2)) return 0;
  const maxNudge = Math.max(0, triggerRect.top - scrollerRect.top - 24);
  const overflowBelow = containerRect.bottom - scrollerRect.bottom;
  if (overflowBelow <= 8 || maxNudge <= 4) return 0;
  const fullReveal = Math.min(overflowBelow + 16, maxNudge);
  if (containerRect.height <= scrollerRect.height * 0.55) return fullReveal;
  const anchorBottom = triggerIsContainer
    ? Math.min(triggerRect.bottom, triggerRect.top + beforeContainerHeight)
    : triggerRect.bottom;
  const visibleBelowTrigger = Math.max(0, scrollerRect.bottom - anchorBottom);
  const targetReveal = Math.min(240, Math.round(scrollerRect.height * 0.35));
  return Math.min(fullReveal, Math.max(0, targetReveal - visibleBelowTrigger));
}

export type ThinkingDurationLookupFn = (thinkKey: string) => number | null;

interface StageTurnTimings {
  timing?: TurnTimingRecord;
  activeThinkingKey: string | null;
  thinking: Record<string, TurnTimingRecord>;
  thinkingVersion: number;
  getThinkingDurationMs: ThinkingDurationLookupFn;
}

export const EMPTY_TURN_TIMINGS: StageTurnTimings = {
  activeThinkingKey: null,
  thinking: {},
  thinkingVersion: 0,
  getThinkingDurationMs: () => null,
};

// Evict a turn's version and durations together. A single long-running turn is bounded too.
const MAX_TIMED_TURNS = 200;
const MAX_THINKING_BLOCKS_PER_TURN = 200;
export type StageTimingHistory = ReadonlyMap<string, StageTurnTimings>;

export function updateStageTimingHistory(
  history: StageTimingHistory,
  hostId: string,
  agentId: string,
  turn: StageTurnView,
  active: boolean,
  now: number,
  foregroundStartedAtMs?: number | null,
): StageTimingHistory {
  const key = `${hostId}::${agentId}::${turn.key}`;
  const previous = history.get(key) ?? EMPTY_TURN_TIMINGS;
  let { timing } = previous;
  if (active && (!timing || timing.completedAtMs !== null)) {
    const anchorStartMs =
      foregroundStartedAtMs ??
      turn.trailing_activity_started_at_ms ??
      turn.started_at_ms ??
      now;
    const startedAtMs = Math.min(anchorStartMs, now);
    timing = { startedAtMs, completedAtMs: null, durationMs: null, workDurationMs: null };
  } else if (timing && timing.completedAtMs === null) {
    const elapsed = Math.max(0, now - timing.startedAtMs);
    if (!active) {
      timing = {
        ...timing,
        completedAtMs: now,
        durationMs: elapsed,
        workDurationMs: timing.workDurationMs ?? elapsed,
      };
    } else if (turn.terminal_reply && timing.workDurationMs === null) {
      timing = { ...timing, workDurationMs: elapsed };
    } else if (!turn.terminal_reply && timing.workDurationMs !== null) {
      timing = { ...timing, workDurationMs: null };
    }
  }

  const lastSegment = turn.live_segments.at(-1);
  const tail = active && lastSegment?.kind === "step_group" ? lastSegment.items.at(-1) : null;
  const tailKey = tail?.item_type === "assistant_thinking"
    ? `${agentId}::think::${tail.item_id || tail.seq}`
    : null;
  const activeThinkingKey = tailKey && previous.thinking[tailKey]?.completedAtMs == null ? tailKey : null;
  let entry = previous;
  if (activeThinkingKey !== previous.activeThinkingKey) {
    const thinking = { ...previous.thinking };
    if (previous.activeThinkingKey !== null) {
      const block = thinking[previous.activeThinkingKey];
      thinking[previous.activeThinkingKey] = {
        ...block, completedAtMs: now, durationMs: Math.max(0, now - block.startedAtMs),
      };
    }
    if (activeThinkingKey !== null) {
      thinking[activeThinkingKey] = {
        startedAtMs: now, completedAtMs: null, durationMs: null, workDurationMs: null,
      };
      const keys = Object.keys(thinking);
      if (keys.length > MAX_THINKING_BLOCKS_PER_TURN) delete thinking[keys[0]];
    }
    entry = {
      activeThinkingKey,
      thinking,
      thinkingVersion: previous.thinkingVersion + 1,
      getThinkingDurationMs: (thinkKey) => thinking[thinkKey]?.durationMs ?? null,
    };
  }

  if (timing === previous.timing && entry === previous) return history;
  const next = new Map(history);
  next.delete(key);
  next.set(key, { ...entry, timing });
  if (next.size > MAX_TIMED_TURNS) next.delete(next.keys().next().value!);
  return next;
}

export interface PromptSourceMeta {
  agentId?: string | null;
  hostId?: string | null;
  title?: string | null;
  handle?: string | null;
  isPersonalAgent?: boolean;
}

export interface UserPromptPresentation {
  cleanText: string;
  badges: PromptBadge[];
  sanitizedLegacy: boolean;
  isSystemNoise?: boolean;
  inferredSource?: PromptSourceMeta | null;
}

export interface PromptImagePreviewTarget {
  url: string;
  previewUrl?: string | null;
  label: string;
  path: string | null;
  hostId: string;
  cwd: string;
  gallery?: ReadonlyArray<{
    url: string;
    previewUrl?: string | null;
    label: string;
    path?: string | null;
    hostId?: string;
    cwd?: string;
  }>;
  galleryIndex?: number;
}

export interface RewindFileEntry {
  displayPath: string;
  basename: string;
  additions: number;
  deletions: number;
}

export interface RewindRequestTarget {
  seq: number;
  promptText: string;
  promptBadges: readonly PromptBadge[];
  affectedTurnsCount: number;
  editedFiles: RewindFileEntry[];
}

export interface InlineArtifactRef {
  key: string;
  artifactId?: string;
  title: string;
  version?: number;
  kindLabel?: string;
}

export interface StageScrollUiSnapshot {
  isOccludingText: boolean;
  showJumpLatest: boolean;
  activePromptSeq: number | null;
}

export interface StageScrollUiStore {
  getSnapshot: () => StageScrollUiSnapshot;
  subscribe: (listener: () => void) => () => void;
  update: (patch: Partial<StageScrollUiSnapshot>) => void;
}

export interface OutlinePromptWithIndex {
  seq: number;
  turnIndex: number;
  preview: string;
}

export interface ScrollVelocityState {
  offset: number;
  ts: number;
  dir: "up" | "down" | null;
  fast: boolean;
  wasScrolling: boolean;
}

export const EMPTY_SUBAGENTS: readonly ResolvedSubagentItem[] = [];
export const EMPTY_TIMELINE_ITEMS: TimelineItemView[] = [];
export const EMPTY_TURNS: StageTurnView[] = [];
export const EMPTY_DIFF_FILES: DiffFileView[] = [];
export const EMPTY_ARTIFACTS: readonly ArtifactSummary[] = [];
export const EMPTY_INLINE_ARTIFACT_REFS: readonly InlineArtifactRef[] = [];
export const EMPTY_INSIGHTS: SessionInsightsView = {
  touched_files: [],
  background_tasks: [],
  subagents: [],
  detected_local_urls: [],
};
export const EMPTY_WORK_COUNTS: WorkSummaryResultView["counts"] = {
  edited_file_count: 0,
  created_file_count: 0,
  command_count: 0,
  read_file_count: 0,
  search_count: 0,
  subagent_count: 0,
  mcp_server_count: 0,
  other_tool_count: 0,
  thought_count: 0,
  narration_count: 0,
  action_steps: 0,
  total_steps: 0,
  failed_count: 0,
  denied_count: 0,
  unrecovered_failure_count: 0,
  additions: 0,
  deletions: 0,
};

function sameItems(a: readonly unknown[], b: readonly unknown[]): boolean {
  return a === b || (a.length === b.length && a.every((item, i) => item === b[i]));
}

function sameStageSubagents(a: readonly SessionSubagentWithAvatar[], b: readonly SessionSubagentWithAvatar[]) {
  return areResolvedSubagentsEqual(a, b) && a.every((sa, i) =>
    sa.character === b[i].character && sa.remoteHostName === b[i].remoteHostName &&
    sa.isManaged === b[i].isManaged && sa.childProvider === b[i].childProvider,
  );
}

function areModeValuesEqual(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (!a || !b || typeof a !== "object" || typeof b !== "object") return false;
  const recA = a as Record<string, unknown>;
  const recB = b as Record<string, unknown>;
  const keysA = Object.keys(recA);
  const keysB = Object.keys(recB);
  if (keysA.length !== keysB.length) return false;
  for (let i = 0; i < keysA.length; i += 1) {
    const k = keysA[i];
    if (recA[k] !== recB[k]) return false;
  }
  return true;
}

/**
 * Narrow selector for a single host's `AgentCardView` that preserves referential identity
 * across unrelated `host_changed` bursts (e.g. sibling agent activity or heartbeats).
 */
export function createHostAgentSelector(hostId: string | null, agentId: string | null) {
  let prev: OrbitUiState["hostDetails"][string]["agents"][number] | null = null;
  return (state: Pick<OrbitUiState, "hostDetails">) => {
    if (!hostId || !agentId) {
      prev = null;
      return null;
    }
    const next = state.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId) ?? null;
    if (next === prev) return prev;
    if (
      prev &&
      next &&
      prev.agent_id === next.agent_id &&
      prev.workspace_id === next.workspace_id &&
      prev.provider === next.provider &&
      prev.title === next.title &&
      prev.task_summary === next.task_summary &&
      prev.cwd === next.cwd &&
      prev.status_label === next.status_label &&
      prev.latest_seq === next.latest_seq &&
      prev.is_running === next.is_running &&
      prev.is_awaiting_permission === next.is_awaiting_permission &&
      Boolean(prev.has_background_tasks) === Boolean(next.has_background_tasks) &&
      Boolean(prev.has_armed_timers) === Boolean(next.has_armed_timers) &&
      Boolean(prev.has_running_subagents) === Boolean(next.has_running_subagents) &&
      Boolean(prev.has_pending_async_work) === Boolean(next.has_pending_async_work) &&
      prev.model === next.model &&
      prev.effort === next.effort &&
      prev.worktree_branch === next.worktree_branch &&
      prev.forked_from_agent_id === next.forked_from_agent_id &&
      prev.archived_at_rfc3339 === next.archived_at_rfc3339 &&
      prev.updated_at_rfc3339 === next.updated_at_rfc3339 &&
      areModeValuesEqual(prev.mode, next.mode) &&
      (prev.queued_prompts?.length ?? 0) === (next.queued_prompts?.length ?? 0) &&
      (prev.queued_prompts ?? []).every((q, i) => q.queue_id === next.queued_prompts?.[i]?.queue_id)
    ) {
      return prev;
    }
    prev = next;
    return next;
  };
}

/**
 * Narrow selector for a host's `artifacts` list that preserves referential identity across
 * unrelated `host_changed` bursts via structural equivalence.
 */
export function createStableHostArtifactsSelector(hostId: string | null) {
  let prev: readonly ArtifactSummary[] = EMPTY_ARTIFACTS;
  return (state: Pick<OrbitUiState, "hostDetails">): readonly ArtifactSummary[] => {
    const next = hostId ? (state.hostDetails[hostId]?.artifacts ?? EMPTY_ARTIFACTS) : EMPTY_ARTIFACTS;
    if (areArtifactListsEquivalent(prev, next)) return prev;
    prev = next;
    return next;
  };
}

/** Keep React's session snapshot stable across token deltas and unrelated host updates. */
export function createStageSessionSelector(hostId: string | null, agentId: string | null) {
  let inputs: readonly unknown[] = [];
  let snapshot: {
    subagents: readonly SessionSubagentWithAvatar[];
    decisions: UnifiedPendingDecisions;
  } | undefined;
  return (state: Pick<OrbitUiState, "hostDetails" | "fleet" | "stages" | "archivedSubagents">) => {
    const stage = hostId && agentId ? state.stages[`${hostId}::${agentId}`] : undefined;
    // Archive filters only affect the visible roster. Stage and decisions both use the full roster.
    const nextInputs = [
      state.hostDetails, state.fleet.hosts, stage?.insights?.subagents,
      stage?.pending_permissions, stage?.pending_questions, stage?.pending_plan_approval,
    ];
    if (snapshot && sameItems(inputs, nextInputs)) return snapshot;

    const subagentsSummary = selectSessionSubagents(state, hostId, agentId);
    const all = subagentsSummary.all;
    const subagents = snapshot && sameStageSubagents(snapshot.subagents, all) ? snapshot.subagents : all;
    const decisions = selectPendingDecisions(state, hostId, agentId, subagentsSummary);
    inputs = nextInputs;
    if (snapshot && subagents === snapshot.subagents) {
      const prev = snapshot.decisions;
      if (
        prev.pendingPlanApproval === decisions.pendingPlanApproval &&
        sameItems(prev.parentPermissions, decisions.parentPermissions) &&
        sameItems(prev.parentQuestions, decisions.parentQuestions) &&
        prev.subagentPermissions.length === decisions.subagentPermissions.length &&
        decisions.subagentPermissions.every((item, i) =>
          item.key === prev.subagentPermissions[i].key && item.permission === prev.subagentPermissions[i].permission,
        )
      ) return snapshot;
    }
    snapshot = { subagents, decisions };
    return snapshot;
  };
}

const subagentReferences = new WeakMap<StageTurnView, boolean>();

export function turnHasSubagentReferences(turn: StageTurnView): boolean {
  const cached = subagentReferences.get(turn);
  if (cached !== undefined) return cached;
  const hasReferences = Boolean(turn.agent_message) || turn.live_segments.some((seg) => {
    if (seg.kind !== "step_group") return seg.kind === "agent_message";
    return seg.items.some((item) => {
      if (item.item_type !== "tool_call") return item.item_type === "agent_message";
      return item.detail.kind === "subagent" ||
        (item.detail.kind === "generic" &&
          classifyGenericSubagentTool(item.detail.tool_name, item.detail.arguments_json) !== null);
    });
  });
  subagentReferences.set(turn, hasReferences);
  return hasReferences;
}

/** Historical prose only depends on the roster when one of its rendered spans links a name. */
export function createTurnProseMatcherLookup(matcher: SubagentNameMatcher | null) {
  if (!matcher) return () => null;
  const cache = new WeakMap<StageTurnView, boolean>();
  const linksName = (span: InlineSpanView) => {
    if (span.link_url || span.math_ml) return false;
    return span.inline_code
      ? Boolean(matcher.matchExact(span.text))
      : matcher.splitText(span.text).some((part) => part.kind === "subagent");
  };
  return (turn: StageTurnView) => {
    let found = cache.get(turn);
    if (found === undefined) {
      found = turn.live_segments.some((seg) =>
        seg.kind === "assistant_message" && seg.item.item_type === "assistant_message" &&
        seg.item.blocks.some((block) => {
          if ("spans" in block) return block.spans.some(linksName);
          if (block.kind !== "table") return false;
          return block.headers.some((cell) => cell.spans.some(linksName)) ||
            block.rows.some((row) => row.cells.some((cell) => cell.spans.some(linksName)));
        }),
      );
      cache.set(turn, found);
    }
    return found ? matcher : null;
  };
}

// Keep formatter construction off the render path after the first use of each locale.
const dateStyles = {
  sameYear: { month: "short", day: "numeric" },
  withYear: { month: "short", day: "numeric", year: "numeric" },
  full: { year: "numeric", month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", hour12: false },
} satisfies Record<string, Intl.DateTimeFormatOptions>;
const dateFormatters = new Map<string, Intl.DateTimeFormat>();
const fullTimestampTooltipCache = new Map<string, string>();

function stageDateFormatter(locale: OrbitLocale, style: keyof typeof dateStyles): Intl.DateTimeFormat {
  const key = `${locale}:${style}`;
  let formatter = dateFormatters.get(key);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(locale, dateStyles[style]);
    dateFormatters.set(key, formatter);
  }
  return formatter;
}

// Shared singleton relative-time clocks (15s for recent < 1h, 60s for older >= 1h)
const RECENT_CLOCK_THRESHOLD_MS = 3_600_000;
export const createRelativeClock = createSingletonClock;

const relativeClock = recentRelativeClock;

export function useSharedRelativeNow(timestampMs: number): number {
  const clock = Date.now() - timestampMs < RECENT_CLOCK_THRESHOLD_MS ? relativeClock : slowRelativeClock;
  return useSingletonClock(clock, true);
}

export function formatRelativeTimeLabel(
  timestampMs: number,
  nowMs: number,
  locale: OrbitLocale = DEFAULT_LOCALE,
): string {
  const diffSec = Math.max(0, Math.floor((nowMs - timestampMs) / 1000));
  if (diffSec < 60) {
    return translate(locale, "palette.justNow");
  }
  const mins = Math.floor(diffSec / 60);
  if (mins < 60) {
    return translate(locale, "palette.minutesAgo", { n: mins });
  }
  const hours = Math.floor(mins / 60);
  if (hours < 24) {
    return translate(locale, "palette.hoursAgo", { n: hours });
  }
  const days = Math.floor(hours / 24);
  if (days < 30) {
    return translate(locale, "palette.daysAgo", { n: days });
  }
  try {
    const d = new Date(timestampMs);
    const sameYear = d.getFullYear() === new Date(nowMs).getFullYear();
    return stageDateFormatter(locale, sameYear ? "sameYear" : "withYear").format(d);
  } catch {
    return translate(locale, "palette.daysAgo", { n: days });
  }
}

export function formatFullTimestampTooltip(timestampMs: number, locale: OrbitLocale = DEFAULT_LOCALE): string {
  const key = `${locale}:${timestampMs}`;
  const cached = fullTimestampTooltipCache.get(key);
  if (cached !== undefined) return cached;
  try {
    const formatted = stageDateFormatter(locale, "full").format(timestampMs);
    if (fullTimestampTooltipCache.size > 1000) {
      fullTimestampTooltipCache.clear();
    }
    fullTimestampTooltipCache.set(key, formatted);
    return formatted;
  } catch {
    return "";
  }
}

export function formatJsonPreview(rawJson: string): string {
  const trimmed = rawJson.trim();
  if (!trimmed) return "";
  try {
    return JSON.stringify(JSON.parse(trimmed), null, 2);
  } catch {
    return trimmed;
  }
}

export function parseUnifiedDiffFallback(unifiedDiff: string): DiffLineView[] {
  const out: DiffLineView[] = [];
  for (const raw of unifiedDiff.split(/\r?\n/)) {
    if (
      raw.startsWith("diff --git") ||
      raw.startsWith("index ") ||
      raw.startsWith("--- ") ||
      raw.startsWith("+++ ")
    ) {
      continue;
    }
    if (raw.startsWith("@@")) {
      out.push({ kind: "hunk_header", old_line: null, new_line: null, content: raw });
    } else if (raw.startsWith("+")) {
      out.push({ kind: "added", old_line: null, new_line: null, content: raw.slice(1) });
    } else if (raw.startsWith("-")) {
      out.push({ kind: "removed", old_line: null, new_line: null, content: raw.slice(1) });
    } else {
      out.push({
        kind: "context",
        old_line: null,
        new_line: null,
        content: raw.startsWith(" ") ? raw.slice(1) : raw,
      });
    }
  }
  return out;
}

export function stableStepItemKey(item: TimelineItemView, idx: number): string {
  switch (item.item_type) {
    case "assistant_thinking":
      return item.item_id ? `think-${item.item_id}` : `think-seq-${item.seq}-${idx}`;
    case "assistant_message":
      return item.item_id ? `msg-${item.item_id}` : `msg-seq-${item.seq}-${idx}`;
    case "tool_call":
      return item.call_id ? `tool-${item.call_id}` : `tool-seq-${item.seq}-${idx}`;
    case "permission_request":
      return item.request_id ? `perm-${item.request_id}` : `perm-seq-${item.seq}-${idx}`;
    case "question_request":
      return item.request_id ? `q-${item.request_id}` : `q-seq-${item.seq}-${idx}`;
    case "user_prompt":
      return item.message_id ? `prompt-${item.message_id}` : `prompt-seq-${item.seq}-${idx}`;
    case "agent_message":
      return item.message_id ? `am-${item.message_id}` : `am-seq-${item.seq}-${idx}`;
    case "notice":
      return `notice-${item.seq}-${idx}`;
  }
}

const LEGACY_PLAN_PREFIX =
  "Analyze the relevant codebase and propose a concise step-by-step plan before making edits:";
const LEGACY_REVIEW_PROMPT =
  "Review the uncommitted working tree changes for bugs, edge cases, and architectural consistency.";

const promptPresentationCache = new WeakMap<
  Extract<TimelineItemView, { item_type: "user_prompt" }>,
  Partial<Record<OrbitLocale, UserPromptPresentation>>
>();

/**
 * Extracts clean user-visible text and semantic chips from `user_prompt`,
 * including backwards-compatible cleanup for older turns stored before structured `badges`.
 * Memoized by `WeakMap` + locale so `UserPromptBubble` and `outlinePrompts` run regexes at most once per item.
 */
export function extractUserPromptPresentation(
  item: Extract<TimelineItemView, { item_type: "user_prompt" }>,
  locale: OrbitLocale = DEFAULT_LOCALE,
): UserPromptPresentation {
  const byLocale = promptPresentationCache.get(item);
  const cached = byLocale?.[locale];
  if (cached) return cached;

  // Prefer Rust core precomputed `display_text`, `slash_directive`, and `inferred_badges`
  // when present so Desktop skips legacy wrapper regex parsing on live/replicated timelines.
  if (typeof item.display_text === "string") {
    const trimmed = item.text.trim();
    const rawBadges =
      item.badges && item.badges.length > 0 ? item.badges : (item.inferred_badges ?? []);
    const badges: PromptBadge[] = rawBadges.map((b) => {
      if (b.kind === "git_diff") {
        if (b.label === "Staged Diff") {
          return { ...b, label: translate(locale, "stage.stagedDiff") };
        }
        if (b.label === "Working Tree Diff") {
          return { ...b, label: translate(locale, "stage.workingTreeDiff") };
        }
      }
      return b;
    });
    const directive = item.slash_directive?.trim() || null;
    const normalizedDirective = directive
      ? (directive.startsWith("/") ? directive : `/${directive}`).toLowerCase()
      : null;
    if (
      directive &&
      normalizedDirective &&
      !badges.some((b) => {
        if (b.kind !== "slash") return false;
        const lbl = b.label.trim();
        const normalizedLbl = (lbl.startsWith("/") ? lbl : `/${lbl}`).toLowerCase();
        return normalizedLbl === normalizedDirective;
      })
    ) {
      badges.unshift({ kind: "slash", label: directive });
    }
    let inferredSource: PromptSourceMeta | null = null;
    if (/^<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(trimmed)) {
      const parsed = extractDirectAgentMessagePresentation(trimmed);
      if (parsed.sourceAgentId || parsed.sourceTitle) {
        inferredSource = {
          agentId: parsed.sourceAgentId,
          hostId: parsed.sourceHostId,
          title: parsed.sourceTitle,
        };
      }
    }
    const isSystemNoise =
      item.display_text.length === 0 &&
      badges.length === 0 &&
      /^<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(trimmed);
    const sanitizedLegacy =
      item.display_text !== trimmed ||
      (!item.badges?.length && badges.length > 0) ||
      Boolean(directive && !item.badges?.some((b) => b.kind === "slash"));
    const res: UserPromptPresentation = {
      cleanText: item.display_text,
      badges,
      sanitizedLegacy,
      isSystemNoise: isSystemNoise || undefined,
      inferredSource,
    };
    const nextByLocale = byLocale ?? {};
    nextByLocale[locale] = res;
    if (!byLocale) promptPresentationCache.set(item, nextByLocale);
    return res;
  }

  if (item.badges && item.badges.length > 0) {
    const trimmed = item.text.trim();
    let cleanText = trimmed;
    let sanitizedLegacy = false;
    let inferredSource: PromptSourceMeta | null = null;
    if (/^<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(trimmed)) {
      const parsed = extractDirectAgentMessagePresentation(trimmed);
      cleanText = parsed.cleanText;
      sanitizedLegacy = parsed.strippedEnvelope;
      if (parsed.sourceAgentId || parsed.sourceTitle) {
        inferredSource = {
          agentId: parsed.sourceAgentId,
          hostId: parsed.sourceHostId,
          title: parsed.sourceTitle,
        };
      }
    }
    const res: UserPromptPresentation = {
      cleanText,
      badges: item.badges,
      sanitizedLegacy,
      inferredSource,
    };
    const nextByLocale = byLocale ?? {};
    nextByLocale[locale] = res;
    if (!byLocale) promptPresentationCache.set(item, nextByLocale);
    return res;
  }

  let working = item.text;
  const inferredBadges: PromptBadge[] = [];
  let sanitized = false;
  let inferredSource: PromptSourceMeta | null = null;

  if (/^\s*<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(working)) {
    const parsed = extractDirectAgentMessagePresentation(working);
    if (parsed.isSystemNoise) {
      const res: UserPromptPresentation = {
        cleanText: "",
        badges: [],
        sanitizedLegacy: true,
        isSystemNoise: true,
        inferredSource: null,
      };
      const nextByLocale = byLocale ?? {};
      nextByLocale[locale] = res;
      if (!byLocale) promptPresentationCache.set(item, nextByLocale);
      return res;
    }
    if (parsed.strippedEnvelope) {
      working = parsed.cleanText;
      sanitized = true;
    }
    if (parsed.sourceAgentId || parsed.sourceTitle) {
      inferredSource = {
        agentId: parsed.sourceAgentId,
        hostId: parsed.sourceHostId,
        title: parsed.sourceTitle,
      };
    }
  }

  working = working.replace(/^Attached image file:\s*`([^`]+)`\s*$/gm, (_, rawPath: string) => {
    sanitized = true;
    const name = rawPath.split(/[\\/]/).pop() || rawPath;
    inferredBadges.push({ kind: "image", label: name, path: rawPath });
    return "";
  });

  working = working.replace(/^Attached PDF file:\s*`([^`]+)`\s*$/gm, (_, rawPath: string) => {
    sanitized = true;
    const name = rawPath.split(/[\\/]/).pop() || rawPath;
    inferredBadges.push({ kind: "pdf", label: name, path: rawPath });
    return "";
  });

  working = working.replace(/^Attached audio file:\s*`([^`]+)`\s*$/gm, (_, rawPath: string) => {
    sanitized = true;
    const name = rawPath.split(/[\\/]/).pop() || rawPath;
    inferredBadges.push({ kind: "audio", label: name, path: rawPath });
    return "";
  });

  working = working.replace(/^Attached video file:\s*`([^`]+)`\s*$/gm, (_, rawPath: string) => {
    sanitized = true;
    const name = rawPath.split(/[\\/]/).pop() || rawPath;
    inferredBadges.push({ kind: "video", label: name, path: rawPath });
    return "";
  });

  working = working.replace(/^Attached file:\s*`([^`]+)`\s*$/gm, (_, rawPath: string) => {
    sanitized = true;
    const name = rawPath.split(/[\\/]/).pop() || rawPath;
    inferredBadges.push({ kind: "file", label: name, path: rawPath });
    return "";
  });

  working = working.replace(/^Referenced workspace files:\s*(.+)$/gm, (_, listStr: string) => {
    sanitized = true;
    const matches = Array.from(listStr.matchAll(/`@?([^`]+)`/g));
    for (const m of matches) {
      const rawPath = m[1];
      const name = rawPath.split(/[\\/]/).pop() || rawPath;
      inferredBadges.push({ kind: "file", label: name, path: rawPath });
    }
    return "";
  });

  working = working.replace(
    /^>\s*(Working Tree Diff|Staged Diff):\n```diff\n[\s\S]*?\n```\s*$/gm,
    (_, label: string) => {
      sanitized = true;
      inferredBadges.push({
        kind: "git_diff",
        label:
          label === "Staged Diff"
            ? translate(locale, "stage.stagedDiff")
            : translate(locale, "stage.workingTreeDiff"),
      });
      return "";
    },
  );
  working = working.replace(
    /^>\s*Context:\s*Inspect (staged|working tree) git changes\.\s*$/gim,
    (_, kind: string) => {
      sanitized = true;
      inferredBadges.push({
        kind: "git_diff",
        label:
          kind.toLowerCase() === "staged"
            ? translate(locale, "stage.stagedDiff")
            : translate(locale, "stage.workingTreeDiff"),
      });
      return "";
    },
  );
  working = working.replace(
    /^>\s*([^:\n]*lines):\n```text\n[\s\S]*?\n```\s*$/gm,
    (_, label: string) => {
      sanitized = true;
      inferredBadges.push({ kind: "terminal", label: label.trim() });
      return "";
    },
  );
  working = working.replace(
    /^>\s*Reference\s*`([^`]+)`:\n```[\s\S]*?\n```\s*$/gm,
    (_, loc: string) => {
      sanitized = true;
      const shortLoc = loc.split(/[\\/]/).pop() || loc;
      inferredBadges.push({ kind: "quote", label: shortLoc, path: loc });
      return "";
    },
  );

  working = working.trim();

  if (working.startsWith(LEGACY_PLAN_PREFIX)) {
    sanitized = true;
    inferredBadges.unshift({ kind: "slash", label: "/plan" });
    working = working.slice(LEGACY_PLAN_PREFIX.length).trim();
  } else if (working === LEGACY_REVIEW_PROMPT) {
    sanitized = true;
    inferredBadges.unshift({ kind: "slash", label: "/review" });
    working = "";
  }

  const res: UserPromptPresentation = {
    cleanText: working,
    badges: inferredBadges,
    sanitizedLegacy: sanitized,
    inferredSource,
  };
  const nextByLocale = byLocale ?? {};
  nextByLocale[locale] = res;
  if (!byLocale) promptPresentationCache.set(item, nextByLocale);
  return res;
}

export function isRevertibleWorkspaceFile(rawPath: string, cwd: string): boolean {
  const trimmed = rawPath.trim();
  if (!trimmed || trimmed === "Working Tree" || trimmed === "Staged Diff") {
    return false;
  }
  const cleanCwd = hostPathKey(normalizeHostPath(cwd)).replace(/\/+$/, "");
  if (isAbsoluteHostPath(trimmed) && cleanCwd && cleanCwd !== "~") {
    const path = hostPathKey(normalizeHostPath(trimmed));
    return path === cleanCwd || path.startsWith(`${cleanCwd}/`);
  }
  return true;
}

export function resolveTurnForkSeq(turn: StageTurnView): number | null {
  let maxSeq = 0;
  const record = (seq: number | undefined | null) => {
    if (typeof seq === "number" && seq > maxSeq) maxSeq = seq;
  };
  record(turn.anchor_seq);
  record(turn.fork_up_to_seq);
  record(turn.user_prompt?.seq);
  record(turn.agent_message?.seq);
  record(turn.terminal_reply?.seq);
  record(turn.last_assistant_reply?.seq);
  for (const item of turn.folded_steps) record(item.seq);
  for (const item of turn.notices) record(item.seq);
  for (const item of turn.compactions) record(item.seq);
  for (const seg of turn.live_segments) {
    if (seg.kind === "step_group") {
      for (const item of seg.items) record(item.seq);
    } else if (seg.kind === "assistant_message" || seg.kind === "agent_message" || seg.kind === "notice") {
      record(seg.item.seq);
    }
  }
  return maxSeq > 0 ? maxSeq : null;
}

export function isWaitingWakeupLabel(label: string | undefined | null): boolean {
  return Boolean(label && /^waiting for\b/i.test(label.trim()));
}

export function isHiddenWakeupLabel(label: string | undefined | null): boolean {
  if (!label) return true;
  const trimmed = label.trim();
  if (!trimmed) return true;
  return (
    /^waiting for\b/i.test(trimmed) ||
    /^resumed from background task\b/i.test(trimmed) ||
    trimmed.startsWith("已从后台任务恢复") ||
    trimmed.startsWith("バックグラウンドタスクから再開")
  );
}

export function computeTotalThinkingDurationMs(
  items: TimelineItemView[],
  agentId: string,
  getThinkingDurationMs: ThinkingDurationLookupFn,
): number | null {
  let total = 0;
  let foundAny = false;
  for (const it of items) {
    if (it.item_type !== "assistant_thinking") continue;
    const dur = getThinkingDurationMs(`${agentId}::think::${it.item_id || it.seq}`);
    if (dur !== null) {
      total += dur;
      foundAny = true;
    }
  }
  return foundAny ? total : null;
}

export function buildTurnThinkingSignature(
  turn: StageTurnView,
  agentId: string,
  thinkingTimings: Record<string, TurnTimingRecord>,
): string {
  let sig = "";
  for (const seg of turn.live_segments) {
    if (seg.kind !== "step_group") continue;
    for (const it of seg.items) {
      if (it.item_type !== "assistant_thinking") continue;
      const key = `${agentId}::think::${it.item_id || it.seq}`;
      const dur = thinkingTimings[key]?.durationMs;
      if (dur !== null && dur !== undefined) {
        sig += `${it.seq}:${dur};`;
      }
    }
  }
  return sig;
}

type HistoricalSignatures = WeakMap<StageTurnView, { agentId: string; timingsVersion: number; sig: string }>;
const historicalThinkingSigCache = new WeakMap<Record<string, TurnTimingRecord>, HistoricalSignatures>();

/**
 * O(1) WeakMap-memoized thinking signature lookup for immutable historical turns so
 * live token deltas on the active tail turn never scan steps across all warm turns.
 */
export function getCachedHistoricalThinkingSignature(
  turn: StageTurnView,
  agentId: string,
  thinkingTimings: Record<string, TurnTimingRecord>,
  timingsVersion: number,
  isTurnActive: boolean,
): string {
  if (isTurnActive) {
    return buildTurnThinkingSignature(turn, agentId, thinkingTimings);
  }
  let signatures = historicalThinkingSigCache.get(thinkingTimings);
  if (!signatures) {
    signatures = new WeakMap();
    historicalThinkingSigCache.set(thinkingTimings, signatures);
  }
  const cached = signatures.get(turn);
  if (cached && cached.agentId === agentId && cached.timingsVersion === timingsVersion) {
    return cached.sig;
  }
  const sig = buildTurnThinkingSignature(turn, agentId, thinkingTimings);
  signatures.set(turn, { agentId, timingsVersion, sig });
  return sig;
}

export function areArtifactListsEquivalent(
  a: readonly ArtifactSummary[],
  b: readonly ArtifactSummary[],
): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i];
    const y = b[i];
    if (
      x.artifact_id !== y.artifact_id ||
      x.version !== y.version ||
      x.title !== y.title ||
      x.kind !== y.kind ||
      x.resource_uri !== y.resource_uri
    ) {
      return false;
    }
  }
  return true;
}

export function parseArtifactRefsFromMessage(
  text: string,
  knownArtifacts: readonly ArtifactSummary[],
  locale: OrbitLocale = DEFAULT_LOCALE,
): InlineArtifactRef[] {
  const directives = extractInlineArtifactDirectives(text);
  if (directives.length === 0) {
    return [];
  }
  const refs: InlineArtifactRef[] = [];
  const seen = new Set<string>();
  for (const dir of directives) {
    const explicitId = dir.id;
    const rawTitle = dir.title;
    const rawUri = dir.resourceUri;

    const matched =
      (explicitId ? knownArtifacts.find((a) => a.artifact_id === explicitId) : undefined) ??
      (rawUri ? knownArtifacts.find((a) => a.resource_uri === rawUri) : undefined) ??
      (rawTitle
        ? knownArtifacts.find((a) => a.title.toLowerCase() === rawTitle.toLowerCase())
        : undefined);

    const key = matched?.artifact_id || explicitId || rawTitle || rawUri || `idx_${dir.index}`;
    if (seen.has(key)) continue;
    seen.add(key);

    refs.push({
      key,
      artifactId: matched?.artifact_id ?? explicitId,
      title: matched?.title ?? rawTitle ?? translate(locale, "stage.artifact"),
      version: matched?.version,
      kindLabel: matched?.kind,
    });
  }
  return refs;
}

const turnHasArtifactToolCache = new WeakMap<StageTurnView, boolean>();

export function parseArtifactRefsFromTurnTools(
  turn: StageTurnView,
  knownArtifacts: readonly ArtifactSummary[],
  locale: OrbitLocale = DEFAULT_LOCALE,
): readonly InlineArtifactRef[] {
  if (turnHasArtifactToolCache.get(turn) === false) {
    return EMPTY_INLINE_ARTIFACT_REFS;
  }
  const refs: InlineArtifactRef[] = [];
  const seen = new Set<string>();
  let sawArtifactTool = false;
  const inspectItems = (items: readonly TimelineItemView[]) => {
    for (const item of items) {
      if (item.item_type !== "tool_call") continue;
      if (item.detail.kind !== "generic") continue;
      const toolName = item.detail.tool_name.toLowerCase();
      if (!toolName.endsWith("publish_artifact")) continue;
      sawArtifactTool = true;
      try {
        const parsed = JSON.parse(item.detail.arguments_json) as Record<string, unknown>;
        const explicitId =
          typeof parsed.artifact_id === "string" && parsed.artifact_id.trim()
            ? parsed.artifact_id.trim()
            : undefined;
        const rawTitle =
          typeof parsed.title === "string" && parsed.title.trim()
            ? parsed.title.trim()
            : undefined;
        const matched =
          (explicitId ? knownArtifacts.find((a) => a.artifact_id === explicitId) : undefined) ??
          (rawTitle
            ? knownArtifacts.find((a) => a.title.toLowerCase() === rawTitle.toLowerCase())
            : undefined);
        const key = matched?.artifact_id || explicitId || rawTitle || item.call_id;
        if (seen.has(key)) continue;
        seen.add(key);
        refs.push({
          key,
          artifactId: matched?.artifact_id ?? explicitId,
          title: matched?.title ?? rawTitle ?? translate(locale, "stage.artifact"),
          version: matched?.version,
          kindLabel: matched?.kind ?? (typeof parsed.kind === "string" ? parsed.kind : undefined),
        });
      } catch {
        // Ignore unparseable partial tool arguments while streaming
      }
    }
  };
  inspectItems(turn.folded_steps);
  for (const seg of turn.live_segments) {
    if (seg.kind === "step_group") {
      inspectItems(seg.items);
    }
  }
  if (!sawArtifactTool) {
    turnHasArtifactToolCache.set(turn, false);
    return EMPTY_INLINE_ARTIFACT_REFS;
  }
  return refs;
}

export function createStageScrollUiStore(): StageScrollUiStore {
  let snap: StageScrollUiSnapshot = {
    isOccludingText: false,
    showJumpLatest: false,
    activePromptSeq: null,
  };
  const listeners = new Set<() => void>();
  return {
    getSnapshot: () => snap,
    subscribe: (listener) => {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
    update: (patch) => {
      const nextOcclusion = patch.isOccludingText ?? snap.isOccludingText;
      const nextJump = patch.showJumpLatest ?? snap.showJumpLatest;
      const nextActive =
        patch.activePromptSeq !== undefined ? patch.activePromptSeq : snap.activePromptSeq;
      if (
        nextOcclusion === snap.isOccludingText &&
        nextJump === snap.showJumpLatest &&
        nextActive === snap.activePromptSeq
      ) {
        return;
      }
      snap = {
        isOccludingText: nextOcclusion,
        showJumpLatest: nextJump,
        activePromptSeq: nextActive,
      };
      for (const listener of listeners) {
        listener();
      }
    },
  };
}

const SESSION_TURN_HEIGHT_CACHE_LIMIT = 1000;
const sessionTurnHeightCache = new Map<string, number>();

export function getCachedTurnHeight(key: string): number | undefined {
  return sessionTurnHeightCache.get(key);
}

export function setCachedTurnHeight(key: string, height: number): void {
  if (height < 0 || !Number.isFinite(height)) return;
  if (sessionTurnHeightCache.has(key)) {
    sessionTurnHeightCache.delete(key);
  } else if (sessionTurnHeightCache.size >= SESSION_TURN_HEIGHT_CACHE_LIMIT) {
    const oldest = sessionTurnHeightCache.keys().next().value;
    if (oldest !== undefined) sessionTurnHeightCache.delete(oldest);
  }
  sessionTurnHeightCache.set(key, height);
}

export const TURN_LIST_GAP_PX = 32;
export const CONTINUATION_TURN_GAP_PX = 12;

export function isCompactionMarkerTurn(turn: StageTurnView): boolean {
  return turn.is_compaction_command && turn.folded_steps.length === 0 &&
    turn.terminal_reply === null && turn.notices.length === 0;
}

export function isLiveCompactionSegment(seg: { key?: string; label?: string }): boolean {
  if (seg.key?.startsWith("compact-live-")) return true;
  const label = seg.label ?? "";
  return /compacting|compaction requested/i.test(label);
}

type FooterContent = { replyText: string | null; forkUpToSeq: number | null };
const footerContentCache = new WeakMap<StageTurnView, FooterContent | null>();

export function getTurnFooter(
  turn: StageTurnView,
  { isActive, isLastTurn, canFork, timing }: {
    isActive?: boolean;
    isLastTurn?: boolean;
    canFork: boolean;
    timing?: TurnTimingRecord;
  },
) {
  if (isActive) return null;
  let content = footerContentCache.get(turn);
  if (content === undefined) {
    // Prefer authoritative Rust `has_visible_body` / `footer_reply_text` / `fork_up_to_seq`
    // when available; fall back to local segment scanning for synthetic unit-test fixtures.
    const hasBody =
      typeof turn.has_visible_body === "boolean"
        ? turn.has_visible_body
        : !isCompactionMarkerTurn(turn) &&
          turn.live_segments.some((seg) => {
            if (seg.kind === "wakeup") return !isHiddenWakeupLabel(seg.label);
            if (seg.kind === "agent_message") {
              return (
                seg.item.item_type === "agent_message" &&
                !isTimelineAgentMessageHidden(seg.item) &&
                !isDirectAgentPromptBubble(seg.item)
              );
            }
            return true;
          });
    const replyText =
      turn.footer_reply_text !== undefined
        ? (turn.footer_reply_text?.trim() || null)
        : turn.last_assistant_reply?.item_type === "assistant_message"
          ? turn.last_assistant_reply.text.trim() || null
          : null;
    content = hasBody
      ? {
          replyText,
          forkUpToSeq: resolveTurnForkSeq(turn),
        }
      : null;
    footerContentCache.set(turn, content);
  }
  if (!content) return null;
  const completedAtMs = timing?.completedAtMs ?? turn.completed_at_ms;
  const showFork = canFork && (isLastTurn || content.forkUpToSeq !== null);
  if (!content.replyText && !showFork && completedAtMs === null) return null;
  return { ...content, completedAtMs, showFork };
}

/** The preceding historical footer already supplies 26px (or 30px after changes bar) of separation. */
export function getTurnTopGapPx(turn: StageTurnView, previousHasFooter: boolean | undefined): number {
  if (previousHasFooter === undefined) return 0;
  const hasOpeningBubble =
    turn.user_prompt !== null ||
    (turn.agent_message?.item_type === "agent_message" &&
      isDirectAgentPromptBubble(turn.agent_message));
  if (hasOpeningBubble) return previousHasFooter ? 14 : TURN_LIST_GAP_PX;
  return previousHasFooter ? 8 : CONTINUATION_TURN_GAP_PX;
}

export interface TurnListRow {
  key: string;
  topGapPx: number;
  /** Top padding plus the fixed footer slot, both excluded from cached content heights. */
  spacingPx: number;
}

export interface TurnSizeEstimateMetrics {
  readonly readScale: number;
  readonly codeLinePx: number;
}

export const DEFAULT_TURN_SIZE_METRICS: TurnSizeEstimateMetrics = {
  readScale: 1,
  codeLinePx: 20,
};

export function buildTurnHeightCachePrefix(
  hostId: string,
  agentId: string,
  widthBucket: number | string,
  typographyKey: string,
): string {
  return `${hostId}::${agentId}::${widthBucket}::${typographyKey}::`;
}

export function getTurnItemHeight(
  turn: StageTurnView,
  row: TurnListRow,
  contentHeight?: number,
  metrics: TurnSizeEstimateMetrics = DEFAULT_TURN_SIZE_METRICS,
): number {
  return row.spacingPx + (contentHeight ?? estimateTurnSizeFallback(turn, metrics));
}

export function getTurnContentStart(row: TurnListRow, itemStart: number): number {
  return itemStart + row.topGapPx;
}

export function getTurnListRows(
  turns: readonly StageTurnView[],
  scope: string | null,
  timings: StageTimingHistory,
  isLatestTurnActive: boolean,
  previousRows: readonly TurnListRow[] = [],
): readonly TurnListRow[] {
  let changedRows: TurnListRow[] | undefined;
  let previousHasFooter: boolean | undefined;
  for (const [index, turn] of turns.entries()) {
    const isLastTurn = index === turns.length - 1;
    const hasFooter = getTurnFooter(turn, {
      isActive: isLastTurn && isLatestTurnActive,
      isLastTurn,
      canFork: true,
      timing: timings.get(`${scope}::${turn.key}`)?.timing,
    }) !== null;
    const topGapPx = getTurnTopGapPx(turn, previousHasFooter);
    const hasChangesBar = turn.turn_diffs.length > 0;
    const footerPx = hasFooter
      ? isLastTurn
        ? hasChangesBar ? 32 : 30
        : hasChangesBar ? 30 : 26
      : 0;
    const spacingPx = topGapPx + footerPx;
    const row = previousRows[index];
    if (row?.key === turn.key && row.topGapPx === topGapPx && row.spacingPx === spacingPx) {
      changedRows?.push(row);
    } else {
      changedRows ??= previousRows.slice(0, index);
      changedRows.push({ key: turn.key, topGapPx, spacingPx });
    }
    previousHasFooter = hasFooter;
  }
  // Stable rows preserve TanStack's measurements across live token deltas.
  return changedRows ?? (turns.length === previousRows.length ? previousRows : previousRows.slice(0, turns.length));
}

export const IDLE_LOOKAHEAD_UP_PX = 900;
export const IDLE_LOOKAHEAD_DOWN_PX = 1400;
export const SCROLL_LEADING_PX = 3600;
export const SCROLL_FAST_LEADING_PX = 1800;
export const SCROLL_TRAILING_PX = 1200;
export const FAST_FLICK_PX_PER_SEC = 2200;
export const MAX_OVERSCAN_ITEMS_PER_SIDE = 6;
export const WARM_RESTING_CAP = 4;
export const WARM_SCROLLING_CAP = 8;
export const IDLE_PREWARM_BATCH = 2;

function spanCharLen(spans: InlineSpanView[]): number {
  let len = 0;
  for (const s of spans) {
    len += s.text.length;
  }
  return len;
}

function estimateRichBlockHeight(
  block: RichBlockView,
  metrics: TurnSizeEstimateMetrics = DEFAULT_TURN_SIZE_METRICS,
): number {
  const r = metrics.readScale;
  switch (block.kind) {
    case "code_block":
      return Math.min(1400, Math.max(84, block.lines.length * (metrics.codeLinePx + 1) + 52));
    case "table":
      return Math.min(1200, Math.max(96, (block.rows.length + 1) * Math.round(38 * r) + 24));
    case "heading":
      return Math.round(42 * r);
    case "list_item":
      return Math.max(
        28,
        Math.ceil(spanCharLen(block.spans) / Math.max(1, Math.round(68 / r))) * Math.round(24 * r) +
          8,
      );
    case "paragraph":
      return Math.max(
        34,
        Math.ceil(spanCharLen(block.spans) / Math.max(1, Math.round(72 / r))) * Math.round(25 * r) +
          14,
      );
    case "block_quote":
      return Math.max(
        44,
        Math.ceil(spanCharLen(block.spans) / Math.max(1, Math.round(66 / r))) * Math.round(24 * r) +
          16,
      );
    case "math_block":
      return Math.max(68, block.tex.split("\n").length * 28 + 40);
    case "media":
      return block.media_kind === "audio" ? 72 : 240;
    case "horizontal_rule":
      return 28;
  }
}

export function estimateTurnSizeFallback(
  turn: StageTurnView | undefined,
  metrics: TurnSizeEstimateMetrics = DEFAULT_TURN_SIZE_METRICS,
): number {
  if (!turn) return 180;
  const r = metrics.readScale;
  let est = 24;
  if (turn.user_prompt?.item_type === "user_prompt") {
    const promptLen = turn.user_prompt.text?.length ?? 0;
    const badges = turn.user_prompt.badges ?? [];
    const imageCount = badges.filter((b) => b.kind === "image").length;
    const otherBadgeCount = badges.length - imageCount;
    est =
      56 +
      Math.min(
        Math.round(124 * r),
        Math.ceil(promptLen / Math.max(1, Math.round(56 / r))) * Math.round(24 * r),
      ) +
      (otherBadgeCount > 0 ? 28 : 0) +
      (imageCount > 0 ? Math.min(204, Math.ceil(imageCount / 5) * 102) : 0);
  }
  if (turn.agent_message?.item_type === "agent_message") {
    est += 110;
  }
  for (const seg of turn.live_segments) {
    if (seg.kind === "assistant_message" && seg.item.item_type === "assistant_message") {
      if (seg.item.blocks.length === 0) {
        est += 48;
      } else {
        let blockSum = 16;
        for (const block of seg.item.blocks) {
          blockSum += estimateRichBlockHeight(block, metrics);
        }
        est += blockSum;
      }
    } else if (seg.kind === "step_group") {
      est += 34;
    } else if (seg.kind === "wakeup") {
      if (!isHiddenWakeupLabel(seg.label)) {
        est += 28;
      }
    } else if (seg.kind === "compaction") {
      est += 32;
    } else {
      est += 44;
    }
  }
  if (turn.turn_diffs.length > 0) est += 38;
  return Math.max(72, Math.min(5600, est));
}

export function findTurnIndexForSeq(
  turns: StageTurnView[],
  targetSeq: number,
): { index: number; exact: boolean } {
  if (turns.length === 0) return { index: -1, exact: false };
  for (let i = 0; i < turns.length; i += 1) {
    const t = turns[i];
    if (
      t.anchor_seq === targetSeq ||
      t.user_prompt?.seq === targetSeq ||
      t.agent_message?.seq === targetSeq ||
      t.terminal_reply?.seq === targetSeq ||
      t.last_assistant_reply?.seq === targetSeq ||
      t.folded_steps.some((item) => item.seq === targetSeq) ||
      t.notices.some((item) => item.seq === targetSeq) ||
      t.compactions.some((item) => item.seq === targetSeq)
    ) {
      return { index: i, exact: true };
    }
    for (const seg of t.live_segments) {
      if (seg.kind === "step_group" && seg.items.some((item) => item.seq === targetSeq)) {
        return { index: i, exact: true };
      }
      if (
        (seg.kind === "assistant_message" || seg.kind === "agent_message" || seg.kind === "notice") &&
        seg.item.seq === targetSeq
      ) {
        return { index: i, exact: true };
      }
    }
  }
  let best = 0;
  for (let i = 0; i < turns.length; i += 1) {
    if (turns[i].anchor_seq <= targetSeq) {
      best = i;
    } else {
      break;
    }
  }
  return { index: best, exact: false };
}

export type SafeBatchDecisionCandidate =
  | {
      readonly kind: "permission";
      readonly targetHostId?: string;
      readonly targetAgentId?: string;
      readonly requestId?: string;
      readonly title?: string;
      readonly detail?: ToolCallDetail | null;
      readonly allowedDecisions?: readonly string[];
      readonly guardianAssessment?: GuardianAssessment | null;
      readonly humanOnly?: boolean;
      readonly batchEligible?: boolean;
      readonly isPlanApproval?: boolean;
      readonly planApproval?: unknown;
    }
  | {
      readonly kind: "question";
      readonly targetHostId?: string;
      readonly targetAgentId?: string;
      readonly requestId?: string;
    };

const FAIL_CLOSED_GUARDIAN_SIGNALS = new Set([
  "fail_closed",
  "pre_tool_use_hook_blocked",
  "read_only_disabled",
  "workspace_tests_disabled",
  "llm_timeout",
  "llm_malformed_json",
  "llm_unavailable",
  "llm_error",
  "llm_provider_unavailable",
  "llm_provider_unsupported",
  "invalid_classifier_response",
]);

const DESTRUCTIVE_TOOL_OR_COMMAND_RE =
  /\b(rm\b|rmdir\b|sudo\b|su\b|mkfs|dd\b|chmod\b|chown\b|killall\b|pkill\b|shutdown\b|reboot\b|git\s+(?:push\s+(?:--force|-f)|reset\s+--hard|clean\s+-[a-z]*f)|drop\s+(?:table|database)|truncate\s+table|delete\s+from|bash|sh\b|zsh\b|shell|exec|terminal|command)\b/i;

/**
 * Mirrors Rust `orbit_protocol::assessment_requires_human_only`: returns `true` whenever a
 * Guardian assessment is High/Critical or represents a fail-closed / hook-blocked / fallback verdict.
 */
export function assessmentRequiresHumanOnly(
  assessment: GuardianAssessment | null | undefined,
): boolean {
  if (!assessment) return false;
  if (assessment.risk_level === "high" || assessment.risk_level === "critical") {
    return true;
  }
  if (assessment.classifier_tier === "fail_closed") {
    return true;
  }
  if (
    assessment.classifier_tier === "heuristic_fallback" &&
    assessment.decision === "require_human" &&
    assessment.confidence <= 0
  ) {
    return true;
  }
  return (assessment.signals ?? []).some((s) => FAIL_CLOSED_GUARDIAN_SIGNALS.has(s));
}

function isUnassessedShellOrDestructivePermission(
  item: Extract<SafeBatchDecisionCandidate, { kind: "permission" }>,
): boolean {
  const detail = item.detail;
  if (detail?.kind === "shell") {
    return true;
  }
  if (detail?.kind === "generic") {
    const toolText = `${detail.tool_name ?? ""} ${detail.arguments_json ?? ""}`;
    if (DESTRUCTIVE_TOOL_OR_COMMAND_RE.test(toolText)) {
      return true;
    }
  }
  if (item.title && DESTRUCTIVE_TOOL_OR_COMMAND_RE.test(item.title)) {
    return true;
  }
  return false;
}

/**
 * Returns `true` strictly when a permission request explicitly permits a single-shot `"allow"`
 * decision (`allow`, `allow_once`, or `accept`).
 */
export function permitsAllowDecision(allowedDecisions: readonly string[] | undefined): boolean {
  if (!allowedDecisions || allowedDecisions.length === 0) return false;
  return allowedDecisions.some((dec) => {
    const norm = dec.trim().toLowerCase();
    return norm === "allow" || norm === "allow_once" || norm === "accept";
  });
}

/**
 * Pure selector returning strictly non-plan, non-question, non-`human_only`, non-`High`/non-`Critical`,
 * non-fail-closed pending permissions that explicitly permit `"allow"` and are never unassessed
 * shell/destructive command gates. Mirrors Rust core's `batch_eligible` / `human_only` and
 * daemon-side `ResolvePermissionsBatch` safety invariants.
 */
export function selectSafeBatchPermissions<T extends SafeBatchDecisionCandidate>(
  queue: readonly T[],
): Extract<T, { kind: "permission" }>[] {
  const out: Extract<T, { kind: "permission" }>[] = [];
  for (const item of queue) {
    if (item.kind !== "permission") continue;
    if (item.isPlanApproval || item.planApproval != null) continue;
    if (item.humanOnly === true || item.batchEligible === false) continue;
    if (assessmentRequiresHumanOnly(item.guardianAssessment)) continue;
    if (item.guardianAssessment == null && isUnassessedShellOrDestructivePermission(item)) {
      continue;
    }
    if (!permitsAllowDecision(item.allowedDecisions)) continue;
    out.push(item as Extract<T, { kind: "permission" }>);
  }
  return out;
}

export interface ParsedAccountSwitchNotice {
  kind: "switched" | "reloaded";
  provider: string | null;
  account: string;
}

const ACCOUNT_SWITCH_RELOADED_RE = /^reloaded\s+(.+?)\s+credentials\s*[·•]\s*(.+)$/i;
const ACCOUNT_SWITCH_PROVIDER_RE = /^switched to\s+(.+?)\s*[·•]\s*(.+)$/i;
const ACCOUNT_SWITCH_CONTINUE_RE = /^switched to\s+(.+?)\s+to continue this conversation$/i;

/**
 * Detect daemon-emitted mid-conversation account switch / credential reload notices (both current
 * clean strings and legacy `─── ... ───` wrapped strings) so Desktop can render them using the
 * unified hairline separator style shared with context compaction.
 */
export function parseAccountSwitchNotice(
  rawMessage: string | null | undefined,
): ParsedAccountSwitchNotice | null {
  if (!rawMessage) return null;
  const unwrapped = rawMessage
    .trim()
    .replace(/^[─—\-\s]+/, "")
    .replace(/[─—\-\s]+$/, "")
    .trim();
  if (!unwrapped) return null;

  const reloadedMatch = ACCOUNT_SWITCH_RELOADED_RE.exec(unwrapped);
  if (reloadedMatch) {
    const provider = reloadedMatch[1].trim();
    const account = reloadedMatch[2].trim();
    if (provider && account) {
      return { kind: "reloaded", provider, account };
    }
  }

  const switchedMatch = ACCOUNT_SWITCH_PROVIDER_RE.exec(unwrapped);
  if (switchedMatch) {
    const provider = switchedMatch[1].trim();
    const account = switchedMatch[2].trim();
    if (provider && account) {
      return { kind: "switched", provider, account };
    }
  }

  const continueMatch = ACCOUNT_SWITCH_CONTINUE_RE.exec(unwrapped);
  if (continueMatch) {
    const account = continueMatch[1].trim();
    if (account) {
      return { kind: "switched", provider: null, account };
    }
  }

  return null;
}
