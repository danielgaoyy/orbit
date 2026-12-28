import { TurnFoldHintDto, WorkSummaryClauseDto } from '../OrbitTypes';
import { orbitLogWarn } from '../OrbitLogger';
import { OrbitTokens } from '../../theme/OrbitTokens';
import {
  OrbitLiveSegmentModel,
  OrbitRichBlockModel,
  OrbitStageTurnModel,
  OrbitTimelineItemModel
} from './OrbitStageModels';
import {
  countTrailingUnrecoveredFailures,
  filterVisibleDisplaySegments,
  isLiveCompactionSegment,
  isThoughtOnlyStepGroup,
  resolveEffectiveWorkDurationMs,
  resolveTurnFooterModel
} from '../../components/stage/StageFoldLogic';

/**
 * Fine-grained typed row kinds for the virtualized conversation `List` (`Repeat.templateId`).
 * Breaking whole-turn monoliths into individual typed rows drops per-`ListItem` node count from
 * 400–2,000+ nodes down to 2–12 nodes and unlocks ArkUI `@ReusableV2` template recycling at 120Hz.
 */
export const ORBIT_STAGE_PREFETCH_MIN_ROWS: number = 6;
export const ORBIT_STAGE_PREFETCH_MAX_ROWS: number = 14;
export const ORBIT_STAGE_PREFETCH_FALLBACK_ROWS: number = 8;

/**
 * Computes the ~1-screen older-history prefetch threshold in flattened stage rows from the
 * currently visible viewport span `[firstVisibleIndex..lastVisibleIndex]`.
 */
export function computeOlderPrefetchThresholdRows(
  firstVisibleIndex: number,
  lastVisibleIndex: number
): number {
  const visibleSpan = lastVisibleIndex >= firstVisibleIndex
    ? (lastVisibleIndex - firstVisibleIndex + 1)
    : ORBIT_STAGE_PREFETCH_FALLBACK_ROWS;
  return Math.min(ORBIT_STAGE_PREFETCH_MAX_ROWS, Math.max(ORBIT_STAGE_PREFETCH_MIN_ROWS, visibleSpan));
}

export type OrbitStageRowKind =
  | 'user_prompt'
  | 'agent_msg'
  | 'step_group'
  | 'md_plain'
  | 'md_rich'
  | 'md_code'
  | 'md_table'
  | 'md_media'
  | 'notice_divider'
  | 'turn_meta';

export type OrbitNoticeDividerSubKind = 'notice' | 'compaction' | 'compacting' | 'wakeup' | 'working';

function timelineItemRefsEqual(
  a: OrbitTimelineItemModel[],
  b: OrbitTimelineItemModel[]
): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

const EMPTY_STEP_ITEMS: OrbitTimelineItemModel[] = [];
export const EMPTY_WORK_SUMMARY_CLAUSES: WorkSummaryClauseDto[] = [];

function rowWorkSummaryClausesEqual(
  a: WorkSummaryClauseDto[],
  b: WorkSummaryClauseDto[]
): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (
      a[i].kind !== b[i].kind ||
      a[i].count !== b[i].count ||
      (a[i].target ?? null) !== (b[i].target ?? null) ||
      (a[i].failed === true) !== (b[i].failed === true)
    ) {
      return false;
    }
  }
  return true;
}

@ObservedV2
export class OrbitStageRow {
  readonly rowKey: string;
  readonly kind: OrbitStageRowKind;
  turnKey: string;
  @Trace topMarginVp: number = 0;
  @Trace isTurnActive: boolean = false;
  @Trace isLastTurn: boolean = false;

  // Linked live @ObservedV2 models (streaming updates mutate inside these without replacing the row;
  // @Trace guarantees reactivity if syncFrom ever rebinds a reference in place)
  @Trace turn: OrbitStageTurnModel;
  @Trace segment: OrbitLiveSegmentModel | null = null;
  @Trace item: OrbitTimelineItemModel | null = null;
  @Trace block: OrbitRichBlockModel | null = null;

  // Step-group precomputed display metadata (zero recomputation inside build())
  @Trace stepDisclosureMode: string = 'activity'; // 'worked' | 'activity'
  @Trace stepIsActive: boolean = false;
  @Trace stepIsTrailingLatest: boolean = false;
  @Trace stepAutoOpenForError: boolean = false;
  @Trace stepUnrecoveredFailureCount: number = 0;
  @Trace stepWorkSummaryLabel: string = '';
  // Kept non-`@Trace` like `stepItems` to avoid per-row ArkUI V2 `ArrayProxy` allocations;
  // `@Trace stepWorkSummaryClausesVersion` triggers re-render whenever clause content changes.
  stepWorkSummaryClauses: WorkSummaryClauseDto[] = EMPTY_WORK_SUMMARY_CLAUSES;
  @Trace stepWorkSummaryClausesVersion: number = 0;
  @Trace stepWorkSummaryLiveLabel: string = '';
  @Trace stepWorkSummaryIncludesFailure: boolean = false;
  @Trace stepWorkDurationMs: number = 0;
  @Trace stepThoughtDurationMs: number = 0;
  @Trace stepStartedAtMs: number = 0;
  @Trace stepIsThoughtOnly: boolean = false;
  @Trace stepCanExpandCollapsed: boolean = true;
  @Trace stepHasUnrecoveredFailure: boolean = false;
  // Kept non-`@Trace` to avoid allocating an ArkUI V2 `ArrayProxy` on every non-step row;
  // `@Trace stepItemsVersion` invalidates `StageStepGroupRow` whenever step items change.
  stepItems: OrbitTimelineItemModel[] = EMPTY_STEP_ITEMS;
  @Trace stepItemsVersion: number = 0;
  @Trace stepFoldHint: TurnFoldHintDto | null = null;

  // Notice / divider / stall / working metadata
  @Trace dividerSubKind: OrbitNoticeDividerSubKind = 'notice';
  @Trace dividerLabel: string = '';
  @Trace noticeLevel: string = '';
  @Trace noticeMessage: string = '';

  // Turn meta (StageChangesBar + TurnFooter) precomputed metadata
  @Trace showChangesBar: boolean = false;
  @Trace showFooter: boolean = false;
  @Trace footerReplyText: string = '';
  @Trace footerForkUpToSeq: number | null = null;
  @Trace footerShowFork: boolean = false;
  @Trace footerCompletedAtMs: number = 0;

  // Plain fallback text for assistant messages that have not yet produced parsed blocks
  @Trace fallbackText: string = '';

  constructor(rowKey: string, kind: OrbitStageRowKind, turn: OrbitStageTurnModel) {
    this.rowKey = rowKey;
    this.kind = kind;
    this.turnKey = turn.turnKey;
    this.turn = turn;
  }

  public syncFrom(other: OrbitStageRow): void {
    this.turnKey = other.turnKey;
    if (this.turn !== other.turn) {
      this.turn = other.turn;
    }
    if (this.segment !== other.segment) {
      this.segment = other.segment;
    }
    if (this.item !== other.item) {
      this.item = other.item;
    }
    if (this.block !== other.block) {
      this.block = other.block;
    }

    if (this.topMarginVp !== other.topMarginVp) {
      this.topMarginVp = other.topMarginVp;
    }
    if (this.isTurnActive !== other.isTurnActive) {
      this.isTurnActive = other.isTurnActive;
    }
    if (this.isLastTurn !== other.isLastTurn) {
      this.isLastTurn = other.isLastTurn;
    }
    if (this.kind === 'step_group') {
      if (this.stepDisclosureMode !== other.stepDisclosureMode) {
        this.stepDisclosureMode = other.stepDisclosureMode;
      }
      if (this.stepIsActive !== other.stepIsActive) {
        this.stepIsActive = other.stepIsActive;
      }
      if (this.stepIsTrailingLatest !== other.stepIsTrailingLatest) {
        this.stepIsTrailingLatest = other.stepIsTrailingLatest;
      }
      if (this.stepAutoOpenForError !== other.stepAutoOpenForError) {
        this.stepAutoOpenForError = other.stepAutoOpenForError;
      }
      if (this.stepUnrecoveredFailureCount !== other.stepUnrecoveredFailureCount) {
        this.stepUnrecoveredFailureCount = other.stepUnrecoveredFailureCount;
      }
      if (this.stepWorkSummaryLabel !== other.stepWorkSummaryLabel) {
        this.stepWorkSummaryLabel = other.stepWorkSummaryLabel;
      }
      if (!rowWorkSummaryClausesEqual(this.stepWorkSummaryClauses, other.stepWorkSummaryClauses)) {
        this.stepWorkSummaryClauses = other.stepWorkSummaryClauses;
        this.stepWorkSummaryClausesVersion += 1;
      }
      if (this.stepWorkSummaryLiveLabel !== other.stepWorkSummaryLiveLabel) {
        this.stepWorkSummaryLiveLabel = other.stepWorkSummaryLiveLabel;
      }
      if (this.stepWorkSummaryIncludesFailure !== other.stepWorkSummaryIncludesFailure) {
        this.stepWorkSummaryIncludesFailure = other.stepWorkSummaryIncludesFailure;
      }
      if (this.stepWorkDurationMs !== other.stepWorkDurationMs) {
        this.stepWorkDurationMs = other.stepWorkDurationMs;
      }
      if (this.stepThoughtDurationMs !== other.stepThoughtDurationMs) {
        this.stepThoughtDurationMs = other.stepThoughtDurationMs;
      }
      if (this.stepStartedAtMs !== other.stepStartedAtMs) {
        this.stepStartedAtMs = other.stepStartedAtMs;
      }
      if (this.stepIsThoughtOnly !== other.stepIsThoughtOnly) {
        this.stepIsThoughtOnly = other.stepIsThoughtOnly;
      }
      if (this.stepCanExpandCollapsed !== other.stepCanExpandCollapsed) {
        this.stepCanExpandCollapsed = other.stepCanExpandCollapsed;
      }
      if (this.stepHasUnrecoveredFailure !== other.stepHasUnrecoveredFailure) {
        this.stepHasUnrecoveredFailure = other.stepHasUnrecoveredFailure;
      }
      if (!timelineItemRefsEqual(this.stepItems, other.stepItems)) {
        this.stepItems = other.stepItems;
        this.stepItemsVersion += 1;
      } else if (this.stepItemsVersion !== other.stepItemsVersion && other.stepItemsVersion > 0) {
        this.stepItems = other.stepItems;
        this.stepItemsVersion = other.stepItemsVersion;
      }
      if (this.stepFoldHint !== other.stepFoldHint) {
        this.stepFoldHint = other.stepFoldHint;
      }
    } else if (this.kind === 'notice_divider') {
      if (this.dividerSubKind !== other.dividerSubKind) {
        this.dividerSubKind = other.dividerSubKind;
      }
      if (this.dividerLabel !== other.dividerLabel) {
        this.dividerLabel = other.dividerLabel;
      }
      if (this.noticeLevel !== other.noticeLevel) {
        this.noticeLevel = other.noticeLevel;
      }
      if (this.noticeMessage !== other.noticeMessage) {
        this.noticeMessage = other.noticeMessage;
      }
    } else if (this.kind === 'turn_meta') {
      if (this.showChangesBar !== other.showChangesBar) {
        this.showChangesBar = other.showChangesBar;
      }
      if (this.showFooter !== other.showFooter) {
        this.showFooter = other.showFooter;
      }
      if (this.footerReplyText !== other.footerReplyText) {
        this.footerReplyText = other.footerReplyText;
      }
      if (this.footerForkUpToSeq !== other.footerForkUpToSeq) {
        this.footerForkUpToSeq = other.footerForkUpToSeq;
      }
      if (this.footerShowFork !== other.footerShowFork) {
        this.footerShowFork = other.footerShowFork;
      }
      if (this.footerCompletedAtMs !== other.footerCompletedAtMs) {
        this.footerCompletedAtMs = other.footerCompletedAtMs;
      }
    } else if (this.kind === 'md_plain') {
      if (this.fallbackText !== other.fallbackText) {
        this.fallbackText = other.fallbackText;
      }
    }
  }

  public cloneWithRowKey(nextRowKey: string): OrbitStageRow {
    const cloned = new OrbitStageRow(nextRowKey, this.kind, this.turn);
    cloned.syncFrom(this);
    return cloned;
  }
}

/**
 * Guarantees every `OrbitStageRow` in `rows` has a strictly unique `${rowKey}#${kind}` composite
 * key (also avoiding any keys in optional `reservedKeys`), preventing ArkUI `LazyForEach`
 * `Use repeat key` recycling corruption even on malformed or legacy provider timelines.
 * Returns the number of rows disambiguated (0 in all normal well-formed timelines).
 */
export function ensureStageRowListUniqueKeys(
  rows: OrbitStageRow[],
  reservedKeys?: Set<string>
): number {
  const seen: Set<string> = new Set<string>();
  let fixedCount = 0;
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i];
    const composite = `${row.rowKey}#${row.kind}`;
    const collides = seen.has(composite) || (reservedKeys !== undefined && reservedKeys.has(composite));
    if (!collides) {
      seen.add(composite);
      continue;
    }
    let suffix = 2;
    let candidateKey = `${row.rowKey}~d${suffix}`;
    let candidateComposite = `${candidateKey}#${row.kind}`;
    while (
      seen.has(candidateComposite) ||
      (reservedKeys !== undefined && reservedKeys.has(candidateComposite))
    ) {
      suffix += 1;
      candidateKey = `${row.rowKey}~d${suffix}`;
      candidateComposite = `${candidateKey}#${row.kind}`;
    }
    if (fixedCount < 4) {
      orbitLogWarn(
        'OrbitStageRows',
        `Disambiguated duplicate stage row key at idx=${i}: ${composite} -> ${candidateKey}`
      );
    }
    rows[i] = row.cloneWithRowKey(candidateKey);
    seen.add(candidateComposite);
    fixedCount += 1;
  }
  return fixedCount;
}

function classifyMarkdownBlockRowKind(blk: OrbitRichBlockModel): OrbitStageRowKind {
  if (blk.kind === 'code_block') {
    return blk.diagramKind.length > 0 ? 'md_media' : 'md_code';
  }
  if (blk.kind === 'table') {
    return 'md_table';
  }
  if (blk.kind === 'math_block' || blk.kind === 'media' || blk.kind === 'horizontal_rule') {
    return 'md_media';
  }
  if (
    blk.isPlainSingleSpan &&
    (blk.kind === 'paragraph' || blk.kind === 'heading' || blk.kind === 'list_item' || blk.kind === 'block_quote')
  ) {
    return 'md_plain';
  }
  return 'md_rich';
}

function resolveBlockGapVp(blocks: OrbitRichBlockModel[], idx: number): number {
  if (idx <= 0 || idx >= blocks.length) {
    return 0;
  }
  const blk = blocks[idx];
  const prev = blocks[idx - 1];
  if (blk.kind === 'heading') {
    return blk.level <= 2 ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD;
  }
  if (blk.kind === 'list_item') {
    return prev.kind === 'list_item' ? 6 : OrbitTokens.SPACE_SM;
  }
  if (blk.kind === 'paragraph') {
    return prev.kind === 'heading' ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_MD;
  }
  return OrbitTokens.SPACE_MD;
}

function isTurnWorkedOnlyFoldableSettled(
  turn: OrbitStageTurnModel,
  isTurnActive: boolean,
  preFilteredVisibleSegs?: OrbitLiveSegmentModel[]
): boolean {
  if (isTurnActive) {
    return false;
  }
  if (turn.foldHint !== null) {
    return turn.foldHint.is_worked_only_foldable;
  }
  const segs = preFilteredVisibleSegs !== undefined
    ? preFilteredVisibleSegs
    : filterVisibleDisplaySegments(turn.displaySegments);
  if (segs.length < 2) {
    return false;
  }
  const lastSeg = segs[segs.length - 1];
  if (
    lastSeg.kind !== 'assistant_message' ||
    lastSeg.item === null ||
    lastSeg.item.rawText.trim().length === 0
  ) {
    return false;
  }
  let totalActions = 0;
  for (let i = 0; i < segs.length - 1; i++) {
    if (segs[i].kind !== 'step_group') {
      return false;
    }
    totalActions += segs[i].actionSteps;
  }
  return totalActions > 0;
}

function resolveCombinedWorkedSteps(turn: OrbitStageTurnModel): OrbitTimelineItemModel[] {
  if (turn.foldedSteps.length > 0) {
    return turn.foldedSteps;
  }
  const segs = turn.displaySegments;
  const combined: OrbitTimelineItemModel[] = [];
  for (let i = 0; i < segs.length - 1; i++) {
    if (segs[i].kind === 'step_group') {
      const items = segs[i].items;
      for (let j = 0; j < items.length; j++) {
        combined.push(items[j]);
      }
    }
  }
  return combined;
}

function resolveWorkedFinalReplyItem(turn: OrbitStageTurnModel): OrbitTimelineItemModel | null {
  if (turn.terminalReply !== null) {
    return turn.terminalReply;
  }
  const segs = turn.displaySegments;
  for (let i = segs.length - 1; i >= 0; i--) {
    if (segs[i].kind === 'assistant_message' && segs[i].item !== null) {
      return segs[i].item;
    }
  }
  return null;
}

function resolveTurnEffectiveWorkedDurationMs(turn: OrbitStageTurnModel): number {
  if (turn.effectiveWorkDurationMs >= 1000) {
    return turn.effectiveWorkDurationMs;
  }
  const base = resolveEffectiveWorkDurationMs(
    turn.workDurationMs,
    turn.turnDurationMs,
    turn.startedAtMs,
    turn.completedAtMs
  );
  if (base >= 1000) {
    return base;
  }
  let segWorkSum = 0;
  const segs = turn.displaySegments;
  for (let i = 0; i < segs.length; i++) {
    if (segs[i].kind === 'step_group') {
      segWorkSum += segs[i].workDurationMs;
    }
  }
  return segWorkSum >= 1000 ? segWorkSum : 0;
}

function isSegmentGroupActive(
  visibleSegs: OrbitLiveSegmentModel[],
  seg: OrbitLiveSegmentModel,
  segIndex: number,
  isTurnActive: boolean
): boolean {
  if (!isTurnActive || seg.hasFollowingContent) {
    return false;
  }
  const isLastSeg = segIndex === visibleSegs.length - 1;
  const isTrailingFailedGroup = !seg.isRunning && seg.unrecoveredFailureCount > 0;
  return seg.isRunning || (isLastSeg && !isTrailingFailedGroup);
}

export class OrbitStageRowsDataSource implements IDataSource {
  private readonly rows: OrbitStageRow[];
  private readonly listeners: DataChangeListener[] = [];

  constructor(rows: OrbitStageRow[]) {
    this.rows = rows;
  }

  public totalCount(): number {
    return this.rows.length;
  }

  public getData(index: number): OrbitStageRow {
    return this.rows[index];
  }

  public registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  public unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  public notifyAdd(index: number, count: number): void {
    if (count <= 0 || this.listeners.length === 0) {
      return;
    }
    const ops: DataOperation[] = [{
      type: DataOperationType.ADD,
      index: index,
      count: count
    }];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDatasetChange(ops);
    }
  }

  public notifyDelete(index: number, count: number): void {
    if (count <= 0 || this.listeners.length === 0) {
      return;
    }
    const ops: DataOperation[] = [{
      type: DataOperationType.DELETE,
      index: index,
      count: count
    }];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDatasetChange(ops);
    }
  }

  public notifyReload(): void {
    if (this.listeners.length === 0) {
      return;
    }
    const ops: DataOperation[] = [{
      type: DataOperationType.RELOAD
    }];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDatasetChange(ops);
    }
  }
}

function appendAssistantReplyRows(
  out: OrbitStageRow[],
  turn: OrbitStageTurnModel,
  item: OrbitTimelineItemModel,
  firstRowTopGapVp: number,
  isTurnActive: boolean,
  isLastTurn: boolean
): void {
  const blocks = item.blocks;
  if (blocks.length > 0) {
    for (let bIdx = 0; bIdx < blocks.length; bIdx++) {
      const blk = blocks[bIdx];
      const rowKind = classifyMarkdownBlockRowKind(blk);
      // Key by globally unique `(itemKey, blockKey)` rather than `turn.turnKey` so synthetic
      // `turn-init-*` boundary merges during older-history pagination preserve row identity and
      // keep `List.maintainVisibleContentPosition(true)` anchored without tearing down visible rows.
      const row = new OrbitStageRow(
        `msg:${item.itemKey}:${blk.blockKey}`,
        rowKind,
        turn
      );
      row.item = item;
      row.block = blk;
      row.isTurnActive = isTurnActive;
      row.isLastTurn = isLastTurn;
      row.topMarginVp = bIdx === 0 ? firstRowTopGapVp : resolveBlockGapVp(blocks, bIdx);
      out.push(row);
    }
    return;
  }
  const fallback = item.rawText.trim();
  if (fallback.length > 0) {
    const row = new OrbitStageRow(`msg:${item.itemKey}:fallback`, 'md_plain', turn);
    row.item = item;
    row.fallbackText = item.rawText;
    row.isTurnActive = isTurnActive;
    row.isLastTurn = isLastTurn;
    row.topMarginVp = firstRowTopGapVp;
    out.push(row);
  }
}

export interface ProjectTurnRowsOptions {
  turnListIndex: number;
  isTurnActive: boolean;
  isLastTurn: boolean;
  canForkSession: boolean;
  loadingOlderAtTop: boolean;
}

/**
 * Projects a single `OrbitStageTurnModel` into fine-grained virtualizable `OrbitStageRow`s
 * with exact top spacing for `StageRowViews` virtualized rendering.
 */
export function projectTurnToStageRows(
  turn: OrbitStageTurnModel,
  opts: ProjectTurnRowsOptions
): OrbitStageRow[] {
  const out: OrbitStageRow[] = [];
  const turnStartGapVp = opts.turnListIndex === 0
    ? (opts.loadingOlderAtTop ? 0 : OrbitTokens.SPACE_SM)
    : OrbitTokens.SPACE_SECTION;

  let hasEmittedInTurn = false;
  let justEmittedPrompt = false;

  const nextTopGap = (): number => {
    if (!hasEmittedInTurn) {
      return turnStartGapVp;
    }
    if (justEmittedPrompt) {
      return OrbitTokens.SPACE_MD;
    }
    return OrbitTokens.SPACE_SM;
  };

  const pushRow = (row: OrbitStageRow, isPrompt: boolean = false): void => {
    row.topMarginVp = nextTopGap();
    row.isTurnActive = opts.isTurnActive;
    row.isLastTurn = opts.isLastTurn;
    out.push(row);
    hasEmittedInTurn = true;
    justEmittedPrompt = isPrompt;
  };

  // 1. Opener: UserPrompt or AgentMessage
  if (turn.userPrompt !== null) {
    const promptRow = new OrbitStageRow(`${turn.turnKey}:prompt`, 'user_prompt', turn);
    promptRow.item = turn.userPrompt;
    pushRow(promptRow, true);
  } else if (turn.agentMessage !== null) {
    const amRow = new OrbitStageRow(`am:${turn.agentMessage.itemKey}`, 'agent_msg', turn);
    amRow.item = turn.agentMessage;
    pushRow(amRow, false);
  }

  const effectiveWorkMs = resolveTurnEffectiveWorkedDurationMs(turn);

  // 2. Body: Display segments (or Legacy fallback)
  if (turn.displaySegments.length > 0 || opts.isTurnActive) {
    const visibleSegs = filterVisibleDisplaySegments(turn.displaySegments);
    const workedFoldable = isTurnWorkedOnlyFoldableSettled(turn, opts.isTurnActive, visibleSegs);
    const combinedWorked = workedFoldable ? resolveCombinedWorkedSteps(turn) : [];
    const workedReply = workedFoldable ? resolveWorkedFinalReplyItem(turn) : null;

    if (workedFoldable && combinedWorked.length > 0 && workedReply !== null) {
      const failCount = countTrailingUnrecoveredFailures(combinedWorked);
      // Anchor worked step row to the stable `workedReply.itemKey` rather than `turn.turnKey`
      // so `turn-init-*` boundary merges preserve row identity and emit a pure head `ADD`.
      const stepRow = new OrbitStageRow(`worked:${workedReply.itemKey}`, 'step_group', turn);
      stepRow.stepDisclosureMode = 'worked';
      stepRow.stepItems = combinedWorked;
      stepRow.stepItemsVersion = turn.structureRevision;
      stepRow.stepFoldHint = turn.foldHint;
      stepRow.stepIsActive = false;
      stepRow.stepIsTrailingLatest = false;
      stepRow.stepUnrecoveredFailureCount = failCount;
      stepRow.stepAutoOpenForError = turn.hasUnrecoveredError && failCount > 0;
      stepRow.stepWorkSummaryLabel = turn.workSummaryLabel;
      stepRow.stepWorkSummaryClauses =
        turn.workSummaryClauses.length > 0 ? turn.workSummaryClauses : EMPTY_WORK_SUMMARY_CLAUSES;
      stepRow.stepWorkSummaryLiveLabel = turn.workSummaryLiveLabel;
      stepRow.stepWorkSummaryIncludesFailure = turn.workSummaryIncludesFailure;
      stepRow.stepWorkDurationMs = effectiveWorkMs;
      stepRow.stepThoughtDurationMs = turn.thoughtDurationMs;
      stepRow.stepStartedAtMs = turn.startedAtMs;
      stepRow.stepIsThoughtOnly = false;
      stepRow.stepCanExpandCollapsed = combinedWorked.length > 0;
      stepRow.stepHasUnrecoveredFailure =
        failCount > 0 ||
        turn.workSummaryIncludesFailure ||
        (turn.foldHint !== null &&
          turn.foldHint.trailing_failure_start !== undefined &&
          turn.foldHint.trailing_failure_start !== null);
      pushRow(stepRow, false);

      const gapBeforeReply = nextTopGap();
      const prevLen = out.length;
      appendAssistantReplyRows(
        out,
        turn,
        workedReply,
        gapBeforeReply,
        opts.isTurnActive,
        opts.isLastTurn
      );
      if (out.length > prevLen) {
        hasEmittedInTurn = true;
        justEmittedPrompt = false;
      }
    } else {
      for (let segIdx = 0; segIdx < visibleSegs.length; segIdx++) {
        const seg = visibleSegs[segIdx];
        if (seg.kind === 'step_group') {
          const active = isSegmentGroupActive(visibleSegs, seg, segIdx, opts.isTurnActive);
          const isLastVisibleSeg = segIdx === visibleSegs.length - 1;
          const failCount = seg.unrecoveredFailureCount > 0
            ? seg.unrecoveredFailureCount
            : countTrailingUnrecoveredFailures(seg.items);
          const stepRow = new OrbitStageRow(`seg:${seg.segKey}`, 'step_group', turn);
          stepRow.segment = seg;
          stepRow.stepDisclosureMode = 'activity';
          stepRow.stepItems = seg.items;
          stepRow.stepItemsVersion = seg.itemsVersion;
          stepRow.stepFoldHint = seg.foldHint;
          stepRow.stepIsActive = active;
          stepRow.stepIsTrailingLatest = opts.isLastTurn && isLastVisibleSeg && !seg.hasFollowingContent;
          stepRow.stepUnrecoveredFailureCount = failCount;
          stepRow.stepAutoOpenForError = !active && !seg.hasFollowingContent && failCount > 0;
          stepRow.stepWorkSummaryLabel =
            seg.summary.length > 0 ? seg.summary : turn.workSummaryLabel;
          const resolvedClauses =
            seg.summaryClauses.length > 0 ? seg.summaryClauses : turn.workSummaryClauses;
          stepRow.stepWorkSummaryClauses =
            resolvedClauses.length > 0 ? resolvedClauses : EMPTY_WORK_SUMMARY_CLAUSES;
          stepRow.stepWorkSummaryLiveLabel =
            seg.liveSummaryLabel.length > 0 ? seg.liveSummaryLabel : turn.workSummaryLiveLabel;
          stepRow.stepWorkSummaryIncludesFailure =
            seg.summary.length > 0
              ? seg.summaryIncludesFailure
              : (failCount > 0 && turn.workSummaryIncludesFailure);
          stepRow.stepWorkDurationMs = seg.workDurationMs > 0 ? seg.workDurationMs : effectiveWorkMs;
          stepRow.stepThoughtDurationMs = seg.thoughtDurationMs;
          stepRow.stepStartedAtMs =
            seg.startedAtMs > 0
              ? seg.startedAtMs
              : (active && turn.trailingActivityStartedAtMs > 0
                  ? turn.trailingActivityStartedAtMs
                  : turn.startedAtMs);
          const thoughtOnly = isThoughtOnlyStepGroup(seg.items);
          stepRow.stepIsThoughtOnly = thoughtOnly;
          stepRow.stepCanExpandCollapsed =
            seg.items.length > 0 &&
            !(thoughtOnly && seg.items.length === 1 && seg.items[0].rawText.trim().length === 0);
          stepRow.stepHasUnrecoveredFailure =
            !active &&
            (failCount > 0 ||
              stepRow.stepWorkSummaryIncludesFailure ||
              (seg.foldHint !== null &&
                seg.foldHint.trailing_failure_start !== undefined &&
                seg.foldHint.trailing_failure_start !== null));
          pushRow(stepRow, false);
        } else if (seg.kind === 'assistant_message' && seg.item !== null) {
          const gap = nextTopGap();
          const prevLen = out.length;
          appendAssistantReplyRows(
            out,
            turn,
            seg.item,
            gap,
            opts.isTurnActive,
            opts.isLastTurn
          );
          if (out.length > prevLen) {
            hasEmittedInTurn = true;
            justEmittedPrompt = false;
          }
        } else if (seg.kind === 'agent_message' && seg.item !== null) {
          const amRow = new OrbitStageRow(`am:${seg.item.itemKey}`, 'agent_msg', turn);
          amRow.segment = seg;
          amRow.item = seg.item;
          pushRow(amRow, false);
        } else if (seg.kind === 'notice' && seg.item !== null) {
          const nRow = new OrbitStageRow(`notice:${seg.item.itemKey}`, 'notice_divider', turn);
          nRow.segment = seg;
          nRow.item = seg.item;
          nRow.dividerSubKind = 'notice';
          nRow.noticeLevel = seg.item.level;
          nRow.noticeMessage = seg.item.rawText;
          pushRow(nRow, false);
        } else if (seg.kind === 'compaction') {
          if (isLiveCompactionSegment(seg.segKey, seg.label)) {
            if (opts.isTurnActive) {
              const cRow = new OrbitStageRow(`seg:${seg.segKey}`, 'notice_divider', turn);
              cRow.segment = seg;
              cRow.dividerSubKind = 'compacting';
              cRow.dividerLabel = seg.label;
              pushRow(cRow, false);
            }
          } else {
            const cRow = new OrbitStageRow(`seg:${seg.segKey}`, 'notice_divider', turn);
            cRow.segment = seg;
            cRow.dividerSubKind = 'compaction';
            cRow.dividerLabel = seg.label;
            pushRow(cRow, false);
          }
        } else if (seg.kind === 'wakeup') {
          const wRow = new OrbitStageRow(`seg:${seg.segKey}`, 'notice_divider', turn);
          wRow.segment = seg;
          wRow.dividerSubKind = 'wakeup';
          wRow.dividerLabel = seg.label;
          pushRow(wRow, false);
        }
      }
    }

    if (visibleSegs.length === 0 && opts.isTurnActive) {
      const workRow = new OrbitStageRow(`${turn.turnKey}:working`, 'notice_divider', turn);
      workRow.dividerSubKind = 'working';
      workRow.dividerLabel = turn.workSummaryLiveLabel;
      pushRow(workRow, false);
    }
  } else {
    // Legacy fallback body when no display_segments exist on an older payload
    if (turn.foldedSteps.length > 0) {
      const failCount = countTrailingUnrecoveredFailures(turn.foldedSteps);
      const stepRow = new OrbitStageRow(`${turn.turnKey}:legacy_steps`, 'step_group', turn);
      stepRow.stepDisclosureMode = isTurnWorkedOnlyFoldableSettled(turn, false) ? 'worked' : 'activity';
      stepRow.stepItems = turn.foldedSteps;
      stepRow.stepItemsVersion = turn.structureRevision;
      stepRow.stepFoldHint = turn.foldHint;
      stepRow.stepIsActive = false;
      stepRow.stepIsTrailingLatest = false;
      stepRow.stepUnrecoveredFailureCount = failCount;
      stepRow.stepAutoOpenForError = turn.hasUnrecoveredError && failCount > 0;
      stepRow.stepWorkSummaryLabel = turn.workSummaryLabel;
      stepRow.stepWorkSummaryClauses =
        turn.workSummaryClauses.length > 0 ? turn.workSummaryClauses : EMPTY_WORK_SUMMARY_CLAUSES;
      stepRow.stepWorkSummaryLiveLabel = turn.workSummaryLiveLabel;
      stepRow.stepWorkSummaryIncludesFailure = turn.workSummaryIncludesFailure;
      stepRow.stepWorkDurationMs = effectiveWorkMs;
      stepRow.stepThoughtDurationMs = turn.thoughtDurationMs;
      stepRow.stepStartedAtMs = turn.startedAtMs;
      const legacyThoughtOnly =
        stepRow.stepDisclosureMode !== 'worked' && isThoughtOnlyStepGroup(turn.foldedSteps);
      stepRow.stepIsThoughtOnly = legacyThoughtOnly;
      stepRow.stepCanExpandCollapsed =
        turn.foldedSteps.length > 0 &&
        !(legacyThoughtOnly &&
          turn.foldedSteps.length === 1 &&
          turn.foldedSteps[0].rawText.trim().length === 0);
      stepRow.stepHasUnrecoveredFailure =
        failCount > 0 ||
        turn.workSummaryIncludesFailure ||
        (turn.foldHint !== null &&
          turn.foldHint.trailing_failure_start !== undefined &&
          turn.foldHint.trailing_failure_start !== null);
      pushRow(stepRow, false);
    }
    for (let cIdx = 0; cIdx < turn.compactions.length; cIdx++) {
      const comp = turn.compactions[cIdx];
      const cRow = new OrbitStageRow(`${turn.turnKey}:comp:${comp.compactionKey}`, 'notice_divider', turn);
      cRow.dividerSubKind = 'compaction';
      cRow.dividerLabel = comp.label;
      pushRow(cRow, false);
    }
    if (turn.terminalReply !== null) {
      const gap = nextTopGap();
      const prevLen = out.length;
      appendAssistantReplyRows(
        out,
        turn,
        turn.terminalReply,
        gap,
        opts.isTurnActive,
        opts.isLastTurn
      );
      if (out.length > prevLen) {
        hasEmittedInTurn = true;
        justEmittedPrompt = false;
      }
    }
    for (let nIdx = 0; nIdx < turn.notices.length; nIdx++) {
      const nItem = turn.notices[nIdx];
      const nRow = new OrbitStageRow(`notice:${nItem.itemKey}`, 'notice_divider', turn);
      nRow.item = nItem;
      nRow.dividerSubKind = 'notice';
      nRow.noticeLevel = nItem.level;
      nRow.noticeMessage = nItem.rawText;
      pushRow(nRow, false);
    }
  }

  // 3. Turn Meta (StageChangesBar + TurnFooter) for settled turns
  const showChanges = !opts.isTurnActive && turn.turnDiffs.length > 0;
  const resolvedFooter = resolveTurnFooterModel(turn, {
    isActive: opts.isTurnActive,
    isLastTurn: opts.isLastTurn,
    canFork: opts.canForkSession && !opts.isTurnActive
  });
  if (showChanges || resolvedFooter !== null) {
    // Anchor `turn_meta` to the turn's last stable content row rather than `turn.turnKey` so
    // `turn-init-*` boundary merges preserve the suffix row identity of Turn 0 intact.
    const metaAnchor = out.length > 0 ? out[out.length - 1].rowKey : turn.turnKey;
    const metaRow = new OrbitStageRow(`meta:${metaAnchor}`, 'turn_meta', turn);
    metaRow.showChangesBar = showChanges;
    metaRow.showFooter = resolvedFooter !== null;
    if (resolvedFooter !== null) {
      metaRow.footerReplyText = resolvedFooter.replyText;
      metaRow.footerForkUpToSeq = resolvedFooter.forkUpToSeq;
      metaRow.footerShowFork = resolvedFooter.showFork;
      metaRow.footerCompletedAtMs = resolvedFooter.completedAtMs;
    }
    pushRow(metaRow, false);
  }

  ensureStageRowListUniqueKeys(out);
  return out;
}

const ROW_SPLICE_CHUNK_SIZE: number = 1024;

/**
 * Inserts `items` into `target` at `startIndex` in bounded chunks to prevent call-stack
 * overflow (`RangeError`) on very large un-windowed conversations.
 */
export function spliceInsertStageRows(
  target: OrbitStageRow[],
  startIndex: number,
  items: OrbitStageRow[]
): void {
  const count = items.length;
  if (count === 0) {
    return;
  }
  if (count <= ROW_SPLICE_CHUNK_SIZE) {
    target.splice(startIndex, 0, ...items);
    return;
  }
  for (let offset = 0; offset < count; offset += ROW_SPLICE_CHUNK_SIZE) {
    const end = Math.min(offset + ROW_SPLICE_CHUNK_SIZE, count);
    const chunk: OrbitStageRow[] = items.slice(offset, end);
    target.splice(startIndex + offset, 0, ...chunk);
  }
}

/**
 * Unified two-ended diff reconciling `target[startOffset..]` in-place against `nextSuffix`.
 * Computes `commonPrefix` FIRST, then `commonSuffix` bounded by `minLen - commonPrefix`, so a
 * mid-list insertion or `md_plain -> md_rich` promotion above an unchanged trailing row never
 * tears down the preceding prefix. Retained live `target` instances are written back into
 * `nextSuffix` so callers (e.g. `OrbitStageSession.cachedTurnRows`) keep aliasing live rows.
 */
export function reconcileStageRowsSuffixInPlace(
  target: OrbitStageRow[],
  startOffset: number,
  nextSuffix: OrbitStageRow[],
  dataSource?: OrbitStageRowsDataSource
): void {
  const base = Math.max(0, Math.min(startOffset, target.length));
  const targetLen = target.length - base;
  const nextLen = nextSuffix.length;
  const minLen = Math.min(targetLen, nextLen);

  // 1. Common prefix first (covers ~95% of streaming text deltas in a single pass).
  let commonPrefix = 0;
  while (commonPrefix < minLen) {
    const existingRow = target[base + commonPrefix];
    const nextRow = nextSuffix[commonPrefix];
    if (existingRow.rowKey !== nextRow.rowKey || existingRow.kind !== nextRow.kind) {
      break;
    }
    if (existingRow !== nextRow) {
      existingRow.syncFrom(nextRow);
      nextSuffix[commonPrefix] = existingRow;
    }
    commonPrefix += 1;
  }

  if (commonPrefix === targetLen && commonPrefix === nextLen) {
    return;
  }

  // 2. Common suffix bounded by `minLen - commonPrefix` (handles pure head prepends,
  // Turn-0 boundary merges, and mid-list edits above unchanged trailing rows).
  const maxSuffix = minLen - commonPrefix;
  let commonSuffix = 0;
  while (commonSuffix < maxSuffix) {
    const existingRow = target[target.length - 1 - commonSuffix];
    const nextIdx = nextLen - 1 - commonSuffix;
    const nextRow = nextSuffix[nextIdx];
    if (existingRow.rowKey !== nextRow.rowKey || existingRow.kind !== nextRow.kind) {
      break;
    }
    if (existingRow !== nextRow) {
      existingRow.syncFrom(nextRow);
      nextSuffix[nextIdx] = existingRow;
    }
    commonSuffix += 1;
  }

  // 3. Reconcile strictly the minimal middle span `[base + commonPrefix, target.length - commonSuffix)`.
  const oldMidStart = base + commonPrefix;
  const oldMidEnd = target.length - commonSuffix;
  const oldMidCount = oldMidEnd - oldMidStart;
  const nextMidStart = commonPrefix;
  const nextMidEnd = nextLen - commonSuffix;
  const newMidCount = nextMidEnd - nextMidStart;

  if (oldMidCount === 0 && newMidCount === 0) {
    return;
  }

  if (newMidCount === 0) {
    target.splice(oldMidStart, oldMidCount);
    if (dataSource !== undefined) {
      dataSource.notifyDelete(oldMidStart, oldMidCount);
    }
    return;
  }

  if (oldMidCount === 0) {
    const midInsert: OrbitStageRow[] = (nextMidStart === 0 && nextMidEnd === nextLen)
      ? nextSuffix
      : nextSuffix.slice(nextMidStart, nextMidEnd);
    spliceInsertStageRows(target, oldMidStart, midInsert);
    if (dataSource !== undefined) {
      dataSource.notifyAdd(oldMidStart, midInsert.length);
    }
    return;
  }

  const existingMidMap: Map<string, OrbitStageRow> = new Map<string, OrbitStageRow>();
  for (let i = oldMidStart; i < oldMidEnd; i++) {
    const row = target[i];
    const key = `${row.rowKey}#${row.kind}`;
    if (!existingMidMap.has(key)) {
      existingMidMap.set(key, row);
    }
  }
  const midInsert: OrbitStageRow[] = [];
  for (let i = nextMidStart; i < nextMidEnd; i++) {
    const candidate = nextSuffix[i];
    const key = `${candidate.rowKey}#${candidate.kind}`;
    const reused = existingMidMap.get(key);
    if (reused !== undefined) {
      existingMidMap.delete(key);
      if (reused !== candidate) {
        reused.syncFrom(candidate);
        nextSuffix[i] = reused;
      }
      midInsert.push(reused);
    } else {
      midInsert.push(candidate);
    }
  }

  target.splice(oldMidStart, oldMidCount);
  if (dataSource !== undefined) {
    dataSource.notifyDelete(oldMidStart, oldMidCount);
  }
  spliceInsertStageRows(target, oldMidStart, midInsert);
  if (dataSource !== undefined) {
    dataSource.notifyAdd(oldMidStart, midInsert.length);
  }
}

/**
 * Reconciles `target` (`@Trace stageRows`) in-place against `next` and emits exact minimal
 * `DataOperationType.ADD` / `DELETE` notifications to `dataSource` (when provided) so ArkUI
 * `LazyForEach` + `List.maintainVisibleContentPosition(true)` preserves component identity and
 * scroll position across both head prepends and 40Hz streaming tail updates.
 */
export function reconcileStageRowsInPlace(
  target: OrbitStageRow[],
  next: OrbitStageRow[],
  dataSource?: OrbitStageRowsDataSource
): void {
  reconcileStageRowsSuffixInPlace(target, 0, next, dataSource);
}
