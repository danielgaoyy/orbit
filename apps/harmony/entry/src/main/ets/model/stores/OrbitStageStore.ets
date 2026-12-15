import {
  AgentCardDto,
  AgentStageDeltaDto,
  AgentStageDeltaRequestDto,
  AgentStagePrependDeltaDto,
  AgentStagePrependRequestDto,
  DiffFileDto,
  PendingPlanApprovalDto,
  SessionInsightsDto,
  StageTurnDto,
  TimelineItemDto,
  TurnLiveSegmentDto
} from '../OrbitTypes';
import { OrbitTokens } from '../../theme/OrbitTokens';
import { OrbitStageBridge } from '../OrbitCoreBridge';
import { orbitLogWarn } from '../OrbitLogger';
import { OrbitPerfProbe } from '../OrbitPerfProbe';
import {
  OrbitStageTurnModel,
  OrbitTimelineItemModel,
  computeRichBlockContentSig,
  deriveTimelineItemKey
} from '../viewmodels/OrbitStageModels';
import {
  OrbitStageRow,
  OrbitStageRowsDataSource,
  ensureStageRowListUniqueKeys,
  projectTurnToStageRows,
  reconcileStageRowsInPlace,
  reconcileStageRowsSuffixInPlace,
  spliceInsertStageRows
} from '../viewmodels/OrbitStageRows';
import {
  ActiveTurnAgentStatusInput,
  hasStreamingAssistantMessage,
  resolveActiveTurnKeyFromState
} from '../../components/stage/StageFoldLogic';

export const ORBIT_STAGE_TAIL_LIMIT_COMPACT: number = 24;
export const ORBIT_STAGE_TAIL_LIMIT_WIDE: number = 40;
export const ORBIT_STAGE_OLDER_PAGE_SIZE: number = 8;
export const ORBIT_STAGE_REMOTE_OLDER_EVENTS: number = 60;
const MAX_CACHED_STAGE_SESSIONS: number = 14;
const ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS: number = 10_000;
const ORBIT_STAGE_REFETCH_PACE_MS: number = 16;
const ORBIT_STAGE_SCROLL_DEFER_MAX_MS: number = 280;

export type OrbitStageRowSyncKind =
  | 'none'
  | 'pure_head_prepend'
  | 'head_replace_prepend'
  | 'tail_only'
  | 'full_rebuild';

export interface OrbitStageReloadOptions {
  limit: number;
}

export type OrbitStageFetchReason = 'initial' | 'incremental' | 'reload' | 'resync' | 'gap_recovery';

export function resolveStageTailLimit(windowWidthVp: number): number {
  return windowWidthVp >= 680 ? ORBIT_STAGE_TAIL_LIMIT_WIDE : ORBIT_STAGE_TAIL_LIMIT_COMPACT;
}

export function stageSessionKey(hostId: string, agentId: string): string {
  return `${hostId}::${agentId}`;
}

const TURN_PUSH_CHUNK_SIZE: number = 1024;

function pushTurnsChunked(target: OrbitStageTurnModel[], items: OrbitStageTurnModel[]): void {
  const count = items.length;
  if (count === 0) {
    return;
  }
  if (count === 1) {
    target.push(items[0]);
    return;
  }
  if (count <= TURN_PUSH_CHUNK_SIZE) {
    target.push(...items);
    return;
  }
  for (let offset = 0; offset < count; offset += TURN_PUSH_CHUNK_SIZE) {
    const end = Math.min(offset + TURN_PUSH_CHUNK_SIZE, count);
    const chunk: OrbitStageTurnModel[] = items.slice(offset, end);
    target.push(...chunk);
  }
}

function spliceInsertTurnsChunked(
  target: OrbitStageTurnModel[],
  startIndex: number,
  items: OrbitStageTurnModel[]
): void {
  const count = items.length;
  if (count === 0) {
    return;
  }
  if (count <= TURN_PUSH_CHUNK_SIZE) {
    target.splice(startIndex, 0, ...items);
    return;
  }
  for (let offset = 0; offset < count; offset += TURN_PUSH_CHUNK_SIZE) {
    const end = Math.min(offset + TURN_PUSH_CHUNK_SIZE, count);
    const chunk: OrbitStageTurnModel[] = items.slice(offset, end);
    target.splice(startIndex + offset, 0, ...chunk);
  }
}

interface SnapshotHashState {
  h1: number;
  h2: number;
}

const SNAP_PRIME_1: number = 16777619;
const SNAP_PRIME_2: number = 2246822519;

function hashSnapStr(h: number, s: string, prime: number): number {
  let acc = h >>> 0;
  for (let i = 0; i < s.length; i++) {
    acc ^= s.charCodeAt(i);
    acc = Math.imul(acc, prime) >>> 0;
  }
  acc ^= 0x1f;
  return Math.imul(acc, prime) >>> 0;
}

function hashSnapNum(h: number, n: number, prime: number): number {
  let acc = (h ^ (n | 0)) >>> 0;
  acc = Math.imul(acc, prime) >>> 0;
  const hi = Math.floor(n / 4294967296) | 0;
  if (hi !== 0) {
    acc = Math.imul((acc ^ hi) >>> 0, prime) >>> 0;
  }
  return acc;
}

function hashTimelineItemForSnapshot(
  state: SnapshotHashState,
  item: TimelineItemDto | null | undefined
): void {
  if (item === undefined || item === null) {
    state.h1 = hashSnapNum(state.h1, 0, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, 0, SNAP_PRIME_2);
    return;
  }
  let a = hashSnapStr(state.h1, item.item_type, SNAP_PRIME_1);
  let b = hashSnapStr(state.h2, item.item_type, SNAP_PRIME_2);
  a = hashSnapNum(a, item.seq, SNAP_PRIME_1);
  b = hashSnapNum(b, item.seq, SNAP_PRIME_2);
  a = hashSnapStr(a, item.item_id ?? item.call_id ?? item.message_id ?? item.request_id ?? '', SNAP_PRIME_1);
  const statusStr = item.status ?? '';
  a = hashSnapStr(a, statusStr, SNAP_PRIME_1);
  b = hashSnapStr(b, statusStr, SNAP_PRIME_2);
  a = hashSnapNum(a, item.streaming === true ? 1 : 0, SNAP_PRIME_1);
  a = hashSnapStr(a, item.title ?? item.summary_title ?? '', SNAP_PRIME_1);
  const rawText = item.text ?? item.message ?? '';
  a = hashSnapStr(a, rawText, SNAP_PRIME_1);
  b = hashSnapStr(b, rawText, SNAP_PRIME_2);
  if (item.display_text !== undefined) {
    a = hashSnapStr(a, item.display_text, SNAP_PRIME_1);
  }
  if (item.clean_text !== undefined && item.clean_text !== null) {
    b = hashSnapStr(b, item.clean_text, SNAP_PRIME_2);
  }
  a = hashSnapStr(a, item.level ?? '', SNAP_PRIME_1);
  a = hashSnapStr(a, item.visibility ?? '', SNAP_PRIME_1);
  a = hashSnapStr(a, item.delivery_status ?? '', SNAP_PRIME_1);
  a = hashSnapStr(a, item.slash_directive ?? '', SNAP_PRIME_1);
  a = hashSnapNum(a, item.timestamp_ms ?? 0, SNAP_PRIME_1);
  a = hashSnapNum(a, item.dispatched_at_ms ?? 0, SNAP_PRIME_1);
  a = hashSnapNum(a, item.settled_at_ms ?? 0, SNAP_PRIME_1);
  a = hashSnapStr(a, item.display_source_title ?? item.source_title ?? '', SNAP_PRIME_1);
  a = hashSnapStr(a, item.display_event ?? item.event ?? '', SNAP_PRIME_1);
  const blocks = item.blocks;
  if (blocks !== undefined && blocks.length > 0) {
    a = hashSnapNum(a, blocks.length, SNAP_PRIME_1);
    b = hashSnapNum(b, blocks.length, SNAP_PRIME_2);
    for (let i = 0; i < blocks.length; i++) {
      const sig = computeRichBlockContentSig(blocks[i]);
      a = hashSnapStr(a, sig, SNAP_PRIME_1);
      b = hashSnapStr(b, sig, SNAP_PRIME_2);
    }
  } else {
    a = hashSnapNum(a, 0, SNAP_PRIME_1);
  }
  const detail = item.detail;
  if (detail !== undefined && detail !== null) {
    a = hashSnapStr(a, detail.kind, SNAP_PRIME_1);
    a = hashSnapStr(a, detail.command ?? '', SNAP_PRIME_1);
    a = hashSnapStr(a, detail.path ?? '', SNAP_PRIME_1);
    a = hashSnapNum(a, detail.exit_code ?? -999999, SNAP_PRIME_1);
    b = hashSnapStr(b, detail.output_preview ?? '', SNAP_PRIME_2);
    b = hashSnapStr(b, detail.unified_diff ?? '', SNAP_PRIME_2);
    a = hashSnapStr(a, detail.query ?? '', SNAP_PRIME_1);
    a = hashSnapStr(a, detail.tool_name ?? '', SNAP_PRIME_1);
    b = hashSnapStr(b, detail.arguments_json ?? '', SNAP_PRIME_2);
    a = hashSnapStr(a, detail.child_agent_id ?? '', SNAP_PRIME_1);
    a = hashSnapStr(a, detail.prompt_preview ?? '', SNAP_PRIME_1);
  }
  const desc = item.step_descriptor;
  if (desc !== undefined && desc !== null) {
    a = hashSnapStr(a, desc.verb, SNAP_PRIME_1);
    a = hashSnapStr(a, desc.target, SNAP_PRIME_1);
    a = hashSnapStr(a, desc.secondary_meta ?? '', SNAP_PRIME_1);
    a = hashSnapNum(a, desc.additions, SNAP_PRIME_1);
    b = hashSnapNum(b, desc.deletions, SNAP_PRIME_2);
    a = hashSnapNum(
      a,
      (desc.is_running ? 1 : 0) |
        (desc.is_failed ? 2 : 0) |
        (desc.is_denied ? 4 : 0) |
        (desc.has_expandable_detail ? 8 : 0),
      SNAP_PRIME_1
    );
  }
  const diffs = item.diff_files;
  if (diffs !== undefined && diffs.length > 0) {
    a = hashSnapNum(a, diffs.length, SNAP_PRIME_1);
    for (let i = 0; i < diffs.length; i++) {
      a = hashSnapStr(a, diffs[i].path, SNAP_PRIME_1);
      b = hashSnapNum(b, diffs[i].lines.length, SNAP_PRIME_2);
      a = hashSnapNum(a, diffs[i].additions * 31 + diffs[i].deletions, SNAP_PRIME_1);
    }
  }
  const badges = item.badges;
  if (badges !== undefined) {
    a = hashSnapNum(a, badges.length, SNAP_PRIME_1);
    for (let i = 0; i < badges.length; i++) {
      b = hashSnapStr(b, badges[i].label, SNAP_PRIME_2);
    }
  }
  const infBadges = item.inferred_badges;
  if (infBadges !== undefined) {
    a = hashSnapNum(a, infBadges.length, SNAP_PRIME_1);
    for (let i = 0; i < infBadges.length; i++) {
      b = hashSnapStr(b, infBadges[i].label, SNAP_PRIME_2);
    }
  }
  const qs = item.questions;
  if (qs !== undefined) {
    a = hashSnapNum(a, qs.length, SNAP_PRIME_1);
    for (let i = 0; i < qs.length; i++) {
      a = hashSnapStr(a, qs[i].id, SNAP_PRIME_1);
      b = hashSnapStr(b, qs[i].question, SNAP_PRIME_2);
    }
  }
  const decs = item.allowed_decisions;
  if (decs !== undefined) {
    a = hashSnapNum(a, decs.length, SNAP_PRIME_1);
    for (let i = 0; i < decs.length; i++) {
      a = hashSnapStr(a, decs[i], SNAP_PRIME_1);
    }
  }
  if (item.permission_context !== undefined && item.permission_context !== null) {
    a = hashSnapStr(a, item.permission_context.request_id, SNAP_PRIME_1);
  }
  if (item.guardian_assessment !== undefined && item.guardian_assessment !== null) {
    b = hashSnapStr(b, `${item.guardian_assessment.decision}:${item.guardian_assessment.risk_level}`, SNAP_PRIME_2);
  }
  state.h1 = a;
  state.h2 = b;
}

function hashSegmentsForSnapshot(state: SnapshotHashState, segs: TurnLiveSegmentDto[]): void {
  state.h1 = hashSnapNum(state.h1, segs.length, SNAP_PRIME_1);
  for (let i = 0; i < segs.length; i++) {
    const s = segs[i];
    state.h1 = hashSnapStr(state.h1, s.key, SNAP_PRIME_1);
    state.h2 = hashSnapStr(state.h2, s.kind, SNAP_PRIME_2);
    state.h1 = hashSnapStr(state.h1, s.label ?? '', SNAP_PRIME_1);
    state.h1 = hashSnapStr(state.h1, s.summary?.label ?? '', SNAP_PRIME_1);
    state.h2 = hashSnapStr(state.h2, s.summary?.live_label ?? '', SNAP_PRIME_2);
    state.h1 = hashSnapNum(
      state.h1,
      (s.summary?.label_includes_failure === true ? 1 : 0) |
        (s.has_running_step === true ? 2 : 0) |
        (s.has_following_content === true ? 4 : 0),
      SNAP_PRIME_1
    );
    state.h1 = hashSnapNum(state.h1, s.summary?.counts?.action_steps ?? 0, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, s.summary?.counts?.unrecovered_failure_count ?? 0, SNAP_PRIME_2);
    state.h1 = hashSnapNum(state.h1, s.thought_duration_ms ?? 0, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, s.work_duration_ms ?? 0, SNAP_PRIME_2);
    state.h1 = hashSnapNum(state.h1, s.started_at_ms ?? 0, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, s.latest_activity_ms ?? 0, SNAP_PRIME_2);
    if (s.fold_hint !== undefined && s.fold_hint !== null) {
      state.h1 = hashSnapNum(state.h1, s.fold_hint.hidden_count, SNAP_PRIME_1);
      state.h2 = hashSnapNum(state.h2, s.fold_hint.trailing_failure_start ?? -1, SNAP_PRIME_2);
    }
    hashTimelineItemForSnapshot(state, s.item);
    const items = s.items ?? [];
    state.h1 = hashSnapNum(state.h1, items.length, SNAP_PRIME_1);
    for (let j = 0; j < items.length; j++) {
      hashTimelineItemForSnapshot(state, items[j]);
    }
  }
}

function computeStageTurnSnapshotSig(dto: StageTurnDto): string {
  const state: SnapshotHashState = {
    h1: 2166136261 >>> 0,
    h2: 374761393 >>> 0
  };
  state.h1 = hashSnapStr(state.h1, dto.key, SNAP_PRIME_1);
  state.h2 = hashSnapStr(state.h2, dto.key, SNAP_PRIME_2);
  state.h1 = hashSnapNum(state.h1, dto.turn_index, SNAP_PRIME_1);
  state.h1 = hashSnapNum(state.h1, dto.anchor_seq, SNAP_PRIME_1);
  state.h2 = hashSnapNum(state.h2, dto.anchor_seq, SNAP_PRIME_2);
  const boolFlags =
    (dto.is_compaction_command ? 1 : 0) |
    (dto.work_summary_includes_failure ? 2 : 0) |
    (dto.has_error ? 4 : 0) |
    (dto.has_unrecovered_error ? 8 : 0) |
    (dto.has_active_item ? 16 : 0) |
    (dto.has_visible_body === true ? 32 : (dto.has_visible_body === false ? 64 : 0));
  state.h1 = hashSnapNum(state.h1, boolFlags, SNAP_PRIME_1);
  state.h1 = hashSnapStr(state.h1, dto.work_summary_label, SNAP_PRIME_1);
  state.h2 = hashSnapStr(state.h2, dto.work_summary_live_label, SNAP_PRIME_2);
  state.h1 = hashSnapStr(state.h1, dto.work_summary_live_detail ?? '', SNAP_PRIME_1);
  state.h1 = hashSnapNum(state.h1, dto.thought_duration_ms ?? 0, SNAP_PRIME_1);
  state.h1 = hashSnapNum(state.h1, dto.work_duration_ms ?? 0, SNAP_PRIME_1);
  state.h1 = hashSnapNum(state.h1, dto.turn_duration_ms ?? 0, SNAP_PRIME_1);
  state.h2 = hashSnapNum(state.h2, dto.effective_work_duration_ms ?? 0, SNAP_PRIME_2);
  state.h1 = hashSnapNum(state.h1, dto.started_at_ms ?? 0, SNAP_PRIME_1);
  state.h2 = hashSnapNum(state.h2, dto.completed_at_ms ?? 0, SNAP_PRIME_2);
  state.h1 = hashSnapNum(state.h1, dto.latest_activity_ms ?? 0, SNAP_PRIME_1);
  state.h2 = hashSnapNum(state.h2, dto.latest_visible_progress_ms ?? 0, SNAP_PRIME_2);
  state.h1 = hashSnapNum(state.h1, dto.trailing_activity_started_at_ms ?? 0, SNAP_PRIME_1);
  state.h1 = hashSnapNum(state.h1, dto.fork_up_to_seq ?? -1, SNAP_PRIME_1);
  state.h2 = hashSnapStr(state.h2, dto.footer_reply_text ?? '', SNAP_PRIME_2);
  if (dto.fold_hint !== undefined && dto.fold_hint !== null) {
    const fh = dto.fold_hint;
    state.h1 = hashSnapNum(state.h1, fh.threshold, SNAP_PRIME_1);
    state.h1 = hashSnapNum(state.h1, fh.recent_visible, SNAP_PRIME_1);
    state.h1 = hashSnapNum(state.h1, fh.hidden_count, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, fh.is_worked_only_foldable ? 1 : 0, SNAP_PRIME_2);
    state.h2 = hashSnapNum(state.h2, fh.trailing_failure_start ?? -1, SNAP_PRIME_2);
  }
  hashTimelineItemForSnapshot(state, dto.user_prompt);
  hashTimelineItemForSnapshot(state, dto.agent_message);
  hashTimelineItemForSnapshot(state, dto.terminal_reply);
  hashTimelineItemForSnapshot(state, dto.last_assistant_reply);
  state.h1 = hashSnapNum(state.h1, dto.folded_steps.length, SNAP_PRIME_1);
  for (let i = 0; i < dto.folded_steps.length; i++) {
    hashTimelineItemForSnapshot(state, dto.folded_steps[i]);
  }
  state.h1 = hashSnapNum(state.h1, dto.notices.length, SNAP_PRIME_1);
  for (let i = 0; i < dto.notices.length; i++) {
    hashTimelineItemForSnapshot(state, dto.notices[i]);
  }
  const comps = dto.compactions ?? [];
  state.h1 = hashSnapNum(state.h1, comps.length, SNAP_PRIME_1);
  for (let i = 0; i < comps.length; i++) {
    state.h1 = hashSnapNum(state.h1, comps[i].seq, SNAP_PRIME_1);
    state.h2 = hashSnapStr(state.h2, comps[i].label, SNAP_PRIME_2);
  }
  state.h1 = hashSnapNum(state.h1, dto.turn_diffs.length, SNAP_PRIME_1);
  for (let i = 0; i < dto.turn_diffs.length; i++) {
    const td = dto.turn_diffs[i];
    state.h1 = hashSnapStr(state.h1, td.path, SNAP_PRIME_1);
    state.h2 = hashSnapNum(state.h2, td.additions * 31 + td.deletions, SNAP_PRIME_2);
  }
  hashSegmentsForSnapshot(state, dto.live_segments);
  if (dto.display_segments !== undefined && dto.display_segments !== null) {
    state.h2 = hashSnapNum(state.h2, 1, SNAP_PRIME_2);
    hashSegmentsForSnapshot(state, dto.display_segments);
  } else {
    state.h2 = hashSnapNum(state.h2, 0, SNAP_PRIME_2);
  }
  return `${state.h1.toString(36)}_${state.h2.toString(36)}`;
}

function computeTurnRowsCacheFlags(
  isFirst: boolean,
  isTurnActive: boolean,
  isLastTurn: boolean,
  canForkSession: boolean,
  loadingOlderAtTop: boolean
): number {
  return (
    (isFirst ? 1 : 0) |
    (isTurnActive ? 2 : 0) |
    (isLastTurn ? 4 : 0) |
    (canForkSession ? 8 : 0) |
    (isFirst && loadingOlderAtTop ? 16 : 0)
  );
}

interface CachedTurnRowsEntry {
  structureRevision: number;
  settledMetaRevision: number;
  flags: number;
  rows: OrbitStageRow[];
}

function isCachedTurnRowsValid(
  cached: CachedTurnRowsEntry | undefined,
  turn: OrbitStageTurnModel,
  flags: number,
  isTurnActive: boolean
): boolean {
  if (
    cached === undefined ||
    cached.flags !== flags ||
    cached.structureRevision !== turn.structureRevision
  ) {
    return false;
  }
  return isTurnActive || cached.settledMetaRevision === turn.settledMetaRevision;
}

@ObservedV2
export class OrbitStageSession {
  readonly key: string;
  readonly hostId: string;
  readonly agentId: string;
  @Trace public revision: number = 0;
  @Trace public commitRevision: number = 0;
  @Trace public auxRevision: number = 0;
  // Kept intentionally non-`@Trace` raw arrays: `List` consumes `stageRows` strictly through
  // `stageRowsDataSource` (`LazyForEach`), and non-empty presence is tracked by `@Trace hasStageRows`.
  // Making these plain arrays eliminates hundreds of ArkUI V2 `Proxy.[[Set]]` traps and prevents
  // head-prepend splices from invalidating every mounted `ListItem` and parent shell component.
  turns: OrbitStageTurnModel[] = [];
  stageRows: OrbitStageRow[] = [];
  @Trace hasStageRows: boolean = false;
  readonly stageRowsDataSource: OrbitStageRowsDataSource;
  @Trace totalTurnCount: number = 0;
  @Trace windowStartTurnIndex: number = 0;
  @Trace hasOlderTurns: boolean = false;
  @Trace hasOlderRemoteHistory: boolean = false;
  @Trace hasOlderHistory: boolean = false;
  @Trace oldestLoadedSeq: number = 0;
  @Trace latestSeq: number = 0;
  @Trace agent: AgentCardDto | null = null;
  @Trace pendingPermissions: OrbitTimelineItemModel[] = [];
  @Trace pendingQuestions: OrbitTimelineItemModel[] = [];
  @Trace pendingPlanApproval: PendingPlanApprovalDto | null = null;
  @Trace sessionDiffs: DiffFileDto[] = [];
  @Trace insights: SessionInsightsDto | null = null;
  @Trace activeTurnKey: string = '';
  @Trace loadingOlder: boolean = false;
  loadingRemoteOlder: boolean = false;
  lastRowSyncKind: OrbitStageRowSyncKind = 'none';
  lastHeadPrependInsertedRows: number = 0;
  pendingOlderPrevOldestSeq: number = 0;
  pendingOlderPrevFirstKey: string = '';
  loadingOlderStartedAtMs: number = 0;
  sessionDiffsStale: boolean = false;
  generation: number = 0;
  lastAccessOrder: number = 0;

  private turnByKey: Map<string, OrbitStageTurnModel> = new Map<string, OrbitStageTurnModel>();
  private snapshotSigByKey: Map<string, string> = new Map<string, string>();
  private permByKey: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private questionByKey: Map<string, OrbitTimelineItemModel> = new Map<string, OrbitTimelineItemModel>();
  private cachedTurnRows: Map<string, CachedTurnRowsEntry> = new Map<string, CachedTurnRowsEntry>();
  private lastActiveTurnKey: string = '';
  private lastActiveTurnIndex: number = -1;
  private prefixRowCounts: number[] = [];
  private prefixRowCountsValid: boolean = false;
  private prefixRowCountsActiveKey: string = '';
  private prefixRowCountsLoadingTop: boolean = false;
  private prefixRowCountsCanFork: boolean = true;

  constructor(hostId: string, agentId: string) {
    this.hostId = hostId;
    this.agentId = agentId;
    this.key = stageSessionKey(hostId, agentId);
    this.stageRowsDataSource = new OrbitStageRowsDataSource(this.stageRows);
  }

  public getTurnByKey(turnKey: string): OrbitStageTurnModel | undefined {
    return this.turnByKey.get(turnKey);
  }

  public findTurnIndexByKey(turnKey: string): number {
    if (turnKey.length === 0 || this.turns.length === 0) {
      return -1;
    }
    const lastIdx = this.turns.length - 1;
    if (this.turns[lastIdx].turnKey === turnKey) {
      return lastIdx;
    }
    const model = this.turnByKey.get(turnKey);
    if (
      model !== undefined &&
      model.plainTurnIndex >= 0 &&
      model.plainTurnIndex < this.turns.length &&
      this.turns[model.plainTurnIndex] === model
    ) {
      return model.plainTurnIndex;
    }
    for (let i = lastIdx - 1; i >= 0; i--) {
      if (this.turns[i].turnKey === turnKey) {
        return i;
      }
    }
    return -1;
  }

  /**
   * O(1) in-place update for Turn 0's top margin and cache flags when `hasOlderHistory` flips
   * (`true <-> false`), avoiding an O(N) `rebuildStageRows` scan across all loaded turns.
   */
  public syncHeadTopMarginForOlderFlag(canForkSession: boolean = true): boolean {
    if (this.turns.length === 0 || this.stageRows.length === 0) {
      return false;
    }
    const firstTurn = this.turns[0];
    const cached = this.cachedTurnRows.get(firstTurn.turnKey);
    if (cached === undefined || cached.rows.length === 0) {
      return false;
    }
    const nextTopGap = this.hasOlderHistory ? 0 : OrbitTokens.SPACE_SM;
    if (cached.rows[0].topMarginVp !== nextTopGap) {
      cached.rows[0].topMarginVp = nextTopGap;
    }
    const isTurnActive = this.activeTurnKey.length > 0 && firstTurn.turnKey === this.activeTurnKey;
    const isLastTurn = this.turns.length === 1;
    cached.flags = computeTurnRowsCacheFlags(
      true,
      isTurnActive,
      isLastTurn,
      canForkSession,
      this.hasOlderHistory
    );
    if (this.prefixRowCountsValid) {
      this.prefixRowCountsLoadingTop = this.hasOlderHistory;
    }
    return true;
  }

  public registerTurn(turn: OrbitStageTurnModel): void {
    this.turnByKey.set(turn.turnKey, turn);
  }

  /**
   * Re-keys an existing `OrbitStageTurnModel` in place when a partial `turn-init-*` boundary turn
   * absorbs its prepended opener during remote older-history pagination, preserving all pooled
   * item/block/segment/row identities and user disclosure states with zero mounted-row churn.
   */
  public rekeyTurnForBoundaryMerge(oldKey: string, nextKey: string): OrbitStageTurnModel | undefined {
    if (oldKey.length === 0 || nextKey.length === 0 || oldKey === nextKey) {
      return this.turnByKey.get(nextKey);
    }
    const existing = this.turnByKey.get(oldKey);
    if (existing === undefined || this.turnByKey.has(nextKey)) {
      return undefined;
    }
    this.turnByKey.delete(oldKey);
    existing.rekeyForBoundaryMerge(nextKey);
    this.turnByKey.set(nextKey, existing);
    const cachedRows = this.cachedTurnRows.get(oldKey);
    if (cachedRows !== undefined) {
      this.cachedTurnRows.delete(oldKey);
      this.cachedTurnRows.set(nextKey, cachedRows);
    }
    this.snapshotSigByKey.delete(oldKey);
    this.snapshotSigByKey.delete(nextKey);
    if (this.lastActiveTurnKey === oldKey) {
      this.lastActiveTurnKey = nextKey;
    }
    if (this.activeTurnKey === oldKey) {
      this.activeTurnKey = nextKey;
    }
    return existing;
  }

  public invalidateSnapshotSig(turnKey: string): void {
    if (this.snapshotSigByKey.size > 0) {
      this.snapshotSigByKey.delete(turnKey);
    }
  }

  public invalidatePrefixRowCounts(): void {
    this.prefixRowCountsValid = false;
    if (this.prefixRowCounts.length > 0) {
      this.prefixRowCounts.length = 0;
    }
  }

  /**
   * O(1) active-turn flag sync touching ONLY the previously active turn and the newly/currently
   * active turn (instead of scanning `0..turns.length-1` on every streaming delta).
   * Callers that patch/create inactive turns with `syncFlags = false` must call
   * `model.syncActiveTurnFlags(false)` directly on those mutated turns.
   */
  public syncActiveTurnFlagsIncremental(): void {
    const turnCount = this.turns.length;
    const prevKey = this.lastActiveTurnKey;
    const nextKey = this.activeTurnKey;

    if (prevKey.length > 0 && prevKey !== nextKey) {
      let prevTurn: OrbitStageTurnModel | undefined = undefined;
      if (
        this.lastActiveTurnIndex >= 0 &&
        this.lastActiveTurnIndex < turnCount &&
        this.turns[this.lastActiveTurnIndex].turnKey === prevKey
      ) {
        prevTurn = this.turns[this.lastActiveTurnIndex];
      } else {
        prevTurn = this.turnByKey.get(prevKey);
      }
      if (prevTurn !== undefined) {
        prevTurn.syncActiveTurnFlags(false);
      }
    }

    if (nextKey.length === 0 || turnCount === 0) {
      this.lastActiveTurnKey = '';
      this.lastActiveTurnIndex = -1;
      return;
    }

    let nextIdx = -1;
    let nextTurn: OrbitStageTurnModel | undefined = undefined;
    const lastIdx = turnCount - 1;
    if (this.turns[lastIdx].turnKey === nextKey) {
      nextIdx = lastIdx;
      nextTurn = this.turns[lastIdx];
    } else if (
      this.lastActiveTurnIndex >= 0 &&
      this.lastActiveTurnIndex < turnCount &&
      this.turns[this.lastActiveTurnIndex].turnKey === nextKey
    ) {
      nextIdx = this.lastActiveTurnIndex;
      nextTurn = this.turns[nextIdx];
    } else {
      const lookedUp = this.turnByKey.get(nextKey);
      if (lookedUp !== undefined) {
        nextTurn = lookedUp;
        if (
          lookedUp.plainTurnIndex >= 0 &&
          lookedUp.plainTurnIndex < turnCount &&
          this.turns[lookedUp.plainTurnIndex] === lookedUp
        ) {
          nextIdx = lookedUp.plainTurnIndex;
        }
      }
    }
    if (nextTurn !== undefined) {
      nextTurn.syncActiveTurnFlags(true);
    }
    this.lastActiveTurnKey = nextKey;
    this.lastActiveTurnIndex = nextIdx;
  }

  private syncHasStageRowsFlag(): void {
    const next = this.stageRows.length > 0;
    if (this.hasStageRows !== next) {
      this.hasStageRows = next;
    }
  }

  public clearTurnsAndIndex(): void {
    if (this.turns.length > 0) {
      this.turns.splice(0, this.turns.length);
    }
    if (this.stageRows.length > 0) {
      const prevLen = this.stageRows.length;
      this.stageRows.splice(0, prevLen);
      this.stageRowsDataSource.notifyDelete(0, prevLen);
    }
    this.syncHasStageRowsFlag();
    this.turnByKey.clear();
    this.snapshotSigByKey.clear();
    this.cachedTurnRows.clear();
    this.lastActiveTurnKey = '';
    this.lastActiveTurnIndex = -1;
    this.lastRowSyncKind = 'none';
    this.lastHeadPrependInsertedRows = 0;
    this.invalidatePrefixRowCounts();
  }

  /**
   * Projects `turns` into flattened `stageRows` with O(1) per-turn caching (`structureRevision`
   * during active streaming, plus `settledMetaRevision` when settled) so 40Hz text deltas to the
   * tail turn skip re-projection completely, and reconciles `stageRows` in-place to preserve
   * `Repeat.virtualScroll` / `LazyForEach` item identity.
   */
  public rebuildStageRows(canForkSession: boolean = true): void {
    const turnCount = this.turns.length;
    if (turnCount === 0) {
      if (this.stageRows.length > 0) {
        const prevLen = this.stageRows.length;
        this.stageRows.splice(0, prevLen);
        this.stageRowsDataSource.notifyDelete(0, prevLen);
      }
      this.syncHasStageRowsFlag();
      this.cachedTurnRows.clear();
      this.invalidatePrefixRowCounts();
      return;
    }

    const activeKey = this.activeTurnKey;
    const loadingTop = this.hasOlderHistory;
    const flat: OrbitStageRow[] = [];
    const updatedEntries: CachedTurnRowsEntry[] = [];
    const updatedOffsets: number[] = [];
    const nextPrefix: number[] = [];
    nextPrefix.push(0);

    for (let i = 0; i < turnCount; i++) {
      const turn = this.turns[i];
      turn.plainTurnIndex = i;
      const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
      const isLastTurn = i === turnCount - 1;
      const flags = computeTurnRowsCacheFlags(
        i === 0,
        isTurnActive,
        isLastTurn,
        canForkSession,
        loadingTop
      );
      const cached = this.cachedTurnRows.get(turn.turnKey);
      let rows: OrbitStageRow[];
      const offset = flat.length;
      if (isCachedTurnRowsValid(cached, turn, flags, isTurnActive)) {
        rows = (cached as CachedTurnRowsEntry).rows;
      } else {
        rows = projectTurnToStageRows(turn, {
          turnListIndex: i,
          isTurnActive: isTurnActive,
          isLastTurn: isLastTurn,
          canForkSession: canForkSession,
          loadingOlderAtTop: loadingTop
        });
        const entry: CachedTurnRowsEntry = {
          structureRevision: turn.structureRevision,
          settledMetaRevision: turn.settledMetaRevision,
          flags: flags,
          rows: rows
        };
        this.cachedTurnRows.set(turn.turnKey, entry);
        updatedEntries.push(entry);
        updatedOffsets.push(offset);
      }
      for (let r = 0; r < rows.length; r++) {
        flat.push(rows[r]);
      }
      nextPrefix.push(flat.length);
    }

    this.pruneCachedTurnRowsIfNeeded();

    const disambiguatedCount = ensureStageRowListUniqueKeys(flat);
    reconcileStageRowsInPlace(this.stageRows, flat, this.stageRowsDataSource);
    if (disambiguatedCount > 0) {
      this.syncAllCachedTurnRowsFromFlat(flat, nextPrefix);
    } else {
      this.remapCachedEntriesToLiveRows(updatedEntries, updatedOffsets, flat);
    }
    this.prefixRowCounts = nextPrefix;
    this.prefixRowCountsValid = true;
    this.prefixRowCountsActiveKey = activeKey;
    this.prefixRowCountsLoadingTop = loadingTop;
    this.prefixRowCountsCanFork = canForkSession;
    this.lastRowSyncKind = 'full_rebuild';
    this.lastHeadPrependInsertedRows = 0;
    this.syncHasStageRowsFlag();
  }

  private syncAllCachedTurnRowsFromFlat(flat: OrbitStageRow[], prefixCounts: number[]): void {
    const turnCount = this.turns.length;
    for (let i = 0; i < turnCount && i + 1 < prefixCounts.length; i++) {
      const entry = this.cachedTurnRows.get(this.turns[i].turnKey);
      if (entry === undefined) {
        continue;
      }
      const start = prefixCounts[i];
      const end = prefixCounts[i + 1];
      const rows = entry.rows;
      for (let r = 0; r < rows.length && start + r < end; r++) {
        const liveRow = flat[start + r];
        if (rows[r] !== liveRow) {
          rows[r] = liveRow;
        }
      }
    }
  }

  /**
   * O(1) prefix-lookup / O(tailRows) fast path for tail-only streaming deltas when
   * `activeTurnKey` and `hasOlderHistory` are unchanged. Pure in-place text/span deltas whose
   * `structureRevision` did not change skip both `projectTurnToStageRows` and suffix reconciliation.
   */
  public applyIncrementalTailRows(
    fromTurnIndex: number,
    canForkSession: boolean = true,
    preserveHeadSyncKind: boolean = false
  ): void {
    const turnCount = this.turns.length;
    if (
      turnCount === 0 ||
      fromTurnIndex <= 0 ||
      fromTurnIndex >= turnCount ||
      this.stageRows.length === 0
    ) {
      this.rebuildStageRows(canForkSession);
      return;
    }

    const activeKey = this.activeTurnKey;
    const loadingTop = this.hasOlderHistory;
    let tailRowOffset = 0;
    const canUseCachedPrefix =
      this.prefixRowCountsValid &&
      this.prefixRowCountsActiveKey === activeKey &&
      this.prefixRowCountsLoadingTop === loadingTop &&
      this.prefixRowCountsCanFork === canForkSession &&
      fromTurnIndex < this.prefixRowCounts.length;

    if (canUseCachedPrefix) {
      tailRowOffset = this.prefixRowCounts[fromTurnIndex];
    } else {
      const rebuiltPrefix: number[] = [];
      rebuiltPrefix.push(0);
      for (let i = 0; i < fromTurnIndex; i++) {
        const turn = this.turns[i];
        const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
        const prefixEntry = this.cachedTurnRows.get(turn.turnKey);
        const expectedFlags = computeTurnRowsCacheFlags(
          i === 0,
          isTurnActive,
          false,
          canForkSession,
          loadingTop
        );
        if (!isCachedTurnRowsValid(prefixEntry, turn, expectedFlags, isTurnActive)) {
          this.rebuildStageRows(canForkSession);
          return;
        }
        tailRowOffset += (prefixEntry as CachedTurnRowsEntry).rows.length;
        rebuiltPrefix.push(tailRowOffset);
      }
      this.prefixRowCounts = rebuiltPrefix;
      this.prefixRowCountsValid = true;
      this.prefixRowCountsActiveKey = activeKey;
      this.prefixRowCountsLoadingTop = loadingTop;
      this.prefixRowCountsCanFork = canForkSession;
    }

    if (tailRowOffset > this.stageRows.length) {
      this.rebuildStageRows(canForkSession);
      return;
    }

    // Fast O(tailTurns) check: if every tail turn's cached rows are still structurally valid
    // AND already sit in exact position in `stageRows`, skip allocating `tailFlat` entirely.
    let allTailHitAndAligned = true;
    let checkCursor = tailRowOffset;
    for (let i = fromTurnIndex; i < turnCount; i++) {
      const turn = this.turns[i];
      turn.plainTurnIndex = i;
      const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
      const isLastTurn = i === turnCount - 1;
      const flags = computeTurnRowsCacheFlags(
        false,
        isTurnActive,
        isLastTurn,
        canForkSession,
        loadingTop
      );
      const cached = this.cachedTurnRows.get(turn.turnKey);
      if (!isCachedTurnRowsValid(cached, turn, flags, isTurnActive)) {
        allTailHitAndAligned = false;
        break;
      }
      const rows = (cached as CachedTurnRowsEntry).rows;
      const rowCount = rows.length;
      if (
        checkCursor + rowCount > this.stageRows.length ||
        (rowCount > 0 &&
          (this.stageRows[checkCursor] !== rows[0] ||
            this.stageRows[checkCursor + rowCount - 1] !== rows[rowCount - 1]))
      ) {
        allTailHitAndAligned = false;
        break;
      }
      checkCursor += rowCount;
    }
    if (allTailHitAndAligned && checkCursor === this.stageRows.length) {
      let running = tailRowOffset;
      this.prefixRowCounts.length = fromTurnIndex + 1;
      this.prefixRowCounts[fromTurnIndex] = tailRowOffset;
      for (let i = fromTurnIndex; i < turnCount; i++) {
        const entry = this.cachedTurnRows.get(this.turns[i].turnKey) as CachedTurnRowsEntry;
        running += entry.rows.length;
        this.prefixRowCounts.push(running);
      }
      this.pruneCachedTurnRowsIfNeeded();
      return;
    }

    const tailFlat: OrbitStageRow[] = [];
    const updatedEntries: CachedTurnRowsEntry[] = [];
    const updatedOffsets: number[] = [];
    this.prefixRowCounts.length = fromTurnIndex + 1;
    this.prefixRowCounts[fromTurnIndex] = tailRowOffset;
    for (let i = fromTurnIndex; i < turnCount; i++) {
      const turn = this.turns[i];
      turn.plainTurnIndex = i;
      const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
      const isLastTurn = i === turnCount - 1;
      const flags = computeTurnRowsCacheFlags(
        false,
        isTurnActive,
        isLastTurn,
        canForkSession,
        loadingTop
      );
      const cached = this.cachedTurnRows.get(turn.turnKey);
      let rows: OrbitStageRow[];
      const offset = tailFlat.length;
      if (isCachedTurnRowsValid(cached, turn, flags, isTurnActive)) {
        rows = (cached as CachedTurnRowsEntry).rows;
      } else {
        rows = projectTurnToStageRows(turn, {
          turnListIndex: i,
          isTurnActive: isTurnActive,
          isLastTurn: isLastTurn,
          canForkSession: canForkSession,
          loadingOlderAtTop: loadingTop
        });
        const entry: CachedTurnRowsEntry = {
          structureRevision: turn.structureRevision,
          settledMetaRevision: turn.settledMetaRevision,
          flags: flags,
          rows: rows
        };
        this.cachedTurnRows.set(turn.turnKey, entry);
        updatedEntries.push(entry);
        updatedOffsets.push(offset);
      }
      for (let r = 0; r < rows.length; r++) {
        tailFlat.push(rows[r]);
      }
      this.prefixRowCounts.push(tailRowOffset + tailFlat.length);
    }

    this.pruneCachedTurnRowsIfNeeded();

    if (tailFlat.length > 0 && tailRowOffset > 0) {
      const prefixKeys: Set<string> = new Set<string>();
      for (let i = 0; i < tailRowOffset; i++) {
        const r = this.stageRows[i];
        prefixKeys.add(`${r.rowKey}#${r.kind}`);
      }
      ensureStageRowListUniqueKeys(tailFlat, prefixKeys);
    } else if (tailFlat.length > 0) {
      ensureStageRowListUniqueKeys(tailFlat);
    }

    reconcileStageRowsSuffixInPlace(
      this.stageRows,
      tailRowOffset,
      tailFlat,
      this.stageRowsDataSource
    );
    this.remapCachedEntriesToLiveRows(updatedEntries, updatedOffsets, tailFlat);
    if (!preserveHeadSyncKind) {
      this.lastRowSyncKind = 'tail_only';
      this.lastHeadPrependInsertedRows = 0;
    }
    this.syncHasStageRowsFlag();
  }

  private pruneCachedTurnRowsIfNeeded(): void {
    if (this.cachedTurnRows.size <= this.turns.length) {
      return;
    }
    const liveKeys: Set<string> = new Set<string>();
    for (let i = 0; i < this.turns.length; i++) {
      liveKeys.add(this.turns[i].turnKey);
    }
    if (this.cachedTurnRows.size <= liveKeys.size) {
      return;
    }
    const stale: string[] = [];
    this.cachedTurnRows.forEach((_v: CachedTurnRowsEntry, k: string): void => {
      if (!liveKeys.has(k)) {
        stale.push(k);
      }
    });
    for (let i = 0; i < stale.length; i++) {
      this.cachedTurnRows.delete(stale[i]);
    }
  }

  private remapCachedEntriesToLiveRows(
    updatedEntries: CachedTurnRowsEntry[],
    updatedOffsets: number[],
    reconciledFlat: OrbitStageRow[]
  ): void {
    for (let u = 0; u < updatedEntries.length; u++) {
      const entryRows = updatedEntries[u].rows;
      const baseOffset = updatedOffsets[u];
      for (let r = 0; r < entryRows.length; r++) {
        const liveRow = reconciledFlat[baseOffset + r];
        if (entryRows[r] !== liveRow) {
          entryRows[r] = liveRow;
        }
      }
    }
  }

  /**
   * O(page_size) incremental head-prepend row update: projects ONLY the newly prepended turns
   * (plus the 1 former-first turn's top margin shift when `replacedOldHeadCount === 0`) and applies
   * a single atomic `stageRows.splice(0, oldHeadRowCount, ...newHeadRows)` so ArkUI `List`
   * `.maintainVisibleContentPosition(true)` holds the viewport steady in the same frame.
   */
  public applyIncrementalHeadPrependRows(
    prependedTurnCount: number,
    replacedOldHeadTurnKeys: string[],
    canForkSession: boolean = true
  ): void {
    const turnCount = this.turns.length;
    if (turnCount === 0 || prependedTurnCount <= 0 || this.stageRows.length === 0) {
      this.rebuildStageRows(canForkSession);
      return;
    }

    let oldHeadRowCount = 0;
    for (let i = 0; i < replacedOldHeadTurnKeys.length; i++) {
      const prevEntry = this.cachedTurnRows.get(replacedOldHeadTurnKeys[i]);
      if (prevEntry === undefined) {
        this.rebuildStageRows(canForkSession);
        return;
      }
      oldHeadRowCount += prevEntry.rows.length;
    }
    if (oldHeadRowCount > this.stageRows.length) {
      this.rebuildStageRows(canForkSession);
      return;
    }

    const activeKey = this.activeTurnKey;
    const loadingTop = this.hasOlderHistory;
    const newHeadRows: OrbitStageRow[] = [];

    // Keep non-reactive `plainTurnIndex` accurate across all turns (zero UI invalidation).
    for (let i = 0; i < turnCount; i++) {
      this.turns[i].plainTurnIndex = i;
    }

    for (let i = 0; i < prependedTurnCount; i++) {
      const turn = this.turns[i];
      const isTurnActive = activeKey.length > 0 && turn.turnKey === activeKey;
      const isLastTurn = i === turnCount - 1;
      const flags = computeTurnRowsCacheFlags(
        i === 0,
        isTurnActive,
        isLastTurn,
        canForkSession,
        loadingTop
      );
      const rows = projectTurnToStageRows(turn, {
        turnListIndex: i,
        isTurnActive: isTurnActive,
        isLastTurn: isLastTurn,
        canForkSession: canForkSession,
        loadingOlderAtTop: loadingTop
      });
      this.cachedTurnRows.set(turn.turnKey, {
        structureRevision: turn.structureRevision,
        settledMetaRevision: turn.settledMetaRevision,
        flags: flags,
        rows: rows
      });
      for (let r = 0; r < rows.length; r++) {
        newHeadRows.push(rows[r]);
      }
    }

    // If `replacedOldHeadTurnKeys` was empty (pure prepend), the former index-0 turn is now at
    // index `prependedTurnCount > 0`. Update its first row's `topMarginVp` to `SPACE_SECTION`
    // in place (live instance aliased by `cachedTurnRows`) and refresh its cache flags.
    if (replacedOldHeadTurnKeys.length === 0 && prependedTurnCount < turnCount) {
      const formerFirst = this.turns[prependedTurnCount];
      const prevCached = this.cachedTurnRows.get(formerFirst.turnKey);
      if (prevCached !== undefined && prevCached.rows.length > 0) {
        if (prevCached.rows[0].topMarginVp !== OrbitTokens.SPACE_SECTION) {
          prevCached.rows[0].topMarginVp = OrbitTokens.SPACE_SECTION;
        }
        const isTurnActive = activeKey.length > 0 && formerFirst.turnKey === activeKey;
        const isLastTurn = prependedTurnCount === turnCount - 1;
        prevCached.structureRevision = formerFirst.structureRevision;
        prevCached.settledMetaRevision = formerFirst.settledMetaRevision;
        prevCached.flags = computeTurnRowsCacheFlags(
          false,
          isTurnActive,
          isLastTurn,
          canForkSession,
          false
        );
      }
    }

    // Remove stale cache entries for replaced head turn keys that no longer exist in `turns`.
    for (let i = 0; i < replacedOldHeadTurnKeys.length; i++) {
      const oldKey = replacedOldHeadTurnKeys[i];
      if (this.turnByKey.get(oldKey) === undefined) {
        this.cachedTurnRows.delete(oldKey);
      }
    }

    // Guarantee global unique `${rowKey}#${kind}` across the newly prepended head and the
    // preserved suffix `[oldHeadRowCount..stageRows.length)` so ArkUI `LazyForEach` never hits
    // `Use repeat key` recycling corruption.
    const preservedSuffixKeys: Set<string> = new Set<string>();
    for (let i = oldHeadRowCount; i < this.stageRows.length; i++) {
      const r = this.stageRows[i];
      preservedSuffixKeys.add(`${r.rowKey}#${r.kind}`);
    }
    const disambiguatedHead = ensureStageRowListUniqueKeys(newHeadRows, preservedSuffixKeys);
    if (disambiguatedHead > 0) {
      let rowOffset = 0;
      for (let i = 0; i < prependedTurnCount; i++) {
        const entry = this.cachedTurnRows.get(this.turns[i].turnKey);
        if (entry !== undefined) {
          const entryRows = entry.rows;
          for (let r = 0; r < entryRows.length && rowOffset + r < newHeadRows.length; r++) {
            const nextRow = newHeadRows[rowOffset + r];
            if (entryRows[r] !== nextRow) {
              entryRows[r] = nextRow;
            }
          }
          rowOffset += entryRows.length;
        }
      }
    }

    // Preserve existing boundary row object identity via common-suffix matching so ArkUI `List`
    // `.maintainVisibleContentPosition(true)` receives a PURE head insertion (`deleteCount === 0`)
    // instead of deleting & re-inserting the visible boundary turn's rows.
    let suffixMatched = 0;
    while (
      suffixMatched < oldHeadRowCount &&
      suffixMatched < newHeadRows.length &&
      this.stageRows[oldHeadRowCount - 1 - suffixMatched].rowKey ===
        newHeadRows[newHeadRows.length - 1 - suffixMatched].rowKey &&
      this.stageRows[oldHeadRowCount - 1 - suffixMatched].kind ===
        newHeadRows[newHeadRows.length - 1 - suffixMatched].kind
    ) {
      suffixMatched += 1;
    }

    if (suffixMatched > 0) {
      const suffixStart = newHeadRows.length - suffixMatched;
      for (let k = 0; k < suffixMatched; k++) {
        const existingRow = this.stageRows[oldHeadRowCount - 1 - k];
        const nextIdx = newHeadRows.length - 1 - k;
        const nextRow = newHeadRows[nextIdx];
        if (existingRow !== nextRow) {
          existingRow.syncFrom(nextRow);
          newHeadRows[nextIdx] = existingRow;
        }
      }
      // Keep `cachedTurnRows` pointing to the exact reused `OrbitStageRow` instances by offset.
      let rowOffset = 0;
      for (let i = 0; i < prependedTurnCount; i++) {
        const entry = this.cachedTurnRows.get(this.turns[i].turnKey);
        if (entry !== undefined) {
          const entryRows = entry.rows;
          const entryEnd = rowOffset + entryRows.length;
          if (entryEnd > suffixStart) {
            const rStart = suffixStart > rowOffset ? (suffixStart - rowOffset) : 0;
            for (let r = rStart; r < entryRows.length; r++) {
              const liveRow = newHeadRows[rowOffset + r];
              if (entryRows[r] !== liveRow) {
                entryRows[r] = liveRow;
              }
            }
          }
          rowOffset = entryEnd;
        }
      }
    }

    const deleteCount = oldHeadRowCount - suffixMatched;
    const insertCount = newHeadRows.length - suffixMatched;
    // Emit `DELETE` and `ADD` in strict length-consistent steps so ArkUI `onDatasetChange`
    // never drops a second operation at index 0 and `List.maintainVisibleContentPosition(true)`
    // holds visible rows in the exact same frame with zero scroll interruption.
    if (deleteCount > 0) {
      this.stageRows.splice(0, deleteCount);
      this.stageRowsDataSource.notifyDelete(0, deleteCount);
    }
    if (insertCount > 0) {
      const insertRows: OrbitStageRow[] =
        insertCount === newHeadRows.length ? newHeadRows : newHeadRows.slice(0, insertCount);
      spliceInsertStageRows(this.stageRows, 0, insertRows);
      this.stageRowsDataSource.notifyAdd(0, insertCount);
    }
    if (deleteCount === 0 && insertCount > 0) {
      this.lastRowSyncKind = 'pure_head_prepend';
      this.lastHeadPrependInsertedRows = insertCount;
    } else if (deleteCount > 0 || insertCount > 0) {
      this.lastRowSyncKind = 'head_replace_prepend';
      this.lastHeadPrependInsertedRows = insertCount - deleteCount;
    } else {
      this.lastRowSyncKind = 'none';
      this.lastHeadPrependInsertedRows = 0;
    }
    this.invalidatePrefixRowCounts();
    this.syncHasStageRowsFlag();
  }

  public updateActiveTurnKeyFromAgent(
    nextActiveTurnKey: string,
    canForkSession: boolean = true
  ): void {
    if (this.activeTurnKey === nextActiveTurnKey) {
      return;
    }
    const prevKey = this.activeTurnKey;
    const prevIdx = this.findTurnIndexByKey(prevKey);
    const nextIdx = this.findTurnIndexByKey(nextActiveTurnKey);
    this.activeTurnKey = nextActiveTurnKey;
    this.syncActiveTurnFlagsIncremental();
    let minAffectedIdx = -1;
    if (prevIdx >= 0) {
      minAffectedIdx = prevIdx;
    }
    if (nextIdx >= 0 && (minAffectedIdx < 0 || nextIdx < minAffectedIdx)) {
      minAffectedIdx = nextIdx;
    }
    if (minAffectedIdx > 0 && this.stageRows.length > 0 && this.turns.length > 0) {
      this.applyIncrementalTailRows(minAffectedIdx, canForkSession);
    } else {
      this.rebuildStageRows(canForkSession);
    }
    this.commitRevision += 1;
  }

  /**
   * Projects a full `StageTurnDto[]` snapshot (e.g. from `provider_subagent_turns_json`) into this
   * session's incremental `@ObservedV2` turns & flattened `stageRows` while preserving existing
   * `OrbitStageTurnModel` instances and user step-disclosure state across live updates.
   */
  public applyTurnsSnapshot(
    turnDtos: StageTurnDto[],
    isRunning: boolean,
    canForkSession: boolean = false
  ): void {
    const prevTurnCount = this.turns.length;
    const prevActiveKey = this.activeTurnKey;
    const nextModels: OrbitStageTurnModel[] = [];
    const mutatedModels: OrbitStageTurnModel[] = [];
    let listChanged = prevTurnCount !== turnDtos.length;

    for (let i = 0; i < turnDtos.length; i++) {
      const dto = turnDtos[i];
      const nextSig = computeStageTurnSnapshotSig(dto);
      let model = this.turnByKey.get(dto.key);
      if (model !== undefined) {
        const prevSig = this.snapshotSigByKey.get(dto.key);
        if (prevSig !== nextSig) {
          model.patchFromDto(dto, false);
          this.snapshotSigByKey.set(dto.key, nextSig);
          mutatedModels.push(model);
        } else if (model.plainTurnIndex !== i) {
          model.plainTurnIndex = i;
        }
      } else {
        model = new OrbitStageTurnModel(dto, false);
        this.turnByKey.set(model.turnKey, model);
        this.snapshotSigByKey.set(model.turnKey, nextSig);
        mutatedModels.push(model);
      }
      if (!listChanged && this.turns[i] !== model) {
        listChanged = true;
      }
      nextModels.push(model);
    }

    if (listChanged) {
      let added: OrbitStageTurnModel[] | null = null;
      for (let i = 0; i < nextModels.length; i++) {
        const model = nextModels[i];
        if (i < prevTurnCount) {
          if (this.turns[i] !== model) {
            this.turns[i] = model;
          }
        } else {
          if (added === null) {
            added = [];
          }
          added.push(model);
        }
      }
      if (added !== null) {
        pushTurnsChunked(this.turns, added);
      } else if (prevTurnCount > nextModels.length) {
        this.turns.splice(nextModels.length, prevTurnCount - nextModels.length);
      }
      this.invalidatePrefixRowCounts();
    }
    this.pruneTurnIndexToCurrentTurns();

    const lastTurn = this.turns.length > 0 ? this.turns[this.turns.length - 1] : null;
    this.activeTurnKey = isRunning && lastTurn !== null ? lastTurn.turnKey : '';
    for (let i = 0; i < mutatedModels.length; i++) {
      const m = mutatedModels[i];
      m.syncActiveTurnFlags(this.activeTurnKey.length > 0 && m.turnKey === this.activeTurnKey);
    }
    this.syncActiveTurnFlagsIncremental();

    this.totalTurnCount = this.turns.length;
    this.windowStartTurnIndex = 0;
    this.hasOlderTurns = false;
    this.hasOlderRemoteHistory = false;
    this.hasOlderHistory = false;
    this.latestSeq = lastTurn !== null ? lastTurn.anchorSeq : 0;

    const activeKeyChanged = prevActiveKey !== this.activeTurnKey;
    const needsRowSync =
      listChanged ||
      mutatedModels.length > 0 ||
      activeKeyChanged ||
      (this.turns.length > 0 && this.stageRows.length === 0) ||
      (this.turns.length === 0 && this.stageRows.length > 0);
    if (needsRowSync) {
      this.rebuildStageRows(canForkSession);
      this.commitRevision += 1;
    }
  }

  public pruneTurnIndexToCurrentTurns(): void {
    if (this.turns.length === 0) {
      if (this.turnByKey.size > 0) {
        this.turnByKey.clear();
      }
      if (this.snapshotSigByKey.size > 0) {
        this.snapshotSigByKey.clear();
      }
      return;
    }
    if (this.turnByKey.size <= this.turns.length && this.snapshotSigByKey.size <= this.turns.length) {
      return;
    }
    const liveKeys: Set<string> = new Set<string>();
    for (let i = 0; i < this.turns.length; i++) {
      liveKeys.add(this.turns[i].turnKey);
    }
    if (this.turnByKey.size > liveKeys.size) {
      const staleKeys: string[] = [];
      this.turnByKey.forEach((_val: OrbitStageTurnModel, k: string): void => {
        if (!liveKeys.has(k)) {
          staleKeys.push(k);
        }
      });
      for (let i = 0; i < staleKeys.length; i++) {
        this.turnByKey.delete(staleKeys[i]);
      }
    }
    if (this.snapshotSigByKey.size > liveKeys.size) {
      const staleSigKeys: string[] = [];
      this.snapshotSigByKey.forEach((_sig: string, k: string): void => {
        if (!liveKeys.has(k)) {
          staleSigKeys.push(k);
        }
      });
      for (let i = 0; i < staleSigKeys.length; i++) {
        this.snapshotSigByKey.delete(staleSigKeys[i]);
      }
    }
  }

  public applyPendingPermissions(dtos: TimelineItemDto[]): void {
    const planApprovalReqId = this.pendingPlanApproval !== null
      ? this.pendingPlanApproval.request_id
      : '';
    const filtered: TimelineItemDto[] = [];
    for (let i = 0; i < dtos.length; i++) {
      const dto = dtos[i];
      if (
        (dto.plan_approval !== undefined && dto.plan_approval !== null) ||
        dto.item_type === 'plan_approval' ||
        (dto.detail !== undefined && dto.detail !== null && dto.detail.kind === 'plan_approval')
      ) {
        continue;
      }
      if (planApprovalReqId.length > 0 && (dto.request_id ?? '') === planApprovalReqId) {
        continue;
      }
      filtered.push(dto);
    }
    if (filtered.length === 0) {
      if (this.permByKey.size > 0) {
        this.permByKey.clear();
      }
      if (this.pendingPermissions.length > 0) {
        this.pendingPermissions = [];
      }
      return;
    }
    const nextList: OrbitTimelineItemModel[] = [];
    let sameList = filtered.length === this.pendingPermissions.length;
    for (let i = 0; i < filtered.length; i++) {
      const dto = filtered[i];
      const key = deriveTimelineItemKey(dto);
      let model = this.permByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(dto);
      } else {
        model = new OrbitTimelineItemModel(dto);
        this.permByKey.set(key, model);
      }
      if (sameList && this.pendingPermissions[i] !== model) {
        sameList = false;
      }
      nextList.push(model);
    }
    if (this.permByKey.size > filtered.length || !sameList) {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < nextList.length; i++) {
        nextKeys.add(nextList[i].itemKey);
      }
      if (this.permByKey.size > nextKeys.size) {
        const stale: string[] = [];
        this.permByKey.forEach((_v: OrbitTimelineItemModel, k: string): void => {
          if (!nextKeys.has(k)) {
            stale.push(k);
          }
        });
        for (let i = 0; i < stale.length; i++) {
          this.permByKey.delete(stale[i]);
        }
      }
    }
    if (!sameList) {
      this.pendingPermissions = nextList;
    }
  }

  public applyPendingQuestions(dtos: TimelineItemDto[]): void {
    if (dtos.length === 0) {
      if (this.questionByKey.size > 0) {
        this.questionByKey.clear();
      }
      if (this.pendingQuestions.length > 0) {
        this.pendingQuestions = [];
      }
      return;
    }
    const nextList: OrbitTimelineItemModel[] = [];
    let sameList = dtos.length === this.pendingQuestions.length;
    for (let i = 0; i < dtos.length; i++) {
      const dto = dtos[i];
      const key = deriveTimelineItemKey(dto);
      let model = this.questionByKey.get(key);
      if (model !== undefined) {
        model.patchFromDto(dto);
      } else {
        model = new OrbitTimelineItemModel(dto);
        this.questionByKey.set(key, model);
      }
      if (sameList && this.pendingQuestions[i] !== model) {
        sameList = false;
      }
      nextList.push(model);
    }
    if (this.questionByKey.size > dtos.length || !sameList) {
      const nextKeys: Set<string> = new Set<string>();
      for (let i = 0; i < nextList.length; i++) {
        nextKeys.add(nextList[i].itemKey);
      }
      if (this.questionByKey.size > nextKeys.size) {
        const stale: string[] = [];
        this.questionByKey.forEach((_v: OrbitTimelineItemModel, k: string): void => {
          if (!nextKeys.has(k)) {
            stale.push(k);
          }
        });
        for (let i = 0; i < stale.length; i++) {
          this.questionByKey.delete(stale[i]);
        }
      }
    }
    if (!sameList) {
      this.pendingQuestions = nextList;
    }
  }
}

export interface OrbitStageDeltaAppliedCallback {
  onDeltaApplied(
    session: OrbitStageSession,
    delta: AgentStageDeltaDto,
    startedConfigWriteSeq?: number
  ): void;
  getAgentConfigWriteSeq?(hostId: string, agentId: string): number;
}

/**
 * Domain store for active & LRU-cached (up to 14, tail-windowed when inactive) semantic Stage
 * sessions. Implements the 8-step in-place `@ObservedV2` `applyDelta` pipeline, strict
 * 3-condition aux guard, generation-based stale response rejection, and tail pagination.
 */
@ObservedV2
export class OrbitStageStore {
  @Trace public activeSession: OrbitStageSession | null = null;
  @Trace public activeRevision: number = 0;
  @Trace public activeCommitRevision: number = 0;
  @Trace public activeAuxRevision: number = 0;
  @Trace public activePendingPlanApproval: PendingPlanApprovalDto | null = null;
  @Trace public activeTurnKey: string = '';

  private bridge: OrbitStageBridge | null = null;
  private readonly sessionByKey: Map<string, OrbitStageSession> = new Map<string, OrbitStageSession>();
  private readonly pinnedSessionRefCounts: Map<string, number> = new Map<string, number>();
  private readonly gapRecoveryAttemptsByKey: Map<string, number> = new Map<string, number>();
  private accessClock: number = 0;
  private currentTailLimit: number = ORBIT_STAGE_TAIL_LIMIT_COMPACT;
  private inFlightGenByKey: Map<string, number> = new Map<string, number>();
  private inFlightSessionByKey: Map<string, OrbitStageSession> = new Map<string, OrbitStageSession>();
  private inFlightPromiseByKey: Map<string, Promise<boolean>> = new Map<string, Promise<boolean>>();
  private pendingRefetchByKey: Set<string> = new Set<string>();
  private pendingRefetchTimerByKey: Map<string, number> = new Map<string, number>();
  private pendingRefetchLimitByKey: Map<string, number> = new Map<string, number>();
  private loadingOlderTimerByKey: Map<string, number> = new Map<string, number>();
  private scrollDeferredKeys: Set<string> = new Set<string>();
  private scrollDeferTimerByKey: Map<string, number> = new Map<string, number>();
  private scrollDeferredLimitByKey: Map<string, number> = new Map<string, number>();
  private refetchScheduler: ((hostId: string, agentId: string, limit: number) => void) | null = null;
  private appliedCallback: OrbitStageDeltaAppliedCallback | null = null;

  public bindBridge(bridge: OrbitStageBridge | null): void {
    this.bridge = bridge;
  }

  public setDeltaAppliedCallback(cb: OrbitStageDeltaAppliedCallback | null): void {
    this.appliedCallback = cb;
  }

  /**
   * Optional frame-scheduler hook (e.g. `OrbitEventFrameScheduler`) used to pace coalesced
   * `pendingRefetchByKey` follow-up fetches. Defaults to a 16ms frame timer when unset.
   */
  public setRefetchScheduler(
    scheduler: ((hostId: string, agentId: string, limit: number) => void) | null
  ): void {
    this.refetchScheduler = scheduler;
  }

  public setTailLimit(limit: number): void {
    if (limit > 0) {
      this.currentTailLimit = limit;
    }
  }

  public getTailLimit(): number {
    return this.currentTailLimit;
  }

  public getOrCreateSession(hostId: string, agentId: string): OrbitStageSession {
    const key = stageSessionKey(hostId, agentId);
    const existing = this.sessionByKey.get(key);
    this.accessClock += 1;
    if (existing !== undefined) {
      existing.lastAccessOrder = this.accessClock;
      return existing;
    }
    const created = new OrbitStageSession(hostId, agentId);
    created.lastAccessOrder = this.accessClock;
    this.sessionByKey.set(key, created);
    this.evictOldestSessionsIfNeeded();
    return created;
  }

  public getSession(hostId: string, agentId: string): OrbitStageSession | null {
    const found = this.sessionByKey.get(stageSessionKey(hostId, agentId));
    return found !== undefined ? found : null;
  }

  public pinSession(key: string): void {
    const clean = key.trim();
    if (clean.length === 0) {
      return;
    }
    const prev = this.pinnedSessionRefCounts.get(clean) ?? 0;
    this.pinnedSessionRefCounts.set(clean, prev + 1);
  }

  public unpinSession(key: string): void {
    const clean = key.trim();
    if (clean.length === 0) {
      return;
    }
    const prev = this.pinnedSessionRefCounts.get(clean) ?? 0;
    if (prev <= 1) {
      this.pinnedSessionRefCounts.delete(clean);
    } else {
      this.pinnedSessionRefCounts.set(clean, prev - 1);
    }
  }

  private isSessionPinned(key: string): boolean {
    const count = this.pinnedSessionRefCounts.get(key) ?? 0;
    return count > 0;
  }

  private clearLoadingOlderWatchdog(key: string): void {
    const timerId = this.loadingOlderTimerByKey.get(key);
    if (timerId !== undefined) {
      clearTimeout(timerId);
      this.loadingOlderTimerByKey.delete(key);
    }
  }

  private clearScrollDeferState(key: string): void {
    this.scrollDeferredKeys.delete(key);
    this.scrollDeferredLimitByKey.delete(key);
    const timerId = this.scrollDeferTimerByKey.get(key);
    if (timerId !== undefined) {
      clearTimeout(timerId);
      this.scrollDeferTimerByKey.delete(key);
    }
  }

  /**
   * Defers non-urgent offscreen tail streaming deltas while the user is actively dragging/flinging
   * through history away from the bottom edge, dedicating 100% of the UI frame budget to 90/120Hz
   * scrolling. Flushes immediately on scroll stop (or after `ORBIT_STAGE_SCROLL_DEFER_MAX_MS`).
   * Never defers explicit full reloads or remote older-history fetches (`loadingRemoteOlder`).
   */
  public setActiveScrollDeferral(sessionKey: string, active: boolean): void {
    const clean = sessionKey.trim();
    if (clean.length === 0) {
      return;
    }
    if (active) {
      this.scrollDeferredKeys.add(clean);
      return;
    }
    this.scrollDeferredKeys.delete(clean);
    const timerId = this.scrollDeferTimerByKey.get(clean);
    if (timerId !== undefined) {
      clearTimeout(timerId);
      this.scrollDeferTimerByKey.delete(clean);
    }
    const queuedLimit = this.scrollDeferredLimitByKey.get(clean);
    this.scrollDeferredLimitByKey.delete(clean);
    if (queuedLimit !== undefined && !this.inFlightGenByKey.has(clean)) {
      const live = this.sessionByKey.get(clean);
      if (live !== undefined) {
        this.scheduleCoalescedRefetch(live, queuedLimit);
      }
    }
  }

  private resetLoadingOlderState(session: OrbitStageSession): void {
    this.clearLoadingOlderWatchdog(session.key);
    if (session.loadingOlder) {
      session.loadingOlder = false;
    }
    session.loadingRemoteOlder = false;
    session.pendingOlderPrevOldestSeq = 0;
    session.pendingOlderPrevFirstKey = '';
    session.loadingOlderStartedAtMs = 0;
  }

  private armLoadingOlderWatchdog(session: OrbitStageSession, reqGen: number): void {
    this.clearLoadingOlderWatchdog(session.key);
    const sessionKey = session.key;
    const timerId = setTimeout((): void => {
      this.loadingOlderTimerByKey.delete(sessionKey);
      const live = this.sessionByKey.get(sessionKey);
      if (live !== session || live.generation !== reqGen || !live.loadingOlder) {
        return;
      }
      live.loadingOlder = false;
      live.loadingRemoteOlder = false;
      live.pendingOlderPrevOldestSeq = 0;
      live.pendingOlderPrevFirstKey = '';
      live.loadingOlderStartedAtMs = 0;
      live.commitRevision += 1;
      if (this.activeSession !== null && this.activeSession.key === sessionKey) {
        this.syncActiveSessionMirrors(live);
      }
    }, ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS);
    this.loadingOlderTimerByKey.set(sessionKey, timerId);
  }

  private clearPendingRefetchTimer(key: string): void {
    const timerId = this.pendingRefetchTimerByKey.get(key);
    if (timerId !== undefined) {
      clearTimeout(timerId);
      this.pendingRefetchTimerByKey.delete(key);
    }
    this.pendingRefetchLimitByKey.delete(key);
  }

  private scheduleCoalescedRefetch(session: OrbitStageSession, limit: number): void {
    if (this.refetchScheduler !== null) {
      this.refetchScheduler(session.hostId, session.agentId, limit);
      return;
    }
    const key = session.key;
    const prevLimit = this.pendingRefetchLimitByKey.get(key) ?? 0;
    this.pendingRefetchLimitByKey.set(key, Math.max(prevLimit, limit));
    if (this.pendingRefetchTimerByKey.has(key)) {
      return;
    }
    const capturedGen = session.generation;
    const timerId = setTimeout((): void => {
      this.pendingRefetchTimerByKey.delete(key);
      const scheduledLimit = this.pendingRefetchLimitByKey.get(key) ?? this.currentTailLimit;
      this.pendingRefetchLimitByKey.delete(key);
      const live = this.sessionByKey.get(key);
      if (
        live === undefined ||
        live !== session ||
        live.generation !== capturedGen ||
        this.inFlightGenByKey.has(key)
      ) {
        return;
      }
      this.fetchIncremental(live, scheduledLimit).catch((err: Object): void => {
        orbitLogWarn('OrbitStageStore', 'Coalesced stage refetch failed', err);
      });
    }, ORBIT_STAGE_REFETCH_PACE_MS);
    this.pendingRefetchTimerByKey.set(key, timerId);
  }

  private releaseSessionResources(session: OrbitStageSession): void {
    session.generation += 1;
    this.resetLoadingOlderState(session);
    this.clearInFlightForKey(session.key);
    session.clearTurnsAndIndex();
  }

  public activateSession(hostId: string, agentId: string): OrbitStageSession | null {
    if (hostId.length === 0 || agentId.length === 0) {
      this.clearActiveSession();
      return null;
    }
    const prev = this.activeSession;
    const next = this.getOrCreateSession(hostId, agentId);
    if (prev !== null && prev.key !== next.key) {
      // Bump previous session generation so any in-flight responses for the old session drop cleanly,
      // clear any pending older-history spinner/watchdog, and trim expanded pagination back to tail.
      prev.generation += 1;
      this.resetLoadingOlderState(prev);
      this.clearPendingRefetchTimer(prev.key);
      if (!this.isSessionPinned(prev.key)) {
        this.rewindowSessionToTail(prev);
      }
    }
    this.activeSession = next;
    this.syncActiveSessionMirrors(next);
    return next;
  }

  public clearActiveSession(): void {
    if (this.activeSession !== null) {
      const prev = this.activeSession;
      prev.generation += 1;
      this.resetLoadingOlderState(prev);
      this.clearPendingRefetchTimer(prev.key);
    }
    this.activeSession = null;
    this.activeRevision = 0;
    this.activeCommitRevision = 0;
    this.activeAuxRevision = 0;
    this.activePendingPlanApproval = null;
    this.activeTurnKey = '';
  }

  private clearInFlightForKey(key: string): void {
    this.inFlightGenByKey.delete(key);
    this.inFlightSessionByKey.delete(key);
    this.inFlightPromiseByKey.delete(key);
    this.pendingRefetchByKey.delete(key);
    this.clearPendingRefetchTimer(key);
    this.clearScrollDeferState(key);
  }

  /**
   * Trims a heavily paginated session back down to `currentTailLimit` turns, advancing
   * `windowStartTurnIndex` so subsequent incremental deltas leave `preserveFullLoadedHistory`
   * off and resume normal tail-bounded fetching (setting `hasOlderTurns`/`hasOlderHistory = true`).
   */
  public rewindowSessionToTail(session: OrbitStageSession): void {
    const limit = this.currentTailLimit > 0 ? this.currentTailLimit : ORBIT_STAGE_TAIL_LIMIT_COMPACT;
    if (session.turns.length <= limit) {
      return;
    }
    const dropCount = session.turns.length - limit;
    session.generation += 1;
    this.resetLoadingOlderState(session);
    this.clearInFlightForKey(session.key);
    session.turns.splice(0, dropCount);
    session.windowStartTurnIndex += dropCount;
    if (session.totalTurnCount < session.windowStartTurnIndex + session.turns.length) {
      session.totalTurnCount = session.windowStartTurnIndex + session.turns.length;
    }
    session.hasOlderTurns = true;
    session.hasOlderHistory = true;
    session.invalidatePrefixRowCounts();
    session.pruneTurnIndexToCurrentTurns();
    session.syncActiveTurnFlagsIncremental();
    session.rebuildStageRows(true);
    session.commitRevision += 1;
    if (this.activeSession !== null && this.activeSession.key === session.key) {
      this.syncActiveSessionMirrors(session);
    }
  }

  /**
   * Re-windows all cached, unpinned sessions (except optional `keepKey`) back to `currentTailLimit`.
   * Safe to invoke on session switch or when transitioning the app to the background.
   */
  public rewindowExpandedSessions(keepKey?: string): void {
    const cleanKeep = keepKey !== undefined ? keepKey : '';
    this.sessionByKey.forEach((sess: OrbitStageSession, k: string): void => {
      if (cleanKeep.length > 0 && k === cleanKeep) {
        return;
      }
      if (this.isSessionPinned(k)) {
        return;
      }
      this.rewindowSessionToTail(sess);
    });
  }

  public dropSession(hostId: string, agentId: string): void {
    const key = stageSessionKey(hostId, agentId);
    this.pinnedSessionRefCounts.delete(key);
    this.gapRecoveryAttemptsByKey.delete(key);
    const existing = this.sessionByKey.get(key);
    if (existing !== undefined) {
      this.sessionByKey.delete(key);
      this.releaseSessionResources(existing);
      if (this.activeSession !== null && this.activeSession.key === key) {
        this.activeSession = null;
        this.activeRevision = 0;
        this.activeCommitRevision = 0;
        this.activeAuxRevision = 0;
        this.activePendingPlanApproval = null;
        this.activeTurnKey = '';
      }
    } else {
      this.clearLoadingOlderWatchdog(key);
      this.clearInFlightForKey(key);
    }
  }

  public dropSessionsForHost(hostId: string): void {
    if (hostId.length === 0) {
      return;
    }
    const keysToDrop: string[] = [];
    this.sessionByKey.forEach((sess: OrbitStageSession, k: string): void => {
      if (sess.hostId === hostId) {
        keysToDrop.push(k);
      }
    });
    for (let i = 0; i < keysToDrop.length; i++) {
      const k = keysToDrop[i];
      const sess = this.sessionByKey.get(k);
      this.sessionByKey.delete(k);
      this.pinnedSessionRefCounts.delete(k);
      this.gapRecoveryAttemptsByKey.delete(k);
      if (sess !== undefined) {
        this.releaseSessionResources(sess);
      } else {
        this.clearLoadingOlderWatchdog(k);
        this.clearInFlightForKey(k);
      }
      if (this.activeSession !== null && this.activeSession.key === k) {
        this.activeSession = null;
        this.activeRevision = 0;
        this.activeCommitRevision = 0;
        this.activeAuxRevision = 0;
        this.activePendingPlanApproval = null;
        this.activeTurnKey = '';
      }
    }
  }

  public trimBackgroundCaches(keepRecentCount: number = 0): void {
    const activeKey = this.activeSession !== null ? this.activeSession.key : '';
    const keepLimit = keepRecentCount > 0 ? Math.floor(keepRecentCount) : 0;
    const candidates: OrbitStageSession[] = [];
    this.sessionByKey.forEach((sess: OrbitStageSession, k: string): void => {
      if (k !== activeKey && !this.isSessionPinned(k)) {
        candidates.push(sess);
      }
    });
    if (candidates.length <= keepLimit) {
      return;
    }
    if (keepLimit > 0) {
      candidates.sort((a: OrbitStageSession, b: OrbitStageSession): number => {
        return a.lastAccessOrder - b.lastAccessOrder;
      });
    }
    const dropCount = candidates.length - keepLimit;
    for (let i = 0; i < dropCount; i++) {
      const sess = candidates[i];
      const k = sess.key;
      this.sessionByKey.delete(k);
      this.releaseSessionResources(sess);
    }
  }

  public dispose(): void {
    this.loadingOlderTimerByKey.forEach((timerId: number): void => {
      clearTimeout(timerId);
    });
    this.loadingOlderTimerByKey.clear();
    this.pendingRefetchTimerByKey.forEach((timerId: number): void => {
      clearTimeout(timerId);
    });
    this.pendingRefetchTimerByKey.clear();
    this.pendingRefetchLimitByKey.clear();
    this.scrollDeferTimerByKey.forEach((timerId: number): void => {
      clearTimeout(timerId);
    });
    this.scrollDeferTimerByKey.clear();
    this.scrollDeferredKeys.clear();
    this.scrollDeferredLimitByKey.clear();
    this.sessionByKey.forEach((sess: OrbitStageSession): void => {
      sess.generation += 1;
      if (sess.loadingOlder) {
        sess.loadingOlder = false;
      }
      sess.loadingRemoteOlder = false;
      sess.pendingOlderPrevOldestSeq = 0;
      sess.pendingOlderPrevFirstKey = '';
      sess.loadingOlderStartedAtMs = 0;
      sess.clearTurnsAndIndex();
    });
    this.sessionByKey.clear();
    this.pinnedSessionRefCounts.clear();
    this.gapRecoveryAttemptsByKey.clear();
    this.inFlightGenByKey.clear();
    this.inFlightSessionByKey.clear();
    this.inFlightPromiseByKey.clear();
    this.pendingRefetchByKey.clear();
    this.activeSession = null;
    this.activeRevision = 0;
    this.activeCommitRevision = 0;
    this.activeAuxRevision = 0;
    this.activePendingPlanApproval = null;
    this.activeTurnKey = '';
  }

  /**
   * 8-step in-place `applyDelta` specification (§6.2-C):
   * 1. Reject mismatched generation.
   * 2. Compute 3-condition `mustApplyAux` guard.
   * 3. Update all 5 aux fields + `auxRevision` ONLY when `mustApplyAux === true`.
   * 4. Clear `turns` & `turnByKey` when `delta.reset === true`.
   * 5. If `replace_from_turn_index > turns.length`, trigger `reloadFull` (bounded) and return.
   * 6. Patch/reuse `OrbitStageTurnModel` instances in place from `replace_from_turn_index` + splice tail.
   * 7. Update `revision`, `totalTurnCount`, `windowStartTurnIndex`, `hasOlderTurns`, `latestSeq`.
   * 8. Recompute `activeTurnKey` as the last turn with `hasActiveItem`.
   */
  public applyDelta(
    session: OrbitStageSession,
    delta: AgentStageDeltaDto,
    generation: number,
    startedConfigWriteSeq: number = -1
  ): boolean {
    // Step 1: Reject stale responses after session switch / reload.
    if (generation !== session.generation) {
      return false;
    }

    const startUs = OrbitPerfProbe.nowUs();
    try {
      // Step 2: Strict 3-condition aux guard (root fix for aux_unchanged wiping approvals).
      const incomingAuxRev = delta.aux_revision !== undefined ? delta.aux_revision : session.auxRevision;
      const mustApplyAux: boolean =
        !delta.aux_unchanged ||
        delta.reset === true ||
        incomingAuxRev !== session.auxRevision;

      // Step 3: Only mutate aux fields when mustApplyAux is true.
      // Update `pendingPlanApproval` BEFORE `applyPendingPermissions` so duplicate plan-approval
      // requests matching `pendingPlanApproval.request_id` are filtered on the same delta (P0-03).
      if (mustApplyAux) {
        session.pendingPlanApproval = delta.pending_plan_approval ?? null;
        session.applyPendingPermissions(delta.pending_permissions ?? []);
        session.applyPendingQuestions(delta.pending_questions ?? []);
        const nextDiffs = delta.session_turn_diffs ?? [];
        if (nextDiffs.length > 0 || session.sessionDiffs.length > 0) {
          session.sessionDiffs = nextDiffs;
        }
        session.sessionDiffsStale = false;
        session.insights = delta.insights ?? null;
        session.auxRevision = incomingAuxRev;
      }

      // Step 4: On reset, clear turn list while keeping `turnByKey` intact until Step 6
      // prunes stale keys, so prepended history pages reuse existing turn models and preserve
      // user-expanded step/tool disclosures in place.
      const prevFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      const prevActiveTurnKey = session.activeTurnKey;
      const prevHasOlderHistory = session.hasOlderHistory;
      const prevLoadingOlder = session.loadingOlder;
      const prevTurnCount = session.turns.length;
      if (delta.reset) {
        if (session.turns.length > 0) {
          session.turns.splice(0, session.turns.length);
        }
        session.invalidatePrefixRowCounts();
      }

      // Step 5: Gap guard — never attempt out-of-bounds local patch; do a bounded reloadFull.
      const replaceFrom = delta.replace_from_turn_index;
      if (replaceFrom > session.turns.length) {
        const attempts = this.gapRecoveryAttemptsByKey.get(session.key) ?? 0;
        if (attempts < 2) {
          this.gapRecoveryAttemptsByKey.set(session.key, attempts + 1);
          this.reloadFull(session, { limit: this.currentTailLimit }, 'gap_recovery').catch((err: Object): void => {
            orbitLogWarn('OrbitStageStore', 'Gap recovery reloadFull failed', err);
          });
        } else {
          orbitLogWarn(
            'OrbitStageStore',
            `Gap recovery retry cap reached for ${session.key} (replaceFrom=${replaceFrom}, turns=${session.turns.length})`
          );
        }
        return false;
      }
      if (this.gapRecoveryAttemptsByKey.has(session.key)) {
        this.gapRecoveryAttemptsByKey.delete(session.key);
      }

      // Step 6: In-place patch reusing OrbitStageTurnModel instances by turnKey + tail splice.
      const changedTurns = delta.changed_turns ?? [];
      const currentTurnLen = session.turns.length;
      let addedTurns: OrbitStageTurnModel[] | null = null;
      const patchedModels: OrbitStageTurnModel[] = [];
      for (let i = 0; i < changedTurns.length; i++) {
        const turnDto = changedTurns[i];
        const targetIdx = replaceFrom + i;
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto, false);
        } else {
          model = new OrbitStageTurnModel(turnDto, false);
          session.registerTurn(model);
        }
        session.invalidateSnapshotSig(model.turnKey);
        patchedModels.push(model);
        if (targetIdx < currentTurnLen) {
          if (session.turns[targetIdx] !== model) {
            session.turns[targetIdx] = model;
          }
        } else {
          if (addedTurns === null) {
            addedTurns = [];
          }
          addedTurns.push(model);
        }
      }
      if (addedTurns !== null) {
        pushTurnsChunked(session.turns, addedTurns);
      }

      const nextLen = replaceFrom + changedTurns.length;
      if (session.turns.length > nextLen) {
        session.turns.splice(nextLen, session.turns.length - nextLen);
      }
      session.pruneTurnIndexToCurrentTurns();

      // Step 7: Update revision & pagination metadata.
      if (delta.window_start_turn_index !== undefined) {
        session.windowStartTurnIndex = delta.window_start_turn_index;
      }
      if (delta.oldest_loaded_seq !== undefined) {
        session.oldestLoadedSeq = delta.oldest_loaded_seq;
      }
      session.revision = delta.revision;
      session.totalTurnCount = delta.total_turn_count;
      session.hasOlderTurns = session.windowStartTurnIndex > 0;
      session.hasOlderRemoteHistory = delta.has_older_history === true;
      session.hasOlderHistory = session.hasOlderTurns || session.hasOlderRemoteHistory;
      session.latestSeq = delta.latest_seq;
      if (session.loadingRemoteOlder) {
        const nextFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
        const oldestAdvanced =
          session.pendingOlderPrevOldestSeq > 0 &&
          session.oldestLoadedSeq > 0 &&
          session.oldestLoadedSeq < session.pendingOlderPrevOldestSeq;
        const headPrepended =
          session.pendingOlderPrevFirstKey.length > 0 &&
          nextFirstTurnKey.length > 0 &&
          nextFirstTurnKey !== session.pendingOlderPrevFirstKey;
        const timedOut =
          session.loadingOlderStartedAtMs > 0 &&
          (Date.now() - session.loadingOlderStartedAtMs) >= ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS;
        if (
          delta.reset === true ||
          !session.hasOlderRemoteHistory ||
          oldestAdvanced ||
          headPrepended ||
          (prevFirstTurnKey.length > 0 && nextFirstTurnKey !== prevFirstTurnKey) ||
          timedOut
        ) {
          this.resetLoadingOlderState(session);
        }
      }
      if (delta.agent !== null) {
        session.agent = delta.agent;
      }

      // Step 8: Authoritative activeTurnKey from Rust core (with fallback for synthetic/legacy DTOs).
      const lastTurn = session.turns.length > 0 ? session.turns[session.turns.length - 1] : null;
      if (delta.active_turn_key !== undefined) {
        session.activeTurnKey = delta.active_turn_key ?? '';
      } else {
        let agentInput: ActiveTurnAgentStatusInput | null = null;
        if (session.agent !== null) {
          agentInput = {
            isRunning: session.agent.is_running,
            statusState: session.agent.status.state,
            statusLabel: session.agent.status_label,
            hasBackgroundTasks: session.agent.has_background_tasks,
            isAwaitingPermission: session.agent.is_awaiting_permission,
            hasPendingPermissions: session.pendingPermissions.length > 0,
            hasPendingQuestions: session.pendingQuestions.length > 0
          };
        }
        session.activeTurnKey = lastTurn !== null
          ? resolveActiveTurnKeyFromState(
              lastTurn.turnKey,
              agentInput,
              lastTurn.hasActiveItem,
              hasStreamingAssistantMessage(lastTurn)
            )
          : '';
      }
      for (let i = 0; i < patchedModels.length; i++) {
        const turnModel = patchedModels[i];
        turnModel.syncActiveTurnFlags(
          session.activeTurnKey.length > 0 && turnModel.turnKey === session.activeTurnKey
        );
      }
      session.syncActiveTurnFlagsIncremental();
      const turnsChanged =
        delta.reset === true ||
        changedTurns.length > 0 ||
        session.turns.length !== prevTurnCount;
      const activeKeyChanged = prevActiveTurnKey !== session.activeTurnKey;
      const olderFlagChanged = prevHasOlderHistory !== session.hasOlderHistory;
      const loadingOlderChanged = prevLoadingOlder !== session.loadingOlder;
      const needsRowSync =
        turnsChanged ||
        activeKeyChanged ||
        olderFlagChanged ||
        (session.turns.length > 0 && session.stageRows.length === 0) ||
        (session.turns.length === 0 && session.stageRows.length > 0);
      if (needsRowSync) {
        if (
          delta.reset !== true &&
          session.stageRows.length > 0 &&
          session.turns.length > 0
        ) {
          let headFlagHandled = !olderFlagChanged;
          if (olderFlagChanged) {
            headFlagHandled = session.syncHeadTopMarginForOlderFlag(true);
          }
          if (!headFlagHandled) {
            session.rebuildStageRows(true);
          } else {
            let tailFrom =
              session.turns.length !== prevTurnCount && prevTurnCount > 0
                ? Math.min(replaceFrom, Math.min(prevTurnCount, session.turns.length) - 1)
                : replaceFrom;
            if (activeKeyChanged) {
              const prevActiveIdx = session.findTurnIndexByKey(prevActiveTurnKey);
              const nextActiveIdx = session.findTurnIndexByKey(session.activeTurnKey);
              if (prevActiveIdx >= 0 && prevActiveIdx < tailFrom) {
                tailFrom = prevActiveIdx;
              }
              if (nextActiveIdx >= 0 && nextActiveIdx < tailFrom) {
                tailFrom = nextActiveIdx;
              }
            }
            if (turnsChanged || activeKeyChanged) {
              if (tailFrom > 0 && tailFrom < session.turns.length) {
                session.applyIncrementalTailRows(tailFrom, true);
              } else if (tailFrom === 0) {
                session.rebuildStageRows(true);
              }
            }
          }
        } else {
          session.rebuildStageRows(true);
        }
      }
      if (needsRowSync || loadingOlderChanged) {
        session.commitRevision += 1;
      }

      if (this.activeSession !== null && this.activeSession.key === session.key) {
        this.syncActiveSessionMirrors(session);
      }
      if (this.appliedCallback !== null) {
        this.appliedCallback.onDeltaApplied(session, delta, startedConfigWriteSeq);
      }
      return true;
    } finally {
      OrbitPerfProbe.tick('stage.tick', Math.max(0, OrbitPerfProbe.nowUs() - startUs));
    }
  }

  public async fetchIncremental(
    session: OrbitStageSession,
    limit: number = this.currentTailLimit
  ): Promise<boolean> {
    const reason: OrbitStageFetchReason = session.revision === 0 ? 'initial' : 'incremental';
    return await this.fetchDeltaInternal(session, limit, false, reason);
  }

  public async reloadFull(
    session: OrbitStageSession,
    opts: OrbitStageReloadOptions,
    reason: OrbitStageFetchReason = 'reload'
  ): Promise<boolean> {
    const boundedLimit = opts.limit > 0 ? opts.limit : this.currentTailLimit;
    session.generation += 1;
    this.resetLoadingOlderState(session);
    this.clearPendingRefetchTimer(session.key);
    return await this.fetchDeltaInternal(session, boundedLimit, true, reason);
  }

  public async resyncActiveSession(limit: number = this.currentTailLimit): Promise<boolean> {
    const active = this.activeSession;
    if (active === null) {
      return false;
    }
    return await this.reloadFull(active, { limit: limit }, 'resync');
  }

  private applyPrependedTurnSlice(
    session: OrbitStageSession,
    sliceDtos: StageTurnDto[],
    start: number
  ): number {
    const startUs = OrbitPerfProbe.nowUs();
    try {
      if (start >= session.windowStartTurnIndex) {
        this.resetLoadingOlderState(session);
        return 0;
      }
      const existingTurnKeys: Set<string> = new Set<string>();
      for (let i = 0; i < session.turns.length; i++) {
        existingTurnKeys.add(session.turns[i].turnKey);
      }
      const prepended: OrbitStageTurnModel[] = [];
      for (let i = 0; i < sliceDtos.length; i++) {
        const turnDto = sliceDtos[i];
        if (existingTurnKeys.has(turnDto.key)) {
          continue;
        }
        existingTurnKeys.add(turnDto.key);
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto, false);
        } else {
          model = new OrbitStageTurnModel(turnDto, false);
          session.registerTurn(model);
        }
        session.invalidateSnapshotSig(model.turnKey);
        model.syncActiveTurnFlags(
          session.activeTurnKey.length > 0 && model.turnKey === session.activeTurnKey
        );
        prepended.push(model);
      }
      if (prepended.length > 0) {
        // Chunked atomic splice avoids both O(N^2) unshift and call-stack overflow on large pages.
        spliceInsertTurnsChunked(session.turns, 0, prepended);
        session.invalidatePrefixRowCounts();
      }
      session.windowStartTurnIndex = start;
      session.hasOlderTurns = start > 0;
      session.hasOlderHistory = session.hasOlderTurns || session.hasOlderRemoteHistory;
      this.resetLoadingOlderState(session);
      session.syncActiveTurnFlagsIncremental();
      if (prepended.length > 0) {
        session.applyIncrementalHeadPrependRows(prepended.length, [], true);
      } else {
        session.syncHeadTopMarginForOlderFlag(true);
      }
      session.commitRevision += 1;
      if (this.activeSession !== null && this.activeSession.key === session.key) {
        this.syncActiveSessionMirrors(session);
      }
      return prepended.length;
    } finally {
      OrbitPerfProbe.tick('stage.prepend_slice', Math.max(0, OrbitPerfProbe.nowUs() - startUs));
    }
  }

  /**
   * Applies an incremental `AgentStagePrependDeltaDto` returned by `agentStagePrependDeltaJsonAsync`:
   * only patches the newly prepended head turns (and optional live tail turns) without touching
   * or re-projecting the unchanged suffix turns.
   */
  public applyPrependDelta(
    session: OrbitStageSession,
    delta: AgentStagePrependDeltaDto,
    generation: number,
    sessionDiffsOmitted: boolean = false,
    startedConfigWriteSeq: number = -1
  ): boolean {
    if (generation !== session.generation) {
      return false;
    }
    const startUs = OrbitPerfProbe.nowUs();
    try {
      const incomingAuxRev = delta.aux_revision !== undefined ? delta.aux_revision : session.auxRevision;
      const mustApplyAux: boolean =
        !delta.aux_unchanged ||
        incomingAuxRev !== session.auxRevision;
      if (mustApplyAux) {
        session.pendingPlanApproval = delta.pending_plan_approval ?? null;
        session.applyPendingPermissions(delta.pending_permissions ?? []);
        session.applyPendingQuestions(delta.pending_questions ?? []);
        if (!sessionDiffsOmitted) {
          const nextDiffs = delta.session_turn_diffs ?? [];
        if (nextDiffs.length > 0 || session.sessionDiffs.length > 0) {
          session.sessionDiffs = nextDiffs;
        }
          session.sessionDiffsStale = false;
        } else if (delta.session_turn_diffs !== undefined && delta.session_turn_diffs.length > 0) {
          session.sessionDiffs = delta.session_turn_diffs;
          session.sessionDiffsStale = false;
        } else {
          session.sessionDiffsStale = true;
        }
        session.insights = delta.insights ?? null;
        session.auxRevision = incomingAuxRev;
      }

      const prevFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      const prevActiveTurnKey = session.activeTurnKey;
      const prevHasOlderHistory = session.hasOlderHistory;
      const prevLoadingOlder = session.loadingOlder;
      const prevTurnCount = session.turns.length;
      const replaceHeadCount = Math.min(delta.replace_head_count, session.turns.length);
      const replacedHeadKeys: string[] = [];
      for (let i = 0; i < replaceHeadCount; i++) {
        replacedHeadKeys.push(session.turns[i].turnKey);
      }

      const prependedDtos = delta.prepended_turns ?? [];
      // When Rust merges newly loaded earlier events into a partial `turn-init-*` head turn
      // (changing its key to `turn-<prompt_seq>`), re-key the existing `OrbitStageTurnModel` in
      // place BEFORE patching so every pooled item, rich block, segment, and mounted `OrbitStageRow`
      // retains identical object references (0 `CustomNodeUpdate`s on visible rows!).
      if (replaceHeadCount === 1 && prependedDtos.length > 0 && session.turns.length > 0) {
        const oldHead = session.turns[0];
        const boundaryDto = prependedDtos[prependedDtos.length - 1];
        if (
          oldHead.turnKey !== boundaryDto.key &&
          session.getTurnByKey(boundaryDto.key) === undefined &&
          oldHead.sharesTimelineItemWithDto(boundaryDto)
        ) {
          const adopted = session.rekeyTurnForBoundaryMerge(oldHead.turnKey, boundaryDto.key);
          if (adopted !== undefined) {
            replacedHeadKeys[0] = boundaryDto.key;
          }
        }
      }
      const prependedModels: OrbitStageTurnModel[] = [];
      for (let i = 0; i < prependedDtos.length; i++) {
        const turnDto = prependedDtos[i];
        let model = session.getTurnByKey(turnDto.key);
        if (model !== undefined) {
          model.patchFromDto(turnDto, false);
        } else {
          model = new OrbitStageTurnModel(turnDto, false);
          session.registerTurn(model);
        }
        session.invalidateSnapshotSig(model.turnKey);
        prependedModels.push(model);
      }

      const shift = prependedModels.length - replaceHeadCount;
      if (prependedModels.length > 0 || replaceHeadCount > 0) {
        if (replaceHeadCount > 0) {
          session.turns.splice(0, replaceHeadCount);
        }
        spliceInsertTurnsChunked(session.turns, 0, prependedModels);
        session.invalidatePrefixRowCounts();
        if (shift !== 0) {
          // Shift non-reactive `plainTurnIndex` on preserved suffix turns with zero UI invalidation.
          for (let i = prependedModels.length; i < session.turns.length; i++) {
            session.turns[i].plainTurnIndex = i;
          }
        }
      }

      const postHeadTurnCount = session.turns.length;
      const tailDtos = delta.tail_changed_turns ?? [];
      const tailModels: OrbitStageTurnModel[] = [];
      let appliedTailFrom = session.turns.length;
      if (tailDtos.length > 0) {
        const tailFrom = Math.min(delta.tail_replace_from_turn_index, session.turns.length);
        appliedTailFrom = tailFrom;
        const currentTurnLen = session.turns.length;
        let addedTailTurns: OrbitStageTurnModel[] | null = null;
        for (let i = 0; i < tailDtos.length; i++) {
          const turnDto = tailDtos[i];
          const targetIdx = tailFrom + i;
          let model = session.getTurnByKey(turnDto.key);
          if (model !== undefined) {
            model.patchFromDto(turnDto, false);
          } else {
            model = new OrbitStageTurnModel(turnDto, false);
            session.registerTurn(model);
          }
          session.invalidateSnapshotSig(model.turnKey);
          tailModels.push(model);
          if (targetIdx < currentTurnLen) {
            if (session.turns[targetIdx] !== model) {
              session.turns[targetIdx] = model;
            }
          } else {
            if (addedTailTurns === null) {
              addedTailTurns = [];
            }
            addedTailTurns.push(model);
          }
        }
        if (addedTailTurns !== null) {
          pushTurnsChunked(session.turns, addedTailTurns);
        }
        const nextLen = tailFrom + tailDtos.length;
        if (session.turns.length > nextLen) {
          session.turns.splice(nextLen, session.turns.length - nextLen);
        }
      }
      session.pruneTurnIndexToCurrentTurns();

      session.windowStartTurnIndex = delta.window_start_turn_index;
      session.oldestLoadedSeq = delta.oldest_loaded_seq;
      session.revision = delta.revision;
      session.totalTurnCount = delta.total_turn_count;
      session.hasOlderTurns = session.windowStartTurnIndex > 0;
      session.hasOlderRemoteHistory = delta.has_older_history === true;
      session.hasOlderHistory = session.hasOlderTurns || session.hasOlderRemoteHistory;
      session.latestSeq = delta.latest_seq;
      if (session.loadingOlder) {
        const nextFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
        const oldestAdvanced =
          session.pendingOlderPrevOldestSeq > 0 &&
          session.oldestLoadedSeq > 0 &&
          session.oldestLoadedSeq < session.pendingOlderPrevOldestSeq;
        const headPrepended =
          session.pendingOlderPrevFirstKey.length > 0 &&
          nextFirstTurnKey.length > 0 &&
          nextFirstTurnKey !== session.pendingOlderPrevFirstKey;
        const timedOut =
          session.loadingOlderStartedAtMs > 0 &&
          (Date.now() - session.loadingOlderStartedAtMs) >= ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS;
        if (
          !session.hasOlderRemoteHistory ||
          oldestAdvanced ||
          headPrepended ||
          (prevFirstTurnKey.length > 0 && nextFirstTurnKey !== prevFirstTurnKey) ||
          timedOut
        ) {
          this.resetLoadingOlderState(session);
        }
      }
      if (delta.agent !== null) {
        session.agent = delta.agent;
      }

      const lastTurn = session.turns.length > 0 ? session.turns[session.turns.length - 1] : null;
      if (delta.active_turn_key !== undefined) {
        session.activeTurnKey = delta.active_turn_key ?? '';
      } else {
        let agentInput: ActiveTurnAgentStatusInput | null = null;
        if (session.agent !== null) {
          agentInput = {
            isRunning: session.agent.is_running,
            statusState: session.agent.status.state,
            statusLabel: session.agent.status_label,
            hasBackgroundTasks: session.agent.has_background_tasks,
            isAwaitingPermission: session.agent.is_awaiting_permission,
            hasPendingPermissions: session.pendingPermissions.length > 0,
            hasPendingQuestions: session.pendingQuestions.length > 0
          };
        }
        session.activeTurnKey = lastTurn !== null
          ? resolveActiveTurnKeyFromState(
              lastTurn.turnKey,
              agentInput,
              lastTurn.hasActiveItem,
              hasStreamingAssistantMessage(lastTurn)
            )
          : '';
      }

      for (let i = 0; i < prependedModels.length; i++) {
        const m = prependedModels[i];
        m.syncActiveTurnFlags(session.activeTurnKey.length > 0 && m.turnKey === session.activeTurnKey);
      }
      for (let i = 0; i < tailModels.length; i++) {
        const m = tailModels[i];
        m.syncActiveTurnFlags(session.activeTurnKey.length > 0 && m.turnKey === session.activeTurnKey);
      }
      session.syncActiveTurnFlagsIncremental();

      const activeKeyChanged = prevActiveTurnKey !== session.activeTurnKey;
      const olderFlagChanged = prevHasOlderHistory !== session.hasOlderHistory;
      const loadingOlderChanged = prevLoadingOlder !== session.loadingOlder;
      const needsRowSync =
        prependedModels.length > 0 ||
        replaceHeadCount > 0 ||
        tailDtos.length > 0 ||
        activeKeyChanged ||
        olderFlagChanged ||
        (session.turns.length > 0 && session.stageRows.length === 0) ||
        (session.turns.length === 0 && session.stageRows.length > 0);

      if (prependedModels.length > 0 && session.stageRows.length > 0) {
        // Always apply the suffix-preserving head splice first so any concurrent live tail update
        // below preserves the entire head & visible viewport prefix.
        session.applyIncrementalHeadPrependRows(prependedModels.length, replacedHeadKeys, true);
        if (tailDtos.length > 0 || activeKeyChanged) {
          let effectiveTailFrom =
            tailDtos.length > 0
              ? (session.turns.length !== postHeadTurnCount && postHeadTurnCount > 0
                  ? Math.min(appliedTailFrom, Math.min(postHeadTurnCount, session.turns.length) - 1)
                  : appliedTailFrom)
              : session.turns.length;
          if (activeKeyChanged) {
            const prevActiveIdx = session.findTurnIndexByKey(prevActiveTurnKey);
            const nextActiveIdx = session.findTurnIndexByKey(session.activeTurnKey);
            if (prevActiveIdx >= prependedModels.length && prevActiveIdx < effectiveTailFrom) {
              effectiveTailFrom = prevActiveIdx;
            }
            if (nextActiveIdx >= prependedModels.length && nextActiveIdx < effectiveTailFrom) {
              effectiveTailFrom = nextActiveIdx;
            }
          }
          if (effectiveTailFrom > 0 && effectiveTailFrom < session.turns.length) {
            session.applyIncrementalTailRows(effectiveTailFrom, true, true);
          } else if (effectiveTailFrom === 0) {
            session.rebuildStageRows(true);
          }
        }
      } else if (
        prependedModels.length === 0 &&
        replaceHeadCount === 0 &&
        session.stageRows.length > 0 &&
        session.turns.length > 0
      ) {
        const headFlagHandled = !olderFlagChanged || session.syncHeadTopMarginForOlderFlag(true);
        if (!headFlagHandled) {
          session.rebuildStageRows(true);
        } else if (tailDtos.length > 0 || activeKeyChanged) {
          let effectiveTailFrom =
            tailDtos.length > 0
              ? (session.turns.length !== prevTurnCount && prevTurnCount > 0
                  ? Math.min(appliedTailFrom, Math.min(prevTurnCount, session.turns.length) - 1)
                  : appliedTailFrom)
              : session.turns.length;
          if (activeKeyChanged) {
            const prevActiveIdx = session.findTurnIndexByKey(prevActiveTurnKey);
            const nextActiveIdx = session.findTurnIndexByKey(session.activeTurnKey);
            if (prevActiveIdx >= 0 && prevActiveIdx < effectiveTailFrom) {
              effectiveTailFrom = prevActiveIdx;
            }
            if (nextActiveIdx >= 0 && nextActiveIdx < effectiveTailFrom) {
              effectiveTailFrom = nextActiveIdx;
            }
          }
          if (effectiveTailFrom > 0 && effectiveTailFrom < session.turns.length) {
            session.applyIncrementalTailRows(effectiveTailFrom, true);
          } else if (effectiveTailFrom === 0) {
            session.rebuildStageRows(true);
          }
        }
      } else if (needsRowSync) {
        session.rebuildStageRows(true);
      }
      if (needsRowSync || loadingOlderChanged) {
        session.commitRevision += 1;
      }

      if (this.activeSession !== null && this.activeSession.key === session.key) {
        this.syncActiveSessionMirrors(session);
      }
      if (this.appliedCallback !== null) {
        const compatDelta: AgentStageDeltaDto = {
          revision: delta.revision,
          host_id: delta.host_id,
          agent: delta.agent,
          replace_from_turn_index: delta.tail_replace_from_turn_index,
          changed_turns: delta.tail_changed_turns,
          total_turn_count: delta.total_turn_count,
          pending_permissions: delta.pending_permissions,
          pending_questions: delta.pending_questions,
          pending_plan_approval: delta.pending_plan_approval,
          session_turn_diffs: delta.session_turn_diffs,
          insights: delta.insights,
          latest_seq: delta.latest_seq,
          reset: false,
          aux_revision: delta.aux_revision,
          aux_unchanged: delta.aux_unchanged,
          window_start_turn_index: delta.window_start_turn_index,
          has_older_turns: delta.has_older_turns,
          has_older_history: delta.has_older_history,
          oldest_loaded_seq: delta.oldest_loaded_seq,
          active_turn_key: delta.active_turn_key
        };
        this.appliedCallback.onDeltaApplied(session, compatDelta, startedConfigWriteSeq);
      }
      return true;
    } finally {
      OrbitPerfProbe.tick('stage.tick', Math.max(0, OrbitPerfProbe.nowUs() - startUs));
    }
  }

  /**
   * Non-blocking history pagination used by `StreamStage` during continuous scrolling:
   * fetches cached turn slices or local-replica/remote older pages off the ArkTS UI thread
   * via N-API `AsyncTask` when available.
   */
  public async loadOlderAsync(session: OrbitStageSession): Promise<number> {
    if (this.bridge === null) {
      return 0;
    }
    if (session.loadingOlder) {
      if (
        session.loadingOlderStartedAtMs > 0 &&
        (Date.now() - session.loadingOlderStartedAtMs) >= ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS
      ) {
        this.resetLoadingOlderState(session);
      } else {
        return 0;
      }
    }
    if (session.windowStartTurnIndex > 0) {
      const reqGen = session.generation;
      const expectedWindowStart = session.windowStartTurnIndex;
      const expectedFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      session.loadingOlder = true;
      session.loadingRemoteOlder = false;
      session.loadingOlderStartedAtMs = Date.now();
      try {
        const start = Math.max(0, expectedWindowStart - ORBIT_STAGE_OLDER_PAGE_SIZE);
        const count = expectedWindowStart - start;
        if (count <= 0) {
          session.loadingOlder = false;
          session.loadingOlderStartedAtMs = 0;
          session.hasOlderTurns = false;
          session.hasOlderHistory = session.hasOlderRemoteHistory;
          return 0;
        }
        const rawJson = this.bridge.agentStageTurnsSliceJsonAsync !== undefined
          ? await this.bridge.agentStageTurnsSliceJsonAsync(
              session.hostId,
              session.agentId,
              start,
              count
            )
          : this.bridge.agentStageTurnsSliceJson(
              session.hostId,
              session.agentId,
              start,
              count
            );
        const curFirstTurnKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
        if (
          reqGen !== session.generation ||
          session.windowStartTurnIndex !== expectedWindowStart ||
          (expectedFirstTurnKey.length > 0 && curFirstTurnKey !== expectedFirstTurnKey)
        ) {
          if (!session.loadingRemoteOlder) {
            session.loadingOlder = false;
            session.loadingOlderStartedAtMs = 0;
          }
          return 0;
        }
        session.loadingOlderStartedAtMs = 0;
        const sliceDtos = JSON.parse(rawJson) as StageTurnDto[];
        return this.applyPrependedTurnSlice(session, sliceDtos, start);
      } catch (err) {
        if (!session.loadingRemoteOlder) {
          session.loadingOlder = false;
          session.loadingOlderStartedAtMs = 0;
        }
        orbitLogWarn('OrbitStageStore', 'agentStageTurnsSliceJsonAsync failed', err as Object);
        return 0;
      }
    }

    if (session.hasOlderRemoteHistory) {
      const reqGen = session.generation;
      session.loadingOlder = true;
      session.loadingRemoteOlder = true;
      session.pendingOlderPrevOldestSeq = session.oldestLoadedSeq;
      session.pendingOlderPrevFirstKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      session.loadingOlderStartedAtMs = Date.now();
      this.armLoadingOlderWatchdog(session, reqGen);
      try {
        const requested = this.bridge.loadOlderAgentTimelineAsync !== undefined
          ? await this.bridge.loadOlderAgentTimelineAsync(
              session.hostId,
              session.agentId,
              ORBIT_STAGE_REMOTE_OLDER_EVENTS
            )
          : this.bridge.loadOlderAgentTimeline(
              session.hostId,
              session.agentId,
              ORBIT_STAGE_REMOTE_OLDER_EVENTS
            );
        if (reqGen !== session.generation) {
          this.resetLoadingOlderState(session);
          return 0;
        }
        if (!requested) {
          this.resetLoadingOlderState(session);
          if (session.oldestLoadedSeq <= 1) {
            session.hasOlderRemoteHistory = false;
            session.hasOlderHistory = session.hasOlderTurns;
          }
        }
      } catch (err) {
        this.resetLoadingOlderState(session);
        orbitLogWarn('OrbitStageStore', 'loadOlderAgentTimelineAsync failed', err as Object);
      }
    } else {
      session.hasOlderHistory = session.hasOlderTurns;
    }
    return 0;
  }

  public loadOlder(session: OrbitStageSession): number {
    if (this.bridge === null) {
      return 0;
    }
    if (session.loadingOlder) {
      if (
        session.loadingOlderStartedAtMs > 0 &&
        (Date.now() - session.loadingOlderStartedAtMs) >= ORBIT_STAGE_LOADING_OLDER_TIMEOUT_MS
      ) {
        this.resetLoadingOlderState(session);
      } else {
        return 0;
      }
    }
    if (session.windowStartTurnIndex > 0) {
      session.loadingOlder = true;
      try {
        const start = Math.max(0, session.windowStartTurnIndex - ORBIT_STAGE_OLDER_PAGE_SIZE);
        const count = session.windowStartTurnIndex - start;
        if (count <= 0) {
          this.resetLoadingOlderState(session);
          session.hasOlderTurns = false;
          session.hasOlderHistory = session.hasOlderRemoteHistory;
          return 0;
        }
        const rawJson = this.bridge.agentStageTurnsSliceJson(
          session.hostId,
          session.agentId,
          start,
          count
        );
        const sliceDtos = JSON.parse(rawJson) as StageTurnDto[];
        return this.applyPrependedTurnSlice(session, sliceDtos, start);
      } catch (err) {
        this.resetLoadingOlderState(session);
        orbitLogWarn('OrbitStageStore', 'agentStageTurnsSliceJson failed', err as Object);
        return 0;
      }
    }

    if (session.hasOlderRemoteHistory) {
      const reqGen = session.generation;
      session.loadingOlder = true;
      session.loadingRemoteOlder = true;
      session.pendingOlderPrevOldestSeq = session.oldestLoadedSeq;
      session.pendingOlderPrevFirstKey = session.turns.length > 0 ? session.turns[0].turnKey : '';
      session.loadingOlderStartedAtMs = Date.now();
      try {
        const requested = this.bridge.loadOlderAgentTimeline(
          session.hostId,
          session.agentId,
          ORBIT_STAGE_REMOTE_OLDER_EVENTS
        );
        if (!requested) {
          this.resetLoadingOlderState(session);
          if (session.oldestLoadedSeq <= 1) {
            session.hasOlderRemoteHistory = false;
            session.hasOlderHistory = session.hasOlderTurns;
          }
        } else {
          this.armLoadingOlderWatchdog(session, reqGen);
        }
      } catch (err) {
        this.resetLoadingOlderState(session);
        orbitLogWarn('OrbitStageStore', 'loadOlderAgentTimeline failed', err as Object);
      }
    } else {
      session.hasOlderHistory = session.hasOlderTurns;
    }
    return 0;
  }

  private async fetchDeltaInternal(
    session: OrbitStageSession,
    limit: number,
    forceFull: boolean,
    reason: OrbitStageFetchReason,
    bypassScrollDeferral: boolean = false
  ): Promise<boolean> {
    if (this.bridge === null) {
      return false;
    }
    if (
      !forceFull &&
      this.inFlightSessionByKey.get(session.key) === session &&
      this.inFlightGenByKey.get(session.key) === session.generation
    ) {
      this.pendingRefetchByKey.add(session.key);
      const existingPromise = this.inFlightPromiseByKey.get(session.key);
      if (existingPromise !== undefined) {
        return await existingPromise;
      }
      return false;
    }

    if (forceFull) {
      this.clearPendingRefetchTimer(session.key);
    }
    const reqGeneration = session.generation;
    const sinceRevision = forceFull ? 0 : session.revision;
    const boundedLimit = limit > 0 ? limit : this.currentTailLimit;
    if (
      !forceFull &&
      !bypassScrollDeferral &&
      session.revision > 0 &&
      !session.loadingRemoteOlder &&
      this.scrollDeferredKeys.has(session.key)
    ) {
      const prevQueued = this.scrollDeferredLimitByKey.get(session.key) ?? 0;
      this.scrollDeferredLimitByKey.set(session.key, Math.max(prevQueued, boundedLimit));
      if (!this.scrollDeferTimerByKey.has(session.key)) {
        const key = session.key;
        const timerId = setTimeout((): void => {
          this.scrollDeferTimerByKey.delete(key);
          const flushedLimit = this.scrollDeferredLimitByKey.get(key) ?? this.currentTailLimit;
          this.scrollDeferredLimitByKey.delete(key);
          const live = this.sessionByKey.get(key);
          if (
            live === undefined ||
            live !== session ||
            live.generation !== reqGeneration ||
            this.inFlightGenByKey.has(key)
          ) {
            return;
          }
          this.fetchDeltaInternal(live, flushedLimit, false, 'incremental', true).catch((err: Object): void => {
            orbitLogWarn('OrbitStageStore', 'Deferred stage refetch failed', err);
          });
        }, ORBIT_STAGE_SCROLL_DEFER_MAX_MS);
        this.scrollDeferTimerByKey.set(key, timerId);
      }
      return false;
    }
    // Desktop-parity window preservation:
    // - On initial load (`sinceRevision === 0`) or explicit full reload, cap to the tail window.
    // - Once the user has scrolled all the way to local index 0 (`windowStartTurnIndex === 0`),
    //   pass `turn_limit: null` so a prepend reset returns all `[0..total]` turns without discarding
    //   the older turns the user is reading.
    // - While reading an expanded local tail slice (`windowStartTurnIndex > 0` — INCLUDING while a
    //   local `agentStageTurnsSliceJsonAsync` fetch is in flight!), keep the request strictly
    //   windowed (`since_window_start_turn_index = windowStartTurnIndex`) so concurrent live tail
    //   streaming NEVER triggers a full reset or `gap_recovery` wipe / duplicate-turn race!
    const preserveFullLoadedHistory =
      !forceFull &&
      session.revision > 0 &&
      session.windowStartTurnIndex === 0;
    const effectiveTurnLimit: number | null = preserveFullLoadedHistory
      ? null
      : (
          !forceFull && session.revision > 0 && session.turns.length > boundedLimit
            ? session.turns.length
            : boundedLimit
        );
    const req: AgentStageDeltaRequestDto = {
      host_id: session.hostId,
      agent_id: session.agentId,
      since_revision: sinceRevision,
      since_aux_revision:
        (forceFull || session.revision === 0 || session.sessionDiffsStale) ? null : session.auxRevision,
      turn_limit: effectiveTurnLimit,
      since_window_start_turn_index:
        (forceFull || session.revision === 0 || preserveFullLoadedHistory)
          ? null
          : session.windowStartTurnIndex
    };

    if (sinceRevision === 0) {
      if (reason === 'reload' || reason === 'resync' || reason === 'gap_recovery' || reason === 'initial') {
        OrbitPerfProbe.count('stage.delta.since_zero.reload');
      } else {
        OrbitPerfProbe.count('stage.delta.since_zero.unexpected');
      }
    }

    this.inFlightGenByKey.set(session.key, reqGeneration);
    this.inFlightSessionByKey.set(session.key, session);
    const canTryPrependDelta =
      !forceFull &&
      session.revision > 0 &&
      session.windowStartTurnIndex === 0 &&
      session.loadingRemoteOlder &&
      session.turns.length > 0 &&
      this.bridge.agentStagePrependDeltaJsonAsync !== undefined;
    const omitSessionDiffs = session.loadingRemoteOlder;
    const startedConfigWriteSeq =
      this.appliedCallback !== null && this.appliedCallback.getAgentConfigWriteSeq !== undefined
        ? this.appliedCallback.getAgentConfigWriteSeq(session.hostId, session.agentId)
        : -1;
    const runPromise = (async (): Promise<boolean> => {
      try {
        if (this.bridge === null) {
          return false;
        }
        if (canTryPrependDelta && this.bridge.agentStagePrependDeltaJsonAsync !== undefined) {
          const prependReq: AgentStagePrependRequestDto = {
            host_id: session.hostId,
            agent_id: session.agentId,
            since_revision: sinceRevision,
            since_aux_revision:
              (!omitSessionDiffs && session.sessionDiffsStale) ? null : session.auxRevision,
            known_first_turn_key: session.turns[0].turnKey,
            known_second_turn_key: session.turns.length > 1 ? session.turns[1].turnKey : '',
            known_tail_turn_key: session.turns[session.turns.length - 1].turnKey,
            known_turn_count: session.turns.length,
            known_latest_seq: session.latestSeq,
            omit_session_diffs: omitSessionDiffs
          };
          const prependRaw = await this.bridge.agentStagePrependDeltaJsonAsync(
            JSON.stringify(prependReq)
          );
          if (reqGeneration !== session.generation) {
            return false;
          }
          const prependDelta = JSON.parse(prependRaw) as AgentStagePrependDeltaDto;
          if (!prependDelta.fallback_full) {
            if (prependDelta.aux_unchanged === true) {
              OrbitPerfProbe.recordBytes('stage.delta.aux_unchanged', prependRaw.length);
            }
            return this.applyPrependDelta(
              session,
              prependDelta,
              reqGeneration,
              omitSessionDiffs,
              startedConfigWriteSeq
            );
          }
        }
        const rawJson = await this.bridge.agentStageDeltaByRequestJsonAsync(JSON.stringify(req));
        if (reqGeneration !== session.generation) {
          return false;
        }
        const delta = JSON.parse(rawJson) as AgentStageDeltaDto;
        if (delta.aux_unchanged === true) {
          OrbitPerfProbe.recordBytes('stage.delta.aux_unchanged', rawJson.length);
        }
        return this.applyDelta(session, delta, reqGeneration, startedConfigWriteSeq);
      } catch (err) {
        orbitLogWarn('OrbitStageStore', 'agentStageDeltaByRequestJsonAsync failed', err as Object);
        return false;
      } finally {
        if (
          this.inFlightSessionByKey.get(session.key) === session &&
          this.inFlightGenByKey.get(session.key) === reqGeneration
        ) {
          this.inFlightGenByKey.delete(session.key);
          this.inFlightSessionByKey.delete(session.key);
          this.inFlightPromiseByKey.delete(session.key);
        }
        if (this.pendingRefetchByKey.has(session.key) && !this.inFlightGenByKey.has(session.key)) {
          this.pendingRefetchByKey.delete(session.key);
          const live = this.sessionByKey.get(session.key);
          if (live !== undefined && live === session && live.generation === reqGeneration) {
            this.scheduleCoalescedRefetch(live, boundedLimit);
          }
        }
      }
    })();
    if (
      this.inFlightSessionByKey.get(session.key) === session &&
      this.inFlightGenByKey.get(session.key) === reqGeneration
    ) {
      this.inFlightPromiseByKey.set(session.key, runPromise);
    }
    return await runPromise;
  }

  private syncActiveSessionMirrors(session: OrbitStageSession): void {
    if (this.activeRevision !== session.revision) {
      this.activeRevision = session.revision;
    }
    if (this.activeCommitRevision !== session.commitRevision) {
      this.activeCommitRevision = session.commitRevision;
    }
    if (this.activeAuxRevision !== session.auxRevision) {
      this.activeAuxRevision = session.auxRevision;
    }
    if (this.activePendingPlanApproval !== session.pendingPlanApproval) {
      this.activePendingPlanApproval = session.pendingPlanApproval;
    }
    if (this.activeTurnKey !== session.activeTurnKey) {
      this.activeTurnKey = session.activeTurnKey;
    }
  }

  private evictOldestSessionsIfNeeded(): void {
    while (this.sessionByKey.size > MAX_CACHED_STAGE_SESSIONS) {
      const activeKey = this.activeSession !== null ? this.activeSession.key : '';
      let oldestKey = '';
      let oldestOrder = Number.MAX_SAFE_INTEGER;
      this.sessionByKey.forEach((sess: OrbitStageSession, k: string): void => {
        if (k !== activeKey && !this.isSessionPinned(k) && sess.lastAccessOrder < oldestOrder) {
          oldestOrder = sess.lastAccessOrder;
          oldestKey = k;
        }
      });
      if (oldestKey.length === 0) {
        break;
      }
      const evicted = this.sessionByKey.get(oldestKey);
      this.sessionByKey.delete(oldestKey);
      if (evicted !== undefined) {
        this.releaseSessionResources(evicted);
      } else {
        this.clearLoadingOlderWatchdog(oldestKey);
        this.clearInFlightForKey(oldestKey);
      }
    }
  }
}
